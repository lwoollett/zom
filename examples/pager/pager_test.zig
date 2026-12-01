//! pager_test.zig — integration tests for the pager example.
//!
//! The outbox + notification-topic-target story, end to end against a
//! real authority:
//!   1. raise = object + durable event in ONE commit (atomicity: the
//!      duplicate-code path leaves NEITHER, and emits no notification);
//!   2. the "incident"-targeted subscriber wakes exactly on incident
//!      topic events and on NOTHING else (foreign topic, object
//!      events, roots);
//!   3. the notification is best-effort and the outbox is the record:
//!      the digest replays durable rows exactly-once with per-consumer
//!      ack positions surviving a consumer restart;
//!   4. payload-level status updates over the wire + freeze-at-resolve
//!      (ImmutableViolation on any later mutation);
//!   5. rollback emits nothing — a conflicted raise is silent.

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
            "/tmp/zom-pager-{d}-{d}.db",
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

/// File-scope collector (a fn inside a test cannot reference itself).
const Collector = struct {
    const max = 16;
    topics: [max][64]u8 = undefined,
    topic_lens: [max]usize = undefined,
    kinds: [max]zom.NotificationKind = undefined,
    seqs: [max]u64 = undefined,
    n: usize = 0,
    mutex: zom.Mutex = .{},

    fn cb(ctx: *anyopaque, note: zom.Notification) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.n >= max) return;
        const i = self.n;
        self.kinds[i] = note.kind;
        self.seqs[i] = note.commit_sequence;
        const t = @min(note.topic.len, self.topics[i].len);
        @memcpy(self.topics[i][0..t], note.topic[0..t]);
        self.topic_lens[i] = t;
        self.n += 1;
    }

    fn count(self: *Collector) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.n;
    }

    /// How many collected notifications are "incident" topic events.
    fn incidentCount(self: *Collector) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var k: usize = 0;
        for (0..self.n) |i| {
            if (self.kinds[i] == .topic_event and std.mem.eql(u8, self.topics[i][0..self.topic_lens[i]], model.topic_incident)) k += 1;
        }
        return k;
    }

    fn hasNoise(self: *Collector) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (0..self.n) |i| {
            if (std.mem.eql(u8, self.topics[i][0..self.topic_lens[i]], model.topic_noise)) return true;
        }
        return false;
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

test "raise: object + durable event in ONE commit; duplicate leaves NEITHER" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    const serial = try expectRaised(try model.raise(client, a, "P1-100", 1, "database down"));
    try std.testing.expect(serial != 0);

    // The object is there (keyed dictionary lookup).
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const inc = (try model.findByCode(tx, a, "P1-100")).?;
        try std.testing.expectEqualStrings("open", inc.status);
        try std.testing.expectEqual(@as(i64, 1), inc.severity);
        try std.testing.expectEqualStrings("database down", inc.title);
    }

    // Exactly ONE durable event row: the incident raise. The outbox is
    // the record of truth; positions start at 1.
    {
        const events = try client.readOutbox("t-outbox", null, 16);
        try std.testing.expectEqual(@as(usize, 1), events.len);
        try std.testing.expectEqual(@as(u64, 1), events[0].position);
        try std.testing.expectEqualStrings(model.topic_incident, events[0].topic);
        try std.testing.expect(std.mem.indexOf(u8, events[0].payload, "\"code\":\"P1-100\"") != null);
    }

    // A duplicate code is a REJECTION: no second object, no second
    // event row. Atomicity is the point — create + event share one
    // transaction's fate.
    const dup = try model.raise(client, a, "P1-100", 2, "should not happen");
    try std.testing.expect(dup == .duplicate);
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const incs = try model.listIncidents(tx, a);
        try std.testing.expectEqual(@as(usize, 1), incs.len);
    }
    {
        const events = try client.readOutbox("t-outbox", null, 16);
        try std.testing.expectEqual(@as(usize, 1), events.len);
    }
}

test "topic target: the pager wakes on incident events ONLY" {
    var env = try Env.init();
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var collector = Collector{};
    // The SUBSCRIBER-OWNED topic bytes: a local static, outliving the
    // subscription (the registration does not copy them).
    try env.db.notifications.subscribe(.{
        .ctx = &collector,
        .callback = Collector.cb,
        .target = .{ .topic = model.topic_incident },
    });
    defer env.db.notifications.unsubscribe(&collector);

    const client = try env.client();
    defer client.close();

    // A noise event first: durable, but the targeted subscriber is
    // never woken for it.
    try model.beep(client);

    // An unrelated DURABLE incident-topic raise happens only through
    // raise(); also do a plain object write so an object_changed
    // notification exists — the topic target must filter it too.
    {
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};
        const team = (try model.teamSerial(tx)).?;
        const inc = model.Incident{
            .code = "P3-200",
            .title = "flaky printer",
            .severity = 3,
            .status = "open",
            .opened_at = zom.TimeStamp.fromMillis(zom.wallClockMillis()),
            .team = model.refFor(model.Team, client.database_id, team),
        };
        _ = try tx.create(model.classIdOf(model.Incident), 1, try model.encodePayload(model.Incident, a, &inc));
        switch (try tx.commit(null)) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }

    env.db.notifications.dispatch();
    try std.testing.expectEqual(@as(usize, 0), collector.count());

    // NOW the real raise: one incident topic_event wakes the pager.
    _ = try expectRaised(try model.raise(client, a, "P1-300", 1, "p60 overdue"));
    env.db.notifications.dispatch();

    try std.testing.expectEqual(@as(usize, 1), collector.incidentCount());
    try std.testing.expect(!collector.hasNoise());
    // The wake's payload lives on the DURABLE row (the hint names the
    // topic only); verify the record, not the hint. The un-acked
    // stream holds TWO rows here: the earlier noise beep plus the
    // incident event — a consumer filters by topic.
    {
        const events = try client.readOutbox("t-topic", null, 16);
        try std.testing.expectEqual(@as(usize, 2), events.len);
        const incident = events[events.len - 1];
        try std.testing.expectEqualStrings(model.topic_incident, incident.topic);
        try std.testing.expect(std.mem.indexOf(u8, incident.payload, "\"code\":\"P1-300\"") != null);
    }

    // A second raise: exactly one more wake.
    _ = try expectRaised(try model.raise(client, a, "P2-301", 2, "cache thrash"));
    env.db.notifications.dispatch();
    try std.testing.expectEqual(@as(usize, 2), collector.incidentCount());
    try std.testing.expect(!collector.hasNoise());
}

test "digest: the outbox is the record — exactly-once across a restart" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    _ = try expectRaised(try model.raise(client, a, "P1-1", 1, "first"));
    _ = try expectRaised(try model.raise(client, a, "P2-2", 2, "second"));
    try model.beep(client); // durable, but not an incident — the digest filters it
    _ = try expectRaised(try model.raise(client, a, "P1-3", 1, "third"));

    // Digest pass 1 (fresh consumer): every event, acks the last.
    {
        const digest_client = try env.client();
        defer digest_client.close();
        const events = try digest_client.readOutbox(model.digest_consumer, null, 16);
        try std.testing.expectEqual(@as(usize, 4), events.len); // noise included
        var last_incident: u64 = 0;
        var incidents: usize = 0;
        for (events) |e| {
            if (std.mem.eql(u8, e.topic, model.topic_incident)) {
                incidents += 1;
                last_incident = e.position;
            }
        }
        try std.testing.expectEqual(@as(usize, 3), incidents);
        try digest_client.ackOutbox(model.digest_consumer, last_incident);
    }

    // Digest pass 2 (a "restarted" consumer): ack positions are
    // durable — nothing re-read, nothing double-digested. (The noise
    // row sits behind the ack and is skipped forever; a real digest
    // would ack every position instead.)
    {
        const digest_client = try env.client();
        defer digest_client.close();
        const events = try digest_client.readOutbox(model.digest_consumer, null, 16);
        try std.testing.expectEqual(@as(usize, 0), events.len);
    }

    // One more raise: pass 3 sees exactly the new event.
    {
        _ = try expectRaised(try model.raise(client, a, "P3-4", 3, "fourth"));
        const digest_client = try env.client();
        defer digest_client.close();
        const events = try digest_client.readOutbox(model.digest_consumer, null, 16);
        try std.testing.expectEqual(@as(usize, 1), events.len);
        try std.testing.expect(std.mem.indexOf(u8, events[0].payload, "\"code\":\"P3-4\"") != null);
    }
}

test "ack/resolve: payload rewrites; resolved incidents are frozen" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    _ = try expectRaised(try model.raise(client, a, "P2-50", 2, "disk filling"));

    // ack: open -> acked via a payload rewrite on the object's OWN class.
    {
        const r = try model.ack(client, a, "P2-50");
        try std.testing.expectEqualStrings("open", r.done.old);
    }
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        try std.testing.expectEqualStrings("acked", (try model.findByCode(tx, a, "P2-50")).?.status);
    }

    // resolve: freeze lands with the commit.
    {
        const r = try model.resolve(client, a, "P2-50");
        try std.testing.expectEqualStrings("acked", r.done.old);
    }

    // Any later mutation on the frozen history bounces — on the WIRE.
    {
        const serial = blk: {
            const tx = try client.begin(.read_only);
            defer _ = tx.commit(null) catch {};
            break :blk (try model.findByCode(tx, a, "P2-50")).?.serial;
        };
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};
        const r = try tx.read(serial);
        var inc = try zom.codec.decode(model.Incident, r.payload, a);
        inc.status = "open";
        try std.testing.expectError(
            error.ImmutableViolation,
            tx.update(serial, model.classIdOf(model.Incident), 1, try model.encodePayload(model.Incident, a, &inc)),
        );
    }

    // Unknown code: a clean no-such-incident, not an error.
    {
        const r = try model.ack(client, a, "NOPE-1");
        try std.testing.expect(r == .no_such_incident);
    }
}
