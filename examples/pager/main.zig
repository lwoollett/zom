//! zom-pager — incident alerting on the zom runtime, built around the
//! durable-outbox + notification-topic-target combination no other
//! example exercises:
//!
//!   serve    embedded database + wire authority + the on-call topic
//!            subscriber (Subscription.topic — wakes on the durable
//!            commit, filtered from foreign topics)
//!   console  operator: raise (create + durable event in ONE wire
//!            transaction), ack/resolve (payload rewrites, freeze),
//!            foreign-topic beep (the filter, demonstrated)
//!   digest   the outbox consumer: replays the durable incident stream
//!            exactly-once with its own ack position
//!   watch    a REMOTE change-stream consumer: subscribeChanges +
//!            pollChanges (live tail) or refreshChanges first
//!            (--replay: drain the backlog, then subscribe)
//!
//! Quickstart:
//!   zom-pager serve                                     # terminal 1
//!   zom-pager console --exec "raise P1-203 1 db down; ack P1-203; list"
//!   zom-pager digest --once                             # the durable replay

const std = @import("std");
const serve = @import("serve.zig");
const console = @import("console.zig");
const digest = @import("digest.zig");
const watch = @import("watch.zig");

const usage =
    \\zom-pager — incident alerting on the zom runtime
    \\
    \\usage:
    \\  zom-pager serve   [--db PATH] [--wire 8400] [--token HEX32]
    \\  zom-pager console [--host H] [--port 8400] [--token HEX32] [--exec "cmds"]
    \\  zom-pager digest  [--host H] [--port 8400] [--token HEX32] [--once]
    \\  zom-pager watch   [--host H] [--port 8400] [--token HEX32]
    \\                    [--timeout MS] [--replay]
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
    } else if (std.mem.eql(u8, cmd, "console")) {
        return console.run(io, arena, rest);
    } else if (std.mem.eql(u8, cmd, "digest")) {
        return digest.run(io, arena, rest);
    } else if (std.mem.eql(u8, cmd, "watch")) {
        return watch.run(io, arena, rest);
    } else if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help")) {
        try out.print("{s}", .{usage});
        try out.flush();
    } else {
        try err_out.print("unknown mode '{s}'\n{s}", .{ cmd, usage });
        try err_out.flush();
        return error.Usage;
    }
}
