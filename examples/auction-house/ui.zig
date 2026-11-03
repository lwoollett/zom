//! ui.zig — shared terminal helpers for the auction consoles.

const std = @import("std");
const Io = std.Io;
const model = @import("model.zig");
const zom = @import("zom");

pub const c_read = @extern(*const fn (c_int, [*]u8, usize) callconv(.c) isize, .{ .name = "read" });

/// Read one line from stdin (blocking; null on EOF). Byte-at-a-time so
/// pipes and terminals behave identically.
pub fn readLine(buf: []u8) ?[]const u8 {
    var len: usize = 0;
    while (len < buf.len) {
        var byte: [1]u8 = undefined;
        const n = c_read(0, &byte, 1);
        if (n <= 0) return if (len > 0) buf[0..len] else null;
        if (byte[0] == '\n') return buf[0..len];
        if (byte[0] == '\r') continue;
        buf[len] = byte[0];
        len += 1;
    }
    return buf[0..len];
}

pub const ansi = struct {
    pub const reset = "\x1b[0m";
    pub const dim = "\x1b[2m";
    pub const bold = "\x1b[1m";
    pub const teal = "\x1b[38;5;80m";
    pub const green = "\x1b[38;5;114m";
    pub const amber = "\x1b[38;5;215m";
    pub const red = "\x1b[38;5;203m";
    pub const blue = "\x1b[38;5;111m";
    pub const gray = "\x1b[38;5;245m";

    pub fn statusColor(lot_status: i64) []const u8 {
        return switch (lot_status) {
            model.status_open => teal,
            model.status_sold => green,
            model.status_passed => amber,
            else => "",
        };
    }
};

/// Roman numerals for lot numbers (saleroom catalog style).
pub fn toRoman(buf: []u8, n: u64) []const u8 {
    const Table = struct { v: u64, s: []const u8 };
    const table = [_]Table{
        .{ .v = 1000, .s = "M" }, .{ .v = 900, .s = "CM" }, .{ .v = 500, .s = "D" },
        .{ .v = 400, .s = "CD" }, .{ .v = 100, .s = "C" },  .{ .v = 90, .s = "XC" },
        .{ .v = 50, .s = "L" },   .{ .v = 40, .s = "XL" },  .{ .v = 10, .s = "X" },
        .{ .v = 9, .s = "IX" },   .{ .v = 5, .s = "V" },    .{ .v = 4, .s = "IV" },
        .{ .v = 1, .s = "I" },
    };
    var pos: usize = 0;
    var rest = n;
    for (table) |t| {
        while (rest >= t.v) {
            if (pos + t.s.len > buf.len) return buf[0..pos];
            @memcpy(buf[pos .. pos + t.s.len], t.s);
            pos += t.s.len;
            rest -= t.v;
        }
    }
    return buf[0..pos];
}

/// The saleroom masthead (shared by both consoles).
pub fn printMasthead(out: *Io.Writer, role: []const u8) !void {
    try out.print(
        \\{s}══════════════════════════════════════════════
        \\HAMMER · the saleroom — {s}
        \\══════════════════════════════════════════════{s}
        \\
    , .{ ansi.bold, role, ansi.reset });
}

/// Render the lot board as a printed catalog: lot numeral, title, ledger
/// with dotted leaders, right-aligned prices, letterspaced status.
pub fn printLots(out: *Io.Writer, arena: std.mem.Allocator, tx: anytype, verbose: bool) !void {
    const lots = try model.listLots(tx, arena);
    if (lots.len == 0) {
        try out.print("  The saleroom is empty.\n", .{});
        try out.print("  {s}consign from the auctioneer console: new Title | 120.00 | notes{s}\n", .{ ansi.dim, ansi.reset });
        return;
    }
    for (lots) |l| {
        var mbuf: [24]u8 = undefined;
        var rbuf: [16]u8 = undefined;
        const bids = try model.topBids(tx, arena, l.serial, if (verbose) 10 else 3);
        const roman_no = toRoman(&rbuf, @intCast(@max(l.lot.lot_no, 0)));
        const top = if (bids.len > 0) bids[0].bid.amount_cents else l.lot.reserve_cents;

        // Header line: LOT <roman>  title ..... price  STATUS
        try out.print("  {s}LOT {s}{s}  ", .{ ansi.dim, roman_no, ansi.reset });
        var line_len: usize = roman_no.len;
        const title_budget = 34;
        const shown_title = if (l.lot.title.len > title_budget) l.lot.title[0..title_budget] else l.lot.title;
        try out.print("{s}{s}{s}", .{ ansi.bold, shown_title, ansi.reset });
        line_len += shown_title.len;
        if (l.lot.description.len > 0 and verbose) {
            const d = if (l.lot.description.len > 30) l.lot.description[0..30] else l.lot.description;
            try out.print("  {s}{s}{s}", .{ ansi.dim, d, ansi.reset });
            line_len += d.len + 2;
        }
        const pad = if (line_len + 20 < 62) 62 - line_len else 2;
        var i: usize = 0;
        while (i < pad) : (i += 1) try out.print(" ", .{});
        switch (l.lot.status) {
            model.status_open => {
                const lbl = if (bids.len > 0) "top " else "reserve ";
                try out.print("{s} {s}{s}OPEN{s}\n", .{ model.fmtMoney(&mbuf, top), lbl, ansi.teal, ansi.reset });
            },
            model.status_sold => try out.print("{s} {s}{s}SOLD{s}\n", .{ model.fmtMoney(&mbuf, l.lot.hammer_cents), "", ansi.green, ansi.reset }),
            else => try out.print("{s} {s}{s}PASSED{s}\n", .{ model.fmtMoney(&mbuf, l.lot.reserve_cents), "", ansi.amber, ansi.reset }),
        }

        // Ledger: rank, leader dot, bidder, dotted leader, amount.
        for (bids, 0..) |b, bi| {
            const winning = l.lot.status == model.status_sold and
                l.lot.winner_bid != null and l.lot.winner_bid.?.oid.serial == b.serial;
            const who_len: usize = @min(b.bid.bidder.len, 16);
            const who = b.bid.bidder[0..who_len];
            const dots: usize = 34 -| (who_len + 6);
            try out.print("         {s}{s}{d} {s}{s}{s}{s}", .{
                if (bi == 0) ansi.amber else ansi.gray,
                if (bi == 0) "● " else "  ",
                bi + 1,
                who,
                ansi.reset,
                ansi.dim,
                "",
            });
            var di: usize = 0;
            while (di < dots) : (di += 1) try out.print(".", .{});
            try out.print(" {s}{s}{s}\n", .{ ansi.reset, model.fmtMoney(&mbuf, b.bid.amount_cents), if (winning) " ★" else "" });
        }
        if (bids.len == 0 and l.lot.status == model.status_open)
            try out.print("         {s}no bids — bidding opens at the reserve{s}\n", .{ ansi.dim, ansi.reset });
    }
}

/// Print client transport stats (round trips / bytes / cache coherence).
pub fn printClientStats(out: *Io.Writer, client: *zom.Client) !void {
    const s = client.stats;
    try out.print(
        \\  round trips:   {d}
        \\  bytes sent:    {d}
        \\  bytes recv:    {d}
        \\  last change:   {d}
        \\  cache:         {s}
        \\
    , .{ s.round_trips, s.bytes_sent, s.bytes_received, client.last_change_seq, if (client.coherent) "coherent" else ansi.red ++ "INVALIDATED" ++ ansi.reset });
}
