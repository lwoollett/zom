//! Deterministic comptime id derivation for the opt-in `auto_ids` mode
//! (spec.md "Metadata and schema registry", INV-12 relaxation).
//!
//! With `auto_ids = true` in a class's `zom` decl, omitted `class_id`,
//! `property_ids` entries, and relationship `.id`s are derived at comptime
//! from names: FNV-1a 64 over the bytes, finalized with splitmix64. The
//! finalizer diffuses FNV's weak high-bit structure so truncation to u32
//! (properties, relationships) is well mixed.
//!
//! This is deliberately NOT `std.hash`: a standard-library implementation
//! change across Zig releases would silently renumber existing databases.
//! The vectors below are pinned by golden tests — any change to this
//! function MUST fail them and is a schema break, not a refactor.
//!
//! Renames change derived ids. That is the documented trade of `auto_ids`
//! (INV-12 is relaxed opt-in): renaming a class or field is a schema
//! change — bump `layout_version`; unknown properties decode as default.

const std = @import("std");

/// FNV-1a 64 offset basis.
const offset_basis: u64 = 0xcbf29ce484222325;
/// FNV-1a 64 prime.
const prime: u64 = 0x100000001b3;

/// splitmix64 finalizer over an arbitrary u64.
fn mix64(x: u64) u64 {
    var z = x;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

/// Stable 64-bit id of a name (class ids). Pure function of the bytes.
/// The top bit is CLEARED: derived ids must fit the signed 64-bit
/// SQLite INTEGER every persisted u64 crosses (the same discipline as
/// serial allocation), so `hash64` yields storage-safe 63-bit ids;
/// registration-time `DuplicateClassId` remains the collision backstop.
pub fn hash64(bytes: []const u8) u64 {
    var h: u64 = offset_basis;
    for (bytes) |b| {
        h ^= b;
        h *%= prime;
    }
    return mix64(h) & 0x7fffffffffffffff;
}

/// Stable 32-bit id of a name (property and relationship ids): the low
/// 32 bits of `hash64`. Property ids are scoped per class; relationship
/// ids are global, so callers must include the source class name in the
/// input (see `registry.ownRelDescs`).
pub fn hash32(bytes: []const u8) u32 {
    return @truncate(hash64(bytes));
}

test "auto_id golden vectors pin the hash forever" {
    // ANY change here renumbers existing databases. If one of these
    // fails, the implementation changed — revert it, do not update the
    // vector (that is a migration, not a fix).
    const cases = .{
        .{ "", 0x752a15e9a9b5e89b },
        .{ "zom", 0x3f4794087bd2b21c },
        .{ "Widget", 0x5fcce7a67fa7bedf },
        .{ "name", 0x21b89e2ca994f3d2 },
        .{ "count", 0x6d7997a287cb9597 },
        .{ "special", 0x79cbf2d4a288c6e5 },
        .{ "House.painter", 0x191d12a69a4476dc },
        .{ "tests.auto_id_test.Widget", 0x0789964589d77fa5 },
        .{ "The quick brown fox jumps over the lazy dog", 0x1e8e6a079b167ea7 },
    };
    inline for (cases) |c| {
        try std.testing.expectEqual(c[1], hash64(c[0]));
    }
}

test "auto_id hash64 ids fit signed 64-bit storage (top bit clear)" {
    const cases = .{ "", "zom", "Widget", "House.painter", "x", "yy", "zzz" };
    inline for (cases) |s| {
        try std.testing.expect(hash64(s) <= std.math.maxInt(i64));
    }
}

test "auto_id hash32 is the low half of hash64" {
    const cases = .{ "", "zom", "Widget", "House.painter" };
    inline for (cases) |s| {
        const full = hash64(s);
        try std.testing.expectEqual(@as(u32, @truncate(full)), hash32(s));
    }
}
