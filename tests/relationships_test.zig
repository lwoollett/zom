//! Relationship-core tests (spec.md "Relationships and inverses",
//! "Deletion and ownership"): T-11, T-12, T-16, T-17, T-18, T-19, plus
//! derived-inverse conflicts, nullification, one-to-one uniqueness, and
//! dangling-reference rejection.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

const Customer = struct {
    pub const zom = .{
        .class_id = 7001,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const Order = struct {
    pub const zom = .{
        .class_id = 7002,
        .layout_version = 1,
        .property_ids = .{ .order_number = 1, .amount = 2, .customer = 3 },
        .relationships = .{
            .customer = .{ .id = 20, .cardinality = .one_to_many, .on_delete = .nullify },
        },
    };
    order_number: i64,
    amount: f64,
    customer: ?Ref(Customer) = null,
};

const Part = struct {
    pub const zom = .{
        .class_id = 7003,
        .layout_version = 1,
        .property_ids = .{ .label = 1, .assembly = 2 },
        .relationships = .{
            .assembly = .{ .id = 21, .cardinality = .one_to_many, .on_delete = .cascade },
        },
    };
    label: []const u8,
    assembly: ?Ref(Customer) = null,
};

const Node = struct {
    pub const zom = .{
        .class_id = 7005,
        .layout_version = 1,
        .property_ids = .{ .label = 1, .parent = 2 },
        .relationships = .{
            .parent = .{ .id = 23, .cardinality = .one_to_many, .on_delete = .cascade },
        },
    };
    label: []const u8,
    parent: ?Ref(Node) = null,
};

const Invoice = struct {
    pub const zom = .{
        .class_id = 7004,
        .layout_version = 1,
        .property_ids = .{ .number = 1, .customer = 2 },
        .relationships = .{
            .customer = .{ .id = 22, .cardinality = .one_to_one, .on_delete = .restrict },
        },
    };
    number: i64,
    customer: ?Ref(Customer) = null,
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

    /// Opens with all relationship classes registered.
    fn open(self: *TestDb) !*zom.Database {
        const db = try zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
        errdefer db.close();
        try db.registerClass(Customer);
        try db.registerClass(Order);
        try db.registerClass(Part);
        try db.registerClass(Node);
        try db.registerClass(Invoice);
        return db;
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

test "T-11 assign child to parent: both endpoints agree after commit" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var c_oid: zom.Oid = undefined;
    var o_oid: zom.Oid = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        const customer = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1 });
        const order = try tx.create(Order, .{ .order_number = 1, .amount = 9.0, .customer = customer });
        c_oid = customer.oid;
        o_oid = order.oid;

        // Read-your-writes: the inverse sees the staged reference.
        try std.testing.expect(try tx.inverseContains(customer, order, Order, .customer));
        try std.testing.expectEqual(@as(u64, 1), try tx.inverseCount(customer, Order, .customer));

        _ = try expectCommitted(try tx.commit());
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();

        const customer = Ref(Customer).fromOid(c_oid);
        const order = Ref(Order).fromOid(o_oid);
        try std.testing.expectEqual(@as(u64, 1), try tx.inverseCount(customer, Order, .customer));
        var it = try tx.inverseOf(customer, Order, .customer);
        const entry = it.next().?;
        try std.testing.expect(it.next() == null);
        try std.testing.expectEqual(o_oid.serial, entry.member.oid.serial);
        // Canonical endpoint agrees with the derived inverse.
        try std.testing.expect((try tx.get(order, .customer)).?.oid.eql(c_oid));
    }
}

test "T-12 reparent multiple times: only final inverse membership remains" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var a_oid: zom.Oid = undefined;
    var b_oid: zom.Oid = undefined;
    var o_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const a = try tx.create(Customer, .{ .name = "A", .credit_limit = 1 });
        const b = try tx.create(Customer, .{ .name = "B", .credit_limit = 2 });
        const o = try tx.create(Order, .{ .order_number = 1, .amount = 1, .customer = a });
        a_oid = a.oid;
        b_oid = b.oid;
        o_oid = o.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // A -> B -> A reparenting within one transaction: only the final
        // membership survives.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const o = Ref(Order).fromOid(o_oid);
        const a = Ref(Customer).fromOid(a_oid);
        const b = Ref(Customer).fromOid(b_oid);
        try tx.set(o, .customer, b);
        try tx.set(o, .customer, a);
        try tx.set(o, .customer, b);

        try std.testing.expectEqual(@as(u64, 1), try tx.inverseCount(b, Order, .customer));
        try std.testing.expectEqual(@as(u64, 0), try tx.inverseCount(a, Order, .customer));
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const a = Ref(Customer).fromOid(a_oid);
        const b = Ref(Customer).fromOid(b_oid);
        try std.testing.expectEqual(@as(u64, 0), try tx.inverseCount(a, Order, .customer));
        try std.testing.expectEqual(@as(u64, 1), try tx.inverseCount(b, Order, .customer));
    }
}

test "T-16 abort after inverse maintenance: no relationship side effects persist" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var a_oid: zom.Oid = undefined;
    var b_oid: zom.Oid = undefined;
    var o_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const a = try tx.create(Customer, .{ .name = "A", .credit_limit = 1 });
        const b = try tx.create(Customer, .{ .name = "B", .credit_limit = 2 });
        const o = try tx.create(Order, .{ .order_number = 1, .amount = 1, .customer = a });
        a_oid = a.oid;
        b_oid = b.oid;
        o_oid = o.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Reparent o: A -> B, then abort.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.set(Ref(Order).fromOid(o_oid), .customer, Ref(Customer).fromOid(b_oid));
        try std.testing.expectEqual(@as(u64, 1), try tx.inverseCount(Ref(Customer).fromOid(b_oid), Order, .customer));
        tx.abort();
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqual(@as(u64, 1), try tx.inverseCount(Ref(Customer).fromOid(a_oid), Order, .customer));
        try std.testing.expectEqual(@as(u64, 0), try tx.inverseCount(Ref(Customer).fromOid(b_oid), Order, .customer));
        try std.testing.expectEqual(a_oid.serial, (try tx.get(Ref(Order).fromOid(o_oid), .customer)).?.oid.serial);
    }
}

test "inverse read conflicts with concurrent reference change" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var a_oid: zom.Oid = undefined;
    var b_oid: zom.Oid = undefined;
    var o_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const a = try tx.create(Customer, .{ .name = "A", .credit_limit = 1 });
        const b = try tx.create(Customer, .{ .name = "B", .credit_limit = 2 });
        const o = try tx.create(Order, .{ .order_number = 1, .amount = 1, .customer = a });
        a_oid = a.oid;
        b_oid = b.oid;
        o_oid = o.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Y reads A's inverse (edge-version dependency), X reparents and
        // commits, Y commits a write: conflict.
        var tx_y = try session.begin(.read_write);
        defer tx_y.deinit();
        _ = try tx_y.inverseCount(Ref(Customer).fromOid(a_oid), Order, .customer);

        var tx_x = try session.begin(.read_write);
        defer tx_x.deinit();
        try tx_x.set(Ref(Order).fromOid(o_oid), .customer, Ref(Customer).fromOid(b_oid));
        _ = try expectCommitted(try tx_x.commit());

        _ = try tx_y.create(Customer, .{ .name = "Y", .credit_limit = 0 });
        const result = try tx_y.commit();
        switch (result) {
            .conflict => |c| try std.testing.expectEqual(zom.ConflictKind.reference_conflict, c.kind),
            .committed => return error.TestExpectedConflict,
        }
    }
}

test "nullify: deleting the target clears optional references" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var c_oid: zom.Oid = undefined;
    var o_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "Gone", .credit_limit = 1 });
        const o = try tx.create(Order, .{ .order_number = 1, .amount = 1, .customer = c });
        c_oid = c.oid;
        o_oid = o.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Customer).fromOid(c_oid));
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const o = Ref(Order).fromOid(o_oid);
        try std.testing.expect((try tx.get(o, .customer)) == null);
        try std.testing.expectError(error.NotFound, tx.readEdition(Ref(Customer).fromOid(c_oid)));
    }
}

test "T-19 restrict: deleting a referenced target is rejected" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var c_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "Locked", .credit_limit = 1 });
        _ = try tx.create(Invoice, .{ .number = 1, .customer = c });
        c_oid = c.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Customer).fromOid(c_oid));
        try std.testing.expectError(error.DeleteRestricted, tx.commit());
    }
    {
        // Still present after the rejected deletion.
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqualStrings("Locked", try tx.get(Ref(Customer).fromOid(c_oid), .name));
    }
}

test "T-17 cascade: deleting the owner deletes children atomically" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var asm_oid: zom.Oid = undefined;
    var p1_oid: zom.Oid = undefined;
    var p2_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const assembly = try tx.create(Customer, .{ .name = "Assembly", .credit_limit = 0 });
        const p1 = try tx.create(Part, .{ .label = "p1", .assembly = assembly });
        const p2 = try tx.create(Part, .{ .label = "p2", .assembly = assembly });
        asm_oid = assembly.oid;
        p1_oid = p1.oid;
        p2_oid = p2.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Customer).fromOid(asm_oid));
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectError(error.NotFound, tx.readEdition(Ref(Customer).fromOid(asm_oid)));
        try std.testing.expectError(error.NotFound, tx.readEdition(Ref(Part).fromOid(p1_oid)));
        try std.testing.expectError(error.NotFound, tx.readEdition(Ref(Part).fromOid(p2_oid)));
    }
}

test "T-34 created-then-deleted parent: same-tx cascade children never commit (zom_issues #1)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    // Parent and children created and the parent deleted within one
    // transaction: the children are discarded with the parent (same
    // semantics as a committed parent), never committed as orphans.
    var p1_oid: zom.Oid = undefined;
    var p2_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const assembly = try tx.create(Customer, .{ .name = "Assembly", .credit_limit = 0 });
        const p1 = try tx.create(Part, .{ .label = "p1", .assembly = assembly });
        const p2 = try tx.create(Part, .{ .label = "p2", .assembly = assembly });
        p1_oid = p1.oid;
        p2_oid = p2.oid;
        try tx.delete(assembly);
        // The discard of the same-tx children materialises at commit
        // (commit-time planner); read-your-writes still shows them here.
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectError(error.NotFound, tx.readEdition(Ref(Part).fromOid(p1_oid)));
        try std.testing.expectError(error.NotFound, tx.readEdition(Ref(Part).fromOid(p2_oid)));
        try std.testing.expectEqual(@as(u64, 0), try tx.allInstancesCount(Customer));
    }

    // Deep chains: grandchild cascade-discards transitively.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const root = try tx.create(Node, .{ .label = "root" });
        const mid = try tx.create(Node, .{ .label = "mid", .parent = root });
        _ = try tx.create(Node, .{ .label = "leaf", .parent = mid });
        try tx.delete(root);
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqual(@as(u64, 0), try tx.allInstancesCount(Node));
    }
}

test "created-then-deleted target: same-tx nullify child commits cleared" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var order_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const customer = try tx.create(Customer, .{ .name = "Gone", .credit_limit = 0 });
        const order = try tx.create(Order, .{ .order_number = 1, .amount = 1.0, .customer = customer });
        order_oid = order.oid;
        try tx.delete(customer);
        // Nullification of the same-tx child materialises at commit
        // (commit-time planner); read-your-writes still shows the edge.
        try std.testing.expect((try tx.get(order, .customer)) != null);
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const order = Ref(Order).fromOid(order_oid);
        try std.testing.expectEqual(@as(i64, 1), try tx.get(order, .order_number));
        try std.testing.expect((try tx.get(order, .customer)) == null);
    }
}

test "created-then-deleted target: same-tx restrict referrer rejects the commit" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const customer = try tx.create(Customer, .{ .name = "Kept", .credit_limit = 0 });
        _ = try tx.create(Invoice, .{ .number = 1, .customer = customer });
        try tx.delete(customer);
        try std.testing.expectError(error.DeleteRestricted, tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqual(@as(u64, 0), try tx.allInstancesCount(Customer));
        try std.testing.expectEqual(@as(u64, 0), try tx.allInstancesCount(Invoice));
    }
}

test "cascade is atomic: a mid-cascade failure leaves nothing deleted" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var asm_oid: zom.Oid = undefined;
    var p1_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const assembly = try tx.create(Customer, .{ .name = "Assembly", .credit_limit = 0 });
        const p1 = try tx.create(Part, .{ .label = "p1", .assembly = assembly });
        asm_oid = assembly.oid;
        p1_oid = p1.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Inject a failure after the relationship plan: the whole cascade
        // (parent + child) must roll back together.
        db.fault_point = .before_apply;
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Customer).fromOid(asm_oid));
        try std.testing.expectError(error.InjectedFault, tx.commit());
        db.fault_point = .none;
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqualStrings("Assembly", try tx.get(Ref(Customer).fromOid(asm_oid), .name));
        try std.testing.expectEqualStrings("p1", try tx.get(Ref(Part).fromOid(p1_oid), .label));
    }
}

// ---------------------------------------------------------------------------
// T-26: fail allocation during relationship planning
// ---------------------------------------------------------------------------

test "T-26 fault during planning: nullify staged state rolls back cleanly" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var asm_oid: zom.Oid = undefined;
    var o1_oid: zom.Oid = undefined;
    var o2_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const assembly = try tx.create(Customer, .{ .name = "Assembly", .credit_limit = 0 });
        const o1 = try tx.create(Order, .{ .order_number = 1, .amount = 1, .customer = assembly });
        const o2 = try tx.create(Order, .{ .order_number = 2, .amount = 1, .customer = assembly });
        asm_oid = assembly.oid;
        o1_oid = o1.oid;
        o2_oid = o2.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // The fault fires INSIDE planDeletions, after the first nullify
        // has already staged an updated payload for o1 — a class of
        // failure no existing fault point reaches (they all fire after
        // planning completes). The commit's errdefer must roll the
        // whole storage transaction back: neither the delete nor the
        // staged nullification may survive.
        db.fault_point = .during_plan;
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Customer).fromOid(asm_oid));
        try std.testing.expectError(error.InjectedFault, tx.commit());
        db.fault_point = .none;
    }
    {
        // Durable state unchanged: owner alive, both orders still
        // reference it (the staged nullify of o1 was discarded with the
        // transaction).
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqualStrings("Assembly", try tx.get(Ref(Customer).fromOid(asm_oid), .name));
        try std.testing.expectEqual(@as(u64, 2), try tx.inverseCount(Ref(Customer).fromOid(asm_oid), Order, .customer));
        _ = try tx.commit();
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
    {
        // A fresh transaction after the fault commits normally: the
        // fault consumed itself (takeFault resets to .none), so the
        // nullify runs to completion and the orders survive cleared.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Customer).fromOid(asm_oid));
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        // Owner gone; orders survive with the reference nulled.
        try std.testing.expectEqual(@as(u64, 2), try tx.allInstancesCount(Order));
        _ = try tx.commit();
    }
}

test "T-26 fault during planning: cascade expansion rolls back cleanly" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var asm_oid: zom.Oid = undefined;
    var p1_oid: zom.Oid = undefined;
    var p2_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const assembly = try tx.create(Customer, .{ .name = "Root", .credit_limit = 0 });
        const p1 = try tx.create(Part, .{ .label = "p1", .assembly = assembly });
        const p2 = try tx.create(Part, .{ .label = "p2", .assembly = assembly });
        asm_oid = assembly.oid;
        p1_oid = p1.oid;
        p2_oid = p2.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // The fault fires after the FIRST cascade expansion staged its
        // deletion; the second part is never even planned.
        db.fault_point = .during_plan;
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Customer).fromOid(asm_oid));
        try std.testing.expectError(error.InjectedFault, tx.commit());
        db.fault_point = .none;
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqualStrings("Root", try tx.get(Ref(Customer).fromOid(asm_oid), .name));
        try std.testing.expectEqualStrings("p1", try tx.get(Ref(Part).fromOid(p1_oid), .label));
        try std.testing.expectEqualStrings("p2", try tx.get(Ref(Part).fromOid(p2_oid), .label));
        _ = try tx.commit();
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
}
test "cascade refuses frozen children; authority thaw unlocks (zom_issues #10)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var asm_oid: zom.Oid = undefined;
    var p1_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const assembly = try tx.create(Customer, .{ .name = "Assembly", .credit_limit = 0 });
        const p1 = try tx.create(Part, .{ .label = "frozen-child", .assembly = assembly });
        asm_oid = assembly.oid;
        p1_oid = p1.oid;
        // Freeze-at-create pattern: the child is frozen history from
        // its first commit onward.
        try tx.freeze(p1);
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Deleting the owner would cascade into the frozen child: the
        // check is uniform with tx.delete / nullify — deterministic
        // ImmutableViolation at mutation time, nothing deleted.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Customer).fromOid(asm_oid));
        try std.testing.expectError(error.ImmutableViolation, tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqualStrings("frozen-child", try tx.get(Ref(Part).fromOid(p1_oid), .label));
        try std.testing.expectEqualStrings("Assembly", try tx.get(Ref(Customer).fromOid(asm_oid), .name));
    }
    {
        // The sanctioned way to destroy frozen history: explicit
        // authority thaw, then the cascade proceeds.
        try db.thaw(p1_oid.serial);
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Customer).fromOid(asm_oid));
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectError(error.NotFound, tx.get(Ref(Part).fromOid(p1_oid), .label));
        try std.testing.expectError(error.NotFound, tx.get(Ref(Customer).fromOid(asm_oid), .name));
    }
}

test "T-18 ownership cycle is rejected" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var x_oid: zom.Oid = undefined;
    var y_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const x = try tx.create(Node, .{ .label = "X" });
        const y = try tx.create(Node, .{ .label = "Y", .parent = x }); // X owns Y
        x_oid = x.oid;
        y_oid = y.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Direct self-ownership.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try std.testing.expectError(
            error.OwnershipCycle,
            tx.set(Ref(Node).fromOid(x_oid), .parent, Ref(Node).fromOid(x_oid)),
        );
    }
    {
        // X owns Y; making Y own X closes a cycle.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try std.testing.expectError(
            error.OwnershipCycle,
            tx.set(Ref(Node).fromOid(x_oid), .parent, Ref(Node).fromOid(y_oid)),
        );
    }
    {
        // A deeper chain: Z owned by Y; Z owning X still closes the cycle.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const z = try tx.create(Node, .{ .label = "Z", .parent = Ref(Node).fromOid(y_oid) });
        try std.testing.expectError(
            error.OwnershipCycle,
            tx.set(Ref(Node).fromOid(x_oid), .parent, z),
        );
        // The same-transaction staged chain is visible to the check.
        _ = try expectCommitted(try tx.commit());
    }
}

test "one-to-one: a second reference to the same target is rejected at commit" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var c_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "One", .credit_limit = 1 });
        c_oid = c.oid;
        _ = try tx.create(Invoice, .{ .number = 1, .customer = c });
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.create(Invoice, .{ .number = 2, .customer = Ref(Customer).fromOid(c_oid) });
        const result = try tx.commit();
        switch (result) {
            .conflict => |cf| try std.testing.expectEqual(zom.ConflictKind.duplicate_key, cf.kind),
            .committed => return error.TestExpectedConflict,
        }
    }
}

test "dangling reference from unvalidated create is rejected at commit" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        // Ref to a fabricated serial: create() does not resolve ref fields,
        // so commit-time reference validation must reject it.
        const fake = Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = db.peekNextSerial() + 100 });
        _ = try tx.create(Order, .{ .order_number = 1, .amount = 1, .customer = fake });
        try std.testing.expectError(error.InvalidReference, tx.commit());
    }
}

test "cascade limit is enforced" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var asm_oid: zom.Oid = undefined;
    var p1_oid: zom.Oid = undefined;
    var p2_oid: zom.Oid = undefined;
    {
        // Default limits allow building the ownership graph.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const assembly = try tx.create(Customer, .{ .name = "A", .credit_limit = 0 });
        const p1 = try tx.create(Part, .{ .label = "p1", .assembly = assembly });
        const p2 = try tx.create(Part, .{ .label = "p2", .assembly = assembly });
        asm_oid = assembly.oid;
        p1_oid = p1.oid;
        p2_oid = p2.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Tighten the staged-object budget (limits are read at begin).
        // Deleting the assembly needs 3 staged deletions; the budget
        // allows 2 -> bounded rejection before any partial application.
        db.limits.max_staged_objects = 2;
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Customer).fromOid(asm_oid));
        try std.testing.expectError(error.CascadeLimitExceeded, tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqualStrings("A", try tx.get(Ref(Customer).fromOid(asm_oid), .name));
        try std.testing.expectEqualStrings("p1", try tx.get(Ref(Part).fromOid(p1_oid), .label));
        try std.testing.expectEqualStrings("p2", try tx.get(Ref(Part).fromOid(p2_oid), .label));
    }
}
