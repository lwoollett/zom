//! Inheritance (spec.md "Inheritance"): single inheritance with stable
//! property identifiers, subclass instances visible through base-typed
//! reads and dictionaries, hierarchy-checked casting, and the class
//! immutability guard (`updateRaw` requires the object's OWN class).
//!
//! The app-facing shape: a subclass declares `.inherits = Parent` in its
//! `zom` decl and REDECLARES inherited fields with the parent's types
//! (Zig has no field inheritance; the redeclaration is validated
//! comptime against the parent chain). Native struct embedding is not
//! the ABI — property ids are (INV-12).

const std = @import("std");
const zom = @import("root.zig");
const Ref = zom.Ref;

const Owner = struct {
    pub const zom = .{
        .class_id = 21101,
        .layout_version = 1,
        .property_ids = .{ .name = 1 },
    };
    name: []const u8,
};

const Animal = struct {
    pub const zom = .{
        .class_id = 21102,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .tag_no = 2, .kennel = 3 },
        .relationships = .{
            .kennel = .{
                .id = 60,
                .cardinality = .one_to_many,
                .on_delete = .nullify,
                .member_key = .{ .field = .tag_no, .unique = true },
            },
        },
    };
    name: []const u8,
    tag_no: i64,
    kennel: ?Ref(Owner) = null,
};

const Dog = struct {
    pub const zom = .{
        .class_id = 21103,
        .inherits = Animal,
        .layout_version = 1,
        .property_ids = .{ .barks = 4 },
    };
    // Inherited fields, redeclared with the parent's types (validated).
    name: []const u8,
    tag_no: i64,
    kennel: ?Ref(Owner) = null,
    // Own addition.
    barks: bool,
};

const Puppy = struct {
    pub const zom = .{
        .class_id = 21104,
        .inherits = Dog,
        .layout_version = 1,
        .property_ids = .{ .cuteness = 5 },
    };
    name: []const u8,
    tag_no: i64,
    kennel: ?Ref(Owner) = null,
    barks: bool,
    cuteness: u64,
};

const Robot = struct {
    pub const zom = .{
        .class_id = 21105,
        .layout_version = 1,
        .property_ids = .{ .serial_no = 1, .friend = 2 },
    };
    serial_no: i64,
    friend: ?Ref(Animal) = null,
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
        try db.registerClass(Owner);
        try db.registerClass(Animal);
        try db.registerClass(Dog);
        try db.registerClass(Puppy);
        try db.registerClass(Robot);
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

test "inheritance: parent must be registered before the subclass" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try zom.Database.open(std.testing.allocator, tdb.path, .{ .event_log = .off });
    defer db.close();
    try db.registerClass(Owner);
    // Dog's parent (Animal) is not yet registered.
    try std.testing.expectError(error.ParentNotRegistered, db.registerClass(Dog));
    // After the parent arrives, the subclass registers cleanly.
    try db.registerClass(Animal);
    try db.registerClass(Dog);
}

test "inheritance: base-typed reads see subclass instances and own fields" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var dog_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const dog = try tx.create(Dog, .{ .name = "Rex", .tag_no = 7, .barks = true });
        dog_oid = dog.oid;

        // Base-typed get: inherited property readable through Ref(Animal).
        const as_animal = dog.upcast(Animal);
        try std.testing.expectEqualStrings("Rex", try tx.get(as_animal, .name));
        try std.testing.expectEqual(@as(i64, 7), try tx.get(as_animal, .tag_no));

        // Own-class get: the full merged property set.
        try std.testing.expectEqual(true, try tx.get(dog, .barks));
        try std.testing.expectEqualStrings("Rex", try tx.get(dog, .name));

        _ = try expectCommitted(try tx.commit());
    }
    {
        // Fresh transaction: same views from committed state.
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const as_animal = Ref(Animal).fromOid(dog_oid);
        try std.testing.expectEqualStrings("Rex", try tx.get(as_animal, .name));
        try std.testing.expectEqual(@as(i64, 7), try tx.get(as_animal, .tag_no));
    }
}

test "inheritance: base-typed set on a subclass preserves subclass properties" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var dog_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const dog = try tx.create(Dog, .{ .name = "Rex", .tag_no = 7, .barks = true });
        dog_oid = dog.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Write an INHERITED property through the base type: the splice
        // path must keep the subclass's own properties (barks).
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const as_animal = Ref(Animal).fromOid(dog_oid);
        try tx.set(as_animal, .name, @as([]const u8, "Prince"));
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const dog = Ref(Dog).fromOid(dog_oid);
        try std.testing.expectEqualStrings("Prince", try tx.get(dog, .name));
        try std.testing.expectEqual(@as(i64, 7), try tx.get(dog, .tag_no));
        try std.testing.expectEqual(true, try tx.get(dog, .barks));
    }
}

test "inheritance: subclass instances join base dictionaries and inverses" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var owner_oid: zom.Oid = undefined;
    var dog_oid: zom.Oid = undefined;
    var puppy_oid: zom.Oid = undefined;
    var plain_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const owner = try tx.create(Owner, .{ .name = "Kennel A" });
        const dog = try tx.create(Dog, .{ .name = "Rex", .tag_no = 7, .barks = true, .kennel = owner.upcast(Owner) });
        const puppy = try tx.create(Puppy, .{ .name = "Bit", .tag_no = 8, .barks = false, .cuteness = 99, .kennel = owner });
        const plain = try tx.create(Animal, .{ .name = "Cat", .tag_no = 9, .kennel = owner });
        owner_oid = owner.oid;
        dog_oid = dog.oid;
        puppy_oid = puppy.oid;
        plain_oid = plain.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        // The member-key dictionary of the BASE relationship spans
        // subclass instances (ids are the declaring ancestor's).
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const owner = Ref(Owner).fromOid(owner_oid);
        try std.testing.expectEqual(@as(u64, 3), try tx.mkCount(owner, Animal, .kennel));
        try std.testing.expectEqual(@as(u64, 3), try tx.inverseCount(owner, Animal, .kennel));

        const got_dog = try tx.mkGet(owner, Animal, .kennel, @as(i64, 7));
        try std.testing.expect(got_dog != null);
        try std.testing.expect(got_dog.?.oid.eql(dog_oid));
        const got_puppy = try tx.mkGet(owner, Animal, .kennel, @as(i64, 8));
        try std.testing.expect(got_puppy != null);
        try std.testing.expect(got_puppy.?.oid.eql(puppy_oid));
        const got_plain = try tx.mkGet(owner, Animal, .kennel, @as(i64, 9));
        try std.testing.expect(got_plain != null);
        try std.testing.expect(got_plain.?.oid.eql(plain_oid));

        // Iteration is keyed, ordered, and includes every subclass.
        var it = try tx.mkIter(owner, Animal, .kennel);
        var tags: [3]i64 = undefined;
        var n: usize = 0;
        while (it.next()) |e| {
            tags[n] = e.key;
            n += 1;
        }
        try std.testing.expectEqualSlices(i64, &.{ 7, 8, 9 }, &tags);
    }
    {
        // Deletion policy on the base relationship governs subclass
        // instances too: nullify clears their inherited reference field.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Owner).fromOid(owner_oid));
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const dog = Ref(Dog).fromOid(dog_oid);
        try std.testing.expect((try tx.get(dog, .kennel)) == null);
        try std.testing.expectEqualStrings("Rex", try tx.get(dog, .name));
        try std.testing.expectEqual(true, try tx.get(dog, .barks));
        // Two-level chain survives the nullify rewrite.
        const puppy = Ref(Puppy).fromOid(puppy_oid);
        try std.testing.expectEqual(@as(u64, 99), try tx.get(puppy, .cuteness));
    }
}

test "inheritance: cast, instanceOf, upcast, and the class-immutability guard" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var dog_oid: zom.Oid = undefined;
    var puppy_oid: zom.Oid = undefined;
    var plain_oid: zom.Oid = undefined;
    var robot_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const dog = try tx.create(Dog, .{ .name = "Rex", .tag_no = 7, .barks = true });
        const puppy = try tx.create(Puppy, .{ .name = "Bit", .tag_no = 8, .barks = false, .cuteness = 99 });
        const plain = try tx.create(Animal, .{ .name = "Cat", .tag_no = 9 });
        dog_oid = dog.oid;
        puppy_oid = puppy.oid;
        plain_oid = plain.oid;

        // Compile-time upcast feeds a base-typed reference field.
        const robot = try tx.create(Robot, .{ .serial_no = 1, .friend = dog.upcast(Animal) });
        robot_oid = robot.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const dog = Ref(Animal).fromOid(dog_oid);
        const puppy = Ref(Animal).fromOid(puppy_oid);
        const plain = Ref(Animal).fromOid(plain_oid);

        // Runtime-checked downcast through the base view.
        const as_dog = try tx.cast(dog, Dog);
        try std.testing.expect(as_dog != null);
        try std.testing.expectEqual(true, try tx.get(as_dog.?, .barks));
        // A Puppy is a Dog (two-level chain) but not vice versa.
        const puppy_as_dog = try tx.cast(puppy, Dog);
        try std.testing.expect(puppy_as_dog != null);
        const dog_as_puppy = try tx.cast(dog, Puppy);
        try std.testing.expect(dog_as_puppy == null);
        // A plain Animal is none of the subclasses.
        try std.testing.expect((try tx.cast(plain, Dog)) == null);

        // instanceOf mirrors cast without the ref.
        try std.testing.expect(try tx.instanceOf(dog, Dog));
        try std.testing.expect(try tx.instanceOf(puppy, Dog));
        try std.testing.expect(!(try tx.instanceOf(plain, Dog)));
        try std.testing.expect(try tx.instanceOf(dog, Animal));

        // The Robot's base-typed friend field resolves to the Dog.
        const robot = Ref(Robot).fromOid(robot_oid);
        const friend = try tx.get(robot, .friend);
        try std.testing.expect(friend != null);
        try std.testing.expect(friend.?.oid.eql(dog_oid));
        // ...and the friend still carries Dog state through the base view.
        try std.testing.expectEqualStrings("Rex", try tx.get(friend.?, .name));
        try std.testing.expect(try tx.instanceOf(friend.?, Dog));
    }
    {
        // Class immutability: a raw update must name the object's OWN
        // class — the base class cannot sneak a class change (spec.md
        // "Inheritance": changing an existing object's class is forbidden).
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var value = Animal{ .name = "Zombie", .tag_no = 7 };
        var buf: std.ArrayList(u8) = .empty;
        try zom.codec.encode(Animal, a, &value, &buf);
        try std.testing.expectError(error.ClassMismatch, tx.updateRaw(
            dog_oid.serial,
            comptime zom.schema.classDefOf(Animal).class_id,
            comptime zom.schema.classDefOf(Animal).layout_version,
            buf.items,
        ));
    }
}
