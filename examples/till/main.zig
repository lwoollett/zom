//! zom-till — point of sale on the zom runtime, built around the
//! durability surfaces:
//!
//!   serve    embedded database + wire authority + charge/fault methods
//!            + shared register state + notification feed
//!   till     a terminal: cart, request-keyed charges, crash-window
//!            recovery (lookupOutcome), replay, allocateIds, dynamic
//!            properties over the wire
//!   shipper  the outbox consumer (per-consumer ack positions)
//!
//! Quickstart:
//!   zom-till serve --stock                    # terminal 1
//!   zom-till till --exec "scan flat-white; charge --crash; charges; replay; charges"
//!   zom-till shipper --once                   # receipts ship exactly once

const std = @import("std");
const serve = @import("serve.zig");
const terminal = @import("terminal.zig");
const shipper = @import("shipper.zig");

const usage =
    \\zom-till — point of sale on the zom runtime
    \\
    \\usage:
    \\  zom-till serve   [--db PATH] [--wire 8100] [--token HEX32] [--stock]
    \\  zom-till till    [--host H] [--port 8100] [--token HEX32] [--exec "cmds"]
    \\  zom-till shipper [--host H] [--port 8100] [--token HEX32] [--once]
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
    } else if (std.mem.eql(u8, cmd, "till")) {
        return terminal.run(io, arena, rest);
    } else if (std.mem.eql(u8, cmd, "shipper")) {
        return shipper.run(io, arena, rest);
    } else if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help")) {
        try out.print("{s}", .{usage});
        try out.flush();
    } else {
        try err_out.print("unknown mode '{s}'\n{s}", .{ cmd, usage });
        try err_out.flush();
        return error.Usage;
    }
}
