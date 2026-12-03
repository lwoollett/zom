//! Reachability analyzer (spec.md "Garbage collection": "A future
//! reachability tool MAY identify candidates, but deletion remains a
//! separate policy decision").
//!
//! READ-ONLY — this tool never deletes anything. It computes the set of
//! objects LIVE from the application's navigation graph and reports the
//! rest as deletion candidates, partitioned into live objects and owned
//! collections. Deletion stays a separate, explicit policy decision
//! (spec non-goal: no automatic persistent garbage collection).
//!
//! Liveness rules (each edge is a path application code can walk):
//! - Seeds: every named root, plus every FROZEN object (spec "Advanced
//!   cache policies" — immutable objects reject mutation, so a deletion
//!   policy must never propose them), plus optional extra-root class
//!   extents (base-typed; subclass instances included, the allInstances
//!   rule).
//! - CASCADE ownership flows OWNER -> CHILD (reference edges are stored
//!   child -> owner; the reachability walk reverses them).
//! - Collection membership flows COLLECTION -> MEMBER (setIter/dictIter/
//!   seqIter navigate it).
//! - Owned collections flow OWNER -> COLLECTION through the owner's
//!   PAYLOAD slots (the certifier's direction-2 shape — payload-derived,
//!   so a slot cleared without the collection dying shows up as a
//!   detached candidate instead of silently looking reached).
//! - RESTRICT references flow REFERRER -> TARGET: the inverse is
//!   application-navigable AND deleting the target is rejected while
//!   the referrer lives, so a restrict-referenced object can never be a
//!   candidate. Nullify references lend no liveness (the target can die
//!   and the referrer is cleared).
//!
//! Like certify(), this runs on the WRITER connection under the database
//! mutex — a whole-database diagnostic snapshot, not a transactional
//! read.

const std = @import("std");
const registry_mod = @import("../model/registry.zig");

pub const Report = struct {
    alloc: std.mem.Allocator,
    /// Live objects with no path from any seed, ascending serial order.
    unreachable_objects: []u64,
    /// Owned collections (S4.1) with no path — UNREACHED but their OWNER
    /// is also unreached: they die together with the orphan.
    unreachable_collections_under_orphans: []u64,
    /// Owned collections whose owner IS reached but the collection is
    /// not (a payload slot cleared without the collection dying — a
    /// certifier-visible anomaly; still only reported, never repaired).
    detached_collections: []u64,
    roots_considered: usize = 0,
    frozen_considered: usize = 0,
    objects_total: u64 = 0,
    collections_total: u64 = 0,
    /// Edges walked (loaded, before policy filtering).
    edges_walked: u64 = 0,

    /// No candidates anywhere (convenience, mirrors the certifier's
    /// Report.ok).
    pub fn ok(self: *const Report) bool {
        return self.unreachable_objects.len == 0 and
            self.unreachable_collections_under_orphans.len == 0 and
            self.detached_collections.len == 0;
    }

    pub fn deinit(self: *Report) void {
        self.alloc.free(self.unreachable_objects);
        self.alloc.free(self.unreachable_collections_under_orphans);
        self.alloc.free(self.detached_collections);
    }
};

pub const Options = struct {
    /// Also treat objects of these class ids as roots (application
    /// extension points the root directory doesn't name — e.g. singleton
    /// lookups by extent scan). Subclass instances included.
    extra_root_class_ids: []const u64 = &.{},
};

const codec = @import("../model/codec.zig");

const AdjEdge = struct { to: u64 };

/// Append one adjacency edge (owner -> owned / collection -> member /
/// referrer -> target).
fn pushAdj(
    adj: *std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(AdjEdge)),
    arena: std.mem.Allocator,
    from: u64,
    to: u64,
) !void {
    const gop = try adj.getOrPut(arena, from);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    try gop.value_ptr.append(arena, .{ .to = to });
}

pub fn analyze(db: anytype, alloc: std.mem.Allocator, opts: Options) !Report {
    // All internal structures allocate from this arena; the report
    // slices are copied out with `alloc` at the end.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    db.mutex.lock();
    defer db.mutex.unlock();
    const conn = db.writer;

    // ---- seeds: named roots ------------------------------------------------
    var seeds: std.ArrayListUnmanaged(u64) = .empty;
    var roots_considered: usize = 0;
    {
        var stmt = try conn.prepare("SELECT member_serial FROM roots;");
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            try seeds.append(a, @intCast(@max(stmt.columnInt(0), 0)));
            roots_considered += 1;
        }
    }

    // ---- seeds: frozen objects (deletion policies must skip them) ----------
    var frozen_considered: usize = 0;
    {
        var stmt = try conn.prepare("SELECT serial FROM objects WHERE (flags & 1) != 0;");
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            try seeds.append(a, @intCast(@max(stmt.columnInt(0), 0)));
            frozen_considered += 1;
        }
    }

    // ---- seeds: extra-root class extents (own classes + subclasses) --------
    for (opts.extra_root_class_ids) |cid| {
        var stmt = try conn.prepare("SELECT serial FROM objects WHERE class_id = ?;");
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(cid));
        while (try stmt.step() == .row) {
            try seeds.append(a, @intCast(@max(stmt.columnInt(0), 0)));
        }
        // Subclass instances share the base-typed extent (registry
        // descendants — the allInstances rule).
        for (try db.registry.descendantsOf(cid, a)) |sid| {
            var sstmt = try conn.prepare("SELECT serial FROM objects WHERE class_id = ?;");
            defer sstmt.finalize();
            try sstmt.bindInt(1, @intCast(sid));
            while (try sstmt.step() == .row) {
                try seeds.append(a, @intCast(@max(sstmt.columnInt(0), 0)));
            }
        }
    }

    // ---- totals (report statistics) -----------------------------------------
    var objects_total: u64 = 0;
    {
        var stmt = try conn.prepare("SELECT count(*) FROM objects;");
        defer stmt.finalize();
        _ = try stmt.step();
        objects_total = @intCast(@max(stmt.columnInt(0), 0));
    }
    var collections_total: u64 = 0;
    {
        var stmt = try conn.prepare("SELECT count(*) FROM collections;");
        defer stmt.finalize();
        _ = try stmt.step();
        collections_total = @intCast(@max(stmt.columnInt(0), 0));
    }

    // ---- adjacency: one forward pass per edge family -------------------------
    // Per-relationship policies resolved once from the registry. The
    // relationship_id-0 dynamic-peer edges are NEVER cascade (descriptor
    // peer references are nullify-shaped: unowned) and never restrict
    // (they are unowned optional peers) — skipped entirely.
    var cascade_rels: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var restrict_rels: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (db.registry.relationships()) |rel| {
        switch (rel.policy) {
            .cascade => try cascade_rels.put(a, rel.id, {}),
            .restrict => try restrict_rels.put(a, rel.id, {}),
            .nullify => {},
        }
    }

    var adj: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(AdjEdge)) = .empty;
    var edges_walked: u64 = 0;

    // Reference edges.
    {
        var stmt = try conn.prepare(
            "SELECT from_serial, to_serial, relationship_id FROM reference_edges;",
        );
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            const child: u64 = @intCast(@max(stmt.columnInt(0), 0));
            const target: u64 = @intCast(@max(stmt.columnInt(1), 0));
            const rel_id: u32 = @intCast(std.math.clamp(stmt.columnInt(2), 0, std.math.maxInt(u32)));
            edges_walked += 1;
            if (cascade_rels.contains(rel_id)) {
                // Stored child -> owner; liveness flows owner -> child.
                try pushAdj(&adj, a, target, child);
            } else if (restrict_rels.contains(rel_id)) {
                // Deleting the TARGET is rejected while the referrer
                // lives: a target with any live referrer can never be a
                // deletion candidate. Liveness flows referrer -> target
                // (the stored direction) — the referrer being alive
                // keeps the target alive.
                try pushAdj(&adj, a, child, target);
            }
        }
    }

    // Collection membership: collection -> member.
    {
        var stmt = try conn.prepare(
            "SELECT collection_serial, member_serial FROM collection_entries;",
        );
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            const coll: u64 = @intCast(@max(stmt.columnInt(0), 0));
            const member: u64 = @intCast(@max(stmt.columnInt(1), 0));
            edges_walked += 1;
            try pushAdj(&adj, a, coll, member);
        }
    }

    // Owned collections: owner payload slots -> collection serial
    // (payload-derived, the certifier's direction-2 shape).
    {
        var stmt = try conn.prepare("SELECT serial, class_id, payload FROM objects;");
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            const owner: u64 = @intCast(@max(stmt.columnInt(0), 0));
            const vt = db.registry.classFor(@intCast(@max(stmt.columnInt(1), 0))) orelse continue;
            if (vt.collection_props.len == 0) continue;
            const payload = stmt.columnBlob(2);
            // SQLite column slices die on the next step() — the reads
            // below complete before any step in THIS loop, and
            // readProperty copies nothing: acceptable because push()
            // consumes only the u64 serial decoded from the view.
            for (vt.collection_props) |cp| {
                const view = (codec.readProperty(payload, cp.property_id) catch continue) orelse continue;
                if (view.tag != .reference or view.value.len != 24) continue;
                const coll = std.mem.readInt(u64, view.value[16..24], .little);
                edges_walked += 1;
                try pushAdj(&adj, a, owner, coll);
            }
        }
    }

    // ---- BFS ------------------------------------------------------------------
    var reached: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var queue: std.ArrayListUnmanaged(u64) = .empty;
    for (seeds.items) |s| {
        // Deduplicate seeds (a frozen object may also be a root).
        const gop = try reached.getOrPut(a, s);
        if (!gop.found_existing) try queue.append(a, s);
    }
    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        const cur = queue.items[qi];
        const outs = adj.get(cur) orelse continue;
        for (outs.items) |e| {
            const gop = try reached.getOrPut(a, e.to);
            if (!gop.found_existing) try queue.append(a, e.to);
        }
    }

    // ---- candidates: unreached objects -----------------------------------------
    var un_objects: std.ArrayListUnmanaged(u64) = .empty;
    {
        var stmt = try conn.prepare("SELECT serial FROM objects;");
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            const serial: u64 = @intCast(@max(stmt.columnInt(0), 0));
            if (!reached.contains(serial)) try un_objects.append(a, serial);
        }
    }
    std.mem.sort(u64, un_objects.items, {}, std.sort.asc(u64));

    // ---- candidates: owned collections ------------------------------------------
    // Split by the OWNER's liveness: under an orphan (dies with it) vs
    // detached from a reached owner (slot cleared without death).
    var under_orphans: std.ArrayListUnmanaged(u64) = .empty;
    var detached: std.ArrayListUnmanaged(u64) = .empty;
    {
        var stmt = try conn.prepare(
            "SELECT serial, owner_serial FROM collections WHERE owner_serial != 0;",
        );
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            const serial: u64 = @intCast(@max(stmt.columnInt(0), 0));
            const owner: u64 = @intCast(@max(stmt.columnInt(1), 0));
            if (reached.contains(serial)) continue;
            if (reached.contains(owner)) {
                try detached.append(a, serial);
            } else {
                try under_orphans.append(a, serial);
            }
        }
    }
    std.mem.sort(u64, under_orphans.items, {}, std.sort.asc(u64));
    std.mem.sort(u64, detached.items, {}, std.sort.asc(u64));

    // Report slices out of the CALLER's allocator (the arena dies).
    return .{
        .alloc = alloc,
        .unreachable_objects = try alloc.dupe(u64, un_objects.items),
        .unreachable_collections_under_orphans = try alloc.dupe(u64, under_orphans.items),
        .detached_collections = try alloc.dupe(u64, detached.items),
        .roots_considered = roots_considered,
        .frozen_considered = frozen_considered,
        .objects_total = objects_total,
        .collections_total = collections_total,
        .edges_walked = edges_walked,
    };
}
