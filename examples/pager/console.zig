//! console.zig — the pager console (remote client).
//!
//! Every command runs through RemoteTxn: raise (create + durable event,
//! atomic), payload-level status updates, the keyed dictionary lookup,
//! and the foreign-topic beep that shows the topic filter working.
//!
//! Run:  zom-pager console [--host 127.0.0.1] [--port 8400] [--token HEX32]
//!                         [--exec "commands;…"]

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const model = @import("model.zig");
const serve = @import("serve.zig");

const ansi = struct {
    const bold = "\x1b[1m";
    const red = "\x1b[31m";
    const yellow = "\x1b[33m";
    const green = "\x1b[32m";
    const reset = "\x1b[0m";
};

const Console = struct {
    client: *zom.Client,
    arena: std.mem.Allocator,
    out: *Io.Writer,
};

const c = struct {
    pub const read = @extern(*const fn (c_int, ?*anyopaque, usize) callconv(.c) isize, .{ .name = "read" });
};

pub fn run(io: Io, arena: std.mem.Allocator, args: []const []const u8) !void {
    var host: []const u8 = "127.0.0.1";
    var port: u16 = model.default_wire_port;
    var token = model.default_token;
    var exec: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--host") and i + 1 < args.len) {
            i += 1;
            host = args[i];
        } else if (std.mem.eql(u8, a, "--port") and i + 1 < args.len) {
            i += 1;
            port = std.fmt.parseInt(u16, args[i], 10) catch return error.BadFlag;
        } else if (std.mem.eql(u8, a, "--token") and i + 1 < args.len) {
            i += 1;
            token = serve.parseToken(args[i]) orelse return error.BadFlag;
        } else if (std.mem.eql(u8, a, "--exec") and i + 1 < args.len) {
            i += 1;
            exec = args[i];
        } else return error.BadFlag;
    }

    const client = zom.Client.connect(std.heap.page_allocator, host, port, token) catch {
        std.debug.print("cannot connect to authority at {s}:{d} — is the pager serving? (zom-pager serve)\n", .{ host, port });
        return;
    };
    defer client.close();

    var stdout_buffer: [8192]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;

    var con = Console{ .client = client, .arena = arena, .out = out };

    try printMasthead(out, host, port);

    if (exec) |script| {
        var it = std.mem.splitScalar(u8, script, ';');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " ");
            if (line.len == 0) continue;
            dispatch(&con, line) catch |e| try out.print("error: {s}\n", .{@errorName(e)});
        }
        try out.flush();
        return;
    }

    var line_buf: [1024]u8 = undefined;
    while (true) {
        try out.print("\npager> ", .{});
        try out.flush();
        const line = readLine(&line_buf) orelse break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (eq(trimmed, "quit") or eq(trimmed, "q")) return;
        dispatch(&con, trimmed) catch |e| try out.print("error: {s}\n", .{@errorName(e)});
        try out.flush();
    }
}

fn printMasthead(out: anytype, host: []const u8, port: u16) !void {
    try out.print(
        "{s}══════════════════════════════════════════════\n" ++
            "PAGER · outbox + notification topic targets{s}\n" ++
            "══════════════════════════════════════════════{s}\n" ++
            "  authority: {s}:{d}   (type 'help')\n",
        .{ ansi.bold, ansi.reset, ansi.reset, host, port },
    );
}

fn printHelp(out: anytype) !void {
    try out.print(
        \\  raise <code> <1..3> <title…>   raise an incident — create + durable
        \\                                 "incident" event in ONE transaction
        \\                                 (duplicate code → rejected, nothing
        \\                                 durable, no event, no page)
        \\  list                           all incidents (extent scan + readBatch)
        \\  find <code>                    keyed lookup in the code dictionary
        \\  ack <code>                     open → acked (payload rewrite)
        \\  resolve <code>                 → resolved, then FROZEN (immutable)
        \\  beep                           foreign-topic event: the digest replays
        \\                                 it, the "incident"-targeted pager
        \\                                 NEVER wakes for it
        \\  outbox                         the authority's durable event stream,
        \\                                 read un-acked from the console's view
        \\  quit
        \\
    , .{});
}

fn dispatch(t: *Console, line: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, line, " ");
    const cmd = it.next() orelse return;
    const out = t.out;

    if (eq(cmd, "help")) {
        try printHelp(out);
    } else if (eq(cmd, "raise")) {
        try raiseCmd(t, &it);
    } else if (eq(cmd, "list")) {
        try listCmd(t);
    } else if (eq(cmd, "find")) {
        try findCmd(t, std.mem.trim(u8, it.rest(), " "));
    } else if (eq(cmd, "ack")) {
        try statusCmd(t, std.mem.trim(u8, it.rest(), " "), false);
    } else if (eq(cmd, "resolve")) {
        try statusCmd(t, std.mem.trim(u8, it.rest(), " "), true);
    } else if (eq(cmd, "beep")) {
        try model.beep(t.client);
        try out.print("emitted a durable '{s}' event — the digest sees it, the pager does not\n", .{model.topic_noise});
    } else if (eq(cmd, "outbox")) {
        try outboxCmd(t);
    } else {
        try out.print("unknown command '{s}' (try help)\n", .{cmd});
    }
}

fn raiseCmd(t: *Console, it: *std.mem.TokenIterator(u8, .any)) !void {
    const code = it.next() orelse return error.Usage;
    const sev_s = it.next() orelse return error.Usage;
    const title = std.mem.trim(u8, it.rest(), " ");
    if (title.len == 0) return error.Usage;
    const severity = std.fmt.parseInt(i64, sev_s, 10) catch return error.Usage;
    if (severity < 1 or severity > 3) {
        try t.out.print("severity is 1 (critical) .. 3 (low)\n", .{});
        return;
    }

    const outcome = try model.raise(t.client, t.arena, code, severity, title);
    switch (outcome) {
        .raised => try t.out.print(
            "{s}raised{s} {s} — object + durable '{s}' event in one commit; the authority's topic subscriber wakes NOW\n",
            .{ ansi.red, ansi.reset, code, model.topic_incident },
        ),
        .duplicate => try t.out.print(
            "{s}rejected{s}: code {s} already exists (duplicate_key) — NOTHING durable: no object, no event, no page\n",
            .{ ansi.yellow, ansi.reset, code },
        ),
        .conflict_exhausted => try t.out.print("conflict storm — give up\n", .{}),
    }
}

fn severityColour(sev: i64) []const u8 {
    return switch (sev) {
        1 => ansi.red,
        2 => ansi.yellow,
        else => ansi.green,
    };
}

fn listCmd(t: *Console) !void {
    const tx = try t.client.begin(.read_only);
    defer _ = tx.commit(null) catch {};
    const incs = try model.listIncidents(tx, t.arena);
    if (incs.len == 0) {
        try t.out.print("(no incidents — quiet shift)\n", .{});
        return;
    }
    for (incs) |inc| {
        var tsbuf: [32]u8 = undefined;
        try t.out.print("  {s}{s}{s}  sev {d}  {s: <8}  {s}  {s}\n", .{
            severityColour(inc.severity),
            inc.code,
            ansi.reset,
            inc.severity,
            inc.status,
            inc.title,
            inc.opened_at.formatISO(&tsbuf),
        });
    }
}

fn findCmd(t: *Console, code: []const u8) !void {
    if (code.len == 0) return error.Usage;
    const tx = try t.client.begin(.read_only);
    defer _ = tx.commit(null) catch {};
    const inc = (try model.findByCode(tx, t.arena, code)) orelse {
        try t.out.print("no incident {s}\n", .{code});
        return;
    };
    try t.out.print("  {s}  sev {d}  {s}  {s}\n", .{ inc.code, inc.severity, inc.status, inc.title });
}

fn statusCmd(t: *Console, code: []const u8, resolve_it: bool) !void {
    if (code.len == 0) return error.Usage;
    const result = if (resolve_it)
        try model.resolve(t.client, t.arena, code)
    else
        try model.ack(t.client, t.arena, code);
    switch (result) {
        .done => |d| {
            const verb = if (resolve_it) "resolved" else "acked";
            try t.out.print("{s} {s} (was {s}){s}", .{ verb, code, d.old, if (resolve_it) " — frozen: any later mutation is ImmutableViolation\n" else "\n" });
        },
        .no_such_incident => try t.out.print("no incident {s}\n", .{code}),
        .conflict_exhausted => try t.out.print("conflict storm — give up\n", .{}),
    }
}

fn outboxCmd(t: *Console) !void {
    // A THROWAWAY consumer name: the console never acks, so this shows
    // the full durable stream from position 0 every time. Events are
    // arena-owned by the client — no free needed.
    const events = try t.client.readOutbox("console-view", null, 64);
    if (events.len == 0) {
        try t.out.print("(outbox empty)\n", .{});
        return;
    }
    for (events) |e| {
        try t.out.print("  [{d}] commit {d}  {s}: {s}\n", .{ e.position, e.commit_sequence, e.topic, e.payload });
    }
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn readLine(buf: []u8) ?[]const u8 {
    const n = c.read(0, buf.ptr, buf.len);
    if (n <= 0) return null;
    var len: usize = @intCast(n);
    if (buf[len - 1] == '\n') len -= 1;
    return buf[0..len];
}
