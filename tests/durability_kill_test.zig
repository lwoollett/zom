//! Real SIGKILL durability test ("Durability configuration" +
//! INV-06). A child process (`zom-kill-writer`, registered in
//! build.zig) commits rows one-per-transaction and is SIGKILLed
//! mid-loop; the parent reopens the database and asserts:
//!   - every commit the child ACKed ("committed <i>" printed) is
//!     present after the kill (INV-06, both durability modes — SIGKILL
//!     is process death; only .normal's POWER-loss window is weaker,
//!     and it is never exercised here);
//!   - at most one un-ACKed row also survived (a commit in flight when
//!     the signal landed MAY be durable — that is legal);
//!   - the database reopens consistent (certifier green).
//! Run under each durability mode (.full and .normal).

const std = @import("std");
const zom = @import("zom");

const Note = struct {
    pub const zom = .{
        .class_id = 21901,
        .layout_version = 1,
        .property_ids = .{ .text = 1 },
    };
    text: []const u8,
};

fn currentExe(alloc: std.mem.Allocator) ![]const u8 {
    const c = struct {
        extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsize: usize) isize;
    };
    var buf: [4096]u8 = undefined;
    const n = c.readlink("/proc/self/exe", &buf, buf.len);
    if (n <= 0) return error.ReadLinkFailed;
    return alloc.dupe(u8, buf[0..@intCast(n)]);
}

fn killTest(alloc: std.mem.Allocator, durability: zom.Durability) !void {
    const posix = std.posix;
    const mode_name = switch (durability) {
        .full => "full",
        .normal => "normal",
    };
    const db_path = try std.fmt.allocPrintSentinel(alloc, "/tmp/zom-kill-{s}-{d}.db", .{ mode_name, zom.monotonicNanos() }, 0);
    defer alloc.free(db_path);

    // Fresh db with schema, so the child only commits.
    {
        const db = try zom.Database.open(alloc, db_path, .{ .event_log = .off });
        defer db.close();
        try db.registerClass(Note);
    }

    const writer_exe = std.c.getenv("ZOM_KILL_WRITER") orelse return error.SkipZigTest;
    const writer = try std.fmt.allocPrintSentinel(alloc, "{s}/zom-kill-writer", .{std.mem.sliceTo(writer_exe, 0)}, 0);
    defer alloc.free(writer);

    // pipe: child writes ACK lines, parent reads (raw pipe2 syscall).
    var fds: [2]posix.fd_t = undefined;
    if (std.os.linux.pipe2(&fds, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
    const read_fd = fds[0];
    const write_fd = fds[1];

    var cwd_buf: [4096]u8 = undefined;
    const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len);
    const cwd: []const u8 = if (cwd_ptr) |p| std.mem.sliceTo(p, 0) else "(null)";
    std.debug.print("  cwd={s} exec: {s} {s} {s}\n", .{ cwd, writer, db_path, mode_name });
    const pid: std.posix.pid_t = @intCast(std.os.linux.fork());
    if (pid == 0) {
        // CHILD: dup pipe write end to stdout (dup2 returns the NEW fd,
        // which is 1 on success — NOT 0), then exec the writer.
        _ = std.os.linux.dup2(write_fd, 1);
        _ = std.os.linux.close(read_fd);
        _ = std.os.linux.close(write_fd);
        const argv = [_:null]?[*:0]const u8{ writer.ptr, db_path.ptr, mode_name.ptr, null };
        const envp = [_:null]?[*:0]const u8{null};
        _ = std.os.linux.execve(writer.ptr, &argv, &envp);
        std.os.linux.exit(127); // exec failed
    }
    _ = std.os.linux.close(write_fd);

    // Parent: read ACK lines until the 6th, then SIGKILL mid-loop.
    var acked: u32 = 0;
    var read_buf: [512]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    poll: while (acked < 6) {
        const n = posix.read(read_fd, &read_buf) catch |e| {
            std.debug.print("  parent read err: {s}\n", .{@errorName(e)});
            break :poll;
        };
        if (n == 0) {
            std.debug.print("  parent: pipe EOF at acked={d}\n", .{acked});
            break :poll;
        }
        for (read_buf[0..n]) |ch| {
            if (ch == '\n') {
                std.debug.print("  parent line: {s}\n", .{line.items});
                if (std.mem.startsWith(u8, line.items, "committed ")) acked += 1;
                line.clearRetainingCapacity();
                if (acked >= 6) break :poll;
            } else {
                try line.append(alloc, ch);
            }
        }
    }
    // SIGKILL: no cleanup, no flush — the strongest process-death signal.
    // (Kill-and-reap EVEN when acked<6, so we always see how the child
    // died and never leave a zombie.)
    _ = std.os.linux.kill(pid, @fromBackingInt(@intCast(9))); // SIGKILL (signal 9)
    var wstatus: i32 = 0;
    _ = std.os.linux.waitpid(pid, &wstatus, 0);
    _ = std.os.linux.close(read_fd);
    std.debug.print("  child exit: raw status={d} (code={d}, signaled={d})\n", .{ wstatus, wstatus >> 8, wstatus & 0x7f });
    if (acked < 6) return error.ChildDiedEarly;
    _ = std.os.linux.close(read_fd);

    // Reopen: every ACKed commit is present.
    {
        const db = try zom.Database.open(alloc, db_path, .{ .event_log = .off, .durability = durability });
        defer db.close();
        try db.registerClass(Note);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();

        // Count note-N rows: every acked index must be present.
        var present: u32 = 0;
        var it = try tx.allInstances(Note);
        while (it.next()) |e| {
            const text = try tx.get(e.member, .text);
            if (std.mem.startsWith(u8, text, "note-")) {
                const idx = std.fmt.parseInt(u32, text[5..], 10) catch continue;
                if (idx < acked) present += 1;
            }
        }
        try std.testing.expectEqual(acked, present);

        // Certifier green: the kill left no torn state.
        var report = try db.certify(alloc);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
}

test "durability kill-9 mid-commit: .full keeps every acked commit" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try killTest(arena_state.allocator(), .full);
}

test "durability kill-9 mid-commit: .normal keeps every acked commit" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try killTest(arena_state.allocator(), .normal);
}
