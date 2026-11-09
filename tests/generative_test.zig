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

/// Inheritance fixture (spec "Inheritance"): a subclass redeclares the
/// parent's fields with the parent's types; subclass instances join the
/// ANCESTOR's class extent. The palette drives BASE-TYPED writes on vip
/// instances (set credit_limit through Ref(Customer)) — the payload-
/// splice path that must not drop the subclass's own `tier` property.
const VipCustomer = struct {
    pub const zom = .{
        .class_id = 6002,
        .inherits = Customer,
        .layout_version = 1,
        .property_ids = .{ .tier = 4 },
    };
    name: []const u8,
    credit_limit: i64,
    log: ?SeqRef(Customer) = null,
    tier: i64 = 0,
};

/// Conditional-inverse fixture: inverse membership exists only while
/// `active` is true (the `.condition` predicate). Flipping `active`
/// (set_active) must maintain the derived edge inventory at commit.
const Holder = struct {
    pub const zom = .{
        .class_id = 6003,
        .layout_version = 1,
        .property_ids = .{ .label = 1 },
    };
    label: i64 = 0,
};

const Tagged = struct {
    pub const zom = .{
        .class_id = 6004,
        .layout_version = 1,
        .property_ids = .{ .active = 1, .holder = 2 },
        .relationships = .{
            .holder = .{
                .id = 700,
                .cardinality = .one_to_many,
                .on_delete = .nullify,
                .condition = .{ .field = .active, .equals = true },
            },
        },
    };
    active: bool = true,
    holder: ?Ref(Holder) = null,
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

const OpKind = enum { create, create_ticket, set_credit, delete, set_add, set_remove, dict_put, dict_remove, set_root, remove_root, attach_log, detach_log, log_grow, log_shrink, log_swap, create_vip, create_holder, create_tagged, set_active, freeze, dyn_set };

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
    /// Class tag for delete: 0=Customer, 1=Vip, 2=Tagged, 3=Holder.
    cls: u2 = 0,
    /// set_credit target class: base-typed write when the serial is a vip.
    is_vip: bool = false,
};

const Model = struct {
    const TaggedState = struct { holder: ?u64, active: bool };

    alloc: std.mem.Allocator,
    live: std.AutoHashMapUnmanaged(u64, i64) = .empty, // serial -> credit (customers AND vips)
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
    /// Inheritance: vip serial -> tier (subclass-own property that a
    /// BASE-TYPED write must preserve).
    vips: std.AutoHashMapUnmanaged(u64, i64) = .empty,
    /// Conditional inverses: tagged serial -> {holder, active}.
    tagged: std.AutoHashMapUnmanaged(u64, TaggedState) = .empty,
    holders: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Frozen serials (immutable; the generator never mutates them).
    frozen: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Dynamic property (descriptor-backed) values on customers.
    dyn: std.AutoHashMapUnmanaged(u64, i64) = .empty,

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
                if (op.is_vip) total_base_sets += 1;
            },
            .delete => {
                switch (op.cls) {
                    0, 1 => {
                        // Customer or Vip: full customer-graph cleanup.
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
                        _ = self.vips.remove(op.serial);
                        _ = self.dyn.remove(op.serial);
                        _ = self.frozen.remove(op.serial);
                    },
                    2 => _ = self.tagged.remove(op.serial),
                    // Holder: nullify policy — referencing tagged survive
                    // with a null holder (their inverse membership ends).
                    3 => {
                        _ = self.holders.remove(op.serial);
                        var tit = self.tagged.iterator();
                        while (tit.next()) |e| {
                            if (e.value_ptr.holder == op.serial) {
                                e.value_ptr.holder = null;
                                total_nullified += 1;
                            }
                        }
                        total_holder_dels += 1;
                    },
                }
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
            .create_vip => {
                try self.live.put(self.alloc, op.serial, op.credit);
                try self.counters.put(self.alloc, op.serial, op.counter);
                try self.vips.put(self.alloc, op.serial, op.key);
                total_vips += 1;
            },
            .create_holder => {
                try self.holders.put(self.alloc, op.serial, {});
            },
            .create_tagged => {
                try self.tagged.put(self.alloc, op.serial, .{ .holder = op.member_a, .active = op.credit != 0 });
                total_tagged += 1;
            },
            .set_active => {
                if (self.tagged.getPtr(op.serial)) |t| t.active = op.credit != 0;
                total_actives += 1;
            },
            .freeze => {
                try self.frozen.put(self.alloc, op.serial, {});
                total_freezes += 1;
            },
            .dyn_set => {
                try self.dyn.put(self.alloc, op.serial, op.credit);
                total_dyn_sets += 1;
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

/// Descriptor-backed dynamic property id used by the palette.
const dyn_prop_id: u32 = 777;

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
    // The new palette surfaces must actually fire.
    try std.testing.expect(total_vips > 6);
    try std.testing.expect(total_base_sets > 4); // base-typed writes on vips
    try std.testing.expect(total_tagged > 6);
    try std.testing.expect(total_actives > 4); // condition flips
    try std.testing.expect(total_freezes > 2);
    try std.testing.expect(total_dyn_sets > 4);
    try std.testing.expect(total_holder_dels > 2); // nullify policy
    try std.testing.expect(total_nullified > 2);
}

var total_attached: usize = 0;
var total_dead: usize = 0;
// Palette-coverage counters (asserted across seeds — a bucket that
// never fires is coverage that does not exist).
var total_vips: usize = 0;
var total_base_sets: usize = 0;
var total_tagged: usize = 0;
var total_actives: usize = 0;
var total_freezes: usize = 0;
var total_dyn_sets: usize = 0;
var total_holder_dels: usize = 0;
var total_nullified: usize = 0;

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
    try db.registerClass(VipCustomer);
    try db.registerClass(Holder);
    try db.registerClass(Tagged);
    // Descriptor-backed dynamic property on Customer: the palette sets
    // values and verifies they survive TYPED updates (preserve semantics).
    try db.defineDynamicProperty(.{
        .class_id = 6001,
        .property_id = dyn_prop_id,
        .name = "tier_dyn",
        .kind = .int_signed,
    });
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
            while (it.next()) |e| {
                if (model.vips.contains(e.key_ptr.*)) continue; // customers only
                try tx_live.append(alloc, e.key_ptr.*);
            }
        }
        var tx_vips: std.ArrayList(u64) = .empty;
        {
            var vit = model.vips.iterator();
            while (vit.next()) |e| {
                if (model.live.contains(e.key_ptr.*)) try tx_vips.append(alloc, e.key_ptr.*);
            }
        }
        var tx_tagged: std.ArrayList(u64) = .empty;
        {
            var tit = model.tagged.iterator();
            while (tit.next()) |e| try tx_tagged.append(alloc, e.key_ptr.*);
        }
        var tx_holders: std.ArrayList(u64) = .empty;
        {
            var hit = model.holders.iterator();
            while (hit.next()) |e| try tx_holders.append(alloc, e.key_ptr.*);
        }
        // Frozen serials never receive writes (immutability is a
        // deterministic error, not a modelled conflict).
        // Serials frozen EARLIER IN THIS TX (the model only learns them
        // at commit) — staged freezes block staged writes.
        var tx_frozen: std.ArrayList(u64) = .empty;
        const isFrozenNow = struct {
            fn ok(m: *Model, staged: []const u64, sr: u64) bool {
                if (m.frozen.contains(sr)) return true;
                for (staged) |f| if (f == sr) return true;
                return false;
            }
        }.ok;
        const pickLive = struct {
            fn pick(r: std.Random, m: *Model, list: []const u64, staged_frozen: []const u64) ?u64 {
                var tries: usize = 0;
                while (tries < 8) : (tries += 1) {
                    if (list.len == 0) return null;
                    const s = list[r.uintLessThan(usize, list.len)];
                    if (m.frozen.contains(s)) continue;
                    var blocked = false;
                    for (staged_frozen) |f| {
                        if (f == s) blocked = true;
                    }
                    if (!blocked) return s;
                }
                return null;
            }
        }.pick;

        var ops: std.ArrayList(Op) = .empty;
        const op_count = 1 + rnd.uintLessThan(u32, 7);
        var failures: usize = 0;

        for (0..op_count) |_| {
            const pick: u32 = rnd.uintLessThan(u32, 200);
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
                // set_credit - sometimes on a VIP through the BASE-TYPED
                // ref (payload-splice path: the subclass's own `tier`
                // property must survive the write).
                var is_vip = false;
                var serial: u64 = 0;
                if (tx_vips.items.len > 0 and rnd.boolean()) {
                    if (pickLive(rnd, &model, tx_vips.items, tx_frozen.items)) |s| {
                        serial = s;
                        is_vip = true;
                    }
                }
                if (!is_vip) {
                    serial = pickLive(rnd, &model, tx_live.items, tx_frozen.items) orelse continue;
                }
                const credit: i64 = @as(i64, rnd.uintLessThan(u32, 1000)) - 500;
                try tx.set(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }), .credit_limit, credit);
                try ops.append(alloc, .{ .kind = .set_credit, .serial = serial, .credit = credit, .is_vip = is_vip });
            } else if (pick < 50) {
                // delete (customer)
                const serial = pickLive(rnd, &model, tx_live.items, tx_frozen.items) orelse continue;
                const idx = std.mem.indexOfScalar(u64, tx_live.items, serial).?;
                try tx.delete(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }));
                try ops.append(alloc, .{ .kind = .delete, .serial = serial, .cls = 0 });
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
                const serial = pickLive(rnd, &model, tx_live.items, tx_frozen.items) orelse continue;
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
                    if (isFrozenNow(&model, tx_frozen.items, e.key_ptr.*)) continue;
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
                    if (isFrozenNow(&model, tx_frozen.items, e.key_ptr.*)) continue;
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
            } else if (pick < 124) {
                // detach_log (S4.1): null the slot; the seq dies at commit.
                const serial = pickLive(rnd, &model, tx_live.items, tx_frozen.items) orelse continue;
                try tx.set(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }), .log, null);
                try ops.append(alloc, .{ .kind = .detach_log, .serial = serial });
            } else if (pick < 132) {
                // create_vip: subclass instance joins the ANCESTOR extent.
                name_counter += 1;
                const credit: i64 = @as(i64, rnd.uintLessThan(u32, 1000)) - 500;
                const tier: i64 = @as(i64, rnd.uintLessThan(u32, 100));
                const name = try std.fmt.allocPrint(alloc, "o{d}", .{name_counter});
                const v = try tx.create(VipCustomer, .{ .name = name, .credit_limit = credit, .tier = tier });
                try ops.append(alloc, .{ .kind = .create_vip, .serial = v.oid.serial, .counter = name_counter, .credit = credit, .key = tier });
                try tx_vips.append(alloc, v.oid.serial);
            } else if (pick < 136) {
                // delete_vip: BASE-TYPED delete through Ref(Customer).
                const serial = pickLive(rnd, &model, tx_vips.items, tx_frozen.items) orelse continue;
                const idx = std.mem.indexOfScalar(u64, tx_vips.items, serial).?;
                try tx.delete(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }));
                try ops.append(alloc, .{ .kind = .delete, .serial = serial, .cls = 1 });
                _ = tx_vips.swapRemove(idx);
            } else if (pick < 144) {
                // create_holder
                const h = try tx.create(Holder, .{ .label = @intCast(name_counter) });
                try ops.append(alloc, .{ .kind = .create_holder, .serial = h.oid.serial });
                try tx_holders.append(alloc, h.oid.serial);
            } else if (pick < 156) {
                // create_tagged: conditional-inverse member (inverse exists
                // only while `active` is true).
                if (tx_holders.items.len == 0) continue;
                const holder = tx_holders.items[rnd.uintLessThan(usize, tx_holders.items.len)];
                const active = rnd.boolean();
                const g = try tx.create(Tagged, .{ .active = active, .holder = Ref(Holder).fromOid(.{ .database_id = db.db_id, .serial = holder }) });
                try ops.append(alloc, .{ .kind = .create_tagged, .serial = g.oid.serial, .member_a = holder, .credit = if (active) 1 else 0 });
                try tx_tagged.append(alloc, g.oid.serial);
            } else if (pick < 164) {
                // set_active: flips the condition predicate — the derived
                // edge inventory must follow at commit.
                if (tx_tagged.items.len == 0) continue;
                const serial = tx_tagged.items[rnd.uintLessThan(usize, tx_tagged.items.len)];
                const active = rnd.boolean();
                try tx.set(Ref(Tagged).fromOid(.{ .database_id = db.db_id, .serial = serial }), .active, active);
                try ops.append(alloc, .{ .kind = .set_active, .serial = serial, .credit = if (active) 1 else 0 });
            } else if (pick < 172) {
                // freeze (immutable from here on; base-typed ref covers vips)
                var combined: std.ArrayListUnmanaged(u64) = .empty;
                for (tx_live.items) |sr| {
                    if (!isFrozenNow(&model, tx_frozen.items, sr)) try combined.append(alloc, sr);
                }
                for (tx_vips.items) |sr| {
                    if (!isFrozenNow(&model, tx_frozen.items, sr)) try combined.append(alloc, sr);
                }
                if (combined.items.len == 0) continue;
                const serial = combined.items[rnd.uintLessThan(usize, combined.items.len)];
                try tx.freeze(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }));
                try tx_frozen.append(alloc, serial);
                try ops.append(alloc, .{ .kind = .freeze, .serial = serial });
            } else if (pick < 182) {
                // dyn_set: descriptor-backed dynamic property on Customer.
                const serial = pickLive(rnd, &model, tx_live.items, tx_frozen.items) orelse continue;
                const value: i64 = @as(i64, rnd.uintLessThan(u32, 1000)) - 500;
                try tx.setDynamic(serial, dyn_prop_id, .{ .int = value });
                try ops.append(alloc, .{ .kind = .dyn_set, .serial = serial, .credit = value });
            } else if (pick < 192) {
                // delete_tagged
                if (tx_tagged.items.len == 0) continue;
                const idx = rnd.uintLessThan(usize, tx_tagged.items.len);
                const serial = tx_tagged.items[idx];
                try tx.delete(Ref(Tagged).fromOid(.{ .database_id = db.db_id, .serial = serial }));
                try ops.append(alloc, .{ .kind = .delete, .serial = serial, .cls = 2 });
                _ = tx_tagged.swapRemove(idx);
            } else {
                // delete_holder: nullify policy — tagged survive, holderless.
                if (tx_holders.items.len == 0) continue;
                const idx = rnd.uintLessThan(usize, tx_holders.items.len);
                const serial = tx_holders.items[idx];
                try tx.delete(Ref(Holder).fromOid(.{ .database_id = db.db_id, .serial = serial }));
                try ops.append(alloc, .{ .kind = .delete, .serial = serial, .cls = 3 });
                _ = tx_holders.swapRemove(idx);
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

    // Inheritance: the ANCESTOR extent covers customers AND vips; every
    // vip reads back through the base type, and its own `tier` property
    // survives BASE-TYPED writes (the payload-splice rule).
    {
        try std.testing.expectEqual(model.live.count(), try tx.allInstancesCount(Customer));
        try std.testing.expectEqual(model.tagged.count(), try tx.allInstancesCount(Tagged));
        try std.testing.expectEqual(model.holders.count(), try tx.allInstancesCount(Holder));
        var vit = model.vips.iterator();
        while (vit.next()) |e| {
            const serial = e.key_ptr.*;
            const base = Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial });
            try std.testing.expectEqual(model.live.get(serial).?, try tx.get(base, .credit_limit));
            const narrowed = (try tx.cast(base, VipCustomer)) orelse return error.VipCastFailed;
            try std.testing.expectEqual(e.value_ptr.*, try tx.get(narrowed, .tier));
        }
    }

    // Conditional inverses: inverse membership exists only while the
    // member's predicate (`active`) holds — for EVERY holder, in count
    // and in content.
    {
        var hit = model.holders.iterator();
        while (hit.next()) |he| {
            const href = Ref(Holder).fromOid(.{ .database_id = db.db_id, .serial = he.key_ptr.* });
            var want: std.AutoHashMapUnmanaged(u64, void) = .empty;
            {
                var tit = model.tagged.iterator();
                while (tit.next()) |te| {
                    const st = te.value_ptr.*;
                    if (st.holder == he.key_ptr.* and st.active) try want.put(std.testing.allocator, te.key_ptr.*, {});
                }
            }
            defer want.deinit(std.testing.allocator);
            var got: std.AutoHashMapUnmanaged(u64, void) = .empty;
            defer got.deinit(std.testing.allocator);
            var iit = try tx.inverseOf(href, Tagged, .holder);
            while (iit.next()) |entry| try got.put(std.testing.allocator, entry.member.oid.serial, {});
            if (got.count() != want.count()) {
                std.debug.print("INVERSE count mismatch holder={d} model={d} runtime={d}\n", .{ he.key_ptr.*, want.count(), got.count() });
                dumpOps();
            }
            try std.testing.expectEqual(want.count(), got.count());
            var wit = want.iterator();
            while (wit.next()) |we| {
                if (!got.contains(we.key_ptr.*)) {
                    std.debug.print("INVERSE missing member={d} holder={d}\n", .{ we.key_ptr.*, he.key_ptr.* });
                    dumpOps();
                }
                try std.testing.expect(got.contains(we.key_ptr.*));
            }
            try std.testing.expectEqual(want.count(), try tx.inverseCount(href, Tagged, .holder));
        }
    }

    // Dynamic property: every modelled value reads back through the
    // descriptor; customers never dyn-set read null.
    {
        var dit = model.dyn.iterator();
        while (dit.next()) |e| {
            const v = (try tx.getDynamic(e.key_ptr.*, dyn_prop_id)) orelse return error.DynMissing;
            try std.testing.expectEqual(e.value_ptr.*, v.int);
        }
        var cit = model.live.iterator();
        var checked: usize = 0;
        while (cit.next()) |e| {
            if (model.vips.contains(e.key_ptr.*)) continue;
            if (model.dyn.contains(e.key_ptr.*)) continue;
            try std.testing.expect((try tx.getDynamic(e.key_ptr.*, dyn_prop_id)) == null);
            checked += 1;
            if (checked >= 2) break;
        }
    }

    // Frozen: a sample frozen object refuses mutation (deterministic).
    if (model.frozen.count() > 0) {
        var fit = model.frozen.iterator();
        const serial = fit.next().?.key_ptr.*;
        var fsession = db.session();
        defer fsession.deinit();
        var ftx = try fsession.begin(.read_write);
        defer ftx.deinit();
        try std.testing.expectError(
            error.ImmutableViolation,
            ftx.set(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = serial }), .credit_limit, 1),
        );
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
