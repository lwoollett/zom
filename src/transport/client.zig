//! Remote client (spec.md "Remote access and execution", "Cache design —
//! Correctness-first access").
//!
//! Read path: cached objects are sent along with their edition; the server
//! resolves within its transaction snapshot and answers with either an
//! edition certificate (cache valid; no payload crosses the wire) or the
//! authoritative value. The cache is pruned from committed change batches —
//! own commits prune immediately; `refreshChanges()` replays the ordered
//! durable change stream and detects gaps and incarnation changes.

const std = @import("std");
const net = @import("net.zig");
const protocol = @import("protocol.zig");
const transaction_mod = @import("../transaction/transaction.zig");
const changes_mod = @import("client_changes.zig");
const notifs_mod = @import("client_notifications.zig");
const server_mod = @import("server.zig");
const repair = @import("../diagnostics/repair.zig");
const certifier = @import("../diagnostics/certifier.zig");

/// Decode a COUNT-prefixed ACTION record list (repair_plan reply).
fn decodeRepairActions(
    a: std.mem.Allocator,
    dec: *protocol.Decoder,
) ![]repair.Action {
    const count = try dec.u32v();
    // Bounded like read_objects' batch cap: a count beyond what the
    // frame could hold is corruption, not allocation pressure.
    if (count > 4096) return error.ProtocolMismatch;
    const actions = try a.alloc(repair.Action, count);
    for (actions) |*act| act.* = try protocol.decodeRepairActionRecord(dec);
    return actions;
}

/// Decode a COUNT-prefixed PROBLEM record list (repair refusals, and
/// repair_apply's leftover re-certification problems) into `T`
/// (repair.Refusal / certifier.Problem share the kind/serial/detail
/// shape). Arena-owned.
fn decodeProblemList(
    comptime T: type,
    a: std.mem.Allocator,
    dec: *protocol.Decoder,
) ![]T {
    const count = try dec.u32v();
    if (count > 65536) return error.ProtocolMismatch;
    const out = try a.alloc(T, count);
    for (out) |*p| {
        const rec = try protocol.decodeProblemRecord(dec);
        p.* = .{ .kind = rec.kind, .serial = rec.serial, .detail = rec.detail };
    }
    return out;
}

pub const Error = anyerror;

pub const ChangeBatch = struct {
    sequence: u64,
    incarnation: u64,
    schema_epoch: u64,
    changed_serials: []u64,
    deleted_serials: []u64,
    changed_collections: []u64,
    /// Class ids whose extent changed (protocol v13). Advisory for cache
    /// purposes: an extent change alone does not invalidate cached
    /// payloads (editions gate those); it tells consumers WHICH classes
    /// gained/lost members.
    changed_extents: []u64,
    roots_changed: bool,
};

const CacheEntry = struct {
    edition: u64,
    /// alloc-owned (client.alloc) — freed on removal, NOT arena-owned:
    /// capacity eviction must actually reclaim the bytes.
    payload: []const u8,
    /// Eviction-priority hint (spec "Cache policy hints", P3 MAY):
    /// volatile entries are evicted first, stable last. Invalidation
    /// (change-batch prune, own-commit prune, gap drops) ignores the
    /// hint entirely — it fires because the DATA changed, not because
    /// capacity ran out.
    hint: CacheHint = .normal,
    /// Monotonic touch counter for LRU-within-priority eviction.
    last_touch: u64 = 0,
};

/// Cache policy hint (spec "Advanced cache policies", P3 MAY): stable is
/// an eviction/prefetch hint only — correctness MUST NOT depend on the
/// assumption that stable objects never change (they evict last, never
/// exempt from invalidation).
pub const CacheHint = enum(u8) {
    /// Evict FIRST under capacity pressure.
    hot = 0,
    /// No policy (normal eviction order).
    normal = 1,
    /// Evict last (an eviction-priority hint ONLY — never exempt from
    /// invalidation; correctness must not assume stable objects never
    /// change).
    pinned = 2,

    /// Eviction priority band (lower evicts first).
    fn rank(self: CacheHint) u8 {
        return @intFromEnum(self);
    }
};

pub const Client = struct {
    alloc: std.mem.Allocator,
    conn: net.Conn,
    database_id: [16]u8,
    incarnation: u64,
    schema_epoch: u64,
    session_id: [16]u8,
    next_request_id: u64 = 1,
    arena_state: std.heap.ArenaAllocator,
    /// Decoded-object cache keyed by serial (INV-07/08: entries are
    /// immutable; refresh replaces, never rewrites).
    cache: std.AutoHashMapUnmanaged(u64, CacheEntry) = .empty,
    /// Last change sequence applied to the cache.
    last_change_seq: u64 = 0,
    coherent: bool = true,
    /// Writes staged by open remote transactions (serial -> txn_id), used
    /// to prune this client's own cache on commit/abort.
    pending_writes: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    /// Wire statistics (diagnostics; "Remote batched reads" evaluation).
    /// Cache counters serve the spec "Cache design — Inspection API"
    /// points: a certificate reply is a HIT (the cached copy was valid,
    /// no payload crossed), a value reply a MISS (the payload was
    /// fetched), and every removal by pruning/invalidation an EVICTION.
    /// `entries` lives in `cache.count()`; `evictions` counts removals.
    /// A nonzero `cache_limit` bounds the cache (spec "Cache policy
    /// hints", P3 MAY): inserting past the limit evicts LRU-within-
    /// priority (volatile first, then default, stable last) until the
    /// entry fits. Zero (the default) keeps the historical unbounded,
    /// change-stream-pruned behaviour — no eviction policy unless one
    /// is asked for.
    cache_limit: usize = 0,
    /// Monotonic clock for LRU touch ordering (`last_touch`).
    cache_clock: u64 = 0,
    /// Hint applied to entries cached by subsequent reads (spec "Cache
    /// policy hints", P3 MAY). Set per class of object with
    /// `setCacheHint`; `.normal` (no policy) is the initial value.
    read_hint: CacheHint = .normal,
    stats: struct {
        round_trips: u64 = 0,
        bytes_sent: u64 = 0,
        bytes_received: u64 = 0,
        cache_hits: u64 = 0,
        cache_misses: u64 = 0,
        cache_evictions: u64 = 0,
    } = .{},
    /// Wire deadline (protocol v15) stamped into every outgoing
    /// request header: wall-clock milliseconds, 0 = none (default).
    /// Callers set it per session (e.g. `now + budget`); a request
    /// arriving at the server already past the deadline is refused
    /// `request_expired` at dispatch entry, and inside dispatch it
    /// bounds the long-poll wait and the method-duration bracket.
    deadline_ms: u64 = 0,
    /// Client-chosen trace id (protocol v18) stamped into every
    /// outgoing request header: 0 = untraced (default). Non-zero
    /// makes the server append a `wire_request` event per request and
    /// a `wire_commit` event at commit (spec "Trace correlation").
    trace_id: u64 = 0,

    /// Connect and open an authenticated session.
    pub fn connect(alloc: std.mem.Allocator, host: []const u8, port: u16, token: [16]u8) !*Client {
        const conn = try net.Conn.open(host, port);
        errdefer conn.close();
        const self = try alloc.create(Client);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .conn = conn,
            .database_id = undefined,
            .incarnation = 0,
            .schema_epoch = 0,
            .session_id = undefined,
            .arena_state = std.heap.ArenaAllocator.init(alloc),
        };
        errdefer self.arena_state.deinit();

        var enc = protocol.Encoder.init();
        const a = self.arena_state.allocator();
        try protocol.encodeRequestHeader(&enc, a, .{
            .database_id = @splat(0),
            .incarnation = 0,
            .session_id = @splat(0),
            .request_id = 0,
            .op = .open_session,
            .deadline_ms = 0,
            .trace_id = self.trace_id,
        });
        try enc.id16(a, token);
        const reply = try self.roundTrip(enc.buf.items);
        defer a.free(reply);
        var dec = protocol.Decoder.init(reply);
        const parsed = try protocol.decodeResponseHeader(&dec);
        if (parsed.header.status != .ok) return protocol.errorFor(parsed.header.status);
        self.session_id = try dec.id16(); // server-assigned
        self.database_id = try dec.id16();
        self.incarnation = try dec.u64v();
        self.schema_epoch = try dec.u64v();
        _ = try dec.u64v(); // current commit seq
        self.last_change_seq = 0;
        return self;
    }

    /// Disconnect from the authority. MUST be called before the owning
    /// server's `stop()` (which waits for all clients to disconnect);
    /// register `defer cl.close()` AFTER the `defer server.stop()` line
    /// so LIFO closes the client first.
    pub fn close(self: *Client) void {
        self.cacheClear();
        self.cache.deinit(self.alloc);
        self.pending_writes.deinit(self.arena_state.allocator());
        self.arena_state.deinit();
        self.conn.close();
        self.alloc.destroy(self);
    }

    // -- Cache management (capacity + ownership) --------------------------
    //
    // Cache payloads are alloc-owned (client.alloc), not arena-owned: an
    // eviction must reclaim the bytes. Every removal goes through one of
    // the three helpers so the freed-memory and eviction-count invariants
    // hold in one place (INV-08 untouched: entries are immutable; refresh
    // replaces through insert, never rewrites in place).

    /// Insert/replace one cache entry (takes ownership of `payload`).
    /// Honors `cache_limit`: evicts LRU-within-priority (volatile first,
    /// then default, stable last) until the entry fits. `hint` applies to
    /// a NEW entry; replacing an existing one keeps its hint (the policy
    /// is a property of how the caller treats the object, decided at
    /// first caching).
    fn cacheInsert(self: *Client, serial: u64, edition: u64, payload: []const u8, hint: CacheHint) !void {
        if (self.cache.getPtr(serial)) |slot| {
            // Replace in place (immutable-value swap): free the old bytes.
            self.alloc.free(slot.payload);
            slot.payload = try self.alloc.dupe(u8, payload);
            slot.edition = edition;
            if (hint != .normal) slot.hint = hint;
            self.cache_clock += 1;
            slot.last_touch = self.cache_clock;
            return;
        }
        // New entry: make room first so the insert below cannot fail on
        // capacity grounds. `cache_limit == 0` = unbounded (the
        // historical behaviour — no eviction policy unless asked for).
        if (self.cache_limit != 0) {
            while (self.cache.count() >= self.cache_limit) {
                self.evictOne(serial) catch break; // no evictable entry: allow overrun
            }
        }
        const owned = try self.alloc.dupe(u8, payload);
        errdefer self.alloc.free(owned);
        self.cache_clock += 1;
        try self.cache.put(self.alloc, serial, .{
            .edition = edition,
            .payload = owned,
            .hint = hint,
            .last_touch = self.cache_clock,
        });
    }

    /// Evict the lowest-priority / least-recently-touched entry, skipping
    /// `except` (the serial about to be inserted). Volatile first, then
    /// default, stable last; LRU within each band.
    fn evictOne(self: *Client, except: u64) !void {
        var victim: ?u64 = null;
        var victim_payload: []const u8 = &.{};
        var victim_rank: u8 = 3;
        var victim_touch: u64 = std.math.maxInt(u64);
        var it = self.cache.iterator();
        while (it.next()) |e| {
            const s = e.key_ptr.*;
            if (s == except) continue;
            const r = e.value_ptr.hint.rank();
            if (r < victim_rank or (r == victim_rank and e.value_ptr.last_touch < victim_touch)) {
                victim = s;
                victim_payload = e.value_ptr.payload;
                victim_rank = r;
                victim_touch = e.value_ptr.last_touch;
            }
        }
        const v = victim orelse return error.NoEvictableEntry;
        _ = self.cache.remove(v);
        self.alloc.free(victim_payload);
        self.stats.cache_evictions += 1;
    }

    /// Remove one entry (invalidation path: change batches, own-commit
    /// prune). Frees the payload; counts one eviction.
    pub fn cacheInvalidate(self: *Client, serial: u64) void {
        if (self.cache.fetchRemove(serial)) |kv| {
            self.alloc.free(kv.value.payload);
            self.stats.cache_evictions += 1;
        }
    }

    /// Drop the whole cache (gap/incarnation/subscribe-window drops).
    /// Frees every payload. Does NOT count evictions (callers that want
    /// the count capture `cache.count()` before calling).
    pub fn cacheClear(self: *Client) void {
        var it = self.cache.iterator();
        while (it.next()) |e| self.alloc.free(e.value_ptr.payload);
        self.cache.clearRetainingCapacity();
    }

    /// One request/response exchange. The reply buffer is arena-owned;
    /// free it with the client arena when done.
    /// Package-internal wire plumbing (shared with client_changes.zig).
    pub fn roundTrip(self: *Client, request_bytes: []const u8) ![]u8 {
        self.stats.round_trips += 1;
        self.stats.bytes_sent += request_bytes.len + 4;
        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, @intCast(request_bytes.len), .little);
        try self.conn.sendAll(&len_buf);
        try self.conn.sendAll(request_bytes);

        try self.conn.recvAll(&len_buf);
        const len = std.mem.readInt(u32, &len_buf, .little);
        if (len == 0 or len > protocol.max_frame_len) return error.ProtocolMismatch;
        const a = self.arena_state.allocator();
        const reply = try a.alloc(u8, len);
        errdefer a.free(reply);
        try self.conn.recvAll(reply);
        self.stats.bytes_received += len + 4;
        return reply;
    }

    /// Package-internal wire plumbing (shared with client_changes.zig).
    pub fn beginRequest(self: *Client, enc: *protocol.Encoder, op: protocol.Op) !void {
        const a = self.arena_state.allocator();
        try protocol.encodeRequestHeader(enc, a, .{
            .database_id = self.database_id,
            .incarnation = self.incarnation,
            .session_id = self.session_id,
            .request_id = self.next_request_id,
            .op = op,
            .deadline_ms = self.deadline_ms,
            .trace_id = self.trace_id,
        });
    }

    /// Package-internal wire plumbing (shared with client_changes.zig).
    pub fn request(self: *Client, op: protocol.Op, body: []const u8) ![]u8 {
        const a = self.arena_state.allocator();
        var enc = protocol.Encoder.init();
        try self.beginRequest(&enc, op);
        try enc.buf.appendSlice(a, body);
        const request_id = self.next_request_id;
        self.next_request_id += 1;

        const reply = try self.roundTrip(enc.buf.items);
        var dec = protocol.Decoder.init(reply);
        const parsed = try protocol.decodeResponseHeader(&dec);
        if (parsed.header.status != .ok) return protocol.errorFor(parsed.header.status);
        if (parsed.header.request_id != request_id) return error.ProtocolMismatch;
        // Return just the body (still arena-owned).
        return reply[dec.pos..];
    }

    // ---- remote transactions -----------------------------------------------

    pub const RemoteTxn = struct {
        client: *Client,
        txn_id: u64,
        snapshot_seq: u64,
        mode: transaction_mod.Mode,

        /// Result of a staged creation: the server-allocated serial plus
        /// any auto-increment values assigned server-side (spec
        /// "Auto-increment properties", protocol v2) — read-your-writes
        /// on assigned values without a follow-up read.
        pub const CreateResult = struct {
            serial: u64,
            assigned: []const transaction_mod.AssignedProp,
        };

        /// Stage an object creation; returns the server-allocated serial
        /// and the auto-increment values assigned into the staged payload.
        pub fn create(self: RemoteTxn, class_id: u64, layout_version: u32, payload: []const u8) !CreateResult {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, class_id);
            try enc.u32v(a, layout_version);
            try enc.bytes(a, payload);
            const body = try self.client.request(.create_object, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            const serial = try dec.u64v();
            const count = try dec.u32v();
            // Sanity-cap against corrupt frames: each pair is 12 bytes,
            // so a count beyond the remaining body is corruption, not a
            // plausible allocation.
            if (count > (dec.buf.len - dec.pos) / 12) return error.CorruptionDetected;
            const assigned = try a.alloc(transaction_mod.AssignedProp, count);
            for (assigned) |*ap| {
                ap.property_id = try dec.u32v();
                ap.value = try dec.u64v();
            }
            try self.client.pending_writes.put(self.client.arena_state.allocator(), serial, self.txn_id);
            return .{ .serial = serial, .assigned = assigned };
        }

        pub fn update(self: RemoteTxn, serial: u64, class_id: u64, layout_version: u32, payload: []const u8) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, serial);
            try enc.u64v(a, class_id);
            try enc.u32v(a, layout_version);
            try enc.bytes(a, payload);
            _ = try self.client.request(.update_object, enc.buf.items);
            try self.client.pending_writes.put(a, serial, self.txn_id);
        }

        /// One (name, value) pair for `buildPayload` (protocol v11).
        /// Same value shape as RemoteTxn.DynamicValue.
        pub const RawProp = struct {
            name: []const u8,
            value: DynamicValue,
        };

        /// Build the canonical payload bytes for a descriptor-defined
        /// class from (name, value) pairs — the wire face of the
        /// embedded `Transaction.buildRawPayload` (protocol v11). Names
        /// resolve SERVER-side against the registry (dynamic property
        /// descriptors + relationship ref fields) with the same kind
        /// validation and blessed-scalar coercion setDynamic applies;
        /// the returned payload is arena-owned and feeds
        /// `create`/`update` directly. A remote client no longer
        /// hand-encodes canonical bytes.
        pub fn buildPayload(self: RemoteTxn, class_id: u64, props: []const RawProp) ![]u8 {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, class_id);
            try enc.u32v(a, @intCast(props.len));
            for (props) |p| {
                try enc.bytes(a, p.name);
                try encodeDynamicValue(a, &enc, p.value);
            }
            const body = try self.client.request(.build_payload, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            return try a.dupe(u8, try dec.bytes());
        }

        fn encodeDynamicValue(a: std.mem.Allocator, enc: *protocol.Encoder, value: DynamicValue) !void {
            var b8: [8]u8 = undefined;
            switch (value) {
                .boolean => |b| {
                    try enc.u8v(a, 1);
                    try enc.u8v(a, @intFromBool(b));
                },
                .int => |i| {
                    try enc.u8v(a, 2);
                    std.mem.writeInt(u64, &b8, @bitCast(i), .little);
                    try enc.bytes(a, &b8);
                },
                .uint => |u| {
                    try enc.u8v(a, 3);
                    std.mem.writeInt(u64, &b8, u, .little);
                    try enc.bytes(a, &b8);
                },
                .text => |t| {
                    try enc.u8v(a, 4);
                    try enc.bytes(a, t);
                },
                .reference => |r| {
                    try enc.u8v(a, 5);
                    try enc.id16(a, r.database_id);
                    std.mem.writeInt(u64, &b8, r.serial, .little);
                    try enc.bytes(a, &b8);
                },
                .decimal => |d| {
                    try enc.u8v(a, 6);
                    std.mem.writeInt(u64, &b8, @bitCast(d), .little);
                    try enc.bytes(a, &b8);
                },
                .date => |d| {
                    try enc.u8v(a, 7);
                    std.mem.writeInt(u64, &b8, @bitCast(d), .little);
                    try enc.bytes(a, &b8);
                },
                .time => |t| {
                    try enc.u8v(a, 8);
                    std.mem.writeInt(u64, &b8, @bitCast(t), .little);
                    try enc.bytes(a, &b8);
                },
                .timestamp => |t| {
                    try enc.u8v(a, 9);
                    std.mem.writeInt(u64, &b8, @bitCast(t), .little);
                    try enc.bytes(a, &b8);
                },
            }
        }

        pub fn delete(self: RemoteTxn, serial: u64) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, serial);
            _ = try self.client.request(.delete_object, enc.buf.items);
            try self.client.pending_writes.put(a, serial, self.txn_id);
        }

        pub const ReadResult = struct {
            edition: u64,
            /// The stored class id for this serial (v6): subclass
            /// discrimination over the wire without decoding the payload.
            class_id: u64,
            /// Borrowed from the client arena; valid until `client.close()`
            /// or cache refresh of this object.
            payload: []const u8,
        };

        /// Read one object through the snapshot-aware cache: the cached
        /// edition is validated by the server inside this transaction's
        /// snapshot (certificate) or replaced with the snapshot value.
        pub fn read(self: RemoteTxn, serial: u64) !ReadResult {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u32v(a, 1);
            try enc.u64v(a, serial);
            if (self.client.cache.get(serial)) |entry| {
                try enc.u8v(a, 1);
                try enc.u64v(a, entry.edition);
            } else {
                try enc.u8v(a, 0);
            }
            const body = try self.client.request(.read_objects, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            const count = try dec.u32v();
            if (count != 1) return error.ProtocolMismatch;
            const entry = try protocol.decodeReadEntry(&dec);
            if (entry.serial != serial) return error.ProtocolMismatch;
            if (entry.kind == .absent) return error.NotFound; // absent in this snapshot
            if (entry.kind == .certificate) {
                // Certificate: the cached copy is valid for this snapshot.
                const cached = self.client.cache.get(serial) orelse return error.ProtocolMismatch;
                self.client.stats.cache_hits += 1;
                return .{ .edition = entry.edition, .class_id = entry.class_id, .payload = cached.payload };
            }
            // Value: replace the cache entry (immutable swap, INV-08).
            try self.client.cacheInsert(serial, entry.edition, entry.payload, self.client.read_hint);
            self.client.stats.cache_misses += 1;
            return .{ .edition = entry.edition, .class_id = entry.class_id, .payload = entry.payload };
        }

        pub const BatchEntry = struct {
            serial: u64,
            present: bool,
            edition: u64,
            /// The stored class id for this serial (v6); 0 when absent.
            class_id: u64,
            /// Borrowed; VALUE entries are arena-duplicated and cached.
            payload: []const u8,
        };

        /// Batched read: one round trip for N objects, each validated
        /// against the client cache with edition certificates.
        pub fn readBatch(self: RemoteTxn, serials: []const u64) ![]BatchEntry {
            if (serials.len == 0) return &.{};
            if (serials.len > 4096) return error.ProtocolMismatch;
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u32v(a, @intCast(serials.len));
            for (serials) |serial| {
                try enc.u64v(a, serial);
                if (self.client.cache.get(serial)) |entry| {
                    try enc.u8v(a, 1);
                    try enc.u64v(a, entry.edition);
                } else {
                    try enc.u8v(a, 0);
                }
            }
            const body = try self.client.request(.read_objects, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            const count = try dec.u32v();
            if (count != serials.len) return error.ProtocolMismatch;
            const out = try a.alloc(BatchEntry, count);
            for (0..count) |i| {
                const entry = try protocol.decodeReadEntry(&dec);
                out[i] = .{
                    .serial = entry.serial,
                    .present = entry.kind != .absent,
                    .edition = entry.edition,
                    .class_id = entry.class_id,
                    .payload = &.{},
                };
                if (entry.kind == .absent) continue;
                if (entry.kind == .certificate) {
                    const cached = self.client.cache.get(entry.serial) orelse return error.ProtocolMismatch;
                    self.client.stats.cache_hits += 1;
                    out[i].payload = cached.payload;
                } else {
                    try self.client.cacheInsert(entry.serial, entry.edition, entry.payload, self.client.read_hint);
                    self.client.stats.cache_misses += 1;
                    out[i].payload = entry.payload;
                }
            }
            return out;
        }

        /// Registered server execution: invoke a pre-registered method
        /// inside this transaction. Returns the method's output payload.
        pub fn executeMethod(self: RemoteTxn, method_id: u32, input: []const u8) ![]const u8 {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u32v(a, method_id);
            try enc.bytes(a, input);
            const body = try self.client.request(.execute_method, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            return try dec.bytes();
        }

        // ---- raw collections / inverses / member keys ---------------------

        pub fn createSet(self: RemoteTxn, element_class_id: u64) !u64 {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u8v(a, 0);
            try enc.u64v(a, element_class_id);
            const body = try self.client.request(.create_collection, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            return dec.u64v();
        }

        pub fn createDict(self: RemoteTxn, element_class_id: u64, key_kind: u8, unique: bool) !u64 {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u8v(a, 1);
            try enc.u64v(a, element_class_id);
            try enc.u8v(a, key_kind);
            try enc.u8v(a, if (unique) 1 else 0);
            const body = try self.client.request(.create_collection, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            return dec.u64v();
        }

        /// In-place sequence replace (protocol v4).
        pub fn seqSetAt(self: RemoteTxn, serial: u64, position: u64, member: u64) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, serial);
            try enc.u64v(a, position);
            try enc.u64v(a, member);
            _ = try self.client.request(.seq_set_at, enc.buf.items);
        }

        /// In-place sequence swap (protocol v4).
        pub fn seqSwap(self: RemoteTxn, serial: u64, a_pos: u64, b_pos: u64) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, serial);
            try enc.u64v(a, a_pos);
            try enc.u64v(a, b_pos);
            _ = try self.client.request(.seq_swap, enc.buf.items);
        }

        /// Append a member at the next dense position (protocol v12;
        /// wire face of Transaction.seqAppendRaw). The member must exist
        /// and is resolved INSIDE the server's transaction snapshot —
        /// a concurrent delete of the member conflicts this transaction
        /// at commit, exactly like the embedded seqAppend.
        pub fn seqAppend(self: RemoteTxn, serial: u64, member: u64) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, serial);
            try enc.u64v(a, member);
            _ = try self.client.request(.seq_append, enc.buf.items);
        }

        /// The sequence's FINAL merged entries in position order
        /// (protocol v12; read-your-writes: entries appended in THIS
        /// transaction appear; committed rows from concurrent commits
        /// past the snapshot conflict at commit). Caller-owned arena
        /// allocation; empty for an empty sequence. Positions are NOT
        /// returned — dense from 0 unless member-deletion propagation
        /// left gaps (use seqSetAt/seqSwap for in-place edits).
        pub fn seqEntries(self: RemoteTxn, serial: u64) ![]u64 {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, serial);
            const body = try self.client.request(.seq_entries, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            const count = try dec.u32v();
            const out = try a.alloc(u64, count);
            for (out) |*m| m.* = try dec.u64v();
            return out;
        }

        /// Sequence create over the wire (protocol v4, kind=2).
        pub fn createSeq(self: RemoteTxn, element_class_id: u64) !u64 {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u8v(a, 2);
            try enc.u64v(a, element_class_id);
            const body = try self.client.request(.create_collection, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            return dec.u64v();
        }

        pub fn deleteCollection(self: RemoteTxn, coll: u64) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, coll);
            _ = try self.client.request(.delete_collection, enc.buf.items);
        }

        pub fn setAdd(self: RemoteTxn, coll: u64, member: u64) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, coll);
            try enc.u64v(a, member);
            _ = try self.client.request(.set_add, enc.buf.items);
        }

        pub fn setRemove(self: RemoteTxn, coll: u64, member: u64) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, coll);
            try enc.u64v(a, member);
            _ = try self.client.request(.set_remove, enc.buf.items);
        }

        pub fn setContains(self: RemoteTxn, coll: u64, member: u64) !bool {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, coll);
            try enc.u64v(a, member);
            const body = try self.client.request(.set_contains, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            return (try dec.u8v()) != 0;
        }

        pub fn setMembers(self: RemoteTxn, coll: u64) ![]u64 {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, coll);
            const body = try self.client.request(.set_members, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            const count = try dec.u32v();
            const out = try a.alloc(u64, count);
            for (out) |*m| m.* = try dec.u64v();
            return out;
        }

        pub fn dictPut(self: RemoteTxn, coll: u64, key_bytes: []const u8, member: u64) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, coll);
            try enc.bytes(a, key_bytes);
            try enc.u64v(a, member);
            _ = try self.client.request(.dict_put, enc.buf.items);
        }

        pub fn dictRemove(self: RemoteTxn, coll: u64, key_bytes: []const u8) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, coll);
            try enc.bytes(a, key_bytes);
            _ = try self.client.request(.dict_remove, enc.buf.items);
        }

        pub fn dictGet(self: RemoteTxn, coll: u64, key_bytes: []const u8) !?u64 {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, coll);
            try enc.bytes(a, key_bytes);
            const body = try self.client.request(.dict_get, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            if ((try dec.u8v()) == 0) return null;
            return try dec.u64v();
        }

        pub const RawEntry = struct { key: []const u8, member: u64 };

        pub fn dictEntries(self: RemoteTxn, coll: u64) ![]RawEntry {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, coll);
            const body = try self.client.request(.dict_entries, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            const count = try dec.u32v();
            const out = try a.alloc(RawEntry, count);
            for (out) |*e| {
                const key = try dec.bytes();
                e.* = .{ .key = try a.dupe(u8, key), .member = try dec.u64v() };
            }
            return out;
        }

        pub fn inverseOf(self: RemoteTxn, rel_id: u32, target: u64) ![]u64 {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u32v(a, rel_id);
            try enc.u64v(a, target);
            const body = try self.client.request(.inverse_of, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            const count = try dec.u32v();
            const out = try a.alloc(u64, count);
            for (out) |*m| m.* = try dec.u64v();
            return out;
        }

        /// Class-extent scan (spec "Read set": enumerate class): every
        /// live instance of the class and its registered subclasses, in
        /// serial order, reflecting this transaction's staged state.
        /// Records a class-extent dependency server-side; concurrent
        /// instance creations/deletions surface as `.instance_conflict`
        /// at commit.
        pub fn allInstances(self: RemoteTxn, class_id: u64) ![]u64 {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, class_id);
            const body = try self.client.request(.all_instances, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            const count = try dec.u32v();
            const out = try a.alloc(u64, count);
            for (out) |*m| m.* = try dec.u64v();
            return out;
        }

        /// Stage a durable outbox event, atomic with this transaction's
        /// commit (rollback emits nothing) — the remote mirror of
        /// `Transaction.emitEvent` (protocol v5).
        pub fn emitEvent(self: RemoteTxn, topic: []const u8, payload: []const u8) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.bytes(a, topic);
            try enc.bytes(a, payload);
            _ = try self.client.request(.emit_event, enc.buf.items);
        }

        /// Keyed member-dictionary seek (protocol v5): the first member
        /// under canonical `key` bytes, or null.
        pub fn mkGet(self: RemoteTxn, rel_id: u32, owner: u64, key: []const u8) !?u64 {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u32v(a, rel_id);
            try enc.u64v(a, owner);
            try enc.bytes(a, key);
            const body = try self.client.request(.mk_get, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            const member = try dec.u64v();
            return if (member == 0) null else member;
        }

        /// Member-key dictionary size (protocol v5).
        pub fn mkCount(self: RemoteTxn, rel_id: u32, owner: u64) !u64 {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u32v(a, rel_id);
            try enc.u64v(a, owner);
            const body = try self.client.request(.mk_count, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            return try dec.u64v();
        }

        pub fn mkEntries(self: RemoteTxn, rel_id: u32, owner: u64) ![]RawEntry {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u32v(a, rel_id);
            try enc.u64v(a, owner);
            const body = try self.client.request(.mk_entries, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            const count = try dec.u32v();
            const out = try a.alloc(RawEntry, count);
            for (out) |*e| {
                const key = try dec.bytes();
                e.* = .{ .key = try a.dupe(u8, key), .member = try dec.u64v() };
            }
            return out;
        }

        /// Freeze an object (durable immutability until authority thaw).
        pub fn freeze(self: RemoteTxn, serial: u64) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, serial);
            _ = try self.client.request(.freeze_object, enc.buf.items);
        }

        /// Read one dynamic property; null when absent.
        pub fn getDynamic(self: RemoteTxn, serial: u64, property_id: u32) !?DynamicValue {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, serial);
            try enc.u32v(a, property_id);
            const body = try self.client.request(.get_dynamic, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            if ((try dec.u8v()) == 0) return null;
            const kind = try dec.u8v();
            return switch (kind) {
                1 => .{ .boolean = (try dec.u8v()) != 0 },
                2 => .{ .int = @bitCast(try dec.u64v()) },
                3 => .{ .uint = try dec.u64v() },
                4 => .{ .text = try a.dupe(u8, try dec.bytes()) },
                5 => .{ .reference = .{ .database_id = try dec.id16(), .serial = try dec.u64v() } },
                6 => .{ .decimal = @bitCast(try dec.u64v()) },
                7 => .{ .date = @bitCast(try dec.u64v()) },
                8 => .{ .time = @bitCast(try dec.u64v()) },
                9 => .{ .timestamp = @bitCast(try dec.u64v()) },
                else => error.ProtocolMismatch,
            };
        }

        pub const DynamicValue = union(enum) {
            boolean: bool,
            int: i64,
            uint: u64,
            text: []const u8,
            reference: struct { database_id: [16]u8, serial: u64 },
            decimal: i64,
            date: i64,
            time: i64,
            timestamp: i64,
        };

        pub fn setDynamic(self: RemoteTxn, serial: u64, property_id: u32, value: DynamicValue) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, serial);
            try enc.u32v(a, property_id);
            var b8: [8]u8 = undefined;
            switch (value) {
                .boolean => |b| {
                    try enc.u8v(a, 1);
                    try enc.u8v(a, @intFromBool(b));
                },
                .int => |i| {
                    try enc.u8v(a, 2);
                    std.mem.writeInt(u64, &b8, @bitCast(i), .little);
                    try enc.bytes(a, &b8);
                },
                .uint => |u| {
                    try enc.u8v(a, 3);
                    std.mem.writeInt(u64, &b8, u, .little);
                    try enc.bytes(a, &b8);
                },
                .text => |t| {
                    try enc.u8v(a, 4);
                    try enc.bytes(a, t);
                },
                .reference => |r| {
                    try enc.u8v(a, 5);
                    try enc.id16(a, r.database_id);
                    std.mem.writeInt(u64, &b8, r.serial, .little);
                    try enc.bytes(a, &b8);
                },
                .decimal => |d| {
                    try enc.u8v(a, 6);
                    std.mem.writeInt(u64, &b8, @bitCast(d), .little);
                    try enc.bytes(a, &b8);
                },
                .date => |d| {
                    try enc.u8v(a, 7);
                    std.mem.writeInt(u64, &b8, @bitCast(d), .little);
                    try enc.bytes(a, &b8);
                },
                .time => |t| {
                    try enc.u8v(a, 8);
                    std.mem.writeInt(u64, &b8, @bitCast(t), .little);
                    try enc.bytes(a, &b8);
                },
                .timestamp => |t| {
                    try enc.u8v(a, 9);
                    std.mem.writeInt(u64, &b8, @bitCast(t), .little);
                    try enc.bytes(a, &b8);
                },
            }
            _ = try self.client.request(.set_dynamic, enc.buf.items);
        }

        /// Stage one membership addition on a MULTI-member dynamic
        /// reference (dict-typed attr; protocol v10). Joins the ordered
        /// op log — add-then-remove in one transaction follows the log
        /// sequentially (no coalescing), and the commit bumps edge
        /// versions exactly like the embedded face.
        pub fn dynamicMemberAdd(self: RemoteTxn, serial: u64, property_id: u32, member: u64) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, serial);
            try enc.u32v(a, property_id);
            try enc.u64v(a, member);
            _ = try self.client.request(.dynamic_member_add, enc.buf.items);
        }

        /// Stage one membership removal (protocol v10). Removing a
        /// member's LAST membership is a pure op-log commit: no staged
        /// payload anywhere, but inverse reads held across it still
        /// conflict (edge-version bump on both sides of every change).
        pub fn dynamicMemberRemove(self: RemoteTxn, serial: u64, property_id: u32, member: u64) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, serial);
            try enc.u32v(a, property_id);
            try enc.u64v(a, member);
            _ = try self.client.request(.dynamic_member_remove, enc.buf.items);
        }

        /// The FINAL member set of one multi-member dynamic reference:
        /// committed edges replayed with this transaction's staged op
        /// log (read-your-writes; protocol v10). Arena-owned.
        pub fn dynamicMemberMembers(self: RemoteTxn, serial: u64, property_id: u32) ![]u64 {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.u64v(a, serial);
            try enc.u32v(a, property_id);
            const body = try self.client.request(.dynamic_member_members, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            const count = try dec.u32v();
            const out = try a.alloc(u64, count);
            for (out) |*m| m.* = try dec.u64v();
            return out;
        }

        pub const RootRecord = struct { serial: u64, class_id: u64 };

        pub fn getRoot(self: RemoteTxn, name: []const u8) !?RootRecord {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.bytes(a, name);
            const body = try self.client.request(.get_root, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            const present = try dec.u8v();
            if (present == 0) return null;
            return .{ .serial = try dec.u64v(), .class_id = try dec.u64v() };
        }

        pub fn setRoot(self: RemoteTxn, name: []const u8, serial: u64, class_id: u64) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            try enc.bytes(a, name);
            try enc.u64v(a, serial);
            try enc.u64v(a, class_id);
            _ = try self.client.request(.set_root, enc.buf.items);
        }

        /// Commit; returns the same structured value semantics as the
        /// embedded runtime. On `committed`, the client cache is pruned for
        /// everything this transaction changed.
        ///
        /// Note the bind-then-switch idiom: `commit` returns an error
        /// union, so `switch (tx.commit(null) catch {})` does not compile
        /// (the `catch {}` makes the operand void). Bind first:
        /// `const result = tx.commit(null) catch |err| return err;`
        /// and then `switch (result)`.
        pub fn commit(self: RemoteTxn, request_key: ?transaction_mod.RequestKey) !transaction_mod.CommitResult {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            if (request_key) |key| {
                try enc.u8v(a, 1);
                try enc.id16(a, key.client_id);
                try enc.id16(a, key.request_id);
                try enc.u64v(a, key.request_seq);
            } else {
                try enc.u8v(a, 0);
            }
            const body = try self.client.request(.commit_transaction, enc.buf.items);
            var dec = protocol.Decoder.init(body);
            const kind = try dec.u8v();
            if (kind == 0) {
                const seq = try dec.u64v();
                changes_mod.applyLocalCommit(self.client, self.txn_id, seq);
                return .{ .committed = .{ .commit_sequence = seq } };
            }
            const code = try dec.u16v();
            const serial = try dec.u64v();
            const expected = try dec.u64v();
            const found = try dec.u64v();
            const rel_id = try dec.u32v();
            const owner_serial = try dec.u64v();
            var key: ?[]const u8 = null;
            if (try dec.u8v() != 0) key = try dec.bytes();
            changes_mod.pruneTxn(self.client, self.txn_id);
            return .{ .conflict = .{
                .kind = protocol.conflictKindFromCode(@fromBackingInt(@intCast(code))),
                .serial = serial,
                .expected_edition = expected,
                .found_edition = found,
                .rel_id = rel_id,
                .owner_serial = owner_serial,
                .key = key,
            } };
        }

        pub fn abort(self: RemoteTxn) !void {
            const a = self.client.arena_state.allocator();
            var enc = protocol.Encoder.init();
            try enc.u64v(a, self.txn_id);
            _ = try self.client.request(.abort_transaction, enc.buf.items);
        }
    };

    /// Authority-level thaw (explicit protocol; own durable transaction).
    pub fn thaw(self: *Client, serial: u64) !void {
        const a = self.arena_state.allocator();
        var enc = protocol.Encoder.init();
        try enc.u64v(a, serial);
        _ = try self.request(.thaw_object, enc.buf.items);
    }

    // ---- repair over the wire (protocol v16, spec "Repairs") ------------

    /// One planned repair action as the runtime's own `RepairAction`
    /// (the client links the same diagnostics module the server
    /// planned from — no second struct shape to drift).
    pub const RemoteRepairAction = repair.Action;

    /// The dry-run result: what the server WOULD do, and what it
    /// refuses to touch (authoritative-side damage is reported, never
    /// repaired). All slices are arena-owned (client arena).
    pub const RepairPlanInfo = struct {
        actions: []repair.Action,
        refusals: []repair.Refusal,
    };

    /// Operator dry-run over the wire: ask the authority for its
    /// repair plan (actions + refusals) without touching anything.
    /// Requires the server's remote-repair gate to be open
    /// (permission_denied otherwise).
    pub fn repairPlan(self: *Client) !RepairPlanInfo {
        const a = self.arena_state.allocator();
        var enc = protocol.Encoder.init();
        try enc.u8v(a, 0); // waiver bit unused on the dry run
        const body = try self.request(.repair_plan, enc.buf.items);
        var dec = protocol.Decoder.init(body);
        _ = try dec.u8v(); // echoed waiver bit
        const actions = try decodeRepairActions(a, &dec);
        const refusals = try decodeProblemList(repair.Refusal, a, &dec);
        return .{ .actions = actions, .refusals = refusals };
    }

    /// The apply result: how many actions the SERVER-REGENERATED plan
    /// applied, the plan itself echoed back (protocol v17 — a
    /// replay-proof: WHAT was applied, not just how many), and the
    /// fresh full re-certification's leftover problems (exactly the
    /// refused, authoritative-side issues).
    pub const RepairApplyOutcome = struct {
        applied: usize,
        waiver_used: bool,
        actions: []repair.Action,
        problems: []repair.Refusal,
    };

    /// Operator apply over the wire. The client sends ONLY the backup
    /// decision: `waiver = false` (default) makes the SERVER back up
    /// to its own derived path (`<db>.repair.bak`) first; `waiver =
    /// true` records the operator's explicit no-backup waiver. The
    /// plan is NEVER accepted from the client — the server regenerates
    /// it from its own certifier pass, so a stale or lying client
    /// plan cannot write. Requires the remote-repair gate open
    /// (permission_denied otherwise).
    pub fn repairApply(self: *Client, waiver: bool) !RepairApplyOutcome {
        const a = self.arena_state.allocator();
        var enc = protocol.Encoder.init();
        try enc.u8v(a, @intFromBool(waiver));
        const body = try self.request(.repair_apply, enc.buf.items);
        var dec = protocol.Decoder.init(body);
        const waiver_used = (try dec.u8v()) != 0;
        const applied = try dec.u64v();
        // Protocol v17: the echoed plan (shared ACTION-record layout).
        const actions = try decodeRepairActions(a, &dec);
        const problems = try decodeProblemList(repair.Refusal, a, &dec);
        return .{ .applied = @intCast(applied), .waiver_used = waiver_used, .actions = actions, .problems = problems };
    }

    /// Reserve `count` consecutive serials; returns the base.
    pub fn allocateIds(self: *Client, count: u32) !u64 {
        const a = self.arena_state.allocator();
        var enc = protocol.Encoder.init();
        try enc.u32v(a, count);
        const body = try self.request(.allocate_ids, enc.buf.items);
        var dec = protocol.Decoder.init(body);
        const base = try dec.u64v();
        const got = try dec.u32v();
        if (got != count) return error.ProtocolMismatch;
        return base;
    }

    pub const OutboxEvent = struct {
        position: u64,
        commit_sequence: u64,
        topic: []const u8,
        payload: []const u8,
    };

    /// Read durable outbox events (replay is idempotent).
    pub fn readOutbox(self: *Client, consumer: []const u8, since: ?u64, limit: u32) ![]OutboxEvent {
        const a = self.arena_state.allocator();
        var enc = protocol.Encoder.init();
        try enc.bytes(a, consumer);
        try enc.u64v(a, since orelse 0);
        try enc.u32v(a, limit);
        const body = try self.request(.read_outbox, enc.buf.items);
        var dec = protocol.Decoder.init(body);
        const count = try dec.u32v();
        const out = try a.alloc(OutboxEvent, count);
        for (out) |*e| {
            e.position = try dec.u64v();
            e.commit_sequence = try dec.u64v();
            e.topic = try a.dupe(u8, try dec.bytes());
            e.payload = try a.dupe(u8, try dec.bytes());
        }
        return out;
    }

    pub fn ackOutbox(self: *Client, consumer: []const u8, position: u64) !void {
        const a = self.arena_state.allocator();
        var enc = protocol.Encoder.init();
        try enc.bytes(a, consumer);
        try enc.u64v(a, position);
        _ = try self.request(.ack_outbox, enc.buf.items);
    }

    pub fn begin(self: *Client, mode: transaction_mod.Mode) !RemoteTxn {
        const a = self.arena_state.allocator();
        var enc = protocol.Encoder.init();
        try enc.u8v(a, if (mode == .read_write) 1 else 0);
        const body = try self.request(.begin_transaction, enc.buf.items);
        var dec = protocol.Decoder.init(body);
        const txn_id = try dec.u64v();
        const snapshot_seq = try dec.u64v();
        return .{ .client = self, .txn_id = txn_id, .snapshot_seq = snapshot_seq, .mode = mode };
    }

    /// Durable outcome lookup (INV-13: a lost response is not proof of
    /// rollback).
    pub const ClassInfo = struct { class_id: u64, layout_version: u32, parent_class_id: u64 };
    pub const DynPropInfo = struct { class_id: u64, property_id: u32, name: []const u8, kind: u8, optional: bool };
    /// Registered method descriptor (protocol v7, spec "Server execution").
    /// `descriptor_hash` (protocol v8) is the server-computed pin over
    /// every descriptor field; hold it from discovery and compare later —
    /// a mismatch means the descriptor CHANGED under the stable id.
    pub const MethodInfo = struct {
        method_id: u32,
        transaction_mode: server_mod.TransactionMode,
        max_input_bytes: u32,
        input_schema: []const u8,
        output_schema: []const u8,
        authorisation_policy: []const u8,
        descriptor_hash: u64,
        /// Protocol v14 (spec "Resource controls"): server-execution
        /// time and response-size limits — a client can budget its own
        /// timeout and buffer from discovery alone.
        max_duration_ms: u64,
        max_output_bytes: u32,
    };
    pub const SchemaInfo = struct { classes: []ClassInfo, dynamic: []DynPropInfo, methods: []MethodInfo };

    /// Server diagnostic snapshot (protocol v9 `get_status`; spec
    /// "Diagnostics — Inspection API" remainder). Field meanings mirror
    /// `Database.Inspection`; the conflict histogram is indexed by
    /// `ConflictKind` declaration order (the count arrives on the wire
    /// so an older client can skip extra buckets).
    pub const StatusInfo = struct {
        snapshot_seq_current: u64,
        txns_begun: u64,
        txns_completed: u64,
        txns_discarded: u64,
        commits: u64,
        conflicts: []u64,
        commit_latency_ema_ns: u64,
        commit_latency_samples: u64,
        object_reads: u64,
        collection_reads: u64,
        notification_backlog: u64,
        notification_subscribers: u32,
        notification_ever_overflowed: bool,
        wal_log_pages: u64,
        wal_checkpointed_pages: u64,
        freelist_pages: u64,
        migration_shadow_rows: u64,
    };

    /// Fetch the authority's diagnostic snapshot (protocol v9). Arena-
    /// owned; valid until the next client-arena reset.
    pub fn getStatus(self: *Client) !StatusInfo {
        const a = self.arena_state.allocator();
        const body = try self.request(.get_status, &.{});
        var dec = protocol.Decoder.init(body);
        var s: StatusInfo = undefined;
        s.snapshot_seq_current = try dec.u64v();
        s.txns_begun = try dec.u64v();
        s.txns_completed = try dec.u64v();
        s.txns_discarded = try dec.u64v();
        s.commits = try dec.u64v();
        const nkinds = try dec.u32v();
        // Bounded: the count is the SERVER's ConflictKind arity; a
        // hostile/garbled count must not drive a huge allocation.
        if (nkinds > 256) return error.ProtocolMismatch;
        const conflicts = try a.alloc(u64, nkinds);
        for (conflicts) |*n| n.* = try dec.u64v();
        s.conflicts = conflicts;
        s.commit_latency_ema_ns = try dec.u64v();
        s.commit_latency_samples = try dec.u64v();
        s.object_reads = try dec.u64v();
        s.collection_reads = try dec.u64v();
        s.notification_backlog = try dec.u64v();
        s.notification_subscribers = try dec.u32v();
        s.notification_ever_overflowed = (try dec.u8v()) != 0;
        s.wal_log_pages = try dec.u64v();
        s.wal_checkpointed_pages = try dec.u64v();
        s.freelist_pages = try dec.u64v();
        s.migration_shadow_rows = try dec.u64v();
        return s;
    }

    /// Full schema metadata over the wire (protocol v5): registered
    /// classes (layout version + parent) and every dynamic-property
    /// descriptor — remote clients discover property ids and kinds
    /// instead of hardcoding `auto_id.hash32` values on both sides.
    /// Values are arena-owned (live until the next cache refresh).
    pub fn getSchema(self: *Client) !SchemaInfo {
        const body = try self.request(.get_metadata, &.{});
        var dec = protocol.Decoder.init(body);
        _ = try dec.id16(); // database_id
        _ = try dec.u64v(); // incarnation
        _ = try dec.u64v(); // commit_seq
        _ = try dec.u64v(); // schema_epoch
        _ = try dec.u64v(); // objects
        const a = self.arena_state.allocator();
        const ncls = try dec.u32v();
        if (ncls > 65536) return error.CorruptionDetected;
        const classes = try a.alloc(ClassInfo, ncls);
        for (classes) |*c| {
            c.class_id = try dec.u64v();
            c.layout_version = try dec.u32v();
            c.parent_class_id = try dec.u64v();
        }
        const ndyn = try dec.u32v();
        if (ndyn > 65536) return error.CorruptionDetected;
        const dyn = try a.alloc(DynPropInfo, ndyn);
        for (dyn) |*d| {
            d.class_id = try dec.u64v();
            d.property_id = try dec.u32v();
            d.name = try a.dupe(u8, try dec.bytes());
            d.kind = try dec.u8v();
            d.optional = (try dec.u8v()) != 0;
        }
        // Protocol v7: registered method descriptors.
        const nmeth = try dec.u32v();
        if (nmeth > 65536) return error.CorruptionDetected;
        const methods = try a.alloc(MethodInfo, nmeth);
        for (methods) |*m| {
            m.method_id = try dec.u32v();
            const mode_raw = try dec.u8v();
            if (mode_raw > 1) return error.ProtocolMismatch;
            m.transaction_mode = @fromBackingInt(mode_raw);
            m.max_input_bytes = try dec.u32v();
            m.input_schema = try a.dupe(u8, try dec.bytes());
            m.output_schema = try a.dupe(u8, try dec.bytes());
            m.authorisation_policy = try a.dupe(u8, try dec.bytes());
            // Protocol v8: the descriptor pin.
            m.descriptor_hash = try dec.u64v();
            // Protocol v14: execution-time and response-size limits.
            m.max_duration_ms = try dec.u64v();
            m.max_output_bytes = try dec.u32v();
        }
        return .{ .classes = classes, .dynamic = dyn, .methods = methods };
    }

    pub fn lookupOutcome(self: *Client, client_id: [16]u8, request_id: [16]u8) !?u64 {
        const a = self.arena_state.allocator();
        var enc = protocol.Encoder.init();
        try enc.id16(a, client_id);
        try enc.id16(a, request_id);
        const body = try self.request(.get_commit_outcome, enc.buf.items);
        var dec = protocol.Decoder.init(body);
        const present = try dec.u8v();
        if (present == 0) return null;
        return try dec.u64v();
    }

    /// Replay the ordered change stream and revalidate the cache
    /// (see client_changes.zig).
    pub fn refreshChanges(self: *Client) !void {
        return changes_mod.refreshChanges(self);
    }

    /// Raw replay WITHOUT cache bookkeeping (protocol v13 consumer face):
    /// ordered batches after `since`, arenas owned. Distinct from
    /// `refreshChanges` (which also prunes the cache) and `pollChanges`
    /// (which blocks server-side): this is the explicit read.
    pub fn getChanges(self: *Client, since: u64) !ChangeBatchList {
        return changes_mod.getChanges(self, since);
    }

    /// Peek at the LOCAL cache without contacting the authority (spec
    /// "Explicitly stale reads": an optional non-transactional API MAY
    /// provide stale cached values). Returns null when this client holds
    /// no cached entry for the serial. The payload is arena-owned and
    /// valid until `client.close()` or a refresh of this entry; the
    /// `coherent` flag is the freshness metadata (a `true` value means
    /// the cache has been revalidated through the change stream as of
    /// `last_change_seq`, NOT that the object is current at read time).
    ///
    /// Named `peekCached` so it cannot be mistaken for an authoritative
    /// read: the result MUST NOT feed writes or integrity decisions —
    /// every write path stages against an edition obtained through
    /// `RemoteTxn.read` (server-validated), and nothing here participates
    /// in validation. There is deliberately no write-side consumer.
    pub const Peeked = struct {
        serial: u64,
        /// Cache entry edition (the edition as of when this client last
        /// read the object, not the authority's current edition).
        edition: u64,
        /// Arena-owned payload bytes (owned by the client arena).
        payload: []const u8,
    };

    pub fn peekCached(self: *Client, serial: u64) ?Peeked {
        const entry = self.cache.get(serial) orelse return null;
        return .{ .serial = serial, .edition = entry.edition, .payload = entry.payload };
    }

    /// Whether the local cache is currently trusted (the change stream
    /// has been replayed/subscribed to `last_change_seq` with no gap).
    /// Freshness metadata for `peekCached` consumers.
    pub fn isCoherent(self: *Client) bool {
        return self.coherent;
    }

    // ---- Cache policy hints (spec "Advanced cache policies", P3 MAY) ----
    //
    // Stable is an EVICTION-PRIORITY hint only: it never exempts an entry
    // from invalidation (change batches, own-commit prune, gap drops all
    // remove stable entries exactly like any other), and correctness
    // MUST NOT depend on the assumption that stable objects never change.
    // Volatile entries are the first victims of capacity eviction. The
    // whole mechanism is advisory: an evicted entry simply becomes a
    // future cache MISS whose read revalidates against the server —
    // INV-07/08 are untouched by eviction.

    /// Set the hint applied to entries cached by subsequent `read`/
    /// `readBatch` calls. `.hot` = evict first under capacity
    /// pressure; `.pinned` = evict last; `.normal` = default order. Re-caching
    /// an existing entry keeps its original hint.
    pub fn setCacheHint(self: *Client, hint: CacheHint) void {
        self.read_hint = hint;
    }

    /// Bound the cache at `max_entries` and evict immediately down to it
    /// (LRU-within-priority). `0` restores the historical unbounded cache.
    pub fn setCacheLimit(self: *Client, max_entries: usize) void {
        self.cache_limit = max_entries;
        if (max_entries == 0) return;
        while (self.cache.count() > max_entries) {
            self.evictOne(no_such_serial) catch break;
        }
    }

    /// Cache entry count (inspection convenience).
    pub fn cacheCount(self: *Client) usize {
        return self.cache.count();
    }

    /// Sentinel that matches no real serial (used to make eviction pick
    /// from ALL entries when no insert is pending).
    const no_such_serial: u64 = std.math.maxInt(u64);

    /// Establish this session's change subscription; returns the starting
    /// sequence (the current committed sequence).
    pub fn subscribeChanges(self: *Client) !u64 {
        return changes_mod.subscribeChanges(self);
    }

    /// Long-poll the ordered change stream until new batches arrive or the
    /// timeout elapses; prunes the client cache from the delivered batches.
    pub fn pollChanges(self: *Client, timeout_ms: u32) !ChangeBatchList {
        return changes_mod.pollChanges(self, timeout_ms);
    }

    // ---- Best-effort notifications (protocol v19; spec "Subscription
    // targets") ---- Wake-up hints over the wire; a DIFFERENT mechanism
    // from the durable change stream above.

    pub const WireNotification = notifs_mod.WireNotification;
    pub const WireNotificationList = notifs_mod.WireNotificationList;

    /// Subscribe this connection to the notification facility with
    /// `target` (`.all`/`.object`/`.class`/`.collection`/`.topic`).
    /// Re-subscribing replaces the target; closing the client
    /// unsubscribes (the server tears the subscription down with the
    /// connection).
    pub fn subscribeNotifications(self: *Client, target: @import("../events/notifications.zig").Subscription) !void {
        return notifs_mod.subscribeNotifications(self, target);
    }

    /// Long-poll this connection's staged notifications (ms). Returns the
    /// delivered batch; `.resync` marks an overflow indication — the
    /// consumer must resynchronise. Duplicates are permitted by contract.
    pub fn pollNotifications(self: *Client, timeout_ms: u32) !WireNotificationList {
        return notifs_mod.pollNotifications(self, timeout_ms);
    }

    pub const ChangeBatchList = changes_mod.ChangeBatchList;
};
