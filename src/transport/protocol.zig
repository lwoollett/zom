//! Wire protocol for remote object access (spec.md "Remote access and
//! execution — Protocol envelope").
//!
//! Binary, little-endian, length-prefixed frames; no native Zig memory
//! layout crosses the wire. Errors are stable numeric categories, separate
//! from diagnostic text; commit conflicts are VALUES (structured), never
//! masquerading as transport errors.

const std = @import("std");

/// v4: `create_collection` gains kind=2 (sequence) — owned-collection
/// properties (S4.1). Old servers silently route unknown kinds to the
/// dict branch, so the bump gates v4 clients away from v3 servers.
/// v5: `get_metadata` carries the registered schema (classes + dynamic
/// property descriptors) for wire-side schema discovery.
/// v6: every `read_objects` entry carries the stored class_id (0 for
/// absent entries), so wire clients can discriminate subclass instances
/// without decoding payloads; certificate entries carry it too because
/// the server reads the stored row either way.
/// v7: `get_metadata` also carries every REGISTERED METHOD descriptor
/// (spec "Server execution": method_id, transaction_mode,
/// resource_limits.max_input_bytes, input/output schema and
/// authorisation_policy labels) — wire clients discover the callable
/// surface instead of hardcoding ids.
/// v8: each method descriptor entry in `get_metadata` also carries a
/// `descriptor_hash` pin (deterministic over every descriptor field) so
/// a client that pinned a surface can DETECT a descriptor changed under
/// a stable method_id; `registerMethod` rejects duplicate ids outright.
/// v9: new `get_status` op — the server's diagnostic snapshot (spec
/// "Diagnostics — Inspection API" remainder: transaction/commit/conflict
/// counters, commit-latency estimate, access counts, notification
/// backlog, storage/checkpoint status, migration state). Read-only,
/// no transaction context.
/// v10: dynamic MEMBERSHIP ops cross the wire (spec "Dynamic
/// properties" — dict-typed attrs on descriptor-backed classes):
/// `dynamic_member_add`/`dynamic_member_remove` stage the ordered op
/// log, `dynamic_member_members` reads the FINAL member set. The
/// embedded faces (Transaction.dynamicMember*) already counted as a
/// mutation class, hashed in the digest, and bumped edge versions —
/// the wire ops are the same Transaction methods, so remote clients
/// inherit the guarantees instead of being locked out of dict attrs.
/// v11: `build_payload` — the wire face of `Transaction.buildRawPayload`.
/// Until now a remote client staging a descriptor-class create had to
/// hand-encode the canonical payload bytes (u32 LE pid, tag, length
/// prefix, value); the canonical encoder lived embedded-only. The wire
/// op takes (name, value) pairs, resolves names against the server's
/// registry (dynamic descriptors + relationship ref fields, kind
/// validation and blessed-scalar coercion identical to setDynamic), and
/// returns the canonical payload for `create_object`/`update_object`.
/// v12: `seq_append` + `seq_entries` — typed sequences become drivable
/// over the wire. Until now only the S4.4 IN-PLACE ops (set_at/swap,
/// v4) crossed: a remote client could not grow a sequence or read its
/// position order at all (the dungeon quest log had to live on the
/// durable outbox instead). seq_append stages through the SAME
/// Transaction.seqAppendRaw path the scm runner uses (member resolved
/// inside the transaction snapshot, overlay appends, edge-version bump
/// via collectionDelta), seq_entries reads the FINAL merged order
/// (committed + staged, read-your-writes) with the same coarse
/// revision dependency tx.seqCount records.
/// v13: the durable change batch carries `changed_extent_ids` (spec
/// "Distributed coherency — Change stream": a MUST field zom never
/// wrote). get_changes/poll_changes append one more serial list per
/// batch; the client prunes nothing from it (an extent change alone
/// does not invalidate cached PAYLOADS — editions still gate those)
/// but remote consumers can now see WHICH classes gained/lost members,
/// including subclass walks, without decoding payloads.
/// v14: registered method descriptors carry `max_duration_ms` and
/// `max_output_bytes` (spec "Resource controls" — server-execution
/// time and response size MUST-limits, now descriptor-tunable and
/// hash-pinned). Appended to the END of each descriptor entry so a
/// v13 client's fixed-order read of the first fields still lands.
/// v15: every request header carries `deadline_ms` (0 = none; wall-
/// clock milliseconds, spec "Remote access and execution — Deadlines
/// and cancellation"). The server checks it at dispatch entry — a
/// request that arrived already past its deadline is refused
/// `request_expired` without touching a transaction — and folds it
/// into the two places unbounded work could otherwise hide: the
/// `poll_changes` long-poll loop (the poll returns the empty batch as
/// soon as the deadline passes, whichever comes first) and the
/// `execute_method` cooperative-bail bracket (the body's
/// `durationBudgetMs()` also sees the wire deadline, so a budget-aware
/// body finishes inside BOTH budgets). Dispatch remains synchronous:
/// a request already executing cannot be interrupted mid-frame; the
/// deadline bounds the wait in the two blocking spots and the entry
/// gate refuses stale work up front. `Client.deadline_ms` (default 0)
/// stamps every outgoing request.
pub const protocol_version: u32 = 15;
pub const max_frame_len: u32 = 1 << 20;

pub const Op = enum(u16) {
    open_session = 1,
    close_session = 2,
    begin_transaction = 3,
    create_object = 4,
    update_object = 5,
    delete_object = 6,
    read_objects = 7,
    get_root = 8,
    set_root = 9,
    commit_transaction = 10,
    abort_transaction = 11,
    get_commit_outcome = 12,
    get_changes = 13,
    get_metadata = 14,
    execute_method = 15,
    create_collection = 16,
    delete_collection = 17,
    set_add = 18,
    set_remove = 19,
    set_contains = 20,
    set_members = 21,
    dict_put = 22,
    dict_remove = 23,
    dict_get = 24,
    dict_entries = 25,
    inverse_of = 26,
    mk_entries = 27,
    subscribe_changes = 28,
    poll_changes = 29,
    freeze_object = 30,
    thaw_object = 31,
    get_dynamic = 32,
    set_dynamic = 33,
    read_outbox = 34,
    ack_outbox = 35,
    allocate_ids = 36,
    all_instances = 37,
    /// S4.4 in-place sequence ops (protocol v4).
    seq_set_at = 38,
    seq_swap = 39,
    /// Durable outbox events + keyed member-dictionary seeks + schema
    /// metadata (protocol v5).
    emit_event = 40,
    mk_get = 41,
    mk_count = 42,
    /// Server diagnostic snapshot (protocol v9; spec "Diagnostics —
    /// Inspection API"). No transaction context; handled without one.
    get_status = 43,
    /// Dynamic membership ops (protocol v10; spec "Dynamic
    /// properties" — multi-member dict-typed attrs on
    /// descriptor-backed classes). Add/remove stage the ordered op
    /// log through Transaction.dynamicMember*; members reads the FINAL
    /// set (committed edges replayed with the staged op log).
    dynamic_member_add = 44,
    dynamic_member_remove = 45,
    dynamic_member_members = 46,
    /// Canonical payload construction from (name, value) pairs
    /// (protocol v11; wire face of Transaction.buildRawPayload).
    build_payload = 47,
    /// Sequence append + position-order read (protocol v12; wire face
    /// of Transaction.seqAppendRaw / seqMembersRaw). Until v12 only the
    /// S4.4 in-place ops (set_at/swap) crossed the wire — a remote
    /// client could not grow a sequence or read its order at all.
    seq_append = 48,
    seq_entries = 49,
};

/// Stable error categories (spec.md "Error model"). Values never change.
pub const ErrorCode = enum(u16) {
    ok = 0,
    not_found = 1,
    class_mismatch = 2,
    schema_mismatch = 3,
    transaction_closed = 4,
    write_to_read_only = 5,
    wrong_database = 6,
    duplicate_request_key = 7,
    request_expired = 8,
    injected_fault = 9,
    outcome_unknown = 10,
    resource_limit_exceeded = 11,
    transaction_expired = 12,
    invalid_reference = 13,
    delete_restricted = 14,
    cascade_limit_exceeded = 15,
    ownership_cycle = 16,
    lifetime_violation = 17,
    duplicate_key = 18,
    permission_denied = 19,
    protocol_mismatch = 20,
    corruption_detected = 21,
    storage_error = 22,
    out_of_memory = 23,
    not_connected = 24,
    immutable_violation = 25,
    auto_id_scope_required = 26,
    auto_id_immutable = 27,
    invalid_argument = 28,
};

/// Map an embedded-runtime error to its wire category.
pub fn codeFor(err: anyerror) ErrorCode {
    return switch (err) {
        error.NotFound => .not_found,
        error.ClassMismatch => .class_mismatch,
        error.InvalidArgument => .invalid_argument,
        error.SchemaMismatch => .schema_mismatch,
        error.TransactionClosed => .transaction_closed,
        error.WriteToReadOnly => .write_to_read_only,
        error.WrongDatabase => .wrong_database,
        error.DuplicateRequestKey => .duplicate_request_key,
        error.RequestExpired => .request_expired,
        error.InjectedFault => .injected_fault,
        error.OutcomeUnknown => .outcome_unknown,
        error.ResourceLimitExceeded => .resource_limit_exceeded,
        error.TransactionExpired => .transaction_expired,
        error.InvalidReference => .invalid_reference,
        error.DeleteRestricted => .delete_restricted,
        error.CascadeLimitExceeded => .cascade_limit_exceeded,
        error.OwnershipCycle => .ownership_cycle,
        error.LifetimeViolation => .lifetime_violation,
        error.AutoIdScopeRequired => .auto_id_scope_required,
        error.AutoIdImmutable => .auto_id_immutable,
        error.ImmutableViolation => .immutable_violation,
        error.DuplicateKey => .duplicate_key,
        error.CorruptionDetected => .corruption_detected,
        // Argument validation (oversized dict key at the Raw/wire faces —
        // the typed face enforces the same bound in encodeKeyBytes /
        // encodeMemberKey): NOT a storage error.
        error.KeyTooLong => .invalid_argument,
        error.StorageError => .storage_error,
        error.OutOfMemory => .out_of_memory,
        error.PermissionDenied => .permission_denied,
        error.ProtocolMismatch => .protocol_mismatch,
        error.Closed, error.ConnectFailed, error.AcceptFailed => .not_connected,
        else => .storage_error,
    };
}

/// Raise the embedded-runtime error corresponding to a wire category.
pub fn errorFor(code: ErrorCode) anyerror {
    return switch (code) {
        .ok => error.Unexpected,
        .not_found => error.NotFound,
        .class_mismatch => error.ClassMismatch,
        .invalid_argument => error.InvalidArgument,
        .schema_mismatch => error.SchemaMismatch,
        .transaction_closed => error.TransactionClosed,
        .write_to_read_only => error.WriteToReadOnly,
        .wrong_database => error.WrongDatabase,
        .duplicate_request_key => error.DuplicateRequestKey,
        .request_expired => error.RequestExpired,
        .injected_fault => error.InjectedFault,
        .outcome_unknown => error.OutcomeUnknown,
        .resource_limit_exceeded => error.ResourceLimitExceeded,
        .transaction_expired => error.TransactionExpired,
        .invalid_reference => error.InvalidReference,
        .delete_restricted => error.DeleteRestricted,
        .cascade_limit_exceeded => error.CascadeLimitExceeded,
        .ownership_cycle => error.OwnershipCycle,
        .lifetime_violation => error.LifetimeViolation,
        .auto_id_scope_required => error.AutoIdScopeRequired,
        .auto_id_immutable => error.AutoIdImmutable,
        .immutable_violation => error.ImmutableViolation,
        .duplicate_key => error.DuplicateKey,
        .permission_denied => error.PermissionDenied,
        .protocol_mismatch => error.ProtocolMismatch,
        .corruption_detected => error.CorruptionDetected,
        .storage_error => error.StorageError,
        .out_of_memory => error.OutOfMemory,
        .not_connected => error.Closed,
    };
}

/// `read_objects` reply entry (protocol v6). ONE shared layout: the server
/// encodes with `encodeReadEntry`, the client decodes with `decodeReadEntry`
/// — the field order (serial, kind, class_id, edition, payload) lives in
/// exactly one place so it cannot diverge again (the v6 field-order trap).
pub const ReadEntryKind = enum(u8) {
    /// Edition certificate: the client's cached copy is valid for this
    /// snapshot; no payload crosses the wire.
    certificate = 0,
    /// Authoritative value: full payload follows.
    value = 1,
    /// Absent in this snapshot (the client raises NotFound).
    absent = 2,
};

pub const ReadEntry = struct {
    serial: u64,
    kind: ReadEntryKind,
    /// Stored class id; 0 for absent entries (v6: subclass discrimination
    /// without decoding the payload).
    class_id: u64,
    edition: u64,
    /// VALUE entries only; certificate/absent entries encode an empty
    /// payload (the client fills from its cache for certificates).
    payload: []const u8,
};

pub fn encodeReadEntry(enc: *Encoder, alloc: std.mem.Allocator, e: ReadEntry) !void {
    try enc.u64v(alloc, e.serial);
    try enc.u8v(alloc, @backingInt(e.kind));
    try enc.u64v(alloc, e.class_id);
    try enc.u64v(alloc, e.edition);
    try enc.bytes(alloc, e.payload);
}

pub fn decodeReadEntry(dec: *Decoder) error{ProtocolMismatch}!ReadEntry {
    const serial = try dec.u64v();
    const kind_raw = try dec.u8v();
    const kind: ReadEntryKind = switch (kind_raw) {
        0 => .certificate,
        1 => .value,
        2 => .absent,
        else => return error.ProtocolMismatch,
    };
    return .{
        .serial = serial,
        .kind = kind,
        .class_id = try dec.u64v(),
        .edition = try dec.u64v(),
        .payload = try dec.bytes(),
    };
}

pub const ConflictKindCode = enum(u16) {
    edition_mismatch = 1,
    absence_violated = 2,
    concurrent_delete = 3,
    collection_conflict = 4,
    root_conflict = 5,
    duplicate_key = 6,
    reference_conflict = 7,
    entry_conflict = 8,
    instance_conflict = 9,
};

pub fn conflictCode(kind: anytype) ConflictKindCode {
    const name = @tagName(kind);
    const info = @typeInfo(ConflictKindCode).@"enum";
    inline for (info.field_names, info.field_values) |fname, fvalue| {
        if (std.mem.eql(u8, fname, name)) return @fromBackingInt(@intCast(fvalue));
    }
    return .edition_mismatch;
}

pub fn conflictKindFromCode(code: ConflictKindCode) @import("../transaction/transaction.zig").ConflictKind {
    return switch (code) {
        .edition_mismatch => .edition_mismatch,
        .absence_violated => .absence_violated,
        .concurrent_delete => .concurrent_delete,
        .collection_conflict => .collection_conflict,
        .root_conflict => .root_conflict,
        .duplicate_key => .duplicate_key,
        .reference_conflict => .reference_conflict,
        .entry_conflict => .entry_conflict,
        .instance_conflict => .instance_conflict,
    };
}

/// Growing encode buffer (arena- or caller-owned).
pub const Encoder = struct {
    buf: std.ArrayList(u8) = .empty,

    pub fn init() Encoder {
        return .{};
    }

    pub fn u8v(self: *Encoder, alloc: std.mem.Allocator, v: u8) !void {
        try self.buf.append(alloc, v);
    }

    pub fn u16v(self: *Encoder, alloc: std.mem.Allocator, v: u16) !void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .little);
        try self.buf.appendSlice(alloc, &b);
    }

    pub fn u32v(self: *Encoder, alloc: std.mem.Allocator, v: u32) !void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        try self.buf.appendSlice(alloc, &b);
    }

    pub fn u64v(self: *Encoder, alloc: std.mem.Allocator, v: u64) !void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .little);
        try self.buf.appendSlice(alloc, &b);
    }

    pub fn id16(self: *Encoder, alloc: std.mem.Allocator, v: [16]u8) !void {
        try self.buf.appendSlice(alloc, &v);
    }

    pub fn bytes(self: *Encoder, alloc: std.mem.Allocator, v: []const u8) !void {
        try self.u32v(alloc, @intCast(v.len));
        try self.buf.appendSlice(alloc, v);
    }

    /// Append a placeholder u32 slot and return its byte offset for a
    /// later `patchU32`. For count-prefixed responses whose count is only
    /// known after the entries have been encoded (read_objects).
    pub fn reserveU32(self: *Encoder, alloc: std.mem.Allocator) !usize {
        const off = self.buf.items.len;
        try self.buf.appendSlice(alloc, &[_]u8{ 0, 0, 0, 0 });
        return off;
    }

    /// Overwrite a `reserveU32` slot in place.
    pub fn patchU32(self: *Encoder, off: usize, v: u32) void {
        std.mem.writeInt(u32, self.buf.items[off..][0..4], v, .little);
    }
};

/// Bounded decode cursor over one frame body.
pub const Decoder = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn init(buf: []const u8) Decoder {
        return .{ .buf = buf };
    }

    pub fn atEnd(self: *const Decoder) bool {
        return self.pos >= self.buf.len;
    }

    fn take(self: *Decoder, n: usize) error{ProtocolMismatch}![]const u8 {
        if (self.pos + n > self.buf.len) return error.ProtocolMismatch;
        const s = self.buf[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }

    pub fn u8v(self: *Decoder) error{ProtocolMismatch}!u8 {
        const s = try self.take(1);
        return s[0];
    }

    pub fn u16v(self: *Decoder) error{ProtocolMismatch}!u16 {
        const s = try self.take(2);
        return std.mem.readInt(u16, s[0..2], .little);
    }

    pub fn u32v(self: *Decoder) error{ProtocolMismatch}!u32 {
        const s = try self.take(4);
        return std.mem.readInt(u32, s[0..4], .little);
    }

    pub fn u64v(self: *Decoder) error{ProtocolMismatch}!u64 {
        const s = try self.take(8);
        return std.mem.readInt(u64, s[0..8], .little);
    }

    pub fn id16(self: *Decoder) error{ProtocolMismatch}![16]u8 {
        var out: [16]u8 = undefined;
        @memcpy(&out, try self.take(16));
        return out;
    }

    /// Length-prefixed bytes; borrowed from the frame buffer.
    pub fn bytes(self: *Decoder) error{ProtocolMismatch}![]const u8 {
        const len = try self.u32v();
        if (len > max_frame_len) return error.ProtocolMismatch;
        return self.take(len);
    }
};

fn enumFromIntChecked(comptime E: type, value: u16) error{ProtocolMismatch}!E {
    const info = @typeInfo(E).@"enum";
    inline for (info.field_values) |v| {
        if (v == value) return @fromBackingInt(@intCast(value));
    }
    return error.ProtocolMismatch;
}

pub const RequestHeader = struct {
    database_id: [16]u8,
    incarnation: u64, // 0 = any
    session_id: [16]u8,
    request_id: u64,
    op: Op,
    /// Wall-clock deadline for this request, in milliseconds (same
    /// epoch as `wallClockMillis`); 0 = no deadline. Checked by the
    /// server at dispatch entry (spec "Deadlines and cancellation").
    deadline_ms: u64 = 0,
};

pub const ResponseHeader = struct {
    status: ErrorCode,
    request_id: u64,
};

pub fn encodeRequestHeader(
    enc: *Encoder,
    alloc: std.mem.Allocator,
    h: RequestHeader,
) !void {
    try enc.u32v(alloc, protocol_version);
    try enc.id16(alloc, h.database_id);
    try enc.u64v(alloc, h.incarnation);
    try enc.id16(alloc, h.session_id);
    try enc.u64v(alloc, h.request_id);
    try enc.u16v(alloc, @backingInt(h.op));
    try enc.u64v(alloc, h.deadline_ms);
}

pub fn decodeRequestHeader(dec: *Decoder) error{ProtocolMismatch}!struct { header: RequestHeader, version: u32 } {
    const version = try dec.u32v();
    if (version != protocol_version) return error.ProtocolMismatch;
    return .{ .header = .{
        .database_id = try dec.id16(),
        .incarnation = try dec.u64v(),
        .session_id = try dec.id16(),
        .request_id = try dec.u64v(),
        .op = try enumFromIntChecked(Op, try dec.u16v()),
        .deadline_ms = try dec.u64v(),
    }, .version = version };
}

pub fn encodeResponseHeader(
    enc: *Encoder,
    alloc: std.mem.Allocator,
    h: ResponseHeader,
) !void {
    try enc.u32v(alloc, protocol_version);
    try enc.u16v(alloc, @backingInt(h.status));
    try enc.u64v(alloc, h.request_id);
}

pub fn decodeResponseHeader(dec: *Decoder) error{ProtocolMismatch}!struct { header: ResponseHeader, version: u32 } {
    const version = try dec.u32v();
    if (version != protocol_version) return error.ProtocolMismatch;
    return .{ .header = .{
        .status = try enumFromIntChecked(ErrorCode, try dec.u16v()),
        .request_id = try dec.u64v(),
    }, .version = version };
}
