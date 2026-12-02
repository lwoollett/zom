//! dungeon — a tiny multiplayer dungeon crawler on the zom runtime.
//!
//! The graph example: member-key dictionaries index the room graph
//! (`go north` is one dict seek), sets move items between hands and
//! floors, the quest log is a sequence of FROZEN entries (immutable
//! history), and combat is deterministic — no RNG, no wall clock — so
//! every command is replayable under a request key.
//!
//! Run `zig build run-dungeon -- --seed` and type `help`.

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const model = @import("model.zig");

const c = struct {
    pub const read = @extern(*const fn (c_int, ?*anyopaque, usize) callconv(.c) isize, .{ .name = "read" });
};

const ansi = struct {
    const dim = "\x1b[2m";
    const bold = "\x1b[1m";
    const reset = "\x1b[0m";
    const accent = "\x1b[38;5;80m";
    const red = "\x1b[38;5;203m";
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena: std.mem.Allocator = init.arena.allocator();

    var db_path: []const u8 = "";
    var do_seed = false;
    {
        var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
        defer it.deinit();
        _ = it.next(); // argv[0]
        while (it.next()) |a| {
            if (std.mem.eql(u8, a, "--db")) {
                if (it.next()) |p| db_path = p;
            } else if (std.mem.eql(u8, a, "--seed")) {
                do_seed = true;
            }
        }
    }
    const path = if (db_path.len > 0)
        try std.fmt.allocPrintSentinel(arena, "{s}", .{db_path}, 0)
    else
        try std.fmt.allocPrintSentinel(arena, "{s}/.dungeon.db", .{homeDir(arena) catch "/tmp"}, 0);

    const db = try zom.Database.open(std.heap.page_allocator, path, .{});
    defer db.close();
    try model.registerClasses(db);
    try model.ensureWorld(db);

    var stdout_buffer: [8192]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;

    try printMasthead(out);
    if (do_seed) {
        const n = try seedWorld(db);
        try out.print("  seeded {d} room(s){s}\n", .{ n, ansi.reset });
    }

    var line_buf: [1024]u8 = undefined;
    while (true) {
        try out.print("\ndungeon> ", .{});
        try out.flush();
        const line = readLine(&line_buf) orelse break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (eq(trimmed, "quit") or eq(trimmed, "q")) return;
        dispatch(out, arena, db, trimmed) catch |e| try out.print("error: {s}\n", .{@errorName(e)});
        try out.flush();
    }
}

fn printMasthead(out: anytype) !void {
    try out.print(
        "{s}══════════════════════════════════════════════\n" ++
            "DUNGEON · a graph of rooms on zom{s}\n" ++
            "══════════════════════════════════════════════{s}\n" ++
            "  type 'help' for commands\n",
        .{ ansi.bold, ansi.reset, ansi.reset },
    );
}

fn printHelp(out: anytype) !void {
    try out.print(
        \\world:
        \\  seed                     build the starter dungeon (idempotent)
        \\  map                      all rooms + exit counts
        \\  here                     describe the room you stand in
        \\character:
        \\  as <name>                switch who you are playing
        \\  stats                    your hp/gold/pack
        \\  go <dir>                 move (dict seek on the exits graph)
        \\  take <item>              floor → pack (set membership move)
        \\  drop <item>              pack → floor
        \\  inv                      what you carry
        \\  fight                    one exchange with the room's monster
        \\doors:
        \\  door                     open doors of the current room
        \\  unlock <name>            unlock (the door re-enters the index)
        \\  lock <name>              lock (the door leaves the index)
        \\  go-door <name>           pass through an open door
        \\world state:
        \\  log                      the frozen quest log (immutable)
        \\  quit
        \\
    , .{});
}

// ---------------------------------------------------------------------------
// Seeding
// ---------------------------------------------------------------------------

/// Build the starter dungeon (idempotent). Returns room count.
pub fn seedWorld(db: *zom.Database) !usize {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const world = (try tx.getRoot(model.World, "dungeon")).?;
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
    var refs: [infos.len]zom.Ref(model.Room) = undefined;
    for (infos, 0..) |info, i| {
        const exits = try tx.createDict(model.Room, []const u8);
        const items = try tx.createSet(model.Item);
        refs[i] = try tx.create(model.Room, .{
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
        .{ .a = 3, .dir = "north", .b = 4 },
        .{ .a = 4, .dir = "south", .b = 3 },
    };
    for (edges) |e| {
        const exit_coll = (try tx.get(refs[e.a], .exits)).?;
        try tx.dictPut(exit_coll, e.dir, refs[e.b]);
    }
    // Loot: a sword in the armoury, a shield at the shrine.
    const sword = try tx.create(model.Item, .{ .name = "short sword", .damage = 3, .room = refs[2] });
    const armoury_items = (try tx.get(refs[2], .items)).?;
    try tx.setAdd(armoury_items, sword);
    const shield = try tx.create(model.Item, .{ .name = "oak shield", .defense = 2, .room = refs[3] });
    const shrine_items = (try tx.get(refs[3], .items)).?;
    try tx.setAdd(shrine_items, shield);
    // A locked door: armoury → vault, findable only once unlocked.
    _ = try model.hangDoor(&tx, refs[2], refs[4], "vault-door");
    // The hero starts at the gatehouse.
    const hero = try tx.create(model.Player, .{ .name = "wanderer", .room = refs[0], .world = world });
    const players_coll = (try tx.get(world, .players)).?;
    try tx.setAdd(players_coll, hero);
    try model.logEvent(&tx, world, "the wanderer arrives at the gatehouse");
    switch (try tx.commit()) {
        .committed => return infos.len,
        .conflict => return error.Conflict,
    }
}

// ---------------------------------------------------------------------------
// Dispatch
// ---------------------------------------------------------------------------

fn dispatch(out: anytype, arena: std.mem.Allocator, db: *zom.Database, line: []const u8) !void {
    _ = arena;
    var it = std.mem.tokenizeAny(u8, line, " ");
    const cmd = it.next() orelse return;
    const arg = it.rest();

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const world = (try tx.getRoot(model.World, "dungeon")).?;

    if (eq(cmd, "help")) {
        try printHelp(out);
    } else if (eq(cmd, "seed")) {
        const n = try seedWorld(db);
        try out.print("seeded {d} room(s)\n", .{n});
    } else if (eq(cmd, "map")) {
        const rooms_coll = (try tx.get(world, .rooms)).?;
        var dit = try tx.dictIter(rooms_coll);
        while (dit.next()) |e| {
            const exits = (try tx.get(e.member, .exits)).?;
            const n = try tx.dictCount(exits);
            const mhp = try tx.get(e.member, .monster_hp);
            const tag: []const u8 = if (mhp > 0) ansi.red ++ " ☠" ++ ansi.reset else "";
            try out.print("  {s}{s}{s} — {d} exit(s){s}\n", .{ ansi.bold, e.key, ansi.reset, n, tag });
        }
    } else if (eq(cmd, "as")) {
        const player = (try model.findPlayer(&tx, world, trimArg(arg))) orelse
            return out.print("no such player (try: wanderer)\n", .{});
        const room = try tx.get(player, .room);
        try out.print("now playing as {s} (in {s})\n", .{ try tx.get(player, .name), try model.roomNameOf(&tx, room) });
    } else {
        // Everything below needs a current player; default to the first one.
        const players_coll = (try tx.get(world, .players)).?;
        var pit = try tx.setIter(players_coll);
        const player = (pit.next() orelse return out.print("no players exist (seed first)\n", .{})).member;
        _ = it.reset();
        var it2 = std.mem.tokenizeAny(u8, line, " ");
        const cmd2 = it2.next() orelse return;
        const arg2 = it2.rest();

        if (eq(cmd2, "stats")) {
            try out.print("  {s}: {d} hp, {d} gold\n", .{ try tx.get(player, .name), try tx.get(player, .hp), try tx.get(player, .gold) });
        } else if (eq(cmd2, "here")) {
            try describeRoom(out, &tx, player);
        } else if (eq(cmd2, "go")) {
            const before = try tx.get(player, .room);
            const there = model.movePlayer(&tx, player, trimArg(arg2)) catch |e| switch (e) {
                error.NoExit => return out.print("no exit '{s}'\n", .{trimArg(arg2)}),
                else => return e,
            };
            _ = before;
            const turn = try model.advanceTurn(&tx, world);
            try model.logEvent(&tx, world, "moved");
            try out.print("→ {s} (turn {d})\n", .{ try tx.get(there, .name), turn });
            try describeRoom(out, &tx, player);
        } else if (eq(cmd2, "take")) {
            const item = (try model.takeItem(&tx, player, trimArg(arg2))) orelse
                return out.print("nothing like that here\n", .{});
            try out.print("took the {s}\n", .{try tx.get(item, .name)});
        } else if (eq(cmd2, "drop")) {
            const item = (try model.dropItem(&tx, player, trimArg(arg2))) orelse
                return out.print("you carry nothing like that\n", .{});
            try out.print("dropped the {s}\n", .{try tx.get(item, .name)});
        } else if (eq(cmd2, "inv")) {
            if (try tx.get(player, .pack)) |pack| {
                var sit = try tx.setIter(pack);
                var any = false;
                while (sit.next()) |e| {
                    try out.print("  {s} (atk +{d}, def +{d})\n", .{
                        try tx.get(e.member, .name),
                        try tx.get(e.member, .damage),
                        try tx.get(e.member, .defense),
                    });
                    any = true;
                }
                if (!any) try out.print("  (empty)\n", .{});
            } else try out.print("  (empty)\n", .{});
        } else if (eq(cmd2, "fight")) {
            const msg = try model.fight(&tx, player);
            const turn = try model.advanceTurn(&tx, world);
            try model.logEvent(&tx, world, "fight");
            try out.print("{s} (turn {d})\n", .{ msg, turn });
        } else if (eq(cmd2, "door")) {
            // every door hanging here, with its state (open doors are the
            // index-visible ones; locked ones are invisible to go-door).
            const here = (try tx.get(player, .room)) orelse return out.print("you are nowhere\n", .{});
            var found = false;
            var it3 = try tx.allInstances(model.Door);
            while (it3.next()) |e| {
                const df = try tx.get(e.member, .from);
                if (df == null or df.?.oid.serial != here.oid.serial) continue;
                const to = try tx.get(e.member, .to);
                const open = try tx.get(e.member, .open);
                const tag: []const u8 = if (open) "open" else ansi.red ++ "LOCKED" ++ ansi.reset;
                try out.print("  {s} → {s} [{s}]\n", .{ try tx.get(e.member, .name), try model.roomNameOf(&tx, to), tag });
                found = true;
            }
            if (!found) try out.print("  (no doors here)\n", .{});
        } else if (eq(cmd2, "unlock") or eq(cmd2, "lock")) {
            const here = (try tx.get(player, .room)) orelse return out.print("you are nowhere\n", .{});
            const open = eq(cmd2, "unlock");
            const door = (try model.setDoor(&tx, here, trimArg(arg2), open)) orelse
                return out.print("no door '{s}' here\n", .{trimArg(arg2)});
            const turn = try model.advanceTurn(&tx, world);
            try model.logEvent(&tx, world, if (open) "unlocked a door" else "locked a door");
            try out.print("{s} the {s} (turn {d})\n", .{ if (open) "unlocked" else "locked", try tx.get(door, .name), turn });
        } else if (eq(cmd2, "go-door")) {
            // Move through a named OPEN door: the index seek IS the lock
            // check (a locked door holds no slot — error.NoDoor).
            const there = model.goThroughDoor(&tx, player, trimArg(arg2)) catch |e| switch (e) {
                error.NoDoor => return out.print("no open door '{s}' here\n", .{trimArg(arg2)}),
                else => return e,
            };
            try tx.set(player, .room, there);
            const turn = try model.advanceTurn(&tx, world);
            try model.logEvent(&tx, world, "went through a door");
            try out.print("→ {s} (turn {d})\n", .{ try tx.get(there, .name), turn });
            try describeRoom(out, &tx, player);
        } else if (eq(cmd2, "log")) {
            const log = (try tx.get(world, .log)).?;
            var lit = try tx.seqIter(log);
            while (lit.next()) |e| {
                const entry = e.member;
                try out.print("  [{d}] {s}\n", .{ try tx.get(entry, .turn), try tx.get(entry, .text) });
            }
        } else {
            try out.print("unknown command '{s}' (try: help)\n", .{cmd2});
        }
    }

    switch (try tx.commit()) {
        .committed => {},
        .conflict => try out.print("conflict — retry\n", .{}),
    }
}

fn describeRoom(out: anytype, tx: anytype, player: anytype) !void {
    const room = (try tx.get(player, .room)) orelse return try out.print("you are nowhere\n", .{});
    try out.print("{s}{s}{s} — {s}\n", .{ ansi.bold, try tx.get(room, .name), ansi.reset, try tx.get(room, .blurb) });
    const mname = try tx.get(room, .monster_name);
    const mhp = try tx.get(room, .monster_hp);
    if (mname.len > 0 and mhp > 0) {
        try out.print("  {s}☠ {s} ({d} hp){s}\n", .{ ansi.red, mname, mhp, ansi.reset });
    }
    if (try tx.get(room, .items)) |items| {
        var iit = try tx.setIter(items);
        while (iit.next()) |e| {
            try out.print("  · {s} lies here\n", .{try tx.get(e.member, .name)});
        }
    }
    if (try tx.get(room, .exits)) |exits| {
        var eit = try tx.dictIter(exits);
        try out.print("  exits:", .{});
        while (eit.next()) |e| try out.print(" {s}", .{e.key});
        try out.print("\n", .{});
    }
}

fn trimArg(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t");
}

fn homeDir(alloc: std.mem.Allocator) ![]const u8 {
    const home = std.c.getenv("HOME");
    if (home) |h| return std.mem.sliceTo(h, 0);
    return try alloc.dupe(u8, "/tmp");
}

fn readLine(buf: []u8) ?[]const u8 {
    var len: usize = 0;
    while (len < buf.len) {
        var byte: [1]u8 = undefined;
        const n = c.read(0, &byte, 1);
        if (n <= 0) return if (len > 0) buf[0..len] else null;
        if (byte[0] == '\n') return buf[0..len];
        buf[len] = byte[0];
        len += 1;
    }
    return buf[0..len];
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
