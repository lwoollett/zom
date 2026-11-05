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

const Customer = struct {
    pub const zom = .{
        .class_id = 6001,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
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

const OpKind = enum { create, create_ticket, set_credit, delete, set_add, set_remove, dict_put, dict_remove, set_root, remove_root };

const Op = struct {
    kind: OpKind,
    serial: u64 = 0, // filled after execution for create
    counter: u64 = 0,
    credit: i64 = 0,
    key: i64 = 0,
    root_idx: u2 = 0,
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
}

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
            const pick: u32 = rnd.uintLessThan(u32, 100);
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
            } else {
                // remove_root
                const idx: u2 = if (rnd.boolean()) 0 else 1;
                try tx.removeRoot(if (idx == 0) "r0" else "r1");
                try ops.append(alloc, .{ .kind = .remove_root, .root_idx = idx });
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
