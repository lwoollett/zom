//! till_test.zig — durability coverage for the till example: request-key
//! idempotency across fault-injection windows (crash-window recovery via
//! lookupOutcome, watermark rejection), the durable outbox with
//! per-consumer ack positions, session + shared transients, client
//! serial reservation, dynamic properties over the wire, frozen
//! receipts, and notifications.

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");

const Env = struct {
    db: *zom.Database,
    server: *zom.Server,
    tmp: std.testing.TmpDir,
    path: [:0]u8,
    env_counter: u64 = 0,

    fn init() !Env {
        return initLog(.off);
    }

    fn initLog(event_log: zom.EventLogChoice) !Env {
        const tmp = std.testing.tmpDir(.{});
        const path = try std.fmt.allocPrintSentinel(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/till.db",
            .{tmp.sub_path},
            0,
        );
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = event_log });
        try model.registerClasses(db);
        try model.ensureRegister(db);
        _ = try model.ensureSharedState(db);
        try db.defineDynamicProperty(.{
            .class_id = model.classIdOf(model.Item),
            .property_id = zom.auto_id.hash32("Item.promo"),
            .name = "promo",
            .kind = .boolean,
        });
        _ = try model.seedStock(db);
        const server = try zom.Server.start(std.testing.allocator, db, model.default_token);
        try server.registerMethod(.{ .method_id = model.method_charge, .transaction_mode = .read_write, .run = model.chargeRun });
        try server.registerMethod(.{ .method_id = model.method_arm_fault, .transaction_mode = .read_only, .run = model.armFaultRun });
        return .{ .db = db, .server = server, .tmp = tmp, .path = path };
    }

    fn deinit(self: *Env) void {
        self.server.stop();
        self.db.close();
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn connect(self: *const Env) !*zom.Client {
        return try zom.Client.connect(std.testing.allocator, "127.0.0.1", self.server.port(), model.default_token);
    }
};

fn chargeVia(
    client: *zom.Client,
    arena: std.mem.Allocator,
    key: ?zom.RequestKey,
    ticket: u64,
    total_cents: i64,
    lines: []const u8,
) !union(enum) { ok: u64, err: anyerror } {
    // Deterministic paid-at (from the ticket): retries and replays send
    // identical bytes, so the request digest matches.
    var input: [512]u8 = undefined;
    const encoded = model.encodeChargeInput(&input, .{ .ticket = ticket, .total_cents = total_cents, .paid_at_ms = @as(i64, @intCast(ticket)) * 1000, .lines = lines });
    const tx = try client.begin(.read_write);
    const res = tx.executeMethod(model.method_charge, encoded) catch |e| {
        _ = tx.abort() catch {};
        return .{ .err = e };
    };
    if (res.len < 8) return .{ .err = error.BadMethodOutput };
    const serial = std.mem.readInt(u64, res[0..8], .little);
    _ = arena;
    const committed = tx.commit(key) catch |e| {
        if (e == error.OutcomeUnknown) return .{ .err = error.OutcomeUnknown };
        return .{ .err = e };
    };
    switch (committed) {
        .committed => return .{ .ok = serial },
        .conflict => return .{ .err = error.Conflict },
    }
}

fn chargeCountDb(db: *zom.Database) !u64 {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    return try tx.allInstancesCount(model.Charge);
}

test "charge: method + request key + frozen receipt + outbox event" {
    var env = try Env.init();
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const client = try env.connect();
    defer client.close();

    const key = zom.RequestKey{ .client_id = @splat(0x11), .request_id = @splat(0x01), .request_seq = 1 };
    const result = try chargeVia(client, arena, key, 101, 850, "flat-white x1@450; croissant x1@380");
    const serial = switch (result) {
        .ok => |s| s,
        .err => |e| return std.testing.expectEqual(@as(anyerror, error.Success), e),
    };
    try std.testing.expect(serial != 0);
    try std.testing.expectEqual(@as(u64, 1), try chargeCountDb(env.db));

    // Frozen at birth: any mutation bounces.
    {
        var session = env.db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const ref = zom.Ref(model.Charge).fromOid(.{ .database_id = env.db.db_id, .serial = serial });
        try std.testing.expectError(error.ImmutableViolation, tx.set(ref, .total_cents, 0));
    }

    // Shared register state advanced.
    const st = model.sharedStateRef(env.db).?;
    try std.testing.expectEqual(@as(u64, 1), try env.db.getSharedTransient(st, .sales));
    try std.testing.expectEqual(@as(u64, 101), try env.db.getSharedTransient(st, .last_ticket));

    // The durable outbox carries the receipt.
    const events = try env.db.readOutbox(std.testing.allocator, null, null, 16);
    defer env.db.freeOutboxEvents(std.testing.allocator, events);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("receipt", events[0].topic);
    try std.testing.expect(std.mem.indexOf(u8, events[0].payload, "\"ticket\":101") != null);

    // Notification enqueued (object_changed).
    env.db.notifications.dispatch();
}

test "crash window: after_backend_commit is durable; lookupOutcome recovers" {
    var env = try Env.init();
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const client = try env.connect();
    defer client.close();

    const key = zom.RequestKey{ .client_id = @splat(0x22), .request_id = @splat(0x02), .request_seq = 1 };

    // Arm the crash window: the commit IS durable, the response is lost.
    env.db.fault_point = .after_backend_commit;
    const result = try chargeVia(client, arena_state.allocator(), key, 102, 400, "long-black x1@400");
    switch (result) {
        .err => |e| try std.testing.expectEqual(error.OutcomeUnknown, e),
        .ok => return error.ExpectedOutcomeUnknown,
    }
    env.db.fault_point = .none;

    // INV-13: a lost response is not proof of rollback.
    const outcome = try client.lookupOutcome(key.client_id, key.request_id);
    try std.testing.expect(outcome != null);
    try std.testing.expect((try chargeCountDb(env.db)) == 1);

    // Replaying the SAME key is REJECTED — and that is the safety
    // property: request keys are single-use. A re-executed create burns
    // a fresh serial, so its digest can never match the recorded one;
    // zom refuses (DuplicateRequestKey) rather than double-apply.
    // Lost responses resolve via lookupOutcome (above), and re-execution
    // is only safe when the outcome is ABSENT (proven rollback — see the
    // before_backend_commit test).
    const replayed = try chargeVia(client, arena_state.allocator(), key, 102, 400, "long-black x1@400");
    switch (replayed) {
        .err => |e| try std.testing.expectEqual(error.DuplicateRequestKey, e),
        .ok => return error.ExpectedRejection,
    }
    try std.testing.expectEqual(@as(u64, 1), try chargeCountDb(env.db));
    try std.testing.expectEqual(outcome.?, (try client.lookupOutcome(key.client_id, key.request_id)).?);
}

test "before_backend_commit: nothing durable, replay executes once" {
    var env = try Env.init();
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const client = try env.connect();
    defer client.close();
    const key = zom.RequestKey{ .client_id = @splat(0x33), .request_id = @splat(0x03), .request_seq = 1 };

    env.db.fault_point = .before_backend_commit;
    const result = try chargeVia(client, arena_state.allocator(), key, 103, 300, "sparkling x1@300");
    switch (result) {
        .err => {}, // storage txn rolled back
        .ok => return error.ExpectedFailure,
    }
    env.db.fault_point = .none;

    try std.testing.expectEqual(@as(u64, 0), try chargeCountDb(env.db));
    try std.testing.expect((try client.lookupOutcome(key.client_id, key.request_id)) == null);

    // Clean retry with the same key: executes now, exactly once.
    const retried = try chargeVia(client, arena_state.allocator(), key, 103, 300, "sparkling x1@300");
    switch (retried) {
        .ok => {},
        .err => return error.ExpectedCommit,
    }
    try std.testing.expectEqual(@as(u64, 1), try chargeCountDb(env.db));
}

test "watermark: collected requests are rejected, never re-executed" {
    var env = try Env.init();
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const client = try env.connect();
    defer client.close();
    const key = zom.RequestKey{ .client_id = @splat(0x44), .request_id = @splat(0x04), .request_seq = 5 };

    _ = switch (try chargeVia(client, arena_state.allocator(), key, 104, 520, "banana-bread x1@520")) {
        .ok => {},
        .err => return error.ExpectedCommit,
    };
    try std.testing.expect((try client.lookupOutcome(key.client_id, key.request_id)) != null);

    // Collect up to request_seq 5: the durable watermark stays.
    try env.db.collectOutcomes(key.client_id, 5);
    try std.testing.expect((try client.lookupOutcome(key.client_id, key.request_id)) == null);

    const replayed = try chargeVia(client, arena_state.allocator(), key, 104, 520, "banana-bread x1@520");
    switch (replayed) {
        .err => |e| try std.testing.expectEqual(error.RequestExpired, e),
        .ok => return error.ExpectedRejection,
    }
    try std.testing.expectEqual(@as(u64, 1), try chargeCountDb(env.db));
}

test "outbox: per-consumer positions survive consumer restarts" {
    var env = try Env.init();
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const client = try env.connect();
    defer client.close();
    var seq: u64 = 0;
    while (seq < 3) : (seq += 1) {
        const key = zom.RequestKey{ .client_id = @splat(0x55), .request_id = @splat(@intCast(seq + 1)), .request_seq = seq + 1 };
        _ = switch (try chargeVia(client, arena, key, 200 + seq, 100, "x")) {
            .ok => {},
            .err => return error.ExpectedCommit,
        };
    }

    // Shipper pass 1 (a fresh consumer): sees all three, acks the last.
    {
        const shipper = try env.connect();
        defer shipper.close();
        const events = try shipper.readOutbox("shipper", null, 16);
        try std.testing.expectEqual(@as(usize, 3), events.len);
        try std.testing.expectEqual(@as(u64, 1), events[0].position);
        try std.testing.expectEqual(@as(u64, 3), events[2].position);
        try shipper.ackOutbox("shipper", events[2].position);
    }
    // Shipper pass 2 (a "restarted" consumer): resumes after the ack.
    {
        const shipper = try env.connect();
        defer shipper.close();
        const events = try shipper.readOutbox("shipper", null, 16);
        try std.testing.expectEqual(@as(usize, 0), events.len);
    }
    // One more charge, then pass 3 sees exactly the new event.
    {
        const key = zom.RequestKey{ .client_id = @splat(0x55), .request_id = @splat(0x09), .request_seq = 9 };
        _ = switch (try chargeVia(client, arena, key, 209, 100, "x")) {
            .ok => {},
            .err => return error.ExpectedCommit,
        };
        const shipper = try env.connect();
        defer shipper.close();
        const events = try shipper.readOutbox("shipper", null, 16);
        try std.testing.expectEqual(@as(usize, 1), events.len);
        try std.testing.expectEqual(@as(u64, 4), events[0].position);
    }
}

test "allocateIds: disjoint ranges across clients" {
    var env = try Env.init();
    defer env.deinit();

    const a = try env.connect();
    defer a.close();
    const b = try env.connect();
    defer b.close();

    const a1 = try a.allocateIds(4);
    const b1 = try b.allocateIds(4);
    const a2 = try a.allocateIds(4);

    try std.testing.expect(a1 + 4 <= b1);
    try std.testing.expect(b1 + 4 <= a2);
}

test "dynamic property over the wire" {
    var env = try Env.init();
    defer env.deinit();

    const client = try env.connect();
    defer client.close();
    const prop_id = zom.auto_id.hash32("Item.promo");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const tx = try client.begin(.read_only);
    const reg = (try tx.getRoot("register")).?;
    const entries = try tx.mkEntries(model.rel_item_register, reg.serial);
    var serial: u64 = 0;
    for (entries) |e| {
        const raw = try tx.read(e.member);
        const item = zom.codec.decode(model.Item, raw.payload, arena_state.allocator()) catch continue;
        if (std.mem.eql(u8, item.sku, "flat-white")) serial = e.member;
    }
    _ = try tx.commit(null);
    try std.testing.expect(serial != 0);

    // Unset reads null.
    {
        const t2 = try client.begin(.read_only);
        try std.testing.expect((try t2.getDynamic(serial, prop_id)) == null);
        _ = try t2.commit(null);
    }
    // Set + read back over the wire.
    {
        const t2 = try client.begin(.read_write);
        try t2.setDynamic(serial, prop_id, .{ .boolean = true });
        switch (try t2.commit(null)) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }
    {
        const t2 = try client.begin(.read_only);
        const v = (try t2.getDynamic(serial, prop_id)).?;
        try std.testing.expect(v.boolean);
        _ = try t2.commit(null);
    }
}

test "session transients: per-session scratch, isolated" {
    var env = try Env.init();
    defer env.deinit();

    const CartScratch = struct {
        pub const zom = .{ .auto_ids = true, .layout_version = 1 };
        sku: []const u8,
        qty: u32,
    };

    var s1 = env.db.session();
    defer s1.deinit();
    var s2 = env.db.session();
    defer s2.deinit();

    const cart1 = try s1.createTransient(CartScratch, .{ .sku = "flat-white", .qty = 2 });
    try s1.setTransient(cart1, .qty, 3);
    try std.testing.expectEqual(@as(u32, 3), try s1.getTransient(cart1, .qty));

    // Session 2 cannot see session 1's transient.
    try std.testing.expectError(error.NotFound, s2.getTransient(cart1, .qty));

    try s1.destroyTransient(cart1);
    try std.testing.expectError(error.NotFound, s1.getTransient(cart1, .qty));
}

test "notifications: charge enqueues object_changed after durability" {
    var env = try Env.init();
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var delivered: u64 = 0;
    const Counter = struct {
        fn cb(ctx: *anyopaque, n: zom.Notification) void {
            const p: *u64 = @ptrCast(@alignCast(ctx));
            if (n.kind == .object_changed) p.* += 1;
        }
    };
    try env.db.notifications.subscribe(.{ .ctx = &delivered, .callback = Counter.cb });

    const client = try env.connect();
    defer client.close();
    const key = zom.RequestKey{ .client_id = @splat(0x66), .request_id = @splat(0x06), .request_seq = 1 };
    _ = switch (try chargeVia(client, arena_state.allocator(), key, 300, 450, "flat-white x1@450")) {
        .ok => {},
        .err => return error.ExpectedCommit,
    };

    env.db.notifications.dispatch();
    try std.testing.expect(delivered >= 1);
    env.db.notifications.unsubscribe(&delivered);
}
