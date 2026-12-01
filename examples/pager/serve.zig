//! serve.zig — the pager authority.
//!
//! One process: embedded zom database + wire authority + the TOPIC
//! SUBSCRIBER. The subscription targets the "incident" application
//! topic (Subscription.topic — the fourth target), so every durable
//! raise wakes the pager the moment the commit lands, filtered from
//! foreign topics by the dispatch path itself. The console below the
//! printout shows the live wake-ups; the durable record stays the
//! outbox row (the digest process replays it exactly-once).
//!
//! Run:  zom-pager serve [--db PATH] [--wire 8400] [--token HEX32]

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");

var wake_count: u64 = 0;
// Zig 0.17 moved std.Thread.Mutex behind Io; zom's spin mutex is the
// shipped primitive (notifications dispatch on the serve loop thread,
// the callback can fire from any dispatching thread).
var wake_mutex: zom.Mutex = .{};

/// The on-call callback: runs OUTSIDE the committing transaction and
/// the writer coordinator (delivery rules) — a duplicate delivery is
/// permitted (best-effort hint); the durable record is the outbox row.
/// The queue's `wants` filter already restricted delivery to
/// "incident" topic events; this only counts.
fn onPage(_: *anyopaque, n: zom.Notification) void {
    if (n.kind == .topic_event and std.mem.eql(u8, n.topic, model.topic_incident)) {
        wake_mutex.lock();
        defer wake_mutex.unlock();
        wake_count +|= 1;
    }
}

pub fn run(io: std.Io, arena: std.mem.Allocator, args: []const []const u8) !void {
    _ = io;
    var db_path: []const u8 = "";
    var port: u16 = model.default_wire_port;
    var token = model.default_token;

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
        } else return error.BadFlag;
    }

    const path = if (db_path.len > 0)
        try std.fmt.allocPrintSentinel(arena, "{s}", .{db_path}, 0)
    else
        try std.fmt.allocPrintSentinel(arena, "{s}/.pager.db", .{homeDir(arena) catch "/tmp"}, 0);

    const db = try zom.Database.open(std.heap.page_allocator, path, .{});
    defer db.close();
    try model.registerClasses(db);
    try model.ensureTeam(db);

    // The topic target: ONLY "incident" topic events land here — a
    // `noise` event (or an object_changed) never wakes the pager.
    // The topic bytes must outlive the subscription (subscriber owns
    // them), so the comptime constant is exactly right.
    try db.notifications.subscribe(.{
        .ctx = @ptrFromInt(@alignOf(u8)),
        .callback = onPage,
        .target = .{ .topic = model.topic_incident },
    });

    const server = try zom.Server.startOn(std.heap.page_allocator, db, token, port);
    defer server.stop();

    const info = try db.inspect();
    std.debug.print(
        \\pager authority
        \\  wire   : 127.0.0.1:{d}  (auth token required)
        \\  db     : {s}
        \\  watch  : notification topic "{s}" + durable outbox
        \\  commits: {d}
        \\  (Ctrl-C stops)
        \\
    , .{ server.port(), path, model.topic_incident, info.commit_seq });

    // Background loop: notification dispatch + live wake-up ticker.
    var shown: u64 = 0;
    while (true) {
        db.notifications.dispatch();
        {
            wake_mutex.lock();
            const total = wake_count;
            wake_mutex.unlock();
            if (total != shown) {
                shown = total;
                std.debug.print("  PAGE #{d}: a durable 'incident' event committed — on-call wakes\n", .{total});
            }
        }
        zom.sleepMs(500);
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
