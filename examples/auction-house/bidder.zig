//! bidder.zig — the bidder console (remote client).
//!
//! Place bids as optimistic remote transactions (losing an outbid race
//! surfaces as a collection conflict and retries), watch the floor live
//! through the change stream, and watch bytes_recv stay flat while the
//! client's edition cache serves unchanged lots.

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const model = @import("model.zig");
const ui = @import("ui.zig");
const serve = @import("serve.zig");

var client: *zom.Client = undefined;
var bidder_name: []const u8 = "anon";

pub fn run(io: Io, arena: std.mem.Allocator, args: []const []const u8) !void {
    var host: []const u8 = "127.0.0.1";
    var port: u16 = model.default_wire_port;
    var token = model.default_token;
    var exec: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--host") and i + 1 < args.len) {
            i += 1;
            host = args[i];
        } else if (eq(a, "--port") and i + 1 < args.len) {
            i += 1;
            port = std.fmt.parseInt(u16, args[i], 10) catch return serve.badFlagPub(a);
        } else if (eq(a, "--token") and i + 1 < args.len) {
            i += 1;
            token = serve.parseToken(args[i]) orelse return serve.badFlagPub(a);
        } else if (eq(a, "--as") and i + 1 < args.len) {
            i += 1;
            bidder_name = args[i];
        } else if (eq(a, "--exec") and i + 1 < args.len) {
            i += 1;
            exec = args[i];
        } else return serve.badFlagPub(a);
    }

    client = zom.Client.connect(std.heap.page_allocator, host, port, token) catch {
        std.debug.print("cannot connect to authority at {s}:{d} — is the house running? (zom-auction-house serve)\n", .{ host, port });
        return;
    };
    defer client.close();

    var stdout_buffer: [8192]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;

    const start = try client.subscribeChanges();
    try out.print(
        \\paddle — bidder console ({s})
        \\  authority: {s}:{d}   change stream from seq {d}
        \\
    , .{ bidder_name, host, port, start });

    if (exec) |script| {
        var it = std.mem.splitScalar(u8, script, ';');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " ");
            if (line.len == 0) continue;
            try dispatch(out, arena, line);
        }
        try out.flush();
        return;
    }

    var line_buf: [1024]u8 = undefined;
    while (true) {
        try out.print("\n{s}@paddle> ", .{bidder_name});
        try out.flush();
        const line = ui.readLine(&line_buf) orelse break;
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0) continue;
        if (eq(trimmed, "quit") or eq(trimmed, "q")) {
            try out.print("paddle down.\n", .{});
            return;
        }
        dispatch(out, arena, trimmed) catch |e| try out.print("error: {s}\n", .{@errorName(e)});
        try out.flush();
    }
}

fn dispatch(out: anytype, arena: std.mem.Allocator, line: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, line, " ");
    const cmd = it.next() orelse return;
    const arg = it.rest();

    if (eq(cmd, "help")) {
        try printHelp(out);
    } else if (eq(cmd, "lots")) {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        try ui.printLots(out, arena, tx, false);
    } else if (eq(cmd, "bid")) {
        try cmdBid(out, arena, arg, false);
    } else if (eq(cmd, "rebid")) {
        try cmdBid(out, arena, arg, true);
    } else if (eq(cmd, "watch")) {
        try cmdWatch(out, arena);
    } else if (eq(cmd, "ticker")) {
        try cmdTicker(out, arena);
    } else if (eq(cmd, "stats")) {
        try ui.printClientStats(out, client);
    } else {
        try out.print("unknown command: {s} (try help)\n", .{cmd});
    }
}

fn printHelp(out: anytype) !void {
    try out.print(
        \\commands:
        \\  lots                        the floor (top 3 bids per lot)
        \\  bid <lot#> <amount>         place a bid (e.g. bid 1 1500.00)
        \\  rebid <lot#> <amount>       re-check the floor and bid the minimum
        \\  watch                       live floor: redraw on every change (Ctrl-C exits)
        \\  ticker                      one pass: drain the change stream, summarise
        \\  stats                       transport stats (watch bytes_recv on unchanged data)
        \\  quit                        exit
        \\
    , .{});
}

fn cmdBid(out: anytype, arena: std.mem.Allocator, arg: []const u8, auto_floor: bool) !void {
    var it = std.mem.tokenizeAny(u8, arg, " ");
    const lot_s = it.next() orelse return out.print("usage: bid <lot#> [amount]\n", .{});
    const lot_no = std.fmt.parseInt(i64, lot_s, 10) catch return out.print("bad lot number '{s}'\n", .{lot_s});
    const amount_arg = it.next();

    var amount: i64 = undefined;
    if (amount_arg) |amt_s| {
        amount = model.parseMoney(amt_s) orelse return out.print("bad amount '{s}' (try 1500.00)\n", .{amt_s});
    }
    if (amount_arg == null or auto_floor) {
        // No amount given (or `rebid`): compute the floor — top bid plus
        // the minimum step, or the reserve when the book is empty.
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const lot = (try model.findLotByNo(tx, arena, lot_no)) orelse return out.print("no lot #{d}\n", .{lot_no});
        if (lot.lot.status != model.status_open) return out.print("lot #{d} is closed\n", .{lot_no});
        const top = try model.topBidCents(tx, lot.serial);
        const floor = if (top > 0) top + model.min_increment_cents else lot.lot.reserve_cents;
        amount = if (amount_arg != null and !auto_floor) amount else floor;
    }

    switch (try model.placeBid(client, arena, bidder_name, lot_no, amount)) {
        .accepted => |acc| {
            var mbuf: [24]u8 = undefined;
            if (acc.attempts > 1) {
                try out.print("{s}outbid race lost ×{d} — retried against fresh state{s}\n", .{ ui.ansi.amber, acc.attempts - 1, ui.ansi.reset });
            }
            try out.print("bid accepted: {s} on lot #{d} (serial {d}, commit {d}) — {s}frozen on arrival{s}\n", .{ model.fmtMoney(&mbuf, amount), lot_no, acc.serial, acc.commit, ui.ansi.dim, ui.ansi.reset });
        },
        .rejected => |why| try out.print("rejected: {s}\n", .{why}),
        .conflict_exhausted => try out.print("floor too hot — six attempts conflicted, try again\n", .{}),
    }
}

fn cmdWatch(out: anytype, arena: std.mem.Allocator) !void {
    try out.print("{s}watching the floor — every commit redraws (Ctrl-C to leave){s}\n", .{ ui.ansi.dim, ui.ansi.reset });
    try out.flush();
    var round: u64 = 0;
    while (round < 1000) : (round += 1) {
        const batches = client.pollChanges(2000) catch {
            model.sleepMs(500);
            continue;
        };
        if (batches.items.len > 0) {
            try out.print("\x1b[H\x1b[J", .{}); // home + clear
            try out.print(
                \\┌──────────────────────────────────────────────────────┐
                \\│  live floor — {s}                       │
                \\├──────────────────────────────────────────────────────┤
                \\
            , .{bidder_name});
            const tx = try client.begin(.read_only);
            defer _ = tx.commit(null) catch {};
            try ui.printLots(out, arena, tx, false);
            var n: usize = 0;
            for (batches.items) |b| n += b.changed_serials.len + b.deleted_serials.len;
            try out.print(
                \\├──────────────────────────────────────────────────────┤
                \\│  change batches: {d}   objects touched: {d}
                \\└──────────────────────────────────────────────────────┘
                \\
            , .{ batches.items.len, n });
            try out.flush();
        }
    }
}

fn cmdTicker(out: anytype, arena: std.mem.Allocator) !void {
    const batches = try client.pollChanges(2000);
    if (batches.items.len == 0) {
        try out.print("  no changes in the last window (long-poll timed out)\n", .{});
        return;
    }
    for (batches.items) |b| {
        try out.print("  batch seq={d}: {d} changed, {d} deleted", .{ b.sequence, b.changed_serials.len, b.deleted_serials.len });
        if (b.roots_changed) try out.print(" (roots)", .{});
        try out.print("\n", .{});
    }
    const tx = try client.begin(.read_only);
    defer _ = tx.commit(null) catch {};
    try ui.printLots(out, arena, tx, false);
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
