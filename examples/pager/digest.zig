//! digest.zig — the outbox consumer.
//!
//! A separate process reading the DURABLE incident stream with its own
//! consumer position: readOutbox(digest, null, n) resumes after the
//! acked position, ackOutbox is set-max idempotent, and a restart
//! re-reads from the last ack — exactly-once digesting, demo-sized.
//! This is the record of truth; the authority's topic wake-up is only
//! a hint that a new row exists.
//!
//! Run:  zom-pager digest [--host] [--port] [--token] [--once]

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");
const serve = @import("serve.zig");

pub fn run(io: std.Io, arena: std.mem.Allocator, args: []const []const u8) !void {
    _ = io;
    _ = arena;
    var host: []const u8 = "127.0.0.1";
    var port: u16 = model.default_wire_port;
    var token = model.default_token;
    var once = false;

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
        } else if (std.mem.eql(u8, a, "--once")) {
            once = true;
        } else return error.BadFlag;
    }

    const client = zom.Client.connect(std.heap.page_allocator, host, port, token) catch {
        std.debug.print("cannot connect to authority at {s}:{d} — is the pager serving? (zom-pager serve)\n", .{ host, port });
        return;
    };
    defer client.close();

    while (true) {
        const events = try client.readOutbox(model.digest_consumer, null, 16);
        if (events.len == 0) {
            if (once) {
                std.debug.print("  (outbox drained at the acked position)\n", .{});
                return;
            }
            zom.sleepMs(500);
            continue;
        }
        var last: u64 = 0;
        for (events) |e| {
            if (!std.mem.eql(u8, e.topic, model.topic_incident)) continue;
            std.debug.print("  digest [{d}] commit {d}: {s}\n", .{ e.position, e.commit_sequence, e.payload });
            last = e.position;
        }
        if (last != 0) {
            try client.ackOutbox(model.digest_consumer, last);
            std.debug.print("  acked position {d} (idempotent: set-max)\n", .{last});
        }
        if (once) return;
    }
}
