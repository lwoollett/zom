//! serve.zig — the dungeon authority.
//!
//! One process: embedded zom database + wire authority. The typed face
//! seeds the dungeon; remote clients (the desk) drive it over the wire.
//!
//! Run:  zom-dungeon serve [--db PATH] [--wire 8400] [--token HEX32] [--seed] [--allow-remote-repair]

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");

pub fn run(io: std.Io, arena: std.mem.Allocator, args: []const []const u8) !void {
    _ = io;
    var db_path: []const u8 = "";
    var port: u16 = model.default_wire_port;
    var token = model.default_token;
    var do_seed = false;
    var allow_remote_repair = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--db") and i + 1 < args.len) {
            i += 1;
            db_path = args[i];
        } else if (std.mem.eql(u8, a, "--wire") and i + 1 < args.len) {
            i += 1;
            port = std.fmt.parseInt(u16, args[i], 10) catch return error.BadFlag;
        } else if (std.mem.eql(u8, a, "--token") and i + 1 < args.len) {
            i += 1;
            token = parseToken(args[i]) orelse return error.BadFlag;
        } else if (std.mem.eql(u8, a, "--seed")) {
            do_seed = true;
        } else if (std.mem.eql(u8, a, "--allow-remote-repair")) {
            allow_remote_repair = true;
        } else return error.BadFlag;
    }

    const path = if (db_path.len > 0)
        try std.fmt.allocPrintSentinel(arena, "{s}", .{db_path}, 0)
    else
        try std.fmt.allocPrintSentinel(arena, "{s}/.dungeon-authority.db", .{homeDir(arena) catch "/tmp"}, 0);

    const db = try zom.Database.open(std.heap.page_allocator, path, .{});
    defer db.close();
    try model.registerClasses(db);
    try model.ensureWorld(db);

    if (do_seed) {
        const n = model.seedWorld(db) catch 0;
        std.debug.print("seeded {d} room(s)\n", .{n});
    }

    const server = try zom.Server.startOn(std.heap.page_allocator, db, token, port);
    defer server.stop();
    server.allow_remote_repair = allow_remote_repair;

    const info = try db.inspect();
    std.debug.print(
        \\dungeon authority
        \\  wire   : 127.0.0.1:{d}  (auth token required)
        \\  db     : {s}
        \\  objects: {d}  commits: {d}
        \\  (Ctrl-C stops)
        \\
    , .{ server.port(), path, info.objects, info.commit_seq });

    while (true) {
        zom.sleepMs(1000);
    }
}

pub fn parseToken(s: []const u8) ?[16]u8 {
    if (s.len != 32) return null;
    var out: [16]u8 = undefined;
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        out[i] = std.fmt.parseInt(u8, s[i * 2 ..][0..2], 16) catch return null;
    }
    return out;
}

fn homeDir(alloc: std.mem.Allocator) ![]const u8 {
    const home = std.c.getenv("HOME");
    if (home) |h| return std.mem.sliceTo(h, 0);
    return try alloc.dupe(u8, "/tmp");
}
