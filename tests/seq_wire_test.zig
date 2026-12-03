//! Protocol v12: `seq_append` + `seq_entries` — typed sequences become
//! fully drivable over the wire. Until now only the S4.4 in-place ops
//! (set_at/swap, v4) crossed; a remote client could not GROW a sequence
//! or READ its position order at all.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

const Card = struct {
    pub const zom = .{
        .class_id = 35101,
        .layout_version = 1,
        .property_ids = .{ .rank = 1 },
    };
    rank: i64,
};

const token = [16]u8{ 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12 };

fn startServer(db: *zom.Database) !*zom.Server {
    const s = try zom.Server.start(std.testing.allocator, db, token);
    errdefer s.stop();
    return s;
}

test "v12 seq_append/seq_entries: append, read-your-writes, durable order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/v12.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    try db.registerClass(Card);

    // Seed three cards server-side; the sequence starts EMPTY (the wire
    // client grows it — the capability v12 adds).
    var card_serials: [3]u64 = undefined;
    var seq_serial: u64 = 0;
    {
        var session = db.session();
        defer session.deinit();
        var seed = try session.begin(.read_write);
        defer seed.deinit();
        for ([_]i64{ 1, 2, 3 }, 0..) |r, i| {
            const c = try seed.create(Card, .{ .rank = r });
            card_serials[i] = c.oid.serial;
        }
        const sseq = try seed.createSeq(Card);
        seq_serial = sseq.oid.serial;
        switch (try seed.commit()) {
            .committed => {},
            .conflict => return error.TestUnexpectedConflict,
        }
    }

    const server = try startServer(db);
    defer server.stop();

    const client = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), token);
    defer client.close();

    // 1. Grow the sequence over the wire: appends in ONE remote txn,
    //    read-your-writes mid-transaction (seqEntries sees them before
    //    commit).
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    {
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};
        try tx.seqAppend(seq_serial, card_serials[0]);
        try tx.seqAppend(seq_serial, card_serials[1]);
        const mid = try tx.seqEntries(seq_serial);
        try std.testing.expectEqual(@as(usize, 2), mid.len);
        try std.testing.expectEqual(card_serials[0], mid[0]);
        try std.testing.expectEqual(card_serials[1], mid[1]);
        try tx.seqAppend(seq_serial, card_serials[2]);
        switch (try tx.commit(null)) {
            .committed => {},
            .conflict => return error.TestUnexpectedConflict,
        }
    }

    // 2. Durable order, verified server-side through the typed face:
    //    positions 0,1,2 in append order.
    {
        var session = db.session();
        defer session.deinit();
        var rtx = try session.begin(.read_only);
        defer rtx.deinit();
        const sref = zom.SeqRef(Card).fromOid(.{ .database_id = db.db_id, .serial = seq_serial });
        try std.testing.expectEqual(@as(u64, 3), try rtx.seqCount(sref));
        var it = try rtx.seqIter(sref);
        var n: usize = 0;
        while (it.next()) |e| {
            try std.testing.expectEqual(card_serials[n], e.member.oid.serial);
            n += 1;
        }
        try std.testing.expectEqual(@as(usize, 3), n);
    }

    // 3. A fresh remote txn reads the committed order (seq_entries is
    //    the wire face of seqMembersRaw) and can keep appending on top.
    {
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};
        const entries = try tx.seqEntries(seq_serial);
        try std.testing.expectEqual(@as(usize, 3), entries.len);
        try std.testing.expectEqual(card_serials[2], entries[2]);
        try tx.seqAppend(seq_serial, card_serials[0]);
        switch (try tx.commit(null)) {
            .committed => {},
            .conflict => return error.TestUnexpectedConflict,
        }
    }
    {
        var session = db.session();
        defer session.deinit();
        var rtx = try session.begin(.read_only);
        defer rtx.deinit();
        const sref = zom.SeqRef(Card).fromOid(.{ .database_id = db.db_id, .serial = seq_serial });
        try std.testing.expectEqual(@as(u64, 4), try rtx.seqCount(sref));
    }
}

test "v12 seq_append: unknown member is a wire error; absent sequence position errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/v12b.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    try db.registerClass(Card);

    var seq_serial: u64 = 0;
    {
        var session = db.session();
        defer session.deinit();
        var seed = try session.begin(.read_write);
        defer seed.deinit();
        const sseq = try seed.createSeq(Card);
        seq_serial = sseq.oid.serial;
        switch (try seed.commit()) {
            .committed => {},
            .conflict => return error.TestUnexpectedConflict,
        }
    }

    const server = try startServer(db);
    defer server.stop();

    const client = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), token);
    defer client.close();

    // Appending a member that does not exist: seqAppendRaw resolves the
    // member inside the snapshot — NotFound, not a silent stage.
    {
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};
        try std.testing.expectError(error.NotFound, tx.seqAppend(seq_serial, 0xDEADBEEF));
    }

    // Reading an unknown SEQUENCE serial is NotFound too.
    {
        const tx = try client.begin(.read_only);
        defer tx.abort() catch {};
        try std.testing.expectError(error.NotFound, tx.seqEntries(0xDEADBEEF));
    }

    // Read-only transactions cannot append (the same WriteToReadOnly
    // the embedded face raises, mapped to the stable wire category).
    {
        const tx = try client.begin(.read_only);
        defer tx.abort() catch {};
        try std.testing.expectError(error.WriteToReadOnly, tx.seqAppend(seq_serial, 0));
    }
}
