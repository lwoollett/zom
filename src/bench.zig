//! Performance evaluation suite ("Performance evaluation").
//!
//! `zig build bench` runs every workload against fresh databases and
//! reports median latency, throughput, conflict rates, and storage
//! growth. No throughput target is asserted: numbers are reported for
//! the declared build and durability settings. No read dependency or
//! relationship validation is skipped for these measurements.
//!
//! Every measurement commit goes through `Bench.commitTx`, which counts
//! failures; each workload ends with `assertNoFailures`, so a
//! systematically failing commit aborts the workload loudly instead of
//! reporting fast numbers for work that never landed (the dead-bench
//! catch-pattern).

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const Ref = zom.Ref;

// ---------------------------------------------------------------------------
// Model
// ---------------------------------------------------------------------------

const Customer = struct {
    pub const zom = .{
        .class_id = 10001,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const Order = struct {
    pub const zom = .{
        .class_id = 10002,
        .layout_version = 1,
        .property_ids = .{ .order_number = 1, .amount = 2, .customer = 3 },
        .relationships = .{
            .customer = .{
                .id = 60,
                .cardinality = .one_to_many,
                .on_delete = .cascade,
                .member_key = .{ .field = .order_number, .unique = true },
            },
        },
    };
    order_number: i64,
    amount: f64,
    customer: ?Ref(Customer) = null,
};

const ItemV1 = struct {
    pub const zom = .{ .class_id = 10003, .layout_version = 1, .property_ids = .{ .a = 1 } };
    a: i64,
};

const ItemV2 = struct {
    pub const zom = .{ .class_id = 10003, .layout_version = 2, .property_ids = .{ .a = 1, .b = 2 } };
    a: i64,
    b: i64,
};

fn migrateItem(alloc: std.mem.Allocator, old_payload: []const u8) anyerror![]const u8 {
    const old = try zom.codec.decode(ItemV1, old_payload, alloc);
    const value = ItemV2{ .a = old.a, .b = old.a };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(ItemV2, alloc, &value, &buf);
    return buf.items;
}

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

const now = zom.monotonicNanos;

var tmp_counter = std.atomic.Value(u64).init(0);

const BenchTmp = struct {
    path: [:0]u8,
    io: Io,
    alloc: std.mem.Allocator,

    fn create(io: Io, alloc: std.mem.Allocator) !BenchTmp {
        const n = tmp_counter.fetchAdd(1, .monotonic);
        const path = try std.fmt.allocPrintSentinel(alloc, ".zig-cache/bench-{d}-{x}", .{ n, zom.monotonicNanos() }, 0);
        errdefer alloc.free(path);
        const cwd = std.Io.Dir.cwd();
        var dir = try cwd.createDirPathOpen(io, path, .{});
        dir.close(io);
        return .{ .path = path, .io = io, .alloc = alloc };
    }

    fn cleanup(self: *BenchTmp) void {
        std.Io.Dir.cwd().deleteTree(self.io, self.path) catch {};
        self.alloc.free(self.path);
    }
};

const Stats = struct {
    samples: std.ArrayList(u64) = .empty,

    fn record(self: *Stats, alloc: std.mem.Allocator, ns: u64) void {
        self.samples.append(alloc, ns) catch {};
    }

    fn percentile(self: *Stats, p: f64) u64 {
        if (self.samples.items.len == 0) return 0;
        const idx = @min(self.samples.items.len - 1, @as(usize, @intFromFloat(@as(f64, @floatFromInt(self.samples.items.len - 1)) * p)));
        return self.samples.items[idx];
    }

    fn total(self: *Stats) u64 {
        var t: u64 = 0;
        for (self.samples.items) |s| t += s;
        return t;
    }
};

const Bench = struct {
    io: Io,
    alloc: std.mem.Allocator, // arena for the whole run
    tmp: BenchTmp,
    path: [:0]u8,
    db: *zom.Database,
    session: zom.Session,
    samples: Stats = .{},
    ops: u64 = 0,
    failed_commits: u64 = 0,

    /// Measurement commits must never fail silently: a systematically
    /// failing commit would still record a sample and report *fast*
    /// numbers (the dead-bench catch-pattern; see shared_collection's
    /// conflict-rate precedent). Every measurement commit goes through
    /// here and `assertNoFailures` fails the workload loudly.
    fn commitTx(self: *Bench, tx: anytype) void {
        _ = tx.commit() catch {
            self.failed_commits += 1;
        };
    }

    fn assertNoFailures(self: *Bench, w: *Io.Writer, name: []const u8) !void {
        if (self.failed_commits != 0) {
            try w.print("  {s}: {d} COMMIT(S) FAILED — numbers above are NOT throughput\n\n", .{ name, self.failed_commits });
            return error.BenchCommitFailed;
        }
    }

    fn open(io: Io, alloc: std.mem.Allocator, name: []const u8, register: bool) !Bench {
        const tmp = try BenchTmp.create(io, alloc);
        const path = try std.fmt.allocPrintSentinel(alloc, "{s}/{s}.db", .{ tmp.path, name }, 0);
        const db = try zom.Database.open(std.heap.page_allocator, path, .{ .event_log = .off });
        errdefer db.close();
        if (register) {
            try db.registerClass(Customer);
            try db.registerClass(Order);
        }
        return .{
            .io = io,
            .alloc = alloc,
            .tmp = tmp,
            .path = path,
            .db = db,
            .session = db.session(),
        };
    }

    fn close(self: *Bench) void {
        self.session.deinit();
        self.db.close();
        self.alloc.free(self.path);
        self.tmp.cleanup();
    }

    fn fileSize(self: *Bench, suffix: []const u8) u64 {
        const p = std.fmt.allocPrintSentinel(self.alloc, "{s}{s}", .{ self.path, suffix }, 0) catch return 0;
        defer self.alloc.free(p);
        const st = std.Io.Dir.cwd().statFile(self.io, p, .{}) catch return 0;
        return @intCast(st.size);
    }
};

fn fmtUs(ns: u64, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d:>9}.{d:0>1}", .{ ns / 1000, (ns % 1000) / 100 }) catch "?";
}

var line_buf: [256]u8 = undefined;

pub fn main(init: std.process.Init) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var stdout_buffer: [4096]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const w = &fw.interface;

    try w.print("== zom performance report ==\n", .{});
    try w.print("sqlite={s} (vendored) durability=WAL,synchronous=FULL build={s} mode=embedded\n\n", .{
        zom.sqlite.libVersionString(),
        @tagName(@import("builtin").mode),
    });
    try w.print("each workload reports its primary measurements (latencies in us)\n\n", .{});

    benchRepeatedReads(init.io, alloc, w) catch |e| try w.print("repeated_reads: {s}\n", .{@errorName(e)});
    benchTraversal(init.io, alloc, w) catch |e| try w.print("reference_traversal: {s}\n", .{@errorName(e)});
    benchIndependentUpdates(init.io, alloc, w) catch |e| try w.print("independent_updates: {s}\n", .{@errorName(e)});
    benchSharedCollectionInserts(init.io, alloc, w) catch |e| try w.print("shared_collection_inserts: {s}\n", .{@errorName(e)});
    benchSeqInPlaceStorm(init.io, alloc, w) catch |e| try w.print("seq_inplace_storm: {s}\n", .{@errorName(e)});
    benchMemberKeyUpdates(init.io, alloc, w) catch |e| try w.print("member_key_updates: {s}\n", .{@errorName(e)});
    benchCascadeDeletes(init.io, alloc, w) catch |e| try w.print("parent_child_deletion: {s}\n", .{@errorName(e)});
    benchRemoteReads(init.io, alloc, w) catch |e| try w.print("remote_batched_reads: {s}\n", .{@errorName(e)});
    benchNotifications(init.io, alloc, w) catch |e| try w.print("notification_fanout: {s}\n", .{@errorName(e)});
    benchLongReaders(init.io, alloc, w) catch |e| try w.print("long_running_readers: {s}\n", .{@errorName(e)});
    benchMigration(init.io, alloc, w) catch |e| try w.print("schema_migration: {s}\n", .{@errorName(e)});

    try w.flush();
}

// ---------------------------------------------------------------------------
// Workloads
// ---------------------------------------------------------------------------

fn benchRepeatedReads(io: Io, alloc: std.mem.Allocator, w: *Io.Writer) !void {
    var b = try Bench.open(io, alloc, "reads", false);
    defer b.close();
    const n_objects = 1000;
    const n_txns = 20;

    // Dataset.
    {
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        var i: i64 = 0;
        while (i < n_objects) : (i += 1) {
            _ = try tx.create(Customer, .{ .name = "customer", .credit_limit = i });
        }
        b.commitTx(&tx);
    }
    const size_before = b.fileSize("");

    // Sample: each transaction reads every object once.
    const t0 = now();
    var round: u64 = 0;
    while (round < n_txns) : (round += 1) {
        const s = now();
        var tx = try b.session.begin(.read_only);
        defer tx.deinit();
        var i: u64 = 1;
        while (i <= n_objects) : (i += 1) {
            const r = try tx.readRaw(i);
            // Result verification (dead-bench audit): an empty/foreign
            // payload would still time as a fast read. The seed wrote
            // credit_limit = serial - 1; decode and assert it round-trips.
            const c = try zom.codec.decode(Customer, r.payload, alloc);
            if (c.credit_limit != @as(i64, @intCast(i - 1))) return error.BenchMismatch;
        }
        b.commitTx(&tx);
        b.samples.record(alloc, now() - s);
    }
    const total_ns = now() - t0;

    var p50: [16]u8 = undefined;
    try w.print("{s:<28} {d:>7} {s} ... total={d}ms reads/s={d}\n", .{
        "repeated_reads",
        b.samples.samples.items.len,
        fmtUs(b.samples.percentile(0.50), &p50),
        total_ns / std.time.ns_per_ms,
        @as(u64, n_txns * n_objects) * std.time.ns_per_s / @max(total_ns, 1),
    });
    try w.print("  db_growth={d}B dataset={d} objects\n\n", .{ b.fileSize("") - size_before, n_objects });
    try b.assertNoFailures(w, "repeated_reads");
}

fn benchTraversal(io: Io, alloc: std.mem.Allocator, w: *Io.Writer) !void {
    var b = try Bench.open(io, alloc, "traversal", true);
    defer b.close();
    const orders_per = 200;

    var c_oid: zom.Oid = undefined;
    {
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "acme", .credit_limit = 1 });
        c_oid = c.oid;
        var i: i64 = 0;
        while (i < orders_per) : (i += 1) {
            _ = try tx.create(Order, .{ .order_number = i, .amount = 1, .customer = c });
        }
        b.commitTx(&tx);
    }

    var round: u64 = 0;
    while (round < 50) : (round += 1) {
        const s = now();
        var tx = try b.session.begin(.read_only);
        defer tx.deinit();
        var members = try tx.inverseOf(Ref(Customer).fromOid(c_oid), Order, .customer);
        var seen: u64 = 0;
        while (members.next()) |_| seen += 1;
        // Result verification: a silently-empty inverse index would time
        // as a fast traversal; fail loudly instead of reporting it.
        if (seen != orders_per) return error.BenchMismatch;
        b.ops += seen;
        b.commitTx(&tx);
        b.samples.record(alloc, now() - s);
    }
    var p50: [16]u8 = undefined;
    try w.print("{s:<28} {d:>7} {s} per_inverse_of({d} members) traversed={d}\n\n", .{
        "reference_traversal",
        b.samples.samples.items.len,
        fmtUs(b.samples.percentile(0.50), &p50),
        orders_per,
        b.ops,
    });
    try b.assertNoFailures(w, "reference_traversal");
}

fn benchIndependentUpdates(io: Io, alloc: std.mem.Allocator, w: *Io.Writer) !void {
    var b = try Bench.open(io, alloc, "updates", false);
    defer b.close();
    const n_objects = 500;

    {
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        var i: i64 = 0;
        while (i < n_objects) : (i += 1) {
            _ = try tx.create(Customer, .{ .name = "x", .credit_limit = i });
        }
        b.commitTx(&tx);
    }

    var round: u64 = 0;
    while (round < n_objects) : (round += 1) {
        const s = now();
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        const r = try tx.readRaw(round + 1);
        var payload: std.ArrayList(u8) = .empty;
        const value = Customer{ .name = "x", .credit_limit = @as(i64, @intCast(round)) + 1000 };
        try zom.codec.encode(Customer, alloc, &value, &payload);
        _ = r;
        try tx.updateRaw(round + 1, 10001, 1, payload.items);
        b.commitTx(&tx);
        b.samples.record(alloc, now() - s);
    }
    var p50: [16]u8 = undefined;
    try w.print("{s:<28} {d:>7} {s} commits/s={d}\n\n", .{
        "independent_updates",
        b.samples.samples.items.len,
        fmtUs(b.samples.percentile(0.50), &p50),
        b.samples.samples.items.len * std.time.ns_per_s / @max(b.samples.total(), 1),
    });
    try b.assertNoFailures(w, "independent_updates");
}

fn benchSharedCollectionInserts(io: Io, alloc: std.mem.Allocator, w: *Io.Writer) !void {
    var b = try Bench.open(io, alloc, "shared", true);
    defer b.close();
    const n_inserts = 500;

    var dict_oid: zom.Oid = undefined;
    {
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        dict_oid = (try tx.createDict(Order, i64)).oid;
        b.commitTx(&tx);
    }

    // Contention-free inserts into one shared dictionary; the paired
    // interleave below measures the conflict rate on the same collection.
    var round: u64 = 0;
    while (round < n_inserts) : (round += 1) {
        const s = now();
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        const key: i64 = @intCast(round);
        const o = try tx.create(Order, .{ .order_number = key, .amount = 1, .customer = null });
        try tx.dictPut(zom.DictRef(Order, i64).fromOid(dict_oid), key, o);
        b.commitTx(&tx);
        b.samples.record(alloc, now() - s);
    }

    // Contention interleave on the SAME shared dictionary: A and B each
    // read a DISTINCT live key, then re-key it. INSERT-ONLY semantics
    // ("Uniqueness policy semantics", decided 2026-12-03) make a
    // direct dictPut of a live key with a different member a stage-time
    // DuplicateKey, so the re-key is explicit: dictRemove then dictPut.
    // Fine-grained per-entry deps on disjoint keys mean neither tx
    // should conflict with the other; the counter measures the actual
    // validation abort rate under contention on one collection.
    var conflicts: u64 = 0;
    var iters: u64 = 0;
    while (iters < 50) : (iters += 1) {
        const key_a: i64 = @intCast(iters * 2);
        const key_b: i64 = key_a + 1;
        var tx_a = try b.session.begin(.read_write);
        defer tx_a.deinit();
        var tx_b = try b.session.begin(.read_write);
        defer tx_b.deinit();
        _ = try tx_a.dictGet(zom.DictRef(Order, i64).fromOid(dict_oid), key_a);
        _ = try tx_b.dictGet(zom.DictRef(Order, i64).fromOid(dict_oid), key_b);
        const oa = try tx_a.create(Order, .{ .order_number = key_a, .amount = 1, .customer = null });
        try tx_a.dictRemove(zom.DictRef(Order, i64).fromOid(dict_oid), key_a);
        try tx_a.dictPut(zom.DictRef(Order, i64).fromOid(dict_oid), key_a, oa);
        _ = tx_a.commit() catch {
            conflicts += 1;
            continue;
        };
        const ob = try tx_b.create(Order, .{ .order_number = key_b, .amount = 1, .customer = null });
        try tx_b.dictRemove(zom.DictRef(Order, i64).fromOid(dict_oid), key_b);
        try tx_b.dictPut(zom.DictRef(Order, i64).fromOid(dict_oid), key_b, ob);
        const res = tx_b.commit() catch {
            conflicts += 1;
            continue;
        };
        _ = res;
    }

    var p50: [16]u8 = undefined;
    try w.print("{s:<28} {d:>7} {s} commits/s={d} conflict_rate={d}/{d} (different keys: 0 expected)\n\n", .{
        "shared_collection_inserts",
        b.samples.samples.items.len,
        fmtUs(b.samples.percentile(0.50), &p50),
        b.samples.samples.items.len * std.time.ns_per_s / @max(b.samples.total(), 1),
        conflicts,
        @as(u64, 50),
    });
    try b.assertNoFailures(w, "shared_collection_inserts");
}

fn benchSeqInPlaceStorm(io: Io, alloc: std.mem.Allocator, w: *Io.Writer) !void {
    var b = try Bench.open(io, alloc, "seqstorm", true);
    defer b.close();
    // zom_issues #1's exact shape: Fisher–Yates via in-place
    // removeAt+insertAt on a 200-element seq in ONE transaction
    // (the 52-card dealer shuffle, scaled). Before the sequence
    // overlay this was O(n^3) (per-op finalEntries replay + shift
    // rewrites); now one list mutation per op + one REPLACE at commit.
    const n: u64 = 200;

    var seq_oid: zom.Oid = undefined;
    {
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        const seq = try tx.createSeq(Order);
        var i: u64 = 0;
        while (i < n) : (i += 1) {
            const o = try tx.create(Order, .{ .order_number = @intCast(i), .amount = 1, .customer = null });
            try tx.seqAppend(seq, o);
        }
        seq_oid = seq.oid;
        b.commitTx(&tx);
    }

    const seq = zom.SeqRef(Order).fromOid(seq_oid);
    const t0 = now();
    {
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        var i: u64 = n;
        while (i > 1) : (i -= 1) {
            const j: u64 = @as(u64, zom.randomBelow(@intCast(i)));
            const member = (try tx.seqGet(seq, j)).?;
            try tx.seqRemoveAt(seq, j);
            try tx.seqInsertAt(seq, @as(u64, zom.randomBelow(@intCast(i))), member);
        }
        b.commitTx(&tx);
    }
    const dt = now() - t0;
    try w.print("seq_inplace_storm: {d} in-place ops on {d} entries: {d} us total\n", .{ n, n, dt / 1000 });
    try b.assertNoFailures(w, "seq_inplace_storm");
}

fn benchMemberKeyUpdates(io: Io, alloc: std.mem.Allocator, w: *Io.Writer) !void {
    var b = try Bench.open(io, alloc, "mk", true);
    defer b.close();
    const n = 500;

    var c_oid: zom.Oid = undefined;
    var order_oids: std.ArrayList(zom.Oid) = .empty;
    {
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "c", .credit_limit = 1 });
        c_oid = c.oid;
        var i: i64 = 0;
        while (i < n) : (i += 1) {
            const o = try tx.create(Order, .{ .order_number = i, .amount = 1, .customer = c });
            try order_oids.append(alloc, o.oid);
        }
        b.commitTx(&tx);
    }

    // Rekey every order (member-key + edge + version maintenance per commit).
    var round: u64 = 0;
    while (round < n) : (round += 1) {
        const s = now();
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        try tx.set(Ref(Order).fromOid(order_oids.items[round]), .order_number, @as(i64, @intCast(round)) + 100_000);
        b.commitTx(&tx);
        b.samples.record(alloc, now() - s);
    }

    // Verify the dictionary followed.
    var tx = try b.session.begin(.read_only);
    defer tx.deinit();
    const count = try tx.mkCount(Ref(Customer).fromOid(c_oid), Order, .customer);
    b.commitTx(&tx);
    if (count != n) {
        try w.print("  member_key MISMATCH: {d} != {d}\n", .{ count, n });
        return error.BenchMismatch;
    }

    var p50: [16]u8 = undefined;
    try w.print("{s:<28} {d:>7} {s} commits/s={d}\n\n", .{
        "member_key_updates",
        b.samples.samples.items.len,
        fmtUs(b.samples.percentile(0.50), &p50),
        b.samples.samples.items.len * std.time.ns_per_s / @max(b.samples.total(), 1),
    });
    try b.assertNoFailures(w, "member_key_updates");
}

fn benchCascadeDeletes(io: Io, alloc: std.mem.Allocator, w: *Io.Writer) !void {
    var b = try Bench.open(io, alloc, "cascade", true);
    defer b.close();
    const parents = 25;
    const children_per = 20;

    var parent_oids: std.ArrayList(zom.Oid) = .empty;
    {
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        var p: i64 = 0;
        while (p < parents) : (p += 1) {
            const c = try tx.create(Customer, .{ .name = "parent", .credit_limit = p });
            try parent_oids.append(alloc, c.oid);
            var k: i64 = 0;
            while (k < children_per) : (k += 1) {
                _ = try tx.create(Order, .{ .order_number = k, .amount = 1, .customer = c });
            }
        }
        b.commitTx(&tx);
    }

    var round: u64 = 0;
    while (round < parents) : (round += 1) {
        const s = now();
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Customer).fromOid(parent_oids.items[round]));
        b.commitTx(&tx);
        b.samples.record(alloc, now() - s);
    }

    var p50: [16]u8 = undefined;
    try w.print("{s:<28} {d:>7} {s} per_cascade={d}objs db={d}B\n\n", .{
        "parent_child_deletion",
        b.samples.samples.items.len,
        fmtUs(b.samples.percentile(0.50), &p50),
        @as(u64, children_per) + 1,
        b.fileSize(""),
    });
    try b.assertNoFailures(w, "parent_child_deletion");
}

fn benchRemoteReads(io: Io, alloc: std.mem.Allocator, w: *Io.Writer) !void {
    var b = try Bench.open(io, alloc, "remote", false);
    defer b.close();

    const n_objects = 200;
    const rounds = 20;
    {
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        var i: i64 = 0;
        while (i < n_objects) : (i += 1) {
            _ = try tx.create(Customer, .{ .name = "r", .credit_limit = i });
        }
        b.commitTx(&tx);
    }

    const server = try zom.Server.start(std.heap.page_allocator, b.db, @splat(7));
    defer server.stop();
    const client = try zom.Client.connect(std.heap.page_allocator, "127.0.0.1", server.port(), @splat(7));
    defer client.close();

    var serials: std.ArrayList(u64) = .empty;
    var i: u64 = 1;
    while (i <= n_objects) : (i += 1) try serials.append(alloc, i);

    // Cold batch (values) then warm batches (certificates).
    var round: u64 = 0;
    var cold_bytes: u64 = 0;
    while (round < rounds) : (round += 1) {
        const s = now();
        const tx = try client.begin(.read_only);
        const entries = try tx.readBatch(serials.items);
        // Result verification: every serial must come back present with
        // the right class id — an empty batch would still report fast
        // round-trip numbers.
        if (entries.len != serials.items.len) return error.BenchMismatch;
        for (entries) |e| {
            if (!e.present) return error.BenchMismatch;
            if (e.class_id != 10001) return error.BenchMismatch; // Customer
        }
        _ = try tx.commit(null);
        b.samples.record(alloc, now() - s);
        if (round == 0) cold_bytes = client.stats.bytes_received;
    }
    const per_batch_bytes = (client.stats.bytes_received - cold_bytes) / @max(rounds - 1, 1);

    var p50: [16]u8 = undefined;
    try w.print("{s:<28} {d:>7} {s} round_trips={d} warm_bytes/batch={d} certs_off={d}%\n\n", .{
        "remote_batched_reads",
        b.samples.samples.items.len,
        fmtUs(b.samples.percentile(0.50), &p50),
        client.stats.round_trips,
        per_batch_bytes,
        @as(u64, 100) - per_batch_bytes * 100 / @max(cold_bytes, 1),
    });
    try b.assertNoFailures(w, "remote_batched_reads");
}

const FanCollector = struct {
    delivered: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    fn cb(ctx: *anyopaque, n: zom.Notification) void {
        const self: *FanCollector = @ptrCast(@alignCast(ctx));
        if (n.kind == .object_changed) _ = self.delivered.fetchAdd(1, .monotonic);
    }
};

fn benchNotifications(io: Io, alloc: std.mem.Allocator, w: *Io.Writer) !void {
    var b = try Bench.open(io, alloc, "notify", false);
    defer b.close();

    var collectors: [8]FanCollector = @splat(FanCollector{});
    for (&collectors) |*c| {
        try b.db.notifications.subscribe(.{ .ctx = c, .callback = FanCollector.cb });
    }

    const changed_per_commit = 100;
    const commits = 20;
    var round: u64 = 0;
    while (round < commits) : (round += 1) {
        const s = now();
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        var i: u64 = 0;
        while (i < changed_per_commit) : (i += 1) {
            _ = try tx.create(Customer, .{ .name = "n", .credit_limit = 0 });
        }
        b.commitTx(&tx);
        b.samples.record(alloc, now() - s);
    }

    var total: u64 = 0;
    for (&collectors) |*c| {
        total += c.delivered.load(.monotonic);
        b.db.notifications.unsubscribe(c);
    }

    var p50: [16]u8 = undefined;
    try w.print("{s:<28} {d:>7} {s} subs={d} delivered={d} expected={d} backlog={d}/commit\n\n", .{
        "notification_fanout",
        b.samples.samples.items.len,
        fmtUs(b.samples.percentile(0.50), &p50),
        @as(u64, 8),
        total,
        @as(u64, commits * changed_per_commit * 8),
        @as(u64, changed_per_commit),
    });
    if (total != commits * changed_per_commit * 8) {
        try w.print("  notification_fanout MISMATCH: delivered {d} != expected {d}\n", .{ total, commits * changed_per_commit * 8 });
        return error.BenchMismatch;
    }
    try b.assertNoFailures(w, "notification_fanout");
}

fn benchLongReaders(io: Io, alloc: std.mem.Allocator, w: *Io.Writer) !void {
    var b = try Bench.open(io, alloc, "wal", false);
    defer b.close();

    {
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        var i: i64 = 0;
        while (i < 100) : (i += 1) {
            _ = try tx.create(Customer, .{ .name = "w", .credit_limit = i });
        }
        b.commitTx(&tx);
    }

    // Hold a read snapshot open while the writer commits repeatedly; the
    // WAL cannot checkpoint past the reader's snapshot.
    var reader = try b.session.begin(.read_only);
    defer reader.deinit();
    const snapshot_seq = reader.snapshot_seq;

    var round: u64 = 0;
    while (round < 200) : (round += 1) {
        const s = now();
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        try tx.set(Ref(Customer).fromOid(.{ .database_id = b.db.db_id, .serial = 1 }), .credit_limit, @as(i64, @intCast(round)));
        b.commitTx(&tx);
        b.samples.record(alloc, now() - s);
    }

    const wal = b.fileSize("-wal");
    try w.print("{s:<28} snapshot_age={d} wal_growth={d}B commits_during={d} p50={s}\n\n", .{
        "long_running_readers",
        b.db.commit_seq -| snapshot_seq,
        wal,
        @as(u64, 200),
        fmtUs(b.samples.percentile(0.50), &line_buf),
    });
    try b.assertNoFailures(w, "long_running_readers");
}

fn benchMigration(io: Io, alloc: std.mem.Allocator, w: *Io.Writer) !void {
    var b = try Bench.open(io, alloc, "migrate", false);
    defer b.close();
    const n = 2000;

    {
        var tx = try b.session.begin(.read_write);
        defer tx.deinit();
        var i: i64 = 0;
        while (i < n) : (i += 1) {
            _ = try tx.create(ItemV1, .{ .a = i });
        }
        b.commitTx(&tx);
    }

    const plan = zom.MigrationPlan{
        .new_epoch = 2,
        .steps = &.{.{ .class_id = 10003, .new_layout_version = 2, .transform = migrateItem }},
    };

    // Offline migration.
    {
        const s = now();
        try b.db.migrateSchema(plan);
        const offline = now() - s;
        try w.print("{s:<28} offline={d}ms objects={d} objs/s={d}\n", .{
            "schema_migration",
            offline / std.time.ns_per_ms,
            @as(u64, n),
            @as(u64, n) * std.time.ns_per_s / @max(offline, 1),
        });
        try b.assertNoFailures(w, "schema_migration/offline");
    }

    // Online: shadow in batches of 500 while transactions keep committing,
    // then activate (a fresh epoch: the offline pass above consumed epoch 2).
    const online_plan = zom.MigrationPlan{
        .new_epoch = 3,
        .steps = &.{.{ .class_id = 10003, .new_layout_version = 2, .transform = migrateItem }},
    };
    {
        var tx2 = try b.session.begin(.read_write);
        defer tx2.deinit();
        var i: i64 = 0;
        while (i < 200) : (i += 1) {
            _ = try tx2.create(ItemV1, .{ .a = i });
        }
        _ = tx2.commit() catch {
            b.failed_commits += 1;
        };

        const s = now();
        var shadowed: u64 = 0;
        while (true) {
            const done = try b.db.migrationShadowStep(online_plan, 500);
            shadowed += done;
            if (done == 0) break;
        }
        try b.db.migrationActivate(online_plan);
        const online = now() - s;
        // Result verification: shadowing must have covered every row —
        // a no-op shadow pass would report instant prepare time.
        if (shadowed != n + 200) return error.BenchMismatch;
        try w.print("{s:<28} online_prepare={d}ms shadowed={d} total={d} objs/s={d}\n\n", .{
            "schema_migration",
            online / std.time.ns_per_ms,
            shadowed,
            @as(u64, n + 200),
            @as(u64, n + 200) * std.time.ns_per_s / @max(online, 1),
        });
        try b.assertNoFailures(w, "schema_migration/online");
    }
}
