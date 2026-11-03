//! zom-auction-house — a live auction house built on the three faces of
//! the zom runtime:
//!
//!   serve   embedded database + wire authority + HTTP live board
//!   house   auctioneer console (remote client)
//!   bid     bidder console (remote client, live change stream)
//!
//! Quickstart:
//!   zom-auction-house serve --seed          # terminal 1
//!   zom-auction-house bid --as alice        # terminal 2
//!   zom-auction-house house                 # terminal 3
//!   open http://127.0.0.1:7910              # browser

const std = @import("std");
const serve = @import("serve.zig");
const house = @import("house.zig");
const bidder = @import("bidder.zig");

const usage =
    \\zom-auction-house — live auction house on the zom runtime
    \\
    \\usage:
    \\  zom-auction-house serve  [--db PATH] [--wire 7900] [--http 7910] [--seed] [--token HEX32]
    \\  zom-auction-house house  [--host H] [--port 7900] [--token HEX32] [--exec "cmds"]
    \\  zom-auction-house bid    [--as NAME] [--host H] [--port 7900] [--token HEX32] [--exec "cmds"]
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    var args: [64][]const u8 = undefined;
    var nargs: usize = 0;
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer it.deinit();
    _ = it.next(); // argv[0]
    while (it.next()) |a| {
        if (nargs >= args.len) break;
        args[nargs] = a;
        nargs += 1;
    }

    var stdout_buffer: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;
    var stderr_buffer: [512]u8 = undefined;
    var few: std.Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const err_out = &few.interface;

    if (nargs == 0) {
        try out.print("{s}", .{usage});
        try out.flush();
        return;
    }
    const cmd = args[0];
    const rest = args[1..nargs];

    if (std.mem.eql(u8, cmd, "serve")) {
        return serve.run(io, arena, rest);
    } else if (std.mem.eql(u8, cmd, "house")) {
        return house.run(io, arena, rest);
    } else if (std.mem.eql(u8, cmd, "bid")) {
        return bidder.run(io, arena, rest);
    } else if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help")) {
        try out.print("{s}", .{usage});
        try out.flush();
    } else {
        try err_out.print("unknown mode '{s}'\n{s}", .{ cmd, usage });
        try err_out.flush();
        return error.Usage;
    }
}
