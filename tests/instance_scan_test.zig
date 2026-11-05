//! Class-extent scans (spec.md "Read set": enumerate class): `allInstances`
//! enumerates every live instance of a class — including registered-subclass
//! instances — without a member-key dictionary or collection, guarded by
//! per-class extent version tokens (`instance_conflict` on concurrent
//! membership changes). T-33 plus remote parity.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

const Account = struct {
    pub const zom = .{
        .class_id = 22101,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .balance = 2 },
    };
    name: []const u8,
    balance: i64,
};

const Premium = struct {
    pub const zom = .{
        .class_id = 22102,
        .inherits = Account,
        .layout_version = 1,
        .property_ids = .{ .tier = 3 },
    };
    // Inherited fields, redeclared with the parent's types.
    name: []const u8,
    balance: i64,
    tier: i64,
};

const Ledger = struct {
    pub const zom = .{
        .class_id = 22103,
        .layout_version = 1,
        .property_ids = .{ .label = 1 },
    };
    label: []const u8,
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
        try db.registerClass(Account);
        try db.registerClass(Premium);
        try db.registerClass(Ledger);
        return db;
    }
};

fn expectCommitted(result: zom.CommitResult) !void {
    switch (result) {
        .committed => {},
        .conflict => |c| {
            std.debug.print("unexpected conflict: {any}\n", .{c});
            return error.TestUnexpectedConflict;
        },
    }
}

test "T-33 allInstances: extent scan, subclasses, read-your-writes" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var a1: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.create(Account, .{ .name = "plain", .balance = 1 });
        const prem = try tx.create(Premium, .{ .name = "gold", .balance = 2, .tier = 3 });
        a1 = prem.oid;
        try expectCommitted(try tx.commit());
    }

    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        // Base-typed extent includes subclass instances; other classes do
        // not leak in.
        try std.testing.expectEqual(@as(u64, 2), try tx.allInstancesCount(Account));
        try std.testing.expectEqual(@as(u64, 1), try tx.allInstancesCount(Premium));
        try std.testing.expectEqual(@as(u64, 0), try tx.allInstancesCount(Ledger));

        // Deterministic serial order; entries carry `.member` refs (the
        // unified iterator shape).
        var it = try tx.allInstances(Account);
        const first = it.next().?;
        const second = it.next().?;
        try std.testing.expect(it.next() == null);
        try std.testing.expect(first.member.oid.serial < second.member.oid.serial);
        try std.testing.expectEqual(a1.serial, second.member.oid.serial);
        // A base-typed ref to a subclass instance resolves.
        try std.testing.expectEqualStrings("gold", try tx.get(second.member, .name));
    }

    {
        // Read-your-writes: creations appear, deletions disappear, in the
        // same transaction (no commit needed).
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.create(Account, .{ .name = "new", .balance = 0 });
        try std.testing.expectEqual(@as(u64, 3), try tx.allInstancesCount(Account));
        try tx.delete(Ref(Account).fromOid(a1));
        try std.testing.expectEqual(@as(u64, 2), try tx.allInstancesCount(Account));
        tx.abort();
    }
}

test "instance_conflict: concurrent create or delete rejects the scan's commit" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var existing: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        existing = (try tx.create(Account, .{ .name = "seed", .balance = 0 })).oid;
        try expectCommitted(try tx.commit());
    }

    // Concurrent CREATE of an extent member rejects the scanning txn.
    {
        var scanner = try session.begin(.read_write);
        defer scanner.deinit();
        _ = try scanner.allInstances(Account);
        const ledger = try scanner.create(Ledger, .{ .label = "l" });
        _ = ledger;

        var writer = try session.begin(.read_write);
        defer writer.deinit();
        _ = try writer.create(Account, .{ .name = "racer", .balance = 0 });
        try expectCommitted(try writer.commit());

        const result = try scanner.commit();
        try std.testing.expect(result == .conflict);
        try std.testing.expectEqual(zom.ConflictKind.instance_conflict, result.conflict.kind);
    }

    // Concurrent DELETE of an extent member rejects too.
    {
        var scanner = try session.begin(.read_write);
        defer scanner.deinit();
        _ = try scanner.allInstances(Account);
        const ledger = try scanner.create(Ledger, .{ .label = "l2" });
        _ = ledger;

        var writer = try session.begin(.read_write);
        defer writer.deinit();
        try writer.delete(Ref(Account).fromOid(existing));
        try expectCommitted(try writer.commit());

        const result = try scanner.commit();
        try std.testing.expect(result == .conflict);
        try std.testing.expectEqual(zom.ConflictKind.instance_conflict, result.conflict.kind);
    }

    // A base-typed scan conflicts when a SUBCLASS instance appears
    // (ancestor tokens bump with the commit).
    {
        var scanner = try session.begin(.read_write);
        defer scanner.deinit();
        _ = try scanner.allInstances(Account);
        const ledger = try scanner.create(Ledger, .{ .label = "l3" });
        _ = ledger;

        var writer = try session.begin(.read_write);
        defer writer.deinit();
        _ = try writer.create(Premium, .{ .name = "sub", .balance = 9, .tier = 1 });
        try expectCommitted(try writer.commit());

        const result = try scanner.commit();
        try std.testing.expect(result == .conflict);
        try std.testing.expectEqual(zom.ConflictKind.instance_conflict, result.conflict.kind);
    }
}

test "extent token: updates do not conflict scans; tokens survive restart" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var update_oid: zom.Oid = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        update_oid = blk: {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const a = try tx.create(Account, .{ .name = "x", .balance = 0 });
            try expectCommitted(try tx.commit());
            break :blk a.oid;
        };

        // An update changes no membership: the scan's commit survives.
        var scanner = try session.begin(.read_write);
        defer scanner.deinit();
        _ = try scanner.allInstances(Account);
        const ledger = try scanner.create(Ledger, .{ .label = "l" });
        _ = ledger;

        var writer = try session.begin(.read_write);
        defer writer.deinit();
        try writer.set(Ref(Account).fromOid(update_oid), .balance, 42);
        try expectCommitted(try writer.commit());

        try expectCommitted(try scanner.commit());
    }

    // Tokens are durable: a scan that read before a restart-visible commit
    // still conflicts after reopen (version read from the snapshot, not a
    // fresh in-memory counter).
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();

        var scanner = try session.begin(.read_write);
        defer scanner.deinit();
        _ = try scanner.allInstances(Account);
        const ledger = try scanner.create(Ledger, .{ .label = "post" });
        _ = ledger;

        var writer = try session.begin(.read_write);
        defer writer.deinit();
        _ = try writer.create(Account, .{ .name = "post-restart", .balance = 0 });
        try expectCommitted(try writer.commit());

        const result = try scanner.commit();
        try std.testing.expect(result == .conflict);
        try std.testing.expectEqual(zom.ConflictKind.instance_conflict, result.conflict.kind);
    }
}

test "allInstances is bounded by the iterator limit" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try zom.Database.open(std.testing.allocator, tdb.path, .{
        .event_log = .off,
        .limits = .{ .max_iterators = 1 },
    });
    defer db.close();
    try db.registerClass(Account);
    var session = db.session();
    defer session.deinit();

    var tx = try session.begin(.read_write);
    defer tx.deinit();
    _ = try tx.allInstances(Account); // the one allowed iterator
    try std.testing.expectError(error.ResourceLimitExceeded, tx.allInstances(Account));
}

test "T-33 class-extent events are written to the event log" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const log_path = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/t.db.events.log",
        .{tdb.tmp.sub_path},
        0,
    );
    defer std.testing.allocator.free(log_path);

    {
        const db = try zom.Database.open(std.testing.allocator, tdb.path, .{ .event_log = .default });
        defer db.close();
        try db.registerClass(Account);
        try db.registerClass(Premium);
        var session = db.session();
        defer session.deinit();

        // Creation bumps the class extent token (and ancestors).
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            _ = try tx.create(Premium, .{ .name = "p", .balance = 0, .tier = 1 });
            _ = try expectCommitted(try tx.commit());
        }
        // A concurrent create surfaces the instance_conflict event path.
        {
            var scanner = try session.begin(.read_write);
            defer scanner.deinit();
            _ = try scanner.allInstances(Account);
            _ = try scanner.create(Account, .{ .name = "s", .balance = 0 });

            var writer = try session.begin(.read_write);
            defer writer.deinit();
            _ = try writer.create(Account, .{ .name = "w", .balance = 0 });
            _ = try expectCommitted(try writer.commit());

            const result = try scanner.commit();
            try std.testing.expect(result == .conflict);
        }
    }

    var buf: [16384]u8 = undefined;
    const content = try std.Io.Dir.cwd().readFile(std.testing.io, log_path, &buf);
    try std.testing.expect(std.mem.indexOf(u8, content, "event=class_extent_bump") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "event=instance_conflict") != null);
}

// ---- remote parity (protocol v3 `all_instances`) -------------------------

const auth_token = [16]u8{ 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9 };

const RemoteEnv = struct {
    path: [:0]u8,
    tmp: std.testing.TmpDir,
    db: *zom.Database,
    server: *zom.Server,

    fn init() !RemoteEnv {
        const tmp = std.testing.tmpDir(.{});
        const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        errdefer db.close();
        try db.registerClass(Account);
        try db.registerClass(Premium);
        try db.registerClass(Ledger);
        const server = try zom.Server.start(std.testing.allocator, db, auth_token);
        return .{ .path = path, .tmp = tmp, .db = db, .server = server };
    }

    fn deinit(self: *RemoteEnv) void {
        self.server.stop();
        self.db.close();
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn client(self: *RemoteEnv) !*zom.Client {
        return zom.Client.connect(std.testing.allocator, "127.0.0.1", self.server.port(), auth_token);
    }
};

fn encodeAccount(alloc: std.mem.Allocator, name: []const u8, balance: i64) ![]const u8 {
    const value = Account{ .name = name, .balance = balance };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Account, alloc, &value, &buf);
    return buf.items;
}

fn encodePremium(alloc: std.mem.Allocator, name: []const u8, balance: i64, tier: i64) ![]const u8 {
    const value = Premium{ .name = name, .balance = balance, .tier = tier };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Premium, alloc, &value, &buf);
    return buf.items;
}

fn encodeLedger(alloc: std.mem.Allocator, label: []const u8) ![]const u8 {
    const value = Ledger{ .label = label };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Ledger, alloc, &value, &buf);
    return buf.items;
}

test "remote allInstances: extent scan + instance_conflict over the wire" {
    var env = try RemoteEnv.init();
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const c1 = try env.client();
    defer c1.close();
    const c2 = try env.client();
    defer c2.close();

    var account_serial: u64 = 0;
    var premium_serial: u64 = 0;
    {
        const tx = try c1.begin(.read_write);
        account_serial = (try tx.create(22101, 1, try encodeAccount(a, "plain", 1))).serial;
        premium_serial = (try tx.create(22102, 1, try encodePremium(a, "gold", 2, 3))).serial;
        _ = try tx.commit(null);
    }
    {
        // Extent scan over the wire: base class includes the subclass
        // instance, deterministic serial order, read-your-writes.
        const tx = try c1.begin(.read_write);
        const staged = (try tx.create(22101, 1, try encodeAccount(a, "same-tx", 0))).serial;
        const base = try tx.allInstances(22101);
        try std.testing.expectEqual(@as(usize, 3), base.len);
        try std.testing.expectEqual(account_serial, base[0]);
        try std.testing.expectEqual(premium_serial, base[1]);
        try std.testing.expectEqual(staged, base[2]);
        const only_prem = try tx.allInstances(22102);
        try std.testing.expectEqual(@as(usize, 1), only_prem.len);
        _ = try tx.commit(null);
    }
    {
        // Concurrent instance creation: the scanning remote transaction
        // commits to a `.instance_conflict` VALUE (decoded over the wire).
        const scanner = try c1.begin(.read_write);
        _ = try scanner.allInstances(22101);
        _ = try scanner.create(22103, 1, try encodeLedger(a, "l"));

        const writer = try c2.begin(.read_write);
        _ = try writer.create(22101, 1, try encodeAccount(a, "racer", 0));
        _ = try writer.commit(null);

        const result = try scanner.commit(null);
        try std.testing.expect(result == .conflict);
        try std.testing.expectEqual(zom.ConflictKind.instance_conflict, result.conflict.kind);
    }
}
