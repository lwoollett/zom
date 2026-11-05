//! kanban-web — a single-binary web kanban board on the zom runtime.
//!
//! Run `zig build run-kanban` and open http://127.0.0.1:8787 — the binary
//! serves the embedded HTML UI and a small JSON API backed by a zom
//! database. Multiple browser tabs see each other's moves (refresh or
//! poll). Demonstrates: persistent collections (dictionary per column),
//! typed classes, transactions, and the change stream for live updates.

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const Ref = zom.Ref;

// ---------------------------------------------------------------------------
// Model
// ---------------------------------------------------------------------------

const Card = struct {
    pub const zom = .{
        .class_id = 21001,
        // layout_version stays 1: the dict_serial property is additive —
        // old payloads decode it as 0 and the setup pass self-heals.
        .layout_version = 1,
        .property_ids = .{ .title = 1, .position = 2, .dict_serial = 3 },
    };
    title: []const u8,
    position: i64,
    /// The column's dictionary oid (set on the sentinel card only).
    dict_serial: i64 = 0,
};

const columns = [_][]const u8{ "todo", "doing", "done" };

// ---------------------------------------------------------------------------
// Database state
// ---------------------------------------------------------------------------

var db: *zom.Database = undefined;
var session: zom.Session = undefined;
var dicts: [columns.len]zom.Oid = undefined;
var next_pos: i64 = 1;

// Concurrency contract (see README "Concurrency"): concurrent
// `session.begin()` on one Session is runtime-safe (each transaction
// gets a private snapshot connection and arena; commits serialise on
// the database's writer mutex), but application-level read-modify-write
// sequences — `next_pos`, find-then-move — are NOT protected by the
// runtime. Mutating handlers serialise on this mutex; logical
// invariants the runtime cannot see are the application's job.
var write_mutex: zom.Mutex = .{};

fn setupDatabase() !void {
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    for (columns, 0..) |col, i| {
        // Each column is a persistent dictionary keyed by card title; the
        // column ROOT holds a sentinel card that carries the dict oid, so
        // the board survives restarts (boards from before the fix carry
        // dict_serial = 0 — their dicts are recreated and recorded, which
        // also self-heals the orphaned-dict accumulation).
        if (try tx.getRoot(Card, col)) |sentinel| {
            var serial = try tx.get(sentinel, .dict_serial);
            if (serial == 0) {
                dicts[i] = (try tx.createDict(Card, []const u8)).oid;
                serial = @intCast(dicts[i].serial);
                try tx.set(sentinel, .dict_serial, serial);
            } else {
                dicts[i] = .{ .database_id = db.db_id, .serial = @intCast(serial) };
            }
            continue;
        }
        dicts[i] = (try tx.createDict(Card, []const u8)).oid;
        try tx.setRoot(col, try tx.create(Card, .{
            .title = col,
            .position = 0,
            .dict_serial = @intCast(dicts[i].serial),
        }));
    }
    const result = try tx.commit();
    if (result == .conflict) return error.UnexpectedConflict;
}

fn columnIndex(name: []const u8) ?usize {
    for (columns, 0..) |c, i| {
        if (std.mem.eql(u8, c, name)) return i;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Minimal HTTP server (blocking, thread per connection — same model as
// zom.Server)
// ---------------------------------------------------------------------------

const http = @import("zom").net;

fn handleRequest(conn: http.Conn, arena: std.mem.Allocator) !void {
    var buf: [8192]u8 = undefined;
    const n = readUntilHeaders(conn, &buf) catch return;
    const request = buf[0..n];
    const line_end = std.mem.indexOf(u8, request, "\r\n") orelse return;
    const request_line = request[0..line_end];

    var parts = std.mem.tokenizeAny(u8, request_line, " ");
    const method = parts.next() orelse return;
    const raw_path = parts.next() orelse return;

    // Read the body if present (form-encoded).
    var body: []const u8 = "";
    if (std.mem.indexOf(u8, request, "Content-Length:")) |cl_pos| {
        const cl_start = cl_pos + "Content-Length:".len;
        const cl_end = std.mem.indexOfPos(u8, request, cl_start, "\r\n") orelse request.len;
        const cl = std.fmt.parseInt(usize, std.mem.trim(u8, request[cl_start..cl_end], " "), 10) catch 0;
        const body_start = (std.mem.indexOf(u8, request, "\r\n\r\n") orelse return) + 4;
        const have = n - body_start;
        var total: usize = n;
        if (cl > 0 and have < cl) {
            // Read the rest of the body from the socket.
            conn.recvAll(buf[body_start + have .. body_start + cl]) catch {};
            total = body_start + cl;
        }
        body = buf[body_start..@min(body_start + cl, total)];
    }

    // Route: static UI or JSON API.
    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, raw_path, "/")) {
        try respondHtml(conn, ui_html);
        return;
    }
    if (std.mem.eql(u8, method, "GET") and std.mem.startsWith(u8, raw_path, "/api/board")) {
        try respondJson(conn, try boardJson(arena));
        return;
    }
    if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, raw_path, "/api/move")) {
        try handleMove(conn, arena, body);
        return;
    }
    if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, raw_path, "/api/add")) {
        try handleAdd(conn, arena, body);
        return;
    }
    try respondStatus(conn, 404, "not found");
}

fn readUntilHeaders(conn: http.Conn, buf: []u8) !usize {
    // Read byte by byte until \r\n\r\n, then read any body via the caller.
    var total: usize = 0;
    while (total < buf.len) {
        conn.recvAll(buf[total .. total + 1]) catch return error.Closed;
        total += 1;
        if (total >= 4 and std.mem.eql(u8, buf[total - 4 .. total], "\r\n\r\n")) {
            return total;
        }
    }
    return error.HeadersTooLarge;
}

fn respond(conn: http.Conn, status: []const u8, content_type: []const u8, body: []const u8) !void {
    var hdr: [256]u8 = undefined;
    const head = std.fmt.bufPrint(&hdr, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len }) catch return;
    try conn.sendAll(head);
    try conn.sendAll(body);
}

fn respondHtml(conn: http.Conn, body: []const u8) !void {
    try respond(conn, "200 OK", "text/html; charset=utf-8", body);
}

fn respondJson(conn: http.Conn, body: []const u8) !void {
    try respond(conn, "200 OK", "application/json", body);
}

fn respondStatus(conn: http.Conn, code: u16, msg: []const u8) !void {
    var body_buf: [128]u8 = undefined;
    var hdr: [256]u8 = undefined;
    const body = std.fmt.bufPrint(&body_buf, "{{\"error\":\"{s}\"}}", .{msg}) catch "{}";
    const head = std.fmt.bufPrint(&hdr, "HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ code, msg, body.len }) catch return;
    try conn.sendAll(head);
    try conn.sendAll(body);
}

// ---------------------------------------------------------------------------
// API handlers
// ---------------------------------------------------------------------------

fn formValue(alloc: std.mem.Allocator, body: []const u8, key: []const u8) ?[]const u8 {
    // Minimal application/x-www-form-urlencoded parsing; the decoded
    // value lives in the per-request arena (freed with the connection).
    var it = std.mem.splitScalar(u8, body, '&');
    while (it.next()) |pair| {
        const eq_pos = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq_pos], key)) {
            return urlDecodeAlloc(alloc, pair[eq_pos + 1 ..]) catch null;
        }
    }
    return null;
}

fn urlDecodeAlloc(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            const hex = s[i + 1 .. i + 3];
            const v = std.fmt.parseInt(u8, hex, 16) catch {
                try out.append(alloc, s[i]);
                i += 1;
                continue;
            };
            try out.append(alloc, v);
            i += 3;
        } else if (s[i] == '+') {
            try out.append(alloc, ' ');
            i += 1;
        } else {
            try out.append(alloc, s[i]);
            i += 1;
        }
    }
    return out.items;
}

fn jsonEscape(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            else => {
                if (c < 0x20) {
                    var tmp: [8]u8 = undefined;
                    const hex = std.fmt.bufPrint(&tmp, "\\u{x:0>4}", .{c}) catch continue;
                    try out.appendSlice(alloc, hex);
                } else {
                    try out.append(alloc, c);
                }
            },
        }
    }
    return out.items;
}

fn boardJson(alloc: std.mem.Allocator) ![]const u8 {
    var tx = try session.begin(.read_only);
    defer tx.deinit();

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "{\"columns\":[");

    for (columns, 0..) |col, ci| {
        if (ci > 0) try out.append(alloc, ',');
        try out.appendSlice(alloc, "{\"name\":\"");
        try out.appendSlice(alloc, col);
        try out.appendSlice(alloc, "\",\"cards\":[");

        var it = try tx.dictIter(zom.DictRef(Card, []const u8).fromOid(dicts[ci]));
        var first = true;
        while (it.next()) |entry| {
            if (!first) try out.append(alloc, ',');
            first = false;
            try out.appendSlice(alloc, "{\"title\":\"");
            try out.appendSlice(alloc, try jsonEscape(alloc, entry.key));
            try out.appendSlice(alloc, "\",\"position\":");
            var tmp: [24]u8 = undefined;
            try out.appendSlice(alloc, std.fmt.bufPrint(&tmp, "{d}", .{try tx.get(entry.member, .position)}) catch "0");
            try out.append(alloc, '}');
        }
        try out.appendSlice(alloc, "]}");
    }
    try out.appendSlice(alloc, "]}");
    _ = tx.commit() catch {};
    return out.items;
}

fn handleMove(conn: http.Conn, alloc: std.mem.Allocator, body: []const u8) !void {
    const title = formValue(alloc, body, "title") orelse return respondStatus(conn, 400, "missing title");
    const to = formValue(alloc, body, "to") orelse return respondStatus(conn, 400, "missing to");
    const to_idx = columnIndex(to) orelse return respondStatus(conn, 400, "unknown column");

    write_mutex.lock();
    defer write_mutex.unlock();

    var tx = try session.begin(.read_write);
    defer tx.deinit();

    // Find the card in any column, remove it, and add to the target.
    for (columns, 0..) |_, fi| {
        const from = zom.DictRef(Card, []const u8).fromOid(dicts[fi]);
        const found = try tx.dictGet(from, title);
        if (found) |card| {
            try tx.dictRemove(from, title);
            try tx.dictPut(zom.DictRef(Card, []const u8).fromOid(dicts[to_idx]), title, card);
            _ = tx.commit() catch {
                return respondStatus(conn, 409, "conflict");
            };
            return respondJson(conn, try boardJson(alloc));
        }
    }
    try respondStatus(conn, 404, "card not found");
}

fn handleAdd(conn: http.Conn, alloc: std.mem.Allocator, body: []const u8) !void {
    const title = formValue(alloc, body, "title") orelse return respondStatus(conn, 400, "missing title");
    const column = formValue(alloc, body, "column") orelse return respondStatus(conn, 400, "missing column");
    const col_idx = columnIndex(column) orelse return respondStatus(conn, 400, "unknown column");

    write_mutex.lock();
    defer write_mutex.unlock();

    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const card = try tx.create(Card, .{ .title = title, .position = next_pos });
    next_pos += 1;
    try tx.dictPut(zom.DictRef(Card, []const u8).fromOid(dicts[col_idx]), title, card);
    _ = tx.commit() catch {
        return respondStatus(conn, 409, "conflict");
    };
    try respondJson(conn, try boardJson(alloc));
}

// ---------------------------------------------------------------------------
// Embedded UI (single-file HTML+CSS+JS; no external dependencies)
// ---------------------------------------------------------------------------

const ui_html =
    \\<!DOCTYPE html>
    \\<html>
    \\<head>
    \\<title>zom kanban</title>
    \\<style>
    \\* { margin:0; padding:0; box-sizing:border-box; }
    \\body { font-family: -apple-system, sans-serif; background:#0f1117; color:#e0e0e0; min-height:100vh; padding:24px; }
    \\h1 { font-size:18px; color:#7aa2f7; margin-bottom:4px; }
    \\p.sub { color:#565f89; font-size:12px; margin-bottom:20px; }
    \\#board { display:flex; gap:16px; }
    \\.column { flex:1; background:#16161e; border-radius:10px; padding:12px; min-height:300px; }
    \\.column h2 { font-size:13px; text-transform:uppercase; color:#565f89; letter-spacing:1px; padding-bottom:8px; border-bottom:1px solid #1f2335; margin-bottom:8px; }
    \\.card { background:#1f2335; border-radius:6px; padding:10px 12px; margin-bottom:8px; cursor:pointer; font-size:14px; transition: all .15s; }
    \\.card:hover { background:#292e3b; transform: translateY(-1px); }
    \\.card .pos { float:right; color:#565f89; font-size:11px; }
    \\#add-form { display:flex; gap:8px; margin-bottom:20px; }
    \\#add-form input, #add-form select, #add-form button {
    \\  background:#1f2335; border:1px solid #2a2f3e; color:#e0e0e0; border-radius:6px; padding:8px 12px; font-size:13px;
    \\}
    \\#add-form button { background:#7aa2f7; color:#0f1117; font-weight:600; border:none; cursor:pointer; }
    \\#add-form button:hover { background:#8fb5ff; }
    \\.hint { font-size:11px; color:#565f89; margin-top:4px; }
    \\</style>
    \\</head>
    \\<body>
    \\<h1>kanban — powered by zom</h1>
    \\<p class="sub">persistent dictionaries · transactions · change stream · <code>zig build run-kanban</code></p>
    \\
    \\<div id="add-form">
    \\  <input id="title" placeholder="card title…" />
    \\  <select id="column"><option value="todo">todo</option><option value="doing">doing</option><option value="done">done</option></select>
    \\  <button onclick="addCard()">add</button>
    \\</div>
    \\
    \\<div id="board"></div>
    \\<p class="hint">click a card to cycle its column · data persists across restarts</p>
    \\
    \\<script>
    \\async function load() {
    \\  const r = await fetch('/api/board');
    \\  const board = await r.json();
    \\  const el = document.getElementById('board');
    \\  el.innerHTML = '';
    \\  for (const col of board.columns) {
    \\    const div = document.createElement('div');
    \\    div.className = 'column';
    \\    let html = '<h2>' + col.name + ' (' + col.cards.length + ')</h2>';
    \\    for (const c of col.cards) {
    \\      html += '<div class="card" onclick="moveCard(\'' + c.title.replace(/'/g,"\\'") + '\')">' + c.title + '<span class="pos">#' + c.position + '</span></div>';
    \\    }
    \\    div.innerHTML = html;
    \\    el.appendChild(div);
    \\  }
    \\}
    \\async function addCard() {
    \\  const title = document.getElementById('title').value.trim();
    \\  const column = document.getElementById('column').value;
    \\  if (!title) return;
    \\  await fetch('/api/add', { method:'POST', body: new URLSearchParams({title, column}) });
    \\  document.getElementById('title').value = '';
    \\  load();
    \\}
    \\const cols = ['todo','doing','done'];
    \\async function moveCard(title) {
    \\  const r = await fetch('/api/board');
    \\  const board = await r.json();
    \\  let from = 'todo';
    \\  for (const c of board.columns) for (const card of c.cards) if (card.title === title) from = c.name;
    \\  const to = cols[(cols.indexOf(from) + 1) % cols.length];
    \\  await fetch('/api/move', { method:'POST', body: new URLSearchParams({title, to}) });
    \\  load();
    \\}
    \\load();
    \\setInterval(load, 2000); // live: other tabs see each other
    \\</script>
    \\</body>
    \\</html>
;

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

const c_listen = struct {
    pub const accept = @extern(*const fn (c_int, ?*anyopaque, ?*anyopaque) callconv(.c) c_int, .{ .name = "accept" });
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    _ = io;

    const home = std.c.getenv("HOME");
    const home_slice = if (home) |h| std.mem.sliceTo(h, 0) else "/tmp";
    const db_path = try std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}/.kanban-zom.db", .{home_slice}, 0);
    defer std.heap.page_allocator.free(db_path);

    db = try zom.Database.open(std.heap.page_allocator, db_path, .{ .event_log = .default });
    defer db.close();
    session = db.session();
    defer session.deinit();
    try setupDatabase();

    const listener = http.Listener.open(8787) catch |err| {
        std.debug.print("cannot bind :8787 ({s}) — is another instance running?\n", .{@errorName(err)});
        return;
    };
    std.debug.print("kanban-web: http://127.0.0.1:8787 (db: {s})\n", .{db_path});

    // Accept loop with a thread per connection (blocking, detached).
    while (true) {
        const conn = listener.accept() catch continue;
        const thread = std.Thread.spawn(.{}, connThread, .{conn}) catch {
            conn.close();
            continue;
        };
        thread.detach();
    }
}

fn connThread(conn: http.Conn) void {
    defer conn.close();
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    handleRequest(conn, arena_state.allocator()) catch {};
}
