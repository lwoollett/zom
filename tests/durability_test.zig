//! Durability configuration (spec "Durability configuration"): the
//! configured contract is what INV-06 holds under. `full` (WAL +
//! synchronous=FULL) is the default and unchanged; `normal`
//! (synchronous=NORMAL) trades power-loss durability of recent commits
//! for per-commit fsync — commits still survive a process crash, and
//! the database always reopens consistent.

const std = @import("std");
const zom = @import("zom");

const Note = struct {
    pub const zom = .{
        .class_id = 21900,
        .layout_version = 1,
        .property_ids = .{ .text = 1 },
    };
    text: []const u8,
};

test "durability: .normal commits and survives close/reopen (process-crash face)" {
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "/tmp/zom-durability-{d}.db", .{zom.monotonicNanos()}, 0);
    defer std.testing.allocator.free(path);

    {
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off, .durability = .normal });
        defer db.close();
        try db.registerClass(Note);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.create(Note, .{ .text = "committed under NORMAL" });
        switch (try tx.commit()) {
            .committed => {},
            else => return error.TestUnexpectedResult,
        }
    }

    // Reopen under the SAME mode: the committed row is there.
    {
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off, .durability = .normal });
        defer db.close();
        try db.registerClass(Note);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const n = try tx.allInstancesCount(Note);
        try std.testing.expectEqual(@as(u64, 1), n);
    }

    // Reopen under FULL: the row committed under NORMAL is durable state
    // in the WAL — visible and consistent under either mode.
    {
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off, .durability = .full });
        defer db.close();
        try db.registerClass(Note);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqual(@as(u64, 1), try tx.allInstancesCount(Note));
    }
}

test "durability: .full is the default (unchanged behaviour)" {
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "/tmp/zom-durability-full-{d}.db", .{zom.monotonicNanos()}, 0);
    defer std.testing.allocator.free(path);

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    try db.registerClass(Note);
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    _ = try tx.create(Note, .{ .text = "default is FULL" });
    try std.testing.expectEqual(@as(u64, 1), (try tx.commit()).committed.commit_sequence);
}
