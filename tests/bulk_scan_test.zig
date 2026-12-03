//! Bulk scan/load: Database.loadChunked (chunked batch create) +
//! Limits.scan_friendly (uncapped read budget) + Transaction.streamInstances
//! (the bulk payload stream) working together — the warm-up / export
//! workload shape.
const std = @import("std");
const zom = @import("zom");

const Row = struct {
    pub const zom = .{
        .class_id = 21901,
        .layout_version = 1,
        .property_ids = .{ .n = 1 },
    };
    n: i64,
};

var built: u64 = 0;

fn buildRow(ctx: *u64, i: usize, scratch: std.mem.Allocator) zom.Error!Row {
    _ = scratch;
    ctx.* += 1;
    return .{ .n = @intCast(i) };
}

test "loadChunked + scan_friendly: bulk write then bulk stream" {
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "/tmp/zom-lc-probe-{d}.db", .{zom.monotonicNanos()}, 0);
    defer std.testing.allocator.free(path);

    const db = try zom.Database.open(std.testing.allocator, path, .{
        .event_log = .off,
        .limits = zom.Limits.scan_friendly,
    });
    defer db.close();
    try db.registerClass(Row);

    // Bulk write: 500 rows chunked under the staging caps.
    var ctx: u64 = 0;
    const created = try db.loadChunked(Row, std.testing.allocator, 500, &ctx, buildRow);
    try std.testing.expectEqual(@as(usize, 500), created);
    try std.testing.expectEqual(@as(u64, 500), ctx);

    // Bulk stream back with the scan-friendly limits: all 500, serial order.
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    var stream = try tx.streamInstances(Row);
    defer stream.deinit();
    var n: usize = 0;
    var last: u64 = 0;
    while (try stream.next()) |entry| {
        try std.testing.expect(entry.serial > last);
        last = entry.serial;
        const v = (try zom.codec.readProperty(entry.payload, 1)) orelse return error.TestPropertyAbsent;
        const got = std.mem.readInt(i64, v.value[0..8], .little);
        try std.testing.expectEqual(@as(i64, @intCast(n)), got);
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 500), n);
}
