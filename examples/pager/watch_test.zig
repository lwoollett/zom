//! watch_test.zig — the change-stream consumer from examples/pager/watch.zig,
//! tested against a real authority (the logic, not the stdio printer).
//!
//! Mode 1 (live tail): subscribe FIRST — commits before the subscription
//! point are skipped by the stream; commits after it are delivered with
//! the right serials, and the client's cache is pruned by the batches.
//!
//! Mode 2 (replay-then-subscribe): refreshChanges() drains the whole
//! backlog first (pruning the cache from batch contents), so an incident
//! committed while the watcher was disconnected is seen BEFORE the
//! subscription opens, and the subscription point equals the replay
//! position — no gap, live delivery resumes seamlessly.

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");

const token: [16]u8 = @splat(0x70);

var env_counter: u32 = 0;

const Env = struct {
    path: [:0]u8,
    db: *zom.Database,
    server: *zom.Server,

    fn init() !Env {
        env_counter += 1;
        const path = try std.fmt.allocPrintSentinel(
            std.testing.allocator,
            "/tmp/zom-pager-watch-{d}-{d}.db",
            .{ env_counter, zom.monotonicNanos() },
            0,
        );
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        errdefer db.close();
        try model.registerClasses(db);
        try model.ensureTeam(db);
        const server = try zom.Server.startOn(std.testing.allocator, db, token, 0);
        return .{ .path = path, .db = db, .server = server };
    }

    fn deinit(self: *Env) void {
        self.server.stop();
        self.db.close();
        std.testing.allocator.free(self.path);
    }

    fn client(self: *Env) !*zom.Client {
        return zom.Client.connect(std.testing.allocator, "127.0.0.1", self.server.port(), token);
    }
};

fn expectRaised(outcome: model.RaiseOutcome) !u64 {
    return switch (outcome) {
        .raised => |s| s,
        else => {
            std.debug.print("unexpected raise outcome\n", .{});
            return error.TestUnexpectedResult;
        },
    };
}

test "watch live tail: subscribe first — pre-subscribe commits skipped, post-subscribe delivered" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();

    // A commit BEFORE the watcher exists (seq 1).
    const client = try env.client();
    defer client.close();
    _ = try expectRaised(try model.raise(client, a, "P1-1", 1, "before the watcher"));

    // The watcher: bounded cache, subscribe FIRST (live-tail mode).
    // The subscription point is the authority's CURRENT committed
    // sequence (the team seed + this raise; never assume absolute
    // numbers — count every commit including setup ones).
    const watcher = try env.client();
    defer watcher.close();
    watcher.setCacheLimit(128);
    const start = try watcher.subscribeChanges();
    try std.testing.expectEqual(watcher.last_change_seq, start);
    try std.testing.expect(start >= 2);

    // A commit AFTER the subscription point: delivered, as the NEXT
    // sequence after the subscription point.
    _ = try expectRaised(try model.raise(client, a, "P2-2", 2, "after the watcher"));
    const batches = try watcher.pollChanges(2000);
    defer batches.deinit(watcher.arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), batches.items.len);
    try std.testing.expectEqual(start + 1, batches.items[0].sequence);
    // The batch carries the incident's serial; the cache was pruned by
    // pollChanges, so the follow-up read is an authoritative MISS.
    try std.testing.expect(batches.items[0].changed_serials.len >= 1);
    try std.testing.expectEqual(@as(usize, 0), watcher.cacheCount());

    // A quiet poll times out with no batches (the idle path).
    const idle = try watcher.pollChanges(50);
    defer idle.deinit(watcher.arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 0), idle.items.len);
}

test "watch replay mode: refreshChanges drains the backlog, then subscribe resumes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();

    // Two incidents committed while no watcher is connected (seq 1, 2).
    const client = try env.client();
    defer client.close();
    const s1 = try expectRaised(try model.raise(client, a, "P1-10", 1, "missed one"));
    const s2 = try expectRaised(try model.raise(client, a, "P1-11", 1, "missed two"));

    // The watcher REPLAYS first: the backlog is drained, the cache
    // pruned from the batch contents, the position lands on the
    // authority's current sequence.
    const watcher = try env.client();
    defer watcher.close();
    watcher.setCacheLimit(128);
    try watcher.refreshChanges();
    try std.testing.expect(watcher.last_change_seq >= 2);
    try std.testing.expectEqual(@as(usize, 0), watcher.cacheCount());

    // Subscribing now adopts the SAME position — no gap declared.
    const start = try watcher.subscribeChanges();
    try std.testing.expectEqual(watcher.last_change_seq, start);
    try std.testing.expect(watcher.isCoherent());

    // The replayed objects are readable (fresh from the authority, not
    // the pruned cache).
    {
        const tx = try watcher.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const r1 = try tx.read(s1);
        const inc1 = try zom.codec.decode(model.Incident, r1.payload, a);
        try std.testing.expectEqualStrings("missed one", inc1.title);
        const r2 = try tx.read(s2);
        const inc2 = try zom.codec.decode(model.Incident, r2.payload, a);
        try std.testing.expectEqualStrings("missed two", inc2.title);
    }

    // Live delivery resumes seamlessly from the replay point: the next
    // sequence after the subscription point.
    _ = try expectRaised(try model.raise(client, a, "P3-12", 3, "live again"));
    const batches = try watcher.pollChanges(2000);
    defer batches.deinit(watcher.arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), batches.items.len);
    try std.testing.expectEqual(start + 1, batches.items[0].sequence);
}
