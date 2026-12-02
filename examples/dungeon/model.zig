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
//!   Player  room: ?Ref(Room) [many-to-one], pack: SetRef(Item)
//!   Item    name, damage, defense (dynamic-ish stats as plain props)
//!   LogEntry turn (world turn no), text — frozen at create: immutable history.
//!
//! Showcases: member-key dictionaries as a GRAPH index (exits by
//! direction; unique-key conflicts mean "no such exit" vs "duplicate
//! connection"), freeze for an append-only quest log, extent scans for
//! "who is here", set membership moves for take/drop, and deterministic
//! combat that is replayable under request keys (no wall clock).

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

pub fn registerClasses(db: *zom.Database) !void {
    try db.registerClass(World);
    try db.registerClass(Room);
    try db.registerClass(Player);
    try db.registerClass(Item);
    try db.registerClass(LogEntry);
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
