//! registrar.zig — the auction house's web face: cookie sessions,
//! paddle registration, sign-in, and browser bidding. Bids travel the
//! same wire path as the terminals (the authority loops back to itself
//! over TCP), so races, floors and freezes behave identically.

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");
const http = zom.net;
const serve = @import("serve.zig");
const board = @import("board.zig");

const bcrypt = std.crypto.pwhash.bcrypt;
pub const web = struct {
    pub var mutex: zom.Mutex = .{};
    pub var client: *zom.Client = undefined;
    pub var sessions: std.StringHashMap(WebSession) = undefined;
};
pub const WebSession = struct {
    serial: u64,
    name: []const u8,
    paddle_no: i64,
    expires_ms: i64,
    is_house: bool = false,
};
pub var house_pass: []const u8 = "rostrum";
const session_ttl_ms: i64 = 12 * 60 * 60 * 1000;
const cookie_name = "hammer";

pub fn setSession(serial: u64, name: []const u8, paddle_no: i64) ![64]u8 {
    var raw: [32]u8 = undefined;
    zom.fillRandomBytes(&raw);
    var hex: [64]u8 = undefined;
    const hc = "0123456789abcdef";
    for (raw, 0..) |b, i| {
        hex[i * 2] = hc[b >> 4];
        hex[i * 2 + 1] = hc[b & 15];
    }
    web.mutex.lock();
    defer web.mutex.unlock();
    const key = try web.sessions.allocator.dupe(u8, &hex);
    try web.sessions.put(key, .{
        .serial = serial,
        .name = try web.sessions.allocator.dupe(u8, name),
        .paddle_no = paddle_no,
        .expires_ms = serve.nowMs() + session_ttl_ms,
    });
    return hex;
}

pub fn setHouseSession() ![64]u8 {
    var raw: [32]u8 = undefined;
    zom.fillRandomBytes(&raw);
    var hex: [64]u8 = undefined;
    const hc = "0123456789abcdef";
    for (raw, 0..) |b, i| {
        hex[i * 2] = hc[b >> 4];
        hex[i * 2 + 1] = hc[b & 15];
    }
    web.mutex.lock();
    defer web.mutex.unlock();
    const key = try web.sessions.allocator.dupe(u8, &hex);
    try web.sessions.put(key, .{
        .serial = 0,
        .name = "the rostrum",
        .paddle_no = 0,
        .expires_ms = serve.nowMs() + session_ttl_ms,
        .is_house = true,
    });
    return hex;
}

/// Resolve the session cookie (if any, if fresh) to a session copy.
pub fn sessionFromReq(req: []const u8) ?WebSession {
    const prefix = "Cookie: " ++ cookie_name ++ "=";
    const i = std.mem.indexOf(u8, req, prefix) orelse return null;
    const rest = req[i + prefix.len ..];
    const end = std.mem.indexOfAny(u8, rest, ";\r\n") orelse rest.len;
    if (end != 64) return null;
    web.mutex.lock();
    defer web.mutex.unlock();
    if (web.sessions.get(rest[0..end])) |sess| {
        if (sess.expires_ms > serve.nowMs()) return sess;
    }
    return null;
}

pub fn removeSession(req: []const u8) void {
    const prefix = "Cookie: " ++ cookie_name ++ "=";
    const i = std.mem.indexOf(u8, req, prefix) orelse return;
    const rest = req[i + prefix.len ..];
    const end = std.mem.indexOfAny(u8, rest, ";\r\n") orelse rest.len;
    if (end != 64) return;
    web.mutex.lock();
    defer web.mutex.unlock();
    if (web.sessions.fetchRemove(rest[0..end])) |kv| {
        web.sessions.allocator.free(kv.key);
    }
}

pub fn cookieHeader(buf: []u8, token: []const u8, clear: bool) []const u8 {
    if (clear) {
        return std.fmt.bufPrint(buf, "{s}=; Max-Age=0; Path=/; HttpOnly; SameSite=Strict", .{cookie_name}) catch "";
    }
    return std.fmt.bufPrint(buf, "{s}={s}; Max-Age={d}; Path=/; HttpOnly; SameSite=Strict", .{ cookie_name, token, @divTrunc(session_ttl_ms, 1000) }) catch "";
}

/// Minimal JSON string-field reader: finds "key":"value" and unescapes

fn validPaddleName(name: []const u8) bool {
    if (name.len < 2 or name.len > 24) return false;
    for (name) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or ch == '-' or ch == '_';
        if (!ok) return false;
    }
    return true;
}

fn hashPassphrase(arena: std.mem.Allocator, pass: []const u8) ![]const u8 {
    var salt: [bcrypt.salt_length]u8 = undefined;
    zom.fillRandomBytes(&salt);
    var hash: [bcrypt.hash_length]u8 = undefined;
    const str = try bcrypt.strHashWithSalt(pass, .{
        .params = .{ .rounds_log = 10, .silently_truncate_password = true },
        .encoding = .crypt,
    }, &hash, salt);
    return try arena.dupe(u8, str);
}

pub fn handleRegister(conn: http.Conn, arena: std.mem.Allocator, req: []const u8, body: []const u8) !void {
    _ = req;
    const name = (try serve.jsonStr(arena, body, "name")) orelse {
        try serve.respond(conn, "400 Bad Request", "application/json", "{\"ok\":false,\"reason\":\"name required\"}");
        return;
    };
    const pass = (try serve.jsonStr(arena, body, "passphrase")) orelse {
        try serve.respond(conn, "400 Bad Request", "application/json", "{\"ok\":false,\"reason\":\"passphrase required\"}");
        return;
    };
    if (!validPaddleName(name)) {
        try serve.respond(conn, "200 OK", "application/json", "{\"ok\":false,\"reason\":\"paddle names are 2-24 letters, digits, - or _\"}");
        return;
    }
    if (pass.len < 6) {
        try serve.respond(conn, "200 OK", "application/json", "{\"ok\":false,\"reason\":\"passphrase needs at least 6 characters\"}");
        return;
    }
    // bcrypt cost stays outside the writer lock.
    const hash = hashPassphrase(arena, pass) catch {
        try serve.respond(conn, "500 Internal Server Error", "application/json", "{\"ok\":false,\"reason\":\"hash failed\"}");
        return;
    };
    const outcome = blk: {
        web.mutex.lock();
        defer web.mutex.unlock();
        break :blk model.registerUser(serve.db, arena, name, hash) catch {
            try serve.respond(conn, "500 Internal Server Error", "application/json", "{\"ok\":false,\"reason\":\"registrar unavailable\"}");
            return;
        };
    };
    switch (outcome) {
        .name_taken => try serve.respond(conn, "200 OK", "application/json", "{\"ok\":false,\"reason\":\"that paddle name is taken\"}"),
        .created => |u| {
            const token = try setSession(u.serial, u.user.name, u.user.paddle_no);
            var cbuf: [160]u8 = undefined;
            var out: std.ArrayList(u8) = .empty;
            try out.print(arena, "{{\"ok\":true,\"name\":\"{s}\",\"paddle_no\":{d}}}", .{
                try board.jsonEscape(arena, u.user.name), u.user.paddle_no,
            });
            try serve.respondCookie(conn, "200 OK", "application/json", out.items, cookieHeader(&cbuf, &token, false));
        },
    }
}

pub fn handleLogin(conn: http.Conn, arena: std.mem.Allocator, req: []const u8, body: []const u8) !void {
    _ = req;
    const name = (try serve.jsonStr(arena, body, "name")) orelse {
        try serve.respond(conn, "400 Bad Request", "application/json", "{\"ok\":false,\"reason\":\"name required\"}");
        return;
    };
    const pass = (try serve.jsonStr(arena, body, "passphrase")) orelse {
        try serve.respond(conn, "400 Bad Request", "application/json", "{\"ok\":false,\"reason\":\"passphrase required\"}");
        return;
    };
    const user = blk: {
        web.mutex.lock();
        defer web.mutex.unlock();
        break :blk model.findUser(serve.db, arena, name) catch null;
    } orelse {
        try serve.respond(conn, "200 OK", "application/json", "{\"ok\":false,\"reason\":\"no paddle matches that name and passphrase\"}");
        return;
    };
    // Constant-time-ish verify outside the lock.
    bcrypt.strVerify(user.user.passphrase_hash, pass, .{ .silently_truncate_password = true }) catch {
        try serve.respond(conn, "200 OK", "application/json", "{\"ok\":false,\"reason\":\"no paddle matches that name and passphrase\"}");
        return;
    };
    const token = try setSession(user.serial, user.user.name, user.user.paddle_no);
    var cbuf: [160]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{{\"ok\":true,\"name\":\"{s}\",\"paddle_no\":{d}}}", .{
        try board.jsonEscape(arena, user.user.name), user.user.paddle_no,
    });
    try serve.respondCookie(conn, "200 OK", "application/json", out.items, cookieHeader(&cbuf, &token, false));
}

pub fn handleBid(conn: http.Conn, arena: std.mem.Allocator, req: []const u8, body: []const u8) !void {
    const sess = sessionFromReq(req) orelse {
        try serve.respond(conn, "401 Unauthorized", "application/json", "{\"ok\":false,\"reason\":\"sign in to bid\"}");
        return;
    };
    const lot_no = serve.jsonInt(body, "lot") orelse {
        try serve.respond(conn, "400 Bad Request", "application/json", "{\"ok\":false,\"reason\":\"lot required\"}");
        return;
    };
    const amount = serve.jsonInt(body, "amount_cents") orelse {
        try serve.respond(conn, "400 Bad Request", "application/json", "{\"ok\":false,\"reason\":\"amount required\"}");
        return;
    };
    // Same path as the terminals: a wire transaction against our own
    // authority — optimistic, frozen at creation, conflict-retried.
    const outcome = blk: {
        web.mutex.lock();
        defer web.mutex.unlock();
        break :blk model.placeBid(web.client, arena, sess.name, lot_no, amount) catch {
            try serve.respond(conn, "500 Internal Server Error", "application/json", "{\"ok\":false,\"reason\":\"floor unavailable\"}");
            return;
        };
    };
    var out: std.ArrayList(u8) = .empty;
    switch (outcome) {
        .accepted => |a| try out.print(arena, "{{\"ok\":true,\"serial\":{d},\"commit\":{d},\"attempts\":{d}}}", .{ a.serial, a.commit, a.attempts }),
        .rejected => |r| try out.print(arena, "{{\"ok\":false,\"reason\":\"{s}\"}}", .{try board.jsonEscape(arena, r)}),
        .conflict_exhausted => try out.appendSlice(arena, "{\"ok\":false,\"reason\":\"the room is too fast — try again\"}"),
    }
    try serve.respond(conn, "200 OK", "application/json", out.items);
}

pub fn requireHouse(conn: http.Conn, req: []const u8) bool {
    if (sessionFromReq(req)) |sess| {
        if (sess.is_house) return true;
    }
    serve.respond(conn, "401 Unauthorized", "application/json", "{\"ok\":false,\"reason\":\"the rostrum is signed-in only\"}") catch {};
    return false;
}

pub fn handleHouseLogin(conn: http.Conn, arena: std.mem.Allocator, body: []const u8) !void {
    const pass = (try serve.jsonStr(arena, body, "passphrase")) orelse {
        try serve.respond(conn, "400 Bad Request", "application/json", "{\"ok\":false,\"reason\":\"passphrase required\"}");
        return;
    };
    if (!std.mem.eql(u8, pass, house_pass)) {
        try serve.respond(conn, "200 OK", "application/json", "{\"ok\":false,\"reason\":\"that is not the house passphrase\"}");
        return;
    }
    const token = try setHouseSession();
    var cbuf: [160]u8 = undefined;
    try serve.respondCookie(conn, "200 OK", "application/json", "{\"ok\":true,\"is_house\":true}", cookieHeader(&cbuf, &token, false));
}
