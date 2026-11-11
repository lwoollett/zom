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
        .layout_version = @intCast(std.math.clamp(stmt.columnInt(1), 0, std.math.maxInt(u32))),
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
    return vt.edges_of(vt, staged.payload, tx.arena()) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.CorruptionDetected,
    };
}

pub fn stagedConditionHolds(tx: *Transaction, staged: StagedObject, cond: registry_mod.Condition) Error!bool {
    const vt = tx.db.registry.classFor(staged.class_id) orelse return false;
    const key = (vt.key_of(vt, staged.payload, &.{cond.property_id}, tx.arena()) catch |err| switch (err) {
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
            // An explicit part in the NEW payload — including a
            // deliberate `.null` clear (the interpreter's reference
            // reset) — wins: only ABSENT ids are carried over (the
            // static-codec skip case this preservation exists for).
            if (try codec.readProperty(current, desc.property_id)) |_| continue;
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
        // Explicit .null = cleared reference: no edge.
        if (view.tag != .reference) continue;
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

// ---------------------------------------------------------------------------
// Owned collections (S4.1)
// ---------------------------------------------------------------------------

/// Read one collection-valued property's target serial from a canonical
/// payload (0 = null/absent). Cross-database serials are invalid:
/// collections are local objects.
pub fn readCollectionSerial(tx: *Transaction, payload: []const u8, property_id: u32) Error!u64 {
    const view = (try codec.readProperty(payload, property_id)) orelse return 0;
    if (view.tag == .null) return 0;
    if (view.tag != .reference or view.value.len != 24) return error.CorruptionDetected;
    var db_id: ids.DatabaseId = undefined;
    @memcpy(&db_id, view.value[0..16]);
    if (!std.mem.eql(u8, &db_id, &tx.db.db_id)) return error.InvalidReference;
    return std.mem.readInt(u64, view.value[16..24], .little);
}

/// Stage the owned-collection consequences of an object's death (S4.1):
/// every non-null collection-valued property value in the FINAL payload
/// is queued for deletion with its owner. Payload slots die with the
/// object (delete / cascade discard), so capture runs at each removal
/// point — never later from the tx maps.
pub fn discardOwnedCollections(tx: *Transaction, owner: u64, class_id: u64, payload: []const u8) Error!void {
    const vt = tx.db.registry.classFor(class_id) orelse return; // unregistered classes fail relationship validation anyway
    if (vt.collection_props.len == 0) return;
    for (vt.collection_props) |cp| {
        // Every value the slot EVER held this tx dies with the owner —
        // same-tx intermediates included (they were displaced, not
        // committed, but their created rows must not land).
        const final_serial = try readCollectionSerial(tx, payload, cp.property_id);
        if (final_serial != 0) try killOwnedCollection(tx, final_serial);
        if (tx.owned_slot_values.get(.{ .owner = owner, .prop = cp.property_id })) |held| {
            for (held.items) |serial| {
                if (serial != final_serial) try killOwnedCollection(tx, serial);
            }
        }
    }
}

pub fn killOwnedCollection(tx: *Transaction, serial: u64) Error!void {
    // A same-transaction-created collection dies entirely (creation
    // + deltas discarded); a committed one is deleted at apply.
    _ = tx.created_collections.remove(serial);
    _ = tx.collection_deltas.remove(serial);
    try tx.deleted_collections.put(tx.arena(), serial, {});
    tx.db.event_log.log("owned_collection_deleted", "serial={d} cause=owner_dead", .{serial});
}

/// Record the before/after values of one collection-valued slot write
/// (S4.1). Called at the set site with the resolved pre-write payload
/// and the new payload: every distinct value the slot held joins the
/// slot's history so the commit walk can kill displaced intermediates
/// that no committed payload ever shows.
pub fn recordOwnedSlotValue(tx: *Transaction, owner: u64, prop_id: u32, old_payload: []const u8, new_payload: []const u8) Error!void {
    const old_s = try readCollectionSerial(tx, old_payload, prop_id);
    const new_s = try readCollectionSerial(tx, new_payload, prop_id);
    if (old_s == new_s) return;
    const a = tx.arena();
    const key = types.SlotKey{ .owner = owner, .prop = prop_id };
    const gop = try tx.owned_slot_values.getOrPut(a, key);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    for ([_]u64{ old_s, new_s }) |serial| {
        if (serial == 0) continue;
        var seen = false;
        for (gop.value_ptr.items) |v| {
            if (v == serial) seen = true;
        }
        if (!seen) try gop.value_ptr.append(a, serial);
    }
}
