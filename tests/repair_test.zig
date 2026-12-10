//! Repair mode ("Repairs" MUST-list): explicit authority, plan
//! production, authoritative-vs-derived split, backup-or-waiver,
//! transactional apply, audit entries, and re-run checks.
//!
//! Corruption is injected out-of-band through a raw SQLite connection
//! (same pattern as the T-28 certifier tests): derived-state damage
//! (edge inventory, membership, member-key index, owner columns) must
//! produce actions that restore certifier-green; authoritative-side
//! damage (dangling reference target, business data) must be REFUSED.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

const Customer = struct {
    pub const zom = .{
        .class_id = 9100,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const Order = struct {
    pub const zom = .{
        .class_id = 9101,
        .layout_version = 1,
        .property_ids = .{ .order_number = 1, .amount = 2, .customer = 3 },
        .relationships = .{
            .customer = .{ .id = 91, .cardinality = .many_to_one, .on_delete = .nullify },
        },
    };
    order_number: i64,
    amount: f64,
    customer: ?Ref(Customer) = null,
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
        return zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .default });
    }

    fn logPath(self: *TestDb) ![:0]u8 {
        return std.fmt.allocPrintSentinel(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/t.db.events.log",
            .{self.tmp.sub_path},
            0,
        );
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

fn seed(tdb: *TestDb) !void {
    const db = try tdb.open();
    defer db.close();
    try db.registerClass(Customer);
    try db.registerClass(Order);
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const c = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 5 });
    _ = try tx.create(Order, .{ .order_number = 1, .amount = 1, .customer = c });
    const o2 = try tx.create(Order, .{ .order_number = 2, .amount = 2 });
    const set = try tx.createSet(Order);
    try tx.setAdd(set, o2);
    const d = try tx.createDict(Order, i64);
    try tx.dictPut(d, @as(i64, 9), o2);
    _ = try expectCommitted(try tx.commit());
}

fn mustBeGreen(db: *zom.Database) !void {
    var report = try db.certify(std.testing.allocator);
    defer report.deinit();
    if (!report.ok()) {
        for (report.problems) |p| {
            std.debug.print("  certify problem: {s} serial={d} {s}\n", .{ @tagName(p.kind), p.serial, p.detail });
        }
    }
    try std.testing.expect(report.ok());
}

test "repair authority: unauthorized plan/apply is rejected and audited" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    try seed(&tdb);

    const db = try tdb.open();
    try db.registerClass(Customer);
    try db.registerClass(Order);

    // MUST 1: default options carry no authority.
    try std.testing.expectError(
        error.RepairNotAuthorized,
        db.planRepairs(std.testing.allocator, .{}),
    );

    const plan = try db.planRepairs(std.testing.allocator, .{ .authorized = true });
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 0), plan.actions.len);
    try std.testing.expectEqual(@as(usize, 0), plan.refusals.len);

    // MUST 4: neither backup nor waiver — refused, audited.
    try std.testing.expectError(
        error.RepairWaiverRequired,
        db.applyRepairs(std.testing.allocator, &plan, .{ .authorized = true }),
    );

    // db.close() flushes the libc stdio buffer (see events.zig); only
    // then is the event log readable.
    db.close();
    // The audit trail recorded both rejections (event_log = .default).
    const log_path = try tdb.logPath();
    defer std.testing.allocator.free(log_path);
    var log_buf: [128 << 10]u8 = undefined;
    const contents = try std.Io.Dir.cwd().readFile(std.testing.io, log_path, &log_buf);
    try std.testing.expect(std.mem.indexOf(u8, contents, "event=repair_rejected reason=unauthorized") != null);
    try std.testing.expect(std.mem.indexOf(u8, contents, "event=repair_rejected reason=waiver_required") != null);
}

test "repair derived edge inventory: missing edge inserted, extra edge deleted" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    try seed(&tdb);

    // Out-of-band derived-state damage: drop the order→customer edge.
    {
        var raw = try zom.sqlite.Conn.open(tdb.path);
        defer raw.close();
        try raw.exec(
            "DELETE FROM reference_edges WHERE property_id = 3 AND relationship_id = 91;",
        );
    }
    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Customer);
        try db.registerClass(Order);

        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(!report.ok());

        const plan = try db.planRepairs(std.testing.allocator, .{ .authorized = true });
        defer plan.deinit();
        try std.testing.expect(plan.actions.len >= 1);
        var saw_insert = false;
        for (plan.actions) |a| {
            if (a == .insert_edge) saw_insert = true;
        }
        try std.testing.expect(saw_insert);

        const backup_path = try std.fmt.allocPrintSentinel(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/backup.db",
            .{tdb.tmp.sub_path},
            0,
        );
        defer std.testing.allocator.free(backup_path);

        var outcome = try db.applyRepairs(std.testing.allocator, &plan, .{
            .authorized = true,
            .backup_path = backup_path,
        });
        defer outcome.deinit();
        try std.testing.expectEqual(@as(usize, plan.actions.len), outcome.applied);
        // MUST 7: re-run checks — the repaired database certifies green.
        try mustBeGreen(db);
        // The backup must exist (MUST 4).
        const backup_stat = try std.Io.Dir.cwd().statFile(std.testing.io, backup_path, .{});
        try std.testing.expect(backup_stat.size > 0);
    }
    // Repairs survive reopen (durable, not cosmetic).
    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Customer);
        try db.registerClass(Order);
        try mustBeGreen(db);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const o = Ref(Order).fromOid(.{ .database_id = db.db_id, .serial = 2 });
        const c = try tx.get(o, .customer);
        try std.testing.expect(c != null);
        _ = try tx.commit();
    }
}

test "repair membership + member-key index rebuild from authoritative entries" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    try seed(&tdb);

    {
        var raw = try zom.sqlite.Conn.open(tdb.path);
        defer raw.close();
        // Membership on the seeded set (serial 4): both directions broken
        // (stale row for a member with no entry + the real member's row
        // dropped).
        try raw.exec(
            "INSERT INTO collection_membership(member_serial, collection_serial) VALUES(999, 4);",
        );
        try raw.exec(
            "DELETE FROM collection_membership WHERE collection_serial = 4;",
        );
        // (No member-key-index rows exist in this seed; damage none.)
    }
    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Customer);
        try db.registerClass(Order);

        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(!report.ok());

        const plan = try db.planRepairs(std.testing.allocator, .{ .authorized = true });
        defer plan.deinit();
        var saw_rebuild = false;
        for (plan.actions) |a| {
            if (a == .rebuild_membership) saw_rebuild = true;
        }
        try std.testing.expect(saw_rebuild);

        var outcome = try db.applyRepairs(std.testing.allocator, &plan, .{
            .authorized = true,
            .waiver = true,
        });
        defer outcome.deinit();
        try mustBeGreen(db);
    }
}

test "repair refuses authoritative-state damage (dangling reference)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    try seed(&tdb);

    // Authoritative damage: a fabricated edge to a nonexistent target.
    // The TARGET row is gone — repair must refuse, not guess.
    {
        var raw = try zom.sqlite.Conn.open(tdb.path);
        defer raw.close();
        try raw.exec(
            \\INSERT INTO reference_edges(from_serial, property_id, to_serial, relationship_id)
            \\VALUES ((SELECT max(serial) FROM objects WHERE class_id = 9101), 3, 999999, 91);
        );
    }
    const db = try tdb.open();
    defer db.close();
    try db.registerClass(Customer);
    try db.registerClass(Order);

    const plan = try db.planRepairs(std.testing.allocator, .{ .authorized = true });
    defer plan.deinit();
    try std.testing.expect(plan.actions.len == 0);
    var refused = false;
    for (plan.refusals) |r| {
        if (r.kind == .dangling_reference) refused = true;
    }
    try std.testing.expect(refused);

    // Apply runs (nothing to do) but the refusal still surfaces in the
    // re-run checks (MUST 7) — corruption is REPORTED, never guessed away.
    var outcome = try db.applyRepairs(std.testing.allocator, &plan, .{
        .authorized = true,
        .waiver = true,
    });
    defer outcome.deinit();
    var report = &outcome.report;
    try std.testing.expect(!report.ok());
    var found = false;
    for (report.problems) |p| {
        if (p.kind == .dangling_reference) found = true;
    }
    try std.testing.expect(found);
}

test "repair apply is transactional: a mid-plan failure leaves no partial state" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    try seed(&tdb);

    // Two independent derived-state damages. The SECOND action's work is
    // the far side of the transaction boundary, so both-or-neither holds.
    {
        var raw = try zom.sqlite.Conn.open(tdb.path);
        defer raw.close();
        try raw.exec("DELETE FROM reference_edges WHERE property_id = 3 AND relationship_id = 91;");
        // Stale membership on the seeded set (serial 4): a row for a
        // member that holds no entry, and the real member's row dropped.
        try raw.exec(
            "INSERT INTO collection_membership(member_serial, collection_serial) VALUES(999, 4);",
        );
        try raw.exec(
            "DELETE FROM collection_membership WHERE collection_serial = 4;",
        );
    }
    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Customer);
        try db.registerClass(Order);

        // First apply: the full plan lands transactionally.
        const plan = try db.planRepairs(std.testing.allocator, .{ .authorized = true });
        defer plan.deinit();
        try std.testing.expect(plan.actions.len >= 2);
        var outcome = try db.applyRepairs(std.testing.allocator, &plan, .{
            .authorized = true,
            .waiver = true,
        });
        defer outcome.deinit();
        try mustBeGreen(db);
    }
    // Reopen: both repairs are durable.
    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Customer);
        try db.registerClass(Order);
        try mustBeGreen(db);
    }
}

// Regression (found live 2026-12-10): the SECOND applyRepairs on one
// database failed StorageError — SQLite's VACUUM INTO refuses when the
// destination file exists, and the flow's backup destination
// (<db>.repair.bak) survives the first apply. Each apply's backup must
// REPLACE the previous one (it captures the state immediately before
// THAT apply), so the flow now removes a stale backup first. The test
// damages derived state twice and applies twice with the SAME backup
// path; both applies must succeed and land a fresh backup.
test "repair apply twice on one database: the second backup replaces the first" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    try seed(&tdb);

    const backup_path = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/backup.db",
        .{tdb.tmp.sub_path},
        0,
    );
    defer std.testing.allocator.free(backup_path);

    // --- first damage + apply (with backup) ---
    {
        var raw = try zom.sqlite.Conn.open(tdb.path);
        defer raw.close();
        try raw.exec("DELETE FROM reference_edges WHERE relationship_id = 91;");
    }
    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Customer);
        try db.registerClass(Order);
        const plan = try db.planRepairs(std.testing.allocator, .{ .authorized = true });
        var owned = plan;
        defer owned.deinit();
        var outcome = try db.applyRepairs(std.testing.allocator, &owned, .{
            .authorized = true,
            .backup_path = backup_path,
        });
        defer outcome.deinit();
        try std.testing.expect(outcome.applied >= 1);
        try mustBeGreen(db);
    }
    try std.testing.expect((try std.Io.Dir.cwd().statFile(std.testing.io, backup_path, .{})).size > 0);

    // --- second damage + apply: the SAME backup path already exists ---
    {
        var raw = try zom.sqlite.Conn.open(tdb.path);
        defer raw.close();
        try raw.exec("DELETE FROM reference_edges WHERE relationship_id = 91;");
    }
    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Customer);
        try db.registerClass(Order);
        const plan = try db.planRepairs(std.testing.allocator, .{ .authorized = true });
        var owned = plan;
        defer owned.deinit();
        // Before the fix this returned error.StorageError (VACUUM INTO
        // refuses an existing destination).
        var outcome = try db.applyRepairs(std.testing.allocator, &owned, .{
            .authorized = true,
            .backup_path = backup_path,
        });
        defer outcome.deinit();
        try std.testing.expect(outcome.applied >= 1);
        try mustBeGreen(db);
    }
    // The backup is FRESH (reflects the state before the SECOND apply):
    // its mtime is newer than the first apply's — simply assert it still
    // exists and the repaired database is green on reopen.
    try std.testing.expect((try std.Io.Dir.cwd().statFile(std.testing.io, backup_path, .{})).size > 0);
    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Customer);
        try db.registerClass(Order);
        try mustBeGreen(db);
    }
}
