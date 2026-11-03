//! house.zig — the auctioneer console (remote client).
//!
//! Runs against a live authority: create lots, watch the book, close lots
//! through the settle method, and poke at immutability (tamper / thaw /
//! cascade removal).
//!
//! Run:  zom-auction-house house [--host 127.0.0.1] [--port 7900]
//!                               [--token HEX32] [--exec "commands;…"]

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const model = @import("model.zig");
const ui = @import("ui.zig");
const serve = @import("serve.zig");

var client: *zom.Client = undefined;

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

    try ui.printMasthead(out, "auctioneer console");
    try out.print("  authority: {s}:{d}   (type 'help')\n", .{ host, port });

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
        try out.print("\nhouse> ", .{});
        try out.flush();
        const line = ui.readLine(&line_buf) orelse break;
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0) continue;
        if (eq(trimmed, "quit") or eq(trimmed, "q")) {
            try out.print("gavel down.\n", .{});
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
        try cmdLots(out, arena);
    } else if (eq(cmd, "new")) {
        try cmdNew(out, arena, arg);
    } else if (eq(cmd, "close")) {
        try cmdClose(out, arena, arg);
    } else if (eq(cmd, "tamper")) {
        try cmdTamper(out, arena, arg);
    } else if (eq(cmd, "thaw")) {
        try cmdThaw(out, arena, arg);
    } else if (eq(cmd, "rm")) {
        try cmdRemove(out, arena, arg);
    } else if (eq(cmd, "stats")) {
        try ui.printClientStats(out, client);
    } else if (eq(cmd, "paddles")) {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const users = try model.listUsers(tx, arena);
        if (users.len == 0) {
            try out.print("  no paddles collected yet — the web registrar is open\n", .{});
        } else {
            try out.print("  {s}paddles collected{s}\n", .{ ui.ansi.bold, ui.ansi.reset });
            for (users) |u| {
                var rbuf: [16]u8 = undefined;
                try out.print("  {s}\u{2116} {s}  {s}{s}\n", .{ ui.ansi.dim, ui.toRoman(&rbuf, @intCast(@max(u.user.paddle_no, 0))), u.user.name, ui.ansi.reset });
            }
        }
    } else {
        try out.print("unknown command: {s} (try help)\n", .{cmd});
    }
}

fn printHelp(out: anytype) !void {
    try out.print(
        \\commands:
        \\  new <title> | <reserve> [description]   consign a lot (reserve like 120.50)
        \\  lots                                   the floor: all lots + top bids
        \\  close <lot#>                           hammer down — settle + freeze (server method)
        \\  tamper <lot#>                          try to modify a settled lot (spoiler: rejected)
        \\  thaw <lot#>                            authority thaw (admin escape hatch)
        \\  rm <lot#>                              withdraw a lot (cascades its bids)
        \\  stats                                  transport stats for this session
        \\  quit                                   exit
        \\
    , .{});
}

fn cmdLots(out: anytype, arena: std.mem.Allocator) !void {
    const tx = try client.begin(.read_only);
    defer _ = tx.commit(null) catch {};
    try ui.printLots(out, arena, tx, true);
}

fn cmdNew(out: anytype, arena: std.mem.Allocator, arg: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, arg, "|");
    const title = std.mem.trim(u8, it.next() orelse return out.print("usage: new <title> | <reserve> [description]\n", .{}), " ");
    const rest = std.mem.trim(u8, it.next() orelse return out.print("usage: new <title> | <reserve> [description]\n", .{}), " ");
    var rit = std.mem.tokenizeAny(u8, rest, " ");
    const reserve_s = rit.next() orelse return out.print("usage: new <title> | <reserve> [description]\n", .{});
    const reserve = model.parseMoney(reserve_s) orelse return out.print("bad reserve '{s}' (try 120.50)\n", .{reserve_s});
    const description = std.mem.trim(u8, rit.rest(), " ");

    switch (try model.createLot(client, arena, title, description, reserve)) {
        .created => |l| {
            var mbuf: [24]u8 = undefined;
            try out.print("consigned lot #{d} '{s}' reserve {s} (serial {d})\n", .{ l.lot.lot_no, l.lot.title, model.fmtMoney(&mbuf, l.lot.reserve_cents), l.serial });
        },
        .conflict_exhausted => try out.print("conflicted out (another auctioneer is racing you)\n", .{}),
    }
}

fn cmdClose(out: anytype, arena: std.mem.Allocator, arg: []const u8) !void {
    const lot_no = std.fmt.parseInt(i64, std.mem.trim(u8, arg, " "), 10) catch return out.print("usage: close <lot#>\n", .{});
    const tx = try client.begin(.read_only);
    const lot = model.findLotByNo(tx, arena, lot_no) catch |e| switch (e) {
        error.NoHouse => return out.print("authority has no house\n", .{}),
        else => return e,
    };
    _ = tx.commit(null) catch {};
    const view = lot orelse return out.print("no lot #{d}\n", .{lot_no});

    const result = model.settleLot(client, view.serial) catch |e| switch (e) {
        error.LotNotOpen => return out.print("lot #{d} is already settled\n", .{lot_no}),
        else => return e,
    };
    var mbuf: [24]u8 = undefined;
    switch (result.status) {
        1 => try out.print("SOLD — lot #{d} hammered at {s} (winner bid serial {d}, {d} bid(s))\n", .{ lot_no, model.fmtMoney(&mbuf, result.hammer_cents), result.winner_serial, result.bid_count }),
        2 => try out.print("PASSED IN — lot #{d}: reserve not met ({d} bid(s))\n", .{ lot_no, result.bid_count }),
        else => try out.print("settle returned status {d}\n", .{result.status}),
    }
    try out.print("  lot and winning bid are now frozen (try: tamper {d})\n", .{lot_no});
}

fn cmdTamper(out: anytype, arena: std.mem.Allocator, arg: []const u8) !void {
    const lot_no = std.fmt.parseInt(i64, std.mem.trim(u8, arg, " "), 10) catch return out.print("usage: tamper <lot#>\n", .{});
    const tx = try client.begin(.read_only);
    const lot = (model.findLotByNo(tx, arena, lot_no) catch |e| switch (e) {
        error.NoHouse => return out.print("authority has no house\n", .{}),
        else => return e,
    }) orelse return out.print("no lot #{d}\n", .{lot_no});
    const payload = tx.read(lot.serial) catch |e| return e;
    _ = tx.commit(null) catch {};
    var value = try zom.codec.decode(model.Lot, payload.payload, arena);

    try out.print("attempting to rewrite lot #{d} after the hammer…\n", .{lot_no});
    value.title = "FAKE";
    const tx2 = try client.begin(.read_write);
    defer _ = tx2.abort() catch {};
    tx2.update(lot.serial, model.lot_class_id, 1, try model.encodePayload(model.Lot, arena, &value)) catch |e| {
        return reportImmutable(out, e);
    };
    const outcome = tx2.commit(null) catch |e| return reportImmutable(out, e);
    switch (outcome) {
        .committed => try out.print("  {s}unexpected: mutation accepted{s}\n", .{ ui.ansi.red, ui.ansi.reset }),
        .conflict => |cf| try out.print("  rejected: {s}(serial={d}, expected={d}, found={d})\n", .{ @tagName(cf.kind), cf.serial, cf.expected_edition, cf.found_edition }),
    }
}

fn reportImmutable(out: anytype, e: anyerror) !void {
    if (e == error.ImmutableViolation) {
        try out.print("  {s}rejected: ImmutableViolation ✓{s} (frozen at the hammer — audit records are tamper-proof)\n", .{ ui.ansi.green, ui.ansi.reset });
    } else {
        try out.print("  error: {s}\n", .{@errorName(e)});
    }
}

fn cmdThaw(out: anytype, arena: std.mem.Allocator, arg: []const u8) !void {
    const lot_no = std.fmt.parseInt(i64, std.mem.trim(u8, arg, " "), 10) catch return out.print("usage: thaw <lot#>\n", .{});
    const tx = try client.begin(.read_only);
    const lot = (model.findLotByNo(tx, arena, lot_no) catch |e| switch (e) {
        error.NoHouse => return out.print("authority has no house\n", .{}),
        else => return e,
    }) orelse return out.print("no lot #{d}\n", .{lot_no});
    _ = tx.commit(null) catch {};
    try client.thaw(lot.serial);
    try out.print("thawed lot #{d} (admin action — it is mutable again)\n", .{lot_no});
}

fn cmdRemove(out: anytype, arena: std.mem.Allocator, arg: []const u8) !void {
    const lot_no = std.fmt.parseInt(i64, std.mem.trim(u8, arg, " "), 10) catch return out.print("usage: rm <lot#>\n", .{});
    const tx = try client.begin(.read_only);
    const lot = (model.findLotByNo(tx, arena, lot_no) catch |e| switch (e) {
        error.NoHouse => return out.print("authority has no house\n", .{}),
        else => return e,
    }) orelse return out.print("no lot #{d}\n", .{lot_no});
    _ = tx.commit(null) catch {};

    const bids = blk: {
        const t = try client.begin(.read_only);
        defer _ = t.commit(null) catch {};
        break :blk model.topBids(t, arena, lot.serial, 100) catch &[_]model.BidView{};
    };

    model.removeLot(client, lot.serial) catch |e| switch (e) {
        error.ImmutableViolation => return out.print("lot #{d} is frozen — thaw it first (thaw {d})\n", .{ lot_no, lot_no }),
        else => return e,
    };
    try out.print("withdrew lot #{d} and cascaded {d} bid(s)\n", .{ lot_no, bids.len });
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
