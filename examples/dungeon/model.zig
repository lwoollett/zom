//! model.zig — the dungeon domain model and shared operations.
//!
//! Class graph:
//!
//!   World (singleton, root "dungeon")
//!     ├── rooms   : DictRef(Room, []const u8)  unique member key = name
//!     ├── players : SetRef(Player)             owned set
//!     └── log     : SeqRef(LogEntry)           owned sequence (frozen entries)
//!
//!   Room
//!     ├── exits : DictRef(Room, []const u8)    unique member key = direction
//!     └── items : SetRef(Item)                 owned set (things lying here)
//!
//!   Door    name (unique member key), open (CONDITION field),
//!           from ?Ref(Room) [cascade owner], to ?Ref(Room) [nullify]
//!
//!   Player  room: ?Ref(Room) [many-to-one], pack: SetRef(Item)
//!   Item    name, damage, defense (dynamic-ish stats as plain props)
//!   LogEntry turn (world turn no), text — frozen at create: immutable history.
//!
//! Showcases: member-key dictionaries as a GRAPH index (exits by
//! direction; unique-key conflicts mean "no such exit" vs "duplicate
//! connection"), CONDITIONAL relationships as locked doors (a closed
//! door holds no member-key slot — `mkGet` cannot see it, unlocking
//! re-indexes it into the dictionary), freeze for an append-only quest
//! log, extent scans for "who is here", set membership moves for
//! take/drop, and deterministic combat that is replayable under request
//! keys (no wall clock).

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;
const SetRef = zom.SetRef;
const DictRef = zom.DictRef;
const SeqRef = zom.SeqRef;

// ---------------------------------------------------------------------------
// Classes
// ---------------------------------------------------------------------------

pub const World = struct {
    pub const zom = .{ .auto_ids = true, .layout_version = 1 };
    title: []const u8 = "the dungeon",
    rooms: ?DictRef(Room, []const u8) = null,
    players: ?SetRef(Player) = null,
    log: ?SeqRef(LogEntry) = null,
    turn: i64 = 0,
};

pub const Room = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .relationships = .{
            .world = .{
                .cardinality = .many_to_one,
                .on_delete = .cascade,
            },
        },
    };
    name: []const u8,
    blurb: []const u8 = "",
    monster_name: []const u8 = "",
    monster_hp: i64 = 0,
    monster_damage: i64 = 0,
    exits: ?DictRef(Room, []const u8) = null,
    items: ?SetRef(Item) = null,
    world: ?Ref(World) = null,
};

pub const Player = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .relationships = .{
            .world = .{
                .cardinality = .many_to_one,
                .on_delete = .cascade,
            },
            .room = .{
                .cardinality = .many_to_one,
                .on_delete = .cascade,
            },
        },
    };
    name: []const u8,
    hp: i64 = 10,
    gold: i64 = 0,
    room: ?Ref(Room) = null,
    pack: ?SetRef(Item) = null,
    world: ?Ref(World) = null,
};

pub const Item = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .relationships = .{
            .room = .{
                .cardinality = .many_to_one,
                .on_delete = .cascade,
            },
        },
    };
    name: []const u8,
    damage: i64 = 0,
    defense: i64 = 0,
    room: ?Ref(Room) = null,
};

pub const LogEntry = struct {
    pub const zom = .{ .auto_ids = true, .layout_version = 1 };
    turn: i64,
    text: []const u8,
};

/// A door between two rooms, seen as a member-key dictionary entry of
/// the room it hangs in (`from.doors` keyed by the door's name). The
/// CONDITION on the `from` relationship is the lock: a CLOSED door
/// (`open = false`) holds no slot in the owning room's door index, so
/// `findDoor` cannot see it — exactly clinic's cancelled-appointment
/// semantics, opposite sign (unlocking CREATES the slot).
pub const Door = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .relationships = .{
            .from = .{
                .cardinality = .many_to_one,
                .on_delete = .cascade,
                // Owner-side index: the hanging room owns a name-keyed
                // dictionary of its doors — but only OPEN ones. Closing
                // (open = false) releases the slot; unlocking takes it.
                .member_key = .{ .field = .name },
                .condition = .{ .field = .open, .equals = true },
            },
            .to = .{
                .cardinality = .many_to_one,
                .on_delete = .cascade,
            },
        },
    };
    name: []const u8,
    /// False = locked (invisible to the owner's door index, impassable).
    open: bool = false,
    /// The room whose door index this entry rides (cascade owner).
    from: ?Ref(Room) = null,
    /// Where the door leads (cascade: deleting a room deletes its doors).
    to: ?Ref(Room) = null,
};

pub fn registerClasses(db: *zom.Database) !void {
    try db.registerClass(World);
    try db.registerClass(Room);
    try db.registerClass(Player);
    try db.registerClass(Item);
    try db.registerClass(LogEntry);
    try db.registerClass(Door);
}

// ---------------------------------------------------------------------------
// World bootstrap
// ---------------------------------------------------------------------------

/// Create the singleton world + its owned collections on first boot.
pub fn ensureWorld(db: *zom.Database) !void {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    if (try tx.getRoot(World, "dungeon")) |_| return;
    const rooms = try tx.createDict(Room, []const u8);
    const players = try tx.createSet(Player);
    const log = try tx.createSeq(LogEntry);
    const world = try tx.create(World, .{
        .rooms = rooms,
        .players = players,
        .log = log,
    });
    try tx.setRoot("dungeon", world);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

/// The world ref inside an open transaction.
pub fn worldRef(tx: anytype) !?Ref(World) {
    return try tx.getRoot(World, "dungeon");
}

// ---------------------------------------------------------------------------
// Views
// ---------------------------------------------------------------------------

pub const RoomView = struct {
    serial: u64,
    name: []const u8,
    blurb: []const u8,
    monster_name: []const u8 = "",
    monster_hp: i64 = 0,
};

pub const ItemView = struct { serial: u64, name: []const u8, damage: i64, defense: i64 };
pub const PlayerView = struct { serial: u64, name: []const u8, hp: i64, gold: i64 };

// ---------------------------------------------------------------------------
// Lookups
// ---------------------------------------------------------------------------

pub fn findRoom(tx: anytype, world: Ref(World), name: []const u8) !?Ref(Room) {
    const rooms = (try tx.get(world, .rooms)) orelse return null;
    return try tx.dictGet(rooms, name);
}

pub fn findPlayer(tx: anytype, world: Ref(World), name: []const u8) !?Ref(Player) {
    const players = (try tx.get(world, .players)) orelse return null;
    var it = try tx.setIter(players);
    while (it.next()) |p| {
        if (std.mem.eql(u8, try tx.get(p.member, .name), name)) return p.member;
    }
    return null;
}

/// Room name of a player's current location ("limbo" if none).
pub fn roomNameOf(tx: anytype, room: ?Ref(Room)) ![]const u8 {
    const r = room orelse return "limbo";
    return try tx.get(r, .name);
}

/// Everyone else standing in the same room (extent scan + compare).
pub fn othersHere(tx: anytype, world: Ref(World), self_ref: Ref(Player), room: Ref(Room)) ![]Ref(Player) {
    var out = try tx.arena().alloc(Ref(Player), 8);
    var n: usize = 0;
    _ = world;
    var it = try tx.allInstances(Player);
    while (it.next()) |e| {
        if (e.member.oid.serial == self_ref.oid.serial) continue;
        const their_room = try tx.get(e.member, .room);
        if (their_room == null) continue;
        if (their_room.?.oid.serial == room.oid.serial) {
            if (n == out.len) {
                const bigger = try tx.arena().alloc(Ref(Player), out.len * 2);
                @memcpy(bigger[0..n], out[0..n]);
                out = bigger;
            }
            out[n] = e.member;
            n += 1;
        }
    }
    return out[0..n];
}

// ---------------------------------------------------------------------------
// Mutations
// ---------------------------------------------------------------------------

pub const MoveError = error{ NoExit, Dead };

/// `go <dir>` — dict seek on the exits graph, then rewrite player.room.
/// Returns the room moved into.
pub fn movePlayer(tx: anytype, player: Ref(Player), dir: []const u8) !Ref(Room) {
    const here = (try tx.get(player, .room)) orelse return error.NoExit;
    const exits = (try tx.get(here, .exits)) orelse return error.NoExit;
    const there = (try tx.dictGet(exits, dir)) orelse return error.NoExit;
    try tx.set(player, .room, there);
    return there;
}

/// `take <item>` — set membership moves between room.items and player.pack.
pub fn takeItem(tx: anytype, player: Ref(Player), needle: []const u8) !?Ref(Item) {
    const here = (try tx.get(player, .room)) orelse return null;
    const items = (try tx.get(here, .items)) orelse return null;
    var it = try tx.setIter(items);
    var found: ?Ref(Item) = null;
    while (it.next()) |e| {
        const nm = try tx.get(e.member, .name);
        if (containsIgnoreCase(nm, needle)) {
            found = e.member;
            break;
        }
    }
    const item = found orelse return null;
    try tx.setRemove(items, item);
    const pack = (try tx.get(player, .pack)) orelse blk: {
        const p = try tx.createSet(Item);
        try tx.set(player, .pack, p);
        break :blk p;
    };
    try tx.setAdd(pack, item);
    try tx.set(item, .room, @as(?Ref(Room), null));
    return item;
}

/// `drop <item>` — the reverse move.
pub fn dropItem(tx: anytype, player: Ref(Player), needle: []const u8) !?Ref(Item) {
    const here = (try tx.get(player, .room)) orelse return null;
    const pack = (try tx.get(player, .pack)) orelse return null;
    var it = try tx.setIter(pack);
    var found: ?Ref(Item) = null;
    while (it.next()) |e| {
        const nm = try tx.get(e.member, .name);
        if (containsIgnoreCase(nm, needle)) {
            found = e.member;
            break;
        }
    }
    const item = found orelse return null;
    try tx.setRemove(pack, item);
    const items = (try tx.get(here, .items)) orelse blk: {
        const s = try tx.createSet(Item);
        try tx.set(here, .items, s);
        break :blk s;
    };
    try tx.setAdd(items, item);
    try tx.set(item, .room, here);
    return item;
}

/// Deterministic damage roll: no RNG — stored stats only, so a fight is
/// replayable under the same request key.
pub fn combatRoll(player_damage: i64, monster_hp: i64, monster_damage: i64, player_hp: i64) struct { monster_dead: bool, player_hp_left: i64 } {
    // One exchange per command: the player hits first (weapon damage),
    // then the monster retaliates if still standing.
    if (monster_hp - player_damage <= 0) return .{ .monster_dead = true, .player_hp_left = player_hp };
    return .{ .monster_dead = false, .player_hp_left = player_hp - monster_damage };
}

/// `fight` — resolves against the room's monster. Returns lines for the UI.
pub fn fight(tx: anytype, player: Ref(Player)) ![]const u8 {
    const php0 = try tx.get(player, .hp);
    if (php0 <= 0) return "you are dead — nothing more can happen to you";
    const here = (try tx.get(player, .room)) orelse return "you are in limbo";
    const mname = try tx.get(here, .monster_name);
    if (mname.len == 0) return "nothing to fight here";
    const mhp = try tx.get(here, .monster_hp);
    const mdmg = try tx.get(here, .monster_damage);

    // Best weapon in the pack (extent scan of one pack — small).
    var best_dmg: i64 = 1; // bare fists
    if (try tx.get(player, .pack)) |pack| {
        var it = try tx.setIter(pack);
        while (it.next()) |e| {
            const d = try tx.get(e.member, .damage);
            if (d > best_dmg) best_dmg = d;
        }
    }
    const php = try tx.get(player, .hp);

    const roll = combatRoll(best_dmg, mhp, mdmg, php);
    const a = tx.arena();
    if (roll.monster_dead) {
        // Loot + gold, monster leaves the room.
        const gold = mhp * 2;
        try tx.set(here, .monster_hp, 0);
        try tx.set(here, .monster_name, "");
        try tx.set(here, .monster_damage, 0);
        const new_gold = (try tx.get(player, .gold)) + gold;
        try tx.set(player, .gold, new_gold);
        return try std.fmt.allocPrint(a, "you strike the {s} for {d} — it falls! +{d} gold", .{ mname, best_dmg, gold });
    }
    try tx.set(here, .monster_hp, mhp - best_dmg);
    try tx.set(player, .hp, roll.player_hp_left);
    if (roll.player_hp_left <= 0) {
        return try std.fmt.allocPrint(a, "the {s} hits you for {d} — YOU DIE", .{ mname, mdmg });
    }
    return try std.fmt.allocPrint(a, "you hit the {s} for {d}; it hits back for {d} (you: {d} hp, it: {d} hp)", .{ mname, best_dmg, mdmg, roll.player_hp_left, mhp - best_dmg });
}

/// Append an immutable entry to the quest log and freeze it.
pub fn logEvent(tx: anytype, world: Ref(World), text: []const u8) !void {
    const log = (try tx.get(world, .log)) orelse return;
    const turn = try tx.get(world, .turn);
    const entry = try tx.create(LogEntry, .{ .turn = turn, .text = text });
    try tx.seqAppend(log, entry);
    try tx.freeze(entry);
}

pub fn advanceTurn(tx: anytype, world: Ref(World)) !i64 {
    const t = (try tx.get(world, .turn)) + 1;
    try tx.set(world, .turn, t);
    return t;
}

// ---------------------------------------------------------------------------
// Doors (conditional member-key slots = the lock)
// ---------------------------------------------------------------------------

/// Hang a door in `from_room`, CLOSED by default. Duplicate names in one
/// room surface as a `duplicate_key` commit conflict (unique member key).
/// Returns the door ref; nothing is committed here.
pub fn hangDoor(tx: anytype, from_room: Ref(Room), to_room: Ref(Room), name: []const u8) !Ref(Door) {
    return try tx.create(Door, .{
        .name = name,
        .open = false,
        .from = from_room,
        .to = to_room,
    });
}

/// The door by name in a room's OPEN-door index. Null means "no such
/// OPEN door" — a locked door and a missing door are indistinguishable
/// through the index (that IS the lock).
pub fn findDoor(tx: anytype, room: Ref(Room), name: []const u8) !?Ref(Door) {
    return try tx.mkGet(room, Door, .from, name);
}

/// Unlock/lock by name. The condition flip is the whole mechanism: the
/// commit re-indexes the member-key row (unlock inserts the slot, lock
/// removes it) and bumps the owner's edge-version token, so a concurrent
/// `go` through a read of the door index conflicts.
pub fn setDoor(tx: anytype, room: Ref(Room), name: []const u8, open: bool) !?Ref(Door) {
    const door = (try findDoor(tx, room, name)) orelse blk: {
        // A locked door is invisible to the index; find it by extent scan.
        var it = try tx.allInstances(Door);
        while (it.next()) |e| {
            const d = e.member;
            const df = try tx.get(d, .from);
            if (df == null or df.?.oid.serial != room.oid.serial) continue;
            if (!std.mem.eql(u8, try tx.get(d, .name), name)) continue;
            break :blk d;
        }
        return null;
    };
    try tx.set(door, .open, open);
    return door;
}

/// `go` through a named door: seek the OPEN-door index, then rewrite
/// player.room. A locked (or missing) door is `error.NoDoor` — no
/// application-side open check exists; the ABSENCE of the index slot is
/// the closed state.
pub fn goThroughDoor(tx: anytype, player: Ref(Player), name: []const u8) !Ref(Room) {
    const here = (try tx.get(player, .room)) orelse return error.NoDoor;
    const door = (try findDoor(tx, here, name)) orelse return error.NoDoor;
    return (try tx.get(door, .to)) orelse error.NoDoor;
}

/// Case-insensitive substring test.
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (haystack[i .. i + needle.len], needle) |ch, n| {
            if (std.ascii.toLower(ch) != std.ascii.toLower(n)) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Wire face (raw ids + remote operations)
//
// The typed ids are comptime-derived under auto_ids: class ids via
// schema.classDefOf(T).class_id, property ids from the same defs, and
// relationship ids via auto_id.hash32 — the same values the authority
// registered, so the raw wire face can name everything without
// redeclaring them.
// ---------------------------------------------------------------------------

const schema = zom.schema;
const auto_id = zom.auto_id;

pub fn wireClassId(comptime T: type) u64 {
    return comptime schema.classDefOf(T).class_id;
}

pub fn wireLayout(comptime T: type) u32 {
    return comptime schema.classDefOf(T).layout_version;
}

/// Comptime property id of T.field (auto_ids-derived, same path as the
/// authority's registration).
pub fn wirePropId(comptime T: type, comptime field: []const u8) u32 {
    const def = comptime schema.classDefOf(T);
    comptime var id: u32 = 0;
    comptime {
        @setEvalBranchQuota(10_000);
        for (def.props) |p| {
            if (std.mem.eql(u8, p.name, field)) id = p.id;
        }
    }
    if (id == 0) @compileError(@typeName(T) ++ " has no property \"" ++ field ++ "\"");
    return id;
}

pub fn wireRelId(comptime T: type, comptime field: []const u8) u32 {
    return comptime auto_id.hash32(@typeName(T) ++ "." ++ field);
}

/// The world's handle over the wire: root serial + owned collection
/// serials, decoded from the World payload (collections are payload
/// properties — their OIDs ride in the payload, serial-only on the wire).
pub const WorldHandle = struct {
    serial: u64,
    rooms: u64,
    players: u64,
    log: u64,
};

pub fn worldHandle(tx: anytype, arena: std.mem.Allocator) !?WorldHandle {
    const root = (try tx.getRoot("dungeon")) orelse return null;
    const r = try tx.read(root.serial);
    const w = try zom.codec.decode(World, r.payload, arena);
    return .{
        .serial = root.serial,
        .rooms = w.rooms.?.oid.serial,
        .players = w.players.?.oid.serial,
        .log = w.log.?.oid.serial,
    };
}

pub const RoomHandle = struct {
    serial: u64,
    name: []const u8,
    blurb: []const u8,
    monster_name: []const u8 = "",
    monster_hp: i64 = 0,
    monster_damage: i64 = 0,
    exits: u64,
    items: u64,
};

pub fn roomBySerial(tx: anytype, arena: std.mem.Allocator, serial: u64) !RoomHandle {
    const r = try tx.read(serial);
    const room = try zom.codec.decode(Room, r.payload, arena);
    return .{
        .serial = serial,
        .name = room.name,
        .blurb = room.blurb,
        .monster_name = room.monster_name,
        .monster_hp = room.monster_hp,
        .monster_damage = room.monster_damage,
        .exits = room.exits.?.oid.serial,
        .items = room.items.?.oid.serial,
    };
}

pub fn roomByName(tx: anytype, arena: std.mem.Allocator, world: WorldHandle, name: []const u8) !?RoomHandle {
    // Text keys are canonical as-is (encodeKey passes them through);
    // max_key_len is enforced by the stage site.
    const serial = (try tx.dictGet(world.rooms, name)) orelse return null;
    return try roomBySerial(tx, arena, serial);
}

// Player payload helpers on the wire. The Player carries hp/gold + the
// room ref + pack set; decode via codec into the typed struct.

pub const PlayerHandle = struct {
    serial: u64,
    name: []const u8,
    hp: i64,
    gold: i64,
    room: ?u64,
    pack: ?u64,
};

pub fn playerBySerial(tx: anytype, arena: std.mem.Allocator, serial: u64) !PlayerHandle {
    const r = try tx.read(serial);
    const p = try zom.codec.decode(Player, r.payload, arena);
    return .{
        .serial = serial,
        .name = p.name,
        .hp = p.hp,
        .gold = p.gold,
        .room = if (p.room) |rr| rr.oid.serial else null,
        .pack = if (p.pack) |pk| pk.oid.serial else null,
    };
}

pub fn playerByName(tx: anytype, arena: std.mem.Allocator, world: WorldHandle, name: []const u8) !?PlayerHandle {
    const members = try tx.setMembers(world.players);
    for (members) |m| {
        const ph = try playerBySerial(tx, arena, m);
        if (std.mem.eql(u8, ph.name, name)) return ph;
    }
    return null;
}

/// Reference property bytes for a ref splice over the wire: 16-byte
/// database id + LE serial (garage's assign pattern; null = .null tag).
fn refBytes(client: *zom.Client, serial: u64) !struct { buf: [24]u8, len: usize, tag: zom.codec.Tag } {
    var buf: [24]u8 = undefined;
    if (serial == 0) return .{ .buf = buf, .len = 0, .tag = .null };
    @memcpy(buf[0..16], client.database_id[0..16]);
    std.mem.writeInt(u64, buf[16..24], serial, .little);
    return .{ .buf = buf, .len = 24, .tag = .reference };
}

pub const JoinOutcome = union(enum) {
    joined: u64, // new player serial
    name_taken: void,
    conflict_exhausted: void,
};

/// `as <name>` over the wire: create the Player payload + setAdd to the
/// world's roster set. Duplicate names are rejected app-side (the set is
/// not keyed); a commit conflict retries.
pub fn joinPlayer(client: *zom.Client, arena: std.mem.Allocator, name: []const u8) !JoinOutcome {
    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        const world = (try worldHandle(tx, arena)) orelse return error.NoWorld;
        if ((try playerByName(tx, arena, world, name)) != null) return .name_taken;

        const payload = blk: {
            const p = Player{
                .name = name,
                .hp = 10,
                .gold = 0,
                .room = null,
                .pack = null,
                .world = Ref(World).fromOid(.{ .database_id = client.database_id, .serial = world.serial }),
            };
            break :blk try encodeW(arena, p);
        };
        const res = try tx.create(wireClassId(Player), wireLayout(Player), payload);
        try tx.setAdd(world.players, res.serial);

        // Spawn at the gatehouse: seek the rooms dict, splice the room ref.
        const gate = (try roomByName(tx, arena, world, "gatehouse")) orelse return error.NoWorld;
        const rb = try refBytes(client, gate.serial);
        const placed = try zom.codec.replaceProperty(
            arena,
            (try tx.read(res.serial)).payload,
            wirePropId(Player, "room"),
            rb.tag,
            rb.buf[0..rb.len],
        );
        try tx.update(res.serial, wireClassId(Player), wireLayout(Player), placed);

        switch (try tx.commit(null)) {
            .committed => return .{ .joined = res.serial },
            .conflict => {},
        }
    }
    return .conflict_exhausted;
}

fn encodeW(arena: std.mem.Allocator, value: Player) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Player, arena, &value, &buf);
    return buf.items;
}

pub const Look = struct {
    room: RoomHandle,
    item_names: []const []const u8,
    player_names: []const []const u8,
    exit_dirs: []const []const u8,
};

/// `look` over the wire: room payload + items set + co-occupants extent
/// scan + exit keys (dictEntries).
pub fn look(client: *zom.Client, arena: std.mem.Allocator, player_serial: u64) !Look {
    const tx = try client.begin(.read_only);
    defer _ = tx.commit(null) catch {};

    const ph = try playerBySerial(tx, arena, player_serial);
    const room = (try roomBySerial(tx, arena, ph.room orelse return error.Limbo));

    var item_names: std.ArrayList([]const u8) = .empty;
    const items = try tx.setMembers(room.items);
    for (items) |m| {
        const r = try tx.read(m);
        const item = try zom.codec.decode(Item, r.payload, arena);
        try item_names.append(arena, item.name);
    }

    var player_names: std.ArrayList([]const u8) = .empty;
    const world = (try worldHandle(tx, arena)).?;
    const players = try tx.setMembers(world.players);
    for (players) |m| {
        if (m == player_serial) continue;
        const ph2 = try playerBySerial(tx, arena, m);
        if (ph2.room != null and ph2.room.? == room.serial) {
            try player_names.append(arena, ph2.name);
        }
    }

    var exit_dirs: std.ArrayList([]const u8) = .empty;
    const entries = try tx.dictEntries(room.exits);
    for (entries) |e| {
        try exit_dirs.append(arena, try arena.dupe(u8, e.key));
    }

    return .{
        .room = room,
        .item_names = item_names.items,
        .player_names = player_names.items,
        .exit_dirs = exit_dirs.items,
    };
}

pub const MoveOutcome = union(enum) {
    moved: u64, // new room serial
    no_exit: void,
    conflict_exhausted: void,
};

/// `go <dir>` over the wire: seek the CURRENT room's exits dict, then
/// splice the new room ref into the Player payload. One dict seek + one
/// read + one update — the graph walk is two wire round-trips.
pub fn movePlayerWire(client: *zom.Client, arena: std.mem.Allocator, player_serial: u64, dir: []const u8) !MoveOutcome {
    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        const ph = try playerBySerial(tx, arena, player_serial);
        const room_serial = ph.room orelse return .no_exit;
        const room = try roomBySerial(tx, arena, room_serial);
        const there = (try tx.dictGet(room.exits, dir)) orelse return .no_exit;

        const rb = try refBytes(client, there);
        const spliced = try zom.codec.replaceProperty(
            arena,
            (try tx.read(player_serial)).payload,
            wirePropId(Player, "room"),
            rb.tag,
            rb.buf[0..rb.len],
        );
        try tx.update(player_serial, wireClassId(Player), wireLayout(Player), spliced);
        try tx.emitEvent("dungeon", try std.fmt.allocPrint(arena, "{{\"player\":{d},\"room\":{d}}}", .{ player_serial, there }));

        switch (try tx.commit(null)) {
            .committed => return .{ .moved = there },
            .conflict => {},
        }
    }
    return .conflict_exhausted;
}

pub const TakeOutcome = union(enum) {
    took: u64, // item serial
    nothing_here: void,
    conflict_exhausted: void,
};

/// `take <item>` over the wire: setRemove from room.items + setAdd to the
/// pack (creating the pack set if absent) + null the item's room ref.
pub fn takeItemWire(client: *zom.Client, arena: std.mem.Allocator, player_serial: u64, needle: []const u8) !TakeOutcome {
    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        const ph = try playerBySerial(tx, arena, player_serial);
        const room_serial = ph.room orelse return .nothing_here;
        const room = try roomBySerial(tx, arena, room_serial);

        // Find a case-insensitive match on the floor.
        var found: ?u64 = null;
        var found_name: []const u8 = "";
        const items = try tx.setMembers(room.items);
        for (items) |m| {
            const r = try tx.read(m);
            const item = try zom.codec.decode(Item, r.payload, arena);
            if (containsIgnoreCase(item.name, needle)) {
                found = m;
                found_name = item.name;
                break;
            }
        }
        const item_serial = found orelse return .nothing_here;

        try tx.setRemove(room.items, item_serial);
        var pack = ph.pack;
        if (pack == null) {
            // Packs are created lazily over the wire (raw createSet) and
            // spliced into the player payload so later reads see it.
            const new_pack = try tx.createSet(wireClassId(Item));
            const rb0 = try refBytes(client, new_pack);
            const with_pack = try zom.codec.replaceProperty(
                arena,
                (try tx.read(player_serial)).payload,
                wirePropId(Player, "pack"),
                rb0.tag,
                rb0.buf[0..rb0.len],
            );
            try tx.update(player_serial, wireClassId(Player), wireLayout(Player), with_pack);
            pack = new_pack;
        }
        try tx.setAdd(pack.?, item_serial);

        // Null the item's room ref (splice .room → .null).
        const rb = try refBytes(client, 0);
        const spliced = try zom.codec.replaceProperty(
            arena,
            (try tx.read(item_serial)).payload,
            wirePropId(Item, "room"),
            rb.tag,
            rb.buf[0..rb.len],
        );
        try tx.update(item_serial, wireClassId(Item), wireLayout(Item), spliced);
        try tx.emitEvent("dungeon", try std.fmt.allocPrint(arena, "{{\"player\":{d},\"took\":\"{s}\"}}", .{ player_serial, found_name }));

        switch (try tx.commit(null)) {
            .committed => return .{ .took = item_serial },
            .conflict => {},
        }
    }
    return .conflict_exhausted;
}

pub const FightOutcome = union(enum) {
    hit: []const u8, // caller prints; arena-owned
    nothing_here: void,
    dead_already: void,
    conflict_exhausted: void,
};

/// `fight` over the wire: the same deterministic exchange as the typed
/// face (player hits with best weapon, monster retaliates if alive) —
/// two payload splices per exchange, replayable under a request key.
pub fn fightWire(client: *zom.Client, arena: std.mem.Allocator, player_serial: u64) !FightOutcome {
    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        const ph = try playerBySerial(tx, arena, player_serial);
        if (ph.hp <= 0) return .dead_already;
        const room_serial = ph.room orelse return .nothing_here;
        const room = try roomBySerial(tx, arena, room_serial);
        if (room.monster_name.len == 0 or room.monster_hp <= 0) return .nothing_here;

        // Best weapon in the pack.
        var best_dmg: i64 = 1;
        if (ph.pack) |pack| {
            const items = try tx.setMembers(pack);
            for (items) |m| {
                const r = try tx.read(m);
                const item = try zom.codec.decode(Item, r.payload, arena);
                if (item.damage > best_dmg) best_dmg = item.damage;
            }
        }

        const a = arena;
        if (room.monster_hp - best_dmg <= 0) {
            // Monster dies: loot gold, clear the monster fields.
            const gold = room.monster_hp * 2;
            const room_payload = (try tx.read(room.serial)).payload;
            var p1 = try zom.codec.replaceProperty(arena, room_payload, wirePropId(Room, "monster_hp"), .int_signed, &zeroI64);
            p1 = try zom.codec.replaceProperty(arena, p1, wirePropId(Room, "monster_name"), .string, &emptyText);
            p1 = try zom.codec.replaceProperty(arena, p1, wirePropId(Room, "monster_damage"), .int_signed, &zeroI64);
            try tx.update(room.serial, wireClassId(Room), wireLayout(Room), p1);

            const p2 = try zom.codec.replaceProperty(arena, (try tx.read(player_serial)).payload, wirePropId(Player, "gold"), .int_signed, &toBytesI64(ph.gold + gold));
            try tx.update(player_serial, wireClassId(Player), wireLayout(Player), p2);

            try tx.emitEvent("dungeon", try std.fmt.allocPrint(arena, "{{\"player\":{d},\"slain\":\"{s}\"}}", .{ player_serial, room.monster_name }));
            switch (try tx.commit(null)) {
                .committed => return .{ .hit = try std.fmt.allocPrint(a, "you strike the {s} for {d} — it falls! +{d} gold", .{ room.monster_name, best_dmg, gold }) },
                .conflict => {},
            }
        } else {
            const new_hp = ph.hp - room.monster_damage;
            const room_payload = (try tx.read(room.serial)).payload;
            const p1 = try zom.codec.replaceProperty(arena, room_payload, wirePropId(Room, "monster_hp"), .int_signed, &toBytesI64(room.monster_hp - best_dmg));
            try tx.update(room.serial, wireClassId(Room), wireLayout(Room), p1);

            const p2 = try zom.codec.replaceProperty(arena, (try tx.read(player_serial)).payload, wirePropId(Player, "hp"), .int_signed, &toBytesI64(new_hp));
            try tx.update(player_serial, wireClassId(Player), wireLayout(Player), p2);

            const msg = if (new_hp <= 0)
                try std.fmt.allocPrint(a, "the {s} hits you for {d} — YOU DIE", .{ room.monster_name, room.monster_damage })
            else
                try std.fmt.allocPrint(a, "you hit the {s} for {d}; it hits back for {d} (you: {d} hp, it: {d} hp)", .{ room.monster_name, best_dmg, room.monster_damage, new_hp, room.monster_hp - best_dmg });
            try tx.emitEvent("dungeon", try std.fmt.allocPrint(arena, "{{\"player\":{d},\"fight\":true}}", .{player_serial}));
            switch (try tx.commit(null)) {
                .committed => return .{ .hit = msg },
                .conflict => {},
            }
        }
    }
    return .conflict_exhausted;
}

/// The wire face of the quest log (protocol v12): append rides
/// `seq_append` — create the LogEntry payload over the wire, append it to
/// the world's log sequence, freeze it — the SAME create/append/freeze
/// shape as the authority-side `logEvent`, in one transaction. The
/// member must exist in the server's snapshot at commit; a concurrent
/// delete conflicts, exactly like the embedded path.
pub fn logEventWire(client: *zom.Client, arena: std.mem.Allocator, turn: i64, text: []const u8) !void {
    const tx = try client.begin(.read_write);
    defer tx.abort() catch {};

    const world = (try worldHandle(tx, arena)) orelse return error.NoWorld;
    const payload = blk: {
        const e = LogEntry{ .turn = turn, .text = text };
        var buf: std.ArrayList(u8) = .empty;
        try zom.codec.encode(LogEntry, arena, &e, &buf);
        break :blk buf.items;
    };
    const res = try tx.create(wireClassId(LogEntry), wireLayout(LogEntry), payload);
    try tx.seqAppend(world.log, res.serial);
    try tx.freeze(res.serial);
    _ = try tx.commit(null);
}

/// Read the quest log over the wire (protocol v12 `seq_entries`): the
/// sequence's final merged member serials in position order, then one
/// batched read for the payloads, decoded into (turn, text) entries.
/// Caller-owned arena allocation.
pub fn readQuestLogWire(client: *zom.Client, arena: std.mem.Allocator) ![]QuestEntryWire {
    const tx = try client.begin(.read_only);
    defer _ = tx.commit(null) catch {};

    const world = (try worldHandle(tx, arena)) orelse return error.NoWorld;
    const members = try tx.seqEntries(world.log);
    const out = try arena.alloc(QuestEntryWire, members.len);
    const batch = try tx.readBatch(members);
    for (members, 0..) |serial, i| {
        const entry = batch[i];
        if (!entry.present or entry.serial != serial) return error.ProtocolMismatch;
        const e = try zom.codec.decode(LogEntry, entry.payload, arena);
        out[i] = .{ .serial = serial, .turn = e.turn, .text = e.text };
    }
    return out;
}

pub const QuestEntryWire = struct {
    serial: u64,
    turn: i64,
    text: []const u8,
};

/// The pager-style wire event stream (durable outbox): mutation-side
/// actions like room moves are `emitEvent`ed in the same transaction as
/// the mutation they describe, consumed per-consumer with
/// readOutbox/ackOutbox. This remains the outbox's legitimate use — the
/// quest LOG itself is a typed sequence read via readQuestLogWire.
pub fn readWireLog(client: *zom.Client, since: ?u64) ![]zom.Client.OutboxEvent {
    return client.readOutbox("dungeon-log", since, 100);
}

fn toBytesI64(v: i64) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, @bitCast(v), .little);
    return b;
}
const zeroI64 = toBytesI64(0);
const emptyText: [0]u8 = .{};

/// Build the starter dungeon (idempotent). Returns room count.
pub fn seedWorld(db: *zom.Database) !usize {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const world = (try tx.getRoot(World, "dungeon")).?;
    const rooms_coll = (try tx.get(world, .rooms)).?;
    if (try tx.dictCount(rooms_coll) > 0) return 0;

    // Rooms: 5-room loop + treasure vault.
    const infos = [_]struct { name: []const u8, blurb: []const u8, monster: []const u8 = "", mhp: i64 = 0, mdmg: i64 = 0 }{
        .{ .name = "gatehouse", .blurb = "cracked portcullis, cold draught" },
        .{ .name = "hall", .blurb = "long table, rotted tapestries", .monster = "goblin", .mhp = 4, .mdmg = 2 },
        .{ .name = "armoury", .blurb = "racks of rusted steel" },
        .{ .name = "shrine", .blurb = "a hooded statue, wax on the floor" },
        .{ .name = "vault", .blurb = "gold dust in every crack", .monster = "ogre", .mhp = 8, .mdmg = 4 },
    };
    var refs: [infos.len]zom.Ref(Room) = undefined;
    for (infos, 0..) |info, i| {
        const exits = try tx.createDict(Room, []const u8);
        const items = try tx.createSet(Item);
        refs[i] = try tx.create(Room, .{
            .name = info.name,
            .blurb = info.blurb,
            .monster_name = info.monster,
            .monster_hp = info.mhp,
            .monster_damage = info.mdmg,
            .exits = exits,
            .items = items,
            .world = world,
        });
        try tx.dictPut(rooms_coll, info.name, refs[i]);
    }
    // The graph: gatehouse↔hall, hall↔armoury, hall↔shrine, armoury↔vault, shrine↔vault.
    const edges = [_]struct { a: usize, dir: []const u8, b: usize }{
        .{ .a = 0, .dir = "north", .b = 1 },
        .{ .a = 1, .dir = "south", .b = 0 },
        .{ .a = 1, .dir = "west", .b = 2 },
        .{ .a = 2, .dir = "east", .b = 1 },
        .{ .a = 1, .dir = "east", .b = 3 },
        .{ .a = 3, .dir = "west", .b = 1 },
        .{ .a = 2, .dir = "north", .b = 4 },
        .{ .a = 4, .dir = "south", .b = 2 },
    };
    for (edges) |e| {
        const exit_coll = (try tx.get(refs[e.a], .exits)).?;
        try tx.dictPut(exit_coll, e.dir, refs[e.b]);
    }
    // Loot: a sword in the armoury, a shield at the shrine.
    const sword = try tx.create(Item, .{ .name = "short sword", .damage = 3, .room = refs[2] });
    const armoury_items = (try tx.get(refs[2], .items)).?;
    try tx.setAdd(armoury_items, sword);
    const shield = try tx.create(Item, .{ .name = "oak shield", .defense = 2, .room = refs[3] });
    const shrine_items = (try tx.get(refs[3], .items)).?;
    try tx.setAdd(shrine_items, shield);
    // A locked door: armoury → vault, findable only once unlocked.
    _ = try hangDoor(&tx, refs[2], refs[4], "vault-door");
    // The hero starts at the gatehouse.
    const hero = try tx.create(Player, .{ .name = "wanderer", .room = refs[0], .world = world });
    const players_coll = (try tx.get(world, .players)).?;
    try tx.setAdd(players_coll, hero);
    try logEvent(&tx, world, "the wanderer arrives at the gatehouse");
    switch (try tx.commit()) {
        .committed => return infos.len,
        .conflict => return error.Conflict,
    }
}

pub const default_wire_port: u16 = 8400;
pub const default_token = [16]u8{ 0xD6, 0xD6, 0xD6, 0xD6, 0xD6, 0xD6, 0xD6, 0xD6, 0xD6, 0xD6, 0xD6, 0xD6, 0xD6, 0xD6, 0xD6, 0xD6 };
