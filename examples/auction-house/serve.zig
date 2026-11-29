//! serve.zig — the auction house authority.
//!
//! One process, three responsibilities:
//!   1. embedded zom database (WAL, durable, event-logged),
//!   2. wire-protocol authority (authenticated remote consoles) with the
//!      `settle` server method registered,
//!   3. an HTTP live board reading the same embedded database.
//!
//! Run:  zom-auction-house serve [--db PATH] [--wire 7900] [--http 7910]
//!                              [--seed] [--token HEX32]

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const model = @import("model.zig");
const http = zom.net;
const registrar = @import("registrar.zig");
const board = @import("board.zig");

// ---------------------------------------------------------------------------
// Shared state
// ---------------------------------------------------------------------------

pub var db: *zom.Database = undefined;
pub var session: zom.Session = undefined;

// Web paddles: cookie sessions + a loopback wire client so HTTP bids
// travel exactly the same path as terminal bids.
var default_window_secs: i64 = 180;
// ---------------------------------------------------------------------------
// The settle method (authority-registered, executed inside the caller's
// transaction): pick the winner from member-key order, mark the lot, and
// freeze both. Set-then-freeze in one transaction = an atomic audit record.
// ---------------------------------------------------------------------------

pub fn settleRun(tx: *zom.Transaction, input: []const u8, out_alloc: std.mem.Allocator) anyerror![]const u8 {
    if (input.len < 8) return error.BadInput;
    const lot_serial = std.mem.readInt(u64, input[0..8], .little);
    const lot_ref = model.refFor(model.Lot, tx.db.db_id, lot_serial);

    const status = try tx.get(lot_ref, .status); // existence + edition dep
    if (status != model.status_open) {
        // Method errors cross the wire as generic categories; encode the
        // outcome in the output instead (status byte 3 = not open).
        const out = try out_alloc.alloc(u8, 21);
        @memset(out, 0);
        out[0] = 3;
        return out;
    }
    const reserve = try tx.get(lot_ref, .reserve_cents);

    // Member-key order: ascending rank == descending amount. Walk all
    // entries; the winner is the highest amount at/above reserve, with
    // lowest serial breaking ties.
    var count: u32 = 0;
    var winner_serial: u64 = 0;
    var winner_amount: i64 = 0;
    var it = try tx.mkIter(lot_ref, model.Bid, .lot);
    while (it.next()) |entry| {
        count += 1;
        const amount = entry.key; // rank = -amount ⇒ key IS -amount
        const amount_cents = -amount;
        const better = winner_serial == 0 or
            amount_cents > winner_amount or
            (amount_cents == winner_amount and entry.member.oid.serial < winner_serial);
        if (better and amount_cents >= reserve) {
            winner_serial = entry.member.oid.serial;
            winner_amount = amount_cents;
        }
    }

    const out = try out_alloc.alloc(u8, 21);
    if (winner_serial != 0) {
        try tx.set(lot_ref, .status, model.status_sold);
        try tx.set(lot_ref, .hammer_cents, winner_amount);
        try tx.set(lot_ref, .winner_bid, model.refFor(model.Bid, tx.db.db_id, winner_serial));
        try tx.freeze(lot_ref); // the lot is now an immutable audit record
        out[0] = 1;
        std.mem.writeInt(u64, out[1..9], winner_serial, .little);
        std.mem.writeInt(u64, out[9..17], @as(u64, @bitCast(winner_amount)), .little);
    } else {
        try tx.set(lot_ref, .status, model.status_passed);
        try tx.freeze(lot_ref);
        out[0] = 2;
        std.mem.writeInt(u64, out[1..9], 0, .little);
        std.mem.writeInt(u64, out[9..17], 0, .little);
    }
    std.mem.writeInt(u32, out[17..21], count, .little);
    return out;
}

// ---------------------------------------------------------------------------
// Seed data
// ---------------------------------------------------------------------------

fn seedDemoLots() !void {
    const items = [_]struct { t: []const u8, d: []const u8, r: i64 }{
        .{ .t = "Hepplewhite sideboard, 1780", .d = "satinwood, original brasses", .r = 120000 },
        .{ .t = "Tang dynasty horse", .d = "sancai-glazed earthenware", .r = 450000 },
        .{ .t = "First edition Wilde, 1890", .d = "The Picture of Dorian Gray", .r = 60000 },
    };
    const now: i64 = @intCast(@divTrunc(zom.monotonicNanos(), std.time.ns_per_ms));
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const house = (try tx.getRoot(model.House, "house")) orelse return error.NoHouse;
    const house_name = try tx.get(house, .name);
    defer _ = house_name;
    for (items) |it| {
        const lot = model.Lot{
            .title = it.t,
            .description = it.d,
            .reserve_cents = it.r,
            .lot_no = 0, // assign-me: numbered per house by the authority
            .created_ms = now,
            .house = house,
        };
        _ = try tx.create(model.Lot, lot);
    }
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

// ---------------------------------------------------------------------------
// HTTP live board (embedded reads straight off the authority database)
// ---------------------------------------------------------------------------

pub fn nowMs() i64 {
    return @intCast(@divTrunc(zom.monotonicNanos(), std.time.ns_per_ms));
}

/// Mint a session; returns the cookie token. Names are intentionally
pub fn jsonStr(alloc: std.mem.Allocator, body: []const u8, key: []const u8) !?[]const u8 {
    var pat: [64]u8 = undefined;
    const needle = std.fmt.bufPrint(&pat, "\"{s}\":", .{key}) catch return null;
    const i = std.mem.indexOf(u8, body, needle) orelse return null;
    var j = i + needle.len;
    while (j < body.len and (body[j] == ' ' or body[j] == '\t')) j += 1;
    if (j >= body.len or body[j] != '"') return null;
    j += 1;
    var out: std.ArrayList(u8) = .empty;
    while (j < body.len) : (j += 1) {
        const ch = body[j];
        if (ch == '"') return try out.toOwnedSlice(alloc);
        if (ch == '\\' and j + 1 < body.len) {
            j += 1;
            const esc = body[j];
            try out.append(alloc, switch (esc) {
                'n' => '\n',
                't' => '\t',
                else => esc, // covers \" and \\
            });
        } else try out.append(alloc, ch);
    }
    return null;
}

/// Minimal JSON integer-field reader: finds "key":<number>.
pub fn jsonInt(body: []const u8, key: []const u8) ?i64 {
    var pat: [64]u8 = undefined;
    const needle = std.fmt.bufPrint(&pat, "\"{s}\":", .{key}) catch return null;
    const i = std.mem.indexOf(u8, body, needle) orelse return null;
    var j = i + needle.len;
    while (j < body.len and (body[j] == ' ' or body[j] == '\t')) j += 1;
    const start = j;
    if (j < body.len and (body[j] == '-' or body[j] == '+')) j += 1;
    while (j < body.len and body[j] >= '0' and body[j] <= '9') j += 1;
    if (j == start) return null;
    return std.fmt.parseInt(i64, body[start..j], 10) catch null;
}

fn handleHttp(conn: http.Conn, arena: std.mem.Allocator) !void {
    var buf: [4096]u8 = undefined;
    var total: usize = 0;
    // Read until end of headers.
    while (total + 1 < buf.len) {
        conn.recvAll(buf[total .. total + 1]) catch return;
        total += 1;
        if (total >= 4 and std.mem.eql(u8, buf[total - 4 .. total], "\r\n\r\n")) break;
    }
    const req = buf[0..total];
    const line_end = std.mem.indexOf(u8, req, "\r\n") orelse return;
    var parts = std.mem.tokenizeAny(u8, req[0..line_end], " ");
    const method = parts.next() orelse return;
    const path = parts.next() orelse return;

    // Request body (POST auth/bid). The header loop stopped exactly at
    // \r\n\r\n, so the body starts clean.
    var body_buf: [1024]u8 = undefined;
    var body: []const u8 = "";
    {
        var clen: usize = 0;
        if (std.mem.indexOf(u8, req, "Content-Length:")) |ci| {
            const rest = req[ci + "Content-Length:".len ..];
            const bend = std.mem.indexOfScalar(u8, rest, '\r') orelse rest.len;
            clen = std.fmt.parseInt(usize, std.mem.trim(u8, rest[0..bend], " "), 10) catch 0;
        }
        if (clen > body_buf.len) {
            try respond(conn, "413 Payload Too Large", "application/json", "{\"ok\":false,\"reason\":\"too large\"}");
            return;
        }
        if (clen > 0) {
            conn.recvAll(body_buf[0..clen]) catch return;
            body = body_buf[0..clen];
        }
    }

    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/api/state")) {
        try respond(conn, "200 OK", "application/json", try board.stateJson(arena));
        return;
    }
    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/api/auth/me")) {
        if (registrar.sessionFromReq(req)) |sess| {
            var out: std.ArrayList(u8) = .empty;
            try out.print(arena, "{{\"signed_in\":true,\"name\":\"{s}\",\"paddle_no\":{d}}}", .{
                try board.jsonEscape(arena, sess.name), sess.paddle_no,
            });
            try respond(conn, "200 OK", "application/json", out.items);
        } else {
            try respond(conn, "200 OK", "application/json", "{\"signed_in\":false}");
        }
        return;
    }
    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/api/auth/register")) {
        try registrar.handleRegister(conn, arena, req, body);
        return;
    }
    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/api/auth/login")) {
        try registrar.handleLogin(conn, arena, req, body);
        return;
    }
    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/api/auth/logout")) {
        registrar.removeSession(req);
        var cbuf: [128]u8 = undefined;
        try respondCookie(conn, "200 OK", "application/json", "{\"ok\":true}", registrar.cookieHeader(&cbuf, "", true));
        return;
    }
    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/api/auth/house")) {
        try registrar.handleHouseLogin(conn, arena, body);
        return;
    }
    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/api/house/consign")) {
        try handleConsign(conn, arena, req, body);
        return;
    }
    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/api/house/close")) {
        try handleHouseClose(conn, arena, req, body);
        return;
    }
    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/api/house/thaw")) {
        try handleHouseThaw(conn, arena, req, body);
        return;
    }
    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/api/paddles")) {
        if (!registrar.requireHouse(conn, req)) return;
        const tx = blk: {
            registrar.web.mutex.lock();
            defer registrar.web.mutex.unlock();
            break :blk registrar.web.client.begin(.read_only) catch {
                try respond(conn, "500 Internal Server Error", "application/json", "{\"ok\":false}");
                return;
            };
        };
        defer _ = tx.commit(null) catch {};
        const users = model.listUsers(tx, arena) catch &[_]model.UserView{};
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "{\"ok\":true,\"paddles\":[");
        for (users, 0..) |u, i| {
            if (i > 0) try out.append(arena, ',');
            try out.print(arena, "{{\"paddle_no\":{d},\"name\":\"{s}\"}}", .{ u.user.paddle_no, try board.jsonEscape(arena, u.user.name) });
        }
        try out.appendSlice(arena, "]}");
        try respond(conn, "200 OK", "application/json", out.items);
        return;
    }
    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/api/bid")) {
        try registrar.handleBid(conn, arena, req, body);
        return;
    }
    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/api/stream")) {
        // Server-sent events: full state pushed whenever a commit lands.
        try board.streamSse(conn);
        return;
    }
    if (std.mem.eql(u8, method, "GET") and (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html"))) {
        try respond(conn, "200 OK", "text/html; charset=utf-8", board.board_html);
        return;
    }
    try respond(conn, "404 Not Found", "application/json", "{\"error\":\"not found\"}");
}

pub fn respond(conn: http.Conn, status: []const u8, content_type: []const u8, body: []const u8) !void {
    var hdr: [256]u8 = undefined;
    const head = try std.fmt.bufPrint(&hdr, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len });
    try conn.sendAll(head);
    try conn.sendAll(body);
}

pub fn respondCookie(conn: http.Conn, status: []const u8, content_type: []const u8, body: []const u8, set_cookie: []const u8) !void {
    var hdr: [512]u8 = undefined;
    const head = try std.fmt.bufPrint(&hdr, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nSet-Cookie: {s}\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len, set_cookie });
    try conn.sendAll(head);
    try conn.sendAll(body);
}

fn handleConsign(conn: http.Conn, arena: std.mem.Allocator, req: []const u8, body: []const u8) !void {
    if (!registrar.requireHouse(conn, req)) return;
    const title = (try jsonStr(arena, body, "title")) orelse {
        try respond(conn, "400 Bad Request", "application/json", "{\"ok\":false,\"reason\":\"title required\"}");
        return;
    };
    if (title.len < 1 or title.len > 80) {
        try respond(conn, "200 OK", "application/json", "{\"ok\":false,\"reason\":\"titles are 1-80 characters\"}");
        return;
    }
    const desc = (try jsonStr(arena, body, "desc")) orelse "";
    const reserve = jsonInt(body, "reserve_cents") orelse {
        try respond(conn, "400 Bad Request", "application/json", "{\"ok\":false,\"reason\":\"reserve required\"}");
        return;
    };
    if (reserve < 0) {
        try respond(conn, "200 OK", "application/json", "{\"ok\":false,\"reason\":\"reserve cannot be negative\"}");
        return;
    }
    const outcome = blk: {
        registrar.web.mutex.lock();
        defer registrar.web.mutex.unlock();
        break :blk model.createLot(registrar.web.client, arena, title, desc, reserve) catch {
            try respond(conn, "500 Internal Server Error", "application/json", "{\"ok\":false,\"reason\":\"rostrum unavailable\"}");
            return;
        };
    };
    switch (outcome) {
        .conflict_exhausted => try respond(conn, "200 OK", "application/json", "{\"ok\":false,\"reason\":\"the house is busy — try again\"}"),
        .created => |lot| {
            if (default_window_secs > 0) {
                model.setWindow(db, lot.lot.lot_no, nowMs() + default_window_secs * 1000) catch {};
            }
            var out: std.ArrayList(u8) = .empty;
            try out.print(arena, "{{\"ok\":true,\"lot\":{d},\"window_secs\":{d}}}", .{ lot.lot.lot_no, default_window_secs });
            try respond(conn, "200 OK", "application/json", out.items);
        },
    }
}

fn handleHouseClose(conn: http.Conn, arena: std.mem.Allocator, req: []const u8, body: []const u8) !void {
    if (!registrar.requireHouse(conn, req)) return;
    const lot_no = jsonInt(body, "lot") orelse {
        try respond(conn, "400 Bad Request", "application/json", "{\"ok\":false,\"reason\":\"lot required\"}");
        return;
    };
    const serial = blk: {
        registrar.web.mutex.lock();
        defer registrar.web.mutex.unlock();
        const tx = registrar.web.client.begin(.read_only) catch {
            try respond(conn, "500 Internal Server Error", "application/json", "{\"ok\":false,\"reason\":\"rostrum unavailable\"}");
            return;
        };
        const found = model.findLotByNo(tx, arena, lot_no) catch null;
        _ = tx.commit(null) catch {};
        break :blk if (found) |f| f.serial else 0;
    };
    if (serial == 0) {
        try respond(conn, "200 OK", "application/json", "{\"ok\":false,\"reason\":\"no such lot\"}");
        return;
    }
    const result = blk: {
        registrar.web.mutex.lock();
        defer registrar.web.mutex.unlock();
        break :blk model.settleLot(registrar.web.client, serial) catch |err| break :blk err;
    };
    if (@as(anyerror!model.SettleResult, result)) |res| {
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "{{\"ok\":true,\"status\":{d},\"hammer\":{d}}}", .{ res.status, res.hammer_cents });
        try respond(conn, "200 OK", "application/json", out.items);
    } else |err| {
        const reason = if (err == error.LotNotOpen) "lot is closed" else "the hammer stuck — try again";
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "{{\"ok\":false,\"reason\":\"{s}\"}}", .{reason});
        try respond(conn, "200 OK", "application/json", out.items);
    }
}

fn handleHouseThaw(conn: http.Conn, arena: std.mem.Allocator, req: []const u8, body: []const u8) !void {
    if (!registrar.requireHouse(conn, req)) return;
    const lot_no = jsonInt(body, "lot") orelse {
        try respond(conn, "400 Bad Request", "application/json", "{\"ok\":false,\"reason\":\"lot required\"}");
        return;
    };
    const serial = blk: {
        registrar.web.mutex.lock();
        defer registrar.web.mutex.unlock();
        const tx = registrar.web.client.begin(.read_only) catch {
            try respond(conn, "500 Internal Server Error", "application/json", "{\"ok\":false,\"reason\":\"rostrum unavailable\"}");
            return;
        };
        const found = model.findLotByNo(tx, arena, lot_no) catch null;
        _ = tx.commit(null) catch {};
        break :blk if (found) |f| f.serial else 0;
    };
    if (serial == 0) {
        try respond(conn, "200 OK", "application/json", "{\"ok\":false,\"reason\":\"no such lot\"}");
        return;
    }
    registrar.web.mutex.lock();
    defer registrar.web.mutex.unlock();
    registrar.web.client.thaw(serial) catch {
        try respond(conn, "200 OK", "application/json", "{\"ok\":false,\"reason\":\"could not thaw\"}");
        return;
    };
    try respond(conn, "200 OK", "application/json", "{\"ok\":true}");
}

/// The hammer's pace: once a second, check every open lot's window.
/// Due + no fresh bid → settle (the wire path, so the SOLD stamp and
/// audit trail fire exactly as a manual close). Due + bid inside the
/// soft-close span → push the hammer out.
fn closerThread() void {
    while (true) {
        model.sleepMs(1000);
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        registrar.web.mutex.lock();
        defer registrar.web.mutex.unlock();
        const windows = model.listWindows(db, arena) catch continue;
        for (windows) |w| {
            const tx = registrar.web.client.begin(.read_only) catch continue;
            const lot = (model.findLotByNo(tx, arena, w.lot_no) catch null) orelse {
                _ = tx.commit(null) catch {};
                continue;
            };
            if (lot.lot.status != model.status_open) {
                _ = tx.commit(null) catch {};
                continue;
            }
            var last_bid_ms: i64 = 0;
            const top = model.topBids(tx, arena, lot.serial, 1) catch &[_]model.BidView{};
            if (top.len > 0) last_bid_ms = top[0].bid.created_ms;
            _ = tx.commit(null) catch {};

            const d = model.hammerDecision(nowMs(), w.closes_ms, last_bid_ms);
            if (d.new_closes_ms) |nc| {
                model.noteExtend(db, w.lot_no, nc) catch {};
            } else if (d.close) {
                _ = model.settleLot(registrar.web.client, lot.serial) catch continue;
                var mbuf: [24]u8 = undefined;
                _ = model.fmtMoney(&mbuf, lot.lot.reserve_cents);
            }
        }
    }
}

/// SSE endpoint: push the full board state on every commit (polled
/// in-process at 250ms; at auction scale this is bytes). A comment

// ---------------------------------------------------------------------------
// Entry
// ---------------------------------------------------------------------------

pub fn parseToken(s: []const u8) ?[16]u8 {
    if (s.len == 32) {
        var tok: [16]u8 = undefined;
        var i: usize = 0;
        while (i < 16) : (i += 1) {
            tok[i] = std.fmt.parseInt(u8, s[i * 2 .. i * 2 + 2], 16) catch return null;
        }
        return tok;
    }
    if (s.len > 0 and s.len <= 16) {
        var tok: [16]u8 = @splat(0);
        @memcpy(tok[0..s.len], s);
        return tok;
    }
    return null;
}

pub fn run(io: Io, arena: std.mem.Allocator, args: []const []const u8) !void {
    _ = io;
    var db_path: [:0]const u8 = undefined;
    if (std.c.getenv("HOME")) |h| {
        const home = std.mem.sliceTo(h, 0);
        db_path = try std.fmt.allocPrintSentinel(arena, "{s}/.zom-auction.db", .{home}, 0);
    } else db_path = "auction.db";
    var wire_port: u16 = model.default_wire_port;
    var http_port: u16 = model.default_http_port;
    var token = model.default_token;
    var do_seed = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--db") and i + 1 < args.len) {
            i += 1;
            db_path = try std.fmt.allocPrintSentinel(arena, "{s}", .{args[i]}, 0);
        } else if (eq(a, "--wire") and i + 1 < args.len) {
            i += 1;
            wire_port = std.fmt.parseInt(u16, args[i], 10) catch return badFlag(a);
        } else if (eq(a, "--http") and i + 1 < args.len) {
            i += 1;
            http_port = std.fmt.parseInt(u16, args[i], 10) catch return badFlag(a);
        } else if (eq(a, "--token") and i + 1 < args.len) {
            i += 1;
            token = parseToken(args[i]) orelse return badFlag(a);
        } else if (eq(a, "--seed")) {
            do_seed = true;
        } else if (eq(a, "--house-pass") and i + 1 < args.len) {
            i += 1;
            registrar.house_pass = args[i];
        } else if (eq(a, "--window-secs") and i + 1 < args.len) {
            i += 1;
            default_window_secs = std.fmt.parseInt(i64, args[i], 10) catch return badFlag(a);
        } else return badFlag(a);
    }

    // 1) Embedded database (durable, event-logged).
    db = try zom.Database.open(std.heap.page_allocator, db_path, .{ .event_log = .default });
    try model.registerClasses(db);
    try model.ensureHouse(db);
    session = db.session();

    // 2) Wire authority + settle method.
    const server = zom.Server.startOn(std.heap.page_allocator, db, token, wire_port) catch |err| switch (err) {
        error.ListenFailed => {
            std.debug.print("cannot bind wire port {d} — is another house running?\n", .{wire_port});
            return;
        },
        else => return err,
    };
    try server.registerMethod(.{ .method_id = model.method_settle, .transaction_mode = .read_write, .run = settleRun });
    registrar.web.sessions = std.StringHashMap(registrar.WebSession).init(std.heap.page_allocator);
    registrar.web.client = zom.Client.connect(std.heap.page_allocator, "127.0.0.1", wire_port, token) catch {
        std.debug.print("cannot open loopback bid client on {d}\n", .{wire_port});
        return;
    };
    const closer = std.Thread.spawn(.{}, closerThread, .{}) catch {
        std.debug.print("cannot start the closer thread\n", .{});
        return;
    };
    closer.detach();
    if (do_seed) {
        seedDemoLots() catch |err| std.debug.print("seed skipped ({s})\n", .{@errorName(err)});
        // The seeded floor joins the pacing when windows are enabled.
        if (default_window_secs > 0) {
            const closes_at = nowMs() + default_window_secs * 1000;
            var lot_no: i64 = 1;
            while (lot_no <= 3) : (lot_no += 1) {
                model.setWindow(db, lot_no, closes_at) catch {};
            }
        }
    }

    // 3) HTTP live board reading the embedded database.
    const http_listener = http.Listener.open(http_port) catch {
        std.debug.print("cannot bind http port {d}\n", .{http_port});
        return;
    };

    const info = try db.inspect();
    std.debug.print(
        \\
        \\hammer — zom auction house authority
        \\  wire   : 127.0.0.1:{d}  (auth token required)
        \\  board  : http://127.0.0.1:{d}
        \\  db     : {s}
        \\  objects: {d}  commits: {d}  incarnation: {d}
        \\  events : {s}.events.log
        \\  rostrum: house sign-in passphrase "{s}" · lots close after {d}s (soft close +{d}s)
        \\
    , .{ server.port(), http_port, db_path, info.objects, info.commit_seq, info.incarnation, db_path, registrar.house_pass, default_window_secs, @divTrunc(model.soft_close_ms, 1000) });

    // Serve HTTP until killed (thread per connection; the wire authority
    // runs its own accept thread).
    while (true) {
        const conn = http_listener.accept() catch continue;
        const thread = std.Thread.spawn(.{}, httpThread, .{conn}) catch {
            conn.close();
            continue;
        };
        thread.detach();
    }
}

fn httpThread(conn: http.Conn) void {
    defer conn.close();
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    handleHttp(conn, arena_state.allocator()) catch {};
}

fn badFlag(a: []const u8) error{Usage} {
    std.debug.print("unknown or malformed flag: {s}\n", .{a});
    return error.Usage;
}

/// Flag-error helper shared with the consoles.
pub fn badFlagPub(a: []const u8) error{Usage} {
    return badFlag(a);
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
