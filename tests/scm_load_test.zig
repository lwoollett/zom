//! Runtime schema loader (Stage 1): the vendored mini.scm fixture —
//! the same corpus-shaped schema the converter's tests pin — loaded
//! through zom.scm.load and driven end-to-end on a real database.
//! Pins the mapping decisions (Root synthesis, controller member
//! keys, S4.2 compound keys, cascade parents, dict-typed refs
//! deferred) AND the runtime behaviour they produce (unique keys,
//! restrict on the root, cascade deletes, certifier).

const std = @import("std");
const zom = @import("zom");

fn loadMini(alloc: std.mem.Allocator) !zom.scm.ir.Schema {
    var buf: [512 << 10]u8 = undefined;
    const src = try std.Io.Dir.cwd().readFile(std.testing.io, "tools/convert/testdata/mini.scm", &buf);
    return zom.scm.parse.parse(alloc, "mini.scm", src);
}

fn classDescByName(classes: []const zom.DynamicClassDesc, name: []const u8) ?zom.DynamicClassDesc {
    for (classes) |c| {
        if (std.mem.eql(u8, c.name, name)) return c;
    }
    return null;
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

    fn open(self: *TestDb) !*zom.Database {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var schema = try loadMini(arena.allocator());
        const loaded = try zom.scm.load.load(arena.allocator(), &schema);
        const db = try zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
        errdefer db.close();
        for (loaded.classes) |desc| {
            try db.registerDynamicClass(desc);
        }
        return db;
    }
};

test "scm load: mini.scm maps to the emitted class set with the same shapes" {
    // Parse + load are arena-scoped: the DB copies what it keeps, the
    // schema graph itself is throwaway.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var schema = try loadMini(alloc);
    const loaded = try zom.scm.load.load(alloc, &schema);

    // The emitted model set (models.zig: Root, Activity, Content,
    // ContentState, User) — chrome/transient/schema classes drop
    // through the SHARED domain-class selection. The RUNTIME
    // additionally registers the inlined controller class (the emit
    // folds it into Root; real instances may exist at runtime — the
    // Erewhon dict-element case). The runtime ALSO keeps CONCRETE
    // classes with no own fields (domainClassesSel(for_runtime)):
    // mini.scm's empty chrome bases (Controllers, Items, Routes, …) —
    // the emitter skips them; the loader registers them so the
    // interpreter can instantiate anything the schema calls concrete.
    try std.testing.expectEqualStrings("Root", loaded.classes[0].name);
    var named: usize = 0;
    for (loaded.classes) |c| {
        const known = std.mem.eql(u8, c.name, "Root") or std.mem.eql(u8, c.name, "Activity") or
            std.mem.eql(u8, c.name, "Content") or std.mem.eql(u8, c.name, "ContentState") or
            std.mem.eql(u8, c.name, "User") or std.mem.eql(u8, c.name, "ModelController");
        if (known) {
            named += 1;
            continue;
        }
        // Everything else must be a fieldless concrete class.
        try std.testing.expectEqual(@as(usize, 0), c.properties.len);
        try std.testing.expectEqual(@as(usize, 0), c.relationships.len);
    }
    try std.testing.expectEqual(@as(usize, 6), named);

    // User: password/username text props; root relationship keyed
    // username, unique, restrict (controller dict UserByUsername).
    const user = classDescByName(loaded.classes, "User").?;
    try std.testing.expectEqual(@as(usize, 2), user.properties.len);
    try std.testing.expectEqual(@as(usize, 1), user.relationships.len);
    const user_root = user.relationships[0];
    try std.testing.expectEqualStrings("root", user_root.name);
    try std.testing.expect(user_root.policy == .restrict);
    try std.testing.expect(user_root.member_key_unique);
    try std.testing.expectEqual(@as(usize, 1), user_root.member_key_property_ids.len);
    try std.testing.expectEqualStrings("username", user_root.member_key_fields[0]);
    try std.testing.expectEqual(classDescByName(loaded.classes, "Root").?.class_id, user_root.target_class_id);

    // Content: root keyed id (ContentByID).
    const content = classDescByName(loaded.classes, "Content").?;
    try std.testing.expectEqualStrings("id", content.relationships[0].member_key_fields[0]);

    // ContentState: myContent cascade with the S4.2 owner-first
    // COMPOUND key over [myUser]; myUser cascade (unkeyed — its dicts
    // are ref-keyed/where-filtered, not attr-keyed).
    const cs = classDescByName(loaded.classes, "ContentState").?;
    var my_content: ?zom.RelationshipDesc = null;
    var my_user: ?zom.RelationshipDesc = null;
    for (cs.relationships) |rel| {
        if (std.mem.eql(u8, rel.name, "myContent")) my_content = rel;
        if (std.mem.eql(u8, rel.name, "myUser")) my_user = rel;
    }
    try std.testing.expect(my_content != null);
    try std.testing.expect(my_user != null);
    try std.testing.expect(my_content.?.policy == .cascade);
    try std.testing.expectEqual(@as(usize, 1), my_content.?.member_key_property_ids.len);
    try std.testing.expectEqualStrings("myUser", my_content.?.member_key_fields[0]);
    try std.testing.expect(my_content.?.member_key_unique);
    try std.testing.expectEqual(@as(usize, 0), my_user.?.member_key_property_ids.len);
}

test "scm load: registered schema drives a real database end to end" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var arena2 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena2.deinit();
    var schema2 = try loadMini(arena2.allocator());
    const loaded2 = try zom.scm.load.load(arena2.allocator(), &schema2);
    const user_class = classDescByName(loaded2.classes, "User").?.class_id;
    const content_class = classDescByName(loaded2.classes, "Content").?.class_id;
    const cs_class = classDescByName(loaded2.classes, "ContentState").?.class_id;
    const root_class = classDescByName(loaded2.classes, "Root").?.class_id;

    var session = db.session();
    defer session.deinit();

    var root_serial: u64 = 0;
    var user_serial: u64 = 0;
    var content_serial: u64 = 0;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        root_serial = (try tx.createRaw(root_class, 1, "")).serial;
        user_serial = (try tx.createRaw(user_class, 1, try tx.buildRawPayload(user_class, &.{
            .{ .name = "username", .value = .{ .text = "luke" } },
            .{ .name = "password", .value = .{ .text = "pw" } },
            .{ .name = "root", .value = .{ .reference = .{ .database_id = db.db_id, .serial = root_serial } } },
        }))).serial;
        content_serial = (try tx.createRaw(content_class, 1, try tx.buildRawPayload(content_class, &.{
            .{ .name = "id", .value = .{ .text = "c1" } },
            .{ .name = "root", .value = .{ .reference = .{ .database_id = db.db_id, .serial = root_serial } } },
        }))).serial;
        _ = try tx.createRaw(cs_class, 1, try tx.buildRawPayload(cs_class, &.{
            .{ .name = "status", .value = .{ .text = "Watching" } },
            .{ .name = "myUser", .value = .{ .reference = .{ .database_id = db.db_id, .serial = user_serial } } },
            .{ .name = "myContent", .value = .{ .reference = .{ .database_id = db.db_id, .serial = content_serial } } },
        }));
        const result = try tx.commit();
        try std.testing.expect(result == .committed);
    }
    {
        // Duplicate username under the same root: unique member key.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.createRaw(user_class, 1, try tx.buildRawPayload(user_class, &.{
            .{ .name = "username", .value = .{ .text = "luke" } },
            .{ .name = "root", .value = .{ .reference = .{ .database_id = db.db_id, .serial = root_serial } } },
        }));
        const result = try tx.commit();
        try std.testing.expect(result == .conflict);
        try std.testing.expect(result.conflict.kind == .duplicate_key);
    }
    {
        // Cascade: deleting the User removes its ContentState; the
        // Content survives (root restrict).
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.deleteBySerial(user_serial);
        const result = try tx.commit();
        try std.testing.expect(result == .committed);
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const states = try tx.allInstancesRaw(cs_class, std.testing.allocator);
        defer std.testing.allocator.free(states);
        try std.testing.expectEqual(@as(usize, 0), states.len);
        const contents = try tx.allInstancesRaw(content_class, std.testing.allocator);
        defer std.testing.allocator.free(contents);
        try std.testing.expectEqual(@as(usize, 1), contents.len);
    }
    var report = try db.certify(std.testing.allocator);
    defer report.deinit();
    try std.testing.expect(report.ok());
}
