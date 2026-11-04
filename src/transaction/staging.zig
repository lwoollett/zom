//! Staging-state helpers shared between the live transaction and the
//! commit pipeline: OID resolution (overlay-first), staged-edge and
//! dynamic-property extraction, staged-limit guards, and meta reads.
//!!
//! Free functions over `*Transaction`; package-internal by construction.

const std = @import("std");
const ids = @import("../model/ids.zig");
const schema = @import("../model/schema.zig");
const codec = @import("../model/codec.zig");
const sqlite = @import("../storage/sqlite.zig");
const database = @import("../runtime/database.zig");
const coll = @import("../collection/collections.zig");
const registry_mod = @import("../model/registry.zig");
const types = @import("types.zig");
const Transaction = @import("transaction.zig").Transaction;
const staging = @import("staging.zig");

const Error = types.Error;
const Conflict = types.Conflict;
const ConflictKind = types.ConflictKind;
const CommitResult = types.CommitResult;
const Committed = types.Committed;
const RequestKey = types.RequestKey;
const StagedObject = types.StagedObject;
const Mutation = types.Mutation;
const RootWrite = types.RootWrite;
const StagedEvent = types.StagedEvent;

pub const Resolved = struct {
    class_id: u64,
    layout_version: u32,
    edition: u64,
    flags: u32 = 0,
    payload: []const u8,
};

/// Serial-based resolve without a compile-time class: overlay first,
/// then snapshot; records the read dependency. Used by the relationship
/// planner, which only knows classes at runtime.
pub fn resolveSerial(tx: *Transaction, serial: u64) Error!Resolved {
    if (tx.deleted.contains(serial)) return error.NotFound;

    if (tx.created.get(serial)) |staged| {
        return stagedToResolved(staged);
    }
    if (tx.updated.get(serial)) |staged| {
        return stagedToResolved(staged);
    }

    const conn = tx.read_conn.?;
    var stmt = try conn.prepare(
        "SELECT class_id, layout_version, edition, flags, payload FROM objects WHERE serial = ?;",
    );
    defer stmt.finalize();
    try stmt.bindInt(1, @intCast(serial));
    const step_res = try stmt.step();
    if (step_res != .row) {
        try tx.read_set.put(tx.arena(), serial, 0);
        return error.NotFound;
    }
    const edition: u64 = @intCast(@max(stmt.columnInt(2), 0));
    try tx.read_set.put(tx.arena(), serial, edition);
    if (tx.read_set.count() > tx.limits.max_reads) {
        return error.ResourceLimitExceeded;
    }
    return .{
        .class_id = @intCast(@max(stmt.columnInt(0), 0)),
        .layout_version = @intCast(std.math.clamp(stmt.columnInt(1), 0, std.math.maxInt(i32))),
        .edition = edition,
        .flags = @intCast(std.math.clamp(stmt.columnInt(3), 0, std.math.maxInt(u32))),
        .payload = try tx.arena().dupe(u8, stmt.columnBlob(4)),
    };
}

pub fn stagedToResolved(staged: StagedObject) Resolved {
    return .{
        .class_id = staged.class_id,
        .layout_version = staged.layout_version,
        .edition = staged.base_edition,
        .flags = staged.flags,
        .payload = staged.payload,
    };
}

pub fn checkStagedLimits(tx: *Transaction, extra_bytes: usize) Error!void {
    // One more object is about to be staged by the caller.
    const staged_objects = tx.created.count() + tx.updated.count() + tx.deleted.count() + 1;
    if (staged_objects > tx.limits.max_staged_objects) {
        tx.db.event_log.log("resource_limit", "limit=staged_objects count={d} max={d}", .{ staged_objects, tx.limits.max_staged_objects });
        return error.ResourceLimitExceeded;
    }
    if (tx.staged_bytes + extra_bytes > tx.limits.max_staged_bytes) {
        tx.db.event_log.log("resource_limit", "limit=staged_bytes bytes={d} max={d}", .{ tx.staged_bytes + extra_bytes, tx.limits.max_staged_bytes });
        return error.ResourceLimitExceeded;
    }
}

/// Stage the final reference edges of one object (created or updated in
/// this transaction) for inverse computation. Unregistered classes have
/// no relationship metadata and return an empty list.
pub fn stagedEdgesOf(tx: *Transaction, staged: StagedObject) Error![]const registry_mod.Edge {
    const vt = tx.db.registry.classFor(staged.class_id) orelse return &.{};
    return vt.edges_of(staged.payload, tx.arena()) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.CorruptionDetected,
    };
}

pub fn stagedConditionHolds(tx: *Transaction, staged: StagedObject, cond: registry_mod.Condition) Error!bool {
    const vt = tx.db.registry.classFor(staged.class_id) orelse return false;
    const key = (vt.key_of(staged.payload, cond.property_id, tx.arena()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptionDetected,
    }) orelse return false;
    return std.mem.eql(u8, key, cond.expected_key);
}

/// Static re-encodes (set/updateRaw/planner nullify) rebuild payloads
/// from the decoded struct and would drop descriptor-backed dynamic
/// properties; splice them through from the old payload instead.
pub fn preserveDynamicProps(tx: *Transaction, class_id: u64, old_payload: []const u8, new_payload: []const u8) Error![]const u8 {
    const dyns = tx.db.registry.dynamicPropertiesOf(class_id);
    if (dyns.len == 0) return new_payload;
    var current = new_payload;
    for (dyns) |desc| {
        if (try codec.readProperty(old_payload, desc.property_id)) |view| {
            current = try codec.replaceProperty(tx.arena(), current, desc.property_id, view.tag, view.value);
        }
    }
    return current;
}

/// Reference edges implied by descriptor-backed dynamic reference
/// properties of one staged object (relationship_id 0).
pub fn dynamicRefEdges(tx: *Transaction, staged: StagedObject) Error![]const registry_mod.Edge {
    const a = tx.arena();
    var out: std.ArrayList(registry_mod.Edge) = .empty;
    for (tx.db.registry.dynamicPropertiesOf(staged.class_id)) |desc| {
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

/// Reject mutation of a frozen object (objects.flags bit).
pub fn requireMutable(flags: u32) Error!void {
    if (flags & types.flag_immutable != 0) return error.ImmutableViolation;
}

/// Strip staged collection-delta ADDs whose member is an object created
/// and deleted within this transaction (spec "Collection members":
/// deleting a member removes its maintained memberships). Without this,
/// the never-persisted member's staged adds commit as dangling entries.
/// Membership cleanup at the mutation site — the ordered op log is
/// otherwise untouched (no coalescing).
pub fn purgeStagedMemberAdds(tx: *Transaction, serial: u64) void {
    var it = tx.collection_deltas.iterator();
    while (it.next()) |e| {
        const ops = &e.value_ptr.ops;
        var i: usize = 0;
        while (i < ops.items.len) {
            switch (ops.items[i]) {
                .add => |entry| {
                    if (entry.member == serial) {
                        _ = ops.orderedRemove(i);
                        continue;
                    }
                },
                .remove => {},
            }
            i += 1;
        }
    }
}

pub fn readMetaU64(conn: sqlite.Conn, key: []const u8) Error!?u64 {
    var stmt = try conn.prepare("SELECT value FROM meta WHERE key = ?;");
    defer stmt.finalize();
    try stmt.bindText(1, key);
    if (try stmt.step() != .row) return null;
    const blob = stmt.columnBlob(0);
    if (blob.len != 8) return error.StorageError;
    return std.mem.readInt(u64, blob[0..8], .little);
}
