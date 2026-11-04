//! Database: durable identity namespace, authority over one SQLite file,
//! serial allocation, and commit-outcome lookup (spec.md "Runtime entities",
//! "Object identity — Allocation", "Commit outcomes and retries").

const std = @import("std");
const ids = @import("../model/ids.zig");
const schema = @import("../model/schema.zig");
const codec = @import("../model/codec.zig");
const registry_mod = @import("../model/registry.zig");
const sqlite = @import("../storage/sqlite.zig");
const Mutex = @import("mutex.zig").Mutex;
const EventLog = @import("../diagnostics/events.zig").EventLog;
const notifications_mod = @import("../events/notifications.zig");
const Transaction = @import("../transaction/transaction.zig").Transaction;

const build_options = @import("zom_build_options");

pub const Error = error{
    SqliteVersionMismatch,
    FormatVersionMismatch,
    StorageError,
    OutOfMemory,
    KeyTooLong,
    ClassMismatch,
    SchemaMismatch,
    NotFound,
    CorruptionDetected,
    ResourceLimitExceeded,
    TransactionExpired,
    RequestExpired,
    InjectedFault,
    OutcomeUnknown,
    DeleteRestricted,
    CascadeLimitExceeded,
    OwnershipCycle,
    InvalidReference,
    DuplicateKey,
    DuplicateClassId,
    DuplicateRelationshipId,
    InvalidRelationshipDeclaration,
    ParentNotRegistered,
};

/// Number of serials reserved per durable high-water write.
const SERIAL_RESERVE: u64 = 1024;

pub const format_version: u64 = 1;

/// Where structured database events are logged (spec.md "Trace
/// correlation"). Default: `<database path>.events.log`.
pub const EventLogChoice = union(enum) {
    default,
    off,
    path: []const u8,
};

/// Per-transaction resource limits (spec.md "Resource controls"). Every
/// transaction is bounded predictably before node memory is exhausted.
pub const Limits = struct {
    /// Maximum wall-clock age of a transaction at commit (long-lived
    /// SQLite snapshots also pin WAL growth).
    max_duration_ms: u64 = 60_000,
    /// Maximum distinct objects whose read dependencies are recorded.
    max_reads: u64 = 100_000,
    /// Maximum objects staged for write (created + updated + deleted).
    max_staged_objects: u64 = 10_000,
    /// Maximum total encoded bytes staged in the overlay.
    max_staged_bytes: u64 = 16 << 20,
    /// Maximum collection/object iterators opened by one transaction.
    max_iterators: u64 = 1_000,
};

/// Fault-injection points for the crash/failure harness (spec.md
/// "Crash testing"). `*_before_backend_commit` points roll back cleanly;
/// `after_backend_commit` leaves durable state committed but reports an
/// unknown outcome, which the application resolves via outcome lookup.
pub const FaultPoint = enum {
    none,
    /// Fail after validation, before any mutation is applied.
    before_apply,
    /// Fail after the first mutation is applied (partial apply test).
    during_apply,
    /// Fail after everything is staged in the storage txn, before COMMIT.
    before_backend_commit,
    /// Fail after the durable COMMIT, before the result is returned.
    after_backend_commit,
};

pub const OpenOptions = struct {
    event_log: EventLogChoice = .default,
    limits: Limits = .{},
};

/// An opened database authority.
///
/// Thread-affinity: the embedded slice is single-process. Commits and serial
/// allocation synchronise on an internal writer-coordinator mutex; sessions
/// and transactions are single-thread-affine (do not share a `*Transaction`
/// across threads).
pub const Database = struct {
    allocator: std.mem.Allocator,
    path: [:0]u8,
    db_id: ids.DatabaseId,
    /// Single writer connection; guarded by `mutex`.
    writer: sqlite.Conn,
    mutex: Mutex = .{},
    /// Next serial to hand out (in reserved range).
    serial_next: u64,
    /// Last serial in the currently reserved range (inclusive).
    serial_reserved_upto: u64,
    /// Last committed commit sequence (read at open, maintained on commit).
    commit_seq: u64,
    /// Increments on every open; used later to fence caches (P2).
    incarnation: u64,
    schema_epoch: u64 = 1,
    closed: bool = false,
    /// Per-transaction limits handed to each transaction at begin.
    limits: Limits = .{},
    /// Test-only fault injection (never set in production code paths).
    fault_point: FaultPoint = .none,
    /// Runtime relationship registry; register classes after open and
    /// before transactions to enable inverse maintenance, deletion
    /// policies, and reference validation for those classes.
    registry: registry_mod.Registry,
    /// Node-shared transient namespace (spec "Node-shared transients"):
    /// visible to all sessions of this node, lost when the node closes.
    shared_arena_state: std.heap.ArenaAllocator = undefined,
    shared_next_serial: u64 = ids.shared_serial_base,
    shared_transients: std.AutoHashMapUnmanaged(u64, Session.TransientRecord) = .empty,
    /// Scratch arena for the certifier (reset per certify call).
    certifier_scratch: std.heap.ArenaAllocator = undefined,
    /// Best-effort runtime notifications (spec "Notifications and events");
    /// bounded, delivered outside the writer coordinator.
    notifications: notifications_mod.DefaultQueue,
    certifier_counts: struct { objects: u64 = 0, edges: u64 = 0, collections: u64 = 0 } = .{},
    /// Structured event log for debugging; disabled unless it opens.
    event_log: EventLog = EventLog.disabled(),
    /// Prepared-statement cache for the WRITER connection's hot commit
    /// paths (guarded by `mutex`; SQL literals hash by content).
    stmt_cache: std.StringHashMapUnmanaged(sqlite.Stmt) = .empty,

    pub fn open(allocator: std.mem.Allocator, path: [:0]const u8, options: OpenOptions) Error!*Database {
        // INV: pin a supported backend version; a vendor bump cannot pass
        // silently because build.zig injects the expected string.
        if (!std.mem.eql(u8, sqlite.libVersionString(), build_options.sqlite_version)) {
            std.log.scoped(.zom).err(
                "sqlite version mismatch: vendored {s}, running {s}",
                .{ build_options.sqlite_version, sqlite.libVersionString() },
            );
            return error.SqliteVersionMismatch;
        }

        const self = try allocator.create(Database);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .path = try std.fmt.allocPrintSentinel(allocator, "{s}", .{path}, 0),
            .limits = options.limits,
            .registry = registry_mod.Registry.init(allocator),
            .shared_arena_state = std.heap.ArenaAllocator.init(allocator),
            .certifier_scratch = std.heap.ArenaAllocator.init(allocator),
            .notifications = notifications_mod.DefaultQueue.init(allocator),
            .db_id = undefined,
            .writer = try sqlite.Conn.open(path),
            .serial_next = 0,
            .serial_reserved_upto = 0,
            .commit_seq = 0,
            .incarnation = 0,
        };
        errdefer allocator.free(self.path);

        // Durability contract: WAL + synchronous=FULL (per-commit WAL sync).
        try self.writer.exec("PRAGMA journal_mode=WAL;");
        try self.writer.exec("PRAGMA synchronous=FULL;");
        try self.writer.exec("PRAGMA busy_timeout=5000;");

        try self.initOrRecover();

        // Structured event log (best-effort; failure to open disables it).
        switch (options.event_log) {
            .off => {},
            .default => {
                const log_path = std.fmt.allocPrintSentinel(allocator, "{s}.events.log", .{path}, 0) catch return error.OutOfMemory;
                defer allocator.free(log_path);
                self.event_log = EventLog.open(log_path, self.incarnation);
            },
            .path => |lp| {
                const log_path = std.fmt.allocPrintSentinel(allocator, "{s}", .{lp}, 0) catch return error.OutOfMemory;
                defer allocator.free(log_path);
                self.event_log = EventLog.open(log_path, self.incarnation);
            },
        }
        self.event_log.log("db_open", "fresh={any} incarnation={d} commit_seq={d} sqlite={s}", .{
            self.incarnation == 1, self.incarnation, self.commit_seq, sqlite.libVersionString(),
        });

        return self;
    }

    /// Fetch a cached prepared statement for `sql` (writer connection;
    /// caller must hold `mutex` — all commit paths do). Returned statements
    /// are reset and unbound; release with `release()` (reset only), never
    /// finalize.
    pub fn prepareCached(self: *Database, sql: []const u8) error{ StorageError, OutOfMemory }!sqlite.Stmt {
        if (self.stmt_cache.get(sql)) |stmt| {
            stmt.resetForReuse();
            return stmt;
        }
        const stmt = self.writer.prepare(sql) catch return error.StorageError;
        self.stmt_cache.put(self.allocator, sql, stmt) catch {
            stmt.finalize();
            return error.OutOfMemory;
        };
        return stmt;
    }

    pub fn close(self: *Database) void {
        if (self.closed) return;
        self.closed = true;
        self.event_log.logPlain("db_close");
        self.event_log.close();
        var cit = self.stmt_cache.valueIterator();
        while (cit.next()) |stmt| stmt.finalize();
        self.stmt_cache.deinit(self.allocator);
        self.registry.deinit();
        self.shared_transients.deinit(self.shared_arena_state.allocator());
        self.shared_arena_state.deinit();
        self.certifier_scratch.deinit();
        self.notifications.deinit();
        self.writer.close();
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    fn initOrRecover(self: *Database) Error!void {
        const is_fresh = try self.metaTableMissing();
        if (is_fresh) {
            var db_id: ids.DatabaseId = undefined;
            fillRandomBytes(&db_id);
            try self.writer.exec(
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
            );
            errdefer self.writer.exec("ROLLBACK;") catch {};

            try self.putMetaRaw("database_id", &db_id);
            const fv_bytes = le64(format_version);
            try self.putMetaRaw("format_version", &fv_bytes);
            const zero_bytes = le64(0);
            try self.putMetaRaw("commit_seq", &zero_bytes);
            try self.putMetaRaw("serial_hwm", &zero_bytes);
            const one_bytes = le64(1);
            try self.putMetaRaw("incarnation", &one_bytes);
            const root_rev_zero = le64(0);
            try self.putMetaRaw("root_revision", &root_rev_zero);
            try self.writer.exec("COMMIT;");

            self.db_id = db_id;
            self.commit_seq = 0;
            self.incarnation = 1;
            self.serial_next = 1;
            self.serial_reserved_upto = 0;
            return;
        }

        // Recovery: verify format, load identity, bump incarnation.
        const fv = try self.metaFixed("format_version", 8) orelse return error.FormatVersionMismatch;
        if (std.mem.readInt(u64, &fv, .little) != format_version) {
            return error.FormatVersionMismatch;
        }
        self.db_id = try self.metaFixed("database_id", 16) orelse return error.FormatVersionMismatch;

        self.commit_seq = try self.metaU64("commit_seq") orelse 0;
        const hwm = try self.metaU64("serial_hwm") orelse 0;
        const incarnation = try self.metaU64("incarnation") orelse 0;

        try self.writer.exec("BEGIN IMMEDIATE;");
        errdefer self.writer.exec("ROLLBACK;") catch {};
        const next_incarnation = le64(incarnation + 1);
        try self.putMetaRaw("incarnation", &next_incarnation);
        try self.writer.exec("COMMIT;");
        self.incarnation = incarnation + 1;

        self.serial_next = hwm + 1;
        self.serial_reserved_upto = hwm;

        // Derived P0 structures (collections, roots): created idempotently
        // so older dev databases upgrade in place.
        try self.writer.exec(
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
        );
        try self.migrateOutcomesRequestSeq();
        if (try self.metaU64("root_revision") == null) {
            const root_rev_zero = le64(0);
            try self.putMetaRaw("root_revision", &root_rev_zero);
        }
    }

    fn metaTableMissing(self: *Database) Error!bool {
        var stmt = try self.writer.prepare(
            "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='meta';",
        );
        defer stmt.finalize();
        const step = try stmt.step();
        std.debug.assert(step == .row);
        return stmt.columnInt(0) == 0;
    }

    fn putMetaRaw(self: *Database, key: []const u8, value: []const u8) Error!void {
        const sql = try std.fmt.allocPrintSentinel(self.allocator, "INSERT OR REPLACE INTO meta(key, value) VALUES('{s}', ?);", .{key}, 0);
        defer self.allocator.free(sql);

        var stmt = try self.writer.prepare(sql);
        defer stmt.finalize();
        try stmt.bindBlob(1, value);
        const step = try stmt.step();
        std.debug.assert(step == .done);
    }

    /// Read a meta value into tx-owned memory (caller frees with `alloc`).
    fn metaBytesAlloc(self: *Database, alloc: std.mem.Allocator, key: []const u8) Error!?[]u8 {
        var stmt = try self.writer.prepare("SELECT value FROM meta WHERE key = ?;");
        defer stmt.finalize();
        try stmt.bindText(1, key);
        if (try stmt.step() != .row) return null;
        const blob = stmt.columnBlob(0);
        return alloc.dupe(u8, blob) catch return error.OutOfMemory;
    }

    fn metaU64(self: *Database, key: []const u8) Error!?u64 {
        var stmt = try self.writer.prepare("SELECT value FROM meta WHERE key = ?;");
        defer stmt.finalize();
        try stmt.bindText(1, key);
        if (try stmt.step() != .row) return null;
        const blob = stmt.columnBlob(0);
        if (blob.len != 8) return error.FormatVersionMismatch;
        // Column slices are valid until the next step/reset/finalize;
        // consumed immediately here.
        return std.mem.readInt(u64, blob[0..8], .little);
    }

    fn metaFixed(self: *Database, key: []const u8, comptime n: usize) Error!?[n]u8 {
        var stmt = try self.writer.prepare("SELECT value FROM meta WHERE key = ?;");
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
    fn migrateOutcomesRequestSeq(self: *Database) Error!void {
        var check = try self.writer.prepare(
            "SELECT count(*) FROM pragma_table_info('commit_outcomes') WHERE name = 'request_seq';",
        );
        defer check.finalize();
        const step = try check.step();
        std.debug.assert(step == .row);
        if (check.columnInt(0) != 0) return;
        try self.writer.exec("ALTER TABLE commit_outcomes ADD COLUMN request_seq INTEGER NOT NULL DEFAULT 0;");
        self.event_log.logPlain("schema_migrate_outcomes_request_seq");
    }

    /// Collect (forget) durable outcome records for `client_id` up to and
    /// including `upto_request_seq`. A durable rejection watermark is kept,
    /// so retries of collected or older requests are rejected and never
    /// re-executed (spec.md "Commit outcomes and retries — Retention").
    pub fn collectOutcomes(self: *Database, client_id: [16]u8, upto_request_seq: u64) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.writer.exec("BEGIN IMMEDIATE;");
        errdefer self.writer.exec("ROLLBACK;") catch {};
        {
            var stmt = try self.writer.prepare(
                "DELETE FROM commit_outcomes WHERE client_id = ? AND request_seq > 0 AND request_seq <= ?;",
            );
            defer stmt.finalize();
            try stmt.bindBlob(1, &client_id);
            try stmt.bindInt(2, @intCast(upto_request_seq));
            _ = try stmt.step();
        }
        {
            var stmt = try self.writer.prepare(
                "INSERT INTO client_watermarks(client_id, collected_request_seq) VALUES(?, ?) ON CONFLICT(client_id) DO UPDATE SET collected_request_seq = max(collected_request_seq, excluded.collected_request_seq);",
            );
            defer stmt.finalize();
            try stmt.bindBlob(1, &client_id);
            try stmt.bindInt(2, @intCast(upto_request_seq));
            _ = try stmt.step();
        }
        try self.writer.exec("COMMIT;");
        self.event_log.log("outcome_collect", "client={x} upto_request_seq={d}", .{ std.mem.readInt(u16, client_id[0..2], .big), upto_request_seq });
    }

    /// Allocate the next persistent serial for this database.
    ///
    /// Serials come from the in-memory reserved range; when exhausted, a
    /// higher high-water mark is persisted first. Serial values are never
    /// reused after deletion, abort, or crash (INV-02).
    pub fn allocateSerial(self: *Database) Error!u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.allocateSerialLocked();
    }

    fn allocateSerialLocked(self: *Database) Error!u64 {
        if (self.serial_next > self.serial_reserved_upto) {
            const old_hwm = self.serial_reserved_upto;
            const new_hwm = old_hwm + SERIAL_RESERVE;
            try self.writer.exec("BEGIN IMMEDIATE;");
            errdefer self.writer.exec("ROLLBACK;") catch {};
            var stmt = try self.writer.prepare("UPDATE meta SET value = ? WHERE key = 'serial_hwm';");
            defer stmt.finalize();
            const hwm_bytes = le64(new_hwm);
            try stmt.bindBlob(1, &hwm_bytes);
            const step = try stmt.step();
            std.debug.assert(step == .done);
            try self.writer.exec("COMMIT;");
            self.serial_reserved_upto = new_hwm;
            self.event_log.log("serial_reserve", "upto={d}", .{new_hwm});
        }
        const serial = self.serial_next;
        self.serial_next += 1;
        self.event_log.log("serial_alloc", "serial={d}", .{serial});
        return serial;
    }

    /// Reserve `count` consecutive serials and return the base (spec
    /// "AllocateObjectIds": clients pre-allocate for offline staging).
    pub fn allocateSerialRange(self: *Database, count: u32) Error!u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const base = try self.allocateSerialLocked();
        var i: u32 = 1;
        while (i < count) : (i += 1) {
            _ = try self.allocateSerialLocked();
        }
        return base;
    }

    /// Test/inspection hook: the serial the next successful allocation gets.
    pub fn peekNextSerial(self: *Database) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.serial_next;
    }

    /// Look up a durable commit outcome (idempotency records).
    /// Returns null when no commit with this key was recorded.
    pub fn lookupOutcome(
        self: *Database,
        client_id: [16]u8,
        request_id: [16]u8,
    ) Error!?CommitOutcomeRecord {
        self.mutex.lock();
        defer self.mutex.unlock();
        var stmt = try self.writer.prepare(
            "SELECT commit_sequence, request_digest FROM commit_outcomes WHERE client_id = ? AND request_id = ?;",
        );
        defer stmt.finalize();
        try stmt.bindBlob(1, &client_id);
        try stmt.bindBlob(2, &request_id);
        if (try stmt.step() != .row) return null;
        const digest_blob = stmt.columnBlob(1);
        if (digest_blob.len != 32) return error.StorageError;
        var digest: [32]u8 = undefined;
        @memcpy(&digest, digest_blob);
        self.event_log.log("outcome_lookup", "seq={d}", .{stmt.columnInt(0)});
        return .{
            .commit_sequence = @intCast(@max(stmt.columnInt(0), 0)),
            .request_digest = digest,
        };
    }

    /// Register a class's relationship metadata (idempotency is per
    /// duplicate id: re-registering the same class id errors).
    pub fn registerClass(self: *Database, comptime T: type) Error!void {
        try self.registry.registerClass(T);
        const def = comptime schema.classDefOf(T);
        if (def.parent_class_id != 0) {
            self.event_log.log("class_register", "class_id={d} parent={d}", .{ def.class_id, def.parent_class_id });
        } else {
            self.event_log.log("class_register", "class_id={d}", .{def.class_id});
        }
        // Rebuild the derived member-key index for this class's keyed
        // relationships (cheap: one scan per relationship; keeps the
        // index correct across restarts and schema additions).
        for (self.registry.classFor(def.class_id).?.rels) |rel| {
            if (rel.member_key_property_id != 0) {
                try self.rebuildMemberKeyIndexRel(&rel);
            }
        }
    }

    /// Rebuild one relationship's member-key index rows from authoritative
    /// edges + payloads (derived state, INV-09; certifier verifies both
    /// directions).
    fn rebuildMemberKeyIndexRel(self: *Database, rel: *const registry_mod.RelationshipDesc) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.writer.exec("BEGIN IMMEDIATE;");
        errdefer self.writer.exec("ROLLBACK;") catch {};

        {
            var del = try self.writer.prepare("DELETE FROM member_key_index WHERE relationship_id = ?;");
            defer del.finalize();
            try del.bindInt(1, @intCast(rel.id));
            _ = try del.step();
        }
        const vt = self.registry.classFor(rel.source_class_id) orelse {
            try self.writer.exec("COMMIT;");
            return;
        };
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        var sel = try self.writer.prepare(
            "SELECT e.from_serial, e.to_serial, o.payload FROM reference_edges e JOIN objects o ON o.serial = e.from_serial WHERE e.relationship_id = ?;",
        );
        defer sel.finalize();
        try sel.bindInt(1, @intCast(rel.id));
        var rows: std.ArrayList(struct { from: u64, to: u64, payload: []u8 }) = .empty;
        while (try sel.step() == .row) {
            try rows.append(a, .{
                .from = @intCast(@max(sel.columnInt(0), 0)),
                .to = @intCast(@max(sel.columnInt(1), 0)),
                .payload = a.dupe(u8, sel.columnBlob(2)) catch return error.OutOfMemory,
            });
        }
        for (rows.items) |row| {
            const key = (vt.key_of(row.payload, rel.member_key_property_id, a) catch continue) orelse continue;
            var ins = try self.writer.prepare(
                "INSERT OR REPLACE INTO member_key_index(relationship_id, owner_serial, key, member_serial) VALUES(?, ?, ?, ?);",
            );
            defer ins.finalize();
            try ins.bindInt(1, @intCast(rel.id));
            try ins.bindInt(2, @intCast(row.to));
            try ins.bindBlob(3, key);
            try ins.bindInt(4, @intCast(row.from));
            _ = try ins.step();
        }
        try self.writer.exec("COMMIT;");
        self.event_log.log("member_key_rebuild", "rel={d} rows={d}", .{ rel.id, rows.items.len });
    }

    /// Create a node-shared transient, visible to every session of this
    /// runtime node; destroyed when the database (node) closes.
    pub fn createSharedTransient(self: *Database, comptime T: type, init: T) Error!ids.TransientRef(T) {
        const def = comptime schema.classDefOf(T);
        const a = self.shared_arena_state.allocator();
        const value: T = init;
        var payload: std.ArrayList(u8) = .empty;
        try codec.encode(T, a, &value, &payload);
        const serial = self.shared_next_serial;
        self.shared_next_serial += 1;
        try self.shared_transients.put(a, serial, .{
            .class_id = def.class_id,
            .layout_version = def.layout_version,
            .payload = payload.items,
        });
        self.event_log.log("shared_transient_create", "serial={d}", .{serial});
        return ids.TransientRef(T){ .serial = serial };
    }

    pub fn getSharedTransient(self: *Database, ref: anytype, comptime field_sel: anytype) Error!@FieldType(
        @TypeOf(ref).zom_transient_target,
        schema.fieldName(field_sel),
    ) {
        const T = @TypeOf(ref).zom_transient_target;
        const field_name = comptime schema.fieldName(field_sel);
        const def = comptime schema.classDefOf(T);
        const rec = self.shared_transients.get(ref.serial) orelse return error.NotFound;
        if (rec.class_id != def.class_id) return error.ClassMismatch;
        const value = try codec.decode(T, rec.payload, self.shared_arena_state.allocator());
        return @field(value, field_name);
    }

    pub fn setSharedTransient(self: *Database, ref: anytype, comptime field_sel: anytype, value: anytype) Error!void {
        const T = @TypeOf(ref).zom_transient_target;
        const field_name = comptime schema.fieldName(field_sel);
        const def = comptime schema.classDefOf(T);
        const a = self.shared_arena_state.allocator();
        const rec = self.shared_transients.getPtr(ref.serial) orelse return error.NotFound;
        if (rec.class_id != def.class_id) return error.ClassMismatch;
        var current = try codec.decode(T, rec.payload, a);
        @field(current, field_name) = value;
        var payload: std.ArrayList(u8) = .empty;
        try codec.encode(T, a, &current, &payload);
        rec.payload = payload.items;
    }

    /// Snapshot inspection (spec "Diagnostics — Inspection API").
    pub const Inspection = struct {
        incarnation: u64,
        commit_seq: u64,
        schema_epoch: u64,
        serial_next: u64,
        serial_reserved_upto: u64,
        registered_classes: u32,
        registered_relationships: u32,
        objects: u64,
        collections: u64,
        collection_entries: u64,
        reference_edges: u64,
        commit_outcomes: u64,
    };

    pub fn inspect(self: *Database) Error!Inspection {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{
            .incarnation = self.incarnation,
            .commit_seq = self.commit_seq,
            .schema_epoch = self.schema_epoch,
            .serial_next = self.serial_next,
            .serial_reserved_upto = self.serial_reserved_upto,
            .registered_classes = @intCast(self.registry.by_class.count()),
            .registered_relationships = @intCast(self.registry.by_rel_id.count()),
            .objects = try self.countRows("objects"),
            .collections = try self.countRows("collections"),
            .collection_entries = try self.countRows("collection_entries"),
            .reference_edges = try self.countRows("reference_edges"),
            .commit_outcomes = try self.countRows("commit_outcomes"),
        };
    }

    fn countRows(self: *Database, table: []const u8) Error!u64 {
        const sql = try std.fmt.allocPrintSentinel(self.allocator, "SELECT count(*) FROM {s};", .{table}, 0);
        defer self.allocator.free(sql);
        var stmt = try self.writer.prepare(sql);
        defer stmt.finalize();
        const step = try stmt.step();
        std.debug.assert(step == .row);
        return @intCast(@max(stmt.columnInt(0), 0));
    }

    /// One migration step: rewrite one class's records to a new layout
    /// version, optionally transforming payloads.
    pub const MigrationStep = struct {
        class_id: u64,
        new_layout_version: u32,
        /// Decode/encode the payload; null keeps payload bytes unchanged.
        transform: ?*const fn (alloc: std.mem.Allocator, old_payload: []const u8) anyerror![]const u8 = null,
    };

    pub const MigrationPlan = struct {
        new_epoch: u64,
        steps: []const MigrationStep,
    };

    /// Offline schema migration (spec "Schema evolution — P1"). Single
    /// atomic storage transaction: intent, record transforms, and epoch
    /// activation commit together, so a crash leaves either the old or the
    /// new coherent schema (T-27). The database must have no open
    /// transactions; old-epoch transactions fail validation at commit.
    pub fn migrateSchema(self: *Database, plan: MigrationPlan) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.event_log.log("migration_start", "target_epoch={d} steps={d}", .{ plan.new_epoch, plan.steps.len });
        try self.writer.exec("BEGIN IMMEDIATE;");
        var rolled_back = false;
        errdefer if (!rolled_back) {
            self.writer.exec("ROLLBACK;") catch {};
        };

        const current_epoch = try self.metaU64("schema_epoch") orelse 1;
        if (plan.new_epoch <= current_epoch) return error.SchemaMismatch;

        // Migration scratch: transforms and row copies live here; freed
        // wholesale at the end (no per-row ownership bookkeeping).
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();

        for (plan.steps) |step| {
            const sql = try std.fmt.allocPrintSentinel(
                self.allocator,
                "SELECT serial, payload FROM objects WHERE class_id = {d};",
                .{step.class_id},
                0,
            );
            defer self.allocator.free(sql);
            var stmt = try self.writer.prepare(sql);
            defer stmt.finalize();
            var rows: std.ArrayList(struct { serial: u64, payload: []u8 }) = .empty;
            while (try stmt.step() == .row) {
                const payload = scratch.allocator().dupe(u8, stmt.columnBlob(1)) catch return error.OutOfMemory;
                try rows.append(scratch.allocator(), .{
                    .serial = @intCast(@max(stmt.columnInt(0), 0)),
                    .payload = payload,
                });
            }
            for (rows.items) |row| {
                const new_payload: []const u8 = if (step.transform) |tr|
                    tr(scratch.allocator(), row.payload) catch return error.SchemaMismatch
                else
                    row.payload;
                var upd = try self.writer.prepare(
                    "UPDATE objects SET payload = ?, layout_version = ? WHERE serial = ?;",
                );
                defer upd.finalize();
                try upd.bindBlob(1, new_payload);
                try upd.bindInt(2, @intCast(step.new_layout_version));
                try upd.bindInt(3, @intCast(row.serial));
                _ = try upd.step();
            }
            self.event_log.log("migration_step", "class_id={d} rows={d} layout={d}", .{ step.class_id, rows.items.len, step.new_layout_version });
        }

        const epoch_bytes = le64(plan.new_epoch);
        try self.putMetaRaw("schema_epoch", &epoch_bytes);

        // Fault injection (T-27): failing at the durability boundary must
        // leave the OLD coherent schema.
        if (self.fault_point == .before_backend_commit) {
            self.event_log.log("fault_injected", "point=migration_before_backend_commit", .{});
            try self.writer.exec("ROLLBACK;");
            rolled_back = true;
            return error.InjectedFault;
        }

        try self.writer.exec("COMMIT;");
        self.schema_epoch = plan.new_epoch;
        self.event_log.log("migration_done", "epoch={d}", .{plan.new_epoch});
    }

    pub const ChangeBatch = struct {
        sequence: u64,
        incarnation: u64,
        schema_epoch: u64,
        changed_serials: []u64, // alloc-owned
        deleted_serials: []u64,
        changed_collections: []u64,
        roots_changed: bool,
    };

    /// Read ordered durable change batches after `since` (spec "Distributed
    /// coherency — Change stream"). Caller frees slices with `alloc`.
    pub fn getChanges(self: *Database, alloc: std.mem.Allocator, since: u64, max: u32) ![]ChangeBatch {
        self.mutex.lock();
        defer self.mutex.unlock();
        var out: std.ArrayList(ChangeBatch) = .empty;
        errdefer out.deinit(alloc);

        var stmt = try self.writer.prepare(
            "SELECT sequence, incarnation, schema_epoch, changed_serials, deleted_serials, changed_collections, roots_changed FROM change_batches WHERE sequence > ? ORDER BY sequence LIMIT ?;",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(since));
        try stmt.bindInt(2, @intCast(@min(max, 1024)));
        while (try stmt.step() == .row) {
            try out.append(alloc, .{
                .sequence = @intCast(@max(stmt.columnInt(0), 0)),
                .incarnation = @intCast(@max(stmt.columnInt(1), 0)),
                .schema_epoch = @intCast(@max(stmt.columnInt(2), 0)),
                .changed_serials = try decodeSerials(alloc, stmt.columnBlob(3)),
                .deleted_serials = try decodeSerials(alloc, stmt.columnBlob(4)),
                .changed_collections = try decodeSerials(alloc, stmt.columnBlob(5)),
                .roots_changed = stmt.columnInt(6) != 0,
            });
        }
        return out.toOwnedSlice(alloc);
    }

    fn decodeSerials(alloc: std.mem.Allocator, blob: []const u8) ![]u64 {
        if (blob.len % 8 != 0) return error.CorruptionDetected;
        const out = try alloc.alloc(u64, blob.len / 8);
        for (0..out.len) |i| {
            out[i] = std.mem.readInt(u64, blob[i * 8 ..][0..8], .little);
        }
        return out;
    }

    pub const OutboxEvent = struct {
        position: u64,
        commit_sequence: u64,
        topic: []const u8, // alloc-owned
        payload: []const u8, // alloc-owned
    };

    /// Read durable outbox events after `since` (defaults to the consumer's
    /// acknowledged position). Ordered by position; replay is idempotent.
    pub fn readOutbox(
        self: *Database,
        alloc: std.mem.Allocator,
        consumer: ?[]const u8,
        since: ?u64,
        limit: u32,
    ) Error![]OutboxEvent {
        self.mutex.lock();
        defer self.mutex.unlock();

        var effective_since: u64 = since orelse 0;
        if (since == null) {
            if (consumer) |name| {
                var cstmt = try self.writer.prepare("SELECT acked_position FROM outbox_consumers WHERE name = ?;");
                defer cstmt.finalize();
                try cstmt.bindText(1, name);
                if (try cstmt.step() == .row) {
                    effective_since = @intCast(@max(cstmt.columnInt(0), 0));
                }
            }
        }

        var out: std.ArrayList(OutboxEvent) = .empty;
        errdefer out.deinit(alloc);
        var stmt = try self.writer.prepare(
            "SELECT position, commit_sequence, topic, payload FROM outbox WHERE position > ? ORDER BY position LIMIT ?;",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(effective_since));
        try stmt.bindInt(2, @intCast(@min(limit, 1024)));
        while (try stmt.step() == .row) {
            try out.append(alloc, .{
                .position = @intCast(@max(stmt.columnInt(0), 0)),
                .commit_sequence = @intCast(@max(stmt.columnInt(1), 0)),
                .topic = alloc.dupe(u8, stmt.columnBlob(2)) catch return error.OutOfMemory,
                .payload = alloc.dupe(u8, stmt.columnBlob(3)) catch return error.OutOfMemory,
            });
        }
        return out.toOwnedSlice(alloc);
    }

    /// Acknowledge a consumer position (set-max; retries are idempotent).
    pub fn ackOutbox(self: *Database, consumer: []const u8, position: u64) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.writer.exec("BEGIN IMMEDIATE;");
        errdefer self.writer.exec("ROLLBACK;") catch {};
        var stmt = try self.writer.prepare(
            \\INSERT INTO outbox_consumers(name, acked_position) VALUES(?, ?)
            \\ON CONFLICT(name) DO UPDATE SET acked_position = max(acked_position, excluded.acked_position);
        );
        defer stmt.finalize();
        try stmt.bindText(1, consumer);
        try stmt.bindInt(2, @intCast(position));
        _ = try stmt.step();
        try self.writer.exec("COMMIT;");
        self.event_log.log("outbox_ack", "consumer={s} position={d}", .{ consumer, position });
    }

    pub fn freeOutboxEvents(self: *Database, alloc: std.mem.Allocator, events: []OutboxEvent) void {
        _ = self;
        for (events) |e| {
            alloc.free(e.topic);
            alloc.free(e.payload);
        }
        alloc.free(events);
    }

    /// Explicit thaw protocol (spec "Advanced cache policies"): immutable
    /// objects reject mutation until the AUTHORITY clears the flag through
    /// this operation — never a client-side or transaction-local toggle.
    /// Runs in its own durable write transaction and is event-logged.
    pub fn thaw(self: *Database, serial: u64) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.writer.exec("BEGIN IMMEDIATE;");
        errdefer self.writer.exec("ROLLBACK;") catch {};
        var stmt = try self.writer.prepare("UPDATE objects SET flags = flags & ~1 WHERE serial = ?;");
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(serial));
        _ = try stmt.step();
        try self.writer.exec("COMMIT;");
        self.event_log.log("object_thaw", "serial={d}", .{serial});
    }

    /// Define a descriptor-backed dynamic property (spec "Dynamic
    /// properties"). Applications re-declare descriptors at startup,
    /// alongside registerClass; values persist in object payloads.
    pub fn defineDynamicProperty(self: *Database, desc: registry_mod.DynamicPropertyDesc) Error!void {
        try self.registry.defineDynamicProperty(desc);
        self.event_log.log("dynamic_property_define", "class_id={d} property_id={d} kind={s}", .{ desc.class_id, desc.property_id, @tagName(desc.kind) });
    }

    /// Online migration preparation (spec "P3: online preparation").
    ///
    /// Phase 1 — `migrationShadowStep`: while normal transactions run,
    /// transform objects into `migration_shadow` in small write
    /// transactions (bounded per call). Shadow rows record the source
    /// edition they were computed from.
    /// Phase 2 — `migrationActivate`: one atomic storage transaction
    /// applies the new epoch, re-transforming any object whose shadow is
    /// stale (edition moved) or missing. The database stays available to
    /// applications between the phases; activation is the only brief
    /// exclusive window, exactly like the offline migration.
    pub fn migrationShadowStep(self: *Database, plan: MigrationPlan, max_rows: u32) Error!u64 {
        self.mutex.lock();
        defer self.mutex.unlock();

        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        var done: u64 = 0;
        for (plan.steps) |step| {
            // Objects of this class not yet shadowed.
            var stmt = try self.writer.prepare(
                \\SELECT o.serial, o.edition, o.payload FROM objects o
                \\WHERE o.class_id = ? AND NOT EXISTS (
                \\  SELECT 1 FROM migration_shadow s WHERE s.serial = o.serial
                \\) LIMIT ?;
            );
            defer stmt.finalize();
            try stmt.bindInt(1, @intCast(step.class_id));
            try stmt.bindInt(2, @intCast(max_rows));

            var rows: std.ArrayList(struct { serial: u64, edition: u64, payload: []u8 }) = .empty;
            while (try stmt.step() == .row) {
                try rows.append(a, .{
                    .serial = @intCast(@max(stmt.columnInt(0), 0)),
                    .edition = @intCast(@max(stmt.columnInt(1), 0)),
                    .payload = a.dupe(u8, stmt.columnBlob(2)) catch return error.OutOfMemory,
                });
            }
            if (rows.items.len == 0) continue;

            try self.writer.exec("BEGIN IMMEDIATE;");
            errdefer self.writer.exec("ROLLBACK;") catch {};
            for (rows.items) |row| {
                const new_payload: []const u8 = if (step.transform) |tr|
                    tr(a, row.payload) catch return error.SchemaMismatch
                else
                    row.payload;
                var ins = try self.writer.prepare(
                    "INSERT OR REPLACE INTO migration_shadow(serial, payload, layout_version, source_edition) VALUES(?, ?, ?, ?);",
                );
                defer ins.finalize();
                try ins.bindInt(1, @intCast(row.serial));
                try ins.bindBlob(2, new_payload);
                try ins.bindInt(3, @intCast(step.new_layout_version));
                try ins.bindInt(4, @intCast(row.edition));
                _ = try ins.step();
                done += 1;
            }
            try self.writer.exec("COMMIT;");
        }
        self.event_log.log("migration_shadow_step", "transformed={d}", .{done});
        return done;
    }

    /// Phase 2: atomically activate the prepared migration. Shadow rows
    /// whose source edition still matches are applied verbatim; objects
    /// changed during preparation are re-transformed live. Returns the
    /// number of objects written from fresh transforms.
    pub fn migrationActivate(self: *Database, plan: MigrationPlan) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        self.event_log.log("migration_activate_start", "target_epoch={d}", .{plan.new_epoch});
        try self.writer.exec("BEGIN IMMEDIATE;");
        errdefer self.writer.exec("ROLLBACK;") catch {};

        const current_epoch = try self.metaU64("schema_epoch") orelse 1;
        if (plan.new_epoch <= current_epoch) return error.SchemaMismatch;

        var fresh: u64 = 0;
        for (plan.steps) |step| {
            // Apply fresh shadows.
            {
                var stmt = try self.writer.prepare(
                    \\UPDATE objects SET payload = (
                    \\    SELECT s.payload FROM migration_shadow s
                    \\    WHERE s.serial = objects.serial AND s.source_edition = objects.edition
                    \\  ), layout_version = ?
                    \\WHERE class_id = ? AND EXISTS (
                    \\  SELECT 1 FROM migration_shadow s2
                    \\  WHERE s2.serial = objects.serial AND s2.source_edition = objects.edition
                    \\);
                );
                defer stmt.finalize();
                try stmt.bindInt(1, @intCast(step.new_layout_version));
                try stmt.bindInt(2, @intCast(step.class_id));
                _ = try stmt.step();
            }
            // Re-transform objects without a fresh shadow (changed during
            // preparation, or never shadowed).
            {
                var stmt = try self.writer.prepare(
                    \\SELECT serial, payload FROM objects
                    \\WHERE class_id = ? AND layout_version != ?;
                );
                defer stmt.finalize();
                try stmt.bindInt(1, @intCast(step.class_id));
                try stmt.bindInt(2, @intCast(step.new_layout_version));
                var rows: std.ArrayList(struct { serial: u64, payload: []u8 }) = .empty;
                while (try stmt.step() == .row) {
                    try rows.append(a, .{
                        .serial = @intCast(@max(stmt.columnInt(0), 0)),
                        .payload = a.dupe(u8, stmt.columnBlob(1)) catch return error.OutOfMemory,
                    });
                }
                for (rows.items) |row| {
                    const new_payload: []const u8 = if (step.transform) |tr|
                        tr(a, row.payload) catch return error.SchemaMismatch
                    else
                        row.payload;
                    var upd = try self.writer.prepare(
                        "UPDATE objects SET payload = ?, layout_version = ? WHERE serial = ?;",
                    );
                    defer upd.finalize();
                    try upd.bindBlob(1, new_payload);
                    try upd.bindInt(2, @intCast(step.new_layout_version));
                    try upd.bindInt(3, @intCast(row.serial));
                    _ = try upd.step();
                    fresh += 1;
                }
            }
        }

        const epoch_bytes = le64(plan.new_epoch);
        try self.putMetaRaw("schema_epoch", &epoch_bytes);
        try self.writer.exec("DELETE FROM migration_shadow;");
        try self.writer.exec("COMMIT;");
        self.schema_epoch = plan.new_epoch;
        self.event_log.log("migration_activate_done", "epoch={d} fresh_transforms={d}", .{ plan.new_epoch, fresh });
    }

    /// Run the logical certifier (read-only). Caller owns the report and
    /// must call `report.deinit()`.
    pub fn certify(self: *Database, alloc: std.mem.Allocator) !@import("../diagnostics/certifier.zig").Report {
        _ = self.certifier_scratch.reset(.retain_capacity);
        self.certifier_counts = .{};
        return @import("../diagnostics/certifier.zig").certify(self, alloc);
    }

    /// Consistent backup (spec "Backup"): SQLite's VACUUM INTO produces a
    /// transactionally consistent copy including WAL state. The destination
    /// file must not exist.
    pub fn backupTo(self: *Database, dest_path: []const u8) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var stmt = try self.writer.prepare("VACUUM INTO ?;");
        defer stmt.finalize();
        try stmt.bindText(1, dest_path);
        _ = try stmt.step();
        self.event_log.log("backup", "dest={s}", .{dest_path});
    }

    /// Convenience: open a session bound to this database.
    pub fn session(self: *Database) Session {
        return .{ .db = self, .arena_state = std.heap.ArenaAllocator.init(self.allocator) };
    }
};

pub const CommitOutcomeRecord = struct {
    commit_sequence: u64,
    request_digest: [32]u8,
};

pub const Session = struct {
    db: *Database,
    arena_state: std.heap.ArenaAllocator,
    /// Session-local transient namespace (spec.md "Process-local
    /// transients"). Serials are disjoint from the persistent namespace.
    next_transient_serial: u64 = ids.transient_serial_base,
    transients: std.AutoHashMapUnmanaged(u64, TransientRecord) = .empty,

    const TransientRecord = struct {
        class_id: u64,
        layout_version: u32,
        payload: []const u8,
    };

    fn arena(self: *Session) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    /// Destroy the session. All session-local transients are destroyed;
    /// they never enter durable storage (spec "Object lifetime").
    pub fn deinit(self: *Session) void {
        self.transients.deinit(self.arena());
        self.arena_state.deinit();
    }

    /// Begin a transaction. The returned transaction owns an arena and a
    /// private snapshot read connection; call `deinit` (or `abort`) exactly
    /// once when done.
    pub fn begin(self: *Session, mode: @import("../transaction/transaction.zig").Mode) !Transaction {
        return Transaction.begin(self, mode);
    }

    /// Create a process-local transient owned by this session. Transients
    /// need no transaction and are destroyed with the session.
    pub fn createTransient(self: *Session, comptime T: type, init: T) Error!ids.TransientRef(T) {
        const def = comptime schema.classDefOf(T);
        const a = self.arena();
        const value: T = init;
        var payload: std.ArrayList(u8) = .empty;
        try codec.encode(T, a, &value, &payload);
        const serial = self.next_transient_serial;
        self.next_transient_serial += 1;
        try self.transients.put(a, serial, .{
            .class_id = def.class_id,
            .layout_version = def.layout_version,
            .payload = payload.items,
        });
        self.db.event_log.log("transient_create", "serial={d} class_id={d}", .{ serial, def.class_id });
        return ids.TransientRef(T){ .serial = serial };
    }

    fn transientRecord(self: *Session, comptime T: type, ref: ids.TransientRef(T)) Error!*TransientRecord {
        const def = comptime schema.classDefOf(T);
        const rec = self.transients.getPtr(ref.serial) orelse return error.NotFound;
        if (rec.class_id != def.class_id) return error.ClassMismatch;
        if (rec.layout_version != def.layout_version) return error.SchemaMismatch;
        return rec;
    }

    /// Read one transient property. String slices point into the session
    /// arena and remain valid until the session ends.
    pub fn getTransient(self: *Session, ref: anytype, comptime field_sel: anytype) Error!@FieldType(
        @TypeOf(ref).zom_transient_target,
        schema.fieldName(field_sel),
    ) {
        const T = @TypeOf(ref).zom_transient_target;
        const field_name = comptime schema.fieldName(field_sel);
        const rec = try self.transientRecord(T, ref);
        const value = try codec.decode(T, rec.payload, self.arena());
        return @field(value, field_name);
    }

    /// Update one transient property (session-local; no transaction).
    pub fn setTransient(self: *Session, ref: anytype, comptime field_sel: anytype, value: anytype) Error!void {
        const T = @TypeOf(ref).zom_transient_target;
        const field_name = comptime schema.fieldName(field_sel);
        const a = self.arena();
        const rec = try self.transientRecord(T, ref);
        var current = try codec.decode(T, rec.payload, a);
        @field(current, field_name) = value;
        var payload: std.ArrayList(u8) = .empty;
        try codec.encode(T, a, &current, &payload);
        rec.payload = payload.items;
    }

    /// Explicitly destroy a transient before session end.
    pub fn destroyTransient(self: *Session, ref: anytype) Error!void {
        const T = @TypeOf(ref).zom_transient_target;
        _ = try self.transientRecord(T, ref);
        _ = self.transients.remove(ref.serial);
    }
};

fn le64(v: u64) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    return b;
}

/// Fill `buf` with OS entropy without dragging the `Io` interface into the
/// public API (spec deployment targets are Linux; development is macOS).
extern fn arc4random_buf(buf: *anyopaque, n: usize) void;
extern fn getrandom(buf: *anyopaque, n: usize, flags: c_uint) isize;

fn fillRandomBytes(buf: []u8) void {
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
