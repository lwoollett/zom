//! jukebox_test.zig — collections showcase coverage for the jukebox
//! example: owned set/dict/seq properties, compound member keys,
//! in-place sequence ops, multi-dict grouping, class-extent scans,
//! restart persistence, and certifier agreement.

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");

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
        try model.registerClasses(db);
        try model.ensureClinic(db);
        return db;
    }
};

// ---------------------------------------------------------------------------
// Test constants
// ---------------------------------------------------------------------------

// 2026-11-24 (a Tuesday) and 2026-11-25, as epoch days.
const day_a: i64 = 20416;
const day_b: i64 = 20417;
const t900: i64 = 9 * 60;
const t930: i64 = 9 * 60 + 30;
const t1400: i64 = 14 * 60;

test "clinic bootstrap: one owned set, idempotent" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    const info = try db.inspect();
    try std.testing.expectEqual(@as(u64, 1), info.collections);

    try model.ensureClinic(db); // second boot: no new collections
    const again = try db.inspect();
    try std.testing.expectEqual(@as(u64, 1), again.collections);
}

test "seed: idempotent roster" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    const added = try model.seed(db);
    try std.testing.expectEqual(@as(usize, 3), added);
    const reseeded = try model.seed(db);
    try std.testing.expectEqual(@as(usize, 0), reseeded);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    try std.testing.expectEqual(@as(u64, 3), try tx.allInstancesCount(model.Practitioner));
    for (try model.listStaff(&tx)) |p| {
        try std.testing.expectEqual(@as(u64, 0), p.booked);
    }
}

test "booking: conditional member key blocks a double-book with duplicate_key" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    const first = try model.book(db, "Mason", "Alice", day_a, t900, 30, zom.Decimal.fromUnits(4500));
    try std.testing.expect(first > 0);

    // Same practitioner, same slot: the conditional member-key index
    // already holds (day, start_min) for Mason → duplicate_key conflict.
    try std.testing.expectError(error.DoubleBooked, model.book(db, "Mason", "Bob", day_a, t900, 30, zom.Decimal.fromUnits(4500)));

    // Different slot, same day: fine.
    _ = try model.book(db, "Mason", "Bob", day_a, t930, 30, zom.Decimal.fromUnits(4500));
    // Same slot, different practitioner: fine (keyed per owner).
    _ = try model.book(db, "Nguyen", "Bob", day_a, t900, 45, zom.Decimal.fromUnits(6000));
}

test "cancellation frees the slot: rebook succeeds, object survives" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    const serial = try model.book(db, "Patel", "Carol", day_a, t1400, 40, zom.Decimal.fromUnits(9500));

    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const p = (try model.findPractitioner(&tx, "Patel")).?;
        // On the schedule; mkGet resolves the confirmed booking.
        try std.testing.expectEqual(@as(u64, 1), try tx.inverseCount(p, model.Appointment, .practitioner));
        try std.testing.expect((try model.slotHolder(&tx, p, day_a, t1400)) != null);
    }

    // Cancel: the condition stops holding.
    const cancelled = try model.cancel(db, "Patel", day_a, t1400);
    try std.testing.expectEqual(serial, cancelled.?);

    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const p = (try model.findPractitioner(&tx, "Patel")).?;
        // Off the conditional inverse, and mkGet → null: the slot is free.
        try std.testing.expectEqual(@as(u64, 0), try tx.inverseCount(p, model.Appointment, .practitioner));
        try std.testing.expect((try model.slotHolder(&tx, p, day_a, t1400)) == null);
        // ...but the appointment object survives, cancelled, findable.
        const v = (try model.apptBySerial(&tx, serial)).?;
        try std.testing.expectEqual(model.status_cancelled, v.status);
        try std.testing.expectEqualStrings("Carol", v.patient);
        // Still counted by the class extent.
        try std.testing.expectEqual(@as(u64, 1), try tx.allInstancesCount(model.Appointment));
    }

    // The freed slot books again — the point of the condition.
    const rebooked = try model.book(db, "Patel", "Dave", day_a, t1400, 40, zom.Decimal.fromUnits(9500));
    try std.testing.expect(rebooked != serial);

    // And booking the ORIGINAL slot is now blocked by the cancelled
    // object's index row? No — cancelled rows are gone; this must succeed.
    // (Reconfirming the cancelled object instead would conflict.)
    try std.testing.expectError(error.DoubleBooked, model.reconfirm(db, serial));
}

test "reconfirm: conditional row returns, slot re-occupied" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    const serial = try model.book(db, "Mason", "Eve", day_b, t900, 30, zom.Decimal.fromUnits(4500));
    _ = try model.cancel(db, "Mason", day_b, t900);

    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        // Someone books the now-free slot...
        _ = try tx.create(model.Appointment, .{
            .day = day_b,
            .start_min = t900,
            .minutes = 30,
            .patient = "Frank",
            .fee = zom.Decimal.fromUnits(4500),
            .status = model.status_confirmed,
            .practitioner = (try model.findPractitioner(&tx, "Mason")).?,
        });
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.TestUnexpectedConflict,
        }
    }

    // ...so reconfirming the cancelled one hits the occupied slot.
    try std.testing.expectError(error.DoubleBooked, model.reconfirm(db, serial));
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const v = (try model.apptBySerial(&tx, serial)).?;
        try std.testing.expectEqual(model.status_cancelled, v.status); // still cancelled
        const p = (try model.findPractitioner(&tx, "Mason")).?;
        try std.testing.expectEqual(@as(u64, 1), try tx.inverseCount(p, model.Appointment, .practitioner));
        const holder = (try model.slotHolder(&tx, p, day_b, t900)).?;
        try std.testing.expectEqualStrings("Frank", try tx.get(holder, .patient));
    }
}

test "schedule: conditional inverse, slot order" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    // Deliberately out of order.
    _ = try model.book(db, "Nguyen", "Gail", day_b, t1400, 45, zom.Decimal.fromUnits(6000));
    _ = try model.book(db, "Nguyen", "Hank", day_a, t900, 45, zom.Decimal.fromUnits(6000));
    _ = try model.book(db, "Nguyen", "Ivy", day_b, t900, 45, zom.Decimal.fromUnits(6000));
    const cancelled_serial = try model.book(db, "Nguyen", "Jude", day_a, t1400, 45, zom.Decimal.fromUnits(6000));
    _ = try model.cancel(db, "Nguyen", day_a, t1400);

    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const p = (try model.findPractitioner(&tx, "Nguyen")).?;
        const sched = try model.scheduleFor(&tx, p);
        // Three confirmed, in (day, start_min) order; the cancelled one absent.
        try std.testing.expectEqual(@as(usize, 3), sched.len);
        try std.testing.expectEqualStrings("Hank", sched[0].patient);
        try std.testing.expectEqual(day_a, sched[0].day);
        try std.testing.expectEqualStrings("Ivy", sched[1].patient);
        try std.testing.expectEqualStrings("Gail", sched[2].patient);
        try std.testing.expectEqual(model.status_confirmed, sched[0].status);

        for (try model.allAppointments(&tx)) |v| {
            if (v.serial == cancelled_serial) try std.testing.expectEqual(model.status_cancelled, v.status);
        }
    }
}

test "day agenda: cross-practitioner ordering, cancelled filtered" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    _ = try model.book(db, "Mason", "Kim", day_a, t900, 30, zom.Decimal.fromUnits(4500));
    _ = try model.book(db, "Patel", "Lee", day_a, t930, 40, zom.Decimal.fromUnits(9500));
    _ = try model.book(db, "Nguyen", "Mo", day_b, t900, 45, zom.Decimal.fromUnits(6000));
    const gone = try model.book(db, "Mason", "Nia", day_a, t1400, 30, zom.Decimal.fromUnits(4500));
    _ = try model.cancel(db, "Mason", day_a, t1400);

    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const agenda = try model.dayAgenda(&tx, day_a);
        try std.testing.expectEqual(@as(usize, 2), agenda.len);
        try std.testing.expectEqualStrings("Kim", agenda[0].patient);
        try std.testing.expectEqualStrings("Lee", agenda[1].patient);
        for (agenda) |v| {
            if (v.serial == gone) return error.TestUnexpectedCancelled;
        }
        try std.testing.expectEqual(@as(usize, 1), (try model.dayAgenda(&tx, day_b)).len);
    }
}

test "delete practitioner: nullify ignores the condition" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    const kept = try model.book(db, "Mason", "Olive", day_a, t900, 30, zom.Decimal.fromUnits(4500));
    const dropped = try model.book(db, "Mason", "Pia", day_b, t900, 30, zom.Decimal.fromUnits(4500));
    _ = try model.cancel(db, "Mason", day_b, t900); // dropped is cancelled

    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete((try model.findPractitioner(&tx, "Mason")).?);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.TestUnexpectedConflict,
        }
    }
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        // Both appointments survive, both nullified — condition ignored.
        const k = (try model.apptRefBySerial(&tx, kept)).?;
        const d = (try model.apptRefBySerial(&tx, dropped)).?;
        try std.testing.expect((try tx.get(k, .practitioner)) == null);
        try std.testing.expect((try tx.get(d, .practitioner)) == null);
        // The practitioner is gone from the roster set.
        const clinic = (try model.clinicRef(&tx)).?;
        const staff = (try tx.get(clinic, .staff)).?;
        try std.testing.expectEqual(@as(u64, 2), try tx.setCount(staff));
        try std.testing.expectEqual(@as(u64, 2), try tx.allInstancesCount(model.Practitioner));
        try std.testing.expectEqual(@as(u64, 2), try tx.allInstancesCount(model.Appointment));
    }
}

test "restart persistence: bookings, cancellations, and slots survive" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    {
        const db = try tdb.open();
        defer db.close();
        _ = try model.seed(db);
        _ = try model.book(db, "Patel", "Quinn", day_a, t900, 40, zom.Decimal.fromUnits(9500));
        _ = try model.book(db, "Patel", "Rosa", day_a, t930, 40, zom.Decimal.fromUnits(9500));
        _ = try model.cancel(db, "Patel", day_a, t900);
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const p = (try model.findPractitioner(&tx, "Patel")).?;
        // Cancelled slot stays free after the restart.
        try std.testing.expect((try model.slotHolder(&tx, p, day_a, t900)) == null);
        const holder = (try model.slotHolder(&tx, p, day_a, t930)).?;
        try std.testing.expectEqualStrings("Rosa", try tx.get(holder, .patient));
        try std.testing.expectEqual(@as(u64, 1), try tx.inverseCount(p, model.Appointment, .practitioner));
        try std.testing.expectEqual(@as(u64, 2), try tx.allInstancesCount(model.Appointment));
    }
}

test "conflict: concurrent booking of one slot — exactly one wins" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    var session = db.session();
    defer session.deinit();

    var tx_x = try session.begin(.read_write);
    defer tx_x.deinit();
    var tx_y = try session.begin(.read_write);
    defer tx_y.deinit();

    const mason = try model.findPractitioner(&tx_x, "Mason");
    const mason_y = try model.findPractitioner(&tx_y, "Mason");
    _ = try tx_x.create(model.Appointment, .{
        .day = day_b,
        .start_min = t1400,
        .minutes = 30,
        .patient = "Xena",
        .fee = zom.Decimal.fromUnits(4500),
        .status = model.status_confirmed,
        .practitioner = mason.?,
    });
    _ = try tx_y.create(model.Appointment, .{
        .day = day_b,
        .start_min = t1400,
        .minutes = 30,
        .patient = "Yuri",
        .fee = zom.Decimal.fromUnits(4500),
        .status = model.status_confirmed,
        .practitioner = mason_y.?,
    });

    switch (try tx_x.commit()) {
        .committed => {},
        .conflict => return error.TestUnexpectedConflict,
    }
    switch (try tx_y.commit()) {
        .committed => return error.TestExpectedConflict,
        .conflict => |c| try std.testing.expectEqual(zom.ConflictKind.duplicate_key, c.kind),
    }
}

test "certifier agrees with the derived state" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    _ = try model.book(db, "Mason", "Zoe", day_a, t900, 30, zom.Decimal.fromUnits(4500));
    _ = try model.book(db, "Mason", "Adam", day_a, t930, 30, zom.Decimal.fromUnits(4500));
    _ = try model.cancel(db, "Mason", day_a, t900);

    var report = try db.certify(std.testing.allocator);
    defer report.deinit();
    if (!report.ok()) {
        for (report.problems) |p| std.debug.print("cert problem: {s} serial={d} {s}\n", .{ @tagName(p.kind), p.serial, p.detail });
    }
    try std.testing.expect(report.ok());
    // 3 practitioners + 2 appointments + the clinic
    try std.testing.expectEqual(@as(u64, 6), report.checked_objects);
}

test "member-key re-claim across the commit boundary: move frees the old key durably" {
    // Pins the RELATIONSHIP-backed member-key face at the durable boundary
    // (T-14/T-13 cover property dicts and the same-transaction face):
    // appointment A holds (day_a, 14:00); moving A to 15:00 must release
    // the old slot DURABLY — a new appointment B then claims (day_a, 14:00)
    // in a later transaction, while mkGet resolves A at 15:00. This is the
    // clinic/dungeon door semantics: key ownership follows the payload.
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    const t1500: i64 = 15 * 60;
    const serial_a = try model.book(db, "Patel", "Alice", day_a, t1400, 40, zom.Decimal.fromUnits(9000));

    // Move A: 14:00 -> 15:00 (one field set; the commit re-indexes both keys).
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        var it = try tx.allInstances(model.Appointment);
        var a_ref: ?zom.Ref(model.Appointment) = null;
        while (it.next()) |e| {
            if (e.member.oid.serial == serial_a) a_ref = e.member;
        }
        const a = a_ref orelse return error.TestUnexpectedResult;
        try tx.set(a, .start_min, t1500);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.TestUnexpectedConflict,
        }
    }

    // Durable: old slot free, new slot held — in a FRESH process view.
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const p = (try model.findPractitioner(&tx, "Patel")).?;
        try std.testing.expect((try model.slotHolder(&tx, p, day_a, t1400)) == null);
        const holder = (try model.slotHolder(&tx, p, day_a, t1500)).?;
        try std.testing.expectEqual(serial_a, holder.oid.serial);
    }

    // B claims the freed key in a later transaction — must succeed.
    const serial_b = try model.book(db, "Patel", "Bob", day_a, t1400, 40, zom.Decimal.fromUnits(9000));
    try std.testing.expect(serial_b != serial_a);

    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const p = (try model.findPractitioner(&tx, "Patel")).?;
        const b = (try model.slotHolder(&tx, p, day_a, t1400)).?;
        try std.testing.expectEqual(serial_b, b.oid.serial);
        const a = (try model.slotHolder(&tx, p, day_a, t1500)).?;
        try std.testing.expectEqual(serial_a, a.oid.serial);
        // Both on the conditional inverse: exactly 2 confirmed bookings.
        try std.testing.expectEqual(@as(u64, 2), try tx.inverseCount(p, model.Appointment, .practitioner));
    }
}
