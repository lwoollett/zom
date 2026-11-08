//! terminal.zig — the till console (remote client).
//!
//! The idempotency showcase: every charge carries a RequestKey, the
//! `--crash` path arms the authority's after_backend_commit fault (the
//! commit IS durable, the response is lost), and the terminal resolves
//! the outcome via lookupOutcome — exactly one Charge lands, ever.
//! `replay` re-sends the last request key and gets the recorded outcome
//! back instead of a second charge.
//!
//! Run:  zom-till till [--host 127.0.0.1] [--port 8100] [--token HEX32]
//!                     [--name T1] [--exec "commands;…"]

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const model = @import("model.zig");
const serve = @import("serve.zig");

const ansi = struct {
    const dim = "\x1b[2m";
    const bold = "\x1b[1m";
    const reset = "\x1b[0m";
};

const CartLine = struct {
    sku: []const u8,
    name: []const u8,
    qty: u32,
    unit_cents: i64,
};

const Term = struct {
    client: *zom.Client,
    arena: std.mem.Allocator,
    out: *Io.Writer,
    cart: std.ArrayList(CartLine) = .empty,
    /// Idempotency identity: one client id per process, a fresh request
    /// id per charge, a monotonic sequence number.
    client_id: [16]u8,
    request_seq: u64 = 0,
    last_request_id: ?[16]u8 = null,
    last_ticket: u64 = 0,
    last_serial: u64 = 0,
    /// The exact encoded mutation of the last charge — a replay must
    /// re-send it VERBATIM (same key + same digest ⇒ recorded outcome;
    /// a different digest under the same key is DuplicateRequestKey).
    last_input: [512]u8 = undefined,
    last_input_len: usize = 0,
    /// Reserved ticket numbers (allocateIds): disjoint across terminals.
    reserved: std.ArrayList(u64) = .empty,

    fn nextTicket(self: *Term) !u64 {
        if (self.reserved.items.len > 0) {
            const t = self.reserved.pop().?;
            return t;
        }
        const base = try self.client.allocateIds(4);
        var k: u64 = 4;
        while (k > 1) : (k -= 1) try self.reserved.append(self.arena, base + k - 1);
        return base;
    }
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
        std.debug.print("cannot connect to authority at {s}:{d} — is the till serving? (zom-till serve)\n", .{ host, port });
        return;
    };
    defer client.close();

    var stdout_buffer: [8192]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;

    var term = Term{ .client = client, .arena = arena, .out = out, .client_id = undefined };
    zom.fillRandomBytes(&term.client_id);

    try printMasthead(out, host, port);

    if (exec) |script| {
        var it = std.mem.splitScalar(u8, script, ';');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " ");
            if (line.len == 0) continue;
            try dispatch(&term, line);
        }
        try out.flush();
        return;
    }

    var line_buf: [1024]u8 = undefined;
    while (true) {
        try out.print("\ntill> ", .{});
        try out.flush();
        const line = readLine(&line_buf) orelse break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (eq(trimmed, "quit") or eq(trimmed, "q")) return;
        dispatch(&term, trimmed) catch |e| try out.print("error: {s}\n", .{@errorName(e)});
        try out.flush();
    }
}

fn printMasthead(out: anytype, host: []const u8, port: u16) !void {
    try out.print(
        "{s}══════════════════════════════════════════════\n" ++
            "TILL · idempotent charges, outbox, transients{s}\n" ++
            "══════════════════════════════════════════════{s}\n" ++
            "  authority: {s}:{d}   (type 'help')\n",
        .{ ansi.bold, ansi.reset, ansi.reset, host, port },
    );
}

fn printHelp(out: anytype) !void {
    try out.print(
        \\  stock                          price list (readBatch, edition-cached)
        \\  scan <sku> [qty]               add to the cart
        \\  cart                           the open sale
        \\  charge                         commit the sale — one RequestKey, one Charge
        \\  charge --crash                 arm the crash window (after_backend_commit):
        \\                                 commit IS durable, response lost → lookupOutcome
        \\  replay                         re-send the last request key: the recorded
        \\                                 outcome returns — no second charge
        \\  charges                        the day's charges (frozen receipts)
        \\  reserve                        allocateIds(4) — ticket ranges are disjoint
        \\                                across terminals by construction
        \\  promo <sku> [0|1]              dynamic property over the wire
        \\  arm <before_apply|during_apply|before_backend_commit|after_backend_commit>
        \\  stats | quit
        \\
    , .{});
}

fn dispatch(t: *Term, line: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, line, " ");
    const cmd = it.next() orelse return;
    const arg = it.rest();
    const out = t.out;

    if (eq(cmd, "help")) {
        try printHelp(out);
    } else if (eq(cmd, "stock")) {
        try listStock(t);
    } else if (eq(cmd, "scan")) {
        try scan(t, arg);
    } else if (eq(cmd, "cart")) {
        try showCart(t);
    } else if (eq(cmd, "charge")) {
        try charge(t, std.mem.indexOf(u8, arg, "--crash") != null);
    } else if (eq(cmd, "replay")) {
        try replay(t);
    } else if (eq(cmd, "charges")) {
        try listChargesCmd(t);
    } else if (eq(cmd, "reserve")) {
        const base = try t.client.allocateIds(4);
        try t.reserved.append(t.arena, base + 3);
        try t.reserved.append(t.arena, base + 2);
        try t.reserved.append(t.arena, base + 1);
        try out.print("reserved tickets {s}{d}..{d}{s}\n", .{ ansi.dim, base, base + 3, ansi.reset });
    } else if (eq(cmd, "promo")) {
        try promo(t, arg);
    } else if (eq(cmd, "arm")) {
        const code: u8 = if (eq(arg, "before_apply")) 1 else if (eq(arg, "during_apply")) 2 else if (eq(arg, "before_backend_commit")) 3 else if (eq(arg, "after_backend_commit")) 4 else return out.print("usage: arm <point>\n", .{});
        const tx = try t.client.begin(.read_write);
        _ = try tx.executeMethod(model.method_arm_fault, &.{code});
        switch (try tx.commit(null)) {
            .committed => try out.print("armed: {s} fires on the next commit\n", .{arg}),
            .conflict => try out.print("conflict arming fault\n", .{}),
        }
    } else if (eq(cmd, "stats")) {
        try out.print("  charges: {d}   reserved tickets: {d}   request_seq: {d}\n", .{ try chargeCount(t), t.reserved.items.len, t.request_seq });
    } else {
        try out.print("unknown command: {s} (try help)\n", .{cmd});
    }
}

fn listStock(t: *Term) !void {
    const tx = try t.client.begin(.read_only);
    const reg = (try tx.getRoot("register")).?;
    const entries = try tx.mkEntries(model.rel_item_register, reg.serial);
    var serials = try t.arena.alloc(u64, entries.len);
    for (entries, 0..) |e, i| serials[i] = e.member;
    const items = try tx.readBatch(serials);
    for (items) |item| {
        if (!item.present) continue;
        const v = zom.codec.decode(model.Item, item.payload, t.arena) catch continue;
        var mbuf: [24]u8 = undefined;
        try t.out.print("  {s}{s}{s}  {s}  {s}{s}{s}\n", .{
            ansi.bold,                 v.sku,
            ansi.reset,                v.name,
            ansi.dim,                  model.fmtMoney(&mbuf, v.price.units),
            ansi.reset,
        });
    }
    _ = try tx.commit(null);
}

fn scan(t: *Term, arg: []const u8) !void {
    var toks = std.mem.tokenizeAny(u8, arg, " ");
    const sku = toks.next() orelse return t.out.print("usage: scan <sku> [qty]\n", .{});
    const qty: u32 = if (toks.next()) |q| std.fmt.parseInt(u32, q, 10) catch 1 else 1;

    const tx = try t.client.begin(.read_only);
    const reg = (try tx.getRoot("register")).?;
    const entries = try tx.mkEntries(model.rel_item_register, reg.serial);
    var serials = try t.arena.alloc(u64, entries.len);
    for (entries, 0..) |e, i| serials[i] = e.member;
    const items = try tx.readBatch(serials);
    var found: ?model.Item = null;
    for (items) |item| {
        if (!item.present) continue;
        const v = zom.codec.decode(model.Item, item.payload, t.arena) catch continue;
        if (std.mem.eql(u8, v.sku, sku)) found = v;
    }
    _ = try tx.commit(null);

    const item = found orelse return t.out.print("no such sku '{s}' (try: stock)\n", .{sku});
    for (t.cart.items) |*l| {
        if (std.mem.eql(u8, l.sku, sku)) {
            l.qty += qty;
            return showCart(t);
        }
    }
    try t.cart.append(t.arena, .{ .sku = item.sku, .name = item.name, .qty = qty, .unit_cents = item.price.units });
    return showCart(t);
}

fn showCart(t: *Term) !void {
    if (t.cart.items.len == 0) {
        try t.out.print("  (empty — scan <sku>)\n", .{});
        return;
    }
    var total: i64 = 0;
    for (t.cart.items) |l| {
        var mbuf: [24]u8 = undefined;
        try t.out.print("  {d} × {s} {s}… @ {s}\n", .{ l.qty, l.name, ansi.dim, model.fmtMoney(&mbuf, l.unit_cents) });
        total += l.unit_cents * @as(i64, l.qty);
    }
    var mbuf: [24]u8 = undefined;
    try t.out.print("  {s}total {s}{s}\n", .{ ansi.bold, model.fmtMoney(&mbuf, total), ansi.reset });
}

fn charge(t: *Term, crash: bool) !void {
    if (t.cart.items.len == 0) return t.out.print("nothing scanned\n", .{});
    const out = t.out;

    if (crash) {
        const tx = try t.client.begin(.read_write);
        _ = try tx.executeMethod(model.method_arm_fault, &.{4}); // after_backend_commit
        switch (try tx.commit(null)) {
            .committed => {},
            .conflict => return out.print("conflict arming the fault\n", .{}),
        }
    }

    var total: i64 = 0;
    var lines: std.ArrayList(u8) = .empty;
    for (t.cart.items) |l| {
        try lines.print(t.arena, "{s}{s}x{d}@{d};", .{ if (lines.items.len == 0) "" else " ", l.sku, l.qty, l.unit_cents });
        total += l.unit_cents * @as(i64, l.qty);
    }

    const ticket = try t.nextTicket();
    const paid_at_ms = zom.wallClockMillis(); // captured ONCE: retries re-send identical bytes
    var request_id: [16]u8 = undefined;
    zom.fillRandomBytes(&request_id);
    t.request_seq += 1;
    const key = zom.RequestKey{
        .client_id = t.client_id,
        .request_id = request_id,
        .request_seq = t.request_seq,
    };
    t.last_request_id = request_id;
    t.last_ticket = ticket;

    var input: [512]u8 = undefined;
    const encoded = model.encodeChargeInput(&input, .{
        .ticket = ticket,
        .total_cents = total,
        .paid_at_ms = paid_at_ms,
        .lines = lines.items,
    });
    @memcpy(t.last_input[0..encoded.len], encoded);
    t.last_input_len = encoded.len;

    var mbuf: [24]u8 = undefined;
    try out.print("charging ticket {d} ({s})…\n", .{ ticket, model.fmtMoney(&mbuf, total) });

    var attempt: u8 = 0;
    while (attempt < 3) : (attempt += 1) {
        const tx = try t.client.begin(.read_write);
        const res = tx.executeMethod(model.method_charge, encoded) catch |e| {
            _ = tx.abort() catch {};
            if (e == error.OutcomeUnknown) {
                // The crash window: durable commit, lost response. A
                // network error is NOT proof of rollback (INV-13) —
                // resolve the outcome instead of re-charging.
                const outcome = try t.client.lookupOutcome(key.client_id, key.request_id);
                if (outcome) |serial| {
                    t.last_serial = serial;
                    t.cart.clearRetainingCapacity();
                    return out.print("  {s}RECOVERED{s} — the charge WAS durable (serial {d}); lookupOutcome resolved the lost response. Exactly one charge.\n", .{ ansi.bold, ansi.reset, serial });
                }
                return out.print("  response lost and no durable outcome — the charge rolled back cleanly\n", .{});
            }
            return e;
        };
        if (res.len < 8) return error.BadMethodOutput;
        const serial = std.mem.readInt(u64, res[0..8], .little);
        const committed = tx.commit(key) catch |e| return chargeCommitError(t, e, key, serial);
        switch (committed) {
            .committed => |cm| {
                t.last_serial = serial;
                t.cart.clearRetainingCapacity();
                try out.print("  {s}charged ticket {d}: {s} (serial {d}, commit {d}){s} — frozen receipt, outbox event atomic\n", .{
                    ansi.bold, ticket, model.fmtMoney(&mbuf, total), serial, cm.commit_sequence, ansi.reset,
                });
                return;
            },
            .conflict => {
                _ = tx.abort() catch {};
                continue;
            },
        }
    }
    return out.print("conflicted out\n", .{});
}

fn chargeCommitError(t: *Term, e: anyerror, key: zom.RequestKey, serial: u64) !void {
    if (e == error.OutcomeUnknown) {
        const outcome = try t.client.lookupOutcome(key.client_id, key.request_id);
        if (outcome) |s| {
            t.last_serial = s;
            t.cart.clearRetainingCapacity();
            return t.out.print("  {s}RECOVERED{s} — durable all along (serial {d}, method said {d}); one charge, no double.\n", .{ ansi.bold, ansi.reset, s, serial });
        }
        return t.out.print("  response lost, no durable outcome — rolled back\n", .{});
    }
    return e;
}

fn replay(t: *Term) !void {
    const out = t.out;
    const rid = t.last_request_id orelse return out.print("nothing to replay — charge first\n", .{});
    if (t.last_input_len == 0) return out.print("no recorded mutation\n", .{});
    // Re-send the SAME mutation under the SAME key. A fresh create burns
    // a fresh serial, so the digest differs from the recorded one and zom
    // rejects it — request keys are SINGLE-USE: the recorded outcome
    // stands, nothing double-applies. (Lost responses resolve through
    // lookupOutcome; re-execution is only safe when the outcome is
    // absent — a proven rollback.)
    const tx = try t.client.begin(.read_write);
    _ = try tx.executeMethod(model.method_charge, t.last_input[0..t.last_input_len]);
    const key = zom.RequestKey{
        .client_id = t.client_id,
        .request_id = rid,
        .request_seq = t.request_seq,
    };
    const result = tx.commit(key) catch |e| {
        _ = tx.abort() catch {};
        if (e == error.DuplicateRequestKey) {
            const outcome = try t.client.lookupOutcome(key.client_id, key.request_id);
            const count = try chargeCount(t);
            return out.print("  {s}rejected: single-use key{s} — the durable outcome stands (serial {d}); charges on the book: {d}\n", .{ ansi.bold, ansi.reset, outcome orelse 0, count });
        }
        if (e == error.RequestExpired) {
            return out.print("  replay rejected: RequestExpired (outcome collected — watermarks hold)\n", .{});
        }
        return e;
    };
    switch (result) {
        .committed => |cm| {
            const count = try chargeCount(t);
            try out.print("  replay returned the {s}recorded outcome{s} (commit {d}) — charges on the book: {d}\n", .{ ansi.bold, ansi.reset, cm.commit_sequence, count });
        },
        .conflict => try out.print("  replay conflicted (retry)\n", .{}),
    }
}

fn chargeCount(t: *Term) !u64 {
    const tx = try t.client.begin(.read_only);
    const serials = try tx.allInstances(model.classIdOf(model.Charge));
    const n = serials.len;
    _ = try tx.commit(null);
    return n;
}

fn listChargesCmd(t: *Term) !void {
    const tx = try t.client.begin(.read_only);
    const charges = try model.listCharges(tx, t.arena);
    for (charges) |ch| {
        var mbuf: [24]u8 = undefined;
        var tbuf: [24]u8 = undefined;
        try t.out.print("  ticket {d}  {s}  {s}{s}{s}  {s}\n", .{
            ch.ticket,                            ch.lines,
            ansi.dim,                             model.fmtMoney(&mbuf, ch.total_cents),
            ansi.reset,                           ch.paid_at.formatISO(tbuf[0..24]),
        });
    }
    _ = try tx.commit(null);
}

fn promo(t: *Term, arg: []const u8) !void {
    var toks = std.mem.tokenizeAny(u8, arg, " ");
    const sku = toks.next() orelse return t.out.print("usage: promo <sku> [0|1]\n", .{});
    const prop_id = serve.promoPropId();

    const tx = try t.client.begin(if (toks.next() == null) .read_only else .read_write);
    const reg = (try tx.getRoot("register")).?;
    const entries = try tx.mkEntries(model.rel_item_register, reg.serial);
    var serials = try t.arena.alloc(u64, entries.len);
    for (entries, 0..) |e, i| serials[i] = e.member;
    const items = try tx.readBatch(serials);
    var serial: u64 = 0;
    for (items) |item| {
        if (!item.present) continue;
        const v = zom.codec.decode(model.Item, item.payload, t.arena) catch continue;
        if (std.mem.eql(u8, v.sku, sku)) serial = item.serial;
    }

    if (toks.next()) |v| {
        const on = std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true");
        try tx.setDynamic(serial, prop_id, .{ .boolean = on });
        switch (try tx.commit(null)) {
            .committed => try t.out.print("  {s}.promo = {}\n", .{ sku, on }),
            .conflict => try t.out.print("  conflict\n", .{}),
        }
        return;
    }
    const value = (try tx.getDynamic(serial, prop_id)) orelse {
        _ = try tx.commit(null);
        return t.out.print("  {s}.promo: <unset>\n", .{sku});
    };
    try t.out.print("  {s}.promo = {}\n", .{ sku, value.boolean });
    _ = try tx.commit(null);
}

fn readLine(buf: []u8) ?[]const u8 {
    var len: usize = 0;
    while (len < buf.len) {
        var byte: [1]u8 = undefined;
        const n = c.read(0, &byte, 1);
        if (n <= 0) return if (len > 0) buf[0..len] else null;
        if (byte[0] == '\n') return buf[0..len];
        buf[len] = byte[0];
        len += 1;
    }
    return buf[0..len];
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
