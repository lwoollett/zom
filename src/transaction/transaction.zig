//! Snapshot transactions with serializable optimistic validation
//! ("Transaction semantics" and "Commit protocol").
//!
//! Core semantics:
//!   - reads come from a private snapshot (own SQLite read connection
//!     established at begin) merged with the transaction-local overlay;
//!   - every authoritative read records a dependency (INV-16), including
//!     failed lookups (absence of an OID);
//!   - writes are staged privately (INV-04) and applied atomically with
//!     validation in one durable storage transaction (INV-05);
//!   - conflicts are returned as values (`CommitResult.conflict`), never as
//!     silent reruns.

const std = @import("std");
const ids = @import("../model/ids.zig");
const schema = @import("../model/schema.zig");
const codec = @import("../model/codec.zig");
const sqlite = @import("../storage/sqlite.zig");
const database = @import("../runtime/database.zig");
const coll = @import("../collection/collections.zig");
const registry_mod = @import("../model/registry.zig");
const types = @import("types.zig");
const iterators = @import("iterators.zig");
const staging = @import("staging.zig");
const commit_mod = @import("commit.zig");

/// Transaction mode: `read_only` or `read_write`.
pub const Mode = types.Mode;
/// types.Error carries every transaction-layer failure; InvalidArgument
/// (argument-validation failures, e.g. createDictRaw's key-kind range
/// check) lives there alongside ClassMismatch, which stays reserved for
/// stored-vs-declared class disagreement.
pub const Error = types.Error;
/// Exhaustive serialization-conflict taxonomy.
pub const ConflictKind = types.ConflictKind;
/// Serialization-conflict value returned by `commit`.
pub const Conflict = types.Conflict;
/// One property assignment inside a `Conflict` report.
pub const AssignedProp = types.AssignedProp;
/// Serial assigned by a raw (class-id) create.
pub const RawCreateResult = types.RawCreateResult;
/// Success info: commit sequence + assigned ids.
pub const Committed = types.Committed;
/// `commit` outcome: committed info or a conflict value.
pub const CommitResult = types.CommitResult;
/// Client idempotency key: same key replays the stored outcome.
pub const RequestKey = types.RequestKey;
const StagedObject = types.StagedObject;
/// Create-time flag: object becomes frozen (immutable).
pub const flag_immutable = types.flag_immutable;
const Mutation = types.Mutation;
const RootWrite = types.RootWrite;
const StagedEvent = types.StagedEvent;
/// Iterator over a persistent set.
pub const SetIterator = iterators.SetIterator;
/// One key/member pair from a `DictIterator`.
pub const DictEntry = iterators.DictEntry;
/// Iterator over a persistent dictionary.
pub const DictIterator = iterators.DictIterator;
/// Iterator over a persistent sequence.
pub const SeqIterator = iterators.SeqIterator;
const Resolved = staging.Resolved;
const requireMutable = staging.requireMutable;

const State = enum { active, committed, aborted };

pub const Transaction = struct {
    db: *database.Database,
    mode: Mode,
    state: State = .active,

    arena_state: std.heap.ArenaAllocator,
    alloc: std.mem.Allocator,

    /// Private snapshot read connection. Closed at commit/abort.
    read_conn: ?sqlite.Conn,
    snapshot_seq: u64,
    schema_epoch: u64,

    /// serial -> expected edition (0 = absent). Absence of an entry means
    /// "not read". INV-16: every authoritative read lands here.
    read_set: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    /// Open payload streams (streamInstances). An abandoned stream holds
    /// a prepared statement on `read_conn` — tracked here so deinit can
    /// finalize it (an unfinished stream must never leak).
    open_streams: std.ArrayList(?*PayloadStream) = .empty,

    created: std.AutoHashMapUnmanaged(u64, StagedObject) = .empty,
    updated: std.AutoHashMapUnmanaged(u64, StagedObject) = .empty,
    deleted: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Class of each staged deletion (notification detail; 0 unknown).
    deleted_classes: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    request_key: ?RequestKey = null,

    // Resource limits ("Resource controls"), copied at begin.
    limits: database.Limits = .{},
    begin_ms: i64 = 0,
    /// Server-execution bracket (dispatch's `execute_method`): the
    /// wall-clock ms the CURRENT method body may run (the descriptor's
    /// `max_duration_ms`), with the time its caller already waited
    /// before dispatch subtracted; null outside method execution. The
    /// body's durationBudgetMs() reports the MIN of this and the
    /// transaction-remaining budget — the enforcement check after the
    /// body compares the same pair, so a body that honors its
    /// durationBudgetMs() readings is never refused by the post-hoc
    /// duration check (the cooperative-bail contract, spec "Resource
    /// controls": server-execution time).
    method_deadline_ms: ?i64 = null,
    staged_bytes: u64 = 0,
    iterators_opened: u64 = 0,

    // Collections (P0): reads record revision dependencies; writes stage
    // deltas applied as `snapshot - removes + adds` at commit.
    collection_read_set: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    collection_deltas: std.AutoHashMapUnmanaged(u64, coll.CollectionDelta) = .empty,
    created_collections: std.AutoHashMapUnmanaged(u64, coll.CollectionMeta) = .empty,
    /// MULTI-member dynamic references (dict-typed attrs holding many
    /// members — JADE shared-dict semantics): an ORDERED op log
    /// replayed over the committed edge set at read and apply time
    /// (adds land as relationship_id-0 edges under the attr's
    /// property id).
    dynamic_member_ops: std.ArrayListUnmanaged(types.DynamicMemberOp) = .empty,
    /// Validated owned-collection attaches (S4.1), produced by the
    /// commit walk (`commit.validateOwnedCollections`) and applied as
    /// the collections owner-column writes.
    owned_attaches: std.ArrayListUnmanaged(types.OwnedAttach) = .empty,
    /// Every collection serial a collection-valued property slot HELD
    /// during this transaction (S4.1): same-tx intermediates that never
    /// reach a committed payload still die when displaced — recorded at
    /// the set site (mutation-site capture, not coalescing).
    owned_slot_values: std.AutoHashMapUnmanaged(types.SlotKey, std.ArrayListUnmanaged(u64)) = .empty,
    deleted_collections: std.AutoHashMapUnmanaged(u64, void) = .empty,

    // Named roots: reads depend on the root-directory revision.
    root_dep: ?u64 = null,
    root_writes: std.ArrayList(RootWrite) = .empty,

    // Derived inverse reads depend on per-target reference-edge versions
    // ("dependency_versions"): serial -> expected version, 0 = none.
    edge_read_set: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    // Class-extent reads (`allInstances`) depend on per-class
    // live-instance versions ("Read set": enumerate class):
    // class_id -> expected version, 0 = none. Bumped for the class and
    // every ancestor whenever a commit creates or deletes an instance,
    // so concurrent membership changes conflict.
    class_read_set: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    /// Class ids whose EXTENT changed in this transaction (subclass +
    /// every walked ancestor, exactly the ids `bumpClassExtentVersions`
    /// bumped). Recorded into the durable change batch as
    /// `changed_extent_ids` ("Distributed coherency — Change
    /// stream") so remote consumers see membership-changing commits
    /// without re-deriving class ids from payloads. Arena-owned.
    changed_extents: std.AutoHashMapUnmanaged(u64, void) = .empty,

    // Fine-grained collection deps (P3 "finer-grained collection conflict
    // tracking"): "coll-LE ++ canonical-key bytes" -> expected member
    // serial (0 = absent). Point reads validate exactly the entry read;
    // iteration and counts keep the coarse collection-revision dep.
    entry_read_set: std.StringHashMapUnmanaged(u64) = .empty,

    // Durable outbox events staged by this transaction ("Notifications
    // and events"): persisted atomically with the commit; rollback drops.
    events: std.ArrayList(StagedEvent) = .empty,

    /// Record a fine-grained dependency on one collection entry: the
    /// expected member under this key ("" key = set membership of one
    /// member; 0 = absent).
    fn recordEntryDep(self: *Transaction, coll_serial: u64, key: []const u8, expected_member: u64) Error!void {
        const a = self.arena();
        var kb: std.ArrayList(u8) = .empty;
        var b8: [8]u8 = undefined;
        std.mem.writeInt(u64, &b8, coll_serial, .little);
        try kb.appendSlice(a, &b8);
        try kb.appendSlice(a, key);
        try self.entry_read_set.put(a, kb.items, expected_member);
    }

    /// Collection metadata WITHOUT the coarse revision dependency (used by
    /// fine-grained point reads, which validate the entry instead).
    fn collectionMetaNoDep(self: *Transaction, serial: u64) Error!?coll.CollectionMeta {
        if (self.deleted_collections.contains(serial)) return null;
        if (self.created_collections.get(serial)) |meta| return meta;
        const conn = self.read_conn.?;
        var stmt = try conn.prepare(
            "SELECT element_class_id, key_kind, unique_keys, revision FROM collections WHERE serial = ?;",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(serial));
        if (try stmt.step() != .row) return null;
        return .{
            .element_class_id = @intCast(@max(stmt.columnInt(0), 0)),
            .key_kind = @fromBackingInt(@intCast(std.math.clamp(stmt.columnInt(1), 0, 4))),
            .unique_keys = stmt.columnInt(2) != 0,
            .revision = @intCast(@max(stmt.columnInt(3), 0)),
        };
    }

    fn chargeIterator(self: *Transaction) Error!void {
        self.iterators_opened += 1;
        if (self.iterators_opened > self.limits.max_iterators) {
            self.db.event_log.log("resource_limit", "limit=iterators count={d} max={d}", .{ self.iterators_opened, self.limits.max_iterators });
            return error.ResourceLimitExceeded;
        }
    }

    /// Begin a transaction without a Session handle (remote authority use).
    pub fn beginUnowned(db: *database.Database, mode: Mode) !Transaction {
        return beginInternal(db, mode);
    }

    /// Begin a transaction on a session (overlay: read-your-writes).
    pub fn begin(session: *database.Session, mode: Mode) !Transaction {
        const db = session.db;
        return beginInternal(db, mode);
    }

    fn beginInternal(db: *database.Database, mode: Mode) !Transaction {
        var conn = try sqlite.Conn.open(db.path);
        errdefer conn.close();
        // BEGIN DEFERRED: the snapshot starts at the first read below.
        try conn.exec("BEGIN DEFERRED;");
        errdefer conn.exec("ROLLBACK;") catch {};

        const seq = try staging.readMetaU64(conn, "commit_seq") orelse return error.StorageError;

        var arena_state = std.heap.ArenaAllocator.init(db.allocator);
        errdefer arena_state.deinit();

        db.event_log.log("txn_begin", "mode={s} snapshot_seq={d}", .{ @tagName(mode), seq });
        db.diag.txns_begun += 1;
        return .{
            .db = db,
            .mode = mode,
            .arena_state = arena_state,
            .alloc = undefined,
            .read_conn = conn,
            .snapshot_seq = seq,
            .schema_epoch = db.schema_epoch,
            .limits = db.limits,
            .begin_ms = @import("../diagnostics/events.zig").wallClockMillis(),
        };
    }
    /// End the transaction without applying anything. Idempotent with
    /// `deinit`; invalidates all transaction-owned views.
    pub fn abort(self: *Transaction) void {
        if (self.read_conn) |conn| {
            conn.exec("ROLLBACK;") catch {};
            conn.close();
            self.read_conn = null;
        }
        if (self.state == .active) {
            self.state = .aborted;
            // Inspection diagnostics: a transaction still active at abort
            // never produced a commit result (conflict rollback, expiry,
            // explicit abort, or plain deinit-without-commit). Commit
            // paths that already finalised the state are not counted
            // here — completed/discarded never double-count.
            self.db.diag.txns_discarded += 1;
            self.db.event_log.logPlain("txn_abort");
        }
    }

    /// Release all transaction resources. Must be called exactly once.
    pub fn deinit(self: *Transaction) void {
        self.abort();
        // Abandoned payload streams: finalize their statements before the
        // read connection is torn down by the session (abort above does
        // not touch per-stream statements).
        for (self.open_streams.items) |s| {
            const stream = s orelse continue; // slot already deinit'd
            stream.slot_ptr = null;
            stream.deinit();
        }
        self.open_streams.deinit(self.arena());
        self.read_set.deinit(self.arena());
        self.created.deinit(self.arena());
        self.updated.deinit(self.arena());
        self.deleted.deinit(self.arena());
        self.deleted_classes.deinit(self.arena());
        self.collection_read_set.deinit(self.arena());
        self.collection_deltas.deinit(self.arena());
        self.created_collections.deinit(self.arena());
        self.owned_attaches.deinit(self.arena());
        self.owned_slot_values.deinit(self.arena());
        self.deleted_collections.deinit(self.arena());
        self.root_writes.deinit(self.arena());
        self.edge_read_set.deinit(self.arena());
        self.class_read_set.deinit(self.arena());
        self.entry_read_set.deinit(self.arena());
        self.events.deinit(self.arena());
        self.arena_state.deinit();
    }

    /// The transaction's scratch allocator. Valid until the transaction
    /// is deinited (commit/abort do not free it), so typed method bodies,
    /// seed loaders, and other mid-transaction code can build temporary
    /// key arrays / candidate lists here instead of borrowing the
    /// caller's output allocator.
    pub fn arena(self: *Transaction) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    /// Remaining wall-clock budget (ms) before a duration check fires:
    /// the MIN of (a) the transaction's commit-expiry budget (spec
    /// "Resource controls": duration — commit fails `TransactionExpired`)
    /// and (b) the CURRENT method body's descriptor budget (spec
    /// "Resource controls": server-execution time — the post-hoc
    /// enforcement check refuses the body's output and aborts the
    /// transaction) when a body is executing. (a) alone outside method
    /// execution. Saturates at 0 — never negative, so a clock step
    /// backwards reads as the full budget, not a wrap. Long bodies
    /// (server execution) can poll this and bail EARLY with a partial
    /// result: work started after the budget is gone can never commit,
    /// and a body that finishes past its descriptor budget has its
    /// output refused anyway — returning a well-formed partial keeps
    /// the transaction alive and the caller informed.
    pub fn durationBudgetMs(self: *Transaction) u64 {
        const now = @import("../diagnostics/events.zig").wallClockMillis();
        const age_ms: u64 = @intCast(@max(now - self.begin_ms, 0));
        var budget: u64 = if (age_ms >= self.limits.max_duration_ms) 0 else self.limits.max_duration_ms - age_ms;
        if (self.method_deadline_ms) |deadline| {
            const bracked_ms: u64 = @intCast(@max(deadline - now, 0));
            if (bracked_ms < budget) budget = bracked_ms;
        }
        return budget;
    }

    fn requireActive(self: *Transaction) Error!void {
        if (self.state != .active) return error.TransactionClosed;
        if (self.read_conn == null) return error.TransactionClosed;
    }

    fn requireWrite(self: *Transaction) Error!void {
        if (self.mode != .read_write) return error.WriteToReadOnly;
    }

    /// Attach an idempotency key to this transaction's next commit.
    /// Must be called before `commit` and only for write transactions.
    pub fn setRequestKey(self: *Transaction, key: RequestKey) Error!void {
        try self.requireActive();
        try self.requireWrite();
        self.request_key = key;
    }

    // ---- object operations ------------------------------------------------

    /// Create a persistent object; visible immediately within this
    /// transaction (read-your-writes). The serial is burned even if the
    /// transaction aborts (never reused).
    pub fn create(self: *Transaction, comptime T: type, init: T) Error!ids.Ref(T) {
        try self.requireActive();
        try self.requireWrite();
        const a = self.arena();

        const def = comptime schema.classDefOf(T);
        var value: T = init;
        // Auto-increment properties assign at create (spec
        // "Auto-increment properties"): 0 in the init payload means
        // "assign me"; a non-zero value is an explicit import whose
        // counter's durable high-water mark advances BEFORE staging
        // (crash-safe, never reissued). Scope refs must be present.
        inline for (comptime registry_mod.mergedAutoProps(T)) |ap| {
            var owner: u64 = 0;
            if (comptime ap.scope_field) |sf| {
                const SV = @field(value, sf);
                const ST = @FieldType(T, sf);
                owner = if (comptime @typeInfo(ST) == .optional)
                    (if (SV) |ref| ref.oid.serial else return error.AutoIdScopeRequired)
                else
                    SV.oid.serial;
            }
            const cur = @field(value, ap.field);
            if (cur == 0) {
                const v = try self.allocAutoIdValue(ap.class_id, ap.property_id, owner);
                const FT = @FieldType(T, ap.field);
                @field(value, ap.field) = if (comptime ap.signed) @as(FT, @intCast(v)) else @as(FT, v);
            } else if (cur > 0) {
                const v: u64 = if (comptime ap.signed) @intCast(cur) else cur;
                try self.bumpAutoIdValue(ap.class_id, ap.property_id, owner, v);
            }
            // Negative explicit i64 imports are accepted as-is: they sit
            // below any counter range, so no high-water advance applies.
        }
        var payload: std.ArrayList(u8) = .empty;
        try codec.encode(T, a, &value, &payload);

        try staging.checkStagedLimits(self, payload.items.len);
        const serial = self.db.allocateSerial() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.StorageError,
        };
        errdefer {} // serial intentionally burned on failure

        self.staged_bytes += payload.items.len;
        try self.created.put(a, serial, .{
            .class_id = def.class_id,
            .layout_version = def.layout_version,
            .payload = payload.items,
            .base_edition = 0,
        });
        return ids.Ref(T).fromOid(.{ .database_id = self.db.db_id, .serial = serial });
    }

    /// Resolve the authoritative current view of `ref`'s object within this
    /// transaction (overlay first, then snapshot) and record the read
    /// dependency. Unknown-class resolution is rejected (T-04).
    fn resolve(self: *Transaction, comptime T: type, ref: ids.Ref(T)) Error!Resolved {
        try self.requireActive();
        if (!std.mem.eql(u8, &ref.oid.database_id, &self.db.db_id)) {
            return error.WrongDatabase;
        }
        const serial = ref.oid.serial;
        if (serial >= ids.shared_serial_base) {
            // Transient handles (session-local and node-shared) live in a
            // disjoint namespace and can never resolve as persistent
            // objects (INV-14).
            return error.LifetimeViolation;
        }
        const a = self.arena();

        if (self.deleted.contains(serial)) return error.NotFound;

        if (self.created.get(serial)) |staged| {
            return self.checkClass(T, staging.stagedToResolved(staged));
        }
        if (self.updated.get(serial)) |staged| {
            return self.checkClass(T, staging.stagedToResolved(staged));
        }

        const conn = self.read_conn.?;
        var stmt = try conn.prepare(
            "SELECT class_id, layout_version, edition, flags, payload FROM objects WHERE serial = ?;",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(serial));
        const step_res = try stmt.step();
        if (step_res != .row) {
            // Absent: record the absence dependency (INV-16), then fail.
            try self.read_set.put(a, serial, 0);
            return error.NotFound;
        }
        const edition: u64 = @intCast(@max(stmt.columnInt(2), 0));
        try self.read_set.put(a, serial, edition);
        self.db.diag.object_reads += 1;
        if (self.read_set.count() > self.limits.max_reads) {
            self.db.event_log.log("resource_limit", "limit=reads count={d} max={d}", .{ self.read_set.count(), self.limits.max_reads });
            return error.ResourceLimitExceeded;
        }

        const resolved = Resolved{
            .class_id = @intCast(@max(stmt.columnInt(0), 0)),
            .layout_version = @intCast(std.math.clamp(stmt.columnInt(1), 0, std.math.maxInt(u32))),
            .edition = edition,
            .flags = @intCast(std.math.clamp(stmt.columnInt(3), 0, std.math.maxInt(u32))),
            .payload = try a.dupe(u8, stmt.columnBlob(4)),
        };
        return self.checkClass(T, resolved);
    }

    fn checkClass(self: *Transaction, comptime T: type, r: Resolved) Error!Resolved {
        const def = comptime schema.classDefOf(T);
        if (r.class_id == def.class_id) {
            if (r.layout_version != def.layout_version) return error.SchemaMismatch;
            return r;
        }
        // Polymorphic read: the object's actual class may be a subclass
        // of T ("Inheritance"). The stored layout belongs to the
        // subclass, so the version check applies only on the exact path.
        if (self.db.registry.isSubclassOf(r.class_id, def.class_id)) return r;
        return error.ClassMismatch;
    }

    /// Read one property. Compile-time checked against the class descriptor.
    /// Returned string slices are owned by the transaction arena and remain
    /// valid until the transaction ends.
    pub fn get(self: *Transaction, ref: anytype, comptime field_sel: anytype) Error!GetFieldT(
        @TypeOf(ref).zom_ref_target,
        field_sel,
    ) {
        const T = @TypeOf(ref).zom_ref_target;
        const field_name = comptime schema.fieldName(field_sel);
        comptime {
            const def = schema.classDefOf(T);
            for (def.props) |p| {
                if (std.mem.eql(u8, p.name, field_name)) break;
            } else {
                @compileError(@typeName(T) ++ " has no zom property \"" ++ field_name ++ "\"");
            }
        }
        const r = try self.resolve(T, ref);
        const value = try codec.decode(T, r.payload, self.arena());
        return @field(value, field_name);
    }

    /// Read the current edition of the object: its last modifying commit
    /// sequence, or 0 for objects created but not yet committed in this
    /// transaction.
    pub fn readEdition(self: *Transaction, ref: anytype) Error!u64 {
        const T = @TypeOf(ref).zom_ref_target;
        const r = try self.resolve(T, ref);
        return r.edition;
    }

    /// Runtime-checked downcast ("Inheritance"): resolves the
    /// object's ACTUAL class and returns a typed ref to `Sub` when it is
    /// `Sub` or a subclass of `Sub`; null when it is not.
    pub fn cast(self: *Transaction, ref: anytype, comptime Sub: type) Error!?ids.Ref(Sub) {
        const r = try staging.resolveSerial(self, ref.oid.serial);
        const want = comptime schema.classDefOf(Sub).class_id;
        if (!self.db.registry.isSubclassOf(r.class_id, want)) return null;
        return ids.Ref(Sub).fromOid(.{ .database_id = self.db.db_id, .serial = ref.oid.serial });
    }

    /// True when the object's actual class is `T` or a subclass of `T`.
    pub fn instanceOf(self: *Transaction, ref: anytype, comptime T: type) Error!bool {
        const r = try staging.resolveSerial(self, ref.oid.serial);
        return self.db.registry.isSubclassOf(r.class_id, comptime schema.classDefOf(T).class_id);
    }

    /// Freeze an object: durable immutability ("Advanced cache
    /// policies"). Frozen objects reject every mutation until an explicit
    /// authority-level thaw (`Database.thaw`).
    pub fn freeze(self: *Transaction, ref: anytype) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const serial = ref.oid.serial;
        const r = try staging.resolveSerial(self, serial);
        if (r.flags & flag_immutable != 0) return; // already frozen
        const staged = StagedObject{
            .class_id = r.class_id,
            .layout_version = r.layout_version,
            .payload = r.payload,
            .base_edition = r.edition,
            .flags = r.flags | flag_immutable,
        };
        const a = self.arena();
        if (self.created.getPtr(serial)) |slot| {
            slot.flags |= flag_immutable;
            return;
        }
        try self.updated.put(a, serial, staged);
        self.db.event_log.log("object_freeze", "serial={d}", .{serial});
    }

    /// Serial-based freeze (remote authority use).
    pub fn freezeSerial(self: *Transaction, serial: u64) Error!void {
        return self.freeze(.{ .oid = .{ .database_id = self.db.db_id, .serial = serial } });
    }

    /// Update one property. Updating an existing object establishes its base
    /// edition (recorded as a read dependency) even if it was never read.
    /// A no-op assignment (identical payload) does not stage an update and
    /// therefore does not advance the edition.
    pub fn set(self: *Transaction, ref: anytype, comptime field_sel: anytype, value: anytype) Error!void {
        const field_name = comptime schema.fieldName(field_sel);
        const T = @TypeOf(ref).zom_ref_target;
        const def = comptime schema.classDefOf(T);
        const prop_id = comptime blk: {
            for (def.props) |p| {
                if (std.mem.eql(u8, p.name, field_name)) break :blk p.id;
            }
            @compileError(@typeName(T) ++ " has no zom property \"" ++ field_name ++ "\"");
        };
        // Auto-increment properties are immutable after create (spec
        // "Auto-increment properties"): deterministic error, not a
        // conflict (AGENTS rule 6).
        inline for (comptime registry_mod.mergedAutoProps(T)) |ap| {
            if (comptime std.mem.eql(u8, ap.field, field_name)) return error.AutoIdImmutable;
        }
        try self.requireActive();
        try self.requireWrite();
        const serial = ref.oid.serial;
        const a = self.arena();

        // Resolve establishes the base-edition dependency.
        const r = try self.resolve(T, ref);
        try requireMutable(r.flags);

        var payload: std.ArrayList(u8) = .empty;
        if (r.class_id == def.class_id) {
            var current = try codec.decode(T, r.payload, a);
            @field(current, field_name) = value;
            try codec.encode(T, a, &current, &payload);
            // Static fields re-encoded; descriptor-backed dynamic properties
            // are spliced through from the previous payload.
            payload.items = @constCast(try staging.preserveDynamicProps(self, def.class_id, r.payload, payload.items));
        } else {
            // Subclass instance written through a base-typed ref: splice
            // the property's canonical bytes into the ACTUAL payload.
            // Decoding as T and re-encoding would drop the subclass's
            // own properties (class change by stealth, spec "Inheritance").
            const FT = @FieldType(T, field_name);
            const parts = try codec.encodePropertyParts(FT, @as(FT, value), a);
            payload.items = try codec.replaceProperty(a, r.payload, prop_id, parts.tag, parts.value);
        }
        if (std.mem.eql(u8, payload.items, r.payload)) {
            return;
        }
        // Ownership endpoints reject cycles at mutation time (T-18).
        if (comptime isOwnershipField(T, schema.fieldName(field_sel))) {
            const VT = @TypeOf(value);
            const maybe_oid: ?ids.Oid = if (@typeInfo(VT) == .optional)
                (if (value) |v| v.oid else null)
            else
                value.oid;
            if (maybe_oid) |oid| {
                try self.checkOwnershipCycle(
                    serial,
                    oid.serial,
                    comptime registry_mod.relIdOf(T, field_sel),
                );
            }
        }
        try staging.checkStagedLimits(self, payload.items.len);
        self.staged_bytes += payload.items.len;

        // S4.1: a collection-valued slot's held values are recorded at
        // the mutation site — same-tx intermediates must die when
        // displaced even though no committed payload ever shows them.
        {
            const FT = @FieldType(T, field_name);
            const CoreFT = comptime blk: {
                if (@typeInfo(FT) == .optional) break :blk @typeInfo(FT).optional.child;
                break :blk FT;
            };
            if (comptime ids.isCollectionRefType(CoreFT)) {
                try staging.recordOwnedSlotValue(self, serial, prop_id, r.payload, payload.items);
            }
        }

        const staged = StagedObject{
            .class_id = r.class_id,
            .layout_version = r.layout_version,
            .payload = payload.items,
            .base_edition = r.edition,
            .flags = r.flags,
        };
        if (self.created.getPtr(serial)) |slot| {
            const kept_flags = slot.flags;
            slot.* = staged;
            slot.flags = kept_flags;
            return;
        }
        try self.updated.put(a, serial, staged);
    }

    /// Delete a persistent object. Deleting an object created in this same
    /// transaction discards it (its serial is still burned) and routes the
    /// serial through the commit-time planner, so same-transaction
    /// referrers receive full cascade / nullify / restrict semantics.
    /// Deleting a snapshot object records the read dependency first.
    pub fn delete(self: *Transaction, ref: anytype) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const T = @TypeOf(ref).zom_ref_target;
        const serial = ref.oid.serial;

        if (self.created.contains(serial)) {
            // Owned collections die with their owner (S4.1): capture
            // from the staged payload before the slot is discarded.
            var cls: u64 = 0;
            if (self.created.get(serial)) |slot| {
                cls = slot.class_id;
                try staging.discardOwnedCollections(self, serial, slot.class_id, slot.payload);
            }
            _ = self.created.remove(serial);
            // An object created and deleted in this transaction is never
            // persisted; no absence dependency can be violated because
            // its serial is never reused. Its staged collection memberships
            // must not commit either (dangling member rows otherwise do —
            // caught by the generative reference model).
            staging.purgeStagedMemberAdds(self, serial);
            // The serial is routed through `deleted` so the commit-time
            // planner gives it the SAME deletion semantics as a committed
            // object (zom_issues #1): same-tx children referencing it via
            // cascade are discarded with it, nullify children are cleared,
            // restrict referrers fail the commit. Without this, children
            // created in this transaction committed as orphans.
            try self.deleted.put(self.arena(), serial, {});
            try self.deleted_classes.put(self.arena(), serial, cls);
            return;
        }

        const r = try self.resolve(T, ref); // records dependency; fails if absent
        try requireMutable(r.flags);
        // Owned collections die with their owner (S4.1); `r` resolves
        // the final read-your-writes payload, so replaces this tx are
        // covered too.
        try staging.discardOwnedCollections(self, serial, r.class_id, r.payload);
        _ = self.updated.remove(serial);
        try self.deleted.put(self.arena(), serial, {});
        try self.deleted_classes.put(self.arena(), serial, r.class_id);
    }

    // ---- collections ------------------------------------------------------

    /// Read a collection's metadata within this transaction's snapshot and
    /// record the revision dependency (INV-16: counts, ranges, and empty
    /// collections all depend on the revision). Null when absent.
    fn collectionMeta(self: *Transaction, serial: u64) Error!?coll.CollectionMeta {
        if (self.deleted_collections.contains(serial)) return null;
        if (self.created_collections.get(serial)) |meta| {
            return meta;
        }
        const conn = self.read_conn.?;
        var stmt = try conn.prepare(
            "SELECT element_class_id, key_kind, unique_keys, revision FROM collections WHERE serial = ?;",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(serial));
        if (try stmt.step() != .row) {
            try self.collection_read_set.put(self.arena(), serial, 0);
            return null;
        }
        const revision: u64 = @intCast(@max(stmt.columnInt(3), 0));
        try self.collection_read_set.put(self.arena(), serial, revision);
        self.db.diag.collection_reads += 1;
        return .{
            .element_class_id = @intCast(@max(stmt.columnInt(0), 0)),
            .key_kind = @fromBackingInt(@intCast(std.math.clamp(stmt.columnInt(1), 0, 4))),
            .unique_keys = stmt.columnInt(2) != 0,
            .revision = revision,
        };
    }

    fn collectionDelta(self: *Transaction, serial: u64, meta: coll.CollectionMeta) Error!*coll.CollectionDelta {
        const a = self.arena();
        if (self.collection_deltas.getPtr(serial)) |d| return d;
        try self.collection_deltas.put(a, serial, .{ .base_revision = meta.revision });
        return self.collection_deltas.getPtr(serial).?;
    }

    fn encodeKeyBytes(self: *Transaction, comptime K: type, key: K) Error![]const u8 {
        const a = self.arena();
        if (K == []const u8) {
            if (key.len > coll.max_key_len) return error.KeyTooLong;
            return a.dupe(u8, key);
        }
        var buf: [8]u8 = undefined;
        const enc = coll.encodeKey(K, key, &buf);
        return a.dupe(u8, enc);
    }

    /// Kind-checked metadata WITHOUT recording the coarse revision
    /// dependency (fine-grained point operations validate the exact entry
    /// instead; write paths validate collection existence at commit).
    fn checkCollectionNoDep(
        self: *Transaction,
        comptime expect_kind: coll.KeyKind,
        serial: u64,
    ) Error!coll.CollectionMeta {
        const meta = (try self.collectionMetaNoDep(serial)) orelse return error.NotFound;
        if (meta.key_kind != expect_kind) return error.ClassMismatch;
        return meta;
    }

    /// Validate that a collection handle matches the runtime metadata
    /// (element class and key kind) before staging operations.
    fn checkCollection(
        self: *Transaction,
        comptime expect_kind: coll.KeyKind,
        serial: u64,
    ) Error!coll.CollectionMeta {
        const meta = (try self.collectionMeta(serial)) orelse return error.NotFound;
        if (meta.key_kind != expect_kind) return error.ClassMismatch;
        return meta;
    }

    /// Create a persistent set of `T`.
    pub fn createSet(self: *Transaction, comptime T: type) Error!coll.SetRef(T) {
        try self.requireActive();
        try self.requireWrite();
        const def = comptime schema.classDefOf(T);
        const serial = self.db.allocateSerial() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.StorageError,
        };
        const meta: coll.CollectionMeta = .{
            .element_class_id = def.class_id,
            .key_kind = .set,
            .unique_keys = true,
            .revision = 0,
        };
        try self.created_collections.put(self.arena(), serial, meta);
        _ = try self.collectionDelta(serial, meta);
        self.db.event_log.log("collection_create", "serial={d} kind=set class_id={d}", .{ serial, def.class_id });
        return coll.SetRef(T).fromOid(.{ .database_id = self.db.db_id, .serial = serial });
    }

    /// Create a persistent dictionary `K -> Ref(T)`.
    pub fn createDict(self: *Transaction, comptime T: type, comptime K: type) Error!coll.DictRef(T, K) {
        return self.createDictUnique(T, K, true);
    }

    /// Dictionary allowing several members under one key (iteration orders
    /// by key, then member serial).
    pub fn createDictMulti(self: *Transaction, comptime T: type, comptime K: type) Error!coll.DictRef(T, K) {
        return self.createDictUnique(T, K, false);
    }

    fn createDictUnique(self: *Transaction, comptime T: type, comptime K: type, unique: bool) Error!coll.DictRef(T, K) {
        try self.requireActive();
        try self.requireWrite();
        const def = comptime schema.classDefOf(T);
        const serial = self.db.allocateSerial() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.StorageError,
        };
        const meta: coll.CollectionMeta = .{
            .element_class_id = def.class_id,
            .key_kind = comptime coll.KeyTypeFor(K),
            .unique_keys = unique,
            .revision = 0,
        };
        try self.created_collections.put(self.arena(), serial, meta);
        _ = try self.collectionDelta(serial, meta);
        self.db.event_log.log("collection_create", "serial={d} kind=dict unique={any} class_id={d}", .{ serial, unique, def.class_id });
        return coll.DictRef(T, K).fromOid(.{ .database_id = self.db.db_id, .serial = serial });
    }

    /// Delete a collection object (entries and membership are purged
    /// atomically with the commit).
    pub fn deleteCollection(self: *Transaction, collection: anytype) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const serial = collection.oid.serial;
        if (self.created_collections.contains(serial)) {
            _ = self.created_collections.remove(serial);
            _ = self.collection_deltas.remove(serial);
            return;
        }
        _ = try self.collectionMeta(serial) orelse return error.NotFound;
        _ = self.collection_deltas.remove(serial);
        try self.deleted_collections.put(self.arena(), serial, {});
    }

    /// Add a member to a set (idempotent).
    pub fn setAdd(self: *Transaction, set_handle: anytype, member: anytype) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const H = @TypeOf(set_handle);
        comptime if (H.zom_collection != .set) @compileError("setAdd expects a SetRef");
        const T = H.zom_element;
        _ = try self.resolve(T, member); // class check + edition dependency
        const serial = set_handle.oid.serial;
        const meta = try self.checkCollection(.set, serial);
        const d = try self.collectionDelta(serial, meta);
        try d.ops.append(self.arena(), .{ .add = .{ .key = "", .member = member.oid.serial } });
    }

    /// Remove a member from a set.
    pub fn setRemove(self: *Transaction, set_handle: anytype, member: anytype) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const H = @TypeOf(set_handle);
        comptime if (H.zom_collection != .set) @compileError("setRemove expects a SetRef");
        const T = H.zom_element;
        _ = try self.resolve(T, member);
        const serial = set_handle.oid.serial;
        const meta = try self.checkCollection(.set, serial);
        const d = try self.collectionDelta(serial, meta);
        try d.ops.append(self.arena(), .{ .remove = .{ .key = "", .member = member.oid.serial } });
    }

    /// Set membership test.
    pub fn setContains(self: *Transaction, set_handle: anytype, member: anytype) Error!bool {
        try self.requireActive();
        const serial = set_handle.oid.serial;
        _ = try self.checkCollectionNoDep(.set, serial);
        const snap_present = try self.entryExistsSnapshot(serial, "", member.oid.serial);
        var result = snap_present;
        if (self.collection_deltas.get(serial)) |d| {
            const m = member.oid.serial;
            for (d.ops.items) |op| {
                switch (op) {
                    .add => |ad| {
                        if (ad.member == m) result = true;
                    },
                    .remove => |r| {
                        if (r.member) |rm| {
                            if (rm == m) result = false;
                        } else if (r.key.len == 0) {
                            result = false; // remove-everything (sets: unused)
                        }
                    },
                }
            }
        }
        // Fine-grained dependency on the COMMITTED entry (pre-overlay): a
        // transaction's own staged writes must not conflict with themselves.
        try self.recordEntryDep(serial, "", if (snap_present) member.oid.serial else 0);
        return result;
    }

    fn entryExistsSnapshot(self: *Transaction, coll_serial: u64, key: []const u8, member: u64) Error!bool {
        const conn = self.read_conn.?;
        var stmt = try conn.prepare(
            "SELECT 1 FROM collection_entries WHERE collection_serial = ? AND key = ? AND member_serial = ?;",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(coll_serial));
        try stmt.bindBlob(2, key);
        try stmt.bindInt(3, @intCast(member));
        return try stmt.step() == .row;
    }

    /// Materialized, deterministic set iteration (snapshot merged with
    /// transaction-local deltas, ordered by member serial). The member
    /// slices are owned by the transaction arena.
    pub fn setIter(self: *Transaction, set_handle: anytype) Error!SetIterator(@TypeOf(set_handle).zom_element) {
        try self.requireActive();
        try self.chargeIterator();
        const serial = set_handle.oid.serial;
        _ = try self.checkCollection(.set, serial);
        const a = self.arena();
        var members: std.ArrayList(u64) = .empty;
        {
            const conn = self.read_conn.?;
            var stmt = try conn.prepare(
                "SELECT member_serial FROM collection_entries WHERE collection_serial = ?;",
            );
            defer stmt.finalize();
            try stmt.bindInt(1, @intCast(serial));
            while (try stmt.step() == .row) {
                try members.append(a, @intCast(@max(stmt.columnInt(0), 0)));
            }
        }
        if (self.collection_deltas.get(serial)) |d| {
            for (d.ops.items) |op| {
                switch (op) {
                    .add => |ad| {
                        var present = false;
                        for (members.items) |m| {
                            if (m == ad.member) present = true;
                        }
                        if (!present) try members.append(a, ad.member);
                    },
                    .remove => |r| {
                        if (r.member) |rm| {
                            var i: usize = 0;
                            while (i < members.items.len) : (i += 1) {
                                if (members.items[i] == rm) {
                                    _ = members.orderedRemove(i);
                                    break;
                                }
                            }
                        }
                    },
                }
            }
        }
        std.mem.sort(u64, members.items, {}, std.sort.asc(u64));
        return .{ .db_id = self.db.db_id, .members = members.items, .i = 0 };
    }

    /// Number of members in a set.
    pub fn setCount(self: *Transaction, set_handle: anytype) Error!u64 {
        var it = try self.setIter(set_handle);
        _ = &it;
        return it.members.len;
    }

    /// Insert-only dictionary put (existing key = conflict value).
    pub fn dictPut(self: *Transaction, dict_handle: anytype, key: anytype, member: anytype) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const H = @TypeOf(dict_handle);
        comptime if (H.zom_collection != .dict) @compileError("dictPut expects a DictRef");
        const T = H.zom_element;
        const K = H.zom_key;
        _ = try self.resolve(T, member); // class check + edition dependency
        const serial = dict_handle.oid.serial;
        const meta = try self.checkCollection(comptime coll.KeyTypeFor(K), serial);
        if (meta.element_class_id != comptime schema.classDefOf(T).class_id) return error.ClassMismatch;
        const kb = try self.encodeKeyBytes(K, key);
        if (meta.unique_keys) {
            // INSERT-ONLY ("Uniqueness policy semantics", decided
            // 2026-12-03): a put of a key that holds a DIFFERENT member —
            // in the final staged/snapshot state — conflicts immediately.
            // Re-keying is explicit: dictRemove then dictPut. Re-putting
            // the SAME member is an idempotent no-op (stages nothing).
            const held = try self.dictGet(dict_handle, key);
            if (held) |h| {
                if (h.oid.serial != member.oid.serial) return error.DuplicateKey;
                return; // same member on the same key: nothing to stage
            }
        }
        const d = try self.collectionDelta(serial, meta);
        try d.ops.append(self.arena(), .{ .add = .{ .key = kb, .member = member.oid.serial } });
    }

    /// Remove a key from a dictionary.
    pub fn dictRemove(self: *Transaction, dict_handle: anytype, key: anytype) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const H = @TypeOf(dict_handle);
        comptime if (H.zom_collection != .dict) @compileError("dictRemove expects a DictRef");
        const K = H.zom_key;
        const serial = dict_handle.oid.serial;
        const meta = try self.checkCollectionNoDep(comptime coll.KeyTypeFor(K), serial);
        const kb = try self.encodeKeyBytes(K, key);
        const d = try self.collectionDelta(serial, meta);
        try d.ops.append(self.arena(), .{ .remove = .{ .key = kb, .member = null } });
    }

    /// Look up a key; null when absent.
    pub fn dictGet(self: *Transaction, dict_handle: anytype, key: anytype) Error!?ids.Ref(@TypeOf(dict_handle).zom_element) {
        try self.requireActive();
        const H = @TypeOf(dict_handle);
        const T = H.zom_element;
        const K = H.zom_key;
        const serial = dict_handle.oid.serial;
        _ = try self.checkCollectionNoDep(comptime coll.KeyTypeFor(K), serial);
        const kb = try self.encodeKeyBytes(K, key);
        const snap_member: ?u64 = try self.firstMemberSnapshot(serial, kb);
        var result: ?u64 = snap_member;
        if (self.collection_deltas.get(serial)) |d| {
            for (d.ops.items) |op| {
                switch (op) {
                    .add => |ad| {
                        if (std.mem.eql(u8, ad.key, kb)) result = ad.member;
                    },
                    .remove => |r| {
                        if (!std.mem.eql(u8, r.key, kb)) continue;
                        if (r.member) |rm| {
                            if (result == rm) result = null;
                        } else {
                            result = null;
                        }
                    },
                }
            }
        }
        // Fine-grained dependency on the COMMITTED entry (pre-overlay).
        try self.recordEntryDep(serial, kb, snap_member orelse 0);
        if (result) |m| return ids.Ref(T).fromOid(.{ .database_id = self.db.db_id, .serial = m });
        return null;
    }

    fn firstMemberSnapshot(self: *Transaction, coll_serial: u64, key: []const u8) Error!?u64 {
        const conn = self.read_conn.?;
        var stmt = try conn.prepare(
            "SELECT member_serial FROM collection_entries WHERE collection_serial = ? AND key = ? ORDER BY member_serial LIMIT 1;",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(coll_serial));
        try stmt.bindBlob(2, key);
        if (try stmt.step() != .row) return null;
        return @intCast(@max(stmt.columnInt(0), 0));
    }

    /// Materialized, deterministic dictionary iteration: snapshot entries
    /// merged with transaction-local deltas, ordered by canonical key bytes
    /// then member serial. Entries live in the transaction arena.
    pub fn dictIter(self: *Transaction, dict_handle: anytype) Error!DictIterator(@TypeOf(dict_handle).zom_element, @TypeOf(dict_handle).zom_key) {
        try self.requireActive();
        try self.chargeIterator();
        const H = @TypeOf(dict_handle);
        const T = H.zom_element;
        const K = H.zom_key;
        const serial = dict_handle.oid.serial;
        _ = try self.checkCollection(comptime coll.KeyTypeFor(K), serial);
        const a = self.arena();
        var raw: std.ArrayList(coll.Entry) = .empty;
        {
            const conn = self.read_conn.?;
            var stmt = try conn.prepare(
                "SELECT key, member_serial FROM collection_entries WHERE collection_serial = ? ORDER BY key, member_serial;",
            );
            defer stmt.finalize();
            try stmt.bindInt(1, @intCast(serial));
            while (try stmt.step() == .row) {
                const key_bytes = stmt.columnBlob(0);
                if (key_bytes.len > coll.max_key_len) return error.CorruptionDetected;
                try raw.append(a, .{
                    .key = try a.dupe(u8, key_bytes),
                    .member = @intCast(@max(stmt.columnInt(1), 0)),
                });
            }
        }
        if (self.collection_deltas.get(serial)) |d| {
            for (d.ops.items) |op| {
                switch (op) {
                    .add => |ad| {
                        // Upsert: exact duplicates are idempotent; key
                        // replacement comes from the remove-all op that
                        // unique puts stage in front of every add.
                        var present = false;
                        for (raw.items) |e| {
                            if (std.mem.eql(u8, e.key, ad.key) and e.member == ad.member) {
                                present = true;
                                break;
                            }
                        }
                        if (!present) try raw.append(a, ad);
                    },
                    .remove => |r| {
                        var i: usize = 0;
                        while (i < raw.items.len) {
                            const e = raw.items[i];
                            const key_match = std.mem.eql(u8, e.key, r.key);
                            const member_match = r.member == null or r.member.? == e.member;
                            if (key_match and member_match) {
                                _ = raw.orderedRemove(i);
                            } else {
                                i += 1;
                            }
                        }
                    },
                }
            }
        }
        std.mem.sort(coll.Entry, raw.items, {}, coll.entryLess);
        var entries = try a.alloc(DictEntry(T, K), raw.items.len);
        for (raw.items, 0..) |e, i| {
            entries[i] = .{
                .key = try coll.decodeKey(K, e.key),
                .member = ids.Ref(T).fromOid(.{ .database_id = self.db.db_id, .serial = e.member }),
            };
        }
        return .{ .entries = entries, .i = 0 };
    }

    /// Number of entries in a dictionary.
    pub fn dictCount(self: *Transaction, dict_handle: anytype) Error!u64 {
        var it = try self.dictIter(dict_handle);
        _ = &it;
        return it.entries.len;
    }

    // ---- derived inverses ---------------------------------------------------
    // Inverses are computed from the authoritative reference-edge inventory
    // (INV-09); reads record a dependency on the target's edge version so
    // concurrent reference changes conflict (INV-16).

    fn recordEdgeDep(self: *Transaction, target_serial: u64) Error!void {
        const conn = self.read_conn.?;
        var stmt = try conn.prepare("SELECT version FROM ref_edge_versions WHERE serial = ?;");
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(target_serial));
        const version: u64 = if (try stmt.step() == .row)
            @intCast(@max(stmt.columnInt(0), 0))
        else
            0;
        try self.edge_read_set.put(self.arena(), target_serial, version);
    }

    /// Iterate the inverse of one relationship: every `Source` whose
    /// `field_sel` reference is `target_ref`. Deterministic serial order.
    pub fn inverseOf(
        self: *Transaction,
        target_ref: anytype,
        comptime Source: type,
        comptime field_sel: anytype,
    ) Error!SetIterator(Source) {
        try self.requireActive();
        try self.chargeIterator();
        const rel_id = comptime registry_mod.relIdOf(Source, field_sel);
        const target = target_ref.oid.serial;
        try self.recordEdgeDep(target);

        const a = self.arena();
        const members = try self.inverseMembersRaw(target, rel_id, a);
        std.mem.sort(u64, members.items, {}, std.sort.asc(u64));
        return .{ .db_id = self.db.db_id, .members = members.items, .i = 0 };
    }

    /// Count edges of a declared inverse relationship.
    pub fn inverseCount(self: *Transaction, target_ref: anytype, comptime Source: type, comptime field_sel: anytype) Error!u64 {
        var it = try self.inverseOf(target_ref, Source, field_sel);
        _ = &it;
        return it.members.len;
    }

    /// Test an inverse-relationship edge.
    pub fn inverseContains(self: *Transaction, target_ref: anytype, member: anytype, comptime Source: type, comptime field_sel: anytype) Error!bool {
        var it = try self.inverseOf(target_ref, Source, field_sel);
        _ = &it;
        while (it.next()) |entry| {
            if (entry.member.oid.serial == member.oid.serial) return true;
        }
        return false;
    }

    // ---- class-extent scans ----------------------------------------------
    // `allInstances` enumerates every live instance of a class — including
    // registered-subclass instances — without requiring a member-key
    // dictionary or a collection ("Read set": enumerate class). The
    // dependency is the class-extent version token, bumped in the same
    // commit that creates or deletes an instance, so concurrent
    // membership changes conflict deterministically.

    /// Record a class-extent dependency: the CURRENT COMMITTED version of
    /// the class's live-instance token, read on the snapshot connection
    /// (never the write overlay — AGENTS rule 5).
    fn recordClassDep(self: *Transaction, class_id: u64) Error!void {
        const conn = self.read_conn.?;
        var stmt = try conn.prepare("SELECT version FROM class_instance_versions WHERE class_id = ?;");
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(class_id));
        const version: u64 = if (try stmt.step() == .row)
            @intCast(@max(stmt.columnInt(0), 0))
        else
            0;
        try self.class_read_set.put(self.arena(), class_id, version);
        if (self.class_read_set.count() > self.limits.max_reads) {
            return error.ResourceLimitExceeded;
        }
    }

    /// Every live instance of `T` in deterministic serial order, including
    /// instances of registered subclasses (base-typed extent). Reflects
    /// the transaction's staged final state (read-your-writes): instances
    /// created earlier in this transaction appear; instances deleted in it
    /// do not. Records a class-extent dependency: a concurrent commit that
    /// creates or deletes an instance of `T` (or a subclass) conflicts
    /// this transaction with `.instance_conflict`.
    pub fn allInstances(self: *Transaction, comptime T: type) Error!SetIterator(T) {
        const def = comptime schema.classDefOf(T);
        const members = try self.allInstancesRaw(def.class_id, self.arena());
        return .{ .db_id = self.db.db_id, .members = members, .i = 0 };
    }

    /// Number of live instances of `T` (same dependency semantics as
    /// `allInstances`).
    pub fn allInstancesCount(self: *Transaction, comptime T: type) Error!u64 {
        var it = try self.allInstances(T);
        _ = &it;
        return it.members.len;
    }

    /// Class-extent scan by class id: committed instances of the class and
    /// its registered subclasses (snapshot connection), merged with this
    /// transaction's staged creations, minus staged deletions. Caller owns
    /// the returned slice; deterministic serial order.
    pub fn allInstancesRaw(self: *Transaction, class_id: u64, alloc: std.mem.Allocator) Error![]u64 {
        try self.requireActive();
        try self.chargeIterator();
        try self.recordClassDep(class_id);
        const a = self.arena();
        var members: std.ArrayList(u64) = .empty;
        {
            const conn = self.read_conn.?;
            for (try self.db.registry.descendantsOf(class_id, a)) |cid| {
                var stmt = try conn.prepare("SELECT serial FROM objects WHERE class_id = ?;");
                defer stmt.finalize();
                try stmt.bindInt(1, @intCast(cid));
                while (try stmt.step() == .row) {
                    const serial: u64 = @intCast(@max(stmt.columnInt(0), 0));
                    if (self.deleted.contains(serial)) continue;
                    try members.append(a, serial);
                }
            }
        }
        {
            var it = self.created.iterator();
            while (it.next()) |e| {
                if (!self.db.registry.isSubclassOf(e.value_ptr.class_id, class_id)) continue;
                try members.append(a, e.key_ptr.*);
            }
        }
        std.mem.sort(u64, members.items, {}, std.sort.asc(u64));
        return alloc.dupe(u64, members.items) catch return error.OutOfMemory;
    }

    // ---- member-key dictionaries ---------------------------------------------
    // Derived dictionaries whose members come from a relationship and whose
    // keys come from a member property ("Member-key maintenance").
    // Computed from authoritative state: inverse membership (edges) plus
    // member payload reads (edition dependencies), so concurrent rekeys
    // conflict; changing the key property re-keys automatically.

    fn memberKeyInfo(comptime Source: type, comptime rel_sel: anytype) struct { rel_id: u32, key_fields: []const []const u8, unique: bool } {
        const field_name = comptime schema.fieldName(rel_sel);
        const j = Source.zom;
        const rels = j.relationships;
        if (!@hasField(@TypeOf(rels), field_name)) {
            @compileError(@typeName(Source) ++ " has no relationship \"" ++ field_name ++ "\"");
        }
        const rel = @field(rels, field_name);
        if (!@hasField(@TypeOf(rel), "member_key")) {
            @compileError("relationship " ++ @typeName(Source) ++ "." ++ field_name ++ " declares no member_key");
        }
        const MK = @TypeOf(rel.member_key);
        const key_fields: []const []const u8 = blk: {
            if (@hasField(MK, "fields")) {
                comptime {
                    var ns: []const []const u8 = &.{};
                    for (rel.member_key.fields) |f| {
                        ns = ns ++ &[_][]const u8{schema.fieldName(f)};
                    }
                    break :blk ns;
                }
            }
            break :blk &[_][]const u8{schema.fieldName(rel.member_key.field)};
        };
        return .{
            .rel_id = registry_mod.relIdOf(Source, rel_sel),
            .key_fields = key_fields,
            .unique = @hasField(MK, "unique") and rel.member_key.unique,
        };
    }

    /// The lookup-key TYPE for one member-key declaration: the single
    /// field's type, or a tuple of the field types (compound, S4.2).
    fn memberKeyType(comptime Source: type, comptime key_fields: []const []const u8) type {
        if (key_fields.len == 1) return @FieldType(Source, key_fields[0]);
        var ts: [key_fields.len]type = undefined;
        for (key_fields, 0..) |f, i| ts[i] = @FieldType(Source, f);
        return @Tuple(&ts);
    }

    /// Canonical member-key bytes from a lookup key (S4.2): byte-for-byte
    /// agreement with registry keyOfFn — single i64/u64/ref keys are
    /// 8-byte big-endian, single strings raw, compound components
    /// concatenate with strings length-framed (u32 LE).
    fn encodeMemberKey(
        comptime Source: type,
        comptime key_fields: []const []const u8,
        key: anytype,
        alloc: std.mem.Allocator,
    ) Error![]const u8 {
        const K = memberKeyType(Source, key_fields);
        if (key_fields.len == 1) {
            const FT = @FieldType(Source, key_fields[0]);
            const v: FT = key;
            if (FT == i64 or FT == u64) {
                var buf: [8]u8 = undefined;
                const enc = if (FT == i64) coll.encodeKey(i64, v, &buf) else coll.encodeKey(u64, v, &buf);
                return alloc.dupe(u8, enc);
            }
            if (comptime ids.isRefType(FT)) {
                var buf: [8]u8 = undefined;
                return alloc.dupe(u8, coll.encodeKey(u64, v.oid.serial, &buf));
            }
            if (v.len > coll.max_key_len) return error.KeyTooLong;
            return alloc.dupe(u8, v);
        }
        var out: std.ArrayListUnmanaged(u8) = .empty;
        inline for (key_fields, 0..) |f, i| {
            const FT = @FieldType(Source, f);
            const fname = comptime std.fmt.comptimePrint("{d}", .{i});
            const v = if (@typeInfo(K) == .@"struct") @field(key, fname) else key;
            if (FT == i64 or FT == u64) {
                var buf: [8]u8 = undefined;
                const enc = if (FT == i64) coll.encodeKey(i64, v, &buf) else coll.encodeKey(u64, v, &buf);
                try out.appendSlice(alloc, enc);
            } else if (comptime ids.isRefType(FT)) {
                var buf: [8]u8 = undefined;
                try out.appendSlice(alloc, coll.encodeKey(u64, v.oid.serial, &buf));
            } else {
                if (v.len > coll.max_key_len) return error.KeyTooLong;
                var lb: [4]u8 = undefined;
                std.mem.writeInt(u32, &lb, @intCast(v.len), .little);
                try out.appendSlice(alloc, &lb);
                try out.appendSlice(alloc, v);
            }
        }
        return out.toOwnedSlice(alloc);
    }

    /// Decode canonical member-key bytes back into the lookup-key type
    /// (mkIter entry keys; string slices borrow the merged-entry bytes,
    /// which live in the transaction arena).
    fn decodeMemberKey(
        comptime Source: type,
        comptime key_fields: []const []const u8,
        bytes: []const u8,
        db_id: ids.DatabaseId,
    ) Error!memberKeyType(Source, key_fields) {
        if (key_fields.len == 1) {
            const FT = @FieldType(Source, key_fields[0]);
            if (comptime ids.isRefType(FT)) {
                if (bytes.len != 8) return error.CorruptionDetected;
                const bits = std.mem.readInt(u64, bytes[0..8], .big);
                return FT.fromOid(.{ .database_id = db_id, .serial = bits });
            }
            return coll.decodeKey(FT, bytes) catch error.CorruptionDetected;
        }
        var pos: usize = 0;
        var out: memberKeyType(Source, key_fields) = undefined;
        inline for (key_fields, 0..) |f, i| {
            const FT = @FieldType(Source, f);
            if (FT == i64 or FT == u64 or comptime ids.isRefType(FT)) {
                if (pos + 8 > bytes.len) return error.CorruptionDetected;
                const bits = std.mem.readInt(u64, bytes[pos..][0..8], .big);
                if (FT == i64) {
                    const fn1 = comptime std.fmt.comptimePrint("{d}", .{i});
                    @field(out, fn1) = @as(i64, @bitCast(bits ^ (@as(u64, 1) << 63)));
                } else if (FT == u64) {
                    const fn2 = comptime std.fmt.comptimePrint("{d}", .{i});
                    @field(out, fn2) = bits;
                } else {
                    const fn3 = comptime std.fmt.comptimePrint("{d}", .{i});
                    @field(out, fn3) = FT.fromOid(.{ .database_id = db_id, .serial = bits });
                }
                pos += 8;
            } else {
                if (pos + 4 > bytes.len) return error.CorruptionDetected;
                const slen = std.mem.readInt(u32, bytes[pos..][0..4], .little);
                pos += 4;
                if (pos + slen > bytes.len) return error.CorruptionDetected;
                const fn4 = comptime std.fmt.comptimePrint("{d}", .{i});
                @field(out, fn4) = bytes[pos..][0..slen];
                pos += slen;
            }
        }
        return out;
    }

    /// The member serials of one relationship inverse (committed edges,
    /// staged-final overlay), without recording an inverse dependency.
    /// Conditional relationships filter members through their predicate:
    /// each candidate's payload is resolved (recording the edition
    /// dependency, so concurrent condition-field changes conflict).
    fn inverseMembersRaw(self: *Transaction, target: u64, rel_id: u32, a: std.mem.Allocator) Error!std.ArrayList(u64) {
        const rel = self.db.registry.relationship(rel_id);
        const cond: ?registry_mod.Condition = if (rel) |r| r.condition else null;

        var members: std.ArrayList(u64) = .empty;
        {
            const conn = self.read_conn.?;
            var stmt = try conn.prepare(
                "SELECT from_serial FROM reference_edges WHERE to_serial = ? AND relationship_id = ?;",
            );
            defer stmt.finalize();
            try stmt.bindInt(1, @intCast(target));
            try stmt.bindInt(2, @intCast(rel_id));
            while (try stmt.step() == .row) {
                const from: u64 = @intCast(@max(stmt.columnInt(0), 0));
                if (self.deleted.contains(from)) continue;
                if (self.created.contains(from) or self.updated.contains(from)) continue;
                if (cond) |cd| {
                    if (!try self.conditionHolds(from, cd)) continue;
                }
                try members.append(a, from);
            }
        }
        var it = self.created.iterator();
        while (it.next()) |e| {
            for (try staging.stagedEdgesOf(self, e.value_ptr.*)) |edge| {
                if (edge.relationship_id == rel_id and edge.to_serial == target) {
                    if (cond) |cd| {
                        if (!try staging.stagedConditionHolds(self, e.value_ptr.*, cd)) continue;
                    }
                    try members.append(a, e.key_ptr.*);
                }
            }
        }
        var it2 = self.updated.iterator();
        while (it2.next()) |e| {
            for (try staging.stagedEdgesOf(self, e.value_ptr.*)) |edge| {
                if (edge.relationship_id == rel_id and edge.to_serial == target) {
                    if (cond) |cd| {
                        if (!try staging.stagedConditionHolds(self, e.value_ptr.*, cd)) continue;
                    }
                    try members.append(a, e.key_ptr.*);
                }
            }
        }
        return members;
    }

    /// Evaluate a relationship condition for a committed (non-staged)
    /// member: resolves the payload (edition dependency) and compares the
    /// property's canonical key bytes with the declared expected value.
    fn conditionHolds(self: *Transaction, serial: u64, cond: registry_mod.Condition) Error!bool {
        const r = try staging.resolveSerial(self, serial);
        return staging.stagedConditionHolds(self, .{
            .class_id = r.class_id,
            .layout_version = r.layout_version,
            .payload = r.payload,
            .base_edition = r.edition,
        }, cond);
    }

    /// Iterate a member-key dictionary: entries ordered by canonical key,
    /// then member serial. Reads go through the derived member-key index;
    /// dependencies are the owner's edge-version token plus each member's
    /// edition (concurrent rekeys conflict).
    /// Member-key entries for (rel_id, owner) reflecting this
    /// transaction's staged final state (read-your-writes): committed
    /// index rows are kept except for members with staged writes (their
    /// committed rows are stale), and final rows are derived from staged
    /// payloads exactly as `applyMemberKeyIndex` will write them at
    /// commit. A deleted owner has no entries (commit purges its rows).
    fn mkEntriesMerged(self: *Transaction, rel_id: u32, owner: u64) Error![]coll.Entry {
        const a = self.arena();
        const rel = self.db.registry.relationship(rel_id) orelse return error.NotFound;
        const has_staged = self.created.count() + self.updated.count() + self.deleted.count() > 0;
        if (self.deleted.contains(owner)) return &.{};

        var raw: std.ArrayList(coll.Entry) = .empty;
        {
            var stmt = try self.read_conn.?.prepare(
                "SELECT key, member_serial FROM member_key_index WHERE relationship_id = ? AND owner_serial = ?;",
            );
            defer stmt.finalize();
            try stmt.bindInt(1, @intCast(rel_id));
            try stmt.bindInt(2, @intCast(owner));
            while (try stmt.step() == .row) {
                const key_bytes = stmt.columnBlob(0);
                if (key_bytes.len > coll.max_key_len) return error.CorruptionDetected;
                const member: u64 = @intCast(@max(stmt.columnInt(1), 0));
                if (self.mkRowIsStale(member)) continue;
                // Edition dependency per member (concurrent rekey conflict).
                _ = try staging.resolveSerial(self, member);
                try raw.append(a, .{ .key = try a.dupe(u8, key_bytes), .member = member });
            }
        }
        if (has_staged) {
            const staged_maps = [_]*const std.AutoHashMapUnmanaged(u64, StagedObject){ &self.created, &self.updated };
            for (staged_maps) |m| {
                var it = m.iterator();
                while (it.next()) |e| {
                    const serial = e.key_ptr.*;
                    const staged = e.value_ptr.*;
                    // Final owner through this relationship, from staged edges
                    // (same final-state logic as reindexMember at commit).
                    var final_owner: ?u64 = null;
                    for (try staging.stagedEdgesOf(self, staged)) |edge| {
                        if (edge.relationship_id == rel_id) final_owner = edge.to_serial;
                    }
                    if (final_owner == null or final_owner.? != owner) continue;
                    if (rel.condition != null and !try staging.stagedConditionHolds(self, staged, rel.condition.?)) continue;
                    const vt = self.db.registry.classFor(staged.class_id) orelse continue;
                    const key = (vt.key_of(vt, staged.payload, rel.member_key_property_ids, a) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return error.CorruptionDetected,
                    }) orelse continue;
                    try raw.append(a, .{ .key = key, .member = serial });
                }
            }
        }
        std.mem.sort(coll.Entry, raw.items, {}, coll.entryLess);
        return raw.items;
    }

    /// Whether a member's committed member-key row is superseded by this
    /// transaction's staged state (created / updated / deleted).
    fn mkRowIsStale(self: *Transaction, member: u64) bool {
        return self.created.contains(member) or self.updated.contains(member) or self.deleted.contains(member);
    }

    /// Iterate a member-key dictionary derived from relationship edges.
    pub fn mkIter(
        self: *Transaction,
        owner_ref: anytype,
        comptime Source: type,
        comptime rel_sel: anytype,
    ) Error!DictIterator(Source, memberKeyType(Source, memberKeyInfo(Source, rel_sel).key_fields)) {
        try self.requireActive();
        try self.chargeIterator();
        const info = comptime memberKeyInfo(Source, rel_sel);
        const K = memberKeyType(Source, info.key_fields);
        const a = self.arena();
        const owner = owner_ref.oid.serial;
        try self.recordEdgeDep(owner);

        const raw = try self.mkEntriesMerged(info.rel_id, owner);
        const entries = try a.alloc(DictEntry(Source, K), raw.len);
        for (raw, 0..) |e, i| {
            entries[i] = .{
                .key = try decodeMemberKey(Source, info.key_fields, e.key, self.db.db_id),
                .member = ids.Ref(Source).fromOid(.{ .database_id = self.db.db_id, .serial = e.member }),
            };
        }
        return .{ .entries = entries, .i = 0 };
    }

    /// Look up an edge-derived member-key dictionary entry.
    pub fn mkGet(
        self: *Transaction,
        owner_ref: anytype,
        comptime Source: type,
        comptime rel_sel: anytype,
        key: anytype,
    ) Error!?ids.Ref(Source) {
        const info = comptime memberKeyInfo(Source, rel_sel);
        const owner = owner_ref.oid.serial;
        try self.recordEdgeDep(owner);
        const kbytes = try encodeMemberKey(Source, info.key_fields, key, self.arena());

        // Fast path: with no staged object writes the committed index
        // seek is exact (read-only transactions, hot lookups).
        if (self.created.count() + self.updated.count() + self.deleted.count() == 0) {
            var stmt = try self.read_conn.?.prepare(
                "SELECT member_serial FROM member_key_index WHERE relationship_id = ? AND owner_serial = ? AND key = ? ORDER BY member_serial LIMIT 1;",
            );
            defer stmt.finalize();
            try stmt.bindInt(1, @intCast(info.rel_id));
            try stmt.bindInt(2, @intCast(owner));
            try stmt.bindBlob(3, kbytes);
            if (try stmt.step() != .row) return null;
            const member: u64 = @intCast(@max(stmt.columnInt(0), 0));
            _ = try staging.resolveSerial(self, member); // edition dependency
            return ids.Ref(Source).fromOid(.{ .database_id = self.db.db_id, .serial = member });
        }

        // Read-your-writes path: merged entries (sorted by key, then
        // member serial) — first match mirrors the seek above.
        const raw = try self.mkEntriesMerged(info.rel_id, owner);
        for (raw) |e| {
            if (std.mem.eql(u8, e.key, kbytes)) {
                return ids.Ref(Source).fromOid(.{ .database_id = self.db.db_id, .serial = e.member });
            }
        }
        return null;
    }

    /// Count entries in an edge-derived member-key dictionary.
    pub fn mkCount(self: *Transaction, owner_ref: anytype, comptime Source: type, comptime rel_sel: anytype) Error!u64 {
        var it = try self.mkIter(owner_ref, Source, rel_sel);
        _ = &it;
        return it.entries.len;
    }

    /// Test membership in an edge-derived member-key dictionary.
    pub fn mkContains(
        self: *Transaction,
        owner_ref: anytype,
        member: anytype,
        comptime Source: type,
        comptime rel_sel: anytype,
    ) Error!bool {
        var it = try self.mkIter(owner_ref, Source, rel_sel);
        _ = &it;
        while (it.next()) |entry| {
            if (entry.member.oid.serial == member.oid.serial) return true;
        }
        return false;
    }

    // ---- ownership cycles ---------------------------------------------------

    /// The owner of `serial` through relationship `rel_id`, from committed
    /// edges or the transaction's final staged state.
    fn ownerVia(self: *Transaction, serial: u64, rel_id: u32) Error!?u64 {
        if (self.deleted.contains(serial)) return null;
        if (self.created.get(serial)) |staged| {
            for (try staging.stagedEdgesOf(self, staged)) |edge| {
                if (edge.relationship_id == rel_id) return edge.to_serial;
            }
            return null;
        }
        if (self.updated.get(serial)) |staged| {
            for (try staging.stagedEdgesOf(self, staged)) |edge| {
                if (edge.relationship_id == rel_id) return edge.to_serial;
            }
            return null;
        }
        const conn = self.read_conn.?;
        var stmt = try conn.prepare(
            "SELECT to_serial FROM reference_edges WHERE from_serial = ? AND relationship_id = ? LIMIT 1;",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(serial));
        try stmt.bindInt(2, @intCast(rel_id));
        if (try stmt.step() != .row) return null;
        return @intCast(@max(stmt.columnInt(0), 0));
    }

    /// Reject ownership cycles at mutation time (T-18): walking up from the
    /// prospective parent must never reach the referencing object. Every
    /// chain node's edge version is recorded as a dependency, so concurrent
    /// ownership changes conflict instead of forming a committed cycle.
    fn checkOwnershipCycle(self: *Transaction, self_serial: u64, new_parent: u64, rel_id: u32) Error!void {
        if (new_parent == self_serial) return error.OwnershipCycle;
        var current = new_parent;
        var hops: u32 = 0;
        while (hops < 1000) : (hops += 1) {
            try self.recordEdgeDep(current);
            const parent = (try self.ownerVia(current, rel_id)) orelse return;
            if (parent == self_serial) return error.OwnershipCycle;
            current = parent;
        }
        return error.CascadeLimitExceeded;
    }

    /// True when `T.field_name` is declared as an ownership (on_delete =
    /// .cascade) relationship endpoint.
    fn isOwnershipField(comptime T: type, comptime field_name: []const u8) bool {
        // Merged set: an ownership endpoint inherited from an ancestor
        // (on_delete = .cascade declared there) still rejects cycles.
        inline for (comptime registry_mod.mergedRelDescs(T)) |rel| {
            if (comptime std.mem.eql(u8, rel.name, field_name)) {
                return rel.policy == .cascade;
            }
        }
        return false;
    }

    // ---- named roots ------------------------------------------------------

    fn rootRevisionSnapshot(self: *Transaction) Error!u64 {
        const conn = self.read_conn.?;
        var stmt = try conn.prepare("SELECT value FROM meta WHERE key = 'root_revision';");
        defer stmt.finalize();
        if (try stmt.step() != .row) return 0;
        const blob = stmt.columnBlob(0);
        if (blob.len != 8) return error.CorruptionDetected;
        return std.mem.readInt(u64, blob[0..8], .little);
    }

    /// Look up a named root. Reads record a dependency on the root-directory
    /// revision, so failed lookups conflict with concurrent insertions (T-09).
    pub fn getRoot(self: *Transaction, comptime T: type, name: []const u8) Error!?ids.Ref(T) {
        try self.requireActive();
        self.root_dep = try self.rootRevisionSnapshot();

        // Overlay: the last staged write for this name wins.
        var i = self.root_writes.items.len;
        while (i > 0) {
            i -= 1;
            const w = self.root_writes.items[i];
            if (std.mem.eql(u8, w.name, name)) {
                const def = comptime schema.classDefOf(T);
                const m = w.member orelse return null;
                if (w.class_id != def.class_id and
                    !self.db.registry.isSubclassOf(w.class_id, def.class_id))
                {
                    return error.ClassMismatch;
                }
                return ids.Ref(T).fromOid(.{ .database_id = self.db.db_id, .serial = m });
            }
        }

        const conn = self.read_conn.?;
        var stmt = try conn.prepare("SELECT member_serial, class_id FROM roots WHERE name = ?;");
        defer stmt.finalize();
        try stmt.bindText(1, name);
        if (try stmt.step() != .row) return null;
        const def = comptime schema.classDefOf(T);
        const stored_class: u64 = @intCast(@max(stmt.columnInt(1), 0));
        if (stored_class != def.class_id and
            !self.db.registry.isSubclassOf(stored_class, def.class_id))
        {
            return error.ClassMismatch;
        }
        return ids.Ref(T).fromOid(.{
            .database_id = self.db.db_id,
            .serial = @intCast(@max(stmt.columnInt(0), 0)),
        });
    }

    /// A named root: serial + class id.
    pub const RootRecord = struct { serial: u64, class_id: u64 };

    /// Untyped root lookup (remote authority): returns the stored record.
    pub fn getRootRaw(self: *Transaction, name: []const u8) Error!?RootRecord {
        try self.requireActive();
        self.root_dep = try self.rootRevisionSnapshot();
        var i = self.root_writes.items.len;
        while (i > 0) {
            i -= 1;
            const w = self.root_writes.items[i];
            if (std.mem.eql(u8, w.name, name)) {
                const serial = w.member orelse return null;
                return .{ .serial = serial, .class_id = w.class_id };
            }
        }
        const conn = self.read_conn.?;
        var stmt = try conn.prepare("SELECT member_serial, class_id FROM roots WHERE name = ?;");
        defer stmt.finalize();
        try stmt.bindText(1, name);
        if (try stmt.step() != .row) return null;
        return .{
            .serial = @intCast(@max(stmt.columnInt(0), 0)),
            .class_id = @intCast(@max(stmt.columnInt(1), 0)),
        };
    }

    /// Untyped root write (remote authority): records the member's read
    /// dependency and stages the root change.
    pub fn setRootRaw(self: *Transaction, name: []const u8, serial: u64, class_id: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        _ = try staging.resolveSerial(self, serial); // dependency + existence
        try self.stageRootWrite(name, .{ .member = serial, .class_id = class_id });
    }

    /// Bind a name to an object (durably, at commit).
    pub fn setRoot(self: *Transaction, name: []const u8, ref: anytype) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const T = @TypeOf(ref).zom_ref_target;
        _ = try self.resolve(T, ref); // dependency + class check + existence
        const def = comptime schema.classDefOf(T);
        try self.stageRootWrite(name, .{ .member = ref.oid.serial, .class_id = def.class_id });
    }

    /// Unbind a named root.
    pub fn removeRoot(self: *Transaction, name: []const u8) Error!void {
        try self.requireActive();
        try self.requireWrite();
        try self.stageRootWrite(name, .{ .member = null, .class_id = 0 });
    }

    fn stageRootWrite(self: *Transaction, name: []const u8, target: struct { member: ?u64, class_id: u64 }) Error!void {
        const name_copy = try self.arena().dupe(u8, name);
        for (self.root_writes.items) |*w| {
            if (std.mem.eql(u8, w.name, name_copy)) {
                w.* = .{ .name = name_copy, .member = target.member, .class_id = target.class_id };
                return;
            }
        }
        try self.root_writes.append(self.arena(), .{
            .name = name_copy,
            .member = target.member,
            .class_id = target.class_id,
        });
    }

    /// Stage a durable outbox event ("Notifications and events").
    /// Persisted atomically with the commit; rollback emits nothing.
    pub fn emitEvent(self: *Transaction, topic: []const u8, payload: []const u8) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const a = self.arena();
        try self.events.append(a, .{
            .topic = try a.dupe(u8, topic),
            .payload = try a.dupe(u8, payload),
        });
    }

    // ---- persistent sequences ------------------------------------------------
    // Ordered, position-based collections ("Required types" P1):
    // append assigns dense positions; insert/remove shift the tail. The
    // shifts are staged as ordered log ops over the canonical entry rows,
    // so the same sequential semantics, repair invariant, and revision
    // dependency model apply.

    /// Create a persistent sequence of `T`.
    pub fn createSeq(self: *Transaction, comptime T: type) Error!coll.SeqRef(T) {
        try self.requireActive();
        try self.requireWrite();
        const def = comptime schema.classDefOf(T);
        const serial = self.db.allocateSerial() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.StorageError,
        };
        const meta: coll.CollectionMeta = .{
            .element_class_id = def.class_id,
            .key_kind = .sequence,
            .unique_keys = true,
            .revision = 0,
        };
        try self.created_collections.put(self.arena(), serial, meta);
        _ = try self.collectionDelta(serial, meta);
        return coll.SeqRef(T).fromOid(.{ .database_id = self.db.db_id, .serial = serial });
    }

    /// Final merged entries of one collection (snapshot + sequential log
    /// walk), ordered by canonical key. Sequence internals.
    /// The sequence overlay: materialized read-your-writes state with
    /// REAL position keys (gap-preserving — member-deletion propagation
    /// leaves stable gaps). Built once from the committed entries (plus
    /// any legacy staged ops), then mutated in place by the sequence
    /// write path; commit applies it as one REPLACE.
    fn seqOverlay(self: *Transaction, serial: u64, d: *coll.CollectionDelta) Error!*std.ArrayListUnmanaged(coll.Entry) {
        if (!d.overlay_active) {
            const base = try self.finalEntries(serial, self.arena());
            d.overlay = .empty;
            try d.overlay.appendSlice(self.arena(), base.items);
            d.overlay_active = true;
        }
        return &d.overlay;
    }

    fn finalEntries(self: *Transaction, serial: u64, a: std.mem.Allocator) Error!std.ArrayList(coll.Entry) {
        // sequence overlay: already materialized (this is a clone —
        // callers treat the result as scratch)
        if (self.collection_deltas.get(serial)) |d| {
            if (d.overlay_active) {
                var out: std.ArrayList(coll.Entry) = .empty;
                try out.appendSlice(a, d.overlay.items);
                return out;
            }
        }
        var raw: std.ArrayList(coll.Entry) = .empty;
        {
            const conn = self.read_conn.?;
            var stmt = try conn.prepare(
                "SELECT key, member_serial FROM collection_entries WHERE collection_serial = ?;",
            );
            defer stmt.finalize();
            try stmt.bindInt(1, @intCast(serial));
            while (try stmt.step() == .row) {
                const key_bytes = stmt.columnBlob(0);
                if (key_bytes.len != 8) return error.CorruptionDetected;
                try raw.append(a, .{
                    .key = try a.dupe(u8, key_bytes),
                    .member = @intCast(@max(stmt.columnInt(1), 0)),
                });
            }
        }
        if (self.collection_deltas.get(serial)) |d| {
            for (d.ops.items) |op| {
                switch (op) {
                    .add => |ad| {
                        var present = false;
                        for (raw.items) |e| {
                            if (std.mem.eql(u8, e.key, ad.key) and e.member == ad.member) {
                                present = true;
                                break;
                            }
                        }
                        if (!present) try raw.append(a, ad);
                    },
                    .remove => |r| {
                        var i: usize = 0;
                        while (i < raw.items.len) {
                            const e = raw.items[i];
                            const key_match = std.mem.eql(u8, e.key, r.key);
                            const member_match = r.member == null or r.member.? == e.member;
                            if (key_match and member_match) {
                                _ = raw.orderedRemove(i);
                            } else {
                                i += 1;
                            }
                        }
                    },
                }
            }
        }
        std.mem.sort(coll.Entry, raw.items, {}, coll.entryLess);
        return raw;
    }

    fn posToKey(pos: u64, buf: *[8]u8) []const u8 {
        std.mem.writeInt(u64, buf, pos, .big);
        return buf[0..8];
    }

    /// Reconstruct a typed collection handle (`SetRef(T)`,
    /// `DictRef(T, K)`, `SeqRef(T)`) from its stored serial — consumers
    /// persist the serial (e.g. as an i64 property) and never reach into
    /// database internals. Like `Ref.fromOid`, this constructs a handle:
    /// it records no read dependency and validates nothing.
    pub fn collectionFromSerial(self: *Transaction, comptime C: type, serial: u64) C {
        return C.fromOid(.{ .database_id = self.db.db_id, .serial = serial });
    }

    /// Append at the next dense position (void, like the sibling
    /// collection mutations — the position is derivable via `seqCount`).
    pub fn seqAppend(self: *Transaction, seq: anytype, member: anytype) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const T = @TypeOf(seq).zom_element;
        _ = try self.resolve(T, member);
        const serial = seq.oid.serial;
        const meta = try self.checkCollection(.sequence, serial);
        const d = try self.collectionDelta(serial, meta);
        const a = self.arena();

        const entries = try self.seqOverlay(serial, d);
        const next: u64 = if (entries.items.len == 0)
            0
        else
            std.mem.readInt(u64, entries.items[entries.items.len - 1].key[0..8], .big) + 1;

        var kb: [8]u8 = undefined;
        const key = try a.dupe(u8, posToKey(next, &kb));
        try entries.append(a, .{ .key = key, .member = member.oid.serial });
    }

    /// Insert at `position`, shifting the tail right. `position` may equal
    /// the length (append).
    pub fn seqInsertAt(self: *Transaction, seq: anytype, position: u64, member: anytype) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const T = @TypeOf(seq).zom_element;
        _ = try self.resolve(T, member);
        const serial = seq.oid.serial;
        const meta = try self.checkCollection(.sequence, serial);
        const d = try self.collectionDelta(serial, meta);
        const a = self.arena();

        const entries = try self.seqOverlay(serial, d);
        if (position > entries.items.len) return error.NotFound;

        // Shift the tail right (keys >= position get +1), then land the
        // new entry at `position` — same final keys as the op-log form.
        var i: usize = entries.items.len;
        while (i > 0) {
            i -= 1;
            const pos = std.mem.readInt(u64, entries.items[i].key[0..8], .big);
            if (pos < position) break;
            var kb: [8]u8 = undefined;
            entries.items[i].key = try a.dupe(u8, posToKey(pos + 1, &kb));
        }
        var kb: [8]u8 = undefined;
        const key = try a.dupe(u8, posToKey(position, &kb));
        try entries.insert(a, blk: {
            var at: usize = entries.items.len;
            while (at > 0 and std.mem.readInt(u64, entries.items[at - 1].key[0..8], .big) > position) at -= 1;
            break :blk at;
        }, .{ .key = key, .member = member.oid.serial });
    }

    /// Remove at `position`, shifting the tail left.
    pub fn seqRemoveAt(self: *Transaction, seq: anytype, position: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const serial = seq.oid.serial;
        const meta = try self.checkCollection(.sequence, serial);
        const d = try self.collectionDelta(serial, meta);
        const a = self.arena();

        const entries = try self.seqOverlay(serial, d);
        if (position >= entries.items.len) return error.NotFound;

        // index-based (legacy semantics): drop INDEX `position`, then
        // shift every later entry's key down one — gaps earlier in the
        // list are preserved, exactly like the op-log form.
        _ = entries.orderedRemove(@intCast(position));
        var i: usize = @intCast(position);
        while (i < entries.items.len) : (i += 1) {
            const pos = std.mem.readInt(u64, entries.items[i].key[0..8], .big);
            var kb: [8]u8 = undefined;
            entries.items[i].key = try a.dupe(u8, posToKey(pos - 1, &kb));
        }
    }

    /// Replace the member at `position` with `member` — no shifting
    /// (S4.4): one removal + one addition at the same position key.
    pub fn seqSetAt(self: *Transaction, seq: anytype, position: u64, member: anytype) Error!void {
        try self.seqSetAtRaw(seq.oid.serial, position, member.oid.serial);
    }

    /// Swap the members at two positions (S4.4) — two removals + two
    /// additions; positions of every other entry are untouched.
    pub fn seqSwap(self: *Transaction, seq: anytype, a_pos: u64, b_pos: u64) Error!void {
        try self.seqSwapRaw(seq.oid.serial, a_pos, b_pos);
    }

    /// Payload-level seqSetAt (remote `seq_set_at`, protocol v4).
    pub fn seqSetAtRaw(self: *Transaction, serial: u64, position: u64, member_serial: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const meta = try self.checkCollection(.sequence, serial);
        const d = try self.collectionDelta(serial, meta);
        _ = self.arena();
        _ = try staging.resolveSerial(self, member_serial);

        const entries = try self.seqOverlay(serial, d);
        for (entries.items) |*e| {
            const pos = std.mem.readInt(u64, e.key[0..8], .big);
            if (pos == position) {
                if (e.member == member_serial) return; // no-op
                e.member = member_serial;
                return;
            }
        }
        return error.NotFound;
    }

    /// Payload-level seqSwap (remote `seq_swap`, protocol v4).
    pub fn seqSwapRaw(self: *Transaction, serial: u64, a_pos: u64, b_pos: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        if (a_pos == b_pos) return; // no-op
        const meta = try self.checkCollection(.sequence, serial);
        const d = try self.collectionDelta(serial, meta);

        const entries = try self.seqOverlay(serial, d);
        var ia: ?usize = null;
        var ib: ?usize = null;
        for (entries.items, 0..) |e, i| {
            const pos = std.mem.readInt(u64, e.key[0..8], .big);
            if (pos == a_pos) ia = i;
            if (pos == b_pos) ib = i;
        }
        if (ia == null or ib == null) return error.NotFound;
        std.mem.swap(u64, &entries.items[ia.?].member, &entries.items[ib.?].member);
    }

    /// Element at `position` (null when out of range).
    pub fn seqGet(self: *Transaction, seq: anytype, position: u64) Error!?ids.Ref(@TypeOf(seq).zom_element) {
        const result = try self.seqGetRaw(seq.oid.serial, position);
        switch (result) {
            .found => |member| {
                const oid = ids.Oid{ .database_id = self.db.db_id, .serial = member };
                return ids.Ref(@TypeOf(seq).zom_element).fromOid(oid);
            },
            .absent => return null,
        }
    }

    const SeqLookup = union(enum) { found: u64, absent };

    fn seqGetRaw(self: *Transaction, serial: u64, position: u64) Error!SeqLookup {
        try self.requireActive();
        // Coarse revision dependency (positions shift on any mutation).
        _ = try self.checkCollection(.sequence, serial);
        const a = self.arena();

        // Lookup BY POSITION KEY, not by list index: member-deletion
        // propagation leaves gaps (stable positions).
        const entries = try self.finalEntries(serial, a);
        for (entries.items) |e| {
            const pos = std.mem.readInt(u64, e.key[0..8], .big);
            if (pos == position) return .{ .found = e.member };
        }
        return .absent;
    }

    /// Iterator over the sequence.
    pub fn seqIter(self: *Transaction, seq: anytype) Error!SeqIterator(@TypeOf(seq).zom_element) {
        try self.requireActive();
        try self.chargeIterator();
        const T = @TypeOf(seq).zom_element;
        const serial = seq.oid.serial;
        _ = try self.checkCollection(.sequence, serial);
        const a = self.arena();
        const entries = try self.finalEntries(serial, a);
        const out = try a.alloc(SeqIterator(T).SeqPos, entries.items.len);
        for (entries.items, 0..) |e, i| {
            out[i] = .{
                .position = std.mem.readInt(u64, e.key[0..8], .big),
                .member = e.member,
            };
        }
        return .{ .db_id = self.db.db_id, .entries = out, .i = 0 };
    }

    /// Number of elements in the sequence.
    pub fn seqCount(self: *Transaction, seq: anytype) Error!u64 {
        try self.requireActive();
        _ = try self.checkCollection(.sequence, seq.oid.serial);
        const entries = try self.finalEntries(seq.oid.serial, self.arena());
        return entries.items.len;
    }

    // ---- raw (dynamic) object operations -----------------------------------
    // Payload-level operations used by the remote authority: the wire
    // protocol has no compile-time types, so it drives the same machinery
    // (read set, planner, edges, editions) through raw payloads.

    /// Raw (class-id-addressed) object view.
    pub const RawObject = struct {
        class_id: u64,
        layout_version: u32,
        edition: u64,
        payload: []const u8,
    };

    /// Create an object from an encoded payload by class id (wire face).
    pub fn createRaw(self: *Transaction, class_id: u64, layout_version: u32, payload: []const u8) Error!RawCreateResult {
        try self.requireActive();
        try self.requireWrite();
        const a = self.arena();
        var staged_payload: []const u8 = payload;
        var assigned: []const AssignedProp = &.{};
        // Auto-increment assignment happens before staging (spec
        // "Auto-increment properties"); explicit imports advance the
        // durable counter marks first. Unknown classes pass through.
        if (self.db.registry.autoPropsOf(class_id).len > 0) {
            const res = try self.assignAutoPropsRaw(class_id, payload);
            staged_payload = res.payload;
            assigned = res.assigned;
        }
        try staging.checkStagedLimits(self, staged_payload.len);
        const serial = self.db.allocateSerial() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.StorageError,
        };
        self.staged_bytes += staged_payload.len;
        try self.created.put(a, serial, .{
            .class_id = class_id,
            .layout_version = layout_version,
            .payload = try a.dupe(u8, staged_payload),
            .base_edition = 0,
        });
        return .{ .serial = serial, .assigned = assigned };
    }

    /// Allocate an auto-increment value through the database allocator,
    /// mapped onto the transaction error set (allocation is allocator
    /// state, not a data read — rule 10 untouched).
    fn allocAutoIdValue(self: *Transaction, class_id: u64, property_id: u32, owner_serial: u64) Error!u64 {
        return self.db.allocateAutoId(class_id, property_id, owner_serial) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StorageError,
        };
    }

    /// Advance one counter's durable high-water mark (explicit import).
    fn bumpAutoIdValue(self: *Transaction, class_id: u64, property_id: u32, owner_serial: u64, value: u64) Error!void {
        return self.db.advanceAutoIdHwm(class_id, property_id, owner_serial, value) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StorageError,
        };
    }

    /// Raw-path auto-increment assignment: splice assigned values into
    /// the canonical payload with the declared field's encoding (the
    /// same bytes `codec.encode` writes); absent payload properties
    /// count as 0 ("assign me"). Returns the final payload plus the
    /// assigned (property_id, value) pairs.
    fn assignAutoPropsRaw(self: *Transaction, class_id: u64, payload: []const u8) Error!struct {
        payload: []const u8,
        assigned: []const AssignedProp,
    } {
        const a = self.arena();
        var buf = payload;
        var assigned: std.ArrayList(AssignedProp) = .empty;
        for (self.db.registry.autoPropsOf(class_id)) |ap| {
            var owner: u64 = 0;
            if (ap.scope_property_id != 0) {
                const sv = (try codec.readProperty(buf, ap.scope_property_id)) orelse
                    return error.AutoIdScopeRequired;
                if (sv.tag != .reference or sv.value.len != 24) return error.AutoIdScopeRequired;
                owner = std.mem.readInt(u64, sv.value[16..24], .little);
            }
            var assign = false;
            var advance: ?u64 = null;
            if (try codec.readProperty(buf, ap.property_id)) |pv| {
                if (pv.value.len != 8 or (pv.tag != .int_signed and pv.tag != .int_unsigned)) {
                    return error.ClassMismatch;
                }
                if (pv.tag == .int_signed) {
                    const s = std.mem.readInt(i64, pv.value[0..8], .little);
                    if (s == 0) {
                        assign = true;
                    } else if (s > 0) {
                        advance = @intCast(s);
                    } // negative: explicit import below any counter range
                } else {
                    const u = std.mem.readInt(u64, pv.value[0..8], .little);
                    if (u == 0) assign = true else advance = u;
                }
            } else {
                assign = true;
            }
            if (assign) {
                const v = try self.allocAutoIdValue(ap.class_id, ap.property_id, owner);
                try assigned.append(a, .{ .property_id = ap.property_id, .value = v });
                var b: [8]u8 = undefined;
                if (ap.signed) {
                    std.mem.writeInt(u64, &b, @bitCast(@as(i64, @intCast(v))), .little);
                } else {
                    std.mem.writeInt(u64, &b, v, .little);
                }
                buf = try codec.replaceProperty(
                    a,
                    buf,
                    ap.property_id,
                    if (ap.signed) .int_signed else .int_unsigned,
                    &b,
                );
            } else if (advance) |v| {
                try self.bumpAutoIdValue(ap.class_id, ap.property_id, owner, v);
            }
        }
        return .{ .payload = buf, .assigned = assigned.items };
    }

    /// Read an object as a raw payload.
    pub fn readRaw(self: *Transaction, serial: u64) Error!RawObject {
        try self.requireActive();
        if (serial >= ids.shared_serial_base) return error.LifetimeViolation;
        const r = try staging.resolveSerial(self, serial);
        return .{
            .class_id = r.class_id,
            .layout_version = r.layout_version,
            .edition = r.edition,
            .payload = r.payload,
        };
    }

    /// Overwrite an object payload by serial.
    pub fn updateRaw(self: *Transaction, serial: u64, class_id: u64, layout_version: u32, payload: []const u8) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const a = self.arena();
        if (serial >= ids.shared_serial_base) return error.LifetimeViolation;
        const r = try staging.resolveSerial(self, serial);
        if (r.class_id != class_id) return error.ClassMismatch;
        // Auto-increment properties are immutable after create: judge by
        // the FINAL payload (an unchanged value passes; any change —
        // including tag changes — is a deterministic error, not a
        // conflict).
        for (self.db.registry.autoPropsOf(class_id)) |ap| {
            const old = try codec.readProperty(r.payload, ap.property_id);
            const new = try codec.readProperty(payload, ap.property_id);
            const same = if (old == null or new == null)
                (old == null and new == null)
            else
                (old.?.tag == new.?.tag and std.mem.eql(u8, old.?.value, new.?.value));
            if (!same) return error.AutoIdImmutable;
        }
        try requireMutable(r.flags);
        const final_payload = try staging.preserveDynamicProps(self, class_id, r.payload, payload);
        // No-op update: identical payload stages nothing (no edition bump).
        if (std.mem.eql(u8, final_payload, r.payload)) return;
        try staging.checkStagedLimits(self, final_payload.len);
        self.staged_bytes += final_payload.len;
        const staged = StagedObject{
            .class_id = class_id,
            .layout_version = layout_version,
            .payload = try a.dupe(u8, final_payload),
            .base_edition = r.edition,
            .flags = r.flags,
        };
        if (self.created.getPtr(serial)) |slot| {
            const kept_flags = slot.flags;
            slot.* = staged;
            slot.flags = kept_flags;
            return;
        }
        try self.updated.put(a, serial, staged);
    }

    /// Delete an object by serial (raw face).
    pub fn deleteBySerial(self: *Transaction, serial: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        if (serial >= ids.shared_serial_base) return error.LifetimeViolation;
        if (self.created.contains(serial)) {
            // Owned collections die with their owner (S4.1): capture
            // from the staged payload before the slot is discarded.
            var cls: u64 = 0;
            if (self.created.get(serial)) |slot| {
                cls = slot.class_id;
                try staging.discardOwnedCollections(self, serial, slot.class_id, slot.payload);
            }
            _ = self.created.remove(serial);
            // Same rule as the typed delete: staged memberships of a
            // created-then-deleted object are purged, never committed, and
            // the serial is routed through the commit-time planner so
            // same-tx referrers get full cascade/nullify/restrict
            // semantics (zom_issues #1).
            staging.purgeStagedMemberAdds(self, serial);
            try self.deleted.put(self.arena(), serial, {});
            try self.deleted_classes.put(self.arena(), serial, cls);
            return;
        }
        const r = try staging.resolveSerial(self, serial);
        try requireMutable(r.flags);
        // Owned collections die with their owner (S4.1); the resolved
        // payload is the final read-your-writes state.
        try staging.discardOwnedCollections(self, serial, r.class_id, r.payload);
        _ = self.updated.remove(serial);
        try self.deleted.put(self.arena(), serial, {});
        try self.deleted_classes.put(self.arena(), serial, r.class_id);
    }

    // ---- dynamic properties ("Dynamic properties") ---------------------

    /// One (name, value) assignment for `buildRawPayload`.
    pub const RawProp = struct {
        name: []const u8,
        value: DynamicValue,
    };

    /// Build a canonical payload for a descriptor-defined class from
    /// (name, value) pairs: names resolve against the class's dynamic
    /// property descriptors AND its relationship ref fields (parent /
    /// owner references); kinds are validated the same way setDynamic
    /// validates them. Output is ascending property-id ordered — the
    /// same bytes a typed `codec.encode` would write for the same
    /// values, ready for `createRaw`/`updateRaw`.
    pub fn buildRawPayload(self: *Transaction, class_id: u64, props: []const RawProp) Error![]u8 {
        try self.requireActive();
        const a = self.arena();
        const vt = self.db.registry.classFor(class_id) orelse return error.NotFound;

        const Part = struct { pid: u32, tag: codec.Tag, bytes: []const u8 };
        var parts: std.ArrayList(Part) = .empty;
        for (props) |p| {
            var pid: u32 = 0;
            var tag: codec.Tag = .null;
            switch (p.value) {
                .boolean => tag = .boolean,
                .int => tag = .int_signed,
                .uint => tag = .int_unsigned,
                .text => tag = .string,
                .reference => tag = .reference,
                .decimal => tag = .decimal,
                .date => tag = .date,
                .time => tag = .time,
                .timestamp => tag = .timestamp,
            }
            var eff_tag = tag;
            // Relationship ref fields first (rel.name == ref field name).
            var via_rel = false;
            for (vt.rels) |rel| {
                if (std.mem.eql(u8, rel.name, p.name)) {
                    if (tag != .reference) return error.ClassMismatch;
                    pid = rel.property_id;
                    via_rel = true;
                    break;
                }
            }
            if (!via_rel) {
                var found = false;
                for (self.db.registry.dynamicPropertiesOf(class_id)) |d| {
                    if (std.mem.eql(u8, d.name, p.name)) {
                        const want: codec.Tag = switch (d.kind) {
                            .boolean => .boolean,
                            .int_signed => .int_signed,
                            .int_unsigned => .int_unsigned,
                            .text => .string,
                            .reference => .reference,
                            .decimal => .decimal,
                            .date => .date,
                            .time => .time,
                            .timestamp => .timestamp,
                        };
                        if (tag != want) {
                            // Integers coerce onto the blessed-scalar
                            // kinds (epoch-ms / fixed-point units) — the
                            // shell's ergonomic spelling of those.
                            if (p.value == .int and (want == .decimal or want == .date or
                                want == .time or want == .timestamp))
                            {
                                eff_tag = want;
                                pid = d.property_id;
                                found = true;
                                break;
                            }
                            return error.ClassMismatch;
                        }
                        pid = d.property_id;
                        found = true;
                        break;
                    }
                }
                if (!found) return error.NotFound;
            }
            for (parts.items) |seen| {
                if (seen.pid == pid) return error.InvalidArgument;
            }
            var vb: std.ArrayList(u8) = .empty;
            switch (p.value) {
                .boolean => |v| try vb.append(a, @intFromBool(v)),
                .int => |v| {
                    var b: [8]u8 = undefined;
                    std.mem.writeInt(u64, &b, @bitCast(v), .little);
                    try vb.appendSlice(a, &b);
                },
                .uint => |v| {
                    var b: [8]u8 = undefined;
                    std.mem.writeInt(u64, &b, v, .little);
                    try vb.appendSlice(a, &b);
                },
                .text => |v| try vb.appendSlice(a, v),
                .decimal, .date, .time, .timestamp => |v| {
                    var b: [8]u8 = undefined;
                    std.mem.writeInt(u64, &b, @bitCast(v), .little);
                    try vb.appendSlice(a, &b);
                },
                .reference => |oid| {
                    if (!std.mem.eql(u8, &oid.database_id, &self.db.db_id)) return error.WrongDatabase;
                    try vb.appendSlice(a, &oid.database_id);
                    var b: [8]u8 = undefined;
                    std.mem.writeInt(u64, &b, oid.serial, .little);
                    try vb.appendSlice(a, &b);
                },
            }
            try parts.append(a, .{ .pid = pid, .tag = eff_tag, .bytes = vb.items });
        }

        // Ascending property-id order (canonical).
        std.mem.sort(Part, parts.items, {}, struct {
            fn lessThan(_: void, x: Part, y: Part) bool {
                return x.pid < y.pid;
            }
        }.lessThan);

        var out: std.ArrayList(u8) = .empty;
        var header: [4]u8 = undefined;
        for (parts.items) |part| {
            std.mem.writeInt(u32, &header, part.pid, .little);
            try out.appendSlice(a, &header);
            try out.append(a, @backingInt(part.tag));
            if (part.tag == .string) {
                var lb: [4]u8 = undefined;
                std.mem.writeInt(u32, &lb, @intCast(part.bytes.len), .little);
                try out.appendSlice(a, &lb);
            }
            try out.appendSlice(a, part.bytes);
        }
        return out.items;
    }

    /// Runtime-typed value for descriptor-backed dynamic properties.
    pub const DynamicValue = union(enum) {
        boolean: bool,
        int: i64,
        uint: u64,
        text: []const u8,
        reference: ids.Oid,
        /// S4.3 blessed scalars: fixed-point units / epoch-ms.
        decimal: i64,
        date: i64,
        time: i64,
        timestamp: i64,
    };

    /// Read one descriptor-backed dynamic property. String slices are
    /// arena-owned (valid until the transaction ends).
    pub fn getDynamic(self: *Transaction, serial: u64, property_id: u32) Error!?DynamicValue {
        try self.requireActive();
        const r = try staging.resolveSerial(self, serial);
        const desc = self.db.registry.dynamicPropertyFor(r.class_id, property_id) orelse return error.NotFound;
        const view = (try codec.readProperty(r.payload, property_id)) orelse return null;
        // An explicit .null splice (interpreter-cleared reference) is
        // an absent value, not corruption.
        if (view.tag == .null) return null;
        return try decodeDynamicValue(desc.kind, view, self.arena());
    }

    /// Write one descriptor-backed dynamic property. Kind must match the
    /// descriptor; the canonical payload is spliced in property-id order,
    /// so static codecs skip unknown ids and layouts stay stable.
    pub fn setDynamic(self: *Transaction, serial: u64, property_id: u32, value: DynamicValue) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const a = self.arena();
        if (serial >= ids.shared_serial_base) return error.LifetimeViolation;
        const r = try staging.resolveSerial(self, serial);
        try requireMutable(r.flags);
        const desc = self.db.registry.dynamicPropertyFor(r.class_id, property_id) orelse return error.NotFound;

        const tag: codec.Tag = switch (value) {
            .boolean => .boolean,
            .int => .int_signed,
            .uint => .int_unsigned,
            .text => .string,
            .reference => .reference,
            .decimal => .decimal,
            .date => .date,
            .time => .time,
            .timestamp => .timestamp,
        };
        const want: codec.Tag = switch (desc.kind) {
            .boolean => .boolean,
            .int_signed => .int_signed,
            .int_unsigned => .int_unsigned,
            .text => .string,
            .reference => .reference,
            .decimal => .decimal,
            .date => .date,
            .time => .time,
            .timestamp => .timestamp,
        };
        if (tag != want) return error.ClassMismatch;

        var vb: std.ArrayList(u8) = .empty;
        switch (value) {
            .boolean => |v| try vb.append(a, @intFromBool(v)),
            .int => |v| {
                var b: [8]u8 = undefined;
                std.mem.writeInt(u64, &b, @bitCast(v), .little);
                try vb.appendSlice(a, &b);
            },
            .uint => |v| {
                var b: [8]u8 = undefined;
                std.mem.writeInt(u64, &b, v, .little);
                try vb.appendSlice(a, &b);
            },
            .text => |v| try vb.appendSlice(a, v),
            .decimal, .date, .time, .timestamp => |v| {
                var b: [8]u8 = undefined;
                std.mem.writeInt(u64, &b, @bitCast(v), .little);
                try vb.appendSlice(a, &b);
            },
            .reference => |oid| {
                if (!std.mem.eql(u8, &oid.database_id, &self.db.db_id)) return error.WrongDatabase;
                try vb.appendSlice(a, &oid.database_id);
                var b: [8]u8 = undefined;
                std.mem.writeInt(u64, &b, oid.serial, .little);
                try vb.appendSlice(a, &b);
            },
        }

        const new_payload = try codec.replaceProperty(a, r.payload, property_id, tag, vb.items);
        // No-op: identical canonical payload stages nothing.
        if (std.mem.eql(u8, new_payload, r.payload)) return;
        try staging.checkStagedLimits(self, new_payload.len);
        self.staged_bytes += new_payload.len;

        const staged = StagedObject{
            .class_id = r.class_id,
            .layout_version = r.layout_version,
            .payload = new_payload,
            .base_edition = r.edition,
            .flags = r.flags,
        };
        if (self.created.getPtr(serial)) |slot| {
            const kept_flags = slot.flags;
            slot.* = staged;
            slot.flags = kept_flags;
            return;
        }
        try self.updated.put(a, serial, staged);
    }

    fn T_def_class_id(comptime T: type) u64 {
        return comptime schema.classDefOf(T).class_id;
    }

    fn decodeDynamicValue(kind: registry_mod.DynamicValueKind, view: codec.PropertyView, alloc: std.mem.Allocator) Error!DynamicValue {
        if (view.value.len > 1 << 20) return error.CorruptionDetected;
        return switch (kind) {
            .boolean => blk: {
                if (view.value.len != 1 or view.tag != .boolean) return error.CorruptionDetected;
                break :blk .{ .boolean = view.value[0] != 0 };
            },
            .int_signed => blk: {
                if (view.value.len != 8 or view.tag != .int_signed) return error.CorruptionDetected;
                break :blk .{ .int = @bitCast(std.mem.readInt(u64, view.value[0..8], .little)) };
            },
            .int_unsigned => blk: {
                if (view.value.len != 8 or view.tag != .int_unsigned) return error.CorruptionDetected;
                break :blk .{ .uint = std.mem.readInt(u64, view.value[0..8], .little) };
            },
            .text => blk: {
                if (view.tag != .string) return error.CorruptionDetected;
                break :blk .{ .text = alloc.dupe(u8, view.value) catch return error.OutOfMemory };
            },
            .reference => blk: {
                if (view.value.len != 24 or view.tag != .reference) return error.CorruptionDetected;
                var oid: ids.Oid = undefined;
                @memcpy(&oid.database_id, view.value[0..16]);
                oid.serial = std.mem.readInt(u64, view.value[16..24], .little);
                break :blk .{ .reference = oid };
            },
            .decimal => blk: {
                if (view.value.len != 8 or view.tag != .decimal) return error.CorruptionDetected;
                break :blk .{ .decimal = @bitCast(std.mem.readInt(u64, view.value[0..8], .little)) };
            },
            .date => blk: {
                if (view.value.len != 8 or view.tag != .date) return error.CorruptionDetected;
                break :blk .{ .date = @bitCast(std.mem.readInt(u64, view.value[0..8], .little)) };
            },
            .time => blk: {
                if (view.value.len != 8 or view.tag != .time) return error.CorruptionDetected;
                break :blk .{ .time = @bitCast(std.mem.readInt(u64, view.value[0..8], .little)) };
            },
            .timestamp => blk: {
                if (view.value.len != 8 or view.tag != .timestamp) return error.CorruptionDetected;
                break :blk .{ .timestamp = @bitCast(std.mem.readInt(u64, view.value[0..8], .little)) };
            },
        };
    }

    // ---- raw collection / inverse / member-key operations ------------------
    // Wire-level variants for the remote authority: canonical key bytes
    // instead of comptime key types, serials instead of typed refs. They
    // share the staged-delta, dependency-recording, and validation paths
    // with the typed API.

    /// Append one member to a MULTI-member dynamic reference
    /// (dict-typed attr; JADE shared-dict semantics). The op replays
    /// over the committed edge set at read/apply time.
    pub fn dynamicMemberAdd(self: *Transaction, serial: u64, prop_id: u32, member: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        if (serial >= ids.shared_serial_base) return error.LifetimeViolation;
        _ = try staging.resolveSerial(self, serial);
        _ = try staging.resolveSerial(self, member);
        try self.dynamic_member_ops.append(self.arena(), .{ .from = serial, .prop_id = prop_id, .member = member, .remove = false });
    }

    /// Remove one member from a multi-member dynamic reference.
    pub fn dynamicMemberRemove(self: *Transaction, serial: u64, prop_id: u32, member: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        _ = try staging.resolveSerial(self, serial);
        try self.dynamic_member_ops.append(self.arena(), .{ .from = serial, .prop_id = prop_id, .member = member, .remove = true });
    }

    /// The FINAL member set of one multi-member dynamic reference:
    /// committed edges replayed with this transaction's op log
    /// (deduped, order-preserving).
    /// The returned slice is allocated with `alloc` and holds EXACTLY
    /// `len` members — `alloc.free(slice)` is valid, the same contract
    /// as the other Raw faces (inverseOfRaw etc.).
    pub fn dynamicMemberMembersRaw(self: *Transaction, serial: u64, prop_id: u32, alloc: std.mem.Allocator) Error![]u64 {
        var out: std.ArrayListUnmanaged(u64) = .empty;
        defer out.deinit(alloc);
        var stmt = try self.db.prepareCached(
            "SELECT to_serial FROM reference_edges WHERE from_serial = ? AND property_id = ?;",
        );
        defer stmt.reset();
        try stmt.bindInt(1, @intCast(serial));
        try stmt.bindInt(2, @intCast(prop_id));
        while (try stmt.step() == .row) {
            const m: u64 = @intCast(@max(stmt.columnInt(0), 0));
            var dup = false;
            for (out.items) |x| {
                if (x == m) dup = true;
            }
            if (!dup) try out.append(alloc, m);
        }
        for (self.dynamic_member_ops.items) |op| {
            if (op.from != serial or op.prop_id != prop_id) continue;
            if (op.remove) {
                var i: usize = 0;
                while (i < out.items.len) : (i += 1) {
                    if (out.items[i] == op.member) {
                        _ = out.orderedRemove(i);
                        break;
                    }
                }
            } else {
                var dup = false;
                for (out.items) |x| {
                    if (x == op.member) dup = true;
                }
                if (!dup) try out.append(alloc, op.member);
            }
        }
        return try alloc.dupe(u64, out.items);
    }

    /// Create a set by element class id (wire face).
    pub fn createSetRaw(self: *Transaction, element_class_id: u64) Error!u64 {
        try self.requireActive();
        try self.requireWrite();
        const serial = self.db.allocateSerial() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.StorageError,
        };
        const meta: coll.CollectionMeta = .{
            .element_class_id = element_class_id,
            .key_kind = .set,
            .unique_keys = true,
            .revision = 0,
        };
        try self.created_collections.put(self.arena(), serial, meta);
        _ = try self.collectionDelta(serial, meta);
        return serial;
    }

    /// Payload-level sequence create (remote `create_collection`
    /// kind=2, protocol v4). See `createSeq`.
    pub fn createSeqRaw(self: *Transaction, element_class_id: u64) Error!u64 {
        try self.requireActive();
        try self.requireWrite();
        const serial = self.db.allocateSerial() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.StorageError,
        };
        const meta: coll.CollectionMeta = .{
            .element_class_id = element_class_id,
            .key_kind = .sequence,
            .unique_keys = true,
            .revision = 0,
        };
        try self.created_collections.put(self.arena(), serial, meta);
        _ = try self.collectionDelta(serial, meta);
        return serial;
    }

    /// Create a dictionary by element class id + key kind (wire face).
    pub fn createDictRaw(self: *Transaction, element_class_id: u64, key_kind: u8, unique: bool) Error!u64 {
        try self.requireActive();
        try self.requireWrite();
        // Argument validation: 1..3 are the dict key kinds (set = 0 and
        // sequence = 4 are not dict-addressable). Not a class mismatch.
        if (key_kind < 1 or key_kind > 3) return error.InvalidArgument;
        const serial = self.db.allocateSerial() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.StorageError,
        };
        const meta: coll.CollectionMeta = .{
            .element_class_id = element_class_id,
            .key_kind = @fromBackingInt(@intCast(key_kind)),
            .unique_keys = unique,
            .revision = 0,
        };
        try self.created_collections.put(self.arena(), serial, meta);
        _ = try self.collectionDelta(serial, meta);
        return serial;
    }

    /// Raw seq append (dynamic/owned-collection face): resolve the
    /// member (read dependency + existence) and append at the next
    /// position — the same bytes seqAppend stages for typed handles.
    pub fn seqAppendRaw(self: *Transaction, coll_serial: u64, member_serial: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        _ = try staging.resolveSerial(self, member_serial);
        const meta = try self.checkCollection(.sequence, coll_serial);
        const d = try self.collectionDelta(coll_serial, meta);
        const a = self.arena();
        const entries = try self.seqOverlay(coll_serial, d);
        const next: u64 = if (entries.items.len == 0)
            0
        else
            std.mem.readInt(u64, entries.items[entries.items.len - 1].key[0..8], .big) + 1;
        var kb: [8]u8 = undefined;
        const key = try a.dupe(u8, posToKey(next, &kb));
        try entries.append(a, .{ .key = key, .member = member_serial });
    }

    /// Raw seq members in position order (dynamic face).
    pub fn seqMembersRaw(self: *Transaction, coll_serial: u64, alloc: std.mem.Allocator) Error![]u64 {
        try self.requireActive();
        try self.chargeIterator();
        _ = try self.checkCollection(.sequence, coll_serial);
        const entries = try self.finalEntries(coll_serial, self.arena());
        const out = alloc.alloc(u64, entries.items.len) catch return error.OutOfMemory;
        for (entries.items, 0..) |e, i| out[i] = e.member;
        return out;
    }

    /// Raw seq remove-at (index semantics, tail shifts left — the
    /// typed seqRemoveAt rules).
    pub fn seqRemoveAtRaw(self: *Transaction, coll_serial: u64, position: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const meta = try self.checkCollection(.sequence, coll_serial);
        const d = try self.collectionDelta(coll_serial, meta);
        const a = self.arena();
        const entries = try self.seqOverlay(coll_serial, d);
        if (position >= entries.items.len) return error.NotFound;
        _ = entries.orderedRemove(@intCast(position));
        var i: usize = @intCast(position);
        while (i < entries.items.len) : (i += 1) {
            const pos = std.mem.readInt(u64, entries.items[i].key[0..8], .big);
            var kb: [8]u8 = undefined;
            entries.items[i].key = try a.dupe(u8, posToKey(pos - 1, &kb));
        }
    }

    /// Raw seq clear: drop every entry (JADE Array.clear).
    pub fn seqClearRaw(self: *Transaction, coll_serial: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const meta = try self.checkCollection(.sequence, coll_serial);
        const d = try self.collectionDelta(coll_serial, meta);
        const entries = try self.seqOverlay(coll_serial, d);
        entries.clearRetainingCapacity();
    }

    /// Delete a collection by serial (wire face).
    pub fn deleteCollectionRaw(self: *Transaction, coll_serial: u64) Error!void {
        return self.deleteCollection(.{ .oid = .{ .database_id = self.db.db_id, .serial = coll_serial } });
    }

    /// Add a member serial to a set (wire face).
    pub fn setAddRaw(self: *Transaction, coll_serial: u64, member: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        _ = try staging.resolveSerial(self, member); // class check happens via element class below
        const meta = try self.checkCollectionNoDep(.set, coll_serial);
        const d = try self.collectionDelta(coll_serial, meta);
        try d.ops.append(self.arena(), .{ .add = .{ .key = "", .member = member } });
    }

    /// Remove a member serial from a set (wire face).
    pub fn setRemoveRaw(self: *Transaction, coll_serial: u64, member: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        _ = try staging.resolveSerial(self, member);
        const meta = try self.checkCollectionNoDep(.set, coll_serial);
        const d = try self.collectionDelta(coll_serial, meta);
        try d.ops.append(self.arena(), .{ .remove = .{ .key = "", .member = member } });
    }

    /// Set membership by serials (wire face).
    pub fn setContainsRaw(self: *Transaction, coll_serial: u64, member: u64) Error!bool {
        try self.requireActive();
        _ = try self.checkCollection(.set, coll_serial);
        var result = try self.entryExistsSnapshot(coll_serial, "", member);
        if (self.collection_deltas.get(coll_serial)) |d| {
            for (d.ops.items) |op| {
                switch (op) {
                    .add => |ad| {
                        if (ad.member == member) result = true;
                    },
                    .remove => |r| {
                        if (r.member) |rm| {
                            if (rm == member) result = false;
                        }
                    },
                }
            }
        }
        return result;
    }

    /// All member serials of a set (wire face).
    pub fn setMembersRaw(self: *Transaction, coll_serial: u64, alloc: std.mem.Allocator) Error![]u64 {
        try self.requireActive();
        try self.chargeIterator();
        _ = try self.checkCollection(.set, coll_serial);
        const a = self.arena();
        var members: std.ArrayList(u64) = .empty;
        {
            const conn = self.read_conn.?;
            var stmt = try conn.prepare(
                "SELECT member_serial FROM collection_entries WHERE collection_serial = ?;",
            );
            defer stmt.finalize();
            try stmt.bindInt(1, @intCast(coll_serial));
            while (try stmt.step() == .row) {
                try members.append(a, @intCast(@max(stmt.columnInt(0), 0)));
            }
        }
        if (self.collection_deltas.get(coll_serial)) |d| {
            for (d.ops.items) |op| {
                switch (op) {
                    .add => |ad| {
                        var present = false;
                        for (members.items) |m| {
                            if (m == ad.member) present = true;
                        }
                        if (!present) try members.append(a, ad.member);
                    },
                    .remove => |r| {
                        if (r.member) |rm| {
                            var i: usize = 0;
                            while (i < members.items.len) : (i += 1) {
                                if (members.items[i] == rm) {
                                    _ = members.orderedRemove(i);
                                    break;
                                }
                            }
                        }
                    },
                }
            }
        }
        std.mem.sort(u64, members.items, {}, std.sort.asc(u64));
        return alloc.dupe(u64, members.items) catch return error.OutOfMemory;
    }

    /// Dictionary put with an encoded key (wire face).
    pub fn dictPutRaw(self: *Transaction, coll_serial: u64, key: []const u8, member: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        // Same bound the typed face enforces in encodeKeyBytes. Without
        // this a remote dict_put could stage an oversized key that
        // commits into collection_entries and then fails EVERY later
        // dict scan with CorruptionDetected (iterators guard
        // max_key_len) — a one-call poison pill for the collection.
        if (key.len > coll.max_key_len) return error.KeyTooLong;
        _ = try staging.resolveSerial(self, member);
        const meta = try self.collectionMetaNoDep(coll_serial) orelse return error.NotFound;
        if (meta.key_kind == .set) return error.ClassMismatch;
        if (meta.unique_keys) {
            // INSERT-ONLY on unique dicts ("Uniqueness policy
            // semantics"): a key held by a DIFFERENT member conflicts at
            // stage time. Same member re-put = idempotent no-op.
            const held = try self.dictGetRaw(coll_serial, key);
            if (held) |h| {
                if (h != member) return error.DuplicateKey;
                return;
            }
        }
        const d = try self.collectionDelta(coll_serial, meta);
        const kb = try self.arena().dupe(u8, key);
        try d.ops.append(self.arena(), .{ .add = .{ .key = kb, .member = member } });
    }

    /// Dictionary remove with an encoded key (wire face).
    pub fn dictRemoveRaw(self: *Transaction, coll_serial: u64, key: []const u8) Error!void {
        try self.requireActive();
        try self.requireWrite();
        if (key.len > coll.max_key_len) return error.KeyTooLong;
        const meta = try self.collectionMetaNoDep(coll_serial) orelse return error.NotFound;
        if (meta.key_kind == .set) return error.ClassMismatch;
        const d = try self.collectionDelta(coll_serial, meta);
        const kb = try self.arena().dupe(u8, key);
        try d.ops.append(self.arena(), .{ .remove = .{ .key = kb, .member = null } });
    }

    /// Dictionary lookup with an encoded key (wire face).
    pub fn dictGetRaw(self: *Transaction, coll_serial: u64, key: []const u8) Error!?u64 {
        try self.requireActive();
        // Argument validation, not corruption: reject the oversized key
        // before the snapshot seek rather than letting the scan faces
        // classify it later (mirror of the dictPutRaw guard).
        if (key.len > coll.max_key_len) return error.KeyTooLong;
        const meta = try self.collectionMetaNoDep(coll_serial) orelse return error.NotFound;
        if (meta.key_kind == .set) return error.ClassMismatch;
        const snap_member: ?u64 = try self.firstMemberSnapshot(coll_serial, key);
        var result: ?u64 = snap_member;
        if (self.collection_deltas.get(coll_serial)) |d| {
            for (d.ops.items) |op| {
                switch (op) {
                    .add => |ad| {
                        if (std.mem.eql(u8, ad.key, key)) result = ad.member;
                    },
                    .remove => |r| {
                        if (!std.mem.eql(u8, r.key, key)) continue;
                        if (r.member) |rm| {
                            if (result == rm) result = null;
                        } else {
                            result = null;
                        }
                    },
                }
            }
        }
        try self.recordEntryDep(coll_serial, key, snap_member orelse 0);
        return result;
    }

    /// Encoded-key dictionary entry.
    pub const RawEntry = struct { key: []const u8, member: u64 };

    /// Iterate one dictionary as canonical key bytes + member serials,
    /// ordered by key then member. Caller owns the returned slice (alloc).
    pub fn dictIterRaw(self: *Transaction, coll_serial: u64, alloc: std.mem.Allocator) Error![]RawEntry {
        try self.requireActive();
        try self.chargeIterator();
        const meta = try self.collectionMeta(coll_serial) orelse return error.NotFound;
        if (meta.key_kind == .set) return error.ClassMismatch;
        const a = self.arena();
        var raw: std.ArrayList(coll.Entry) = .empty;
        {
            const conn = self.read_conn.?;
            var stmt = try conn.prepare(
                "SELECT key, member_serial FROM collection_entries WHERE collection_serial = ? ORDER BY key, member_serial;",
            );
            defer stmt.finalize();
            try stmt.bindInt(1, @intCast(coll_serial));
            while (try stmt.step() == .row) {
                const key_bytes = stmt.columnBlob(0);
                // Same malformed-row guard as the typed dictIter: an
                // oversized committed key is corruption, not data.
                if (key_bytes.len > coll.max_key_len) return error.CorruptionDetected;
                try raw.append(a, .{
                    .key = try a.dupe(u8, key_bytes),
                    .member = @intCast(@max(stmt.columnInt(1), 0)),
                });
            }
        }
        if (self.collection_deltas.get(coll_serial)) |d| {
            for (d.ops.items) |op| {
                switch (op) {
                    .add => |ad| {
                        var present = false;
                        for (raw.items) |e| {
                            if (std.mem.eql(u8, e.key, ad.key) and e.member == ad.member) {
                                present = true;
                                break;
                            }
                        }
                        if (!present) try raw.append(a, ad);
                    },
                    .remove => |r| {
                        var i: usize = 0;
                        while (i < raw.items.len) {
                            const e = raw.items[i];
                            const key_match = std.mem.eql(u8, e.key, r.key);
                            const member_match = r.member == null or r.member.? == e.member;
                            if (key_match and member_match) {
                                _ = raw.orderedRemove(i);
                            } else {
                                i += 1;
                            }
                        }
                    },
                }
            }
        }
        std.mem.sort(coll.Entry, raw.items, {}, coll.entryLess);
        const out = alloc.alloc(RawEntry, raw.items.len) catch return error.OutOfMemory;
        for (raw.items, 0..) |e, i| {
            out[i] = .{
                .key = alloc.dupe(u8, e.key) catch return error.OutOfMemory,
                .member = e.member,
            };
        }
        return out;
    }

    /// Inverse membership by relationship id (runtime form of inverseOf).
    pub fn inverseOfRaw(self: *Transaction, target: u64, rel_id: u32, alloc: std.mem.Allocator) Error![]u64 {
        try self.requireActive();
        try self.chargeIterator();
        try self.recordEdgeDep(target);
        const members = try self.inverseMembersRaw(target, rel_id, self.arena());
        std.mem.sort(u64, members.items, {}, std.sort.asc(u64));
        return alloc.dupe(u64, members.items) catch return error.OutOfMemory;
    }

    /// Encoded-key entry from an edge-derived dictionary.
    pub const RawMkEntry = struct { key: []const u8, member: u64 };

    /// Member-key dictionary iteration by relationship id: entries are
    /// (member-key bytes, member serial) ordered by key then member.
    /// Reflects the transaction's staged final state (read-your-writes,
    /// same merge as the typed `mkIter`) and records edge-version +
    /// edition deps.
    /// Untyped member-key seek by relationship id (the wire face's
    /// mk_get): the first member whose canonical key bytes equal `key`,
    /// or null. Fast path seeks the committed index when this
    /// transaction stages no writes; otherwise the staged final state
    /// merges in (same semantics as the typed `mkGet`).
    pub fn mkGetRaw(self: *Transaction, owner: u64, rel_id: u32, key: []const u8) Error!?u64 {
        try self.requireActive();
        const rel = self.db.registry.relationship(rel_id) orelse return error.NotFound;
        if (rel.member_key_property_ids.len == 0) return error.ClassMismatch;
        try self.recordEdgeDep(owner);

        if (self.created.count() + self.updated.count() + self.deleted.count() == 0) {
            var stmt = try self.read_conn.?.prepare(
                "SELECT member_serial FROM member_key_index WHERE relationship_id = ? AND owner_serial = ? AND key = ? ORDER BY member_serial LIMIT 1;",
            );
            defer stmt.finalize();
            try stmt.bindInt(1, @intCast(rel_id));
            try stmt.bindInt(2, @intCast(owner));
            try stmt.bindBlob(3, key);
            if (try stmt.step() != .row) return null;
            const member: u64 = @intCast(@max(stmt.columnInt(0), 0));
            _ = try staging.resolveSerial(self, member); // edition dependency
            return member;
        }

        const raw = try self.mkEntriesMerged(rel_id, owner);
        for (raw) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.member;
        }
        return null;
    }

    /// Untyped member-key dictionary size by relationship id (the wire
    /// face's mk_count).
    pub fn mkCountRaw(self: *Transaction, owner: u64, rel_id: u32) Error!u64 {
        const entries = try self.mkIterRaw(owner, rel_id, self.arena());
        return entries.len;
    }

    /// Iterate an edge-derived dictionary by rel id (wire face).
    pub fn mkIterRaw(self: *Transaction, owner: u64, rel_id: u32, alloc: std.mem.Allocator) Error![]RawMkEntry {
        try self.requireActive();
        try self.chargeIterator();
        const rel = self.db.registry.relationship(rel_id) orelse return error.NotFound;
        if (rel.member_key_property_ids.len == 0) return error.ClassMismatch;
        try self.recordEdgeDep(owner);

        const raw = try self.mkEntriesMerged(rel_id, owner);
        const out = alloc.alloc(RawMkEntry, raw.len) catch return error.OutOfMemory;
        for (raw, 0..) |e, i| {
            out[i] = .{
                .key = alloc.dupe(u8, e.key) catch return error.OutOfMemory,
                .member = e.member,
            };
        }
        return out;
    }

    // ---- commit -----------------------------------------------------------

    /// True when the transaction stages ANY mutation of ANY class
    /// (objects, collections, roots handled by `hasCollectionWrites`,
    /// dynamic membership ops, durable outbox events). The commit
    /// classifier and the server-execution `read_only` mode check share
    /// this one query so neither can drift from the other.
    pub fn hasStagedWrites(self: *Transaction) bool {
        return self.created.count() + self.updated.count() + self.deleted.count() > 0 or
            self.dynamic_member_ops.items.len > 0 or
            self.events.items.len > 0 or
            commit_mod.hasCollectionWrites(self);
    }

    /// Apply the transaction. Returns `Error!CommitResult`: OPTIMISTIC
    /// CONFLICTS ARE VALUES (`.conflict` with kind/serial/expected/found),
    /// deterministic rule violations are errors. Because the result is an
    /// error union wrapping a result union, `switch (tx.commit())` does
    /// not compile — bind first: `const r = tx.commit() catch |e| return e;`
    /// then `switch (r)` (README "Practical notes"). Every conflict-returning
    /// path rolls the storage transaction back before returning.
    pub fn commit(self: *Transaction) Error!CommitResult {
        try self.requireActive();
        const age_ms: u64 = @intCast(@max(
            @import("../diagnostics/events.zig").wallClockMillis() - self.begin_ms,
            0,
        ));
        if (age_ms > self.limits.max_duration_ms) {
            self.db.event_log.log("resource_limit", "limit=duration_ms age={d} max={d}", .{ age_ms, self.limits.max_duration_ms });
            self.abort();
            return error.TransactionExpired;
        }
        const has_writes = self.hasStagedWrites();
        if (self.mode == .read_only or !has_writes) {
            const r = try commit_mod.validateOnly(self);
            // A conflict VALUE already aborted the transaction inside
            // rollbackConflict (counted as discarded there); only real
            // completions count here.
            if (r == .committed) self.db.diag.txns_completed += 1;
            return r;
        }
        // Commit latency sample (ns) for the inspection API: measured
        // around the whole write-commit pipeline (validation through
        // durability + notification enqueue).
        const t0 = @import("../diagnostics/events.zig").monotonicNanos();
        const r = try commit_mod.commitWrite(self);
        const latency_ns = @import("../diagnostics/events.zig").monotonicNanos() - t0;
        self.db.diag.commit_latency_samples += 1;
        self.db.diag.commit_latency_ema_ns = if (self.db.diag.commit_latency_ema_ns == 0)
            latency_ns
        else
            self.db.diag.commit_latency_ema_ns * 7 / 8 + latency_ns / 8;
        if (r == .committed) self.db.diag.txns_completed += 1;
        // Callbacks execute outside the writer coordinator (the commit
        // mutex was released inside commitWrite) and never inside the
        // committed transaction.
        if (r == .committed) {
            self.db.notifications.dispatch();
        }
        return r;
    }

    /// One prepared statement re-bound per serial: stream all of `T` (edition deps conflict like `tx.get`).
    pub fn streamInstances(self: *Transaction, comptime T: type) Error!PayloadStream {
        return self.streamInstancesFiltered(T, .{});
    }

    /// Stream options: `after_serial` resumes the extent ABOVE a serial
    /// (warm-index catch-up — an indexer that ingested everything up to
    /// and including `after_serial` re-streams only newer rows). The
    /// filter is applied to the extent enumeration itself, so skipped
    /// rows cost nothing (no per-row skip).
    pub const StreamOptions = struct {
        after_serial: u64 = 0,
    };

    /// `streamInstances` with budget/edition filters (staged deletes excluded).
    pub fn streamInstancesFiltered(self: *Transaction, comptime T: type, options: StreamOptions) Error!PayloadStream {
        try self.requireActive();
        const def = comptime schema.classDefOf(T);
        const serials = try self.allInstancesRaw(def.class_id, self.arena());
        // Apply the resume filter across the materialized extent (committed
        // + staged, already sorted). Cost: one linear pass over serials —
        // the PAYLOADS still cost nothing until next() reaches them.
        var start_idx: usize = 0;
        if (options.after_serial > 0) {
            // binary search the first serial > after_serial
            var lo: usize = 0;
            var hi: usize = serials.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (serials[mid] <= options.after_serial) lo = mid + 1 else hi = mid;
            }
            start_idx = lo;
        }
        const conn = self.read_conn.?;
        // One statement, re-bound per committed row.
        const stmt = try conn.prepare(
            "SELECT edition, payload FROM objects WHERE serial = ?;",
        );
        // Track the stream so an ABANDONED one (never drained, never
        // deinit'd) still gets its statement finalized at deinit/abort.
        // The tracker owns a heap copy; the caller's copy shares the
        // statement and clears the tracker slot on its own deinit.
        const tracked = try self.arena().create(PayloadStream);
        tracked.* = .{
            .tx = self,
            .serials = serials[start_idx..],
            .i = 0,
            .stmt = stmt,
            .done = false,
            .slot_ptr = null,
        };
        try self.open_streams.append(self.arena(), tracked);
        tracked.slot_ptr = &self.open_streams.items[self.open_streams.items.len - 1];
        return tracked.*;
    }

    /// The stream handle: next() yields per-row entries.
    pub const PayloadStream = struct {
        tx: *Transaction,
        serials: []const u64,
        i: usize,
        stmt: sqlite.Stmt,
        /// Set once `next()` has returned null (statement finalized).
        done: bool,
        /// When the stream was created through `streamInstances` (i.e. the
        /// transaction tracks it), this points at the open_streams slot so
        /// the tracker entry can be cleared. Stack-created streams leave it
        /// null; `Transaction.deinit` finalizes abandoned streams via the
        /// tracker regardless.
        slot_ptr: ?*?*PayloadStream,

        /// One streamed row: serial + edition + payload.
        pub const Entry = struct {
            serial: u64,
            /// Transaction-arena bytes; valid until the transaction ends.
            payload: []const u8,
        };

        /// Release the statement early. Idempotent; also called by the
        /// final `next()`, and by `Transaction.deinit` for abandoned
        /// streams (an unfinished stream must never leak a statement).
        pub fn deinit(self: *PayloadStream) void {
            if (!self.done) {
                self.stmt.finalize();
                self.done = true;
            }
            if (self.slot_ptr) |sp| {
                sp.* = null; // tracker slot cleared: tx.deinit skips
                // null slots (a spent stream is already finalized)
                self.slot_ptr = null;
            }
        }

        /// Advance to the next live instance. Returns null at the end of
        /// the extent (finalizes the statement; the stream is then spent).
        pub fn next(self: *PayloadStream) Error!?Entry {
            if (self.done) return null;
            errdefer self.deinit();
            while (self.i < self.serials.len) {
                const serial = self.serials[self.i];
                self.i += 1;
                const a = self.tx.arena();

                // Overlay first: staged create/update wins over the
                // committed row (read-your-writes). The recorded edition
                // is the staged base_edition — 0 for fresh creates, i.e.
                // the same absence-dependency semantics `resolve` uses.
                if (self.tx.created.get(serial)) |staged| {
                    try self.tx.read_set.put(a, serial, staged.base_edition);
                    try self.chargeRead();
                    return .{ .serial = serial, .payload = staged.payload };
                }
                if (self.tx.updated.get(serial)) |staged| {
                    try self.tx.read_set.put(a, serial, staged.base_edition);
                    try self.chargeRead();
                    return .{ .serial = serial, .payload = staged.payload };
                }

                // Committed row: one re-bind + step (edition + payload in
                // the same statement — no per-object re-prepare).
                self.stmt.reset();
                try self.stmt.bindInt(1, @intCast(serial));
                if (try self.stmt.step() != .row) continue; // vanished from the snapshot: skip
                const edition: u64 = @intCast(@max(self.stmt.columnInt(0), 0));
                try self.tx.read_set.put(a, serial, edition);
                try self.chargeRead();
                return .{ .serial = serial, .payload = try a.dupe(u8, self.stmt.columnBlob(1)) };
            }
            self.deinit();
            return null;
        }

        /// Shared post-read accounting: object-read counter + max_reads
        /// (ERROR, never truncation — resolve()'s charge check, same
        /// arithmetic and same event-log line).
        fn chargeRead(self: *PayloadStream) Error!void {
            self.tx.db.diag.object_reads += 1;
            if (self.tx.read_set.count() > self.tx.limits.max_reads) {
                self.tx.db.event_log.log("resource_limit", "limit=reads count={d} max={d}", .{ self.tx.read_set.count(), self.tx.limits.max_reads });
                return error.ResourceLimitExceeded;
            }
        }
    };
};

/// Field type of `T.field_sel` after normalizing the selector.
fn GetFieldT(comptime T: type, comptime field_sel: anytype) type {
    return @FieldType(T, @import("../model/schema.zig").fieldName(field_sel));
}
