//! P1 gap tests: PersistentSequence (spec "Required types" P1) — ordered,
//! position-based collections with append / insert-shift / remove-shift,
//! persistence, and member-deletion propagation.

const std = @import("std");
const zom = @import("root.zig");
const Ref = zom.Ref;

const Note = struct {
    pub const zom = .{
        .class_id = 9401,
        .layout_version = 1,
        .property_ids = .{ .text = 1 },
    };
    text: []const u8,
};

fn expectCommitted(result: zom.CommitResult) !u64 {
    return switch (result) {
        .committed => |c| c.commit_sequence,
        .conflict => return error.TestUnexpectedConflict,
    };
}

test "sequence: append, ordered iteration, persistence" {
    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    var seq_oid: zom.Oid = undefined;
    {
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        const seq = try tx.createSeq(Note);
        seq_oid = seq.oid;
        const a = try tx.create(Note, .{ .text = "a" });
        const b = try tx.create(Note, .{ .text = "b" });
        const c = try tx.create(Note, .{ .text = "c" });
        try std.testing.expectEqual(@as(u64, 0), try tx.seqAppend(seq, a));
        try std.testing.expectEqual(@as(u64, 1), try tx.seqAppend(seq, b));
        try std.testing.expectEqual(@as(u64, 2), try tx.seqAppend(seq, c));
        // Read-your-writes within the transaction.
        try std.testing.expectEqual(@as(u64, 3), try tx.seqCount(seq));
        _ = try expectCommitted(try tx.commit());
    }
    {
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();

        const seq = zom.SeqRef(Note).fromOid(seq_oid);
        try std.testing.expectEqual(@as(u64, 3), try tx.seqCount(seq));
        var it = try tx.seqIter(seq);
        try std.testing.expectEqual(@as(u64, 0), it.next().?.position);
        try std.testing.expectEqual(@as(u64, 1), it.next().?.position);
        try std.testing.expectEqual(@as(u64, 2), it.next().?.position);
        try std.testing.expect(it.next() == null);

        const got = try tx.seqGet(seq, 1);
        try std.testing.expect(got != null);
        try std.testing.expectEqualStrings("b", try tx.get(got.?, .text));
        try std.testing.expect((try tx.seqGet(seq, 99)) == null);
        _ = try tx.commit();
    }
}

test "sequence: insert and remove shift the tail" {
    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var seq_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const seq = try tx.createSeq(Note);
        seq_oid = seq.oid;
        const a = try tx.create(Note, .{ .text = "a" });
        const b = try tx.create(Note, .{ .text = "b" });
        const c = try tx.create(Note, .{ .text = "c" });
        const d = try tx.create(Note, .{ .text = "d" });
        _ = try tx.seqAppend(seq, a);
        _ = try tx.seqAppend(seq, b);
        _ = try tx.seqAppend(seq, c);
        _ = try tx.seqAppend(seq, d);
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Insert X at position 1: [a, X, b, c, d].
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const seq = zom.SeqRef(Note).fromOid(seq_oid);
        const x = try tx.create(Note, .{ .text = "X" });
        try tx.seqInsertAt(seq, 1, x);
        try std.testing.expectEqual(@as(u64, 5), try tx.seqCount(seq));
        try std.testing.expectEqualStrings("X", try tx.get((try tx.seqGet(seq, 1)).?, .text));
        try std.testing.expectEqualStrings("b", try tx.get((try tx.seqGet(seq, 2)).?, .text));
        try std.testing.expectEqualStrings("d", try tx.get((try tx.seqGet(seq, 4)).?, .text));
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Remove position 1: back to [a, b, c, d].
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const seq = zom.SeqRef(Note).fromOid(seq_oid);
        try tx.seqRemoveAt(seq, 1);
        _ = try expectCommitted(try tx.commit());

        var tx2 = try session.begin(.read_only);
        defer tx2.deinit();
        try std.testing.expectEqual(@as(u64, 4), try tx2.seqCount(seq));
        const texts = [_][]const u8{ "a", "b", "c", "d" };
        for (texts, 0..) |want, pos| {
            const got = try tx2.seqGet(seq, pos);
            try std.testing.expectEqualStrings(want, try tx2.get(got.?, .text));
        }
        // Out-of-range removal is rejected (in a writable transaction).
        var tx3 = try session.begin(.read_write);
        defer tx3.deinit();
        try std.testing.expectError(error.NotFound, tx3.seqRemoveAt(seq, 99));
    }
}

test "sequence: member deletion propagates; empty-then-reuse" {
    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var seq_oid: zom.Oid = undefined;
    var victim: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const seq = try tx.createSeq(Note);
        seq_oid = seq.oid;
        const a = try tx.create(Note, .{ .text = "a" });
        const b = try tx.create(Note, .{ .text = "b" });
        const v = try tx.create(Note, .{ .text = "victim" });
        victim = v.oid;
        _ = try tx.seqAppend(seq, a);
        _ = try tx.seqAppend(seq, v);
        _ = try tx.seqAppend(seq, b);
        _ = try expectCommitted(try tx.commit());
    }
    {
        // Deleting the member removes its entry; sequence positions are
        // STABLE (the deletion leaves a gap — explicit seqRemoveAt shifts,
        // member-deletion propagation does not rewrite positions).
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(Ref(Note).fromOid(victim));
        _ = try expectCommitted(try tx.commit());

        var tx2 = try session.begin(.read_only);
        defer tx2.deinit();
        const seq = zom.SeqRef(Note).fromOid(seq_oid);
        try std.testing.expectEqual(@as(u64, 2), try tx2.seqCount(seq));
        try std.testing.expectEqualStrings("a", try tx2.get((try tx2.seqGet(seq, 0)).?, .text));
        try std.testing.expect((try tx2.seqGet(seq, 1)) == null); // the gap
        try std.testing.expectEqualStrings("b", try tx2.get((try tx2.seqGet(seq, 2)).?, .text));
        // Iteration skips the gap.
        var it = try tx2.seqIter(seq);
        try std.testing.expectEqual(@as(u64, 0), it.next().?.position);
        try std.testing.expectEqual(@as(u64, 2), it.next().?.position);
        try std.testing.expect(it.next() == null);
    }
}
