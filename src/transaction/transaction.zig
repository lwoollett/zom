//! Snapshot transactions with serializable optimistic validation
//! (spec.md "Transaction semantics" and "Commit protocol").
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

pub const Mode = enum { read_only, read_write };

pub const Error = error{
    TransactionClosed,
    WriteToReadOnly,
    NotFound,
    WrongDatabase,
    ClassMismatch,
    SchemaMismatch,
    DuplicateRequestKey,
    ImmutableViolation,
    DeleteRestricted,
    CascadeLimitExceeded,
    OwnershipCycle,
    InvalidReference,
    DuplicateKey,
    RequestExpired,
    InjectedFault,
    OutcomeUnknown,
    ResourceLimitExceeded,
    TransactionExpired,
    LifetimeViolation,
    KeyTooLong,
    StorageError,
    OutOfMemory,
    CorruptionDetected,
};

pub const ConflictKind = enum {
    /// The object's edition changed since it was read.
    edition_mismatch,
    /// The object was absent when read but exists at validation time.
    absence_violated,
    /// The object was present when read but has been deleted.
    concurrent_delete,
    /// A collection's revision changed since it was read.
    collection_conflict,
    /// The root directory revision changed since it was read.
    root_conflict,
    /// Final-state uniqueness validation failed for a unique dictionary.
    duplicate_key,
    /// The incoming-reference set of a target changed since an inverse read.
    reference_conflict,
    /// One collection entry (per key) changed since it was read.
    entry_conflict,
};

pub const Conflict = struct {
    kind: ConflictKind,
    serial: u64,
    expected_edition: u64,
    found_edition: u64,
    /// For `.duplicate_key` on a member-key dictionary or one-to-one
    /// relationship: the relationship id whose final-state uniqueness
    /// failed (0 for plain unique-dictionary keys).
    rel_id: u32 = 0,
    /// For `.duplicate_key`: the dictionary owner (member-key) or the
    /// shared target (one-to-one) that holds the duplicate.
    owner_serial: u64 = 0,
    /// For `.duplicate_key`: the duplicated key bytes, when known.
    /// Points into the transaction's arena: read it before the
    /// transaction is deinited.
    key: ?[]const u8 = null,

    pub fn format(self: Conflict, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{s}(serial={d}, expected={d}, found={d}", .{
            @tagName(self.kind), self.serial, self.expected_edition, self.found_edition,
        });
        if (self.rel_id != 0 or self.owner_serial != 0) {
            try writer.print(", rel={d}, owner={d}", .{ self.rel_id, self.owner_serial });
        }
        if (self.key) |k| try writer.print(", key={any}", .{k});
        try writer.writeAll(")");
    }
};

pub const Committed = struct {
    /// Sequence this transaction is consistent with: the new sequence it
    /// created (write), or the current sequence it validated against
    /// (read-only / no writes).
    commit_sequence: u64,
};

pub const CommitResult = union(enum) {
    committed: Committed,
    conflict: Conflict,
};

pub const RequestKey = struct {
    client_id: [16]u8,
    request_id: [16]u8,
    /// Monotonic per-client sequence enabling outcome collection with
    /// durable rejection watermarks (T-22). Zero disables watermark logic.
    request_seq: u64 = 0,
};

/// A staged object mutation. Payload bytes live in the transaction arena.
const StagedObject = struct {
    class_id: u64,
    layout_version: u32,
    payload: []const u8,
    base_edition: u64,
    flags: u32 = 0,
};

/// Object flag bits (objects.flags column).
pub const flag_immutable: u32 = 1;

const Mutation = struct {
    op: u8, // 1=create, 2=update, 3=delete
    serial: u64,
    class_id: u64,
    payload: []const u8,
};

const RootWrite = struct {
    name: []const u8,
    member: ?u64,
    class_id: u64,
};

const StagedEvent = struct {
    topic: []const u8,
    payload: []const u8,
};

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

    created: std.AutoHashMapUnmanaged(u64, StagedObject) = .empty,
    updated: std.AutoHashMapUnmanaged(u64, StagedObject) = .empty,
    deleted: std.AutoHashMapUnmanaged(u64, void) = .empty,

    request_key: ?RequestKey = null,

    // Resource limits (spec.md "Resource controls"), copied at begin.
    limits: database.Limits = .{},
    begin_ms: i64 = 0,
    staged_bytes: u64 = 0,
    iterators_opened: u64 = 0,

    // Collections (P0): reads record revision dependencies; writes stage
    // deltas applied as `snapshot - removes + adds` at commit.
    collection_read_set: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    collection_deltas: std.AutoHashMapUnmanaged(u64, coll.CollectionDelta) = .empty,
    created_collections: std.AutoHashMapUnmanaged(u64, coll.CollectionMeta) = .empty,
    deleted_collections: std.AutoHashMapUnmanaged(u64, void) = .empty,

    // Named roots: reads depend on the root-directory revision.
    root_dep: ?u64 = null,
    root_writes: std.ArrayList(RootWrite) = .empty,

    // Derived inverse reads depend on per-target reference-edge versions
    // (spec "dependency_versions"): serial -> expected version, 0 = none.
    edge_read_set: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    // Fine-grained collection deps (P3 "finer-grained collection conflict
    // tracking"): "coll-LE ++ canonical-key bytes" -> expected member
    // serial (0 = absent). Point reads validate exactly the entry read;
    // iteration and counts keep the coarse collection-revision dep.
    entry_read_set: std.StringHashMapUnmanaged(u64) = .empty,

    // Durable outbox events staged by this transaction (spec "Notifications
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

    fn checkStagedLimits(self: *Transaction, extra_bytes: usize) Error!void {
        // One more object is about to be staged by the caller.
        const staged_objects = self.created.count() + self.updated.count() + self.deleted.count() + 1;
        if (staged_objects > self.limits.max_staged_objects) {
            self.db.event_log.log("resource_limit", "limit=staged_objects count={d} max={d}", .{ staged_objects, self.limits.max_staged_objects });
            return error.ResourceLimitExceeded;
        }
        if (self.staged_bytes + extra_bytes > self.limits.max_staged_bytes) {
            self.db.event_log.log("resource_limit", "limit=staged_bytes bytes={d} max={d}", .{ self.staged_bytes + extra_bytes, self.limits.max_staged_bytes });
            return error.ResourceLimitExceeded;
        }
    }

    /// Begin a transaction without a Session handle (remote authority use).
    pub fn beginUnowned(db: *database.Database, mode: Mode) !Transaction {
        return beginInternal(db, mode);
    }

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

        const seq = try readMetaU64(conn, "commit_seq") orelse return error.StorageError;

        var arena_state = std.heap.ArenaAllocator.init(db.allocator);
        errdefer arena_state.deinit();

        db.event_log.log("txn_begin", "mode={s} snapshot_seq={d}", .{ @tagName(mode), seq });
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
            self.db.event_log.logPlain("txn_abort");
        }
    }

    /// Release all transaction resources. Must be called exactly once.
    pub fn deinit(self: *Transaction) void {
        self.abort();
        self.read_set.deinit(self.arena());
        self.created.deinit(self.arena());
        self.updated.deinit(self.arena());
        self.deleted.deinit(self.arena());
        self.collection_read_set.deinit(self.arena());
        self.collection_deltas.deinit(self.arena());
        self.created_collections.deinit(self.arena());
        self.deleted_collections.deinit(self.arena());
        self.root_writes.deinit(self.arena());
        self.edge_read_set.deinit(self.arena());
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
        const value: T = init;
        var payload: std.ArrayList(u8) = .empty;
        try codec.encode(T, a, &value, &payload);

        try self.checkStagedLimits(payload.items.len);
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

    const Resolved = struct {
        class_id: u64,
        layout_version: u32,
        edition: u64,
        flags: u32 = 0,
        payload: []const u8,
    };

    /// Serial-based resolve without a compile-time class: overlay first,
    /// then snapshot; records the read dependency. Used by the relationship
    /// planner, which only knows classes at runtime.
    fn resolveSerial(self: *Transaction, serial: u64) Error!Resolved {
        if (self.deleted.contains(serial)) return error.NotFound;

        if (self.created.get(serial)) |staged| {
            return stagedToResolved(staged);
        }
        if (self.updated.get(serial)) |staged| {
            return stagedToResolved(staged);
        }

        const conn = self.read_conn.?;
        var stmt = try conn.prepare(
            "SELECT class_id, layout_version, edition, flags, payload FROM objects WHERE serial = ?;",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(serial));
        const step_res = try stmt.step();
        if (step_res != .row) {
            try self.read_set.put(self.arena(), serial, 0);
            return error.NotFound;
        }
        const edition: u64 = @intCast(@max(stmt.columnInt(2), 0));
        try self.read_set.put(self.arena(), serial, edition);
        if (self.read_set.count() > self.limits.max_reads) {
            return error.ResourceLimitExceeded;
        }
        return .{
            .class_id = @intCast(@max(stmt.columnInt(0), 0)),
            .layout_version = @intCast(std.math.clamp(stmt.columnInt(1), 0, std.math.maxInt(i32))),
            .edition = edition,
            .flags = @intCast(std.math.clamp(stmt.columnInt(3), 0, std.math.maxInt(u32))),
            .payload = try self.arena().dupe(u8, stmt.columnBlob(4)),
        };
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
            return self.checkClass(T, stagedToResolved(staged));
        }
        if (self.updated.get(serial)) |staged| {
            return self.checkClass(T, stagedToResolved(staged));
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
        if (self.read_set.count() > self.limits.max_reads) {
            self.db.event_log.log("resource_limit", "limit=reads count={d} max={d}", .{ self.read_set.count(), self.limits.max_reads });
            return error.ResourceLimitExceeded;
        }

        const resolved = Resolved{
            .class_id = @intCast(@max(stmt.columnInt(0), 0)),
            .layout_version = @intCast(std.math.clamp(stmt.columnInt(1), 0, std.math.maxInt(i32))),
            .edition = edition,
            .flags = @intCast(std.math.clamp(stmt.columnInt(3), 0, std.math.maxInt(u32))),
            .payload = try a.dupe(u8, stmt.columnBlob(4)),
        };
        return self.checkClass(T, resolved);
    }

    fn stagedToResolved(staged: StagedObject) Resolved {
        return .{
            .class_id = staged.class_id,
            .layout_version = staged.layout_version,
            .edition = staged.base_edition,
            .flags = staged.flags,
            .payload = staged.payload,
        };
    }

    fn checkClass(self: *Transaction, comptime T: type, r: Resolved) Error!Resolved {
        const def = comptime schema.classDefOf(T);
        if (r.class_id == def.class_id) {
            if (r.layout_version != def.layout_version) return error.SchemaMismatch;
            return r;
        }
        // Polymorphic read: the object's actual class may be a subclass
        // of T (spec.md "Inheritance"). The stored layout belongs to the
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

    /// Runtime-checked downcast (spec.md "Inheritance"): resolves the
    /// object's ACTUAL class and returns a typed ref to `Sub` when it is
    /// `Sub` or a subclass of `Sub`; null when it is not.
    pub fn cast(self: *Transaction, ref: anytype, comptime Sub: type) Error!?ids.Ref(Sub) {
        const r = try self.resolveSerial(ref.oid.serial);
        const want = comptime schema.classDefOf(Sub).class_id;
        if (!self.db.registry.isSubclassOf(r.class_id, want)) return null;
        return ids.Ref(Sub).fromOid(.{ .database_id = self.db.db_id, .serial = ref.oid.serial });
    }

    /// True when the object's actual class is `T` or a subclass of `T`.
    pub fn instanceOf(self: *Transaction, ref: anytype, comptime T: type) Error!bool {
        const r = try self.resolveSerial(ref.oid.serial);
        return self.db.registry.isSubclassOf(r.class_id, comptime schema.classDefOf(T).class_id);
    }

    /// Freeze an object: durable immutability (spec "Advanced cache
    /// policies"). Frozen objects reject every mutation until an explicit
    /// authority-level thaw (`Database.thaw`).
    pub fn freeze(self: *Transaction, ref: anytype) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const serial = ref.oid.serial;
        const r = try self.resolveSerial(serial);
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

    fn requireMutable(flags: u32) Error!void {
        if (flags & flag_immutable != 0) return error.ImmutableViolation;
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
            payload.items = @constCast(try self.preserveDynamicProps(def.class_id, r.payload, payload.items));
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
        try self.checkStagedLimits(payload.items.len);
        self.staged_bytes += payload.items.len;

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
    /// transaction discards it (its serial is still burned). Deleting a
    /// snapshot object records the read dependency first.
    pub fn delete(self: *Transaction, ref: anytype) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const T = @TypeOf(ref).zom_ref_target;
        const serial = ref.oid.serial;

        if (self.created.contains(serial)) {
            _ = self.created.remove(serial);
            // An object created and deleted in this transaction is simply
            // never persisted; no absence dependency can be violated because
            // its serial is never reused.
            return;
        }

        const r = try self.resolve(T, ref); // records dependency; fails if absent
        try requireMutable(r.flags);
        _ = self.updated.remove(serial);
        try self.deleted.put(self.arena(), serial, {});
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

    pub fn setCount(self: *Transaction, set_handle: anytype) Error!u64 {
        var it = try self.setIter(set_handle);
        _ = &it;
        return it.members.len;
    }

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
        const d = try self.collectionDelta(serial, meta);
        if (meta.unique_keys) {
            // A unique put assigns the key: clear any prior entry (snapshot
            // or earlier staged ops) before inserting the new member.
            try d.ops.append(self.arena(), .{ .remove = .{ .key = kb, .member = null } });
        }
        try d.ops.append(self.arena(), .{ .add = .{ .key = kb, .member = member.oid.serial } });
    }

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

    /// Stage the final reference edges of one object (created or updated in
    /// this transaction) for inverse computation. Unregistered classes have
    /// no relationship metadata and return an empty list.
    fn stagedEdgesOf(self: *Transaction, staged: StagedObject) Error![]const registry_mod.Edge {
        const vt = self.db.registry.classFor(staged.class_id) orelse return &.{};
        return vt.edges_of(staged.payload, self.arena()) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.CorruptionDetected,
        };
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
        const rel_id = comptime registry_mod.relIdOf(Source, field_sel);
        const target = target_ref.oid.serial;
        try self.recordEdgeDep(target);

        const a = self.arena();
        const members = try self.inverseMembersRaw(target, rel_id, a);
        std.mem.sort(u64, members.items, {}, std.sort.asc(u64));
        return .{ .db_id = self.db.db_id, .members = members.items, .i = 0 };
    }

    pub fn inverseCount(self: *Transaction, target_ref: anytype, comptime Source: type, comptime field_sel: anytype) Error!u64 {
        var it = try self.inverseOf(target_ref, Source, field_sel);
        _ = &it;
        return it.members.len;
    }

    pub fn inverseContains(self: *Transaction, target_ref: anytype, member: anytype, comptime Source: type, comptime field_sel: anytype) Error!bool {
        var it = try self.inverseOf(target_ref, Source, field_sel);
        _ = &it;
        while (it.next()) |m| {
            if (m.oid.serial == member.oid.serial) return true;
        }
        return false;
    }

    // ---- member-key dictionaries ---------------------------------------------
    // Derived dictionaries whose members come from a relationship and whose
    // keys come from a member property (spec "Member-key maintenance").
    // Computed from authoritative state: inverse membership (edges) plus
    // member payload reads (edition dependencies), so concurrent rekeys
    // conflict; changing the key property re-keys automatically.

    fn memberKeyInfo(comptime Source: type, comptime rel_sel: anytype) struct { rel_id: u32, key_field: []const u8, unique: bool } {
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
        const info = @TypeOf(rel.member_key);
        return .{
            .rel_id = @as(u32, @intCast(rel.id)),
            .key_field = schema.fieldName(rel.member_key.field),
            .unique = if (@hasField(info, "unique")) rel.member_key.unique else false,
        };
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
            for (try self.stagedEdgesOf(e.value_ptr.*)) |edge| {
                if (edge.relationship_id == rel_id and edge.to_serial == target) {
                    if (cond) |cd| {
                        if (!try self.stagedConditionHolds(e.value_ptr.*, cd)) continue;
                    }
                    try members.append(a, e.key_ptr.*);
                }
            }
        }
        var it2 = self.updated.iterator();
        while (it2.next()) |e| {
            for (try self.stagedEdgesOf(e.value_ptr.*)) |edge| {
                if (edge.relationship_id == rel_id and edge.to_serial == target) {
                    if (cond) |cd| {
                        if (!try self.stagedConditionHolds(e.value_ptr.*, cd)) continue;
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
        const r = try self.resolveSerial(serial);
        return self.stagedConditionHolds(.{
            .class_id = r.class_id,
            .layout_version = r.layout_version,
            .payload = r.payload,
            .base_edition = r.edition,
        }, cond);
    }

    fn stagedConditionHolds(self: *Transaction, staged: StagedObject, cond: registry_mod.Condition) Error!bool {
        const vt = self.db.registry.classFor(staged.class_id) orelse return false;
        const key = (vt.key_of(staged.payload, cond.property_id, self.arena()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptionDetected,
        }) orelse return false;
        return std.mem.eql(u8, key, cond.expected_key);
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
                _ = try self.resolveSerial(member);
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
                    for (try self.stagedEdgesOf(staged)) |edge| {
                        if (edge.relationship_id == rel_id) final_owner = edge.to_serial;
                    }
                    if (final_owner == null or final_owner.? != owner) continue;
                    if (rel.condition != null and !try self.stagedConditionHolds(staged, rel.condition.?)) continue;
                    const vt = self.db.registry.classFor(staged.class_id) orelse continue;
                    const key = (vt.key_of(staged.payload, rel.member_key_property_id, a) catch |err| switch (err) {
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

    pub fn mkIter(
        self: *Transaction,
        owner_ref: anytype,
        comptime Source: type,
        comptime rel_sel: anytype,
    ) Error!DictIterator(Source, @FieldType(Source, memberKeyInfo(Source, rel_sel).key_field)) {
        try self.requireActive();
        const info = comptime memberKeyInfo(Source, rel_sel);
        const K = @FieldType(Source, info.key_field);
        const a = self.arena();
        const owner = owner_ref.oid.serial;
        try self.recordEdgeDep(owner);

        const raw = try self.mkEntriesMerged(info.rel_id, owner);
        const entries = try a.alloc(DictEntry(Source, K), raw.len);
        for (raw, 0..) |e, i| {
            entries[i] = .{
                .key = try coll.decodeKey(K, e.key),
                .member = ids.Ref(Source).fromOid(.{ .database_id = self.db.db_id, .serial = e.member }),
            };
        }
        return .{ .entries = entries, .i = 0 };
    }

    pub fn mkGet(
        self: *Transaction,
        owner_ref: anytype,
        comptime Source: type,
        comptime rel_sel: anytype,
        key: anytype,
    ) Error!?ids.Ref(Source) {
        const info = comptime memberKeyInfo(Source, rel_sel);
        const K = @FieldType(Source, info.key_field);
        const owner = owner_ref.oid.serial;
        try self.recordEdgeDep(owner);
        var kb: [8]u8 = undefined;
        const kbytes = coll.encodeKey(K, key, &kb);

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
            _ = try self.resolveSerial(member); // edition dependency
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

    pub fn mkCount(self: *Transaction, owner_ref: anytype, comptime Source: type, comptime rel_sel: anytype) Error!u64 {
        var it = try self.mkIter(owner_ref, Source, rel_sel);
        _ = &it;
        return it.entries.len;
    }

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
            for (try self.stagedEdgesOf(staged)) |edge| {
                if (edge.relationship_id == rel_id) return edge.to_serial;
            }
            return null;
        }
        if (self.updated.get(serial)) |staged| {
            for (try self.stagedEdgesOf(staged)) |edge| {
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
        _ = try self.resolveSerial(serial); // dependency + existence
        try self.stageRootWrite(name, .{ .member = serial, .class_id = class_id });
    }

    pub fn setRoot(self: *Transaction, name: []const u8, ref: anytype) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const T = @TypeOf(ref).zom_ref_target;
        _ = try self.resolve(T, ref); // dependency + class check + existence
        const def = comptime schema.classDefOf(T);
        try self.stageRootWrite(name, .{ .member = ref.oid.serial, .class_id = def.class_id });
    }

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

    /// Stage a durable outbox event (spec "Notifications and events").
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
    // Ordered, position-based collections (spec "Required types" P1):
    // append assigns dense positions; insert/remove shift the tail. The
    // shifts are staged as ordered log ops over the canonical entry rows,
    // so the same sequential semantics, repair invariant, and revision
    // dependency model apply.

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
    fn finalEntries(self: *Transaction, serial: u64, a: std.mem.Allocator) Error!std.ArrayList(coll.Entry) {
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

    /// Append at the next dense position; returns the position.
    pub fn seqAppend(self: *Transaction, seq: anytype, member: anytype) Error!u64 {
        try self.requireActive();
        try self.requireWrite();
        const T = @TypeOf(seq).zom_element;
        _ = try self.resolve(T, member);
        const serial = seq.oid.serial;
        const meta = try self.checkCollection(.sequence, serial);
        const d = try self.collectionDelta(serial, meta);
        const a = self.arena();

        const entries = try self.finalEntries(serial, a);
        const next: u64 = if (entries.items.len == 0)
            0
        else
            std.mem.readInt(u64, entries.items[entries.items.len - 1].key[0..8], .big) + 1;

        var kb: [8]u8 = undefined;
        const key = posToKey(next, &kb);
        try d.ops.append(a, .{ .add = .{ .key = try a.dupe(u8, key), .member = member.oid.serial } });
        return next;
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

        const entries = try self.finalEntries(serial, a);
        if (position > entries.items.len) return error.NotFound;

        // Shift the tail right: remove each entry at pos >= `position`,
        // re-add at +1 (descending order so removals see original keys).
        var i: usize = entries.items.len;
        while (i > 0) {
            i -= 1;
            const pos = std.mem.readInt(u64, entries.items[i].key[0..8], .big);
            if (pos < position) break;
            try d.ops.append(a, .{ .remove = .{ .key = entries.items[i].key, .member = entries.items[i].member } });
            var kb: [8]u8 = undefined;
            const nk = posToKey(pos + 1, &kb);
            try d.ops.append(a, .{ .add = .{ .key = try a.dupe(u8, nk), .member = entries.items[i].member } });
        }
        var kb: [8]u8 = undefined;
        const key = posToKey(position, &kb);
        try d.ops.append(a, .{ .add = .{ .key = try a.dupe(u8, key), .member = member.oid.serial } });
    }

    /// Remove at `position`, shifting the tail left.
    pub fn seqRemoveAt(self: *Transaction, seq: anytype, position: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const serial = seq.oid.serial;
        const meta = try self.checkCollection(.sequence, serial);
        const d = try self.collectionDelta(serial, meta);
        const a = self.arena();

        const entries = try self.finalEntries(serial, a);
        if (position >= entries.items.len) return error.NotFound;

        try d.ops.append(a, .{ .remove = .{ .key = entries.items[position].key, .member = entries.items[position].member } });
        var i: usize = position + 1;
        while (i < entries.items.len) : (i += 1) {
            const pos = std.mem.readInt(u64, entries.items[i].key[0..8], .big);
            try d.ops.append(a, .{ .remove = .{ .key = entries.items[i].key, .member = entries.items[i].member } });
            var kb: [8]u8 = undefined;
            const nk = posToKey(pos - 1, &kb);
            try d.ops.append(a, .{ .add = .{ .key = try a.dupe(u8, nk), .member = entries.items[i].member } });
        }
    }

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

    pub fn seqIter(self: *Transaction, seq: anytype) Error!SeqIterator(@TypeOf(seq).zom_element) {
        try self.requireActive();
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

    pub const RawObject = struct {
        class_id: u64,
        layout_version: u32,
        edition: u64,
        payload: []const u8,
    };

    pub fn createRaw(self: *Transaction, class_id: u64, layout_version: u32, payload: []const u8) Error!u64 {
        try self.requireActive();
        try self.requireWrite();
        const a = self.arena();
        try self.checkStagedLimits(payload.len);
        const serial = self.db.allocateSerial() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.StorageError,
        };
        self.staged_bytes += payload.len;
        try self.created.put(a, serial, .{
            .class_id = class_id,
            .layout_version = layout_version,
            .payload = try a.dupe(u8, payload),
            .base_edition = 0,
        });
        return serial;
    }

    pub fn readRaw(self: *Transaction, serial: u64) Error!RawObject {
        try self.requireActive();
        if (serial >= ids.shared_serial_base) return error.LifetimeViolation;
        const r = try self.resolveSerial(serial);
        return .{
            .class_id = r.class_id,
            .layout_version = r.layout_version,
            .edition = r.edition,
            .payload = r.payload,
        };
    }

    pub fn updateRaw(self: *Transaction, serial: u64, class_id: u64, layout_version: u32, payload: []const u8) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const a = self.arena();
        if (serial >= ids.shared_serial_base) return error.LifetimeViolation;
        const r = try self.resolveSerial(serial);
        if (r.class_id != class_id) return error.ClassMismatch;
        try requireMutable(r.flags);
        const final_payload = try self.preserveDynamicProps(class_id, r.payload, payload);
        // No-op update: identical payload stages nothing (no edition bump).
        if (std.mem.eql(u8, final_payload, r.payload)) return;
        try self.checkStagedLimits(final_payload.len);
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

    pub fn deleteBySerial(self: *Transaction, serial: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        if (serial >= ids.shared_serial_base) return error.LifetimeViolation;
        if (self.created.contains(serial)) {
            _ = self.created.remove(serial);
            return;
        }
        const r = try self.resolveSerial(serial);
        try requireMutable(r.flags);
        _ = self.updated.remove(serial);
        try self.deleted.put(self.arena(), serial, {});
    }

    // ---- dynamic properties (spec "Dynamic properties") ---------------------

    pub const DynamicValue = union(enum) {
        boolean: bool,
        int: i64,
        uint: u64,
        text: []const u8,
        reference: ids.Oid,
    };

    /// Read one descriptor-backed dynamic property. String slices are
    /// arena-owned (valid until the transaction ends).
    pub fn getDynamic(self: *Transaction, serial: u64, property_id: u32) Error!?DynamicValue {
        try self.requireActive();
        const r = try self.resolveSerial(serial);
        const desc = self.db.registry.dynamicPropertyFor(r.class_id, property_id) orelse return error.NotFound;
        const view = (try codec.readProperty(r.payload, property_id)) orelse return null;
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
        const r = try self.resolveSerial(serial);
        try requireMutable(r.flags);
        const desc = self.db.registry.dynamicPropertyFor(r.class_id, property_id) orelse return error.NotFound;

        const tag: codec.Tag = switch (value) {
            .boolean => .boolean,
            .int => .int_signed,
            .uint => .int_unsigned,
            .text => .string,
            .reference => .reference,
        };
        const want: codec.Tag = switch (desc.kind) {
            .boolean => .boolean,
            .int_signed => .int_signed,
            .int_unsigned => .int_unsigned,
            .text => .string,
            .reference => .reference,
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
        try self.checkStagedLimits(new_payload.len);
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

    /// Static re-encodes (set/updateRaw/planner nullify) rebuild payloads
    /// from the decoded struct and would drop descriptor-backed dynamic
    /// properties; splice them through from the old payload instead.
    fn preserveDynamicProps(self: *Transaction, class_id: u64, old_payload: []const u8, new_payload: []const u8) Error![]const u8 {
        const dyns = self.db.registry.dynamicPropertiesOf(class_id);
        if (dyns.len == 0) return new_payload;
        var current = new_payload;
        for (dyns) |desc| {
            if (try codec.readProperty(old_payload, desc.property_id)) |view| {
                current = try codec.replaceProperty(self.arena(), current, desc.property_id, view.tag, view.value);
            }
        }
        return current;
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
        };
    }

    /// Reference edges implied by descriptor-backed dynamic reference
    /// properties of one staged object (relationship_id 0).
    fn dynamicRefEdges(self: *Transaction, staged: StagedObject) Error![]const registry_mod.Edge {
        const a = self.arena();
        var out: std.ArrayList(registry_mod.Edge) = .empty;
        for (self.db.registry.dynamicPropertiesOf(staged.class_id)) |desc| {
            if (desc.kind != .reference) continue;
            const view = (try codec.readProperty(staged.payload, desc.property_id)) orelse continue;
            if (view.value.len != 24) return error.CorruptionDetected;
            try out.append(a, .{
                .property_id = desc.property_id,
                .relationship_id = 0,
                .to_serial = std.mem.readInt(u64, view.value[16..24], .little),
            });
        }
        return out.items;
    }

    // ---- raw collection / inverse / member-key operations ------------------
    // Wire-level variants for the remote authority: canonical key bytes
    // instead of comptime key types, serials instead of typed refs. They
    // share the staged-delta, dependency-recording, and validation paths
    // with the typed API.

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

    pub fn createDictRaw(self: *Transaction, element_class_id: u64, key_kind: u8, unique: bool) Error!u64 {
        try self.requireActive();
        try self.requireWrite();
        if (key_kind < 1 or key_kind > 3) return error.ClassMismatch;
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

    pub fn deleteCollectionRaw(self: *Transaction, coll_serial: u64) Error!void {
        return self.deleteCollection(.{ .oid = .{ .database_id = self.db.db_id, .serial = coll_serial } });
    }

    pub fn setAddRaw(self: *Transaction, coll_serial: u64, member: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        _ = try self.resolveSerial(member); // class check happens via element class below
        const meta = try self.checkCollectionNoDep(.set, coll_serial);
        const d = try self.collectionDelta(coll_serial, meta);
        try d.ops.append(self.arena(), .{ .add = .{ .key = "", .member = member } });
    }

    pub fn setRemoveRaw(self: *Transaction, coll_serial: u64, member: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        _ = try self.resolveSerial(member);
        const meta = try self.checkCollectionNoDep(.set, coll_serial);
        const d = try self.collectionDelta(coll_serial, meta);
        try d.ops.append(self.arena(), .{ .remove = .{ .key = "", .member = member } });
    }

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

    pub fn setCountRaw(self: *Transaction, coll_serial: u64, alloc: std.mem.Allocator) Error![]u64 {
        try self.requireActive();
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

    pub fn dictPutRaw(self: *Transaction, coll_serial: u64, key: []const u8, member: u64) Error!void {
        try self.requireActive();
        try self.requireWrite();
        _ = try self.resolveSerial(member);
        const meta = try self.collectionMetaNoDep(coll_serial) orelse return error.NotFound;
        if (meta.key_kind == .set) return error.ClassMismatch;
        const d = try self.collectionDelta(coll_serial, meta);
        const kb = try self.arena().dupe(u8, key);
        if (meta.unique_keys) {
            try d.ops.append(self.arena(), .{ .remove = .{ .key = kb, .member = null } });
        }
        try d.ops.append(self.arena(), .{ .add = .{ .key = kb, .member = member } });
    }

    pub fn dictRemoveRaw(self: *Transaction, coll_serial: u64, key: []const u8) Error!void {
        try self.requireActive();
        try self.requireWrite();
        const meta = try self.collectionMetaNoDep(coll_serial) orelse return error.NotFound;
        if (meta.key_kind == .set) return error.ClassMismatch;
        const d = try self.collectionDelta(coll_serial, meta);
        const kb = try self.arena().dupe(u8, key);
        try d.ops.append(self.arena(), .{ .remove = .{ .key = kb, .member = null } });
    }

    pub fn dictGetRaw(self: *Transaction, coll_serial: u64, key: []const u8) Error!?u64 {
        try self.requireActive();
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

    pub const RawEntry = struct { key: []const u8, member: u64 };

    /// Iterate one dictionary as canonical key bytes + member serials,
    /// ordered by key then member. Caller owns the returned slice (alloc).
    pub fn dictIterRaw(self: *Transaction, coll_serial: u64, alloc: std.mem.Allocator) Error![]RawEntry {
        try self.requireActive();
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
                try raw.append(a, .{
                    .key = try a.dupe(u8, stmt.columnBlob(0)),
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
        try self.recordEdgeDep(target);
        const members = try self.inverseMembersRaw(target, rel_id, self.arena());
        std.mem.sort(u64, members.items, {}, std.sort.asc(u64));
        return alloc.dupe(u64, members.items) catch return error.OutOfMemory;
    }

    pub const RawMkEntry = struct { key: []const u8, member: u64 };

    /// Member-key dictionary iteration by relationship id: entries are
    /// (member-key bytes, member serial) ordered by key then member.
    /// Reflects the transaction's staged final state (read-your-writes,
    /// same merge as the typed `mkIter`) and records edge-version +
    /// edition deps.
    pub fn mkIterRaw(self: *Transaction, owner: u64, rel_id: u32, alloc: std.mem.Allocator) Error![]RawMkEntry {
        try self.requireActive();
        const rel = self.db.registry.relationship(rel_id) orelse return error.NotFound;
        if (rel.member_key_property_id == 0) return error.ClassMismatch;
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
        const has_writes = self.created.count() + self.updated.count() + self.deleted.count() > 0 or
            self.hasCollectionWrites();
        if (self.mode == .read_only or !has_writes) {
            return self.validateOnly();
        }
        const result = try self.commitWrite();
        // Callbacks execute outside the writer coordinator (the commit
        // mutex was released inside commitWrite) and never inside the
        // committed transaction.
        if (result == .committed) {
            self.db.notifications.dispatch();
        }
        return result;
    }

    fn hasCollectionWrites(self: *Transaction) bool {
        if (self.root_writes.items.len > 0) return true;
        if (self.deleted_collections.count() > 0) return true;
        if (self.created_collections.count() > 0) return true;
        var it = self.collection_deltas.iterator();
        while (it.next()) |e| {
            if (!e.value_ptr.*.isEmpty()) return true;
        }
        return false;
    }

    /// Validate a read-only (or empty) transaction's dependencies against
    /// current committed state. Logical commit; no new commit sequence.
    fn validateOnly(self: *Transaction) Error!CommitResult {
        const db = self.db;
        db.mutex.lock();
        defer db.mutex.unlock();

        try db.writer.exec("BEGIN DEFERRED;");
        errdefer db.writer.exec("ROLLBACK;") catch {};

        const seq_now = try readMetaU64(db.writer, "commit_seq") orelse return error.StorageError;
        const epoch_now = try readMetaU64(db.writer, "schema_epoch") orelse 1;
        if (epoch_now != self.schema_epoch) {
            return error.SchemaMismatch;
        }

        if (try self.validateReadSet(db.writer)) |c| return self.rollbackConflict(c);
        if (try self.validateCollectionReadSet(db.writer)) |c| return self.rollbackConflict(c);
        if (try self.validateRootDep(db.writer)) |c| return self.rollbackConflict(c);
        if (try self.validateEdgeReadSet(db.writer)) |c| return self.rollbackConflict(c);
        if (try self.validateEntryReadSet(db.writer)) |c| return self.rollbackConflict(c);
        try db.writer.exec("COMMIT;");
        self.state = .committed;
        self.db.event_log.log("txn_validated", "mode={s} seq={d}", .{ @tagName(self.mode), seq_now });
        self.abort(); // close snapshot; results are certified as of seq_now
        return .{ .committed = .{ .commit_sequence = seq_now } };
    }

    /// Full write commit under the single-writer coordinator.
    fn commitWrite(self: *Transaction) Error!CommitResult {
        const db = self.db;
        db.mutex.lock();
        defer db.mutex.unlock();

        try db.writer.exec("BEGIN IMMEDIATE;");
        // After the durable COMMIT no rollback is possible (or needed); the
        // fault-injection unknown-outcome path returns an error from a
        // successfully committed transaction.
        var durable_committed = false;
        errdefer if (!durable_committed) {
            db.writer.exec("ROLLBACK;") catch {};
        };

        // Idempotency: a retry with the same key and digest returns the
        // recorded outcome; the same key with a different digest is rejected.
        var recorded: ?database.CommitOutcomeRecord = null;
        if (self.request_key) |key| {
            recorded = try lookupOutcomeConn(db.writer, key);
            if (recorded) |rec| {
                const digest = try self.computeDigest();
                if (!std.mem.eql(u8, &digest, &rec.request_digest)) {
                    return error.DuplicateRequestKey;
                }
                try db.writer.exec("COMMIT;"); // nothing to apply
                self.abort();
                return .{ .committed = .{ .commit_sequence = rec.commit_sequence } };
            }
        }

        // T-22: a collected (or older) request is rejected by the durable
        // per-client watermark and never re-executed.
        if (self.request_key) |key| {
            if (key.request_seq > 0) {
                var wm = try db.writer.prepare(
                    "SELECT collected_request_seq FROM client_watermarks WHERE client_id = ?;",
                );
                defer wm.reset();
                try wm.bindBlob(1, &key.client_id);
                if (try wm.step() == .row) {
                    const watermark: u64 = @intCast(@max(wm.columnInt(0), 0));
                    if (key.request_seq <= watermark) {
                        self.db.event_log.log("request_expired", "request_seq={d} watermark={d}", .{ key.request_seq, watermark });
                        return error.RequestExpired;
                    }
                }
            }
        }

        const seq_now = try readMetaU64(db.writer, "commit_seq") orelse return error.StorageError;
        const epoch_now = try readMetaU64(db.writer, "schema_epoch") orelse 1;
        if (epoch_now != self.schema_epoch) {
            return error.SchemaMismatch;
        }

        // Finalise the transaction-local relationship plan: expand cascade
        // deletions and nullifications (spec commit step 2). Runs on the
        // fresh writer snapshot via the writer connection so policy
        // decisions see authoritative committed edges.
        try self.planDeletions();

        // Fault injection: fail after validation, before any mutation.
        if (db.fault_point == .before_apply) {
            return self.injectedFault();
        }

        // Serializable validation against the fresh writer snapshot.
        if (try self.validateReadSet(db.writer)) |c| return self.rollbackConflict(c);
        if (try self.validateCollectionReadSet(db.writer)) |c| return self.rollbackConflict(c);
        if (try self.validateRootDep(db.writer)) |c| return self.rollbackConflict(c);
        if (try self.validateEdgeReadSet(db.writer)) |c| return self.rollbackConflict(c);
        if (try self.validateEntryReadSet(db.writer)) |c| return self.rollbackConflict(c);
        if (try self.validateDeltaCollections(db.writer)) |c| return self.rollbackConflict(c);
        try self.validateReferences(db.writer);

        const new_seq = seq_now + 1;
        self.db.event_log.log("commit_start", "seq={d} created={d} updated={d} deleted={d} colls={d} roots={d}", .{
            new_seq,                        self.created.count(),       self.updated.count(), self.deleted.count(),
            self.collection_deltas.count(), self.root_writes.items.len,
        });

        // Apply objects (INV-05: single storage transaction).
        try self.applyCreated(db.writer, new_seq);
        try self.applyUpdated(db.writer, new_seq);
        try self.applyDeleted(db.writer);

        // Maintain the derived reference-edge inventory from final object
        // payloads (INV-09) and bump the affected edge-version tokens.
        const touched_rels = try self.applyReferenceEdges(db.writer, new_seq);

        // Maintain the derived member-key index (same invariants; verified
        // bidirectionally by the certifier).
        try self.applyMemberKeyIndex();

        // Apply collections: create rows, staged deltas, member-deletion
        // propagation, then purges. Order matters: staged adds of members
        // deleted in this same transaction must not survive propagation.
        try self.applyCollectionCreates(db.writer, new_seq);
        try self.applyCollectionDeltas(db.writer, new_seq);
        try self.propagateMemberDeletes(db.writer, new_seq);
        try self.applyCollectionDeletes(db.writer);
        if (try self.checkUniqueConstraints(db.writer)) |c| return self.rollbackConflict(c);
        if (try self.checkOneToOneUniqueness(db.writer, touched_rels)) |c| return self.rollbackConflict(c);
        if (try self.checkMemberKeyUniqueness()) |c| return self.rollbackConflict(c);
        try self.applyRoots(db.writer, new_seq);

        // Advance the durable commit sequence.
        {
            {
                var stmt = try db.prepareCached("UPDATE meta SET value = ? WHERE key = 'commit_seq';");
                defer stmt.reset();
                const seq_bytes = le64(new_seq);
                try stmt.bindBlob(1, &seq_bytes);
                _ = try stmt.step();
            }
        }

        // Durable ordered change batch: published (made visible to change
        // readers) only by this commit (spec "Change stream").
        {
            try self.writeChangeBatch(db.writer, new_seq);
        }

        // Durable outbox events, atomically with the changes.
        for (self.events.items) |e| {
            var stmt = try db.writer.prepare(
                "INSERT INTO outbox(commit_sequence, topic, payload) VALUES(?, ?, ?);",
            );
            defer stmt.reset();
            try stmt.bindInt(1, @intCast(new_seq));
            try stmt.bindText(2, e.topic);
            try stmt.bindBlob(3, e.payload);
            _ = try stmt.step();
        }

        // Persist the idempotent outcome atomically with the changes.
        if (self.request_key) |key| {
            const digest = try self.computeDigest();
            const res_bytes = le64(new_seq);
            var stmt = try db.prepareCached(
                "INSERT INTO commit_outcomes(client_id, request_id, request_digest, commit_sequence, result, request_seq) VALUES(?, ?, ?, ?, ?, ?);",
            );
            defer stmt.reset();
            try stmt.bindBlob(1, &key.client_id);
            try stmt.bindBlob(2, &key.request_id);
            try stmt.bindBlob(3, &digest);
            try stmt.bindInt(4, @intCast(new_seq));
            try stmt.bindBlob(5, &res_bytes);
            try stmt.bindInt(6, @intCast(key.request_seq));
            _ = try stmt.step();
        }

        // Fault injection: everything is staged in the storage transaction;
        // failing here must leave durable application state unchanged.
        if (db.fault_point == .before_backend_commit) {
            return self.injectedFault();
        }

        // Durable commit (WAL + synchronous=FULL).
        try db.writer.exec("COMMIT;");
        durable_committed = true;

        db.commit_seq = new_seq;
        self.state = .committed;
        self.abort(); // close the (now obsolete) snapshot connection
        self.db.event_log.log("commit_done", "seq={d}", .{new_seq});

        // Runtime notifications: enqueued only after durability, delivered
        // outside the writer coordinator (the mutex is already released by
        // the time commit() observes this success).
        self.enqueueNotifications(new_seq);

        // Fault injection: the commit IS durable, but the result is lost.
        // The application must resolve the outcome via lookupOutcome
        // (INV-13: a lost response is not proof of rollback).
        if (db.fault_point == .after_backend_commit) {
            self.db.event_log.log("fault_injected", "point=after_backend_commit seq={d}", .{new_seq});
            return error.OutcomeUnknown;
        }
        return .{ .committed = .{ .commit_sequence = new_seq } };
    }

    /// Validate every recorded dependency against the connection's current
    /// committed state. Returns the first violation, if any.
    fn validateReadSet(self: *Transaction, conn: sqlite.Conn) Error!?Conflict {
        _ = conn; // statements resolve through the db-level cache
        var stmt = try self.db.prepareCached("SELECT edition FROM objects WHERE serial = ?;");
        defer stmt.reset();

        var it = self.read_set.iterator();
        while (it.next()) |entry| {
            const serial = entry.key_ptr.*;
            const expected = entry.value_ptr.*;
            stmt.reset();
            try stmt.bindInt(1, @intCast(serial));
            const found: u64 = if (try stmt.step() == .row)
                @intCast(@max(stmt.columnInt(0), 0))
            else
                0;
            if (found != expected) {
                const kind: ConflictKind = if (expected == 0)
                    .absence_violated
                else if (found == 0)
                    .concurrent_delete
                else
                    .edition_mismatch;
                return Conflict{
                    .kind = kind,
                    .serial = serial,
                    .expected_edition = expected,
                    .found_edition = found,
                };
            }
        }
        return null;
    }

    fn applyCreated(self: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
        _ = conn; // statements resolve through the db-level cache
        var it = self.created.iterator();
        while (it.next()) |entry| {
            const serial = entry.key_ptr.*;
            const st = entry.value_ptr.*;
            var stmt = try self.db.prepareCached(
                "INSERT INTO objects(serial, class_id, layout_version, edition, flags, payload) VALUES(?, ?, ?, ?, ?, ?);",
            );
            defer stmt.reset();
            try stmt.bindInt(1, @intCast(serial));
            try stmt.bindInt(2, @intCast(st.class_id));
            try stmt.bindInt(3, @intCast(st.layout_version));
            try stmt.bindInt(4, @intCast(new_seq));
            try stmt.bindInt(5, @intCast(st.flags));
            try stmt.bindBlob(6, st.payload);
            _ = try stmt.step();
            // Fault injection: fail mid-apply; the enclosing errdefer rolls
            // the storage transaction back cleanly (T-26).
            if (self.db.fault_point == .during_apply) {
                return self.injectedFault();
            }
        }
    }

    fn applyUpdated(self: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
        _ = conn; // statements resolve through the db-level cache
        var it = self.updated.iterator();
        while (it.next()) |entry| {
            const serial = entry.key_ptr.*;
            const st = entry.value_ptr.*;
            var stmt = try self.db.prepareCached(
                "UPDATE objects SET class_id = ?, layout_version = ?, edition = ?, payload = ?, flags = ? WHERE serial = ?;",
            );
            defer stmt.reset();
            try stmt.bindInt(1, @intCast(st.class_id));
            try stmt.bindInt(2, @intCast(st.layout_version));
            try stmt.bindInt(3, @intCast(new_seq));
            try stmt.bindBlob(4, st.payload);
            try stmt.bindInt(5, @intCast(st.flags));
            try stmt.bindInt(6, @intCast(serial));
            const step_res = try stmt.step();
            if (step_res != .done) return error.StorageError;
            // Fault injection: fail mid-apply on the update path too.
            if (self.db.fault_point == .during_apply) {
                return self.injectedFault();
            }
        }
    }

    fn applyDeleted(self: *Transaction, conn: sqlite.Conn) Error!void {
        _ = conn; // statements resolve through the db-level cache
        var it = self.deleted.iterator();
        while (it.next()) |entry| {
            const serial = entry.key_ptr.*;
            var stmt = try self.db.prepareCached("DELETE FROM objects WHERE serial = ?;");
            defer stmt.reset();
            try stmt.bindInt(1, @intCast(serial));
            _ = try stmt.step();
        }
    }

    /// Fault-injection failure: roll back cleanly and end the transaction.
    /// Durable application state is unchanged (errdefer covers this path,
    /// but be explicit about the event).
    fn injectedFault(self: *Transaction) Error {
        self.db.event_log.log("fault_injected", "point={s}", .{@tagName(self.db.fault_point)});
        self.abort(); // a failed commit ends the transaction; retry needs a fresh one
        return error.InjectedFault;
    }

    /// Roll back the open storage transaction, end this transaction, and
    /// return the conflict (value returns skip errdefer).
    fn rollbackConflict(self: *Transaction, c: Conflict) Error!CommitResult {
        try self.db.writer.exec("ROLLBACK;");
        self.abort();
        self.db.event_log.log("commit_conflict", "kind={s} serial={d} expected={d} found={d} rel={d} owner={d}", .{
            @tagName(c.kind), c.serial, c.expected_edition, c.found_edition, c.rel_id, c.owner_serial,
        });
        return .{ .conflict = c };
    }

    fn validateCollectionReadSet(self: *Transaction, conn: sqlite.Conn) Error!?Conflict {
        _ = conn; // statements resolve through the db-level cache
        var stmt = try self.db.prepareCached("SELECT revision FROM collections WHERE serial = ?;");
        defer stmt.reset();
        var it = self.collection_read_set.iterator();
        while (it.next()) |entry| {
            const serial = entry.key_ptr.*;
            const expected = entry.value_ptr.*;
            stmt.reset();
            try stmt.bindInt(1, @intCast(serial));
            const found: u64 = if (try stmt.step() == .row)
                @intCast(@max(stmt.columnInt(0), 0))
            else
                0;
            if (found != expected) {
                return Conflict{
                    .kind = if (expected == 0) .absence_violated else .collection_conflict,
                    .serial = serial,
                    .expected_edition = expected,
                    .found_edition = found,
                };
            }
        }
        return null;
    }

    fn validateRootDep(self: *Transaction, conn: sqlite.Conn) Error!?Conflict {
        const expected = self.root_dep orelse return null;
        const found = try readMetaU64(conn, "root_revision") orelse 0;
        if (found != expected) {
            return Conflict{
                .kind = .root_conflict,
                .serial = 0,
                .expected_edition = expected,
                .found_edition = found,
            };
        }
        return null;
    }

    fn applyCollectionCreates(self: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
        _ = conn; // statements resolve through the db-level cache
        var it = self.created_collections.iterator();
        while (it.next()) |entry| {
            const serial = entry.key_ptr.*;
            const meta = entry.value_ptr.*;
            var stmt = try self.db.prepareCached(
                "INSERT INTO collections(serial, element_class_id, key_kind, unique_keys, revision) VALUES(?, ?, ?, ?, ?);",
            );
            defer stmt.reset();
            try stmt.bindInt(1, @intCast(serial));
            try stmt.bindInt(2, @intCast(meta.element_class_id));
            try stmt.bindInt(3, @backingInt(meta.key_kind));
            try stmt.bindInt(4, if (meta.unique_keys) 1 else 0);
            try stmt.bindInt(5, @intCast(new_seq));
            _ = try stmt.step();
        }
    }

    fn applyCollectionDeltas(self: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
        _ = conn; // statements resolve through the db-level cache
        var it = self.collection_deltas.iterator();
        while (it.next()) |entry| {
            const serial = entry.key_ptr.*;
            const d = entry.value_ptr.*;
            if (d.isEmpty()) continue;

            // 1. Apply the op log sequentially (INSERT OR REPLACE gives
            //    idempotent adds; the remove-all in front of unique puts
            //    replaces keys).
            for (d.ops.items) |op| {
                switch (op) {
                    .remove => |r| {
                        if (r.member) |m| {
                            var edel = try self.db.prepareCached(
                                "DELETE FROM collection_entries WHERE collection_serial = ? AND key = ? AND member_serial = ?;",
                            );
                            defer edel.reset();
                            try edel.bindInt(1, @intCast(serial));
                            try edel.bindBlob(2, r.key);
                            try edel.bindInt(3, @intCast(m));
                            _ = try edel.step();
                        } else {
                            var edel_all = try self.db.prepareCached(
                                "DELETE FROM collection_entries WHERE collection_serial = ? AND key = ?;",
                            );
                            defer edel_all.reset();
                            try edel_all.bindInt(1, @intCast(serial));
                            try edel_all.bindBlob(2, r.key);
                            _ = try edel_all.step();
                        }
                    },
                    .add => |ad| {
                        var eins = try self.db.prepareCached(
                            "INSERT OR REPLACE INTO collection_entries(collection_serial, key, member_serial) VALUES(?, ?, ?);",
                        );
                        defer eins.reset();
                        try eins.bindInt(1, @intCast(serial));
                        try eins.bindBlob(2, ad.key);
                        try eins.bindInt(3, @intCast(ad.member));
                        _ = try eins.step();

                        var mins = try self.db.prepareCached(
                            "INSERT OR REPLACE INTO collection_membership(member_serial, collection_serial) VALUES(?, ?);",
                        );
                        defer mins.reset();
                        try mins.bindInt(1, @intCast(ad.member));
                        try mins.bindInt(2, @intCast(serial));
                        _ = try mins.step();
                    },
                }
            }

            // 2. Repair the membership inventory: drop rows for members
            //    that no longer hold any entry in this collection. Repair
            //    (not eager cleanup) keeps the member-deletion propagation
            //    inventory correct when a member still holds other keys.
            if (d.ops.items.len > 0) {
                var repair = try self.db.prepareCached(
                    \\DELETE FROM collection_membership WHERE collection_serial = ? AND member_serial NOT IN (
                    \\  SELECT member_serial FROM collection_entries WHERE collection_serial = ?
                    \\);
                );
                defer repair.reset();
                try repair.bindInt(1, @intCast(serial));
                try repair.bindInt(2, @intCast(serial));
                _ = try repair.step();
            }

            var rev = try self.db.prepareCached("UPDATE collections SET revision = ? WHERE serial = ?;");
            defer rev.reset();
            try rev.bindInt(1, @intCast(new_seq));
            try rev.bindInt(2, @intCast(serial));
            _ = try rev.step();
        }
    }

    /// Deleting a member removes its maintained memberships through the
    /// indexed inventory (no whole-database scan). Runs inside the commit's
    /// write transaction, so it sees authoritative committed state.
    fn propagateMemberDeletes(self: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
        _ = conn; // statements resolve through the db-level cache
        var it = self.deleted.iterator();
        while (it.next()) |entry| {
            const member = entry.key_ptr.*;
            var owning: std.ArrayList(u64) = .empty;
            defer owning.deinit(self.arena());
            {
                var find = try self.db.prepareCached(
                    "SELECT collection_serial FROM collection_membership WHERE member_serial = ?;",
                );
                defer find.reset();
                try find.bindInt(1, @intCast(member));
                while (try find.step() == .row) {
                    try owning.append(self.arena(), @intCast(@max(find.columnInt(0), 0)));
                }
            }
            if (owning.items.len == 0) continue;
            for (owning.items) |cs| {
                var edel = try self.db.prepareCached(
                    "DELETE FROM collection_entries WHERE collection_serial = ? AND member_serial = ?;",
                );
                defer edel.reset();
                try edel.bindInt(1, @intCast(cs));
                try edel.bindInt(2, @intCast(member));
                _ = try edel.step();

                var mdel = try self.db.prepareCached(
                    "DELETE FROM collection_membership WHERE member_serial = ? AND collection_serial = ?;",
                );
                defer mdel.reset();
                try mdel.bindInt(1, @intCast(member));
                try mdel.bindInt(2, @intCast(cs));
                _ = try mdel.step();

                var rev = try self.db.prepareCached("UPDATE collections SET revision = ? WHERE serial = ?;");
                defer rev.reset();
                try rev.bindInt(1, @intCast(new_seq));
                try rev.bindInt(2, @intCast(cs));
                _ = try rev.step();
            }
            self.db.event_log.log("member_delete_propagated", "member={d} collections={d}", .{ member, owning.items.len });
        }
    }

    /// Finalise the relationship plan for staged deletions (spec commit
    /// steps 2-3): expand ownership cascades (bounded), nullify incoming
    /// optional references, and reject restricted deletions. Runs inside
    /// the write transaction using the writer connection, so committed-edge
    /// decisions see authoritative state; staged decisions use the
    /// transaction's final payloads.
    fn planDeletions(self: *Transaction) Error!void {
        const a = self.arena();
        const CASCADE_LIMIT: usize = 1000;

        var queue: std.ArrayList(u64) = .empty;
        var it = self.deleted.iterator();
        while (it.next()) |e| try queue.append(a, e.key_ptr.*);

        var processed: std.AutoHashMapUnmanaged(u64, void) = .empty;
        var cascaded: usize = 0;
        var qi: usize = 0;
        while (qi < queue.items.len) : (qi += 1) {
            const d = queue.items[qi];
            if (processed.contains(d)) continue;
            try processed.put(a, d, {});

            var referrers: std.ArrayList(struct { from: u64, rel_id: u32 }) = .empty;
            // Committed incoming edges (authoritative, inside write txn).
            {
                var stmt = try self.db.writer.prepare(
                    "SELECT from_serial, relationship_id FROM reference_edges WHERE to_serial = ?;",
                );
                defer stmt.reset();
                try stmt.bindInt(1, @intCast(d));
                while (try stmt.step() == .row) {
                    const from: u64 = @intCast(@max(stmt.columnInt(0), 0));
                    if (self.deleted.contains(from)) continue;
                    if (self.created.contains(from) or self.updated.contains(from)) continue; // staged scan covers final state
                    try referrers.append(a, .{ .from = from, .rel_id = @intCast(std.math.clamp(stmt.columnInt(1), 0, std.math.maxInt(i32))) });
                }
            }
            // Staged-final referrers (created or updated in this txn).
            for ([_]*std.AutoHashMapUnmanaged(u64, StagedObject){ &self.created, &self.updated }) |map| {
                var it2 = map.iterator();
                while (it2.next()) |e| {
                    for (try self.stagedEdgesOf(e.value_ptr.*)) |edge| {
                        if (edge.to_serial == d) {
                            try referrers.append(a, .{ .from = e.key_ptr.*, .rel_id = edge.relationship_id });
                        }
                    }
                }
            }

            for (referrers.items) |r| {
                const rel = self.db.registry.relationship(r.rel_id) orelse {
                    // Unregistered reference field: the dangling-reference
                    // validation below rejects the commit.
                    continue;
                };
                switch (rel.policy) {
                    .restrict => {
                        self.db.event_log.log("delete_restricted", "target={d} referrer={d} rel={d}", .{ d, r.from, r.rel_id });
                        return error.DeleteRestricted;
                    },
                    .nullify => try self.nullIncomingEdge(r.from, d),
                    .cascade => {
                        if (self.created.contains(r.from)) {
                            // Discard the same-transaction creation; routing
                            // the serial through `deleted` also purges its
                            // staged collection memberships at apply time.
                            _ = self.created.remove(r.from);
                            try self.deleted.put(a, r.from, {});
                            try queue.append(a, r.from);
                            self.db.event_log.log("cascade_discard_create", "parent={d} child={d}", .{ d, r.from });
                            continue;
                        }
                        if (!self.deleted.contains(r.from)) {
                            cascaded += 1;
                            if (cascaded > CASCADE_LIMIT) {
                                self.db.event_log.log("cascade_limit", "limit={d}", .{CASCADE_LIMIT});
                                return error.CascadeLimitExceeded;
                            }
                            // Cascade expansions are staged deletions and
                            // share the transaction's staged-object budget.
                            if (self.deleted.count() + 1 > self.limits.max_staged_objects) {
                                self.db.event_log.log("cascade_limit", "staged_objects={d} max={d}", .{ self.deleted.count() + 1, self.limits.max_staged_objects });
                                return error.CascadeLimitExceeded;
                            }
                            _ = self.updated.remove(r.from);
                            try self.deleted.put(a, r.from, {});
                            try queue.append(a, r.from);
                            self.db.event_log.log("cascade_delete", "parent={d} child={d}", .{ d, r.from });
                        }
                    },
                }
            }
        }
    }

    /// Null one object's reference(s) pointing at `to_serial` in the final
    /// transaction state: staged payloads are mutated in place; committed
    /// objects are read (recording the edition dependency) and staged as
    /// updates.
    fn nullIncomingEdge(self: *Transaction, from_serial: u64, to_serial: u64) Error!void {
        const a = self.arena();
        if (self.created.getPtr(from_serial)) |slot| {
            try self.nullEdgeInStaged(slot, to_serial);
            return;
        }
        if (self.updated.getPtr(from_serial)) |slot| {
            try self.nullEdgeInStaged(slot, to_serial);
            return;
        }
        const r = try self.resolveSerial(from_serial);
        try requireMutable(r.flags);
        for (try self.stagedEdgesOf(.{
            .class_id = r.class_id,
            .layout_version = r.layout_version,
            .payload = r.payload,
            .base_edition = r.edition,
        })) |edge| {
            if (edge.to_serial != to_serial) continue;
            const vt2 = self.db.registry.classFor(r.class_id) orelse continue;
            const raw_payload = (vt2.null_edge(r.payload, edge.property_id, a) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.CorruptionDetected,
            }) orelse return;
            const new_payload = try self.preserveDynamicProps(r.class_id, r.payload, raw_payload);
            try self.checkStagedLimits(new_payload.len);
            self.staged_bytes += new_payload.len;
            try self.updated.put(a, from_serial, .{
                .class_id = r.class_id,
                .layout_version = r.layout_version,
                .payload = new_payload,
                .base_edition = r.edition,
                .flags = r.flags,
            });
            self.db.event_log.log("nullify_reference", "referrer={d} target={d}", .{ from_serial, to_serial });
            return;
        }
    }

    fn nullEdgeInStaged(self: *Transaction, slot: *StagedObject, to_serial: u64) Error!void {
        const a = self.arena();
        const vt = self.db.registry.classFor(slot.class_id) orelse return;
        for (try self.stagedEdgesOf(slot.*)) |edge| {
            if (edge.to_serial != to_serial) continue;
            const raw_payload = (vt.null_edge(slot.payload, edge.property_id, a) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.CorruptionDetected,
            }) orelse return;
            const new_payload = try self.preserveDynamicProps(slot.class_id, slot.payload, raw_payload);
            self.staged_bytes += new_payload.len;
            slot.payload = new_payload;
            self.db.event_log.log("nullify_reference", "referrer={d} target={d} staged=1", .{ slot.base_edition, to_serial });
            return;
        }
    }

    /// Collections receiving staged deltas must still exist at commit
    /// (writers take no coarse revision dependency, so existence is
    /// validated here against the authoritative write snapshot).
    fn validateDeltaCollections(self: *Transaction, conn: sqlite.Conn) Error!?Conflict {
        _ = conn; // statements resolve through the db-level cache
        var it = self.collection_deltas.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.isEmpty()) continue;
            const serial = entry.key_ptr.*;
            // Created in this same transaction: the row is inserted at
            // apply time, after validation.
            if (self.created_collections.contains(serial)) continue;
            var stmt = try self.db.prepareCached("SELECT 1 FROM collections WHERE serial = ?;");
            defer stmt.reset();
            try stmt.bindInt(1, @intCast(serial));
            if (try stmt.step() != .row) {
                return Conflict{
                    .kind = .collection_conflict,
                    .serial = serial,
                    .expected_edition = 1,
                    .found_edition = 0,
                };
            }
        }
        return null;
    }

    /// Validate fine-grained entry dependencies: each recorded
    /// (collection, key) must still map to the same member serial.
    fn validateEntryReadSet(self: *Transaction, conn: sqlite.Conn) Error!?Conflict {
        _ = conn; // statements resolve through the db-level cache
        var it = self.entry_read_set.iterator();
        while (it.next()) |entry| {
            const kb = entry.key_ptr.*;
            if (kb.len < 8) return error.CorruptionDetected;
            const coll_serial = std.mem.readInt(u64, kb[0..8], .little);
            const key = kb[8..];
            const expected = entry.value_ptr.*;

            const found: u64 = blk: {
                var stmt = try self.db.prepareCached(
                    "SELECT member_serial FROM collection_entries WHERE collection_serial = ? AND key = ? ORDER BY member_serial LIMIT 1;",
                );
                defer stmt.reset();
                try stmt.bindInt(1, @intCast(coll_serial));
                try stmt.bindBlob(2, key);
                break :blk if (try stmt.step() == .row)
                    @as(u64, @intCast(@max(stmt.columnInt(0), 0)))
                else
                    0;
            };
            if (found != expected) {
                self.db.event_log.log("entry_conflict", "coll={d} expected={d} found={d}", .{ coll_serial, expected, found });
                return Conflict{
                    .kind = .entry_conflict,
                    .serial = coll_serial,
                    .expected_edition = expected,
                    .found_edition = found,
                };
            }
        }
        return null;
    }

    /// Validate recorded edge-version dependencies (inverse reads).
    fn validateEdgeReadSet(self: *Transaction, conn: sqlite.Conn) Error!?Conflict {
        _ = conn; // statements resolve through the db-level cache
        var stmt = try self.db.prepareCached("SELECT version FROM ref_edge_versions WHERE serial = ?;");
        defer stmt.reset();
        var it = self.edge_read_set.iterator();
        while (it.next()) |entry| {
            const serial = entry.key_ptr.*;
            const expected = entry.value_ptr.*;
            stmt.reset();
            try stmt.bindInt(1, @intCast(serial));
            const found: u64 = if (try stmt.step() == .row)
                @intCast(@max(stmt.columnInt(0), 0))
            else
                0;
            if (found != expected) {
                return Conflict{
                    .kind = .reference_conflict,
                    .serial = serial,
                    .expected_edition = expected,
                    .found_edition = found,
                };
            }
        }
        return null;
    }

    /// Validate that every reference in final staged payloads resolves to a
    /// live object (committed, or created in this transaction, and not
    /// deleted): no dangling references may commit. Incoming committed
    /// edges (static or dynamic) pointing at deleted targets from objects
    /// that themselves survive are dangling too.
    fn validateReferences(self: *Transaction, conn: sqlite.Conn) Error!void {
        _ = conn; // statements resolve through the db-level cache
        const a = self.arena();

        {
            var dit = self.deleted.iterator();
            while (dit.next()) |d| {
                const target = d.key_ptr.*;
                var est = try self.db.prepareCached(
                    "SELECT from_serial FROM reference_edges WHERE to_serial = ?;",
                );
                defer est.reset();
                try est.bindInt(1, @intCast(target));
                while (try est.step() == .row) {
                    const from: u64 = @intCast(@max(est.columnInt(0), 0));
                    if (self.deleted.contains(from)) continue;
                    // A staged referrer's FINAL payload decides: if the
                    // planner (or the application) already cleared or moved
                    // the reference, the edge is rewritten at apply time.
                    if (self.created.get(from) orelse self.updated.get(from)) |staged| {
                        var still_points = false;
                        for (try self.stagedEdgesOf(staged)) |edge| {
                            if (edge.to_serial == target) still_points = true;
                        }
                        for (try self.dynamicRefEdges(staged)) |edge| {
                            if (edge.to_serial == target) still_points = true;
                        }
                        if (!still_points) continue;
                    }
                    self.db.event_log.log("invalid_reference", "from={d} target={d} committed=1", .{ from, target });
                    return error.InvalidReference;
                }
            }
        }
        var checked: std.AutoHashMapUnmanaged(u64, void) = .empty;
        for ([_]*std.AutoHashMapUnmanaged(u64, StagedObject){ &self.created, &self.updated }) |map| {
            var it = map.iterator();
            while (it.next()) |e| {
                var edges: std.ArrayList(registry_mod.Edge) = .empty;
                for (try self.stagedEdgesOf(e.value_ptr.*)) |edge| {
                    try edges.append(a, edge);
                }
                for (try self.dynamicRefEdges(e.value_ptr.*)) |edge| {
                    try edges.append(a, edge);
                }
                for (edges.items) |edge| {
                    const target = edge.to_serial;
                    if (self.deleted.contains(target)) {
                        self.db.event_log.log("invalid_reference", "from={d} target={d} deleted=1", .{ e.key_ptr.*, target });
                        return error.InvalidReference;
                    }
                    if (self.created.contains(target)) continue;
                    if (checked.contains(target)) continue;
                    try checked.put(a, target, {});
                    var stmt = try self.db.prepareCached("SELECT 1 FROM objects WHERE serial = ?;");
                    defer stmt.reset();
                    try stmt.bindInt(1, @intCast(target));
                    if (try stmt.step() != .row) {
                        self.db.event_log.log("invalid_reference", "from={d} target={d}", .{ e.key_ptr.*, target });
                        return error.InvalidReference;
                    }
                }
            }
        }
    }

    /// Recompute outgoing reference edges for created/updated objects, drop
    /// edges of deleted objects, and bump the edge-version token of every
    /// affected target. Returns the relationship ids touched (arena-owned),
    /// used for one-to-one uniqueness validation.
    fn applyReferenceEdges(self: *Transaction, conn: sqlite.Conn, new_seq: u64) Error![]u32 {
        const a = self.arena();
        var affected: std.AutoHashMapUnmanaged(u64, void) = .empty;
        var touched_rels: std.ArrayList(u32) = .empty;

        for ([_]*std.AutoHashMapUnmanaged(u64, StagedObject){ &self.created, &self.updated }) |map| {
            var it = map.iterator();
            while (it.next()) |e| {
                const serial = e.key_ptr.*;
                try self.dropOutgoingEdges(conn, serial, &affected);
                // Static (vtable) edges need a registered class; dynamic
                // descriptor-backed references apply regardless.
                var all_edges: std.ArrayList(registry_mod.Edge) = .empty;
                if (self.db.registry.classFor(e.value_ptr.*.class_id) != null) {
                    for (try self.stagedEdgesOf(e.value_ptr.*)) |edge| {
                        try all_edges.append(a, edge);
                    }
                }
                for (try self.dynamicRefEdges(e.value_ptr.*)) |edge| {
                    try all_edges.append(a, edge);
                }
                for (all_edges.items) |edge| {
                    var ins = try self.db.prepareCached(
                        "INSERT OR REPLACE INTO reference_edges(from_serial, property_id, to_serial, relationship_id) VALUES(?, ?, ?, ?);",
                    );
                    defer ins.reset();
                    try ins.bindInt(1, @intCast(serial));
                    try ins.bindInt(2, @intCast(edge.property_id));
                    try ins.bindInt(3, @intCast(edge.to_serial));
                    try ins.bindInt(4, @intCast(edge.relationship_id));
                    _ = try ins.step();
                    try affected.put(a, edge.to_serial, {});
                    if (edge.relationship_id != 0) {
                        var known = false;
                        for (touched_rels.items) |rid| {
                            if (rid == edge.relationship_id) known = true;
                        }
                        if (!known) try touched_rels.append(a, edge.relationship_id);
                    }
                }
            }
        }
        {
            var it = self.deleted.iterator();
            while (it.next()) |e| {
                try self.dropOutgoingEdges(conn, e.key_ptr.*, &affected);
            }
        }
        {
            var it = affected.iterator();
            while (it.next()) |e| {
                var bump = try self.db.prepareCached(
                    "INSERT INTO ref_edge_versions(serial, version) VALUES(?, ?) ON CONFLICT(serial) DO UPDATE SET version = excluded.version;",
                );
                defer bump.reset();
                try bump.bindInt(1, @intCast(e.key_ptr.*));
                try bump.bindInt(2, @intCast(new_seq));
                _ = try bump.step();
            }
        }
        return touched_rels.items;
    }

    /// Recompute member-key index rows for every staged object from its
    /// FINAL payload (key + condition evaluated post-commit), and purge
    /// rows of deleted members/owners. Runs inside the write transaction.
    fn applyMemberKeyIndex(self: *Transaction) Error!void {
        const a = self.arena();
        var it = self.created.iterator();
        while (it.next()) |e| {
            try self.reindexMember(e.key_ptr.*, e.value_ptr.*);
        }
        var it2 = self.updated.iterator();
        while (it2.next()) |e| {
            try self.reindexMember(e.key_ptr.*, e.value_ptr.*);
        }
        var it3 = self.deleted.iterator();
        while (it3.next()) |e| {
            const serial = e.key_ptr.*;
            {
                var del = try self.db.prepareCached("DELETE FROM member_key_index WHERE member_serial = ?;");
                defer del.reset();
                try del.bindInt(1, @intCast(serial));
                _ = try del.step();
            }
            {
                var del2 = try self.db.prepareCached("DELETE FROM member_key_index WHERE owner_serial = ?;");
                defer del2.reset();
                try del2.bindInt(1, @intCast(serial));
                _ = try del2.step();
            }
        }
        _ = a;
    }

    fn reindexMember(self: *Transaction, serial: u64, staged: StagedObject) Error!void {
        const vt = self.db.registry.classFor(staged.class_id) orelse return;
        const a = self.arena();
        for (vt.rels) |rel| {
            if (rel.member_key_property_id == 0) continue;
            {
                var del = try self.db.prepareCached("DELETE FROM member_key_index WHERE relationship_id = ? AND member_serial = ?;");
                defer del.reset();
                try del.bindInt(1, @intCast(rel.id));
                try del.bindInt(2, @intCast(serial));
                _ = try del.step();
            }
            // Final state: does this member still reference an owner through
            // this relationship, and does its condition hold?
            var owner: ?u64 = null;
            for (try self.stagedEdgesOf(staged)) |edge| {
                if (edge.relationship_id == rel.id) owner = edge.to_serial;
            }
            if (owner == null) continue;
            if (rel.condition != null and !try self.stagedConditionHolds(staged, rel.condition.?)) continue;
            const key = (vt.key_of(staged.payload, rel.member_key_property_id, a) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.CorruptionDetected,
            }) orelse continue;
            var ins = try self.db.prepareCached(
                "INSERT OR REPLACE INTO member_key_index(relationship_id, owner_serial, key, member_serial) VALUES(?, ?, ?, ?);",
            );
            defer ins.reset();
            try ins.bindInt(1, @intCast(rel.id));
            try ins.bindInt(2, @intCast(owner.?));
            try ins.bindBlob(3, key);
            try ins.bindInt(4, @intCast(serial));
            _ = try ins.step();
        }
    }

    fn dropOutgoingEdges(
        self: *Transaction,
        conn: sqlite.Conn,
        from_serial: u64,
        affected: *std.AutoHashMapUnmanaged(u64, void),
    ) Error!void {
        _ = conn; // statements resolve through the db-level cache
        const a = self.arena();
        {
            var old = try self.db.prepareCached("SELECT to_serial FROM reference_edges WHERE from_serial = ?;");
            defer old.reset();
            try old.bindInt(1, @intCast(from_serial));
            while (try old.step() == .row) {
                try affected.put(a, @intCast(@max(old.columnInt(0), 0)), {});
            }
        }
        {
            var del = try self.db.prepareCached("DELETE FROM reference_edges WHERE from_serial = ?;");
            defer del.reset();
            try del.bindInt(1, @intCast(from_serial));
            _ = try del.step();
        }
    }

    /// Final-state uniqueness of member-key dictionaries: per owner, two
    /// members may not share a key when the relationship declares a unique
    /// member key. Uses the derived member-key index (one indexed GROUP BY
    /// instead of re-decoding every member payload).
    fn checkMemberKeyUniqueness(self: *Transaction) Error!?Conflict {
        var touched: std.ArrayList(u32) = .empty;

        // Relationships whose index rows changed this commit: from staged
        // objects of classes with keyed rels.
        var itc = self.created.iterator();
        while (itc.next()) |e| try self.collectKeyedRels(e.value_ptr.*.class_id, &touched);
        var itu = self.updated.iterator();
        while (itu.next()) |e| try self.collectKeyedRels(e.value_ptr.*.class_id, &touched);

        for (touched.items) |rel_id| {
            const rel = self.db.registry.relationship(rel_id) orelse continue;
            if (!rel.member_key_unique) continue;
            var dup = try self.db.prepareCached(
                "SELECT owner_serial, key FROM member_key_index WHERE relationship_id = ? GROUP BY owner_serial, key HAVING count(*) > 1 LIMIT 1;",
            );
            defer dup.reset();
            try dup.bindInt(1, @intCast(rel_id));
            if (try dup.step() == .row) {
                const owner: u64 = @intCast(@max(dup.columnInt(0), 0));
                const key_bytes = dup.columnBlob(1);
                self.db.event_log.log("member_key_violation", "rel={d} owner={d}", .{ rel_id, owner });
                return Conflict{
                    .kind = .duplicate_key,
                    .serial = owner,
                    .expected_edition = rel_id,
                    .found_edition = 0,
                    .rel_id = rel_id,
                    .owner_serial = owner,
                    .key = try self.arena().dupe(u8, key_bytes),
                };
            }
        }
        return null;
    }

    fn collectKeyedRels(self: *Transaction, class_id: u64, out: *std.ArrayList(u32)) Error!void {
        const vt = self.db.registry.classFor(class_id) orelse return;
        for (vt.rels) |rel| {
            if (rel.member_key_property_id == 0) continue;
            var known = false;
            for (out.items) |rid| {
                if (rid == rel.id) known = true;
            }
            if (!known) try out.append(self.arena(), rel.id);
        }
    }

    /// One-to-one relationships must hold at most one referencing object per
    /// target in the final committed edge set.
    fn checkOneToOneUniqueness(self: *Transaction, conn: sqlite.Conn, touched_rels: []u32) Error!?Conflict {
        _ = conn; // statements resolve through the db-level cache
        for (touched_rels) |rel_id| {
            const rel = self.db.registry.relationship(rel_id) orelse continue;
            if (rel.cardinality != .one_to_one) continue;
            var stmt = try self.db.prepareCached(
                "SELECT to_serial FROM reference_edges WHERE relationship_id = ? GROUP BY to_serial HAVING count(*) > 1 LIMIT 1;",
            );
            defer stmt.reset();
            try stmt.bindInt(1, @intCast(rel_id));
            if (try stmt.step() == .row) {
                const to_serial: u64 = @intCast(@max(stmt.columnInt(0), 0));
                self.db.event_log.log("unique_reference_violation", "rel={d} target={d}", .{ rel_id, to_serial });
                return Conflict{
                    .kind = .duplicate_key,
                    .serial = to_serial,
                    .expected_edition = rel_id,
                    .found_edition = 2,
                    .rel_id = rel_id,
                    .owner_serial = to_serial,
                };
            }
        }
        return null;
    }

    fn applyCollectionDeletes(self: *Transaction, conn: sqlite.Conn) Error!void {
        _ = conn; // statements resolve through the db-level cache
        var it = self.deleted_collections.iterator();
        while (it.next()) |entry| {
            const serial = entry.key_ptr.*;
            var e_stmt = try self.db.prepareCached("DELETE FROM collection_entries WHERE collection_serial = ?;");
            defer e_stmt.reset();
            try e_stmt.bindInt(1, @intCast(serial));
            _ = try e_stmt.step();

            var m_stmt = try self.db.prepareCached("DELETE FROM collection_membership WHERE collection_serial = ?;");
            defer m_stmt.reset();
            try m_stmt.bindInt(1, @intCast(serial));
            _ = try m_stmt.step();

            var c_stmt = try self.db.prepareCached("DELETE FROM collections WHERE serial = ?;");
            defer c_stmt.reset();
            try c_stmt.bindInt(1, @intCast(serial));
            _ = try c_stmt.step();
        }
    }

    /// Final-state uniqueness validation for touched unique dictionaries
    /// (a same-transaction key swap stays valid; T-15).
    fn checkUniqueConstraints(self: *Transaction, conn: sqlite.Conn) Error!?Conflict {
        _ = conn; // statements resolve through the db-level cache
        var it = self.collection_deltas.iterator();
        while (it.next()) |entry| {
            const serial = entry.key_ptr.*;
            const d = entry.value_ptr.*;
            if (d.isEmpty()) continue;
            var meta_stmt = try self.db.prepareCached("SELECT unique_keys, key_kind FROM collections WHERE serial = ?;");
            defer meta_stmt.reset();
            try meta_stmt.bindInt(1, @intCast(serial));
            if (try meta_stmt.step() != .row) continue;
            if (meta_stmt.columnInt(0) == 0) continue;
            if (meta_stmt.columnInt(1) == @backingInt(coll.KeyKind.set)) continue;

            var dup = try self.db.prepareCached(
                "SELECT key FROM collection_entries WHERE collection_serial = ? GROUP BY key HAVING count(*) > 1 LIMIT 1;",
            );
            defer dup.reset();
            try dup.bindInt(1, @intCast(serial));
            if (try dup.step() == .row) {
                const key_bytes = dup.columnBlob(0);
                return Conflict{
                    .kind = .duplicate_key,
                    .serial = serial,
                    .expected_edition = 0,
                    .found_edition = 0,
                    .key = try self.arena().dupe(u8, key_bytes),
                };
            }
        }
        return null;
    }

    fn writeChangeBatch(self: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
        _ = conn; // statements resolve through the db-level cache
        const a = self.arena();
        var changed: std.ArrayList(u8) = .empty;
        var deleted: std.ArrayList(u8) = .empty;
        var collections: std.ArrayList(u8) = .empty;

        var b8: [8]u8 = undefined;
        var it = self.created.iterator();
        while (it.next()) |e| {
            std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
            try changed.appendSlice(a, &b8);
        }
        var it2 = self.updated.iterator();
        while (it2.next()) |e| {
            std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
            try changed.appendSlice(a, &b8);
        }
        var it3 = self.deleted.iterator();
        while (it3.next()) |e| {
            std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
            try deleted.appendSlice(a, &b8);
        }
        var it4 = self.collection_deltas.iterator();
        while (it4.next()) |e| {
            if (e.value_ptr.*.isEmpty()) continue;
            std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
            try collections.appendSlice(a, &b8);
        }
        var it5 = self.created_collections.iterator();
        while (it5.next()) |e| {
            std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
            try collections.appendSlice(a, &b8);
        }
        var it6 = self.deleted_collections.iterator();
        while (it6.next()) |e| {
            std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
            try collections.appendSlice(a, &b8);
        }

        var stmt = try self.db.prepareCached(
            "INSERT INTO change_batches(sequence, incarnation, schema_epoch, changed_serials, deleted_serials, changed_collections, roots_changed) VALUES(?, ?, ?, ?, ?, ?, ?);",
        );
        defer stmt.reset();
        try stmt.bindInt(1, @intCast(new_seq));
        try stmt.bindInt(2, @intCast(self.db.incarnation));
        try stmt.bindInt(3, @intCast(self.schema_epoch));
        try stmt.bindBlob(4, changed.items);
        try stmt.bindBlob(5, deleted.items);
        try stmt.bindBlob(6, collections.items);
        try stmt.bindInt(7, if (self.root_writes.items.len > 0) 1 else 0);
        _ = try stmt.step();
    }

    /// Best-effort notification enqueue after the durable commit.
    fn enqueueNotifications(self: *Transaction, commit_seq: u64) void {
        const q = &self.db.notifications;
        var it = self.created.iterator();
        while (it.next()) |e| {
            q.enqueue(.{ .kind = .object_changed, .serial = e.key_ptr.*, .commit_sequence = commit_seq });
        }
        var it2 = self.updated.iterator();
        while (it2.next()) |e| {
            q.enqueue(.{ .kind = .object_changed, .serial = e.key_ptr.*, .commit_sequence = commit_seq });
        }
        var it3 = self.deleted.iterator();
        while (it3.next()) |e| {
            q.enqueue(.{ .kind = .object_deleted, .serial = e.key_ptr.*, .commit_sequence = commit_seq });
        }
        var it4 = self.collection_deltas.iterator();
        while (it4.next()) |e| {
            if (e.value_ptr.*.isEmpty()) continue;
            q.enqueue(.{ .kind = .collection_changed, .serial = e.key_ptr.*, .commit_sequence = commit_seq });
        }
        if (self.root_writes.items.len > 0) {
            q.enqueue(.{ .kind = .roots_changed, .commit_sequence = commit_seq });
        }
    }

    fn applyRoots(self: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
        _ = conn; // statements resolve through the db-level cache
        if (self.root_writes.items.len == 0) return;
        for (self.root_writes.items) |w| {
            if (w.member) |m| {
                var stmt = try self.db.prepareCached(
                    "INSERT OR REPLACE INTO roots(name, member_serial, class_id) VALUES(?, ?, ?);",
                );
                defer stmt.reset();
                try stmt.bindText(1, w.name);
                try stmt.bindInt(2, @intCast(m));
                try stmt.bindInt(3, @intCast(w.class_id));
                _ = try stmt.step();
            } else {
                var stmt = try self.db.prepareCached("DELETE FROM roots WHERE name = ?;");
                defer stmt.reset();
                try stmt.bindText(1, w.name);
                _ = try stmt.step();
            }
        }
        var rev = try self.db.prepareCached("UPDATE meta SET value = ? WHERE key = 'root_revision';");
        defer rev.reset();
        const rev_bytes = le64(new_seq);
        try rev.bindBlob(1, &rev_bytes);
        _ = try rev.step();
    }

    /// Canonical digest of the write set: mutations sorted by (serial, op),
    /// hashed with SHA-256. Identical logical requests produce identical
    /// digests; the same request key with a different digest is a caller bug.
    fn computeDigest(self: *Transaction) Error![32]u8 {
        const a = self.arena();
        var muts: std.ArrayList(Mutation) = .empty;
        defer muts.deinit(a);

        var it_c = self.created.iterator();
        while (it_c.next()) |e| {
            try muts.append(a, .{ .op = 1, .serial = e.key_ptr.*, .class_id = e.value_ptr.*.class_id, .payload = e.value_ptr.*.payload });
        }
        var it_u = self.updated.iterator();
        while (it_u.next()) |e| {
            try muts.append(a, .{ .op = 2, .serial = e.key_ptr.*, .class_id = e.value_ptr.*.class_id, .payload = e.value_ptr.*.payload });
        }
        var it_d = self.deleted.iterator();
        while (it_d.next()) |e| {
            try muts.append(a, .{ .op = 3, .serial = e.key_ptr.*, .class_id = 0, .payload = &.{} });
        }

        std.mem.sort(Mutation, muts.items, {}, struct {
            fn lt(_: void, x: Mutation, y: Mutation) bool {
                return x.serial < y.serial or (x.serial == y.serial and x.op < y.op);
            }
        }.lt);

        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var header: [1 + 8 + 8 + 4]u8 = undefined;
        for (muts.items) |m| {
            header[0] = m.op;
            std.mem.writeInt(u64, header[1..9], m.serial, .little);
            std.mem.writeInt(u64, header[9..17], m.class_id, .little);
            std.mem.writeInt(u32, header[17..21], @intCast(m.payload.len), .little);
            hasher.update(&header);
            hasher.update(m.payload);
        }

        // Collections: sorted by serial, ops encoded deterministically.
        var coll_serials: std.ArrayList(u64) = .empty;
        defer coll_serials.deinit(a);
        {
            var it = self.collection_deltas.iterator();
            while (it.next()) |e| try coll_serials.append(a, e.key_ptr.*);
            var it2 = self.created_collections.iterator();
            while (it2.next()) |e| try coll_serials.append(a, e2_key(e));
            var it3 = self.deleted_collections.iterator();
            while (it3.next()) |e| try coll_serials.append(a, e.key_ptr.*);
        }
        std.mem.sort(u64, coll_serials.items, {}, std.sort.asc(u64));
        var coll_header: [1 + 8 + 8]u8 = undefined;
        var ki: usize = 0;
        while (ki < coll_serials.items.len) : (ki += 1) {
            const cs = coll_serials.items[ki];
            const deleted_here = self.deleted_collections.contains(cs);
            coll_header[0] = if (deleted_here) 7 else 6;
            std.mem.writeInt(u64, coll_header[1..9], cs, .little);
            std.mem.writeInt(u64, coll_header[9..17], if (self.created_collections.contains(cs)) 1 else 0, .little);
            hasher.update(&coll_header);
            if (deleted_here) continue;
            if (self.collection_deltas.get(cs)) |d| {
                var count: [8]u8 = undefined;
                std.mem.writeInt(u64, &count, d.ops.items.len, .little);
                hasher.update(&count);
                for (d.ops.items) |op| {
                    switch (op) {
                        .add => |ad| {
                            hasher.update(&[1]u8{1});
                            hashEntry(&hasher, ad.key, ad.member);
                        },
                        .remove => |r| {
                            hasher.update(&[1]u8{0});
                            hashEntry(&hasher, r.key, r.member orelse std.math.maxInt(u64));
                        },
                    }
                }
            }
        }

        // Roots: sorted by name.
        var roots: std.ArrayList(RootWrite) = .empty;
        defer roots.deinit(a);
        try roots.appendSlice(a, self.root_writes.items);
        std.mem.sort(RootWrite, roots.items, {}, rootWriteLess);
        var rh: [1 + 4]u8 = undefined;
        for (roots.items) |w| {
            rh[0] = 8;
            std.mem.writeInt(u32, rh[1..5], @intCast(w.name.len), .little);
            hasher.update(&rh);
            hasher.update(w.name);
            var rm: [8 + 8]u8 = undefined;
            std.mem.writeInt(u64, rm[0..8], w.member orelse std.math.maxInt(u64), .little);
            std.mem.writeInt(u64, rm[8..16], w.class_id, .little);
            hasher.update(&rm);
        }

        var out: [32]u8 = undefined;
        hasher.final(&out);
        return out;
    }

    fn e2_key(e: anytype) u64 {
        return e.key_ptr.*;
    }

    fn hashEntry(hasher: *std.crypto.hash.sha2.Sha256, key: []const u8, member: u64) void {
        var h: [4 + 8]u8 = undefined;
        std.mem.writeInt(u32, h[0..4], @intCast(key.len), .little);
        std.mem.writeInt(u64, h[4..12], member, .little);
        hasher.update(&h);
        hasher.update(key);
    }
};

/// Deterministic set iteration over a materialized snapshot+overlay merge.
/// Slices are owned by the transaction arena: valid until the transaction
/// ends; mutating the collection after `setIter` does not affect it.
pub fn SetIterator(comptime T: type) type {
    return struct {
        db_id: ids.DatabaseId,
        members: []u64,
        i: usize = 0,

        const Self = @This();
        pub const Element = ids.Ref(T);

        pub fn next(self: *Self) ?ids.Ref(T) {
            if (self.i >= self.members.len) return null;
            const r = ids.Ref(T).fromOid(.{ .database_id = self.db_id, .serial = self.members[self.i] });
            self.i += 1;
            return r;
        }
    };
}

pub fn DictEntry(comptime T: type, comptime K: type) type {
    return struct {
        key: K,
        member: ids.Ref(T),
    };
}

pub fn DictIterator(comptime T: type, comptime K: type) type {
    return struct {
        entries: []DictEntry(T, K),
        i: usize = 0,

        const Self = @This();
        pub const Element = DictEntry(T, K);

        pub fn next(self: *Self) ?DictEntry(T, K) {
            if (self.i >= self.entries.len) return null;
            const e = self.entries[self.i];
            self.i += 1;
            return e;
        }
    };
}

/// Deterministic sequence iteration over a materialized snapshot+overlay
/// merge; entries ordered by position.
pub fn SeqIterator(comptime T: type) type {
    return struct {
        db_id: ids.DatabaseId,
        entries: []const SeqPos,
        i: usize = 0,

        const Self = @This();
        pub const SeqPos = struct { position: u64, member: u64 };

        pub fn next(self: *Self) ?struct { position: u64, member: ids.Ref(T) } {
            if (self.i >= self.entries.len) return null;
            const e = self.entries[self.i];
            self.i += 1;
            return .{ .position = e.position, .member = ids.Ref(T).fromOid(.{ .database_id = self.db_id, .serial = e.member }) };
        }
    };
}

/// Field type of `T.field_sel` after normalizing the selector.
fn GetFieldT(comptime T: type, comptime field_sel: anytype) type {
    return @FieldType(T, @import("../model/schema.zig").fieldName(field_sel));
}

fn readMetaU64(conn: sqlite.Conn, key: []const u8) Error!?u64 {
    var stmt = try conn.prepare("SELECT value FROM meta WHERE key = ?;");
    defer stmt.finalize();
    try stmt.bindText(1, key);
    if (try stmt.step() != .row) return null;
    const blob = stmt.columnBlob(0);
    if (blob.len != 8) return error.StorageError;
    return std.mem.readInt(u64, blob[0..8], .little);
}

fn lookupOutcomeConn(conn: sqlite.Conn, key: RequestKey) Error!?database.CommitOutcomeRecord {
    var stmt = try conn.prepare(
        "SELECT commit_sequence, request_digest FROM commit_outcomes WHERE client_id = ? AND request_id = ?;",
    );
    defer stmt.finalize();
    try stmt.bindBlob(1, &key.client_id);
    try stmt.bindBlob(2, &key.request_id);
    if (try stmt.step() != .row) return null;
    const digest_blob = stmt.columnBlob(1);
    if (digest_blob.len != 32) return error.StorageError;
    var digest: [32]u8 = undefined;
    @memcpy(&digest, digest_blob);
    return .{
        .commit_sequence = @intCast(@max(stmt.columnInt(0), 0)),
        .request_digest = digest,
    };
}

fn keyOpLess(_: void, x: coll.KeyOp, y: coll.KeyOp) bool {
    const c = std.mem.order(u8, x.key, y.key);
    if (c != .eq) return c == .lt;
    const xm = x.member orelse std.math.maxInt(u64);
    const ym = y.member orelse std.math.maxInt(u64);
    return xm < ym;
}

fn rootWriteLess(_: void, x: RootWrite, y: RootWrite) bool {
    return std.mem.order(u8, x.name, y.name) == .lt;
}

fn le64(v: u64) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    return b;
}
