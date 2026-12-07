//! Trace correlation (protocol v18; spec.md "Diagnostics — Trace
//! correlation": each operation SHOULD carry a trace id so a developer
//! can connect an application method to its object reads, collection
//! accesses, remote calls, and commit result).
//!
//! - `Client.trace_id` stamps every outgoing request header (0 =
//!   untraced, the default);
//! - a traced request leaves a `wire_request` event (trace, op,
//!   request_id, status) in <db>.events.log;
//! - a traced `commit_transaction` leaves a `wire_commit` event whose
//!   committed `seq=` equals the commit sequence the client's reply
//!   carried — the join key back to the caller-visible result;
//! - a traced commit CONFLICT also logs `wire_commit` with the
//!   conflict kind and serial (the value, not an error);
//! - untraced traffic logs neither event.

const std = @import("std");
const zom = @import("zom");

const Customer = struct {
    pub const zom = .{
        .class_id = 9301,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const class_id = 9301;
const layout = 1;
const token = [16]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };

const Env = struct {
    path: [:0]u8,
    tmp: std.testing.TmpDir,
    db: *zom.Database,
    server: *zom.Server,

    fn init() !Env {
        const tmp = std.testing.tmpDir(.{});
        const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .default });
        errdefer db.close();
        // Wire-created objects carry raw class ids; the SERVER-side
        // registry must know the class for extent scans
        // (allInstancesRaw walks registry.descendantsOf).
        try db.registerClass(Customer);
        const server = try zom.Server.start(std.testing.allocator, db, token);
        return .{ .path = path, .tmp = tmp, .db = db, .server = server };
    }

    fn deinit(self: *Env) void {
        // Tests must have called stop() (which flushes the log);
        // deinit frees the remaining test resources.
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    /// Stop the server and close the database BEFORE reading the
    /// event log: the log is libc-stdio buffered and only fclose
    /// flushes (diagnostics/events.zig).
    fn stop(self: *Env) void {
        self.server.stop();
        self.db.close();
    }

    fn client(self: *Env) !*zom.Client {
        return zom.Client.connect(std.testing.allocator, "127.0.0.1", self.server.port(), token);
    }

    fn logPath(self: *Env) ![:0]u8 {
        return std.fmt.allocPrintSentinel(
            std.testing.allocator,
            "{s}.events.log",
            .{self.path},
            0,
        );
    }
};

/// Read the whole event log. Only valid after `db.close()` (the libc
/// stdio buffer is flushed by fclose; see diagnostics/events.zig).
fn readLog(log_path: [:0]const u8) ![]u8 {
    var buf: [128 << 10]u8 = undefined;
    return std.Io.Dir.cwd().readFile(std.testing.io, log_path, &buf);
}

fn expectCommittedSeq(result: zom.CommitResult) !u64 {
    return switch (result) {
        .committed => |info| info.commit_sequence,
        .conflict => |c| blk: {
            std.debug.print("unexpected conflict: {any}\n", .{c});
            break :blk error.TestUnexpectedConflict;
        },
    };
}

test "trace correlation: wire_request + wire_commit join by trace id" {
    var env = try Env.init();
    defer env.deinit();
    const log_path = try env.logPath();
    defer std.testing.allocator.free(log_path);

    const trace: u64 = 0xDEADBEEF;
    var committed_seq: u64 = 0;

    {
        const c = try env.client();
        defer c.close();
        c.trace_id = trace;

        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        // Traced read (allInstances) + traced commit: both leave
        // wire_request events; the commit also leaves wire_commit.
        {
            const tx = try c.begin(.read_only);
            const scan = try tx.allInstances(class_id);
            try std.testing.expectEqual(@as(usize, 0), scan.len);
            _ = try tx.commit(null);
        }
        {
            const tx = try c.begin(.read_write);
            _ = try tx.create(class_id, layout, try encodeCustomer(a, "traced", 7));
            committed_seq = try expectCommittedSeq(try tx.commit(null));
        }
    }

    // Close flushes the log (libc stdio buffer).
    env.stop();
    const content = try readLog(log_path);

    // The traced op + commit are present, joined by the trace id.
    const wire_req_line = try expectTraceLine(content, "wire_request", trace);
    if (std.mem.indexOf(u8, wire_req_line, "event=wire_request") == null) return error.TraceLineCorrupt;
    const commit_line = try expectTraceLine(content, "wire_commit", trace);
    // The durable sequence in the log equals the sequence the reply
    // carried — the correlation a developer joins on.
    const seq_str = try std.fmt.allocPrint(std.testing.allocator, "seq={d}", .{committed_seq});
    defer std.testing.allocator.free(seq_str);
    try std.testing.expect(std.mem.indexOf(u8, commit_line, seq_str) != null);
    try std.testing.expect(std.mem.indexOf(u8, commit_line, "outcome=committed") != null);
}

test "trace correlation: untraced traffic logs neither event" {
    var env = try Env.init();
    defer env.deinit();
    const log_path = try env.logPath();
    defer std.testing.allocator.free(log_path);

    {
        const c = try env.client();
        defer c.close();
        // trace_id stays 0 (the default).

        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const tx = try c.begin(.read_write);
        _ = try tx.create(class_id, layout, try encodeCustomer(arena_state.allocator(), "quiet", 1));
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    env.stop();
    const content = try readLog(log_path);
    if (std.mem.indexOf(u8, content, "event=wire_request") != null) return error.UnexpectedWireRequest;
    if (std.mem.indexOf(u8, content, "event=wire_commit") != null) return error.UnexpectedWireCommit;
}

test "trace correlation: a traced commit conflict logs the conflict value" {
    var env = try Env.init();
    defer env.deinit();
    const log_path = try env.logPath();
    defer std.testing.allocator.free(log_path);

    const trace: u64 = 0xCAFEF00D;

    {
        const c = try env.client();
        defer c.close();
        c.trace_id = trace;

        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        // Seed one row; a second WRITER on a STALE snapshot then
        // conflicts on that serial (edition mismatch).
        {
            const tx = try c.begin(.read_write);
            _ = try tx.create(class_id, layout, try encodeCustomer(a, "seed", 1));
            _ = try expectCommittedSeq(try tx.commit(null));
        }
        // Open a reader that pins the pre-write snapshot.
        const stale = try c.begin(.read_write);
        const serial = blk: {
            const scan = try stale.allInstances(class_id);
            try std.testing.expectEqual(@as(usize, 1), scan.len);
            break :blk scan[0];
        };
        // Advance the authority past the stale snapshot.
        {
            const tx = try c.begin(.read_write);
            _ = try tx.create(class_id, layout, try encodeCustomer(a, "advance", 2));
            _ = try expectCommittedSeq(try tx.commit(null));
        }
        // The stale writer must now conflict on the seeded serial.
        try stale.update(serial, class_id, layout, try encodeCustomer(a, "stale-write", 3));
        const result = try stale.commit(null);
        switch (result) {
            .conflict => {}, // the case under test (see wire_commit's conflict log)
            .committed => return error.TestExpectedConflict,
        }
        // The remote txn was removed server-side by the conflict;
        // drop the client's pending-write tracking (commit did that
        // internally before returning the conflict value).
        // No extra cleanup call needed here.
    }

    env.stop();
    const content = try readLog(log_path);
    const commit_line = try expectTraceLine(content, "wire_commit", trace);
    try std.testing.expect(std.mem.indexOf(u8, commit_line, "outcome=conflict") != null);
    try std.testing.expect(std.mem.indexOf(u8, commit_line, "kind=") != null);
}

/// Assert at least one `event=<event>` line carries `trace=<trace>`
/// and return the LAST such line (commits happen in order, so the
/// last wire_commit is the final outcome) for content assertions.
fn expectTraceLine(content: []const u8, comptime event: []const u8, trace: u64) ![]const u8 {
    const trace_str = try std.fmt.allocPrint(std.testing.allocator, "trace={d}", .{trace});
    defer std.testing.allocator.free(trace_str);

    var found: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "event=" ++ event) == null) continue;
        if (std.mem.indexOf(u8, line, trace_str) == null) continue;
        found = line; // keep the LAST match
    }
    if (found == null) {
        std.debug.print("trace test: `event={s}` with `{s}` missing from log\n", .{ event, trace_str });
        return error.TraceEventMissing;
    }
    return found.?;
}

fn encodeCustomer(alloc: std.mem.Allocator, name: []const u8, credit: i64) ![]const u8 {
    var value = Customer{ .name = name, .credit_limit = credit };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Customer, alloc, &value, &buf);
    return buf.items;
}
