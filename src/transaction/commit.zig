//! The commit pipeline: serializable optimistic validation, the single
//! durable storage transaction that applies staged writes (objects,
//! relationship edges, derived indexes, collection deltas, roots), the
//! idempotent-outcome bookkeeping, the change batch, and the request
//! digest (spec.md "Commit protocol").
//!!
//! Free functions over `*Transaction`, invoked from Transaction.commit.
//! Conflict paths return values and ROLLBACK explicitly (INV-06).

const std = @import("std");
const ids = @import("../model/ids.zig");
const schema = @import("../model/schema.zig");
const codec = @import("../model/codec.zig");
const sqlite = @import("../storage/sqlite.zig");
const database = @import("../runtime/database.zig");
const coll = @import("../collection/collections.zig");
const registry_mod = @import("../model/registry.zig");
const types = @import("types.zig");
const Transaction = @import("transaction.zig").Transaction;
const staging = @import("staging.zig");

const Error = types.Error;
const Conflict = types.Conflict;
const ConflictKind = types.ConflictKind;
const CommitResult = types.CommitResult;
const Committed = types.Committed;
const RequestKey = types.RequestKey;
const StagedObject = types.StagedObject;
const Mutation = types.Mutation;
const RootWrite = types.RootWrite;
const StagedEvent = types.StagedEvent;
const requireMutable = staging.requireMutable;
const readMetaU64 = staging.readMetaU64;

pub fn hasCollectionWrites(tx: *Transaction) bool {
    if (tx.root_writes.items.len > 0) return true;
    if (tx.deleted_collections.count() > 0) return true;
    if (tx.created_collections.count() > 0) return true;
    var it = tx.collection_deltas.iterator();
    while (it.next()) |e| {
        if (!e.value_ptr.*.isEmpty()) return true;
    }
    return false;
}

/// Validate a read-only (or empty) transaction's dependencies against
/// current committed state. Logical commit; no new commit sequence.
pub fn validateOnly(tx: *Transaction) Error!CommitResult {
    const db = tx.db;
    db.mutex.lock();
    defer db.mutex.unlock();

    try db.writer.exec("BEGIN DEFERRED;");
    errdefer db.writer.exec("ROLLBACK;") catch {};

    const seq_now = try readMetaU64(db.writer, "commit_seq") orelse return error.StorageError;
    const epoch_now = try readMetaU64(db.writer, "schema_epoch") orelse 1;
    if (epoch_now != tx.schema_epoch) {
        return error.SchemaMismatch;
    }

    if (try validateReadSet(tx, db.writer)) |c| return rollbackConflict(tx, c);
    if (try validateCollectionReadSet(tx, db.writer)) |c| return rollbackConflict(tx, c);
    if (try validateRootDep(tx, db.writer)) |c| return rollbackConflict(tx, c);
    if (try validateEdgeReadSet(tx, db.writer)) |c| return rollbackConflict(tx, c);
    if (try validateEntryReadSet(tx, db.writer)) |c| return rollbackConflict(tx, c);
    if (try validateClassReadSet(tx, db.writer)) |c| return rollbackConflict(tx, c);
    try db.writer.exec("COMMIT;");
    tx.state = .committed;
    tx.db.event_log.log("txn_validated", "mode={s} seq={d}", .{ @tagName(tx.mode), seq_now });
    tx.abort(); // close snapshot; results are certified as of seq_now
    return .{ .committed = .{ .commit_sequence = seq_now } };
}

/// Full write commit under the single-writer coordinator.
pub fn commitWrite(tx: *Transaction) Error!CommitResult {
    const db = tx.db;
    db.mutex.lock();
    defer db.mutex.unlock();

    try db.writer.exec("BEGIN IMMEDIATE;");
    // After the durable COMMIT no rollback is possible (or needed); the
    // fault-injection unknown-outcome path returns an error from a
    // successfully committed transaction.
    var durable_committed = false;
    errdefer if (!durable_committed) {
        db.writer.exec("ROLLBACK;") catch {};
    };

    // Idempotency: a retry with the same key and digest returns the
    // recorded outcome; the same key with a different digest is rejected.
    var recorded: ?database.CommitOutcomeRecord = null;
    if (tx.request_key) |key| {
        recorded = try lookupOutcomeConn(db.writer, key);
        if (recorded) |rec| {
            const digest = try computeDigest(
                tx,
            );
            if (!std.mem.eql(u8, &digest, &rec.request_digest)) {
                return error.DuplicateRequestKey;
            }
            try db.writer.exec("COMMIT;"); // nothing to apply
            tx.abort();
            return .{ .committed = .{ .commit_sequence = rec.commit_sequence } };
        }
    }

    // T-22: a collected (or older) request is rejected by the durable
    // per-client watermark and never re-executed.
    if (tx.request_key) |key| {
        if (key.request_seq > 0) {
            var wm = try db.writer.prepare(
                "SELECT collected_request_seq FROM client_watermarks WHERE client_id = ?;",
            );
            defer wm.reset();
            try wm.bindBlob(1, &key.client_id);
            if (try wm.step() == .row) {
                const watermark: u64 = @intCast(@max(wm.columnInt(0), 0));
                if (key.request_seq <= watermark) {
                    tx.db.event_log.log("request_expired", "request_seq={d} watermark={d}", .{ key.request_seq, watermark });
                    return error.RequestExpired;
                }
            }
        }
    }

    const seq_now = try readMetaU64(db.writer, "commit_seq") orelse return error.StorageError;
    const epoch_now = try readMetaU64(db.writer, "schema_epoch") orelse 1;
    if (epoch_now != tx.schema_epoch) {
        return error.SchemaMismatch;
    }

    // Finalise the transaction-local relationship plan: expand cascade
    // deletions and nullifications (spec commit step 2). Runs on the
    // fresh writer snapshot via the writer connection so policy
    // decisions see authoritative committed edges.
    try planDeletions(
        tx,
    );

    // Owned-collection validation + staging (S4.1): walks final staged
    // payloads, validates attaches (existence, element/kind match,
    // exclusivity), stages replace/detach deletions, and records the
    // owner-column writes applied below. Runs before the read-set
    // validators so the staged collection deletions are visible to them.
    try validateOwnedCollections(
        tx,
    );

    // Fault injection: fail after validation, before any mutation.
    if (db.fault_point == .before_apply) {
        return injectedFault(
            tx,
        );
    }

    // Serializable validation against the fresh writer snapshot.
    if (try validateReadSet(tx, db.writer)) |c| return rollbackConflict(tx, c);
    if (try validateCollectionReadSet(tx, db.writer)) |c| return rollbackConflict(tx, c);
    if (try validateRootDep(tx, db.writer)) |c| return rollbackConflict(tx, c);
    if (try validateEdgeReadSet(tx, db.writer)) |c| return rollbackConflict(tx, c);
    if (try validateEntryReadSet(tx, db.writer)) |c| return rollbackConflict(tx, c);
    if (try validateClassReadSet(tx, db.writer)) |c| return rollbackConflict(tx, c);
    if (try validateDeltaCollections(tx, db.writer)) |c| return rollbackConflict(tx, c);
    try validateReferences(tx, db.writer);

    const new_seq = seq_now + 1;
    tx.db.event_log.log("commit_start", "seq={d} created={d} updated={d} deleted={d} colls={d} roots={d}", .{
        new_seq,                      tx.created.count(),       tx.updated.count(), tx.deleted.count(),
        tx.collection_deltas.count(), tx.root_writes.items.len,
    });

    // Maintain the class-extent version tokens (spec "Read set":
    // enumerate class): bump before the apply phase so deleted objects'
    // rows are still readable for their class ids. Same-token discipline
    // as the edge versions below (value = new commit sequence).
    try bumpClassExtentVersions(tx, new_seq);

    // Apply objects (INV-05: single storage transaction).
    try applyCreated(tx, db.writer, new_seq);
    try applyUpdated(tx, db.writer, new_seq);
    try applyDeleted(tx, db.writer);

    // Maintain the derived reference-edge inventory from final object
    // payloads (INV-09) and bump the affected edge-version tokens.
    const touched_rels = try applyReferenceEdges(tx, db.writer, new_seq);

    // Maintain the derived member-key index (same invariants; verified
    // bidirectionally by the certifier).
    try applyMemberKeyIndex(
        tx,
    );

    // Apply collections: create rows, staged deltas, member-deletion
    // propagation, then purges. Order matters: staged adds of members
    // deleted in this same transaction must not survive propagation.
    try applyCollectionCreates(tx, db.writer, new_seq);
    try applyCollectionDeltas(tx, db.writer, new_seq);
    try propagateMemberDeletes(tx, db.writer, new_seq);
    try applyCollectionDeletes(tx, db.writer);
    // Owned-collection owner-column writes (S4.1). No overlap with the
    // deletes above: an attach whose target is already owned fails
    // validation (exclusivity), and dead owners never attach.
    try applyOwnedCollections(tx, db.writer, new_seq);
    if (try checkUniqueConstraints(tx, db.writer)) |c| return rollbackConflict(tx, c);
    if (try checkOneToOneUniqueness(tx, db.writer, touched_rels)) |c| return rollbackConflict(tx, c);
    if (try checkMemberKeyUniqueness(
        tx,
    )) |c| return rollbackConflict(tx, c);
    try applyRoots(tx, db.writer, new_seq);

    // Advance the durable commit sequence.
    {
        {
            var stmt = try db.prepareCached("UPDATE meta SET value = ? WHERE key = 'commit_seq';");
            defer stmt.reset();
            const seq_bytes = le64(new_seq);
            try stmt.bindBlob(1, &seq_bytes);
            _ = try stmt.step();
        }
    }

    // Durable ordered change batch: published (made visible to change
    // readers) only by this commit (spec "Change stream").
    {
        try writeChangeBatch(tx, db.writer, new_seq);
    }

    // Durable outbox events, atomically with the changes.
    for (tx.events.items) |e| {
        var stmt = try db.writer.prepare(
            "INSERT INTO outbox(commit_sequence, topic, payload) VALUES(?, ?, ?);",
        );
        defer stmt.reset();
        try stmt.bindInt(1, @intCast(new_seq));
        try stmt.bindText(2, e.topic);
        try stmt.bindBlob(3, e.payload);
        _ = try stmt.step();
    }

    // Persist the idempotent outcome atomically with the changes.
    if (tx.request_key) |key| {
        const digest = try computeDigest(
            tx,
        );
        const res_bytes = le64(new_seq);
        var stmt = try db.prepareCached(
            "INSERT INTO commit_outcomes(client_id, request_id, request_digest, commit_sequence, result, request_seq) VALUES(?, ?, ?, ?, ?, ?);",
        );
        defer stmt.reset();
        try stmt.bindBlob(1, &key.client_id);
        try stmt.bindBlob(2, &key.request_id);
        try stmt.bindBlob(3, &digest);
        try stmt.bindInt(4, @intCast(new_seq));
        try stmt.bindBlob(5, &res_bytes);
        try stmt.bindInt(6, @intCast(key.request_seq));
        _ = try stmt.step();
    }

    // Fault injection: everything is staged in the storage transaction;
    // failing here must leave durable application state unchanged.
    if (db.fault_point == .before_backend_commit) {
        return injectedFault(
            tx,
        );
    }

    // Durable commit (WAL + synchronous=FULL).
    try db.writer.exec("COMMIT;");
    durable_committed = true;

    db.commit_seq = new_seq;
    tx.state = .committed;
    tx.abort(); // close the (now obsolete) snapshot connection
    tx.db.event_log.log("commit_done", "seq={d}", .{new_seq});

    // Runtime notifications: enqueued only after durability, delivered
    // outside the writer coordinator (the mutex is already released by
    // the time commit() observes this success).
    enqueueNotifications(tx, new_seq);

    // Fault injection: the commit IS durable, but the result is lost.
    // The application must resolve the outcome via lookupOutcome
    // (INV-13: a lost response is not proof of rollback).
    if (db.fault_point == .after_backend_commit) {
        tx.db.event_log.log("fault_injected", "point=after_backend_commit seq={d}", .{new_seq});
        return error.OutcomeUnknown;
    }
    return .{ .committed = .{ .commit_sequence = new_seq } };
}

/// Validate every recorded dependency against the connection's current
/// committed state. Returns the first violation, if any.
pub fn validateReadSet(tx: *Transaction, conn: sqlite.Conn) Error!?Conflict {
    _ = conn; // statements resolve through the db-level cache
    var stmt = try tx.db.prepareCached("SELECT edition FROM objects WHERE serial = ?;");
    defer stmt.reset();

    var it = tx.read_set.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        const expected = entry.value_ptr.*;
        stmt.reset();
        try stmt.bindInt(1, @intCast(serial));
        const found: u64 = if (try stmt.step() == .row)
            @intCast(@max(stmt.columnInt(0), 0))
        else
            0;
        if (found != expected) {
            const kind: ConflictKind = if (expected == 0)
                .absence_violated
            else if (found == 0)
                .concurrent_delete
            else
                .edition_mismatch;
            return Conflict{
                .kind = kind,
                .serial = serial,
                .expected_edition = expected,
                .found_edition = found,
            };
        }
    }
    return null;
}

pub fn applyCreated(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.created.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        const st = entry.value_ptr.*;
        var stmt = try tx.db.prepareCached(
            "INSERT INTO objects(serial, class_id, layout_version, edition, flags, payload) VALUES(?, ?, ?, ?, ?, ?);",
        );
        defer stmt.reset();
        try stmt.bindInt(1, @intCast(serial));
        try stmt.bindInt(2, @intCast(st.class_id));
        try stmt.bindInt(3, @intCast(st.layout_version));
        try stmt.bindInt(4, @intCast(new_seq));
        try stmt.bindInt(5, @intCast(st.flags));
        try stmt.bindBlob(6, st.payload);
        _ = try stmt.step();
        // Fault injection: fail mid-apply; the enclosing errdefer rolls
        // the storage transaction back cleanly (T-26).
        if (tx.db.fault_point == .during_apply) {
            return injectedFault(
                tx,
            );
        }
    }
}

pub fn applyUpdated(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.updated.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        const st = entry.value_ptr.*;
        var stmt = try tx.db.prepareCached(
            "UPDATE objects SET class_id = ?, layout_version = ?, edition = ?, payload = ?, flags = ? WHERE serial = ?;",
        );
        defer stmt.reset();
        try stmt.bindInt(1, @intCast(st.class_id));
        try stmt.bindInt(2, @intCast(st.layout_version));
        try stmt.bindInt(3, @intCast(new_seq));
        try stmt.bindBlob(4, st.payload);
        try stmt.bindInt(5, @intCast(st.flags));
        try stmt.bindInt(6, @intCast(serial));
        const step_res = try stmt.step();
        if (step_res != .done) return error.StorageError;
        // Fault injection: fail mid-apply on the update path too.
        if (tx.db.fault_point == .during_apply) {
            return injectedFault(
                tx,
            );
        }
    }
}

pub fn applyDeleted(tx: *Transaction, conn: sqlite.Conn) Error!void {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.deleted.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        var stmt = try tx.db.prepareCached("DELETE FROM objects WHERE serial = ?;");
        defer stmt.reset();
        try stmt.bindInt(1, @intCast(serial));
        _ = try stmt.step();
    }
}

/// Fault-injection failure: roll back cleanly and end the transaction.
/// Durable application state is unchanged (errdefer covers this path,
/// but be explicit about the event).
pub fn injectedFault(tx: *Transaction) Error {
    tx.db.event_log.log("fault_injected", "point={s}", .{@tagName(tx.db.fault_point)});
    tx.abort(); // a failed commit ends the transaction; retry needs a fresh one
    return error.InjectedFault;
}

/// Roll back the open storage transaction, end this transaction, and
/// return the conflict (value returns skip errdefer).
pub fn rollbackConflict(tx: *Transaction, c: Conflict) Error!CommitResult {
    try tx.db.writer.exec("ROLLBACK;");
    tx.abort();
    tx.db.event_log.log("commit_conflict", "kind={s} serial={d} expected={d} found={d} rel={d} owner={d}", .{
        @tagName(c.kind), c.serial, c.expected_edition, c.found_edition, c.rel_id, c.owner_serial,
    });
    return .{ .conflict = c };
}

pub fn validateCollectionReadSet(tx: *Transaction, conn: sqlite.Conn) Error!?Conflict {
    _ = conn; // statements resolve through the db-level cache
    var stmt = try tx.db.prepareCached("SELECT revision FROM collections WHERE serial = ?;");
    defer stmt.reset();
    var it = tx.collection_read_set.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        const expected = entry.value_ptr.*;
        stmt.reset();
        try stmt.bindInt(1, @intCast(serial));
        const found: u64 = if (try stmt.step() == .row)
            @intCast(@max(stmt.columnInt(0), 0))
        else
            0;
        if (found != expected) {
            return Conflict{
                .kind = if (expected == 0) .absence_violated else .collection_conflict,
                .serial = serial,
                .expected_edition = expected,
                .found_edition = found,
            };
        }
    }
    return null;
}

pub fn validateRootDep(tx: *Transaction, conn: sqlite.Conn) Error!?Conflict {
    const expected = tx.root_dep orelse return null;
    const found = try readMetaU64(conn, "root_revision") orelse 0;
    if (found != expected) {
        return Conflict{
            .kind = .root_conflict,
            .serial = 0,
            .expected_edition = expected,
            .found_edition = found,
        };
    }
    return null;
}

pub fn applyCollectionCreates(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.created_collections.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        const meta = entry.value_ptr.*;
        var stmt = try tx.db.prepareCached(
            "INSERT INTO collections(serial, element_class_id, key_kind, unique_keys, revision) VALUES(?, ?, ?, ?, ?);",
        );
        defer stmt.reset();
        try stmt.bindInt(1, @intCast(serial));
        try stmt.bindInt(2, @intCast(meta.element_class_id));
        try stmt.bindInt(3, @backingInt(meta.key_kind));
        try stmt.bindInt(4, if (meta.unique_keys) 1 else 0);
        try stmt.bindInt(5, @intCast(new_seq));
        _ = try stmt.step();
    }
}

pub fn applyCollectionDeltas(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.collection_deltas.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        const d = entry.value_ptr.*;
        if (d.isEmpty()) continue;

        // 0. SEQUENCE overlays: apply the materialized final list in
        //    one REPLACE pass (zom_issues #1 — in-place op storms are
        //    O(total entries), not O(ops × entries)). Keys ride in the
        //    overlay (gap-preserving); membership rows rebuilt below.
        if (d.overlay_active) {
            var edel = try tx.db.prepareCached(
                "DELETE FROM collection_entries WHERE collection_serial = ?;",
            );
            defer edel.reset();
            try edel.bindInt(1, @intCast(serial));
            _ = try edel.step();

            for (d.overlay.items) |e| {
                var eins = try tx.db.prepareCached(
                    "INSERT INTO collection_entries(collection_serial, key, member_serial) VALUES(?, ?, ?);",
                );
                defer eins.reset();
                try eins.bindInt(1, @intCast(serial));
                try eins.bindBlob(2, e.key);
                try eins.bindInt(3, @intCast(e.member));
                _ = try eins.step();

                var mins = try tx.db.prepareCached(
                    "INSERT OR REPLACE INTO collection_membership(member_serial, collection_serial) VALUES(?, ?);",
                );
                defer mins.reset();
                try mins.bindInt(1, @intCast(e.member));
                try mins.bindInt(2, @intCast(serial));
                _ = try mins.step();
            }
            tx.db.event_log.log(
                "collection_entries_replaced",
                "collection={d} entries={d}",
                .{ serial, d.overlay.items.len },
            );
            try finishCollectionApply(tx, serial, new_seq);
            continue;
        }

        // 1. Apply the op log sequentially (INSERT OR REPLACE gives
        //    idempotent adds; the remove-all in front of unique puts
        //    replaces keys).
        for (d.ops.items) |op| {
            switch (op) {
                .remove => |r| {
                    if (r.member) |m| {
                        var edel = try tx.db.prepareCached(
                            "DELETE FROM collection_entries WHERE collection_serial = ? AND key = ? AND member_serial = ?;",
                        );
                        defer edel.reset();
                        try edel.bindInt(1, @intCast(serial));
                        try edel.bindBlob(2, r.key);
                        try edel.bindInt(3, @intCast(m));
                        _ = try edel.step();
                    } else {
                        var edel_all = try tx.db.prepareCached(
                            "DELETE FROM collection_entries WHERE collection_serial = ? AND key = ?;",
                        );
                        defer edel_all.reset();
                        try edel_all.bindInt(1, @intCast(serial));
                        try edel_all.bindBlob(2, r.key);
                        _ = try edel_all.step();
                    }
                },
                .add => |ad| {
                    var eins = try tx.db.prepareCached(
                        "INSERT OR REPLACE INTO collection_entries(collection_serial, key, member_serial) VALUES(?, ?, ?);",
                    );
                    defer eins.reset();
                    try eins.bindInt(1, @intCast(serial));
                    try eins.bindBlob(2, ad.key);
                    try eins.bindInt(3, @intCast(ad.member));
                    _ = try eins.step();

                    var mins = try tx.db.prepareCached(
                        "INSERT OR REPLACE INTO collection_membership(member_serial, collection_serial) VALUES(?, ?);",
                    );
                    defer mins.reset();
                    try mins.bindInt(1, @intCast(ad.member));
                    try mins.bindInt(2, @intCast(serial));
                    _ = try mins.step();
                },
            }
        }

        try finishCollectionApply(tx, serial, new_seq);
    }
}

/// Shared collection-apply tail: membership repair (drop rows for
/// members that no longer hold any entry — repair, not eager cleanup,
/// keeps member-deletion propagation correct) + revision bump.
fn finishCollectionApply(tx: *Transaction, serial: u64, new_seq: u64) Error!void {
    {
        var repair = try tx.db.prepareCached(
            \\DELETE FROM collection_membership WHERE collection_serial = ? AND member_serial NOT IN (
            \\  SELECT member_serial FROM collection_entries WHERE collection_serial = ?
            \\);
        );
        defer repair.reset();
        try repair.bindInt(1, @intCast(serial));
        try repair.bindInt(2, @intCast(serial));
        _ = try repair.step();
    }

    var rev = try tx.db.prepareCached("UPDATE collections SET revision = ? WHERE serial = ?;");
    defer rev.reset();
    try rev.bindInt(1, @intCast(new_seq));
    try rev.bindInt(2, @intCast(serial));
    _ = try rev.step();
}

/// Deleting a member removes its maintained memberships through the
/// indexed inventory (no whole-database scan). Runs inside the commit's
/// write transaction, so it sees authoritative committed state.
pub fn propagateMemberDeletes(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.deleted.iterator();
    while (it.next()) |entry| {
        const member = entry.key_ptr.*;
        var owning: std.ArrayList(u64) = .empty;
        defer owning.deinit(tx.arena());
        {
            var find = try tx.db.prepareCached(
                "SELECT collection_serial FROM collection_membership WHERE member_serial = ?;",
            );
            defer find.reset();
            try find.bindInt(1, @intCast(member));
            while (try find.step() == .row) {
                try owning.append(tx.arena(), @intCast(@max(find.columnInt(0), 0)));
            }
        }
        if (owning.items.len == 0) continue;
        for (owning.items) |cs| {
            var edel = try tx.db.prepareCached(
                "DELETE FROM collection_entries WHERE collection_serial = ? AND member_serial = ?;",
            );
            defer edel.reset();
            try edel.bindInt(1, @intCast(cs));
            try edel.bindInt(2, @intCast(member));
            _ = try edel.step();

            var mdel = try tx.db.prepareCached(
                "DELETE FROM collection_membership WHERE member_serial = ? AND collection_serial = ?;",
            );
            defer mdel.reset();
            try mdel.bindInt(1, @intCast(member));
            try mdel.bindInt(2, @intCast(cs));
            _ = try mdel.step();

            var rev = try tx.db.prepareCached("UPDATE collections SET revision = ? WHERE serial = ?;");
            defer rev.reset();
            try rev.bindInt(1, @intCast(new_seq));
            try rev.bindInt(2, @intCast(cs));
            _ = try rev.step();
        }
        tx.db.event_log.log("member_delete_propagated", "member={d} collections={d}", .{ member, owning.items.len });
    }
}

/// Finalise the relationship plan for staged deletions (spec commit
/// steps 2-3): expand ownership cascades (bounded), nullify incoming
/// optional references, and reject restricted deletions. Runs inside
/// the write transaction using the writer connection, so committed-edge
/// decisions see authoritative state; staged decisions use the
/// transaction's final payloads.
// ---------------------------------------------------------------------------
// Owned collections (S4.1)
// ---------------------------------------------------------------------------

/// Validate and stage collection ownership from FINAL staged payloads
/// (created ∪ updated, minus serials already doomed to deletion):
///
/// - attach (value appears / changes): target must exist (staged create
///   or committed row), match the declared element class and key kind,
///   and be unowned (or owned by exactly this owner+property — impossible
///   for a changed value, so effectively unowned). In-tx duplicate
///   claims by different owners are `CollectionAlreadyOwned`.
/// - replace/detach (value changes/disappears): the previously owned
///   collection is staged for deletion (dies with the property slot).
///
/// Deterministic errors (application-rule violations), not conflicts —
/// AGENTS rule 6. All authoritative reads go through the WRITER
/// connection inside the open transaction (AGENTS rule 3).
pub fn validateOwnedCollections(tx: *Transaction) Error!void {
    const a = tx.arena();
    const Claim = struct { owner: u64, prop: u32 };
    var claimed: std.AutoHashMapUnmanaged(u64, Claim) = .empty;
    tx.owned_attaches.clearRetainingCapacity();

    for ([_]*std.AutoHashMapUnmanaged(u64, StagedObject){ &tx.created, &tx.updated }) |map| {
        var it = map.iterator();
        while (it.next()) |e| {
            const owner = e.key_ptr.*;
            if (tx.deleted.contains(owner)) continue; // dying owners never attach
            const staged = e.value_ptr.*;
            const vt = tx.db.registry.classFor(staged.class_id) orelse continue;
            if (vt.collection_props.len == 0) continue;

            const old_payload: []const u8 = if (map == &tx.created) "" else committedPayload(tx, owner) orelse "";

            for (vt.collection_props) |cp| {
                const new_s = try staging.readCollectionSerial(tx, staged.payload, cp.property_id);
                const old_s = try staging.readCollectionSerial(tx, old_payload, cp.property_id);

                // The slot's full held history: committed value plus any
                // same-tx intermediates recorded at the set site. Every
                // held value that is not the final one dies (replace,
                // detach, or displaced intermediate).
                if (old_s != 0 and old_s != new_s) {
                    try staging.killOwnedCollection(tx, old_s);
                    tx.db.event_log.log("owned_collection_deleted", "serial={d} cause=replaced", .{old_s});
                }
                if (tx.owned_slot_values.get(.{ .owner = owner, .prop = cp.property_id })) |held| {
                    for (held.items) |hserial| {
                        if (hserial == new_s or hserial == old_s) continue;
                        if (tx.deleted_collections.contains(hserial)) continue;
                        try staging.killOwnedCollection(tx, hserial);
                        tx.db.event_log.log("owned_collection_deleted", "serial={d} cause=displaced", .{hserial});
                    }
                }
                if (new_s == 0) continue;

                if (claimed.get(new_s)) |c| {
                    if (c.owner != owner or c.prop != cp.property_id) {
                        tx.db.event_log.log("collection_already_owned", "serial={d} owner={d} prop={d}", .{ new_s, owner, cp.property_id });
                        return error.CollectionAlreadyOwned;
                    }
                    continue;
                }

                // Existence + type match + exclusivity against authoritative
                // state (writer connection, inside the open transaction).
                if (tx.created_collections.get(new_s)) |meta| {
                    if (meta.element_class_id != cp.element_class_id or meta.key_kind != cp.key_kind) {
                        return error.InvalidReference;
                    }
                } else {
                    var stmt = try tx.db.writer.prepare(
                        "SELECT element_class_id, key_kind, owner_serial, owner_property_id FROM collections WHERE serial = ?;",
                    );
                    defer stmt.reset();
                    try stmt.bindInt(1, @intCast(new_s));
                    if (try stmt.step() != .row) {
                        tx.db.event_log.log("owned_attach_missing", "serial={d} owner={d} prop={d}", .{ new_s, owner, cp.property_id });
                        return error.InvalidReference;
                    }
                    const elem: u64 = @intCast(@max(stmt.columnInt(0), 0));
                    const kind_raw = std.math.clamp(stmt.columnInt(1), 0, 4);
                    const cowner: u64 = @intCast(@max(stmt.columnInt(2), 0));
                    const cprop: u64 = @intCast(@max(stmt.columnInt(3), 0));
                    if (elem != cp.element_class_id or kind_raw != @backingInt(cp.key_kind)) {
                        return error.InvalidReference;
                    }
                    if (cowner != 0 and !(cowner == owner and cprop == cp.property_id)) {
                        tx.db.event_log.log("collection_already_owned", "serial={d} owner={d} prop={d} committed_owner={d}", .{ new_s, owner, cp.property_id, cowner });
                        return error.CollectionAlreadyOwned;
                    }
                    if (tx.deleted_collections.contains(new_s)) {
                        // Owned by a doomed owner? Exclusivity above already
                        // rejected that; a plain deleteCollection target is
                        // not attachable either.
                        return error.CollectionAlreadyOwned;
                    }
                }

                try claimed.put(a, new_s, .{ .owner = owner, .prop = cp.property_id });
                try tx.owned_attaches.append(a, .{
                    .serial = new_s,
                    .owner_serial = owner,
                    .property_id = cp.property_id,
                });
            }
        }
    }
}

/// Committed payload of one serial via the writer connection (null when
/// absent). Bytes are duped into the tx arena: SQLite column slices die
/// with the statement.
fn committedPayload(tx: *Transaction, serial: u64) ?[]const u8 {
    var stmt = tx.db.writer.prepare("SELECT payload FROM objects WHERE serial = ?;") catch return null;
    defer stmt.reset();
    stmt.bindInt(1, @intCast(serial)) catch return null;
    const step = stmt.step() catch return null;
    if (step != .row) return null;
    return tx.arena().dupe(u8, stmt.columnBlob(0)) catch null;
}

/// Write the collections owner columns for validated attaches (S4.1).
fn applyOwnedCollections(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    _ = new_seq;
    for (tx.owned_attaches.items) |att| {
        var stmt = try tx.db.prepareCached(
            "UPDATE collections SET owner_serial = ?, owner_property_id = ? WHERE serial = ?;",
        );
        defer stmt.reset();
        try stmt.bindInt(1, @intCast(att.owner_serial));
        try stmt.bindInt(2, @intCast(att.property_id));
        try stmt.bindInt(3, @intCast(att.serial));
        _ = try stmt.step();
        tx.db.event_log.log("collection_owned", "serial={d} owner={d} prop={d}", .{ att.serial, att.owner_serial, att.property_id });
    }
}

pub fn planDeletions(tx: *Transaction) Error!void {
    const a = tx.arena();
    const CASCADE_LIMIT: usize = 1000;

    var queue: std.ArrayList(u64) = .empty;
    var it = tx.deleted.iterator();
    while (it.next()) |e| try queue.append(a, e.key_ptr.*);

    var processed: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var cascaded: usize = 0;
    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        const d = queue.items[qi];
        if (processed.contains(d)) continue;
        try processed.put(a, d, {});

        var referrers: std.ArrayList(struct { from: u64, rel_id: u32 }) = .empty;
        // Committed incoming edges (authoritative, inside write txn).
        {
            var stmt = try tx.db.writer.prepare(
                "SELECT from_serial, relationship_id FROM reference_edges WHERE to_serial = ?;",
            );
            defer stmt.reset();
            try stmt.bindInt(1, @intCast(d));
            while (try stmt.step() == .row) {
                const from: u64 = @intCast(@max(stmt.columnInt(0), 0));
                if (tx.deleted.contains(from)) continue;
                if (tx.created.contains(from) or tx.updated.contains(from)) continue; // staged scan covers final state
                try referrers.append(a, .{ .from = from, .rel_id = @intCast(std.math.clamp(stmt.columnInt(1), 0, std.math.maxInt(i32))) });
            }
        }
        // Staged-final referrers (created or updated in this txn).
        for ([_]*std.AutoHashMapUnmanaged(u64, StagedObject){ &tx.created, &tx.updated }) |map| {
            var it2 = map.iterator();
            while (it2.next()) |e| {
                for (try staging.stagedEdgesOf(tx, e.value_ptr.*)) |edge| {
                    if (edge.to_serial == d) {
                        try referrers.append(a, .{ .from = e.key_ptr.*, .rel_id = edge.relationship_id });
                    }
                }
            }
        }

        for (referrers.items) |r| {
            const rel = tx.db.registry.relationship(r.rel_id) orelse {
                // Unregistered reference field: the dangling-reference
                // validation below rejects the commit.
                continue;
            };
            switch (rel.policy) {
                .restrict => {
                    tx.db.event_log.log("delete_restricted", "target={d} referrer={d} rel={d}", .{ d, r.from, r.rel_id });
                    return error.DeleteRestricted;
                },
                .nullify => try nullIncomingEdge(tx, r.from, d),
                .cascade => {
                    if (tx.created.contains(r.from)) {
                        if (tx.created.get(r.from).?.flags & types.flag_immutable != 0) {
                            tx.db.event_log.log("cascade_frozen", "parent={d} child={d}", .{ d, r.from });
                            return error.ImmutableViolation;
                        }
                        // Discard the same-transaction creation; routing
                        // the serial through `deleted` also purges its
                        // staged collection memberships at apply time.
                        if (tx.created.get(r.from)) |slot| {
                            try staging.discardOwnedCollections(tx, r.from, slot.class_id, slot.payload);
                        }
                        _ = tx.created.remove(r.from);
                        try tx.deleted.put(a, r.from, {});
                        try queue.append(a, r.from);
                        tx.db.event_log.log("cascade_discard_create", "parent={d} child={d}", .{ d, r.from });
                        continue;
                    }
                    if (!tx.deleted.contains(r.from)) {
                        // Frozen objects are never mutated — cascade
                        // included (zom_issues.md #10): destroying frozen
                        // history requires an explicit authority thaw
                        // (`Database.thaw`) first, never a silent side
                        // effect of deleting the owner. Deterministic
                        // error at mutation time, not a conflict. Flags
                        // are read on the WRITER connection (planner
                        // discipline, AGENTS rule 3): a mid-transaction
                        // authority thaw is the sanctioned unlock and
                        // must be visible here even though the
                        // transaction's snapshot predates it. Objects
                        // staged in `updated` are only frozen BY this
                        // transaction (committed frozen objects reject
                        // updates), so their durable base is unfrozen.
                        if (!tx.updated.contains(r.from)) {
                            var fstmt = try tx.db.writer.prepare(
                                "SELECT flags FROM objects WHERE serial = ?;",
                            );
                            defer fstmt.reset();
                            try fstmt.bindInt(1, @intCast(r.from));
                            if (try fstmt.step() == .row) {
                                const flags: u32 = @intCast(std.math.clamp(fstmt.columnInt(0), 0, std.math.maxInt(u32)));
                                try requireMutable(flags);
                            }
                        }
                        cascaded += 1;
                        if (cascaded > CASCADE_LIMIT) {
                            tx.db.event_log.log("cascade_limit", "limit={d}", .{CASCADE_LIMIT});
                            return error.CascadeLimitExceeded;
                        }
                        // Cascade expansions are staged deletions and
                        // share the transaction's staged-object budget.
                        if (tx.deleted.count() + 1 > tx.limits.max_staged_objects) {
                            tx.db.event_log.log("cascade_limit", "staged_objects={d} max={d}", .{ tx.deleted.count() + 1, tx.limits.max_staged_objects });
                            return error.CascadeLimitExceeded;
                        }
                        // Owned collections die with their cascaded owner
                        // (S4.1): the staged payload when this tx updated
                        // it (final state), else the committed payload.
                        {
                            const ChildT = struct { class_id: u64, payload: []const u8 };
                            const found: ?ChildT = if (tx.updated.get(r.from)) |u|
                                .{ .class_id = u.class_id, .payload = u.payload }
                            else if (tx.created.get(r.from)) |c|
                                .{ .class_id = c.class_id, .payload = c.payload }
                            else blk: {
                                var pstmt = try tx.db.writer.prepare(
                                    "SELECT class_id, payload FROM objects WHERE serial = ?;",
                                );
                                defer pstmt.reset();
                                try pstmt.bindInt(1, @intCast(r.from));
                                if (try pstmt.step() == .row) {
                                    break :blk ChildT{
                                        .class_id = @intCast(@max(pstmt.columnInt(0), 0)),
                                        .payload = try a.dupe(u8, pstmt.columnBlob(1)),
                                    };
                                }
                                break :blk null;
                            };
                            if (found) |f| try staging.discardOwnedCollections(tx, r.from, f.class_id, f.payload);
                        }
                        _ = tx.updated.remove(r.from);
                        try tx.deleted.put(a, r.from, {});
                        try queue.append(a, r.from);
                        tx.db.event_log.log("cascade_delete", "parent={d} child={d}", .{ d, r.from });
                    }
                },
            }
        }
    }
}

/// Null one object's reference(s) pointing at `to_serial` in the final
/// transaction state: staged payloads are mutated in place; committed
/// objects are read (recording the edition dependency) and staged as
/// updates.
pub fn nullIncomingEdge(tx: *Transaction, from_serial: u64, to_serial: u64) Error!void {
    const a = tx.arena();
    if (tx.created.getPtr(from_serial)) |slot| {
        try nullEdgeInStaged(tx, slot, to_serial);
        return;
    }
    if (tx.updated.getPtr(from_serial)) |slot| {
        try nullEdgeInStaged(tx, slot, to_serial);
        return;
    }
    const r = try staging.resolveSerial(tx, from_serial);
    try requireMutable(r.flags);
    for (try staging.stagedEdgesOf(tx, .{
        .class_id = r.class_id,
        .layout_version = r.layout_version,
        .payload = r.payload,
        .base_edition = r.edition,
    })) |edge| {
        if (edge.to_serial != to_serial) continue;
        const vt2 = tx.db.registry.classFor(r.class_id) orelse continue;
        const raw_payload = (vt2.null_edge(r.payload, edge.property_id, a) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptionDetected,
        }) orelse return;
        const new_payload = try staging.preserveDynamicProps(tx, r.class_id, r.payload, raw_payload);
        try staging.checkStagedLimits(tx, new_payload.len);
        tx.staged_bytes += new_payload.len;
        try tx.updated.put(a, from_serial, .{
            .class_id = r.class_id,
            .layout_version = r.layout_version,
            .payload = new_payload,
            .base_edition = r.edition,
            .flags = r.flags,
        });
        tx.db.event_log.log("nullify_reference", "referrer={d} target={d}", .{ from_serial, to_serial });
        return;
    }
}

pub fn nullEdgeInStaged(tx: *Transaction, slot: *StagedObject, to_serial: u64) Error!void {
    const a = tx.arena();
    const vt = tx.db.registry.classFor(slot.class_id) orelse return;
    for (try staging.stagedEdgesOf(tx, slot.*)) |edge| {
        if (edge.to_serial != to_serial) continue;
        const raw_payload = (vt.null_edge(slot.payload, edge.property_id, a) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptionDetected,
        }) orelse return;
        const new_payload = try staging.preserveDynamicProps(tx, slot.class_id, slot.payload, raw_payload);
        tx.staged_bytes += new_payload.len;
        slot.payload = new_payload;
        tx.db.event_log.log("nullify_reference", "referrer={d} target={d} staged=1", .{ slot.base_edition, to_serial });
        return;
    }
}

/// Collections receiving staged deltas must still exist at commit
/// (writers take no coarse revision dependency, so existence is
/// validated here against the authoritative write snapshot).
pub fn validateDeltaCollections(tx: *Transaction, conn: sqlite.Conn) Error!?Conflict {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.collection_deltas.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.*.isEmpty()) continue;
        const serial = entry.key_ptr.*;
        // Created in this same transaction: the row is inserted at
        // apply time, after validation.
        if (tx.created_collections.contains(serial)) continue;
        var stmt = try tx.db.prepareCached("SELECT 1 FROM collections WHERE serial = ?;");
        defer stmt.reset();
        try stmt.bindInt(1, @intCast(serial));
        if (try stmt.step() != .row) {
            return Conflict{
                .kind = .collection_conflict,
                .serial = serial,
                .expected_edition = 1,
                .found_edition = 0,
            };
        }
    }
    return null;
}

/// Validate fine-grained entry dependencies: each recorded
/// (collection, key) must still map to the same member serial.
pub fn validateEntryReadSet(tx: *Transaction, conn: sqlite.Conn) Error!?Conflict {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.entry_read_set.iterator();
    while (it.next()) |entry| {
        const kb = entry.key_ptr.*;
        if (kb.len < 8) return error.CorruptionDetected;
        const coll_serial = std.mem.readInt(u64, kb[0..8], .little);
        const key = kb[8..];
        const expected = entry.value_ptr.*;

        const found: u64 = blk: {
            var stmt = try tx.db.prepareCached(
                "SELECT member_serial FROM collection_entries WHERE collection_serial = ? AND key = ? ORDER BY member_serial LIMIT 1;",
            );
            defer stmt.reset();
            try stmt.bindInt(1, @intCast(coll_serial));
            try stmt.bindBlob(2, key);
            break :blk if (try stmt.step() == .row)
                @as(u64, @intCast(@max(stmt.columnInt(0), 0)))
            else
                0;
        };
        if (found != expected) {
            tx.db.event_log.log("entry_conflict", "coll={d} expected={d} found={d}", .{ coll_serial, expected, found });
            return Conflict{
                .kind = .entry_conflict,
                .serial = coll_serial,
                .expected_edition = expected,
                .found_edition = found,
            };
        }
    }
    return null;
}

/// Validate recorded edge-version dependencies (inverse reads).
pub fn validateEdgeReadSet(tx: *Transaction, conn: sqlite.Conn) Error!?Conflict {
    _ = conn; // statements resolve through the db-level cache
    var stmt = try tx.db.prepareCached("SELECT version FROM ref_edge_versions WHERE serial = ?;");
    defer stmt.reset();
    var it = tx.edge_read_set.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        const expected = entry.value_ptr.*;
        stmt.reset();
        try stmt.bindInt(1, @intCast(serial));
        const found: u64 = if (try stmt.step() == .row)
            @intCast(@max(stmt.columnInt(0), 0))
        else
            0;
        if (found != expected) {
            return Conflict{
                .kind = .reference_conflict,
                .serial = serial,
                .expected_edition = expected,
                .found_edition = found,
            };
        }
    }
    return null;
}

/// Validate class-extent dependencies (`allInstances` reads): the
/// live-instance version of each scanned class must be unchanged since
/// the read. `Conflict.serial` carries the class id.
pub fn validateClassReadSet(tx: *Transaction, conn: sqlite.Conn) Error!?Conflict {
    _ = conn; // statements resolve through the db-level cache
    var stmt = try tx.db.prepareCached("SELECT version FROM class_instance_versions WHERE class_id = ?;");
    defer stmt.reset();
    var it = tx.class_read_set.iterator();
    while (it.next()) |entry| {
        const class_id = entry.key_ptr.*;
        const expected = entry.value_ptr.*;
        stmt.reset();
        try stmt.bindInt(1, @intCast(class_id));
        const found: u64 = if (try stmt.step() == .row)
            @intCast(@max(stmt.columnInt(0), 0))
        else
            0;
        if (found != expected) {
            tx.db.event_log.log("instance_conflict", "class={d} expected={d} found={d}", .{ class_id, expected, found });
            return Conflict{
                .kind = .instance_conflict,
                .serial = class_id,
                .expected_edition = expected,
                .found_edition = found,
            };
        }
    }
    return null;
}

/// Bump the class-extent version of every class whose live-instance set
/// this commit changes: the class of each staged creation, and the class
/// of each deleted object that exists committed (read on the WRITER
/// connection inside the open write transaction — planner discipline,
/// AGENTS rule 3). Ancestors are bumped too, so a base-typed extent scan
/// conflicts when a subclass instance appears or disappears. Runs inside
/// the storage transaction; the token value is the new commit sequence,
/// mirroring `ref_edge_versions`.
pub fn bumpClassExtentVersions(tx: *Transaction, new_seq: u64) Error!void {
    const a = tx.arena();
    var classes: std.AutoHashMapUnmanaged(u64, void) = .empty;

    {
        var it = tx.created.iterator();
        while (it.next()) |e| {
            try classes.put(a, e.value_ptr.class_id, {});
        }
    }
    {
        var stmt = try tx.db.prepareCached("SELECT class_id FROM objects WHERE serial = ?;");
        defer stmt.reset();
        var it = tx.deleted.iterator();
        while (it.next()) |e| {
            const serial = e.key_ptr.*;
            stmt.reset();
            try stmt.bindInt(1, @intCast(serial));
            if (try stmt.step() == .row) {
                try classes.put(a, @intCast(@max(stmt.columnInt(0), 0)), {});
            }
        }
    }

    var bump = try tx.db.prepareCached(
        "INSERT INTO class_instance_versions(class_id, version) VALUES(?, ?) ON CONFLICT(class_id) DO UPDATE SET version = excluded.version;",
    );
    defer bump.reset();
    var it = classes.iterator();
    while (it.next()) |e| {
        var class_id = e.key_ptr.*;
        var hops: usize = 0;
        while (hops < 256) : (hops += 1) {
            bump.reset();
            try bump.bindInt(1, @intCast(class_id));
            try bump.bindInt(2, @intCast(new_seq));
            _ = try bump.step();
            tx.db.event_log.log("class_extent_bump", "class={d} version={d}", .{ class_id, new_seq });
            // Roots store parent id 0 in the registry; stop there.
            const parent = tx.db.registry.parentClassIdOf(class_id) orelse break;
            if (parent == 0) break;
            class_id = parent;
        }
    }
}

/// Validate that every reference in final staged payloads resolves to a
/// live object (committed, or created in this transaction, and not
/// deleted): no dangling references may commit. Incoming committed
/// edges (static or dynamic) pointing at deleted targets from objects
/// that themselves survive are dangling too.
pub fn validateReferences(tx: *Transaction, conn: sqlite.Conn) Error!void {
    _ = conn; // statements resolve through the db-level cache
    const a = tx.arena();

    {
        var dit = tx.deleted.iterator();
        while (dit.next()) |d| {
            const target = d.key_ptr.*;
            var est = try tx.db.prepareCached(
                "SELECT from_serial FROM reference_edges WHERE to_serial = ?;",
            );
            defer est.reset();
            try est.bindInt(1, @intCast(target));
            while (try est.step() == .row) {
                const from: u64 = @intCast(@max(est.columnInt(0), 0));
                if (tx.deleted.contains(from)) continue;
                // A staged referrer's FINAL payload decides: if the
                // planner (or the application) already cleared or moved
                // the reference, the edge is rewritten at apply time.
                if (tx.created.get(from) orelse tx.updated.get(from)) |staged| {
                    var still_points = false;
                    for (try staging.stagedEdgesOf(tx, staged)) |edge| {
                        if (edge.to_serial == target) still_points = true;
                    }
                    for (try staging.dynamicRefEdges(tx, staged)) |edge| {
                        if (edge.to_serial == target) still_points = true;
                    }
                    if (!still_points) continue;
                }
                tx.db.event_log.log("invalid_reference", "from={d} target={d} committed=1", .{ from, target });
                return error.InvalidReference;
            }
        }
    }
    var checked: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for ([_]*std.AutoHashMapUnmanaged(u64, StagedObject){ &tx.created, &tx.updated }) |map| {
        var it = map.iterator();
        while (it.next()) |e| {
            var edges: std.ArrayList(registry_mod.Edge) = .empty;
            for (try staging.stagedEdgesOf(tx, e.value_ptr.*)) |edge| {
                try edges.append(a, edge);
            }
            for (try staging.dynamicRefEdges(tx, e.value_ptr.*)) |edge| {
                try edges.append(a, edge);
            }
            for (edges.items) |edge| {
                const target = edge.to_serial;
                if (tx.deleted.contains(target)) {
                    tx.db.event_log.log("invalid_reference", "from={d} target={d} deleted=1", .{ e.key_ptr.*, target });
                    return error.InvalidReference;
                }
                if (tx.created.contains(target)) continue;
                if (checked.contains(target)) continue;
                try checked.put(a, target, {});
                var stmt = try tx.db.prepareCached("SELECT 1 FROM objects WHERE serial = ?;");
                defer stmt.reset();
                try stmt.bindInt(1, @intCast(target));
                if (try stmt.step() != .row) {
                    tx.db.event_log.log("invalid_reference", "from={d} target={d}", .{ e.key_ptr.*, target });
                    return error.InvalidReference;
                }
            }
        }
    }
}

/// Recompute outgoing reference edges for created/updated objects, drop
/// edges of deleted objects, and bump the edge-version token of every
/// affected target. Returns the relationship ids touched (arena-owned),
/// used for one-to-one uniqueness validation.
pub fn applyReferenceEdges(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error![]u32 {
    const a = tx.arena();
    var affected: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var touched_rels: std.ArrayList(u32) = .empty;

    for ([_]*std.AutoHashMapUnmanaged(u64, StagedObject){ &tx.created, &tx.updated }) |map| {
        var it = map.iterator();
        while (it.next()) |e| {
            const serial = e.key_ptr.*;
            try dropOutgoingEdges(tx, conn, serial, &affected);
            // Static (vtable) edges need a registered class; dynamic
            // descriptor-backed references apply regardless.
            var all_edges: std.ArrayList(registry_mod.Edge) = .empty;
            if (tx.db.registry.classFor(e.value_ptr.*.class_id) != null) {
                for (try staging.stagedEdgesOf(tx, e.value_ptr.*)) |edge| {
                    try all_edges.append(a, edge);
                }
            }
            for (try staging.dynamicRefEdges(tx, e.value_ptr.*)) |edge| {
                try all_edges.append(a, edge);
            }
            for (all_edges.items) |edge| {
                var ins = try tx.db.prepareCached(
                    "INSERT OR REPLACE INTO reference_edges(from_serial, property_id, to_serial, relationship_id) VALUES(?, ?, ?, ?);",
                );
                defer ins.reset();
                try ins.bindInt(1, @intCast(serial));
                try ins.bindInt(2, @intCast(edge.property_id));
                try ins.bindInt(3, @intCast(edge.to_serial));
                try ins.bindInt(4, @intCast(edge.relationship_id));
                _ = try ins.step();
                try affected.put(a, edge.to_serial, {});
                if (edge.relationship_id != 0) {
                    var known = false;
                    for (touched_rels.items) |rid| {
                        if (rid == edge.relationship_id) known = true;
                    }
                    if (!known) try touched_rels.append(a, edge.relationship_id);
                }
            }
        }
    }
    {
        var it = tx.deleted.iterator();
        while (it.next()) |e| {
            try dropOutgoingEdges(tx, conn, e.key_ptr.*, &affected);
        }
    }
    {
        var it = affected.iterator();
        while (it.next()) |e| {
            var bump = try tx.db.prepareCached(
                "INSERT INTO ref_edge_versions(serial, version) VALUES(?, ?) ON CONFLICT(serial) DO UPDATE SET version = excluded.version;",
            );
            defer bump.reset();
            try bump.bindInt(1, @intCast(e.key_ptr.*));
            try bump.bindInt(2, @intCast(new_seq));
            _ = try bump.step();
        }
    }
    return touched_rels.items;
}

/// Recompute member-key index rows for every staged object from its
/// FINAL payload (key + condition evaluated post-commit), and purge
/// rows of deleted members/owners. Runs inside the write transaction.
pub fn applyMemberKeyIndex(tx: *Transaction) Error!void {
    const a = tx.arena();
    var it = tx.created.iterator();
    while (it.next()) |e| {
        try reindexMember(tx, e.key_ptr.*, e.value_ptr.*);
    }
    var it2 = tx.updated.iterator();
    while (it2.next()) |e| {
        try reindexMember(tx, e.key_ptr.*, e.value_ptr.*);
    }
    var it3 = tx.deleted.iterator();
    while (it3.next()) |e| {
        const serial = e.key_ptr.*;
        {
            var del = try tx.db.prepareCached("DELETE FROM member_key_index WHERE member_serial = ?;");
            defer del.reset();
            try del.bindInt(1, @intCast(serial));
            _ = try del.step();
        }
        {
            var del2 = try tx.db.prepareCached("DELETE FROM member_key_index WHERE owner_serial = ?;");
            defer del2.reset();
            try del2.bindInt(1, @intCast(serial));
            _ = try del2.step();
        }
    }
    _ = a;
}

pub fn reindexMember(tx: *Transaction, serial: u64, staged: StagedObject) Error!void {
    const vt = tx.db.registry.classFor(staged.class_id) orelse return;
    const a = tx.arena();
    for (vt.rels) |rel| {
        if (rel.member_key_property_ids.len == 0) continue;
        {
            var del = try tx.db.prepareCached("DELETE FROM member_key_index WHERE relationship_id = ? AND member_serial = ?;");
            defer del.reset();
            try del.bindInt(1, @intCast(rel.id));
            try del.bindInt(2, @intCast(serial));
            _ = try del.step();
        }
        // Final state: does this member still reference an owner through
        // this relationship, and does its condition hold?
        var owner: ?u64 = null;
        for (try staging.stagedEdgesOf(tx, staged)) |edge| {
            if (edge.relationship_id == rel.id) owner = edge.to_serial;
        }
        if (owner == null) continue;
        if (rel.condition != null and !try staging.stagedConditionHolds(tx, staged, rel.condition.?)) continue;
        const key = (vt.key_of(staged.payload, rel.member_key_property_ids, a) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptionDetected,
        }) orelse continue;
        var ins = try tx.db.prepareCached(
            "INSERT OR REPLACE INTO member_key_index(relationship_id, owner_serial, key, member_serial) VALUES(?, ?, ?, ?);",
        );
        defer ins.reset();
        try ins.bindInt(1, @intCast(rel.id));
        try ins.bindInt(2, @intCast(owner.?));
        try ins.bindBlob(3, key);
        try ins.bindInt(4, @intCast(serial));
        _ = try ins.step();
    }
}

pub fn dropOutgoingEdges(
    tx: *Transaction,
    conn: sqlite.Conn,
    from_serial: u64,
    affected: *std.AutoHashMapUnmanaged(u64, void),
) Error!void {
    _ = conn; // statements resolve through the db-level cache
    const a = tx.arena();
    {
        var old = try tx.db.prepareCached("SELECT to_serial FROM reference_edges WHERE from_serial = ?;");
        defer old.reset();
        try old.bindInt(1, @intCast(from_serial));
        while (try old.step() == .row) {
            try affected.put(a, @intCast(@max(old.columnInt(0), 0)), {});
        }
    }
    {
        var del = try tx.db.prepareCached("DELETE FROM reference_edges WHERE from_serial = ?;");
        defer del.reset();
        try del.bindInt(1, @intCast(from_serial));
        _ = try del.step();
    }
}

/// Final-state uniqueness of member-key dictionaries: per owner, two
/// members may not share a key when the relationship declares a unique
/// member key. Uses the derived member-key index (one indexed GROUP BY
/// instead of re-decoding every member payload).
pub fn checkMemberKeyUniqueness(tx: *Transaction) Error!?Conflict {
    var touched: std.ArrayList(u32) = .empty;

    // Relationships whose index rows changed this commit: from staged
    // objects of classes with keyed rels.
    var itc = tx.created.iterator();
    while (itc.next()) |e| try collectKeyedRels(tx, e.value_ptr.*.class_id, &touched);
    var itu = tx.updated.iterator();
    while (itu.next()) |e| try collectKeyedRels(tx, e.value_ptr.*.class_id, &touched);

    for (touched.items) |rel_id| {
        const rel = tx.db.registry.relationship(rel_id) orelse continue;
        if (!rel.member_key_unique) continue;
        var dup = try tx.db.prepareCached(
            "SELECT owner_serial, key FROM member_key_index WHERE relationship_id = ? GROUP BY owner_serial, key HAVING count(*) > 1 LIMIT 1;",
        );
        defer dup.reset();
        try dup.bindInt(1, @intCast(rel_id));
        if (try dup.step() == .row) {
            const owner: u64 = @intCast(@max(dup.columnInt(0), 0));
            const key_bytes = dup.columnBlob(1);
            tx.db.event_log.log("member_key_violation", "rel={d} owner={d}", .{ rel_id, owner });
            return Conflict{
                .kind = .duplicate_key,
                .serial = owner,
                .expected_edition = rel_id,
                .found_edition = 0,
                .rel_id = rel_id,
                .owner_serial = owner,
                .key = try tx.arena().dupe(u8, key_bytes),
            };
        }
    }
    return null;
}

pub fn collectKeyedRels(tx: *Transaction, class_id: u64, out: *std.ArrayList(u32)) Error!void {
    const vt = tx.db.registry.classFor(class_id) orelse return;
    for (vt.rels) |rel| {
        if (rel.member_key_property_ids.len == 0) continue;
        var known = false;
        for (out.items) |rid| {
            if (rid == rel.id) known = true;
        }
        if (!known) try out.append(tx.arena(), rel.id);
    }
}

/// One-to-one relationships must hold at most one referencing object per
/// target in the final committed edge set.
pub fn checkOneToOneUniqueness(tx: *Transaction, conn: sqlite.Conn, touched_rels: []u32) Error!?Conflict {
    _ = conn; // statements resolve through the db-level cache
    for (touched_rels) |rel_id| {
        const rel = tx.db.registry.relationship(rel_id) orelse continue;
        if (rel.cardinality != .one_to_one) continue;
        var stmt = try tx.db.prepareCached(
            "SELECT to_serial FROM reference_edges WHERE relationship_id = ? GROUP BY to_serial HAVING count(*) > 1 LIMIT 1;",
        );
        defer stmt.reset();
        try stmt.bindInt(1, @intCast(rel_id));
        if (try stmt.step() == .row) {
            const to_serial: u64 = @intCast(@max(stmt.columnInt(0), 0));
            tx.db.event_log.log("unique_reference_violation", "rel={d} target={d}", .{ rel_id, to_serial });
            return Conflict{
                .kind = .duplicate_key,
                .serial = to_serial,
                .expected_edition = rel_id,
                .found_edition = 2,
                .rel_id = rel_id,
                .owner_serial = to_serial,
            };
        }
    }
    return null;
}

pub fn applyCollectionDeletes(tx: *Transaction, conn: sqlite.Conn) Error!void {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.deleted_collections.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        var e_stmt = try tx.db.prepareCached("DELETE FROM collection_entries WHERE collection_serial = ?;");
        defer e_stmt.reset();
        try e_stmt.bindInt(1, @intCast(serial));
        _ = try e_stmt.step();

        var m_stmt = try tx.db.prepareCached("DELETE FROM collection_membership WHERE collection_serial = ?;");
        defer m_stmt.reset();
        try m_stmt.bindInt(1, @intCast(serial));
        _ = try m_stmt.step();

        var c_stmt = try tx.db.prepareCached("DELETE FROM collections WHERE serial = ?;");
        defer c_stmt.reset();
        try c_stmt.bindInt(1, @intCast(serial));
        _ = try c_stmt.step();
    }
}

/// Final-state uniqueness validation for touched unique dictionaries
/// (a same-transaction key swap stays valid; T-15).
pub fn checkUniqueConstraints(tx: *Transaction, conn: sqlite.Conn) Error!?Conflict {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.collection_deltas.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        const d = entry.value_ptr.*;
        if (d.isEmpty()) continue;
        var meta_stmt = try tx.db.prepareCached("SELECT unique_keys, key_kind FROM collections WHERE serial = ?;");
        defer meta_stmt.reset();
        try meta_stmt.bindInt(1, @intCast(serial));
        if (try meta_stmt.step() != .row) continue;
        if (meta_stmt.columnInt(0) == 0) continue;
        if (meta_stmt.columnInt(1) == @backingInt(coll.KeyKind.set)) continue;

        var dup = try tx.db.prepareCached(
            "SELECT key FROM collection_entries WHERE collection_serial = ? GROUP BY key HAVING count(*) > 1 LIMIT 1;",
        );
        defer dup.reset();
        try dup.bindInt(1, @intCast(serial));
        if (try dup.step() == .row) {
            const key_bytes = dup.columnBlob(0);
            return Conflict{
                .kind = .duplicate_key,
                .serial = serial,
                .expected_edition = 0,
                .found_edition = 0,
                .key = try tx.arena().dupe(u8, key_bytes),
            };
        }
    }
    return null;
}

pub fn writeChangeBatch(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    const a = tx.arena();
    var changed: std.ArrayList(u8) = .empty;
    var deleted: std.ArrayList(u8) = .empty;
    var collections: std.ArrayList(u8) = .empty;

    var b8: [8]u8 = undefined;
    var it = tx.created.iterator();
    while (it.next()) |e| {
        std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
        try changed.appendSlice(a, &b8);
    }
    var it2 = tx.updated.iterator();
    while (it2.next()) |e| {
        std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
        try changed.appendSlice(a, &b8);
    }
    var it3 = tx.deleted.iterator();
    while (it3.next()) |e| {
        std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
        try deleted.appendSlice(a, &b8);
    }
    var it4 = tx.collection_deltas.iterator();
    while (it4.next()) |e| {
        if (e.value_ptr.*.isEmpty()) continue;
        std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
        try collections.appendSlice(a, &b8);
    }
    var it5 = tx.created_collections.iterator();
    while (it5.next()) |e| {
        std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
        try collections.appendSlice(a, &b8);
    }
    var it6 = tx.deleted_collections.iterator();
    while (it6.next()) |e| {
        std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
        try collections.appendSlice(a, &b8);
    }

    var stmt = try tx.db.prepareCached(
        "INSERT INTO change_batches(sequence, incarnation, schema_epoch, changed_serials, deleted_serials, changed_collections, roots_changed) VALUES(?, ?, ?, ?, ?, ?, ?);",
    );
    defer stmt.reset();
    try stmt.bindInt(1, @intCast(new_seq));
    try stmt.bindInt(2, @intCast(tx.db.incarnation));
    try stmt.bindInt(3, @intCast(tx.schema_epoch));
    try stmt.bindBlob(4, changed.items);
    try stmt.bindBlob(5, deleted.items);
    try stmt.bindBlob(6, collections.items);
    try stmt.bindInt(7, if (tx.root_writes.items.len > 0) 1 else 0);
    _ = try stmt.step();
}

/// Best-effort notification enqueue after the durable commit.
pub fn enqueueNotifications(tx: *Transaction, commit_seq: u64) void {
    const q = &tx.db.notifications;
    var it = tx.created.iterator();
    while (it.next()) |e| {
        q.enqueue(.{ .kind = .object_changed, .serial = e.key_ptr.*, .commit_sequence = commit_seq });
    }
    var it2 = tx.updated.iterator();
    while (it2.next()) |e| {
        q.enqueue(.{ .kind = .object_changed, .serial = e.key_ptr.*, .commit_sequence = commit_seq });
    }
    var it3 = tx.deleted.iterator();
    while (it3.next()) |e| {
        q.enqueue(.{ .kind = .object_deleted, .serial = e.key_ptr.*, .commit_sequence = commit_seq });
    }
    var it4 = tx.collection_deltas.iterator();
    while (it4.next()) |e| {
        if (e.value_ptr.*.isEmpty()) continue;
        q.enqueue(.{ .kind = .collection_changed, .serial = e.key_ptr.*, .commit_sequence = commit_seq });
    }
    if (tx.root_writes.items.len > 0) {
        q.enqueue(.{ .kind = .roots_changed, .commit_sequence = commit_seq });
    }
}

pub fn applyRoots(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    if (tx.root_writes.items.len == 0) return;
    for (tx.root_writes.items) |w| {
        if (w.member) |m| {
            var stmt = try tx.db.prepareCached(
                "INSERT OR REPLACE INTO roots(name, member_serial, class_id) VALUES(?, ?, ?);",
            );
            defer stmt.reset();
            try stmt.bindText(1, w.name);
            try stmt.bindInt(2, @intCast(m));
            try stmt.bindInt(3, @intCast(w.class_id));
            _ = try stmt.step();
        } else {
            var stmt = try tx.db.prepareCached("DELETE FROM roots WHERE name = ?;");
            defer stmt.reset();
            try stmt.bindText(1, w.name);
            _ = try stmt.step();
        }
    }
    var rev = try tx.db.prepareCached("UPDATE meta SET value = ? WHERE key = 'root_revision';");
    defer rev.reset();
    const rev_bytes = le64(new_seq);
    try rev.bindBlob(1, &rev_bytes);
    _ = try rev.step();
}

/// Canonical digest of the write set: mutations sorted by (serial, op),
/// hashed with SHA-256. Identical logical requests produce identical
/// digests; the same request key with a different digest is a caller bug.
pub fn computeDigest(tx: *Transaction) Error![32]u8 {
    const a = tx.arena();
    var muts: std.ArrayList(Mutation) = .empty;
    defer muts.deinit(a);

    var it_c = tx.created.iterator();
    while (it_c.next()) |e| {
        try muts.append(a, .{ .op = 1, .serial = e.key_ptr.*, .class_id = e.value_ptr.*.class_id, .payload = e.value_ptr.*.payload });
    }
    var it_u = tx.updated.iterator();
    while (it_u.next()) |e| {
        try muts.append(a, .{ .op = 2, .serial = e.key_ptr.*, .class_id = e.value_ptr.*.class_id, .payload = e.value_ptr.*.payload });
    }
    var it_d = tx.deleted.iterator();
    while (it_d.next()) |e| {
        try muts.append(a, .{ .op = 3, .serial = e.key_ptr.*, .class_id = 0, .payload = &.{} });
    }

    std.mem.sort(Mutation, muts.items, {}, struct {
        fn lt(_: void, x: Mutation, y: Mutation) bool {
            return x.serial < y.serial or (x.serial == y.serial and x.op < y.op);
        }
    }.lt);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var header: [1 + 8 + 8 + 4]u8 = undefined;
    for (muts.items) |m| {
        header[0] = m.op;
        std.mem.writeInt(u64, header[1..9], m.serial, .little);
        std.mem.writeInt(u64, header[9..17], m.class_id, .little);
        std.mem.writeInt(u32, header[17..21], @intCast(m.payload.len), .little);
        hasher.update(&header);
        hasher.update(m.payload);
    }

    // Collections: sorted by serial, ops encoded deterministically.
    var coll_serials: std.ArrayList(u64) = .empty;
    defer coll_serials.deinit(a);
    {
        var it = tx.collection_deltas.iterator();
        while (it.next()) |e| try coll_serials.append(a, e.key_ptr.*);
        var it2 = tx.created_collections.iterator();
        while (it2.next()) |e| try coll_serials.append(a, e2_key(e));
        var it3 = tx.deleted_collections.iterator();
        while (it3.next()) |e| try coll_serials.append(a, e.key_ptr.*);
    }
    std.mem.sort(u64, coll_serials.items, {}, std.sort.asc(u64));
    var coll_header: [1 + 8 + 8]u8 = undefined;
    var ki: usize = 0;
    while (ki < coll_serials.items.len) : (ki += 1) {
        const cs = coll_serials.items[ki];
        const deleted_here = tx.deleted_collections.contains(cs);
        coll_header[0] = if (deleted_here) 7 else 6;
        std.mem.writeInt(u64, coll_header[1..9], cs, .little);
        std.mem.writeInt(u64, coll_header[9..17], if (tx.created_collections.contains(cs)) 1 else 0, .little);
        hasher.update(&coll_header);
        if (deleted_here) continue;
        if (tx.collection_deltas.get(cs)) |d| {
            // sequence overlays hash the FINAL entry list (same
            // idempotency coverage as the op log — two transactions
            // producing the same final state digest identically)
            if (d.overlay_active) {
                var ocount: [8]u8 = undefined;
                std.mem.writeInt(u64, &ocount, d.overlay.items.len, .little);
                hasher.update(&ocount);
                for (d.overlay.items) |e| {
                    hasher.update(&[1]u8{1});
                    hashEntry(&hasher, e.key, e.member);
                }
                continue;
            }
            var count: [8]u8 = undefined;
            std.mem.writeInt(u64, &count, d.ops.items.len, .little);
            hasher.update(&count);
            for (d.ops.items) |op| {
                switch (op) {
                    .add => |ad| {
                        hasher.update(&[1]u8{1});
                        hashEntry(&hasher, ad.key, ad.member);
                    },
                    .remove => |r| {
                        hasher.update(&[1]u8{0});
                        hashEntry(&hasher, r.key, r.member orelse std.math.maxInt(u64));
                    },
                }
            }
        }
    }

    // Roots: sorted by name.
    var roots: std.ArrayList(RootWrite) = .empty;
    defer roots.deinit(a);
    try roots.appendSlice(a, tx.root_writes.items);
    std.mem.sort(RootWrite, roots.items, {}, rootWriteLess);
    var rh: [1 + 4]u8 = undefined;
    for (roots.items) |w| {
        rh[0] = 8;
        std.mem.writeInt(u32, rh[1..5], @intCast(w.name.len), .little);
        hasher.update(&rh);
        hasher.update(w.name);
        var rm: [8 + 8]u8 = undefined;
        std.mem.writeInt(u64, rm[0..8], w.member orelse std.math.maxInt(u64), .little);
        std.mem.writeInt(u64, rm[8..16], w.class_id, .little);
        hasher.update(&rm);
    }

    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub fn e2_key(e: anytype) u64 {
    return e.key_ptr.*;
}

pub fn hashEntry(hasher: *std.crypto.hash.sha2.Sha256, key: []const u8, member: u64) void {
    var h: [4 + 8]u8 = undefined;
    std.mem.writeInt(u32, h[0..4], @intCast(key.len), .little);
    std.mem.writeInt(u64, h[4..12], member, .little);
    hasher.update(&h);
    hasher.update(key);
}

pub fn lookupOutcomeConn(conn: sqlite.Conn, key: RequestKey) Error!?database.CommitOutcomeRecord {
    var stmt = try conn.prepare(
        "SELECT commit_sequence, request_digest FROM commit_outcomes WHERE client_id = ? AND request_id = ?;",
    );
    defer stmt.finalize();
    try stmt.bindBlob(1, &key.client_id);
    try stmt.bindBlob(2, &key.request_id);
    if (try stmt.step() != .row) return null;
    const digest_blob = stmt.columnBlob(1);
    if (digest_blob.len != 32) return error.StorageError;
    var digest: [32]u8 = undefined;
    @memcpy(&digest, digest_blob);
    return .{
        .commit_sequence = @intCast(@max(stmt.columnInt(0), 0)),
        .request_digest = digest,
    };
}

pub fn rootWriteLess(_: void, x: RootWrite, y: RootWrite) bool {
    return std.mem.order(u8, x.name, y.name) == .lt;
}

pub fn le64(v: u64) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    return b;
}
