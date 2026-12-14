//! watch.zig — a remote change-stream consumer on the pager story.
//!
//! The subscriber-side of zom's cache-coherence contract, driven live
//! from a second process: subscribeChanges (the per-connection cursor),
//! pollChanges (the long-poll), and refreshChanges (the replay face) —
//! each showing how a remote client keeps a local cache coherent using
//! the same ordered durable change stream the pager's notification
//! topic target rides on.
//!
//! Run:  zom-pager watch [--host 127.0.0.1] [--port 8400] [--token HEX32]
//!                       [--timeout MS] [--replay]
//!
//! Without --replay: subscribe FIRST, then long-poll — only commits
//! from the subscription point onward are delivered (a "live tail");
//! anything committed before the subscribe is skipped by the stream
//! (the server never replays history to a poll subscriber). This is
//! the honest poll-side behaviour pinned by the runtime tests.
//!
//! With --replay: refreshChanges() drains the ENTIRE backlog first
//! (page by page until a short page proves exhaustion — the T-24
//! lesson), pruning the cache from batch contents, THEN subscribes.
//! Every incident committed while this watcher was disconnected is
//! shown.

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const model = @import("model.zig");
const serve = @import("serve.zig");

const ansi = struct {
    const bold = "\x1b[1m";
    const cyan = "\x1b[36m";
    const yellow = "\x1b[33m";
    const green = "\x1b[32m";
    const dim = "\x1b[2m";
    const reset = "\x1b[0m";
};

pub fn run(io: Io, arena: std.mem.Allocator, args: []const []const u8) !void {
    _ = io;
    var host: []const u8 = "127.0.0.1";
    var port: u16 = model.default_wire_port;
    var token = model.default_token;
    var timeout_ms: u32 = 2000;
    var replay = false;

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
        } else if (std.mem.eql(u8, a, "--timeout") and i + 1 < args.len) {
            i += 1;
            timeout_ms = std.fmt.parseInt(u32, args[i], 10) catch return error.BadFlag;
        } else if (std.mem.eql(u8, a, "--replay")) {
            replay = true;
        } else return error.BadFlag;
    }

    const client = zom.Client.connect(std.heap.page_allocator, host, port, token) catch {
        std.debug.print("cannot connect to authority at {s}:{d} — is the pager serving? (zom-pager serve)\n", .{ host, port });
        return;
    };
    defer client.close();

    // A bounded client cache, so the watcher is a REAL coherent-cache
    // consumer (capacity hints + eviction + the change-stream pruning
    // all in play), not a passive printer.
    client.setCacheLimit(128);

    std.debug.print(
        \\{s}watch · remote change-stream consumer{s}
        \\  authority: {s}:{d}   mode: {s}
        \\  (the cache is pruned from every delivered batch; a read only
        \\   round-trips when the entry is absent — watch "miss" vs "hit")
        \\
        \\
    , .{
        ansi.bold,
        ansi.reset,
        host,
        port,
        if (replay) "replay-then-subscribe" else "subscribe-then-tail",
    });

    if (replay) {
        // Replay BEFORE subscribing: refreshChanges pages through the
        // whole backlog and prunes the cache from the batch contents,
        // so entries whose objects changed while we were disconnected
        // are dropped honestly. The subscribe point then equals the
        // replay position — no gap is declared, and live delivery
        // resumes exactly where the replay ended.
        try client.refreshChanges();
        std.debug.print("  replayed the backlog — position {d}, cache {d} entries{c}\n", .{
            client.last_change_seq,
            client.cacheCount(),
            '\n',
        });
    }

    // The per-connection subscription cursor: starts at the authority's
    // CURRENT committed sequence. Without the replay above, batches
    // committed before this point are skipped by the stream — that is
    // the poll-side gap rule (the runtime drops the cache if the
    // subscription point is AHEAD of the replay position).
    const start = try client.subscribeChanges();
    std.debug.print("  subscribed at sequence {d}{c}\n", .{ start, '\n' });

    var last_seq = start;
    while (true) {
        const batches = client.pollChanges(timeout_ms) catch |e| {
            std.debug.print("poll failed: {s} — retrying\n", .{@errorName(e)});
            zom.sleepMs(1000);
            continue;
        };
        defer batches.deinit(client.arena_state.allocator());

        for (batches.items) |b| {
            last_seq = b.sequence;
            for (b.changed_serials) |serial| printChange(client, arena, serial, b.sequence);
            for (b.deleted_serials) |serial| {
                std.debug.print("  [{s}seq {d}{s}] incident #{d} deleted — cache entry dropped\n", .{
                    ansi.yellow, b.sequence, ansi.reset, serial,
                });
            }
            if (b.roots_changed) {
                std.debug.print("  [{s}seq {d}{s}] roots changed\n", .{ ansi.dim, b.sequence, ansi.reset });
            }
        }
        if (batches.items.len == 0) {
            std.debug.print("  ({s}idle at {d}, poll {d}ms{s})\n", .{
                ansi.dim, last_seq, timeout_ms, ansi.reset,
            });
        }
    }
}

/// Prune-first honesty check: pollChanges already invalidated the cache
/// entry, so the follow-up read is a fresh authoritative MISS, not a
/// stale hit — this prints both the read and the cache's verdict.
fn printChange(client: *zom.Client, arena: std.mem.Allocator, serial: u64, seq: u64) void {
    const peek_before = client.peekCached(serial);
    const tx = client.begin(.read_only) catch return;
    defer _ = tx.commit(null) catch {};
    const r = tx.read(serial) catch return;
    const inc = zom.codec.decode(model.Incident, r.payload, arena) catch return;
    _ = tx.commit(null) catch {};

    const served_from = if (peek_before != null) "hit→revalidated" else "miss";
    std.debug.print(
        "  [{s}seq {d}{s}] incident #{d} changed ({s}): {s} {s} sev {d} — {s}\n",
        .{
            ansi.cyan,
            seq,
            ansi.reset,
            serial,
            served_from,
            inc.code,
            inc.status,
            inc.severity,
            inc.title,
        },
    );
}
