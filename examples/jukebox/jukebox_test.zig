//! jukebox_test.zig — collections showcase coverage for the jukebox
//! example: owned set/dict/seq properties, compound member keys,
//! in-place sequence ops, multi-dict grouping, class-extent scans,
//! restart persistence, and certifier agreement.

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");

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

    fn open(self: *const TestDb) !*zom.Database {
        const db = try zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
        try model.registerClasses(db);
        try model.ensureLibrary(db);
        return db;
    }
};

test "library bootstrap: two owned collections, idempotent" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    // crate + genres, exactly once.
    const info = try db.inspect();
    try std.testing.expectEqual(@as(u64, 2), info.collections);

    try model.ensureLibrary(db); // second boot: no new collections
    const again = try db.inspect();
    try std.testing.expectEqual(@as(u64, 2), again.collections);
}

test "seed: idempotent per artist, counts add up" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    const added = try model.seed(db);
    try std.testing.expectEqual(@as(usize, 17), added);
    const reseeded = try model.seed(db);
    try std.testing.expectEqual(@as(usize, 0), reseeded);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    try std.testing.expectEqual(@as(u64, 17), try tx.allInstancesCount(model.Track));
    try std.testing.expectEqual(@as(u64, 4), try tx.allInstancesCount(model.Artist));
}

test "compound member key: duplicate (album, track_no) is a conflict" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const coltrane = (try model.findArtist(&tx, "Coltrane")).?;
    // "Giant Steps" track 1 already exists — same key again.
    _ = try tx.create(model.Track, .{
        .title = "bootleg take",
        .album = "Giant Steps",
        .track_no = 1,
        .duration_secs = 100,
        .genre = "jazz",
        .added = .{},
        .artist = coltrane,
    });
    switch (try tx.commit()) {
        .committed => return error.ExpectedConflict,
        .conflict => |c| try std.testing.expectEqual(zom.ConflictKind.duplicate_key, c.kind),
    }
}

test "catalog: album groups, track_no ascending inside each" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();

    const coltrane = (try model.findArtist(&tx, "Coltrane")).?;
    const catalog = try model.catalogFor(&tx, coltrane);
    try std.testing.expectEqual(@as(usize, 7), catalog.len);

    // Text key components order by length frame: "Giant Steps" (11)
    // before "A Love Supreme" (15). track_no is numeric inside a group.
    try std.testing.expectEqualStrings("Giant Steps", catalog[0].album);
    try std.testing.expectEqualStrings("Giant Steps", catalog[2].album);
    try std.testing.expectEqualStrings("A Love Supreme", catalog[3].album);
    for (catalog[0..3], 0..) |e, i| try std.testing.expectEqual(@as(i64, @intCast(i + 1)), e.track_no);
    for (catalog[3..7], 0..) |e, i| try std.testing.expectEqual(@as(i64, @intCast(i + 1)), e.track_no);
}

test "genre multi-dict: shared keys group both artists" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();

    const lib = (try model.libraryRef(&tx)).?;
    const soul = try model.genreTracks(&tx, lib, "soul");
    try std.testing.expectEqual(@as(usize, 6), soul.len); // Aretha 3 + Nina 3

    var saw_aretha = false;
    var saw_nina = false;
    for (soul) |t| {
        saw_aretha = saw_aretha or std.mem.eql(u8, t.artist, "Aretha");
        saw_nina = saw_nina or std.mem.eql(u8, t.artist, "Nina");
    }
    try std.testing.expect(saw_aretha and saw_nina);
}

test "playlist: append, O(1) swap, insert, remove — in order" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    const coltrane = (try model.findArtist(&tx, "Coltrane")).?;
    const catalog = try model.catalogFor(&tx, coltrane);
    const a = catalog[0].view.serial; // Giant Steps 1
    const b = catalog[1].view.serial; // Giant Steps 2
    const c = catalog[2].view.serial; // Giant Steps 3
    const d = catalog[3].view.serial; // A Love Supreme 1

    try model.playlistNew(db, "trane ride");
    try model.playlistEdit(db, "trane ride", .append, a, 0);
    try model.playlistEdit(db, "trane ride", .append, b, 0);
    try model.playlistEdit(db, "trane ride", .append, c, 0);

    // Fresh transaction after each edit, asserting INSIDE its scope: model
    // views are allocated from the transaction's arena and die with it —
    // a zom session is serializable, not read-committed, and its memory
    // is transaction-lifetime.
    const expectOrder = struct {
        fn go(db2: *zom.Database, name: []const u8, want: []const u64) !void {
            var s = db2.session();
            defer s.deinit();
            var t = try s.begin(.read_only);
            defer t.deinit();
            const pl2 = (try model.findPlaylist(&t, name)).?;
            const es = try model.playlistEntries(&t, pl2);
            try std.testing.expectEqual(want.len, es.len);
            for (es, want) |e, w| try std.testing.expectEqual(w, e.view.serial);
        }
    }.go;

    try expectOrder(db, "trane ride", &.{ a, b, c });

    // swap ends: [c, b, a] — one seqSwap, no tail rewrite.
    try model.playlistEdit(db, "trane ride", .swap, 0, 2);
    try expectOrder(db, "trane ride", &.{ c, b, a });

    // insert d at position 1: [c, d, b, a] — dense positions renumber.
    try model.playlistEdit(db, "trane ride", .insert_at, 1, d);
    try expectOrder(db, "trane ride", &.{ c, d, b, a });
    {
        var s = db.session();
        defer s.deinit();
        var t = try s.begin(.read_only);
        defer t.deinit();
        const es = try model.playlistEntries(&t, (try model.findPlaylist(&t, "trane ride")).?);
        try std.testing.expectEqual(@as(u64, 1), es[1].position);
    }

    // remove position 2: [c, d, a]
    try model.playlistEdit(db, "trane ride", .remove_at, 2, 0);
    try expectOrder(db, "trane ride", &.{ c, d, a });
}

test "playlist delete: the owned sequence dies, members survive" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    const coltrane = (try model.findArtist(&tx, "Coltrane")).?;
    const catalog = try model.catalogFor(&tx, coltrane);

    try model.playlistNew(db, "gone soon");
    try model.playlistEdit(db, "gone soon", .append, catalog[0].view.serial, 0);
    try model.playlistEdit(db, "gone soon", .append, catalog[1].view.serial, 0);

    const before = try db.inspect(); // library crate+genres (2) + playlist seq (1)
    try std.testing.expectEqual(@as(u64, 3), before.collections);

    const removed = try model.playlistDelete(db, "gone soon");
    try std.testing.expectEqual(@as(u64, 2), removed);

    const after = try db.inspect();
    try std.testing.expectEqual(@as(u64, 2), after.collections); // owned seq deleted
    try std.testing.expectEqual(before.collection_entries - 2, after.collection_entries);
    try std.testing.expectEqual(before.objects, after.objects + 1); // only the playlist object

    var vs = db.session();
    defer vs.deinit();
    var vtx = try vs.begin(.read_only);
    defer vtx.deinit();
    try std.testing.expectEqual(@as(u64, 17), try vtx.allInstancesCount(model.Track));
}

test "crate set + restart persistence" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    {
        const db = try tdb.open();
        defer db.close();
        _ = try model.seed(db);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const coltrane = (try model.findArtist(&tx, "Coltrane")).?;
        const catalog = try model.catalogFor(&tx, coltrane);
        try model.crateAdd(db, catalog[0].view.serial);
        try model.crateAdd(db, catalog[4].view.serial);
    }
    // Reopen: crate membership, tracks, and the library survive.
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const lib = (try model.libraryRef(&tx)).?;
        const crate = try model.crateList(&tx, lib);
        try std.testing.expectEqual(@as(usize, 2), crate.len);
        try std.testing.expectEqual(@as(u64, 17), try tx.allInstancesCount(model.Track));

        const removed = try model.crateRemove(db, crate[0].serial);
        try std.testing.expect(removed);

        // Fresh tx: the one above still sees its pre-remove snapshot.
        var s2 = db.session();
        defer s2.deinit();
        var t2 = try s2.begin(.read_only);
        defer t2.deinit();
        const after = try model.crateList(&t2, (try model.libraryRef(&t2)).?);
        try std.testing.expectEqual(@as(usize, 1), after.len);
    }
}

test "certifier agrees with the derived state" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    try model.playlistNew(db, "cert");
    var session = db.session();
    defer session.deinit();
    var vtx = try session.begin(.read_only);
    defer vtx.deinit();
    const any = (try model.catalogFor(&vtx, (try model.findArtist(&vtx, "Nina")).?))[0].view.serial;
    try model.playlistEdit(db, "cert", .append, any, 0);

    var report = try db.certify(std.testing.allocator);
    defer report.deinit();
    if (!report.ok()) {
        for (report.problems) |p| std.debug.print("cert problem: {s} serial={d} {s}\n", .{ @tagName(p.kind), p.serial, p.detail });
    }
    try std.testing.expect(report.ok());
    try std.testing.expectEqual(@as(u64, 23), report.checked_objects); // 17 tracks + 4 artists + 1 playlist + the library
}
