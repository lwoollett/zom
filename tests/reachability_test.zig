//! Reachability analysis (spec.md "Garbage collection": "A future
//! reachability tool MAY identify candidates, but deletion remains a
//! separate policy decision"). Read-only: computes the application
//! navigation graph from named roots + frozen objects over cascade
//! ownership (owner → child), collection membership (collection →
//! member), owned-collection payload slots (owner → collection), and
//! RESTRICT references (referrer → target — deleting the target is
//! rejected while the referrer lives, so a live referrer keeps its
//! target off the candidate list). The rest is reported as candidates.
//! No deletion, ever.
//!
//! Coverage:
//! - a fully-reachable graph reports nothing beyond the nullify-shadowed
//!   audit and the stray;
//! - restrict protects its TARGET from deletion (not the referrer):
//!   the referrer itself remains a candidate when nothing reaches it;
//! - cascade chains reach transitively (owner → child → grandchild);
//! - frozen objects are additive roots (a deletion policy must never
//!   propose them);
//! - root removal orphans the whole cascade chain; owned collections
//!   under unreachable owners report in the under-orphans bucket;
//! - extra-root class extents (base-typed, subclass instances
//!   included) extend the seed set;
//! - a payload slot cleared without the collection dying reports the
//!   collection in the detached bucket;
//! - the `reachability_scan` event lands in the event log;
//! - the tool NEVER deletes: post-scan every object still reads and
//!   certify stays green.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;
const SeqRef = zom.SeqRef;

// Class ids 50xxx are unique across the test tree.

/// The named root; owns Garages and Sheds via cascade.
const Shop = struct {
    pub const zom = .{
        .class_id = 50001,
        .layout_version = 1,
        .property_ids = .{ .name = 1 },
    };
    name: []const u8,
};

/// Cascade-owned by Shop; owns Tools via cascade (transitive chain).
const Garage = struct {
    pub const zom = .{
        .class_id = 50002,
        .layout_version = 1,
        .property_ids = .{ .bay = 1, .shop = 2 },
        .relationships = .{
            .shop = .{ .id = 5001, .cardinality = .one_to_many, .on_delete = .cascade },
        },
    };
    bay: i64,
    shop: Ref(Shop),
};

/// Cascade-owned by Garage.
const Tool = struct {
    pub const zom = .{
        .class_id = 50003,
        .layout_version = 1,
        .property_ids = .{ .label = 1, .garage = 2 },
        .relationships = .{
            .garage = .{ .id = 5002, .cardinality = .one_to_many, .on_delete = .cascade },
        },
    };
    label: []const u8,
    garage: Ref(Garage),
};

/// Linked to Shop by a RESTRICT reference: the policy direction is
/// TARGET-protective — deleting the SHOP is rejected while this ledger
/// exists. The reference itself lends the LEDGER no liveness (nothing
/// navigates to it and its deletion is unrestricted), so the analyzer
/// reports it as a candidate: the report describes what CAN be deleted,
/// and the ledger can.
const Ledger = struct {
    pub const zom = .{
        .class_id = 50004,
        .layout_version = 1,
        .property_ids = .{ .year = 1, .shop = 2 },
        .relationships = .{
            .shop = .{ .id = 5003, .cardinality = .one_to_one, .on_delete = .restrict },
        },
    };
    year: i64,
    shop: Ref(Shop),
};

/// NULLIFY-referenced Audit: the reference lends no liveness — when the
/// referrer dies the reference clears, so an unlinked audit is a
/// genuine candidate.
const Audit = struct {
    pub const zom = .{
        .class_id = 50005,
        .layout_version = 1,
        .property_ids = .{ .topic = 1, .shop = 2 },
        .relationships = .{
            .shop = .{ .id = 5005, .cardinality = .one_to_one, .on_delete = .nullify },
        },
    };
    topic: []const u8,
    shop: ?Ref(Shop) = null,
};

/// A class holding an owned collection (S4.1) — for the detached /
/// under-orphan collection buckets. Cascade-owned by the shop.
const Shed = struct {
    pub const zom = .{
        .class_id = 50006,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .shop = 2, .log = 3 },
        .relationships = .{
            .shop = .{ .id = 5004, .cardinality = .one_to_many, .on_delete = .cascade },
        },
    };
    name: []const u8,
    shop: Ref(Shop),
    log: ?SeqRef(LogLine) = null,
};

const LogLine = struct {
    pub const zom = .{
        .class_id = 50007,
        .layout_version = 1,
        .property_ids = .{ .text = 1 },
    };
    text: []const u8,
};

/// A standalone class for the extra-root extent test (no relationships).
const Wanderer = struct {
    pub const zom = .{
        .class_id = 50008,
        .layout_version = 1,
        .property_ids = .{ .tag = 1 },
    };
    tag: []const u8,
};

/// Base + subclass pair for the extra-root extent inheritance test.
const Animal = struct {
    pub const zom = .{
        .class_id = 50009,
        .layout_version = 1,
        .property_ids = .{ .name = 1 },
    };
    name: []const u8,
};

const Dog = struct {
    pub const zom = .{
        .class_id = 50010,
        .inherits = Animal,
        .layout_version = 1,
        .property_ids = .{ .breed = 2 },
    };
    name: []const u8,
    breed: []const u8,
};

const TestDb = struct {
    path: [:0]u8,
    tmp: std.testing.TmpDir,

    fn init() !TestDb {
        const tmp = std.testing.tmpDir(.{});
        const path = try std.fmt.allocPrintSentinel(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/t.db",
            .{tmp.sub_path},
            0,
        );
        return .{ .path = path, .tmp = tmp };
    }

    fn deinit(self: *TestDb) void {
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    /// The `.default` event log lives next to the database file.
    fn logPath(self: *TestDb) ![:0]u8 {
        return std.fmt.allocPrintSentinel(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/t.db.events.log",
            .{self.tmp.sub_path},
            0,
        );
    }

    fn open(self: *TestDb) !*zom.Database {
        const db = try zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .default });
        errdefer db.close();
        try db.registerClass(Shop);
        try db.registerClass(Garage);
        try db.registerClass(Tool);
        try db.registerClass(Ledger);
        try db.registerClass(Audit);
        try db.registerClass(Shed);
        try db.registerClass(LogLine);
        try db.registerClass(Wanderer);
        try db.registerClass(Animal);
        try db.registerClass(Dog);
        return db;
    }
};

fn expectCommitted(result: zom.CommitResult) !void {
    switch (result) {
        .committed => {},
        .conflict => |c| {
            std.debug.print("unexpected conflict: {any}\n", .{c});
            return error.TestUnexpectedConflict;
        },
    }
}

fn containsSorted(haystack: []const u64, needle: u64) bool {
    for (haystack) |v| {
        if (v == needle) return true;
    }
    return false;
}

const Graph = struct {
    shop: u64,
    garage: u64,
    tool: u64,
    ledger: u64,
    audit: u64,
    shed: u64,
    log_coll: u64,
    stray: u64,
};

/// Build the standard graph: shop(root) → garage → tool (cascade
/// chain), shop → ledger (restrict link, keeps the ledger live), shop →
/// audit (nullify link, no liveness), shed(root-cascade) with an owned
/// log collection of 2 lines, plus one stray wanderer (no links).
fn buildGraph(db: *zom.Database) !Graph {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const shop = try tx.create(Shop, .{ .name = "main" });
    const garage = try tx.create(Garage, .{ .bay = 1, .shop = shop });
    const tool = try tx.create(Tool, .{ .label = "wrench", .garage = garage });
    const ledger = try tx.create(Ledger, .{ .year = 2026, .shop = shop });
    const audit = try tx.create(Audit, .{ .topic = "safety", .shop = shop });

    const shed = try tx.create(Shed, .{ .name = "garden", .shop = shop });
    // Owned collection: two lines, attached through the property slot.
    const coll = try tx.createSeq(LogLine);
    const l1 = try tx.create(LogLine, .{ .text = "line-1" });
    const l2 = try tx.create(LogLine, .{ .text = "line-2" });
    try tx.seqAppend(coll, l1);
    try tx.seqAppend(coll, l2);
    try tx.set(shed, .log, coll);

    const stray = try tx.create(Wanderer, .{ .tag = "lost" });

    try tx.setRoot("shop", shop);
    try expectCommitted(try tx.commit());
    return .{
        .shop = shop.oid.serial,
        .garage = garage.oid.serial,
        .tool = tool.oid.serial,
        .ledger = ledger.oid.serial,
        .audit = audit.oid.serial,
        .shed = shed.oid.serial,
        .log_coll = coll.oid.serial,
        .stray = stray.oid.serial,
    };
}

test "reachability: fully-reachable graph leaves exactly the nullify-shadowed + stray candidates" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    const g = try buildGraph(db);

    var report = try db.analyzeReachability(std.testing.allocator, .{});
    defer report.deinit();

    // Restrict and nullify alike lend the REFERENCED object nothing —
    // candidates are the ledger (unreferenced target-side object), the
    // audit, and the stray. Everything on the cascade chain and the
    // collection family is live.
    try std.testing.expectEqual(@as(usize, 3), report.unreachable_objects.len);
    try std.testing.expect(containsSorted(report.unreachable_objects, g.stray));
    try std.testing.expect(containsSorted(report.unreachable_objects, g.audit));
    try std.testing.expect(containsSorted(report.unreachable_objects, g.ledger));
    for ([_]u64{ g.shop, g.garage, g.tool, g.shed }) |s| {
        try std.testing.expect(!containsSorted(report.unreachable_objects, s));
    }
    try std.testing.expectEqual(@as(u64, 9), report.objects_total);
    try std.testing.expectEqual(@as(u64, 1), report.collections_total);
    try std.testing.expectEqual(@as(usize, 0), report.unreachable_collections_under_orphans.len);
    try std.testing.expectEqual(@as(usize, 0), report.detached_collections.len);
    try std.testing.expectEqual(@as(usize, 1), report.roots_considered);
    try std.testing.expectEqual(@as(usize, 0), report.frozen_considered);
}

test "reachability: stray unlinked object is a candidate; restrict protects only its target" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    const g = try buildGraph(db);

    var report = try db.analyzeReachability(std.testing.allocator, .{});
    defer report.deinit();

    try std.testing.expect(containsSorted(report.unreachable_objects, g.stray));
    // RESTRICT protects the TARGET (the shop), not the referrer: the
    // ledger itself has no incoming path and is a genuine candidate.
    try std.testing.expect(containsSorted(report.unreachable_objects, g.ledger));
}

test "reachability: cascade chain reaches transitively (owner -> child -> grandchild)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    const g = try buildGraph(db);

    var report = try db.analyzeReachability(std.testing.allocator, .{});
    defer report.deinit();

    try std.testing.expect(!containsSorted(report.unreachable_objects, g.garage));
    try std.testing.expect(!containsSorted(report.unreachable_objects, g.tool));
    // Collection members reached through owner -> collection -> member:
    // the candidates remain ledger + audit + stray.
    try std.testing.expectEqual(@as(usize, 3), report.unreachable_objects.len);
}

test "reachability: frozen objects are additive roots" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    const g = try buildGraph(db);

    // Freeze the stray: a deletion policy must never propose frozen
    // objects, so the analyzer roots them.
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.freezeSerial(g.stray);
        try expectCommitted(try tx.commit());
    }

    var report = try db.analyzeReachability(std.testing.allocator, .{});
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 2), report.unreachable_objects.len); // ledger + audit
    try std.testing.expect(!containsSorted(report.unreachable_objects, g.stray));
    try std.testing.expectEqual(@as(usize, 1), report.frozen_considered);
}

test "reachability: root removal orphans the cascade chain and its collections" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    const g = try buildGraph(db);

    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.removeRoot("shop");
        try expectCommitted(try tx.commit());
    }

    var report = try db.analyzeReachability(std.testing.allocator, .{});
    defer report.deinit();

    // All nine objects unreachable: shop, garage, tool, ledger, audit,
    // shed, both lines, stray.
    try std.testing.expectEqual(@as(usize, 9), report.unreachable_objects.len);
    try std.testing.expect(containsSorted(report.unreachable_objects, g.shop));
    try std.testing.expect(containsSorted(report.unreachable_objects, g.tool));
    try std.testing.expect(containsSorted(report.unreachable_objects, g.ledger));
    // The shed's owned log collection: owner unreachable → under-orphan bucket.
    try std.testing.expectEqual(@as(usize, 1), report.unreachable_collections_under_orphans.len);
    try std.testing.expectEqual(g.log_coll, report.unreachable_collections_under_orphans[0]);
    try std.testing.expectEqual(@as(usize, 0), report.detached_collections.len);
}

test "reachability: extra-root class extents seed the walk (subclasses included)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    const g = try buildGraph(db);

    // A Dog (Animal subclass instance) nobody links: with the Animal
    // extent seeded it becomes application-visible.
    var dog_serial: u64 = 0;
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const dog = try tx.create(Dog, .{ .name = "rex", .breed = "corgi" });
        dog_serial = dog.oid.serial;
        try expectCommitted(try tx.commit());
    }

    // Without the extra root: dog + ledger + audit + stray.
    var r1 = try db.analyzeReachability(std.testing.allocator, .{});
    defer r1.deinit();
    try std.testing.expectEqual(@as(usize, 4), r1.unreachable_objects.len);
    try std.testing.expect(containsSorted(r1.unreachable_objects, dog_serial));

    // With Animal (50009) as an extra root: the dog is live; the
    // subclass extent was walked (base-typed, the allInstances rule).
    var r2 = try db.analyzeReachability(std.testing.allocator, .{
        .extra_root_class_ids = &.{50009},
    });
    defer r2.deinit();
    try std.testing.expectEqual(@as(usize, 3), r2.unreachable_objects.len);
    try std.testing.expect(!containsSorted(r2.unreachable_objects, dog_serial));
    try std.testing.expect(containsSorted(r2.unreachable_objects, g.stray));
}

test "reachability: detached owned collection reports in the standalone bucket" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    const g = try buildGraph(db);

    // Simulate the anomaly the certifier would flag: clear the shed's
    // log slot WITHOUT the collection dying. The runtime API can never
    // produce this (set(shed, .log, null) kills the collection), so the
    // fixture writes the corrupted shape through a RAW SQLite connection
    // — a payload splice via zom.codec.replaceProperty straight into the
    // objects row.
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const raw = try tx.readRaw(g.shed);
        // The splice goes through the tx arena (the transaction owns the
        // bytes — replaceProperty's result is allocator-owned and the
        // testing allocator would free a reshaped buffer).
        const new_payload = try zom.codec.replaceProperty(
            tx.arena(),
            raw.payload,
            3, // log property id
            .null,
            "",
        );
        try std.testing.expect(new_payload.len != raw.payload.len);

        const db_path = try std.fmt.allocPrintSentinel(
            std.testing.allocator,
            "{s}",
            .{tdb.path},
            0,
        );
        defer std.testing.allocator.free(db_path);
        var conn = try zom.sqlite.Conn.open(db_path);
        defer conn.close();
        try conn.exec("BEGIN IMMEDIATE;");
        {
            var stmt = try conn.prepare("UPDATE objects SET payload = ? WHERE serial = ?;");
            defer stmt.finalize();
            try stmt.bindBlob(1, new_payload);
            try stmt.bindInt(2, @intCast(g.shed));
            _ = try stmt.step();
        }
        try conn.exec("COMMIT;");
    }

    var report = try db.analyzeReachability(std.testing.allocator, .{});
    defer report.deinit();

    // Owner reached, collection unreached: the detached bucket. The two
    // log lines lose their navigable path too (members of a detached
    // collection).
    try std.testing.expectEqual(@as(usize, 1), report.detached_collections.len);
    try std.testing.expectEqual(g.log_coll, report.detached_collections[0]);
    try std.testing.expectEqual(@as(usize, 0), report.unreachable_collections_under_orphans.len);
    // ledger + audit + stray + both log lines.
    try std.testing.expectEqual(@as(usize, 5), report.unreachable_objects.len);
}

test "reachability: read-only — the scan deletes nothing and certify stays green" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const log_path = try tdb.logPath();
    defer std.testing.allocator.free(log_path);
    const db = try tdb.open();

    const g = try buildGraph(db);

    // Scan twice: once clean, once with the root removed (the report
    // changes) — neither run mutates a row.
    var r1 = try db.analyzeReachability(std.testing.allocator, .{});
    defer r1.deinit();
    try std.testing.expectEqual(@as(usize, 3), r1.unreachable_objects.len);

    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.removeRoot("shop");
        try expectCommitted(try tx.commit());
    }

    var r2 = try db.analyzeReachability(std.testing.allocator, .{});
    defer r2.deinit();
    try std.testing.expect(r1.unreachable_objects.len < r2.unreachable_objects.len);

    // Still all there: every object reads back, certify is green, and
    // the event log carries exactly the scan events.
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        for ([_]u64{ g.shop, g.shed, g.stray, g.ledger, g.audit }) |s| {
            _ = try tx.readRaw(s);
        }
        // The owned collection is still intact too (a collection read,
        // not readRaw — collection serials live above the object range).
        const members = try tx.seqMembersRaw(g.log_coll, tx.arena());
        try std.testing.expectEqual(@as(usize, 2), members.len);
    }
    var cert = try db.certify(std.testing.allocator);
    defer cert.deinit();
    try std.testing.expect(cert.ok());

    db.close(); // flush the event log (stdio fwrite buffers)
    var log_buf: [128 << 10]u8 = undefined;
    const content = std.Io.Dir.cwd().readFile(std.testing.io, log_path, &log_buf) catch |e|
        return e;
    if (std.mem.indexOf(u8, content, "event=reachability_scan") == null) {
        std.debug.print("event-log: `event=reachability_scan` missing from log\n", .{});
        return error.EventMissingFromLog;
    }
    // Exactly two scans ran.
    var count: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, content, idx, "event=reachability_scan")) |p| {
        count += 1;
        idx = p + 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}
