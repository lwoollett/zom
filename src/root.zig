//! zom — JADE-inspired Managed Object Runtime for Zig (see spec.md).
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
pub const version = "0.8.0";

pub const ids = @import("model/ids.zig");
pub const Oid = ids.Oid;
pub const DatabaseId = ids.DatabaseId;
pub const Ref = ids.Ref;

pub const schema = @import("model/schema.zig");
pub const codec = @import("model/codec.zig");
pub const auto_id = @import("model/auto_id.zig");
pub const scalars = @import("model/scalars.zig");
pub const Decimal = scalars.Decimal;
pub const Date = scalars.Date;
pub const Time = scalars.Time;
pub const TimeStamp = scalars.TimeStamp;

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
pub const Database = database_mod.Database;
pub const Durability = database_mod.Durability;
pub const Limits = database_mod.Limits;
pub const Session = database_mod.Session;
pub const DbError = database_mod.Error;

const transaction_mod = @import("transaction/transaction.zig");
pub const Transaction = transaction_mod.Transaction;
pub const Error = transaction_mod.Error;
pub const Mode = transaction_mod.Mode;
pub const CommitResult = transaction_mod.CommitResult;
pub const Committed = transaction_mod.Committed;
pub const Conflict = transaction_mod.Conflict;
pub const ConflictKind = transaction_mod.ConflictKind;
pub const AssignedProp = transaction_mod.AssignedProp;
pub const RawCreateResult = transaction_mod.RawCreateResult;
pub const RequestKey = transaction_mod.RequestKey;
pub const SetIterator = transaction_mod.SetIterator;
pub const DynamicValue = transaction_mod.Transaction.DynamicValue;
pub const RemoteDynamicValue = @import("transport/client.zig").Client.RemoteTxn.DynamicValue;
pub const StatusInfo = @import("transport/client.zig").Client.StatusInfo;
pub const flag_immutable = transaction_mod.flag_immutable;
pub const DictIterator = transaction_mod.DictIterator;
pub const DictEntry = transaction_mod.DictEntry;

const coll_mod = @import("collection/collections.zig");
pub const coll = coll_mod;
pub const encodeKey = coll_mod.encodeKey;
pub const decodeKey = coll_mod.decodeKey;
pub const KeyKind = coll_mod.KeyKind;
pub const SetRef = coll_mod.SetRef;
pub const DictRef = coll_mod.DictRef;
pub const SeqRef = coll_mod.SeqRef;
pub const SeqIterator = transaction_mod.SeqIterator;
pub const TransientRef = ids.TransientRef;
pub const transient_serial_base = ids.transient_serial_base;

const registry_mod = @import("model/registry.zig");
pub const RelationshipDesc = registry_mod.RelationshipDesc;
pub const RelationshipCondition = registry_mod.Condition;
pub const DynamicClassDesc = registry_mod.DynamicClassDesc;
pub const DynamicValueKind = registry_mod.DynamicValueKind;
pub const DynamicPropertyDesc = registry_mod.DynamicPropertyDesc;
pub const AutoPropDesc = registry_mod.AutoPropDesc;
pub const Cardinality = registry_mod.Cardinality;
pub const DeletePolicy = registry_mod.Policy;
pub const AutoIdKey = database_mod.AutoIdKey;

const certifier_mod = @import("diagnostics/certifier.zig");
pub const certify = certifier_mod.certify;
pub const CertifierReport = certifier_mod.Report;
pub const CertProblem = certifier_mod.Problem;
pub const CertProblemKind = certifier_mod.ProblemKind;
const repair_mod = @import("diagnostics/repair.zig");
pub const RepairAction = repair_mod.Action;
pub const RepairRefusal = repair_mod.Refusal;
pub const RepairPlan = repair_mod.Plan;
pub const RepairOptions = repair_mod.Options;
pub const RepairOutcome = repair_mod.Outcome;
pub const RepairError = repair_mod.Error;
const reachability_mod = @import("diagnostics/reachability.zig");
pub const ReachabilityReport = reachability_mod.Report;
pub const ReachabilityOptions = reachability_mod.Options;
pub const Inspection = database_mod.Database.Inspection;
pub const Diagnostics = database_mod.Diagnostics;
pub const conflict_kind_count = database_mod.conflict_kind_count;
pub const MigrationStep = database_mod.Database.MigrationStep;
pub const MigrationPlan = database_mod.Database.MigrationPlan;
pub const shared_serial_base = ids.shared_serial_base;

const notifications_mod = @import("events/notifications.zig");
pub const Notification = notifications_mod.Notification;
pub const NotificationKind = notifications_mod.Kind;
pub const Subscription = notifications_mod.Subscription;
pub const notification_capacity = notifications_mod.default_capacity;
pub const monotonicNanos = events_mod.monotonicNanos;
pub const wallClockMillis = events_mod.wallClockMillis;

pub const net = @import("transport/net.zig");
pub const Mutex = @import("runtime/mutex.zig").Mutex;
/// Platform-fallback entropy (`arc4random_buf` / `getrandom`) — Zig
/// 0.17 has no `std.crypto.random` without an `Io`, so consumers get
/// theirs here instead of re-declaring the externs.
pub const fillRandomBytes = @import("runtime/entropy.zig").fillRandomBytes;
pub const randomBelow = @import("runtime/entropy.zig").randomBelow;
pub const Method = @import("transport/server.zig").Method;
pub const TransactionMode = @import("transport/server.zig").TransactionMode;
pub const protocol = @import("transport/protocol.zig");
pub const Server = @import("transport/server.zig").Server;
pub const sleepMs = @import("transport/server.zig").sleepMs;
pub const Client = @import("transport/client.zig").Client;
pub const WireNotification = @import("transport/client_notifications.zig").WireNotification;
pub const CacheHint = @import("transport/client.zig").CacheHint;

const events_mod = @import("diagnostics/events.zig");
pub const EventLog = events_mod.EventLog;
pub const EventLogChoice = database_mod.EventLogChoice;
pub const OpenOptions = database_mod.OpenOptions;
pub const FaultPoint = database_mod.FaultPoint;

test {
    std.testing.refAllDecls(@This());
    _ = @import("model/codec.zig"); // codec-internal tests
    _ = front.ddx; // ddx form-parser tests
    _ = @import("model/auto_id.zig"); // auto-id golden-vector tests
}
