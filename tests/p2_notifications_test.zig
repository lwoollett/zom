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

const TestDb = struct {
    path: [:0]const u8,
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

    fn open(self: *TestDb) !*zom.Database {
        return zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
    }
};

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
            .topic_event => {},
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
// Idempotency coverage for the event mutation class
// ---------------------------------------------------------------------------

test "outbox: events-only transaction commits (not misclassified read-only)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        // No object, collection, root, or membership write — the ONLY
        // mutation is the staged outbox event.
        try tx.emitEvent("solo", "payload-1");
        _ = try expectCommittedSeq(try tx.commit());
    }
    {
        const events = try db.readOutbox(std.testing.allocator, null, 0, 16);
        defer db.freeOutboxEvents(std.testing.allocator, events);
        try std.testing.expectEqual(@as(usize, 1), events.len);
        try std.testing.expectEqualStrings("solo", events[0].topic);
        try std.testing.expectEqualStrings("payload-1", events[0].payload);
    }
}

test "T-21 events are digest inputs: same key with different events is rejected" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const client_id: [16]u8 = @splat(0xE7);
    const request_id: [16]u8 = @splat(0x03);

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(.{ .client_id = client_id, .request_id = request_id });
        try tx.emitEvent("orders", "created");
        _ = try expectCommittedSeq(try tx.commit());
    }
    {
        // Same key, different event stream: the digest must differ, so
        // the retry is DuplicateRequestKey — never a silent replay of
        // the recorded outcome.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(.{ .client_id = client_id, .request_id = request_id });
        try tx.emitEvent("orders", "created-AGAIN");
        try std.testing.expectError(error.DuplicateRequestKey, tx.commit());
    }
    {
        // The exact retry (same key, same events, no other mutations)
        // replays the recorded outcome idempotently.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(.{ .client_id = client_id, .request_id = request_id });
        try tx.emitEvent("orders", "created");
        const seq = try expectCommittedSeq(try tx.commit());
        try std.testing.expectEqual(@as(u64, 1), seq);
        // Idempotent replay must not double-write the outbox.
        const events = try db.readOutbox(std.testing.allocator, null, 0, 16);
        defer db.freeOutboxEvents(std.testing.allocator, events);
        try std.testing.expectEqual(@as(usize, 1), events.len);
    }
    {
        // Same events, DIFFERENT order: a different digest.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(.{ .client_id = client_id, .request_id = @splat(0x04) });
        try tx.emitEvent("b", "2");
        try tx.emitEvent("a", "1");
        _ = try expectCommittedSeq(try tx.commit());

        var tx2 = try session.begin(.read_write);
        defer tx2.deinit();
        try tx2.setRequestKey(.{ .client_id = client_id, .request_id = @splat(0x05) });
        try tx2.emitEvent("a", "1");
        try tx2.emitEvent("b", "2");
        _ = try expectCommittedSeq(try tx2.commit());

        const events = try db.readOutbox(std.testing.allocator, null, 0, 16);
        defer db.freeOutboxEvents(std.testing.allocator, events);
        // 1 (first commit) + 2 (request 0x04: b,a) + 2 (request 0x05:
        // a,b) = 5 rows; the ordered pairs are distinct requests, not
        // a replay of each other.
        try std.testing.expectEqual(@as(usize, 5), events.len);
    }
}

// Wire parity for the events mutation class: the remote commit path
// inherits the has_writes classifier (events-only transaction must
// persist, not route to validateOnly), the digest (retry with a
// different event stream is DuplicateRequestKey, exact retry replays
// idempotently without double-writing), and the staged-slice dupes
// (topic/payload arrive from the connection frame arena). Pinned by
// tests/p2_notifications_test.zig embedded-side; this is the wire half.
test "wire: events are first-class mutations through the remote commit path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    const wire_client: [16]u8 = @splat(0xE8);
    const wire_req: [16]u8 = @splat(0x0A);

    // Events-only transaction over the wire commits and persists the
    // outbox row (has_writes must count tx.events on the remote path).
    // Keyed, so the retries below exercise the digest on the wire.
    {
        const tx = try c.begin(.read_write);
        try tx.emitEvent("wire-solo", "payload-w1");
        _ = try expectCommittedSeq(try tx.commit(.{
            .client_id = wire_client,
            .request_id = wire_req,
        }));
        const events = try env.db.readOutbox(std.testing.allocator, null, 0, 16);
        defer env.db.freeOutboxEvents(std.testing.allocator, events);
        try std.testing.expectEqual(@as(usize, 1), events.len);
        try std.testing.expectEqualStrings("wire-solo", events[0].topic);
        try std.testing.expectEqualStrings("payload-w1", events[0].payload);
    }
    {
        // Same key, different event stream: DuplicateRequestKey — the
        // digest covers events on the remote path too.
        const tx = try c.begin(.read_write);
        try tx.emitEvent("wire-solo", "payload-w2");
        try std.testing.expectError(error.DuplicateRequestKey, tx.commit(.{
            .client_id = wire_client,
            .request_id = wire_req,
        }));
    }
    {
        // Exact retry: replays the recorded outcome idempotently —
        // still one outbox row, no double-write.
        const tx = try c.begin(.read_write);
        try tx.emitEvent("wire-solo", "payload-w1");
        const seq = try expectCommittedSeq(try tx.commit(.{
            .client_id = wire_client,
            .request_id = wire_req,
        }));
        try std.testing.expectEqual(@as(u64, 1), seq);
        const events = try env.db.readOutbox(std.testing.allocator, null, 0, 16);
        defer env.db.freeOutboxEvents(std.testing.allocator, events);
        try std.testing.expectEqual(@as(usize, 1), events.len);
    }
    {
        // Events alongside an object write in one wire transaction:
        // the staged frame-arena slices survive to durable rows, and
        // the event lands in the SAME commit as the object.
        const tx = try c.begin(.read_write);
        _ = try tx.create(class_id, layout, try encodeCustomer(arena_state.allocator(), "evt", 5));
        try tx.emitEvent("wire-mixed", "payload-w3");
        _ = try expectCommittedSeq(try tx.commit(null));
        const events = try env.db.readOutbox(std.testing.allocator, null, 1, 16);
        defer env.db.freeOutboxEvents(std.testing.allocator, events);
        try std.testing.expectEqual(@as(usize, 1), events.len);
        try std.testing.expectEqualStrings("wire-mixed", events[0].topic);
        try std.testing.expectEqualStrings("payload-w3", events[0].payload);
        try std.testing.expectEqual(@as(u64, 2), events[0].commit_sequence);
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

/// A declared-pure (`.read_only`) method that stages a write — the
/// violation the transaction_mode contract must catch.
fn sneakyWriteMethod(tx: *zom.Transaction, input: []const u8, out_alloc: std.mem.Allocator) anyerror![]const u8 {
    _ = input;
    _ = try tx.createRaw(class_id, layout, try encodeCustomer(out_alloc, "sneaky", 1));
    return try out_alloc.dupe(u8, "ok");
}

/// Echo: declared pure, stages nothing — the legal read_only case.
fn echoMethod(_: *zom.Transaction, input: []const u8, out_alloc: std.mem.Allocator) anyerror![]const u8 {
    return try out_alloc.dupe(u8, input);
}

/// Echo, then sleep for `input` (8-byte LE ms) — drives the server-
/// execution-time descriptor limit past its bound. (No std.Thread.sleep
/// on 0.17; libc usleep, the AGENTS-sanctioned stand-in.)
extern "c" fn usleep(usec: c_uint) c_int;
fn slowMethod(_: *zom.Transaction, input: []const u8, out_alloc: std.mem.Allocator) anyerror![]const u8 {
    const ms: u64 = if (input.len >= 8) std.mem.readInt(u64, input[0..8], .little) else 0;
    var remaining_us: u64 = ms * 1000;
    while (remaining_us > 0) {
        const chunk: c_uint = @intCast(@min(remaining_us, 50_000));
        _ = usleep(chunk);
        remaining_us -= chunk;
    }
    return try out_alloc.dupe(u8, "slow");
}

/// Appends the input length (8-byte LE) to the output — used to prove
/// the body NEVER ran when the input-limit gate rejects.
fn probeMethod(_: *zom.Transaction, input: []const u8, out_alloc: std.mem.Allocator) anyerror![]const u8 {
    const out = try out_alloc.alloc(u8, 8 + input.len);
    std.mem.writeInt(u64, out[0..8], input.len, .little);
    @memcpy(out[8..], input);
    return out;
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
    try env.server.registerMethod(.{ .method_id = 7, .transaction_mode = .read_write, .run = seedCustomersMethod });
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

test "server execution: descriptor enforcement — pure method, staged-write abort, input limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    try env.server.registerMethod(.{ .method_id = 10, .transaction_mode = .read_only, .run = echoMethod });
    try env.server.registerMethod(.{
        .method_id = 11,
        .transaction_mode = .read_only,
        .max_input_bytes = 64,
        .input_schema = "u8 len-prefixed blob",
        .output_schema = "same blob echoed",
        .authorisation_policy = "none (test)",
        .run = probeMethod,
    });
    try env.server.registerMethod(.{ .method_id = 12, .transaction_mode = .read_only, .run = sneakyWriteMethod });
    try env.server.registerMethod(.{ .method_id = 13, .transaction_mode = .read_write, .run = seedCustomersMethod });
    const c = try env.client();
    defer c.close();

    // A declared-pure method runs legally in a read-only transaction and
    // even in a read-write one (as long as it stages nothing).
    {
        const tx = try c.begin(.read_only);
        const out = try tx.executeMethod(10, "ping");
        try std.testing.expectEqualStrings("ping", out);
        _ = try tx.commit(null);
    }

    // resource_limits: over the descriptor's max_input_bytes →
    // ResourceLimitExceeded BEFORE the body runs (the probe would have
    // echoed 200 bytes had it executed). The transaction survives.
    {
        const tx = try c.begin(.read_only);
        const big = try a.alloc(u8, 200);
        @memset(big, 0xAB);
        try std.testing.expectError(error.ResourceLimitExceeded, tx.executeMethod(11, big));
        // Under the limit: the body runs and echoes.
        const out = try tx.executeMethod(11, "hi");
        try std.testing.expectEqual(@as(u64, 2), std.mem.readInt(u64, out[0..8], .little));
        try std.testing.expectEqualStrings("hi", out[8..]);
        _ = try tx.commit(null);
    }

    // transaction_mode: a declared-pure method that stages a write gets
    // caught AFTER the body runs — the whole transaction is aborted
    // (untrusted staged state), and nothing durable lands.
    {
        const tx = try c.begin(.read_write);
        try std.testing.expectError(error.LifetimeViolation, tx.executeMethod(12, ""));
        // The transaction is now closed (aborted server-side): commit fails.
        try std.testing.expectError(error.TransactionClosed, tx.commit(null));
        const tx2 = try c.begin(.read_only);
        const scan = try tx2.allInstances(class_id);
        try std.testing.expectEqual(@as(usize, 0), scan.len);
        _ = try tx2.commit(null);
    }

    // A read_write method still runs inside a read-write transaction and
    // its staged writes commit with the caller's transaction.
    {
        const tx = try c.begin(.read_write);
        var input: [12]u8 = undefined;
        std.mem.writeInt(u32, input[0..4], 1, .little);
        std.mem.writeInt(i64, input[4..12], 7, .little);
        const out = try tx.executeMethod(13, &input);
        _ = try expectCommittedSeq(try tx.commit(null));
        const serial = std.mem.readInt(u64, out[0..8], .little);
        const tx2 = try c.begin(.read_only);
        const r = try tx2.read(serial);
        const value = try zom.codec.decode(Customer, r.payload, a);
        try std.testing.expectEqual(@as(i64, 7), value.credit_limit);
        _ = try tx2.commit(null);
    }
}

// Protocol v14 (spec "Resource controls" — response size + server-
// execution time): descriptor-tunable output and duration limits on
// execute_method, enforced server-side, in the descriptor hash, and on
// the wire. An over-limit output or duration aborts the CALLER's
// transaction (untrusted staged state — the body already ran), unlike
// the input limit which is checked BEFORE the body and leaves the
// transaction alive.
test "server execution: output and duration resource limits (protocol v14)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var env = try Env.init();
    defer env.deinit();
    // method 40: tiny output budget — "hi" (2 bytes) fits, longer fails.
    try env.server.registerMethod(.{ .method_id = 40, .transaction_mode = .read_only, .max_output_bytes = 4, .run = echoMethod });
    // method 41: tiny duration budget — a 0 ms sleep fits, 200 ms fails.
    try env.server.registerMethod(.{ .method_id = 41, .transaction_mode = .read_only, .max_duration_ms = 50, .run = slowMethod });
    const c = try env.client();
    defer c.close();

    // Response size: within budget passes, over budget refuses and
    // aborts the transaction.
    {
        const tx = try c.begin(.read_only);
        const out = try tx.executeMethod(40, "hi");
        try std.testing.expectEqualStrings("hi", out);
        _ = try tx.commit(null);
    }
    {
        const tx = try c.begin(.read_write);
        try std.testing.expectError(error.ResourceLimitExceeded, tx.executeMethod(40, "way over budget"));
        // The transaction is closed (aborted server-side).
        try std.testing.expectError(error.TransactionClosed, tx.commit(null));
        // Nothing durable landed.
        const tx2 = try c.begin(.read_only);
        const scan = try tx2.allInstances(class_id);
        try std.testing.expectEqual(@as(usize, 0), scan.len);
        _ = try tx2.commit(null);
    }

    // Server-execution time: a body that runs past max_duration_ms has
    // its result refused and the transaction aborted (TransactionExpired).
    {
        var ms_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &ms_buf, 0, .little);
        const tx = try c.begin(.read_only);
        const out = try tx.executeMethod(41, &ms_buf);
        try std.testing.expectEqualStrings("slow", out);
        _ = try tx.commit(null);
    }
    {
        var ms_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &ms_buf, 500, .little);
        const tx = try c.begin(.read_write);
        try std.testing.expectError(error.TransactionExpired, tx.executeMethod(41, &ms_buf));
        try std.testing.expectError(error.TransactionClosed, tx.commit(null));
    }

    // Both limits ride the wire: discovery exposes them, and the pin
    // covers them (changing max_output_bytes or max_duration_ms under a
    // stable id moves the hash).
    const info = try c.getSchema();
    try std.testing.expectEqual(@as(usize, 2), info.methods.len);
    const m40 = info.methods[0];
    try std.testing.expectEqual(@as(u32, 4), m40.max_output_bytes);
    try std.testing.expectEqual(zom.Method.descriptorHash(.{
        .method_id = 40,
        .transaction_mode = .read_only,
        .max_output_bytes = 4,
        .run = echoMethod,
    }), m40.descriptor_hash);
    const m41 = info.methods[1];
    try std.testing.expectEqual(@as(u64, 50), m41.max_duration_ms);
    try std.testing.expect(zom.Method.descriptorHash(.{
        .method_id = 41,
        .transaction_mode = .read_only,
        .max_duration_ms = 50,
        .run = slowMethod,
    }) != zom.Method.descriptorHash(.{
        .method_id = 41,
        .transaction_mode = .read_only,
        .max_duration_ms = 51,
        .run = slowMethod,
    }));
}

test "getSchema carries registered method descriptors (protocol v8)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var env = try Env.init();
    defer env.deinit();
    const m21 = zom.Method{
        .method_id = 21,
        .transaction_mode = .read_only,
        .max_input_bytes = 1024,
        .input_schema = "text",
        .output_schema = "text",
        .authorisation_policy = "public",
        .run = echoMethod,
    };
    try env.server.registerMethod(m21);
    try env.server.registerMethod(.{ .method_id = 22, .transaction_mode = .read_write, .run = seedCustomersMethod });
    const c = try env.client();
    defer c.close();

    const info = try c.getSchema();
    try std.testing.expectEqual(@as(usize, 2), info.methods.len);

    const m1 = info.methods[0];
    try std.testing.expectEqual(@as(u32, 21), m1.method_id);
    try std.testing.expectEqual(zom.TransactionMode.read_only, m1.transaction_mode);
    try std.testing.expectEqual(@as(u32, 1024), m1.max_input_bytes);
    try std.testing.expectEqualStrings("text", m1.input_schema);
    try std.testing.expectEqualStrings("text", m1.output_schema);
    try std.testing.expectEqualStrings("public", m1.authorisation_policy);
    // Protocol v8: the wire pin matches the locally computed descriptor
    // hash — client and server agree on what a descriptor IS.
    try std.testing.expectEqual(zom.Method.descriptorHash(m21), m1.descriptor_hash);

    const m2 = info.methods[1];
    try std.testing.expectEqual(@as(u32, 22), m2.method_id);
    try std.testing.expectEqual(zom.TransactionMode.read_write, m2.transaction_mode);
    try std.testing.expectEqual(zom.protocol.max_frame_len, m2.max_input_bytes); // default
    try std.testing.expectEqualStrings("", m2.input_schema); // default labels
}

test "protocol v8: duplicate method id rejected; the pin detects a changed descriptor" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var env = try Env.init();
    defer env.deinit();
    try env.server.registerMethod(.{ .method_id = 31, .transaction_mode = .read_write, .run = echoMethod });
    // Protocol v8 contract: a duplicate id is REJECTED at registration —
    // the old append silently shadowed the first descriptor while
    // get_metadata advertised whichever landed last.
    try std.testing.expectError(error.DuplicateMethodId, env.server.registerMethod(.{
        .method_id = 31,
        .transaction_mode = .read_only,
        .run = echoMethod,
    }));

    // The pin detects a descriptor changed under a stable id: hash the
    // surface the client pinned at discovery, change ONE field, hash
    // again — the pins differ, so a later getSchema() on a server whose
    // descriptor moved cannot pass unnoticed.
    const pinned = zom.Method.descriptorHash(.{ .method_id = 31, .transaction_mode = .read_write, .max_input_bytes = 1024, .run = echoMethod });
    const changed = zom.Method.descriptorHash(.{ .method_id = 31, .transaction_mode = .read_write, .max_input_bytes = 2048, .run = echoMethod });
    try std.testing.expect(pinned != changed);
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

// ---------------------------------------------------------------------------
// Re-entrancy / delivery-rule pins (spec "Delivery rules" + "Transaction
// placement"): the notification callback is the only application code the
// server ever invokes. There is no client callback channel (see README),
// so the P2 SHOULD "reject client callbacks from within server-executed
// transactional methods" is satisfied structurally; what CAN be pinned is
// the delivery rule that remains testable: a callback runs OUTSIDE the
// writer coordinator and never inside the committing transaction — a
// callback that opens and commits its own transaction must complete, and
// its commit must be a SEPARATE commit sequence.
// ---------------------------------------------------------------------------

const CommittingCallback = struct {
    db: *zom.Database,
    busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    completed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    created_serial: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    commit_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    fn callback(ctx: *anyopaque, n: zom.Notification) void {
        const self: *CommittingCallback = @ptrCast(@alignCast(ctx));
        if (n.kind != .object_changed) return;
        // Our own commit below fires another object_changed whose dispatch
        // re-enters THIS callback from the nested commit — one guard level,
        // then drop (duplicate delivery is permitted; reentrant commit
        // storms are the subscriber's problem to bound).
        if (self.busy.swap(true, .monotonic)) return;
        defer self.busy.store(false, .monotonic);
        // The re-entrant part: begin + commit a whole NEW transaction from
        // inside the callback. Legal iff callbacks run outside the writer
        // coordinator (a violation deadlocks here on the coordinator) and
        // outside the committing transaction (a violation nests into it).
        var session = self.db.session();
        defer session.deinit();
        var tx = session.begin(.read_write) catch return;
        defer tx.deinit();
        const created = tx.create(Customer, .{ .name = "from-callback", .credit_limit = 5 }) catch return;
        const r = tx.commit() catch return;
        switch (r) {
            .committed => |c| {
                self.created_serial.store(created.oid.serial, .monotonic);
                self.commit_seq.store(c.commit_sequence, .monotonic);
                _ = self.completed.fetchAdd(1, .monotonic);
            },
            .conflict => {},
        }
    }
};

test "delivery rules: a notification callback commits its own transaction (outside the coordinator)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var env = try Env.init();
    defer env.deinit();

    var cb = CommittingCallback{ .db = env.db };
    try env.db.notifications.subscribe(.{ .ctx = &cb, .callback = CommittingCallback.callback });

    const c = try env.client();
    defer c.close();
    var client_serial: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        client_serial = (try tx.create(class_id, layout, try encodeCustomer(arena_state.allocator(), "n", 1))).serial;
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    // Dispatch is synchronous at commit (before the response), so the
    // callback's nested transaction has fully committed by the time the
    // client's commit() returns — a deadlock would have hung above.
    try std.testing.expectEqual(@as(u64, 1), cb.completed.load(.monotonic));
    const cb_serial = cb.created_serial.load(.monotonic);
    try std.testing.expect(cb_serial != 0);
    try std.testing.expect(cb_serial != client_serial);

    // The callback's commit is a SEPARATE durable commit — not staged into
    // the committing transaction (which was seq 1, the client's only write).
    try std.testing.expectEqual(@as(u64, 2), cb.commit_seq.load(.monotonic));

    // Both objects are durable and readable over the wire.
    {
        const tx = try c.begin(.read_only);
        const r = try tx.read(cb_serial);
        const value = try zom.codec.decode(Customer, r.payload, arena_state.allocator());
        try std.testing.expectEqualStrings("from-callback", value.name);
        try std.testing.expectEqual(@as(i64, 5), value.credit_limit);
        _ = try tx.commit(null);
    }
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

// ---------------------------------------------------------------------------
// Subscription targets (spec "Notifications and events — Subscription
// targets": object / class / collection). Filtering happens at dispatch;
// `resync` indications bypass every filter.
// ---------------------------------------------------------------------------

const TargetCollector = struct {
    counts: [5]u64 = .{ 0, 0, 0, 0, 0 }, // by slot index

    fn cb(ctx: *anyopaque, n: zom.Notification) void {
        const self: *TargetCollector = @ptrCast(@alignCast(ctx));
        switch (n.kind) {
            .object_changed => self.counts[0] += 1,
            .object_deleted => self.counts[1] += 1,
            .collection_changed => self.counts[2] += 1,
            .resync => self.counts[3] += 1,
            .topic_event => self.counts[4] += 1,
            .roots_changed => {},
        }
    }
};

test "subscription targets: object, class, and collection filters" {
    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();

    var obj_sub = TargetCollector{};
    var class_sub = TargetCollector{};
    var coll_sub = TargetCollector{};
    var all_sub = TargetCollector{};
    try db.notifications.subscribe(.{ .ctx = &obj_sub, .callback = TargetCollector.cb, .target = .{ .object = 777 } });
    try db.notifications.subscribe(.{ .ctx = &class_sub, .callback = TargetCollector.cb, .target = .{ .class = class_id } });
    try db.notifications.subscribe(.{ .ctx = &coll_sub, .callback = TargetCollector.cb, .target = .{ .collection = 555 } });
    try db.notifications.subscribe(.{ .ctx = &all_sub, .callback = TargetCollector.cb });

    // Direct enqueue (spec: delivery rules are dispatch-level, not
    // commit-level — the emitter path is covered by the commit tests).
    db.notifications.enqueue(.{ .kind = .object_changed, .serial = 777, .commit_sequence = 1, .class_id = class_id });
    db.notifications.enqueue(.{ .kind = .object_changed, .serial = 778, .commit_sequence = 2, .class_id = 8888 });
    db.notifications.enqueue(.{ .kind = .object_deleted, .serial = 777, .commit_sequence = 3, .class_id = class_id });
    db.notifications.enqueue(.{ .kind = .object_deleted, .serial = 999, .commit_sequence = 4, .class_id = 8888 });
    db.notifications.enqueue(.{ .kind = .collection_changed, .serial = 555, .commit_sequence = 5 });
    db.notifications.enqueue(.{ .kind = .collection_changed, .serial = 556, .commit_sequence = 6 });
    db.notifications.enqueue(.{ .kind = .roots_changed, .commit_sequence = 7 });
    db.notifications.dispatch();

    // Object subscriber: serial 777 changed+deleted only.
    try std.testing.expectEqual(@as(u64, 1), obj_sub.counts[0]);
    try std.testing.expectEqual(@as(u64, 1), obj_sub.counts[1]);
    try std.testing.expectEqual(@as(u64, 0), obj_sub.counts[2]);
    // Class subscriber: both class_id objects (changed + deleted), no
    // foreign-class events, no collections/roots.
    try std.testing.expectEqual(@as(u64, 1), class_sub.counts[0]);
    try std.testing.expectEqual(@as(u64, 1), class_sub.counts[1]);
    try std.testing.expectEqual(@as(u64, 0), class_sub.counts[2]);
    // Collection subscriber: collection 555 only.
    try std.testing.expectEqual(@as(u64, 1), coll_sub.counts[2]);
    try std.testing.expectEqual(@as(u64, 0), coll_sub.counts[0]);
    // .all subscriber sees every counted event (3 changed + 2 deleted +
    // 2 collections; roots_changed lands in no slot).
    try std.testing.expectEqual(@as(u64, 6), all_sub.counts[0] + all_sub.counts[1] + all_sub.counts[2] + all_sub.counts[3]);
}

test "subscription targets: resync bypasses every filter" {
    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();

    var obj_sub = TargetCollector{};
    var class_sub = TargetCollector{};
    try db.notifications.subscribe(.{ .ctx = &obj_sub, .callback = TargetCollector.cb, .target = .{ .object = 1 } });
    try db.notifications.subscribe(.{ .ctx = &class_sub, .callback = TargetCollector.cb, .target = .{ .class = 42 } });

    // Overflow the bounded queue: the resync indication must reach BOTH
    // targeted subscribers even though no queued event matches them.
    var i: u64 = 0;
    while (i < zom.notification_capacity + 5) : (i += 1) {
        db.notifications.enqueue(.{ .kind = .object_changed, .serial = i + 1000, .commit_sequence = 1, .class_id = 9999 });
    }
    db.notifications.dispatch();

    try std.testing.expectEqual(@as(u64, 1), obj_sub.counts[3]);
    try std.testing.expectEqual(@as(u64, 1), class_sub.counts[3]);
    // And the non-matching queued events stayed filtered.
    try std.testing.expectEqual(@as(u64, 0), obj_sub.counts[0]);
    try std.testing.expectEqual(@as(u64, 0), class_sub.counts[0]);
}

test "subscription targets: end to end through commit" {
    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();

    var class_sub = TargetCollector{};
    try db.notifications.subscribe(.{ .ctx = &class_sub, .callback = TargetCollector.cb, .target = .{ .class = class_id } });

    var session = db.session();
    defer session.deinit();
    var oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "T", .credit_limit = 1 });
        oid = c.oid;
        // A second class' object must not reach the subscriber.
        const Other = struct {
            pub const zom = .{
                .class_id = 9102,
                .layout_version = 1,
                .property_ids = .{ .name = 1 },
            };
            name: []const u8,
        };
        _ = try tx.create(Other, .{ .name = "not-mine" });
        _ = try expectCommittedSeq(try tx.commit());
    }
    db.notifications.dispatch();
    try std.testing.expectEqual(@as(u64, 1), class_sub.counts[0]);

    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(zom.Ref(Customer).fromOid(oid));
        _ = try expectCommittedSeq(try tx.commit());
    }
    db.notifications.dispatch();
    try std.testing.expectEqual(@as(u64, 1), class_sub.counts[1]);
    try std.testing.expectEqual(@as(u64, 0), class_sub.counts[2]);
}

// ---------------------------------------------------------------------------
// Subscription targets — Named application topic (spec "Notifications and
// events — Subscription targets", fourth bullet): each durable outbox event
// also fires a best-effort `topic_event` runtime notification; a
// `.topic`-targeted subscriber filters on the topic name.
// ---------------------------------------------------------------------------

const TopicCollector = struct {
    topics: [4][64]u8 = undefined,
    lens: [4]usize = .{ 0, 0, 0, 0 },
    seen: usize = 0,

    fn cb(ctx: *anyopaque, n: zom.Notification) void {
        const self: *TopicCollector = @ptrCast(@alignCast(ctx));
        if (n.kind != .topic_event) return;
        // Copy inside the callback: the queue frees the bytes after it.
        const n_copy = @min(n.topic.len, self.topics[0].len);
        if (self.seen < self.lens.len) {
            @memcpy(self.topics[self.seen][0..n_copy], n.topic[0..n_copy]);
            self.lens[self.seen] = n_copy;
            self.seen += 1;
        }
    }
};

test "subscription targets: topic filter and direct enqueue" {
    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();

    var order_sub = TargetCollector{};
    var other_sub = TargetCollector{};
    var all_sub = TargetCollector{};
    try db.notifications.subscribe(.{ .ctx = &order_sub, .callback = TargetCollector.cb, .target = .{ .topic = "orders.placed" } });
    try db.notifications.subscribe(.{ .ctx = &other_sub, .callback = TargetCollector.cb, .target = .{ .topic = "orders.cancelled" } });
    try db.notifications.subscribe(.{ .ctx = &all_sub, .callback = TargetCollector.cb });

    db.notifications.enqueue(.{ .kind = .topic_event, .commit_sequence = 1, .topic = "orders.placed" });
    db.notifications.enqueue(.{ .kind = .topic_event, .commit_sequence = 2, .topic = "orders.placed" });
    db.notifications.enqueue(.{ .kind = .topic_event, .commit_sequence = 3, .topic = "orders.cancelled" });
    db.notifications.enqueue(.{ .kind = .topic_event, .commit_sequence = 4, .topic = "unrelated" });
    db.notifications.enqueue(.{ .kind = .object_changed, .serial = 1, .commit_sequence = 5, .class_id = 42 });
    db.notifications.dispatch();

    try std.testing.expectEqual(@as(u64, 2), order_sub.counts[4]);
    try std.testing.expectEqual(@as(u64, 0), order_sub.counts[0]); // object events stay filtered
    try std.testing.expectEqual(@as(u64, 1), other_sub.counts[4]);
    // .all sees every topic event (2 placed + 1 cancelled + 1 unrelated)
    // plus the object event.
    try std.testing.expectEqual(@as(u64, 4), all_sub.counts[4]);
    try std.testing.expectEqual(@as(u64, 1), all_sub.counts[0]);
}

test "subscription targets: topic events fire through commit (emitter path)" {
    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();

    var tc = TopicCollector{};
    var plain = TargetCollector{};
    try db.notifications.subscribe(.{ .ctx = &tc, .callback = TopicCollector.cb, .target = .{ .topic = "orders.placed" } });
    try db.notifications.subscribe(.{ .ctx = &plain, .callback = TargetCollector.cb, .target = .{ .topic = "orders.cancelled" } });

    var session = db.session();
    defer session.deinit();
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.emitEvent("orders.placed", "payload-1");
        // Same-commit object write proves the hint rides a mixed commit.
        _ = try tx.create(Customer, .{ .name = "T", .credit_limit = 1 });
        try tx.emitEvent("orders.cancelled", "payload-2");
        _ = try expectCommittedSeq(try tx.commit());
    }
    // Rollback emits nothing (spec: notifications only after commit).
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.emitEvent("orders.placed", "never");
        tx.abort();
    }
    db.notifications.dispatch();

    try std.testing.expectEqual(@as(usize, 1), tc.seen);
    try std.testing.expectEqualStrings("orders.placed", tc.topics[0][0..tc.lens[0]]);
    // Both staged topics fired; each targeted subscriber saw only its own.
    try std.testing.expectEqual(@as(u64, 1), plain.counts[4]);
}

test "subscription targets: topic bytes survive queue overflow (ownership)" {
    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();

    const OverflowCollector = struct {
        var seen: usize = 0;
        var last_topic: [64]u8 = undefined;
        var last_len: usize = 0;
        fn cb(_: *anyopaque, n: zom.Notification) void {
            if (n.kind != .topic_event) return;
            const n_copy = @min(n.topic.len, last_topic.len);
            @memcpy(last_topic[0..n_copy], n.topic[0..n_copy]);
            last_len = n_copy;
            seen += 1;
        }
    };
    try db.notifications.subscribe(.{ .ctx = undefined, .callback = OverflowCollector.cb });

    // Overflow the bounded queue with topic events: evicted entries must
    // free their owned bytes, survivors must still carry valid topics.
    var i: u64 = 0;
    while (i < zom.notification_capacity + 5) : (i += 1) {
        db.notifications.enqueue(.{ .kind = .topic_event, .commit_sequence = 1, .topic = "bulk.topic" });
    }
    db.notifications.dispatch();
    try std.testing.expectEqual(@as(usize, zom.notification_capacity), OverflowCollector.seen);
    try std.testing.expectEqualStrings("bulk.topic", OverflowCollector.last_topic[0..OverflowCollector.last_len]);
    // Leave one undelivered: db.close() -> queue deinit must drain its
    // owned bytes (leak-checked by the testing allocator).
    db.notifications.enqueue(.{ .kind = .topic_event, .commit_sequence = 2, .topic = "undelivered.topic" });
}

// ---------------------------------------------------------------------------
// durationBudgetMs: cooperative early-bail from a method body
// ---------------------------------------------------------------------------

/// A method body that honors its remaining duration budget: it chunks
/// its work (one "row" per 10ms sleep) and bails with a partial result
/// once the budget is too small to continue — instead of running to
/// completion and having its output REFUSED by the post-hoc duration
/// check (transaction aborted, TransactionClosed on the caller's next
/// op). Returns "full:<n>" or "partial:<n>" where n is 8-byte LE rows
/// processed. The body receives the CALLER's server-side transaction;
/// its `durationBudgetMs()` observations are recorded in atomics for
/// the test to assert on.
var budget_probe_budget: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

fn budgetAwareMethod(tx: *zom.Transaction, input: []const u8, out_alloc: std.mem.Allocator) anyerror![]const u8 {
    const total_rows: u64 = if (input.len >= 8) std.mem.readInt(u64, input[0..8], .little) else 0;
    var done: u64 = 0;
    var budget = tx.durationBudgetMs();
    budget_probe_budget.store(budget, .monotonic);
    while (done < total_rows) {
        // One row costs ~10ms; bail before starting a row that would
        // push the body past the descriptor's max_duration_ms. The
        // margin (40ms) absorbs scheduler jitter: on a loaded pi a
        // usleep(10ms) can overshoot several times its target, and a
        // tight threshold lets one overshoot land past the budget —
        // the post-hoc check then refuses the output anyway, which is
        // exactly what this body exists to avoid.
        if (budget < 40) break;
        _ = usleep(10_000);
        done += 1;
        budget = tx.durationBudgetMs();
        budget_probe_budget.store(budget, .monotonic);
    }
    const tag: []const u8 = if (done == total_rows) "full:" else "partial:";
    var n_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &n_buf, done, .little);
    const out = try out_alloc.alloc(u8, tag.len + 8);
    @memcpy(out[0..tag.len], tag);
    @memcpy(out[tag.len..][0..8], &n_buf);
    return out;
}

test "durationBudgetMs: method body bails early and the transaction stays alive (protocol v14)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var env = try Env.init();
    defer env.deinit();
    // 200ms descriptor budget: 20 rows of 10ms fit; 40 rows (400ms of
    // work) force the budget-aware body to bail partway.
    try env.server.registerMethod(.{ .method_id = 42, .transaction_mode = .read_only, .max_duration_ms = 200, .run = budgetAwareMethod });
    const c = try env.client();
    defer c.close();

    budget_probe_budget.store(0, .monotonic);

    // 40 rows of ~10ms (400ms) against a 200ms budget: the body cannot
    // finish, observes the shrinking budget, and returns a PARTIAL
    // result with the transaction still active.
    {
        var rows_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &rows_buf, 40, .little);
        const tx = try c.begin(.read_only);
        const out = try tx.executeMethod(42, &rows_buf);
        try std.testing.expect(out.len >= 13);
        try std.testing.expectEqualStrings("partial:", out[0..8]);
        const done = std.mem.readInt(u64, out[8..16], .little);
        // The bail path engaged: strictly fewer than requested, but
        // non-trivial (the body ran; scheduling jitter must not reduce
        // it to a no-op) and the body's LAST budget observation sat
        // inside the 200ms descriptor budget.
        try std.testing.expect(done > 0 and done < 40);
        // Last budget observation sat inside the 200ms descriptor
        // budget (0 is legal: one jittery sleep can overshoot the
        // budget exactly; the bail then fired with the observation
        // itself, which is still the contract working).
        const observed_budget = budget_probe_budget.load(.monotonic);
        try std.testing.expect(observed_budget <= 200);
        // THE point of durationBudgetMs: the transaction SURVIVES the
        // early bail — unlike the post-hoc enforcement path, which
        // aborts it. Subsequent ops on the same transaction succeed,
        // and the commit goes through.
        const scan = try tx.allInstances(class_id);
        try std.testing.expectEqual(@as(usize, 0), scan.len);
        _ = try tx.commit(null);
    }

    // Small workload (5 rows, 50ms): the same body completes fully and
    // the budget observation happened at least once with room to spare.
    {
        budget_probe_budget.store(0, .monotonic);
        var rows_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &rows_buf, 5, .little);
        const tx = try c.begin(.read_only);
        const out = try tx.executeMethod(42, &rows_buf);
        try std.testing.expectEqualStrings("full:", out[0..5]);
        try std.testing.expectEqual(@as(u64, 5), std.mem.readInt(u64, out[5..13], .little));
        try std.testing.expect(budget_probe_budget.load(.monotonic) > 0);
        _ = try tx.commit(null);
    }
}

// ---------------------------------------------------------------------------
// Wire deadlines (protocol v15): request header carries deadline_ms
// ---------------------------------------------------------------------------

// Entry gate: a request whose header deadline is already in the past
// is refused `request_expired` at dispatch entry, without touching
// any transaction. `Client.deadline_ms` stamps every outgoing
// request, so pointing it into the past and issuing any op must come
// back as the mapped error, and the session must stay usable after
// the deadline is cleared (the refusal is per-request, not
// per-connection).
test "wire deadline: expired request refused at dispatch entry (protocol v15)" {
    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    // Deadline in the future: everything works normally.
    c.deadline_ms = @intCast(zom.wallClockMillis() + 60_000);
    {
        const tx = try c.begin(.read_only);
        const scan = try tx.allInstances(class_id);
        try std.testing.expectEqual(@as(usize, 0), scan.len);
        _ = try tx.commit(null);
    }

    // Deadline in the past: the very next request is refused.
    c.deadline_ms = @intCast(@max(zom.wallClockMillis() - 1, 0));
    try std.testing.expectError(error.RequestExpired, c.getSchema());

    // Clear the deadline: the session is untouched and usable again.
    c.deadline_ms = 0;
    {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const tx = try c.begin(.read_write);
        _ = try tx.create(class_id, layout, try encodeCustomer(arena_state.allocator(), "after-deadline", 5));
        _ = try expectCommittedSeq(try tx.commit(null));
    }
}

// The long-poll wait is bounded by the request's wire deadline: a
// poll_changes with a 10s client timeout but a 300ms header deadline
// returns the empty batch at ~300ms, not at 10s.
test "wire deadline: bounds the poll_changes long-poll wait (protocol v15)" {
    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    _ = try c.subscribeChanges();
    // No changes will arrive; the only thing that can end the wait is
    // the deadline (client timeout 10s >> 300ms deadline).
    c.deadline_ms = @intCast(zom.wallClockMillis() + 300);
    const t0 = zom.wallClockMillis();
    const batches = try c.pollChanges(10_000);
    const waited = zom.wallClockMillis() - t0;
    c.deadline_ms = 0;
    try std.testing.expectEqual(@as(usize, 0), batches.items.len);
    // The deadline ended the poll well before the client timeout.
    try std.testing.expect(waited < 5_000);
    // And the deadline actually did the work (not an instant return).
    try std.testing.expect(waited >= 250);
}

// The execute_method bracket folds the wire deadline in: a
// budget-aware body against a HUGE descriptor budget but a TIGHT
// wire deadline still bails early (its durationBudgetMs readings
// include the wire deadline), and the transaction survives.
test "wire deadline: tightens the method duration bracket (protocol v15)" {
    var env = try Env.init();
    defer env.deinit();
    // Descriptor budget 10s — never the binding constraint here.
    try env.server.registerMethod(.{ .method_id = 43, .transaction_mode = .read_only, .max_duration_ms = 10_000, .run = budgetAwareMethod });
    const c = try env.client();
    defer c.close();

    budget_probe_budget.store(0, .monotonic);
    // 40 rows of ~10ms (400ms) against a 300ms wire deadline: the
    // body must observe the wire budget through durationBudgetMs and
    // bail partial instead of overrunning into the post-hoc refusal.
    c.deadline_ms = @intCast(zom.wallClockMillis() + 300);
    var rows_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &rows_buf, 40, .little);
    const tx = try c.begin(.read_only);
    const out = try tx.executeMethod(43, &rows_buf);
    c.deadline_ms = 0;
    try std.testing.expectEqualStrings("partial:", out[0..8]);
    const done = std.mem.readInt(u64, out[8..16], .little);
    try std.testing.expect(done > 0 and done < 40);
    // The first budget observation already saw the wire deadline
    // (min of 10_000 and ~300), which is THE bracket-fold assertion.
    try std.testing.expect(budget_probe_budget.load(.monotonic) <= 300);
    // Transaction survived the cooperative bail.
    _ = try tx.commit(null);
}
