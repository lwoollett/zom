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
const commit = @import("commit.zig");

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
pub fn planDeletions(tx: *Transaction) Error!void {
    const a = tx.arena();
    // Spec "Resource controls": cascade size is a per-transaction
    // limit (`Limits.max_cascade`), not a compile-time constant.
    const CASCADE_LIMIT: u64 = tx.limits.max_cascade;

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
                try referrers.append(a, .{ .from = from, .rel_id = @intCast(std.math.clamp(stmt.columnInt(1), 0, std.math.maxInt(u32))) });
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
                            try tx.deleted_classes.put(a, r.from, slot.class_id);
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
                            if (found) |f| {
                                try tx.deleted_classes.put(a, r.from, f.class_id);
                                try staging.discardOwnedCollections(tx, r.from, f.class_id, f.payload);
                            }
                        }
                        _ = tx.updated.remove(r.from);
                        try tx.deleted.put(a, r.from, {});
                        try queue.append(a, r.from);
                        tx.db.event_log.log("cascade_delete", "parent={d} child={d}", .{ d, r.from });
                        // Fault injection (T-26): fail after the cascade
                        // expansion staged its deletions; the enclosing
                        // commit's errdefer must roll the whole plan back.
                        if (tx.db.takeFault(.during_plan)) {
                            return commit.injectedFault(tx);
                        }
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
        const raw_payload = (vt2.null_edge(vt2, r.payload, edge.property_id, a) catch |err| switch (err) {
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
        // Fault injection: fail AFTER a nullify has staged state — the
        // enclosing commit's errdefer must roll the whole plan back
        // cleanly (spec T-26: fail allocation during planning).
        if (tx.db.takeFault(.during_plan)) {
            return commit.injectedFault(tx);
        }
        return;
    }
}

pub fn nullEdgeInStaged(tx: *Transaction, slot: *StagedObject, to_serial: u64) Error!void {
    const a = tx.arena();
    const vt = tx.db.registry.classFor(slot.class_id) orelse return;
    for (try staging.stagedEdgesOf(tx, slot.*)) |edge| {
        if (edge.to_serial != to_serial) continue;
        const raw_payload = (vt.null_edge(vt, slot.payload, edge.property_id, a) catch |err| switch (err) {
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
            if (std.c.getenv("ZOM_DEBUG_MK") != null) {
                var m2 = try tx.db.prepareCached(
                    "SELECT member_serial FROM member_key_index WHERE relationship_id = ? AND owner_serial = ? AND key = ?;",
                );
                defer m2.reset();
                try m2.bindInt(1, @intCast(rel_id));
                try m2.bindInt(2, @intCast(owner));
                try m2.bindBlob(3, key_bytes);
                std.debug.print("[mk-dup rel={d} owner={d} key={x}:", .{ rel_id, owner, key_bytes });
                while (try m2.step() == .row) {
                    std.debug.print(" {d}", .{@max(m2.columnInt(0), 0)});
                }
                std.debug.print("]\n", .{});
            }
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
