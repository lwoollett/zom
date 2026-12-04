//! The commit pipeline: serializable optimistic validation, the single
//! durable storage transaction that applies staged writes (objects,
//! relationship edges, derived indexes, collection deltas, roots), the
//! idempotent-outcome bookkeeping, the change batch, and the request
//! digest (spec.md "Commit protocol").
//!!
//! Free functions over `*Transaction`, invoked from Transaction.commit.
//! Conflict paths return values and ROLLBACK explicitly (INV-06).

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
const requireMutable = staging.requireMutable;
const readMetaU64 = staging.readMetaU64;
const le64 = @import("commit_digest.zig").le64;

pub fn applyCreated(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.created.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        const st = entry.value_ptr.*;
        var stmt = try tx.db.prepareCached(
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
        if (tx.db.takeFault(.during_apply)) {
            return injectedFault(
                tx,
            );
        }
    }
}

pub fn applyUpdated(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.updated.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        const st = entry.value_ptr.*;
        var stmt = try tx.db.prepareCached(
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
        if (tx.db.takeFault(.during_apply)) {
            return injectedFault(
                tx,
            );
        }
    }
}

pub fn applyDeleted(tx: *Transaction, conn: sqlite.Conn) Error!void {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.deleted.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        var stmt = try tx.db.prepareCached("DELETE FROM objects WHERE serial = ?;");
        defer stmt.reset();
        try stmt.bindInt(1, @intCast(serial));
        _ = try stmt.step();
    }
}

/// Fault-injection failure: roll back cleanly and end the transaction.
/// Durable application state is unchanged (errdefer covers this path,
/// but be explicit about the event).
pub fn injectedFault(tx: *Transaction) Error {
    tx.db.event_log.log("fault_injected", "point={s}", .{@tagName(tx.db.fault_point)});
    tx.abort(); // a failed commit ends the transaction; retry needs a fresh one
    return error.InjectedFault;
}

/// Roll back the open storage transaction, end this transaction, and
/// return the conflict (value returns skip errdefer).
pub fn applyCollectionCreates(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.created_collections.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        const meta = entry.value_ptr.*;
        var stmt = try tx.db.prepareCached(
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

pub fn applyCollectionDeltas(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.collection_deltas.iterator();
    while (it.next()) |entry| {
        const serial = entry.key_ptr.*;
        const d = entry.value_ptr.*;
        if (d.isEmpty()) continue;

        // 0. SEQUENCE overlays: apply the materialized final list in
        //    one REPLACE pass (zom_issues #1 — in-place op storms are
        //    O(total entries), not O(ops × entries)). Keys ride in the
        //    overlay (gap-preserving); membership rows rebuilt below.
        if (d.overlay_active) {
            var edel = try tx.db.prepareCached(
                "DELETE FROM collection_entries WHERE collection_serial = ?;",
            );
            defer edel.reset();
            try edel.bindInt(1, @intCast(serial));
            _ = try edel.step();

            for (d.overlay.items) |e| {
                var eins = try tx.db.prepareCached(
                    "INSERT INTO collection_entries(collection_serial, key, member_serial) VALUES(?, ?, ?);",
                );
                defer eins.reset();
                try eins.bindInt(1, @intCast(serial));
                try eins.bindBlob(2, e.key);
                try eins.bindInt(3, @intCast(e.member));
                _ = try eins.step();

                var mins = try tx.db.prepareCached(
                    "INSERT OR REPLACE INTO collection_membership(member_serial, collection_serial) VALUES(?, ?);",
                );
                defer mins.reset();
                try mins.bindInt(1, @intCast(e.member));
                try mins.bindInt(2, @intCast(serial));
                _ = try mins.step();
            }
            tx.db.event_log.log(
                "collection_entries_replaced",
                "collection={d} entries={d}",
                .{ serial, d.overlay.items.len },
            );
            try finishCollectionApply(tx, serial, new_seq);
            continue;
        }

        // 1. Apply the op log sequentially (INSERT OR REPLACE gives
        //    idempotent adds; the remove-all in front of unique puts
        //    replaces keys).
        for (d.ops.items) |op| {
            switch (op) {
                .remove => |r| {
                    if (r.member) |m| {
                        var edel = try tx.db.prepareCached(
                            "DELETE FROM collection_entries WHERE collection_serial = ? AND key = ? AND member_serial = ?;",
                        );
                        defer edel.reset();
                        try edel.bindInt(1, @intCast(serial));
                        try edel.bindBlob(2, r.key);
                        try edel.bindInt(3, @intCast(m));
                        _ = try edel.step();
                    } else {
                        var edel_all = try tx.db.prepareCached(
                            "DELETE FROM collection_entries WHERE collection_serial = ? AND key = ?;",
                        );
                        defer edel_all.reset();
                        try edel_all.bindInt(1, @intCast(serial));
                        try edel_all.bindBlob(2, r.key);
                        _ = try edel_all.step();
                    }
                },
                .add => |ad| {
                    var eins = try tx.db.prepareCached(
                        "INSERT OR REPLACE INTO collection_entries(collection_serial, key, member_serial) VALUES(?, ?, ?);",
                    );
                    defer eins.reset();
                    try eins.bindInt(1, @intCast(serial));
                    try eins.bindBlob(2, ad.key);
                    try eins.bindInt(3, @intCast(ad.member));
                    _ = try eins.step();

                    var mins = try tx.db.prepareCached(
                        "INSERT OR REPLACE INTO collection_membership(member_serial, collection_serial) VALUES(?, ?);",
                    );
                    defer mins.reset();
                    try mins.bindInt(1, @intCast(ad.member));
                    try mins.bindInt(2, @intCast(serial));
                    _ = try mins.step();
                },
            }
        }

        try finishCollectionApply(tx, serial, new_seq);
    }
}

/// Shared collection-apply tail: membership repair (drop rows for
/// members that no longer hold any entry — repair, not eager cleanup,
/// keeps member-deletion propagation correct) + revision bump.
fn finishCollectionApply(tx: *Transaction, serial: u64, new_seq: u64) Error!void {
    {
        var repair = try tx.db.prepareCached(
            \\DELETE FROM collection_membership WHERE collection_serial = ? AND member_serial NOT IN (
            \\  SELECT member_serial FROM collection_entries WHERE collection_serial = ?
            \\);
        );
        defer repair.reset();
        try repair.bindInt(1, @intCast(serial));
        try repair.bindInt(2, @intCast(serial));
        _ = try repair.step();
    }

    var rev = try tx.db.prepareCached("UPDATE collections SET revision = ? WHERE serial = ?;");
    defer rev.reset();
    try rev.bindInt(1, @intCast(new_seq));
    try rev.bindInt(2, @intCast(serial));
    _ = try rev.step();
}

/// Deleting a member removes its maintained memberships through the
/// indexed inventory (no whole-database scan). Runs inside the commit's
/// write transaction, so it sees authoritative committed state.
pub fn propagateMemberDeletes(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    var it = tx.deleted.iterator();
    while (it.next()) |entry| {
        const member = entry.key_ptr.*;
        var owning: std.ArrayList(u64) = .empty;
        defer owning.deinit(tx.arena());
        {
            var find = try tx.db.prepareCached(
                "SELECT collection_serial FROM collection_membership WHERE member_serial = ?;",
            );
            defer find.reset();
            try find.bindInt(1, @intCast(member));
            while (try find.step() == .row) {
                try owning.append(tx.arena(), @intCast(@max(find.columnInt(0), 0)));
            }
        }
        if (owning.items.len == 0) continue;
        for (owning.items) |cs| {
            var edel = try tx.db.prepareCached(
                "DELETE FROM collection_entries WHERE collection_serial = ? AND member_serial = ?;",
            );
            defer edel.reset();
            try edel.bindInt(1, @intCast(cs));
            try edel.bindInt(2, @intCast(member));
            _ = try edel.step();

            var mdel = try tx.db.prepareCached(
                "DELETE FROM collection_membership WHERE member_serial = ? AND collection_serial = ?;",
            );
            defer mdel.reset();
            try mdel.bindInt(1, @intCast(member));
            try mdel.bindInt(2, @intCast(cs));
            _ = try mdel.step();

            var rev = try tx.db.prepareCached("UPDATE collections SET revision = ? WHERE serial = ?;");
            defer rev.reset();
            try rev.bindInt(1, @intCast(new_seq));
            try rev.bindInt(2, @intCast(cs));
            _ = try rev.step();
        }
        tx.db.event_log.log("member_delete_propagated", "member={d} collections={d}", .{ member, owning.items.len });
    }
}

/// Finalise the relationship plan for staged deletions (spec commit
/// steps 2-3): expand ownership cascades (bounded), nullify incoming
/// optional references, and reject restricted deletions. Runs inside
/// the write transaction using the writer connection, so committed-edge
/// decisions see authoritative state; staged decisions use the
/// transaction's final payloads.
// ---------------------------------------------------------------------------
// Owned collections (S4.1)
// ---------------------------------------------------------------------------

/// Validate and stage collection ownership from FINAL staged payloads
/// (created ∪ updated, minus serials already doomed to deletion):
///
/// - attach (value appears / changes): target must exist (staged create
///   or committed row), match the declared element class and key kind,
///   and be unowned (or owned by exactly this owner+property — impossible
///   for a changed value, so effectively unowned). In-tx duplicate
///   claims by different owners are `CollectionAlreadyOwned`.
/// - replace/detach (value changes/disappears): the previously owned
///   collection is staged for deletion (dies with the property slot).
///
/// Deterministic errors (application-rule violations), not conflicts —
/// AGENTS rule 6. All authoritative reads go through the WRITER
/// connection inside the open transaction (AGENTS rule 3).
pub fn validateOwnedCollections(tx: *Transaction) Error!void {
    const a = tx.arena();
    const Claim = struct { owner: u64, prop: u32 };
    var claimed: std.AutoHashMapUnmanaged(u64, Claim) = .empty;
    tx.owned_attaches.clearRetainingCapacity();

    for ([_]*std.AutoHashMapUnmanaged(u64, StagedObject){ &tx.created, &tx.updated }) |map| {
        var it = map.iterator();
        while (it.next()) |e| {
            const owner = e.key_ptr.*;
            if (tx.deleted.contains(owner)) continue; // dying owners never attach
            const staged = e.value_ptr.*;
            const vt = tx.db.registry.classFor(staged.class_id) orelse continue;
            if (vt.collection_props.len == 0) continue;

            const old_payload: []const u8 = if (map == &tx.created) "" else committedPayload(tx, owner) orelse "";

            for (vt.collection_props) |cp| {
                const new_s = try staging.readCollectionSerial(tx, staged.payload, cp.property_id);
                const old_s = try staging.readCollectionSerial(tx, old_payload, cp.property_id);

                // The slot's full held history: committed value plus any
                // same-tx intermediates recorded at the set site. Every
                // held value that is not the final one dies (replace,
                // detach, or displaced intermediate).
                if (old_s != 0 and old_s != new_s) {
                    try staging.killOwnedCollection(tx, old_s);
                    tx.db.event_log.log("owned_collection_deleted", "serial={d} cause=replaced", .{old_s});
                }
                if (tx.owned_slot_values.get(.{ .owner = owner, .prop = cp.property_id })) |held| {
                    for (held.items) |hserial| {
                        if (hserial == new_s or hserial == old_s) continue;
                        if (tx.deleted_collections.contains(hserial)) continue;
                        try staging.killOwnedCollection(tx, hserial);
                        tx.db.event_log.log("owned_collection_deleted", "serial={d} cause=displaced", .{hserial});
                    }
                }
                if (new_s == 0) continue;

                if (claimed.get(new_s)) |c| {
                    if (c.owner != owner or c.prop != cp.property_id) {
                        tx.db.event_log.log("collection_already_owned", "serial={d} owner={d} prop={d}", .{ new_s, owner, cp.property_id });
                        return error.CollectionAlreadyOwned;
                    }
                    continue;
                }

                // Existence + type match + exclusivity against authoritative
                // state (writer connection, inside the open transaction).
                if (tx.created_collections.get(new_s)) |meta| {
                    if (meta.element_class_id != cp.element_class_id or meta.key_kind != cp.key_kind) {
                        return error.InvalidReference;
                    }
                } else {
                    var stmt = try tx.db.writer.prepare(
                        "SELECT element_class_id, key_kind, owner_serial, owner_property_id FROM collections WHERE serial = ?;",
                    );
                    defer stmt.reset();
                    try stmt.bindInt(1, @intCast(new_s));
                    if (try stmt.step() != .row) {
                        tx.db.event_log.log("owned_attach_missing", "serial={d} owner={d} prop={d}", .{ new_s, owner, cp.property_id });
                        return error.InvalidReference;
                    }
                    const elem: u64 = @intCast(@max(stmt.columnInt(0), 0));
                    const kind_raw = std.math.clamp(stmt.columnInt(1), 0, 4);
                    const cowner: u64 = @intCast(@max(stmt.columnInt(2), 0));
                    const cprop: u64 = @intCast(@max(stmt.columnInt(3), 0));
                    if (elem != cp.element_class_id or kind_raw != @backingInt(cp.key_kind)) {
                        return error.InvalidReference;
                    }
                    if (cowner != 0 and !(cowner == owner and cprop == cp.property_id)) {
                        tx.db.event_log.log("collection_already_owned", "serial={d} owner={d} prop={d} committed_owner={d}", .{ new_s, owner, cp.property_id, cowner });
                        return error.CollectionAlreadyOwned;
                    }
                    if (tx.deleted_collections.contains(new_s)) {
                        // Owned by a doomed owner? Exclusivity above already
                        // rejected that; a plain deleteCollection target is
                        // not attachable either.
                        return error.CollectionAlreadyOwned;
                    }
                }

                try claimed.put(a, new_s, .{ .owner = owner, .prop = cp.property_id });
                try tx.owned_attaches.append(a, .{
                    .serial = new_s,
                    .owner_serial = owner,
                    .property_id = cp.property_id,
                });
            }
        }
    }
}

/// Committed payload of one serial via the writer connection (null when
/// absent). Bytes are duped into the tx arena: SQLite column slices die
/// with the statement.
fn committedPayload(tx: *Transaction, serial: u64) ?[]const u8 {
    var stmt = tx.db.writer.prepare("SELECT payload FROM objects WHERE serial = ?;") catch return null;
    defer stmt.reset();
    stmt.bindInt(1, @intCast(serial)) catch return null;
    const step = stmt.step() catch return null;
    if (step != .row) return null;
    return tx.arena().dupe(u8, stmt.columnBlob(0)) catch null;
}

/// Write the collections owner columns for validated attaches (S4.1).
pub fn applyOwnedCollections(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    _ = new_seq;
    for (tx.owned_attaches.items) |att| {
        var stmt = try tx.db.prepareCached(
            "UPDATE collections SET owner_serial = ?, owner_property_id = ? WHERE serial = ?;",
        );
        defer stmt.reset();
        try stmt.bindInt(1, @intCast(att.owner_serial));
        try stmt.bindInt(2, @intCast(att.property_id));
        try stmt.bindInt(3, @intCast(att.serial));
        _ = try stmt.step();
        tx.db.event_log.log("collection_owned", "serial={d} owner={d} prop={d}", .{ att.serial, att.owner_serial, att.property_id });
    }
}

pub fn bumpClassExtentVersions(tx: *Transaction, new_seq: u64) Error!void {
    const a = tx.arena();
    var classes: std.AutoHashMapUnmanaged(u64, void) = .empty;

    {
        var it = tx.created.iterator();
        while (it.next()) |e| {
            try classes.put(a, e.value_ptr.class_id, {});
        }
    }
    {
        // deleted_classes is the authoritative serial->class map for
        // deletions (recorded by delete/deleteBySerial at stage time).
        // The SQL fallback below cannot serve created-then-deleted
        // objects: their rows never existed, so the extent bump for
        // their class would be silently skipped. Prefer the map; the
        // SQL walk stays for entries the map somehow lacks.
        var it = tx.deleted_classes.iterator();
        while (it.next()) |e| {
            const class_id = e.value_ptr.*;
            if (class_id != 0) try classes.put(a, class_id, {});
        }
        var stmt = try tx.db.prepareCached("SELECT class_id FROM objects WHERE serial = ?;");
        defer stmt.reset();
        var it2 = tx.deleted.iterator();
        while (it2.next()) |e| {
            const serial = e.key_ptr.*;
            if (tx.deleted_classes.contains(serial)) continue;
            stmt.reset();
            try stmt.bindInt(1, @intCast(serial));
            if (try stmt.step() == .row) {
                try classes.put(a, @intCast(@max(stmt.columnInt(0), 0)), {});
            }
        }
    }

    var bump = try tx.db.prepareCached(
        "INSERT INTO class_instance_versions(class_id, version) VALUES(?, ?) ON CONFLICT(class_id) DO UPDATE SET version = excluded.version;",
    );
    defer bump.reset();
    var it = classes.iterator();
    while (it.next()) |e| {
        var class_id = e.key_ptr.*;
        var hops: usize = 0;
        while (hops < 256) : (hops += 1) {
            bump.reset();
            try bump.bindInt(1, @intCast(class_id));
            try bump.bindInt(2, @intCast(new_seq));
            _ = try bump.step();
            // Same id set into the durable change batch (changed_extents
            // shares the arena with everything else staged here).
            try tx.changed_extents.put(a, class_id, {});
            tx.db.event_log.log("class_extent_bump", "class={d} version={d}", .{ class_id, new_seq });
            // Roots store parent id 0 in the registry; stop there.
            const parent = tx.db.registry.parentClassIdOf(class_id) orelse break;
            if (parent == 0) break;
            class_id = parent;
        }
    }
}

/// Validate that every reference in final staged payloads resolves to a
/// live object (committed, or created in this transaction, and not
/// deleted): no dangling references may commit. Incoming committed
/// edges (static or dynamic) pointing at deleted targets from objects
/// that themselves survive are dangling too.
pub fn validateReferences(tx: *Transaction, conn: sqlite.Conn) Error!void {
    _ = conn; // statements resolve through the db-level cache
    const a = tx.arena();

    {
        var dit = tx.deleted.iterator();
        while (dit.next()) |d| {
            const target = d.key_ptr.*;
            var est = try tx.db.prepareCached(
                "SELECT from_serial FROM reference_edges WHERE to_serial = ?;",
            );
            defer est.reset();
            try est.bindInt(1, @intCast(target));
            while (try est.step() == .row) {
                const from: u64 = @intCast(@max(est.columnInt(0), 0));
                if (tx.deleted.contains(from)) continue;
                // A staged referrer's FINAL payload decides: if the
                // planner (or the application) already cleared or moved
                // the reference, the edge is rewritten at apply time.
                if (tx.created.get(from) orelse tx.updated.get(from)) |staged| {
                    var still_points = false;
                    for (try staging.stagedEdgesOf(tx, staged)) |edge| {
                        if (edge.to_serial == target) still_points = true;
                    }
                    for (try staging.dynamicRefEdges(tx, staged)) |edge| {
                        if (edge.to_serial == target) still_points = true;
                    }
                    if (!still_points) continue;
                }
                tx.db.event_log.log("invalid_reference", "from={d} target={d} committed=1", .{ from, target });
                return error.InvalidReference;
            }
        }
    }
    var checked: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for ([_]*std.AutoHashMapUnmanaged(u64, StagedObject){ &tx.created, &tx.updated }) |map| {
        var it = map.iterator();
        while (it.next()) |e| {
            // A staged object deleted in this transaction never lands —
            // its edges (e.g. a transient cart's dict edge to its cart
            // items) must not be validated.
            if (tx.deleted.contains(e.key_ptr.*)) continue;
            var edges: std.ArrayList(registry_mod.Edge) = .empty;
            for (try staging.stagedEdgesOf(tx, e.value_ptr.*)) |edge| {
                try edges.append(a, edge);
            }
            for (try staging.dynamicRefEdges(tx, e.value_ptr.*)) |edge| {
                try edges.append(a, edge);
            }
            // Multi-member dynamic references validate too: their
            // FINAL member sets' targets must exist.
            {
                var seen_props: std.AutoHashMapUnmanaged(u32, void) = .empty;
                for (tx.dynamic_member_ops.items) |op| {
                    if (op.from != e.key_ptr.*) continue;
                    const gop = try seen_props.getOrPut(a, op.prop_id);
                    if (gop.found_existing) continue;
                    const members = try tx.dynamicMemberMembersRaw(e.key_ptr.*, op.prop_id, a);
                    for (members) |m| {
                        try edges.append(a, .{ .property_id = op.prop_id, .relationship_id = 0, .to_serial = m });
                    }
                }
            }
            for (edges.items) |edge| {
                const target = edge.to_serial;
                if (tx.deleted.contains(target)) {
                    tx.db.event_log.log("invalid_reference", "from={d} target={d} deleted=1 from_class={d} via={d}", .{ e.key_ptr.*, target, e.value_ptr.class_id, edge.relationship_id });
                    if (std.c.getenv("ZOM_DEBUG_MK") != null) {
                        std.debug.print("[invalid-ref-deleted from={d} cls={d} -> {d} rel={d}]\n", .{ e.key_ptr.*, e.value_ptr.class_id, target, edge.relationship_id });
                    }
                    return error.InvalidReference;
                }
                if (tx.created.contains(target)) continue;
                if (checked.contains(target)) continue;
                try checked.put(a, target, {});
                var stmt = try tx.db.prepareCached("SELECT 1 FROM objects WHERE serial = ?;");
                defer stmt.reset();
                try stmt.bindInt(1, @intCast(target));
                if (try stmt.step() != .row) {
                    tx.db.event_log.log("invalid_reference", "from={d} target={d}", .{ e.key_ptr.*, target });
                    if (std.c.getenv("ZOM_DEBUG_MK") != null) {
                        std.debug.print("[invalid-ref from={d} -> {d} rel={d}]\n", .{ e.key_ptr.*, target, edge.relationship_id });
                    }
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
pub fn applyReferenceEdges(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error![]u32 {
    const a = tx.arena();
    var affected: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var touched_rels: std.ArrayList(u32) = .empty;

    for ([_]*std.AutoHashMapUnmanaged(u64, StagedObject){ &tx.created, &tx.updated }) |map| {
        var it = map.iterator();
        while (it.next()) |e| {
            const serial = e.key_ptr.*;
            try dropOutgoingEdges(tx, conn, serial, &affected);
            // Static (vtable) edges need a registered class; dynamic
            // descriptor-backed references apply regardless.
            var all_edges: std.ArrayList(registry_mod.Edge) = .empty;
            if (tx.db.registry.classFor(e.value_ptr.*.class_id) != null) {
                for (try staging.stagedEdgesOf(tx, e.value_ptr.*)) |edge| {
                    try all_edges.append(a, edge);
                }
            }
            for (try staging.dynamicRefEdges(tx, e.value_ptr.*)) |edge| {
                try all_edges.append(a, edge);
            }
            // Multi-member dynamic references: the op log's FINAL set
            // (committed replayed) re-derives these rows after the
            // outgoing-edge drop.
            {
                var seen_props: std.AutoHashMapUnmanaged(u32, void) = .empty;
                for (tx.dynamic_member_ops.items) |op| {
                    if (op.from != serial) continue;
                    const gop = try seen_props.getOrPut(a, op.prop_id);
                    if (gop.found_existing) continue;
                    const members = try tx.dynamicMemberMembersRaw(serial, op.prop_id, a);
                    for (members) |m| {
                        try all_edges.append(a, .{ .property_id = op.prop_id, .relationship_id = 0, .to_serial = m });
                    }
                }
            }
            for (all_edges.items) |edge| {
                var ins = try tx.db.prepareCached(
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
        var it = tx.deleted.iterator();
        while (it.next()) |e| {
            try dropOutgoingEdges(tx, conn, e.key_ptr.*, &affected);
        }
    }
    // MULTI-MEMBER POST-PASS: owners touched ONLY by membership ops
    // (not otherwise staged — e.g. an interactive form adding an agent
    // to an existing rate) never entered the loop above; apply their
    // final member sets directly (rows not in the final set drop).
    // MUST run before the version-bump loop below: both the re-added
    // and the DROPPED members are edge targets whose version token
    // changes with their membership (INV-16), so they join `affected`
    // here. The dropped side is the easy one to miss: removing a
    // member's LAST membership changes no staged payload anywhere,
    // yet a concurrent inverse read held on that member must still
    // conflict.
    {
        var covered: std.AutoHashMapUnmanaged(u64, void) = .empty;
        for ([_]*std.AutoHashMapUnmanaged(u64, StagedObject){ &tx.created, &tx.updated }) |map| {
            var it2 = map.iterator();
            while (it2.next()) |e2| {
                try covered.put(a, e2.key_ptr.*, {});
            }
        }
        var done: std.AutoHashMapUnmanaged(u64, void) = .empty;
        for (tx.dynamic_member_ops.items) |op| {
            if (covered.contains(op.from)) continue;
            const key = op.from * 1_000_000_007 + op.prop_id;
            const gop = try done.getOrPut(a, key);
            if (gop.found_existing) continue;
            // The old committed set records every member that loses an
            // edge in this commit; the final set re-marks those that
            // stay (harmless) and adds the new ones.
            var old = try tx.db.prepareCached(
                "SELECT to_serial FROM reference_edges WHERE from_serial = ? AND property_id = ? AND relationship_id = 0;",
            );
            defer old.reset();
            try old.bindInt(1, @intCast(op.from));
            try old.bindInt(2, @intCast(op.prop_id));
            while (try old.step() == .row) {
                try affected.put(a, @intCast(@max(old.columnInt(0), 0)), {});
            }
            const members = try tx.dynamicMemberMembersRaw(op.from, op.prop_id, a);
            var del = try tx.db.prepareCached(
                "DELETE FROM reference_edges WHERE from_serial = ? AND property_id = ? AND relationship_id = 0;",
            );
            defer del.reset();
            try del.bindInt(1, @intCast(op.from));
            try del.bindInt(2, @intCast(op.prop_id));
            _ = try del.step();
            for (members) |m| {
                var ins = try tx.db.prepareCached(
                    "INSERT OR REPLACE INTO reference_edges(from_serial, property_id, to_serial, relationship_id) VALUES(?, ?, ?, 0);",
                );
                defer ins.reset();
                try ins.bindInt(1, @intCast(op.from));
                try ins.bindInt(2, @intCast(op.prop_id));
                try ins.bindInt(3, @intCast(m));
                _ = try ins.step();
                try affected.put(a, m, {});
            }
        }
    }
    {
        var it = affected.iterator();
        while (it.next()) |e| {
            var bump = try tx.db.prepareCached(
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
pub fn applyMemberKeyIndex(tx: *Transaction) Error!void {
    const a = tx.arena();
    var it = tx.created.iterator();
    while (it.next()) |e| {
        try reindexMember(tx, e.key_ptr.*, e.value_ptr.*);
    }
    var it2 = tx.updated.iterator();
    while (it2.next()) |e| {
        try reindexMember(tx, e.key_ptr.*, e.value_ptr.*);
    }
    var it3 = tx.deleted.iterator();
    while (it3.next()) |e| {
        const serial = e.key_ptr.*;
        {
            var del = try tx.db.prepareCached("DELETE FROM member_key_index WHERE member_serial = ?;");
            defer del.reset();
            try del.bindInt(1, @intCast(serial));
            _ = try del.step();
        }
        {
            var del2 = try tx.db.prepareCached("DELETE FROM member_key_index WHERE owner_serial = ?;");
            defer del2.reset();
            try del2.bindInt(1, @intCast(serial));
            _ = try del2.step();
        }
    }
    _ = a;
}

pub fn reindexMember(tx: *Transaction, serial: u64, staged: StagedObject) Error!void {
    const vt = tx.db.registry.classFor(staged.class_id) orelse return;
    const a = tx.arena();
    for (vt.rels) |rel| {
        if (rel.member_key_property_ids.len == 0) continue;
        {
            var del = try tx.db.prepareCached("DELETE FROM member_key_index WHERE relationship_id = ? AND member_serial = ?;");
            defer del.reset();
            try del.bindInt(1, @intCast(rel.id));
            try del.bindInt(2, @intCast(serial));
            _ = try del.step();
        }
        // Final state: does this member still reference an owner through
        // this relationship, and does its condition hold?
        var owner: ?u64 = null;
        for (try staging.stagedEdgesOf(tx, staged)) |edge| {
            if (edge.relationship_id == rel.id) owner = edge.to_serial;
        }
        if (owner == null) continue;
        if (rel.condition != null and !try staging.stagedConditionHolds(tx, staged, rel.condition.?)) continue;
        const key = (vt.key_of(vt, staged.payload, rel.member_key_property_ids, a) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptionDetected,
        }) orelse continue;
        var ins = try tx.db.prepareCached(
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

pub fn dropOutgoingEdges(
    tx: *Transaction,
    conn: sqlite.Conn,
    from_serial: u64,
    affected: *std.AutoHashMapUnmanaged(u64, void),
) Error!void {
    _ = conn; // statements resolve through the db-level cache
    const a = tx.arena();
    {
        var old = try tx.db.prepareCached("SELECT to_serial FROM reference_edges WHERE from_serial = ?;");
        defer old.reset();
        try old.bindInt(1, @intCast(from_serial));
        while (try old.step() == .row) {
            try affected.put(a, @intCast(@max(old.columnInt(0), 0)), {});
        }
    }
    {
        var del = try tx.db.prepareCached("DELETE FROM reference_edges WHERE from_serial = ?;");
        defer del.reset();
        try del.bindInt(1, @intCast(from_serial));
        _ = try del.step();
    }
}

/// Final-state uniqueness of member-key dictionaries: per owner, two
/// members may not share a key when the relationship declares a unique
/// member key. Uses the derived member-key index (one indexed GROUP BY
/// instead of re-decoding every member payload).
pub fn writeChangeBatch(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    const a = tx.arena();
    var changed: std.ArrayList(u8) = .empty;
    var deleted: std.ArrayList(u8) = .empty;
    var collections: std.ArrayList(u8) = .empty;
    var extents: std.ArrayList(u8) = .empty;

    var b8: [8]u8 = undefined;
    var it = tx.created.iterator();
    while (it.next()) |e| {
        std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
        try changed.appendSlice(a, &b8);
    }
    var it2 = tx.updated.iterator();
    while (it2.next()) |e| {
        std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
        try changed.appendSlice(a, &b8);
    }
    var it3 = tx.deleted.iterator();
    while (it3.next()) |e| {
        std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
        try deleted.appendSlice(a, &b8);
    }
    var it4 = tx.collection_deltas.iterator();
    while (it4.next()) |e| {
        if (e.value_ptr.*.isEmpty()) continue;
        std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
        try collections.appendSlice(a, &b8);
    }
    var it5 = tx.created_collections.iterator();
    while (it5.next()) |e| {
        std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
        try collections.appendSlice(a, &b8);
    }
    var it6 = tx.deleted_collections.iterator();
    while (it6.next()) |e| {
        std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
        try collections.appendSlice(a, &b8);
    }
    // changed_extent_ids (spec "Distributed coherency — Change stream"):
    // the class ids whose extent version tokens this commit bumped,
    // recorded with the batch so change-stream consumers see
    // membership-changing commits without re-deriving class ids from
    // payloads. Written even for previously-created (pre-column)
    // databases as an empty list.
    var it7 = tx.changed_extents.iterator();
    while (it7.next()) |e| {
        std.mem.writeInt(u64, &b8, e.key_ptr.*, .little);
        try extents.appendSlice(a, &b8);
    }

    var stmt = try tx.db.prepareCached(
        "INSERT INTO change_batches(sequence, incarnation, schema_epoch, changed_serials, deleted_serials, changed_collections, roots_changed, changed_extents) VALUES(?, ?, ?, ?, ?, ?, ?, ?);",
    );
    defer stmt.reset();
    try stmt.bindInt(1, @intCast(new_seq));
    try stmt.bindInt(2, @intCast(tx.db.incarnation));
    try stmt.bindInt(3, @intCast(tx.schema_epoch));
    try stmt.bindBlob(4, changed.items);
    try stmt.bindBlob(5, deleted.items);
    try stmt.bindBlob(6, collections.items);
    try stmt.bindInt(7, if (tx.root_writes.items.len > 0) 1 else 0);
    try stmt.bindBlob(8, extents.items);
    _ = try stmt.step();
}

/// Best-effort notification enqueue after the durable commit.
pub fn enqueueNotifications(tx: *Transaction, commit_seq: u64) void {
    const q = &tx.db.notifications;
    var it = tx.created.iterator();
    while (it.next()) |e| {
        q.enqueue(.{ .kind = .object_changed, .serial = e.key_ptr.*, .commit_sequence = commit_seq, .class_id = e.value_ptr.class_id });
    }
    var it2 = tx.updated.iterator();
    while (it2.next()) |e| {
        q.enqueue(.{ .kind = .object_changed, .serial = e.key_ptr.*, .commit_sequence = commit_seq, .class_id = e.value_ptr.class_id });
    }
    var it3 = tx.deleted.iterator();
    while (it3.next()) |e| {
        q.enqueue(.{ .kind = .object_deleted, .serial = e.key_ptr.*, .commit_sequence = commit_seq, .class_id = tx.deleted_classes.get(e.key_ptr.*) orelse 0 });
    }
    var it4 = tx.collection_deltas.iterator();
    while (it4.next()) |e| {
        if (e.value_ptr.*.isEmpty()) continue;
        q.enqueue(.{ .kind = .collection_changed, .serial = e.key_ptr.*, .commit_sequence = commit_seq });
    }
    if (tx.root_writes.items.len > 0) {
        q.enqueue(.{ .kind = .roots_changed, .commit_sequence = commit_seq });
    }
    // Named application topics (spec "Subscription targets"): each durable
    // outbox event also fires a best-effort topic_event wake-up. The
    // durable record is the outbox row; this notification is a hint only,
    // so duplicate/reordered delivery and OOM-degraded empty topics are
    // permitted by contract.
    for (tx.events.items) |e| {
        q.enqueue(.{ .kind = .topic_event, .commit_sequence = commit_seq, .topic = e.topic });
    }
}

pub fn applyRoots(tx: *Transaction, conn: sqlite.Conn, new_seq: u64) Error!void {
    _ = conn; // statements resolve through the db-level cache
    if (tx.root_writes.items.len == 0) return;
    for (tx.root_writes.items) |w| {
        if (w.member) |m| {
            var stmt = try tx.db.prepareCached(
                "INSERT OR REPLACE INTO roots(name, member_serial, class_id) VALUES(?, ?, ?);",
            );
            defer stmt.reset();
            try stmt.bindText(1, w.name);
            try stmt.bindInt(2, @intCast(m));
            try stmt.bindInt(3, @intCast(w.class_id));
            _ = try stmt.step();
        } else {
            var stmt = try tx.db.prepareCached("DELETE FROM roots WHERE name = ?;");
            defer stmt.reset();
            try stmt.bindText(1, w.name);
            _ = try stmt.step();
        }
    }
    var rev = try tx.db.prepareCached("UPDATE meta SET value = ? WHERE key = 'root_revision';");
    defer rev.reset();
    const rev_bytes = le64(new_seq);
    try rev.bindBlob(1, &rev_bytes);
    _ = try rev.step();
}
