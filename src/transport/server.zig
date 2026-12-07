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

const dispatch_mod = @import("dispatch.zig");

const usleep_c = @extern(*const fn (c_uint) callconv(.c) void, .{ .name = "usleep" });

pub fn sleepMs(ms: u64) void {
    usleep_c(@intCast(ms * std.time.ns_per_ms / 1000));
}

pub const Error = error{
    ListenFailed,
    OutOfMemory,
};

/// A pre-registered server method (spec "Server execution"): the client
/// sends an id and an input payload — never code. Methods run inside the
/// caller's open transaction (same authoritative context).
///
/// The descriptor carries the six fields the spec names: method_id,
/// input_schema, output_schema, authorisation_policy, transaction_mode,
/// resource_limits (here: `max_input_bytes`, enforced by the dispatch
/// path BEFORE the method body runs). The schema/policy fields are
/// LABELS: no P2 schema or authorisation language exists yet, so they
/// are descriptive strings a registry/discipline can key on — the
/// enforceable parts (mode, input limit) are wired end to end.
pub const TransactionMode = enum(u8) {
    /// Runs in (and may stage writes to) a read-write transaction.
    read_write = 0,
    /// Declared pure: invoked in a read-only transaction, or a
    /// read-write transaction it must not stage writes into.
    read_only = 1,
};

pub const Method = struct {
    method_id: u32,
    /// Spec transaction_mode: `.read_write` methods reject read-only
    /// transaction contexts; `.read_only` methods reject staging ANY
    /// writes into the caller's transaction (checked after `run`).
    transaction_mode: TransactionMode = .read_write,
    /// resource_limits (descriptor field): largest accepted input
    /// payload, enforced server-side before the body runs. The default
    /// matches the transport frame cap.
    max_input_bytes: u32 = protocol.max_frame_len,
    /// resource_limits (descriptor field): largest produced output
    /// payload, enforced server-side after the body runs (spec
    /// "Resource controls": response size). Default matches the
    /// transport frame cap — an output that would not fit a frame
    /// cannot be half-sent.
    max_output_bytes: u32 = protocol.max_frame_len,
    /// resource_limits (descriptor field): maximum server-execution
    /// time for the method body (spec "Resource controls": server-
    /// execution time), enforced as a wall-clock bracket around `run`
    /// — checked when the body RETURNS, so a hung body is bounded by
    /// connection teardown, but an over-long body's result is refused
    /// and the caller's transaction aborted as untrusted.
    max_duration_ms: u64 = 60_000,
    input_schema: []const u8 = "",
    output_schema: []const u8 = "",
    authorisation_policy: []const u8 = "",
    /// Execute against the caller's transaction; the output payload is
    /// allocated from the connection arena. Intermediate allocations
    /// (key arrays, candidate lists, …) should use `tx.arena()` —
    /// transaction-lifetime scratch — rather than borrowing `out_alloc`,
    /// whose contract is only "return bytes to the caller".
    run: *const fn (tx: *Transaction, input: []const u8, out_alloc: std.mem.Allocator) anyerror![]const u8,

    /// Deterministic pin over every descriptor field EXCEPT `run` (a
    /// function pointer is an address, not a contract). Wire entries
    /// carry it (protocol v8) so a client that pinned a surface can
    /// detect a descriptor CHANGED under a stable method_id. Must stay
    /// field-complete: a new descriptor field that forgets this hash
    /// reintroduces the silent-change hazard it exists to close — pair
    /// any `Method` field addition with an update here.
    pub fn descriptorHash(m: Method) u64 {
        var h = std.hash.Wyhash.init(0x7a6f6d5f6d657468); // "zom_meth" constant seed
        h.update(std.mem.asBytes(&m.method_id));
        h.update(std.mem.asBytes(&@intFromEnum(m.transaction_mode)));
        h.update(std.mem.asBytes(&m.max_input_bytes));
        h.update(std.mem.asBytes(&m.max_output_bytes));
        h.update(std.mem.asBytes(&m.max_duration_ms));
        hashLabel(&h, m.input_schema);
        hashLabel(&h, m.output_schema);
        hashLabel(&h, m.authorisation_policy);
        return h.final();
    }
};

fn hashLabel(h: *std.hash.Wyhash, label: []const u8) void {
    // Length-prefix so ("ab","c") and ("a","bc") cannot collide.
    var len_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_bytes, label.len, .little);
    h.update(&len_bytes);
    h.update(label);
}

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

    /// Remote repair gate (protocol v16, spec "Repairs"): BOTH wire ops
    /// (`repair_plan`/`repair_apply`) refuse `permission_denied` while
    /// this is false — the DEFAULT. The runtime-level `authorized` flag
    /// inside repair `Options` is the embedded-flow's explicit-authority
    /// gate; a remote session getting repair powers just because a
    /// flag in a wire payload said so would defeat the trust boundary
    /// (spec "Security model": client-provided claims MUST NOT be
    /// trusted). Operators flip this after start, e.g. from an
    /// authenticated admin path.
    allow_remote_repair: bool = false,

    /// Connection state; `pub` for dispatch.zig (package-internal).
    pub const ConnState = struct {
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

        // ---- Notification subscription (protocol v19; spec "Notifications
        // and events — Subscription targets") ----
        // The wire face of the embedded notification queue: this
        // connection's callback stages matching hints into a bounded
        // buffer that `poll_notifications` drains. Best-effort by contract:
        // overflow drops the OLDEST hint and latches `notif_resync` (the
        // subscriber must resynchronise), never blocks the committer.
        /// Identity for `notifications.unsubscribe` (teardown removes it).
        notif_subscribed: bool = false,
        notif_mutex: Mutex = .{},
        notif_staged: std.ArrayListUnmanaged(StagedNotif) = .empty,
        /// Sticky until delivered: the staged buffer overflowed since the
        /// last poll (mirrors the queue's per-dispatch resync latch).
        notif_resync: bool = false,
        /// Stable bytes for the subscribed `.topic` target (the queue
        /// stores the slice, not a copy). Freed on replace/teardown.
        notif_topic: []u8 = &.{},
        /// Fixed capacity (bounded, spec "Queue capacity is bounded").
        pub const notif_capacity = 256;

        pub const StagedNotif = struct {
            kind: @import("../events/notifications.zig").Kind,
            serial: u64 = 0,
            commit_sequence: u64 = 0,
            class_id: u64 = 0,
            /// Connection-alloc-owned copy; freed on stage-overflow and
            /// drain.
            topic: []u8 = &.{},
        };

        /// The queue-side callback: runs on the COMMITTING connection's
        /// thread (dispatch outside the writer coordinator). Only the
        /// bounded stage happens here — no wire IO, no client locks.
        pub fn notifCallback(ctx: *anyopaque, n: @import("../events/notifications.zig").Notification) void {
            const self: *ConnState = @ptrCast(@alignCast(ctx));
            self.notif_mutex.lock();
            defer self.notif_mutex.unlock();
            var topic: []u8 = &.{};
            if (n.topic.len > 0) {
                topic = self.alloc.dupe(u8, n.topic) catch &.{};
            }
            if (self.notif_staged.items.len >= notif_capacity) {
                // Overflow: drop the OLDEST staged hint, latch resync.
                const oldest = &self.notif_staged.items[0];
                if (oldest.topic.len > 0) self.alloc.free(oldest.topic);
                _ = self.notif_staged.orderedRemove(0);
                self.notif_resync = true;
            }
            self.notif_staged.append(self.alloc, .{
                .kind = n.kind,
                .serial = n.serial,
                .commit_sequence = n.commit_sequence,
                .class_id = n.class_id,
                .topic = topic,
            }) catch {
                // OOM degrades to a resync hint (best-effort contract),
                // never a dropped wake-up with no indication.
                if (topic.len > 0) self.alloc.free(topic);
                self.notif_resync = true;
            };
        }

        /// Replace (or remove) this connection's subscription target.
        /// `target.topic` bytes are COPIED into connection-owned storage
        /// (the queue stores the slice, not a copy).
        pub fn notifSubscribe(self: *ConnState, target: @import("../events/notifications.zig").Subscription) !void {
            // Replace the stable topic bytes first, then swap the queue
            // registration: a .topic slice must outlive the subscription.
            var new_topic: []u8 = &.{};
            if (target == .topic) {
                new_topic = try self.alloc.dupe(u8, target.topic);
            }
            self.server.db.notifications.unsubscribe(@ptrCast(self));
            if (self.notif_topic.len > 0) self.alloc.free(self.notif_topic);
            self.notif_topic = new_topic;
            const final_target: @import("../events/notifications.zig").Subscription = if (target == .topic)
                .{ .topic = self.notif_topic }
            else
                target;
            self.server.db.notifications.subscribe(.{
                .ctx = @ptrCast(self),
                .callback = notifCallback,
                .target = final_target,
            }) catch |err| {
                // Registration failed: leave the connection UNsubscribed
                // (no half state) but keep the owned topic bytes — they
                // stay valid for the next notifSubscribe/teardown.
                self.notif_subscribed = false;
                return err;
            };
            self.notif_subscribed = true;
        }

        /// Teardown: remove the queue registration and free every staged /
        /// stable byte. Safe to call for a connection that never
        /// subscribed.
        pub fn notifTeardown(self: *ConnState) void {
            self.server.db.notifications.unsubscribe(@ptrCast(self));
            self.notif_mutex.lock();
            defer self.notif_mutex.unlock();
            for (self.notif_staged.items) |s| {
                if (s.topic.len > 0) self.alloc.free(s.topic);
            }
            self.notif_staged.deinit(self.alloc);
            self.notif_staged = .empty;
            if (self.notif_topic.len > 0) self.alloc.free(self.notif_topic);
            self.notif_topic = &.{};
            self.notif_subscribed = false;
        }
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
    /// A duplicate method_id is REJECTED (protocol v8 contract): the old
    /// append silently shadowed the first registration while
    /// `get_metadata` advertised whichever landed last — a descriptor
    /// could change under a stable id with nothing on the wire to show
    /// for it. If replacement is genuinely needed, the surface changes:
    /// make it a distinct, visible act (bump the descriptor, new id) not
    /// a silent overwrite.
    pub fn registerMethod(self: *Server, m: Method) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.methods.items) |existing| {
            if (existing.method_id == m.method_id) return error.DuplicateMethodId;
        }
        try self.methods.append(self.alloc, m);
    }

    pub fn methodFor(self: *Server, method_id: u32) ?Method {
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
            // Notification subscription (protocol v19): disconnecting
            // removes the queue registration and staged hints (spec:
            // subscriptions die with the connection; no cross-connection
            // callbacks into dead state).
            state.notifTeardown();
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

    // Deadlines and cancellation (spec "Remote access and execution"):
    // a request that arrived already past its wire deadline is refused
    // without touching any transaction. A request still inside its
    // deadline when dispatch starts is NOT pre-empted mid-frame — the
    // dispatch loop is synchronous; the deadline additionally bounds
    // the two blocking spots (poll_changes' long-poll wait and the
    // execute_method bracket), and connection teardown remains the
    // bound on a hung body.
    if (hdr.deadline_ms != 0) {
        const now_ms = @import("../diagnostics/events.zig").wallClockMillis();
        if (now_ms >= @as(i64, @intCast(hdr.deadline_ms))) {
            state.server.db.event_log.log("request_expired", "op={d} request_id={d} deadline_ms={d} now_ms={d}", .{ @backingInt(hdr.op), hdr.request_id, hdr.deadline_ms, now_ms });
            return errorResponse(a, hdr.request_id, .request_expired);
        }
    }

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

    dispatch_mod.dispatch(state, hdr, &dec, &enc) catch |err| {
        status = protocol.codeFor(err);
    };

    // Trace correlation (protocol v18, spec "Diagnostics — Trace
    // correlation"): a traced request (client-chosen non-zero
    // trace_id) leaves one event naming the trace, op, and request id
    // — the join keys a developer uses to connect an application
    // method to its wire calls and, at `wire_commit`, the durable
    // commit sequence. Untraced traffic (0) logs nothing: the event
    // log stays quiet for the default session.
    if (hdr.trace_id != 0) {
        state.server.db.event_log.log(
            "wire_request",
            "trace={d} op={d} request_id={d} status={d}",
            .{ hdr.trace_id, @backingInt(hdr.op), hdr.request_id, @backingInt(status) },
        );
    }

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

fn hashTestBody(tx: *Transaction, input: []const u8, out_alloc: std.mem.Allocator) anyerror![]const u8 {
    _ = tx;
    _ = input;
    _ = out_alloc;
    return "";
}

fn hashTestOther(tx: *Transaction, input: []const u8, out_alloc: std.mem.Allocator) anyerror![]const u8 {
    _ = tx;
    _ = input;
    _ = out_alloc;
    return "";
}

test "Method.descriptorHash: deterministic, field-sensitive, run-pointer-insensitive" {
    const base = Method{ .method_id = 42, .transaction_mode = .read_write, .run = hashTestBody };
    // Deterministic: same descriptor, same hash.
    try std.testing.expectEqual(Method.descriptorHash(base), Method.descriptorHash(base));
    // Every field except `run` moves the hash; `run` itself does not.
    const variants = [_]Method{
        .{ .method_id = 43, .transaction_mode = .read_write, .run = hashTestBody },
        .{ .method_id = 42, .transaction_mode = .read_only, .run = hashTestBody },
        .{ .method_id = 42, .transaction_mode = .read_write, .max_input_bytes = 7, .run = hashTestBody },
        .{ .method_id = 42, .transaction_mode = .read_write, .input_schema = "x", .run = hashTestBody },
        .{ .method_id = 42, .transaction_mode = .read_write, .output_schema = "x", .run = hashTestBody },
        .{ .method_id = 42, .transaction_mode = .read_write, .authorisation_policy = "x", .run = hashTestBody },
    };
    for (variants) |v| {
        try std.testing.expect(Method.descriptorHash(base) != Method.descriptorHash(v));
    }
    try std.testing.expectEqual(
        Method.descriptorHash(base),
        Method.descriptorHash(.{ .method_id = 42, .transaction_mode = .read_write, .run = hashTestOther }),
    );
    // Length-prefixing: label split across fields cannot collide with a
    // different split of the same concatenation.
    const split_a = Method.descriptorHash(.{ .method_id = 1, .run = hashTestBody, .input_schema = "ab", .output_schema = "c" });
    const split_b = Method.descriptorHash(.{ .method_id = 1, .run = hashTestBody, .input_schema = "a", .output_schema = "bc" });
    try std.testing.expect(split_a != split_b);
}
