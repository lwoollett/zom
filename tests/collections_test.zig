//! P0 collections, named roots, transients, and event-log tests
//! (spec.md "Persistent collections", "Object lifetime", "Diagnostics").
//!
//! Covers: T-08 (empty collection + concurrent insert), T-09 (failed root
//! lookup + concurrent insertion), T-13-lite (key change), T-14 (concurrent
//! unique-key insert), T-15 (same-transaction key swap), member-deletion
//! propagation, collection deletion, transients (T-05 runtime side), and
//! structured event logging.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

const Customer = struct {
    pub const zom = .{
        .class_id = 3001,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const Order = struct {
    pub const zom = .{
        .class_id = 3002,
        .layout_version = 1,
        .property_ids = .{ .order_number = 1, .amount = 2, .customer = 3 },
    };
    order_number: i64,
    amount: f64,
    customer: ?Ref(Customer) = null,
};

const TestDb = struct {
    path: [:0]u8,
    tmp: std.testing.TmpDir,
    log_events: bool = false,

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
        return zom.Database.open(std.testing.allocator, self.path, .{
            .event_log = if (self.log_events) .default else .off,
        });
    }

    fn openLogged(self: *TestDb) !*zom.Database {
        return zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .default });
    }

    fn logPath(self: *TestDb) ![:0]u8 {
        return std.fmt.allocPrintSentinel(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/t.db.events.log",
            .{self.tmp.sub_path},
            0,
        );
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

test "set: add, contains, count, iterate, remove, persist" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var set_oid: zom.Oid = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        const set = try tx.createSet(Order);
        set_oid = set.oid;
        const o1 = try tx.create(Order, .{ .order_number = 1, .amount = 10 });
        const o2 = try tx.create(Order, .{ .order_number = 2, .amount = 20 });
        const o3 = try tx.create(Order, .{ .order_number = 3, .amount = 30 });

        try tx.setAdd(set, o2);
        try tx.setAdd(set, o1);
        try tx.setAdd(set, o3);

        // Read-your-writes on collections.
        try std.testing.expectEqual(@as(u64, 3), try tx.setCount(set));
        try std.testing.expect(try tx.setContains(set, o1));

        // Removing cancels the staged add (coalesced).
        try tx.setRemove(set, o3);
        try std.testing.expectEqual(@as(u64, 2), try tx.setCount(set));
        try std.testing.expect(!try tx.setContains(set, o3));

        // Deterministic order: serials ascending.
        var it = try tx.setIter(set);
        const first = it.next().?;
        const second = it.next().?;
        try std.testing.expect(it.next() == null);
        try std.testing.expectEqual(o1.oid.serial, first.member.oid.serial);
        try std.testing.expectEqual(o2.oid.serial, second.member.oid.serial);

        _ = try expectCommitted(try tx.commit());
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();

        const set = zom.SetRef(Order).fromOid(set_oid);
        try std.testing.expectEqual(@as(u64, 2), try tx.setCount(set));
        var it = try tx.setIter(set);
        const first = it.next().?;
        try std.testing.expectEqual(@as(i64, 1), try tx.get(first.member, .order_number));
        const second = it.next().?;
        try std.testing.expectEqual(@as(i64, 2), try tx.get(second.member, .order_number));
        try std.testing.expect(it.next() == null);
    }
}

test "dict: put, get, overwrite, remove, ordering, string keys" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var dict_oid: zom.Oid = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        const by_number = try tx.createDict(Order, i64);
        dict_oid = by_number.oid;
        const o1 = try tx.create(Order, .{ .order_number = 10, .amount = 1 });
        const o2 = try tx.create(Order, .{ .order_number = 20, .amount = 2 });

        try tx.dictPut(by_number, @as(i64, 20), o2);
        try tx.dictPut(by_number, @as(i64, 10), o1);

        try std.testing.expectEqual(@as(u64, 2), try tx.dictCount(by_number));
        const got = try tx.dictGet(by_number, @as(i64, 10));
        try std.testing.expect(got != null);
        try std.testing.expectEqual(@as(i64, 10), try tx.get(got.?, .order_number));

        // INSERT-ONLY (spec "Uniqueness policy semantics"): a put of a
        // LIVE key held by a DIFFERENT member conflicts at stage time.
        const o3 = try tx.create(Order, .{ .order_number = 11, .amount = 3 });
        try std.testing.expectError(error.DuplicateKey, tx.dictPut(by_number, @as(i64, 10), o3));
        try std.testing.expectEqual(@as(u64, 2), try tx.dictCount(by_number));
        const still = try tx.dictGet(by_number, @as(i64, 10));
        try std.testing.expect(still.?.oid.eql(o1.oid)); // o1 holds the key

        // Re-put of the SAME member is an idempotent no-op.
        try tx.dictPut(by_number, @as(i64, 10), o1);
        try std.testing.expectEqual(@as(u64, 2), try tx.dictCount(by_number));

        // Re-keying is EXPLICIT: remove then put.
        try tx.dictRemove(by_number, @as(i64, 20));
        try std.testing.expectEqual(@as(u64, 1), try tx.dictCount(by_number));
        try tx.dictPut(by_number, @as(i64, 20), o2);
        try std.testing.expectEqual(@as(u64, 2), try tx.dictCount(by_number));

        _ = try expectCommitted(try tx.commit());
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();

        const by_number = zom.DictRef(Order, i64).fromOid(dict_oid);
        try std.testing.expectEqual(@as(u64, 2), try tx.dictCount(by_number));

        // Iteration ordered by key.
        var it = try tx.dictIter(by_number);
        const e1 = it.next().?;
        try std.testing.expectEqual(@as(i64, 10), e1.key);
        const e2 = it.next().?;
        try std.testing.expectEqual(@as(i64, 20), e2.key);
        try std.testing.expect(it.next() == null);

        // Missing key resolves null.
        try std.testing.expect((try tx.dictGet(by_number, @as(i64, 999))) == null);
    }
}

test "dict with string keys: byte ordering and negative int key order" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const by_name = try tx.createDict(Customer, []const u8);
    const c_b = try tx.create(Customer, .{ .name = "b", .credit_limit = 1 });
    const c_a = try tx.create(Customer, .{ .name = "a", .credit_limit = 2 });
    const c_ab = try tx.create(Customer, .{ .name = "ab", .credit_limit = 3 });
    try tx.dictPut(by_name, "b", c_b);
    try tx.dictPut(by_name, "a", c_a);
    try tx.dictPut(by_name, "ab", c_ab);

    const nums = try tx.createDict(Order, i64);
    const n_0 = try tx.create(Order, .{ .order_number = 0, .amount = 0 });
    const n_neg = try tx.create(Order, .{ .order_number = -5, .amount = 0 });
    const n_pos = try tx.create(Order, .{ .order_number = 7, .amount = 0 });
    try tx.dictPut(nums, @as(i64, 0), n_0);
    try tx.dictPut(nums, @as(i64, -5), n_neg);
    try tx.dictPut(nums, @as(i64, 7), n_pos);

    const seq = try expectCommitted(try tx.commit());
    try std.testing.expectEqual(@as(u64, 1), seq);

    var tx2 = try session.begin(.read_only);
    defer tx2.deinit();
    var it = try tx2.dictIter(by_name);
    try std.testing.expectEqualStrings("a", it.next().?.key);
    try std.testing.expectEqualStrings("ab", it.next().?.key);
    try std.testing.expectEqualStrings("b", it.next().?.key);

    var it2 = try tx2.dictIter(nums);
    try std.testing.expectEqual(@as(i64, -5), it2.next().?.key);
    try std.testing.expectEqual(@as(i64, 0), it2.next().?.key);
    try std.testing.expectEqual(@as(i64, 7), it2.next().?.key);
}

test "T-08 empty collection read + concurrent insert conflicts" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var set_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const set = try tx.createSet(Order);
        set_oid = set.oid;
        _ = try expectCommitted(try tx.commit());
    }

    // Y iterates the (empty) set — a dependency on its revision (INV-16).
    var tx_y = try session.begin(.read_write);
    defer tx_y.deinit();
    const set = zom.SetRef(Order).fromOid(set_oid);
    var it = try tx_y.setIter(set);
    try std.testing.expect(it.next() == null);

    // X inserts a member and commits, bumping the revision.
    var tx_x = try session.begin(.read_write);
    defer tx_x.deinit();
    const o = try tx_x.create(Order, .{ .order_number = 1, .amount = 1 });
    try tx_x.setAdd(zom.SetRef(Order).fromOid(set_oid), o);
    _ = try expectCommitted(try tx_x.commit());

    // Y writes something else and commits: the collection dependency fails.
    const c = try tx_y.create(Customer, .{ .name = "Y", .credit_limit = 0 });
    _ = c;
    const result = try tx_y.commit();
    switch (result) {
        .conflict => |cf| try std.testing.expectEqual(zom.ConflictKind.collection_conflict, cf.kind),
        .committed => return error.TestExpectedConflict,
    }
}

test "T-09 failed root lookup + concurrent insertion conflicts" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    // Y looks up a root that does not exist yet — dependency recorded.
    var tx_y = try session.begin(.read_write);
    defer tx_y.deinit();
    try std.testing.expect((try tx_y.getRoot(Customer, "main-customer")) == null);

    // X creates the root and commits.
    var tx_x = try session.begin(.read_write);
    defer tx_x.deinit();
    const c = try tx_x.create(Customer, .{ .name = "Root", .credit_limit = 1 });
    try tx_x.setRoot("main-customer", c);
    _ = try expectCommitted(try tx_x.commit());

    const c2 = try tx_y.create(Customer, .{ .name = "Y", .credit_limit = 0 });
    _ = c2;
    const result = try tx_y.commit();
    switch (result) {
        .conflict => |cf| try std.testing.expectEqual(zom.ConflictKind.root_conflict, cf.kind),
        .committed => return error.TestExpectedConflict,
    }
}

test "T-14 concurrent unique-key inserts: one commits, one conflicts" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var dict_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const d = try tx.createDict(Order, i64);
        dict_oid = d.oid;
        _ = try expectCommitted(try tx.commit());
    }

    var tx1 = try session.begin(.read_write);
    defer tx1.deinit();
    const o1 = try tx1.create(Order, .{ .order_number = 1, .amount = 1 });
    try tx1.dictPut(zom.DictRef(Order, i64).fromOid(dict_oid), @as(i64, 42), o1);

    var tx2 = try session.begin(.read_write);
    defer tx2.deinit();
    const o2 = try tx2.create(Order, .{ .order_number = 2, .amount = 2 });
    try tx2.dictPut(zom.DictRef(Order, i64).fromOid(dict_oid), @as(i64, 42), o2);

    _ = try expectCommitted(try tx1.commit());
    const result = try tx2.commit();
    switch (result) {
        .conflict => |cf| try std.testing.expectEqual(zom.ConflictKind.collection_conflict, cf.kind),
        .committed => return error.TestExpectedConflict,
    }
}

test "T-15 swap two unique keys in one transaction succeeds" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var dict_oid: zom.Oid = undefined;
    var a_oid: zom.Oid = undefined;
    var b_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const d = try tx.createDict(Order, i64);
        dict_oid = d.oid;
        const a = try tx.create(Order, .{ .order_number = 1, .amount = 1 });
        const b = try tx.create(Order, .{ .order_number = 2, .amount = 2 });
        a_oid = a.oid;
        b_oid = b.oid;
        try tx.dictPut(d, @as(i64, 1), a);
        try tx.dictPut(d, @as(i64, 2), b);
        _ = try expectCommitted(try tx.commit());
    }
    {
        // The swap: re-keying is EXPLICIT (remove + put) — a direct put
        // of a live key would now conflict (insert-only semantics).
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const d = zom.DictRef(Order, i64).fromOid(dict_oid);
        try tx.dictRemove(d, @as(i64, 1));
        try tx.dictRemove(d, @as(i64, 2));
        try tx.dictPut(d, @as(i64, 1), Ref(Order).fromOid(b_oid));
        try tx.dictPut(d, @as(i64, 2), Ref(Order).fromOid(a_oid));
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const d = zom.DictRef(Order, i64).fromOid(dict_oid);
        const k1 = try tx.dictGet(d, @as(i64, 1));
        const k2 = try tx.dictGet(d, @as(i64, 2));
        try std.testing.expect(k1.?.oid.eql(b_oid));
        try std.testing.expect(k2.?.oid.eql(a_oid));
        try std.testing.expectEqual(@as(u64, 2), try tx.dictCount(d));
    }
}

test "non-unique dictionary allows several members under one key" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    // A UNIQUE dictionary coalesces repeated puts of one key; a multi
    // dictionary keeps every member, ordered by member serial.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const m = try tx.createDictMulti(Order, i64);
        const a = try tx.create(Order, .{ .order_number = 1, .amount = 1 });
        const b = try tx.create(Order, .{ .order_number = 2, .amount = 2 });
        try tx.dictPut(m, @as(i64, 7), a);
        try tx.dictPut(m, @as(i64, 7), b);
        _ = try expectCommitted(try tx.commit()); // allowed: non-unique

        var ro = try session.begin(.read_only);
        defer ro.deinit();
        try std.testing.expectEqual(@as(u64, 2), try ro.dictCount(m));
        var iter7 = try ro.dictIter(m);
        try std.testing.expectEqual(a.oid.serial, iter7.next().?.member.oid.serial);
        try std.testing.expectEqual(b.oid.serial, iter7.next().?.member.oid.serial);
    }
}

test "deleting a member removes its collection memberships" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var set_oid: zom.Oid = undefined;
    var a_oid: zom.Oid = undefined;
    var b_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const set = try tx.createSet(Customer);
        set_oid = set.oid;
        const a = try tx.create(Customer, .{ .name = "A", .credit_limit = 1 });
        const b = try tx.create(Customer, .{ .name = "B", .credit_limit = 2 });
        a_oid = a.oid;
        b_oid = b.oid;
        try tx.setAdd(set, a);
        try tx.setAdd(set, b);
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Delete member A: propagation must purge its membership.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Customer).fromOid(a_oid));
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const set = zom.SetRef(Customer).fromOid(set_oid);
        try std.testing.expectEqual(@as(u64, 1), try tx.setCount(set));
        var it = try tx.setIter(set);
        try std.testing.expectEqual(b_oid.serial, it.next().?.member.oid.serial);
        try std.testing.expect(it.next() == null);
    }
}

test "deleting a collection purges entries; wrong-typed handle rejected" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var set_oid: zom.Oid = undefined;
    var member_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const set = try tx.createSet(Customer);
        set_oid = set.oid;
        const a = try tx.create(Customer, .{ .name = "A", .credit_limit = 1 });
        member_oid = a.oid;
        try tx.setAdd(set, a);
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Wrong key-kind use of the OID: dict ops on a set conflict.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try std.testing.expectError(
            error.ClassMismatch,
            tx.dictPut(zom.DictRef(Customer, i64).fromOid(set_oid), @as(i64, 1), Ref(Customer).fromOid(member_oid)),
        );
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.deleteCollection(zom.SetRef(Customer).fromOid(set_oid));
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectError(
            error.NotFound,
            tx.setCount(zom.SetRef(Customer).fromOid(set_oid)),
        );
        // The member object itself survives.
        try std.testing.expectEqualStrings("A", try tx.get(Ref(Customer).fromOid(member_oid), .name));
    }
}

test "named roots: set, get, class check, remove, overlay, persist" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var c_oid: zom.Oid = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "Root", .credit_limit = 5 });
        c_oid = c.oid;
        try tx.setRoot("main", c);

        // Read-your-writes on roots.
        const via_root = try tx.getRoot(Customer, "main");
        try std.testing.expect(via_root != null);
        try std.testing.expect(via_root.?.oid.eql(c_oid));

        // Wrong-typed root lookup.
        try std.testing.expectError(error.ClassMismatch, tx.getRoot(Order, "main"));

        _ = try expectCommitted(try tx.commit());
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const via_root = try tx.getRoot(Customer, "main");
        try std.testing.expect(via_root != null);
        try std.testing.expectEqualStrings("Root", try tx.get(via_root.?, .name));
    }
    {
        // Remove the root; lookup goes null and persists.
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.removeRoot("main");
        _ = try expectCommitted(try tx.commit());

        var tx2 = try session.begin(.read_only);
        defer tx2.deinit();
        try std.testing.expect((try tx2.getRoot(Customer, "main")) == null);
    }
}

test "transients: session-local lifecycle, never persistently resolvable" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    const scratch = struct {
        pub const zom = .{
            .class_id = 4001,
            .layout_version = 1,
            .property_ids = .{ .note = 1, .customer = 2 },
        };
        note: []const u8,
        customer: ?Ref(Customer) = null, // transient -> persistent is allowed
    };

    const c = blk: {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const cust = try tx.create(Customer, .{ .name = "C", .credit_limit = 1 });
        _ = try expectCommitted(try tx.commit());
        break :blk cust;
    };

    // Transients need no transaction.
    const t1 = try session.createTransient(scratch, .{ .note = "hello", .customer = c });
    try std.testing.expectEqualStrings("hello", try session.getTransient(t1, .note));
    try session.setTransient(t1, .note, @as([]const u8, "updated"));
    try std.testing.expectEqualStrings("updated", try session.getTransient(t1, .note));

    // Transient -> persistent reference resolves normally.
    const cust_ref = try session.getTransient(t1, .customer);
    try std.testing.expect(cust_ref != null);

    // A transient-shaped OID can never resolve as a persistent object
    // (runtime half of T-05; the compile-time half is the type system).
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    try std.testing.expectError(
        error.LifetimeViolation,
        tx.get(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = t1.serial }), .name),
    );

    // Explicit destruction; lookup fails afterwards.
    try session.destroyTransient(t1);
    try std.testing.expectError(error.NotFound, session.getTransient(t1, .note));
}

test "event log: database events are written to the logfile" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const log_path = try tdb.logPath();
    defer std.testing.allocator.free(log_path);

    {
        const db = try tdb.openLogged();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "Logged", .credit_limit = 1 });
        _ = c;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Reopen: the incarnation advances and is visible in the log.
        const db = try tdb.openLogged();
        defer db.close();
    }

    var buf: [16384]u8 = undefined;
    const content = try std.Io.Dir.cwd().readFile(std.testing.io, log_path, &buf);
    try std.testing.expect(std.mem.indexOf(u8, content, "event=db_open") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "event=txn_begin") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "event=commit_start") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "event=commit_done") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "event=serial_alloc") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "event=db_close") != null);
    // Two opens -> incarnations 1 and 2 both logged.
    try std.testing.expect(std.mem.indexOf(u8, content, "inc=1 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "inc=2 ") != null);
}

test "createDictRaw: out-of-range key kind is InvalidArgument, not ClassMismatch" {
    // 3002 = Order's class id in this suite; raw creates do not require a
    // registered class.
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    // 0 = set and 4 = sequence are real key kinds but not dict-addressable;
    // the range guard is argument validation and must not surface as
    // ClassMismatch.
    try std.testing.expectError(error.InvalidArgument, tx.createDictRaw(3002, 0, true));
    try std.testing.expectError(error.InvalidArgument, tx.createDictRaw(3002, 4, true));
    // In-range kind (1 = int_signed) still stages a dict. The txn is never
    // committed; deinit aborts it.
    _ = try tx.createDictRaw(3002, 1, true);
}

test "raw dict faces enforce max_key_len at the stage site, not scan time" {
    // The Raw (wire) faces must carry the same bound the typed face
    // enforces in encodeKeyBytes: an oversized key is ARGUMENT
    // validation at put/remove/get time — never a committed row that
    // turns every later scan into CorruptionDetected.
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    try db.registerClass(Order); // the certifier walks every stored payload
    var session = db.session();
    defer session.deinit();

    var dict_oid: zom.Oid = undefined;
    var o_serial: u64 = 0;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const d = try tx.createDictRaw(3002, 1, true);
        dict_oid = .{ .database_id = db.db_id, .serial = d };
        const o = try tx.create(Order, .{ .order_number = 1, .amount = 1 });
        o_serial = o.oid.serial;
        var kb: [8]u8 = undefined;
        try tx.dictPutRaw(dict_oid.serial, zom.encodeKey(i64, 10, &kb), o.oid.serial);
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        const big: [257]u8 = @splat('x');
        try std.testing.expectError(error.KeyTooLong, tx.dictPutRaw(dict_oid.serial, &big, o_serial));
        try std.testing.expectError(error.KeyTooLong, tx.dictRemoveRaw(dict_oid.serial, &big));
        try std.testing.expectError(error.KeyTooLong, tx.dictGetRaw(dict_oid.serial, &big));

        // Exactly-at-the-limit key is legal and stages fine.
        const edge: [256]u8 = @splat('y');
        try tx.dictPutRaw(dict_oid.serial, &edge, o_serial);
    }
    {
        // Aborted above: committed state holds only key 10; certifier
        // green (no oversized rows ever reached storage).
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const entries = try tx.dictIterRaw(dict_oid.serial, tx.arena());
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        _ = try tx.commit();
    }
    {
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
}

test "insert-only across the commit boundary: a live key conflicts, the holder keeps it" {
    // Pins the dictPut UPSERT semantics at the DURABLE face (the T-13-lite
    // overwrite above lives entirely in one transaction): put key K, commit;
    // a second transaction re-puts K. The count stays flat, the member is
    // replaced, and the old member is unreachable by key — no duplicate_key
    // conflict is raised for an owned standalone dictionary.
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var dict_oid: zom.Oid = undefined;
    var v1_oid: zom.Oid = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Order); // the certifier walks every stored payload
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const d = try tx.createDict(Order, i64);
        dict_oid = d.oid;
        const v1 = try tx.create(Order, .{ .order_number = 1, .amount = 1 });
        v1_oid = v1.oid;
        try tx.dictPut(d, @as(i64, 7), v1);
        _ = try expectCommitted(try tx.commit());
    }
    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Order);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const d = zom.DictRef(Order, i64).fromOid(dict_oid);

        // Precondition: the durable entry resolves to v1.
        const before = try tx.dictGet(d, @as(i64, 7));
        try std.testing.expect(before.?.oid.eql(v1_oid));
        try std.testing.expectEqual(@as(u64, 1), try tx.dictCount(d));

        // INSERT-ONLY across the commit boundary: a put of the LIVE key
        // held by a different member conflicts at stage time — the
        // durable face behaves exactly like the staged face.
        const v2 = try tx.create(Order, .{ .order_number = 2, .amount = 2 });
        try std.testing.expectError(error.DuplicateKey, tx.dictPut(d, @as(i64, 7), v2));
        try std.testing.expectEqual(@as(u64, 1), try tx.dictCount(d));
        const still = try tx.dictGet(d, @as(i64, 7));
        try std.testing.expect(still.?.oid.eql(v1_oid));
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Durable after restart: the ORIGINAL member still holds the key.
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const d = zom.DictRef(Order, i64).fromOid(dict_oid);
        try std.testing.expectEqual(@as(u64, 1), try tx.dictCount(d));
        const got = try tx.dictGet(d, @as(i64, 7));
        try std.testing.expectEqual(@as(i64, 1), try tx.get(got.?, .order_number));
        var it = try tx.dictIter(d);
        var seen: usize = 0;
        while (it.next()) |e| {
            try std.testing.expect(e.member.oid.eql(got.?.oid));
            seen += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), seen);
        _ = try tx.commit();
    }
    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Order);
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        if (!report.ok()) {
            for (report.problems) |p| {
                std.debug.print("  certify problem: {s} serial={d}\n", .{ @tagName(p.kind), p.serial });
            }
        }
        try std.testing.expect(report.ok());
    }
}
