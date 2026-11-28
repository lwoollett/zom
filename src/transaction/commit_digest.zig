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
pub fn computeDigest(tx: *Transaction) Error![32]u8 {
    const a = tx.arena();
    var muts: std.ArrayList(Mutation) = .empty;
    defer muts.deinit(a);

    var it_c = tx.created.iterator();
    while (it_c.next()) |e| {
        try muts.append(a, .{ .op = 1, .serial = e.key_ptr.*, .class_id = e.value_ptr.*.class_id, .payload = e.value_ptr.*.payload });
    }
    var it_u = tx.updated.iterator();
    while (it_u.next()) |e| {
        try muts.append(a, .{ .op = 2, .serial = e.key_ptr.*, .class_id = e.value_ptr.*.class_id, .payload = e.value_ptr.*.payload });
    }
    var it_d = tx.deleted.iterator();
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
        var it = tx.collection_deltas.iterator();
        while (it.next()) |e| try coll_serials.append(a, e.key_ptr.*);
        var it2 = tx.created_collections.iterator();
        while (it2.next()) |e| try coll_serials.append(a, e2_key(e));
        var it3 = tx.deleted_collections.iterator();
        while (it3.next()) |e| try coll_serials.append(a, e.key_ptr.*);
    }
    std.mem.sort(u64, coll_serials.items, {}, std.sort.asc(u64));
    var coll_header: [1 + 8 + 8]u8 = undefined;
    var ki: usize = 0;
    while (ki < coll_serials.items.len) : (ki += 1) {
        const cs = coll_serials.items[ki];
        const deleted_here = tx.deleted_collections.contains(cs);
        coll_header[0] = if (deleted_here) 7 else 6;
        std.mem.writeInt(u64, coll_header[1..9], cs, .little);
        std.mem.writeInt(u64, coll_header[9..17], if (tx.created_collections.contains(cs)) 1 else 0, .little);
        hasher.update(&coll_header);
        if (deleted_here) continue;
        if (tx.collection_deltas.get(cs)) |d| {
            // sequence overlays hash the FINAL entry list (same
            // idempotency coverage as the op log — two transactions
            // producing the same final state digest identically)
            if (d.overlay_active) {
                var ocount: [8]u8 = undefined;
                std.mem.writeInt(u64, &ocount, d.overlay.items.len, .little);
                hasher.update(&ocount);
                for (d.overlay.items) |e| {
                    hasher.update(&[1]u8{1});
                    hashEntry(&hasher, e.key, e.member);
                }
                continue;
            }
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
    try roots.appendSlice(a, tx.root_writes.items);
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

    // Multi-member dynamic membership ops: hashed in ORDER (the op log
    // is the mutation — add-then-remove differs from never-added even
    // though the final set agrees; rule 1 forbids coalescing). Op byte
    // 9 distinguishes the class from objects/collections/roots.
    for (tx.dynamic_member_ops.items) |op| {
        var mh: [1 + 4 + 8 + 8]u8 = undefined;
        mh[0] = 9;
        std.mem.writeInt(u32, mh[1..5], op.prop_id, .little);
        std.mem.writeInt(u64, mh[5..13], op.from, .little);
        std.mem.writeInt(u64, mh[13..21], op.member, .little);
        hasher.update(&mh);
        hasher.update(&[1]u8{@intFromBool(op.remove)});
    }

    // Durable outbox events: hashed in ORDER (events are an ordered
    // application-visible sequence — reordering or dropping an event
    // must not replay as the same request). Op byte 10 distinguishes
    // the class from objects/collections/roots/membership ops.
    for (tx.events.items) |e| {
        var eh: [1 + 4 + 4]u8 = undefined;
        eh[0] = 10;
        std.mem.writeInt(u32, eh[1..5], @intCast(e.topic.len), .little);
        std.mem.writeInt(u32, eh[5..9], @intCast(e.payload.len), .little);
        hasher.update(&eh);
        hasher.update(e.topic);
        hasher.update(e.payload);
    }

    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub fn e2_key(e: anytype) u64 {
    return e.key_ptr.*;
}

pub fn hashEntry(hasher: *std.crypto.hash.sha2.Sha256, key: []const u8, member: u64) void {
    var h: [4 + 8]u8 = undefined;
    std.mem.writeInt(u32, h[0..4], @intCast(key.len), .little);
    std.mem.writeInt(u64, h[4..12], member, .little);
    hasher.update(&h);
    hasher.update(key);
}

/// RootWrite ordering (deterministic digest input).
pub fn rootWriteLess(_: void, x: RootWrite, y: RootWrite) bool {
    return std.mem.order(u8, x.name, y.name) == .lt;
}

pub fn le64(v: u64) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    return b;
}
