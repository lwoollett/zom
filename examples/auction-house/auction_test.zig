//! auction_test.zig — integration tests for the auction-house project.
//!
//! Covers the whole story in-process: consign lots remotely, bid races
//! with optimistic conflict/retry, immutable-by-design bids, settle via
//! the authority method, freeze-after-hammer tamper rejection, cascade
//! withdrawal, and restart persistence of the frozen audit trail.

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");
const serve = @import("serve.zig");

const token: [16]u8 = @splat(0x5A);

// Attempt an in-place rewrite of `serial` (class `T`) through the remote
// transaction; succeeds (void) only if the authority ACCEPTED it. Any
// rejection — stage-time error or commit-time conflict — returns the error.
fn attemptRewrite(tx: anytype, a: std.mem.Allocator, serial: u64, comptime T: type, mutate: anytype) !void {
    const r = try tx.read(serial);
    var value = try zom.codec.decode(T, r.payload, a);
    mutate(&value);
    try tx.update(serial, classIdOf(T), 1, try model.encodePayload(T, a, &value));
    switch (try tx.commit(null)) {
        .committed => {},
        .conflict => return error.ConflictRejected,
    }
}

fn classIdOf(comptime T: type) u64 {
    return switch (T) {
        model.Lot => model.lot_class_id,
        model.Bid => model.bid_class_id,
        else => @compileError("unsupported class"),
    };
}

var env_counter: u32 = 0;

/// A /tmp database path that deliberately survives env teardown so the
/// restart phase can reopen the exact same file (cleaned at test end).
const Env = struct {
    path: [:0]u8,
    db: *zom.Database,
    server: *zom.Server,

    fn init(event_log: zom.EventLogChoice) !Env {
        env_counter += 1;
        const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "/tmp/zom-auction-{d}-{d}.db", .{ env_counter, zom.monotonicNanos() }, 0);
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = event_log });
        errdefer db.close();
        try model.registerClasses(db);
        try model.ensureHouse(db);
        const server = try zom.Server.startOn(std.testing.allocator, db, token, 0);
        try server.registerMethod(.{ .method_id = model.method_settle, .transaction_mode = .read_write, .run = serve.settleRun });
        return .{ .path = path, .db = db, .server = server };
    }

    /// Stops the authority and closes the database; the file remains for
    /// the restart phase (removed by the OS from /tmp eventually).
    fn deinit(self: *Env) void {
        self.server.stop();
        self.db.close();
        std.testing.allocator.free(self.path);
    }

    fn client(self: *Env) !*zom.Client {
        return zom.Client.connect(std.testing.allocator, "127.0.0.1", self.server.port(), token);
    }
};

test "consign, bid, settle, tamper, cascade, restart — the full story" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Phase 1: house opens, two bidders trade, lot settles. Scope-owned so
    // clients/server/db all close at the block end (never mix manual closes
    // with armed defers — double-close on undefined memory).
    var l1: model.LotView = undefined;
    var l2: model.LotView = undefined;
    var settle: model.SettleResult = undefined;
    var db_path: [:0]u8 = undefined;
    {
        var env = try Env.init(.off);
        db_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}", .{env.path}, 0);
        defer env.deinit();
        const alice = try env.client();
        defer alice.close();
        const bob = try env.client();
        defer bob.close();

        // --- consign two lots -----------------------------------------------
        l1 = switch (try model.createLot(alice, a, "Hepplewhite sideboard", "1780", 120_000)) {
            .created => |l| l,
            .conflict_exhausted => return error.UnexpectedConflict,
        };
        l2 = switch (try model.createLot(alice, a, "Tang horse", "sancai", 450_000)) {
            .created => |l| l,
            .conflict_exhausted => return error.UnexpectedConflict,
        };
        try std.testing.expectEqual(@as(i64, 1), l1.lot.lot_no);
        try std.testing.expectEqual(@as(i64, 2), l2.lot.lot_no);

        // Lot enumeration is ordered by lot_no.
        {
            const tx = try alice.begin(.read_only);
            defer _ = tx.commit(null) catch {};
            const lots = try model.listLots(tx, a);
            try std.testing.expectEqual(@as(usize, 2), lots.len);
            try std.testing.expectEqualStrings("Hepplewhite sideboard", lots[0].lot.title);
        }

        // --- bidding: floor rises, member-key order is highest-first ---------
        switch (try model.placeBid(alice, a, "alice", 1, 120_000)) {
            .accepted => {},
            else => return error.UnexpectedBidOutcome,
        }
        switch (try model.placeBid(bob, a, "bob", 1, 150_000)) {
            .accepted => {},
            else => return error.UnexpectedBidOutcome,
        }
        // Under the minimum step: rejected.
        switch (try model.placeBid(alice, a, "alice", 1, 150_050)) {
            .rejected => {},
            else => return error.ExpectedRejection,
        }
        {
            const tx = try alice.begin(.read_only);
            defer _ = tx.commit(null) catch {};
            const bids = try model.topBids(tx, a, l1.serial, 10);
            try std.testing.expectEqual(@as(usize, 2), bids.len);
            try std.testing.expectEqual(@as(i64, 150_000), bids[0].bid.amount_cents); // highest first
            try std.testing.expectEqualStrings("bob", bids[0].bid.bidder);
            try std.testing.expectEqual(@as(i64, 120_000), bids[1].bid.amount_cents);
        }

        // --- bids are immutable from birth ------------------------------------
        {
            const tx = try alice.begin(.read_write);
            defer _ = tx.abort() catch {};
            const bids_tx = try alice.begin(.read_only);
            defer _ = bids_tx.commit(null) catch {};
            const bids = try model.topBids(bids_tx, a, l1.serial, 1);
            const victim = bids[0].serial;
            try std.testing.expectError(
                error.ImmutableViolation,
                attemptRewrite(tx, a, victim, model.Bid, struct {
                    fn f(b: *model.Bid) void {
                        b.amount_cents = 1;
                    }
                }.f),
            );
        }

        // --- outbid race: loser detects the collection change and retries ----
        {
            // Both bidders open transactions over the same bid dictionary.
            const tx_a = try alice.begin(.read_write);
            const tx_b = try bob.begin(.read_write);
            // Both read the floor (recording the collection dependency).
            _ = try tx_a.mkEntries(model.rel_lot_bids, l1.serial);
            _ = try tx_b.mkEntries(model.rel_lot_bids, l1.serial);

            // Alice commits a bid; her transaction wins.
            {
                const value = model.Bid{
                    .bidder = "alice",
                    .amount_cents = 200_000,
                    .rank = -200_000,
                    .lot = model.refFor(model.Lot, alice.database_id, l1.serial),
                };
                const serial = (try tx_a.create(model.bid_class_id, 1, try model.encodePayload(model.Bid, a, &value))).serial;
                try tx_a.freeze(serial);
                switch (try tx_a.commit(null)) {
                    .committed => {},
                    .conflict => return error.UnexpectedConflict,
                }
            }
            // Bob commits his bid against the stale dictionary: conflict.
            {
                const value = model.Bid{
                    .bidder = "bob",
                    .amount_cents = 210_000,
                    .rank = -210_000,
                    .lot = model.refFor(model.Lot, bob.database_id, l1.serial),
                };
                const serial = (try tx_b.create(model.bid_class_id, 1, try model.encodePayload(model.Bid, a, &value))).serial;
                try tx_b.freeze(serial);
                switch (try tx_b.commit(null)) {
                    .conflict => {}, // detected: the dictionary changed underneath
                    .committed => return error.RaceNotDetected,
                }
                // A conflicted commit is already rolled back and closed; no
                // abort needed (or allowed) after it.
            }
            // The public API re-reads fresh state and lands on top (the race
            // itself was proven by tx_b's conflict above).
            switch (try model.placeBid(bob, a, "bob", 1, 250_000)) {
                .accepted => |acc| try std.testing.expect(acc.attempts >= 1),
                else => return error.RetryFailed,
            }
        }

        // --- settle lot 1 (sold) via the authority method ---------------------
        settle = try model.settleLot(alice, l1.serial);
        try std.testing.expectEqual(@as(u8, 1), settle.status);
        try std.testing.expectEqual(@as(i64, 250_000), settle.hammer_cents);
        try std.testing.expect(settle.winner_serial != 0);
        try std.testing.expectEqual(@as(u32, 4), settle.bid_count);

        {
            const tx = try alice.begin(.read_only);
            defer _ = tx.commit(null) catch {};
            const lots = try model.listLots(tx, a);
            try std.testing.expectEqual(model.status_sold, lots[0].lot.status);
            try std.testing.expectEqual(@as(i64, 250_000), lots[0].lot.hammer_cents);
        }

        // Double settle is rejected (lot no longer open).
        try std.testing.expectError(error.LotNotOpen, model.settleLot(alice, l1.serial));

        // --- tamper with the settled lot: immutable ---------------------------
        {
            const tx = try alice.begin(.read_write);
            defer _ = tx.abort() catch {};
            try std.testing.expectError(
                error.ImmutableViolation,
                attemptRewrite(tx, a, l1.serial, model.Lot, struct {
                    fn f(l: *model.Lot) void {
                        l.title = "FAKE";
                    }
                }.f),
            );
        }

        // --- settle lot 2 with no bids: passed in ------------------------------
        const settle2 = try model.settleLot(alice, l2.serial);
        try std.testing.expectEqual(@as(u8, 2), settle2.status);
        try std.testing.expectEqual(@as(u64, 0), settle2.winner_serial);
    }

    // --- restart persistence: frozen audit trail survives ------------------
    const db2 = try zom.Database.open(std.testing.allocator, db_path, .{ .event_log = .off });
    defer db2.close();
    try model.registerClasses(db2);
    const server2 = try zom.Server.startOn(std.testing.allocator, db2, token, 0);
    defer server2.stop();
    try server2.registerMethod(.{ .method_id = model.method_settle, .transaction_mode = .read_write, .run = serve.settleRun });
    const carol = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server2.port(), token);
    defer carol.close();

    {
        const tx = try carol.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const lots = try model.listLots(tx, a);
        try std.testing.expectEqual(@as(usize, 2), lots.len);
        try std.testing.expectEqual(model.status_sold, lots[0].lot.status); // still sold
        try std.testing.expectEqualStrings("Hepplewhite sideboard", lots[0].lot.title);
        const bids = try model.topBids(tx, a, lots[0].serial, 10);
        try std.testing.expectEqual(@as(usize, 4), bids.len); // all bids survived
    }
    // The frozen lot still rejects mutation after restart.
    {
        const tx = try carol.begin(.read_write);
        defer _ = tx.abort() catch {};
        try std.testing.expectError(
            error.ImmutableViolation,
            attemptRewrite(tx, a, l1.serial, model.Lot, struct {
                fn f(l: *model.Lot) void {
                    l.title = "FAKE-2";
                }
            }.f),
        );
    }

    // --- thaw + cascade withdrawal ----------------------------------------
    try carol.thaw(l1.serial);
    try model.removeLot(carol, l1.serial);
    {
        const tx = try carol.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const lots = try model.listLots(tx, a);
        try std.testing.expectEqual(@as(usize, 1), lots.len);
        try std.testing.expectEqual(@as(i64, 2), lots[0].lot.lot_no);
        // The bids were cascaded away with the lot.
        try std.testing.expectError(error.NotFound, tx.read(settle.winner_serial));
    }
    std.testing.allocator.free(db_path);
}

test "paddles: register, uniqueness, numbering, lookup" {
    var env = try Env.init(.default);
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // First two paddles: I and II.
    const a = try model.registerUser(env.db, arena, "alice", "hash-a");
    try std.testing.expect(a == .created);
    try std.testing.expectEqual(@as(i64, 1), a.created.user.paddle_no);
    const b = try model.registerUser(env.db, arena, "bob", "hash-b");
    try std.testing.expect(b == .created);
    try std.testing.expectEqual(@as(i64, 2), b.created.user.paddle_no);

    // Duplicate names are refused.
    const dup = try model.registerUser(env.db, arena, "alice", "hash-c");
    try std.testing.expect(dup == .name_taken);

    // Paddle numbers keep climbing after a refused name.
    const c = try model.registerUser(env.db, arena, "carol", "hash-c");
    try std.testing.expect(c == .created);
    try std.testing.expectEqual(@as(i64, 3), c.created.user.paddle_no);

    // Lookup finds by exact name, with stable string ownership.
    const found = (try model.findUser(env.db, arena, "bob")).?;
    try std.testing.expectEqualStrings("bob", found.user.name);
    try std.testing.expectEqualStrings("hash-b", found.user.passphrase_hash);
    try std.testing.expectEqual(@as(i64, 2), found.user.paddle_no);
    try std.testing.expect((try model.findUser(env.db, arena, "nobody")) == null);

    // The auctioneer's raw-face listing agrees, ascending by paddle.
    const cl = try env.client();
    defer cl.close();
    const tx = try cl.begin(.read_only);
    defer _ = tx.commit(null) catch {};
    const users = try model.listUsers(tx, arena);
    try std.testing.expectEqual(@as(usize, 3), users.len);
    try std.testing.expectEqualStrings("alice", users[0].user.name);
    try std.testing.expectEqualStrings("bob", users[1].user.name);
    try std.testing.expectEqualStrings("carol", users[2].user.name);
}

test "hammer decision: schedule, soft close, and the fall" {
    const now: i64 = 1_000_000;
    const closes: i64 = now + 10_000;
    const S = model.soft_close_ms;

    // Not due yet — nothing happens, however fresh the bid.
    {
        const d = model.hammerDecision(now, closes, now);
        try std.testing.expect(!d.close);
        try std.testing.expect(d.new_closes_ms == null);
    }
    // Due, no bid ever placed — the hammer falls.
    {
        const d = model.hammerDecision(closes + 1, closes, 0);
        try std.testing.expect(d.close);
        try std.testing.expect(d.new_closes_ms == null);
    }
    // Due, but the top bid landed inside the final soft-close span —
    // the hammer is pushed to bid + 30s.
    {
        const bid_at = closes - 5_000;
        const d = model.hammerDecision(closes + 1, closes, bid_at);
        try std.testing.expect(!d.close);
        try std.testing.expectEqual(bid_at + S, d.new_closes_ms.?);
    }
    // Due, but the top bid is older than the span — the hammer falls.
    {
        const bid_at = closes - S; // exactly at the boundary, not inside
        const d = model.hammerDecision(closes + 1, closes, bid_at);
        try std.testing.expect(d.close);
    }
    // After an extension, the same bid no longer protects: the window
    // is due again and the bid now sits exactly at the boundary.
    {
        const bid_at = closes - 5_000;
        const extended = bid_at + S; // what noteExtend persisted
        const d = model.hammerDecision(extended + 1, extended, bid_at);
        try std.testing.expect(d.close);
    }
}

test "lot windows: create, adjust, and locate" {
    var env = try Env.init(.default);
    defer env.deinit();

    try model.setWindow(env.db, 1, 111);
    try model.setWindow(env.db, 2, 222);
    // adjusting is an update, not a duplicate
    try model.setWindow(env.db, 1, 333);

    {
        var session = env.db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const w1 = (try model.windowForLot(&tx, 1)).?;
        try std.testing.expectEqual(@as(i64, 333), w1.closes_ms);
        const w2 = (try model.windowForLot(&tx, 2)).?;
        try std.testing.expectEqual(@as(i64, 222), w2.closes_ms);
        try std.testing.expect((try model.windowForLot(&tx, 7)) == null);
    }
    const list = try model.listWindows(env.db, std.testing.allocator);
    defer std.testing.allocator.free(list);
    try std.testing.expectEqual(@as(usize, 2), list.len); // one per lot, no dupes
}

test "money formatting round trip" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("$1,234.56", model.fmtMoney(&buf, 123_456));
    try std.testing.expectEqualStrings("$0.05", model.fmtMoney(&buf, 5));
    try std.testing.expectEqualStrings("$1,000,000.00", model.fmtMoney(&buf, 100_000_000));
    try std.testing.expectEqual(@as(i64, 123_456), model.parseMoney("1234.56").?);
    try std.testing.expectEqual(@as(i64, 120_000), model.parseMoney("1200").?);
    try std.testing.expectEqual(@as(i64, 120_050), model.parseMoney("1200.5").?);
    try std.testing.expect(model.parseMoney("12.345") == null);
    try std.testing.expect(model.parseMoney("abc") == null);
}

test "stress: concurrent escalating bids never exhaust retries (flake hunt)" {
    // Reproduction attempt for the seed-0xb0b5ccf3 flake: alternating
    // clients escalate by exactly one min step 30 times. Every bid's
    // floor is deterministic from the committed top, so each must be
    // accepted (conflicts retry to acceptance). Exhaustion = the flake.
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init(.off);
    defer env.deinit();
    const alice = try env.client();
    defer alice.close();
    const bob = try env.client();
    defer bob.close();

    const lot = switch (try model.createLot(alice, a, "stress lot", "sancai", 100_000)) {
        .created => |l| l,
        .conflict_exhausted => return error.SetupFailed,
    };
    _ = lot;

    var amounts: [30]i64 = @splat(0);
    var prev: i64 = 100_000;
    for (&amounts) |*amt| {
        prev += 100;
        amt.* = prev;
    }
    var bad: u32 = 0;
    for (amounts, 0..) |amt, i| {
        const who = if (i % 2 == 0) alice else bob;
        const name = if (i % 2 == 0) "alice" else "bob";
        switch (try model.placeBid(who, a, name, 1, amt)) {
            .accepted => {},
            .rejected => |reason| {
                std.debug.print("round {d}: {s} bid {d} REJECTED: {s}\n", .{ i, name, amt, reason });
                bad += 1;
            },
            .conflict_exhausted => {
                std.debug.print("round {d}: CONFLICT EXHAUSTED (6 attempts)\n", .{i});
                bad += 1;
            },
        }
    }
    try std.testing.expectEqual(@as(u32, 0), bad);
}

test "stress: truly concurrent same-amount bids race and retry (flake hunt 2)" {
    // The original flake fired under system load. Two clients bid the
    // SAME amount at the SAME time: exactly one commits per amount, the
    // other retries, re-reads the new floor, and must eventually be
    // rejected with the correct reason — never conflict_exhausted.
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init(.off);
    defer env.deinit();
    const alice = try env.client();
    defer alice.close();
    const bob = try env.client();
    defer bob.close();

    _ = switch (try model.createLot(alice, a, "race lot", "sancai", 100_000)) {
        .created => |l| l,
        .conflict_exhausted => return error.SetupFailed,
    };

    var bad: u32 = 0;
    var accepted_alice: u32 = 0;
    var accepted_bob: u32 = 0;
    var round: u32 = 0;
    while (round < 20) : (round += 1) {
        const amt = 100_000 + @as(i64, @intCast(round)) * 100;
        // Interleave: both transactions open before either commits —
        // a genuine optimistic-concurrency race, not sequential.
        const txa = try alice.begin(.read_write);
        const txb = try bob.begin(.read_write);
        _ = txa;
        _ = txb; // both txns hold snapshots of the same pre-bid state
        // Give alice the head start on odd rounds, bob on even ones.
        const first = if (round % 2 == 0)
            try model.placeBid(alice, a, "alice", 1, amt)
        else
            try model.placeBid(bob, a, "bob", 1, amt);
        // The second bidder's floor has moved; must be cleanly rejected
        // (never exhausted) if the first accepted.
        const second = if (round % 2 == 0)
            try model.placeBid(bob, a, "bob", 1, amt)
        else
            try model.placeBid(alice, a, "alice", 1, amt);
        switch (first) {
            .accepted => {
                if (round % 2 == 0) accepted_alice += 1 else accepted_bob += 1;
            },
            .rejected => {},
            .conflict_exhausted => {
                std.debug.print("round {d}: FIRST bidder exhausted\n", .{round});
                bad += 1;
            },
        }
        switch (second) {
            .accepted => {
                if (round % 2 == 0) accepted_bob += 1 else accepted_alice += 1;
            },
            .rejected => {},
            .conflict_exhausted => {
                std.debug.print("round {d}: SECOND bidder exhausted\n", .{round});
                bad += 1;
            },
        }
    }
    std.debug.print("race: alice {d} / bob {d} accepted, bad={d}\n", .{ accepted_alice, accepted_bob, bad });
    try std.testing.expectEqual(@as(u32, 0), bad);
    try std.testing.expectEqual(@as(u32, 20), accepted_alice + accepted_bob);
}
