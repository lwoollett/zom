//! P0 completion tests: resource limits (spec "Resource controls"),
//! T-22 outcome collection with durable rejection watermarks, fault
//! injection at the commit boundaries (spec "Crash testing"), and the
//! generative reference-model tester (spec "Generative testing").

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

const Customer = struct {
    pub const zom = .{
        .class_id = 5001,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const TestDb = struct {
    path: [:0]u8,
    tmp: std.testing.TmpDir,

    fn init() !TestDb {
        const tmp = std.testing.tmpDir(.{});
        const path = try std.fmt.allocPrintSentinel(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/t.db",
            .{tmp.sub_path},
            0,
        );
        return .{ .path = path, .tmp = tmp };
    }

    fn deinit(self: *TestDb) void {
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn open(self: *TestDb) !*zom.Database {
        return zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
    }

    fn openLimited(self: *TestDb, limits: zom.Limits) !*zom.Database {
        return zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off, .limits = limits });
    }
};

fn expectCommitted(result: zom.CommitResult) !u64 {
    return switch (result) {
        .committed => |info| info.commit_sequence,
        .conflict => |c| blk: {
            std.debug.print("unexpected conflict: {any}\n", .{c});
            break :blk error.TestUnexpectedConflict;
        },
    };
}

// ---------------------------------------------------------------------------
// Resource limits
// ---------------------------------------------------------------------------

test "limits: staged object count is enforced" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.openLimited(.{ .max_staged_objects = 3 });
    defer db.close();
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    _ = try tx.create(Customer, .{ .name = "1", .credit_limit = 1 });
    _ = try tx.create(Customer, .{ .name = "2", .credit_limit = 2 });
    _ = try tx.create(Customer, .{ .name = "3", .credit_limit = 3 });
    try std.testing.expectError(
        error.ResourceLimitExceeded,
        tx.create(Customer, .{ .name = "4", .credit_limit = 4 }),
    );
    // The failed staging left no partial state; committing what exists works.
    _ = try expectCommitted(try tx.commit());
}

test "limits: read count is enforced" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.openLimited(.{ .max_reads = 2 });
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var ids: [3]zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        for (0..3) |i| {
            const c = try tx.create(Customer, .{ .name = "x", .credit_limit = @intCast(i) });
            ids[i] = c.oid;
        }
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        _ = try tx.readEdition(Ref(Customer).fromOid(ids[0]));
        _ = try tx.readEdition(Ref(Customer).fromOid(ids[1]));
        try std.testing.expectError(
            error.ResourceLimitExceeded,
            tx.readEdition(Ref(Customer).fromOid(ids[2])),
        );
    }
}

test "limits: iterator count and duration are enforced" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    // 100ms is generous for begin→createSet→commit even on a loaded
    // machine (the old 1ms budget made this test racy under full-suite
    // parallelism), while the expiry block below backdates by a full
    // second — still deterministically expired.
    const db = try tdb.openLimited(.{ .max_iterators = 1, .max_duration_ms = 100 });
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var set_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const set = try tx.createSet(Customer);
        set_oid = set.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const set = zom.SetRef(Customer).fromOid(set_oid);
        _ = try tx.setIter(set); // the one allowed iterator
        try std.testing.expectError(error.ResourceLimitExceeded, tx.setIter(set));
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        // Deterministic expiry: age the transaction beyond its limit.
        tx.begin_ms = zom.wallClockMillis() - 1000;
        _ = try tx.create(Customer, .{ .name = "old", .credit_limit = 0 });
        try std.testing.expectError(error.TransactionExpired, tx.commit());
    }
}

// ---------------------------------------------------------------------------
// T-22: outcome collection and rejection watermarks
// ---------------------------------------------------------------------------

test "T-22 collected request is rejected and never re-executed" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const client_id: [16]u8 = @splat(0xD2);
    const request_id: [16]u8 = @splat(0x22);
    const key = zom.RequestKey{ .client_id = client_id, .request_id = request_id, .request_seq = 5 };

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var first_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(key);
        const c = try tx.create(Customer, .{ .name = "First", .credit_limit = 1 });
        first_oid = c.oid;
        _ = try expectCommitted(try tx.commit());
    }
    try std.testing.expect((try db.lookupOutcome(client_id, request_id)) != null);

    // Collect detailed outcome records up to request_seq 5; the durable
    // watermark must remain.
    try db.collectOutcomes(client_id, 5);
    try std.testing.expect((try db.lookupOutcome(client_id, request_id)) == null);

    // Same request retried after collection: rejected, never re-executed.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(key);
        _ = try tx.create(Customer, .{ .name = "Replay", .credit_limit = 2 });
        try std.testing.expectError(error.RequestExpired, tx.commit());
    }
    // An older request is rejected outright.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(.{ .client_id = client_id, .request_id = @splat(0xAA), .request_seq = 3 });
        _ = try tx.create(Customer, .{ .name = "Older", .credit_limit = 3 });
        try std.testing.expectError(error.RequestExpired, tx.commit());
    }
    // A newer request executes normally.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(.{ .client_id = client_id, .request_id = @splat(0xBB), .request_seq = 6 });
        _ = try tx.create(Customer, .{ .name = "Newer", .credit_limit = 4 });
        _ = try expectCommitted(try tx.commit());
    }

    // Durable state: only the first and the newer object exist.
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqualStrings("First", try tx.get(Ref(Customer).fromOid(first_oid), .name));
        try std.testing.expectError(
            error.NotFound,
            tx.get(Ref(Customer).fromOid(.{ .database_id = db.db_id, .serial = db.peekNextSerial() - 2 }), .name),
        );
    }
}

test "T-22 watermarks survive restart" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const client_id: [16]u8 = @splat(0xD3);
    const request_id: [16]u8 = @splat(0x23);
    const key = zom.RequestKey{ .client_id = client_id, .request_id = request_id, .request_seq = 5 };

    // Prepare: commit with the key, then collect the outcome.
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(key);
        _ = try tx.create(Customer, .{ .name = "First", .credit_limit = 1 });
        _ = try expectCommitted(try tx.commit());
        try db.collectOutcomes(client_id, 5);
    }

    // Reopen the authority: the durable watermark still rejects the
    // collected request; it is never re-executed.
    {
        const db2 = try zom.Database.open(std.testing.allocator, tdb.path, .{ .event_log = .off });
        defer db2.close();
        var session2 = db2.session();
        defer session2.deinit();
        var tx = try session2.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(key);
        _ = try tx.create(Customer, .{ .name = "AfterRestart", .credit_limit = 5 });
        try std.testing.expectError(error.RequestExpired, tx.commit());
    }
}

// ---------------------------------------------------------------------------
// Fault injection (spec "Crash testing": clean aborts and unknown outcomes)
// ---------------------------------------------------------------------------

test "fault before_apply: clean abort, durable state unchanged" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    db.fault_point = .before_apply;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.create(Customer, .{ .name = "Lost", .credit_limit = 1 });
        try std.testing.expectError(error.InjectedFault, tx.commit());
    }
    db.fault_point = .none;
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expect((try tx.getRoot(Customer, "r")) == null);
    }
    {
        // A fresh transaction succeeds; nothing leaked from the failed one.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "Kept", .credit_limit = 2 });
        _ = c;
        _ = try expectCommitted(try tx.commit());
    }
}

test "fault during_apply: no partial durable state (T-26)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var oids: [3]zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        for (0..3) |i| {
            const c = try tx.create(Customer, .{ .name = "x", .credit_limit = @intCast(i) });
            oids[i] = c.oid;
        }
        _ = try expectCommitted(try tx.commit());
    }

    // Fail after the first mutation of a three-object update is applied;
    // the rollback must discard ALL of it, including that first write.
    db.fault_point = .during_apply;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        for (oids) |oid| {
            try tx.set(Ref(Customer).fromOid(oid), .credit_limit, @as(i64, 99));
        }
        try std.testing.expectError(error.InjectedFault, tx.commit());
    }
    db.fault_point = .none;
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        for (oids, 0..) |oid, i| {
            try std.testing.expectEqual(@as(i64, @intCast(i)), try tx.get(Ref(Customer).fromOid(oid), .credit_limit));
        }
    }
}

test "fault before_backend_commit: durable state unchanged" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    db.fault_point = .before_backend_commit;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.create(Customer, .{ .name = "NotCommitted", .credit_limit = 1 });
        try std.testing.expectError(error.InjectedFault, tx.commit());
    }
    db.fault_point = .none;
    try std.testing.expectEqual(@as(u64, 0), db.commit_seq);
}

test "fault after_backend_commit: outcome unknown, lookup resolves (T-20 style)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const client_id: [16]u8 = @splat(0xF2);
    const request_id: [16]u8 = @splat(0x20);
    var committed_seq: u64 = 0;

    const db = try tdb.open();
    defer db.close();
    var session = db.session();
    defer session.deinit();

    db.fault_point = .after_backend_commit;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setRequestKey(.{ .client_id = client_id, .request_id = request_id, .request_seq = 1 });
        _ = try tx.create(Customer, .{ .name = "DurableButUnseen", .credit_limit = 1 });
        const result = tx.commit();
        // The commit IS durable; the response was lost (INV-13).
        try std.testing.expectError(error.OutcomeUnknown, result);
    }
    db.fault_point = .none;
    committed_seq = db.commit_seq;
    try std.testing.expect(committed_seq > 0);

    // The application resolves the unknown outcome via the durable record.
    const rec = try db.lookupOutcome(client_id, request_id);
    try std.testing.expect(rec != null);
    try std.testing.expectEqual(committed_seq, rec.?.commit_sequence);
}

test "limits: every materializing cursor face charges the one budget" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    const db = try tdb.openLimited(.{ .max_iterators = 2 });
    defer db.close();
    var session = db.session();
    defer session.deinit();

    var seq_oid: zom.Oid = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const c = try tx.create(Customer, .{ .name = "own", .credit_limit = 0 });
        const seq = try tx.createSeq(Customer);
        try tx.seqAppend(seq, c);
        seq_oid = seq.oid;
        _ = try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const seq = zom.SeqRef(Customer).fromOid(seq_oid);
        _ = try tx.seqIter(seq); // typed face: cursor 1
        const raw = try tx.seqMembersRaw(seq_oid.serial, std.testing.allocator); // Raw face: cursor 2
        defer std.testing.allocator.free(raw);
        // The budget is SHARED across faces: any third materializing
        // scan is over it, typed or raw.
        try std.testing.expectError(error.ResourceLimitExceeded, tx.seqIter(seq));
        try std.testing.expectError(error.ResourceLimitExceeded, tx.allInstances(Customer));
        try std.testing.expectError(
            error.ResourceLimitExceeded,
            tx.setMembersRaw(seq_oid.serial, std.testing.allocator), // wrong kind; the charge comes first
        );
    }

    // A fresh transaction starts with a fresh budget.
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const seq = zom.SeqRef(Customer).fromOid(seq_oid);
        _ = try tx.seqIter(seq);
        const raw = try tx.seqMembersRaw(seq_oid.serial, std.testing.allocator);
        defer std.testing.allocator.free(raw);
        _ = try expectCommitted(try tx.commit());
    }
}
