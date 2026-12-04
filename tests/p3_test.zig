//! P3 tests: conditional relationships, dynamic properties, immutable
//! objects (freeze/thaw), fine-grained collection conflict tracking, and
//! online migration preparation.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

// ---------------------------------------------------------------------------
// Model
// ---------------------------------------------------------------------------

const Queue = struct {
    pub const zom = .{
        .class_id = 9301,
        .layout_version = 1,
        .property_ids = .{ .name = 1 },
    };
    name: []const u8,
};

const Ticket = struct {
    pub const zom = .{
        .class_id = 9302,
        .layout_version = 1,
        .property_ids = .{ .label = 1, .status = 2, .queue = 3 },
        .relationships = .{
            // Inverse contains only tickets whose status == 1 (open).
            .queue = .{
                .id = 50,
                .cardinality = .one_to_many,
                .on_delete = .nullify,
                .condition = .{ .field = .status, .equals = 1 },
            },
        },
    };
    label: []const u8,
    status: i64,
    queue: ?Ref(Queue) = null,
};

const Item = struct {
    pub const zom = .{
        .class_id = 9303,
        .layout_version = 1,
        .property_ids = .{ .a = 1 },
    };
    a: i64,
};

const Plain = struct {
    pub const zom = .{
        .class_id = 9304,
        .layout_version = 1,
        .property_ids = .{ .v = 1 },
    };
    v: i64,
};

const Item2V1 = struct {
    pub const zom = .{
        .class_id = 9305,
        .layout_version = 1,
        .property_ids = .{ .a = 1 },
    };
    a: i64,
};

const Item2V2 = struct {
    pub const zom = .{
        .class_id = 9305,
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
        const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
        return .{ .path = path, .tmp = tmp };
    }

    fn deinit(self: *TestDb) void {
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn open(self: *TestDb) !*zom.Database {
        return zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
    }

    /// Opens with relationship classes registered.
    fn openRegistered(self: *TestDb) !*zom.Database {
        const db = try self.open();
        errdefer db.close();
        try db.registerClass(Queue);
        try db.registerClass(Ticket);
        return db;
    }
};

fn expectCommitted(result: zom.CommitResult) !u64 {
    return switch (result) {
        .committed => |c| c.commit_sequence,
        .conflict => |c| blk: {
            std.debug.print("unexpected conflict: {any}\n", .{c});
            break :blk error.TestUnexpectedConflict;
        },
    };
}

// ---------------------------------------------------------------------------
// Conditional relationships
// ---------------------------------------------------------------------------

test "conditional inverse: membership follows the declared predicate" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.openRegistered();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var q_oid: zom.Oid = undefined;
    var open_oid: zom.Oid = undefined;
    var closed_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const q = try tx.create(Queue, .{ .name = "support" });
        const open = try tx.create(Ticket, .{ .label = "t1", .status = 1, .queue = q });
        const closed = try tx.create(Ticket, .{ .label = "t2", .status = 0, .queue = q });
        q_oid = q.oid;
        open_oid = open.oid;
        closed_oid = closed.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqual(@as(u64, 1), try tx.inverseCount(Ref(Queue).fromOid(q_oid), Ticket, .queue));
        try std.testing.expect(try tx.inverseContains(Ref(Queue).fromOid(q_oid), Ref(Ticket).fromOid(open_oid), Ticket, .queue));
        try std.testing.expect(!try tx.inverseContains(Ref(Queue).fromOid(q_oid), Ref(Ticket).fromOid(closed_oid), Ticket, .queue));
        _ = try tx.commit();
    }
    {
        // Closing the open ticket removes it from the conditional inverse.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.set(Ref(Ticket).fromOid(open_oid), .status, @as(i64, 0));
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Reopening restores membership.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.set(Ref(Ticket).fromOid(open_oid), .status, @as(i64, 1));
        _ = try expectCommitted(try tx.commit());
        var tx2 = try session.begin(.read_only);
        defer tx2.deinit();
        try std.testing.expectEqual(@as(u64, 1), try tx2.inverseCount(Ref(Queue).fromOid(q_oid), Ticket, .queue));
    }
    {
        // Deletion policies ignore the condition: nullify clears every
        // ticket's queue reference, open or closed.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Queue).fromOid(q_oid));
        _ = try expectCommitted(try tx.commit());
        var tx2 = try session.begin(.read_only);
        defer tx2.deinit();
        try std.testing.expect((try tx2.get(Ref(Ticket).fromOid(open_oid), .queue)) == null);
        try std.testing.expect((try tx2.get(Ref(Ticket).fromOid(closed_oid), .queue)) == null);
    }
}

test "conditional inverse: concurrent condition change conflicts" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.openRegistered();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var q_oid: zom.Oid = undefined;
    var t_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const q = try tx.create(Queue, .{ .name = "q" });
        const t = try tx.create(Ticket, .{ .label = "t", .status = 1, .queue = q });
        q_oid = q.oid;
        t_oid = t.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Y reads the conditional inverse (edition deps on the member);
        // X flips the condition field and commits; Y must conflict.
        var tx_y = try session.begin(.read_write);
        defer tx_y.deinit();
        _ = try tx_y.inverseCount(Ref(Queue).fromOid(q_oid), Ticket, .queue);

        var tx_x = try session.begin(.read_write);
        defer tx_x.deinit();
        try tx_x.set(Ref(Ticket).fromOid(t_oid), .status, @as(i64, 0));
        _ = try expectCommitted(try tx_x.commit());

        _ = try tx_y.create(Queue, .{ .name = "y" });
        const result = try tx_y.commit();
        switch (result) {
            .conflict => |c| try std.testing.expectEqual(zom.ConflictKind.edition_mismatch, c.kind),
            .committed => return error.TestExpectedConflict,
        }
    }
}

// ---------------------------------------------------------------------------
// Dynamic properties
// ---------------------------------------------------------------------------

test "dynamic properties: set/get, kinds, persistence, references" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var item_oid: zom.Oid = undefined;
    var target_oid: zom.Oid = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Item);
        try db.defineDynamicProperty(.{ .class_id = 9303, .property_id = 100, .name = "score", .kind = .int_signed });
        try db.defineDynamicProperty(.{ .class_id = 9303, .property_id = 101, .name = "note", .kind = .text });
        try db.defineDynamicProperty(.{ .class_id = 9303, .property_id = 102, .name = "owner", .kind = .reference });

        var session = db.session();
        defer session.deinit();
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const item = try tx.create(Item, .{ .a = 7 });
            const target = try tx.create(Item, .{ .a = 99 });
            item_oid = item.oid;
            target_oid = target.oid;

            // Undefined descriptor: rejected.
            try std.testing.expectError(error.NotFound, tx.setDynamic(item.oid.serial, 999, .{ .int = 1 }));
            // Kind mismatch: rejected.
            try std.testing.expectError(error.ClassMismatch, tx.setDynamic(item.oid.serial, 100, .{ .text = "no" }));

            try tx.setDynamic(item.oid.serial, 100, .{ .int = 42 });
            try tx.setDynamic(item.oid.serial, 101, .{ .text = "hello" });
            try tx.setDynamic(item.oid.serial, 102, .{ .reference = target.oid });
            _ = try expectCommitted(try tx.commit());
        }
        {
            var tx = try session.begin(.read_only);
            defer tx.deinit();
            const serial = item_oid.serial;
            try std.testing.expectEqual(@as(i64, 42), (try tx.getDynamic(serial, 100)).?.int);
            try std.testing.expectEqualStrings("hello", (try tx.getDynamic(serial, 101)).?.text);
            const owner = (try tx.getDynamic(serial, 102)).?.reference;
            try std.testing.expectEqual(target_oid.serial, owner.serial);
            // Static decode still works: unknown properties are skipped.
            try std.testing.expectEqual(@as(i64, 7), try tx.get(Ref(Item).fromOid(item_oid), .a));
            _ = try tx.commit();
        }
        {
            // Static set preserves dynamic properties (spliced through).
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.set(Ref(Item).fromOid(item_oid), .a, @as(i64, 8));
            _ = try expectCommitted(try tx.commit());
        }
        {
            // Dynamic references obey integrity: deleting the dangling
            // target is rejected unless the reference is cleared.
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.delete(Ref(Item).fromOid(target_oid));
            try std.testing.expectError(error.InvalidReference, tx.commit());
        }
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.setDynamic(item_oid.serial, 102, .{ .reference = item_oid }); // self-reference: valid target
            try tx.delete(Ref(Item).fromOid(target_oid));
            _ = try expectCommitted(try tx.commit());
        }
        {
            // The edge inventory includes dynamic references: certifier ok.
            var report = try db.certify(std.testing.allocator);
            defer report.deinit();
            try std.testing.expect(report.ok());
        }
    }
    {
        // Values persist across restart (descriptors are re-declared).
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Item);
        try db.defineDynamicProperty(.{ .class_id = 9303, .property_id = 100, .name = "score", .kind = .int_signed });
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqual(@as(i64, 42), (try tx.getDynamic(item_oid.serial, 100)).?.int);
        try std.testing.expectEqual(@as(i64, 8), try tx.get(Ref(Item).fromOid(item_oid), .a));
    }
}

// ---------------------------------------------------------------------------
// Immutable objects (freeze / thaw)
// ---------------------------------------------------------------------------

test "immutable objects: freeze rejects mutation; thaw is explicit" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var p_oid: zom.Oid = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const p = try tx.create(Plain, .{ .v = 1 });
        p_oid = p.oid;
        try tx.freeze(p);
        // Reads still work on frozen objects.
        try std.testing.expectEqual(@as(i64, 1), try tx.get(p, .v));
        _ = try expectCommitted(try tx.commit());
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        // Frozen survives restart: every mutation path rejects.
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try std.testing.expectError(error.ImmutableViolation, tx.set(Ref(Plain).fromOid(p_oid), .v, @as(i64, 2)));
            try std.testing.expectError(error.ImmutableViolation, tx.delete(Ref(Plain).fromOid(p_oid)));
            var result = tx.commit();
            _ = &result;
        }
        // The authority thaws through the explicit protocol.
        try db.thaw(p_oid.serial);
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.set(Ref(Plain).fromOid(p_oid), .v, @as(i64, 2));
            _ = try expectCommitted(try tx.commit());
        }
    }
}

// ---------------------------------------------------------------------------
// Fine-grained collection conflict tracking
// ---------------------------------------------------------------------------

test "fine-grained: unrelated dictionary keys do not conflict" {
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
        const d = try tx.createDict(Plain, i64);
        dict_oid = d.oid;
        const p = try tx.create(Plain, .{ .v = 1 });
        try tx.dictPut(d, @as(i64, 1), p);
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Y reads key 1; X writes key 2; both commit (per-entry deps).
        var tx_y = try session.begin(.read_write);
        defer tx_y.deinit();
        const got = try tx_y.dictGet(zom.DictRef(Plain, i64).fromOid(dict_oid), @as(i64, 1));
        try std.testing.expect(got != null);

        var tx_x = try session.begin(.read_write);
        defer tx_x.deinit();
        const p2 = try tx_x.create(Plain, .{ .v = 2 });
        try tx_x.dictPut(zom.DictRef(Plain, i64).fromOid(dict_oid), @as(i64, 2), p2);
        _ = try expectCommitted(try tx_x.commit());

        _ = try tx_y.create(Plain, .{ .v = 3 });
        _ = try expectCommitted(try tx_y.commit()); // no false conflict
    }
    {
        // Same key, two faces:
        // (a) INSERT-ONLY — a put of the LIVE key by a different member
        //     conflicts at stage time (DuplicateKey, immediate);
        // (b) a RE-KEY (remove + put) of the same committed entry by X
        //     conflicts Y, which recorded an entry dependency via its
        //     earlier dictGet (entry_conflict at commit).
        var tx_y = try session.begin(.read_write);
        defer tx_y.deinit();
        const d = zom.DictRef(Plain, i64).fromOid(dict_oid);
        _ = try tx_y.dictGet(d, @as(i64, 1));

        var tx_x = try session.begin(.read_write);
        defer tx_x.deinit();
        const p3 = try tx_x.create(Plain, .{ .v = 4 });
        try std.testing.expectError(error.DuplicateKey, tx_x.dictPut(d, @as(i64, 1), p3));
        try tx_x.dictRemove(d, @as(i64, 1));
        try tx_x.dictPut(d, @as(i64, 1), p3);
        _ = try expectCommitted(try tx_x.commit());

        _ = try tx_y.create(Plain, .{ .v = 5 });
        const result = try tx_y.commit();
        switch (result) {
            .conflict => |c| try std.testing.expectEqual(zom.ConflictKind.entry_conflict, c.kind),
            .committed => return error.TestExpectedConflict,
        }
    }
}

test "fine-grained: set membership of unrelated members does not conflict" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var set_oid: zom.Oid = undefined;
    var m1: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const set = try tx.createSet(Plain);
        set_oid = set.oid;
        const a = try tx.create(Plain, .{ .v = 1 });
        m1 = a.oid;
        try tx.setAdd(set, a);
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Y checks member m1; X adds an unrelated member; both commit.
        var tx_y = try session.begin(.read_write);
        defer tx_y.deinit();
        try std.testing.expect(try tx_y.setContains(zom.SetRef(Plain).fromOid(set_oid), Ref(Plain).fromOid(m1)));

        var tx_x = try session.begin(.read_write);
        defer tx_x.deinit();
        const b = try tx_x.create(Plain, .{ .v = 2 });
        try tx_x.setAdd(zom.SetRef(Plain).fromOid(set_oid), b);
        _ = try expectCommitted(try tx_x.commit());

        _ = try tx_y.create(Plain, .{ .v = 3 });
        _ = try expectCommitted(try tx_y.commit());
    }
}

// ---------------------------------------------------------------------------
// Online migration preparation
// ---------------------------------------------------------------------------

fn migrateItem2(alloc: std.mem.Allocator, old_payload: []const u8) anyerror![]const u8 {
    const old = try zom.codec.decode(Item2V1, old_payload, alloc);
    const value = Item2V2{ .a = old.a, .b = old.a * 10 };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Item2V2, alloc, &value, &buf);
    return buf.items;
}

const item2_plan = zom.MigrationPlan{
    .new_epoch = 2,
    .steps = &.{.{ .class_id = 9305, .new_layout_version = 2, .transform = migrateItem2 }},
};

test "online migration: shadow while online, activate atomically" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var ids: [3]zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        for (0..3) |i| {
            const it = try tx.create(Item2V1, .{ .a = @intCast(i + 1) });
            ids[i] = it.oid;
        }
        _ = try expectCommitted(try tx.commit());
    }

    // Phase 1a: shadow the first two objects (bounded).
    const step1 = try db.migrationShadowStep(item2_plan, 2);
    try std.testing.expectEqual(@as(u64, 2), step1);

    // Still online: normal transactions commit while preparation runs.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.set(Ref(Item2V1).fromOid(ids[1]), .a, @as(i64, 20)); // stale shadow for ids[1]
        _ = try expectCommitted(try tx.commit());
    }

    // Phase 1b: shadow the rest.
    const step2 = try db.migrationShadowStep(item2_plan, 10);
    try std.testing.expectEqual(@as(u64, 1), step2);

    // A transaction begun under the old epoch must fail validation after
    // the atomic switch.
    var stale = try session.begin(.read_write);
    defer stale.deinit();

    // Phase 2: atomic activation. The stale shadow for ids[1] is detected
    // (edition moved) and re-transformed from live state.
    try db.migrationActivate(item2_plan);
    try std.testing.expectEqual(@as(u64, 2), db.schema_epoch);

    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqual(@as(i64, 1), try tx.get(Ref(Item2V2).fromOid(ids[0]), .a));
        try std.testing.expectEqual(@as(i64, 10), try tx.get(Ref(Item2V2).fromOid(ids[0]), .b));
        // ids[1] was updated to a=20 during preparation: fresh transform.
        try std.testing.expectEqual(@as(i64, 20), try tx.get(Ref(Item2V2).fromOid(ids[1]), .a));
        try std.testing.expectEqual(@as(i64, 200), try tx.get(Ref(Item2V2).fromOid(ids[1]), .b));
        try std.testing.expectEqual(@as(i64, 30), try tx.get(Ref(Item2V2).fromOid(ids[2]), .b));
        _ = try tx.commit();
    }
    {
        _ = try stale.create(Item2V1, .{ .a = 1 });
        try std.testing.expectError(error.SchemaMismatch, stale.commit());
    }
    {
        // Certify under the post-migration layout descriptor.
        try db.registerClass(Item2V2);
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
}
