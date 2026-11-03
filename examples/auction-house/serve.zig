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
    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/api/stream")) {
        // Server-sent events: full state pushed whenever a commit lands.
        try streamSse(conn);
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
    const head = try std.fmt.bufPrint(&hdr, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len });
    try conn.sendAll(head);
    try conn.sendAll(body);
}

/// SSE endpoint: push the full board state on every commit (polled
/// in-process at 250ms; at auction scale this is bytes). A comment
/// keepalive every ~15s surfaces dead connections as send errors.
fn streamSse(conn: http.Conn) !void {
    var hdr: [256]u8 = undefined;
    const head = try std.fmt.bufPrint(&hdr, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", .{});
    try conn.sendAll(head);
    var last_seq: u64 = 0;
    var last_send_ns: u128 = zom.monotonicNanos();
    var first = true;
    while (true) {
        var tarena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer tarena.deinit();
        const info = db.inspect() catch break;
        const now = zom.monotonicNanos();
        if (first or info.commit_seq != last_seq) {
            last_seq = info.commit_seq;
            last_send_ns = now;
            const json = try stateJson(tarena.allocator());
            try conn.sendAll("event: state\ndata: ");
            try conn.sendAll(json);
            try conn.sendAll("\n\n");
            first = false;
        } else if (now - last_send_ns > 15_000_000_000) {
            try conn.sendAll(": keepalive\n\n");
            last_send_ns = now;
        }
        model.sleepMs(250);
    }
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
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>hammer — the saleroom</title>
    \\<style>
    \\:root {
    \\  --paper: #f6f1e5;
    \\  --paper-deep: #efe8d6;
    \\  --ink: #221d15;
    \\  --ink-2: #6e6455;
    \\  --hairline: #d8cfb8;
    \\  --oxblood: #701f24;
    \\  --serif: "Iowan Old Style", "Palatino Linotype", Palatino, Georgia, serif;
    \\  --mono: "SF Mono", ui-monospace, Menlo, Consolas, monospace;
    \\}
    \\* { margin: 0; padding: 0; box-sizing: border-box; }
    \\html { scrollbar-color: var(--hairline) var(--paper); }
    \\body {
    \\  background: var(--paper); color: var(--ink);
    \\  font-family: var(--serif); font-size: 16px; line-height: 1.5;
    \\  padding: clamp(20px, 4vw, 56px) clamp(18px, 5vw, 40px) 40px;
    \\}
    \\::selection { background: rgba(112, 31, 36, 0.16); }
    \\.sheet { max-width: 920px; margin: 0 auto; }
    \\
    \\/* masthead */
    \\.masthead { display: flex; justify-content: space-between; align-items: baseline; flex-wrap: wrap; gap: 4px 16px; }
    \\.house { font-size: clamp(28px, 4.5vw, 40px); letter-spacing: 0.32em; font-weight: 600; }
    \\.house .tag { display: block; font-size: 15px; font-style: italic; letter-spacing: 0.02em;
    \\  font-weight: 400; color: var(--ink-2); margin-top: 2px; }
    \\.liveline { font-family: var(--mono); font-size: 12px; color: var(--ink-2); white-space: nowrap; }
    \\.liveline .dot { display: inline-block; width: 7px; height: 7px; border-radius: 50%;
    \\  background: var(--oxblood); margin-right: 6px; vertical-align: 1px; }
    \\.liveline.off .dot { background: transparent; box-shadow: inset 0 0 0 1.5px var(--ink-2); }
    \\.liveline.blip .dot { animation: blip 0.5s cubic-bezier(0.16, 1, 0.3, 1); }
    \\@keyframes blip { 0% { box-shadow: 0 0 0 0 rgba(112,31,36,0.35); }
    \\  100% { box-shadow: 0 0 0 9px rgba(112,31,36,0); } }
    \\.rule-double { margin-top: 14px; border-top: 3px solid var(--ink); height: 3px;
    \\  border-bottom: 1px solid var(--ink); }
    \\
    \\/* catalog entries */
    \\.lot { display: grid; grid-template-columns: 84px 1fr 208px; column-gap: 28px;
    \\  padding: 30px 0 34px; border-bottom: 1px solid var(--hairline); }
  \\.lot:first-of-type { padding-top: 36px; }
    \\.lotnum { padding-top: 6px; text-align: right; }
    \\.lotnum .k { font-size: 11px; letter-spacing: 0.24em; color: var(--ink-2); }
    \\.lotnum .n { font-size: 30px; line-height: 1.1; margin-top: 2px; transition: color 0.4s;
  \\font-variant-numeric: oldstyle-nums; }
    \\.lot.changed .lotnum .n { color: var(--oxblood); }
    \\.title-wrap { position: relative; }
    \\.title { font-size: 21px; font-weight: 600; line-height: 1.3; }
    \\.title::after { content: ""; position: absolute; left: 0; bottom: -4px; height: 2px; width: 100%;
    \\  background: var(--oxblood); transform: scaleX(0); transform-origin: left; }
    \\.lot.changed .title::after { animation: sweep 0.7s cubic-bezier(0.16, 1, 0.3, 1); }
    \\@keyframes sweep { from { transform: scaleX(0); } to { transform: scaleX(1); } }
    \\.desc { font-style: italic; color: var(--ink-2); font-size: 15px; margin-top: 3px; max-width: 46ch; }
    \\
    \\/* bid ledger */
    \\.ledger { margin-top: 16px; border-top: 1px solid var(--hairline); padding-top: 8px; }
    \\.row { display: flex; align-items: baseline; gap: 8px; font-family: var(--mono);
    \\  font-size: 13px; padding: 2.5px 0; color: var(--ink); }
    \\.row .mark { width: 9px; color: var(--oxblood); flex: none; }
    \\.row .rank { color: var(--ink-2); width: 14px; flex: none; text-align: right; }
    \\.row .who { flex: none; max-width: 50%; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    \\.row .leader { flex: 1; border-bottom: 1px dotted var(--hairline); transform: translateY(-3px); }
    \\.row .amt { flex: none; font-variant-numeric: tabular-nums; }
    \\.row.won .who, .row.won .amt { color: var(--oxblood); }
    \\.nobids { font-family: var(--mono); font-size: 12px; color: var(--ink-2);
    \\  font-style: normal; padding: 4px 0 1px; }
    \\
    \\/* price block */
    \\.price { text-align: right; padding-top: 4px; }
    \\.price .amount { font-size: 28px; font-variant-numeric: tabular-nums lining-nums; }
    \\.price .label { font-size: 11px; letter-spacing: 0.24em; color: var(--ink-2); margin-top: 2px; }
    \\.price .status { font-size: 12px; letter-spacing: 0.3em; margin-top: 12px; font-weight: 600; }
    \\.status.open { color: var(--ink); }
    \\.status.sold { color: var(--oxblood); }
    \\.status.passed { color: var(--ink-2); font-style: italic; font-weight: 400; }
    \\.lot.sold .price .amount { color: var(--oxblood); }
    \\
    \\/* states */
    \\.empty { padding: 64px 0 40px; text-align: center; }
    \\.empty .big { font-size: 24px; font-style: italic; }
    \\.empty .how { margin-top: 14px; font-family: var(--mono); font-size: 12.5px; color: var(--ink-2); }
    \\.empty .how code { color: var(--ink); }
    \\.colophon { display: flex; justify-content: space-between; gap: 12px; flex-wrap: wrap;
    \\  padding-top: 18px; font-size: 11px; letter-spacing: 0.14em; color: var(--ink-2); }
    \\
    \\/* fresh ink: the row that just arrived dries on the page */
    \\.row.fresh { animation: inkdry 1.8s ease-out; }
    \\@keyframes inkdry { from { background: rgba(112, 31, 36, 0.10); } to { background: transparent; } }
    \\/* FLIP movement applied inline by the script; timing lives here */
    \\.row.moving { transition: transform 0.5s cubic-bezier(0.16, 1, 0.3, 1); will-change: transform; }
    \\/* the hammer falls: SOLD lands as a set stamp */
    \\.status.sold { transform: rotate(-2deg); }
    \\.price .status.stamp { animation: stamp 0.55s cubic-bezier(0.16, 1, 0.3, 1) both; }
    \\@keyframes stamp {
      \\from { transform: scale(1.8) rotate(-7deg); opacity: 0; }
      \\to { transform: scale(1) rotate(-2deg); opacity: 1; }
    \\}
    \\@media (max-width: 700px) {
    \\  .lot { grid-template-columns: 1fr; row-gap: 10px; }
    \\  .lotnum { display: flex; align-items: baseline; gap: 10px; padding-top: 0; }
    \\  .lotnum .n { font-size: 22px; margin-top: 0; }
    \\  .price { text-align: left; display: flex; align-items: baseline; gap: 14px; }
    \\  .price .status { margin-top: 0; margin-left: auto; }
    \\}
    \\@media (prefers-reduced-motion: reduce) {
    \\  .lot.changed .title::after, .liveline.blip .dot { animation: none; }
    \\  .lot.changed .title::after { transform: scaleX(1); }
    \\  .price .status.stamp { animation: none; }
    \\  .row.moving { transition: none; }
    \\}
    \\</style>
    \\</head>
    \\<body>
    \\<div class="sheet">
    \\  <header class="masthead">
    \\    <div class="house">HAMMER<span class="tag">the saleroom — live auction floor</span></div>
    \\    <div class="liveline" id="live"><span class="dot"></span><span id="livetext">connecting</span></div>
    \\  </header>
    \\  <div class="rule-double"></div>
    \\  <main id="floor"></main>
    \\  <footer class="colophon">
    \\    <span>hammer · a live zom auction house</span>
    \\    <span>board streams live from the authority</span>
    \\  </footer>
    \\</div>
    \\<script>
    \\const money = c => "$" + (c / 100).toLocaleString("en-US", { minimumFractionDigits: 2 });
    \\const roman = n => {
    \\  const table = [[1000,"M"],[900,"CM"],[500,"D"],[400,"CD"],[100,"C"],[90,"XC"],
    \\    [50,"L"],[40,"XL"],[10,"X"],[9,"IX"],[5,"V"],[4,"IV"],[1,"I"]];
    \\  let out = "";
    \\  for (const [v, s] of table) while (n >= v) { out += s; n -= v; }
    \\  return out || "—";
    \\};
    \\const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
    \\let sig = {};         // lotNo -> content signature
    \\let lastStatus = {};  // lotNo -> last status
    \\let changes = 0, ever = false;
    \\
    \\const lotSig = l => [l.status, l.hammer, l.bids.map(b => b.serial + ":" + b.amount).join(",")].join("|");
    \\
    \\function ledgerHtml(lot) {
    \\  let h = '<div class="ledger">';
    \\  lot.bids.forEach((b, i) => {
    \\    const won = lot.status === 1 && i === 0;
    \\    h += '<div class="row' + (won ? " won" : "") + '" data-serial="' + b.serial + '">' +
    \\      '<span class="mark">' + (i === 0 ? "●" : "") + '</span>' +
    \\      '<span class="rank">' + (i + 1) + '</span>' +
    \\      '<span class="who">' + b.bidder + '</span><span class="leader"></span>' +
    \\      '<span class="amt">' + money(b.amount) + "</span></div>";
    \\  });
    \\  return h + "</div>";
    \\}
    \\
    \\function render(state) {
    \\  const el = document.getElementById("floor");
    \\  if (!state.lots.length) {
    \\    el.innerHTML = '<div class="empty"><div class="big">The saleroom is empty.</div>' +
    \\      '<div class="how">consign the first lot from the auctioneer console:<br>' +
    \\      '<code>zom-auction-house house</code> &nbsp;→&nbsp; <code>new Title | 120.00 | notes</code></div></div>';
    \\    ever = true; sig = {}; lastStatus = {};
    \\    return;
    \\  }
    \\  const seen = ever;
    \\  let changedAny = false;
    \\  const keys = new Set(state.lots.map(l => "" + l.no));
    \\  for (const sec of [...el.querySelectorAll("section.lot")])
    \\    if (!keys.has(sec.dataset.lot)) sec.remove();
    \\  let cursor = el.firstElementChild;
    \\  for (const lot of state.lots) {
    \\    const key = "" + lot.no;
    \\    const s = lotSig(lot);
    \\    const changed = seen && sig[key] !== undefined && sig[key] !== s;
    \\    if (changed) changedAny = true;
    \\    sig[key] = s;
    \\    let sec = el.querySelector('section.lot[data-lot="' + key + '"]');
    \\    const freshLot = !sec;
    \\    if (!sec) { sec = document.createElement("section"); sec.dataset.lot = key; }
    \\    if (cursor && cursor.dataset.lot === key) cursor = cursor.nextElementSibling;
    \\    else if (cursor) el.insertBefore(sec, cursor);
    \\    else el.appendChild(sec);
    \\    updateLot(sec, lot, changed, freshLot, lastStatus[key]);
    \\    lastStatus[key] = lot.status;
    \\  }
    \\  ever = true;
    \\  if (changedAny) { changes++; blip(); }
    \\  document.getElementById("livetext").textContent =
    \\    "live · " + changes + " change" + (changes === 1 ? "" : "s");
    \\}
    \\
    \\function updateLot(sec, lot, changed, freshLot, prevStatus) {
    \\  const cls = lot.status === 0 ? "open" : lot.status === 1 ? "sold" : "passed";
    \\  sec.className = "lot " + cls + (changed ? " changed" : "");
    \\  if (changed) setTimeout(() => sec.classList.remove("changed"), 1400);
    \\
    \\  let tw = sec.querySelector(".title-wrap");
    \\  if (!tw) {
    \\    tw = document.createElement("div"); tw.className = "title-wrap";
    \\    tw.innerHTML = '<div class="title"></div>';
    \\    sec.appendChild(tw);
    \\  }
    \\  const titleEl = tw.querySelector(".title");
    \\  if (titleEl.textContent !== lot.title) titleEl.textContent = lot.title;
    \\  const descEl = tw.querySelector(".desc");
    \\  if (lot.desc) {
    \\    if (!descEl) {
    \\      const d = document.createElement("div"); d.className = "desc";
    \\      tw.insertBefore(d, tw.querySelector(".ledger"));
    \\      d.textContent = lot.desc;
    \\    } else if (descEl.textContent !== lot.desc) descEl.textContent = lot.desc;
    \\  } else if (descEl) descEl.remove();
    \\
    \\  if (lot.bids.length) {
    \\    const led = tw.querySelector(".ledger");
    \\    const first = new Map();
    \\    if (led && !freshLot)
    \\      led.querySelectorAll(".row").forEach(r => first.set(r.dataset.serial, r.getBoundingClientRect().top));
    \\    const newHtml = ledgerHtml(lot);
    \\    if (led) led.outerHTML = newHtml; else tw.insertAdjacentHTML("beforeend", newHtml);
    \\    if (!freshLot) flipRows(sec, first);
    \\  } else {
    \\    const led = tw.querySelector(".ledger");
    \\    if (led) led.remove();
    \\    const nb = tw.querySelector(".nobids");
    \\    if (lot.status === 0) {
    \\      if (!nb) tw.insertAdjacentHTML("beforeend",
    \\        '<div class="nobids">no bids yet — bidding opens at the reserve</div>');
    \\    } else if (nb) nb.remove();
    \\  }
    \\
    \\  let price = sec.querySelector(".price");
    \\  if (!price) {
    \\    price = document.createElement("div"); price.className = "price";
    \\    price.innerHTML = '<div class="amount"></div><div class="label"></div><div class="status"></div>';
    \\    sec.appendChild(price);
    \\  }
    \\  let amount, label;
    \\  if (lot.status === 1) { amount = lot.hammer; label = "hammer"; }
    \\  else if (lot.bids.length) { amount = lot.bids[0].amount; label = "top bid"; }
    \\  else { amount = lot.reserve; label = "reserve"; }
    \\  price.querySelector(".amount").textContent = money(amount);
    \\  price.querySelector(".label").textContent = label;
    \\  const st = price.querySelector(".status");
    \\  st.textContent = lot.status === 0 ? "OPEN" : lot.status === 1 ? "SOLD" : "PASSED";
    \\  st.className = "status " + cls;
    \\  if (lot.status === 1 && prevStatus === 0) {
    \\    st.classList.add("stamp");
    \\    setTimeout(() => st.classList.remove("stamp"), 700);
    \\  }
    \\
    \\  let num = sec.querySelector(".lotnum");
    \\  if (!num) {
    \\    num = document.createElement("div"); num.className = "lotnum";
    \\    num.innerHTML = '<div class="k">LOT</div><div class="n"></div>';
    \\    sec.insertBefore(num, sec.firstChild);
    \\  }
    \\  num.querySelector(".n").textContent = roman(lot.no);
    \\}
    \\
    \\function flipRows(sec, first) {
    \\  sec.querySelectorAll(".row").forEach(r => {
    \\    const f = first.get(r.dataset.serial);
    \\    if (f === undefined) { r.classList.add("fresh"); return; }
    \\    const d = f - r.getBoundingClientRect().top;
    \\    if (Math.abs(d) < 1 || reduced) return;
    \\    r.style.transition = "none";
    \\    r.style.transform = "translateY(" + d + "px)";
    \\    void r.offsetWidth;
    \\    r.classList.add("moving");
    \\    r.style.transition = "";
    \\    r.style.transform = "";
    \\    r.addEventListener("transitionend", () => r.classList.remove("moving"), { once: true });
    \\  });
    \\}
    \\
    \\let es = null, pollTimer = null;
    \\function connect() {
    \\  es = new EventSource("/api/stream");
    \\  es.addEventListener("state", e => { live(true); render(JSON.parse(e.data)); });
    \\  es.onopen = () => {
    \\    live(true);
    \\    if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
    \\  };
    \\  es.onerror = () => {
    \\    live(false);
    \\    if (!pollTimer) pollTimer = setInterval(reconcile, 2000);
    \\  };
    \\}
    \\function reconcile() {
    \\  fetch("/api/state").then(r => r.json())
    \\    .then(st => { live(true); render(st); })
    \\    .catch(() => live(false));
    \\}
    \\function live(ok) {
    \\  const el = document.getElementById("live");
    \\  el.classList.toggle("off", !ok);
    \\  if (!ok) document.getElementById("livetext").textContent = "connection lost — retrying";
    \\}
    \\function blip() {
    \\  const el = document.getElementById("live");
    \\  el.classList.remove("blip"); void el.offsetWidth; el.classList.add("blip");
    \\}
    \\reconcile();
    \\connect();
    \\</script>
    \\</body>
    \\</html>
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
