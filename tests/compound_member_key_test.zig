//! Compound member keys + ref-typed key fields (S4.2,
//! docs/plans/s4-2-compound-member-keys.md).
//!
//! Covers: compound round-trip (put via edge, get by tuple, iter with
//! tuple keys, uniqueness), ref-keyed single fields (the owner-first
//! collapse shape), rekey (updating a key field re-indexes), mixed
//! component ordering, certifier agreement, and restart persistence.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

const Member = struct {
    pub const zom = .{
        .class_id = 33001,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .team = 2, .status = 3 },
        .relationships = .{
            .team = .{
                .id = 530,
                .cardinality = .one_to_many,
                .on_delete = .cascade,
                // Compound: (status, name) — declaration order is the key
                // order. Duplicates allowed.
                .member_key = .{ .fields = &.{ .status, .name }, .unique = false },
            },
        },
    };
    name: []const u8,
    status: []const u8 = "active",
    team: ?Ref(Member) = null,
};

/// The AnyList collapse shape: a relationship keyed by a DIFFERENT
/// non-optional ref field (one state per (content, member)).
const Stater = struct {
    pub const zom = .{
        .class_id = 33002,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .member = 2, .content = 3 },
        .relationships = .{
            .content = .{
                .id = 531,
                .cardinality = .one_to_many,
                .on_delete = .cascade,
                .member_key = .{ .field = .member, .unique = true },
            },
        },
    };
    name: []const u8,
    member: Ref(Member),
    content: ?Ref(Member) = null,
};

/// Conditional member key (S4.2): only CONFIRMED bookings hold a slot.
const Book = struct {
    pub const zom = .{
        .class_id = 33003,
        .layout_version = 1,
        .property_ids = .{ .slot = 1, .status = 2, .holder = 3 },
        .relationships = .{
            .holder = .{
                .id = 532,
                .cardinality = .one_to_many,
                .on_delete = .nullify,
                .member_key = .{ .field = .slot, .unique = true },
                .condition = .{ .field = .status, .equals = 1 },
            },
        },
    };
    slot: i64,
    status: i64 = 1,
    holder: ?Ref(Member) = null,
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

    fn open(self: *const TestDb) !*zom.Database {
        const db = try zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
        try db.registerClass(Member);
        try db.registerClass(Stater);
        try db.registerClass(Book);
        return db;
    }
};

test "T-37 compound member key: round-trip, tuples, ordering" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const lead = try tx.create(Member, .{ .name = "lead" });
    const m1 = try tx.create(Member, .{ .name = "ada", .status = "active", .team = lead });
    const m2 = try tx.create(Member, .{ .name = "bob", .status = "idle", .team = lead });
    const m3 = try tx.create(Member, .{ .name = "carol", .status = "active", .team = lead });
    // duplicate (active, ada) — allowed: not unique
    const m4 = try tx.create(Member, .{ .name = "ada", .status = "active", .team = lead });

    // mkGet by tuple in declaration order
    const got = (try tx.mkGet(lead, Member, .team, .{ "active", "ada" })).?;
    try std.testing.expectEqual(m1.oid.serial, got.oid.serial);

    // m4 is the second (active, ada) — first-by-serial wins the seek
    const again = (try tx.mkGet(lead, Member, .team, .{ "active", "ada" })).?;
    try std.testing.expectEqual(got.oid.serial, again.oid.serial);
    _ = m4;

    // mkIter yields tuple keys. Compound string components sort by the
    // LENGTH FRAME first, then content (deterministic total order; not
    // content order — documented in the S4.2 design): "idle" (4) before
    // "active" (6).
    var it = try tx.mkIter(lead, Member, .team);
    var keys: [4][2][]const u8 = undefined;
    var n: usize = 0;
    while (it.next()) |e| {
        keys[n] = e.key;
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualStrings("idle", keys[0][0]);
    try std.testing.expectEqualStrings("bob", keys[0][1]);
    try std.testing.expectEqualStrings("active", keys[1][0]);
    try std.testing.expectEqualStrings("ada", keys[1][1]);
    // (active, ada) tie — duplicate keys allowed, tie-break by member serial
    try std.testing.expectEqualStrings("active", keys[2][0]);
    try std.testing.expectEqualStrings("ada", keys[2][1]);
    try std.testing.expectEqualStrings("active", keys[3][0]);
    try std.testing.expectEqualStrings("carol", keys[3][1]);

    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }
    _ = m2;
    _ = m3;
}

test "T-37 ref-typed member key: one per (owner, member)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const content = try tx.create(Member, .{ .name = "doc" });
    const watcher = try tx.create(Member, .{ .name = "w" });
    const st = try tx.create(Stater, .{ .name = "s", .member = watcher, .content = content });

    const got = (try tx.mkGet(content, Stater, .content, watcher)).?;
    try std.testing.expectEqual(st.oid.serial, got.oid.serial);
    const other = try tx.create(Member, .{ .name = "x" });
    try std.testing.expect((try tx.mkGet(content, Stater, .content, other)) == null);

    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }
}

test "T-37 rekey: updating a key field re-indexes" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const lead = try tx.create(Member, .{ .name = "lead" });
        _ = try tx.create(Member, .{ .name = "ada", .status = "active", .team = lead });
        try tx.setRoot("lead", lead);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const lead = (try tx.getRoot(Member, "lead")).?;
        var it = try tx.mkIter(lead, Member, .team);
        const first = it.next().?.member;
        try tx.set(first, .status, "idle");
        // old key gone, new key present — read-your-writes
        try std.testing.expect((try tx.mkGet(lead, Member, .team, .{ "active", "ada" })) == null);
        try std.testing.expect((try tx.mkGet(lead, Member, .team, .{ "idle", "ada" })) != null);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }
    // Committed state agrees; certifier green.
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const lead = (try tx.getRoot(Member, "lead")).?;
        try std.testing.expect((try tx.mkGet(lead, Member, .team, .{ "idle", "ada" })) != null);
    }
    var report = try db.certify(std.testing.allocator);
    defer report.deinit();
    try std.testing.expect(report.ok());
}

test "T-37 restart persistence + certifier agreement" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var lead_serial: u64 = 0;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const lead = try tx.create(Member, .{ .name = "lead" });
        lead_serial = lead.oid.serial;
        const content = try tx.create(Member, .{ .name = "doc" });
        _ = try tx.create(Member, .{ .name = "ada", .status = "active", .team = lead });
        _ = try tx.create(Stater, .{ .name = "s", .member = lead, .content = content });
        try tx.setRoot("lead", lead);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const lead = Ref(Member).fromOid(.{ .database_id = db.db_id, .serial = lead_serial });
        try std.testing.expectEqual(@as(u64, 1), try tx.mkCount(lead, Member, .team));
        try std.testing.expect((try tx.mkGet(lead, Member, .team, .{ "active", "ada" })) != null);
        const doc = (try tx.mkGet(lead, Member, .team, .{ "idle", "nobody" })) == null; // sanity: no such key
        try std.testing.expect(doc);
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
}

test "T-37 conditional member key: restart must not resurrect released slots" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var holder_serial: u64 = 0;
    var book_serial: u64 = 0;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const holder = try tx.create(Member, .{ .name = "dr" });
        holder_serial = holder.oid.serial;
        const b = try tx.create(Book, .{ .slot = 900, .status = 1, .holder = holder });
        book_serial = b.oid.serial;
        try tx.setRoot("holder", holder);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
        // Cancel: the condition stops holding; the slot row drops.
        var tx2 = try session.begin(.read_write);
        defer tx2.deinit();
        try tx2.set(b, .status, 0);
        switch (try tx2.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
        // In-session: the slot is free, and a rebook of it commits.
        var tx3 = try session.begin(.read_write);
        defer tx3.deinit();
        const h = (try tx3.mkGet(holder, Book, .holder, @as(i64, 900))) == null; // free
        try std.testing.expect(h);
        _ = try tx3.create(Book, .{ .slot = 900, .status = 1, .holder = holder });
        switch (try tx3.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
        {
            var report = try db.certify(std.testing.allocator);
            defer report.deinit();
            try std.testing.expect(report.ok());
        }
    }
    {
        // REOPEN: rebuildMemberKeyIndexRel must honour the condition — a
        // cancelled booking's slot stays free and the certifier agrees.
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const holder = Ref(Member).fromOid(.{ .database_id = db.db_id, .serial = holder_serial });
        try std.testing.expect((try tx.mkGet(holder, Book, .holder, @as(i64, 900))) != null); // rebook holds
        // The cancelled object survives, but holds no slot.
        var it = try tx.allInstances(Book);
        var cancelled_found = false;
        while (it.next()) |e| {
            if (e.member.oid.serial == book_serial) {
                cancelled_found = true;
                try std.testing.expectEqual(@as(i64, 0), try tx.get(e.member, .status));
            }
        }
        try std.testing.expect(cancelled_found);
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        if (!report.ok()) {
            for (report.problems) |p| std.debug.print("cert problem: {s} serial={d} {s}\n", .{ @tagName(p.kind), p.serial, p.detail });
        }
        try std.testing.expect(report.ok());
    }
}

test "T-37 certifier direction 1: stale conditional row is a problem" {
    // The certifier's stored-row direction must evaluate the relationship
    // condition (AGENTS rule 7, both directions exact): a member_key_index
    // row for a booking whose committed status no longer satisfies the
    // condition is stale and must be REPORTED — not certified clean. This
    // is the divergence class the restart-rebuild path once produced;
    // here it is simulated directly on storage.
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    var holder_serial: u64 = 0;
    var book_serial: u64 = 0;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const holder = try tx.create(Member, .{ .name = "h" });
        holder_serial = holder.oid.serial;
        const b = try tx.create(Book, .{ .slot = 700, .status = 1, .holder = holder });
        book_serial = b.oid.serial;
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }
    // Cancel the booking: the index row legitimately drops.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const holder = Ref(Member).fromOid(.{ .database_id = db.db_id, .serial = holder_serial });
        const b = (try tx.mkGet(holder, Book, .holder, @as(i64, 700))).?;
        try tx.set(b, .status, 0);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }
    {
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
    // Inject the stale row a condition-blind write path would leave
    // behind (canonical i64 key bytes: sign-flipped big-endian).
    {
        var key_bytes: [8]u8 = undefined;
        const bits: u64 = @as(u64, @bitCast(@as(i64, 700))) ^ (@as(u64, 1) << 63);
        std.mem.writeInt(u64, &key_bytes, bits, .big);
        var ins = try db.writer.prepare(
            "INSERT OR REPLACE INTO member_key_index(relationship_id, owner_serial, key, member_serial) VALUES(532, ?, ?, ?);",
        );
        defer ins.finalize();
        try ins.bindInt(1, @intCast(holder_serial));
        try ins.bindBlob(2, &key_bytes);
        try ins.bindInt(3, @intCast(book_serial));
        _ = try ins.step();
    }
    {
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        var found = false;
        for (report.problems) |p| {
            if (p.kind == .member_key_index_mismatch and p.serial == book_serial) found = true;
        }
        if (!found) {
            for (report.problems) |p| std.debug.print("cert problem: {s} serial={d} {s}\n", .{ @tagName(p.kind), p.serial, p.detail });
        }
        try std.testing.expect(found);
    }
}
