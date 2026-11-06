//! Sequence in-place ops (S4.4): `seqSetAt` (replace, no shift) and
//! `seqSwap` (exchange two positions) — the dealer rebuild-shuffle
//! workaround becomes a fallback, not the pattern.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

const Card = struct {
    pub const zom = .{
        .class_id = 35001,
        .layout_version = 1,
        .property_ids = .{ .rank = 1 },
    };
    rank: i64,
};

const token = [16]u8{ 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11 };

fn card(tx: *zom.Transaction, rank: i64) !Ref(Card) {
    return tx.create(Card, .{ .rank = rank });
}

fn ranks(tx: *zom.Transaction, seq: zom.SeqRef(Card), alloc: std.mem.Allocator) ![]i64 {
    var out: std.ArrayListUnmanaged(i64) = .empty;
    var it = try tx.seqIter(seq);
    while (it.next()) |e| {
        try out.append(alloc, try tx.get(e.member, .rank));
    }
    return out.toOwnedSlice(alloc);
}

test "T-39 seqSetAt replaces without shifting" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    try db.registerClass(Card);
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const seq = try tx.createSeq(Card);
    for ([_]i64{ 1, 2, 3, 4, 5 }) |r| try tx.seqAppend(seq, try card(&tx, r));

    const joker = try card(&tx, 99);
    try tx.seqSetAt(seq, 2, joker); // replace the 3

    const got = try ranks(&tx, seq, std.testing.allocator);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(i64, &.{ 1, 2, 99, 4, 5 }, got);

    // Out-of-range positions are deterministic errors.
    try std.testing.expectError(error.NotFound, tx.seqSetAt(seq, 9, joker));

    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }
}

test "T-39 seqSwap exchanges positions, others untouched" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    try db.registerClass(Card);
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const seq = try tx.createSeq(Card);
    for ([_]i64{ 1, 2, 3, 4, 5 }) |r| try tx.seqAppend(seq, try card(&tx, r));

    try tx.seqSwap(seq, 1, 3); // 2 <-> 4

    const got = try ranks(&tx, seq, std.testing.allocator);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(i64, &.{ 1, 4, 3, 2, 5 }, got);
    try std.testing.expectEqual(@as(u64, 5), try tx.seqCount(seq));

    // Same-position swap is a no-op; missing positions error.
    try tx.seqSwap(seq, 0, 0);
    try std.testing.expectError(error.NotFound, tx.seqSwap(seq, 0, 42));

    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }

    // Committed state agrees after restart.
    {
        var tx2 = try session.begin(.read_only);
        defer tx2.deinit();
        const got2 = try ranks(&tx2, seq, std.testing.allocator);
        defer std.testing.allocator.free(got2);
        try std.testing.expectEqualSlices(i64, &.{ 1, 4, 3, 2, 5 }, got2);
    }
}

test "T-39 remote: setAt + swap over the wire (protocol v4)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    try db.registerClass(Card);
    const server = try zom.Server.start(std.testing.allocator, db, token);
    defer server.stop();
    const client = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), token);
    defer client.close();

    // Seed cards + a committed sequence server-side (no remote append op
    // exists; in-place ops are the S4.4 wire surface).
    var ranks_serials: [5]u64 = undefined;
    var seq_serial: u64 = 0;
    {
        var session = db.session();
        defer session.deinit();
        var seed = try session.begin(.read_write);
        defer seed.deinit();
        const sseq = try seed.createSeq(Card);
        seq_serial = sseq.oid.serial;
        for ([_]i64{ 1, 2, 3, 4, 5 }, 0..) |r, i| {
            const c = try card(&seed, r);
            ranks_serials[i] = c.oid.serial;
            try seed.seqAppend(sseq, c);
        }
        switch (try seed.commit()) {
            .committed => {},
            .conflict => return error.TestUnexpectedConflict,
        }
    }

    const tx = try client.begin(.read_write);
    defer tx.abort() catch {};
    // Set position 2 to the rank-5 card.
    try tx.seqSetAt(seq_serial, 2, ranks_serials[4]);
    // Swap positions 0 and 1.
    try tx.seqSwap(seq_serial, 0, 1);
    switch (try tx.commit(null)) {
        .committed => {},
        .conflict => return error.TestUnexpectedConflict,
    }

    // Verify committed order server-side: [2, 1, 5, 4, 5].
    {
        var session = db.session();
        defer session.deinit();
        var rtx = try session.begin(.read_only);
        defer rtx.deinit();
        const sref = zom.SeqRef(Card).fromOid(.{ .database_id = db.db_id, .serial = seq_serial });
        var it = try rtx.seqIter(sref);
        var serials: [5]u64 = undefined;
        var n: usize = 0;
        while (it.next()) |e| {
            serials[n] = e.member.oid.serial;
            n += 1;
        }
        try std.testing.expectEqual(@as(usize, 5), n);
        try std.testing.expectEqual(ranks_serials[1], serials[0]);
        try std.testing.expectEqual(ranks_serials[0], serials[1]);
        try std.testing.expectEqual(ranks_serials[4], serials[2]);
    }
}
