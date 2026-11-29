//! serve.zig — the till authority.
//!
//! One process: embedded zom database + wire authority + the two
//! server-executed methods (charge, arm-fault), the node-shared register
//! state, the in-process notification feed, and the fault watchdog.
//!
//! Run:  zom-till serve [--db PATH] [--wire 8100] [--token HEX32] [--stock]

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");

var notification_count: u64 = 0;

fn onNotification(_: *anyopaque, n: zom.Notification) void {
    // Best-effort in-process feed; the serve loop reports the counter.
    if (n.kind == .resync) notification_count +|= 1 << 40; // flag overflows visibly
    notification_count +|= 1;
}

pub fn run(io: std.Io, arena: std.mem.Allocator, args: []const []const u8) !void {
    _ = io;
    var db_path: []const u8 = "";
    var port: u16 = model.default_wire_port;
    var token = model.default_token;
    var do_stock = false;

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
        } else if (std.mem.eql(u8, a, "--stock")) {
            do_stock = true;
        } else return error.BadFlag;
    }

    const path = if (db_path.len > 0)
        try std.fmt.allocPrintSentinel(arena, "{s}", .{db_path}, 0)
    else
        try std.fmt.allocPrintSentinel(arena, "{s}/.till.db", .{homeDir(arena) catch "/tmp"}, 0);

    const db = try zom.Database.open(std.heap.page_allocator, path, .{});
    defer db.close();
    try model.registerClasses(db);
    try model.ensureRegister(db);
    _ = try model.ensureSharedState(db);

    // Dynamic property: promo flag on items (defined at runtime, used
    // over the wire by the terminals).
    try db.defineDynamicProperty(.{
        .class_id = model.classIdOf(model.Item),
        .property_id = promoPropId(),
        .name = "promo",
        .kind = .boolean,
    });

    if (do_stock) {
        const n = try model.seedStock(db);
        std.debug.print("stocked {d} item(s)\n", .{n});
    }

    const server = try zom.Server.startOn(std.heap.page_allocator, db, token, port);
    defer server.stop();
    try server.registerMethod(.{ .method_id = model.method_charge, .transaction_mode = .read_write, .run = model.chargeRun });
    try server.registerMethod(.{ .method_id = model.method_arm_fault, .transaction_mode = .read_only, .run = model.armFaultRun });

    db.notifications.subscribe(.{ .ctx = @ptrFromInt(@alignOf(u8)), .callback = onNotification }) catch {};

    std.debug.print(
        \\till authority
        \\  wire   : {d}
        \\  db     : {s}
        \\  events : {s}.events.log
        \\  (Ctrl-C stops)
        \\
    , .{ server.port(), path, path });

    // Background loop: notification dispatch + fault watchdog.
    while (true) {
        db.notifications.dispatch();
        model.faultWatchdog(db);
        const state = model.sharedStateRef(db);
        if (state) |st| {
            const sales = db.getSharedTransient(st, .sales) catch 0;
            std.debug.print("  live: {d} notification(s), {d} sale(s) on the shared register\n", .{ notification_count, sales });
        }
        zom.sleepMs(1000);
    }
}

pub fn promoPropId() u32 {
    return zom.auto_id.hash32("Item.promo");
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
