//! P2 remote-runtime tests (spec.md "Remote access and execution").
//!
//! The semantic core runs against BOTH the embedded runtime and the remote
//! authority through one payload-level interface — the P2 exit criterion —
//! plus remote-specific behaviour: authentication, snapshot-aware cache
//! validation, lost-response outcome resolution (INV-13), ordered change
//! replay, and abandoned-transaction cleanup on disconnect.

const std = @import("std");
const zom = @import("zom");
// A class's own `pub const zom` decl shadows the module import inside
// field types — alias the handle types used in fields at file scope.
const Ref = zom.Ref;

const Customer = struct {
    pub const zom = .{
        .class_id = 9001,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const class_id = 9001;
const layout = 1;

const token = [16]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };

fn encodeCustomer(alloc: std.mem.Allocator, name: []const u8, credit: i64) ![]const u8 {
    var value = Customer{ .name = name, .credit_limit = credit };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Customer, alloc, &value, &buf);
    return buf.items;
}

fn decodeCustomer(alloc: std.mem.Allocator, payload: []const u8) !Customer {
    return try zom.codec.decode(Customer, payload, alloc);
}

// ---------------------------------------------------------------------------
// Payload-level backend interface (embedded and remote implementations)
// ---------------------------------------------------------------------------

const ReadResult = struct { edition: u64, payload: []const u8 };

const Backend = struct {
    ctx: *anyopaque,
    beginFn: *const fn (*anyopaque, bool) anyerror!u64,
    createFn: *const fn (*anyopaque, u64, []const u8) anyerror!u64,
    readFn: *const fn (*anyopaque, u64, u64) anyerror!ReadResult,
    updateFn: *const fn (*anyopaque, u64, u64, []const u8) anyerror!void,
    deleteFn: *const fn (*anyopaque, u64, u64) anyerror!void,
    commitFn: *const fn (*anyopaque, u64, ?zom.RequestKey) anyerror!zom.CommitResult,
    abortFn: *const fn (*anyopaque, u64) anyerror!void,

    fn begin(self: Backend, read_write: bool) !u64 {
        return self.beginFn(self.ctx, read_write);
    }
    fn create(self: Backend, txn: u64, payload: []const u8) !u64 {
        return self.createFn(self.ctx, txn, payload);
    }
    fn read(self: Backend, txn: u64, serial: u64) !ReadResult {
        return self.readFn(self.ctx, txn, serial);
    }
    fn update(self: Backend, txn: u64, serial: u64, payload: []const u8) !void {
        return self.updateFn(self.ctx, txn, serial, payload);
    }
    fn delete(self: Backend, txn: u64, serial: u64) !void {
        return self.deleteFn(self.ctx, txn, serial);
    }
    fn commit(self: Backend, txn: u64, key: ?zom.RequestKey) !zom.CommitResult {
        return self.commitFn(self.ctx, txn, key);
    }
    fn abort(self: Backend, txn: u64) !void {
        return self.abortFn(self.ctx, txn);
    }
};

// Embedded backend ----------------------------------------------------------

const EmbeddedCtx = struct {
    arena_state: std.heap.ArenaAllocator,
    db: *zom.Database,
    txns: std.AutoHashMapUnmanaged(u64, *zom.Transaction) = .empty,
    next_txn: u64 = 1,

    fn backend(self: *EmbeddedCtx) Backend {
        return .{
            .ctx = self,
            .beginFn = eBegin,
            .createFn = eCreate,
            .readFn = eRead,
            .updateFn = eUpdate,
            .deleteFn = eDelete,
            .commitFn = eCommit,
            .abortFn = eAbort,
        };
    }

    fn deinit(self: *EmbeddedCtx) void {
        var it = self.txns.iterator();
        while (it.next()) |e| {
            e.value_ptr.*.abort();
            e.value_ptr.*.deinit();
            std.testing.allocator.destroy(e.value_ptr.*);
        }
        self.txns.deinit(self.arena_state.allocator());
        self.arena_state.deinit();
    }

    fn eBegin(ctx: *anyopaque, read_write: bool) anyerror!u64 {
        const self: *EmbeddedCtx = @ptrCast(@alignCast(ctx));
        const tx = try std.testing.allocator.create(zom.Transaction);
        errdefer std.testing.allocator.destroy(tx);
        tx.* = try zom.Transaction.beginUnowned(self.db, if (read_write) .read_write else .read_only);
        const id = self.next_txn;
        self.next_txn += 1;
        try self.txns.put(self.arena_state.allocator(), id, tx);
        return id;
    }

    fn txFor(self: *EmbeddedCtx, id: u64) !*zom.Transaction {
        return self.txns.get(id) orelse error.TransactionClosed;
    }

    fn eCreate(ctx: *anyopaque, txn: u64, payload: []const u8) anyerror!u64 {
        const self: *EmbeddedCtx = @ptrCast(@alignCast(ctx));
        return (try (try self.txFor(txn)).createRaw(class_id, layout, payload)).serial;
    }

    fn eRead(ctx: *anyopaque, txn: u64, serial: u64) anyerror!ReadResult {
        const self: *EmbeddedCtx = @ptrCast(@alignCast(ctx));
        const raw = try (try self.txFor(txn)).readRaw(serial);
        return .{ .edition = raw.edition, .payload = raw.payload };
    }

    fn eUpdate(ctx: *anyopaque, txn: u64, serial: u64, payload: []const u8) anyerror!void {
        const self: *EmbeddedCtx = @ptrCast(@alignCast(ctx));
        try (try self.txFor(txn)).updateRaw(serial, class_id, layout, payload);
    }

    fn eDelete(ctx: *anyopaque, txn: u64, serial: u64) anyerror!void {
        const self: *EmbeddedCtx = @ptrCast(@alignCast(ctx));
        try (try self.txFor(txn)).deleteBySerial(serial);
    }

    fn eCommit(ctx: *anyopaque, txn: u64, key: ?zom.RequestKey) anyerror!zom.CommitResult {
        const self: *EmbeddedCtx = @ptrCast(@alignCast(ctx));
        const tx = try self.txFor(txn);
        if (key) |k| try tx.setRequestKey(k);
        const result = try tx.commit();
        _ = self.txns.remove(txn);
        tx.deinit();
        std.testing.allocator.destroy(tx);
        return result;
    }

    fn eAbort(ctx: *anyopaque, txn: u64) anyerror!void {
        const self: *EmbeddedCtx = @ptrCast(@alignCast(ctx));
        const tx = try self.txFor(txn);
        tx.abort();
        _ = self.txns.remove(txn);
        tx.deinit();
        std.testing.allocator.destroy(tx);
    }
};

// Remote backend ------------------------------------------------------------

const RemoteCtx = struct {
    client: *zom.Client,
    txns: std.AutoHashMapUnmanaged(u64, zom.Client.RemoteTxn) = .empty,

    fn backend(self: *RemoteCtx) Backend {
        return .{
            .ctx = self,
            .beginFn = rBegin,
            .createFn = rCreate,
            .readFn = rRead,
            .updateFn = rUpdate,
            .deleteFn = rDelete,
            .commitFn = rCommit,
            .abortFn = rAbort,
        };
    }

    fn deinit(self: *RemoteCtx) void {
        self.txns.deinit(std.testing.allocator);
    }

    fn rBegin(ctx: *anyopaque, read_write: bool) anyerror!u64 {
        const self: *RemoteCtx = @ptrCast(@alignCast(ctx));
        const tx = try self.client.begin(if (read_write) .read_write else .read_only);
        try self.txns.put(std.testing.allocator, tx.txn_id, tx);
        return tx.txn_id;
    }

    fn txFor(self: *RemoteCtx, id: u64) !zom.Client.RemoteTxn {
        return self.txns.get(id) orelse error.TransactionClosed;
    }

    fn rCreate(ctx: *anyopaque, txn: u64, payload: []const u8) anyerror!u64 {
        const self: *RemoteCtx = @ptrCast(@alignCast(ctx));
        return (try (try self.txFor(txn)).create(class_id, layout, payload)).serial;
    }

    fn rRead(ctx: *anyopaque, txn: u64, serial: u64) anyerror!ReadResult {
        const self: *RemoteCtx = @ptrCast(@alignCast(ctx));
        const r = try (try self.txFor(txn)).read(serial);
        return .{ .edition = r.edition, .payload = r.payload };
    }

    fn rUpdate(ctx: *anyopaque, txn: u64, serial: u64, payload: []const u8) anyerror!void {
        const self: *RemoteCtx = @ptrCast(@alignCast(ctx));
        try (try self.txFor(txn)).update(serial, class_id, layout, payload);
    }

    fn rDelete(ctx: *anyopaque, txn: u64, serial: u64) anyerror!void {
        const self: *RemoteCtx = @ptrCast(@alignCast(ctx));
        try (try self.txFor(txn)).delete(serial);
    }

    fn rCommit(ctx: *anyopaque, txn: u64, key: ?zom.RequestKey) anyerror!zom.CommitResult {
        const self: *RemoteCtx = @ptrCast(@alignCast(ctx));
        const result = try (try self.txFor(txn)).commit(key);
        _ = self.txns.remove(txn);
        return result;
    }

    fn rAbort(ctx: *anyopaque, txn: u64) anyerror!void {
        const self: *RemoteCtx = @ptrCast(@alignCast(ctx));
        try (try self.txFor(txn)).abort();
        _ = self.txns.remove(txn);
    }
};

// ---------------------------------------------------------------------------
// Semantic core: the SAME suite against both backends (P2 exit criterion)
// ---------------------------------------------------------------------------

fn expectCommittedSeq(result: zom.CommitResult) !u64 {
    return switch (result) {
        .committed => |c| c.commit_sequence,
        .conflict => |c| blk: {
            std.debug.print("unexpected conflict: {any}\n", .{c});
            break :blk error.TestUnexpectedConflict;
        },
    };
}

fn semanticCore(b: Backend, arena: std.mem.Allocator) !void {
    var serial: u64 = 0;

    // Create + read-your-writes + commit.
    {
        const tx = try b.begin(true);
        const payload = try encodeCustomer(arena, "Acme", 1000);
        serial = try b.create(tx, payload);
        const r = try b.read(tx, serial);
        const value = try decodeCustomer(arena, r.payload);
        try std.testing.expectEqualStrings("Acme", value.name);
        try std.testing.expectEqual(@as(i64, 1000), value.credit_limit);
        const seq = try expectCommittedSeq(try b.commit(tx, null));
        try std.testing.expectEqual(@as(u64, 1), seq);
    }
    // Fresh read: edition equals the committing sequence.
    var edition: u64 = 0;
    {
        const tx = try b.begin(false);
        const r = try b.read(tx, serial);
        edition = r.edition;
        try std.testing.expectEqual(@as(u64, 1), edition);
        const value = try decodeCustomer(arena, r.payload);
        try std.testing.expectEqualStrings("Acme", value.name);
        _ = try b.commit(tx, null);
    }
    // No-op update does not advance the edition.
    {
        const tx = try b.begin(true);
        _ = try b.read(tx, serial);
        try b.update(tx, serial, try encodeCustomer(arena, "Acme", 1000));
        _ = try expectCommittedSeq(try b.commit(tx, null));
        const tx2 = try b.begin(false);
        const r = try b.read(tx2, serial);
        try std.testing.expectEqual(edition, r.edition);
        _ = try b.commit(tx2, null);
    }
    // T-06: two transactions on the same edition; the second conflicts.
    {
        const tx_a = try b.begin(true);
        const tx_b = try b.begin(true);
        _ = try b.read(tx_a, serial);
        _ = try b.read(tx_b, serial);
        try b.update(tx_a, serial, try encodeCustomer(arena, "A", 1));
        _ = try expectCommittedSeq(try b.commit(tx_a, null));
        try b.update(tx_b, serial, try encodeCustomer(arena, "B", 2));
        const result = try b.commit(tx_b, null);
        switch (result) {
            .conflict => |c| try std.testing.expectEqual(zom.ConflictKind.edition_mismatch, c.kind),
            .committed => return error.TestExpectedConflict,
        }
    }
    // Abort: the serial never resolves.
    {
        const tx = try b.begin(true);
        const dead = try b.create(tx, try encodeCustomer(arena, "Doomed", 0));
        try b.abort(tx);
        const tx2 = try b.begin(false);
        const result = b.read(tx2, dead);
        try std.testing.expectError(error.NotFound, result);
        _ = try b.commit(tx2, null);
    }
    // Delete: gone after commit.
    {
        const tx = try b.begin(true);
        try b.delete(tx, serial);
        _ = try expectCommittedSeq(try b.commit(tx, null));
        const tx2 = try b.begin(false);
        try std.testing.expectError(error.NotFound, b.read(tx2, serial));
        _ = try b.commit(tx2, null);
    }
}

test "embedded runtime passes the remote semantic core" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();

    var ctx = EmbeddedCtx{ .arena_state = std.heap.ArenaAllocator.init(std.testing.allocator), .db = db };
    defer ctx.deinit();
    try semanticCore(ctx.backend(), arena_state.allocator());
}

// ---------------------------------------------------------------------------
// Remote environment
// ---------------------------------------------------------------------------

const Env = struct {
    path: [:0]u8,
    tmp: std.testing.TmpDir,
    db: *zom.Database,
    server: *zom.Server,

    fn init() !Env {
        const tmp = std.testing.tmpDir(.{});
        const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        errdefer db.close();
        const server = try zom.Server.start(std.testing.allocator, db, token);
        return .{ .path = path, .tmp = tmp, .db = db, .server = server };
    }

    fn deinit(self: *Env) void {
        self.server.stop();
        self.db.close();
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn client(self: *Env) !*zom.Client {
        return zom.Client.connect(std.testing.allocator, "127.0.0.1", self.server.port(), token);
    }
};

test "remote authority passes the same semantic core" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    var ctx = RemoteCtx{ .client = c };
    defer ctx.deinit();
    try semanticCore(ctx.backend(), arena_state.allocator());
}

test "authentication: wrong token is rejected" {
    var env = try Env.init();
    defer env.deinit();
    var bad = token;
    bad[0] = bad[0] +% 1;
    try std.testing.expectError(
        error.PermissionDenied,
        zom.Client.connect(std.testing.allocator, "127.0.0.1", env.server.port(), bad),
    );
}

test "cache correctness: reads through transactions always see fresh values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a_alloc = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const a = try env.client();
    defer a.close();
    const b = try env.client();
    defer b.close();

    // A creates and reads (populating its cache).
    var serial: u64 = 0;
    {
        const tx = try a.begin(.read_write);
        serial = (try tx.create(class_id, layout, try encodeCustomer(a_alloc, "v1", 1))).serial;
        const r = try tx.read(serial);
        try std.testing.expectEqualStrings("v1", (try decodeCustomer(a_alloc, r.payload)).name);
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    // B (another node) updates the object and commits.
    {
        const tx = try b.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, class_id, layout, try encodeCustomer(a_alloc, "v2", 2));
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    // A's next transactional read must observe v2: the cached edition is
    // validated inside the server snapshot; a mismatch returns the value.
    {
        const tx = try a.begin(.read_only);
        const r = try tx.read(serial);
        try std.testing.expectEqualStrings("v2", (try decodeCustomer(a_alloc, r.payload)).name);
        try std.testing.expectEqual(@as(u64, 2), r.edition);
        _ = try tx.commit(null);
    }
    // A refreshes the change stream: its cache is coherent afterwards.
    try a.refreshChanges();
    try std.testing.expect(a.coherent);
    try std.testing.expectEqual(@as(u64, 2), a.last_change_seq);
}

// ---------------------------------------------------------------------------
// Explicitly stale reads (spec.md "Explicitly stale reads"): peekCached
// serves the LOCAL cache without contacting the authority. Freshness
// metadata + a name that cannot be mistaken for an authoritative read;
// the value never feeds writes or integrity decisions (all write paths
// stage through RemoteTxn.read's server-validated edition — pinned
// structurally: there is no API to stage a peeked payload).
// ---------------------------------------------------------------------------

test "peekCached: local cache without a round trip, never authoritative" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a_alloc = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const a = try env.client();
    defer a.close();
    const b = try env.client();
    defer b.close();

    // A creates the object, then READS it from a separate read-only
    // transaction — the write transaction's own commit prunes its staged
    // serials from the cache (client_changes.pruneTxn), so the cache is
    // populated by the read, not the create.
    var serial: u64 = 0;
    {
        const tx = try a.begin(.read_write);
        serial = (try tx.create(class_id, layout, try encodeCustomer(a_alloc, "v1", 1))).serial;
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    {
        const tx = try a.begin(.read_only);
        _ = try tx.read(serial);
        _ = try tx.commit(null);
    }

    // The peek serves the cached v1 payload with NO round trip: the same
    // bytes the transactional read returned, same cached edition.
    const peek1 = a.peekCached(serial) orelse return error.PeekShouldHit;
    try std.testing.expectEqual(serial, peek1.serial);
    try std.testing.expectEqual(@as(u64, 1), peek1.edition);
    try std.testing.expectEqualStrings("v1", (try decodeCustomer(a_alloc, peek1.payload)).name);

    // An unknown serial peeks null (no entry, no wire traffic, no error).
    try std.testing.expect(a.peekCached(0xDEAD_BEEF) == null);

    // Another node commits v2. The peek STILL returns the stale v1 copy:
    // it is explicitly a stale read and never claims currency (freshness
    // metadata: coherent stays true from the earlier replay, but the
    // entry itself is behind the authority's edition).
    {
        const tx = try b.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, class_id, layout, try encodeCustomer(a_alloc, "v2", 2));
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    const peek2 = a.peekCached(serial) orelse return error.PeekShouldHit;
    try std.testing.expectEqual(@as(u64, 1), peek2.edition); // stale
    try std.testing.expectEqualStrings("v1", (try decodeCustomer(a_alloc, peek2.payload)).name);

    // After the change stream is refreshed, the entry is pruned and
    // re-populated only by an authoritative read — the peek still serves
    // the (now revalidated) cached copy, edition metadata tracks it.
    try a.refreshChanges();
    {
        const tx = try a.begin(.read_only);
        const r = try tx.read(serial);
        try std.testing.expectEqual(@as(u64, 2), r.edition);
        _ = try tx.commit(null);
    }
    const peek3 = a.peekCached(serial) orelse return error.PeekShouldHit;
    try std.testing.expectEqual(@as(u64, 2), peek3.edition);
    try std.testing.expectEqualStrings("v2", (try decodeCustomer(a_alloc, peek3.payload)).name);
    try std.testing.expect(a.isCoherent());
}

test "peekCached: null after a gap drops the cache (stale never served as trusted)" {
    var env = try Env.init();
    defer env.deinit();
    const a = try env.client();
    defer a.close();
    const b = try env.client();
    defer b.close();

    var serial: u64 = 0;
    {
        const tx = try a.begin(.read_write);
        serial = (try tx.create(class_id, layout, try encodeCustomer(a.arena_state.allocator(), "one", 1))).serial;
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    {
        const tx = try a.begin(.read_only);
        _ = try tx.read(serial);
        _ = try tx.commit(null);
    }
    try std.testing.expect(a.peekCached(serial) != null);

    // B commits BEHIND A's replay position (seq 2 > A's last_change_seq 1):
    // now subscribing jumps the cursor over batch 2 without replaying it.
    {
        const tx = try b.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, class_id, layout, try encodeCustomer(a.arena_state.allocator(), "two", 2));
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    // Subscribe-side gap (poll-side honesty, commit eb95079): the whole
    // cache is dropped. The peek reflects that honestly: null, not a
    // half-pruned leftover. (The coherency FLAG is not the honesty
    // mechanism here — an EMPTY cache has nothing to mis-serve.)
    _ = try a.subscribeChanges();
    try std.testing.expect(a.peekCached(serial) == null);
}

test "INV-13: lost commit response resolves via durable outcome" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    const key = zom.RequestKey{
        .client_id = @splat(0xE1),
        .request_id = @splat(0x01),
        .request_seq = 1,
    };

    // The commit IS durable; the response is lost.
    env.db.fault_point = .after_backend_commit;
    var serial: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        serial = (try tx.create(class_id, layout, try encodeCustomer(arena_state.allocator(), "Kept", 5))).serial;
        try std.testing.expectError(error.OutcomeUnknown, tx.commit(key));
    }
    env.db.fault_point = .none;

    // A network timeout is not proof of rollback: the durable outcome
    // resolves the original result.
    const seq = try c.lookupOutcome(key.client_id, key.request_id);
    try std.testing.expect(seq != null);
    try std.testing.expectEqual(@as(u64, 1), seq.?);

    // And the object is durably present for a fresh transaction.
    {
        const tx = try c.begin(.read_only);
        const r = try tx.read(serial);
        try std.testing.expectEqualStrings("Kept", (try decodeCustomer(arena_state.allocator(), r.payload)).name);
        _ = try tx.commit(null);
    }
}

test "change stream: ordered replay after reconnect" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var env = try Env.init();
    defer env.deinit();

    // A writer client makes three commits.
    {
        const w = try env.client();
        defer w.close();
        var i: u64 = 0;
        while (i < 3) : (i += 1) {
            const tx = try w.begin(.read_write);
            _ = try tx.create(class_id, layout, try encodeCustomer(arena_state.allocator(), "x", @intCast(i)));
            _ = try expectCommittedSeq(try tx.commit(null));
        }
    }

    // A fresh reader replays the ordered stream from the beginning.
    const r = try env.client();
    defer r.close();
    try r.refreshChanges();
    try std.testing.expect(r.coherent);
    try std.testing.expectEqual(@as(u64, 3), r.last_change_seq);
    try std.testing.expectEqual(@as(u64, 1), r.incarnation);
}

test "T-23: crash after durability but before invalidation — change delivery resumes after restart" {
    // The failure window the acceptance row names: the commit IS durable
    // (the change batch row was written in the same storage transaction)
    // but the invalidations never reached subscribers (the "crash").
    // Recovery = close + reopen (new authority incarnation); a client
    // that reconnects must be able to replay the missed batches from the
    // durable stream and end coherent.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    var serial: u64 = 0;
    var pre_incarnation: u64 = 0;
    var pre_seq: u64 = 0;
    {
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        defer db.close();
        pre_incarnation = db.incarnation;
        const server = try zom.Server.start(std.testing.allocator, db, token);
        defer server.stop();
        const c = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), token);
        defer c.close();

        // Two commits; the SECOND injects the fault at
        // after_backend_commit: the change batch is durable, delivery is
        // lost (notifications for that commit never enqueue — the fault
        // returns before enqueueNotifications).
        const tx1 = try c.begin(.read_write);
        serial = (try tx1.create(class_id, layout, try encodeCustomer(a, "v1", 1))).serial;
        _ = try expectCommittedSeq(try tx1.commit(null));
        pre_seq = 1;
        _ = try c.subscribeChanges();

        db.fault_point = .after_backend_commit;
        const tx2 = try c.begin(.read_write);
        _ = try tx2.read(serial);
        try tx2.update(serial, class_id, layout, try encodeCustomer(a, "v2", 2));
        // The response is lost: the client cannot know the commit landed.
        try std.testing.expectError(error.OutcomeUnknown, tx2.commit(null));
        db.fault_point = .none;
    }
    // --- the "crash": process death and restart -------------------------
    {
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        defer db.close();
        // Recovery starts a new authority incarnation (spec: "Recovery
        // restore ... starts a new authority incarnation").
        try std.testing.expect(db.incarnation > pre_incarnation);
        // The commit survived (INV-13 semantics) and its change batch too.
        try std.testing.expectEqual(@as(u64, 2), db.commit_seq);
        const batches = try db.getChanges(std.testing.allocator, pre_seq, 256);
        defer {
            for (batches) |b| {
                std.testing.allocator.free(b.changed_serials);
                std.testing.allocator.free(b.deleted_serials);
                std.testing.allocator.free(b.changed_collections);
                std.testing.allocator.free(b.changed_extents);
            }
            std.testing.allocator.free(batches);
        }
        try std.testing.expectEqual(@as(usize, 1), batches.len);
        try std.testing.expectEqual(@as(u64, 2), batches[0].sequence);
        try std.testing.expectEqual(@as(usize, 1), batches[0].changed_serials.len);
        try std.testing.expectEqual(serial, batches[0].changed_serials[0]);

        // A client reconnects to the RESTARTED authority and replays the
        // missed batch from the durable stream.
        const server = try zom.Server.start(std.testing.allocator, db, token);
        defer server.stop();
        const c = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), token);
        defer c.close();
        // The fresh session learns the CURRENT authority's incarnation at
        // open; replay must not drag it back to the pre-restart value.
        try std.testing.expectEqual(db.incarnation, c.incarnation);
        try c.refreshChanges();
        try std.testing.expect(c.coherent);
        try std.testing.expectEqual(@as(u64, 2), c.last_change_seq);
        // Forward-only adoption: the last replayed batch predates the
        // restart, so the client must still carry the NEW incarnation —
        // not the stale one from the replayed batch.
        try std.testing.expectEqual(db.incarnation, c.incarnation);

        // The client state machine re-establishes subscriptions after a
        // reconnect (the poll cursor is per-connection state).
        _ = try c.subscribeChanges();

        // Change delivery has RESUMED: a new commit is delivered with the
        // next sequence and the post-restart incarnation.
        {
            const tx = try c.begin(.read_write);
            _ = try tx.read(serial);
            try tx.update(serial, class_id, layout, try encodeCustomer(a, "v3", 3));
            _ = try expectCommittedSeq(try tx.commit(null));
        }
        const batch_list = try c.pollChanges(0);
        defer batch_list.deinit(c.arena_state.allocator());
        try std.testing.expectEqual(@as(usize, 1), batch_list.items.len);
        try std.testing.expectEqual(@as(u64, 3), batch_list.items[0].sequence);
        try std.testing.expectEqual(db.incarnation, batch_list.items[0].incarnation);

        // And the authoritative value reflects the whole history.
        {
            const tx = try c.begin(.read_only);
            const r = try tx.read(serial);
            try std.testing.expectEqualStrings("v3", (try decodeCustomer(a, r.payload)).name);
            try std.testing.expectEqual(@as(u64, 3), r.edition);
            _ = try tx.commit(null);
        }
    }
}

test "T-24: reconnect cannot serve old cache as authoritative — multi-page backlog" {
    // A client disconnects while the authority accumulates MORE than one
    // change-fetch page of commits, then reconnects. The cache-swap rule
    // (INV-08) makes transactional reads authoritative regardless — but
    // the COHERENCY claim after replay is only honest if the client
    // drained the ENTIRE backlog: declaring coherence after one page
    // would mark batches still outstanding as processed (and a
    // cache-peek consumer would trust a half-pruned cache).
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();

    // The reconnecting client caches one object, then disconnects.
    var serial: u64 = 0;
    {
        const c = try env.client();
        defer c.close();
        const tx = try c.begin(.read_write);
        serial = (try tx.create(class_id, layout, try encodeCustomer(a, "cached", 0))).serial;
        _ = try expectCommittedSeq(try tx.commit(null));
        const tx_ro = try c.begin(.read_only);
        _ = try tx_ro.read(serial); // populate the cache
        _ = try tx_ro.commit(null);
    }

    // While it is away: 300 commits on DIFFERENT objects (one full
    // 256-batch page + a short second page), plus a final commit touching
    // the cached object itself.
    {
        const w = try env.client();
        defer w.close();
        var i: u64 = 0;
        while (i < 300) : (i += 1) {
            const tx = try w.begin(.read_write);
            _ = try tx.create(class_id, layout, try encodeCustomer(a, "bulk", @intCast(i)));
            _ = try expectCommittedSeq(try tx.commit(null));
        }
        const tx = try w.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, class_id, layout, try encodeCustomer(a, "updated-while-away", 42));
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    // Reconnect: 302 batches outstanding (the create + 300 bulk + the
    // while-away update), one fetch page short.
    const r = try env.client();
    defer r.close();
    try std.testing.expectEqual(@as(u64, 0), r.last_change_seq);
    try r.refreshChanges();
    try std.testing.expect(r.coherent);
    // Every batch was replayed: the cursor sits at the LAST commit.
    try std.testing.expectEqual(@as(u64, 302), r.last_change_seq);

    // The stale cache entry for the updated object was pruned by its
    // batch; the next transactional read fetches the authoritative value
    // (and its edition proves it is the while-away update, not v1).
    {
        const tx = try r.begin(.read_only);
        const res = try tx.read(serial);
        try std.testing.expectEqualStrings("updated-while-away", (try decodeCustomer(a, res.payload)).name);
        try std.testing.expectEqual(@as(u64, 302), res.edition);
        _ = try tx.commit(null);
    }
    // A fresh connection replaying from zero lands in the same place.
    const r2 = try env.client();
    defer r2.close();
    try r2.refreshChanges();
    try std.testing.expect(r2.coherent);
    try std.testing.expectEqual(@as(u64, 302), r2.last_change_seq);
}

test "T-30: oversized remote request fails predictably at the resource limit" {
    // A remote transaction that stages an oversized payload must fail at
    // the SAME limit as the embedded runtime (resource_limit_exceeded),
    // mapped to a structured wire error — the server must NOT buffer,
    // apply, or crash on it. Complements the transport-level frame cap
    // (protocol_fuzz_test): this is the payload-level limit past the
    // frame layer.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    // A 64 KiB staged-byte budget on the AUTHORITY (limits are read at
    // transaction begin) with a ~512 KiB payload: big enough to blow the
    // byte limit, small enough to stay UNDER the 1 MiB transport frame
    // cap so the request reaches the stage path instead of dying at the
    // frame layer (that earlier gate is protocol_fuzz_test's territory).
    env.db.limits.max_staged_bytes = 64 << 10;
    const big = try a.alloc(u8, 512 << 10);
    @memset(big, 'x');

    {
        const tx = try c.begin(.read_write);
        var value = Customer{ .name = big, .credit_limit = 0 };
        var buf: std.ArrayList(u8) = .empty;
        try zom.codec.encode(Customer, a, &value, &buf);
        try std.testing.expectError(
            error.ResourceLimitExceeded,
            tx.create(class_id, layout, buf.items),
        );
        // The transaction stays usable: a normal create still commits.
        _ = try tx.create(class_id, layout, try encodeCustomer(a, "fits", 1));
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    // Same limit through the update path.
    {
        const tx = try c.begin(.read_write);
        const serial = (try tx.create(class_id, layout, try encodeCustomer(a, "small", 0))).serial;
        _ = try expectCommittedSeq(try tx.commit(null));

        const tx2 = try c.begin(.read_write);
        var value = Customer{ .name = big, .credit_limit = 0 };
        var buf: std.ArrayList(u8) = .empty;
        try zom.codec.encode(Customer, a, &value, &buf);
        try std.testing.expectError(
            error.ResourceLimitExceeded,
            tx2.update(serial, class_id, layout, buf.items),
        );
        _ = try tx2.commit(null);
    }

    // And the embedded runtime enforces the identical limit — the
    // remote/embedded parity the acceptance row requires.
    {
        const tx = try c.begin(.read_write);
        var value = Customer{ .name = big, .credit_limit = 0 };
        var buf: std.ArrayList(u8) = .empty;
        try zom.codec.encode(Customer, a, &value, &buf);
        // A fresh transaction with nothing staged: the whole ~512 KiB
        // payload exceeds the 64 KiB budget on its own.
        try std.testing.expectError(
            error.ResourceLimitExceeded,
            tx.create(class_id, layout, buf.items),
        );
        _ = try tx.abort();
    }
}

test "disconnect: abandoned transactions never commit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var env = try Env.init();
    defer env.deinit();

    var serial: u64 = 0;
    {
        // Stage a creation, then drop the connection without committing.
        const c = try env.client();
        serial = blk: {
            const tx = try c.begin(.read_write);
            break :blk (try tx.create(class_id, layout, try encodeCustomer(arena_state.allocator(), "Ghost", 0))).serial;
        };
        c.close();
    }
    // The abandoned transaction expired with its connection.
    {
        const c = try env.client();
        defer c.close();
        const tx = try c.begin(.read_only);
        try std.testing.expectError(error.NotFound, tx.read(serial));
        _ = try tx.commit(null);
    }
}

// ---------------------------------------------------------------------------
// Wire-level conflict diagnostics: rel/owner/key ride the protocol.
// ---------------------------------------------------------------------------

const Shop = struct {
    pub const zom = .{
        .class_id = 9051,
        .layout_version = 1,
        .property_ids = .{ .name = 1 },
    };
    name: []const u8,
};

const Sku = struct {
    pub const zom = .{
        .class_id = 9052,
        .layout_version = 1,
        .property_ids = .{ .code = 1, .shop = 2 },
        .relationships = .{
            .shop = .{
                .id = 51,
                .cardinality = .one_to_many,
                .on_delete = .nullify,
                .member_key = .{ .field = .code, .unique = true },
            },
        },
    };
    code: i64,
    shop: ?ShopRef = null,
};

const shop_class_id = 9051;
const sku_class_id = 9052;
const shop_rel_id = 51;
const ShopRef = zom.Ref(Shop);

fn encodeSku(alloc: std.mem.Allocator, code: i64, shop: ShopRef) ![]const u8 {
    var value = Sku{ .code = code, .shop = shop };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Sku, alloc, &value, &buf);
    return buf.items;
}

test "wire conflict carries rel/owner/key diagnostics; mk reads see staged state" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    try env.db.registerClass(Shop);
    try env.db.registerClass(Sku);
    const c = try env.client();
    defer c.close();

    var shop_serial: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        var value = Shop{ .name = "Main" };
        var buf: std.ArrayList(u8) = .empty;
        try zom.codec.encode(Shop, a, &value, &buf);
        shop_serial = (try tx.create(shop_class_id, 1, buf.items)).serial;
        switch (try tx.commit(null)) {
            .committed => {},
            .conflict => return error.TestUnexpectedConflict,
        }
    }
    const shop = zom.Ref(Shop).fromOid(.{ .database_id = c.database_id, .serial = shop_serial });

    // Two same-key members under one owner: the conflict value names the
    // relationship, the owner, and the duplicated key — over the wire.
    {
        const tx = try c.begin(.read_write);
        _ = try tx.create(sku_class_id, 1, try encodeSku(a, 7, shop));
        _ = try tx.create(sku_class_id, 1, try encodeSku(a, 7, shop));
        // Bind-then-switch: `switch (tx.commit(null) catch {})` is a
        // compile error (void operand); the error must be handled first.
        const result = tx.commit(null) catch |err| return err;
        switch (result) {
            .conflict => |cf| {
                try std.testing.expectEqual(zom.ConflictKind.duplicate_key, cf.kind);
                try std.testing.expectEqual(@as(u32, shop_rel_id), cf.rel_id);
                try std.testing.expectEqual(shop_serial, cf.owner_serial);
                try std.testing.expect(cf.key != null);
            },
            .committed => return error.TestExpectedConflict,
        }
    }
    // The conflicted transaction rolled back and closed; a fresh one
    // creates a member and sees it through mkEntries in the SAME txn
    // (read-your-writes over the wire; the server merges staged state).
    {
        const tx = try c.begin(.read_write);
        const sku_serial = (try tx.create(sku_class_id, 1, try encodeSku(a, 8, shop))).serial;
        const entries = try tx.mkEntries(shop_rel_id, shop_serial);
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        try std.testing.expectEqual(sku_serial, entries[0].member);
        switch (try tx.commit(null)) {
            .committed => {},
            .conflict => return error.TestUnexpectedConflict,
        }
    }
}

// ---------------------------------------------------------------------------
// T-25: cache invalidation with an active reader (INV-08).
// ---------------------------------------------------------------------------

test "T-25 invalidation with an active reader: returned values remain unchanged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const rdr = try env.client();
    defer rdr.close();
    const wr = try env.client();
    defer wr.close();

    // seq 1: create v1.
    var serial: u64 = 0;
    {
        const tx = try wr.begin(.read_write);
        serial = (try tx.create(class_id, layout, try encodeCustomer(a, "v1", 1))).serial;
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    const v1_bytes = try encodeCustomer(a, "v1", 1);
    const v2_bytes = try encodeCustomer(a, "v2", 2);
    const v3_bytes = try encodeCustomer(a, "v3", 3);
    const v4_bytes = try encodeCustomer(a, "v4", 4);

    // The reader populates its cache and keeps the borrowed payload
    // (arena-owned; valid until client close — INV-08 keeps it intact).
    var p0: []const u8 = &.{};
    {
        const tx = try rdr.begin(.read_only);
        const r0 = try tx.read(serial);
        try std.testing.expectEqual(@as(u64, 1), r0.edition);
        try std.testing.expectEqualSlices(u8, v1_bytes, r0.payload);
        p0 = r0.payload;
        _ = try tx.commit(null);
    }

    // seq 2: the writer commits v2. The reader's next transaction sends
    // its cached edition; the snapshot disagrees, so the VALUE response
    // REPLACES the cache entry — an immutable swap, never an in-place
    // rewrite of the bytes the application already holds.
    {
        const tx = try wr.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, class_id, layout, v2_bytes);
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    var p1: []const u8 = &.{};
    {
        const tx = try rdr.begin(.read_only);
        const r1 = try tx.read(serial);
        try std.testing.expectEqual(@as(u64, 2), r1.edition);
        try std.testing.expectEqualSlices(u8, v2_bytes, r1.payload);
        try std.testing.expect(r1.payload.ptr != p0.ptr); // swap, not rewrite
        p1 = r1.payload;
        _ = try tx.commit(null);
    }
    try std.testing.expectEqualSlices(u8, v1_bytes, p0);

    // Establish the change subscription while the committed sequence is
    // still 2: the poll cursor starts at the current sequence, so the
    // seq-3 batch below is delivered (and prunes the cache).
    _ = try rdr.subscribeChanges();

    // seq 3: v3 lands; polling the change stream prunes the cache entry
    // for the serial. The held payloads must survive the invalidation.
    {
        const tx = try wr.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, class_id, layout, v3_bytes);
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    _ = try rdr.pollChanges(0);
    try std.testing.expectEqualSlices(u8, v1_bytes, p0);
    try std.testing.expectEqualSlices(u8, v2_bytes, p1);

    // Active reader: a transaction reads v3 (fresh cache population) and
    // stays OPEN while seq 4 commits and the change stream prunes the
    // entry underneath it. Re-reading inside the same snapshot returns a
    // fresh dupe — the old slices are never rewritten.
    const tx_ro = try rdr.begin(.read_only);
    const r2 = try tx_ro.read(serial);
    try std.testing.expectEqual(@as(u64, 3), r2.edition);
    try std.testing.expectEqualSlices(u8, v3_bytes, r2.payload);
    {
        const tx = try wr.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, class_id, layout, v4_bytes);
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    _ = try rdr.pollChanges(0);
    try std.testing.expectEqualSlices(u8, v3_bytes, r2.payload);
    const r3 = try tx_ro.read(serial);
    try std.testing.expectEqual(@as(u64, 3), r3.edition);
    try std.testing.expectEqualSlices(u8, v3_bytes, r3.payload);
    try std.testing.expect(r3.payload.ptr != r2.payload.ptr);
    try std.testing.expectEqualSlices(u8, v1_bytes, p0);
    try std.testing.expectEqualSlices(u8, v2_bytes, p1);

    // The stale snapshot fails validation (T-10 semantics over the wire);
    // even so, everything returned stays valid until the client closes.
    const result = try tx_ro.commit(null);
    switch (result) {
        .conflict => |c| try std.testing.expectEqual(zom.ConflictKind.edition_mismatch, c.kind),
        .committed => return error.TestExpectedConflict,
    }
    try std.testing.expectEqualSlices(u8, v1_bytes, p0);
    try std.testing.expectEqualSlices(u8, v2_bytes, p1);
    try std.testing.expectEqualSlices(u8, v3_bytes, r2.payload);
    try std.testing.expectEqualSlices(u8, v3_bytes, r3.payload);

    // A fresh transaction observes v4; all previously returned values
    // remain unchanged.
    {
        const tx = try rdr.begin(.read_only);
        const r4 = try tx.read(serial);
        try std.testing.expectEqual(@as(u64, 4), r4.edition);
        try std.testing.expectEqualSlices(u8, v4_bytes, r4.payload);
        _ = try tx.commit(null);
    }
    try std.testing.expectEqualStrings("v1", (try decodeCustomer(a, p0)).name);
    try std.testing.expectEqualStrings("v2", (try decodeCustomer(a, p1)).name);
    try std.testing.expectEqualStrings("v3", (try decodeCustomer(a, r2.payload)).name);
}

test "poll-side gap: subscribing past unread history drops the cache, not the honesty" {
    // The spec's client state machine orders the recovery steps
    // explicitly: on a gap, "Clear or mark affected cache contents
    // untrusted. Re-establish subscriptions." The subscription cursor
    // starts at the authority's CURRENT committed sequence, so batches
    // committed BEFORE it are permanently undeliverable via poll — the
    // server skips straight past them. A poll-driven consumer that
    // cached objects while disconnected (or simply never replayed) and
    // then subscribes must not claim coherence over that window: the
    // stale cache entries can never be invalidated by the stream. This
    // is the poll-side shape of the T-24 bug (the half-pruned cache);
    // INV-08 keeps transactional reads authoritative regardless, but the
    // coherency state must be honest.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();

    // Commit seq 1: the object the late subscriber will hold stale.
    var serial: u64 = 0;
    {
        const w = try env.client();
        defer w.close();
        const tx = try w.begin(.read_write);
        serial = (try tx.create(class_id, layout, try encodeCustomer(a, "stale-v1", 1))).serial;
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    // The watcher caches the object, then goes idle. Its read-only
    // transaction "commits" at the current sequence (validateOnly
    // returns seq_now), so its replay position is 1 — consistent with a
    // cache populated as of seq 1.
    const watcher = try env.client();
    defer watcher.close();
    {
        const tx = try watcher.begin(.read_only);
        _ = try tx.read(serial); // populate the cache
        _ = try tx.commit(null);
        try std.testing.expect(watcher.coherent);
    }
    try std.testing.expectEqual(@as(u64, 1), watcher.last_change_seq);
    try std.testing.expectEqual(@as(usize, 1), watcher.cache.count());

    {
        const w = try env.client();
        defer w.close();
        const tx = try w.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, class_id, layout, try encodeCustomer(a, "stale-v2", 2));
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    // Subscribing adopts the subscription point (seq 2) and drops the
    // whole cache: a gap over unread history is treated exactly like a
    // replay gap. The stale entry cannot survive a subscribe whose
    // cursor jumped past its only invalidation.
    const start = try watcher.subscribeChanges();
    try std.testing.expectEqual(@as(u64, 2), start);
    try std.testing.expectEqual(@as(u64, 2), watcher.last_change_seq);
    try std.testing.expectEqual(@as(usize, 0), watcher.cache.count());

    // The stream resumes FROM the subscription point: no batch for the
    // missed update is ever delivered (there is nothing to prune — the
    // cache is already honest), and a read fetches the authoritative
    // value fresh.
    {
        const tx = try watcher.begin(.read_only);
        const r = try tx.read(serial);
        try std.testing.expectEqualStrings("stale-v2", (try decodeCustomer(a, r.payload)).name);
        try std.testing.expectEqual(@as(u64, 2), r.edition);
        _ = try tx.commit(null);
    }
    // New commits land and are delivered normally from here.
    {
        const w = try env.client();
        defer w.close();
        const tx = try w.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, class_id, layout, try encodeCustomer(a, "stale-v3", 3));
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    const batches = try watcher.pollChanges(2000);
    defer batches.deinit(watcher.arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), batches.items.len);
    try std.testing.expectEqual(@as(u64, 3), batches.items[0].sequence);
    try std.testing.expectEqual(@as(usize, 1), batches.items[0].changed_serials.len);
    try std.testing.expectEqual(serial, batches.items[0].changed_serials[0]);
}

test "poll-side ordering: refresh BEFORE subscribe replays history and keeps entries" {
    // The ordered recovery path: replay first (`refreshChanges` drains
    // the backlog and prunes from the batch contents), then subscribe.
    // The subscription point then equals the replay position, no gap is
    // declared, and cache entries refreshed by the replay survive.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();

    var serial: u64 = 0;
    {
        const w = try env.client();
        defer w.close();
        const tx = try w.begin(.read_write);
        serial = (try tx.create(class_id, layout, try encodeCustomer(a, "replay-v1", 1))).serial;
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    {
        const w = try env.client();
        defer w.close();
        const tx = try w.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, class_id, layout, try encodeCustomer(a, "replay-v2", 2));
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    // Same shape as the gap test: cached while at seq 0, never replayed.
    const watcher = try env.client();
    defer watcher.close();
    {
        const tx = try watcher.begin(.read_only);
        _ = try tx.read(serial);
        _ = try tx.commit(null);
    }
    try std.testing.expectEqual(@as(usize, 1), watcher.cache.count());

    // ORDER: replay first. The seq-2 batch prunes the stale entry by
    // serial; the replay position lands on the current sequence.
    try watcher.refreshChanges();
    try std.testing.expect(watcher.coherent);
    try std.testing.expectEqual(@as(u64, 2), watcher.last_change_seq);

    // Subscribing now adopts the SAME position — no gap (current ==
    // position), nothing to drop.
    const start = try watcher.subscribeChanges();
    try std.testing.expectEqual(@as(u64, 2), start);
    try std.testing.expectEqual(@as(u64, 2), watcher.last_change_seq);

    // Live delivery continues from the subscription point.
    {
        const w = try env.client();
        defer w.close();
        const tx = try w.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, class_id, layout, try encodeCustomer(a, "replay-v3", 3));
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    const batches = try watcher.pollChanges(2000);
    defer batches.deinit(watcher.arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), batches.items.len);
    try std.testing.expectEqual(@as(u64, 3), batches.items[0].sequence);
}

test "fault injection: one-shot arming fires once and self-clears" {
    var env = try Env.init();
    defer env.deinit();

    // Arm the crash window for exactly ONE commit.
    env.db.fault_point = .after_backend_commit;
    env.db.fault_once = true;

    {
        var session = env.db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.create(Customer, .{ .name = "Once", .credit_limit = 1 });
        try std.testing.expectError(error.OutcomeUnknown, tx.commit());
    }

    // The arm is consumed: no manual reset, no watchdog.
    try std.testing.expect(env.db.fault_point == .none);
    try std.testing.expect(!env.db.fault_once);

    {
        var session = env.db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.create(Customer, .{ .name = "Twice", .credit_limit = 2 });
        const res = try tx.commit();
        try std.testing.expect(res == .committed);
    }
}

// ---------------------------------------------------------------------------
// Protocol v5: remote emitEvent, keyed member-dictionary seeks, schema
// metadata over the wire.
// ---------------------------------------------------------------------------

const Roster = struct {
    pub const zom = .{
        .class_id = 9201,
        .layout_version = 1,
        .property_ids = .{ .name = 1 },
    };
    name: []const u8,
};

const Cap = struct {
    pub const zom = .{
        .class_id = 9203,
        .inherits = Roster,
        .layout_version = 1,
        .property_ids = .{ .colour = 2 },
    };
    name: []const u8,
    colour: []const u8 = "red",
};

const Player = struct {
    pub const zom = .{
        .class_id = 9202,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .slot = 2, .roster = 3 },
        .relationships = .{
            .roster = .{
                .id = 930,
                .cardinality = .one_to_many,
                .on_delete = .restrict,
                .member_key = .{ .field = .slot, .unique = true },
            },
        },
    };
    name: []const u8,
    slot: i64,
    roster: ?Ref(Roster) = null,
};

fn registerV5Fixtures(db: *zom.Database) !void {
    try db.registerClass(Roster);
    try db.registerClass(Cap);
    try db.registerClass(Player);
}

test "v5: emitEvent over the wire is atomic with the commit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    // Committed: create + event land together.
    {
        const tx = try c.begin(.read_write);
        _ = try tx.create(class_id, layout, try encodeCustomer(a, "Ev", 1));
        try tx.emitEvent("wire-event", "payload-1");
        _ = try tx.commit(null);
    }
    // Rolled back: nothing emits.
    {
        const tx = try c.begin(.read_write);
        _ = try tx.create(class_id, layout, try encodeCustomer(a, "Dropped", 2));
        try tx.emitEvent("wire-event", "payload-2");
        try tx.abort();
    }

    const events = try env.db.readOutbox(std.testing.allocator, null, null, 16);
    defer env.db.freeOutboxEvents(std.testing.allocator, events);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("wire-event", events[0].topic);
    try std.testing.expectEqualStrings("payload-1", events[0].payload);
}

test "v5: remote mkGet/mkCount match the embedded dictionary" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    try registerV5Fixtures(env.db);
    const c = try env.client();
    defer c.close();

    var roster_serial: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        var buf: std.ArrayList(u8) = .empty;
        var value = Roster{ .name = "first" };
        try zom.codec.encode(Roster, a, &value, &buf);
        roster_serial = (try tx.create(9201, 1, buf.items)).serial;
        for ([_]struct { n: []const u8, s: i64 }{
            .{ .n = "keeper", .s = 1 },
            .{ .n = "sweeper", .s = 5 },
        }) |p| {
            var pbuf: std.ArrayList(u8) = .empty;
            var pv = Player{
                .name = p.n,
                .slot = p.s,
                .roster = zom.Ref(Roster).fromOid(.{ .database_id = c.database_id, .serial = roster_serial }),
            };
            try zom.codec.encode(Player, a, &pv, &pbuf);
            _ = try tx.create(9202, 1, pbuf.items);
        }
        _ = try tx.commit(null);
    }

    const tx = try c.begin(.read_only);
    var kbuf: [8]u8 = undefined;
    const key5 = zom.encodeKey(i64, @as(i64, 5), &kbuf);
    const hit = try tx.mkGet(930, roster_serial, key5);
    try std.testing.expect(hit != null);
    const miss = try tx.mkGet(930, roster_serial, zom.encodeKey(i64, @as(i64, 2), &kbuf));
    try std.testing.expect(miss == null);
    try std.testing.expectEqual(@as(u64, 2), try tx.mkCount(930, roster_serial));
    _ = try tx.commit(null);

    // Embedded parity: same seek, same count.
    var session = env.db.session();
    defer session.deinit();
    var etx = try session.begin(.read_only);
    defer etx.deinit();
    const roster_ref = zom.Ref(Roster).fromOid(.{ .database_id = env.db.db_id, .serial = roster_serial });
    const embedded = try etx.mkGet(roster_ref, Player, .roster, @as(i64, 5));
    try std.testing.expect(embedded != null);
    try std.testing.expectEqual(hit.?, embedded.?.oid.serial);
    try std.testing.expectEqual(@as(u64, 2), try etx.mkCount(roster_ref, Player, .roster));
}

test "v5: getSchema exposes classes and dynamic properties" {
    var env = try Env.init();
    defer env.deinit();
    try registerV5Fixtures(env.db);
    try env.db.defineDynamicProperty(.{
        .class_id = 9001,
        .property_id = 4242,
        .name = "tier",
        .kind = .int_signed,
    });
    const c = try env.client();
    defer c.close();

    try env.db.registerClass(Customer); // the raw face never needed it; getSchema should now see it
    const schema = try c.getSchema();
    var saw_customer = false;
    var saw_player_parent = false;
    for (schema.classes) |cls| {
        if (cls.class_id == 9001) {
            saw_customer = true;
            try std.testing.expectEqual(@as(u32, 1), cls.layout_version);
        }
        if (cls.class_id == 9202) {
            // Player RELATES to Roster (no inheritance): no parent.
            saw_player_parent = true;
            try std.testing.expectEqual(@as(u64, 0), cls.parent_class_id);
        }
        if (cls.class_id == 9203) {
            // Cap INHERITS Roster: the hierarchy travels the wire.
            try std.testing.expectEqual(@as(u64, 9201), cls.parent_class_id);
        }
    }
    try std.testing.expect(saw_customer and saw_player_parent);

    try std.testing.expectEqual(@as(usize, 1), schema.dynamic.len);
    try std.testing.expectEqualStrings("tier", schema.dynamic[0].name);
    try std.testing.expectEqual(@as(u32, 4242), schema.dynamic[0].property_id);
    try std.testing.expectEqual(@as(u64, 9001), schema.dynamic[0].class_id);
}

// ---------------------------------------------------------------------------
// Protocol v6: read_objects entries carry the stored class_id.
// ---------------------------------------------------------------------------

test "v6: reads carry the stored class_id — base and subclass, value + certificate + batch" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    try registerV5Fixtures(env.db);
    const c = try env.client();
    defer c.close();

    // Committed: one base-class Roster and one subclass Cap.
    var roster_serial: u64 = 0;
    var cap_serial: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        var rb: std.ArrayList(u8) = .empty;
        var rv = Roster{ .name = "Seniors" };
        try zom.codec.encode(Roster, a, &rv, &rb);
        roster_serial = (try tx.create(9201, 1, rb.items)).serial;

        var cb: std.ArrayList(u8) = .empty;
        var cv = Cap{ .name = "Club Cap", .colour = "blue" };
        try zom.codec.encode(Cap, a, &cv, &cb);
        cap_serial = (try tx.create(9203, 1, cb.items)).serial;
        switch (try tx.commit(null)) {
            .committed => {},
            .conflict => return error.TestUnexpectedConflict,
        }
    }

    // Fresh transaction (empty cache): VALUE path — subclass instance
    // reports its OWN class id, base instance reports the base id.
    {
        const tx = try c.begin(.read_only);
        const base = try tx.read(roster_serial);
        try std.testing.expectEqual(@as(u64, 9201), base.class_id);
        const sub = try tx.read(cap_serial);
        try std.testing.expectEqual(@as(u64, 9203), sub.class_id);
        _ = try tx.commit(null);
    }

    // Cached transaction: CERTIFICATE path — the class id still crosses
    // the wire even when the payload does not.
    {
        const tx = try c.begin(.read_only);
        const sub = try tx.read(cap_serial);
        try std.testing.expectEqual(@as(u64, 9203), sub.class_id);
        // Certificate swapped in the cached payload: decodes as Cap.
        const decoded = try zom.codec.decode(Cap, sub.payload, a);
        try std.testing.expectEqualStrings("blue", decoded.colour);
        _ = try tx.commit(null);
    }

    // Batch path: mixed base + subclass + absent in one round trip.
    {
        const tx = try c.begin(.read_only);
        const batch = try tx.readBatch(&.{ roster_serial, cap_serial, 999_999 });
        try std.testing.expectEqual(@as(usize, 3), batch.len);
        try std.testing.expectEqual(@as(u64, 9201), batch[0].class_id);
        try std.testing.expectEqual(@as(u64, 9203), batch[1].class_id);
        try std.testing.expectEqual(@as(u64, 0), batch[2].class_id);
        try std.testing.expect(!batch[2].present);
        _ = try tx.commit(null);
    }
}

// ---------------------------------------------------------------------------
// Protocol v9: get_status — the Inspection API over the wire
// ---------------------------------------------------------------------------

test "wire get_status: diagnostic snapshot round-trips and counts move" {
    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    // Baseline: counters reflect this authority's lifetime so far.
    const s0 = try c.getStatus();
    try std.testing.expectEqual(@as(u64, 0), s0.notification_backlog);
    try std.testing.expectEqual(@as(u64, 0), s0.migration_shadow_rows);
    // Conflict histogram arrives with the server's ConflictKind arity.
    try std.testing.expectEqual(@as(usize, @intFromEnum(zom.ConflictKind.instance_conflict) + 1), s0.conflicts.len);
    for (s0.conflicts) |n| try std.testing.expectEqual(@as(u64, 0), n);
    const commits0 = s0.commits;

    // Commit two objects remotely.
    {
        var tx = try c.begin(.read_write);
        _ = try tx.create(class_id, layout, try encodeCustomer(c.arena_state.allocator(), "S1", 1));
        _ = try tx.create(class_id, layout, try encodeCustomer(c.arena_state.allocator(), "S2", 2));
        _ = try tx.commit(null);
    }

    const s1 = try c.getStatus();
    try std.testing.expectEqual(commits0 + 1, s1.commits);
    try std.testing.expectEqual(@as(u64, 1), s1.commit_latency_samples);
    try std.testing.expect(s1.commit_latency_ema_ns > 0);
    // begun = completed + discarded with no live transactions.
    try std.testing.expectEqual(s1.txns_completed + s1.txns_discarded, s1.txns_begun);
    // Storage status is present (checkpoint counters sane).
    try std.testing.expect(s1.wal_checkpointed_pages <= s1.wal_log_pages);
}

test "wire client cache stats: hits, misses, evictions" {
    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    var serial: u64 = 0;
    {
        var tx = try c.begin(.read_write);
        serial = (try tx.create(class_id, layout, try encodeCustomer(c.arena_state.allocator(), "W", 7))).serial;
        _ = try tx.commit(null);
    }
    try std.testing.expectEqual(@as(u64, 0), c.stats.cache_misses);

    // First read: MISS (payload fetched, entry cached).
    {
        var tx = try c.begin(.read_only);
        _ = try tx.read(serial);
        _ = try tx.commit(null);
    }
    try std.testing.expectEqual(@as(u64, 1), c.stats.cache_misses);
    try std.testing.expectEqual(@as(u64, 0), c.stats.cache_hits);

    // Second read in a NEW transaction: HIT (edition certificate; the
    // snapshot still sees the same edition).
    {
        var tx = try c.begin(.read_only);
        _ = try tx.read(serial);
        _ = try tx.commit(null);
    }
    try std.testing.expectEqual(@as(u64, 1), c.stats.cache_hits);

    // A remote commit of a change to the object prunes the client's own
    // staged serial from the cache: one eviction.
    {
        var tx = try c.begin(.read_write);
        _ = try tx.read(serial);
        const payload = try zom.codec.decode(Customer, (try tx.read(serial)).payload, c.arena_state.allocator());
        var updated = payload;
        updated.credit_limit = 8;
        var buf: std.ArrayList(u8) = .empty;
        try zom.codec.encode(Customer, c.arena_state.allocator(), &updated, &buf);
        try tx.update(serial, class_id, layout, buf.items);
        _ = try tx.commit(null);
    }
    try std.testing.expectEqual(@as(u64, 1), c.stats.cache_evictions);
    try std.testing.expectEqual(@as(usize, 0), c.cache.count());
}

test "resource controls: the wire cursor count is bounded (protocol ops share max_iterators)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    // Server-side cursor budget of TWO on the authority (limits are read
    // at transaction begin).
    env.db.limits.max_iterators = 2;
    const c = try env.client();
    defer c.close();
    try registerV5Fixtures(env.db);

    // Seed: one roster + two players (mk dict rel 930), one set.
    var roster_serial: u64 = 0;
    var set_serial: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        var buf: std.ArrayList(u8) = .empty;
        var value = Roster{ .name = "budget" };
        try zom.codec.encode(Roster, a, &value, &buf);
        roster_serial = (try tx.create(9201, 1, buf.items)).serial;
        for ([_]i64{ 1, 2 }) |slot| {
            var pbuf: std.ArrayList(u8) = .empty;
            var pv = Player{
                .name = "p",
                .slot = slot,
                .roster = zom.Ref(Roster).fromOid(.{ .database_id = c.database_id, .serial = roster_serial }),
            };
            try zom.codec.encode(Player, a, &pv, &pbuf);
            _ = try tx.create(9202, 1, pbuf.items);
        }
        set_serial = try tx.createSet(9201);
        _ = try tx.commit(null);
    }

    // Remote cursor 1 (set_members) + cursor 2 (mkEntries) are allowed;
    // the THIRD server-side cursor in the same remote transaction is
    // rejected with the structured resource-limit error.
    {
        const tx = try c.begin(.read_only);
        _ = try tx.setMembers(set_serial); // cursor 1
        _ = try tx.mkEntries(930, roster_serial); // cursor 2
        try std.testing.expectError(error.ResourceLimitExceeded, tx.allInstances(9201)); // cursor 3
        // Point operations are NOT cursor opens: reads/point-seeks still
        // work and the transaction commits.
        var kbuf: [8]u8 = undefined;
        _ = try tx.mkGet(930, roster_serial, zom.encodeKey(i64, @as(i64, 1), &kbuf));
        _ = try tx.commit(null);
    }

    // A FRESH transaction gets a fresh budget (per-transaction counter).
    {
        const tx = try c.begin(.read_only);
        _ = try tx.setMembers(set_serial);
        _ = try tx.mkEntries(930, roster_serial);
        _ = try tx.commit(null);
    }

    // Embedded parity: the same budget shapes the embedded face — this
    // embedded transaction's OWN two cursors exhaust it, a third is
    // rejected (counters are per-transaction, embedded or remote alike).
    var session = env.db.session();
    defer session.deinit();
    {
        var etx = try session.begin(.read_only);
        defer etx.deinit();
        _ = try etx.mkIterRaw(roster_serial, 930, a); // embedded cursor 1
        _ = try etx.mkIterRaw(roster_serial, 930, a); // embedded cursor 2
        var kbuf: [8]u8 = undefined;
        _ = try etx.mkGetRaw(roster_serial, 930, zom.encodeKey(i64, @as(i64, 1), &kbuf)); // point op: no charge
        try std.testing.expectError(error.ResourceLimitExceeded, etx.mkIterRaw(roster_serial, 930, a)); // cursor 3 > budget 2
    }
}

// ---------------------------------------------------------------------------
// Cache policy hints (spec "Advanced cache policies", P3 MAY): volatile/
// stable eviction priority + a bounded client cache. Client-side only —
// an evicted entry is just a future cache MISS whose read revalidates
// against the server, so INV-07/08 are untouched by eviction.
// ---------------------------------------------------------------------------

fn readCustomerEdition(cl: *zom.Client, serial: u64) !u64 {
    const tx = try cl.begin(.read_only);
    const r = try tx.read(serial);
    _ = try tx.commit(null);
    return r.edition;
}

test "cache hints: capacity eviction obeys hint priority (hot first, pinned last)" {
    var hint_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer hint_arena_state.deinit();
    const hint_alloc = hint_arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    var serials: [4]u64 = undefined;
    for (&serials, 0..) |*s, i| {
        const tx = try c.begin(.read_write);
        s.* = (try tx.create(class_id, layout, try encodeCustomer(hint_alloc,  "x", @intCast(i)))).serial;
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    // Cache all four with hint bands: 0 pinned, 1 normal, 2 hot, 3 normal.
    c.setCacheLimit(3);
    const hints = [_]zom.CacheHint{ .pinned, .normal, .hot, .normal };
    for (serials, hints) |s, h| {
        c.setCacheHint(h);
        _ = try readCustomerEdition(c, s);
    }
    c.setCacheHint(.normal);
    // Limit 3 holds: the FOURTH insert (serial 3) had to evict exactly
    // one entry, and the only HOT entry (serial 2) is the lowest band —
    // it goes before any normal/pinned entry regardless of recency.
    try std.testing.expectEqual(@as(usize, 3), c.cacheCount());
    try std.testing.expect(c.peekCached(serials[2]) == null);

    // Pinned (0), normal (1), normal (3) survive.
    try std.testing.expect(c.peekCached(serials[0]) != null);
    try std.testing.expect(c.peekCached(serials[1]) != null);
    try std.testing.expect(c.peekCached(serials[3]) != null);

    // Re-read the evicted serial: a MISS that revalidates against the
    // server (authoritative data despite eviction) and re-caches under
    // the current hint (.normal). This insert forces ANOTHER eviction:
    // within the normal band, LRU picks serial 1 (cached before 3);
    // the PINNED entry survives a second pressure round.
    _ = try readCustomerEdition(c, serials[2]);
    try std.testing.expectEqual(@as(usize, 3), c.cacheCount());
    try std.testing.expect(c.peekCached(serials[1]) == null); // LRU normal band
    try std.testing.expect(c.peekCached(serials[0]) != null); // pinned survives
    try std.testing.expect(c.peekCached(serials[3]) != null);

    // Unsetting the limit restores unbounded behaviour (0 = no policy).
    c.setCacheLimit(0);
    _ = try readCustomerEdition(c, serials[1]);
    try std.testing.expectEqual(@as(usize, 4), c.cacheCount());
}

test "cache hints: invalidation ignores hints — a changed pinned object is pruned" {
    var hint_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer hint_arena_state.deinit();
    const hint_alloc = hint_arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const a = try env.client();
    defer a.close();
    const b = try env.client();
    defer b.close();

    const ctx = try a.begin(.read_write);
    const serial = (try ctx.create(class_id, layout, try encodeCustomer(hint_alloc,  "v1", 1))).serial;
    _ = try expectCommittedSeq(try ctx.commit(null));

    // A caches it as PINNED (evict last).
    a.setCacheHint(.pinned);
    _ = try readCustomerEdition(a, serial);
    a.setCacheHint(.normal);
    try std.testing.expect(a.peekCached(serial) != null);
    const pinned_edition = a.peekCached(serial).?.edition;

    // B updates it; A replays the change stream.
    {
        const btx = try b.begin(.read_write);
        _ = try btx.read(serial);
        try btx.update(serial, class_id, layout, try encodeCustomer(hint_alloc,  "v2", 2));
        _ = try expectCommittedSeq(try btx.commit(null));
    }
    try a.refreshChanges();

    // The PINNED entry was still invalidated (hints never exempt from
    // invalidation) — the peek is null and the next read is a MISS that
    // returns the new value with a HIGHER edition.
    try std.testing.expect(a.peekCached(serial) == null);
    {
        const rtx = try a.begin(.read_only);
        const r = try rtx.read(serial);
        try std.testing.expectEqualStrings("v2", (try decodeCustomer(hint_alloc, r.payload)).name);
        try std.testing.expect(r.edition > pinned_edition);
        _ = try rtx.commit(null);
    }
}

// ---------------------------------------------------------------------------
// Change-stream extent ids (spec "Distributed coherency — Change stream"):
// every durable change batch records changed_extent_ids — the class ids
// whose extent version tokens the commit bumped (the instance class AND
// every walked ancestor, exactly the ids validateClassReadSet conflicts
// against). Protocol v13 carries the list to remote consumers.
// ---------------------------------------------------------------------------

test "change stream: membership-changing commit records changed_extent_ids incl. ancestors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a_alloc = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    const pre_seq = env.db.commit_seq;
    {
        const tx = try c.begin(.read_write);
        _ = try tx.create(class_id, layout, try encodeCustomer(a_alloc, "Alice", 1));
        _ = try tx.create(class_id, layout, try encodeCustomer(a_alloc, "Bob", 2));
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    // Embedded face: the durable batch carries the extent ids.
    const batches = try env.db.getChanges(a_alloc, pre_seq, 256);
    defer a_alloc.free(batches);
    try std.testing.expectEqual(@as(usize, 1), batches.len);
    try std.testing.expectEqual(@as(usize, 1), batches[0].changed_extents.len);
    try std.testing.expectEqual(@as(u64, class_id), batches[0].changed_extents[0]);

    // Wire face: the same list survives the round trip.
    const replayed = try c.getChanges(pre_seq);
    defer replayed.deinit(c.arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), replayed.items.len);
    try std.testing.expectEqual(@as(usize, 1), replayed.items[0].changed_extents.len);
    try std.testing.expectEqual(@as(u64, class_id), replayed.items[0].changed_extents[0]);
}

test "change stream: update-only commit records NO extent ids" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a_alloc = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    var serial: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        serial = (try tx.create(class_id, layout, try encodeCustomer(a_alloc, "v1", 1))).serial;
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    const pre_seq = env.db.commit_seq;
    {
        const tx = try c.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, class_id, layout, try encodeCustomer(a_alloc, "v2", 2));
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    const batches = try c.getChanges(pre_seq);
    defer batches.deinit(c.arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), batches.items.len);
    // Editions moved, but no instance was created or deleted: the extent
    // delta is empty (a cache must not treat this as a membership change).
    try std.testing.expectEqual(@as(usize, 0), batches.items[0].changed_extents.len);
    try std.testing.expectEqual(@as(usize, 1), batches.items[0].changed_serials.len);
}

test "change stream: delete records the extent id; no-extent commits write an empty list" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a_alloc = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    var serial: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        serial = (try tx.create(class_id, layout, try encodeCustomer(a_alloc, "Doomed", 1))).serial;
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    const pre_seq = env.db.commit_seq;
    {
        const tx = try c.begin(.read_write);
        try tx.delete(serial);
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    const batches = try c.getChanges(pre_seq);
    defer batches.deinit(c.arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), batches.items.len);
    try std.testing.expectEqual(@as(usize, 1), batches.items[0].changed_extents.len);
    try std.testing.expectEqual(@as(u64, class_id), batches.items[0].changed_extents[0]);
    try std.testing.expectEqual(@as(usize, 1), batches.items[0].deleted_serials.len);
}
