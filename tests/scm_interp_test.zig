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

// ---------------------------------------------------------------------
// Stage 5C — token-stream statement parser (src/scm/stmt.zig).
//
// Parser-level tests pin the statement tree and the loud closer
// errors; execution-level tests drive the closer-family shapes through
// runMethod against a real schema (the elseif-chain else-body bug
// family the line-oriented parser could never fully kill).
// ---------------------------------------------------------------------

fn parseOk(arena: std.mem.Allocator, body: []const u8) !zom.scm.interp.ParsedBody {
    return zom.scm.interp.parseBody(arena, body);
}

fn expectClean(parsed: zom.scm.interp.ParsedBody) !void {
    try std.testing.expectEqualStrings("", parsed.err orelse "");
}

fn lastTokText(stmt: anytype) []const u8 {
    return stmt.toks[stmt.toks.len - 1].text;
}

// The body-grammar fixture: exercises the closer family through the
// REAL execution path (parseBody runs per runMethod call).
const stmt_fixture_src =
    \\jadeVersionNumber "25.0.01";
    \\schemaDefinition
    \\StmtSchema subschemaOf RootSchema completeDefinition;
    \\localeDefinitions
    \\    5129 "English (New Zealand)" schemaDefaultLocale;
    \\typeHeaders
    \\    StmtSchema subclassOf RootSchemaApp transient, sharedTransientAllowed, transientAllowed, subclassTransientAllowed, subclassSharedTransientAllowed;
    \\    Bricks subclassOf Object;
    \\    Brick subclassOf Bricks;
    \\typeDefinitions
    \\    RootSchemaApp completeDefinition
    \\    (
    \\    )
    \\    StmtSchema completeDefinition
    \\    (
    \\    )
    \\    Bricks completeDefinition
    \\    (
    \\    )
    \\    Brick completeDefinition
    \\    (
    \\    attributeDefinitions
    \\        label:                          StringUtf8;
    \\        score:                          Integer;
    \\    jadeMethodDefinitions
    \\        classify2(
    \\            n: Integer): StringUtf8;
    \\        chainElse(
    \\            n: Integer): StringUtf8;
    \\        multiLine(
    \\            a: Integer; b: Integer): Boolean;
    \\        sharedLine(): Integer;
    \\        inlineDefault(
    \\            k: Integer): StringUtf8;
    \\    )
    \\typeSources
    \\    Brick (
    \\jadeMethodSources
    \\classify2
    \\{
    \\classify2(n: Integer): StringUtf8;
    \\
    \\vars
    \\    out: StringUtf8;
    \\
    \\begin
    \\    if n < 0 then
    \\        out := "neg";
    \\    elseif n = 0 then
    \\        out := "zero";
    \\    else
    \\        if n < 10 then
    \\            out := "small";
    \\        else
    \\            out := "large";
    \\        endif;
    \\    endif;
    \\    return out;
    \\end;
    \\}
    \\chainElse
    \\{
    \\chainElse(n: Integer): StringUtf8;
    \\
    \\begin
    \\    if n = 1 then
    \\        return "one";
    \\    elseif n = 2 then
    \\        return "two";
    \\    else
    \\        if n = 3 then
    \\            return "three-nested";
    \\        else
    \\            return "other-nested";
    \\        endif;
    \\    endif;
    \\end;
    \\}
    \\multiLine
    \\{
    \\multiLine(a: Integer; b: Integer): Boolean;
    \\
    \\vars
    \\
    \\begin
    \\    if a > 0
    \\    and b > 0
    \\    then
    \\        return true;
    \\    endif;
    \\    return false;
    \\end;
    \\}
    \\sharedLine
    \\{
    \\sharedLine(): Integer;
    \\
    \\vars
    \\    x: Integer;
    \\    y: Integer;
    \\
    \\begin
    \\    x := 1; y := 2;
    \\    x += y; y += x;
    \\    return x + y;
    \\end;
    \\}
    \\inlineDefault
    \\{
    \\inlineDefault(k: Integer): StringUtf8;
    \\
    \\begin
    \\    switch k do
    \\        case 1: return "first";
    \\        case 2:
    \\            return "second";
    \\        default: return "dflt";
    \\    endswitch;
    \\end;
    \\}
    \\)
;

// Bodies that must FAIL LOUD at parse time (dangling / mismatched
// closers) — loadable (body structure is checked per runMethod), then
// loud InterpFailed with `line N:` context.
const stmt_broken_src =
    \\jadeVersionNumber "25.0.01";
    \\schemaDefinition
    \\StmtSchema subschemaOf RootSchema completeDefinition;
    \\localeDefinitions
    \\    5129 "English (New Zealand)" schemaDefaultLocale;
    \\typeHeaders
    \\    StmtSchema subclassOf RootSchemaApp transient, sharedTransientAllowed, transientAllowed, subclassSharedTransientAllowed, subclassTransientAllowed;
    \\    Bricks subclassOf Object;
    \\    Brick subclassOf Bricks;
    \\typeDefinitions
    \\    RootSchemaApp completeDefinition
    \\    (
    \\    )
    \\    StmtSchema completeDefinition
    \\    (
    \\    )
    \\    Bricks completeDefinition
    \\    (
    \\    )
    \\    Brick completeDefinition
    \\    (
    \\    jadeMethodDefinitions
    \\        wrongCloser(): Integer;
    \\        missingCloser(): Integer;
    \\    )
    \\typeSources
    \\    Brick (
    \\jadeMethodSources
    \\wrongCloser
    \\{
    \\wrongCloser(): Integer;
    \\
    \\vars
    \\    x: Integer;
    \\
    \\begin
    \\    while true do
    \\        x := 1;
    \\    endif;
    \\end;
    \\}
    \\missingCloser
    \\{
    \\missingCloser(): Integer;
    \\
    \\vars
    \\    x: Integer;
    \\
    \\begin
    \\    if true then
    \\        x := 1;
    \\end;
    \\}
    \\)
;

fn openStmtSchema(
    arena: std.mem.Allocator,
    tdb: *TestDb,
    src: []const u8,
) !struct { db: *zom.Database, classes: []zom.DynamicClassDesc, schema: zom.scm.ir.Schema } {
    var schema = try zom.scm.parse.parse(arena, "stmt.scm", src);
    const loaded = try zom.scm.load.load(arena, &schema);
    const db = try zom.Database.open(std.testing.allocator, tdb.path, .{ .event_log = .off });
    errdefer db.close();
    for (loaded.classes) |desc| {
        try db.registerDynamicClass(desc);
    }
    return .{ .db = db, .classes = loaded.classes, .schema = schema };
}

fn brickSerial(tx: *zom.Transaction, classes: []const zom.DynamicClassDesc) !u64 {
    var brick_class: u64 = 0;
    for (classes) |c| {
        if (std.mem.eql(u8, c.name, "Brick")) brick_class = c.class_id;
    }
    const created = try tx.createRaw(brick_class, 1, "");
    return created.serial;
}

test "stmt parser: `;`-separated statements and statements sharing a line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = try parseOk(a,
        \\m();
        \\vars
        \\    x: Integer;
        \\    y: Integer;
        \\begin
        \\    x := 1; y := 2;
        \\    x += y ;
        \\end;
    );
    try expectClean(parsed);
    try std.testing.expectEqual(@as(usize, 2), parsed.vars.len);
    try std.testing.expectEqual(@as(usize, 3), parsed.stmts.len);
    try std.testing.expect(parsed.stmts[0].kind == .plain);
    // `x := 1; y := 2;` — the first statement stops at its own `;`.
    try std.testing.expectEqualStrings("x", parsed.stmts[0].toks[0].text);
    try std.testing.expectEqualStrings(";", lastTokText(parsed.stmts[0]));
    try std.testing.expectEqualStrings("y", parsed.stmts[1].toks[0].text);
    // `x += y ;` — the third statement, one per `;`.
    try std.testing.expectEqualStrings("x", parsed.stmts[2].toks[0].text);
    try std.testing.expectEqualStrings("+=", parsed.stmts[2].toks[1].text);
}

test "stmt parser: elseif chain nests; else body stays attached" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = try parseOk(a,
        \\m();
        \\begin
        \\    if a = 1 then
        \\        x := 1;
        \\    elseif a = 2 then
        \\        x := 2;
        \\    elseif a = 3 then
        \\        x := 3;
        \\    else
        \\        x := 4;
        \\    endif;
        \\    y := 9;
        \\end;
    );
    try expectClean(parsed);
    try std.testing.expectEqual(@as(usize, 2), parsed.stmts.len);
    const top = parsed.stmts[0];
    try std.testing.expect(top.kind == .if_blk);
    try std.testing.expectEqual(@as(usize, 1), top.children.len);
    // Two elseif levels nest into else_children; the else body lands
    // on the LAST chain node and nothing eats it.
    const lvl1 = top.else_children[0];
    const lvl2 = lvl1.else_children[0];
    try std.testing.expectEqualStrings("2", lvl1.toks[3].text);
    try std.testing.expectEqualStrings("3", lvl2.toks[3].text);
    try std.testing.expectEqual(@as(usize, 1), lvl2.else_children.len);
    try std.testing.expectEqualStrings("x", lvl2.else_children[0].toks[0].text);
    try std.testing.expectEqualStrings("4", lvl2.else_children[0].toks[2].text);
    try std.testing.expectEqual(@as(usize, 0), lvl2.else_children[0].else_children.len);
    // Post-chain statement survives the chain.
    try std.testing.expectEqualStrings("y", parsed.stmts[1].toks[0].text);
    try std.testing.expectEqualStrings("9", parsed.stmts[1].toks[2].text);
}

test "stmt parser: multi-line conditions and inline-then" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = try parseOk(a,
        \\m();
        \\begin
        \\    if self.a.type = Content.TypeMovie
        \\    and self.status <> self.StatusFinished
        \\    then
        \\        x := 1;
        \\    endif;
        \\    if b then return 7; endif;
        \\end;
    );
    try expectClean(parsed);
    try std.testing.expectEqual(@as(usize, 2), parsed.stmts.len);
    // Condition spans three lines: tokens run to `then` regardless.
    const cond = parsed.stmts[0].toks;
    try std.testing.expectEqualStrings("then", cond[cond.len - 1].text);
    try std.testing.expectEqualStrings("self", cond[1].text);
    try std.testing.expectEqual(@as(usize, 1), parsed.stmts[0].children.len);
    // Inline statement after `then`, `endif;` on the same line.
    try std.testing.expectEqualStrings("return", parsed.stmts[1].children[0].toks[0].text);
}

test "stmt parser: switch with inline statements and inline default" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = try parseOk(a,
        \\m();
        \\begin
        \\    switch self.rank do
        \\        case 1:  f := "A";
        \\        case (Clubs):
        \\            f := "black";
        \\        default: return "";
        \\    endswitch;
        \\end;
    );
    try expectClean(parsed);
    const sw = parsed.stmts[0];
    try std.testing.expect(sw.kind == .switch_blk);
    try std.testing.expectEqual(@as(usize, 3), sw.cases.len);
    try std.testing.expect(!sw.cases[0].is_default);
    try std.testing.expectEqualStrings("1", sw.cases[0].label[0].text);
    try std.testing.expect(sw.cases[0].inline_stmt != null);
    try std.testing.expectEqualStrings("f", sw.cases[0].inline_stmt.?.toks[0].text);
    try std.testing.expectEqual(@as(usize, 1), sw.cases[1].body.len);
    try std.testing.expect(sw.cases[1].inline_stmt == null);
    try std.testing.expect(sw.cases[2].is_default);
    try std.testing.expectEqualStrings("return", sw.cases[2].inline_stmt.?.toks[0].text);
}

test "stmt parser: dangling closers fail loud with line context" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // endif where endwhile belongs.
    const w = try parseOk(a,
        \\m();
        \\begin
        \\    while c do
        \\        x := 1;
        \\    endif;
        \\end;
    );
    try std.testing.expect(w.err != null);
    try std.testing.expect(std.mem.indexOf(u8, w.err.?, "line 5") != null);

    // `end` trying to eat an if closer.
    const g = try parseOk(a,
        \\m();
        \\begin
        \\    if c then
        \\        x := 1;
        \\    end;
        \\end;
    );
    try std.testing.expect(g.err != null);
    try std.testing.expect(std.mem.indexOf(u8, g.err.?, "line 5") != null);

    // elseif after else.
    const e = try parseOk(a,
        \\m();
        \\begin
        \\    if c then
        \\        x := 1;
        \\    else
        \\        x := 2;
        \\    elseif d then
        \\        x := 3;
        \\    endif;
        \\end;
    );
    try std.testing.expect(e.err != null);

    // Unterminated if body: the stray `end` is reported as a closer
    // mismatch (typed closers — never silently eaten).
    const u = try parseOk(a,
        \\m();
        \\begin
        \\    if c then
        \\        x := 1;
        \\end;
    );
    try std.testing.expect(u.err != null);
    try std.testing.expect(std.mem.indexOf(u8, u.err.?, "unexpected `end`") != null);
    try std.testing.expect(std.mem.indexOf(u8, u.err.?, "line 5") != null);

    // Statements after the method's final end are loud now (the line
    // parser silently dropped them).
    const t = try parseOk(a,
        \\m();
        \\begin
        \\    x := 1;
        \\end;
        \\    y := 2;
    );
    try std.testing.expect(t.err != null);
    try std.testing.expect(std.mem.indexOf(u8, t.err.?, "final `end`") != null);

    // Stray closer at top level.
    const s = try parseOk(a,
        \\m();
        \\begin
        \\    x := 1;
        \\end;
        \\endif;
    );
    try std.testing.expect(s.err != null);
}

test "stmt parser: epilog/prolog markers keep following statements" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = try parseOk(a,
        \\m();
        \\vars
        \\    t: Integer;
        \\begin
        \\    t := 1;
        \\epilog
        \\    delete t;
        \\end;
    );
    try expectClean(parsed);
    // t := 1 | epilog marker | delete t
    try std.testing.expectEqual(@as(usize, 3), parsed.stmts.len);
    try std.testing.expectEqualStrings("epilog", parsed.stmts[1].toks[0].text);
    try std.testing.expectEqualStrings("delete", parsed.stmts[2].toks[0].text);
}

test "stmt parser: header sections — signature, constants, vars, epilog skip" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = try parseOk(a,
        \\init(
        \\    setId: StringUtf8;
        \\    setScore: Integer) updating;
        \\epilog
        \\    Orb@neverExecuted(1);
        \\constants
        \\    Root = "C:\\dir\\";
        \\    BandLow: Integer = 10;
        \\vars
        \\    i: Integer;
        \\begin
        \\    i := BandLow;
        \\end;
    );
    try expectClean(parsed);
    try std.testing.expectEqual(@as(usize, 2), parsed.consts.len);
    try std.testing.expectEqualStrings("Root", parsed.consts[0].name);
    try std.testing.expectEqualStrings("BandLow", parsed.consts[1].name);
    try std.testing.expectEqual(@as(usize, 1), parsed.consts[1].const_toks.len);
    try std.testing.expectEqualStrings("10", parsed.consts[1].const_toks[0].text);
    try std.testing.expectEqual(@as(usize, 1), parsed.vars.len);
    try std.testing.expectEqualStrings("Integer", parsed.vars[0].type_name);
    try std.testing.expectEqual(@as(usize, 1), parsed.stmts.len);
}

test "stmt parser: block comments, trailing line comments, odd whitespace" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = try parseOk(a,
        \\m();
        \\begin
        \\    /* section comment
        \\       spanning lines */
        \\    x := 1; // trailing comment
        \\    if  self.a = b   then
        \\        x := 2;
        \\    endif;
        \\end;
    );
    try expectClean(parsed);
    try std.testing.expectEqual(@as(usize, 2), parsed.stmts.len);
    try std.testing.expectEqualStrings("x", parsed.stmts[0].toks[0].text);
}

test "stmt parser: missing semicolons before closers still parse" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = try parseOk(a,
        \\m();
        \\begin
        \\    if c then
        \\        x := 1
        \\    endif;
        \\    while d do
        \\        y := 2
        \\    endwhile
        \\end;
    );
    try expectClean(parsed);
    try std.testing.expectEqual(@as(usize, 2), parsed.stmts.len);
}

test "stmt parser: `on Exception do … global;` stays one plain statement" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = try parseOk(a,
        \\m();
        \\begin
        \\    on Exception do exHandler(exception) global;
        \\    x := 1;
        \\end;
    );
    try expectClean(parsed);
    try std.testing.expectEqual(@as(usize, 2), parsed.stmts.len);
    try std.testing.expectEqualStrings("on", parsed.stmts[0].toks[0].text);
    try std.testing.expectEqualStrings("global", parsed.stmts[0].toks[parsed.stmts[0].toks.len - 2].text);
    try std.testing.expectEqualStrings("x", parsed.stmts[1].toks[0].text);
}

test "interp: closer-family bodies execute — nested if in else, chain, shared lines, inline default" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tdb = try TestDb.init();
    defer tdb.deinit();
    const env = try openStmtSchema(arena, &tdb, stmt_fixture_src);
    defer env.db.close();

    var session = env.db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    var host = try zom.scm.interp.Host.init(arena, env.db, &tx, &env.schema, env.classes);
    var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };
    const serial = try brickSerial(&tx, env.classes);

    // Four-branch chain whose ELSE body holds a whole nested if/endif.
    const cases = [_]struct { n: i64, want: []const u8 }{
        .{ .n = -5, .want = "neg" },
        .{ .n = 0, .want = "zero" },
        .{ .n = 5, .want = "small" },
        .{ .n = 500, .want = "large" },
    };
    for (cases) |c| {
        const v = try interp.runMethod("Brick", "classify2", serial, &.{.{ .name = "n", .value = .{ .int = c.n } }});
        try std.testing.expectEqualStrings(c.want, v.text);
    }

    // Chain whose else body RETURNS from the nested branches.
    const nested = [_]struct { n: i64, want: []const u8 }{
        .{ .n = 1, .want = "one" },
        .{ .n = 2, .want = "two" },
        .{ .n = 3, .want = "three-nested" },
        .{ .n = 7, .want = "other-nested" },
    };
    for (nested) |c| {
        const v = try interp.runMethod("Brick", "chainElse", serial, &.{.{ .name = "n", .value = .{ .int = c.n } }});
        try std.testing.expectEqualStrings(c.want, v.text);
    }

    // Multi-line condition (and-continuation across three lines).
    const v = try interp.runMethod("Brick", "multiLine", serial, &.{
        .{ .name = "a", .value = .{ .int = 2 } },
        .{ .name = "b", .value = .{ .int = 3 } },
    });
    try std.testing.expectEqual(true, v.boolean);
    const v2 = try interp.runMethod("Brick", "multiLine", serial, &.{
        .{ .name = "a", .value = .{ .int = -1 } },
        .{ .name = "b", .value = .{ .int = 3 } },
    });
    try std.testing.expectEqual(false, v2.boolean);

    // Two statements per line, compound ops included: 1+2=3, then 2+3=5,
    // return 3+5=8.
    const v3 = try interp.runMethod("Brick", "sharedLine", serial, &.{});
    try std.testing.expectEqual(@as(i64, 8), v3.int);

    // Inline statements on case/default lines.
    try std.testing.expectEqualStrings("first", (try interp.runMethod("Brick", "inlineDefault", serial, &.{.{ .name = "k", .value = .{ .int = 1 } }})).text);
    try std.testing.expectEqualStrings("second", (try interp.runMethod("Brick", "inlineDefault", serial, &.{.{ .name = "k", .value = .{ .int = 2 } }})).text);
    try std.testing.expectEqualStrings("dflt", (try interp.runMethod("Brick", "inlineDefault", serial, &.{.{ .name = "k", .value = .{ .int = 9 } }})).text);

    const result = try tx.commit();
    try std.testing.expect(result == .committed);
}

test "interp: dangling closers fail LOUD with line context, never silently misparse" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tdb = try TestDb.init();
    defer tdb.deinit();
    const env = try openStmtSchema(arena, &tdb, stmt_broken_src);
    defer env.db.close();

    var session = env.db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    var host = try zom.scm.interp.Host.init(arena, env.db, &tx, &env.schema, env.classes);
    var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };
    const serial = try brickSerial(&tx, env.classes);

    // while body closed by endif — the error carries the closer's line
    // (body-relative; the parser-level suite pins exact numbers).
    const r1 = interp.runMethod("Brick", "wrongCloser", serial, &.{});
    try std.testing.expectError(error.InterpFailed, r1);
    try std.testing.expect(std.mem.indexOf(u8, interp.err orelse "", "endif") != null);
    try std.testing.expect(std.mem.indexOf(u8, interp.err orelse "", "line ") != null);

    // if body runs into the method's `end` without endif — a closer
    // mismatch, reported loud (the line parser ate it silently).
    const r2 = interp.runMethod("Brick", "missingCloser", serial, &.{});
    try std.testing.expectError(error.InterpFailed, r2);
    try std.testing.expect(std.mem.indexOf(u8, interp.err orelse "", "unexpected `end`") != null);
}

test "stmt parser: comma-separated vars entries and sized types" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = try parseOk(a,
        \\m();
        \\vars
        \\    first, second : String;
        \\    buf : Binary[8];
        \\    n: Integer;
        \\begin
        \\    n := 1;
        \\end;
    );
    try expectClean(parsed);
    try std.testing.expectEqual(@as(usize, 4), parsed.vars.len);
    try std.testing.expectEqualStrings("first", parsed.vars[0].name);
    try std.testing.expectEqualStrings("String", parsed.vars[0].type_name);
    try std.testing.expectEqualStrings("second", parsed.vars[1].name);
    try std.testing.expectEqualStrings("String", parsed.vars[1].type_name);
    try std.testing.expectEqualStrings("buf", parsed.vars[2].name);
    try std.testing.expectEqual(@as(u32, 8), parsed.vars[2].array_size);
    try std.testing.expectEqualStrings("Integer", parsed.vars[3].type_name);
    try std.testing.expectEqual(@as(u32, 0), parsed.vars[3].array_size);
    try std.testing.expectEqual(@as(usize, 1), parsed.stmts.len);
}

test "stmt parser: malformed vars entries fail loud" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = try parseOk(a,
        \\m();
        \\vars
        \\    a, : String;
        \\begin
        \\end;
    );
    try std.testing.expect(parsed.err != null);
    try std.testing.expect(std.mem.indexOf(u8, parsed.err orelse "", "vars entry") != null);
}

fn testReadFile(path: []const u8, alloc: std.mem.Allocator) anyerror![]const u8 {
    if (!std.mem.eql(u8, path, "t.bin")) return error.FileNotFound;
    return alloc.dupe(u8, "DATA");
}

test "stmt parser: mid-body vars/constants sections hoist" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = try parseOk(a,
        \\m();
        \\vars
        \\    x: Integer;
        \\begin
        \\    x := 1;
        \\    vars
        \\        y, z : String;
        \\    constants
        \\        K = 5;
        \\    y := "a";
        \\    z := "b";
        \\end;
    );
    try expectClean(parsed);
    // Declarations hoist method-wide: header x + mid-body y, z; one
    // constant; the statements after the sections parse as plain
    // statements (no marker statements).
    try std.testing.expectEqual(@as(usize, 3), parsed.vars.len);
    try std.testing.expectEqualStrings("y", parsed.vars[1].name);
    try std.testing.expectEqualStrings("z", parsed.vars[2].name);
    try std.testing.expectEqual(@as(usize, 1), parsed.consts.len);
    try std.testing.expectEqualStrings("K", parsed.consts[0].name);
    try std.testing.expectEqual(@as(usize, 3), parsed.stmts.len);
    try std.testing.expectEqualStrings("x", parsed.stmts[0].toks[0].text);
    try std.testing.expectEqualStrings("y", parsed.stmts[1].toks[0].text);
}

test "interp: framework File/JadeRegex facsimile + multi-decl vars" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tdb = try TestDb.init();
    defer tdb.deinit();
    const env = try tdb.open(arena);
    defer env.db.close();

    // Host-injected framework classes (mirrors jizz main.zig).
    const file_cid = try zom.scm.load.hostClassId(arena, "File");
    const file_desc = zom.DynamicClassDesc{
        .class_id = file_cid,
        .name = "File",
        .properties = &.{
            .{ .class_id = file_cid, .property_id = try zom.scm.load.hostPropId(arena, "File", "fileName"), .name = "fileName", .kind = .text },
            .{ .class_id = file_cid, .property_id = try zom.scm.load.hostPropId(arena, "File", "kind"), .name = "kind", .kind = .int_signed },
            .{ .class_id = file_cid, .property_id = try zom.scm.load.hostPropId(arena, "File", "mode"), .name = "mode", .kind = .int_signed },
            .{ .class_id = file_cid, .property_id = try zom.scm.load.hostPropId(arena, "File", "fileLength"), .name = "fileLength", .kind = .int_signed },
        },
    };
    try env.db.registerDynamicClass(file_desc);
    const regex_cid = try zom.scm.load.hostClassId(arena, "JadeRegexResult");
    const regex_desc = zom.DynamicClassDesc{ .class_id = regex_cid, .name = "JadeRegexResult", .properties = &.{} };
    try env.db.registerDynamicClass(regex_desc);
    const host_classes = try arena.alloc(zom.DynamicClassDesc, env.classes.len + 2);
    @memcpy(host_classes[0..env.classes.len], env.classes);
    host_classes[env.classes.len] = file_desc;
    host_classes[env.classes.len + 1] = regex_desc;

    var session = env.db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const root_class = classIdOf(env.classes, "Root");
    const root = try tx.createRaw(root_class, 1, "");
    var host = try zom.scm.interp.Host.init(arena, env.db, &tx, &env.schema, host_classes);
    host.root_serial = root.serial;
    host.controller = "ModelController";
    host.read_file = testReadFile;
    var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };

    // Widget@frameworkNative(path): JadeRegex@split + at(n).value,
    // File open/readBinary/fileLength, comma vars, Binary[8] local.
    const widget_class = classIdOf(env.classes, "Widget");
    const widget = try tx.createRaw(widget_class, 1, "");
    const v = try interp.runMethod("Widget", "frameworkNative", widget.serial, &.{
        .{ .name = "path", .value = .{ .text = "t.bin" } },
    });
    try std.testing.expectEqualStrings("alpha-beta-DATA", v.text);

    // Mid-body vars/constants hoist method-wide (mid-body sections
    // parse as declarations, not marker statements).
    const hv = try interp.runMethod("Widget", "hoistedVars", widget.serial, &.{});
    try std.testing.expectEqualStrings("aok", hv.text);

    const result = try tx.commit();
    try std.testing.expect(result == .committed);
}

test "interp: REST-surface semantics — compound dict keys, isKindOf, Array add/size, null-compare coercion" {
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
    const Label = struct { label: []const u8, active: bool };
    const gadgets = [_]Label{
        .{ .label = "aa", .active = true },
        .{ .label = "bb", .active = false },
    };
    for (gadgets) |g| {
        const created = try tx.createRaw(gadget_class, 1, "");
        try interpWriteField(arena, &host, created.serial, "label", .{ .text = g.label });
        try interpWriteField(arena, &host, created.serial, "active", .{ .boolean = g.active });
        try interpWriteField(arena, &host, created.serial, "myWidget", .{ .ref = widget.serial });
    }

    // Compound qualified member-key lookup (myWidget.id + label),
    // isKindOf, null→0 ordering coercion (rank unset), Array
    // add/size natives.
    const v = try interp.runMethod("Widget", "restSemantics", widget.serial, &.{});
    try std.testing.expectEqualStrings("2", v.text);

    const result = try tx.commit();
    try std.testing.expect(result == .committed);
}

test "interp: JadeRegex@isMatch/isExactMatch run REAL patterns — accepts AND rejects" {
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

    // regexGate: isExactMatch("[A-Z]{2}[0-9]{4}") then isMatch("[0-9]").
    const cases = [_]struct { code: []const u8, want: []const u8 }{
        .{ .code = "AB1234", .want = "valid" }, // exact match
        .{ .code = "AB12345", .want = "partial" }, // 5 digits: exact fails, digits present
        .{ .code = "AB123", .want = "partial" }, // too short for exact, has digits
        .{ .code = "ab1234", .want = "partial" }, // lowercase prefix fails exact
        .{ .code = "ABCD", .want = "invalid" }, // no digits at all
        .{ .code = "", .want = "invalid" }, // empty
    };
    for (cases) |c| {
        const got = try interp.runMethod("Widget", "regexGate", widget.serial, &.{
            .{ .name = "code", .value = .{ .text = c.code } },
        });
        try std.testing.expectEqualStrings(c.want, got.text);
    }

    const result = try tx.commit();
    try std.testing.expect(result == .committed);
}
