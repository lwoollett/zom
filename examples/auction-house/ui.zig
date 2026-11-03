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

/// Render the lot board (shared by `lots`, `info` and watch mode).
pub fn printLots(out: *Io.Writer, arena: std.mem.Allocator, tx: anytype, verbose: bool) !void {
    const lots = try model.listLots(tx, arena);
    if (lots.len == 0) {
        try out.print("  no lots yet\n", .{});
        return;
    }
    for (lots) |l| {
        var mbuf: [24]u8 = undefined;
        const bids = try model.topBids(tx, arena, l.serial, if (verbose) 10 else 3);
        const top = if (bids.len > 0) bids[0].bid.amount_cents else l.lot.reserve_cents;
        try out.print("  lot #{d}  {s}{s}{s}", .{ l.lot.lot_no, ansi.bold, l.lot.title, ansi.reset });
        switch (l.lot.status) {
            model.status_open => {
                if (bids.len > 0) {
                    try out.print("  top {s}", .{model.fmtMoney(&mbuf, top)});
                } else {
                    try out.print("  reserve {s}", .{model.fmtMoney(&mbuf, l.lot.reserve_cents)});
                }
                try out.print("  [{s}OPEN{s}]\n", .{ ansi.statusColor(l.lot.status), ansi.reset });
            },
            model.status_sold => try out.print("  hammered at {s}  [{s}SOLD{s}]\n", .{ model.fmtMoney(&mbuf, l.lot.hammer_cents), ansi.statusColor(l.lot.status), ansi.reset }),
            else => try out.print("  reserve not met  [{s}PASSED{s}]\n", .{ ansi.statusColor(l.lot.status), ansi.reset }),
        }
        if (l.lot.description.len > 0 and verbose)
            try out.print("           {s}{s}{s}\n", .{ ansi.dim, l.lot.description, ansi.reset });
        for (bids, 0..) |b, i| {
            const winning = l.lot.status == model.status_sold and
                l.lot.winner_bid != null and l.lot.winner_bid.?.oid.serial == b.serial;
            try out.print("           {s}#{d} {s} {s}{s} {s}\n", .{
                if (i == 0) ansi.amber else ansi.gray,
                i + 1,
                b.bid.bidder,
                model.fmtMoney(&mbuf, b.bid.amount_cents),
                if (winning) " ★" else "",
                ansi.reset,
            });
        }
        if (bids.len == 0 and l.lot.status == model.status_open)
            try out.print("           {s}(no bids — bidding opens at the reserve){s}\n", .{ ansi.dim, ansi.reset });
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
