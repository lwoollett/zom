//! Storage schema: fresh-create DDL, idempotent recovery DDL, the meta
//! table helpers, and in-place dev-database upgrades (spec.md "Storage
//! model"). Every new table MUST be added to BOTH DDL sites in
//! `initOrRecover` (fresh-create block and idempotent recovery block).

const std = @import("std");
const ids = @import("../model/ids.zig");
const sqlite = @import("../storage/sqlite.zig");
const Database = @import("database.zig").Database;
const Error = @import("database.zig").Error;
const format_version = @import("database.zig").format_version;

pub fn initOrRecover(db: *Database) Error!void {
    const is_fresh = try metaTableMissing(db);
    if (is_fresh) {
        var db_id: ids.DatabaseId = undefined;
        fillRandomBytes(&db_id);
        try db.writer.exec(
            \\BEGIN IMMEDIATE;
            \\CREATE TABLE meta(
            \\  key TEXT PRIMARY KEY,
            \\  value BLOB NOT NULL
            \\) WITHOUT ROWID;
            \\CREATE TABLE objects(
            \\  serial INTEGER PRIMARY KEY,
            \\  class_id INTEGER NOT NULL,
            \\  layout_version INTEGER NOT NULL,
            \\  edition INTEGER NOT NULL,
            \\  flags INTEGER NOT NULL DEFAULT 0,
            \\  payload BLOB NOT NULL
            \\);
            \\CREATE INDEX objects_by_class ON objects(class_id);
            \\CREATE TABLE commit_outcomes(
            \\  client_id BLOB NOT NULL,
            \\  request_id BLOB NOT NULL,
            \\  request_digest BLOB NOT NULL,
            \\  commit_sequence INTEGER NOT NULL,
            \\  result BLOB NOT NULL,
            \\  request_seq INTEGER NOT NULL DEFAULT 0,
            \\  PRIMARY KEY (client_id, request_id)
            \\) WITHOUT ROWID;
            \\CREATE TABLE collections(
            \\  serial INTEGER PRIMARY KEY,
            \\  element_class_id INTEGER NOT NULL,
            \\  key_kind INTEGER NOT NULL,
            \\  unique_keys INTEGER NOT NULL,
            \\  revision INTEGER NOT NULL
            \\);
            \\CREATE TABLE collection_entries(
            \\  collection_serial INTEGER NOT NULL,
            \\  key BLOB NOT NULL,
            \\  member_serial INTEGER NOT NULL,
            \\  PRIMARY KEY (collection_serial, key, member_serial)
            \\) WITHOUT ROWID;
            \\CREATE TABLE collection_membership(
            \\  member_serial INTEGER NOT NULL,
            \\  collection_serial INTEGER NOT NULL,
            \\  PRIMARY KEY (member_serial, collection_serial)
            \\) WITHOUT ROWID;
            \\CREATE TABLE roots(
            \\  name TEXT PRIMARY KEY,
            \\  member_serial INTEGER NOT NULL,
            \\  class_id INTEGER NOT NULL
            \\) WITHOUT ROWID;
            \\CREATE TABLE client_watermarks(
            \\  client_id BLOB PRIMARY KEY,
            \\  collected_request_seq INTEGER NOT NULL
            \\) WITHOUT ROWID;
            \\CREATE TABLE reference_edges(
            \\  from_serial INTEGER NOT NULL,
            \\  property_id INTEGER NOT NULL,
            \\  to_serial INTEGER NOT NULL,
            \\  relationship_id INTEGER NOT NULL DEFAULT 0,
            \\  PRIMARY KEY (from_serial, property_id, to_serial)
            \\) WITHOUT ROWID;
            \\CREATE INDEX reference_edges_by_target ON reference_edges(to_serial, relationship_id);
            \\CREATE TABLE ref_edge_versions(
            \\  serial INTEGER PRIMARY KEY,
            \\  version INTEGER NOT NULL
            \\);
            \\CREATE TABLE class_instance_versions(
            \\  class_id INTEGER PRIMARY KEY,
            \\  version INTEGER NOT NULL
            \\);
            \\CREATE TABLE migration_shadow(
            \\  serial INTEGER PRIMARY KEY,
            \\  payload BLOB NOT NULL,
            \\  layout_version INTEGER NOT NULL,
            \\  source_edition INTEGER NOT NULL
            \\);
            \\CREATE TABLE outbox(
            \\  position INTEGER PRIMARY KEY,
            \\  commit_sequence INTEGER NOT NULL,
            \\  topic TEXT NOT NULL,
            \\  payload BLOB NOT NULL
            \\);
            \\CREATE TABLE outbox_consumers(
            \\  name TEXT PRIMARY KEY,
            \\  acked_position INTEGER NOT NULL
            \\);
            \\CREATE TABLE member_key_index(
            \\  relationship_id INTEGER NOT NULL,
            \\  owner_serial INTEGER NOT NULL,
            \\  key BLOB NOT NULL,
            \\  member_serial INTEGER NOT NULL,
            \\  PRIMARY KEY (relationship_id, owner_serial, key, member_serial)
            \\) WITHOUT ROWID;
            \\CREATE INDEX member_key_index_by_member ON member_key_index(member_serial);
            \\CREATE TABLE change_batches(
            \\  sequence INTEGER PRIMARY KEY,
            \\  incarnation INTEGER NOT NULL,
            \\  schema_epoch INTEGER NOT NULL,
            \\  changed_serials BLOB NOT NULL,
            \\  deleted_serials BLOB NOT NULL,
            \\  changed_collections BLOB NOT NULL,
            \\  roots_changed INTEGER NOT NULL
            \\);
            \\CREATE TABLE auto_id_counters(
            \\  class_id INTEGER NOT NULL,
            \\  property_id INTEGER NOT NULL,
            \\  owner_serial INTEGER NOT NULL,
            \\  reserved_upto INTEGER NOT NULL,
            \\  PRIMARY KEY (class_id, property_id, owner_serial)
            \\) WITHOUT ROWID;
        );
        errdefer db.writer.exec("ROLLBACK;") catch {};

        try putMetaRaw(db, "database_id", &db_id);
        const fv_bytes = le64(format_version);
        try putMetaRaw(db, "format_version", &fv_bytes);
        const zero_bytes = le64(0);
        try putMetaRaw(db, "commit_seq", &zero_bytes);
        try putMetaRaw(db, "serial_hwm", &zero_bytes);
        const one_bytes = le64(1);
        try putMetaRaw(db, "incarnation", &one_bytes);
        const root_rev_zero = le64(0);
        try putMetaRaw(db, "root_revision", &root_rev_zero);
        try db.writer.exec("COMMIT;");

        db.db_id = db_id;
        db.commit_seq = 0;
        db.incarnation = 1;
        db.serial_next = 1;
        db.serial_reserved_upto = 0;
        return;
    }

    // Recovery: verify format, load identity, bump incarnation.
    const fv = try metaFixed(db, "format_version", 8) orelse return error.FormatVersionMismatch;
    if (std.mem.readInt(u64, &fv, .little) != format_version) {
        return error.FormatVersionMismatch;
    }
    db.db_id = try metaFixed(db, "database_id", 16) orelse return error.FormatVersionMismatch;

    db.commit_seq = try metaU64(db, "commit_seq") orelse 0;
    const hwm = try metaU64(db, "serial_hwm") orelse 0;
    const incarnation = try metaU64(db, "incarnation") orelse 0;

    try db.writer.exec("BEGIN IMMEDIATE;");
    errdefer db.writer.exec("ROLLBACK;") catch {};
    const next_incarnation = le64(incarnation + 1);
    try putMetaRaw(db, "incarnation", &next_incarnation);
    try db.writer.exec("COMMIT;");
    db.incarnation = incarnation + 1;

    db.serial_next = hwm + 1;
    db.serial_reserved_upto = hwm;

    // Derived P0 structures (collections, roots): created idempotently
    // so older dev databases upgrade in place.
    try db.writer.exec(
        \\CREATE TABLE IF NOT EXISTS collections(
        \\  serial INTEGER PRIMARY KEY,
        \\  element_class_id INTEGER NOT NULL,
        \\  key_kind INTEGER NOT NULL,
        \\  unique_keys INTEGER NOT NULL,
        \\  revision INTEGER NOT NULL
        \\);
        \\CREATE TABLE IF NOT EXISTS collection_entries(
        \\  collection_serial INTEGER NOT NULL,
        \\  key BLOB NOT NULL,
        \\  member_serial INTEGER NOT NULL,
        \\  PRIMARY KEY (collection_serial, key, member_serial)
        \\) WITHOUT ROWID;
        \\CREATE TABLE IF NOT EXISTS collection_membership(
        \\  member_serial INTEGER NOT NULL,
        \\  collection_serial INTEGER NOT NULL,
        \\  PRIMARY KEY (member_serial, collection_serial)
        \\) WITHOUT ROWID;
        \\CREATE TABLE IF NOT EXISTS roots(
        \\  name TEXT PRIMARY KEY,
        \\  member_serial INTEGER NOT NULL,
        \\  class_id INTEGER NOT NULL
        \\) WITHOUT ROWID;
        \\CREATE TABLE IF NOT EXISTS client_watermarks(
        \\  client_id BLOB PRIMARY KEY,
        \\  collected_request_seq INTEGER NOT NULL
        \\) WITHOUT ROWID;
        \\CREATE TABLE IF NOT EXISTS reference_edges(
        \\  from_serial INTEGER NOT NULL,
        \\  property_id INTEGER NOT NULL,
        \\  to_serial INTEGER NOT NULL,
        \\  relationship_id INTEGER NOT NULL DEFAULT 0,
        \\  PRIMARY KEY (from_serial, property_id, to_serial)
        \\) WITHOUT ROWID;
        \\CREATE INDEX IF NOT EXISTS reference_edges_by_target ON reference_edges(to_serial, relationship_id);
        \\CREATE TABLE IF NOT EXISTS ref_edge_versions(
        \\  serial INTEGER PRIMARY KEY,
        \\  version INTEGER NOT NULL
        \\);
        \\CREATE TABLE IF NOT EXISTS class_instance_versions(
        \\  class_id INTEGER PRIMARY KEY,
        \\  version INTEGER NOT NULL
        \\);
        \\CREATE TABLE IF NOT EXISTS migration_shadow(
        \\  serial INTEGER PRIMARY KEY,
        \\  payload BLOB NOT NULL,
        \\  layout_version INTEGER NOT NULL,
        \\  source_edition INTEGER NOT NULL
        \\);
        \\CREATE TABLE IF NOT EXISTS outbox(
        \\  position INTEGER PRIMARY KEY,
        \\  commit_sequence INTEGER NOT NULL,
        \\  topic TEXT NOT NULL,
        \\  payload BLOB NOT NULL
        \\);
        \\CREATE TABLE IF NOT EXISTS outbox_consumers(
        \\  name TEXT PRIMARY KEY,
        \\  acked_position INTEGER NOT NULL
        \\);
        \\CREATE TABLE IF NOT EXISTS member_key_index(
        \\  relationship_id INTEGER NOT NULL,
        \\  owner_serial INTEGER NOT NULL,
        \\  key BLOB NOT NULL,
        \\  member_serial INTEGER NOT NULL,
        \\  PRIMARY KEY (relationship_id, owner_serial, key, member_serial)
        \\) WITHOUT ROWID;
        \\CREATE INDEX IF NOT EXISTS member_key_index_by_member ON member_key_index(member_serial);
        \\CREATE TABLE IF NOT EXISTS change_batches(
        \\  sequence INTEGER PRIMARY KEY,
        \\  incarnation INTEGER NOT NULL,
        \\  schema_epoch INTEGER NOT NULL,
        \\  changed_serials BLOB NOT NULL,
        \\  deleted_serials BLOB NOT NULL,
        \\  changed_collections BLOB NOT NULL,
        \\  roots_changed INTEGER NOT NULL
        \\);
        \\CREATE TABLE IF NOT EXISTS auto_id_counters(
        \\  class_id INTEGER NOT NULL,
        \\  property_id INTEGER NOT NULL,
        \\  owner_serial INTEGER NOT NULL,
        \\  reserved_upto INTEGER NOT NULL,
        \\  PRIMARY KEY (class_id, property_id, owner_serial)
        \\) WITHOUT ROWID;
    );
    try migrateOutcomesRequestSeq(db);
    if (try metaU64(db, "root_revision") == null) {
        const root_rev_zero = le64(0);
        try putMetaRaw(db, "root_revision", &root_rev_zero);
    }
}

pub fn metaTableMissing(db: *Database) Error!bool {
    var stmt = try db.writer.prepare(
        "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='meta';",
    );
    defer stmt.finalize();
    const step = try stmt.step();
    std.debug.assert(step == .row);
    return stmt.columnInt(0) == 0;
}

pub fn putMetaRaw(db: *Database, key: []const u8, value: []const u8) Error!void {
    const sql = try std.fmt.allocPrintSentinel(db.allocator, "INSERT OR REPLACE INTO meta(key, value) VALUES('{s}', ?);", .{key}, 0);
    defer db.allocator.free(sql);

    var stmt = try db.writer.prepare(sql);
    defer stmt.finalize();
    try stmt.bindBlob(1, value);
    const step = try stmt.step();
    std.debug.assert(step == .done);
}

pub fn metaU64(db: *Database, key: []const u8) Error!?u64 {
    var stmt = try db.writer.prepare("SELECT value FROM meta WHERE key = ?;");
    defer stmt.finalize();
    try stmt.bindText(1, key);
    if (try stmt.step() != .row) return null;
    const blob = stmt.columnBlob(0);
    if (blob.len != 8) return error.FormatVersionMismatch;
    // Column slices are valid until the next step/reset/finalize;
    // consumed immediately here.
    return std.mem.readInt(u64, blob[0..8], .little);
}

pub fn metaFixed(db: *Database, key: []const u8, comptime n: usize) Error!?[n]u8 {
    var stmt = try db.writer.prepare("SELECT value FROM meta WHERE key = ?;");
    defer stmt.finalize();
    try stmt.bindText(1, key);
    if (try stmt.step() != .row) return null;
    const blob = stmt.columnBlob(0);
    if (blob.len != n) return error.FormatVersionMismatch;
    var out: [n]u8 = undefined;
    @memcpy(&out, blob);
    return out;
}

/// Add `request_seq` to commit_outcomes for databases created before
/// outcome collection existed (dev databases upgrade in place).
pub fn migrateOutcomesRequestSeq(db: *Database) Error!void {
    var check = try db.writer.prepare(
        "SELECT count(*) FROM pragma_table_info('commit_outcomes') WHERE name = 'request_seq';",
    );
    defer check.finalize();
    const step = try check.step();
    std.debug.assert(step == .row);
    if (check.columnInt(0) != 0) return;
    try db.writer.exec("ALTER TABLE commit_outcomes ADD COLUMN request_seq INTEGER NOT NULL DEFAULT 0;");
    db.event_log.logPlain("schema_migrate_outcomes_request_seq");
}

pub fn le64(v: u64) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    return b;
}

/// Fill `buf` with OS entropy without dragging the `Io` interface into the
/// public API (spec deployment targets are Linux; development is macOS).
extern fn arc4random_buf(buf: *anyopaque, n: usize) void;
extern fn getrandom(buf: *anyopaque, n: usize, flags: c_uint) isize;

pub fn fillRandomBytes(buf: []u8) void {
    switch (@import("builtin").os.tag) {
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => {
            arc4random_buf(buf.ptr, buf.len);
        },
        else => {
            var done: usize = 0;
            while (done < buf.len) {
                const n = getrandom(buf.ptr + done, buf.len - done, 0);
                if (n < 0) @panic("zom: getrandom failed");
                done += @intCast(n);
            }
        },
    }
}

extern fn arc4random_uniform(upper: u32) u32;

/// Unbiased uniform draw from `[0, n)` — the bounded-integer companion to
/// `fillRandomBytes` (shuffles, dice, sampling). `n` MUST be > 0.
pub fn randomBelow(n: u32) u32 {
    std.debug.assert(n > 0);
    return switch (@import("builtin").os.tag) {
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => arc4random_uniform(n),
        // Rejection sampling over `fillRandomBytes`: reject the lowest
        // `2^32 mod n` values so the accepted range is an exact multiple
        // of `n` and `v % n` is unbiased (arc4random_uniform's method;
        // `maxInt % n + 1` is `2^32 mod n` in u32 arithmetic).
        else => blk: {
            const threshold: u32 = std.math.maxInt(u32) % n + 1;
            while (true) {
                var b: [4]u8 = undefined;
                fillRandomBytes(&b);
                const v = std.mem.readInt(u32, &b, .little);
                if (v >= threshold) break :blk v % n;
            }
        },
    };
}
