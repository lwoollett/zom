//! P1 completion tests: member-key dictionaries (T-13), node-shared
//! transients, inspection, offline migration (T-27), the logical certifier
//! (T-28), and consistent backup/restore (T-29).

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

const Customer = struct {
    pub const zom = .{
        .class_id = 8001,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const Order = struct {
    pub const zom = .{
        .class_id = 8002,
        .layout_version = 1,
        .property_ids = .{ .order_number = 1, .amount = 2, .customer = 3 },
        .relationships = .{
            .customer = .{
                .id = 30,
                .cardinality = .one_to_many,
                .on_delete = .nullify,
                .member_key = .{ .field = .order_number, .unique = true },
            },
        },
    };
    order_number: i64,
    amount: f64,
    customer: ?Ref(Customer) = null,
};

const ItemV1 = struct {
    pub const zom = .{
        .class_id = 8003,
        .layout_version = 1,
        .property_ids = .{ .a = 1 },
    };
    a: i64,
};

const ItemV2 = struct {
    pub const zom = .{
        .class_id = 8003,
        .layout_version = 2,
        .property_ids = .{ .a = 1, .b = 2 },
    };
    a: i64,
    b: i64,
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
        const db = try zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
        errdefer db.close();
        try db.registerClass(Customer);
        try db.registerClass(Order);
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

// ---------------------------------------------------------------------------
// Member-key dictionaries
// ---------------------------------------------------------------------------

test "T-13 change indexed member key: old entry gone, new key resolves" {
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
        const c = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1 });
        const o = try tx.create(Order, .{ .order_number = 5, .amount = 1, .customer = c });
        c_oid = c.oid;
        o_oid = o.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // The dictionary resolves by member property before the rekey.
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const c = Ref(Customer).fromOid(c_oid);
        const got = try tx.mkGet(c, Order, .customer, @as(i64, 5));
        try std.testing.expect(got != null);
        try std.testing.expect(got.?.oid.eql(o_oid));
    }
    {
        // Rekey: change Order.order_number; membership re-keys automatically.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.set(Ref(Order).fromOid(o_oid), .order_number, @as(i64, 6));
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const c = Ref(Customer).fromOid(c_oid);
        try std.testing.expect((try tx.mkGet(c, Order, .customer, @as(i64, 5))) == null);
        const got = try tx.mkGet(c, Order, .customer, @as(i64, 6));
        try std.testing.expect(got != null);
        try std.testing.expect(got.?.oid.eql(o_oid));
        try std.testing.expectEqual(@as(u64, 1), try tx.mkCount(c, Order, .customer));

        // Iteration is keyed by the member property, ordered.
        var it = try tx.mkIter(c, Order, .customer);
        const e = it.next().?;
        try std.testing.expectEqual(@as(i64, 6), e.key);
        try std.testing.expect(it.next() == null);
    }
}

test "member-key read-your-writes: staged create visible to mkGet/mkIter/mkIterRaw" {
    // INV-04 makes uncommitted changes invisible to OTHER transactions;
    // the WRITING transaction must see its own staged final state in
    // member-key dictionaries too (same overlay semantics as tx.get).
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
        const c = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1 });
        const o = try tx.create(Order, .{ .order_number = 11, .amount = 1, .customer = c });
        c_oid = c.oid;
        o_oid = o.oid;

        // A member created earlier in THIS transaction resolves.
        const got = try tx.mkGet(c, Order, .customer, @as(i64, 11));
        try std.testing.expect(got != null);
        try std.testing.expect(got.?.oid.eql(o.oid));
        try std.testing.expectEqual(@as(u64, 1), try tx.mkCount(c, Order, .customer));
        var it = try tx.mkIter(c, Order, .customer);
        const e = it.next().?;
        try std.testing.expectEqual(@as(i64, 11), e.key);
        try std.testing.expect(e.member.oid.eql(o.oid));
        try std.testing.expect(it.next() == null);

        // The raw face sees the same staged state (wire mkEntries path).
        const raw = try tx.mkIterRaw(c_oid.serial, 30, tx.arena());
        try std.testing.expectEqual(@as(usize, 1), raw.len);
        try std.testing.expectEqual(o_oid.serial, raw[0].member);

        _ = try expectCommitted(try tx.commit());
    }
    {
        // Post-commit state matches the in-transaction view.
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const c = Ref(Customer).fromOid(c_oid);
        const got = try tx.mkGet(c, Order, .customer, @as(i64, 11));
        try std.testing.expect(got != null);
        try std.testing.expect(got.?.oid.eql(o_oid));
    }
}

test "member-key read-your-writes: staged rekey, delete, and owner delete" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var c_oid: zom.Oid = undefined;
    var o11_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1 });
        const o = try tx.create(Order, .{ .order_number = 11, .amount = 1, .customer = c });
        c_oid = c.oid;
        o11_oid = o.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = Ref(Customer).fromOid(c_oid);
        const o11 = Ref(Order).fromOid(o11_oid);

        // Staged rekey of the committed member: old key gone NOW.
        try tx.set(o11, .order_number, @as(i64, 12));
        try std.testing.expect((try tx.mkGet(c, Order, .customer, @as(i64, 11))) == null);
        const got12 = try tx.mkGet(c, Order, .customer, @as(i64, 12));
        try std.testing.expect(got12 != null);
        try std.testing.expect(got12.?.oid.eql(o11_oid));

        // Staged create + staged delete of it: net invisible.
        const o2 = try tx.create(Order, .{ .order_number = 2, .amount = 1, .customer = c });
        const got2 = try tx.mkGet(c, Order, .customer, @as(i64, 2));
        try std.testing.expect(got2 != null);
        try tx.delete(o2);
        try std.testing.expect((try tx.mkGet(c, Order, .customer, @as(i64, 2))) == null);

        // Deleted committed member vanishes from the merged view.
        const o3 = try tx.create(Order, .{ .order_number = 3, .amount = 1, .customer = c });
        try tx.delete(o3);

        try std.testing.expectEqual(@as(u64, 1), try tx.mkCount(c, Order, .customer));
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Final committed state: exactly the rekeyed member.
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const c = Ref(Customer).fromOid(c_oid);
        try std.testing.expectEqual(@as(u64, 1), try tx.mkCount(c, Order, .customer));
        try std.testing.expect((try tx.mkGet(c, Order, .customer, @as(i64, 12))) != null);
    }
    {
        // A deleted owner has no staged entries (commit purges its rows).
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Customer).fromOid(c_oid));
        var it = try tx.mkIter(Ref(Customer).fromOid(c_oid), Order, .customer);
        try std.testing.expect(it.next() == null);
        _ = try expectCommitted(try tx.commit());
    }
}

test "member-key uniqueness: duplicate final keys rejected, swap-in-txn allowed" {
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
        const c = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1 });
        c_oid = c.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Two orders under one customer sharing order_number=7.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = Ref(Customer).fromOid(c_oid);
        _ = try tx.create(Order, .{ .order_number = 7, .amount = 1, .customer = c });
        _ = try tx.create(Order, .{ .order_number = 7, .amount = 2, .customer = c });
        const result = try tx.commit();
        switch (result) {
            .conflict => |cf| {
                try std.testing.expectEqual(zom.ConflictKind.duplicate_key, cf.kind);
                // Dedicated diagnostic fields name the relationship, owner,
                // and duplicated key directly (the legacy serial/expected/
                // found triple encodes them positionally).
                try std.testing.expectEqual(@as(u32, 30), cf.rel_id);
                try std.testing.expectEqual(c_oid.serial, cf.owner_serial);
                try std.testing.expect(cf.key != null);
            },
            .committed => return error.TestExpectedConflict,
        }
    }
    {
        // Same start state, but the transaction fixes the duplicate: the
        // final state is valid, so it commits (final-state uniqueness).
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = Ref(Customer).fromOid(c_oid);
        const o1 = try tx.create(Order, .{ .order_number = 7, .amount = 1, .customer = c });
        _ = try tx.create(Order, .{ .order_number = 7, .amount = 2, .customer = c });
        try tx.set(o1, .order_number, @as(i64, 8));
        _ = try expectCommitted(try tx.commit());
    }
}

test "member-key read conflicts with concurrent rekey" {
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
        const c = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1 });
        const o = try tx.create(Order, .{ .order_number = 5, .amount = 1, .customer = c });
        c_oid = c.oid;
        o_oid = o.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Y reads the dictionary; X rekeys the member and commits; Y's
        // commit must conflict (edition dependency on the member).
        var tx_y = try session.begin(.read_write);
        defer tx_y.deinit();
        const got = try tx_y.mkGet(Ref(Customer).fromOid(c_oid), Order, .customer, @as(i64, 5));
        try std.testing.expect(got != null);

        var tx_x = try session.begin(.read_write);
        defer tx_x.deinit();
        try tx_x.set(Ref(Order).fromOid(o_oid), .order_number, @as(i64, 6));
        _ = try expectCommitted(try tx_x.commit());

        _ = try tx_y.create(Customer, .{ .name = "Y", .credit_limit = 0 });
        const result = try tx_y.commit();
        switch (result) {
            .conflict => |c| {
                try std.testing.expect(c.kind == .edition_mismatch or c.kind == .reference_conflict);
            },
            .committed => return error.TestExpectedConflict,
        }
    }
}

// ---------------------------------------------------------------------------
// Node-shared transients
// ---------------------------------------------------------------------------

test "shared transients: node-visible, never persistently resolvable" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();

    const t = try db.createSharedTransient(Customer, .{ .name = "Shared", .credit_limit = 9 });
    try db.setSharedTransient(t, .credit_limit, @as(i64, 10));

    // Visible across sessions of the same node.
    var session1 = db.session();
    defer session1.deinit();
    var session2 = db.session();
    defer session2.deinit();
    _ = try session1.begin(.read_only);
    try std.testing.expectEqual(@as(i64, 10), try db.getSharedTransient(t, .credit_limit));

    // A shared-transient serial can never resolve persistently.
    var tx = try session2.begin(.read_only);
    defer tx.deinit();
    try std.testing.expectError(
        error.LifetimeViolation,
        tx.get(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = t.serial }), .name),
    );
}

// ---------------------------------------------------------------------------
// Inspection
// ---------------------------------------------------------------------------

test "inspection reports database state" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1 });
        _ = try tx.create(Order, .{ .order_number = 1, .amount = 1, .customer = c });
        _ = try expectCommitted(try tx.commit());
    }
    const info = try db.inspect();
    try std.testing.expectEqual(@as(u64, 2), info.objects);
    try std.testing.expectEqual(@as(u64, 1), info.reference_edges);
    try std.testing.expectEqual(@as(u32, 2), info.registered_classes);
    try std.testing.expectEqual(@as(u32, 1), info.registered_relationships);
    try std.testing.expectEqual(@as(u64, 1), info.commit_seq);
    try std.testing.expectEqual(@as(u64, 1), info.schema_epoch);
}

// ---------------------------------------------------------------------------
// Offline migration (T-27)
// ---------------------------------------------------------------------------

fn migrateItemV1toV2(alloc: std.mem.Allocator, old_payload: []const u8) anyerror![]const u8 {
    const zom_codec = @import("zom").codec;
    const old = try zom_codec.decode(ItemV1, old_payload, alloc);
    const new_value = ItemV2{ .a = old.a, .b = old.a * 10 };
    var buf: std.ArrayList(u8) = .empty;
    try zom_codec.encode(ItemV2, alloc, &new_value, &buf);
    return buf.items;
}

test "T-27 migration: transform + epoch bump, crash leaves old schema" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try zom.Database.open(std.testing.allocator, tdb.path, .{ .event_log = .off });
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var item_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const item = try tx.create(ItemV1, .{ .a = 7 });
        item_oid = item.oid;
        _ = try expectCommitted(try tx.commit());
    }

    // A crash at the durability boundary leaves the OLD coherent schema.
    db.fault_point = .before_backend_commit;
    try std.testing.expectError(error.InjectedFault, db.migrateSchema(.{
        .new_epoch = 2,
        .steps = &.{.{ .class_id = 8003, .new_layout_version = 2, .transform = migrateItemV1toV2 }},
    }));
    db.fault_point = .none;
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqual(@as(i64, 7), try tx.get(Ref(ItemV1).fromOid(item_oid), .a));
        // Reading with the new layout against the old records is rejected.
        try std.testing.expectError(error.SchemaMismatch, tx.get(Ref(ItemV2).fromOid(item_oid), .b));
    }

    // A transaction begun before the migration fails epoch validation after.
    var stale = try session.begin(.read_write);
    defer stale.deinit();

    try db.migrateSchema(.{
        .new_epoch = 2,
        .steps = &.{.{ .class_id = 8003, .new_layout_version = 2, .transform = migrateItemV1toV2 }},
    });
    try std.testing.expectEqual(@as(u64, 2), db.schema_epoch);

    _ = try stale.create(ItemV1, .{ .a = 1 });
    try std.testing.expectError(error.SchemaMismatch, stale.commit());

    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const item = Ref(ItemV2).fromOid(item_oid);
        try std.testing.expectEqual(@as(i64, 7), try tx.get(item, .a));
        try std.testing.expectEqual(@as(i64, 70), try tx.get(item, .b));
    }
    {
        const info = try db.inspect();
        try std.testing.expectEqual(@as(u64, 2), info.schema_epoch);
    }
}

// ---------------------------------------------------------------------------
// Logical certifier (T-28)
// ---------------------------------------------------------------------------

test "T-28 certifier: healthy database passes, corruption is detected" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1 });
        const o = try tx.create(Order, .{ .order_number = 5, .amount = 1, .customer = c });
        const d = try tx.createDict(Order, i64);
        try tx.dictPut(d, @as(i64, 5), o);
        _ = try expectCommitted(try tx.commit());

        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
        try std.testing.expectEqual(@as(u64, 2), report.checked_objects);
    }
    {
        // Corrupt a derived dictionary entry out-of-band: the certifier
        // must detect the malformed (non-int-width) key.
        var raw = try zom.sqlite.Conn.open(tdb.path);
        defer raw.close();
        try raw.exec("UPDATE collection_entries SET key = X'0102' WHERE collection_serial = (SELECT max(serial) FROM collections);");

        const db = try tdb.open();
        defer db.close();
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(!report.ok());
        var found = false;
        for (report.problems) |p| {
            if (p.kind == .malformed_collection_key) found = true;
        }
        try std.testing.expect(found);
    }
    {
        // Remove an authoritative edge row: payload agreement breaks.
        var raw = try zom.sqlite.Conn.open(tdb.path);
        defer raw.close();
        try raw.exec("DELETE FROM reference_edges WHERE to_serial = (SELECT max(serial) FROM objects WHERE class_id = 8001);");

        const db = try tdb.open();
        defer db.close();
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(!report.ok());
        var found = false;
        for (report.problems) |p| {
            if (p.kind == .edge_payload_mismatch) found = true;
        }
        try std.testing.expect(found);
    }
    {
        // Fabricate an edge to a nonexistent target: dangling reference.
        var raw = try zom.sqlite.Conn.open(tdb.path);
        defer raw.close();
        try raw.exec(
            \\INSERT INTO reference_edges(from_serial, property_id, to_serial, relationship_id)
            \\VALUES ((SELECT max(serial) FROM objects WHERE class_id = 8002), 3, 999999, 30);
        );

        const db = try tdb.open();
        defer db.close();
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        var found = false;
        for (report.problems) |p| {
            if (p.kind == .dangling_reference) found = true;
        }
        try std.testing.expect(found);
    }
}

// ---------------------------------------------------------------------------
// Consistent backup + restore (T-29)
// ---------------------------------------------------------------------------

test "T-29 backup under an open snapshot, restore yields coherent database" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const backup_path = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/backup.db",
        .{tdb.tmp.sub_path},
        0,
    );
    defer std.testing.allocator.free(backup_path);

    var first_oid: zom.Oid = undefined;
    var second_oid: zom.Oid = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const c = try tx.create(Customer, .{ .name = "First", .credit_limit = 1 });
            const o = try tx.create(Order, .{ .order_number = 1, .amount = 1, .customer = c });
            first_oid = c.oid;
            second_oid = o.oid;
            _ = try expectCommitted(try tx.commit());
        }

        // A long-running read holds a snapshot while the backup runs: the
        // backup must still be transactionally consistent.
        var reader = try session.begin(.read_only);
        defer reader.deinit();
        try db.backupTo(backup_path);

        // Post-backup commits must not appear in the backup.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.create(Customer, .{ .name = "AfterBackup", .credit_limit = 2 });
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Restore: overwrite the database file with the backup bytes
        // (checkpointed state included; stale WAL sidecars removed).
        const io = std.testing.io;
        const cwd = std.Io.Dir.cwd();
        var buf: [1 << 20]u8 = undefined;
        const bytes = try cwd.readFile(io, backup_path, &buf);

        const db_copy = try zom.Database.open(std.testing.allocator, tdb.path, .{ .event_log = .off });
        db_copy.close();

        cwd.deleteFile(io, tdb.path) catch {};
        try cwd.writeFile(io, .{ .sub_path = tdb.path, .data = bytes });

        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();

        try std.testing.expectEqualStrings("First", try tx.get(Ref(Customer).fromOid(first_oid), .name));
        const got = try tx.mkGet(Ref(Customer).fromOid(first_oid), Order, .customer, @as(i64, 1));
        try std.testing.expect(got != null);
        try std.testing.expect(got.?.oid.eql(second_oid));
        // The post-backup commit is gone; the restored database is coherent.
        try std.testing.expect((try tx.getRoot(Customer, "missing")) == null);
        const info = try db.inspect();
        try std.testing.expectEqual(@as(u64, 2), info.objects);
    }
}

// ---------------------------------------------------------------------------
// Fork/clone (spec "Database copies and restores": the SECOND restore mode —
// new database identity, database-qualified references rewritten).
// ---------------------------------------------------------------------------

test "forkTo clones with a NEW identity: refs rebase, source refs rejected" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const fork_path = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/fork.db",
        .{tdb.tmp.sub_path},
        0,
    );
    defer std.testing.allocator.free(fork_path);

    var source_id: zom.DatabaseId = undefined;
    var clone_id: zom.DatabaseId = undefined;
    var first_serial: u64 = 0;
    var second_serial: u64 = 0;

    {
        const db = try tdb.open();
        defer db.close();
        source_id = db.db_id;
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 7 });
        const o = try tx.create(Order, .{ .order_number = 9, .amount = 2, .customer = c });
        first_serial = c.oid.serial;
        second_serial = o.oid.serial;
        _ = try expectCommitted(try tx.commit());

        // Fork while the source authority stays open and usable.
        try db.forkTo(std.testing.allocator, fork_path);

        // The source is untouched and still fully usable after forking.
        var tx2 = try session.begin(.read_write);
        defer tx2.deinit();
        _ = try tx2.create(Customer, .{ .name = "PostFork", .credit_limit = 3 });
        _ = try expectCommitted(try tx2.commit());
    }

    {
        // The clone opens as a normal database with a DIFFERENT identity.
        const clone = try zom.Database.open(std.testing.allocator, fork_path, .{ .event_log = .off });
        defer clone.close();
        clone_id = clone.db_id;
        try std.testing.expect(!std.mem.eql(u8, &source_id, &clone_id));

        try clone.registerClass(Customer);
        try clone.registerClass(Order);
        var session = clone.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();

        // Same serials, new identity: the clone's Oids carry clone_id.
        const c_ref = Ref(Customer).fromOid(.{ .database_id = clone_id, .serial = first_serial });
        try std.testing.expectEqualStrings("Acme", try tx.get(c_ref, .name));
        const o_ref = Ref(Order).fromOid(.{ .database_id = clone_id, .serial = second_serial });
        const order = try tx.get(o_ref, .customer);
        try std.testing.expect(order != null);
        try std.testing.expect(order.?.oid.eql(c_ref.oid)); // reference rebased, serial kept

        // The SOURCE lineage's ref does NOT resolve in the clone: the
        // forked lineage is independent (WrongDatabase), per the spec's
        // one-authority-per-lineage rule.
        try std.testing.expectError(
            error.WrongDatabase,
            tx.get(Ref(Customer).fromOid(.{ .database_id = source_id, .serial = first_serial }), .name),
        );

        // The relationship edge table stores bare serials and needs no
        // rewrite: inverse reads work in the clone.
        var back = try tx.inverseOf(c_ref, Order, .customer);
        const back_entry = back.next().?;
        try std.testing.expect(back_entry.member.oid.eql(o_ref.oid));
    }

    {
        // Source reopen: its own identity is unchanged and the post-fork
        // commit is there; the clone's objects never appeared.
        const db = try tdb.open();
        defer db.close();
        try std.testing.expect(std.mem.eql(u8, &db.db_id, &source_id));
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        var all = try tx.allInstances(Customer);
        var count: usize = 0;
        while (all.next()) |_| count += 1;
        try std.testing.expectEqual(@as(usize, 2), count); // Acme + PostFork
    }
}

test "member-key index: rebuilt on restart, certifier verifies both directions" {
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
        const c = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1 });
        const o = try tx.create(Order, .{ .order_number = 5, .amount = 1, .customer = c });
        c_oid = c.oid;
        o_oid = o.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Restart: the index is rebuilt by registerClass from authoritative
        // payloads; reads and the certifier both hold.
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const got = try tx.mkGet(Ref(Customer).fromOid(c_oid), Order, .customer, @as(i64, 5));
        try std.testing.expect(got != null);
        try std.testing.expect(got.?.oid.eql(o_oid));
        try std.testing.expectEqual(@as(u64, 1), try tx.mkCount(Ref(Customer).fromOid(c_oid), Order, .customer));
        _ = try tx.commit();
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
    {
        // Out-of-band corruption of the derived index (after the rebuild at
        // open) is detected by the certifier in both directions.
        const db = try tdb.open();
        defer db.close();
        var raw = try zom.sqlite.Conn.open(tdb.path);
        defer raw.close();
        try raw.exec("DELETE FROM member_key_index;");
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        var found = false;
        for (report.problems) |p| {
            if (p.kind == .member_key_index_mismatch) found = true;
        }
        try std.testing.expect(found);
    }
}

test "shared transients: discovery by type (no handle tables)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();

    // Absent until created; create-if-absent is idempotent and returns
    // the SAME handle every time.
    try std.testing.expect(db.sharedTransient(Customer) == null);
    const t = try db.sharedTransientOrCreate(Customer, .{ .name = "S", .credit_limit = 1 });
    try std.testing.expectEqual(t.serial, (db.sharedTransient(Customer).?).serial);
    const again = try db.sharedTransientOrCreate(Customer, .{ .name = "ignored", .credit_limit = 0 });
    try std.testing.expectEqual(t.serial, again.serial);
    try db.setSharedTransient(again, .credit_limit, @as(i64, 42));
    try std.testing.expectEqual(@as(i64, 42), try db.getSharedTransient(t, .credit_limit));
}

// ---------------------------------------------------------------------------
// Inspection — diagnostics remainder (spec v0.2 Implementation-status gap)
// ---------------------------------------------------------------------------

test "inspection: diagnostics counters track the transaction lifecycle" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var c: zom.Ref(Customer) = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        c = try tx.create(Customer, .{ .name = "A", .credit_limit = 1 });
        _ = try expectCommitted(try tx.commit());
    }
    // A discarded transaction: begin, write, abort (never committed).
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.create(Customer, .{ .name = "B", .credit_limit = 2 });
        tx.abort();
    }
    // A read-only transaction completes via validateOnly; its snapshot
    // read of the committed customer records an object read.
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        _ = try tx.get(c, .name);
        _ = try expectCommitted(try tx.commit());
    }

    const info = try db.inspect();
    // begun = completed + discarded (no live transactions at inspect).
    try std.testing.expectEqual(
        info.txns_completed + info.txns_discarded,
        info.txns_begun,
    );
    // One durable commit (the first), one validateOnly completion, one
    // discard.
    try std.testing.expectEqual(@as(u64, 1), info.commits);
    try std.testing.expectEqual(@as(u64, 2), info.txns_completed);
    try std.testing.expectEqual(@as(u64, 1), info.txns_discarded);
    // Latency estimated from exactly the durable commits (validateOnly
    // produces no new sequence and is not sampled).
    try std.testing.expectEqual(@as(u64, 1), info.commit_latency_samples);
    try std.testing.expect(info.commit_latency_ema_ns > 0);
    // The read-only get went to the snapshot (read-your-writes on staged
    // objects never touches it, so exactly one object read here).
    try std.testing.expectEqual(@as(u64, 1), info.object_reads);
    // Snapshot position is the current committed sequence.
    try std.testing.expectEqual(info.commit_seq, info.snapshot_seq_current);
}

test "inspection: conflict histogram buckets by ConflictKind" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var c: zom.Ref(Customer) = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        c = try tx.create(Customer, .{ .name = "C", .credit_limit = 3 });
        _ = try expectCommitted(try tx.commit());
    }

    // Hold a read-set entry on the customer, then let another commit
    // change its edition, then commit: edition_mismatch conflict value.
    var holder = try session.begin(.read_write);
    defer holder.deinit();
    _ = try holder.get(c, .name);
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.set(c, .credit_limit, @as(i64, 9));
        _ = try expectCommitted(try tx.commit());
    }
    _ = try holder.get(c, .name);
    const result = try holder.commit();
    try std.testing.expect(result == .conflict);
    try std.testing.expectEqual(zom.ConflictKind.edition_mismatch, result.conflict.kind);

    const info = try db.inspect();
    const idx = @intFromEnum(zom.ConflictKind.edition_mismatch);
    try std.testing.expectEqual(@as(u64, 1), info.conflicts[idx]);
    // All other buckets empty.
    for (info.conflicts, 0..) |n, i| {
        if (i != idx) try std.testing.expectEqual(@as(u64, 0), n);
    }
    // The conflicted transaction counts as discarded (aborted inside
    // rollbackConflict), not completed.
    try std.testing.expectEqual(
        info.txns_completed + info.txns_discarded,
        info.txns_begun,
    );
}

test "inspection: notification backlog and subscriber counters" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();

    const info0 = try db.inspect();
    try std.testing.expectEqual(@as(u64, 0), info0.notification_backlog);
    try std.testing.expectEqual(@as(u32, 0), info0.notification_subscribers);
    try std.testing.expect(!info0.notification_ever_overflowed);

    // A commit's enqueue+dispatch pair drains to zero subscribers, so
    // the BACKLOG counter is exercised by enqueue-without-dispatch
    // (exactly the state an inspector must be able to observe).
    db.notifications.enqueue(.{ .kind = .object_changed, .serial = 42, .commit_sequence = 1 });
    db.notifications.enqueue(.{ .kind = .object_deleted, .serial = 43, .commit_sequence = 2 });
    const info1 = try db.inspect();
    try std.testing.expectEqual(@as(u64, 2), info1.notification_backlog);

    const Sink = struct {
        seen: usize = 0,
        fn cb(ctx: *anyopaque, n: zom.Notification) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.seen += 1;
            _ = n;
        }
    };
    var sink = Sink{};
    try db.notifications.subscribe(.{
        .ctx = &sink,
        .callback = Sink.cb,
    });
    const info2 = try db.inspect();
    try std.testing.expectEqual(@as(u32, 1), info2.notification_subscribers);
    try std.testing.expectEqual(@as(u64, 2), info2.notification_backlog);

    db.notifications.dispatch();
    try std.testing.expectEqual(@as(usize, 2), sink.seen);
    const info3 = try db.inspect();
    try std.testing.expectEqual(@as(u64, 0), info3.notification_backlog);
    try std.testing.expectEqual(@as(u32, 1), info3.notification_subscribers);
}

test "inspection: storage status, migration state, collection access" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    // Create a set collection and read its members in a LATER
    // transaction (the snapshot path records the revision dependency).
    var coll_serial: u64 = 0;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        coll_serial = try tx.createSetRaw(8001);
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const mem = try tx.setMembersRaw(coll_serial, std.testing.allocator);
        defer std.testing.allocator.free(mem);
        _ = try expectCommitted(try tx.commit());
    }

    const info = try db.inspect();
    // Storage/checkpoint status: checkpointed pages can never exceed
    // the WAL's log pages; the migration state is idle (no shadow rows).
    try std.testing.expect(info.wal_checkpointed_pages <= info.wal_log_pages);
    try std.testing.expectEqual(@as(u64, 0), info.migration_shadow_rows);
    // The setMembersRaw read recorded a collection revision dependency.
    try std.testing.expectEqual(@as(u64, 1), info.collection_reads);
}
