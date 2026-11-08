//! jukebox — a music library on the zom runtime.
//!
//! The collections showcase: persistent sets (the crate), a unique
//! compound member-key dictionary (artist catalogs by album/track_no),
//! a multi dictionary (genre index), and ordered sequences with in-place
//! edits (`pl swap` is O(1) `seqSwap`) — including owned
//! collection-valued properties: deleting a playlist deletes its
//! sequence, deleting nothing else.
//!
//! Run `zig build run-jukebox` and type `help` (or `--seed` to load the
//! starter library).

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
        try std.fmt.allocPrintSentinel(arena, "{s}/.jukebox.db", .{homeDir(arena) catch "/tmp"}, 0);

    const db = try zom.Database.open(std.heap.page_allocator, path, .{});
    defer db.close();
    try model.registerClasses(db);
    try model.ensureLibrary(db);

    var stdout_buffer: [8192]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;

    try printMasthead(out);
    if (do_seed) {
        const n = model.seed(db) catch 0;
        try out.print("  seeded {d} track(s){s}\n", .{ n, ansi.reset });
    }

    var line_buf: [1024]u8 = undefined;
    while (true) {
        try out.print("\njukebox> ", .{});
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
            "JUKEBOX · sets, dicts, sequences on zom{s}\n" ++
            "══════════════════════════════════════════════{s}\n" ++
            "  type 'help' for commands\n",
        .{ ansi.bold, ansi.reset, ansi.reset },
    );
}

fn printHelp(out: anytype) !void {
    try out.print(
        \\library:
        \\  seed                     load the starter library (idempotent)
        \\  artists                  artists + track counts
        \\  catalog <artist>         one artist's albums, member-key order
        \\  search <text>            substring search over all tracks
        \\  genres                   genre → count (multi-dict)
        \\  genre <name>             all tracks in one genre
        \\crate (persistent set):
        \\  crate                    what's in the crate
        \\  crate add <serial>       file a track
        \\  crate rm <serial>        take it back out
        \\playlists (ordered sequences):
        \\  pl                       list playlists + running times
        \\  pl new <name>            create one
        \\  pl add <name> <serial>   append
        \\  pl insert <name> <pos> <serial>   squeeze one in
        \\  pl rm <name> <pos>       pull one out
        \\  pl swap <name> <a> <b>   swap two positions (O(1) seqSwap)
        \\  pl play <name>           the running order
        \\  pl del <name>            delete — the owned sequence dies with it
        \\housekeeping:
        \\  stats | certify | quit
        \\
    , .{});
}

fn dispatch(out: anytype, arena: std.mem.Allocator, db: *zom.Database, line: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, line, " ");
    const cmd = it.next() orelse return;
    const arg = it.rest();

    if (eq(cmd, "help")) {
        try printHelp(out);
    } else if (eq(cmd, "seed")) {
        const n = try model.seed(db);
        try out.print("seeded {d} track(s){s}\n", .{ n, ansi.reset });
    } else if (eq(cmd, "artists")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        for (try model.listArtists(&tx)) |a| {
            try out.print("  {s}{s}{s}  {d} track(s)  {s}#{d}{s}\n", .{
                ansi.bold, a.name, ansi.reset, a.tracks, ansi.dim, a.serial, ansi.reset,
            });
        }
    } else if (eq(cmd, "catalog")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const artist = (try model.findArtist(&tx, arg)) orelse
            return out.print("no such artist '{s}' (try: artists)\n", .{arg});
        var last_album: []const u8 = "";
        for (try model.catalogFor(&tx, artist)) |e| {
            if (!std.mem.eql(u8, last_album, e.album)) {
                try out.print("  {s}{s}{s}\n", .{ ansi.bold, e.album, ansi.reset });
                last_album = e.album;
            }
            var dbuf: [16]u8 = undefined;
            try out.print("    {s}{d:0>2}{s}  {s}  {s}{s}  {s}#{d}{s}\n", .{
                ansi.dim,   @as(u64, @intCast(e.track_no)),
                ansi.reset, e.view.title,
                ansi.dim,   model.fmtDuration(&dbuf, e.view.duration_secs),
                ansi.dim,   e.view.serial,
                ansi.reset,
            });
        }
    } else if (eq(cmd, "search")) {
        if (arg.len == 0) return out.print("usage: search <text>\n", .{});
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        for (try model.searchTracks(&tx, arg)) |t| {
            var dbuf: [16]u8 = undefined;
            try out.print("  {s} — {s} ({s}, {s}) {s}{s}  {s}#{d}{s}\n", .{
                t.title,    t.artist,                                  t.album,  t.genre,
                ansi.dim,   model.fmtDuration(&dbuf, t.duration_secs), ansi.dim, t.serial,
                ansi.reset,
            });
        }
    } else if (eq(cmd, "genres")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const lib = (try model.libraryRef(&tx)) orelse return;
        for (try model.genreSummary(&tx, lib)) |g| {
            try out.print("  {s}{s}{s}  {d} track(s)\n", .{ ansi.bold, g.genre, ansi.reset, g.count });
        }
    } else if (eq(cmd, "genre")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const lib = (try model.libraryRef(&tx)) orelse return;
        for (try model.genreTracks(&tx, lib, arg)) |t| {
            var dbuf: [16]u8 = undefined;
            try out.print("  {s} — {s} ({s}) {s}{s}\n", .{
                t.title, t.artist, t.album, ansi.dim, model.fmtDuration(&dbuf, t.duration_secs),
            });
        }
    } else if (eq(cmd, "crate")) {
        var tokens = std.mem.tokenizeAny(u8, arg, " ");
        const sub = tokens.next() orelse "";
        if (eq(sub, "add") or eq(sub, "rm")) {
            const serial = std.fmt.parseInt(u64, tokens.next() orelse return out.print("usage: crate {s} <serial>\n", .{sub}), 10) catch
                return out.print("bad serial\n", .{});
            if (eq(sub, "add")) {
                try model.crateAdd(db, serial);
                try out.print("filed #{d} in the crate\n", .{serial});
            } else {
                const removed = try model.crateRemove(db, serial);
                try out.print("{s}\n", .{if (removed) "removed" else "was not in the crate"});
            }
            return;
        }
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const lib = (try model.libraryRef(&tx)) orelse return;
        const tracks = try model.crateList(&tx, lib);
        if (tracks.len == 0) {
            try out.print("  the crate is empty{s}\n", .{ansi.dim});
        }
        for (tracks) |t| {
            var dbuf: [16]u8 = undefined;
            try out.print("  {s} — {s} {s}{s}\n", .{ t.title, t.artist, ansi.dim, model.fmtDuration(&dbuf, t.duration_secs) });
        }
    } else if (eq(cmd, "pl")) {
        try dispatchPl(out, arena, db, arg);
    } else if (eq(cmd, "stats")) {
        const info = try db.inspect();
        try out.print(
            \\  commit seq    {d}
            \\  objects       {d}
            \\  collections   {d} ({d} entries)
            \\  incarnation   {d}
            \\
        , .{ info.commit_seq, info.objects, info.collections, info.collection_entries, info.incarnation });
    } else if (eq(cmd, "certify")) {
        var report = try db.certify(arena);
        defer report.deinit();
        if (report.ok()) {
            try out.print("  {s}certified ✓{s} — {d} object(s), {d} edge(s), {d} collection(s)\n", .{
                ansi.reset, ansi.reset, report.checked_objects, report.checked_edges, report.checked_collections,
            });
        } else {
            try out.print("  {d} problem(s):\n", .{report.problems.len});
            for (report.problems) |p| try out.print("    {s}: {s}\n", .{ @tagName(p.kind), p.detail });
        }
    } else {
        try out.print("unknown command: {s} (try help)\n", .{cmd});
    }
}

fn dispatchPl(out: anytype, arena: std.mem.Allocator, db: *zom.Database, arg: []const u8) !void {
    _ = arena;
    var it = std.mem.tokenizeAny(u8, arg, " ");
    const sub = it.next() orelse "";
    const rest = it.rest();

    if (sub.len == 0 or eq(sub, "ls")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const pls = try model.listPlaylists(&tx);
        if (pls.len == 0) try out.print("  no playlists yet — pl new <name>\n", .{});
        for (pls) |p| {
            var dbuf: [16]u8 = undefined;
            try out.print("  {s}{s}{s}  {d} track(s)  {s}{s}{s}\n", .{
                ansi.bold,  p.name,
                ansi.reset, p.entries,
                ansi.dim,   model.fmtDuration(&dbuf, p.total_secs),
                ansi.reset,
            });
        }
        return;
    }

    if (eq(sub, "new")) {
        try model.playlistNew(db, rest);
        try out.print("created '{s}'\n", .{rest});
    } else if (eq(sub, "del")) {
        const removed = try model.playlistDelete(db, rest);
        try out.print("deleted '{s}' — its owned sequence ({d} entr{s}) went with it\n", .{
            rest, removed, if (removed == 1) "y" else "ies",
        });
    } else if (eq(sub, "play")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const pl = (try model.findPlaylist(&tx, rest)) orelse
            return out.print("no such playlist '{s}'\n", .{rest});
        const entries = try model.playlistEntries(&tx, pl);
        if (entries.len == 0) try out.print("  (empty — pl add {s} <serial>)\n", .{rest});
        var total: i64 = 0;
        for (entries) |e| {
            var dbuf: [16]u8 = undefined;
            total += e.view.duration_secs;
            try out.print("  {s}{d: >2}{s}. {s} — {s} {s}{s}\n", .{
                ansi.dim,                                       e.position + 1,
                ansi.reset,                                     e.view.title,
                e.view.artist,                                  ansi.dim,
                model.fmtDuration(&dbuf, e.view.duration_secs),
            });
        }
        var tbuf: [16]u8 = undefined;
        try out.print("  {s}total {s}{s}\n", .{ ansi.dim, model.fmtDuration(&tbuf, total), ansi.reset });
    } else {
        // add <name> <serial> | insert <name> <pos> <serial> | rm <name> <pos> | swap <name> <a> <b>
        var toks = std.mem.tokenizeAny(u8, arg, " ");
        _ = toks.next(); // sub
        const name = toks.next() orelse return out.print("usage: pl {s} <name> …\n", .{sub});
        if (eq(sub, "add")) {
            const serial = std.fmt.parseInt(u64, toks.next() orelse return out.print("usage: pl add <name> <serial>\n", .{}), 10) catch
                return out.print("bad serial\n", .{});
            try model.playlistEdit(db, name, .append, serial, 0);
            try out.print("appended #{d} to '{s}'\n", .{ serial, name });
        } else if (eq(sub, "insert")) {
            const pos = std.fmt.parseInt(u64, toks.next() orelse return out.print("usage: pl insert <name> <pos> <serial>\n", .{}), 10) catch
                return out.print("bad position\n", .{});
            const serial = std.fmt.parseInt(u64, toks.next() orelse return out.print("usage: pl insert <name> <pos> <serial>\n", .{}), 10) catch
                return out.print("bad serial\n", .{});
            try model.playlistEdit(db, name, .insert_at, pos, serial);
            try out.print("inserted #{d} at position {d}\n", .{ serial, pos });
        } else if (eq(sub, "rm")) {
            const pos = std.fmt.parseInt(u64, toks.next() orelse return out.print("usage: pl rm <name> <pos>\n", .{}), 10) catch
                return out.print("bad position\n", .{});
            try model.playlistEdit(db, name, .remove_at, pos, 0);
            try out.print("removed position {d}\n", .{pos});
        } else if (eq(sub, "swap")) {
            const a = std.fmt.parseInt(u64, toks.next() orelse return out.print("usage: pl swap <name> <a> <b>\n", .{}), 10) catch
                return out.print("bad position\n", .{});
            const b = std.fmt.parseInt(u64, toks.next() orelse return out.print("usage: pl swap <name> <a> <b>\n", .{}), 10) catch
                return out.print("bad position\n", .{});
            try model.playlistEdit(db, name, .swap, a, b);
            try out.print("swapped positions {d} ↔ {d} (one seqSwap)\n", .{ a, b });
        } else {
            try out.print("unknown pl command: {s} (try help)\n", .{sub});
        }
    }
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
