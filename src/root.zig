//! zom — JADE-inspired Managed Object Runtime for Zig.
//!
//! One coherent system, not a serialisation library with a cache:
//!   - stable database-qualified OIDs with never-reused serials,
//!     typed references with commit-time class checking;
//!   - canonical property-id-keyed payload codec;
//!   - SQLite (WAL, synchronous=FULL) reference backend, vendored and pinned;
//!   - snapshot transactions with serializable optimistic validation,
//!     read-your-writes overlay, and durable idempotent commit outcomes
//!     (conflicts are values, never silent reruns);
//!   - persistent sets, dictionaries, and sequences; member-key
//!     dictionaries derived from relationship edges; automatic inverses;
//!     deletion policies (restrict / nullify / cascade) with ownership-cycle
//!     rejection;
//!   - schema registry with offline and online-prepared migration;
//!   - process-local and node-shared transients, immutable (frozen) objects,
//!     conditional relationships, and descriptor-backed dynamic properties;
//!   - change notifications, a structured per-database event log, and a
//!     logical certifier;
//!   - remote access: an authenticated TCP authority serving the same
//!     semantics (server + client with edition-certificate caching, an
//!     ordered durable change stream, and server-executed methods);
//!   - restart recovery with authority incarnations.

const std = @import("std");

/// zom semantic version. Protocol-level compatibility is gated by
/// `protocol.protocol_version` (wire handshake), not this string.
pub const version = "1.0.1";

/// Stable OID construction/decoding (`ids.Oid`, serial bases).
pub const ids = @import("model/ids.zig");
/// Database-qualified object id: 128-bit identity + serial.
pub const Oid = ids.Oid;
/// 128-bit per-database identity (fresh on create; re-based on fork/clone).
pub const DatabaseId = ids.DatabaseId;
/// Typed reference to an object of class `T` (commit-time class-checked).
pub const Ref = ids.Ref;

/// Schema declaration helpers (`schema.classDefOf` comptime face).
pub const schema = @import("model/schema.zig");
/// Canonical property-id-keyed payload codec (encode/decode/rebase).
pub const codec = @import("model/codec.zig");
/// Auto-id + auto-increment support (golden-vector tested).
pub const auto_id = @import("model/auto_id.zig");
/// Blessed scalar types with canonical orderings.
pub const scalars = @import("model/scalars.zig");
/// Fixed-point decimal scalar.
pub const Decimal = scalars.Decimal;
/// Calendar date scalar.
pub const Date = scalars.Date;
/// Time-of-day scalar.
pub const Time = scalars.Time;
/// Date + time scalar.
pub const TimeStamp = scalars.TimeStamp;

/// Vendored, pinned SQLite reference backend (WAL, synchronous=FULL).
pub const sqlite = @import("storage/sqlite.zig");

/// JADE `.scm` front half (lexer/parser/IR/mapping analysis) plus the
/// runtime schema loader (`scm.load`) — runtime-facsimile plan Stages
/// 0–1. Lazily analyzed; zero cost for consumers that never load a
/// schema. The files live in the standalone `scm` module (also used
/// by tools/convert); `load.zig` is zom-side only.
pub const scm = struct {
    pub const lex = front.lex;
    pub const ir = front.ir;
    pub const parse = front.parse;
    pub const map = front.map;
    /// .ddx form-definition parser + HTML renderer.
    pub const ddx = front.ddx;
    /// Runtime schema loader: ir.Schema → DynamicClassDesc set.
    pub const load = @import("scm/load.zig");
    /// Tree-walking method interpreter (Stage 2).
    pub const interp = @import("scm/interp.zig");
};
const front = @import("scm");

const database_mod = @import("runtime/database.zig");
/// Embedded database face: open/close, sessions, registry, migrations.
pub const Database = database_mod.Database;
/// Commit durability contract: `.full` (default) or `.normal`.
pub const Durability = database_mod.Durability;
/// Per-transaction resource bounds (friendly over-fail).
pub const Limits = database_mod.Limits;
/// Process-local session over a Database; begin transactions.
pub const Session = database_mod.Session;
/// Database-surface error set.
pub const DbError = database_mod.Error;

const transaction_mod = @import("transaction/transaction.zig");
/// Snapshot transaction: reads, writes, collections, commit.
pub const Transaction = transaction_mod.Transaction;
/// Transaction-surface error set.
pub const Error = transaction_mod.Error;
/// Transaction mode: `read_only` / `read_write`.
pub const Mode = transaction_mod.Mode;
/// Commit outcome: `.committed` info or a `Conflict` value.
pub const CommitResult = transaction_mod.CommitResult;
/// Successful-commit info (commit sequence, assigned ids).
pub const Committed = transaction_mod.Committed;
/// Serialization-conflict value (never a silent rerun).
pub const Conflict = transaction_mod.Conflict;
/// Exhaustive conflict taxonomy (count: `conflict_kind_count`).
pub const ConflictKind = transaction_mod.ConflictKind;
/// One property assignment in a conflict report.
pub const AssignedProp = transaction_mod.AssignedProp;
/// Raw-create result (unchecked class id face).
pub const RawCreateResult = transaction_mod.RawCreateResult;
/// Client-supplied idempotency key for a commit.
pub const RequestKey = transaction_mod.RequestKey;
/// Iterator over a persistent set.
pub const SetIterator = transaction_mod.SetIterator;
/// Runtime-typed value (descriptor-backed dynamic properties).
pub const DynamicValue = transaction_mod.Transaction.DynamicValue;
/// Wire-carrying dynamic value on a remote transaction.
pub const RemoteDynamicValue = @import("transport/client.zig").Client.RemoteTxn.DynamicValue;
/// Client status snapshot (server incarnation, session, deadlines).
pub const StatusInfo = @import("transport/client.zig").Client.StatusInfo;
/// Mark an object immutable (frozen) at create time.
pub const flag_immutable = transaction_mod.flag_immutable;
/// Iterator over a persistent dictionary.
pub const DictIterator = transaction_mod.DictIterator;
/// One key/value pair from a `DictIterator`.
pub const DictEntry = transaction_mod.DictEntry;

const coll_mod = @import("collection/collections.zig");
/// Persistent collections: sets, dictionaries, sequences.
pub const coll = coll_mod;
/// Canonical member-key encoding for dictionary keys.
pub const encodeKey = coll_mod.encodeKey;
/// Inverse of `encodeKey`.
pub const decodeKey = coll_mod.decodeKey;
/// Member-key scalar kinds.
pub const KeyKind = coll_mod.KeyKind;
/// Handle to a persistent set.
pub const SetRef = coll_mod.SetRef;
/// Handle to a persistent dictionary.
pub const DictRef = coll_mod.DictRef;
/// Handle to a persistent sequence.
pub const SeqRef = coll_mod.SeqRef;
/// Iterator over a persistent sequence.
pub const SeqIterator = transaction_mod.SeqIterator;
/// Handle to a process-local transient object.
pub const TransientRef = ids.TransientRef;
/// Serial floor for process-local transients.
pub const transient_serial_base = ids.transient_serial_base;

const registry_mod = @import("model/registry.zig");
/// Declared relationship (inverse, policy, condition).
pub const RelationshipDesc = registry_mod.RelationshipDesc;
/// Conditional-relationship predicate descriptor.
pub const RelationshipCondition = registry_mod.Condition;
/// Runtime-registered class descriptor.
pub const DynamicClassDesc = registry_mod.DynamicClassDesc;
/// Runtime-typed value kinds.
pub const DynamicValueKind = registry_mod.DynamicValueKind;
/// Descriptor-backed dynamic property definition.
pub const DynamicPropertyDesc = registry_mod.DynamicPropertyDesc;
/// Auto-id / auto-increment property descriptor.
pub const AutoPropDesc = registry_mod.AutoPropDesc;
/// Relationship cardinality (to-one / to-many).
pub const Cardinality = registry_mod.Cardinality;
/// Deletion policy: restrict / nullify / cascade.
pub const DeletePolicy = registry_mod.Policy;
/// Auto-increment key declaration for a class property.
pub const AutoIdKey = database_mod.AutoIdKey;

const certifier_mod = @import("diagnostics/certifier.zig");
/// Logical certifier pass (consistency report over the graph).
pub const certify = certifier_mod.certify;
/// Certifier output: problems found, coverage.
pub const CertifierReport = certifier_mod.Report;
/// One certifier-reported problem.
pub const CertProblem = certifier_mod.Problem;
/// Certifier problem taxonomy.
pub const CertProblemKind = certifier_mod.ProblemKind;
const repair_mod = @import("diagnostics/repair.zig");
/// One action in a repair plan.
pub const RepairAction = repair_mod.Action;
/// A repair the certifier will not perform (and why).
pub const RepairRefusal = repair_mod.Refusal;
/// Full plan: actions + refusals (server-authoritative).
pub const RepairPlan = repair_mod.Plan;
/// Repair knobs (backup decision lives server-side).
pub const RepairOptions = repair_mod.Options;
/// Repair apply result (per-action outcomes).
pub const RepairOutcome = repair_mod.Outcome;
/// `zom-repair --json` emitters (pure formatting over the repair types).
pub const repairJsonString = repair_mod.jsonString;
pub const repairActionJson = repair_mod.actionJson;
pub const repairRefusalJson = repair_mod.refusalJson;
pub const repairPlanJson = repair_mod.planJson;
pub const repairOutcomeJson = repair_mod.outcomeJson;
/// Repair-surface error set.
pub const RepairError = repair_mod.Error;
const reachability_mod = @import("diagnostics/reachability.zig");
/// Garbage-reachability scan report.
pub const ReachabilityReport = reachability_mod.Report;
/// Reachability scan knobs.
pub const ReachabilityOptions = reachability_mod.Options;
/// Database inspection snapshot (introspection face).
pub const Inspection = database_mod.Database.Inspection;
/// Diagnostic entry points bundle.
pub const Diagnostics = database_mod.Diagnostics;
/// Compile-time size of the conflict taxonomy.
pub const conflict_kind_count = database_mod.conflict_kind_count;
/// One offline or online-prepared migration step.
pub const MigrationStep = database_mod.Database.MigrationStep;
/// Ordered migration steps for a schema version bump.
pub const MigrationPlan = database_mod.Database.MigrationPlan;
/// Serial floor for node-shared transients.
pub const shared_serial_base = ids.shared_serial_base;

const notifications_mod = @import("events/notifications.zig");
/// Change notification (kind, class, ids, payload ref).
pub const Notification = notifications_mod.Notification;
/// Notification taxonomy (created/updated/deleted/...).
pub const NotificationKind = notifications_mod.Kind;
/// Local subscription to change notifications.
pub const Subscription = notifications_mod.Subscription;
/// Default per-session notification queue depth.
pub const notification_capacity = notifications_mod.default_capacity;
/// Monotonic clock (never goes back; duration math).
pub const monotonicNanos = events_mod.monotonicNanos;
/// Wall clock in ms since epoch (event log timestamps).
pub const wallClockMillis = events_mod.wallClockMillis;

/// TCP transport face (sockets; POSIX).
pub const net = @import("transport/net.zig");
/// Runtime mutex (cross-process-safe usage patterns).
pub const Mutex = @import("runtime/mutex.zig").Mutex;
/// Platform-fallback entropy (`arc4random_buf` / `getrandom`) — Zig
/// 0.17 has no `std.crypto.random` without an `Io`, so consumers get
/// theirs here instead of re-declaring the externs.
pub const fillRandomBytes = @import("runtime/entropy.zig").fillRandomBytes;
/// Uniform random below an bound (uses `fillRandomBytes`).
pub const randomBelow = @import("runtime/entropy.zig").randomBelow;
/// Server-executed method descriptor (remote method face).
pub const Method = @import("transport/server.zig").Method;
/// Remote transaction mode wire enum.
pub const TransactionMode = @import("transport/server.zig").TransactionMode;
/// Wire protocol: version history, op tables, framing.
pub const protocol = @import("transport/protocol.zig");
/// TCP authority serving the embedded semantics.
pub const Server = @import("transport/server.zig").Server;
/// Sleep helper (ms).
pub const sleepMs = @import("transport/server.zig").sleepMs;
/// Remote client: sessions, editions, change stream, repair.
pub const Client = @import("transport/client.zig").Client;
/// Notification delivered over the wire.
pub const WireNotification = @import("transport/client_notifications.zig").WireNotification;
/// Client-side edition-cache hint.
pub const CacheHint = @import("transport/client.zig").CacheHint;

const events_mod = @import("diagnostics/events.zig");
/// Structured per-database event log (flush-per-line).
pub const EventLog = events_mod.EventLog;
/// Open-time event log selection (default/off/path).
pub const EventLogChoice = database_mod.EventLogChoice;
/// `Database.open` options (limits, event log, paths).
pub const OpenOptions = database_mod.OpenOptions;
/// Fault-injection points (durability testing).
pub const FaultPoint = database_mod.FaultPoint;

test {
    std.testing.refAllDecls(@This());
    _ = @import("model/codec.zig"); // codec-internal tests
    _ = front.ddx; // ddx form-parser tests
    _ = @import("model/auto_id.zig"); // auto-id golden-vector tests
}
