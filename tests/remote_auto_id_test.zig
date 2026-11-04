//! Remote auto-increment tests (spec.md "Auto-increment properties",
//! acceptance T-32 remote half): server-side assignment surfaced through
//! the protocol-v2 `create_object` response (read-your-writes without a
//! follow-up read), embedded↔remote counter parity on one database, and
//! the dedicated wire error categories for scope/immutability
//! violations.

const std = @import("std");
const zom = @import("zom");

const token = [16]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };

const House = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };
    label: []const u8 = "",
};

const Lot = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .relationships = .{
            .house = .{ .on_delete = .restrict },
        },
        .auto_increment = .{
            .lot_no = .{ .per = .house },
            .qty = .{},
        },
    };
    lot_no: u64 = 0,
    qty: i64 = 0,
    house: ?Ref2 = null,
};

const Ref2 = zom.Ref(House);

const lot_class_id = zom.schema.classDefOf(Lot).class_id;
const house_class_id = zom.schema.classDefOf(House).class_id;

fn propIdOf(comptime T: type, comptime name: []const u8) u32 {
    return comptime for (zom.schema.classDefOf(T).props) |p| {
        if (std.mem.eql(u8, p.name, name)) break p.id;
    } else @compileError("no property " ++ name ++ " on " ++ @typeName(T));
}
const lot_no_prop = propIdOf(Lot, "lot_no");
const qty_prop = propIdOf(Lot, "qty");

fn encodeLot(alloc: std.mem.Allocator, lot_no: u64, qty: i64, house: ?zom.Oid) ![]const u8 {
    var value = Lot{ .lot_no = lot_no, .qty = qty };
    if (house) |oid| value.house = zom.Ref(House).fromOid(oid);
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Lot, alloc, &value, &buf);
    return buf.items;
}

fn expectCommitted(result: zom.CommitResult) !void {
    switch (result) {
        .committed => {},
        .conflict => |c| {
            std.debug.print("unexpected conflict: {any}\n", .{c});
            return error.TestUnexpectedConflict;
        },
    }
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
        try db.registerClass(House);
        try db.registerClass(Lot);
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

test "T-32 remote: assigned auto-id values ride the create response" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    var house_serial: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        defer tx.abort() catch {};
        // No scope reference in the payload: the dedicated wire error
        // round-trips the create_object request itself.
        try std.testing.expectError(
            error.AutoIdScopeRequired,
            tx.create(lot_class_id, 1, try encodeLot(a, 0, 0, null)),
        );
    }
    {
        // Create the house first (plain class, no auto props).
        const tx = try c.begin(.read_write);
        defer tx.abort() catch {};
        var hbuf: std.ArrayList(u8) = .empty;
        const house = House{ .label = "R" };
        try zom.codec.encode(House, a, &house, &hbuf);
        house_serial = (try tx.create(house_class_id, 1, hbuf.items)).serial;
        try expectCommitted(try tx.commit(null));
    }
    {
        const tx = try c.begin(.read_write);
        defer tx.abort() catch {};
        const res = try tx.create(lot_class_id, 1, try encodeLot(a, 0, 0, .{ .database_id = c.database_id, .serial = house_serial }));

        // Read-your-writes over the wire: the assigned pairs are in the
        // response — no follow-up read needed.
        try std.testing.expectEqual(@as(usize, 2), res.assigned.len);
        var got_lot_no: u64 = 0;
        var got_qty: u64 = 0;
        for (res.assigned) |ap| {
            if (ap.property_id == lot_no_prop) got_lot_no = ap.value;
            if (ap.property_id == qty_prop) got_qty = ap.value;
        }
        try std.testing.expectEqual(@as(u64, 1), got_lot_no);
        try std.testing.expectEqual(@as(u64, 1), got_qty);

        // The staged payload agrees with the response.
        const read = try tx.read(res.serial);
        const no = (try zom.codec.readProperty(read.payload, lot_no_prop)).?;
        try std.testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, no.value[0..8], .little));

        // Immutable after create: the dedicated wire error, not a
        // generic storage failure.
        try std.testing.expectError(
            error.AutoIdImmutable,
            tx.update(res.serial, lot_class_id, 1, try encodeLot(a, 2, 0, .{ .database_id = c.database_id, .serial = house_serial })),
        );

        try expectCommitted(try tx.commit(null));
    }
    {
        // Second remote create: the counters advanced.
        const tx = try c.begin(.read_write);
        defer tx.abort() catch {};
        const res = try tx.create(lot_class_id, 1, try encodeLot(a, 0, 0, .{ .database_id = c.database_id, .serial = house_serial }));
        var got_lot_no: u64 = 0;
        for (res.assigned) |ap| {
            if (ap.property_id == lot_no_prop) got_lot_no = ap.value;
        }
        try std.testing.expectEqual(@as(u64, 2), got_lot_no);
        try expectCommitted(try tx.commit(null));
    }
}

test "T-32 remote: counters continue from the embedded runtime's durable marks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    var house_serial: u64 = 0;
    {
        // Embedded phase: one house, two lots — the reserve block (64)
        // lands durably and the process exits with values 3..64 unissued.
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        defer db.close();
        try db.registerClass(House);
        try db.registerClass(Lot);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const h = try tx.create(House, .{ .label = "P" });
        house_serial = h.oid.serial;
        const l1 = try tx.create(Lot, .{ .house = h });
        const l2 = try tx.create(Lot, .{ .house = h });
        try std.testing.expectEqual(@as(u64, 1), try tx.get(l1, .lot_no));
        try std.testing.expectEqual(@as(u64, 2), try tx.get(l2, .lot_no));
        try expectCommitted(try tx.commit());
    }
    {
        // Remote phase on the same file: the counter resumes above the
        // durable mark (unissued tail burns — restart semantics mirror
        // serials exactly), never reissuing an embedded value.
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        defer db.close();
        try db.registerClass(House);
        try db.registerClass(Lot);
        const server = try zom.Server.start(std.testing.allocator, db, token);
        defer server.stop();
        const c = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), token);
        defer c.close();

        const tx = try c.begin(.read_write);
        defer tx.abort() catch {};
        const res = try tx.create(lot_class_id, 1, try encodeLot(a, 0, 0, .{ .database_id = c.database_id, .serial = house_serial }));
        var got_lot_no: u64 = 0;
        for (res.assigned) |ap| {
            if (ap.property_id == lot_no_prop) got_lot_no = ap.value;
        }
        try std.testing.expectEqual(@as(u64, 65), got_lot_no); // 64-block reserve: 3..64 burned
        try expectCommitted(try tx.commit(null));
    }
}
