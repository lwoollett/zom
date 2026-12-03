//! kill_writer — the SIGKILL durability child (see durability_kill_test.zig).
//! argv: zom-kill-writer <db-path> <full|normal>
//! Commits 500 notes one-per-transaction, line-flushing "committed <i>"
//! after each durable commit; killed -9 by the test parent mid-loop.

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

pub fn main(init: std.process.Init) !void {
    const arena: std.mem.Allocator = init.arena.allocator();
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer it.deinit();
    _ = it.next(); // argv[0]
    const db_path = it.next() orelse return error.Usage;
    const mode = it.next() orelse return error.Usage;

    const path = try std.fmt.allocPrintSentinel(arena, "{s}", .{db_path}, 0);
    const durability: zom.Durability = if (std.mem.eql(u8, mode, "normal")) .normal else .full;

    const db = try zom.Database.open(std.heap.page_allocator, path, .{
        .event_log = .off,
        .durability = durability,
    });
    defer db.close();
    try db.registerClass(Note);
    var session = db.session();
    defer session.deinit();

    var out_buffer: [256]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), init.io, &out_buffer);
    const out = &fw.interface;

    var i: u32 = 0;
    while (i < 500) : (i += 1) {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        var buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "note-{d}", .{i}) catch unreachable;
        _ = try tx.create(Note, .{ .text = text });
        switch (try tx.commit()) {
            .committed => {
                // Flush exactly when the commit is durable: the parent
                // counts ACKs and kills after the Nth.
                try out.print("committed {d}\n", .{i});
                try out.flush();
            },
            else => return error.CommitFailed,
        }
    }
}
