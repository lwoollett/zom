//! Remote authority daemon (spec.md "Remote access and execution").
//!
//! Owns the authoritative embedded runtime and serves the wire protocol:
//! one thread per connection, blocking sockets. Authentication precedes any
//! object access (the remote authority is the enforceable trust boundary);
//! every operation runs through the embedded transaction machinery, so
//! remote sessions observe exactly the embedded semantics.

const std = @import("std");
const net = @import("net.zig");
const protocol = @import("protocol.zig");
const database_mod = @import("../runtime/database.zig");
const transaction_mod = @import("../transaction/transaction.zig");

const Database = database_mod.Database;
const Transaction = transaction_mod.Transaction;
const Mutex = @import("../runtime/mutex.zig").Mutex;

const usleep_c = @extern(*const fn (c_uint) callconv(.c) void, .{ .name = "usleep" });

fn sleepMs(ms: u64) void {
    usleep_c(@intCast(ms * std.time.ns_per_ms / 1000));
}

pub const Error = error{
    ListenFailed,
    OutOfMemory,
};

/// A pre-registered server method (spec "Server execution"): the client
/// sends an id and an input payload — never code. Methods run inside the
/// caller's open transaction (same authoritative context).
pub const Method = struct {
    method_id: u32,
    /// Requires a read-write transaction context.
    require_write: bool = true,
    /// Execute against the caller's transaction; the output payload is
    /// allocated from the connection arena. Intermediate allocations
    /// (key arrays, candidate lists, …) should use `tx.arena()` —
    /// transaction-lifetime scratch — rather than borrowing `out_alloc`,
    /// whose contract is only "return bytes to the caller".
    run: *const fn (tx: *Transaction, input: []const u8, out_alloc: std.mem.Allocator) anyerror![]const u8,
};

pub const Server = struct {
    alloc: std.mem.Allocator,
    db: *Database,
    listener: net.Listener,
    token: [16]u8,
    methods: std.ArrayList(Method) = .empty,
    stop_flag: std.atomic.Value(bool),
    accept_thread: std.Thread,
    active_conns: std.atomic.Value(u32),
    next_session: std.atomic.Value(u64),
    mutex: Mutex = .{},
    /// Open server sessions (session_id -> owning connection). Guarded.
    sessions: std.AutoHashMapUnmanaged([16]u8, void) = .empty,

    const ConnState = struct {
        server: *Server,
        conn: net.Conn,
        alloc: std.mem.Allocator,
        session_id: ?[16]u8 = null,
        /// Server transactions owned by THIS connection (single-thread-affine).
        txns: std.AutoHashMapUnmanaged(u64, *Transaction) = .empty,
        /// Change-subscription cursor (spec SubscribeChanges): sequence the
        /// next poll resumes from; null until subscribed.
        change_cursor: ?u64 = null,
        next_txn_id: u64 = 1,
        arena_state: std.heap.ArenaAllocator,
    };

    /// Start the authority on an OS-chosen loopback port; returns once the
    /// listener is bound (`.port` is then valid).
    pub fn start(alloc: std.mem.Allocator, db: *Database, token: [16]u8) Error!*Server {
        return startOn(alloc, db, token, 0);
    }

    /// Start the authority on a specific port (0 = OS-chosen).
    pub fn startOn(alloc: std.mem.Allocator, db: *Database, token: [16]u8, listen_port: u16) Error!*Server {
        const self = try alloc.create(Server);
        errdefer alloc.destroy(self);
        const listener = net.Listener.open(listen_port) catch return error.ListenFailed;
        self.* = .{
            .alloc = alloc,
            .db = db,
            .listener = listener,
            .token = token,
            .stop_flag = std.atomic.Value(bool).init(false),
            .accept_thread = undefined,
            .active_conns = std.atomic.Value(u32).init(0),
            .next_session = std.atomic.Value(u64).init(1),
        };
        self.accept_thread = std.Thread.spawn(.{}, acceptLoop, .{self}) catch |err| switch (err) {
            error.SystemResources => return error.ListenFailed,
            else => return error.ListenFailed,
        };
        return self;
    }

    /// Register a server-executed method (call before serving clients).
    pub fn registerMethod(self: *Server, m: Method) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.methods.append(self.alloc, m);
    }

    fn methodFor(self: *Server, method_id: u32) ?Method {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.methods.items) |m| {
            if (m.method_id == method_id) return m;
        }
        return null;
    }

    /// Stop the authority and free it. CONTRACT: every connected
    /// `zom.Client` must already have been `close()`d — `stop()` waits
    /// for all connection threads to drain, because their state borrows
    /// this server; a live client means `stop()` waits indefinitely.
    /// The usual discipline is `defer server.stop()` registered FIRST and
    /// `defer client.close()` after it, so LIFO closes clients first.
    pub fn stop(self: *Server) void {
        self.stop_flag.store(true, .release);
        // shutdown() wakes the blocking accept on BOTH platforms (on
        // Linux a bare close() leaves it blocked forever); then close.
        self.listener.shutdown();
        self.listener.close();
        self.accept_thread.join();
        // Connection threads own ConnStates referencing this server; wait
        // for clients to disconnect so shutdown cannot free live memory.
        while (self.active_conns.load(.acquire) > 0) {
            sleepMs(1); // polite wait, not a 100%-CPU spin
        }
        self.sessions.deinit(self.alloc);
        self.methods.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    pub fn port(self: *const Server) u16 {
        return self.listener.port;
    }

    fn acceptLoop(self: *Server) void {
        while (!self.stop_flag.load(.acquire)) {
            const conn = self.listener.accept() catch return;
            _ = self.active_conns.fetchAdd(1, .acq_rel);
            const state = self.alloc.create(ConnState) catch {
                conn.close();
                _ = self.active_conns.fetchSub(1, .acq_rel);
                continue;
            };
            state.* = .{
                .server = self,
                .conn = conn,
                .alloc = self.alloc,
                .arena_state = std.heap.ArenaAllocator.init(self.alloc),
            };
            const thread = std.Thread.spawn(.{}, connThread, .{state}) catch {
                state.arena_state.deinit();
                self.alloc.destroy(state);
                conn.close();
                _ = self.active_conns.fetchSub(1, .acq_rel);
                continue;
            };
            thread.detach();
        }
    }

    fn connThread(state: *ConnState) void {
        defer {
            // Capture the server before freeing the state: the final
            // counter decrement must not touch freed memory.
            const srv = state.server;
            // Abandoned transactions are aborted with their connection
            // (spec: client disconnect -> transaction expires, resources
            // released).
            var it = state.txns.iterator();
            while (it.next()) |e| {
                e.value_ptr.*.abort();
                e.value_ptr.*.deinit();
                state.alloc.destroy(e.value_ptr.*);
            }
            state.txns.deinit(state.arena_state.allocator());
            if (state.session_id) |sid| {
                srv.mutex.lock();
                _ = srv.sessions.remove(sid);
                srv.mutex.unlock();
            }
            state.arena_state.deinit();
            state.conn.close();
            srv.alloc.destroy(state);
            _ = srv.active_conns.fetchSub(1, .acq_rel);
        }

        while (true) {
            const body = recvFrame(state) catch return;
            defer state.arena_state.allocator().free(body);
            const reply = handleFrame(state, body) catch {
                // Transport-level failure encoding; best effort.
                const a = state.arena_state.allocator();
                var hdr_enc = protocol.Encoder.init();
                protocol.encodeResponseHeader(&hdr_enc, a, .{ .status = .storage_error, .request_id = 0 }) catch return;
                sendFrame(state, hdr_enc.buf.items) catch return;
                return;
            };
            defer state.arena_state.allocator().free(reply);
            sendFrame(state, reply) catch return;
        }
    }
};

// ---- frame IO -----------------------------------------------------------

fn recvFrame(state: *Server.ConnState) ![]u8 {
    var len_buf: [4]u8 = undefined;
    try state.conn.recvAll(&len_buf);
    const len = std.mem.readInt(u32, &len_buf, .little);
    if (len == 0 or len > protocol.max_frame_len) return error.ProtocolMismatch;
    const body = try state.arena_state.allocator().alloc(u8, len);
    errdefer state.arena_state.allocator().free(body);
    try state.conn.recvAll(body);
    return body;
}

fn sendFrame(state: *Server.ConnState, body: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(body.len), .little);
    try state.conn.sendAll(&len_buf);
    try state.conn.sendAll(body);
}

// ---- dispatch ------------------------------------------------------------

fn handleFrame(state: *Server.ConnState, body: []const u8) ![]u8 {
    const a = state.arena_state.allocator();
    var dec = protocol.Decoder.init(body);
    const parsed = try protocol.decodeRequestHeader(&dec);
    const hdr = parsed.header;

    var enc = protocol.Encoder.init();
    var status: protocol.ErrorCode = .ok;

    // Connection-bound session check (open_session itself excepted).
    if (hdr.op != .open_session) {
        const sid = state.session_id orelse {
            return errorResponse(a, hdr.request_id, .permission_denied);
        };
        if (!std.mem.eql(u8, &sid, &hdr.session_id)) {
            return errorResponse(a, hdr.request_id, .permission_denied);
        }
        if (hdr.incarnation != 0 and hdr.incarnation != state.server.db.incarnation) {
            return errorResponse(a, hdr.request_id, .protocol_mismatch);
        }
        if (!std.mem.eql(u8, &hdr.database_id, &state.server.db.db_id)) {
            return errorResponse(a, hdr.request_id, .wrong_database);
        }
    }

    dispatch(state, hdr, &dec, &enc) catch |err| {
        status = protocol.codeFor(err);
    };

    // Full response = header + body; assemble in one allocation.
    var out = protocol.Encoder.init();
    try protocol.encodeResponseHeader(&out, a, .{ .status = status, .request_id = hdr.request_id });
    try out.buf.appendSlice(a, enc.buf.items);
    return out.buf.items;
}

fn errorResponse(alloc: std.mem.Allocator, request_id: u64, status: protocol.ErrorCode) ![]u8 {
    var out = protocol.Encoder.init();
    try protocol.encodeResponseHeader(&out, alloc, .{ .status = status, .request_id = request_id });
    return out.buf.items;
}

fn dispatch(state: *Server.ConnState, hdr: protocol.RequestHeader, dec: *protocol.Decoder, enc: *protocol.Encoder) !void {
    const a = state.arena_state.allocator();
    switch (hdr.op) {
        .open_session => {
            const token = try dec.id16();
            if (!std.mem.eql(u8, &token, &state.server.token)) {
                return error.PermissionDenied;
            }
            var sid: [16]u8 = undefined;
            const n = state.server.next_session.fetchAdd(1, .monotonic);
            std.mem.writeInt(u64, sid[0..8], n, .little);
            @memset(sid[8..], 0);
            state.session_id = sid;

            state.server.mutex.lock();
            defer state.server.mutex.unlock();
            try state.server.sessions.put(state.server.alloc, sid, {});

            try enc.id16(a, sid);
            try enc.id16(a, state.server.db.db_id);
            try enc.u64v(a, state.server.db.incarnation);
            try enc.u64v(a, state.server.db.schema_epoch);
            try enc.u64v(a, state.server.db.commit_seq);
        },
        .close_session => {
            // connThread cleanup handles teardown on disconnect.
        },
        .get_metadata => {
            const info = try state.server.db.inspect();
            try enc.id16(a, state.server.db.db_id);
            try enc.u64v(a, state.server.db.incarnation);
            try enc.u64v(a, state.server.db.commit_seq);
            try enc.u64v(a, state.server.db.schema_epoch);
            try enc.u64v(a, info.objects);
        },
        .begin_transaction => {
            const mode_raw = try dec.u8v();
            const mode: transaction_mod.Mode = switch (mode_raw) {
                0 => .read_only,
                1 => .read_write,
                else => return error.ProtocolMismatch,
            };
            const tx = try state.alloc.create(Transaction);
            errdefer state.alloc.destroy(tx);
            // Server transactions live in the connection's arena memory but
            // use the database allocator for their own arenas.
            tx.* = try Transaction.beginUnowned(state.server.db, mode);
            const txn_id = state.next_txn_id;
            state.next_txn_id += 1;
            try state.txns.put(state.arena_state.allocator(), txn_id, tx);
            try enc.u64v(a, txn_id);
            try enc.u64v(a, tx.snapshot_seq);
        },
        .create_object => {
            const tx = try txnFor(state, try dec.u64v());
            const class_id = try dec.u64v();
            const layout = try dec.u32v();
            const payload = try dec.bytes();
            const serial = try tx.createRaw(class_id, layout, payload);
            try enc.u64v(a, serial);
        },
        .update_object => {
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const class_id = try dec.u64v();
            const layout = try dec.u32v();
            const payload = try dec.bytes();
            try tx.updateRaw(serial, class_id, layout, payload);
        },
        .delete_object => {
            const tx = try txnFor(state, try dec.u64v());
            try tx.deleteBySerial(try dec.u64v());
        },
        .read_objects => {
            const tx = try txnFor(state, try dec.u64v());
            const count = try dec.u32v();
            if (count > 4096) return error.ProtocolMismatch;

            var out_enc = protocol.Encoder.init();
            var entries: std.ArrayList(u8) = .empty;
            var n_ok: u32 = 0;
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                const serial = try dec.u64v();
                const has_cached = try dec.u8v();
                const cached_edition: u64 = if (has_cached != 0) try dec.u64v() else 0;

                const raw = tx.readRaw(serial) catch |err| switch (err) {
                    error.NotFound => {
                        // Encode an absent entry; the client raises NotFound.
                        var e2 = protocol.Encoder.init();
                        try e2.u64v(a, serial);
                        try e2.u8v(a, 2); // absent
                        try e2.u64v(a, 0);
                        try e2.u32v(a, 0);
                        try entries.appendSlice(a, e2.buf.items);
                        n_ok += 1;
                        continue;
                    },
                    else => return err,
                };
                var e2 = protocol.Encoder.init();
                try e2.u64v(a, serial);
                if (has_cached != 0 and cached_edition == raw.edition) {
                    // Edition certificate: the cached copy is valid for this
                    // snapshot; no payload crosses the wire.
                    try e2.u8v(a, 0);
                    try e2.u64v(a, raw.edition);
                    try e2.u32v(a, 0);
                } else {
                    try e2.u8v(a, 1);
                    try e2.u64v(a, raw.edition);
                    try e2.bytes(a, raw.payload);
                }
                try entries.appendSlice(a, e2.buf.items);
                n_ok += 1;
            }
            try out_enc.u32v(a, n_ok);
            try out_enc.buf.appendSlice(a, entries.items);
            enc.buf.clearRetainingCapacity();
            try enc.buf.appendSlice(a, out_enc.buf.items);
        },
        .get_root => {
            const tx = try txnFor(state, try dec.u64v());
            const name = try dec.bytes();
            const rec = try tx.getRootRaw(name);
            try enc.u8v(a, if (rec != null) 1 else 0);
            if (rec) |r| {
                try enc.u64v(a, r.serial);
                try enc.u64v(a, r.class_id);
            }
        },
        .set_root => {
            const tx = try txnFor(state, try dec.u64v());
            const name = try dec.bytes();
            const serial = try dec.u64v();
            const class_id = try dec.u64v();
            try tx.setRootRaw(name, serial, class_id);
        },
        .commit_transaction => {
            const txn_id = try dec.u64v();
            const tx = try txnFor(state, txn_id);
            const has_key = try dec.u8v();
            if (has_key != 0) {
                const client_id = try dec.id16();
                const request_id = try dec.id16();
                const request_seq = try dec.u64v();
                try tx.setRequestKey(.{
                    .client_id = client_id,
                    .request_id = request_id,
                    .request_seq = request_seq,
                });
            }
            const result = try tx.commit();
            _ = state.txns.remove(txn_id);
            tx.deinit();
            state.alloc.destroy(tx);
            try encodeCommitResult(enc, a, result);
        },
        .abort_transaction => {
            const txn_id = try dec.u64v();
            const tx = try txnFor(state, txn_id);
            tx.abort();
            _ = state.txns.remove(txn_id);
            tx.deinit();
            state.alloc.destroy(tx);
        },
        .get_commit_outcome => {
            const client_id = try dec.id16();
            const request_id = try dec.id16();
            const rec = try state.server.db.lookupOutcome(client_id, request_id);
            try enc.u8v(a, if (rec != null) 1 else 0);
            if (rec) |r| try enc.u64v(a, r.commit_sequence);
        },
        .create_collection => {
            const tx = try txnFor(state, try dec.u64v());
            const kind = try dec.u8v(); // 0 = set, 1 = dict
            const element_class_id = try dec.u64v();
            if (kind == 0) {
                const serial = try tx.createSetRaw(element_class_id);
                try enc.u64v(a, serial);
            } else {
                const key_kind = try dec.u8v();
                const unique_raw = try dec.u8v();
                const serial = try tx.createDictRaw(element_class_id, key_kind, unique_raw != 0);
                try enc.u64v(a, serial);
            }
        },
        .delete_collection => {
            const tx = try txnFor(state, try dec.u64v());
            try tx.deleteCollectionRaw(try dec.u64v());
        },
        .set_add => {
            const tx = try txnFor(state, try dec.u64v());
            try tx.setAddRaw(try dec.u64v(), try dec.u64v());
        },
        .set_remove => {
            const tx = try txnFor(state, try dec.u64v());
            try tx.setRemoveRaw(try dec.u64v(), try dec.u64v());
        },
        .set_contains => {
            const tx = try txnFor(state, try dec.u64v());
            const present = try tx.setContainsRaw(try dec.u64v(), try dec.u64v());
            try enc.u8v(a, if (present) 1 else 0);
        },
        .set_members => {
            const tx = try txnFor(state, try dec.u64v());
            const members = try tx.setCountRaw(try dec.u64v(), a);
            try encodeSerialList(enc, a, members);
        },
        .dict_put => {
            const tx = try txnFor(state, try dec.u64v());
            try tx.dictPutRaw(try dec.u64v(), try dec.bytes(), try dec.u64v());
        },
        .dict_remove => {
            const tx = try txnFor(state, try dec.u64v());
            try tx.dictRemoveRaw(try dec.u64v(), try dec.bytes());
        },
        .dict_get => {
            const tx = try txnFor(state, try dec.u64v());
            const member = try tx.dictGetRaw(try dec.u64v(), try dec.bytes());
            try enc.u8v(a, if (member != null) 1 else 0);
            if (member) |m| try enc.u64v(a, m);
        },
        .dict_entries => {
            const tx = try txnFor(state, try dec.u64v());
            const entries = try tx.dictIterRaw(try dec.u64v(), a);
            try enc.u32v(a, @intCast(entries.len));
            for (entries) |e| {
                try enc.bytes(a, e.key);
                try enc.u64v(a, e.member);
            }
        },
        .inverse_of => {
            const tx = try txnFor(state, try dec.u64v());
            const rel_id = try dec.u32v();
            const target = try dec.u64v();
            const members = try tx.inverseOfRaw(target, rel_id, a);
            try encodeSerialList(enc, a, members);
        },
        .mk_entries => {
            const tx = try txnFor(state, try dec.u64v());
            const rel_id = try dec.u32v();
            const owner = try dec.u64v();
            const entries = try tx.mkIterRaw(owner, rel_id, a);
            try enc.u32v(a, @intCast(entries.len));
            for (entries) |e| {
                try enc.bytes(a, e.key);
                try enc.u64v(a, e.member);
            }
        },
        .subscribe_changes => {
            // Establish (or re-establish) the session's change subscription;
            // the cursor starts at the current committed sequence.
            state.server.mutex.lock();
            state.change_cursor = state.server.db.commit_seq;
            state.server.mutex.unlock();
            try enc.u64v(a, state.change_cursor.?);
        },
        .poll_changes => {
            // Long-poll: block server-side until batches exist past the
            // subscription cursor, the client timeout elapses, or the max
            // batch count is reached. Duplicate delivery is harmless.
            const timeout_ms = try dec.u32v();
            const deadline = @import("../diagnostics/events.zig").wallClockMillis() + @as(i64, timeout_ms);
            while (true) {
                const cursor = state.change_cursor orelse return error.PermissionDenied;
                const batches = try state.server.db.getChanges(a, cursor, 256);
                if (batches.len > 0) {
                    var last: u64 = cursor;
                    for (batches) |b| {
                        if (b.sequence > last) last = b.sequence;
                    }
                    state.change_cursor = last;
                    try enc.u32v(a, @intCast(batches.len));
                    for (batches) |b| {
                        try enc.u64v(a, b.sequence);
                        try enc.u64v(a, b.incarnation);
                        try enc.u64v(a, b.schema_epoch);
                        try encodeSerialList(enc, a, b.changed_serials);
                        try encodeSerialList(enc, a, b.deleted_serials);
                        try encodeSerialList(enc, a, b.changed_collections);
                        try enc.u8v(a, if (b.roots_changed) 1 else 0);
                    }
                    return;
                }
                const now = @import("../diagnostics/events.zig").wallClockMillis();
                if (now >= deadline) {
                    try enc.u32v(a, 0);
                    return;
                }
                sleepMs(5);
            }
        },
        .freeze_object => {
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const flags_before = (try tx.readRaw(serial)).edition;
            try tx.freezeSerial(serial);
            _ = flags_before;
        },
        .thaw_object => {
            // Thaw is an authority-level explicit protocol: it runs in its
            // own durable write transaction, not the caller's transaction.
            const serial = try dec.u64v();
            try state.server.db.thaw(serial);
        },
        .get_dynamic => {
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const property_id = try dec.u32v();
            const value = try tx.getDynamic(serial, property_id);
            try enc.u8v(a, if (value != null) 1 else 0);
            if (value) |v| {
                switch (v) {
                    .boolean => |b| {
                        try enc.u8v(a, 1);
                        try enc.u8v(a, @intFromBool(b));
                    },
                    .int => |i| {
                        try enc.u8v(a, 2);
                        var b8: [8]u8 = undefined;
                        std.mem.writeInt(u64, &b8, @bitCast(i), .little);
                        try enc.buf.appendSlice(a, &b8);
                    },
                    .uint => |u| {
                        try enc.u8v(a, 3);
                        var b8: [8]u8 = undefined;
                        std.mem.writeInt(u64, &b8, u, .little);
                        try enc.buf.appendSlice(a, &b8);
                    },
                    .text => |t| {
                        try enc.u8v(a, 4);
                        try enc.bytes(a, t);
                    },
                    .reference => |oid| {
                        try enc.u8v(a, 5);
                        try enc.id16(a, oid.database_id);
                        var b8: [8]u8 = undefined;
                        std.mem.writeInt(u64, &b8, oid.serial, .little);
                        try enc.buf.appendSlice(a, &b8);
                    },
                }
            }
        },
        .set_dynamic => {
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const property_id = try dec.u32v();
            const kind = try dec.u8v();
            const value: transaction_mod.Transaction.DynamicValue = switch (kind) {
                1 => .{ .boolean = (try dec.u8v()) != 0 },
                2 => blk: {
                    const b = try dec.bytes();
                    if (b.len != 8) return error.ProtocolMismatch;
                    break :blk .{ .int = @bitCast(std.mem.readInt(u64, b[0..8], .little)) };
                },
                3 => blk: {
                    const b = try dec.bytes();
                    if (b.len != 8) return error.ProtocolMismatch;
                    break :blk .{ .uint = std.mem.readInt(u64, b[0..8], .little) };
                },
                4 => .{ .text = try dec.bytes() },
                5 => blk: {
                    const db_id = try dec.id16();
                    const b = try dec.bytes();
                    if (b.len != 8) return error.ProtocolMismatch;
                    break :blk .{ .reference = .{ .database_id = db_id, .serial = std.mem.readInt(u64, b[0..8], .little) } };
                },
                else => return error.ProtocolMismatch,
            };
            try tx.setDynamic(serial, property_id, value);
        },
        .read_outbox => {
            const consumer = try dec.bytes();
            const since_raw = try dec.u64v();
            const since: ?u64 = if (since_raw == 0) null else since_raw;
            const limit = try dec.u32v();
            const events = try state.server.db.readOutbox(a, consumer, since, limit);
            defer state.server.db.freeOutboxEvents(a, events);
            try enc.u32v(a, @intCast(events.len));
            for (events) |e| {
                try enc.u64v(a, e.position);
                try enc.u64v(a, e.commit_sequence);
                try enc.bytes(a, e.topic);
                try enc.bytes(a, e.payload);
            }
        },
        .ack_outbox => {
            const consumer = try dec.bytes();
            const position = try dec.u64v();
            try state.server.db.ackOutbox(consumer, position);
        },
        .allocate_ids => {
            // Reserve a range of persistent serials for the client
            // (spec "Initial operations": AllocateObjectIds).
            const count = try dec.u32v();
            if (count == 0 or count > 4096) return error.ProtocolMismatch;
            const base = state.server.db.allocateSerialRange(count) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.StorageError,
            };
            try enc.u64v(a, base);
            try enc.u32v(a, count);
        },
        .execute_method => {
            // Registered server execution: a pre-registered operation with
            // an id and input payload — no arbitrary code from clients.
            const txn_id = try dec.u64v();
            const tx = try txnFor(state, txn_id);
            const method_id = try dec.u32v();
            const input = try dec.bytes();
            const m = state.server.methodFor(method_id) orelse {
                return error.NotFound;
            };
            if (m.require_write and tx.mode == .read_only) {
                return error.WriteToReadOnly;
            }
            const out = try m.run(tx, input, a);
            try enc.bytes(a, out);
        },
        .get_changes => {
            const since = try dec.u64v();
            const max = try dec.u32v();
            const batches = try state.server.db.getChanges(a, since, max);
            defer {
                for (batches) |b| {
                    a.free(b.changed_serials);
                    a.free(b.deleted_serials);
                    a.free(b.changed_collections);
                }
                a.free(batches);
            }
            try enc.u32v(a, @intCast(batches.len));
            for (batches) |b| {
                try enc.u64v(a, b.sequence);
                try enc.u64v(a, b.incarnation);
                try enc.u64v(a, b.schema_epoch);
                try encodeSerialList(enc, a, b.changed_serials);
                try encodeSerialList(enc, a, b.deleted_serials);
                try encodeSerialList(enc, a, b.changed_collections);
                try enc.u8v(a, if (b.roots_changed) 1 else 0);
            }
        },
    }
}

fn encodeSerialList(enc: *protocol.Encoder, a: std.mem.Allocator, serials: []const u64) !void {
    try enc.u32v(a, @intCast(serials.len));
    var b8: [8]u8 = undefined;
    for (serials) |s| {
        std.mem.writeInt(u64, &b8, s, .little);
        try enc.buf.appendSlice(a, &b8);
    }
}

fn encodeCommitResult(enc: *protocol.Encoder, a: std.mem.Allocator, result: transaction_mod.CommitResult) !void {
    switch (result) {
        .committed => |c| {
            try enc.u8v(a, 0);
            try enc.u64v(a, c.commit_sequence);
        },
        .conflict => |c| {
            try enc.u8v(a, 1);
            try enc.u16v(a, @backingInt(protocol.conflictCode(c.kind)));
            try enc.u64v(a, c.serial);
            try enc.u64v(a, c.expected_edition);
            try enc.u64v(a, c.found_edition);
            try enc.u32v(a, c.rel_id);
            try enc.u64v(a, c.owner_serial);
            if (c.key) |k| {
                try enc.u8v(a, 1);
                try enc.bytes(a, k);
            } else {
                try enc.u8v(a, 0);
            }
        },
    }
}

fn txnFor(state: *Server.ConnState, txn_id: u64) !*Transaction {
    return state.txns.get(txn_id) orelse error.TransactionClosed;
}
