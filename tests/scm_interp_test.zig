//! Method interpreter (Stage 2): executes JADE method bodies against
//! descriptor-defined classes. The fixture (tests/testdata/interp.scm)
//! pins the interpreter contract with corpus-shaped constructs —
//! params, self writes (scalars + refs), controller mapping, constants
//! (bare and self.-qualified), TimeStamp scalar chains, if/elseif/else
//! over constants, while loops, compound assignment, string `&`
//! concatenation with integer coercion, bare self-calls, and
//! create-with-positional-args dispatch.

const std = @import("std");
const zom = @import("zom");

const fixture_src = @embedFile("testdata/interp.scm");

fn fixture(alloc: std.mem.Allocator) !zom.scm.ir.Schema {
    return zom.scm.parse.parse(alloc, "interp.scm", fixture_src);
}

const TestDb = struct {
    path: [:0]const u8,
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

    fn open(self: *TestDb, arena: std.mem.Allocator) !struct { db: *zom.Database, classes: []zom.DynamicClassDesc, schema: zom.scm.ir.Schema } {
        var schema = try fixture(arena);
        const loaded = try zom.scm.load.load(arena, &schema);
        const db = try zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
        errdefer db.close();
        for (loaded.classes) |desc| {
            try db.registerDynamicClass(desc);
        }
        return .{ .db = db, .classes = loaded.classes, .schema = schema };
    }
};

fn classIdOf(classes: []const zom.DynamicClassDesc, name: []const u8) u64 {
    for (classes) |c| {
        if (std.mem.eql(u8, c.name, name)) return c.class_id;
    }
    unreachable;
}

test "interp: create method writes params, refs, constants, scalar chain" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tdb = try TestDb.init();
    defer tdb.deinit();
    const env = try tdb.open(arena);
    defer env.db.close();

    var session = env.db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    // Root instance (the controller singleton).
    const root_class = classIdOf(env.classes, "Root");
    const root = try tx.createRaw(root_class, 1, "");

    var host = try zom.scm.interp.Host.init(arena, env.db, &tx, &env.schema, env.classes);
    host.root_serial = root.serial;
    host.controller = "ModelController";
    var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };

    // Widget@init(setId, setKind, setScore): controller write maps to
    // the Root, scalar writes land, the TimeStamp zero-default flows
    // through the scalar chain (+ 0).
    const widget_class = classIdOf(env.classes, "Widget");
    const widget = try tx.createRaw(widget_class, 1, "");
    _ = try interp.runMethod("Widget", "init", widget.serial, &.{
        .{ .name = "setId", .value = .{ .text = "w1" } },
        .{ .name = "setKind", .value = .{ .text = "b" } },
        .{ .name = "setScore", .value = .{ .int = 7 } },
    });

    // Field reads via a fresh interpreter frame (describe).
    const v = try interp.runMethod("Widget", "describe", widget.serial, &.{});
    // TimeStamp locals default to NOW (JADE rule), so the score is
    // 7 + current-epoch-seconds; assert the stable prefix.
    try std.testing.expect(std.mem.startsWith(u8, v.text, "kind b score="));

    const result = try tx.commit();
    try std.testing.expect(result == .committed);
}

test "interp: while loop + compound assignment + bare self-call" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tdb = try TestDb.init();
    defer tdb.deinit();
    const env = try tdb.open(arena);
    defer env.db.close();

    var session = env.db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const root_class = classIdOf(env.classes, "Root");
    const root = try tx.createRaw(root_class, 1, "");
    var host = try zom.scm.interp.Host.init(arena, env.db, &tx, &env.schema, env.classes);
    host.root_serial = root.serial;
    host.controller = "ModelController";
    var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };

    const widget_class = classIdOf(env.classes, "Widget");
    const widget = try tx.createRaw(widget_class, 1, "");
    _ = try interp.runMethod("Widget", "init", widget.serial, &.{
        .{ .name = "setId", .value = .{ .text = "w2" } },
        .{ .name = "setKind", .value = .{ .text = "a" } },
        .{ .name = "setScore", .value = .{ .int = 1 } },
    });
    // bump(by: 5): score += 5 three times.
    _ = try interp.runMethod("Widget", "bump", widget.serial, &.{
        .{ .name = "by", .value = .{ .int = 5 } },
    });
    const v = try interp.runMethod("Widget", "describe", widget.serial, &.{});
    try std.testing.expectEqualStrings("kind a", v.text);

    const result = try tx.commit();
    try std.testing.expect(result == .committed);
}

test "interp: nil coerces in concat; wrong-class reads fail loudly" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tdb = try TestDb.init();
    defer tdb.deinit();
    const env = try tdb.open(arena);
    defer env.db.close();

    var session = env.db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const root_class = classIdOf(env.classes, "Root");
    const root = try tx.createRaw(root_class, 1, "");
    var host = try zom.scm.interp.Host.init(arena, env.db, &tx, &env.schema, env.classes);
    host.root_serial = root.serial;
    var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };

    // Gadget@labelTwice on a null label: nil coerces to "" in `&`
    // (documented MVP coercion).
    const gadget_class = classIdOf(env.classes, "Gadget");
    const gadget = try tx.createRaw(gadget_class, 1, "");
    const r = try interp.runMethod("Gadget", "labelTwice", gadget.serial, &.{});
    try std.testing.expectEqualStrings("", r.text);

    // Widget@describe on the ROOT instance: `kind` is not a property
    // of that class — loud failure with the statement attached.
    const bad = interp.runMethod("Widget", "describe", root.serial, &.{});
    try std.testing.expectError(error.InterpFailed, bad);
    const msg = interp.err orelse return error.TestExpectedError;
    try std.testing.expect(std.mem.indexOf(u8, msg, "kind") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "[at:") != null);
}

test "interp: foreach/where/indexed/switch/ranges/dict ops (slice 2)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tdb = try TestDb.init();
    defer tdb.deinit();
    const env = try tdb.open(arena);
    defer env.db.close();

    var session = env.db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const root_class = classIdOf(env.classes, "Root");
    const root = try tx.createRaw(root_class, 1, "");
    var host = try zom.scm.interp.Host.init(arena, env.db, &tx, &env.schema, env.classes);
    host.root_serial = root.serial;
    host.controller = "ModelController";
    var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };

    // Widget + three Gadgets (unique labels) attached via myWidget.
    const widget_class = classIdOf(env.classes, "Widget");
    const gadget_class = classIdOf(env.classes, "Gadget");
    const widget = try tx.createRaw(widget_class, 1, "");
    _ = try interp.runMethod("Widget", "init", widget.serial, &.{
        .{ .name = "setId", .value = .{ .text = "w1" } },
        .{ .name = "setKind", .value = .{ .text = "a" } },
        .{ .name = "setScore", .value = .{ .int = 0 } },
    });
    const Label = struct { label: []const u8, active: bool };
    const gadgets = [_]Label{
        .{ .label = "aa", .active = true },
        .{ .label = "bb", .active = false },
        .{ .label = "cc", .active = true },
    };
    var serials: [3]u64 = undefined;
    for (gadgets, 0..) |g, i| {
        const created = try tx.createRaw(gadget_class, 1, "");
        serials[i] = created.serial;
        // Field writes through the interpreter's own path.
        try interpWriteField(arena, &host, created.serial, "label", .{ .text = g.label });
        try interpWriteField(arena, &host, created.serial, "active", .{ .boolean = g.active });
        try interpWriteField(arena, &host, created.serial, "myWidget", .{ .ref = widget.serial });
    }

    // foreach over the parentOf dict.
    var v = try interp.runMethod("Widget", "gadgetCount", widget.serial, &.{});
    try std.testing.expectEqual(@as(i64, 3), v.int);
    // where-filtered dict (isActive predicate dispatched per member).
    v = try interp.runMethod("Widget", "countActive", widget.serial, &.{});
    try std.testing.expectEqual(@as(i64, 2), v.int);
    // foreach + where over a PARAMETER.
    v = try interp.runMethod("Widget", "labelCount", widget.serial, &.{
        .{ .name = "lbl", .value = .{ .text = "aa" } },
    });
    try std.testing.expectEqual(@as(i64, 1), v.int);
    // Indexed single-key dict lookup + dispatch on the result.
    v = try interp.runMethod("Widget", "gadgetByLabel", widget.serial, &.{
        .{ .name = "lbl", .value = .{ .text = "bb" } },
    });
    try std.testing.expectEqualStrings("bbbb", v.text);
    v = try interp.runMethod("Widget", "gadgetByLabel", widget.serial, &.{
        .{ .name = "lbl", .value = .{ .text = "zz" } },
    });
    try std.testing.expectEqualStrings("none", v.text);
    // switch over constants (paren + bare + default).
    v = try interp.runMethod("Widget", "switchKind", widget.serial, &.{});
    try std.testing.expectEqualStrings("is A", v.text);
    // Numeric range with class-qualified constant bounds (10..20 = 165).
    v = try interp.runMethod("Widget", "rangeSum", widget.serial, &.{});
    try std.testing.expectEqual(@as(i64, 165), v.int);
    // Dict membership ops: remove then re-add.
    v = try interp.runMethod("Widget", "toggleGadget", widget.serial, &.{
        .{ .name = "g", .value = .{ .ref = serials[0] } },
    });
    try std.testing.expectEqual(false, v.boolean);
    v = try interp.runMethod("Widget", "gadgetCount", widget.serial, &.{});
    try std.testing.expectEqual(@as(i64, 2), v.int);
    v = try interp.runMethod("Widget", "toggleGadget", widget.serial, &.{
        .{ .name = "g", .value = .{ .ref = serials[0] } },
    });
    try std.testing.expectEqual(true, v.boolean);
    v = try interp.runMethod("Widget", "gadgetCount", widget.serial, &.{});
    try std.testing.expectEqual(@as(i64, 3), v.int);

    // Unique member key: two same-label gadgets under one widget is a
    // conflict value (duplicatesNotAllowed on the keyed dict).
    const dup = try tx.createRaw(gadget_class, 1, "");
    try interpWriteField(arena, &host, dup.serial, "label", .{ .text = "aa" });
    try interpWriteField(arena, &host, dup.serial, "myWidget", .{ .ref = widget.serial });
    const result = try tx.commit();
    try std.testing.expect(result == .conflict);
    try std.testing.expect(result.conflict.kind == .duplicate_key);
}

/// Field write through the interpreter's own writeField path (dynamic
/// props AND relationship refs) — the test's equivalent of JADE
/// assignments.
fn interpWriteField(
    arena: std.mem.Allocator,
    host: *zom.scm.interp.Host,
    serial: u64,
    name: []const u8,
    value: zom.scm.interp.Value,
) !void {
    var interp = zom.scm.interp.Interp{ .arena = arena, .host = host };
    try interp.writeField(serial, name, value);
}

test "interp: owned collections (JADE Array refs) + exceptions (slice 3)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tdb = try TestDb.init();
    defer tdb.deinit();
    const env = try tdb.open(arena);
    defer env.db.close();

    var session = env.db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const root_class = classIdOf(env.classes, "Root");
    const root = try tx.createRaw(root_class, 1, "");
    var host = try zom.scm.interp.Host.init(arena, env.db, &tx, &env.schema, env.classes);
    host.root_serial = root.serial;
    host.controller = "ModelController";
    var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };

    const widget_class = classIdOf(env.classes, "Widget");
    const gadget_class = classIdOf(env.classes, "Gadget");
    const widget = try tx.createRaw(widget_class, 1, "");
    _ = try interp.runMethod("Widget", "init", widget.serial, &.{
        .{ .name = "setId", .value = .{ .text = "w1" } },
        .{ .name = "setKind", .value = .{ .text = "a" } },
        .{ .name = "setScore", .value = .{ .int = 0 } },
    });
    var serials: [3]u64 = undefined;
    const labels = [_][]const u8{ "aa", "bb", "cc" };
    const actives = [_]bool{ true, false, true };
    for (labels, actives, 0..) |lbl, active, i| {
        const created = try tx.createRaw(gadget_class, 1, "");
        serials[i] = created.serial;
        try interpWriteField(arena, &host, created.serial, "label", .{ .text = lbl });
        try interpWriteField(arena, &host, created.serial, "active", .{ .boolean = active });
    }

    // Lazy collection: size 0 before anything is added.
    var v = try interp.runMethod("Widget", "partCount", widget.serial, &.{});
    try std.testing.expectEqual(@as(i64, 0), v.int);
    // add + size + first + indexed + includes + where-foreach.
    for (serials) |s| {
        _ = try interp.runMethod("Widget", "addPart", widget.serial, &.{.{ .name = "g", .value = .{ .ref = s } }});
    }
    v = try interp.runMethod("Widget", "partCount", widget.serial, &.{});
    try std.testing.expectEqual(@as(i64, 3), v.int);
    v = try interp.runMethod("Widget", "firstPartLabel", widget.serial, &.{});
    try std.testing.expectEqualStrings("aaaa", v.text);
    // JADE collections are 1-based: parts[2] is the second member.
    v = try interp.runMethod("Widget", "partAt", widget.serial, &.{.{ .name = "i", .value = .{ .int = 2 } }});
    try std.testing.expectEqualStrings("bb", v.text);
    v = try interp.runMethod("Widget", "hasPart", widget.serial, &.{.{ .name = "g", .value = .{ .ref = serials[2] } }});
    try std.testing.expectEqual(true, v.boolean);
    v = try interp.runMethod("Widget", "countActiveParts", widget.serial, &.{});
    try std.testing.expectEqual(@as(i64, 2), v.int);

    // The exception path: a 4th part raises FatalError(1) LOUDLY.
    const extra = try tx.createRaw(gadget_class, 1, "");
    const raised = interp.runMethod("Widget", "addPart", widget.serial, &.{.{ .name = "g", .value = .{ .ref = extra.serial } }});
    try std.testing.expectError(error.InterpFailed, raised);
    const msg = interp.err orelse return error.TestExpectedError;
    try std.testing.expect(std.mem.indexOf(u8, msg, "FatalError 1: too many parts") != null);

    // clear empties the collection.
    _ = try interp.runMethod("Widget", "clearParts", widget.serial, &.{});
    v = try interp.runMethod("Widget", "partCount", widget.serial, &.{});
    try std.testing.expectEqual(@as(i64, 0), v.int);

    const result = try tx.commit();
    try std.testing.expect(result == .committed);
    var report = try env.db.certify(std.testing.allocator);
    defer report.deinit();
    try std.testing.expect(report.ok());
}

test "interp: four-branch elseif chain classifies every branch" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tdb = try TestDb.init();
    defer tdb.deinit();
    const env = try tdb.open(arena);
    defer env.db.close();

    var session = env.db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const root_class = classIdOf(env.classes, "Root");
    const root = try tx.createRaw(root_class, 1, "");
    var host = try zom.scm.interp.Host.init(arena, env.db, &tx, &env.schema, env.classes);
    host.root_serial = root.serial;
    host.controller = "ModelController";
    var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };

    const widget_class = classIdOf(env.classes, "Widget");
    const widget = try tx.createRaw(widget_class, 1, "");
    zom.scm.interp.debug_parse = true;
    const v0 = try interp.runMethod("Widget", "classify", widget.serial, &.{
        .{ .name = "n", .value = .{ .int = 55 } },
    });
    zom.scm.interp.debug_parse = false;
    std.debug.print("classify(55) = {s}\n", .{v0.text});
    const cases = [_]struct { n: i64, want: []const u8 }{
        .{ .n = -5, .want = "neg" },
        .{ .n = 0, .want = "zero" },
        .{ .n = 7, .want = "small" },
        .{ .n = 55, .want = "medium" },
        .{ .n = 500, .want = "large" },
    };
    for (cases) |c| {
        const v = try interp.runMethod("Widget", "classify", widget.serial, &.{
            .{ .name = "n", .value = .{ .int = c.n } },
        });
        if (!std.mem.eql(u8, v.text, c.want)) {
            std.debug.print("classify({d}) = \"{s}\", want \"{s}\"\n", .{ c.n, v.text, c.want });
            return error.TestUnexpectedResult;
        }
    }
}

test "ir merge: stub from first schema loses to full definition in second" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a_src =
        \\jadeVersionNumber "25.0.01";
        \\schemaDefinition
        \\SchemaOne subschemaOf RootSchema completeDefinition;
        \\localeDefinitions
        \\    5129 "English (New Zealand)" schemaDefaultLocale;
        \\typeHeaders
        \\    Foo subclassOf Bar;
        \\    SchemaOne subclassOf RootSchemaApp;
        \\typeDefinitions
        \\    SchemaOne completeDefinition
        \\    (
        \\    )
        \\typeSources
        \\Foo (
        \\jadeMethodSources
        \\)
    ;
    const b_src =
        \\jadeVersionNumber "25.0.01";
        \\schemaDefinition
        \\SchemaOne subschemaOf RootSchema completeDefinition;
        \\localeDefinitions
        \\    5129 "English (New Zealand)" schemaDefaultLocale;
        \\typeHeaders
        \\    Foo subclassOf Bar;
        \\    SchemaOne subclassOf RootSchemaApp;
        \\typeDefinitions
        \\    SchemaOne completeDefinition
        \\    (
        \\    referenceDefinitions
        \\        thing:                       Foo  protected;
        \\    )
        \\typeSources
        \\Foo (
        \\jadeMethodSources
        \\)
    ;

    const a = try zom.scm.parse.parse(arena, "a.scm", a_src);
    const b = try zom.scm.parse.parse(arena, "b.scm", b_src);
    const merged = try zom.scm.ir.merge(arena, a, b);

    const cls = zom.scm.map.findClass(&merged, "SchemaOne") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), cls.refs.len);
    try std.testing.expectEqualStrings("thing", cls.refs[0].name);

    // The domain-collision case still fails loudly (both sides carry
    // content for the same class).
    const c = try zom.scm.parse.parse(arena, "b.scm", b_src);
    try std.testing.expectError(error.DomainClassCollision, zom.scm.ir.merge(arena, c, c));
}
