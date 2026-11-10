//! Converter test root (plan P0, S6): self-contained — every fixture is
//! vendored under testdata/. The full 5-file corpus regression and the
//! golden diff run via the opt-in CLI (`zig build convert-run -- corpus
//! …`), never inside `zig build test`.
//!
//! Parser/IR/emitter tests allocate on per-test arenas (the parser
//! borrows token text from the source but owns its containers), so the
//! leak checker sees one arena free per test.
//!
//! NOTE (plan S2): the IR JSON round-trip test (dump → load → equal) is
//! pending a loader; dump determinism is pinned below in the meantime.

const std = @import("std");
const lex = @import("scm").lex;
const ir = @import("scm").ir;
const parse = @import("scm").parse;
const map = @import("scm").map;
const emit = @import("emit.zig");
const scaffold = @import("scaffold.zig");
const xlate = @import("xlate.zig");
const diffmod = @import("diff.zig");

test {
    std.testing.refAllDecls(lex);
    std.testing.refAllDecls(ir);
    std.testing.refAllDecls(parse);
    std.testing.refAllDecls(map);
    std.testing.refAllDecls(emit);
    std.testing.refAllDecls(diffmod);
}

const mini_src = @embedFile("testdata/mini.scm");

test "parse mini.scm: structure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var schema = try parse.parse(alloc, "mini.scm", mini_src);

    try std.testing.expectEqualStrings("MiniSchema", schema.name);
    try std.testing.expectEqualStrings("25.0.01", schema.jade_version);
    // 23 typeHeaders entries + 9 engine/schema classes listed only in
    // typeDefinitions (resolved lazily) = 32.
    try std.testing.expectEqual(@as(usize, 32), schema.classes.len);

    const content = map.findClass(&schema, "Content").?;
    try std.testing.expectEqual(@as(usize, 10), content.attrs.len);
    // rating is the 7th attr alphabetically (addedOn..weight); the first
    // decimal-scaled attr is  — find it by name.
    var rating: ?ir.Attr = null;
    for (content.attrs) |at| {
        if (std.mem.eql(u8, at.name, "rating")) rating = at;
    }
    try std.testing.expect(rating != null);
    try std.testing.expectEqual(ir.JadeType.decimal_scaled, rating.?.jade_type);
    try std.testing.expectEqual(@as(u32, 3), rating.?.precision);
    try std.testing.expectEqual(@as(u32, 1), rating.?.scale);

    const user = map.findClass(&schema, "User").?;
    try std.testing.expectEqualStrings("Stored in plain text, very insecure.", std.mem.trimEnd(u8, user.doc, "\n"));
    const watching = user.refs[1];
    try std.testing.expectEqualStrings("allWatching", watching.name);
    try std.testing.expectEqualStrings("ContentState", watching.where_class);
    try std.testing.expectEqualStrings("isWatching", watching.where_pred);

    const cs = map.findClass(&schema, "ContentState").?;
    try std.testing.expectEqual(@as(usize, 2), cs.methods.len);
    try std.testing.expect(cs.methods[0].condition);
    try std.testing.expect(cs.methods[1].updating);
    try std.testing.expectEqual(@as(usize, 3), cs.methods[1].params.len);

    // Compound member key
    const cscu = map.findClass(&schema, "ContentStateByContentAndUser").?;
    try std.testing.expectEqual(@as(usize, 2), cscu.member_key_fields.len);

    // Inverses
    try std.testing.expectEqual(@as(usize, 6), schema.inverses.len);

    // Routes harvested from typeSources
    try std.testing.expectEqual(@as(usize, 6), schema.routes.len);
    try std.testing.expectEqualStrings("/", schema.routes[0].pattern);
    // The P2 scaffold landing added the two demo registrations first:
    // addView("/", LoginViewRoute) + addRoute("POST", "/content-submit").
    try std.testing.expectEqualStrings("LoginViewRoute", schema.routes[0].handler_class);
    try std.testing.expectEqualStrings("POST", schema.routes[1].verb);
    try std.testing.expectEqualStrings("RouteHome", schema.routes[2].handler_class);
    try std.testing.expectEqualStrings("VIEW", schema.routes[3].verb);
    try std.testing.expectEqual(@as(usize, 1), schema.routes[3].params.len);
    try std.testing.expectEqualStrings("username", schema.routes[3].params[0]);
    try std.testing.expectEqualStrings("GET", schema.routes[4].verb);
    try std.testing.expect(schema.routes[5].live);
    try std.testing.expectEqualStrings("/activity", schema.routes[5].pattern);

    try std.testing.expectEqual(@as(usize, 1), schema.templates.len);
    try std.testing.expectEqualStrings("base", schema.templates[0].name);
    try std.testing.expectEqual(@as(usize, 1), schema.virtual_dirs.len);
    try std.testing.expectEqualStrings("/assets", schema.virtual_dirs[0].mount);

    // Method sources captured: init, render, and the two dict create
    // bodies (which also set membership).
    try std.testing.expectEqual(@as(usize, 5), schema.sources.len);
    try std.testing.expectEqualStrings("init", schema.sources[0].method);
    // setMembership harvest: the authoritative elem for the dyna dict.
    const abt = map.findClass(&schema, "ActivityByTimeAdded").?;
    try std.testing.expectEqualStrings("Activity", abt.elem_class);
}

test "parse determinism + dump hash canary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var a = try parse.parse(alloc, "mini.scm", mini_src);
    var b = try parse.parse(alloc, "mini.scm", mini_src);

    const da = try ir.dumpJson(alloc, &a);
    const db = try ir.dumpJson(alloc, &b);
    try std.testing.expectEqualStrings(da, db);

    // IR shape canary: any grammar/IR change moves this hash and must
    // be re-pinned consciously (corpus regression uses the same hash;
    // the 5-file baseline lives in docs/plans/jade-zom-converter.md).
    const h = ir.fnv1a64(da);
    try std.testing.expectEqual(@as(u64, 0x83361133c6e6b1ba), h);
}

test "scaffold routes from mini.scm match pinned table" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var schema = try parse.parse(alloc, "mini.scm", mini_src);
    var analysis = try map.analyze(alloc, &schema);
    const text = try emit.emitRoutes(alloc, &analysis);
    // The mini fixture registers 6 routes (VIEW /, POST /content-submit
    // added at the P2 scaffold landing; the pre-existing RouteHome/
    // RouteUser/live entries). VIEW maps to GET.
    try std.testing.expect(std.mem.indexOf(u8, text, ".{ .method = \"GET\", .path = \"/\", .handler = \"LoginViewRoute\" },") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, ".{ .method = \"POST\", .path = \"/content-submit\", .handler = \"ContentSubmitRoute\" },") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, ".{ .method = \"GET\", .path = \"/user\", .handler = \"RouteUser\" },") != null);
}

test "xlate: mini toggleWatching honest pin (member-key dict)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var schema = try parse.parse(alloc, "mini.scm", mini_src);
    var analysis = try map.analyze(alloc, &schema);
    // find ContentState + the method + its body
    const cs = analysis.classByName("ContentState").?;
    var m2: ir.Method = .{ .name = "toggleWatching", .params = &.{
        .{ .name = "user", .jade_type = "User" },
    } };
    var body: []const u8 = "";
    for (schema.sources) |src| {
        if (std.mem.eql(u8, src.class, "ContentState") and std.mem.eql(u8, src.method, "toggleWatching")) {
            body = src.body;
        }
    }
    try std.testing.expect(body.len > 0);
    const x = try xlate.translateMethod(alloc, &analysis, cs, &m2, body);
    // `user.allContentState` is an explicit-inverse MEMBER-KEY dict — no
    // seq accessor exists in the emitted models (plan rule 5: hand-
    // chosen shape), so the membership statements stay TODO(xlate) —
    // pinned HONEST output (the pre-gate pin referenced a phantom
    // allContentState accessor that never compiled)
    try std.testing.expect(!x.full());
    try std.testing.expect(std.mem.indexOf(u8, x.body, "ret: bool = false;") != null);
    try std.testing.expect(std.mem.indexOf(u8, x.body, "caller owns the zom transaction") != null);
    try std.testing.expect(std.mem.indexOf(u8, x.body, "TODO(xlate:") != null);
    try std.testing.expect(std.mem.indexOf(u8, x.body, "return ret;") != null);
    // statement coverage: the skeleton (txn comments, return) translates
    try std.testing.expect(x.done >= x.total / 2);
}

test "scaffold app emission is deterministic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var schema = try parse.parse(alloc, "mini.scm", mini_src);
    var analysis_a = try map.analyze(alloc, &schema);
    const files_a = try scaffold.emitApp(alloc, &analysis_a, "scaffold-demo");
    var analysis_b = try map.analyze(alloc, &schema);
    const files_b = try scaffold.emitApp(alloc, &analysis_b, "scaffold-demo");

    try std.testing.expectEqual(files_a.len, files_b.len);
    for (files_a, files_b) |fa, fb| {
        try std.testing.expectEqualStrings(fa.path, fb.path);
        try std.testing.expectEqualStrings(fa.body, fb.body);
    }
    // The full app shape: models, routes, stubs, main, tests, build,
    // zon, README.
    try std.testing.expectEqual(@as(usize, 8), files_a.len);
}

test "fail loud on unknown section" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bad = "jadeVersionNumber \"25.0.01\";\nschemaDefinition\nX subschemaOf RootSchema completeDefinition;\nweirdSection\n\tfoo;\n";
    try std.testing.expectError(error.UnexpectedToken, parse.parse(arena.allocator(), "bad.scm", bad));
    try std.testing.expect(std.mem.indexOf(u8, parse.last_error, "unknown top-level section 'weirdSection'") != null);
}

test "fail loud on unknown modifier" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bad = "jadeVersionNumber \"1\";\nschemaDefinition\nX subschemaOf RootSchema completeDefinition;\ntypeHeaders\n\tA subclassOf Object fizzy;\n";
    try std.testing.expectError(error.UnexpectedToken, parse.parse(arena.allocator(), "bad.scm", bad));
    try std.testing.expect(std.mem.indexOf(u8, parse.last_error, "unknown typeHeaders modifier 'fizzy'") != null);
}

test "emit mini.scm matches pinned expected output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var schema = try parse.parse(alloc, "mini.scm", mini_src);
    var analysis = try map.analyze(alloc, &schema);
    const text = try emit.emitModels(alloc, &analysis);
    const expected = @embedFile("testdata/expected_models.zig");
    try std.testing.expectEqualStrings(expected, text);
}

test "diff engine sanity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const d = try diffmod.diffLines(alloc, "a\nb\nc\n", "a\nx\nc\n");
    try std.testing.expectEqual(@as(usize, 1), d.adds.len);
    try std.testing.expectEqual(@as(usize, 1), d.removes.len);
    try std.testing.expectEqual(@as(usize, 2), d.common);
}

// ---------------------------------------------------------------------------
// Emitted-shape compile + runtime check against the real zom API: the
// pinned expected output must compile and its generated helpers must
// work against a real database exactly like a consumer app's models.
// ---------------------------------------------------------------------------

const models = @import("testdata/expected_models.zig");
const zom = @import("zom");

test "emitted models compile and run against zom" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try std.fmt.allocPrintSentinel(alloc, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer alloc.free(db_path);

    {
        const db = try zom.Database.open(alloc, db_path, .{ .event_log = .off });
        defer db.close();
        try models.registerAll(db);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        const root = try models.ensureRoot(&tx);
        const u = try tx.create(models.User, .{ .username = "luke" });
        try tx.set(u, .root, root);
        const got = try models.userByUsername(&tx, root, "luke");
        try std.testing.expect(got != null);
        try std.testing.expectEqual(u.oid.serial, got.?.oid.serial);

        const c = try tx.create(models.Content, .{ .id = "abc-123", .title = "T" });
        try tx.set(c, .root, root);
        const got_c = try models.contentById(&tx, root, "abc-123");
        try std.testing.expect(got_c != null);

        // Rating helpers over the inverse path
        _ = try tx.create(models.ContentState, .{ .user = u, .content = c, .rating = 8 });
        const rv = try models.ratingValue(&tx, c);
        try std.testing.expectEqual(@as(i64, 80), rv);

        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }
    // Reopen: the root persists, the member-key lookup still works.
    {
        const db = try zom.Database.open(alloc, db_path, .{ .event_log = .off });
        defer db.close();
        try models.registerAll(db);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const root = try models.ensureRoot(&tx);
        const got = try models.userByUsername(&tx, root, "luke");
        try std.testing.expect(got != null);
    }
}

// --- TAF transaction agents (Phase E): TA hook params as prelude structs ---

const taf_mini_src =
    \\jadeVersionNumber "25.0.01";
    \\schemaDefinition
    \\TafMini subschemaOf RootSchema completeDefinition;
    \\localeDefinitions
    \\    5129 "English (New Zealand)" schemaDefaultLocale;
    \\typeHeaders
    \\    TafMini subclassOf RootSchemaApp transient, sharedTransientAllowed, transientAllowed, subclassSharedTransientAllowed, subclassTransientAllowed;
    \\    Controllers subclassOf Object;
    \\    TAFPersistentTA subclassOf TAFTransient transient;
    \\    AlbumTA subclassOf TAFPersistentTA transient;
    \\    Items subclassOf Object;
    \\    User subclassOf Items;
    \\    TAFPersistent subclassOf TAFObject abstract;
    \\    Album subclassOf TAFPersistent;
    \\typeDefinitions
    \\    Object completeDefinition
    \\    (
    \\    )
    \\    RootSchemaApp completeDefinition
    \\    (
    \\    )
    \\    TafMini completeDefinition
    \\    (
    \\    )
    \\    TAFPersistentTA completeDefinition
    \\    (
    \\    attributeDefinitions
    \\        guid:                          String[39];
    \\    )
    \\    AlbumTA completeDefinition
    \\    (
    \\    attributeDefinitions
    \\        name:                         StringUtf8[100];
    \\    referenceDefinitions
    \\        user:                          User ;
    \\    )
    \\    User completeDefinition
    \\    (
    \\    attributeDefinitions
    \\        email:                        StringUtf8[100];
    \\    )
    \\    Album completeDefinition
    \\    (
    \\    attributeDefinitions
    \\        title:                        StringUtf8[100];
    \\    referenceDefinitions
    \\        myUser:                       User ;
    \\    jadeMethodDefinitions
    \\        onCreate(pTA: AlbumTA) updating;
    \\    )
    \\typeSources
    \\    Album (
    \\    jadeMethodSources
    \\onCreate
    \\{
    \\onCreate(pTA: AlbumTA) updating;
    \\vars
    \\begin
    \\    inheritMethod(pTA);
    \\    title := pTA.name;
    \\    myUser := pTA.user;
    \\end;
    \\}
    \\)
    \\
;

test "xlate: TAF hook params translate as prelude-struct field copies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var schema = try parse.parse(alloc, "tafmini.scm", taf_mini_src);
    var analysis = try map.analyze(alloc, &schema);
    // role classification: AlbumTA is TRANSIENT (prelude-struct
    // territory), Album survives the TAF rescue as domain
    try std.testing.expect(analysis.roleOf(analysis.classByName("AlbumTA").?) == .transient);
    try std.testing.expect(analysis.roleOf(analysis.classByName("Album").?) == .domain);

    const album = analysis.classByName("Album").?;
    var m: ir.Method = .{ .name = "onCreate", .params = &.{
        .{ .name = "pTA", .jade_type = "AlbumTA" },
    }, .updating = true };
    var body: []const u8 = "";
    for (schema.sources) |src| {
        if (std.mem.eql(u8, src.class, "Album") and std.mem.eql(u8, src.method, "onCreate")) body = src.body;
    }
    try std.testing.expect(body.len > 0);
    const x = try xlate.translateMethod(alloc, &analysis, album, &m, body);
    // inheritMethod no-ops (TAF chain base is framework state);
    // implicit self-field writes copy TA struct fields verbatim
    try std.testing.expect(x.full());
    try std.testing.expect(std.mem.indexOf(u8, x.body, "// JADE inheritMethod — TAF chain base is framework state (no-op)") != null);
    try std.testing.expect(std.mem.indexOf(u8, x.body, "try tx.set(self, .title, pTA.name);") != null);
    try std.testing.expect(std.mem.indexOf(u8, x.body, "try tx.set(self, .user, pTA.user);") != null);
    try std.testing.expect(std.mem.indexOf(u8, x.body, "TODO(xlate:") == null);
}

test "scaffold: TA hook params materialize as prelude structs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var schema = try parse.parse(alloc, "tafmini.scm", taf_mini_src);
    var analysis = try map.analyze(alloc, &schema);
    const files = try scaffold.emitApp(alloc, &analysis, "taf-mini");
    var engine: []const u8 = "";
    for (files) |f| {
        if (std.mem.endsWith(u8, f.path, "engine_stubs.generated.zig")) engine = f.body;
    }
    try std.testing.expect(engine.len > 0);
    // the struct: scalar attrs + domain refs, VERBATIM JADE field names
    try std.testing.expect(std.mem.indexOf(u8, engine, "pub const AlbumTA = struct {") != null);
    try std.testing.expect(std.mem.indexOf(u8, engine, "name: []const u8 = \"\",") != null);
    try std.testing.expect(std.mem.indexOf(u8, engine, "user: ?Ref(models.User) = null,") != null);
    // the hook signature carries the struct BY VALUE
    try std.testing.expect(std.mem.indexOf(u8, engine, "pTA: AlbumTA)") != null);
    // param-driven only: TAFPersistentTA (no hook param of this type
    // in this schema) must NOT materialize
    try std.testing.expect(std.mem.indexOf(u8, engine, "pub const TAFPersistentTA") == null);
}

test "orb harvest: addStylesheet + addVirtualDirectory maxAge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const schema = try parse.parse(alloc, "mini.scm", mini_src);
    // addStylesheet harvest (linked via <@@ orb-headers @@> at
    // /orb-styles/<name>)
    try std.testing.expectEqual(@as(usize, 1), schema.stylesheets.len);
    try std.testing.expectEqualStrings("main", schema.stylesheets[0].name);
    try std.testing.expectEqualStrings("Root & \"/main.css\"", schema.stylesheets[0].path);
    // the optional maxAge third arg -> cache_seconds
    try std.testing.expectEqual(@as(usize, 1), schema.virtual_dirs.len);
    try std.testing.expectEqual(@as(u32, 3600), schema.virtual_dirs[0].cache_seconds);
}
