//! Database: durable identity namespace, authority over one SQLite file,
//! serial allocation, and commit-outcome lookup ("Runtime entities",
//! "Object identity — Allocation", "Commit outcomes and retries").

const std = @import("std");
const ids = @import("../model/ids.zig");
const schema = @import("../model/schema.zig");
const codec = @import("../model/codec.zig");
const registry_mod = @import("../model/registry.zig");
const sqlite = @import("../storage/sqlite.zig");
const entropy = @import("entropy.zig");
const Mutex = @import("mutex.zig").Mutex;
const EventLog = @import("../diagnostics/events.zig").EventLog;
const notifications_mod = @import("../events/notifications.zig");
const transaction_mod = @import("../transaction/transaction.zig");
const Transaction = transaction_mod.Transaction;
const schema_mod = @import("schema.zig");
const migration_mod = @import("migration.zig");
const le64 = schema_mod.le64;
const c = std.c;

const build_options = @import("zom_build_options");

/// Database-surface error set (open, storage, schema, limits).
pub const Error = error{
    SqliteVersionMismatch,
    FormatVersionMismatch,
    StorageError,
    OutOfMemory,
    KeyTooLong,
    ClassMismatch,
    // Argument-validation failure: a caller-supplied argument is out of
    // range or otherwise unusable (e.g. createDictRaw's key-kind range
    // check). ClassMismatch stays reserved for stored-vs-declared class
    // disagreement.
    InvalidArgument,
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

/// Number of conflict kinds (the conflict histogram's arity); kept in
/// sync with `types.ConflictKind` comptime so a new kind widens the
/// histogram automatically.
pub const conflict_kind_count = @typeInfo(transaction_mod.ConflictKind).@"enum".field_names.len;

/// On-disk format version written to meta at create time.
pub const format_version: u64 = 1;

/// Where structured database events are logged ("Trace
/// correlation"). Default: `<database path>.events.log`.
pub const EventLogChoice = union(enum) {
    default,
    off,
    path: []const u8,
};

/// Per-transaction resource limits ("Resource controls"). Every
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
    /// Maximum cascade expansion size at commit ("Resource
    /// controls": cascade size). A deletion whose cascade would stage
    /// more than this many additional object deletions fails with
    /// `CascadeLimitExceeded`. Default matches the pre-0.2 hard-coded
    /// constant (1000) — behaviour-identical, now operator-tunable.
    max_cascade: u64 = 1_000,
    /// Maximum server-side cursors opened by one transaction (spec
    /// "Resource controls": collection iterator count; "Remote
    /// transactions": cursor count). Every materializing membership /
    /// relationship / class-extent scan charges one — the typed
    /// iterators AND the Raw faces the wire uses — so a remote
    /// transaction's cursor count is bounded like every other resource.
    /// Point lookups (mk_get, dict_get, set_contains, read) do not open
    /// cursors and are covered by max_reads instead.
    max_iterators: u64 = 1_000,

    /// Preset for bulk-scan workloads (warm-up reads, exports, index
    /// builds): `max_reads` effectively unbounded so a class-extent
    /// stream (`streamInstances`) or a full-table walk is never capped
    /// by the default 100k read budget. Staged-write caps stay at the
    /// defaults — bulk WRITES still chunk under `max_staged_objects` /
    /// `max_staged_bytes` (see `loadChunked`).
    pub const scan_friendly: Limits = .{
        .max_reads = std.math.maxInt(u64),
        .max_duration_ms = 600_000, // 10 min: bulk scans are long
    };
};

/// Runtime diagnostic counters ("Diagnostics — Inspection API").
/// All fields are monotonic and in-memory; they describe the CURRENT
/// authority instance and reset on reopen (durable history lives in the
/// event log and `commit_outcomes`, not here). Counter updates ride the
/// paths that already hold the writer coordinator or queue locks, so no
/// counter has its own lock; reads go through `Database.inspect()`.
pub const Diagnostics = struct {
    /// Transactions begun (any mode) / completed via commit or
    /// validateOnly / aborted or otherwise discarded without a commit
    /// result. begin - completed - discarded = live transactions.
    txns_begun: u64 = 0,
    txns_completed: u64 = 0,
    txns_discarded: u64 = 0,
    /// Commits that produced a NEW durable commit sequence (not
    /// validateOnly, not idempotent replays).
    commits: u64 = 0,
    /// Conflict results returned by validation (per ConflictKind), plus
    /// every rollback through `rollbackConflict`. Indexed by
    /// `ConflictKind`.
    conflicts: [conflict_kind_count]u64 = @splat(0),
    /// Commit latency samples: EMA in nanoseconds (new = 7/8 old + 1/8
    /// sample; 0 until the first commit) and the total commit count it
    /// averages over.
    commit_latency_ema_ns: u64 = 0,
    commit_latency_samples: u64 = 0,
    /// Authoritative object reads recorded in read sets (edition or
    /// absence deps). Absence deps count too: an object probed and not
    /// found is an access the inspector should see.
    object_reads: u64 = 0,
    /// Collection revision dependencies recorded (coarse + fine-grained
    /// entry deps both count — a point read touches the collection).
    collection_reads: u64 = 0,
};

/// Fault-injection points for the crash/failure harness ("Crash
/// testing" scenarios of the 1.0 spec). `*_before_backend_commit` points roll back cleanly;
/// `after_backend_commit` leaves durable state committed but reports an
/// unknown outcome, which the application resolves via outcome lookup.
pub const FaultPoint = enum {
    none,
    /// Fail after validation, before any mutation is applied.
    before_apply,
    /// Fail after the first mutation is applied (partial apply test).
    during_apply,
    /// Fail mid-relationship-planning: at least one policy action
    /// (nullify or cascade expansion) has already staged transaction
    /// state when the failure fires (T-26).
    during_plan,
    /// Fail after everything is staged in the storage txn, before COMMIT.
    before_backend_commit,
    /// Fail after the durable COMMIT, before the result is returned.
    after_backend_commit,
};

/// Durability contract for commits ("Durability configuration" —
/// the configured contract is what INV-06 holds under; choosing NORMAL
/// here is the explicit recorded decision, not a silent weakening).
pub const Durability = enum {
    /// WAL + `synchronous=FULL`: every commit survives power loss
    /// (the default, and today's behaviour).
    full,
    /// WAL + `synchronous=NORMAL`: commits survive a PROCESS crash
    /// (WAL is consistent); a power loss may lose the most recent
    /// commits. For embedders whose source data can be replayed
    /// (index rebuilds, caches), where per-commit fsync dominates.
    normal,
};

/// Options for `Database.open` (limits, event log, fault points).
pub const OpenOptions = struct {
    event_log: EventLogChoice = .default,
    limits: Limits = .{},
    durability: Durability = .full,
};

/// Counter identity for auto-increment properties ("Metadata and
/// schema registry", `auto_increment`): (declaring class, property,
/// owner serial). Owner serial 0 is the global scope; scoped counters
/// use the `per` reference's serial. Serials are never reused (INV-02),
/// so an identity is stable forever. Inherited auto properties pass the
/// DECLARING class id, so base and subclass creates share a counter.
pub const AutoIdKey = struct {
    class_id: u64,
    property_id: u32,
    owner_serial: u64,
};

/// In-memory reserved range of one auto-id counter: values are handed
/// out from a durably reserved block (next..upto inclusive).
const AutoIdRange = struct { next: u64, upto: u64 };

/// How many counter values one durable reservation covers.
const auto_id_reserve: u64 = 64;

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
    /// `fault_once = true` arms for exactly ONE firing: the armed point
    /// clears itself as it fires (edge-triggered), so a harness can arm
    /// the next commit without a manual reset (or a watchdog).
    fault_point: FaultPoint = .none,
    fault_once: bool = false,
    /// Runtime relationship registry; register classes after open and
    /// before transactions to enable inverse maintenance, deletion
    /// policies, and reference validation for those classes.
    registry: registry_mod.Registry,
    /// Node-shared transient namespace ("Node-shared transients"):
    /// visible to all sessions of this node, lost when the node closes.
    shared_arena_state: std.heap.ArenaAllocator = undefined,
    shared_next_serial: u64 = ids.shared_serial_base,
    shared_transients: std.AutoHashMapUnmanaged(u64, Session.TransientRecord) = .empty,
    /// Scratch arena for the certifier (reset per certify call).
    certifier_scratch: std.heap.ArenaAllocator = undefined,
    /// Best-effort runtime notifications ("Notifications and events");
    /// bounded, delivered outside the writer coordinator.
    notifications: notifications_mod.DefaultQueue,
    certifier_counts: struct { objects: u64 = 0, edges: u64 = 0, collections: u64 = 0 } = .{},
    /// Structured event log for debugging; disabled unless it opens.
    event_log: EventLog = EventLog.disabled(),
    /// Prepared-statement cache for the WRITER connection's hot commit
    /// paths (guarded by `mutex`; SQL literals hash by content).
    stmt_cache: std.StringHashMapUnmanaged(sqlite.Stmt) = .empty,
    /// Diagnostic counters ("Diagnostics — Inspection API").
    /// Monotonic, in-memory, per-open (reset when the database reopens —
    /// they describe THIS authority instance, not database history).
    diag: Diagnostics = .{},
    /// Reserved ranges of auto-increment counters, keyed by counter
    /// identity (mirrors the serial reservation pattern; guarded by
    /// `mutex`). Lazy: a counter loads its durable high-water mark on
    /// first allocation after open.
    auto_id_ranges: std.AutoHashMapUnmanaged(AutoIdKey, AutoIdRange) = .empty,

    /// True when `point` is armed; a one-shot arm clears itself here
    /// (edge-triggered faults — see `fault_once`).
    pub fn takeFault(self: *Database, point: FaultPoint) bool {
        if (self.fault_point != point) return false;
        if (self.fault_once) {
            self.fault_point = .none;
            self.fault_once = false;
            self.event_log.log("fault_once_fired", "point={s}", .{@tagName(point)});
        }
        return true;
    }

    /// Open (or create) a database at `path`; registers schema, runs recovery.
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

        // Durability contract: WAL + synchronous=FULL|NORMAL per
        // OpenOptions.durability (FULL is the default; NORMAL trades
        // power-loss durability of recent commits for per-commit fsync,
        // spec "Durability configuration").
        try self.writer.exec("PRAGMA journal_mode=WAL;");
        try self.writer.exec(switch (options.durability) {
            .full => "PRAGMA synchronous=FULL;",
            .normal => "PRAGMA synchronous=NORMAL;",
        });
        try self.writer.exec("PRAGMA busy_timeout=5000;");

        // Structured event log (best-effort; failure to open disables it).
        // Opened BEFORE initOrRecover so schema-recovery events (e.g.
        // schema_migrate_outcomes_request_seq) reach the file; those early
        // lines carry the provisional incarnation 0 until the real one is
        // determined below.
        switch (options.event_log) {
            .off => {},
            .default => {
                const log_path = std.fmt.allocPrintSentinel(allocator, "{s}.events.log", .{path}, 0) catch return error.OutOfMemory;
                defer allocator.free(log_path);
                self.event_log = EventLog.open(log_path, 0);
            },
            .path => |lp| {
                const log_path = std.fmt.allocPrintSentinel(allocator, "{s}", .{lp}, 0) catch return error.OutOfMemory;
                defer allocator.free(log_path);
                self.event_log = EventLog.open(log_path, 0);
            },
        }

        try schema_mod.initOrRecover(self);
        self.event_log.incarnation = self.incarnation;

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

    /// Flush and close all connections; idempotent.
    pub fn close(self: *Database) void {
        if (self.closed) return;
        self.closed = true;
        self.event_log.logPlain("db_close");
        self.event_log.close();
        var cit = self.stmt_cache.valueIterator();
        while (cit.next()) |stmt| stmt.finalize();
        self.stmt_cache.deinit(self.allocator);
        self.auto_id_ranges.deinit(self.allocator);
        self.registry.deinit();
        self.shared_transients.deinit(self.shared_arena_state.allocator());
        self.shared_arena_state.deinit();
        self.certifier_scratch.deinit();
        self.notifications.deinit();
        self.writer.close();
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    /// Collect (forget) durable outcome records for `client_id` up to and
    /// including `upto_request_seq`. A durable rejection watermark is kept,
    /// so retries of collected or older requests are rejected and never
    /// re-executed ("Commit outcomes and retries — Retention").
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

    /// Allocate the next auto-increment value of one counter (spec
    /// "Auto-increment properties"): strictly monotone per scope,
    /// starting at 1, NEVER reused across abort/rollback/crash — the
    /// durable high-water mark in `auto_id_counters` advances before
    /// values are handed out, so only gaps can be lost, never reissued
    /// (extends the INV-02 philosophy).
    pub fn allocateAutoId(self: *Database, class_id: u64, property_id: u32, owner_serial: u64) Error!u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const key = AutoIdKey{ .class_id = class_id, .property_id = property_id, .owner_serial = owner_serial };
        const gop = self.auto_id_ranges.getOrPut(self.allocator, key) catch return error.OutOfMemory;
        if (!gop.found_existing or gop.value_ptr.next > gop.value_ptr.upto) {
            gop.value_ptr.* = try self.reserveAutoIdRangeLocked(key);
        }
        const value = gop.value_ptr.next;
        gop.value_ptr.next += 1;
        self.event_log.log(
            "auto_id_alloc",
            "class={d} prop={d} owner={d} value={d}",
            .{ class_id, property_id, owner_serial, value },
        );
        return value;
    }

    /// Advance one counter's durable high-water mark past `value`
    /// (explicit import at create, or migration priming via
    /// `primeAutoIdCounter`). Crash-safe: the durable row moves BEFORE
    /// the caller stages the explicit value, so it is never reissued —
    /// not even after a crash between the two. Reserved-but-unissued
    /// values at or below `value` are burned (gaps allowed). Values that
    /// cannot be represented durably (>= 2^63) are rejected.
    pub fn advanceAutoIdHwm(self: *Database, class_id: u64, property_id: u32, owner_serial: u64, value: u64) Error!void {
        if (value > std.math.maxInt(i64)) return error.StorageError;
        self.mutex.lock();
        defer self.mutex.unlock();
        const key = AutoIdKey{ .class_id = class_id, .property_id = property_id, .owner_serial = owner_serial };
        const current = try self.autoIdHwmLocked(key);
        if (value > current) {
            try self.durableSetAutoIdHwmLocked(key, value);
            self.event_log.log(
                "auto_id_bump",
                "class={d} prop={d} owner={d} upto={d}",
                .{ class_id, property_id, owner_serial, value },
            );
            // Keep any cached range consistent with the durable mark.
            if (self.auto_id_ranges.getPtr(key)) |range| {
                range.upto = value;
                if (range.next <= value) range.next = value + 1;
            }
        } else if (self.auto_id_ranges.getPtr(key)) |range| {
            // At or below the durable mark already, but never reissue an
            // explicit import: skip the in-memory cursor past it.
            if (value >= range.next) range.next = value + 1;
        }
    }

    /// Migration helper: prime one counter so future allocations start
    /// above `value` (re-importing pre-existing manually-numbered data
    /// primes its own counters; this covers the rest).
    pub fn primeAutoIdCounter(self: *Database, class_id: u64, property_id: u32, owner_serial: u64, value: u64) Error!void {
        return self.advanceAutoIdHwm(class_id, property_id, owner_serial, value);
    }

    fn reserveAutoIdRangeLocked(self: *Database, key: AutoIdKey) Error!AutoIdRange {
        const current = try self.autoIdHwmLocked(key);
        const new_upto = current + auto_id_reserve;
        try self.durableSetAutoIdHwmLocked(key, new_upto);
        self.event_log.log(
            "auto_id_reserve",
            "class={d} prop={d} owner={d} upto={d}",
            .{ key.class_id, key.property_id, key.owner_serial, new_upto },
        );
        return .{ .next = current + 1, .upto = new_upto };
    }

    fn autoIdHwmLocked(self: *Database, key: AutoIdKey) Error!u64 {
        var stmt = try self.writer.prepare(
            "SELECT reserved_upto FROM auto_id_counters WHERE class_id = ? AND property_id = ? AND owner_serial = ?;",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(key.class_id));
        try stmt.bindInt(2, @intCast(key.property_id));
        try stmt.bindInt(3, @intCast(key.owner_serial));
        if (try stmt.step() != .row) return 0;
        return @intCast(@max(stmt.columnInt(0), 0));
    }

    fn durableSetAutoIdHwmLocked(self: *Database, key: AutoIdKey, upto: u64) Error!void {
        try self.writer.exec("BEGIN IMMEDIATE;");
        errdefer self.writer.exec("ROLLBACK;") catch {};
        var stmt = try self.writer.prepare(
            "INSERT OR REPLACE INTO auto_id_counters(class_id, property_id, owner_serial, reserved_upto) VALUES(?, ?, ?, ?);",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(key.class_id));
        try stmt.bindInt(2, @intCast(key.property_id));
        try stmt.bindInt(3, @intCast(key.owner_serial));
        try stmt.bindInt(4, @intCast(upto));
        const step = try stmt.step();
        std.debug.assert(step == .done);
        try self.writer.exec("COMMIT;");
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
    ///
    /// Contract: payload-only classes work unregistered, but REGISTER
    /// EVERY PERSISTENT CLASS — relationships (inverses, member-key
    /// dictionaries), deletion policies, inheritance casts, and
    /// commit-time reference validation resolve through the registry;
    /// an unregistered relationship field fails the commit with
    /// InvalidReference. Subclasses require their ancestors registered
    /// first (ParentNotRegistered).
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
            if (rel.member_key_property_ids.len != 0) {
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
            // Condition gate (INV-09, certifier §9 direction 2): a member
            // whose condition does not hold on its COMMITTED payload has
            // no index row — matches applyMemberKeyIndex's post-commit
            // evaluation, so a restart cannot resurrect a released slot.
            if (rel.condition) |cd| {
                const ck = (vt.key_of(vt, row.payload, &.{cd.property_id}, a) catch continue) orelse continue;
                if (!std.mem.eql(u8, ck, cd.expected_key)) continue; // condition false: not indexed
            }
            const key = (vt.key_of(vt, row.payload, rel.member_key_property_ids, a) catch continue) orelse continue;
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

    /// The shared transient of type T on this database, if one exists
    /// (shared transients are node-lifetime: a restart loses them).
    /// Discovery by type removes hand-rolled global handle tables in
    /// consumers (the till pattern).
    pub fn sharedTransient(self: *Database, comptime T: type) ?ids.TransientRef(T) {
        const def = comptime schema.classDefOf(T);
        var it = self.shared_transients.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.class_id == def.class_id) {
                return ids.TransientRef(T){ .serial = e.key_ptr.* };
            }
        }
        return null;
    }

    /// The shared transient of type T, creating it with `init` when this
    /// database has none yet.
    pub fn sharedTransientOrCreate(self: *Database, comptime T: type, init: T) Error!ids.TransientRef(T) {
        if (self.sharedTransient(T)) |ref| return ref;
        return try self.createSharedTransient(T, init);
    }

    /// Read one field of a node-shared transient by ref + field selector.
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

    /// Write one field of a node-shared transient (visibility: immediate, non-transactional).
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

    /// Snapshot inspection ("Diagnostics — Inspection API").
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

        // ---- Diagnostics extension (v0.2 Implementation-status gap):
        // ---- the remaining P1 MUST inspection points.

        /// BEGIN DEFERRED snapshot position of a transaction begun right
        /// now — effectively the current committed sequence. Callers
        /// compare their own transaction's `snapshot_seq` against it to
        /// age their snapshot (spec: "Snapshot age").
        snapshot_seq_current: u64,
        /// Transactions begun / completed / discarded since open
        /// (begin - completed - discarded = live transactions).
        txns_begun: u64,
        txns_completed: u64,
        txns_discarded: u64,
        /// Durable commits since open (new commit sequences only).
        commits: u64,
        /// Conflict results since open, one bucket per `ConflictKind`
        /// (declaration order).
        conflicts: [conflict_kind_count]u64,
        /// Exponentially-weighted commit latency (nanoseconds; 0 = no
        /// commit yet) and the number of commits it averages over.
        commit_latency_ema_ns: u64,
        commit_latency_samples: u64,
        /// Authoritative object reads / collection revision deps recorded
        /// since open.
        object_reads: u64,
        collection_reads: u64,
        /// Notification backlog: queued-but-undelivered entries, live
        /// subscriber count, and whether the queue ever overflowed since
        /// open (the resync latch may have been cleared by a dispatch).
        notification_backlog: u64,
        notification_subscribers: u32,
        notification_ever_overflowed: bool,
        /// Storage status: WAL log pages, checkpointed (backfilled)
        /// pages, and freelist pages (spec: "Storage checkpoint status").
        wal_log_pages: u64,
        wal_checkpointed_pages: u64,
        freelist_pages: u64,
        /// Offline/online migration state: 0 = idle. Non-zero = the row
        /// count of the `migration_shadow` staging table (rows pending
        /// activation), i.e. migration preparation in flight.
        migration_shadow_rows: u64,
    };

    /// Introspection snapshot (counts, extents, registry state).
    pub fn inspect(self: *Database) Error!Inspection {
        self.mutex.lock();
        defer self.mutex.unlock();
        // The queue counters are read under the queue's own lock (they
        // live on a different lock than the writer coordinator).
        const backlog = self.notifications.backlogLen();
        const subs = self.notifications.subscriberCount();
        const ever = self.notifications.everOverflowed();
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

            .snapshot_seq_current = try self.readMetaU64("commit_seq") orelse 0,
            .txns_begun = self.diag.txns_begun,
            .txns_completed = self.diag.txns_completed,
            .txns_discarded = self.diag.txns_discarded,
            .commits = self.diag.commits,
            .conflicts = self.diag.conflicts,
            .commit_latency_ema_ns = self.diag.commit_latency_ema_ns,
            .commit_latency_samples = self.diag.commit_latency_samples,
            .object_reads = self.diag.object_reads,
            .collection_reads = self.diag.collection_reads,
            .notification_backlog = backlog,
            .notification_subscribers = subs,
            .notification_ever_overflowed = ever,
            // PRAGMA wal_checkpoint(PASSIVE) -> (busy, log, checkpointed);
            // a PASSIVE checkpoint here is bounded and leaves the WAL
            // intact (it only backfills pages already committed).
            .wal_log_pages = try self.pragmaU64("wal_checkpoint(PASSIVE)", 1),
            .wal_checkpointed_pages = try self.pragmaU64("wal_checkpoint(PASSIVE)", 2),
            .freelist_pages = try self.pragmaU64("freelist_count", 0),
            .migration_shadow_rows = try self.countRows("migration_shadow"),
        };
    }

    /// Read one integer out of a pragma result row (`col`-indexed).
    fn pragmaU64(self: *Database, pragma: []const u8, col: usize) Error!u64 {
        const sql = try std.fmt.allocPrintSentinel(self.allocator, "PRAGMA {s};", .{pragma}, 0);
        defer self.allocator.free(sql);
        var stmt = try self.writer.prepare(sql);
        defer stmt.finalize();
        const step = try stmt.step();
        std.debug.assert(step == .row);
        return @intCast(@max(stmt.columnInt(@intCast(col)), 0));
    }

    fn readMetaU64(self: *Database, key: []const u8) Error!?u64 {
        var stmt = try self.writer.prepare("SELECT value FROM meta WHERE key = ?;");
        defer stmt.finalize();
        try stmt.bindText(1, key);
        if (try stmt.step() != .row) return null;
        const blob = stmt.columnBlob(0);
        if (blob.len != 8) return error.StorageError;
        return std.mem.readInt(u64, blob[0..8], .little);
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

    /// One migration step (offline DDL or online-prepared rewrite).
    pub const MigrationStep = migration_mod.MigrationStep;
    /// Ordered plan taking the schema to a target layout version.
    pub const MigrationPlan = migration_mod.MigrationPlan;

    /// Offline schema migration; see migration.zig (logic); contract was
    /// the 1.0 spec's "Schema evolution".
    pub fn migrateSchema(self: *Database, plan: MigrationPlan) Error!void {
        return migration_mod.migrateSchema(self, plan);
    }

    /// Online preparation, phase 1: bounded shadow transforms.
    pub fn migrationShadowStep(self: *Database, plan: MigrationPlan, max_rows: u32) Error!u64 {
        return migration_mod.migrationShadowStep(self, plan, max_rows);
    }

    /// Online preparation, phase 2: atomic activation.
    pub fn migrationActivate(self: *Database, plan: MigrationPlan) Error!void {
        return migration_mod.migrationActivate(self, plan);
    }

    /// Change-notification batch (stream consumer face).
    pub const ChangeBatch = struct {
        sequence: u64,
        incarnation: u64,
        schema_epoch: u64,
        changed_serials: []u64, // alloc-owned
        deleted_serials: []u64,
        changed_collections: []u64,
        /// Class ids whose extent changed ("Change stream":
        /// changed_extent_ids). Batches written before the column existed
        /// read as empty.
        changed_extents: []u64,
        roots_changed: bool,
    };

    /// Read ordered durable change batches after `since` ("Distributed
    /// coherency — Change stream"). Caller frees slices with `alloc`.
    pub fn getChanges(self: *Database, alloc: std.mem.Allocator, since: u64, max: u32) ![]ChangeBatch {
        self.mutex.lock();
        defer self.mutex.unlock();
        var out: std.ArrayList(ChangeBatch) = .empty;
        errdefer out.deinit(alloc);

        var stmt = try self.writer.prepare(
            "SELECT sequence, incarnation, schema_epoch, changed_serials, deleted_serials, changed_collections, roots_changed, changed_extents FROM change_batches WHERE sequence > ? ORDER BY sequence LIMIT ?;",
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
                .changed_extents = try decodeSerials(alloc, stmt.columnBlob(7)),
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

    /// One change-stream outbox record (ordered, durable).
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

    /// Explicit thaw protocol ("Advanced cache policies"): immutable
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

    /// Define a descriptor-backed dynamic property ("Dynamic
    /// properties"). Applications re-declare descriptors at startup,
    /// alongside registerClass; values persist in object payloads.
    pub fn defineDynamicProperty(self: *Database, desc: registry_mod.DynamicPropertyDesc) Error!void {
        try self.registry.defineDynamicProperty(desc);
        self.event_log.log("dynamic_property_define", "class_id={d} property_id={d} kind={s}", .{ desc.class_id, desc.property_id, @tagName(desc.kind) });
    }

    /// Register a descriptor-defined class (runtime-facsimile Stage
    /// 1): a class with no native struct, laid out by runtime
    /// descriptors — the JADE .scm loader's target surface. Payload
    /// operations go through the raw face (createRaw/readRaw/
    /// updateRaw/allInstancesRaw) and getDynamic/setDynamic.
    pub fn registerDynamicClass(self: *Database, desc: registry_mod.DynamicClassDesc) Error!void {
        try self.registry.registerDynamicClass(desc);
        self.event_log.log("dynamic_class_register", "class_id={d} name={s} props={d} rels={d} parent={d}", .{
            desc.class_id, desc.name, desc.properties.len, desc.relationships.len, desc.parent_class_id,
        });
    }

    /// Run the logical certifier (read-only). Caller owns the report and
    /// must call `report.deinit()`.
    pub fn certify(self: *Database, alloc: std.mem.Allocator) !@import("../diagnostics/certifier.zig").Report {
        _ = self.certifier_scratch.reset(.retain_capacity);
        self.certifier_counts = .{};
        return @import("../diagnostics/certifier.zig").certify(self, alloc);
    }

    /// Operator-facing repair mode ("Repairs"): build the repair
    /// plan from a certifier pass. Read-only; requires `opts.authorized`.
    pub fn planRepairs(
        self: *Database,
        alloc: std.mem.Allocator,
        opts: @import("../diagnostics/repair.zig").Options,
    ) !@import("../diagnostics/repair.zig").Plan {
        _ = self.certifier_scratch.reset(.retain_capacity);
        return @import("../diagnostics/repair.zig").planRepairs(self, alloc, opts);
    }

    /// Operator-facing repair mode ("Repairs"): apply a plan with
    /// backup-or-waiver, transactionally, then re-certify. Requires
    /// `opts.authorized`. Caller owns the outcome (`outcome.deinit()`).
    pub fn applyRepairs(
        self: *Database,
        alloc: std.mem.Allocator,
        plan: *const @import("../diagnostics/repair.zig").Plan,
        opts: @import("../diagnostics/repair.zig").Options,
    ) !@import("../diagnostics/repair.zig").Outcome {
        _ = self.certifier_scratch.reset(.retain_capacity);
        return @import("../diagnostics/repair.zig").applyRepairs(self, alloc, plan, opts);
    }

    /// Reachability analysis ("Garbage collection": the future
    /// reachability tool). READ-ONLY — reports unreachable-object
    /// candidates; never deletes. Caller owns the report and must call
    /// `report.deinit()`.
    pub fn analyzeReachability(
        self: *Database,
        alloc: std.mem.Allocator,
        opts: @import("../diagnostics/reachability.zig").Options,
    ) !@import("../diagnostics/reachability.zig").Report {
        const report = try @import("../diagnostics/reachability.zig").analyze(self, alloc, opts);
        self.event_log.log(
            "reachability_scan",
            "objects={d} collections={d} unreachable={d} detached_collections={d} under_orphans={d} roots={d} frozen={d} edges={d}",
            .{
                report.objects_total,
                report.collections_total,
                report.unreachable_objects.len,
                report.detached_collections.len,
                report.unreachable_collections_under_orphans.len,
                report.roots_considered,
                report.frozen_considered,
                report.edges_walked,
            },
        );
        return report;
    }

    /// Consistent backup ("Backup"): SQLite's VACUUM INTO produces a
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

    /// Remove `path` if it exists (missing file is success). libc
    /// `unlink` — the runtime's public API stays free of the Zig 0.17
    /// `Io` interface (the event-log precedent), and unlink exists on
    /// every supported platform. Callers decide staleness policy; the
    /// repair flow uses this to replace a previous `<db>.repair.bak`.
    pub fn removeFileIfExists(self: *Database, path: []const u8) Error!void {
        const z = std.fmt.allocPrintSentinel(self.allocator, "{s}", .{path}, 0) catch return error.OutOfMemory;
        defer self.allocator.free(z);
        if (c.unlink(z.ptr) == 0) {
            self.event_log.log("file_removed", "path={s}", .{path});
        } else if (c.errno(-1) != .NOENT) {
            self.event_log.log("file_remove_failed", "path={s} errno={d}", .{ path, @backingInt(c.errno(-1)) });
            return error.StorageError;
        }
    }

    /// Fork/clone ("Database copies and restores" — the SECOND
    /// restore mode, distinct from recovery restore): produce a copy of
    /// this database at `dest_path` carrying a NEW database identity.
    /// Every database-qualified reference inside object payloads is
    /// rewritten to the new identity, so the clone is a self-consistent
    /// lineage: its Oids equal the source's serials under the new db_id,
    /// and a ref taken from the SOURCE database no longer resolves in the
    /// clone (`WrongDatabase`) — the two lineages are independent, per the
    /// spec's rule that two writable authorities must not serve one
    /// lineage. `dest_path` must not exist. The source keeps running
    /// uninterrupted (the copy is a VACUUM INTO snapshot, then a
    /// transactional rewrite of the COPY only).
    pub fn forkTo(self: *Database, allocator: std.mem.Allocator, dest_path: []const u8) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.event_log.log("fork_start", "dest={s}", .{dest_path});

        {
            var stmt = try self.writer.prepare("VACUUM INTO ?;");
            defer stmt.finalize();
            try stmt.bindText(1, dest_path);
            _ = try stmt.step();
        }

        // Open the copy on its own connection and rebase its identity.
        // The clone is NOT the running authority: raw storage access via
        // sqlite.Conn, then verified by a plain Database.open by the
        // caller (that open bumps the clone's incarnation normally).
        const dest_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{dest_path}, 0);
        defer allocator.free(dest_z);
        var clone = try sqlite.Conn.open(dest_z);
        defer clone.close();
        try clone.exec("BEGIN IMMEDIATE;");
        errdefer clone.exec("ROLLBACK;") catch {};

        var new_id: ids.DatabaseId = undefined;
        entropy.fillRandomBytes(&new_id);

        // Every payload's references move to the new identity. Serials,
        // editions, derived tables, change history all carry over as-is:
        // this is one lineage renamed, not a re-derivation.
        {
            var scan = try clone.prepare("SELECT serial, payload FROM objects;");
            defer scan.finalize();
            var updates: std.ArrayList(struct { serial: u64, payload: []u8 }) = .empty;
            defer {
                for (updates.items) |u| allocator.free(u.payload);
                updates.deinit(allocator);
            }
            while (try scan.step() == .row) {
                const payload = scan.columnBlob(1);
                const rebased = try codec.rebaseReferences(allocator, payload, self.db_id, new_id);
                if (rebased.ptr == payload.ptr) continue; // no references
                try updates.append(allocator, .{
                    .serial = @intCast(@max(scan.columnInt(0), 0)),
                    .payload = @constCast(rebased),
                });
            }
            // rebaseReferences returns a fresh allocation, so nothing here
            // references statement memory: the writes below are safe while
            // `scan` is still open (its defer releases it).
            for (updates.items) |u| {
                var upd = try clone.prepare("UPDATE objects SET payload = ? WHERE serial = ?;");
                defer upd.finalize();
                try upd.bindBlob(1, u.payload);
                try upd.bindInt(2, @intCast(u.serial));
                _ = try upd.step();
            }
        }

        var id_bytes: [16]u8 = new_id;
        {
            var put = try clone.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES('database_id', ?);");
            defer put.finalize();
            try put.bindBlob(1, &id_bytes);
            _ = try put.step();
        }
        try clone.exec("COMMIT;");

        self.event_log.log("fork", "dest={s}", .{dest_path});
    }

    /// Convenience: open a session bound to this database.
    /// Bulk-create helper (embedder fast path): create `count` new
    /// instances of `T`, chunked so every transaction stays under this
    /// database's staging limits (`max_staged_objects` /
    /// `max_staged_bytes`), each chunk its own durable commit. A chunk
    /// refused with `ResourceLimitExceeded` is halved and retried (down
    /// to one row). `build` turns (context, index, scratch arena) into a
    /// row value. Returns the number of rows created.
    pub fn loadChunked(
        self: *Database,
        comptime T: type,
        arena: std.mem.Allocator,
        count: usize,
        context: anytype,
        comptime build: fn (context: @TypeOf(context), i: usize, scratch: std.mem.Allocator) transaction_mod.Error!T,
    ) transaction_mod.Error!usize {
        var created_total: usize = 0;
        var start: usize = 0;
        var chunk: usize = @max(1, @min(self.limits.max_staged_objects, 10_000));
        while (start < count) {
            const end = @min(start + chunk, count);
            var chunk_session = self.session();
            defer chunk_session.deinit();
            var tx = try chunk_session.begin(.read_write);
            defer tx.deinit();
            var i = start;
            var staged_bytes: usize = 0;
            var limit_hit = false;
            while (i < end) : (i += 1) {
                const value = try build(context, i, tx.arena());
                _ = tx.create(T, value) catch |e| switch (e) {
                    error.ResourceLimitExceeded => {
                        limit_hit = true;
                        break;
                    },
                    else => return e,
                };
                staged_bytes += 1;
            }
            if (limit_hit and i > start) {
                // Partial chunk staged: commit what fits, then shrink the
                // window for the rest.
                _ = try tx.commit();
                created_total += i - start;
                start = i;
                chunk = @max(1, chunk / 2);
                continue;
            }
            if (limit_hit) {
                // A single row overflows the budget: the limits make bulk
                // load impossible; surface it.
                return error.ResourceLimitExceeded;
            }
            switch (try tx.commit()) {
                .committed => {
                    created_total += end - start;
                    start = end;
                },
                .conflict => return error.StorageError, // fresh bulk rows cannot conflict (empty read set); impossible
            }
            _ = arena;
        }
        return created_total;
    }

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
    /// Session-local transient namespace ("Process-local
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
    /// they never enter durable storage ("Object lifetime").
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
