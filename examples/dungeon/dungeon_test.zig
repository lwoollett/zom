//! dungeon_test.zig — graph example coverage: member-key dictionaries
//! as the room graph (no-exit / connected / duplicate-edge), take/drop
//! as set-membership moves, deterministic combat + death guard, the
//! frozen quest log (tamper rejection), and restart persistence.

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");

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

    fn open(self: *const TestDb) !*zom.Database {
        const db = try zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
        try model.registerClasses(db);
        try model.ensureWorld(db);
        return db;
    }
};

fn seedFive(db: *zom.Database) !void {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const world = (try tx.getRoot(model.World, "dungeon")).?;
    const rooms = (try tx.get(world, .rooms)).?;

    // gatehouse <-> hall(goblin) <-> armoury, hall -> shrine(shield)
    const gh = try mkRoom(&tx, world, rooms, "gatehouse");
    const hall = try mkRoom(&tx, world, rooms, "hall");
    const arm = try mkRoom(&tx, world, rooms, "armoury");
    const shrine = try mkRoom(&tx, world, rooms, "shrine");
    _ = try tx.dictPut((try tx.get(gh, .exits)).?, "north", hall);
    _ = try tx.dictPut((try tx.get(hall, .exits)).?, "south", gh);
    _ = try tx.dictPut((try tx.get(hall, .exits)).?, "west", arm);
    _ = try tx.dictPut((try tx.get(arm, .exits)).?, "east", hall);
    _ = try tx.dictPut((try tx.get(hall, .exits)).?, "east", shrine);
    try tx.set(hall, .monster_name, "goblin");
    try tx.set(hall, .monster_hp, 12);
    try tx.set(hall, .monster_damage, 2);
    const sword = try tx.create(model.Item, .{ .name = "short sword", .damage = 3, .room = arm });
    try tx.setAdd((try tx.get(arm, .items)).?, sword);
    const shield = try tx.create(model.Item, .{ .name = "oak shield", .defense = 2, .room = shrine });
    try tx.setAdd((try tx.get(shrine, .items)).?, shield);

    const hero = try tx.create(model.Player, .{ .name = "wanderer", .room = gh, .world = world });
    try tx.setAdd((try tx.get(world, .players)).?, hero);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

fn mkRoom(tx: anytype, world: zom.Ref(model.World), rooms: anytype, name: []const u8) !zom.Ref(model.Room) {
    const exits = try tx.createDict(model.Room, []const u8);
    const items = try tx.createSet(model.Item);
    const room = try tx.create(model.Room, .{
        .name = name,
        .exits = exits,
        .items = items,
        .world = world,
    });
    try tx.dictPut(rooms, name, room);
    return room;
}

test "bootstrap is idempotent" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    const world = (try tx.getRoot(model.World, "dungeon")).?;
    const rooms = (try tx.get(world, .rooms)).?;
    try std.testing.expectEqual(@as(u64, 0), try tx.dictCount(rooms));
}

test "the exits graph: seek, no-exit, duplicate edge conflicts" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    try seedFive(db);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const world = (try tx.getRoot(model.World, "dungeon")).?;
    const hero = (try model.findPlayer(&tx, world, "wanderer")).?;

    // gatehouse -> north = hall
    const there = try model.movePlayer(&tx, hero, "north");
    try std.testing.expectEqualStrings("hall", try tx.get(there, .name));
    // hall -> down: no such exit
    try std.testing.expectError(error.NoExit, model.movePlayer(&tx, hero, "down"));
    // INSERT-ONLY exits: a put of a live direction held by a DIFFERENT
    // room conflicts (duplicate edge = DuplicateKey); re-adding the
    // SAME room is an idempotent no-op.
    const rooms = (try tx.get(world, .rooms)).?;
    const hall = (try tx.dictGet(rooms, "hall")).?;
    const hall_exits = (try tx.get(hall, .exits)).?;
    try std.testing.expectEqual(@as(u64, 3), try tx.dictCount(hall_exits));
    const gh2 = try mkRoom(&tx, world, rooms, "gatehouse2");
    try std.testing.expectError(error.DuplicateKey, tx.dictPut(hall_exits, "south", gh2));
    try std.testing.expectEqual(@as(u64, 3), try tx.dictCount(hall_exits));
    const back = (try tx.dictGet(hall_exits, "south")).?;
    const gatehouse = (try tx.dictGet(rooms, "gatehouse")).?;
    try std.testing.expectEqual(gatehouse.oid.serial, back.oid.serial); // still the gatehouse
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

test "take/drop are set-membership moves between floor and pack" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    try seedFive(db);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const world = (try tx.getRoot(model.World, "dungeon")).?;
    const hero = (try model.findPlayer(&tx, world, "wanderer")).?;

    // walk to the armoury and take the sword
    _ = try model.movePlayer(&tx, hero, "north");
    _ = try model.movePlayer(&tx, hero, "west");
    const hero_room = try tx.get(hero, .room);
    const sword = (try model.takeItem(&tx, hero, "sword")).?;
    try std.testing.expectEqualStrings("short sword", try tx.get(sword, .name));
    // it is in the pack now (defence: set membership)
    const pack = (try tx.get(hero, .pack)).?;
    try std.testing.expect(try tx.setContains(pack, sword));
    // dropping puts it back on the FLOOR of the current room
    const dropped = (try model.dropItem(&tx, hero, "sword")).?;
    const floor = (try tx.get(dropped, .room)).?;
    try std.testing.expectEqual(hero_room.?.oid.serial, floor.oid.serial);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

test "combat is deterministic; death freezes the hero out" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    try seedFive(db);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const world = (try tx.getRoot(model.World, "dungeon")).?;
    const hero = (try model.findPlayer(&tx, world, "wanderer")).?;

    _ = try model.movePlayer(&tx, hero, "north"); // hall: goblin 2hp/2dmg
    // bare fists: 1 damage. Fight 1: goblin 2->1, hero 10->8.
    const m1 = try model.fight(&tx, hero);
    try std.testing.expect(std.mem.indexOf(u8, m1, "you hit the goblin for 1") != null);
    try std.testing.expectEqual(@as(i64, 8), try tx.get(hero, .hp));
    // Determinism: monster_hp and hero hp are pure functions of stored stats.
    const hall = (try tx.get(hero, .room)).?;
    try std.testing.expectEqual(@as(i64, 11), try tx.get(hall, .monster_hp));

    // Drive the hero dead: 4 more fights (2 dmg each from 8 hp) end at 0 hp.
    var i: usize = 0;
    while (i < 4) : (i += 1) _ = try model.fight(&tx, hero);
    try std.testing.expectEqual(@as(i64, 0), try tx.get(hero, .hp));
    // Dead heroes can't fight on.
    const after_death = try model.fight(&tx, hero);
    try std.testing.expect(std.mem.indexOf(u8, after_death, "dead") != null);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

test "the quest log is frozen: entries reject mutation" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    try seedFive(db);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const world = (try tx.getRoot(model.World, "dungeon")).?;
    _ = try model.advanceTurn(&tx, world);
    try model.logEvent(&tx, world, "something happened");

    const log = (try tx.get(world, .log)).?;
    var it = try tx.seqIter(log);
    const entry = (it.next() orelse return error.EmptyLog).member;
    try std.testing.expectEqual(@as(i64, 1), try tx.get(entry, .turn));
    // Frozen at create: a mutation must be rejected.
    try std.testing.expectError(error.ImmutableViolation, tx.set(entry, .text, "tampered"));
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

test "restart durability: rooms and hero survive a close/open" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    {
        const db = try tdb.open();
        defer db.close();
        try seedFive(db);
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const world = (try tx.getRoot(model.World, "dungeon")).?;
        const rooms = (try tx.get(world, .rooms)).?;
        try std.testing.expectEqual(@as(u64, 4), try tx.dictCount(rooms));
        const hero = (try model.findPlayer(&tx, world, "wanderer")).?;
        const room = (try tx.get(hero, .room)).?;
        try std.testing.expectEqualStrings("gatehouse", try tx.get(room, .name));
    }
}

// ---------------------------------------------------------------------------
// Doors: conditional member-key slots as locks
// ---------------------------------------------------------------------------

fn seedDoors(db: *zom.Database) !struct { gh: zom.Ref(model.Room), hall: zom.Ref(model.Room), arm: zom.Ref(model.Room), vault: zom.Ref(model.Room), hero: zom.Ref(model.Player) } {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const world = (try tx.getRoot(model.World, "dungeon")).?;
    const rooms = (try tx.get(world, .rooms)).?;
    const gh = try mkRoom(&tx, world, rooms, "gatehouse");
    const hall = try mkRoom(&tx, world, rooms, "hall");
    const arm = try mkRoom(&tx, world, rooms, "armoury");
    const vault = try mkRoom(&tx, world, rooms, "vault");
    _ = try tx.dictPut((try tx.get(gh, .exits)).?, "north", hall);
    _ = try tx.dictPut((try tx.get(arm, .exits)).?, "north", vault);
    _ = try model.hangDoor(&tx, arm, vault, "vault-door"); // closed
    const hero = try tx.create(model.Player, .{ .name = "wanderer", .room = gh, .world = world });
    try tx.setAdd((try tx.get(world, .players)).?, hero);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
    return .{ .gh = gh, .hall = hall, .arm = arm, .vault = vault, .hero = hero };
}

test "locked doors: closed = invisible to the index, unlock re-indexes in" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    const fixture = try seedDoors(db);

    var session = db.session();
    defer session.deinit();

    // 1. Locked: the index cannot see the door; passing through fails.
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqual(@as(usize, 1), (try tx.allInstancesCount(model.Door)));
        try std.testing.expectEqual(@as(u64, 0), try tx.mkCount(fixture.arm, model.Door, .from));
        try std.testing.expect((try model.findDoor(&tx, fixture.arm, "vault-door")) == null);
        try std.testing.expectError(error.NoDoor, model.goThroughDoor(&tx, fixture.hero, "vault-door"));
        _ = try tx.commit();
    }

    // 2. Unlock in one transaction: the condition flip INSERTS the slot.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const door = (try model.setDoor(&tx, fixture.arm, "vault-door", true)).?;
        try std.testing.expectEqual(true, try tx.get(door, .open));
        // Read-your-writes: the staged final state already shows the slot.
        try std.testing.expect((try model.findDoor(&tx, fixture.arm, "vault-door")) != null);
        try std.testing.expectEqual(@as(u64, 1), try tx.mkCount(fixture.arm, model.Door, .from));
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.Conflict,
        }
    }

    // 3. After the commit the slot is durable; pass through works (the
    //    hero must first be IN the hanging room).
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try std.testing.expectEqual(@as(u64, 1), try tx.mkCount(fixture.arm, model.Door, .from));
        try tx.set(fixture.hero, .room, fixture.arm);
        const there = try model.goThroughDoor(&tx, fixture.hero, "vault-door");
        try std.testing.expectEqual(fixture.vault.oid.serial, there.oid.serial);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.Conflict,
        }
    }

    // 4. Relock: the slot is REMOVED (no resurrect).
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try model.setDoor(&tx, fixture.arm, "vault-door", false);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.Conflict,
        }
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqual(@as(u64, 0), try tx.mkCount(fixture.arm, model.Door, .from));
        try std.testing.expect((try model.findDoor(&tx, fixture.arm, "vault-door")) == null);
        _ = try tx.commit();
    }
}

test "restart durability: an unlocked door survives reopen with its slot intact" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    {
        const db = try tdb.open();
        defer db.close();
        const fixture = try seedDoors(db);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try model.setDoor(&tx, fixture.arm, "vault-door", true);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.Conflict,
        }
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const world = (try tx.getRoot(model.World, "dungeon")).?;
        const rooms = (try tx.get(world, .rooms)).?;
        const arm = (try tx.dictGet(rooms, "armoury")).?;
        // The rebuild path re-derives the index from payloads + conditions:
        // the open door keeps its slot after the restart.
        try std.testing.expectEqual(@as(u64, 1), try tx.mkCount(arm, model.Door, .from));
        try std.testing.expect((try model.findDoor(&tx, arm, "vault-door")) != null);
        // Pass-through works once the hero has walked to the armoury.
        const hero = (try model.findPlayer(&tx, world, "wanderer")).?;
        try tx.set(hero, .room, arm); // staged move: read-your-writes seek
        const there = try model.goThroughDoor(&tx, hero, "vault-door");
        try std.testing.expectEqualStrings("vault", try tx.get(there, .name));
        _ = try tx.commit();
    }
}
