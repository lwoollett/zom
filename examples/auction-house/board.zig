//! board.zig — the live board: the embedded HTML page, the SSE stream
//! that pushes full floor state on every commit, and the JSON snapshot
//! the board (and /api/state callers) read from the embedded database.

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");
const http = zom.net;
const serve = @import("serve.zig");

pub fn streamSse(conn: http.Conn) !void {
    var hdr: [256]u8 = undefined;
    const head = try std.fmt.bufPrint(&hdr, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", .{});
    try conn.sendAll(head);
    var last_seq: u64 = 0;
    var last_send_ns: u128 = zom.monotonicNanos();
    var first = true;
    while (true) {
        var tarena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer tarena.deinit();
        const info = serve.db.inspect() catch break;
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

pub fn jsonEscape(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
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
pub fn stateJson(alloc: std.mem.Allocator) ![]const u8 {
    var s = serve.db.session();
    defer s.deinit();
    var tx = try s.begin(.read_only);
    defer tx.deinit();

    var out: std.ArrayList(u8) = .empty;
    try out.print(alloc, "{{\"now\":{d},\"lots\":[", .{serve.nowMs()});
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
        // The floor for the next bid: top + min step once bidding starts,
        // the reserve on an untouched lot.
        const top_cents: i64 = blk: {
            var tit = try tx.mkIter(lot, model.Bid, .lot);
            const top_entry = tit.next() orelse break :blk 0;
            break :blk -top_entry.key;
        };
        const floor: i64 = if (top_cents > 0)
            top_cents + model.min_increment_cents
        else
            try tx.get(lot, .reserve_cents);
        const window: ?model.Window = model.windowForLot(&tx, entry.key) catch null;
        const closes_json: []const u8 = if (window) |w|
            try std.fmt.allocPrint(alloc, "{d}", .{w.closes_ms})
        else
            "null";
        try out.print(alloc, "],\"top\":{d},\"next\":{d},\"closes\":{s}}}", .{ top_cents, floor, closes_json });
    }
    try out.appendSlice(alloc, "]}");
    _ = try tx.commit();
    return out.items;
}
pub const board_html =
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
    \\  /* the registrar's desk + web bidding */
    \\  .mhead-right { text-align: right; }
    \\  .userline { margin-top: 5px; font-family: var(--mono); font-size: 12px; color: var(--ink-2); }
    \\  .userline .pname { letter-spacing: 0.06em; }
    \\  .userline .pname .no { color: var(--oxblood); }
    \\  .tbtn { font: inherit; font-size: 12px; letter-spacing: 0.14em; background: none;
    \\    border: none; padding: 0; color: var(--ink-2); cursor: pointer; }
    \\  .tbtn:hover { color: var(--oxblood); text-decoration: underline; text-underline-offset: 3px; }
    \\  .tbtn:focus-visible, input:focus-visible { outline: 1px solid var(--oxblood); outline-offset: 3px; }
    \\  .desk { padding: 26px 0 30px; border-bottom: 1px solid var(--hairline); }
    \\  .desk[hidden] { display: none; }
    \\  .desk form { max-width: 430px; }
    \\  .deskhead { display: flex; justify-content: space-between; align-items: baseline; gap: 16px; }
    \\  .dtitle { font-style: italic; font-size: 17px; }
    \\  .dmode { font-size: 12px; color: var(--ink-2); font-family: var(--mono); }
    \\  .field { display: flex; align-items: baseline; gap: 14px; margin-top: 16px; }
    \\  .flabel { flex: none; width: 96px; font-size: 11px; letter-spacing: 0.24em; color: var(--ink-2); }
    \\  .field input { flex: 1; font: inherit; font-family: var(--mono); font-size: 14px; color: var(--ink);
    \\    background: transparent; border: none; border-bottom: 1px solid var(--hairline);
    \\    border-radius: 0; padding: 4px 2px; caret-color: var(--oxblood); }
    \\  .field input:focus { outline: none; border-bottom-color: var(--oxblood); }
    \\  .frow { display: flex; gap: 22px; margin-top: 22px; align-items: baseline; }
    \\  .tbtn.go { font-size: 13px; letter-spacing: 0.2em; color: var(--oxblood); }
    \\  .dmsg { margin-top: 14px; font-size: 13px; }
    \\  .dmsg.bad { color: var(--oxblood); font-style: italic; }
    \\  .dmsg.good { color: var(--ink-2); font-style: italic; }
    \\
    \\  /* the bid pane: writing your bid on the ledger line */
    \\  .bidform { display: flex; align-items: baseline; gap: 10px; margin-top: 12px;
    \\    font-family: var(--mono); font-size: 13px; }
    \\  .bidform .yl { color: var(--ink-2); flex: none; }
    \\  .bidform .money { position: relative; flex: none; }
    \\  .bidform .money::before { content: "$"; position: absolute; left: 2px; color: var(--ink-2); }
    \\  .bidform input { width: 9.5ch; font: inherit; color: var(--ink); background: transparent;
    \\    border: none; border-bottom: 1px dotted var(--hairline); border-radius: 0;
    \\    padding: 2px 2px 2px 13px; text-align: right; caret-color: var(--oxblood); }
    \\  .bidform input:focus { outline: none; border-bottom-style: solid; border-bottom-color: var(--oxblood); }
    \\  .bidform .hint { color: var(--ink-2); font-size: 12px; }
    \\  .bidform .raise { font: inherit; font-size: 11px; letter-spacing: 0.2em; color: var(--oxblood);
    \\    background: transparent; border: 1px solid var(--oxblood); border-radius: 0;
    \\    padding: 3px 12px; cursor: pointer; }
    \\  .bidform .raise:hover { background: var(--oxblood); color: var(--paper); }
    \\  .bidform .raise:active { transform: translateY(1px); }
    \\  .bidform .raise:disabled { opacity: 0.45; cursor: default; }
    \\  .bidform .raise:focus-visible { outline: 1px solid var(--oxblood); outline-offset: 3px; }
    \\  .bmsg { margin-top: 8px; font-size: 12.5px; font-family: var(--mono); }
    \\  .bmsg.bad { color: var(--oxblood); font-style: italic; }
    \\  .bmsg.good { color: var(--ink-2); font-style: italic; }
    \\  /* the rostrum: countdown + house controls */
    \\  .price .count { font-family: var(--mono); font-size: 11.5px; letter-spacing: 0.08em;
    \\    color: var(--ink-2); margin-top: 8px; }
    \\  .price .count.soon { color: var(--oxblood); font-weight: 600; }
    \\  .lotctl { grid-column: 3; margin-top: 14px; display: flex; gap: 14px; justify-content: flex-end; }
    \\  .lotctl .tbtn { font-size: 11px; letter-spacing: 0.18em; }
    \\  .desk .paddles-list { margin-top: 20px; font-family: var(--mono); font-size: 12.5px;
    \\    color: var(--ink-2); border-top: 1px solid var(--hairline); padding-top: 12px; }
    \\  .desk .paddles-list .pl { padding: 2px 0; }
    \\  .desk .paddles-list .pl b { color: var(--oxblood); font-weight: 400; }
    \\  .desk .subhead { font-size: 11px; letter-spacing: 0.24em; color: var(--ink-2); margin-top: 4px; }
    \\@media (max-width: 700px) {
    \\  .price { flex-wrap: wrap; row-gap: 4px; }
    \\  .price .count { flex-basis: 100%; text-align: left; margin-top: 2px; }
    \\  .lotctl { grid-column: 1; margin-top: 8px; }
    \\  .bidform { flex-wrap: wrap; row-gap: 8px; }
    \\  .bidform .yl { display: none; }
    \\  .bidform input { width: 8.5ch; }
    \\  .bidform .hint { margin-left: auto; }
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
    \\    <div class="mhead-right">
    \\      <div class="liveline" id="live"><span class="dot"></span><span id="livetext">connecting</span></div>
    \\      <div class="userline" id="userline"></div>
    \\    </div>
    \\  </header>
    \\  <div class="rule-double"></div>
    \\  <div class="desk" id="desk" hidden>
    \\    <form id="deskform" novalidate>
    \\      <div class="deskhead">
    \\        <span class="dtitle" id="desktitle">the registrar</span>
    \\        <span class="dmode" id="deskmode"></span>
    \\      </div>
    \\      <label class="field"><span class="flabel">paddle name</span>
    \\        <input id="f-name" autocomplete="username" spellcheck="false" maxlength="24"></label>
    \\      <label class="field"><span class="flabel">passphrase</span>
    \\        <input id="f-pass" type="password" autocomplete="current-password" maxlength="72"></label>
    \\      <div class="frow">
    \\        <button class="tbtn go" id="deskgo" type="submit">collect your paddle</button>
    \\        <button class="tbtn" id="deskclose" type="button">close</button>
    \\      </div>
    \\      <div class="dmsg" id="deskmsg" hidden></div>
    \\    </form>
    \\    <form id="deskhouse" novalidate hidden>
    \\      <div class="deskhead">
    \\        <span class="dtitle">the rostrum</span>
    \\        <span class="subhead">the auctioneer's desk</span>
    \\      </div>
    \\      <div id="housepass" hidden>
    \\        <label class="field"><span class="flabel">house passphrase</span>
    \\          <input id="h-pass" type="password" autocomplete="current-password"></label>
    \\        <div class="frow">
    \\          <button class="tbtn go" type="submit">take the rostrum</button>
    \\          <button class="tbtn" type="button" id="houseclose1">close</button>
    \\        </div>
    \\      </div>
    \\      <div id="houseconsign" hidden>
    \\        <label class="field"><span class="flabel">title</span>
    \\          <input id="h-title" maxlength="80" placeholder="Regency mirror, 1810"></label>
    \\        <label class="field"><span class="flabel">description</span>
    \\          <input id="h-desc" maxlength="80" placeholder="giltwood, original plate"></label>
    \\        <label class="field"><span class="flabel">reserve</span>
    \\          <input id="h-reserve" inputmode="decimal" placeholder="250.00"></label>
    \\        <div class="frow">
    \\          <button class="tbtn go" type="submit">consign the lot</button>
    \\          <button class="tbtn" type="button" id="houseclose2">close</button>
    \\        </div>
    \\      </div>
    \\      <div class="paddles-list" id="paddleslist" hidden></div>
    \\      <div class="dmsg" id="housemsg" hidden></div>
    \\    </form>
    \\  </div>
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
    \\  serverOffset = state.now - Date.now();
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
    \\  bidPane(sec, lot);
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
    \\  countdown(sec, lot);
    \\  houseControls(sec, lot);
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
    \\// ---------------------------------------------------------------------------
    \\// Paddles: the registrar, the user line, and the web bid panes.
    \\// ---------------------------------------------------------------------------
    \\let me = { signed_in: false };
    \\let deskMode = "register";
    \\
    \\const esc = t => String(t).replace(/[&<>"']/g, c =>
    \\  ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
    \\const dollars = c => (c / 100).toFixed(2);
    \\
    \\async function loadMe() {
    \\  try { me = await (await fetch("/api/auth/me")).json(); }
    \\  catch { me = { signed_in: false }; }
    \\  renderUserline();
    \\}
    \\
    \\function renderUserline() {
    \\  const el = document.getElementById("userline");
    \\  if (me.signed_in && me.is_house) {
    \\    el.innerHTML = '<span class="pname"><span class="no">the rostrum</span></span>' +
    \\      ' <button class="tbtn" id="consignopen">consign</button>' +
    \\      ' <button class="tbtn" id="signout">sign out</button>';
    \\    document.getElementById("consignopen").onclick = () => openDesk("house");
    \\    document.getElementById("signout").onclick = async () => {
    \\      await fetch("/api/auth/logout", { method: "POST" });
    \\      me = { signed_in: false };
    \\      renderUserline();
    \\      reconcile();
    \\    };
    \\  } else if (me.signed_in) {
    \\    el.innerHTML = '<span class="pname"><span class="no">\u{2116} ' + roman(me.paddle_no) +
    \\      '</span> \u{00b7} ' + esc(me.name) + '</span>' +
    \\      ' <button class="tbtn" id="signout">sign out</button>';
    \\    el.classList.remove("fresh"); void el.offsetWidth; el.classList.add("fresh");
    \\    document.getElementById("signout").onclick = async () => {
    \\      await fetch("/api/auth/logout", { method: "POST" });
    \\      me = { signed_in: false };
    \\      renderUserline();
    \\      reconcile();
    \\    };
    \\  } else {
    \\    el.innerHTML = '<button class="tbtn" id="openreg">collect a paddle</button>' +
    \\      ' <span>\u{00b7}</span> <button class="tbtn" id="opensign">sign in</button>' +
    \\      ' <span>\u{00b7}</span> <button class="tbtn" id="openhouse">the rostrum</button>';
    \\    document.getElementById("openreg").onclick = () => openDesk("register");
    \\    document.getElementById("opensign").onclick = () => openDesk("login");
    \\    document.getElementById("openhouse").onclick = () => openDesk("house");
    \\  }
    \\}
    \\
    \\function openDesk(mode) {
    \\  deskMode = mode;
    \\  const desk = document.getElementById("desk");
    \\  desk.hidden = false;
    \\  const authForm = document.getElementById("deskform");
    \\  const houseForm = document.getElementById("deskhouse");
    \\  const msg = document.getElementById("deskmsg");
    \\  msg.hidden = true; msg.textContent = "";
    \\  if (mode === "house") {
    \\    authForm.hidden = true;
    \\    houseForm.hidden = false;
    \\    const signed = me.signed_in && me.is_house;
    \\    document.getElementById("housepass").hidden = signed;
    \\    document.getElementById("houseconsign").hidden = !signed;
    \\    const hm = document.getElementById("housemsg");
    \\    hm.hidden = true; hm.textContent = "";
    \\    if (signed) loadPaddles(); else document.getElementById("h-pass").focus();
    \\  } else {
    \\    authForm.hidden = false;
    \\    houseForm.hidden = true;
    \\    const go = document.getElementById("deskgo");
    \\    go.textContent = mode === "register" ? "collect your paddle" : "sign in";
    \\    document.getElementById("deskmode").innerHTML = mode === "register"
    \\      ? 'have a paddle? <button class="tbtn" id="modetoggle" type="button">sign in</button>'
    \\      : 'no paddle yet? <button class="tbtn" id="modetoggle" type="button">collect one</button>';
    \\    document.getElementById("modetoggle").onclick = () => openDesk(mode === "register" ? "login" : "register");
    \\    document.getElementById("f-name").focus();
    \\  }
    \\}
    \\
    \\function deskMsg(text, good) {
    \\  const msg = document.getElementById("deskmsg");
    \\  msg.hidden = false;
    \\  msg.textContent = text;
    \\  msg.className = "dmsg " + (good ? "good" : "bad");
    \\}
    \\
    \\async function deskSubmit(e) {
    \\  e.preventDefault();
    \\  const name = document.getElementById("f-name").value.trim();
    \\  const pass = document.getElementById("f-pass").value;
    \\  if (name.length < 2) return deskMsg("paddle names are 2-24 letters, digits, - or _", false);
    \\  if (pass.length < 6) return deskMsg("passphrase needs at least 6 characters", false);
    \\  const go = document.getElementById("deskgo");
    \\  go.disabled = true;
    \\  try {
    \\    const r = await fetch("/api/auth/" + (deskMode === "register" ? "register" : "login"),
    \\      { method: "POST", headers: { "Content-Type": "application/json" },
    \\        body: JSON.stringify({ name: name, passphrase: pass }) });
    \\    const j = await r.json();
    \\    if (j.ok) {
    \\      me = { signed_in: true, name: j.name, paddle_no: j.paddle_no };
    \\      document.getElementById("desk").hidden = true;
    \\      document.getElementById("f-pass").value = "";
    \\      renderUserline();
    \\      reconcile();
    \\    } else {
    \\      deskMsg(j.reason || "the registrar declined", false);
    \\    }
    \\  } catch {
    \\    deskMsg("the registrar is unreachable — try again", false);
    \\  }
    \\  go.disabled = false;
    \\}
    \\
    \\// The bid pane lives on the ledger line: your bid is written on the
    \\// dotted leader. It persists across stream re-renders; the floor hint
    \\// follows the lot, the input only moves when the user has not typed.
    \\function bidPane(sec, lot) {
    \\  const tw = sec.querySelector(".title-wrap");
    \\  const want = me.signed_in && lot.status === 0;
    \\  let bf = tw.querySelector(".bidform");
    \\  if (!want) { if (bf) bf.remove(); const bmsg = tw.querySelector(".bmsg"); if (bmsg) bmsg.remove(); return; }
    \\  if (!bf) {
    \\    bf = document.createElement("form");
    \\    bf.className = "bidform";
    \\    bf.innerHTML = '<span class="yl">your paddle</span>' +
    \\      '<span class="money"><input inputmode="decimal" aria-label="your bid in dollars" spellcheck="false"></span>' +
    \\      '<button class="raise" type="submit">raise</button>' +
    \\      '<span class="hint"></span>';
    \\    const inp = bf.querySelector("input");
    \\    inp.addEventListener("input", () => { inp.dataset.dirty = "1"; });
    \\    bf.addEventListener("submit", e => submitBid(e, bf, sec));
    \\    tw.appendChild(bf);
    \\  }
    \\  bf.dataset.lot = lot.no;
    \\  bf.dataset.floor = lot.next;
    \\  bf.querySelector(".hint").textContent = "next " + money(lot.next);
    \\  const inp = bf.querySelector("input");
    \\  if (!inp.dataset.dirty) inp.value = dollars(lot.next);
    \\  let bmsg = tw.querySelector(".bmsg");
    \\  if (!bmsg) {
    \\    bmsg = document.createElement("div");
    \\    bmsg.className = "bmsg";
    \\    bmsg.hidden = true;
    \\    tw.appendChild(bmsg);
    \\  }
    \\}
    \\
    \\async function submitBid(e, bf, sec) {
    \\  e.preventDefault();
    \\  const inp = bf.querySelector("input");
    \\  const btn = bf.querySelector(".raise");
    \\  const tw = sec.querySelector(".title-wrap");
    \\  const bmsg = tw.querySelector(".bmsg");
    \\  const amount = Math.round(parseFloat(String(inp.value).replace(/,/g, "")) * 100);
    \\  if (!Number.isFinite(amount) || amount <= 0) {
    \\    bmsg.hidden = false; bmsg.className = "bmsg bad"; bmsg.textContent = "write a number — like 1200 or 1200.50";
    \\    return;
    \\  }
    \\  btn.disabled = true;
    \\  bmsg.hidden = true;
    \\  try {
    \\    const r = await fetch("/api/bid", {
    \\      method: "POST", headers: { "Content-Type": "application/json" },
    \\      body: JSON.stringify({ lot: +bf.dataset.lot, amount_cents: amount }),
    \\    });
    \\    const j = await r.json();
    \\    if (j.ok) {
    \\      delete inp.dataset.dirty;
    \\      bmsg.hidden = false; bmsg.className = "bmsg good";
    \\      bmsg.textContent = "bid accepted \u2014 paddle \u{2116} " + roman(me.paddle_no);
    \\    } else {
    \\      bmsg.hidden = false; bmsg.className = "bmsg bad";
    \\      bmsg.textContent = j.reason || "the floor declined";
    \\      if (j.reason && j.reason.indexOf("at least") !== -1) delete inp.dataset.dirty;
    \\    }
    \\  } catch {
    \\    bmsg.hidden = false; bmsg.className = "bmsg bad";
    \\    bmsg.textContent = "the floor is unreachable \u2014 try again";
    \\  }
    \\  btn.disabled = false;
    \\}
    \\// ---------------------------------------------------------------------------
    \\// The rostrum: house sign-in, consignment, close/thaw, countdown.
    \\// ---------------------------------------------------------------------------
    \\let serverOffset = 0;
    \\
    \\async function houseSubmit(e) {
    \\  e.preventDefault();
    \\  const pass = document.getElementById("h-pass").value;
    \\  const hm = document.getElementById("housemsg");
    \\  if (pass.length < 1) return;
    \\  try {
    \\    const r = await fetch("/api/auth/house", {
    \\      method: "POST", headers: { "Content-Type": "application/json" },
    \\      body: JSON.stringify({ passphrase: pass }),
    \\    });
    \\    const j = await r.json();
    \\    if (j.ok) {
    \\      me = { signed_in: true, is_house: true, name: "the rostrum", paddle_no: 0 };
    \\      renderUserline();
    \\      openDesk("house");
    \\      reconcile();
    \\    } else {
    \\      hm.hidden = false; hm.className = "dmsg bad"; hm.textContent = j.reason;
    \\    }
    \\  } catch {
    \\    hm.hidden = false; hm.className = "dmsg bad"; hm.textContent = "the rostrum is unreachable";
    \\  }
    \\}
    \\
    \\async function consignSubmit(e) {
    \\  e.preventDefault();
    \\  const hm = document.getElementById("housemsg");
    \\  const title = document.getElementById("h-title").value.trim();
    \\  const desc = document.getElementById("h-desc").value.trim();
    \\  const reserve = Math.round(parseFloat(String(document.getElementById("h-reserve").value).replace(/,/g, "")) * 100);
    \\  if (title.length < 1) { hm.hidden = false; hm.className = "dmsg bad"; hm.textContent = "give the lot a title"; return; }
    \\  if (!Number.isFinite(reserve) || reserve < 0) { hm.hidden = false; hm.className = "dmsg bad"; hm.textContent = "reserve like 250.00"; return; }
    \\  hm.hidden = true;
    \\  try {
    \\    const r = await fetch("/api/house/consign", {
    \\      method: "POST", headers: { "Content-Type": "application/json" },
    \\      body: JSON.stringify({ title: title, desc: desc, reserve_cents: reserve }),
    \\    });
    \\    const j = await r.json();
    \\    hm.hidden = false;
    \\    if (j.ok) {
    \\      hm.className = "dmsg good";
    \\      hm.textContent = "lot " + roman(j.lot) + " consigned \u2014 window " + (j.window_secs > 0 ? Math.round(j.window_secs / 60) + " min" : "manual close");
    \\      document.getElementById("h-title").value = "";
    \\      document.getElementById("h-desc").value = "";
    \\      document.getElementById("h-reserve").value = "";
    \\    } else {
    \\      hm.className = "dmsg bad"; hm.textContent = j.reason;
    \\    }
    \\  } catch {
    \\    hm.hidden = false; hm.className = "dmsg bad"; hm.textContent = "the rostrum is unreachable";
    \\  }
    \\}
    \\
    \\async function loadPaddles() {
    \\  const el = document.getElementById("paddleslist");
    \\  el.hidden = false;
    \\  el.textContent = "paddles\u2026";
    \\  try {
    \\    const j = await (await fetch("/api/paddles")).json();
    \\    if (!j.ok) { el.hidden = true; return; }
    \\    el.innerHTML = j.paddles.length
    \\      ? "paddles collected \u2014 " + j.paddles.map(p =>
    \\          '<div class="pl"><b>\u{2116} ' + roman(p.paddle_no) + "</b> \u{00b7} " + esc(p.name) + "</div>").join("")
    \\      : "no paddles collected yet \u2014 the registrar is open";
    \\  } catch { el.textContent = "paddles unavailable"; }
    \\}
    \\
    \\async function houseAct(kind, lot_no) {
    \\  try {
    \\    const r = await fetch("/api/house/" + kind, {
    \\      method: "POST", headers: { "Content-Type": "application/json" },
    \\      body: JSON.stringify({ lot: lot_no }),
    \\    });
    \\    const j = await r.json();
    \\    if (!j.ok && j.reason) console.warn(kind + " " + lot_no + ": " + j.reason);
    \\  } catch { /* the stream will tell the truth */ }
    \\  reconcile();
    \\}
    \\
    \\function houseControls(sec, lot) {
    \\  let ctl = sec.querySelector(".lotctl");
    \\  if (!(me.signed_in && me.is_house)) { if (ctl) ctl.remove(); return; }
    \\  if (!ctl) {
    \\    ctl = document.createElement("div");
    \\    ctl.className = "lotctl";
    \\    sec.appendChild(ctl);
    \\  }
    \\  if (lot.status === 0) {
    \\    ctl.innerHTML = '<button class="tbtn" data-act="close">bring the hammer down</button>';
    \\  } else {
    \\    ctl.innerHTML = '<button class="tbtn" data-act="thaw">thaw \u00b7 reopen for edits</button>';
    \\  }
    \\  ctl.querySelector("button").onclick = () => houseAct(ctl.querySelector("button").dataset.act, lot.no);
    \\}
    \\
    \\function countdown(sec, lot) {
    \\  const price = sec.querySelector(".price");
    \\  if (!price) return;
    \\  let count = price.querySelector(".count");
    \\  if (lot.status !== 0 || !lot.closes) { if (count) count.remove(); return; }
    \\  if (!count) {
    \\    count = document.createElement("div");
    \\    count.className = "count";
    \\    price.appendChild(count);
    \\  }
    \\  count.dataset.closes = lot.closes;
    \\  tickCount(count);
    \\}
    \\
    \\function tickCount(el) {
    \\  const closes = +el.dataset.closes;
    \\  const left = Math.round((closes - (Date.now() + serverOffset)) / 1000);
    \\  const m = Math.max(0, Math.floor(left / 60));
    \\  const sec2 = Math.max(0, left % 60);
    \\  const t = m + ":" + (sec2 < 10 ? "0" : "") + sec2;
    \\  if (left <= 0) {
    \\    el.textContent = "calling it\u2026";
    \\    el.classList.add("soon");
    \\  } else if (left <= 10) {
    \\    el.textContent = "going twice \u2014 " + t;
    \\    el.classList.add("soon");
    \\  } else if (left <= 30) {
    \\    el.textContent = "going once \u2014 " + t;
    \\    el.classList.add("soon");
    \\  } else {
    \\    el.textContent = "closes " + t;
    \\    el.classList.remove("soon");
    \\  }
    \\}
    \\
    \\setInterval(() => {
    \\  document.querySelectorAll(".count").forEach(tickCount);
    \\}, 1000);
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
    \\loadMe();
    \\document.getElementById("deskform").addEventListener("submit", deskSubmit);
    \\document.getElementById("deskhouse").addEventListener("submit", e => {
    \\  if (me.signed_in && me.is_house) consignSubmit(e); else houseSubmit(e);
    \\});
    \\document.getElementById("deskclose").onclick = () => { document.getElementById("desk").hidden = true; };
    \\document.getElementById("houseclose1").onclick = () => { document.getElementById("desk").hidden = true; };
    \\document.getElementById("houseclose2").onclick = () => { document.getElementById("desk").hidden = true; };
    \\</script>
    \\</body>
    \\</html>
;
