//! clinic — an appointment book on the zom runtime.
//!
//! The conditional-relationship showcase: a practitioner's schedule is
//! the CONDITIONAL inverse of Appointment.practitioner (condition:
//! status == confirmed), and the unique compound member key
//! (day, start_min) is evaluated under the same condition — the runtime
//! itself is the double-booking guard. Cancelling one appointment (a
//! single property write) removes it from the schedule, deletes its
//! member-key row, and frees the slot for rebooking; the appointment
//! object survives as history. Deleting a practitioner still nullifies
//! every appointment — deletion policies ignore conditions.
//!
//! Run `zig build run-clinic` and type `help` (or `--seed` to load the
//! starter roster).

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const model = @import("model.zig");

const c = struct {
    pub const read = @extern(*const fn (c_int, ?*anyopaque, usize) callconv(.c) isize, .{ .name = "read" });
};

const ansi = struct {
    const dim = "\x1b[2m";
    const bold = "\x1b[1m";
    const reset = "\x1b[0m";
    const accent = "\x1b[38;5;120m";
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena: std.mem.Allocator = init.arena.allocator();

    var db_path: []const u8 = "";
    var do_seed = false;
    {
        var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
        defer it.deinit();
        _ = it.next(); // argv[0]
        while (it.next()) |a| {
            if (std.mem.eql(u8, a, "--db")) {
                if (it.next()) |p| db_path = p;
            } else if (std.mem.eql(u8, a, "--seed")) {
                do_seed = true;
            }
        }
    }
    const path = if (db_path.len > 0)
        try std.fmt.allocPrintSentinel(arena, "{s}", .{db_path}, 0)
    else
        try std.fmt.allocPrintSentinel(arena, "{s}/.clinic.db", .{homeDir(arena) catch "/tmp"}, 0);

    const db = try zom.Database.open(std.heap.page_allocator, path, .{});
    defer db.close();
    try model.registerClasses(db);
    try model.ensureClinic(db);

    var stdout_buffer: [8192]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;

    try printMasthead(out);
    if (do_seed) {
        const n = model.seed(db) catch 0;
        try out.print("  hired {d} practitioner(s){s}\n", .{ n, ansi.reset });
    }

    var line_buf: [1024]u8 = undefined;
    while (true) {
        try out.print("\nclinic> ", .{});
        try out.flush();
        const line = readLine(&line_buf) orelse break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (eq(trimmed, "quit") or eq(trimmed, "q")) return;
        dispatch(out, arena, db, trimmed) catch |e| try out.print("error: {s}\n", .{@errorName(e)});
        try out.flush();
    }
}

fn printMasthead(out: anytype) !void {
    try out.print(
        "{s}══════════════════════════════════════════════\n" ++
            "CLINIC · conditional relationships on zom{s}\n" ++
            "══════════════════════════════════════════════{s}\n" ++
            "  type 'help' for commands\n",
        .{ ansi.bold, ansi.reset, ansi.reset },
    );
}

fn printHelp(out: anytype) !void {
    try out.print(
        \\roster:
        \\  seed                     hire the starter roster (idempotent)
        \\  staff                    practitioners + confirmed booking counts
        \\  hire <name> <specialty>  add a practitioner
        \\booking (confirmed appointments hold their slot):
        \\  book <who> <date> <hh:mm> <patient> [mins]   date = YYYY-MM-DD
        \\  cancel <who> <date> <hh:mm>  free the slot — the appointment
        \\                               leaves the schedule, object stays
        \\  reconfirm <serial>           re-take the slot (fails if occupied)
        \\  schedule <who>               confirmed bookings, slot order
        \\  agenda <date>                the whole clinic's day
        \\  free <who> <date>            free slots 9:00–17:00 (30-min grid)
        \\history (cancelled appointments, still on file):
        \\  history                      every appointment ever taken
        \\housekeeping:
        \\  stats | certify | quit
        \\
    , .{});
}

fn dispatch(out: anytype, arena: std.mem.Allocator, db: *zom.Database, line: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, line, " ");
    const cmd = it.next() orelse return;
    const arg = it.rest();

    if (eq(cmd, "help")) {
        try printHelp(out);
    } else if (eq(cmd, "seed")) {
        const n = try model.seed(db);
        try out.print("hired {d} practitioner(s){s}\n", .{ n, ansi.reset });
    } else if (eq(cmd, "staff")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        for (try model.listStaff(&tx)) |p| {
            try out.print("  {s}{s}{s}  {s}  {d} booked  {s}#{d}{s}\n", .{
                ansi.bold, p.name, ansi.reset, p.specialty, p.booked, ansi.dim, p.serial, ansi.reset,
            });
        }
    } else if (eq(cmd, "hire")) {
        var toks = std.mem.tokenizeAny(u8, arg, " ");
        const name = toks.next() orelse return out.print("usage: hire <name> <specialty>\n", .{});
        const specialty = toks.next() orelse return out.print("usage: hire <name> <specialty>\n", .{});
        const r = try model.hire(db, name, specialty);
        try out.print("{s}\n", .{switch (r) {
            .hired => "hired",
            .duplicate => "already on the roster",
        }});
    } else if (eq(cmd, "book")) {
        try cmdBook(out, arena, db, arg);
    } else if (eq(cmd, "cancel")) {
        var toks = std.mem.tokenizeAny(u8, arg, " ");
        const who = toks.next() orelse return out.print("usage: cancel <who> <date> <hh:mm>\n", .{});
        const date = toks.next() orelse return out.print("usage: cancel <who> <date> <hh:mm>\n", .{});
        const at = toks.next() orelse return out.print("usage: cancel <who> <date> <hh:mm>\n", .{});
        const day = model.parseDay(date) catch return out.print("bad date (want YYYY-MM-DD)\n", .{});
        const start = model.parseStartMin(at) catch return out.print("bad time (want HH:MM)\n", .{});
        const cancelled = try model.cancel(db, who, day, start);
        if (cancelled) |serial| {
            try out.print("cancelled #{d} — off {s}'s schedule, slot {s} {s} is free{s}\n", .{
                serial, who, date, at, ansi.reset,
            });
        } else {
            try out.print("no confirmed booking in that slot{s}\n", .{ansi.dim});
        }
    } else if (eq(cmd, "reconfirm")) {
        const serial = std.fmt.parseInt(u64, arg, 10) catch return out.print("usage: reconfirm <serial>\n", .{});
        try model.reconfirm(db, serial);
        try out.print("reconfirmed #{d} — back on the schedule\n", .{serial});
    } else if (eq(cmd, "schedule")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const p = (try model.findPractitioner(&tx, arg)) orelse
            return out.print("no such practitioner '{s}' (try: staff)\n", .{arg});
        const sched = try model.scheduleFor(&tx, p);
        if (sched.len == 0) try out.print("  nothing booked{s}\n", .{ansi.dim});
        for (sched) |v| try printAppt(out, v);
    } else if (eq(cmd, "agenda")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const day = model.parseDay(arg) catch return out.print("bad date (want YYYY-MM-DD)\n", .{});
        const agenda = try model.dayAgenda(&tx, day);
        if (agenda.len == 0) try out.print("  quiet day{s}\n", .{ansi.dim});
        for (agenda) |v| try printAppt(out, v);
    } else if (eq(cmd, "free")) {
        try cmdFree(out, arena, db, arg);
    } else if (eq(cmd, "history")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const all = try model.allAppointments(&tx);
        if (all.len == 0) try out.print("  no appointments yet\n", .{});
        var n_cancelled: usize = 0;
        for (all) |v| {
            if (v.status == model.status_cancelled) {
                n_cancelled += 1;
                var dbuf: [8]u8 = undefined;
                var daybuf: [16]u8 = undefined;
                var minbuf: [8]u8 = undefined;
                try out.print("  {s}#{d}{s} {s} — {s} w/ {s} {s} {s} {s}CANCELLED{s}\n", .{
                    ansi.dim,                                v.serial,                   ansi.reset,
                    model.fmtDay(&daybuf, v.day),            v.patient,                  v.practitioner,
                    model.fmtStartMin(&minbuf, v.start_min), model.fmtFee(&dbuf, v.fee), ansi.dim,
                    ansi.reset,
                });
            }
        }
        if (n_cancelled == 0) try out.print("  {s}nothing cancelled — all appointments live{s}\n", .{ ansi.dim, ansi.reset });
    } else if (eq(cmd, "stats")) {
        const info = try db.inspect();
        try out.print(
            \\  commit seq    {d}
            \\  objects       {d}
            \\  collections   {d} ({d} entries)
            \\  incarnation   {d}
            \\
        , .{ info.commit_seq, info.objects, info.collections, info.collection_entries, info.incarnation });
    } else if (eq(cmd, "certify")) {
        var report = try db.certify(arena);
        defer report.deinit();
        if (report.ok()) {
            try out.print("  {s}certified ✓{s} — {d} object(s), {d} edge(s), {d} collection(s)\n", .{
                ansi.reset, ansi.reset, report.checked_objects, report.checked_edges, report.checked_collections,
            });
        } else {
            try out.print("  {d} problem(s):\n", .{report.problems.len});
            for (report.problems) |p| try out.print("    {s}: {s}\n", .{ @tagName(p.kind), p.detail });
        }
    } else {
        try out.print("unknown command: {s} (try help)\n", .{cmd});
    }
}

fn cmdBook(out: anytype, arena: std.mem.Allocator, db: *zom.Database, arg: []const u8) !void {
    _ = arena;
    var toks = std.mem.tokenizeAny(u8, arg, " ");
    const who = toks.next() orelse return out.print("usage: book <who> <date> <hh:mm> <patient> [mins]\n", .{});
    const date = toks.next() orelse return out.print("usage: book <who> <date> <hh:mm> <patient> [mins]\n", .{});
    const at = toks.next() orelse return out.print("usage: book <who> <date> <hh:mm> <patient> [mins]\n", .{});
    const patient = toks.next() orelse return out.print("usage: book <who> <date> <hh:mm> <patient> [mins]\n", .{});
    const mins: i64 = if (toks.next()) |m|
        std.fmt.parseInt(i64, m, 10) catch return out.print("bad minutes\n", .{})
    else
        30;
    const day = model.parseDay(date) catch return out.print("bad date (want YYYY-MM-DD)\n", .{});
    const start = model.parseStartMin(at) catch return out.print("bad time (want HH:MM)\n", .{});
    // Scale-2 fee: a flat $45.00 consult (the demo prices by practitioner).
    const fee_units: i64 = 4500;
    const serial = model.book(db, who, patient, day, start, mins, zom.Decimal.fromUnits(fee_units)) catch |e| switch (e) {
        error.DoubleBooked => return out.print(
            "{s}DOUBLE-BOOKED{s} — the runtime's conditional member-key index rejected it{d}\n",
            .{ ansi.accent, ansi.reset, 0 },
        ),
        error.NoSuchPractitioner => return out.print("no such practitioner '{s}' (try: staff)\n", .{who}),
        else => return e,
    };
    try out.print("booked #{d}: {s} w/ {s} {s} {s}, {d} min${d}\n", .{ serial, patient, who, date, at, mins, 0 });
}

fn cmdFree(out: anytype, arena: std.mem.Allocator, db: *zom.Database, arg: []const u8) !void {
    _ = arena;
    var toks = std.mem.tokenizeAny(u8, arg, " ");
    const who = toks.next() orelse return out.print("usage: free <who> <date>\n", .{});
    const date = toks.next() orelse return out.print("usage: free <who> <date>\n", .{});
    const day = model.parseDay(date) catch return out.print("bad date (want YYYY-MM-DD)\n", .{});

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    const p = (try model.findPractitioner(&tx, who)) orelse
        return out.print("no such practitioner '{s}' (try: staff)\n", .{who});
    try out.print("  free slots for {s} on {s}:{s}\n", .{ who, date, ansi.reset });
    var any = false;
    var start: i64 = 9 * 60;
    while (start + 30 <= 17 * 60) : (start += 30) {
        if ((try model.slotHolder(&tx, p, day, start)) == null) {
            var minbuf: [8]u8 = undefined;
            try out.print("    {s}\n", .{model.fmtStartMin(&minbuf, start)});
            any = true;
        }
    }
    if (!any) try out.print("    {s}(none — fully booked){s}\n", .{ ansi.dim, ansi.reset });
}

fn printAppt(out: anytype, v: model.AppointmentView) !void {
    var dbuf: [8]u8 = undefined;
    var daybuf: [16]u8 = undefined;
    var minbuf: [8]u8 = undefined;
    try out.print("  {s}#{d}{s} {s} {s} — {s} w/ {s}, {d} min, {s}\n", .{
        ansi.dim,                                v.serial,
        ansi.reset,                              model.fmtDay(&daybuf, v.day),
        model.fmtStartMin(&minbuf, v.start_min), v.patient,
        v.practitioner,                          v.minutes,
        model.fmtFee(&dbuf, v.fee),
    });
}

fn homeDir(alloc: std.mem.Allocator) ![]const u8 {
    const home = std.c.getenv("HOME");
    if (home) |h| return std.mem.sliceTo(h, 0);
    return try alloc.dupe(u8, "/tmp");
}

fn readLine(buf: []u8) ?[]const u8 {
    var len: usize = 0;
    while (len < buf.len) {
        var byte: [1]u8 = undefined;
        const n = c.read(0, &byte, 1);
        if (n <= 0) return if (len > 0) buf[0..len] else null;
        if (byte[0] == '\n') return buf[0..len];
        buf[len] = byte[0];
        len += 1;
    }
    return buf[0..len];
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
