//! Persistent collections: sets and dictionaries as first-class managed
//! objects (spec.md "Persistent collections").
//!
//! Semantics implemented here:
//!   - collections are managed objects with their own OIDs and a monotonic
//!     revision (their last modifying commit sequence);
//!   - transaction reads record a dependency on the collection revision;
//!     dictionary point reads additionally record fine-grained per-entry
//!     dependencies (spec P3) so concurrent single-entry changes conflict
//!     only when the touched entry changed;
//!   - writes stage overlay deltas; the committed effect is
//!     `snapshot ⊖ removes ⊕ adds`, independent of the order in which
//!     setters were called;
//!   - unique-key dictionaries validate uniqueness against the FINAL state,
//!     so key swaps inside one transaction succeed (T-15);
//!   - ordering is by canonical key bytes (memcmp), then member serial.

const std = @import("std");
const ids = @import("../model/ids.zig");

pub const KeyKind = enum(u8) {
    /// Unkeyed persistent sets (empty canonical key).
    set = 0,
    int_signed = 1,
    int_unsigned = 2,
    text = 3,
    /// Ordered persistent sequences: key = 8-byte big-endian position.
    sequence = 4,
};

pub const max_key_len: usize = 256;

pub fn KeyTypeFor(comptime K: type) KeyKind {
    if (K == i64) return .int_signed;
    if (K == u64) return .int_unsigned;
    if (K == []const u8) return .text;
    @compileError("unsupported dictionary key type " ++ @typeName(K) ++
        " (P0 supports i64, u64, and UTF-8 strings; floats are rejected by spec)");
}

/// Canonical order-preserving key encoding. Byte comparison of the
/// encoded key must match key comparison, so integers are stored
/// big-endian (most significant byte first).
///   i64: sign-flipped two's complement, big-endian (signed order)
///   u64: plain big-endian
///   str: raw bytes (shorter prefix sorts first)
pub fn encodeKey(comptime K: type, key: K, out: *[8]u8) []const u8 {
    return switch (comptime KeyTypeFor(K)) {
        .set, .sequence => @compileError("sets and sequences are position/internal keyed; encodeKey is for dictionary keys"),
        .int_signed => blk: {
            const v: i64 = key;
            const bits = @as(u64, @bitCast(v)) ^ (@as(u64, 1) << 63);
            std.mem.writeInt(u64, out, bits, .big);
            break :blk out[0..8];
        },
        .int_unsigned => blk: {
            std.mem.writeInt(u64, out, key, .big);
            break :blk out[0..8];
        },
        .text => key,
    };
}

pub fn keyKindSize(kind: KeyKind) ?usize {
    return switch (kind) {
        .int_signed, .int_unsigned => 8,
        .text => null,
    };
}

/// Decode a canonical fixed-width key back into K (for dictionary iterators).
pub fn decodeKey(comptime K: type, bytes: []const u8) !K {
    return switch (comptime KeyTypeFor(K)) {
        .set, .sequence => @compileError("sets and sequences are position/internal keyed; decodeKey is for dictionary keys"),
        .int_signed => blk: {
            if (bytes.len != 8) return error.CorruptionDetected;
            const bits = std.mem.readInt(u64, bytes[0..8], .big) ^ (@as(u64, 1) << 63);
            break :blk @as(i64, @bitCast(bits));
        },
        .int_unsigned => blk: {
            if (bytes.len != 8) return error.CorruptionDetected;
            break :blk std.mem.readInt(u64, bytes[0..8], .big);
        },
        .text => bytes,
    };
}

/// Typed handle to a persistent set of `T`.
pub fn SetRef(comptime T: type) type {
    return struct {
        oid: ids.Oid,

        pub const zom_element = T;
        pub const zom_collection = .set;
        const Self = @This();
        pub fn fromOid(oid: ids.Oid) Self {
            return .{ .oid = oid };
        }
    };
}

/// Typed handle to an ordered persistent sequence of `T`.
pub fn SeqRef(comptime T: type) type {
    return struct {
        oid: ids.Oid,

        pub const zom_element = T;
        pub const zom_collection = .sequence;
        const Self = @This();
        pub fn fromOid(oid: ids.Oid) Self {
            return .{ .oid = oid };
        }
    };
}

/// Typed handle to a persistent dictionary `K -> Ref(T)`.
pub fn DictRef(comptime T: type, comptime K: type) type {
    return struct {
        oid: ids.Oid,

        pub const zom_element = T;
        pub const zom_key = K;
        pub const zom_collection = .dict;
        const Self = @This();
        pub fn fromOid(oid: ids.Oid) Self {
            return .{ .oid = oid };
        }
    };
}

/// A staged insertion (payload bytes owned by the transaction arena).
pub const Entry = struct {
    key: []const u8,
    member: u64,
};

/// A staged removal. `member == null` removes every entry with `key`.
pub const KeyOp = struct {
    key: []const u8,
    member: ?u64,
};

/// One staged collection operation. The transaction keeps an ORDERED log;
/// applying it sequentially on top of the snapshot gives read-your-writes
/// overlay evaluation, commit application, and final-state uniqueness the
/// same sequential semantics ("final transaction state", spec.md
/// "Relationship propagation" — order-independent coalescing is NOT used
/// because add-then-remove must end absent even when the snapshot disagrees).
pub const DeltaOp = union(enum) {
    add: Entry,
    remove: KeyOp,
};

/// Transaction-local delta for one collection.
///
/// Two representations, by collection kind:
///  - SETS/DICTS keep the append-only `ops` log (small op counts;
///    keyed replay is cheap).
///  - SEQUENCES use the materialized `overlay` (the read-your-writes
///    entry list, real position keys, gap-preserving): in-place op
///    storms (Fisher–Yates) cost one list mutation each instead of an
///    O(entries × ops) replay + shift-rewrite per op, and commit
///    applies the final list in one REPLACE pass (zom_issues #1).
pub const CollectionDelta = struct {
    ops: std.ArrayList(DeltaOp) = .empty,
    base_revision: u64 = 0,
    /// True when the collection row is created in this same transaction.
    created_here: bool = false,
    /// Sequence overlays: `overlay_active` flips on the first staged
    /// sequence mutation; `overlay` then IS the authoritative
    /// read-your-writes state (sorted by key).
    overlay: std.ArrayListUnmanaged(Entry) = .empty,
    overlay_active: bool = false,

    pub fn isEmpty(self: *const CollectionDelta) bool {
        if (self.overlay_active) return false; // a cleared seq is a write
        return self.ops.items.len == 0;
    }
};

/// Metadata for a collection, read from `collections` or staged at creation.
pub const CollectionMeta = struct {
    element_class_id: u64,
    key_kind: KeyKind,
    unique_keys: bool,
    revision: u64,
};

pub fn entryLess(_: void, a: Entry, b: Entry) bool {
    const c = std.mem.order(u8, a.key, b.key);
    if (c != .eq) return c == .lt;
    return a.member < b.member;
}
