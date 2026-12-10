//! Operator-facing repair mode ("Repairs" MUST-list).
//!
//! The logical certifier (`certifier.zig`) is the read-only DEFAULT. This
//! module is the explicitly-authorised repair flow built on top of it:
//!
//! 1. Explicit authority — `Options.authorized` MUST be true for both
//!    planning and applying; anything else is `error.RepairNotAuthorized`
//!    and an `repair_rejected` audit event.
//! 2. A repair plan — `planRepairs` scans the same invariants as the
//!    certifier and produces typed `Action`s against DERIVED state plus
//!    `Refusal`s for problems that would require guessing about
//!    AUTHORITATIVE state (payloads, collection entries, business keys).
//! 3. Authoritative vs derived: authoritative = `objects.payload`,
//!    `collection_entries`, registered classes; derived = `reference_edges`
//!    (payload-implied edges; multi-member dynamic references are
//!    EDGE-authoritative and never deleted), `collection_membership`
//!    (iff-invariant), `member_key_index` (recomputed from payloads),
//!    `collections.owner_serial/owner_property_id` (from owner payloads).
//! 4. Backup or waiver — `applyRepairs` runs `Database.backupTo` first,
//!    or demands `Options.waiver`.
//! 5. Transactional apply — one BEGIN IMMEDIATE..COMMIT on the writer
//!    under the database mutex; any error rolls the whole plan back.
//! 6. Audit entries — `repair_plan` / `repair_apply` in the event log.
//! 7. Re-run relevant checks — the returned `Outcome` carries a fresh
//!    full `certify()` report; leftover `Refusal`s surface there.

const std = @import("std");
const sqlite = @import("../storage/sqlite.zig");
const registry_mod = @import("../model/registry.zig");
const codec = @import("../model/codec.zig");
const certifier = @import("certifier.zig");
const database = @import("../runtime/database.zig");
const Database = database.Database;

pub const Error = database.Error ||
    error{ RepairNotAuthorized, RepairWaiverRequired };

/// One planned mutation of derived state. Every variant is fully
/// determined by authoritative data — nothing here guesses.
pub const Action = union(enum) {
    /// Recompute collection_membership for one collection from its
    /// collection_entries (the iff-invariant, both directions).
    rebuild_membership: u64,
    /// Recompute the member_key_index rows of (relationship, member) from
    /// the member's committed payload and the stored edges.
    rebuild_member_key: struct { relationship_id: u32, member_serial: u64 },
    /// Insert a payload-implied edge missing from the inventory.
    insert_edge: Edge,
    /// Delete a stored edge no authoritative payload implies (never
    /// emitted for multi-member dynamic references).
    delete_edge: Edge,
    /// Clear owner columns whose owner payload no longer justifies them.
    clear_collection_owner: u64,
    /// Fix owner columns that disagree with the owner's payload value.
    set_collection_owner: struct { collection_serial: u64, owner_serial: u64, property_id: u32 },
};

pub const Edge = struct {
    from_serial: u64,
    property_id: u32,
    relationship_id: u32,
    to_serial: u64,
};

/// A detected problem that repair REFUSES to touch because the fix would
/// require guessing about authoritative business data. Reported, never
/// mutated (spec: "Ambiguous business data MUST NOT be repaired").
pub const Refusal = struct {
    kind: certifier.ProblemKind,
    serial: u64,
    detail: []const u8 = "",
};

pub const Plan = struct {
    alloc: std.mem.Allocator,
    actions: []const Action,
    refusals: []const Refusal,

    pub fn deinit(self: Plan) void {
        for (self.refusals) |r| {
            if (r.detail.len > 0) self.alloc.free(r.detail);
        }
        self.alloc.free(self.actions);
        self.alloc.free(self.refusals);
    }
};

pub const Options = struct {
    /// Explicit authority gate (Repairs MUST 1). False in every
    /// default construction — repair mode never runs by accident.
    authorized: bool = false,
    /// Consistent pre-repair backup destination (Repairs MUST 4).
    /// Takes priority over `waiver`.
    backup_path: ?[]const u8 = null,
    /// Explicit waiver when no backup is wanted (Repairs MUST 4).
    waiver: bool = false,
};

pub const Outcome = struct {
    alloc: std.mem.Allocator,
    applied: usize,
    /// Fresh full certifier run over the repaired database. Leftover
    /// problems are the refused, authoritative-side issues.
    report: certifier.Report,

    pub fn deinit(self: *Outcome) void {
        self.report.deinit();
    }
};

/// Build the repair plan (read-only). Requires explicit authority.
pub fn planRepairs(db: *Database, alloc: std.mem.Allocator, opts: Options) Error!Plan {
    if (!opts.authorized) {
        db.event_log.log("repair_rejected", "reason=unauthorized", .{});
        return error.RepairNotAuthorized;
    }

    db.mutex.lock();
    defer db.mutex.unlock();
    const conn = db.writer;

    var actions: std.ArrayList(Action) = .empty;
    errdefer actions.deinit(alloc);
    var refusals: std.ArrayList(Refusal) = .empty;
    errdefer refusals.deinit(alloc);

    // --- Objects: authoritative payloads. Decode problems and class
    // mismatches are refusals; healthy payloads drive edge planning.
    var implied: std.ArrayList(Edge) = .empty;
    defer implied.deinit(alloc);
    {
        var stmt = try conn.prepare("SELECT serial, class_id, layout_version, payload FROM objects;");
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            const serial: u64 = @intCast(@max(stmt.columnInt(0), 0));
            const class_id: u64 = @intCast(@max(stmt.columnInt(1), 0));
            const layout: u32 = @intCast(std.math.clamp(stmt.columnInt(2), 0, std.math.maxInt(u32)));
            const payload = stmt.columnBlob(3);

            const vt = db.registry.classFor(class_id) orelse {
                try refusals.append(alloc, .{ .kind = .unregistered_class, .serial = serial });
                continue;
            };
            if (vt.layout_version != layout) {
                try refusals.append(alloc, .{ .kind = .layout_mismatch, .serial = serial });
                continue;
            }
            const scratch = db.certifier_scratch.allocator();
            const edges = vt.edges_of(vt, payload, scratch) catch blk: {
                try refusals.append(alloc, .{ .kind = .decode_failed, .serial = serial });
                break :blk &[_]registry_mod.Edge{};
            };
            for (edges) |e| {
                try implied.append(alloc, .{
                    .from_serial = serial,
                    .property_id = e.property_id,
                    .relationship_id = e.relationship_id,
                    .to_serial = e.to_serial,
                });
            }
            for (try certifier.dynamicExpectedEdges(db, class_id, payload, scratch)) |e| {
                try implied.append(alloc, .{
                    .from_serial = serial,
                    .property_id = e.property_id,
                    .relationship_id = e.relationship_id,
                    .to_serial = e.to_serial,
                });
            }
        }
    }

    // --- Edge plan: missing payload-implied edges are inserted; stored
    // edges nothing implies are deleted — EXCEPT edges of multi-member
    // dynamic references, whose membership is edge-authoritative.
    {
        for (implied.items) |e| {
            var found = try conn.prepare(
                "SELECT 1 FROM reference_edges WHERE from_serial = ? AND property_id = ? AND to_serial = ? AND (relationship_id = ? OR relationship_id = 0);",
            );
            defer found.finalize();
            try found.bindInt(1, @intCast(e.from_serial));
            try found.bindInt(2, @intCast(e.property_id));
            try found.bindInt(3, @intCast(e.to_serial));
            try found.bindInt(4, @intCast(e.relationship_id));
            if (try found.step() != .row) {
                try actions.append(alloc, .{ .insert_edge = e });
            }
        }
        var estmt = try conn.prepare(
            "SELECT from_serial, property_id, to_serial, relationship_id FROM reference_edges;",
        );
        defer estmt.finalize();
        while (try estmt.step() == .row) {
            const from: u64 = @intCast(@max(estmt.columnInt(0), 0));
            const prop: u32 = @intCast(std.math.clamp(estmt.columnInt(1), 0, std.math.maxInt(u32)));
            const to: u64 = @intCast(@max(estmt.columnInt(2), 0));
            const rel_id: u32 = @intCast(std.math.clamp(estmt.columnInt(3), 0, std.math.maxInt(u32)));

            // Dangling targets are authoritative-side facts: refuse.
            {
                var tobj = try conn.prepare("SELECT 1 FROM objects WHERE serial = ?;");
                defer tobj.finalize();
                try tobj.bindInt(1, @intCast(to));
                if (try tobj.step() != .row) {
                    try refusals.append(alloc, .{ .kind = .dangling_reference, .serial = from });
                    continue;
                }
            }
            // Multi-member dynamic reference: edge-authoritative, never
            // deleted (matches the certifier's skip).
            if (rel_id == 0) {
                var fobj = try conn.prepare("SELECT class_id FROM objects WHERE serial = ?;");
                defer fobj.finalize();
                try fobj.bindInt(1, @intCast(from));
                if (try fobj.step() == .row) {
                    const fc: u64 = @intCast(@max(fobj.columnInt(0), 0));
                    if (db.registry.dynamicPropertyFor(fc, prop)) |dp| {
                        if (dp.multi) continue;
                    }
                }
            }
            var found = false;
            for (implied.items) |e| {
                if (e.from_serial == from and e.to_serial == to and
                    e.relationship_id == rel_id and e.property_id == prop) found = true;
            }
            if (!found) {
                try actions.append(alloc, .{ .delete_edge = .{
                    .from_serial = from,
                    .property_id = prop,
                    .relationship_id = rel_id,
                    .to_serial = to,
                } });
            }
        }
    }

    // --- Collections: membership iff-invariant rebuilds, plus key
    // well-formedness / unique-dictionary refusals.
    {
        var cstmt = try conn.prepare("SELECT serial, key_kind, unique_keys FROM collections;");
        defer cstmt.finalize();
        while (try cstmt.step() == .row) {
            const cserial: u64 = @intCast(@max(cstmt.columnInt(0), 0));
            const kind_raw = cstmt.columnInt(1);
            const unique = cstmt.columnInt(2) != 0;
            const key_size: ?usize = switch (kind_raw) {
                0, 3 => null,
                1, 2, 4 => 8,
                else => {
                    try refusals.append(alloc, .{ .kind = .malformed_collection_key, .serial = cserial });
                    continue;
                },
            };
            if (key_size) |ks| {
                var este = try conn.prepare("SELECT key FROM collection_entries WHERE collection_serial = ?;");
                defer este.finalize();
                try este.bindInt(1, @intCast(cserial));
                var bad_key = false;
                while (try este.step() == .row) {
                    if (este.columnBlob(0).len != ks) bad_key = true;
                }
                if (bad_key) {
                    try refusals.append(alloc, .{ .kind = .malformed_collection_key, .serial = cserial });
                    continue;
                }
            }
            if (unique and kind_raw != 0) {
                var dup = try conn.prepare(
                    \\SELECT count(*) FROM collection_entries e1 WHERE e1.collection_serial = ? AND EXISTS (
                    \\  SELECT 1 FROM collection_entries e2
                    \\  WHERE e2.collection_serial = e1.collection_serial AND e2.key = e1.key
                    \\  AND e2.member_serial != e1.member_serial
                    \\);
                );
                defer dup.finalize();
                try dup.bindInt(1, @intCast(cserial));
                _ = try dup.step();
                if (dup.columnInt(0) != 0) {
                    try refusals.append(alloc, .{ .kind = .duplicate_unique_key, .serial = cserial });
                    continue;
                }
            }
            // Membership iff-invariant, both directions (same shape as
            // the certifier). Any violation → one rebuild action.
            var bad = try conn.prepare(
                \\SELECT count(*) FROM collection_membership m WHERE m.collection_serial = ? AND NOT EXISTS (
                \\  SELECT 1 FROM collection_entries e
                \\  WHERE e.collection_serial = m.collection_serial AND e.member_serial = m.member_serial
                \\);
            );
            defer bad.finalize();
            try bad.bindInt(1, @intCast(cserial));
            _ = try bad.step();
            var violations = bad.columnInt(0);
            var bad2 = try conn.prepare(
                \\SELECT count(*) FROM collection_entries e WHERE e.collection_serial = ? AND NOT EXISTS (
                \\  SELECT 1 FROM collection_membership m
                \\  WHERE m.collection_serial = e.collection_serial AND m.member_serial = e.member_serial
                \\);
            );
            defer bad2.finalize();
            try bad2.bindInt(1, @intCast(cserial));
            _ = try bad2.step();
            violations += bad2.columnInt(0);
            if (violations != 0) {
                try actions.append(alloc, .{ .rebuild_membership = cserial });
            }
        }
    }

    // --- Member-key index: stale rows and missing rows both become
    // per-(relationship, member) rebuild actions (recomputation from the
    // member's committed payload mirrors commit-time reindexMember).
    {
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(alloc);
        // Direction 1: stored rows reproducible from payloads?
        var istmt = try conn.prepare(
            "SELECT relationship_id, member_serial, key FROM member_key_index;",
        );
        defer istmt.finalize();
        while (try istmt.step() == .row) {
            const rel_id: u32 = @intCast(std.math.clamp(istmt.columnInt(0), 0, std.math.maxInt(u32)));
            const member: u64 = @intCast(@max(istmt.columnInt(1), 0));
            // columnBlob slices die on the next step() — copy the key
            // before calling memberKeyRowIsStale (which steps).
            var key_buf: [512]u8 = undefined;
            const stored_key = istmt.columnBlob(2);
            if (stored_key.len > key_buf.len) {
                try refusals.append(alloc, .{ .kind = .member_key_index_mismatch, .serial = member });
                continue;
            }
            @memcpy(key_buf[0..stored_key.len], stored_key);
            const bad = memberKeyRowIsStale(db, conn, rel_id, member, key_buf[0..stored_key.len]) catch true;
            if (bad) {
                const fp = member * 1_000_003 + rel_id;
                if (!seen.contains(fp)) {
                    try seen.put(alloc, fp, {});
                    try actions.append(alloc, .{ .rebuild_member_key = .{
                        .relationship_id = rel_id,
                        .member_serial = member,
                    } });
                }
            }
        }
        // Direction 2: every qualifying edge of a keyed rel indexed?
        for (db.registry.relationships()) |rel| {
            if (rel.member_key_property_ids.len == 0) continue;
            var estmt = try conn.prepare(
                "SELECT from_serial FROM reference_edges WHERE relationship_id = ?;",
            );
            defer estmt.finalize();
            try estmt.bindInt(1, @intCast(rel.id));
            while (try estmt.step() == .row) {
                const member: u64 = @intCast(@max(estmt.columnInt(0), 0));
                var kst = try conn.prepare(
                    "SELECT 1 FROM member_key_index WHERE relationship_id = ? AND member_serial = ?;",
                );
                defer kst.finalize();
                try kst.bindInt(1, @intCast(rel.id));
                try kst.bindInt(2, @intCast(member));
                if (try kst.step() != .row) {
                    const fp = member * 1_000_003 + rel.id;
                    if (!seen.contains(fp)) {
                        try seen.put(alloc, fp, {});
                        try actions.append(alloc, .{ .rebuild_member_key = .{
                            .relationship_id = rel.id,
                            .member_serial = member,
                        } });
                    }
                }
            }
        }
    }

    // --- Owned collections (S4.1): owner columns are derived from owner
    // payloads. Mismatched rows are cleared or corrected; a payload value
    // pointing at a nonexistent collections row is a refusal (the row's
    // entries are authoritative and cannot be conjured).
    {
        var stmt = try conn.prepare(
            "SELECT serial, owner_serial, owner_property_id FROM collections WHERE owner_serial != 0;",
        );
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            const cserial: u64 = @intCast(@max(stmt.columnInt(0), 0));
            const owner: u64 = @intCast(@max(stmt.columnInt(1), 0));
            const prop: u32 = @intCast(std.math.clamp(stmt.columnInt(2), 0, std.math.maxInt(u32)));
            var justified = false;
            var ostmt = try conn.prepare("SELECT class_id, payload FROM objects WHERE serial = ?;");
            defer ostmt.finalize();
            try ostmt.bindInt(1, @intCast(owner));
            if (try ostmt.step() == .row) {
                const oc: u64 = @intCast(@max(ostmt.columnInt(0), 0));
                if (db.registry.classFor(oc)) |vt| {
                    const view = (codec.readProperty(ostmt.columnBlob(1), prop) catch null);
                    if (view != null and view.?.tag == .reference and view.?.value.len == 24) {
                        const vserial = std.mem.readInt(u64, view.?.value[16..24], .little);
                        if (vserial == cserial) {
                            for (vt.collection_props) |cp| {
                                if (cp.property_id == prop) justified = true;
                            }
                        }
                    }
                }
            }
            if (!justified) {
                try actions.append(alloc, .{ .clear_collection_owner = cserial });
            }
        }
        var stmt2 = try conn.prepare("SELECT serial, class_id, payload FROM objects;");
        defer stmt2.finalize();
        while (try stmt2.step() == .row) {
            const owner: u64 = @intCast(@max(stmt2.columnInt(0), 0));
            const vt = db.registry.classFor(@intCast(@max(stmt2.columnInt(1), 0))) orelse continue;
            for (vt.collection_props) |cp| {
                const view = (codec.readProperty(stmt2.columnBlob(2), cp.property_id) catch null) orelse continue;
                if (view.tag != .reference or view.value.len != 24) continue;
                const cserial = std.mem.readInt(u64, view.value[16..24], .little);
                var cstmt = try conn.prepare(
                    "SELECT owner_serial, owner_property_id FROM collections WHERE serial = ?;",
                );
                defer cstmt.finalize();
                try cstmt.bindInt(1, @intCast(cserial));
                if (try cstmt.step() != .row) {
                    try refusals.append(alloc, .{ .kind = .owned_collection_mismatch, .serial = cserial });
                    continue;
                }
                const got_owner: u64 = @intCast(@max(cstmt.columnInt(0), 0));
                const got_prop: u32 = @intCast(std.math.clamp(cstmt.columnInt(1), 0, std.math.maxInt(u32)));
                if (got_owner != owner or got_prop != cp.property_id) {
                    try actions.append(alloc, .{ .set_collection_owner = .{
                        .collection_serial = cserial,
                        .owner_serial = owner,
                        .property_id = cp.property_id,
                    } });
                }
            }
        }
    }

    // --- Ownership cycles: authoritative reference graph; refuse.
    try countOwnershipCycles(db, conn, alloc, &refusals);

    db.event_log.log("repair_plan", "actions={d} refusals={d}", .{ actions.items.len, refusals.items.len });
    return .{
        .alloc = alloc,
        .actions = try actions.toOwnedSlice(alloc),
        .refusals = try refusals.toOwnedSlice(alloc),
    };
}

/// Is the stored member_key_index row for (rel, member) stale — i.e. not
/// reproducible from the member's committed payload + stored edges?
/// Mirrors certifier direction 1 (key match, condition gate, edge exists).
fn memberKeyRowIsStale(
    db: *Database,
    conn: sqlite.Conn,
    rel_id: u32,
    member: u64,
    stored_key: []const u8,
) Error!bool {
    const rel = db.registry.relationship(rel_id) orelse return true;
    var fobj = try conn.prepare("SELECT class_id, payload FROM objects WHERE serial = ?;");
    defer fobj.finalize();
    try fobj.bindInt(1, @intCast(member));
    if (try fobj.step() != .row) return true;
    const vt = db.registry.classFor(@intCast(@max(fobj.columnInt(0), 0))) orelse return true;
    const scratch = db.certifier_scratch.allocator();
    const payload_key = (vt.key_of(vt, fobj.columnBlob(1), rel.member_key_property_ids, scratch) catch {
        return true;
    }) orelse return true;
    if (!std.mem.eql(u8, payload_key, stored_key)) return true;
    if (rel.condition) |cd| {
        const ckey = (vt.key_of(vt, fobj.columnBlob(1), &.{cd.property_id}, scratch) catch {
            return true;
        }) orelse return true;
        if (!std.mem.eql(u8, ckey, cd.expected_key)) return true;
    }
    var est = try conn.prepare(
        "SELECT 1 FROM reference_edges WHERE (relationship_id = ? OR (relationship_id = 0 AND property_id = ?)) AND from_serial = ? AND to_serial IN (SELECT owner_serial FROM member_key_index WHERE relationship_id = ? AND member_serial = ?);",
    );
    defer est.finalize();
    try est.bindInt(1, @intCast(rel_id));
    try est.bindInt(2, @intCast(rel_id));
    try est.bindInt(3, @intCast(member));
    try est.bindInt(4, @intCast(rel_id));
    try est.bindInt(5, @intCast(member));
    return (try est.step()) != .row;
}

fn countOwnershipCycles(
    db: *Database,
    conn: sqlite.Conn,
    alloc: std.mem.Allocator,
    refusals: *std.ArrayList(Refusal),
) Error!void {
    var rels = try conn.prepare("SELECT DISTINCT relationship_id FROM reference_edges;");
    defer rels.finalize();
    var cascade_rels: std.ArrayList(u32) = .empty;
    defer cascade_rels.deinit(db.certifier_scratch.allocator());
    while (try rels.step() == .row) {
        const rel_id: u32 = @intCast(std.math.clamp(rels.columnInt(0), 0, std.math.maxInt(u32)));
        if (db.registry.relationship(rel_id)) |rel| {
            if (rel.policy == .cascade) try cascade_rels.append(db.certifier_scratch.allocator(), rel_id);
        }
    }
    for (cascade_rels.items) |rel_id| {
        var kids = try conn.prepare(
            "SELECT from_serial, to_serial FROM reference_edges WHERE relationship_id = ?;",
        );
        defer kids.finalize();
        try kids.bindInt(1, @intCast(rel_id));
        var owner_of: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        defer owner_of.deinit(db.certifier_scratch.allocator());
        while (try kids.step() == .row) {
            try owner_of.put(
                db.certifier_scratch.allocator(),
                @intCast(@max(kids.columnInt(0), 0)),
                @intCast(@max(kids.columnInt(1), 0)),
            );
        }
        var it = owner_of.iterator();
        while (it.next()) |e| {
            var current = e.key_ptr.*;
            var hops: u32 = 0;
            while (owner_of.get(current)) |owner| {
                if (owner == e.key_ptr.*) {
                    try refusals.append(alloc, .{ .kind = .ownership_cycle, .serial = e.key_ptr.* });
                    break;
                }
                current = owner;
                hops += 1;
                if (hops > 100_000) break;
            }
        }
    }
}

/// Execute a plan (Repairs MUST 4-7): authority gate, backup or
/// waiver, one transactional apply, audit entries, then a fresh certifier
/// run returned in the outcome.
pub fn applyRepairs(
    db: *Database,
    alloc: std.mem.Allocator,
    plan: *const Plan,
    opts: Options,
) Error!Outcome {
    if (!opts.authorized) {
        db.event_log.log("repair_rejected", "reason=unauthorized", .{});
        return error.RepairNotAuthorized;
    }
    if (opts.backup_path) |dest| {
        // VACUUM INTO refuses when the destination file exists — the
        // SECOND repair apply on one database must still be able to
        // snapshot (a stale backup is replaced, not preserved: each
        // apply's backup captures the state IMMEDIATELY BEFORE that
        // apply). Remove the previous backup first, best-effort.
        try db.removeFileIfExists(dest);
        try db.backupTo(dest);
        db.event_log.log("repair_backup", "dest={s}", .{dest});
    } else if (!opts.waiver) {
        db.event_log.log("repair_rejected", "reason=waiver_required", .{});
        return error.RepairWaiverRequired;
    }

    {
        db.mutex.lock();
        defer db.mutex.unlock();
        try db.writer.exec("BEGIN IMMEDIATE;");
        var durable_committed = false;
        errdefer if (!durable_committed) {
            db.writer.exec("ROLLBACK;") catch {};
        };

        for (plan.actions) |action| {
            try applyAction(db, action);
        }

        try db.writer.exec("COMMIT;");
        durable_committed = true;
        db.event_log.log("repair_apply", "actions={d} refusals={d}", .{ plan.actions.len, plan.refusals.len });
    }

    const report = try db.certify(alloc);
    return .{ .alloc = alloc, .applied = plan.actions.len, .report = report };
}

fn applyAction(db: *Database, action: Action) database.Error!void {
    const conn = db.writer;
    switch (action) {
        .rebuild_membership => |cserial| {
            var del = try conn.prepare(
                "DELETE FROM collection_membership WHERE collection_serial = ?;",
            );
            defer del.finalize();
            try del.bindInt(1, @intCast(cserial));
            _ = try del.step();
            var ins = try conn.prepare(
                \\INSERT INTO collection_membership(member_serial, collection_serial)
                \\SELECT DISTINCT member_serial, collection_serial FROM collection_entries
                \\WHERE collection_serial = ?;
            );
            defer ins.finalize();
            try ins.bindInt(1, @intCast(cserial));
            _ = try ins.step();
            db.event_log.log("repair_membership_rebuilt", "collection={d}", .{cserial});
        },
        .rebuild_member_key => |r| {
            const rel = db.registry.relationship(r.relationship_id) orelse return;
            // Purge this member's rows for the relationship, then
            // re-insert from the committed payload + stored edges
            // (mirrors commit-time reindexMember, authoritative faces).
            var del = try conn.prepare(
                "DELETE FROM member_key_index WHERE relationship_id = ? AND member_serial = ?;",
            );
            defer del.finalize();
            try del.bindInt(1, @intCast(r.relationship_id));
            try del.bindInt(2, @intCast(r.member_serial));
            _ = try del.step();

            var fobj = try conn.prepare("SELECT class_id, payload FROM objects WHERE serial = ?;");
            defer fobj.finalize();
            try fobj.bindInt(1, @intCast(r.member_serial));
            if (try fobj.step() != .row) return;
            const vt = db.registry.classFor(@intCast(@max(fobj.columnInt(0), 0))) orelse return;
            const scratch = db.certifier_scratch.allocator();
            const key = (vt.key_of(vt, fobj.columnBlob(1), rel.member_key_property_ids, scratch) catch {
                return error.CorruptionDetected;
            }) orelse return;
            if (rel.condition) |cd| {
                const ckey = (vt.key_of(vt, fobj.columnBlob(1), &.{cd.property_id}, scratch) catch {
                    return error.CorruptionDetected;
                }) orelse return;
                if (!std.mem.eql(u8, ckey, cd.expected_key)) return;
            }
            var est = try conn.prepare(
                "SELECT to_serial FROM reference_edges WHERE (relationship_id = ? OR (relationship_id = 0 AND property_id = ?)) AND from_serial = ?;",
            );
            defer est.finalize();
            try est.bindInt(1, @intCast(r.relationship_id));
            try est.bindInt(2, @intCast(r.relationship_id));
            try est.bindInt(3, @intCast(r.member_serial));
            while (try est.step() == .row) {
                const owner: u64 = @intCast(@max(est.columnInt(0), 0));
                var ins = try conn.prepare(
                    "INSERT OR REPLACE INTO member_key_index(relationship_id, owner_serial, key, member_serial) VALUES(?, ?, ?, ?);",
                );
                defer ins.finalize();
                try ins.bindInt(1, @intCast(r.relationship_id));
                try ins.bindInt(2, @intCast(owner));
                try ins.bindBlob(3, key);
                try ins.bindInt(4, @intCast(r.member_serial));
                _ = try ins.step();
            }
            db.event_log.log("repair_member_key_rebuilt", "rel={d} member={d}", .{ r.relationship_id, r.member_serial });
        },
        .insert_edge => |e| {
            var ins = try conn.prepare(
                "INSERT OR REPLACE INTO reference_edges(from_serial, property_id, to_serial, relationship_id) VALUES(?, ?, ?, ?);",
            );
            defer ins.finalize();
            try ins.bindInt(1, @intCast(e.from_serial));
            try ins.bindInt(2, @intCast(e.property_id));
            try ins.bindInt(3, @intCast(e.to_serial));
            try ins.bindInt(4, @intCast(e.relationship_id));
            _ = try ins.step();
            db.event_log.log("repair_edge_inserted", "from={d} prop={d} to={d} rel={d}", .{ e.from_serial, e.property_id, e.to_serial, e.relationship_id });
        },
        .delete_edge => |e| {
            var del = try conn.prepare(
                "DELETE FROM reference_edges WHERE from_serial = ? AND property_id = ? AND to_serial = ? AND relationship_id = ?;",
            );
            defer del.finalize();
            try del.bindInt(1, @intCast(e.from_serial));
            try del.bindInt(2, @intCast(e.property_id));
            try del.bindInt(3, @intCast(e.to_serial));
            try del.bindInt(4, @intCast(e.relationship_id));
            _ = try del.step();
            db.event_log.log("repair_edge_deleted", "from={d} prop={d} to={d} rel={d}", .{ e.from_serial, e.property_id, e.to_serial, e.relationship_id });
        },
        .clear_collection_owner => |cserial| {
            var upd = try conn.prepare(
                "UPDATE collections SET owner_serial = 0, owner_property_id = 0 WHERE serial = ?;",
            );
            defer upd.finalize();
            try upd.bindInt(1, @intCast(cserial));
            _ = try upd.step();
            db.event_log.log("repair_owner_cleared", "collection={d}", .{cserial});
        },
        .set_collection_owner => |s| {
            var upd = try conn.prepare(
                "UPDATE collections SET owner_serial = ?, owner_property_id = ? WHERE serial = ?;",
            );
            defer upd.finalize();
            try upd.bindInt(1, @intCast(s.owner_serial));
            try upd.bindInt(2, @intCast(s.property_id));
            try upd.bindInt(3, @intCast(s.collection_serial));
            _ = try upd.step();
            db.event_log.log("repair_owner_set", "collection={d} owner={d} prop={d}", .{ s.collection_serial, s.owner_serial, s.property_id });
        },
    }
}

// ---- JSON face (the `zom-repair --json` emitters) --------------------------
//
// Machine-readable rendering of plan/apply results for the operator CLI
// and any scripting consumer. Keys mirror the wire record (protocol
// RepairActionTag) — a script dispatches on "action" alone. These are
// PURE formatting over the shared types: the CLI owns I/O and exit
// codes, the runtime owns the bytes.

/// JSON string literal with defensive escaping (the emitters never
/// assume an input is already a valid JSON string body).
pub fn jsonString(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(arena, "\\\""),
            '\\' => try out.appendSlice(arena, "\\\\"),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\t' => try out.appendSlice(arena, "\\t"),
            else => {
                if (ch < 0x20) {
                    const hex = try std.fmt.allocPrint(arena, "\\u{x:0>4}", .{ch});
                    try out.appendSlice(arena, hex);
                } else {
                    try out.append(arena, ch);
                }
            },
        }
    }
    try out.append(arena, '"');
    return out.items;
}

/// One action record as a flat JSON object: {"action": <tag>, ...fields}.
pub fn actionJson(arena: std.mem.Allocator, action: Action) ![]const u8 {
    return switch (action) {
        .rebuild_membership => |cs| try std.fmt.allocPrint(
            arena,
            "{{\"action\":\"rebuild_membership\",\"collection_serial\":{d}}}",
            .{cs},
        ),
        .rebuild_member_key => |mk| try std.fmt.allocPrint(
            arena,
            "{{\"action\":\"rebuild_member_key\",\"relationship_id\":{d},\"member_serial\":{d}}}",
            .{ mk.relationship_id, mk.member_serial },
        ),
        .insert_edge => |e| try std.fmt.allocPrint(
            arena,
            "{{\"action\":\"insert_edge\",\"from_serial\":{d},\"property_id\":{d},\"relationship_id\":{d},\"to_serial\":{d}}}",
            .{ e.from_serial, e.property_id, e.relationship_id, e.to_serial },
        ),
        .delete_edge => |e| try std.fmt.allocPrint(
            arena,
            "{{\"action\":\"delete_edge\",\"from_serial\":{d},\"property_id\":{d},\"relationship_id\":{d},\"to_serial\":{d}}}",
            .{ e.from_serial, e.property_id, e.relationship_id, e.to_serial },
        ),
        .clear_collection_owner => |cs| try std.fmt.allocPrint(
            arena,
            "{{\"action\":\"clear_collection_owner\",\"collection_serial\":{d}}}",
            .{cs},
        ),
        .set_collection_owner => |sc| try std.fmt.allocPrint(
            arena,
            "{{\"action\":\"set_collection_owner\",\"collection_serial\":{d},\"owner_serial\":{d},\"property_id\":{d}}}",
            .{ sc.collection_serial, sc.owner_serial, sc.property_id },
        ),
    };
}

/// One refusal record: {"kind":..., "serial":N, "detail":...}.
pub fn refusalJson(arena: std.mem.Allocator, r: Refusal) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"kind\":{s},\"serial\":{d},\"detail\":{s}}}", .{
        try jsonString(arena, @tagName(r.kind)),
        r.serial,
        try jsonString(arena, r.detail),
    });
}

/// plan --json: {"actions":[...],"refusals":[...]}
pub fn planJson(
    arena: std.mem.Allocator,
    actions: []const Action,
    refusals: []const Refusal,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"actions\":[");
    for (actions, 0..) |a, i| {
        if (i > 0) try out.append(arena, ',');
        try out.appendSlice(arena, try actionJson(arena, a));
    }
    try out.appendSlice(arena, "],\"refusals\":[");
    for (refusals, 0..) |r, i| {
        if (i > 0) try out.append(arena, ',');
        try out.appendSlice(arena, try refusalJson(arena, r));
    }
    try out.appendSlice(arena, "]}");
    return out.items;
}

/// apply --json: {"applied":N,"waiver_used":bool,"actions":[...],"problems":[...]}
pub fn outcomeJson(
    arena: std.mem.Allocator,
    applied: usize,
    waiver_used: bool,
    actions: []const Action,
    problems: []const Refusal,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{{\"applied\":{d},\"waiver_used\":{},\"actions\":[", .{
        applied, waiver_used,
    });
    for (actions, 0..) |a, i| {
        if (i > 0) try out.append(arena, ',');
        try out.appendSlice(arena, try actionJson(arena, a));
    }
    try out.appendSlice(arena, "],\"problems\":[");
    for (problems, 0..) |r, i| {
        if (i > 0) try out.append(arena, ',');
        try out.appendSlice(arena, try refusalJson(arena, r));
    }
    try out.appendSlice(arena, "]}");
    return out.items;
}
