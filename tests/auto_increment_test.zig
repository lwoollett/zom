//! Auto-increment property tests (spec.md "Auto-increment properties",
//! acceptance T-32): per-owner and global counter scopes, assignment at
//! create with read-your-writes, never-reuse across abort/restart,
//! explicit-import high-water advancement, priming, immutability
//! (typed + raw), scope-required errors, inheritance of auto props, and
//! the raw payload path.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

// ---- schema fixtures (dogfoods auto_ids from T-31) ---------------------------

const House = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };
    label: []const u8 = "",
};

/// `lot_no` numbers per house (member-key dictionary keyed by the
/// assigned value); `qty` is a global per-(class, prop) counter on i64.
const Lot = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .relationships = .{
            .house = .{
                .on_delete = .cascade,
                .member_key = .{ .field = .lot_no, .unique = true },
            },
        },
        .auto_increment = .{
            .lot_no = .{ .per = .house },
            .qty = .{},
        },
    };
    lot_no: u64 = 0,
    qty: i64 = 0,
    house: Ref(House) = undefined,
};

/// Inherited auto properties are implicit: SubLot joins the SAME
/// counters (the ancestor's identity) without redeclaring anything.
const SubLot = struct {
    pub const zom = .{
        .auto_ids = true,
        .inherits = Lot,
        .layout_version = 1,
    };
    lot_no: u64 = 0,
    qty: i64 = 0,
    house: Ref(House) = undefined,
    note: []const u8 = "",
};

/// Optional scope: a null `shelf` at create is `AutoIdScopeRequired`.
const Shelf = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };
    row: u32 = 0,
};

const Bin = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .auto_increment = .{
            .tag = .{ .per = .shelf },
        },
    };
    tag: u64 = 0,
    shelf: ?Ref(Shelf) = null,
};

const lot_class_id = zom.schema.classDefOf(Lot).class_id;
const lot_layout = zom.schema.classDefOf(Lot).layout_version;

fn propIdOf(comptime T: type, comptime name: []const u8) u32 {
    return comptime for (zom.schema.classDefOf(T).props) |p| {
        if (std.mem.eql(u8, p.name, name)) break p.id;
    } else @compileError("no property " ++ name ++ " on " ++ @typeName(T));
}

const lot_no_prop = propIdOf(Lot, "lot_no");
const qty_prop = propIdOf(Lot, "qty");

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
        try db.registerClass(House);
        try db.registerClass(Lot);
        try db.registerClass(SubLot);
        try db.registerClass(Shelf);
        try db.registerClass(Bin);
        return db;
    }

    fn openLogged(self: *TestDb) !*zom.Database {
        const db = try zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .default });
        errdefer db.close();
        try db.registerClass(House);
        try db.registerClass(Lot);
        return db;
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

// ---- assignment ----------------------------------------------------------------

test "T-32 per-owner and global counters assign monotone values; read-your-writes" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const house_a = try tx.create(House, .{ .label = "A" });
    const house_b = try tx.create(House, .{ .label = "B" });

    // 0 in the init payload means "assign me"; the assigned value is
    // visible immediately (read-your-writes within the transaction).
    const a1 = try tx.create(Lot, .{ .house = house_a });
    const a2 = try tx.create(Lot, .{ .house = house_a });
    const b1 = try tx.create(Lot, .{ .house = house_b });
    const a3 = try tx.create(Lot, .{ .house = house_a });
    const b2 = try tx.create(Lot, .{ .house = house_b });

    try std.testing.expectEqual(@as(u64, 1), try tx.get(a1, .lot_no));
    try std.testing.expectEqual(@as(u64, 2), try tx.get(a2, .lot_no));
    try std.testing.expectEqual(@as(u64, 3), try tx.get(a3, .lot_no));
    try std.testing.expectEqual(@as(u64, 1), try tx.get(b1, .lot_no));
    try std.testing.expectEqual(@as(u64, 2), try tx.get(b2, .lot_no));

    // Global counter: one sequence across owners (i64 field).
    try std.testing.expectEqual(@as(i64, 1), try tx.get(a1, .qty));
    try std.testing.expectEqual(@as(i64, 2), try tx.get(a2, .qty));
    try std.testing.expectEqual(@as(i64, 3), try tx.get(b1, .qty));
    try std.testing.expectEqual(@as(i64, 4), try tx.get(a3, .qty));
    try std.testing.expectEqual(@as(i64, 5), try tx.get(b2, .qty));

    // The assigned value feeds the member-key dictionary (unique keys).
    try std.testing.expectEqual(a1.oid.serial, (try tx.mkGet(house_a, Lot, .house, 1)).?.oid.serial);
    try std.testing.expectEqual(a3.oid.serial, (try tx.mkGet(house_a, Lot, .house, 3)).?.oid.serial);

    _ = try expectCommitted(try tx.commit());
}

test "T-32 aborted transactions burn values; nothing is ever reused" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var house_a: Ref(House) = undefined;
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        house_a = try tx.create(House, .{ .label = "A" });
        const l1 = try tx.create(Lot, .{ .house = house_a });
        const l2 = try tx.create(Lot, .{ .house = house_a });
        try std.testing.expectEqual(@as(u64, 1), try tx.get(l1, .lot_no));
        try std.testing.expectEqual(@as(u64, 2), try tx.get(l2, .lot_no));
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Discard without commit: the burned value (3) is never reissued.
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const burned = try tx.create(Lot, .{ .house = house_a });
        try std.testing.expectEqual(@as(u64, 3), try tx.get(burned, .lot_no));
        // no commit — tx.deinit discards
    }
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const l4 = try tx.create(Lot, .{ .house = house_a });
        try std.testing.expectEqual(@as(u64, 4), try tx.get(l4, .lot_no));
        _ = try expectCommitted(try tx.commit());
    }
}

test "T-32 counters survive restart; next value continues" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var house_a: Ref(House) = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        house_a = try tx.create(House, .{ .label = "A" });
        _ = try tx.create(Lot, .{ .house = house_a });
        _ = try tx.create(Lot, .{ .house = house_a });
        _ = try expectCommitted(try tx.commit());
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const l3 = try tx.create(Lot, .{ .house = Ref(House).fromOid(house_a.oid) });
        // Restart semantics mirror serials exactly: the next value comes
        // from above the durable high-water mark (the reserved-but-
        // unissued tail burns — gaps allowed, never reused).
        try std.testing.expect(try tx.get(l3, .lot_no) > 2);
        _ = try expectCommitted(try tx.commit());
    }
}

// ---- explicit imports and priming ---------------------------------------------

test "T-32 explicit value at create advances the durable mark; survives restart" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var house_c: Ref(House) = undefined;
    var house_d: Ref(House) = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        house_c = try tx.create(House, .{ .label = "C" });
        house_d = try tx.create(House, .{ .label = "D" });

        // Explicit import: accepted verbatim, counter moves past it.
        const imported = try tx.create(Lot, .{ .lot_no = 100, .qty = 0, .house = house_c });
        try std.testing.expectEqual(@as(u64, 100), try tx.get(imported, .lot_no));

        // Below any allocated range: accepted, and the next allocation
        // for this scope continues above it.
        const early = try tx.create(Lot, .{ .lot_no = 5, .qty = 0, .house = house_d });
        try std.testing.expectEqual(@as(u64, 5), try tx.get(early, .lot_no));
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Restart between the explicit import and the next allocation:
        // the durable high-water mark persists.
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c_next = try tx.create(Lot, .{ .house = Ref(House).fromOid(house_c.oid) });
        try std.testing.expectEqual(@as(u64, 101), try tx.get(c_next, .lot_no));
        const d_next = try tx.create(Lot, .{ .house = Ref(House).fromOid(house_d.oid) });
        try std.testing.expectEqual(@as(u64, 6), try tx.get(d_next, .lot_no));
        _ = try expectCommitted(try tx.commit());
    }
}

test "T-32 primeAutoIdCounter primes counters for migration" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const h = try tx.create(House, .{ .label = "P" });

    // Prime THIS house's lot_no counter (identity includes the owner).
    try db.primeAutoIdCounter(lot_class_id, lot_no_prop, h.oid.serial, 500);

    const l = try tx.create(Lot, .{ .house = h });
    try std.testing.expectEqual(@as(u64, 501), try tx.get(l, .lot_no));
    _ = try expectCommitted(try tx.commit());
}

test "T-32 negative explicit i64 imports are accepted untouched" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const h = try tx.create(House, .{ .label = "N" });
    const l = try tx.create(Lot, .{ .qty = -7, .house = h });
    try std.testing.expectEqual(@as(i64, -7), try tx.get(l, .qty));
    const l2 = try tx.create(Lot, .{ .house = h });
    try std.testing.expectEqual(@as(i64, 1), try tx.get(l2, .qty));
    _ = try expectCommitted(try tx.commit());
}

// ---- scope requirement ----------------------------------------------------------

test "T-32 null per-scope reference at create is AutoIdScopeRequired" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const shelf = try tx.create(Shelf, .{ .row = 1 });
    try std.testing.expectError(error.AutoIdScopeRequired, tx.create(Bin, .{ .shelf = null }));
    // The failed create must not burn a serial... (serials may burn;
    // values must not:) the next scoped create still starts at 1.
    const bin = try tx.create(Bin, .{ .shelf = shelf });
    try std.testing.expectEqual(@as(u64, 1), try tx.get(bin, .tag));
    _ = try expectCommitted(try tx.commit());
}

// ---- immutability ----------------------------------------------------------------

test "T-32 auto properties are immutable after create (typed and raw)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const h = try tx.create(House, .{ .label = "I" });
    const lot = try tx.create(Lot, .{ .house = h });
    const lot_no = try tx.get(lot, .lot_no);

    // Typed set: deterministic error (not a conflict).
    try std.testing.expectError(error.AutoIdImmutable, tx.set(lot, .lot_no, lot_no + 1));
    try std.testing.expectError(error.AutoIdImmutable, tx.set(lot, .qty, 99));

    // Raw update: identical auto-prop bytes pass, any change errors.
    const raw = try tx.readRaw(lot.oid.serial);
    try tx.updateRaw(lot.oid.serial, raw.class_id, raw.layout_version, raw.payload);

    const changed = try zom.codec.replaceProperty(
        tx.arena(),
        raw.payload,
        lot_no_prop,
        .int_unsigned,
        &std.mem.toBytes(@as(u64, lot_no + 1)),
    );
    try std.testing.expectError(error.AutoIdImmutable, tx.updateRaw(lot.oid.serial, raw.class_id, raw.layout_version, changed));
    _ = try expectCommitted(try tx.commit());
}

// ---- raw path ---------------------------------------------------------------------

test "T-32 createRaw assigns absent/zero auto props and honors explicit imports" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const h = try tx.create(House, .{ .label = "R" });

    // Canonical payload with lot_no = 0 / qty = 0 (assign me) — built
    // exactly like a remote/authority client would.
    var buf: std.ArrayList(u8) = .empty;
    const lot0 = Lot{ .lot_no = 0, .qty = 0, .house = h };
    try zom.codec.encode(Lot, tx.arena(), &lot0, &buf);
    const serial = (try tx.createRaw(lot_class_id, lot_layout, buf.items)).serial;

    const raw = try tx.readRaw(serial);
    const no = (try zom.codec.readProperty(raw.payload, lot_no_prop)).?;
    try std.testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, no.value[0..8], .little));
    const q = (try zom.codec.readProperty(raw.payload, qty_prop)).?;
    try std.testing.expectEqual(@as(i64, 1), std.mem.readInt(i64, q.value[0..8], .little));

    // Explicit import through the raw path advances the mark too.
    const lot100 = Lot{ .lot_no = 100, .qty = 0, .house = h };
    var buf2: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Lot, tx.arena(), &lot100, &buf2);
    const s2 = (try tx.createRaw(lot_class_id, lot_layout, buf2.items)).serial;
    const raw2 = try tx.readRaw(s2);
    const no2 = (try zom.codec.readProperty(raw2.payload, lot_no_prop)).?;
    try std.testing.expectEqual(@as(u64, 100), std.mem.readInt(u64, no2.value[0..8], .little));

    const next = try tx.create(Lot, .{ .house = h });
    try std.testing.expectEqual(@as(u64, 101), try tx.get(next, .lot_no));
    _ = try expectCommitted(try tx.commit());
}

// ---- inheritance --------------------------------------------------------------------

test "T-32 inherited auto properties share the ancestor's counters" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const h = try tx.create(House, .{ .label = "S" });
    _ = try tx.create(Lot, .{ .house = h }); // lot_no 1
    _ = try tx.create(Lot, .{ .house = h }); // lot_no 2
    const sub = try tx.create(SubLot, .{ .house = h, .note = "sub" }); // lot_no 3: SAME scope
    try std.testing.expectEqual(@as(u64, 3), try tx.get(sub, .lot_no));
    // Global qty counter is shared across base and subclass too.
    try std.testing.expectEqual(@as(i64, 3), try tx.get(sub, .qty));
    _ = try expectCommitted(try tx.commit());
}

// ---- events ------------------------------------------------------------------------

test "T-32 auto-id events are written to the event log" {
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
        const h = try tx.create(House, .{ .label = "E" });
        _ = try tx.create(Lot, .{ .house = h }); // reserve + alloc
        _ = try tx.create(Lot, .{ .lot_no = 500, .qty = 0, .house = h }); // bump
        _ = try expectCommitted(try tx.commit());
    }

    var buf: [16384]u8 = undefined;
    const content = try std.Io.Dir.cwd().readFile(std.testing.io, log_path, &buf);
    try std.testing.expect(std.mem.indexOf(u8, content, "event=auto_id_reserve") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "event=auto_id_alloc") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "event=auto_id_bump") != null);
}
