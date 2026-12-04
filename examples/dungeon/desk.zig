//! desk.zig — the dungeon console (remote client).
//!
//! Everything through RemoteTxn raw ops: join (create + setAdd), look
//! (dictEntries/setMembers/extent), go (dict seek + ref splice), take
//! (set moves + collection create), fight (payload splices), the quest
//! log (protocol v12 seq ops), the pager stream (durable outbox), and a
//! live change tail (subscribe/poll).
//!
//! Run:  zom-dungeon desk [--host 127.0.0.1] [--port 8400] [--token HEX32]
//!                       [--as NAME] [--exec "commands;…"]

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const model = @import("model.zig");
const serve = @import("serve.zig");

const ansi = struct {
    const bold = "\x1b[1m";
    const reset = "\x1b[0m";
    const red = "\x1b[38;5;203m";
    const dim = "\x1b[2m";
};

const c = struct {
    pub const read = @extern(*const fn (c_int, ?*anyopaque, usize) callconv(.c) isize, .{ .name = "read" });
};

const Desk = struct {
    client: *zom.Client,
    arena: std.mem.Allocator,
    out: *Io.Writer,
    player_serial: u64 = 0,
    player_name: []const u8 = "",
    watch_id: u64 = 0,
};

pub fn run(io: Io, arena: std.mem.Allocator, args: []const []const u8) !void {
    var host: []const u8 = "127.0.0.1";
    var port: u16 = model.default_wire_port;
    var token = model.default_token;
    var exec: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--host") and i + 1 < args.len) {
            i += 1;
            host = args[i];
        } else if (std.mem.eql(u8, a, "--port") and i + 1 < args.len) {
            i += 1;
            port = std.fmt.parseInt(u16, args[i], 10) catch return error.BadFlag;
        } else if (std.mem.eql(u8, a, "--token") and i + 1 < args.len) {
            i += 1;
            token = serve.parseToken(args[i]) orelse return error.BadFlag;
        } else if (std.mem.eql(u8, a, "--exec") and i + 1 < args.len) {
            i += 1;
            exec = args[i];
        } else return error.BadFlag;
    }

    const client = zom.Client.connect(std.heap.page_allocator, host, port, token) catch {
        std.debug.print("cannot connect to the dungeon authority at {s}:{d} — is it serving? (zom-dungeon serve)\n", .{ host, port });
        return;
    };
    defer client.close();

    var stdout_buffer: [8192]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;

    var desk = Desk{ .client = client, .arena = arena, .out = out };
    desk.watch_id = try client.subscribeChanges();

    try out.print(
        "{s}══════════════════════════════════════════════\n" ++
            "DUNGEON · remote wire face{s}\n" ++
            "══════════════════════════════════════════════{s}\n" ++
            "  authority: {s}:{d}   (type 'help')\n",
        .{ ansi.bold, ansi.reset, ansi.reset, host, port },
    );

    if (exec) |script| {
        var it = std.mem.splitScalar(u8, script, ';');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " ");
            if (line.len == 0) continue;
            try dispatch(&desk, line);
        }
        try out.flush();
        return;
    }

    var line_buf: [1024]u8 = undefined;
    while (true) {
        try out.print("\ndungeon({s})> ", .{desk.player_name});
        try out.flush();
        const line = readLine(&line_buf) orelse break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (eq(trimmed, "quit") or eq(trimmed, "q")) return;
        dispatch(&desk, trimmed) catch |e| try out.print("error: {s}\n", .{@errorName(e)});
        try out.flush();
    }
}

fn dispatch(d: *Desk, line: []const u8) !void {
    const out = d.out;
    var it = std.mem.tokenizeAny(u8, line, " ");
    const cmd = it.next() orelse return;

    if (eq(cmd, "help")) {
        try out.print(
            \\join <name>              create your hero over the wire
            \\look                     the room: contents, exits, co-occupants
            \\go <dir>                 graph walk: exits dictGet + ref splice
            \\take <item>              floor → pack (set moves + pack create)
            \\inv                      your pack
            \\stats                    hp/gold
            \\fight                    one exchange (deterministic splices)
            \\events                   tail the pager stream (durable outbox)
            \\log                      the frozen quest log (seq_entries)
            \\changes                  poll the change stream
            \\quit
            \\
        , .{});
    } else if (eq(cmd, "join")) {
        const name = it.rest();
        if (name.len == 0) return out.print("usage: join <name>\n", .{});
        const outcome = try model.joinPlayer(d.client, d.arena, name);
        switch (outcome) {
            .joined => |serial| {
                d.player_serial = serial;
                d.player_name = try d.arena.dupe(u8, name);
                try out.print("  you are {s} (serial {d})\n", .{ name, serial });
                try doLook(d);
            },
            .name_taken => try out.print("  that name is already adventuring\n", .{}),
            .conflict_exhausted => try out.print("  the dungeon is busy — try again\n", .{}),
        }
    } else if (eq(cmd, "look")) {
        if (d.player_serial == 0) return out.print("join first\n", .{});
        try doLook(d);
    } else if (eq(cmd, "go")) {
        if (d.player_serial == 0) return out.print("join first\n", .{});
        const dir = it.rest();
        const outcome = try model.movePlayerWire(d.client, d.arena, d.player_serial, dir);
        switch (outcome) {
            .moved => {
                try model.logEventWire(d.client, d.arena, 0, "moved");
                try doLook(d);
            },
            .no_exit => try out.print("  no exit '{s}'\n", .{dir}),
            .conflict_exhausted => try out.print("  the dungeon is busy — try again\n", .{}),
        }
    } else if (eq(cmd, "take")) {
        if (d.player_serial == 0) return out.print("join first\n", .{});
        const needle = it.rest();
        const outcome = try model.takeItemWire(d.client, d.arena, d.player_serial, needle);
        switch (outcome) {
            .took => try out.print("  took the {s}\n", .{needle}),
            .nothing_here => try out.print("  nothing like that here\n", .{}),
            .conflict_exhausted => try out.print("  the dungeon is busy — try again\n", .{}),
        }
    } else if (eq(cmd, "inv")) {
        if (d.player_serial == 0) return out.print("join first\n", .{});
        try doInv(d);
    } else if (eq(cmd, "stats")) {
        if (d.player_serial == 0) return out.print("join first\n", .{});
        const tx = try d.client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const ph = try model.playerBySerial(tx, d.arena, d.player_serial);
        try out.print("  {s}: {d} hp, {d} gold\n", .{ ph.name, ph.hp, ph.gold });
    } else if (eq(cmd, "fight")) {
        if (d.player_serial == 0) return out.print("join first\n", .{});
        const outcome = try model.fightWire(d.client, d.arena, d.player_serial);
        switch (outcome) {
            .hit => |msg| try out.print("  {s}\n", .{msg}),
            .nothing_here => try out.print("  nothing to fight here\n", .{}),
            .dead_already => try out.print("  you are dead — nothing more can happen to you\n", .{}),
            .conflict_exhausted => try out.print("  the dungeon is busy — try again\n", .{}),
        }
    } else if (eq(cmd, "events")) {
        const events = try model.readWireLog(d.client, null);
        for (events) |e| {
            try out.print("  [{d}] {s}\n", .{ e.position, e.payload });
        }
        if (events.len == 0) try out.print("  (empty)\n", .{});
    } else if (eq(cmd, "log")) {
        const entries = try model.readQuestLogWire(d.client, d.arena);
        for (entries) |e| {
            try out.print("  [{d}] ({d}) {s}\n", .{ e.turn, e.serial, e.text });
        }
        if (entries.len == 0) try out.print("  (empty)\n", .{});
    } else if (eq(cmd, "changes")) {
        _ = try d.client.refreshChanges();
        const batches = try d.client.pollChanges(500);
        try out.print("  {d} change batch(es)\n", .{batches.items.len});
        batches.deinit(d.arena);
    } else {
        try out.print("unknown command '{s}' — try 'help'\n", .{cmd});
    }
}

fn doLook(d: *Desk) !void {
    const tx = try d.client.begin(.read_only);
    defer _ = tx.commit(null) catch {};
    const look = try model.look(d.client, d.arena, d.player_serial);
    try d.out.print("{s}{s}{s} — {s}\n", .{ ansi.bold, look.room.name, ansi.reset, look.room.blurb });
    if (look.room.monster_name.len > 0 and look.room.monster_hp > 0) {
        try d.out.print("  {s}☠ {s} ({d} hp){s}\n", .{ ansi.red, look.room.monster_name, look.room.monster_hp, ansi.reset });
    }
    for (look.item_names) |n| try d.out.print("  · {s} lies here\n", .{n});
    for (look.player_names) |n| try d.out.print("  · {s} is here\n", .{n});
    try d.out.print("  exits:", .{});
    for (look.exit_dirs) |dir| try d.out.print(" {s}", .{dir});
    try d.out.print("\n", .{});
}

fn doInv(d: *Desk) !void {
    const tx = try d.client.begin(.read_only);
    defer _ = tx.commit(null) catch {};
    const ph = try model.playerBySerial(tx, d.arena, d.player_serial);
    const pack = ph.pack orelse return d.out.print("  (empty)\n", .{});
    const members = try tx.setMembers(pack);
    if (members.len == 0) return d.out.print("  (empty)\n", .{});
    for (members) |m| {
        const r = try tx.read(m);
        const item = try zom.codec.decode(model.Item, r.payload, d.arena);
        try d.out.print("  {s} (atk +{d}, def +{d})\n", .{ item.name, item.damage, item.defense });
    }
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
