//! Vertical-slice acceptance tests (release-gate scenarios of the 1.0 spec).
//!
//! Covers: T-01 (create/commit/restart), T-02 (abort, OID never reused),
//! T-03 (handle resolves through storage), T-04 (wrong typed handle),
//! T-06 (same-edition update), T-07 (write skew), T-08/T-09 (absence
//! dependencies), T-10 (read-only validation), T-20 (outcome lookup after
//! restart), T-21 (request key reuse with different digest), plus
//! read-your-writes, delete, and no-op edition semantics.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

const Customer = struct {
    pub const zom = .{
        .class_id = 2001,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const Order = struct {
    pub const zom = .{
        .class_id = 2002,
        .layout_version = 1,
        .property_ids = .{ .order_number = 1, .amount = 2, .customer = 3 },
    };
    order_number: i64,
    amount: f64,
    customer: ?Ref(Customer) = null,
};

const Doctor = struct {
    pub const zom = .{
        .class_id = 2003,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .on_call = 2 },
    };
    name: []const u8,
    on_call: bool,
};

const TestDb = struct {
    path: [:0]u8,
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

fn expectCommitted(result: zom.CommitResult) !u64 {
    return switch (result) {
        .committed => |info| info.commit_sequence,
        .conflict => |c| blk: {
            std.debug.print("unexpected conflict: {any}\n", .{c});
            break :blk error.TestUnexpectedConflict;
        },
    };
}

test "T-01 create, commit, restart: same OID and values resolve" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var oid: zom.Oid = undefined;
    var order_ref_oid: zom.Oid = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        const customer = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1000 });
        const order = try tx.create(Order, .{
            .order_number = 1001,
            .amount = 12.5,
            .customer = customer,
        });
        oid = customer.oid;
        order_ref_oid = order.oid;

        try std.testing.expectEqual(@as(u64, 1), try expectCommitted(try tx.commit()));
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        var tx = try session.begin(.read_only);
        defer tx.deinit();

        const customer = Ref(Customer).fromOid(oid);
        try std.testing.expectEqualStrings("Acme", try tx.get(customer, .name));
        try std.testing.expectEqual(@as(i64, 1000), try tx.get(customer, .credit_limit));
        try std.testing.expectEqual(@as(u64, 1), try tx.readEdition(customer));

        const order = Ref(Order).fromOid(order_ref_oid);
        try std.testing.expectEqual(@as(i64, 1001), try tx.get(order, .order_number));
        try std.testing.expectEqual(@as(f64, 12.5), try tx.get(order, .amount));
        const cust_ref = try tx.get(order, .customer);
        try std.testing.expect(cust_ref != null);
        try std.testing.expect(cust_ref.?.oid.eql(oid));

        // Read-only logical commit validates against current state.
        try std.testing.expectEqual(@as(u64, 1), try expectCommitted(try tx.commit()));
    }
}

test "T-02 abort: OID does not resolve and is never reused" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var aborted_oid: zom.Oid = undefined;
    var next_after_abort: u64 = 0;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();

        var tx = try session.begin(.read_write);
        const c = try tx.create(Customer, .{ .name = "Doomed", .credit_limit = 0 });
        aborted_oid = c.oid;
        tx.abort();
        tx.deinit();

        // The aborted serial is burned; the next allocation is higher.
        next_after_abort = db.peekNextSerial();
        try std.testing.expect(next_after_abort > aborted_oid.serial);

        var tx2 = try session.begin(.read_write);
        defer tx2.deinit();
        const survivor = try tx2.create(Customer, .{ .name = "Keeper", .credit_limit = 1 });
        try std.testing.expect(survivor.oid.serial > aborted_oid.serial);
        _ = try expectCommitted(try tx2.commit());
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectError(
            error.NotFound,
            tx.get(Ref(Customer).fromOid(aborted_oid), .name),
        );
    }
}

test "T-03 handle still resolves through storage (no cache in slice)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();

    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const c = try tx.create(Customer, .{ .name = "Cached", .credit_limit = 7 });
    _ = try expectCommitted(try tx.commit());

    // Two independent transactions resolve the same handle from storage.
    for (0..2) |_| {
        var tx2 = try session.begin(.read_only);
        defer tx2.deinit();
        try std.testing.expectEqualStrings("Cached", try tx2.get(c, .name));
    }
}

test "T-04 wrong typed handle: class mismatch" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();

    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const c = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1 });
    _ = try expectCommitted(try tx.commit());

    var tx2 = try session.begin(.read_only);
    defer tx2.deinit();
    try std.testing.expectError(error.ClassMismatch, tx2.get(Ref(Order).fromOid(c.oid), .order_number));
}

test "read-your-writes, staged delete, and no-op edition rule" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();

    var oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 5 });
        oid = c.oid;

        // Created objects are immediately readable in the transaction.
        try std.testing.expectEqualStrings("Acme", try tx.get(c, .name));

        try tx.set(c, .name, "Acme Ltd");
        try std.testing.expectEqualStrings("Acme Ltd", try tx.get(c, .name));
        try tx.set(c, .credit_limit, @as(i64, 6));
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Assigning the same value is a no-op: edition must not advance.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = Ref(Customer).fromOid(oid);
        try std.testing.expectEqual(@as(u64, 1), try tx.readEdition(c));
        try tx.set(c, .name, "Acme Ltd");
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const c = Ref(Customer).fromOid(oid);
        try std.testing.expectEqual(@as(u64, 1), try tx.readEdition(c));
        try std.testing.expectEqualStrings("Acme Ltd", try tx.get(c, .name));
    }
    {
        // Committed delete removes the object; the OID never resolves again.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = Ref(Customer).fromOid(oid);
        try tx.delete(c);
        try std.testing.expectError(error.NotFound, tx.get(c, .name));
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectError(error.NotFound, tx.get(Ref(Customer).fromOid(oid), .name));
    }
}

test "T-06 two transactions update same edition: at most one commits" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();

    var oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "Contended", .credit_limit = 100 });
        oid = c.oid;
        _ = try expectCommitted(try tx.commit());
    }

    // Both transactions read the object at edition 1.
    var tx1 = try session.begin(.read_write);
    defer tx1.deinit();
    const c1 = Ref(Customer).fromOid(oid);
    _ = try tx1.get(c1, .name);

    var tx2 = try session.begin(.read_write);
    defer tx2.deinit();
    const c2 = Ref(Customer).fromOid(oid);
    _ = try tx2.get(c2, .name);

    try tx1.set(c1, .credit_limit, @as(i64, 111));
    try std.testing.expectEqual(@as(u64, 2), try expectCommitted(try tx1.commit()));

    try tx2.set(c2, .credit_limit, @as(i64, 222));
    const result = try tx2.commit();
    switch (result) {
        .conflict => |c| {
            try std.testing.expectEqual(zom.ConflictKind.edition_mismatch, c.kind);
            try std.testing.expectEqual(oid.serial, c.serial);
            try std.testing.expectEqual(@as(u64, 1), c.expected_edition);
            try std.testing.expectEqual(@as(u64, 2), c.found_edition);
        },
        .committed => return error.TestExpectedConflict,
    }
}

test "T-07 write skew: dependent read aborts the second transaction" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();

    var a_oid: zom.Oid = undefined;
    var b_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const a = try tx.create(Doctor, .{ .name = "A", .on_call = true });
        const b = try tx.create(Doctor, .{ .name = "B", .on_call = true });
        a_oid = a.oid;
        b_oid = b.oid;
        _ = try expectCommitted(try tx.commit());
    }

    // Each transaction reads BOTH doctors, then disables one.
    var tx_x = try session.begin(.read_write);
    defer tx_x.deinit();
    const xa = Ref(Doctor).fromOid(a_oid);
    const xb = Ref(Doctor).fromOid(b_oid);
    _ = try tx_x.get(xa, .on_call);
    _ = try tx_x.get(xb, .on_call);

    var tx_y = try session.begin(.read_write);
    defer tx_y.deinit();
    const ya = Ref(Doctor).fromOid(a_oid);
    const yb = Ref(Doctor).fromOid(b_oid);
    _ = try tx_y.get(ya, .on_call);
    _ = try tx_y.get(yb, .on_call);

    try tx_x.set(xa, .on_call, false);
    _ = try expectCommitted(try tx_x.commit());

    // Y modified a different object but its read of A is stale: abort.
    try tx_y.set(yb, .on_call, false);
    const result = try tx_y.commit();
    switch (result) {
        .conflict => |c| {
            try std.testing.expectEqual(zom.ConflictKind.edition_mismatch, c.kind);
            try std.testing.expectEqual(a_oid.serial, c.serial);
        },
        .committed => return error.TestExpectedConflict,
    }
}

test "T-08/T-09 absent-lookup dependency: concurrent insertion conflicts" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();

    var tx_y = try session.begin(.read_write);
    defer tx_y.deinit();

    // Y resolves a fabricated OID (serial reserved but not yet allocated).
    // The failed lookup records an absence dependency (INV-16).
    const fabricated_serial = db.peekNextSerial() + 5;
    const fabricated = Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = fabricated_serial });
    try std.testing.expectError(error.NotFound, tx_y.get(fabricated, .name));

    // X commits creations covering that serial (allocation is sequential).
    var tx_x = try session.begin(.read_write);
    defer tx_x.deinit();
    var i: u64 = 0;
    while (i < 6) : (i += 1) {
        _ = try tx_x.create(Customer, .{ .name = "Filler", .credit_limit = 0 });
    }
    _ = try expectCommitted(try tx_x.commit());

    // Y writes something else and commits: absence dependency is violated.
    _ = try tx_y.create(Customer, .{ .name = "Y", .credit_limit = 0 });
    const result = try tx_y.commit();
    switch (result) {
        .conflict => |c| {
            try std.testing.expectEqual(zom.ConflictKind.absence_violated, c.kind);
            try std.testing.expectEqual(fabricated_serial, c.serial);
            try std.testing.expectEqual(@as(u64, 0), c.expected_edition);
        },
        .committed => return error.TestExpectedConflict,
    }
}

test "T-10 read-only transaction: commit validation rejects stale reads" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();

    var oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "Watched", .credit_limit = 1 });
        oid = c.oid;
        _ = try expectCommitted(try tx.commit());
    }

    var tx_ro = try session.begin(.read_only);
    defer tx_ro.deinit();
    const watched = Ref(Customer).fromOid(oid);
    _ = try tx_ro.get(watched, .name);

    var tx_w = try session.begin(.read_write);
    defer tx_w.deinit();
    try tx_w.set(Ref(Customer).fromOid(oid), .credit_limit, @as(i64, 2));
    _ = try expectCommitted(try tx_w.commit());

    const result = try tx_ro.commit();
    switch (result) {
        .conflict => |c| try std.testing.expectEqual(zom.ConflictKind.edition_mismatch, c.kind),
        .committed => return error.TestExpectedConflict,
    }
}

test "T-20 lost response: outcome lookup resolves the original result" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const client_id: [16]u8 = @splat(0xC1);
    const request_id: [16]u8 = @splat(0x01);

    var oid: zom.Oid = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(.{ .client_id = client_id, .request_id = request_id });
        const c = try tx.create(Customer, .{ .name = "Idem", .credit_limit = 9 });
        oid = c.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Response was lost; the authority is asked for the outcome after restart.
        const db = try tdb.open();
        defer db.close();
        const rec = try db.lookupOutcome(client_id, request_id);
        try std.testing.expect(rec != null);
        try std.testing.expectEqual(@as(u64, 1), rec.?.commit_sequence);

        var session = db.session();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqualStrings("Idem", try tx.get(Ref(Customer).fromOid(oid), .name));
    }
}

test "T-21 same key with different request digest is rejected" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const client_id: [16]u8 = @splat(0xC2);
    const request_id: [16]u8 = @splat(0x02);

    var oid: zom.Oid = undefined;
    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(.{ .client_id = client_id, .request_id = request_id });
        const c = try tx.create(Customer, .{ .name = "First", .credit_limit = 1 });
        oid = c.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Same key, different payload: rejected; durable state unchanged.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(.{ .client_id = client_id, .request_id = request_id });
        _ = try tx.create(Customer, .{ .name = "Second", .credit_limit = 2 });
        try std.testing.expectError(error.DuplicateRequestKey, tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqualStrings("First", try tx.get(Ref(Customer).fromOid(oid), .name));
        try std.testing.expectError(
            error.NotFound,
            tx.get(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = oid.serial + 1 }), .name),
        );
    }
}

test "write to read-only transaction is rejected" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    try std.testing.expectError(
        error.WriteToReadOnly,
        tx.create(Customer, .{ .name = "Nope", .credit_limit = 0 }),
    );
}

test "cross-database reference is rejected" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    const foreign: zom.Oid = .{ .database_id = @splat(0xEE), .serial = 1 };
    try std.testing.expectError(
        error.WrongDatabase,
        tx.get(Ref(Customer).fromOid(foreign), .name),
    );
}

test "T-25 invalidation with an active reader: returned values remain unchanged" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();

    var oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "v1", .credit_limit = 1 });
        oid = c.oid;
        _ = try expectCommitted(try tx.commit());
    }

    // An active reader holds values the transaction already returned
    // (string slices are transaction-arena owned). A concurrent commit
    // invalidates the read edition — it must never rewrite them (INV-08).
    var tx_ro = try session.begin(.read_only);
    defer tx_ro.deinit();
    const watched = Ref(Customer).fromOid(oid);
    const first = try tx_ro.get(watched, .name);
    try std.testing.expectEqualStrings("v1", first);

    var tx_w = try session.begin(.read_write);
    defer tx_w.deinit();
    try tx_w.set(Ref(Customer).fromOid(oid), .name, "v2");
    _ = try expectCommitted(try tx_w.commit());

    // Re-read inside the old snapshot: still v1, decoded into a fresh
    // arena buffer; the previously returned slice is untouched.
    const second = try tx_ro.get(watched, .name);
    try std.testing.expectEqualStrings("v1", second);
    try std.testing.expect(first.ptr != second.ptr);
    try std.testing.expectEqualStrings("v1", first);

    // The stale snapshot fails validation (T-10 semantics) — even so,
    // everything the transaction returned stays valid until it ends.
    const result = try tx_ro.commit();
    switch (result) {
        .conflict => |c| try std.testing.expectEqual(zom.ConflictKind.edition_mismatch, c.kind),
        .committed => return error.TestExpectedConflict,
    }
    try std.testing.expectEqualStrings("v1", first);
    try std.testing.expectEqualStrings("v1", second);

    // A fresh transaction sees v2; the old values are unaffected.
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqualStrings("v2", try tx.get(Ref(Customer).fromOid(oid), .name));
    }
    try std.testing.expectEqualStrings("v1", first);
    try std.testing.expectEqualStrings("v1", second);
}

// ---- zomorbdemo issues pass: field widths + collection handles ----------

const Gadget = struct {
    pub const zom = .{
        .class_id = 9501,
        .layout_version = 1,
        .property_ids = .{ .suit = 1, .delta = 2, .ratio = 3, .holder_serial = 4 },
    };
    suit: u8 = 0,
    delta: i8 = 0,
    ratio: f32 = 0,
    holder_serial: i64 = 0,
};

test "u8/i8/f32 fields round trip and survive restart" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var g_oid: zom.Oid = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const g = try tx.create(Gadget, .{ .suit = 200, .delta = -100, .ratio = 0.25 });
        g_oid = g.oid;
        try std.testing.expectEqual(@as(u8, 200), try tx.get(g, .suit));
        try std.testing.expectEqual(@as(i8, -100), try tx.get(g, .delta));
        try std.testing.expectEqual(@as(f32, 0.25), try tx.get(g, .ratio));
        // f32 exactness through the widened f64 canonical encoding.
        try tx.set(g, .ratio, @as(f32, 3.14159));
        _ = try expectCommitted(try tx.commit());
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const g = zom.Ref(Gadget).fromOid(g_oid);
        try std.testing.expectEqual(@as(u8, 200), try tx.get(g, .suit));
        try std.testing.expectEqual(@as(i8, -100), try tx.get(g, .delta));
        try std.testing.expectEqual(@as(f32, 3.14159), try tx.get(g, .ratio));
    }
}

test "collectionFromSerial reconstructs typed handles without internals" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var seq_serial: i64 = 0;
    var g_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const seq = try tx.createSeq(Gadget);
        const g = try tx.create(Gadget, .{});
        g_oid = g.oid;
        try tx.seqAppend(seq, g);
        // The consumer-side persistence pattern: store the serial as an
        // i64 property, reconstruct via collectionFromSerial — no
        // tx.db.db_id reach-ins.
        try tx.set(g, .holder_serial, @as(i64, @intCast(seq.oid.serial)));
        seq_serial = @intCast(seq.oid.serial);
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const g = zom.Ref(Gadget).fromOid(g_oid);
        const stored: i64 = try tx.get(g, .holder_serial);
        const seq = tx.collectionFromSerial(zom.SeqRef(Gadget), @intCast(stored));
        try std.testing.expectEqual(@as(u64, 1), try tx.seqCount(seq));
        try std.testing.expectEqual(seq_serial, stored);
    }
}

test "process utilities: randomBelow bounds and sleepMs export" {
    // zom_issues #4/#8: bounded draws and sleeping come from the module,
    // not per-app extern re-declarations.
    for ([_]u32{ 1, 2, 3, 7, 1 << 16, std.math.maxInt(u32) }) |n| {
        var i: usize = 0;
        while (i < 64) : (i += 1) {
            try std.testing.expect(zom.randomBelow(n) < n);
        }
    }
    zom.sleepMs(1); // returns promptly; exercised for coverage
}
