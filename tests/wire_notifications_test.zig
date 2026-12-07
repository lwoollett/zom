//! Wire notification subscription (protocol v19; spec.md "Notifications
//! and events — Subscription targets"). The best-effort notification
//! facility crosses the wire with its target filter:
//!
//! - `Client.subscribeNotifications(target)` registers the connection
//!   with the server's notification queue (.all/.object/.class/
//!   .collection/.topic);
//! - `Client.pollNotifications(ms)` long-polls the connection's staged
//!   hints; duplicates permitted, overflow degrades to `resync`;
//! - disconnecting unsubscribes (teardown removes the registration and
//!   frees every staged byte);
//! - the DURABLE change stream is untouched — subscribe_changes/
//!   poll_changes stay unfiltered (INV-08 requires every batch).
//!
//! Coverage map additions in tests/event_log_sweep_test.zig: none — the
//! v19 path reuses the generic `wire_request` trace event; no new event
//! name is introduced.

const std = @import("std");
const zom = @import("zom");

const Customer = struct {
    pub const zom = .{
        .class_id = 9401,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const class_id = 9401;
const layout = 1;
const token = [16]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };

const Env = struct {
    path: [:0]u8,
    tmp: std.testing.TmpDir,
    db: *zom.Database,
    server: *zom.Server,

    fn init() !Env {
        const tmp = std.testing.tmpDir(.{});
        const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
        const db = try zom.Database.open(std.testing.allocator, path, .{});
        errdefer db.close();
        try db.registerClass(Customer);
        const server = try zom.Server.start(std.testing.allocator, db, token);
        return .{ .path = path, .tmp = tmp, .db = db, .server = server };
    }

    fn deinit(self: *Env) void {
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn client(self: *Env) !*zom.Client {
        return zom.Client.connect(std.testing.allocator, "127.0.0.1", self.server.port(), token);
    }
};

/// Commit one customer creation through a SEPARATE connection (a
/// different writer thread exercises the cross-connection callback).
fn commitCreate(c: *zom.Client, name: []const u8, credit: i64) !u64 {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const tx = try c.begin(.read_write);
    var value = Customer{ .name = name, .credit_limit = credit };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Customer, a, &value, &buf);
    _ = try tx.create(class_id, layout, buf.items);
    return switch (try tx.commit(null)) {
        .committed => |info| info.commit_sequence,
        .conflict => error.TestUnexpectedConflict,
    };
}

test "wire notifications: class-targeted subscription delivers matching commits only" {
    var env = try Env.init();
    defer env.deinit();

    {
        const watcher = try env.client();
        defer watcher.close();
        const writer = try env.client();
        defer writer.close();

        try watcher.subscribeNotifications(.{ .class = class_id });

        // Poll before anything happens: empty batch after the timeout.
        {
            var batch = try watcher.pollNotifications(50);
            defer batch.deinit(watcher.arena_state.allocator());
            try std.testing.expectEqual(@as(usize, 0), batch.items.len);
            try std.testing.expect(!batch.resync);
        }

        // A matching commit on ANOTHER connection wakes the watcher.
        _ = try commitCreate(writer, "ann", 100);
        {
            var batch = try watcher.pollNotifications(2000);
            defer batch.deinit(watcher.arena_state.allocator());
            try std.testing.expect(batch.items.len >= 1);
            const hit = for (batch.items) |n| {
                if (n.kind == .object_changed and n.class_id == class_id) break n;
            } else return error.MissingClassNotification;
            try std.testing.expect(hit.commit_sequence > 0);
        }

        // Re-subscribe to a target that cannot match: no further delivery
        // for the same kind of commit.
        try watcher.subscribeNotifications(.{ .object = 999_999 });
        _ = try commitCreate(writer, "bob", 200);
        {
            var batch = try watcher.pollNotifications(150);
            defer batch.deinit(watcher.arena_state.allocator());
            for (batch.items) |n| {
                if (n.kind == .object_changed and n.class_id == class_id) return error.FilterNotReplaced;
            }
        }
    }

    env.server.stop();
    env.db.close();
}

test "wire notifications: .all target sees changed + deleted + topic events" {
    var env = try Env.init();
    defer env.deinit();

    {
        const watcher = try env.client();
        defer watcher.close();
        const writer = try env.client();
        defer writer.close();

        try watcher.subscribeNotifications(.all);

        var created: u64 = 0;
        {
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            const tx = try writer.begin(.read_write);
            var value = Customer{ .name = "dot", .credit_limit = 5 };
            var buf: std.ArrayList(u8) = .empty;
            try zom.codec.encode(Customer, a, &value, &buf);
            const r = try tx.create(class_id, layout, buf.items);
            created = r.serial;
            _ = try tx.commit(null);
        }
        {
            const tx = try writer.begin(.read_write);
            try tx.delete(created);
            _ = try tx.commit(null);
        }
        {
            const tx = try writer.begin(.read_write);
            try tx.emitEvent("orders.placed", "payload");
            _ = try tx.commit(null);
        }

        // Draining until quiet: every event kind must have arrived.
        var saw_changed = false;
        var saw_deleted = false;
        var saw_topic = false;
        var rounds: usize = 0;
        while (rounds < 20 and !(saw_changed and saw_deleted and saw_topic)) : (rounds += 1) {
            var batch = try watcher.pollNotifications(300);
            defer batch.deinit(watcher.arena_state.allocator());
            for (batch.items) |n| {
                switch (n.kind) {
                    .object_changed => {
                        if (n.class_id == class_id and n.serial == created) saw_changed = true;
                    },
                    .object_deleted => {
                        if (n.serial == created) saw_deleted = true;
                    },
                    .topic_event => {
                        if (std.mem.eql(u8, n.topic, "orders.placed")) saw_topic = true;
                    },
                    else => {},
                }
            }
        }
        try std.testing.expect(saw_changed);
        try std.testing.expect(saw_deleted);
        try std.testing.expect(saw_topic);
    }

    env.server.stop();
    env.db.close();
}

const Tagged = struct {
    pub const zom = .{
        .class_id = 9402,
        .layout_version = 1,
        .property_ids = .{},
    };
};

test "wire notifications: poll without subscribing is refused; teardown on disconnect" {
    var env = try Env.init();
    defer env.deinit();

    // No subscription: poll_notifications is refused.
    {
        const c = try env.client();
        defer c.close();
        try std.testing.expectError(error.PermissionDenied, c.pollNotifications(50));
    }

    // A subscription ends with the connection: after the subscriber
    // disconnects, the server's queue reports no subscribers (the
    // teardown removed the registration).
    {
        const watcher = try env.client();
        try watcher.subscribeNotifications(.all);
        try std.testing.expectEqual(@as(u32, 1), (try env.db.inspect()).notification_subscribers);
        watcher.close();

        // The connection thread detaches; give teardown a moment, then
        // verify the registration is gone.
        var seen: u32 = 1;
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            seen = (try env.db.inspect()).notification_subscribers;
            if (seen == 0) break;
            zom.sleepMs(5);
        }
        try std.testing.expectEqual(@as(u32, 0), seen);
    }

    env.server.stop();
    env.db.close();
}

test "wire notifications: resync indication on staged-buffer overflow" {
    var env = try Env.init();
    defer env.deinit();

    {
        const watcher = try env.client();
        defer watcher.close();
        const writer = try env.client();
        defer writer.close();

        // .object target on a serial we then hammer: the queue's OWN
        // resync path (queue overflow) is hard to hit at capacity 1024,
        // so overflow the CONNECTION's staged buffer instead — the
        // watcher never polls while 256+ hints arrive, forcing the
        // per-connection drop-oldest + latch.
        const target_serial: u64 = 777_001;
        try watcher.subscribeNotifications(.{ .object = target_serial });

        var i: usize = 0;
        while (i < 300) : (i += 1) {
            env.db.notifications.enqueue(.{
                .kind = .object_changed,
                .serial = target_serial,
                .commit_sequence = @intCast(i + 1),
                .class_id = class_id,
            });
            env.db.notifications.dispatch();
        }

        var batch = try watcher.pollNotifications(2000);
        defer batch.deinit(watcher.arena_state.allocator());
        try std.testing.expect(batch.resync);
        // The oldest hints were dropped: delivered count is bounded by
        // the staged capacity, not the 300 enqueued.
        try std.testing.expect(batch.items.len <= 256);
    }

    env.server.stop();
    env.db.close();
}
