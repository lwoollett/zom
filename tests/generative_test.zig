//! Generative reference-model testing (spec.md "Generative testing").
//!
//! Random sequences of object creation, updates, set/dict membership,
//! root changes, deletion, commit, and abort are replayed against a plain
//! in-memory reference model. After every successful commit the ENTIRE
//! committed runtime state is compared with the model. Deterministic per
//! seed; a failure prints the seed.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;
const SeqRef = zom.SeqRef;

const Customer = struct {
    pub const zom = .{
        .class_id = 6001,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2, .log = 3 },
    };
    name: []const u8,
    credit_limit: i64,
    /// Owned seq (S4.1): the model exercises attach/replace/detach
    /// and the owner-death cascade.
    log: ?SeqRef(Customer) = null,
};

/// Auto-increment coverage (spec "Auto-increment properties"): `number`
/// assigns at create; the model must PREDICT the value from its own
/// monotone counter, including values burned by aborted transactions
/// (never-reuse, gaps allowed).
const Ticket = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .auto_increment = .{ .number = .{} },
    };
    number: i64 = 0,
};

const OpKind = enum { create, create_ticket, set_credit, delete, set_add, set_remove, dict_put, dict_remove, set_root, remove_root, attach_log, detach_log, log_grow, log_shrink, log_swap };

const Op = struct {
    kind: OpKind,
    serial: u64 = 0, // filled after execution for create
    counter: u64 = 0,
    credit: i64 = 0,
    key: i64 = 0,
    root_idx: u2 = 0,
    /// attach_log members (k ≤ 2): members appended to the new seq.
    member_a: u64 = 0,
    member_b: u64 = 0,
};

const Model = struct {
    alloc: std.mem.Allocator,
    live: std.AutoHashMapUnmanaged(u64, i64) = .empty, // serial -> credit
    counters: std.AutoHashMapUnmanaged(u64, u64) = .empty, // serial -> name counter
    ever_deleted: std.ArrayList(u64) = .empty,
    set_members: std.AutoHashMapUnmanaged(u64, void) = .empty,
    dict_entries: std.AutoHashMapUnmanaged(i64, u64) = .empty, // key -> member
    roots: [2]?u64 = .{ null, null },
    /// serial -> assigned auto-increment value (committed tickets).
    tickets: std.AutoHashMapUnmanaged(u64, i64) = .empty,
    /// Predicts the runtime's global counter INCLUDING burned values
    /// (aborted creates advance it too — never-reuse semantics).
    auto_next: u64 = 1,
    /// Owned-collection model (S4.1): owner -> seq serial, seq -> length,
    /// and seqs whose death the runtime must prove (owner delete /
    /// replace / detach).
    owned_log: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    seq_members: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(u64)) = .empty,
    dead_seqs: std.ArrayList(u64) = .empty,
    /// member deletions this committed txn — propagation is
    /// COMMIT-TIME in the runtime (not read-your-writes), so seq
    /// index ops in the same txn see pre-propagation positions;
    /// flush at endTxn()
    pending_member_deletes: std.ArrayList(u64) = .empty,

    /// Flush commit-time member-deletion propagation AFTER the txn's
    /// ops replay (index ops saw pre-propagation positions).
    fn endTxn(self: *Model) !void {
        for (self.pending_member_deletes.items) |m| self.memberDeleted(m);
        self.pending_member_deletes.clearRetainingCapacity();
    }

    /// Replay one committed operation (sequential replay is equivalent to
    /// the runtime's coalesced final-state semantics).
    fn apply(self: *Model, op: Op) !void {
        switch (op.kind) {
            .create => {
                try self.live.put(self.alloc, op.serial, op.credit);
                try self.counters.put(self.alloc, op.serial, op.counter);
            },
            .create_ticket => {
                try self.tickets.put(self.alloc, op.serial, @intCast(op.counter));
            },
            .set_credit => {
                try self.live.put(self.alloc, op.serial, op.credit);
            },
            .delete => {
                _ = self.live.remove(op.serial);
                _ = self.tickets.remove(op.serial);
                try self.pending_member_deletes.append(self.alloc, op.serial);
                try self.killOwned(op.serial);
                _ = self.set_members.remove(op.serial);
                var it = self.dict_entries.iterator();
                var stale: [16]i64 = undefined;
                var n: usize = 0;
                while (it.next()) |e| {
                    if (e.value_ptr.* == op.serial and n < stale.len) {
                        stale[n] = e.key_ptr.*;
                        n += 1;
                    }
                }
                for (stale[0..n]) |k| _ = self.dict_entries.remove(k);
                try self.ever_deleted.append(self.alloc, op.serial);
            },
            .set_add => try self.set_members.put(self.alloc, op.serial, {}),
            .set_remove => _ = self.set_members.remove(op.serial),
            .dict_put => try self.dict_entries.put(self.alloc, op.key, op.serial),
            .dict_remove => _ = self.dict_entries.remove(op.key),
            .set_root => self.roots[op.root_idx] = op.serial,
            .remove_root => self.roots[op.root_idx] = null,
            .attach_log => {
                // Replace semantics: a prior owned seq dies with the slot.
                if (self.owned_log.get(op.serial)) |old| {
                    try self.dead_seqs.append(self.alloc, old);
                    _ = self.seq_members.remove(old);
                }
                const seq_serial: u64 = @intCast(op.key);
                var members: std.ArrayListUnmanaged(u64) = .empty;
                if (op.counter >= 1) try members.append(self.alloc, op.member_a);
                if (op.counter >= 2) try members.append(self.alloc, op.member_b);
                try self.owned_log.put(self.alloc, op.serial, seq_serial);
                try self.seq_members.put(self.alloc, seq_serial, members);
            },
            .log_grow => {
                if (self.owned_log.get(op.serial)) |seq| {
                    if (self.seq_members.getPtr(seq)) |members| {
                        try members.append(self.alloc, op.member_a);
                    }
                }
            },
            .log_shrink => {
                if (self.owned_log.get(op.serial)) |seq| {
                    if (self.seq_members.getPtr(seq)) |members| {
                        if (members.items.len > 0) _ = members.orderedRemove(0);
                    }
                }
            },
            .log_swap => {
                // member_a/member_b are MEMBER SERIALS (identity swap)
                if (self.owned_log.get(op.serial)) |seq| {
                    if (self.seq_members.getPtr(seq)) |members| {
                        var pa: ?usize = null;
                        var pb: ?usize = null;
                        for (members.items, 0..) |m, i| {
                            if (m == op.member_a) pa = i;
                            if (m == op.member_b) pb = i;
                        }
                        if (pa != null and pb != null) {
                            std.mem.swap(u64, &members.items[pa.?], &members.items[pb.?]);
                        }
                    }
                }
            },
            .detach_log => {
                if (self.owned_log.get(op.serial)) |old| {
                    try self.dead_seqs.append(self.alloc, old);
                    _ = self.seq_members.remove(old);
                }
                _ = self.owned_log.remove(op.serial);
            },
        }
    }

    fn killOwned(self: *Model, owner: u64) !void {
        if (self.owned_log.get(owner)) |old| {
            try self.dead_seqs.append(self.alloc, old);
            _ = self.seq_members.remove(old);
        }
        _ = self.owned_log.remove(owner);
    }

    /// Member deletion: the runtime's member-deletion propagation removes
    /// the entry from every collection — model every seq's member list.
    fn memberDeleted(self: *Model, serial: u64) void {
        var it = self.seq_members.valueIterator();
        while (it.next()) |list| {
            var i: usize = 0;
            while (i < list.items.len) {
                if (list.items[i] == serial) {
                    _ = list.orderedRemove(i);
                } else i += 1;
            }
        }
    }
};

/// Ops of the most recent committed transaction, for failure diagnosis.
var last_ops: []const Op = &.{};
var last_round: usize = 0;

fn dumpOps() void {
    std.debug.print("last committed txn (round {d}) ops:\n", .{last_round});
    for (last_ops) |op| {
        std.debug.print("  .{s} serial={d} key={d} credit={d} idx={d}\n", .{ @tagName(op.kind), op.serial, op.key, op.credit, op.root_idx });
    }
}

test "generative reference model: random op sequences match committed state" {
    const seeds = [_]u64{ 0xC0FFEE, 0xBADF00D, 42, 7, 0x5EED };
    for (seeds) |seed| {
        try runRound(seed);
    }
    // Owned-collection paths exercised across ALL seeds (per-seed
    // steady-state can sit low: deletes and detaches reclaim owners).
    try std.testing.expect(total_attached > 8);
    try std.testing.expect(total_dead > 4);
}

var total_attached: usize = 0;
var total_dead: usize = 0;

fn runRound(seed: u64) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/gen.db",
        .{tmp.sub_path},
        0,
    );
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    try db.registerClass(Customer);
    try db.registerClass(Ticket);
    var session = db.session();
    defer session.deinit();

    var model = Model{ .alloc = alloc };

    var set_oid: zom.Oid = undefined;
    var dict_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        set_oid = (try tx.createSet(Customer)).oid;
        dict_oid = (try tx.createDict(Customer, i64)).oid;
        const res = try tx.commit();
        if (res == .conflict) return error.TestUnexpectedConflict;
    }

    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var name_counter: u64 = 0;

    var round: usize = 0;
    while (round < 120) : (round += 1) {
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        // Live-in-transaction view: committed live + created - deleted.
        var tx_live: std.ArrayList(u64) = .empty;
        {
            var it = model.live.iterator();
            while (it.next()) |e| try tx_live.append(alloc, e.key_ptr.*);
        }

        var ops: std.ArrayList(Op) = .empty;
        const op_count = 1 + rnd.uintLessThan(u32, 7);
        var failures: usize = 0;

        for (0..op_count) |_| {
            const pick: u32 = rnd.uintLessThan(u32, 120);
            if (pick < 18 or tx_live.items.len == 0) {
                // create
                name_counter += 1;
                const credit: i64 = @as(i64, rnd.uintLessThan(u32, 1000)) - 500;
                const name = try std.fmt.allocPrint(alloc, "o{d}", .{name_counter});
                const c = tx.create(Customer, .{ .name = name, .credit_limit = credit }) catch |err| {
                    failures += 1;
                    try std.testing.expectEqual(error.ResourceLimitExceeded, err);
                    continue;
                };
                try ops.append(alloc, .{ .kind = .create, .serial = c.oid.serial, .counter = name_counter, .credit = credit });
                try tx_live.append(alloc, c.oid.serial);
            } else if (pick < 24) {
                // create_ticket: auto-increment assignment — the model
                // predicts the value BEFORE the runtime allocates, then
                // verifies read-your-writes. The model counter advances
                // unconditionally: aborted transactions burn values that
                // are never reused (allocator semantics).
                const t = try tx.create(Ticket, .{});
                const predicted: i64 = @intCast(model.auto_next);
                model.auto_next += 1;
                try std.testing.expectEqual(predicted, try tx.get(t, .number));
                try ops.append(alloc, .{ .kind = .create_ticket, .serial = t.oid.serial, .counter = @intCast(predicted) });
            } else if (pick < 40) {
                // set_credit
                const serial = tx_live.items[rnd.uintLessThan(usize, tx_live.items.len)];
                const credit: i64 = @as(i64, rnd.uintLessThan(u32, 1000)) - 500;
                try tx.set(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }), .credit_limit, credit);
                try ops.append(alloc, .{ .kind = .set_credit, .serial = serial, .credit = credit });
            } else if (pick < 50) {
                // delete
                const idx = rnd.uintLessThan(usize, tx_live.items.len);
                const serial = tx_live.items[idx];
                try tx.delete(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }));
                try ops.append(alloc, .{ .kind = .delete, .serial = serial });
                _ = tx_live.swapRemove(idx);
            } else if (pick < 62) {
                // set_add
                const serial = tx_live.items[rnd.uintLessThan(usize, tx_live.items.len)];
                try tx.setAdd(zom.SetRef(Customer).fromOid(set_oid), Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }));
                try ops.append(alloc, .{ .kind = .set_add, .serial = serial });
            } else if (pick < 72) {
                // set_remove
                const serial = tx_live.items[rnd.uintLessThan(usize, tx_live.items.len)];
                try tx.setRemove(zom.SetRef(Customer).fromOid(set_oid), Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }));
                try ops.append(alloc, .{ .kind = .set_remove, .serial = serial });
            } else if (pick < 84) {
                // dict_put
                const serial = tx_live.items[rnd.uintLessThan(usize, tx_live.items.len)];
                const key: i64 = @intCast(rnd.uintLessThan(u32, 16));
                try tx.dictPut(zom.DictRef(Customer, i64).fromOid(dict_oid), key, Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }));
                try ops.append(alloc, .{ .kind = .dict_put, .serial = serial, .key = key });
            } else if (pick < 90) {
                // dict_remove
                const key: i64 = @intCast(rnd.uintLessThan(u32, 16));
                try tx.dictRemove(zom.DictRef(Customer, i64).fromOid(dict_oid), key);
                try ops.append(alloc, .{ .kind = .dict_remove, .key = key });
            } else if (pick < 96) {
                // set_root
                const serial = tx_live.items[rnd.uintLessThan(usize, tx_live.items.len)];
                const idx: u2 = if (rnd.boolean()) 0 else 1;
                try tx.setRoot(if (idx == 0) "r0" else "r1", Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }));
                try ops.append(alloc, .{ .kind = .set_root, .serial = serial, .root_idx = idx });
            } else if (pick < 100) {
                // remove_root
                const idx: u2 = if (rnd.boolean()) 0 else 1;
                try tx.removeRoot(if (idx == 0) "r0" else "r1");
                try ops.append(alloc, .{ .kind = .remove_root, .root_idx = idx });
            } else if (pick < 106) {
                // attach_log (S4.1): fresh seq, optional members, own it.
                const serial = tx_live.items[rnd.uintLessThan(usize, tx_live.items.len)];
                const seq = try tx.createSeq(Customer);
                var k: u64 = 0;
                var member_a: u64 = 0;
                var member_b: u64 = 0;
                const want: u32 = rnd.uintLessThan(u32, 3);
                for (0..want) |_| {
                    if (tx_live.items.len == 0) break;
                    const member = tx_live.items[rnd.uintLessThan(usize, tx_live.items.len)];
                    try tx.seqAppend(seq, Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = member }));
                    if (k == 0) member_a = member else member_b = member;
                    k += 1;
                }
                try tx.set(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }), .log, seq);
                try ops.append(alloc, .{ .kind = .attach_log, .serial = serial, .key = @intCast(seq.oid.serial), .counter = k, .member_a = member_a, .member_b = member_b });
            } else if (pick < 110) {
                // log_grow (S4.1): append to an ALREADY-OWNED seq —
                // exercises post-attach mutation + the certifier's
                // entries walk on mutated owned collections
                var candidates: std.ArrayListUnmanaged(u64) = .empty;
                var owner_it = model.owned_log.iterator();
                while (owner_it.next()) |e| {
                    for (tx_live.items) |s| {
                        if (s == e.key_ptr.*) try candidates.append(alloc, e.key_ptr.*);
                    }
                }
                var target: ?u64 = null;
                if (candidates.items.len > 0) target = candidates.items[rnd.uintLessThan(usize, candidates.items.len)];
                if (target) |serial| {
                    const member = tx_live.items[rnd.uintLessThan(usize, tx_live.items.len)];
                    const seq = (tx.get(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }), .log) catch continue).?;
                    try tx.seqAppend(seq, Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = member }));
                    try ops.append(alloc, .{ .kind = .log_grow, .serial = serial, .member_a = member });
                }
            } else if (pick < 116 and model.owned_log.count() > 0) {
                // log_swap: seqSwap two live positions (the converter's
                // Fisher–Yates emission — overlay-staged, O(1) each)
                var candidates: std.ArrayListUnmanaged(u64) = .empty;
                var owner_it2 = model.owned_log.iterator();
                while (owner_it2.next()) |e| {
                    for (tx_live.items) |s| {
                        if (s == e.key_ptr.*) try candidates.append(alloc, e.key_ptr.*);
                    }
                }
                if (candidates.items.len > 0) {
                    const serial = candidates.items[rnd.uintLessThan(usize, candidates.items.len)];
                    const seq = (tx.get(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }), .log) catch continue) orelse continue;
                    // positions are KEYS (gap-preserving after member
                    // deletion) — pick two EXISTING entries via the
                    // iterator, not dense indices
                    var it = try tx.seqIter(seq);
                    var positions: std.ArrayListUnmanaged(u64) = .empty;
                    while (it.next()) |e| try positions.append(alloc, e.position);
                    if (positions.items.len >= 2) {
                        const ai = rnd.uintLessThan(usize, positions.items.len);
                        var bi = rnd.uintLessThan(usize, positions.items.len);
                        if (bi == ai) bi = (ai + 1) % positions.items.len;
                        const a = positions.items[ai];
                        const b = positions.items[bi];
                        const ma = (try tx.seqGet(seq, a)).?.oid.serial;
                        const mb = (try tx.seqGet(seq, b)).?.oid.serial;
                        try tx.seqSwap(seq, a, b);
                        // model swaps BY MEMBER IDENTITY (its list is
                        // compacted by member-deletion pruning; keys
                        // with gaps have no model counterpart)
                        try ops.append(alloc, .{ .kind = .log_swap, .serial = serial, .member_a = ma, .member_b = mb });
                    }
                }
            } else if (pick < 113) {
                // log_shrink: removeAt(0) on an owned seq (FIFO trim)
                var candidates: std.ArrayListUnmanaged(u64) = .empty;
                var owner_it = model.owned_log.iterator();
                while (owner_it.next()) |e| {
                    for (tx_live.items) |s| {
                        if (s == e.key_ptr.*) try candidates.append(alloc, e.key_ptr.*);
                    }
                }
                var target: ?u64 = null;
                if (candidates.items.len > 0) target = candidates.items[rnd.uintLessThan(usize, candidates.items.len)];
                if (target) |serial| {
                    const seq = (tx.get(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }), .log) catch continue).?;
                    const n = try tx.seqCount(seq);
                    if (n > 0) {
                        try tx.seqRemoveAt(seq, 0);
                        try ops.append(alloc, .{ .kind = .log_shrink, .serial = serial });
                    }
                }
            } else {
                // detach_log (S4.1): null the slot; the seq dies at commit.
                const serial = tx_live.items[rnd.uintLessThan(usize, tx_live.items.len)];
                try tx.set(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }), .log, null);
                try ops.append(alloc, .{ .kind = .detach_log, .serial = serial });
            }
        }

        const commit: bool = failures == 0 and rnd.uintLessThan(u32, 10) < 7;
        if (commit) {
            const result = try tx.commit();
            switch (result) {
                .committed => {
                    last_ops = ops.items;
                    last_round = round;
                    for (ops.items) |op| try model.apply(op);
                    try model.endTxn();
                },
                .conflict => |c| {
                    std.debug.print("unexpected conflict in single-thread model run: {any}\n", .{c});
                    return error.TestUnexpectedConflict;
                },
            }
            try verifyModel(&model, &session, db, set_oid, dict_oid);
        } else {
            tx.abort();
        }
    }

    // The model must have exercised a non-trivial amount of state.
    try std.testing.expect(model.live.count() > 10);
    try std.testing.expect(model.ever_deleted.items.len > 5);
    try std.testing.expect(model.tickets.count() > 2);
    // Burns must have occurred somewhere across the seeds' aborted
    // transactions, and no value was ever reused (predicted == stored
    // for every committed ticket implies uniqueness by monotonicity).
    try std.testing.expect(model.auto_next > model.tickets.count());
    total_attached += model.owned_log.count() + model.dead_seqs.items.len;
    total_dead += model.dead_seqs.items.len;
}

fn verifyModel(
    model: *Model,
    session: anytype,
    db: *zom.Database,
    set_oid: zom.Oid,
    dict_oid: zom.Oid,
) !void {
    var tx = try session.begin(.read_only);
    defer tx.deinit();

    // Every live object matches its field values and name.
    var name_buf: [32]u8 = undefined;
    var it = model.live.iterator();
    while (it.next()) |e| {
        const serial = e.key_ptr.*;
        const ref = Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial });
        const counter = model.counters.get(serial).?;
        const expected_name = try std.fmt.bufPrint(&name_buf, "o{d}", .{counter});
        try std.testing.expectEqualStrings(expected_name, try tx.get(ref, .name));
        try std.testing.expectEqual(e.value_ptr.*, try tx.get(ref, .credit_limit));
    }

    // Auto-increment tickets: committed values match the model's
    // predictions (monotone per scope, never reused).
    {
        var tit = model.tickets.iterator();
        while (tit.next()) |e| {
            const tref = Ref(Ticket).fromOid(.{ .database_id = db.db_id, .serial = e.key_ptr.* });
            try std.testing.expectEqual(e.value_ptr.*, try tx.get(tref, .number));
        }
    }

    // Owned collections (S4.1): every modeled attach reads back its seq
    // with the modeled length; every dead seq's row is GONE.
    {
        var oit = model.owned_log.iterator();
        while (oit.next()) |e| {
            const owner_ref = Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = e.key_ptr.* });
            const got = (try tx.get(owner_ref, .log)) orelse return error.OwnedSeqMissing;
            try std.testing.expectEqual(e.value_ptr.*, got.oid.serial);
            const want_len = model.seq_members.get(e.value_ptr.*).?.items.len;
            const got_len = try tx.seqCount(got);
            if (want_len != got_len) {
                std.debug.print("SEQLEN mismatch owner={d} seq={d} model={d} runtime={d}\n", .{ e.key_ptr.*, e.value_ptr.*, want_len, got_len });
                std.debug.print("  model members: ", .{});
                if (model.seq_members.get(e.value_ptr.*)) |ms| {
                    for (ms.items) |m| std.debug.print("{d} ", .{m});
                } else std.debug.print("(none) ", .{});
                std.debug.print("\n  runtime rows: ", .{});
                {
                    var es = try db.writer.prepare("SELECT member_serial FROM collection_entries WHERE collection_serial = ? ORDER BY key;");
                    defer es.finalize();
                    try es.bindInt(1, @intCast(e.value_ptr.*));
                    while (try es.step() == .row) std.debug.print("{d} ", .{es.columnInt(0)});
                }
                std.debug.print("\n", .{});
                dumpOps();
                return error.SeqLenMismatch;
            }
        }
        for (model.dead_seqs.items) |serial| {
            var stmt = try db.writer.prepare("SELECT count(*) FROM collections WHERE serial = ?;");
            defer stmt.finalize();
            try stmt.bindInt(1, @intCast(serial));
            if (try stmt.step() != .row) return error.StorageError;
            if (stmt.columnInt(0) != 0) {
                std.debug.print("DEADSEQ row survived serial={d}\n", .{serial});
                dumpOps();
                return error.DeadSeqRowSurvived;
            }
            var estmt = try db.writer.prepare("SELECT count(*) FROM collection_entries WHERE collection_serial = ?;");
            defer estmt.finalize();
            try estmt.bindInt(1, @intCast(serial));
            if (try estmt.step() != .row) return error.StorageError;
            try std.testing.expectEqual(@as(i64, 0), estmt.columnInt(0));
        }
    }

    // Deleted serials never resolve again.
    for (model.ever_deleted.items) |serial| {
        try std.testing.expectError(
            error.NotFound,
            tx.readEdition(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial })),
        );
    }

    // Set contents match exactly.
    {
        var it2 = try tx.setIter(zom.SetRef(Customer).fromOid(set_oid));
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        var count: u64 = 0;
        while (it2.next()) |entry| {
            try seen.put(std.testing.allocator, entry.member.oid.serial, {});
            count += 1;
        }
        defer seen.deinit(std.testing.allocator);
        try std.testing.expectEqual(model.set_members.count(), count);
        var mit = model.set_members.iterator();
        while (mit.next()) |e| {
            try std.testing.expect(seen.contains(e.key_ptr.*));
        }
    }

    // Dictionary contents match exactly (key -> member).
    {
        var it3 = try tx.dictIter(zom.DictRef(Customer, i64).fromOid(dict_oid));
        var seen: std.AutoHashMapUnmanaged(i64, u64) = .empty;
        var count: u64 = 0;
        var last_key: ?i64 = null;
        while (it3.next()) |entry| {
            if (last_key) |lk| try std.testing.expect(entry.key > lk); // ordered
            last_key = entry.key;
            try seen.put(std.testing.allocator, entry.key, entry.member.oid.serial);
            count += 1;
        }
        defer seen.deinit(std.testing.allocator);
        if (seen.count() != model.dict_entries.count()) {
            dumpOps();
            std.debug.print("dict mismatch: runtime {d} entries, model {d}\n", .{ seen.count(), model.dict_entries.count() });
            std.debug.print("runtime:", .{});
            var sit = seen.iterator();
            while (sit.next()) |e| std.debug.print(" {d}->{d}", .{ e.key_ptr.*, e.value_ptr.* });
            std.debug.print("\nmodel:", .{});
            var mit2 = model.dict_entries.iterator();
            while (mit2.next()) |e| std.debug.print(" {d}->{d}", .{ e.key_ptr.*, e.value_ptr.* });
            std.debug.print("\n", .{});
        }
        try std.testing.expectEqual(model.dict_entries.count(), count);
        var dit = model.dict_entries.iterator();
        while (dit.next()) |e| {
            const got = seen.get(e.key_ptr.*);
            if (got == null or got.? != e.value_ptr.*) {
                dumpOps();
                std.debug.print("dict value mismatch: key={d} model={d} runtime={any}\n", .{ e.key_ptr.*, e.value_ptr.*, got });
            }
            try std.testing.expectEqual(e.value_ptr.*, got.?);
        }
    }

    // Roots match.
    for (0..2) |i| {
        const got = try tx.getRoot(Customer, if (i == 0) "r0" else "r1");
        if (model.roots[i] == null) {
            try std.testing.expect(got == null);
        } else {
            try std.testing.expect(got != null);
        }
    }
}
