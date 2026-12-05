//! Logical certifier (spec.md "Diagnostics and certification").
//!
//! Read-only consistency checks over the whole database: object decoding
//! and layout validity, reference-edge/payload agreement, reference target
//! existence and class compatibility, collection key well-formedness and
//! unique-dictionary constraints, membership-inventory invariants, and
//! ownership acyclicity. Problems are reported, never repaired (repair
//! mode is a separate, explicitly authorized operation).

const std = @import("std");
const sqlite = @import("../storage/sqlite.zig");
const registry_mod = @import("../model/registry.zig");
const coll = @import("../collection/collections.zig");

pub const ProblemKind = enum {
    decode_failed,
    layout_mismatch,
    unregistered_class,
    dangling_reference,
    reference_class_mismatch,
    edge_payload_mismatch,
    membership_inventory_mismatch,
    malformed_collection_key,
    duplicate_unique_key,
    ownership_cycle,
    member_key_index_mismatch,
    /// S4.1: collections owner columns and owner payloads disagree (one
    /// direction or the other).
    owned_collection_mismatch,
};

pub const Problem = struct {
    kind: ProblemKind,
    serial: u64 = 0,
    detail: []const u8 = "",
};

pub const Report = struct {
    alloc: std.mem.Allocator,
    checked_objects: u64 = 0,
    checked_edges: u64 = 0,
    checked_collections: u64 = 0,
    problems: []Problem,

    pub fn ok(self: *const Report) bool {
        return self.problems.len == 0;
    }

    pub fn deinit(self: *Report) void {
        for (self.problems) |p| {
            if (p.detail.len > 0) self.alloc.free(p.detail);
        }
        self.alloc.free(self.problems);
    }
};

/// Edges implied by descriptor-backed dynamic reference properties
/// (registry descriptors; independent of class registration). Shared
/// with the repair planner, which reproduces the same payload-implied
/// edge set the certifier checks against.
pub fn dynamicExpectedEdges(db: anytype, class_id: u64, payload: []const u8, alloc: std.mem.Allocator) ![]const registry_mod.Edge {
    var out: std.ArrayList(registry_mod.Edge) = .empty;
    for (db.registry.dynamicPropertiesOf(class_id)) |desc| {
        if (desc.kind != .reference) continue;
        const view = (try @import("../model/codec.zig").readProperty(payload, desc.property_id)) orelse continue;
        if (view.value.len != 24) continue;
        try out.append(alloc, .{
            .property_id = desc.property_id,
            .relationship_id = 0,
            .to_serial = std.mem.readInt(u64, view.value[16..24], .little),
        });
    }
    return out.items;
}

pub fn certify(db: anytype, alloc: std.mem.Allocator) !Report {
    var problems: std.ArrayList(Problem) = .empty;
    errdefer problems.deinit(alloc);

    db.mutex.lock();
    defer db.mutex.unlock();
    const conn = db.writer;

    // 1-2. Objects: decode + layout validity (registered classes).
    {
        var stmt = try conn.prepare("SELECT serial, class_id, layout_version, payload FROM objects;");
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            const serial: u64 = @intCast(@max(stmt.columnInt(0), 0));
            const class_id: u64 = @intCast(@max(stmt.columnInt(1), 0));
            const layout: u32 = @intCast(std.math.clamp(stmt.columnInt(2), 0, std.math.maxInt(u32)));
            const payload = stmt.columnBlob(3);
            db.certifier_counts.objects += 1;

            const vt = db.registry.classFor(class_id) orelse {
                try problems.append(alloc, .{ .kind = .unregistered_class, .serial = serial });
                continue;
            };
            if (vt.layout_version != layout) {
                try problems.append(alloc, .{ .kind = .layout_mismatch, .serial = serial });
                continue;
            }
            var expected: std.ArrayList(registry_mod.Edge) = .empty;
            for (vt.edges_of(vt, payload, db.certifier_scratch.allocator()) catch {
                try problems.append(alloc, .{ .kind = .decode_failed, .serial = serial });
                continue;
            }) |e| {
                try expected.append(db.certifier_scratch.allocator(), e);
            }
            for (try dynamicExpectedEdges(db, class_id, payload, db.certifier_scratch.allocator())) |e| {
                try expected.append(db.certifier_scratch.allocator(), e);
            }

            // Edge/payload agreement, missing direction: every edge the
            // payload implies must exist in the inventory (the extra-edge
            // direction is covered by the edge scan below).
            for (expected.items) |e| {
                // Dynamic-class edges are stored with
                // relationship_id 0 (keyed by property id) — the
                // (from, property, to) triple is the identity.
                var found_stmt = try conn.prepare(
                    "SELECT 1 FROM reference_edges WHERE from_serial = ? AND property_id = ? AND to_serial = ? AND (relationship_id = ? OR relationship_id = 0);",
                );
                defer found_stmt.finalize();
                try found_stmt.bindInt(1, @intCast(serial));
                try found_stmt.bindInt(2, @intCast(e.property_id));
                try found_stmt.bindInt(3, @intCast(e.to_serial));
                try found_stmt.bindInt(4, @intCast(e.relationship_id));
                if (try found_stmt.step() != .row) {
                    try problems.append(alloc, .{ .kind = .edge_payload_mismatch, .serial = serial });
                }
            }
        }
    }

    // 3-5. Reference edges: payload agreement, target existence + class.
    {
        var stmt = try conn.prepare(
            "SELECT from_serial, property_id, to_serial, relationship_id FROM reference_edges;",
        );
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            const from: u64 = @intCast(@max(stmt.columnInt(0), 0));
            const to: u64 = @intCast(@max(stmt.columnInt(2), 0));
            const rel_id: u32 = @intCast(std.math.clamp(stmt.columnInt(3), 0, std.math.maxInt(u32)));
            db.certifier_counts.edges += 1;

            const rel = db.registry.relationship(rel_id);
            // relationship_id 0 marks descriptor-backed dynamic references
            // (and undeclared static refs): no relationship descriptor, but
            // target existence and payload agreement still apply.
            const want_class: ?u64 = if (rel) |r| r.target_class_id else null;
            // Target existence and class compatibility.
            var tobj = try conn.prepare("SELECT class_id FROM objects WHERE serial = ?;");
            defer tobj.finalize();
            try tobj.bindInt(1, @intCast(to));
            if (try tobj.step() != .row) {
                try problems.append(alloc, .{ .kind = .dangling_reference, .serial = from });
                continue;
            }
            if (want_class) |wc| {
                const actual: u64 = @intCast(@max(tobj.columnInt(0), 0));
                // Inheritance: a ref may target the declared class OR any
                // subclass of it (spec.md "Inheritance").
                if (actual != wc and !db.registry.isSubclassOf(actual, wc)) {
                    try problems.append(alloc, .{ .kind = .reference_class_mismatch, .serial = from });
                }
            }
            // Payload agreement: the edge must be reproducible from payload.
            var fobj = try conn.prepare("SELECT class_id, payload FROM objects WHERE serial = ?;");
            defer fobj.finalize();
            try fobj.bindInt(1, @intCast(from));
            if (try fobj.step() != .row) {
                try problems.append(alloc, .{ .kind = .dangling_reference, .serial = from });
                continue;
            }
            const from_class_id: u64 = @intCast(@max(fobj.columnInt(0), 0));
            const vt = db.registry.classFor(from_class_id);
            var merged: std.ArrayList(registry_mod.Edge) = .empty;
            // MULTI-member dynamic references (dict-typed peers) are
            // EDGE-AUTHORITATIVE: membership lives in the inventory
            // (multi staging), so the payload implies nothing — skip
            // the payload-agreement check (dangling already covered).
            if (rel_id == 0) {
                const eprop: u32 = @intCast(std.math.clamp(stmt.columnInt(1), 0, std.math.maxInt(u32)));
                var multi = false;
                if (db.registry.dynamicPropertyFor(from_class_id, eprop)) |dp| {
                    multi = dp.multi;
                }
                if (std.c.getenv("ZOM_DEBUG_MK") != null and eprop == 1290866742) {
                    std.debug.print("[cert-multi from={d} cls={d} found={any} multi={any}]\n", .{ from, from_class_id, db.registry.dynamicPropertyFor(from_class_id, eprop) != null, multi });
                }
                if (multi) continue;
            }
            if (vt) |v| {
                for (v.edges_of(v, fobj.columnBlob(1), db.certifier_scratch.allocator()) catch {
                    try problems.append(alloc, .{ .kind = .decode_failed, .serial = from });
                    continue;
                }) |e| {
                    try merged.append(db.certifier_scratch.allocator(), e);
                }
            }
            for (try dynamicExpectedEdges(db, from_class_id, fobj.columnBlob(1), db.certifier_scratch.allocator())) |e| {
                try merged.append(db.certifier_scratch.allocator(), e);
            }
            var found = false;
            for (merged.items) |e| {
                if (e.to_serial == to and e.relationship_id == rel_id) found = true;
            }
            if (!found) {
                try problems.append(alloc, .{ .kind = .edge_payload_mismatch, .serial = from });
            }
        }
    }

    // 6-8. Collections: key well-formedness, unique dictionaries, and the
    // membership-inventory invariant.
    {
        var cstmt = try conn.prepare("SELECT serial, key_kind, unique_keys FROM collections;");
        defer cstmt.finalize();
        while (try cstmt.step() == .row) {
            const cserial: u64 = @intCast(@max(cstmt.columnInt(0), 0));
            const kind_raw = cstmt.columnInt(1);
            const unique = cstmt.columnInt(2) != 0;
            db.certifier_counts.collections += 1;
            const key_size: ?usize = switch (kind_raw) {
                0, 3 => null, // set / text
                // int_signed / int_unsigned / sequence (8-byte BE position)
                1, 2, 4 => 8,
                else => {
                    try problems.append(alloc, .{ .kind = .malformed_collection_key, .serial = cserial });
                    continue;
                },
            };

            var este = try conn.prepare(
                "SELECT key, member_serial FROM collection_entries WHERE collection_serial = ? ORDER BY key;",
            );
            defer este.finalize();
            try este.bindInt(1, @intCast(cserial));
            // `columnBlob` slices die on the next step() — buffer the
            // previous key instead of holding a dangling pointer.
            var last_key_buf: [coll.max_key_len]u8 = undefined;
            var last_key_len: usize = 0;
            var have_last = false;
            while (try este.step() == .row) {
                const key = este.columnBlob(0);
                if (key_size) |ks| {
                    if (key.len != ks) {
                        try problems.append(alloc, .{ .kind = .malformed_collection_key, .serial = cserial });
                    }
                }
                if (unique and kind_raw != 0) {
                    if (have_last and last_key_len == key.len and
                        std.mem.eql(u8, last_key_buf[0..last_key_len], key))
                    {
                        try problems.append(alloc, .{ .kind = .duplicate_unique_key, .serial = cserial });
                    }
                    if (key.len <= last_key_buf.len) {
                        @memcpy(last_key_buf[0..key.len], key);
                        last_key_len = key.len;
                        have_last = true;
                    }
                }
            }

            // Membership inventory: a row exists iff the member holds >=1
            // entry in that collection.
            var bad = try conn.prepare(
                \\SELECT count(*) FROM collection_membership m WHERE m.collection_serial = ? AND NOT EXISTS (
                \\  SELECT 1 FROM collection_entries e
                \\  WHERE e.collection_serial = m.collection_serial AND e.member_serial = m.member_serial
                \\);
            );
            defer bad.finalize();
            try bad.bindInt(1, @intCast(cserial));
            _ = try bad.step();
            if (bad.columnInt(0) != 0) {
                try problems.append(alloc, .{ .kind = .membership_inventory_mismatch, .serial = cserial });
            }
            var bad2 = try conn.prepare(
                \\SELECT count(*) FROM collection_entries e WHERE e.collection_serial = ? AND NOT EXISTS (
                \\  SELECT 1 FROM collection_membership m
                \\  WHERE m.collection_serial = e.collection_serial AND m.member_serial = e.member_serial
                \\);
            );
            defer bad2.finalize();
            try bad2.bindInt(1, @intCast(cserial));
            _ = try bad2.step();
            if (bad2.columnInt(0) != 0) {
                try problems.append(alloc, .{ .kind = .membership_inventory_mismatch, .serial = cserial });
            }
        }
    }

    // 8b. Owned collections (S4.1), BOTH directions: every collections
    // row with an owner must be pointed at by the owner's payload for
    // exactly that property, and every non-null collection-valued
    // property value must point at a row owned by exactly this
    // (owner, property).
    {
        const codec = @import("../model/codec.zig");
        // Direction 1: rows -> payloads.
        {
            var stmt = try conn.prepare(
                "SELECT serial, owner_serial, owner_property_id FROM collections WHERE owner_serial != 0;",
            );
            defer stmt.finalize();
            while (try stmt.step() == .row) {
                const cserial: u64 = @intCast(@max(stmt.columnInt(0), 0));
                const owner: u64 = @intCast(@max(stmt.columnInt(1), 0));
                const prop: u32 = @intCast(std.math.clamp(stmt.columnInt(2), 0, std.math.maxInt(u32)));
                var ostmt = try conn.prepare("SELECT class_id, payload FROM objects WHERE serial = ?;");
                defer ostmt.finalize();
                try ostmt.bindInt(1, @intCast(owner));
                if (try ostmt.step() != .row) {
                    try problems.append(alloc, .{ .kind = .owned_collection_mismatch, .serial = cserial });
                    continue;
                }
                const class_id: u64 = @intCast(@max(ostmt.columnInt(0), 0));
                const vt = db.registry.classFor(class_id) orelse continue;
                var matches = false;
                const view = (codec.readProperty(ostmt.columnBlob(1), prop) catch null);
                if (view != null and view.?.tag == .reference and view.?.value.len == 24) {
                    const vserial = std.mem.readInt(u64, view.?.value[16..24], .little);
                    if (vserial == cserial) matches = true;
                }
                // The property must ALSO be declared a collection prop of
                // the owner's class, and its value must read back.
                var found = false;
                for (vt.collection_props) |cp| {
                    if (cp.property_id != prop) continue;
                    found = true;
                    if (!matches) {
                        try problems.append(alloc, .{ .kind = .owned_collection_mismatch, .serial = cserial });
                    }
                }
                if (!found) {
                    try problems.append(alloc, .{ .kind = .owned_collection_mismatch, .serial = cserial });
                }
            }
        }
        // Direction 2: payloads -> rows.
        {
            var stmt = try conn.prepare("SELECT serial, class_id, payload FROM objects;");
            defer stmt.finalize();
            while (try stmt.step() == .row) {
                const owner: u64 = @intCast(@max(stmt.columnInt(0), 0));
                const vt = db.registry.classFor(@intCast(@max(stmt.columnInt(1), 0))) orelse continue;
                if (vt.collection_props.len == 0) continue;
                for (vt.collection_props) |cp| {
                    const view = (codec.readProperty(stmt.columnBlob(2), cp.property_id) catch null) orelse continue;
                    if (view.tag != .reference or view.value.len != 24) continue;
                    const cserial = std.mem.readInt(u64, view.value[16..24], .little);
                    var cstmt = try conn.prepare(
                        "SELECT count(*) FROM collections WHERE serial = ? AND owner_serial = ? AND owner_property_id = ?;",
                    );
                    defer cstmt.finalize();
                    try cstmt.bindInt(1, @intCast(cserial));
                    try cstmt.bindInt(2, @intCast(owner));
                    try cstmt.bindInt(3, @intCast(cp.property_id));
                    _ = try cstmt.step();
                    if (cstmt.columnInt(0) != 1) {
                        try problems.append(alloc, .{ .kind = .owned_collection_mismatch, .serial = cserial });
                    }
                }
            }
        }
    }

    // 9. Member-key index agreement, BOTH directions: every index row must
    // be reproducible from the member's authoritative payload (key matches,
    // edge exists, condition holds), and every edge of a keyed relationship
    // whose condition holds must have its index row.
    {
        // Direction 1: index rows reproducible from payloads.
        var istmt = try conn.prepare(
            "SELECT relationship_id, owner_serial, key, member_serial FROM member_key_index;",
        );
        defer istmt.finalize();
        while (try istmt.step() == .row) {
            const rel_id: u32 = @intCast(std.math.clamp(istmt.columnInt(0), 0, std.math.maxInt(u32)));
            const owner: u64 = @intCast(@max(istmt.columnInt(1), 0));
            const key = istmt.columnBlob(2);
            const member: u64 = @intCast(@max(istmt.columnInt(3), 0));

            const rel = db.registry.relationship(rel_id) orelse {
                try problems.append(alloc, .{ .kind = .member_key_index_mismatch, .serial = member });
                continue;
            };
            var fobj = try conn.prepare("SELECT class_id, payload FROM objects WHERE serial = ?;");
            defer fobj.finalize();
            try fobj.bindInt(1, @intCast(member));
            if (try fobj.step() != .row) {
                try problems.append(alloc, .{ .kind = .member_key_index_mismatch, .serial = member });
                continue;
            }
            const vt = db.registry.classFor(@intCast(@max(fobj.columnInt(0), 0))) orelse continue;
            const payload_key = (vt.key_of(vt, fobj.columnBlob(1), rel.member_key_property_ids, db.certifier_scratch.allocator()) catch |ke| {
                const detail = try std.fmt.allocPrint(alloc, "key_of error {any} rel={d}", .{ ke, rel_id });
                try problems.append(alloc, .{ .kind = .member_key_index_mismatch, .serial = member, .detail = detail });
                continue;
            }) orelse {
                const detail = try std.fmt.allocPrint(alloc, "key_of null rel={d} owner={d}", .{ rel_id, owner });
                try problems.append(alloc, .{ .kind = .member_key_index_mismatch, .serial = member, .detail = detail });
                continue;
            };
            if (!std.mem.eql(u8, payload_key, key)) {
                const detail = try std.fmt.allocPrint(alloc, "stored={x} derived={x} rel={d} owner={d}", .{ key, payload_key, rel_id, owner });
                try problems.append(alloc, .{ .kind = .member_key_index_mismatch, .serial = member, .detail = detail });
                continue;
            }
            // Dynamic-class edges are stored as relationship_id 0
            // keyed by PROPERTY id (which IS the relationship id in
            // the loader's convention).
            // Condition gate (AGENTS rule 7 — this is the "condition
            // holds" half of the direction-1 contract): a stored row
            // whose member's COMMITTED payload no longer satisfies the
            // relationship condition is stale — exactly the class of
            // divergence the restart-rebuild path once produced.
            if (rel.condition) |cd| {
                const ckey = (vt.key_of(vt, fobj.columnBlob(1), &.{cd.property_id}, db.certifier_scratch.allocator()) catch {
                    try problems.append(alloc, .{ .kind = .member_key_index_mismatch, .serial = member });
                    continue;
                }) orelse {
                    try problems.append(alloc, .{ .kind = .member_key_index_mismatch, .serial = member });
                    continue;
                };
                if (!std.mem.eql(u8, ckey, cd.expected_key)) {
                    const detail = try std.fmt.allocPrint(alloc, "condition false rel={d} owner={d} (stale index row)", .{ rel_id, owner });
                    try problems.append(alloc, .{ .kind = .member_key_index_mismatch, .serial = member, .detail = detail });
                    continue;
                }
            }
            var est = try conn.prepare(
                "SELECT 1 FROM reference_edges WHERE (relationship_id = ? OR (relationship_id = 0 AND property_id = ?)) AND from_serial = ? AND to_serial = ?;",
            );
            defer est.finalize();
            try est.bindInt(1, @intCast(rel_id));
            try est.bindInt(2, @intCast(rel_id));
            try est.bindInt(3, @intCast(member));
            try est.bindInt(4, @intCast(owner));
            if (try est.step() != .row) {
                const detail = try std.fmt.allocPrint(alloc, "edge missing rel={d} owner={d}", .{ rel_id, owner });
                try problems.append(alloc, .{ .kind = .member_key_index_mismatch, .serial = member, .detail = detail });
            }
        }

        // Direction 2: every conditioned edge of a keyed rel is indexed.
        for (db.registry.relationships()) |rel| {
            if (rel.member_key_property_ids.len == 0) continue;
            var estmt = try conn.prepare(
                "SELECT from_serial, to_serial, o.payload FROM reference_edges e JOIN objects o ON o.serial = e.from_serial WHERE e.relationship_id = ?;",
            );
            defer estmt.finalize();
            try estmt.bindInt(1, @intCast(rel.id));
            while (try estmt.step() == .row) {
                const member: u64 = @intCast(@max(estmt.columnInt(0), 0));
                const owner: u64 = @intCast(@max(estmt.columnInt(1), 0));
                const vt = db.registry.classFor(rel.source_class_id) orelse continue;
                if (rel.condition) |cd| {
                    const ck = (vt.key_of(vt, estmt.columnBlob(2), &.{cd.property_id}, db.certifier_scratch.allocator()) catch continue) orelse continue;
                    if (!std.mem.eql(u8, ck, cd.expected_key)) continue; // condition false: not indexed
                }
                var kst = try conn.prepare(
                    "SELECT 1 FROM member_key_index WHERE relationship_id = ? AND owner_serial = ? AND member_serial = ?;",
                );
                defer kst.finalize();
                try kst.bindInt(1, @intCast(rel.id));
                try kst.bindInt(2, @intCast(owner));
                try kst.bindInt(3, @intCast(member));
                if (try kst.step() != .row) {
                    try problems.append(alloc, .{ .kind = .member_key_index_mismatch, .serial = member });
                }
            }
        }
    }

    // 10. Ownership acyclicity: follow cascade edges from every child.
    {
        var rels = try conn.prepare(
            "SELECT DISTINCT relationship_id FROM reference_edges;",
        );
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
                        try problems.append(alloc, .{ .kind = .ownership_cycle, .serial = e.key_ptr.* });
                        break;
                    }
                    current = owner;
                    hops += 1;
                    if (hops > 100_000) break;
                }
            }
        }
    }

    return .{
        .alloc = alloc,
        .checked_objects = db.certifier_counts.objects,
        .checked_edges = db.certifier_counts.edges,
        .checked_collections = db.certifier_counts.collections,
        .problems = try problems.toOwnedSlice(alloc),
    };
}
