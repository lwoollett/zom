//! P2 pass 2 tests: runtime notifications, durable outbox, batched reads
//! with wire statistics, and registered server execution.

const std = @import("std");
const zom = @import("zom");

const Customer = struct {
    pub const zom = .{
        .class_id = 9101,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const class_id = 9101;
const layout = 1;
const token = [16]u8{ 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9 };

fn encodeCustomer(alloc: std.mem.Allocator, name: []const u8, credit: i64) ![]const u8 {
    var value = Customer{ .name = name, .credit_limit = credit };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Customer, alloc, &value, &buf);
    return buf.items;
}

fn expectCommittedSeq(result: zom.CommitResult) !u64 {
    return switch (result) {
        .committed => |c| c.commit_sequence,
        .conflict => return error.TestUnexpectedConflict,
    };
}

// ---------------------------------------------------------------------------
// Runtime notifications
// ---------------------------------------------------------------------------

const Collector = struct {
    changed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    deleted: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    collections: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    roots: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    resync: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    fn callback(ctx: *anyopaque, n: zom.Notification) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        switch (n.kind) {
            .object_changed => _ = self.changed.fetchAdd(1, .monotonic),
            .object_deleted => _ = self.deleted.fetchAdd(1, .monotonic),
            .collection_changed => _ = self.collections.fetchAdd(1, .monotonic),
            .roots_changed => _ = self.roots.fetchAdd(1, .monotonic),
            .resync => _ = self.resync.fetchAdd(1, .monotonic),
        }
    }
};

test "notifications: emitted after commit, not after rollback or conflict" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();

    var collector = Collector{};
    try db.notifications.subscribe(.{ .ctx = &collector, .callback = Collector.callback });

    var session = db.session();
    defer session.deinit();

    // Rollback emits nothing.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.create(Customer, .{ .name = "Dropped", .credit_limit = 0 });
        tx.abort();
    }
    try std.testing.expectEqual(@as(u64, 0), collector.changed.load(.monotonic));

    // Committed changes notify.
    var oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "A", .credit_limit = 1 });
        oid = c.oid;
        const set = try tx.createSet(Customer);
        try tx.setAdd(set, c);
        try tx.setRoot("main", c);
        _ = try expectCommittedSeq(try tx.commit());
    }
    try std.testing.expectEqual(@as(u64, 1), collector.changed.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), collector.collections.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), collector.roots.load(.monotonic));

    // Deletion notifies.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(zom.Ref(Customer).fromOid(oid));
        _ = try expectCommittedSeq(try tx.commit());
    }
    try std.testing.expectEqual(@as(u64, 1), collector.deleted.load(.monotonic));

    _ = a;
}

test "notifications: overflow produces a resynchronisation indication" {
    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();

    var collector = Collector{};
    try db.notifications.subscribe(.{ .ctx = &collector, .callback = Collector.callback });

    // Overflow the bounded queue without committing anything.
    var i: u64 = 0;
    while (i < zom.notification_capacity + 5) : (i += 1) {
        db.notifications.enqueue(.{ .kind = .object_changed, .serial = i, .commit_sequence = 1 });
    }
    db.notifications.dispatch();
    try std.testing.expectEqual(@as(u64, 1), collector.resync.load(.monotonic));
    // The queue drained; a subsequent dispatch carries nothing.
    db.notifications.dispatch();
    try std.testing.expectEqual(@as(u64, 1), collector.resync.load(.monotonic));
}

// ---------------------------------------------------------------------------
// Durable outbox
// ---------------------------------------------------------------------------

test "outbox: events persist with commits, drop on rollback, ack by consumer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    var first_topic: []u8 = undefined;
    {
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        defer db.close();
        var session = db.session();
        defer session.deinit();

        // Rollback: no events.
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            _ = try tx.create(Customer, .{ .name = "X", .credit_limit = 0 });
            try tx.emitEvent("orders", "abandoned");
            tx.abort();
        }
        {
            const events = try db.readOutbox(std.testing.allocator, null, 0, 16);
            defer db.freeOutboxEvents(std.testing.allocator, events);
            try std.testing.expectEqual(@as(usize, 0), events.len);
        }

        // Commit: events persist atomically with the changes.
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            _ = try tx.create(Customer, .{ .name = "Y", .credit_limit = 0 });
            try tx.emitEvent("orders", "created");
            try tx.emitEvent("audit", "created-y");
            _ = try expectCommittedSeq(try tx.commit());
        }
        {
            const events = try db.readOutbox(std.testing.allocator, null, 0, 16);
            defer db.freeOutboxEvents(std.testing.allocator, events);
            try std.testing.expectEqual(@as(usize, 2), events.len);
            try std.testing.expectEqualStrings("orders", events[0].topic);
            try std.testing.expectEqualStrings("created", events[0].payload);
            try std.testing.expectEqualStrings("audit", events[1].topic);
            try std.testing.expectEqual(@as(u64, 1), events[0].commit_sequence);
            first_topic = try std.testing.allocator.dupe(u8, events[0].topic);
        }

        // Consumer acknowledges the first position; replay is idempotent.
        try db.ackOutbox("worker-1", 1);
        try db.ackOutbox("worker-1", 1); // idempotent
        try db.ackOutbox("worker-1", 0); // set-max: stays at 1
        {
            const events = try db.readOutbox(std.testing.allocator, "worker-1", null, 16);
            defer db.freeOutboxEvents(std.testing.allocator, events);
            try std.testing.expectEqual(@as(usize, 1), events.len);
            try std.testing.expectEqualStrings("audit", events[0].topic);
        }
    }
    // Events survive restart.
    {
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        defer db.close();
        const events = try db.readOutbox(std.testing.allocator, null, 0, 16);
        defer db.freeOutboxEvents(std.testing.allocator, events);
        try std.testing.expectEqual(@as(usize, 2), events.len);
        try std.testing.expectEqualStrings(first_topic, events[0].topic);
        std.testing.allocator.free(first_topic);
    }
}

// ---------------------------------------------------------------------------
// Remote: batched reads, wire statistics, registered server execution
// ---------------------------------------------------------------------------

fn seedCustomersMethod(tx: *zom.Transaction, input: []const u8, out_alloc: std.mem.Allocator) anyerror![]const u8 {
    if (input.len != 12) return error.CorruptionDetected;
    const count = std.mem.readInt(u32, input[0..4], .little);
    const credit = std.mem.readInt(i64, input[4..12], .little);
    if (count > 1000) return error.ResourceLimitExceeded;
    const serials = try out_alloc.alloc(u64, count);
    for (serials) |*s| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "seed-{d}", .{credit});
        var payload: std.ArrayList(u8) = .empty;
        const value = Customer{ .name = try out_alloc.dupe(u8, name), .credit_limit = credit };
        try @import("zom").codec.encode(Customer, out_alloc, &value, &payload);
        s.* = (try tx.createRaw(class_id, layout, payload.items)).serial;
    }
    const packed_out = try out_alloc.alloc(u8, count * 8);
    for (serials, 0..) |s, i| {
        std.mem.writeInt(u64, packed_out[i * 8 ..][0..8], s, .little);
    }
    return packed_out;
}

const Env = struct {
    path: [:0]u8,
    tmp: std.testing.TmpDir,
    db: *zom.Database,
    server: *zom.Server,

    fn init() !Env {
        const tmp = std.testing.tmpDir(.{});
        const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        errdefer db.close();
        const server = try zom.Server.start(std.testing.allocator, db, token);
        return .{ .path = path, .tmp = tmp, .db = db, .server = server };
    }

    fn deinit(self: *Env) void {
        self.server.stop();
        self.db.close();
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn client(self: *Env) !*zom.Client {
        return zom.Client.connect(std.testing.allocator, "127.0.0.1", self.server.port(), token);
    }
};

test "batched reads: one round trip, certificates on repeat" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    var serials: [3]u64 = undefined;
    {
        const tx = try c.begin(.read_write);
        for (0..3) |i| {
            serials[i] = (try tx.create(class_id, layout, try encodeCustomer(arena_state.allocator(), "b", @intCast(i)))).serial;
        }
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    // Cold batch: one round trip, three VALUE payloads.
    {
        const tx = try c.begin(.read_only);
        const before_rt = c.stats.round_trips;
        const before_bytes = c.stats.bytes_received;
        const entries = try tx.readBatch(&serials);
        try std.testing.expectEqual(@as(u64, before_rt + 1), c.stats.round_trips);
        const cold_bytes = c.stats.bytes_received - before_bytes;
        try std.testing.expectEqual(@as(usize, 3), entries.len);
        for (entries, 0..) |e, i| {
            try std.testing.expect(e.present);
            try std.testing.expectEqual(serials[i], e.serial);
        }
        // Warm batch: certificates only — fewer bytes for the same data.
        const tx2 = try c.begin(.read_only);
        const before2 = c.stats.bytes_received;
        const entries2 = try tx2.readBatch(&serials);
        const warm_bytes = c.stats.bytes_received - before2;
        try std.testing.expectEqual(@as(usize, 3), entries2.len);
        try std.testing.expect(warm_bytes < cold_bytes);
        _ = try tx.commit(null);
        _ = try tx2.commit(null);
    }

    // Absent serials report present=false without failing the batch.
    {
        const tx = try c.begin(.read_only);
        var mixed = [_]u64{ serials[0], 999999, serials[2] };
        const entries = try tx.readBatch(&mixed);
        try std.testing.expect(entries[0].present);
        try std.testing.expect(!entries[1].present);
        try std.testing.expect(entries[2].present);
        _ = try tx.commit(null);
    }
}

test "registered server execution: methods run in the caller's transaction" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    try env.server.registerMethod(.{ .method_id = 7, .require_write = true, .run = seedCustomersMethod });
    const c = try env.client();
    defer c.close();

    // Execute within a transaction, then commit and read the results back.
    {
        const tx = try c.begin(.read_write);
        var input: [12]u8 = undefined;
        std.mem.writeInt(u32, input[0..4], 3, .little);
        std.mem.writeInt(i64, input[4..12], 42, .little);
        const out = try tx.executeMethod(7, &input);
        try std.testing.expectEqual(@as(usize, 24), out.len);
        var serials: [3]u64 = undefined;
        for (0..3) |i| {
            serials[i] = std.mem.readInt(u64, out[i * 8 ..][0..8], .little);
        }
        _ = try expectCommittedSeq(try tx.commit(null));

        // Verify the server-created objects.
        const tx2 = try c.begin(.read_only);
        for (serials) |s| {
            const r = try tx2.read(s);
            const value = try zom.codec.decode(Customer, r.payload, a);
            try std.testing.expectEqual(@as(i64, 42), value.credit_limit);
            try std.testing.expectEqualStrings("seed-42", value.name);
        }
        _ = try tx2.commit(null);
    }
    // Unknown method id: NotFound. Write method on a read-only txn: rejected.
    {
        const tx = try c.begin(.read_only);
        var input: [12]u8 = undefined;
        try std.testing.expectError(error.NotFound, tx.executeMethod(999, &input));
        try std.testing.expectError(error.WriteToReadOnly, tx.executeMethod(7, &input));
        _ = try tx.commit(null);
    }
}

test "remote commits deliver runtime notifications on the server" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var env = try Env.init();
    defer env.deinit();

    var collector = Collector{};
    try env.db.notifications.subscribe(.{ .ctx = &collector, .callback = Collector.callback });

    const c = try env.client();
    defer c.close();
    {
        const tx = try c.begin(.read_write);
        _ = try tx.create(class_id, layout, try encodeCustomer(arena_state.allocator(), "n", 1));
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    // Dispatch happens synchronously at commit, before the response: the
    // counter is observable immediately.
    try std.testing.expectEqual(@as(u64, 1), collector.changed.load(.monotonic));
}

test "notifications: class_id on changed and deleted objects" {
    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();

    const Last = struct {
        var last_class_id: u64 = 0;
        var kind: zom.NotificationKind = .object_changed;
        fn cb(_: *anyopaque, n: zom.Notification) void {
            last_class_id = n.class_id;
            kind = n.kind;
        }
    };
    try db.notifications.subscribe(.{ .ctx = undefined, .callback = Last.cb });

    var session = db.session();
    defer session.deinit();
    var oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "C", .credit_limit = 1 });
        oid = c.oid;
        _ = try expectCommittedSeq(try tx.commit());
    }
    db.notifications.dispatch();
    try std.testing.expectEqual(zom.NotificationKind.object_changed, Last.kind);
    try std.testing.expectEqual(@as(u64, class_id), Last.last_class_id);

    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(zom.Ref(Customer).fromOid(oid));
        _ = try expectCommittedSeq(try tx.commit());
    }
    db.notifications.dispatch();
    try std.testing.expectEqual(zom.NotificationKind.object_deleted, Last.kind);
    try std.testing.expectEqual(@as(u64, class_id), Last.last_class_id);
}
