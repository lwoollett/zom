//! generative_model.zig — the reference model (oracle) for the
//! generative tester: the plain in-memory semantics every committed
//! runtime operation is replayed against and compared with after EVERY
//! commit. When the model and runtime disagree, the RUNTIME is wrong
//! (fix the runtime, never the model), then re-run all seeds.
//!
//! Palette-coverage counters live here too (incremented by Model.apply
//! — a bucket that never fires is coverage that does not exist).

const std = @import("std");

pub const OpKind = enum { create, create_ticket, set_credit, delete, set_add, set_remove, dict_put, dict_remove, set_root, remove_root, attach_log, detach_log, log_grow, log_shrink, log_swap, create_vip, create_holder, create_tagged, set_active, freeze, dyn_set };

pub const Op = struct {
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

pub const Model = struct {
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
    pub fn endTxn(self: *Model) !void {
        for (self.pending_member_deletes.items) |m| self.memberDeleted(m);
        self.pending_member_deletes.clearRetainingCapacity();
    }

    /// Replay one committed operation (sequential replay is equivalent to
    /// the runtime's coalesced final-state semantics).
    pub fn apply(self: *Model, op: Op) !void {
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
pub var total_attached: usize = 0;
pub var total_dead: usize = 0;
// Palette-coverage counters (asserted across seeds — a bucket that
// never fires is coverage that does not exist).
pub var total_vips: usize = 0;
pub var total_base_sets: usize = 0;
pub var total_tagged: usize = 0;
pub var total_actives: usize = 0;
pub var total_freezes: usize = 0;
pub var total_dyn_sets: usize = 0;
pub var total_holder_dels: usize = 0;
pub var total_nullified: usize = 0;
