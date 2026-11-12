//! Shared value and staging-record types for the transaction layer.
//!!
//! Moved out of transaction.zig unchanged; `transaction.zig` re-exports
//! every name that used to live there, so external importers are unaffected.

const std = @import("std");

pub const Mode = enum { read_only, read_write };

pub const Error = error{
    InvalidArgument,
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
    /// Attaching a collection already owned by a different owner
    /// property (S4.1; deterministic application-rule violation).
    CollectionAlreadyOwned,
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
    AutoIdScopeRequired,
    AutoIdImmutable,
};

/// One auto-increment value assigned into a create payload (spec
/// "Auto-increment properties"). Surfaced through `createRaw` results and
/// the remote `create_object` response so remote clients get
/// read-your-writes on assigned values without a follow-up read.
pub const AssignedProp = struct { property_id: u32, value: u64 };

/// Result of a raw create: the allocated serial plus any auto-increment
/// values assigned into the staged payload (`assigned` is empty for
/// classes without auto properties).
pub const RawCreateResult = struct {
    serial: u64,
    assigned: []const AssignedProp = &.{},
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
    /// The extent (live-instance set) of a class changed since a
    /// class-extent read (`allInstances`): instances were created or
    /// deleted concurrently.
    instance_conflict,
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
pub const StagedObject = struct {
    class_id: u64,
    layout_version: u32,
    payload: []const u8,
    base_edition: u64,
    flags: u32 = 0,
};

/// Identity of one collection-valued property slot (S4.1): the owner
/// object plus the property id.
pub const SlotKey = struct { owner: u64, prop: u32 };

/// One validated collection-ownership attach (S4.1), produced by the
/// commit-time walk over final staged payloads and applied as the
/// collections owner-column write.
pub const OwnedAttach = struct {
    serial: u64,
    owner_serial: u64,
    property_id: u32,
};

/// One multi-member dynamic-reference mutation (dict-typed attr
/// holding many members): the op log is ORDERED — replayed over the
/// committed edge set, so add-then-remove ends absent.
pub const DynamicMemberOp = struct {
    from: u64,
    prop_id: u32,
    member: u64,
    remove: bool,
};

/// Object flag bits (objects.flags column).
pub const flag_immutable: u32 = 1;

pub const Mutation = struct {
    op: u8, // 1=create, 2=update, 3=delete
    serial: u64,
    class_id: u64,
    payload: []const u8,
};

pub const RootWrite = struct {
    name: []const u8,
    member: ?u64,
    class_id: u64,
};

pub const StagedEvent = struct {
    topic: []const u8,
    payload: []const u8,
};
