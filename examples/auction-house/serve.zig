//! serve.zig — the auction house authority.
//!
//! One process, three responsibilities:
//!   1. embedded zom database (WAL, durable, event-logged),
//!   2. wire-protocol authority (authenticated remote consoles) with the
//!      `settle` server method registered,
//!   3. an HTTP live board reading the same embedded database (the
//!      kanban-web pattern inside the authority process).
//!
//! Run:  zom-auction-house serve [--db PATH] [--wire 7900] [--http 7910]
//!                              [--seed] [--token HEX32]

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const model = @import("model.zig");
const http = zom.net;

// ---------------------------------------------------------------------------
// Shared state
// ---------------------------------------------------------------------------

var db: *zom.Database = undefined;
var session: zom.Session = undefined;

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
    var next = try tx.get(house, .next_lot_no);
    for (items) |it| {
        const lot = model.Lot{
            .title = it.t,
            .description = it.d,
            .reserve_cents = it.r,
            .lot_no = next,
            .created_ms = now,
            .house = house,
        };
        _ = try tx.create(model.Lot, lot);
        next += 1;
    }
    try tx.set(house, .next_lot_no, next);
    _ = house_name;
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

// ---------------------------------------------------------------------------
// HTTP live board (embedded reads, the kanban-web pattern)
// ---------------------------------------------------------------------------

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

    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/api/state")) {
        try respond(conn, "200 OK", "application/json", try stateJson(arena));
        return;
    }
    if (std.mem.eql(u8, method, "GET") and (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html"))) {
        try respond(conn, "200 OK", "text/html; charset=utf-8", board_html);
        return;
    }
    try respond(conn, "404 Not Found", "application/json", "{\"error\":\"not found\"}");
}

fn respond(conn: http.Conn, status: []const u8, content_type: []const u8, body: []const u8) !void {
    var hdr: [256]u8 = undefined;
    const head = try std.fmt.bufPrint(&hdr, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len });
    try conn.sendAll(head);
    try conn.sendAll(body);
}

fn jsonEscape(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            else => {
                if (ch < 0x20) {
                    var tmp: [8]u8 = undefined;
                    const hex = std.fmt.bufPrint(&tmp, "\\u{x:0>4}", .{ch}) catch continue;
                    try out.appendSlice(alloc, hex);
                } else try out.append(alloc, ch);
            },
        }
    }
    return out.items;
}

/// Snapshot of the floor, read through a local read-only transaction.
fn stateJson(alloc: std.mem.Allocator) ![]const u8 {
    var s = db.session();
    defer s.deinit();
    var tx = try s.begin(.read_only);
    defer tx.deinit();

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "{\"lots\":[");
    const house = (try tx.getRoot(model.House, "house")) orelse {
        try out.appendSlice(alloc, "]}");
        _ = try tx.commit();
        return out.items;
    };
    var it = try tx.mkIter(house, model.Lot, .house);
    var first = true;
    while (it.next()) |entry| {
        if (!first) try out.append(alloc, ',');
        first = false;
        const lot = entry.member;
        try out.appendSlice(alloc, "{\"no\":");
        try out.print(alloc, "{d}", .{entry.key});
        try out.appendSlice(alloc, ",\"serial\":");
        try out.print(alloc, "{d}", .{lot.oid.serial});
        try out.appendSlice(alloc, ",\"title\":\"");
        try out.appendSlice(alloc, try jsonEscape(alloc, try tx.get(lot, .title)));
        try out.appendSlice(alloc, "\",\"desc\":\"");
        try out.appendSlice(alloc, try jsonEscape(alloc, try tx.get(lot, .description)));
        try out.appendSlice(alloc, "\",\"reserve\":");
        try out.print(alloc, "{d}", .{try tx.get(lot, .reserve_cents)});
        try out.appendSlice(alloc, ",\"status\":");
        try out.print(alloc, "{d}", .{try tx.get(lot, .status)});
        try out.appendSlice(alloc, ",\"hammer\":");
        try out.print(alloc, "{d}", .{try tx.get(lot, .hammer_cents)});
        try out.appendSlice(alloc, ",\"bids\":[");
        var bit = try tx.mkIter(lot, model.Bid, .lot);
        var shown: usize = 0;
        var bfirst = true;
        while (bit.next()) |bentry| {
            if (shown >= 3) break;
            if (!bfirst) try out.append(alloc, ',');
            bfirst = false;
            shown += 1;
            const bid = bentry.member;
            try out.appendSlice(alloc, "{\"serial\":");
            try out.print(alloc, "{d}", .{bid.oid.serial});
            try out.appendSlice(alloc, ",\"bidder\":\"");
            try out.appendSlice(alloc, try jsonEscape(alloc, try tx.get(bid, .bidder)));
            try out.appendSlice(alloc, "\",\"amount\":");
            try out.print(alloc, "{d}", .{-bentry.key});
            try out.append(alloc, '}');
        }
        try out.appendSlice(alloc, "]}");
    }
    try out.appendSlice(alloc, "]}");
    _ = try tx.commit();
    return out.items;
}

const board_html =
    \\<!DOCTYPE html>
    \\<html><head><title>zom auction house</title>
    \\<style>
    \\* { margin:0; padding:0; box-sizing:border-box; }
    \\body { font-family:-apple-system,'SF Mono',monospace; background:#0f1117; color:#e0e0e0; min-height:100vh; padding:24px; }
    \\h1 { font-size:18px; color:#7aa2f7; margin-bottom:2px; letter-spacing:.5px; }
    \\p.sub { color:#565f89; font-size:12px; margin-bottom:20px; }
    \\#floor { display:flex; flex-wrap:wrap; gap:14px; }
    \\.lot { background:#16161e; border:1px solid #1f2335; border-radius:10px; padding:14px; width:300px; }
    \\.lot .head { display:flex; justify-content:space-between; margin-bottom:6px; }
    \\.lot .no { color:#565f89; font-size:11px; }
    \\.lot h2 { font-size:14px; color:#e0e0e0; }
    \\.lot .desc { color:#565f89; font-size:11px; margin-bottom:8px; min-height:14px; }
    \\.badge { font-size:10px; padding:2px 8px; border-radius:9px; letter-spacing:1px; font-weight:600; }
    \\.open { background:rgba(0,195,179,.15); color:#00c3b3; }
    \\.sold { background:rgba(152,195,121,.15); color:#98c379; }
    \\.passed { background:rgba(224,172,104,.15); color:#e0ac68; }
    \\.price { font-size:12px; color:#565f89; margin-bottom:6px; }
    \\.price b { color:#e0af68; }
    \\.bids { border-top:1px solid #1f2335; padding-top:6px; }
    \\.bid { display:flex; justify-content:space-between; font-size:12px; padding:2px 0; color:#b0b0b0; }
    \\.bid.top { color:#e0af68; }
    \\.bid .who::before { content:'▸ '; color:#565f89; }
    \\footer { margin-top:20px; color:#565f89; font-size:11px; }
    \\#pulse { display:inline-block; width:7px; height:7px; border-radius:50%; background:#00c3b3; margin-right:6px; opacity:.3; transition:opacity .4s; }
    \\</style></head><body>
    \\<h1>hammer — live auction floor</h1>
    \\<p class="sub">embedded zom · wire authority · change stream · <code>zom-auction-house serve</code></p>
    \\<div id="floor"></div>
    \\<footer><span id="pulse"></span><span id="meta"></span></footer>
    \\<script>
    \\let last = '';
    \\const money = c => '$' + (c/100).toLocaleString('en-US', {minimumFractionDigits:2});
    \\async function load() {
    \\  const r = await fetch('/api/state');
    \\  const state = await r.json();
    \\  const el = document.getElementById('floor');
    \\  el.innerHTML = '';
    \\  for (const lot of state.lots) {
    \\    const d = document.createElement('div'); d.className = 'lot';
    \\    const cls = lot.status === 0 ? 'open' : lot.status === 1 ? 'sold' : 'passed';
    \\    const label = lot.status === 0 ? 'OPEN' : lot.status === 1 ? 'SOLD' : 'PASSED';
    \\    let h = '<div class="head"><span class="no">lot #' + lot.no + '</span><span class="badge ' + cls + '">' + label + '</span></div>';
    \\    h += '<h2>' + lot.title + '</h2><div class="desc">' + lot.desc + '</div>';
    \\    h += lot.status === 1
    \\      ? '<div class="price">hammered at <b>' + money(lot.hammer) + '</b> (reserve ' + money(lot.reserve) + ')</div>'
    \\      : '<div class="price">reserve ' + money(lot.reserve) + (lot.bids.length ? ' · top <b>' + money(lot.bids[0].amount) + '</b>' : '') + '</div>';
    \\    h += '<div class="bids">';
    \\    lot.bids.forEach((b, i) => h += '<div class="bid' + (i === 0 ? ' top' : '') + '"><span class="who">' + b.bidder + '</span><span>' + money(b.amount) + '</span></div>');
    \\    if (!lot.bids.length) h += '<div class="bid"><span class="who" style="color:#565f89">no bids yet</span></div>';
    \\    h += '</div>';
    \\    d.innerHTML = h; el.appendChild(d);
    \\  }
    \\  const j = JSON.stringify(state);
    \\  if (j !== last) { const p = document.getElementById('pulse'); p.style.opacity = 1; setTimeout(() => p.style.opacity = .3, 400); }
    \\  last = j;
    \\  document.getElementById('meta').textContent = state.lots.length + ' lots · ' + state.lots.reduce((n, l) => n + l.bids.length, 0) + ' top bids shown';
    \\}
    \\load(); setInterval(load, 2000);
    \\</script></body></html>
;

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
    try server.registerMethod(.{ .method_id = model.method_settle, .require_write = true, .run = settleRun });
    if (do_seed) seedDemoLots() catch |err| std.debug.print("seed skipped ({s})\n", .{@errorName(err)});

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
        \\
    , .{ server.port(), http_port, db_path, info.objects, info.commit_seq, info.incarnation, db_path });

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
