//! Storage schema: fresh-create DDL, idempotent recovery DDL, the meta
//! table helpers, and in-place dev-database upgrades (spec.md "Storage
//! model"). Both DDL variants are GENERATED from the single `schema_ddl`
//! list below — a new table is added there once and appears in both the
//! fresh-create block and the `IF NOT EXISTS` recovery block (entries
//! marked `fresh_only` are skipped on recovery because they predate the
//! upgrade path).

const std = @import("std");
const ids = @import("../model/ids.zig");
const sqlite = @import("../storage/sqlite.zig");
const Database = @import("database.zig").Database;
const Error = @import("database.zig").Error;
const format_version = @import("database.zig").format_version;
const entropy = @import("entropy.zig");

/// One CREATE statement of the storage schema. `body` is everything
/// after the object name: for tables the column list in parentheses
/// (attached directly, as in `meta(`), for indexes the ` ON ...` clause
/// (with its leading space).
const Ddl = struct {
    kind: enum { table, index },
    name: []const u8,
    body: []const u8,
    /// Statements that predate the idempotent recovery path (meta,
    /// objects, commit_outcomes, and the objects_by_class index): created
    /// only on fresh databases. Everything else is re-created with
    /// `IF NOT EXISTS` on reopen so older dev databases upgrade in place.
    fresh_only: bool = false,
};

/// Single source of truth for the storage schema — the fresh-create DDL
/// and the idempotent recovery DDL are both generated from this list
/// (spec.md "Storage model"). To add a table or index, append an entry
/// here; nothing else needs updating.
const schema_ddl = [_]Ddl{
    .{ .kind = .table, .name = "meta", .fresh_only = true, .body =
    \\(
    \\  key TEXT PRIMARY KEY,
    \\  value BLOB NOT NULL
    \\) WITHOUT ROWID
    },
    .{ .kind = .table, .name = "objects", .fresh_only = true, .body =
    \\(
    \\  serial INTEGER PRIMARY KEY,
    \\  class_id INTEGER NOT NULL,
    \\  layout_version INTEGER NOT NULL,
    \\  edition INTEGER NOT NULL,
    \\  flags INTEGER NOT NULL DEFAULT 0,
    \\  payload BLOB NOT NULL
    \\)
    },
    .{ .kind = .index, .name = "objects_by_class", .fresh_only = true, .body =
    \\ ON objects(class_id)
    },
    .{ .kind = .table, .name = "commit_outcomes", .fresh_only = true, .body =
    \\(
    \\  client_id BLOB NOT NULL,
    \\  request_id BLOB NOT NULL,
    \\  request_digest BLOB NOT NULL,
    \\  commit_sequence INTEGER NOT NULL,
    \\  result BLOB NOT NULL,
    \\  request_seq INTEGER NOT NULL DEFAULT 0,
    \\  PRIMARY KEY (client_id, request_id)
    \\) WITHOUT ROWID
    },
    .{ .kind = .table, .name = "collections", .body =
    \\(
    \\  serial INTEGER PRIMARY KEY,
    \\  element_class_id INTEGER NOT NULL,
    \\  key_kind INTEGER NOT NULL,
    \\  unique_keys INTEGER NOT NULL,
    \\  revision INTEGER NOT NULL,
    \\  owner_serial INTEGER NOT NULL DEFAULT 0,
    \\  owner_property_id INTEGER NOT NULL DEFAULT 0
    \\)
    },
    // NOTE fresh_only: on pre-S4.1 databases the owner columns don't
    // exist when recovery DDL runs — migrateCollectionsOwner adds both
    // the columns and this index after recovery.
    .{ .kind = .index, .name = "collections_owner", .fresh_only = true, .body =
    \\ ON collections(owner_serial)
    },
    .{ .kind = .table, .name = "collection_entries", .body =
    \\(
    \\  collection_serial INTEGER NOT NULL,
    \\  key BLOB NOT NULL,
    \\  member_serial INTEGER NOT NULL,
    \\  PRIMARY KEY (collection_serial, key, member_serial)
    \\) WITHOUT ROWID
    },
    .{ .kind = .table, .name = "collection_membership", .body =
    \\(
    \\  member_serial INTEGER NOT NULL,
    \\  collection_serial INTEGER NOT NULL,
    \\  PRIMARY KEY (member_serial, collection_serial)
    \\) WITHOUT ROWID
    },
    .{ .kind = .table, .name = "roots", .body =
    \\(
    \\  name TEXT PRIMARY KEY,
    \\  member_serial INTEGER NOT NULL,
    \\  class_id INTEGER NOT NULL
    \\) WITHOUT ROWID
    },
    .{ .kind = .table, .name = "client_watermarks", .body =
    \\(
    \\  client_id BLOB PRIMARY KEY,
    \\  collected_request_seq INTEGER NOT NULL
    \\) WITHOUT ROWID
    },
    .{ .kind = .table, .name = "reference_edges", .body =
    \\(
    \\  from_serial INTEGER NOT NULL,
    \\  property_id INTEGER NOT NULL,
    \\  to_serial INTEGER NOT NULL,
    \\  relationship_id INTEGER NOT NULL DEFAULT 0,
    \\  PRIMARY KEY (from_serial, property_id, to_serial)
    \\) WITHOUT ROWID
    },
    .{ .kind = .index, .name = "reference_edges_by_target", .body =
    \\ ON reference_edges(to_serial, relationship_id)
    },
    .{ .kind = .table, .name = "ref_edge_versions", .body =
    \\(
    \\  serial INTEGER PRIMARY KEY,
    \\  version INTEGER NOT NULL
    \\)
    },
    .{ .kind = .table, .name = "class_instance_versions", .body =
    \\(
    \\  class_id INTEGER PRIMARY KEY,
    \\  version INTEGER NOT NULL
    \\)
    },
    .{ .kind = .table, .name = "migration_shadow", .body =
    \\(
    \\  serial INTEGER PRIMARY KEY,
    \\  payload BLOB NOT NULL,
    \\  layout_version INTEGER NOT NULL,
    \\  source_edition INTEGER NOT NULL
    \\)
    },
    .{ .kind = .table, .name = "outbox", .body =
    \\(
    \\  position INTEGER PRIMARY KEY,
    \\  commit_sequence INTEGER NOT NULL,
    \\  topic TEXT NOT NULL,
    \\  payload BLOB NOT NULL
    \\)
    },
    .{ .kind = .table, .name = "outbox_consumers", .body =
    \\(
    \\  name TEXT PRIMARY KEY,
    \\  acked_position INTEGER NOT NULL
    \\)
    },
    .{ .kind = .table, .name = "member_key_index", .body =
    \\(
    \\  relationship_id INTEGER NOT NULL,
    \\  owner_serial INTEGER NOT NULL,
    \\  key BLOB NOT NULL,
    \\  member_serial INTEGER NOT NULL,
    \\  PRIMARY KEY (relationship_id, owner_serial, key, member_serial)
    \\) WITHOUT ROWID
    },
    .{ .kind = .index, .name = "member_key_index_by_member", .body =
    \\ ON member_key_index(member_serial)
    },
    .{ .kind = .table, .name = "change_batches", .body =
    \\(
    \\  sequence INTEGER PRIMARY KEY,
    \\  incarnation INTEGER NOT NULL,
    \\  schema_epoch INTEGER NOT NULL,
    \\  changed_serials BLOB NOT NULL,
    \\  deleted_serials BLOB NOT NULL,
    \\  changed_collections BLOB NOT NULL,
    \\  roots_changed INTEGER NOT NULL,
    \\  changed_extents BLOB NOT NULL DEFAULT x''
    \\)
    },
    .{ .kind = .table, .name = "auto_id_counters", .body =
    \\(
    \\  class_id INTEGER NOT NULL,
    \\  property_id INTEGER NOT NULL,
    \\  owner_serial INTEGER NOT NULL,
    \\  reserved_upto INTEGER NOT NULL,
    \\  PRIMARY KEY (class_id, property_id, owner_serial)
    \\) WITHOUT ROWID
    },
};

fn ddlText(comptime s: Ddl, comptime if_not_exists: bool) []const u8 {
    const kind: []const u8 = switch (s.kind) {
        .table => "TABLE",
        .index => "INDEX",
    };
    const ine: []const u8 = if (if_not_exists) " IF NOT EXISTS" else "";
    return "CREATE " ++ kind ++ ine ++ " " ++ s.name ++ s.body ++ ";\n";
}

fn ddlLen(comptime if_not_exists: bool) usize {
    comptime var len: usize = 0;
    inline for (schema_ddl) |s| {
        if (!if_not_exists or !s.fresh_only) len += ddlText(s, if_not_exists).len;
    }
    return len;
}

fn buildDdl(comptime if_not_exists: bool) [:0]const u8 {
    comptime {
        const len = ddlLen(if_not_exists);
        var buf: [len + 1]u8 = undefined;
        var i: usize = 0;
        for (schema_ddl) |s| {
            if (!if_not_exists or !s.fresh_only) {
                const text = ddlText(s, if_not_exists);
                @memcpy(buf[i..][0..text.len], text);
                i += text.len;
            }
        }
        buf[len] = 0;
        const out = buf;
        return out[0..len :0];
    }
}

/// All CREATE statements, for a fresh database.
const fresh_schema_sql = buildDdl(false);
/// The same statements (minus `fresh_only` entries) with `IF NOT EXISTS`,
/// for idempotent reopen/recovery.
const recovery_schema_sql = buildDdl(true);

pub fn initOrRecover(db: *Database) Error!void {
    const is_fresh = try metaTableMissing(db);
    if (is_fresh) {
        var db_id: ids.DatabaseId = undefined;
        entropy.fillRandomBytes(&db_id);
        try db.writer.exec("BEGIN IMMEDIATE;");
        errdefer db.writer.exec("ROLLBACK;") catch {};
        try db.writer.exec(fresh_schema_sql);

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
    // Restart after a migration (offline OR activate from another
    // process): the epoch must be reloaded, or every write commit on
    // this handle fails the epoch check with SchemaMismatch.
    db.schema_epoch = try metaU64(db, "schema_epoch") orelse 1;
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
    try db.writer.exec(recovery_schema_sql);
    try migrateOutcomesRequestSeq(db);
    try migrateCollectionsOwner(db);
    try migrateChangeBatchExtents(db);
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

/// Add the owned-collection columns to `collections` for databases
/// created before collection-valued properties existed (S4.1). 0/0
/// means unowned — existing rows keep that meaning.
pub fn migrateCollectionsOwner(db: *Database) Error!void {
    var check = try db.writer.prepare(
        "SELECT count(*) FROM pragma_table_info('collections') WHERE name = 'owner_serial';",
    );
    defer check.finalize();
    const step = try check.step();
    std.debug.assert(step == .row);
    if (check.columnInt(0) != 0) return;
    try db.writer.exec("ALTER TABLE collections ADD COLUMN owner_serial INTEGER NOT NULL DEFAULT 0;");
    try db.writer.exec("ALTER TABLE collections ADD COLUMN owner_property_id INTEGER NOT NULL DEFAULT 0;");
    try db.writer.exec("CREATE INDEX IF NOT EXISTS collections_owner ON collections(owner_serial);");
    db.event_log.logPlain("schema_migrate_collections_owner");
}

/// Add `changed_extents` to change_batches for databases created before
/// the change stream carried class-extent ids (spec "Change stream":
/// changed_extent_ids). Existing rows backfill with an empty list —
/// batches written before this migration genuinely carried no extent
/// information, and a consumer must treat that as "no extent delta",
/// not "all extents unchanged".
pub fn migrateChangeBatchExtents(db: *Database) Error!void {
    var check = try db.writer.prepare(
        "SELECT count(*) FROM pragma_table_info('change_batches') WHERE name = 'changed_extents';",
    );
    defer check.finalize();
    const step = try check.step();
    std.debug.assert(step == .row);
    if (check.columnInt(0) != 0) return;
    try db.writer.exec("ALTER TABLE change_batches ADD COLUMN changed_extents BLOB NOT NULL DEFAULT x'';");
    db.event_log.logPlain("schema_migrate_change_batch_extents");
}

pub fn le64(v: u64) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    return b;
}
