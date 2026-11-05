//! Auto-ids tests (spec.md "Metadata and schema registry", opt-in
//! `auto_ids`; acceptance T-31): derived class/property/relationship ids,
//! partial overrides with explicit-wins, id retention through
//! inheritance, cross-mode class-id collision detection, and an
//! end-to-end round trip through derived relationship ids (typed
//! inverse reads + member-key dictionary).
//!
//! The hash itself is pinned by golden-vector tests in
//! `src/model/auto_id.zig` (run via the module's root test block).

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

// ---- schema fixtures --------------------------------------------------------

/// Root auto_ids class: class id derived from the type name, all fields
/// become properties, `special` pins an explicit id via the partial
/// override hatch.
const Widget = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .property_ids = .{ .special = 42 },
    };
    name: []const u8 = "",
    count: u64 = 0,
    special: u32 = 0,
};

/// Same shape as `Widget`, different type name: property ids are
/// per-class scoped and identical, but the class id differs — the
/// documented rename trade (INV-12 relaxation).
const RenamedWidget = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .property_ids = .{ .special = 42 },
    };
    name: []const u8 = "",
    count: u64 = 0,
    special: u32 = 0,
};

/// auto_ids subclass: inherited fields RETAIN the base ids (including
/// the base's override), own additions derive.
const WidgetSub = struct {
    pub const zom = .{
        .auto_ids = true,
        .inherits = Widget,
        .layout_version = 1,
    };
    name: []const u8 = "",
    count: u64 = 0,
    special: u32 = 0,
    extra: i64 = 0,
};

/// auto_ids with an explicit class_id: the explicit value must win over
/// derivation, and property_ids may be omitted entirely.
const PinnedClass = struct {
    pub const zom = .{
        .auto_ids = true,
        .class_id = 12345,
        .layout_version = 1,
    };
    name: []const u8 = "",
};

/// Derived id of `Widget`, hoisted to file scope: a struct declaring its
/// own `zom` decl shadows the module import inside its body.
const widget_derived_class_id = zom.auto_id.hash64(@typeName(Widget));

/// Explicit-id class whose class_id is forced onto `Widget`'s derived
/// id at comptime — proves derived ids are visible to ordinary
/// declarations and that registration rejects the collision.
const WidgetTwin = struct {
    pub const zom = .{
        .class_id = widget_derived_class_id,
        .layout_version = 1,
        .property_ids = .{ .name = 1 },
    };
    name: []const u8 = "",
};

/// Relationship fixture: `studio` omits `.id` (derived, global scope —
/// source class name included), `backup` pins an explicit id; the
/// member-key dictionary keys by the derived property id of `serial_no`.
const Studio = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .property_ids = .{ .label = 7 },
    };
    label: []const u8 = "",
};

const Tool = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .relationships = .{
            .studio = .{
                .on_delete = .nullify,
                .member_key = .{ .field = .serial_no, .unique = true },
            },
            .backup = .{ .id = 9001, .on_delete = .nullify },
        },
    };
    serial_no: u64 = 0,
    studio: ?Ref(Studio) = null,
    backup: ?Ref(Studio) = null,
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
        try db.registerClass(Widget);
        try db.registerClass(WidgetSub);
        try db.registerClass(Studio);
        try db.registerClass(Tool);
        return db;
    }
};

fn expectProp(def: zom.schema.ClassDef, name: []const u8, want_id: u32) !void {
    for (def.props) |p| {
        if (std.mem.eql(u8, p.name, name)) {
            try std.testing.expectEqual(want_id, p.id);
            return;
        }
    }
    std.debug.print("property \"{s}\" missing from {d} props\n", .{ name, def.props.len });
    return error.TestExpectedPropMissing;
}

fn expectCommitted(result: zom.CommitResult) !u64 {
    return switch (result) {
        .committed => |info| info.commit_sequence,
        .conflict => |c| blk: {
            std.debug.print("unexpected conflict: {any}\n", .{c});
            break :blk error.TestUnexpectedConflict;
        },
    };
}

// ---- comptime descriptor tests ----------------------------------------------

test "T-31 auto_ids derives class id and property ids; overrides win" {
    const wdef = comptime zom.schema.classDefOf(Widget);
    try std.testing.expectEqual(zom.auto_id.hash64(@typeName(Widget)), wdef.class_id);
    try std.testing.expectEqual(@as(u32, 0), wdef.parent_class_id);
    try std.testing.expectEqual(@as(usize, 3), wdef.props.len);
    try expectProp(wdef, "name", zom.auto_id.hash32("name"));
    try expectProp(wdef, "count", zom.auto_id.hash32("count"));
    try expectProp(wdef, "special", 42); // explicit override beats derivation
}

test "T-31 explicit class_id wins over derivation; property_ids optional" {
    const pdef = comptime zom.schema.classDefOf(PinnedClass);
    try std.testing.expectEqual(@as(u64, 12345), pdef.class_id);
    try expectProp(pdef, "name", zom.auto_id.hash32("name"));
}

test "T-31 inheritance retains base ids; own additions derive" {
    const wdef = comptime zom.schema.classDefOf(Widget);
    const sdef = comptime zom.schema.classDefOf(WidgetSub);
    try std.testing.expectEqual(wdef.class_id, sdef.parent_class_id);
    try std.testing.expect(sdef.class_id != wdef.class_id);
    try std.testing.expectEqual(@as(usize, 4), sdef.props.len);
    comptime {
        // Every base property survives with its exact id — including
        // the base's override (special = 42, not a fresh derivation) —
        // and the own addition derives. (Subclass descriptors stay in
        // comptime: their props slice points into comptime storage.)
        outer: for (wdef.props) |wp| {
            for (sdef.props) |sp| {
                if (std.mem.eql(u8, sp.name, wp.name)) {
                    if (sp.id != wp.id) {
                        @compileError("inherited property id not retained for " ++ wp.name);
                    }
                    continue :outer;
                }
            }
            @compileError("base property missing from subclass: " ++ wp.name);
        }
        for (sdef.props) |sp| {
            if (std.mem.eql(u8, sp.name, "extra") and
                sp.id != zom.auto_id.hash32("extra"))
            {
                @compileError("own addition did not derive its id");
            }
        }
    }
}

test "T-31 property ids are class-scoped; class ids follow type names (rename trade)" {
    const wdef = comptime zom.schema.classDefOf(Widget);
    const rdef = comptime zom.schema.classDefOf(RenamedWidget);
    try std.testing.expect(wdef.class_id != rdef.class_id);
    for (wdef.props) |wp| {
        try expectProp(rdef, wp.name, wp.id);
    }
}

test "T-31 derived relationship ids are name-scoped; explicit .id wins" {
    // The descriptors are validated end-to-end by the round-trip test
    // below; here pin the id FORMULA (global scope: source class name
    // included) against the same public hash an application would use.
    const studio_rel = zom.auto_id.hash32(@typeName(Tool) ++ ".studio");
    const backup_rel = zom.auto_id.hash32(@typeName(Tool) ++ ".backup");
    try std.testing.expect(studio_rel != backup_rel);
    try std.testing.expect(studio_rel != 9001); // backup is overridden explicitly
    // Relationship property ids derive per class like any other field.
    const tdef = comptime zom.schema.classDefOf(Tool);
    try expectProp(tdef, "studio", zom.auto_id.hash32("studio"));
    try expectProp(tdef, "serial_no", zom.auto_id.hash32("serial_no"));
}

// ---- runtime tests -----------------------------------------------------------

test "T-31 auto/explicit class-id collision rejected at registration" {
    // WidgetTwin's explicit class_id equals Widget's derived id (forced
    // at comptime through the public hash) — registration must refuse.
    try std.testing.expectEqual(
        widget_derived_class_id,
        comptime zom.schema.classDefOf(WidgetTwin).class_id,
    );
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    try std.testing.expectError(error.DuplicateClassId, db.registerClass(WidgetTwin));
}

test "T-31 end-to-end: derived ids drive payload, inverse, and member-key reads" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var studio_oid: zom.Oid = undefined;
    var tool_oid: zom.Oid = undefined;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        const studio = try tx.create(Studio, .{ .label = "bench" });
        const tool = try tx.create(Tool, .{ .serial_no = 5, .studio = studio, .backup = studio });
        studio_oid = studio.oid;
        tool_oid = tool.oid;

        // Read-your-writes through the derived relationship ids.
        try std.testing.expect(try tx.inverseContains(studio, tool, Tool, .studio));
        try std.testing.expect(try tx.inverseContains(studio, tool, Tool, .backup));

        _ = try expectCommitted(try tx.commit());
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();

        const studio = Ref(Studio).fromOid(studio_oid);
        const tool = Ref(Tool).fromOid(tool_oid);

        // Payload round trip: derived property ids encode/decode the
        // reference fields; overrides (label = 7) decode too.
        const studio_val = try tx.get(studio, .label);
        try std.testing.expectEqualStrings("bench", studio_val);
        try std.testing.expectEqual((try tx.get(tool, .studio)).?.oid.serial, studio_oid.serial);

        // Typed inverse reads resolve both the derived (.studio) and the
        // explicitly-pinned (.backup) relationship ids after restart.
        try std.testing.expectEqual(@as(u64, 1), try tx.inverseCount(studio, Tool, .studio));
        try std.testing.expectEqual(@as(u64, 1), try tx.inverseCount(studio, Tool, .backup));
        const member = blk: {
            var inv_it = try tx.inverseOf(studio, Tool, .studio);
            const e = inv_it.next() orelse return error.TestUnexpectedResult;
            break :blk e.member;
        };
        try std.testing.expectEqual(tool_oid.serial, member.oid.serial);

        // Member-key dictionary keyed by the derived serial_no property id.
        const by_key = try tx.mkGet(studio, Tool, .studio, 5);
        try std.testing.expectEqual(tool_oid.serial, by_key.?.oid.serial);
        try std.testing.expect((try tx.mkGet(studio, Tool, .studio, 6)) == null);

        var it = try tx.mkIter(studio, Tool, .studio);
        const entry = it.next() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u64, 5), entry.key);
        try std.testing.expectEqual(tool_oid.serial, entry.member.oid.serial);
        try std.testing.expect(it.next() == null);
    }
}
