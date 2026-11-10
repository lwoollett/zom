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
    try std.testing.expectEqualStrings("kind b score=7", v.text);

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
