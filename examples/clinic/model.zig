//! model.zig — the clinic domain model and shared operations.
//!
//! Class graph:
//!
//!   Clinic (singleton, root "clinic")
//!     └── staff : SetRef(Practitioner)     owned set
//!   Practitioner
//!     └── Appointment  [member key = (day, start_min), unique;
//!                       condition = status == 1 — S4.2 conditional]
//!   Appointment: day (epoch days), start_min, minutes, patient,
//!                fee (Decimal scale 2), status (1 confirmed / 0 cancelled)
//!
//! The conditional-relationship showcase, untouched by the other four
//! examples: BOTH the member-key index and the inverse membership honour
//! the declared condition. A CONFIRMED appointment occupies its
//! practitioner's (day, start) slot — a second booking of the same slot
//! commits to a `duplicate_key` conflict. CANCELLING the appointment
//! removes it from the schedule inverse (status no longer matches) AND
//! deletes its member-key index row, so the slot becomes bookable again
//! — all through one `set(status, 0)`, with no application-side index
//! maintenance. Deletion policy still ignores the condition: deleting a
//! practitioner nullifies every appointment, confirmed or not.

const std = @import("std");
const zom = @import("zom");
// A class's own `pub const zom = ...` shadows the module name inside
// field types — alias the handle types at file scope.
const Ref = zom.Ref;
const SetRef = zom.SetRef;
const Decimal = zom.Decimal;

pub const status_confirmed: i64 = 1;
pub const status_cancelled: i64 = 0;

// ---------------------------------------------------------------------------
// Classes (auto_ids: class/property/relationship ids derive from names)
// ---------------------------------------------------------------------------

pub const Clinic = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };
    name: []const u8 = "wellington clinic",
    /// The roster: an owned SET of practitioners.
    staff: ?SetRef(Practitioner) = null,
};

pub const Practitioner = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .relationships = .{
            .clinic = .{
                .cardinality = .one_to_many,
                .on_delete = .nullify,
            },
        },
    };
    name: []const u8,
    specialty: []const u8,
    clinic: ?Ref(Clinic) = null,
};

pub const Appointment = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .relationships = .{
            .practitioner = .{
                .cardinality = .one_to_many,
                .on_delete = .nullify,
                // One (day, start_min) slot per practitioner — but only
                // among CONFIRMED appointments: the condition gates the
                // index row, so a cancelled appointment releases its slot.
                .member_key = .{ .fields = &.{ .day, .start_min }, .unique = true },
                .condition = .{ .field = .status, .equals = status_confirmed },
            },
        },
    };
    /// Epoch days (days since 1970-01-01) — i64 member-key component.
    day: i64,
    /// Minutes since midnight — i64 member-key component.
    start_min: i64,
    minutes: i64,
    patient: []const u8,
    /// Scale-2 units (cents).
    fee: Decimal,
    /// 1 = confirmed (in the schedule, holds the slot), 0 = cancelled.
    status: i64,
    /// Nullified when the owning practitioner is deleted (on_delete
    /// = .nullify; S4.2 — deletion ignores the slot condition).
    practitioner: ?Ref(Practitioner) = null,
};

pub fn registerClasses(db: *zom.Database) !void {
    try db.registerClass(Clinic);
    try db.registerClass(Practitioner);
    try db.registerClass(Appointment);
}

/// Create the Clinic singleton and its roster set on first boot
/// (idempotent).
pub fn ensureClinic(db: *zom.Database) !void {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    if (try tx.getRoot(Clinic, "clinic")) |_| return;
    const staff = try tx.createSet(Practitioner);
    const clinic = try tx.create(Clinic, .{ .staff = staff });
    try tx.setRoot("clinic", clinic);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

/// The clinic ref inside an open transaction.
pub fn clinicRef(tx: anytype) !?Ref(Clinic) {
    return try tx.getRoot(Clinic, "clinic");
}

// ---------------------------------------------------------------------------
// Views
// ---------------------------------------------------------------------------

pub const PractitionerView = struct { serial: u64, name: []const u8, specialty: []const u8, booked: u64 };

pub const AppointmentView = struct {
    serial: u64,
    day: i64,
    start_min: i64,
    minutes: i64,
    patient: []const u8,
    fee: Decimal,
    status: i64,
    practitioner: []const u8,
};

fn apptView(tx: anytype, ref: Ref(Appointment)) !AppointmentView {
    return .{
        .serial = ref.oid.serial,
        .day = try tx.get(ref, .day),
        .start_min = try tx.get(ref, .start_min),
        .minutes = try tx.get(ref, .minutes),
        .patient = try tx.get(ref, .patient),
        .fee = try tx.get(ref, .fee),
        .status = try tx.get(ref, .status),
        // Null after a practitioner deletion — show a placeholder.
        .practitioner = if (try tx.get(ref, .practitioner)) |pref|
            try tx.get(pref, .name)
        else
            "(none)",
    };
}

// ---------------------------------------------------------------------------
// Roster
// ---------------------------------------------------------------------------

pub fn listStaff(tx: anytype) ![]PractitionerView {
    const cap = try tx.allInstancesCount(Practitioner);
    var out = try tx.arena().alloc(PractitionerView, cap);
    var n: usize = 0;
    var it = try tx.allInstances(Practitioner);
    while (it.next()) |e| {
        out[n] = .{
            .serial = e.member.oid.serial,
            .name = try tx.get(e.member, .name),
            .specialty = try tx.get(e.member, .specialty),
            // Confirmed bookings only — the conditional inverse count.
            .booked = try tx.inverseCount(e.member, Appointment, .practitioner),
        };
        n += 1;
    }
    return out[0..n];
}

pub fn findPractitioner(tx: anytype, name: []const u8) !?Ref(Practitioner) {
    var it = try tx.allInstances(Practitioner);
    while (it.next()) |e| {
        if (std.mem.eql(u8, try tx.get(e.member, .name), name)) return e.member;
    }
    return null;
}

pub const HireResult = enum { hired, duplicate };

pub fn hire(db: *zom.Database, name: []const u8, specialty: []const u8) !HireResult {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    if (try findPractitioner(&tx, name)) |_| return .duplicate;
    const clinic = (try clinicRef(&tx)) orelse return error.NoClinic;
    const staff = (try tx.get(clinic, .staff)).?;
    const p = try tx.create(Practitioner, .{ .name = name, .specialty = specialty, .clinic = clinic });
    try tx.setAdd(staff, p);
    switch (try tx.commit()) {
        .committed => return .hired,
        .conflict => return error.Conflict,
    }
}

// ---------------------------------------------------------------------------
// Booking (conditional member-key slot management)
// ---------------------------------------------------------------------------

pub const BookError = error{
    NoClinic,
    NoSuchPractitioner,
    DoubleBooked,
    Raced,
    Conflict,
    /// Storage/session failure outside the normal conflict protocol.
    Internal,
};

/// Book one appointment, CONFIRMED at birth. A concurrent or duplicate
/// booking of the same practitioner slot surfaces as a `duplicate_key`
/// conflict (`.DoubleBooked`) — the runtime's conditional member-key
/// index is the double-booking guard; there is no application check.
pub fn book(
    db: *zom.Database,
    practitioner: []const u8,
    patient: []const u8,
    day: i64,
    start_min: i64,
    minutes: i64,
    fee: Decimal,
) BookError!u64 {
    var session = db.session();
    defer session.deinit();
    var attempt: u8 = 0;
    while (attempt < 4) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(5);
        // begin/commit/create have error sets wider than BookError
        // (storage, OOM, …); only the conflict protocol is modelled as
        // values, everything else maps to .Internal.
        var tx = session.begin(.read_write) catch return error.Internal;
        defer tx.deinit();
        const p = (findPractitioner(&tx, practitioner) catch return error.Internal) orelse return error.NoSuchPractitioner;
        const appt = tx.create(Appointment, .{
            .day = day,
            .start_min = start_min,
            .minutes = minutes,
            .patient = patient,
            .fee = fee,
            .status = status_confirmed,
            .practitioner = p,
        }) catch return error.Internal;
        switch (tx.commit() catch return error.Internal) {
            .committed => return appt.oid.serial,
            .conflict => |c| {
                if (c.kind == .duplicate_key) return error.DoubleBooked;
                continue;
            },
        }
    }
    return error.Raced;
}

/// One appointment lookup by practitioner + slot: `mkGet` on the
/// conditional member key. Returns null both when the slot was never
/// booked and when a booking exists but is CANCELLED — from the
/// runtime's point of view both mean "slot free".
pub fn slotHolder(tx: anytype, p: Ref(Practitioner), day: i64, start_min: i64) !?Ref(Appointment) {
    return try tx.mkGet(p, Appointment, .practitioner, .{ day, start_min });
}

/// Cancel the appointment in a practitioner's slot (no-op when the slot
/// is free or already cancelled). Returns the appointment serial, or
/// null when there was nothing confirmed to cancel.
pub fn cancel(db: *zom.Database, practitioner: []const u8, day: i64, start_min: i64) !?u64 {
    var session = db.session();
    defer session.deinit();
    var attempt: u8 = 0;
    while (attempt < 4) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(5);
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const p = (try findPractitioner(&tx, practitioner)) orelse return error.NoSuchPractitioner;
        const appt = (try slotHolder(&tx, p, day, start_min)) orelse return null;
        const serial = appt.oid.serial;
        // One write: the condition stops holding. At commit the member-key
        // row is dropped (slot freed) and the inverse membership disappears
        // (off the schedule). The appointment object itself remains.
        try tx.set(appt, .status, status_cancelled);
        switch (try tx.commit()) {
            .committed => return serial,
            .conflict => continue,
        }
    }
    return error.Raced;
}

/// (Re)confirm a cancelled appointment in place.
pub fn reconfirm(db: *zom.Database, serial: u64) !void {
    var session = db.session();
    defer session.deinit();
    var attempt: u8 = 0;
    while (attempt < 4) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(5);
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        var it = try tx.allInstances(Appointment);
        while (it.next()) |e| {
            if (e.member.oid.serial != serial) continue;
            try tx.set(e.member, .status, status_confirmed);
            switch (tx.commit() catch return error.Internal) {
                .committed => return,
                .conflict => |c| {
                    // The slot was re-booked while this one was cancelled.
                    if (c.kind == .duplicate_key) return error.DoubleBooked;
                    break;
                },
            }
        }
    }
    return error.Raced;
}

/// A practitioner's schedule — the CONDITIONAL INVERSE, confirmed
/// appointments only, in slot order (day, then start_min: both numeric
/// big-endian key components).
pub fn scheduleFor(tx: anytype, p: Ref(Practitioner)) ![]AppointmentView {
    var it = try tx.inverseOf(p, Appointment, .practitioner);
    var out: std.ArrayList(AppointmentView) = .empty;
    while (it.next()) |e| {
        try out.append(tx.arena(), try apptView(tx, e.member));
    }
    const items = out.items;
    std.mem.sort(AppointmentView, items, {}, slotOrder);
    return items;
}

fn slotOrder(_: void, a: AppointmentView, b: AppointmentView) bool {
    if (a.day != b.day) return a.day < b.day;
    return a.start_min < b.start_min;
}

/// The whole clinic's agenda for one day (extent scan + filter), slot
/// order across practitioners.
pub fn dayAgenda(tx: anytype, day: i64) ![]AppointmentView {
    var out: std.ArrayList(AppointmentView) = .empty;
    var it = try tx.allInstances(Appointment);
    while (it.next()) |e| {
        const v = try apptView(tx, e.member);
        if (v.day != day) continue;
        // Cancelled appointments are off the agenda.
        if (v.status != status_confirmed) continue;
        try out.append(tx.arena(), v);
    }
    const items = out.items;
    std.mem.sort(AppointmentView, items, {}, slotOrder);
    return items;
}

/// Every appointment ever taken (cancelled ones included), serial order.
pub fn allAppointments(tx: anytype) ![]AppointmentView {
    const cap = try tx.allInstancesCount(Appointment);
    var out = try tx.arena().alloc(AppointmentView, cap);
    var n: usize = 0;
    var it = try tx.allInstances(Appointment);
    while (it.next()) |e| {
        out[n] = try apptView(tx, e.member);
        n += 1;
    }
    return out[0..n];
}

/// Find an appointment by serial (extent seek — honest about the cost).
pub fn apptBySerial(tx: anytype, serial: u64) !?AppointmentView {
    var it = try tx.allInstances(Appointment);
    while (it.next()) |e| {
        if (e.member.oid.serial == serial) return try apptView(tx, e.member);
    }
    return null;
}

/// The raw ref for a serial (test/inspection helper, same extent seek).
pub fn apptRefBySerial(tx: anytype, serial: u64) !?Ref(Appointment) {
    var it = try tx.allInstances(Appointment);
    while (it.next()) |e| {
        if (e.member.oid.serial == serial) return e.member;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Seed data
// ---------------------------------------------------------------------------

pub const SeedStaff = struct { name: []const u8, specialty: []const u8 };

pub const seed_staff = [_]SeedStaff{
    .{ .name = "Mason", .specialty = "general" },
    .{ .name = "Nguyen", .specialty = "physio" },
    .{ .name = "Patel", .specialty = "dental" },
};

/// Load the seed roster. Idempotent per practitioner.
pub fn seed(db: *zom.Database) !usize {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const clinic = (try clinicRef(&tx)) orelse return error.NoClinic;
    const staff = (try tx.get(clinic, .staff)).?;
    var added: usize = 0;
    for (seed_staff) |s| {
        if (try findPractitioner(&tx, s.name)) |_| continue;
        const p = try tx.create(Practitioner, .{ .name = s.name, .specialty = s.specialty, .clinic = clinic });
        try tx.setAdd(staff, p);
        added += 1;
    }
    switch (try tx.commit()) {
        .committed => return added,
        .conflict => return error.Conflict,
    }
}

// ---------------------------------------------------------------------------
// Civil-date helpers (book <day> <hh:mm> on the command line)
// ---------------------------------------------------------------------------

/// Days since 1970-01-01 for "YYYY-MM-DD" (Howard Hinnant's
/// days-from-civil; the inverse of scalars.zig's civilFormat).
pub fn parseDay(text: []const u8) !i64 {
    if (text.len != 10 or text[4] != '-' or text[7] != '-') return error.BadDate;
    const y = std.fmt.parseInt(i64, text[0..4], 10) catch return error.BadDate;
    const m = std.fmt.parseInt(i64, text[5..7], 10) catch return error.BadDate;
    const d = std.fmt.parseInt(i64, text[8..10], 10) catch return error.BadDate;
    if (m < 1 or m > 12 or d < 1 or d > 31) return error.BadDate;
    const my = if (m <= 2) y - 1 else y;
    const mm = if (m <= 2) m + 9 else m - 3;
    const era = @divFloor(my, 400);
    const yoe = my - era * 400; // [0, 399]
    const doy = @divTrunc(153 * mm + 2, 5) + d - 1; // [0, 365]
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy; // [0, 146096]
    return (era * 146097 + doe - 719468);
}

/// "HH:MM" (or "HH:MM:SS") → minutes since midnight.
pub fn parseStartMin(text: []const u8) !i64 {
    const cut = std.mem.indexOfScalar(u8, text, ':') orelse return error.BadTime;
    const h = std.fmt.parseInt(i64, text[0..cut], 10) catch return error.BadTime;
    const rest = text[cut + 1 ..];
    const m_end = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
    const m = std.fmt.parseInt(i64, rest[0..m_end], 10) catch return error.BadTime;
    if (h < 0 or h > 23 or m < 0 or m > 59) return error.BadTime;
    return h * 60 + m;
}

/// Epoch days → "YYYY-MM-DD" (civil from days; mirrors scalars.zig).
pub fn fmtDay(buf: []u8, day: i64) []const u8 {
    const z = day + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097; // [0, 146096]
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const d = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const yr: u64 = @intCast(if (m <= 2) y + 1 else y);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ yr, @as(u64, @intCast(m)), @as(u64, @intCast(d)) }) catch "?";
}

/// Minutes since midnight → "HH:MM".
pub fn fmtStartMin(buf: []u8, start_min: i64) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{
        @as(u64, @intCast(@divTrunc(start_min, 60))),
        @as(u64, @intCast(@mod(start_min, 60))),
    }) catch "?";
}

/// Scale-2 units → "$N.nn".
pub fn fmtFee(buf: []u8, fee: Decimal) []const u8 {
    var num: [32]u8 = undefined;
    return std.fmt.bufPrint(buf, "${s}", .{fee.format(2, &num)}) catch "?";
}
