//! zom-garage — fleet management on the zom runtime, built around the
//! inheritance + remote-wire combination no other example exercises:
//!
//!   serve    embedded database + wire authority
//!   desk     remote console: subclass creates over the wire, assigned
//!            tickets from the SHARED per-fleet ledger, the polymorphic
//!            base-class extent scan, the inherited member-key
//!            dictionary, splice-safe base-typed writes
//!
//! Quickstart:
//!   zom-garage serve --seed                           # terminal 1
//!   zom-garage desk --exec "list; car DEF222 rover 4; bike GGG888 valkyrie 1200; list"
//!
//! Class graph: Fleet <- Vehicle (reg unique member key, per-fleet
//! ticket auto-increment, restrict) <- Car (seats) | Bike (cc).

const std = @import("std");
const serve = @import("serve.zig");
const desk = @import("desk.zig");

const usage =
    \\zom-garage — fleet management on the zom runtime
    \\
    \\usage:
    \\  zom-garage serve [--db PATH] [--wire 8300] [--token HEX32] [--seed]
    \\  zom-garage desk  [--host H] [--port 8300] [--token HEX32] [--exec "cmds"]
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
    } else if (std.mem.eql(u8, cmd, "desk")) {
        return desk.run(io, arena, rest);
    } else if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help")) {
        try out.print("{s}", .{usage});
        try out.flush();
    } else {
        try err_out.print("unknown mode '{s}'\n{s}", .{ cmd, usage });
        try err_out.flush();
        return error.Usage;
    }
}
