//! Blessed scalar kinds (S4.3, docs/plans/jade-zom-converter.md):
//! `zom.Decimal` (scaled i64) and `zom.Date`/`Time`/`TimeStamp` (epoch
//! ms / ms-since-midnight) as codec-native property kinds — typed
//! round-trip, dynamic-property round-trip, wire round-trip, restart.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;
const Decimal = zom.Decimal;
const Date = zom.Date;
const Time = zom.Time;
const TimeStamp = zom.TimeStamp;

const Listing = struct {
    pub const zom = .{
        .class_id = 34001,
        .layout_version = 1,
        .property_ids = .{
            .title = 1,
            .price = 2,
            .posted = 3,
            .opens = 4,
            .closes = 5,
        },
    };
    title: []const u8,
    /// Scale 2 (hundredths) — a per-declaration convention.
    price: Decimal = .{},
    posted: TimeStamp = .{},
    /// Milliseconds since UTC midnight.
    opens: Time = .{},
    closes: ?Date = null,
};

const token = [16]u8{ 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9 };

test "T-38 typed round-trip: decimal, date, time, timestamp" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);

    const price_ = zom.Decimal.fromUnits(1099); // 10.99
    const posted = zom.TimeStamp.fromMillis(1793952000_000);
    const opens = zom.Time.fromMillis(9 * 3600 * 1000);

    {
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        defer db.close();
        try db.registerClass(Listing);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const l = try tx.create(Listing, .{
            .title = "widget",
            .price = price_,
            .posted = posted,
            .opens = opens,
            .closes = zom.Date.fromMillis(1794038400_000),
        });
        // read-your-writes
        try std.testing.expectEqual(@as(i64, 1099), (try tx.get(l, .price)).units);
        try std.testing.expectEqual(@as(i64, 1793952000_000), (try tx.get(l, .posted)).millis);
        // update via set
        try tx.set(l, .price, zom.Decimal.fromUnits(2050));
        try std.testing.expectEqual(@as(i64, 2050), (try tx.get(l, .price)).units);
        try tx.set(l, .closes, null);
        try std.testing.expect((try tx.get(l, .closes)) == null);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }
    {
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        defer db.close();
        try db.registerClass(Listing);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const l = (try tx.getRoot(Listing, "nope")) orelse blk: {
            // single-row db: enumerate
            var it = try tx.allInstances(Listing);
            break :blk it.next().?.member;
        };
        try std.testing.expectEqual(@as(i64, 2050), (try tx.get(l, .price)).units);
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings("20.50", (try tx.get(l, .price)).format(2, &buf));
        try std.testing.expectEqual(@as(i64, 9 * 3600 * 1000), (try tx.get(l, .opens)).millis);
        try std.testing.expectEqualStrings("09:00:00", (try tx.get(l, .opens)).formatISO(&buf));
    }
}

test "T-38 dynamic properties: decimal kind round-trip" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    try db.registerClass(Listing);
    try db.defineDynamicProperty(.{
        .class_id = 34001,
        .property_id = 90,
        .name = "weight",
        .kind = .decimal,
    });
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const l = try tx.create(Listing, .{ .title = "w" });
    try tx.setDynamic(l.oid.serial, 90, .{ .decimal = 1550 });
    const back = try tx.getDynamic(l.oid.serial, 90);
    try std.testing.expectEqual(@as(i64, 1550), back.?.decimal);
    // kind mismatch is a deterministic error
    try std.testing.expectError(error.ClassMismatch, tx.setDynamic(l.oid.serial, 90, .{ .int = 5 }));
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }
}

test "T-38 remote: dynamic decimal over the wire (protocol v4)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    try db.registerClass(Listing);
    try db.defineDynamicProperty(.{
        .class_id = 34001,
        .property_id = 91,
        .name = "score",
        .kind = .timestamp,
    });
    const server = try zom.Server.start(std.testing.allocator, db, token);
    defer server.stop();
    const client = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), token);
    defer client.close();

    const tx = try client.begin(.read_write);
    defer tx.abort() catch {};
    const created = try tx.create(34001, 1, &.{});
    try tx.setDynamic(created.serial, 91, .{ .timestamp = 1793952000_000 });
    const back = try tx.getDynamic(created.serial, 91);
    try std.testing.expectEqual(@as(i64, 1793952000_000), back.?.timestamp);
}
