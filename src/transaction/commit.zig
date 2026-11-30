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
    if (db.takeFault(.before_apply)) {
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
    if (db.takeFault(.before_backend_commit)) {
        return injectedFault(
            tx,
        );
    }

    // Durable commit (WAL + synchronous=FULL).
    try db.writer.exec("COMMIT;");
    durable_committed = true;

    db.commit_seq = new_seq;
    db.diag.commits += 1;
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
    if (db.takeFault(.after_backend_commit)) {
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

pub fn rollbackConflict(tx: *Transaction, c: Conflict) Error!CommitResult {
    try tx.db.writer.exec("ROLLBACK;");
    tx.abort();
    tx.db.diag.conflicts[@intFromEnum(c.kind)] += 1;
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

// ---------------------------------------------------------------------------
// Phase-split re-exports (callers keep `commit.<fn>`)
// ---------------------------------------------------------------------------
pub const applyCreated = @import("commit_apply.zig").applyCreated;
pub const applyUpdated = @import("commit_apply.zig").applyUpdated;
pub const applyDeleted = @import("commit_apply.zig").applyDeleted;
pub const validateOwnedCollections = @import("commit_apply.zig").validateOwnedCollections;
pub const injectedFault = @import("commit_apply.zig").injectedFault;
pub const applyCollectionCreates = @import("commit_apply.zig").applyCollectionCreates;
pub const applyCollectionDeltas = @import("commit_apply.zig").applyCollectionDeltas;
pub const propagateMemberDeletes = @import("commit_apply.zig").propagateMemberDeletes;
pub const applyOwnedCollections = @import("commit_apply.zig").applyOwnedCollections;
pub const applyReferenceEdges = @import("commit_apply.zig").applyReferenceEdges;
pub const applyMemberKeyIndex = @import("commit_apply.zig").applyMemberKeyIndex;
pub const reindexMember = @import("commit_apply.zig").reindexMember;
pub const dropOutgoingEdges = @import("commit_apply.zig").dropOutgoingEdges;
pub const applyCollectionDeletes = @import("commit_validate.zig").applyCollectionDeletes;
pub const writeChangeBatch = @import("commit_apply.zig").writeChangeBatch;
pub const enqueueNotifications = @import("commit_apply.zig").enqueueNotifications;
pub const applyRoots = @import("commit_apply.zig").applyRoots;
pub const planDeletions = @import("commit_validate.zig").planDeletions;
pub const nullIncomingEdge = @import("commit_validate.zig").nullIncomingEdge;
pub const nullEdgeInStaged = @import("commit_validate.zig").nullEdgeInStaged;
pub const validateDeltaCollections = @import("commit_validate.zig").validateDeltaCollections;
pub const validateEntryReadSet = @import("commit_validate.zig").validateEntryReadSet;
pub const validateEdgeReadSet = @import("commit_validate.zig").validateEdgeReadSet;
pub const validateClassReadSet = @import("commit_validate.zig").validateClassReadSet;
pub const bumpClassExtentVersions = @import("commit_apply.zig").bumpClassExtentVersions;
pub const validateReferences = @import("commit_apply.zig").validateReferences;
pub const checkMemberKeyUniqueness = @import("commit_validate.zig").checkMemberKeyUniqueness;
pub const collectKeyedRels = @import("commit_validate.zig").collectKeyedRels;
pub const checkOneToOneUniqueness = @import("commit_validate.zig").checkOneToOneUniqueness;
pub const checkUniqueConstraints = @import("commit_validate.zig").checkUniqueConstraints;
pub const computeDigest = @import("commit_digest.zig").computeDigest;
pub const hashEntry = @import("commit_digest.zig").hashEntry;
pub const rootWriteLess = @import("commit_digest.zig").rootWriteLess;
pub const le64 = @import("commit_digest.zig").le64;
