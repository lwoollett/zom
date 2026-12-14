//! bench/embedding_workload.zig — the acceptance benchmark for the
//! zom_improvements.md embedding items (run on TARGET hardware):
//!
//!   zig build bench-embedding
//!
//! Measures, at 20k rows of a 768-f32 (3 KB) payload:
//!   1. bulk load via loadChunked (rows/sec)
//!   2. streamInstances full-extent read (rows/sec — doc bar: 20k
//!      under 60 ms total => >333k rows/s)
//!   3. per-object tx.get warm read (rows/sec — the baseline the doc
//!      measured at 12 µs/row)
//!
//! The absolute numbers are hardware-dependent; the STREAM vs GET ratio
//! is the meaningful signal (the doc measured ~4x on the export shape).

const std = @import("std");
const zom = @import("zom");

const Vec = struct {
    pub const zom = .{
        .class_id = 22000,
        .layout_version = 1,
        .property_ids = .{ .data = 1 },
    };
    data: []const u8, // raw 768-f32 bytes
};

const ROWS: usize = 20_000;
const PAYLOAD: usize = 768 * 4; // 3072 bytes

fn makeRow(_: *u64, i: usize, arena: std.mem.Allocator) zom.Error!Vec {
    const data = try arena.alloc(u8, PAYLOAD);
    @memset(data, @intCast(i & 0xff));
    return .{ .data = data };
}

pub fn main(init: std.process.Init) !void {
    const arena: std.mem.Allocator = init.arena.allocator();
    const path = try std.fmt.allocPrintSentinel(arena, "/tmp/zom-embed-bench-{d}.db", .{zom.monotonicNanos()}, 0);

    const db = try zom.Database.open(std.heap.page_allocator, path, .{
        .event_log = .off,
        .limits = zom.Limits.scan_friendly,
    });
    defer db.close();
    try db.registerClass(Vec);

    var out_buffer: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), init.io, &out_buffer);
    const out = &fw.interface;

    // 1. load
    var ctx: u64 = 0;
    {
        const t0 = zom.monotonicNanos();
        const n = try db.loadChunked(Vec, arena, ROWS, &ctx, makeRow);
        const ms = @as(f64, @floatFromInt(zom.monotonicNanos() - t0)) / 1e6;
        try out.print("load  : {d} rows in {d:.1} ms ({d:.0} rows/s)\n", .{ n, ms, @as(f64, @floatFromInt(n)) / (ms / 1000.0) });
    }

    // 2. stream
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const t0 = zom.monotonicNanos();
        var n: usize = 0;
        var bytes: usize = 0;
        var stream = try tx.streamInstances(Vec);
        defer stream.deinit();
        while (try stream.next()) |entry| {
            const v = try zom.codec.readProperty(entry.payload, 1);
            bytes += if (v) |p| p.value.len else 0;
            n += 1;
        }
        const ms = @as(f64, @floatFromInt(zom.monotonicNanos() - t0)) / 1e6;
        try out.print("stream: {d} rows in {d:.1} ms ({d:.0} rows/s, {d} MiB payloads) {s}\n", .{
            n,                                                                                    ms, @as(f64, @floatFromInt(n)) / (ms / 1000.0), bytes >> 20,
            if (ms < 60) "[doc bar met: <60ms]" else "[doc bar: <60ms NOT met on this hardware]",
        });
    }

    // 3. per-object baseline (first 2000 rows: 20k would take ~4 min)
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const sample: usize = 2000;
        const t0 = zom.monotonicNanos();
        const serials = try tx.allInstancesRaw(22000, arena);
        var n: usize = 0;
        var bytes: usize = 0;
        for (serials[0..@min(sample, serials.len)]) |s| {
            const ref = zom.Ref(Vec).fromOid(.{ .database_id = tx.db.db_id, .serial = s });
            const data = try tx.get(ref, .data);
            bytes += data.len;
            n += 1;
        }
        const ms = @as(f64, @floatFromInt(zom.monotonicNanos() - t0)) / 1e6;
        try out.print("get   : {d} rows in {d:.1} ms ({d:.0} rows/s, {d} KiB) — extrapolated full scan {d:.1} s\n", .{
            n,                                                                        ms, @as(f64, @floatFromInt(n)) / (ms / 1000.0), bytes >> 10,
            ms / 1000.0 * @as(f64, @floatFromInt(ROWS)) / @as(f64, @floatFromInt(n)),
        });
    }

    try out.flush();
}
