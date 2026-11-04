//! Remote parity for the P3/P2 operations: freeze/thaw, dynamic properties,
//! outbox consumption, and AllocateObjectIds over the wire.

const std = @import("std");
const zom = @import("zom");

const Plain = struct {
    pub const zom = .{ .class_id = 9501, .layout_version = 1, .property_ids = .{ .v = 1 } };
    v: i64,
};

const token = [16]u8{ 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5 };
const class_id = 9501;
const layout = 1;

fn expectCommitted(result: zom.CommitResult) !u64 {
    return switch (result) {
        .committed => |c| c.commit_sequence,
        .conflict => return error.TestUnexpectedConflict,
    };
}

fn encodePlain(alloc: std.mem.Allocator, v: i64) ![]const u8 {
    const value = Plain{ .v = v };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Plain, alloc, &value, &buf);
    return buf.items;
}

test "embedded: freeze then updateRaw rejects" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();
    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    var session = db.session();
    defer session.deinit();
    var serial: u64 = 0;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        serial = (try tx.createRaw(class_id, layout, try encodePlain(a, 7))).serial;
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.freezeSerial(serial);
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try std.testing.expectError(
            error.ImmutableViolation,
            tx.updateRaw(serial, class_id, layout, try encodePlain(a, 8)),
        );
    }
}

test "remote parity: freeze/thaw over the wire" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();

    const server = try zom.Server.start(std.testing.allocator, db, token);
    defer server.stop();
    const c = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), token);
    defer c.close();

    var serial: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        serial = (try tx.create(class_id, layout, try encodePlain(a, 7))).serial;
        _ = try expectCommitted(try tx.commit(null));
    }
    // Freeze through a transaction.
    {
        const tx = try c.begin(.read_write);
        try tx.freeze(serial);
        _ = try expectCommitted(try tx.commit(null));

        const tx2 = try c.begin(.read_write);
        _ = try tx2.read(serial);
        try std.testing.expectError(
            error.ImmutableViolation,
            tx2.update(serial, class_id, layout, try encodePlain(a, 8)),
        );
        _ = try tx2.commit(null);
    }
    // Thaw is an authority-level explicit protocol (no transaction context).
    try c.thaw(serial);
    {
        const tx = try c.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, class_id, layout, try encodePlain(a, 8));
        _ = try expectCommitted(try tx.commit(null));

        const tx2 = try c.begin(.read_only);
        const r = try tx2.read(serial);
        const value = try zom.codec.decode(Plain, r.payload, a);
        try std.testing.expectEqual(@as(i64, 8), value.v);
        _ = try tx2.commit(null);
    }
}

test "remote parity: dynamic properties over the wire" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    try db.defineDynamicProperty(.{ .class_id = class_id, .property_id = 90, .name = "score", .kind = .int_signed });
    try db.defineDynamicProperty(.{ .class_id = class_id, .property_id = 91, .name = "note", .kind = .text });

    const server = try zom.Server.start(std.testing.allocator, db, token);
    defer server.stop();
    const c = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), token);
    defer c.close();

    var serial: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        serial = (try tx.create(class_id, layout, try encodePlain(a, 1))).serial;
        try tx.setDynamic(serial, 90, .{ .int = 1234 });
        try tx.setDynamic(serial, 91, .{ .text = "wire-note" });
        _ = try expectCommitted(try tx.commit(null));
    }
    {
        const tx = try c.begin(.read_only);
        const score = try tx.getDynamic(serial, 90);
        try std.testing.expect(score != null);
        try std.testing.expectEqual(@as(i64, 1234), score.?.int);
        const note = try tx.getDynamic(serial, 91);
        try std.testing.expect(note != null);
        try std.testing.expectEqualStrings("wire-note", note.?.text);
        // Undefined descriptor is rejected (distinct from absent value).
        try std.testing.expectError(error.NotFound, tx.getDynamic(serial, 999));
        _ = try tx.commit(null);

        const tx2 = try c.begin(.read_write);
        try std.testing.expectError(error.NotFound, tx2.setDynamic(serial, 99, .{ .int = 1 }));
        try tx2.abort();
    }
    // Values persist in the payload: the embedded side sees them too.
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const v = try tx.getDynamic(serial, 90);
        try std.testing.expectEqual(@as(i64, 1234), v.?.int);
    }
}

test "remote parity: outbox consumption and id allocation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();

    const server = try zom.Server.start(std.testing.allocator, db, token);
    defer server.stop();
    const c = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), token);
    defer c.close();

    // AllocateObjectIds: reserve a range; embedded allocations continue
    // after it without reuse.
    const base = try c.allocateIds(10);
    const next = db.peekNextSerial();
    try std.testing.expect(next >= base + 10);

    // Outbox events, read and acknowledged over the wire.
    {
        const tx = try c.begin(.read_write);
        _ = try tx.create(class_id, layout, try encodePlain(a, 1));
        _ = try expectCommitted(try tx.commit(null));
    }
    {
        // Embedded emit (outbox rows are written by commits with events).
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.createRaw(class_id, layout, try encodePlain(a, 2));
        try tx.emitEvent("parity", "payload-1");
        _ = try expectCommitted(try tx.commit());
    }
    {
        const events = try c.readOutbox("worker-parity", null, 16);
        try std.testing.expect(events.len >= 1);
        try std.testing.expectEqualStrings("parity", events[events.len - 1].topic);
        try std.testing.expectEqualStrings("payload-1", events[events.len - 1].payload);
        // Acknowledge; a re-read resumes after the acked position.
        try c.ackOutbox("worker-parity", events[events.len - 1].position);
        const after = try c.readOutbox("worker-parity", null, 16);
        try std.testing.expectEqual(@as(usize, 0), after.len);
    }
}
