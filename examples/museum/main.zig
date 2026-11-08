//! museum — a collection catalogue on the zom runtime.
//!
//! The schema-over-time showcase: single inheritance (base-typed
//! ledgers, cast/instanceOf), runtime-defined dynamic properties, the
//! embedded raw payload face, and an online-prepared migration with a
//! legacy layout — plus Date/Decimal blessed scalars, backupTo, and the
//! certifier.
//!
//! Run `zig build run-museum -- --seed` and type `help`.
//! Migration story:
//!   zig build run-museum -- legacy          # write v1-layout cards
//!   zig build run-museum -- evolve          # shadow batches + activate
//!   zig build run-museum -- cards           # read them as v2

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
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena: std.mem.Allocator = init.arena.allocator();

    var db_path: []const u8 = "";
    var do_seed = false;
    var mode: []const u8 = "";
    {
        var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
        defer it.deinit();
        _ = it.next(); // argv[0]
        while (it.next()) |a| {
            if (std.mem.eql(u8, a, "--db")) {
                if (it.next()) |p| db_path = p;
            } else if (std.mem.eql(u8, a, "--seed")) {
                do_seed = true;
            } else if (std.mem.startsWith(u8, a, "--")) {
                // ignore unknown flags
            } else {
                mode = a;
            }
        }
    }
    const path = if (db_path.len > 0)
        try std.fmt.allocPrintSentinel(arena, "{s}", .{db_path}, 0)
    else
        try std.fmt.allocPrintSentinel(arena, "{s}/.museum.db", .{homeDir(arena) catch "/tmp"}, 0);

    var stdout_buffer: [8192]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;

    if (std.mem.eql(u8, mode, "legacy")) return runLegacy(out, arena, path);
    if (std.mem.eql(u8, mode, "evolve")) return runEvolve(out, arena, path);

    const db = try zom.Database.open(std.heap.page_allocator, path, .{});
    defer db.close();
    try model.registerCurrent(db);

    try printMasthead(out);
    if (do_seed) {
        const n = model.seed(db) catch 0;
        try out.print("  added {d} exhibit(s)\n", .{n});
    }

    var line_buf: [1024]u8 = undefined;
    while (true) {
        try out.print("\nmuseum> ", .{});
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
            "MUSEUM · inheritance, dynamic props, migration{s}\n" ++
            "══════════════════════════════════════════════{s}\n" ++
            "  type 'help' for commands\n",
        .{ ansi.bold, ansi.reset, ansi.reset },
    );
}

fn printHelp(out: anytype) !void {
    try out.print(
        \\collection:
        \\  seed                     load the starter collection (idempotent)
        \\  galleries                galleries + exhibit counts
        \\  ledger <gallery>         acquisition ledger — the INHERITED member-key
        \\                           dict: paintings + sculptures, ascending accession
        \\  what <serial>            instanceOf probe + subclass cast
        \\dynamic properties (curator fields, defined at runtime):
        \\  fields                   registered dynamic properties
        \\  field add <Class> <name> <kind>   kinds: text int uint bool decimal date time timestamp
        \\  field set <serial> <name> <value>
        \\  field get <serial> <name>
        \\raw payload face (schema-less access):
        \\  cards                    list catalogue cards (v2 layout)
        \\  raw list                 every card: serial, class, layout, payload bytes
        \\  raw get <serial>         one card's raw payload (hex head)
        \\  raw rename <serial> <title>       updateRaw — own class only
        \\housekeeping:
        \\  backup [path] | stats | certify | quit
        \\migration (run as separate modes):
        \\  run-museum legacy | evolve
        \\
    , .{});
}

// ---------------------------------------------------------------------------
// legacy / evolve modes
// ---------------------------------------------------------------------------

fn runLegacy(out: anytype, arena: std.mem.Allocator, path: [:0]const u8) !void {
    _ = arena;
    const db = try zom.Database.open(std.heap.page_allocator, path, .{});
    defer db.close();
    try model.registerLegacy(db);
    const n = try model.seedLegacy(db, "West Wing");
    try out.print("legacy mode: wrote {d} card(s) in layout v1 (class {d}, layout 1)\n", .{ n, model.card_class_id });
    try out.print("now run: zig build run-museum -- evolve\n", .{});
    try out.flush();
}

fn runEvolve(out: anytype, arena: std.mem.Allocator, path: [:0]const u8) !void {
    _ = arena;
    const db = try zom.Database.open(std.heap.page_allocator, path, .{});
    defer db.close();
    // No classes registered: the plan describes the target layout, the
    // transform fn re-encodes payloads — migration needs no schema.
    const before = try db.inspect();

    const plan = model.migrationPlan(before.schema_epoch + 1);
    try out.print("evolving epoch {d} -> {d} (card class {d}: layout 1 -> 2)\n", .{
        before.schema_epoch, plan.new_epoch, model.card_class_id,
    });

    // Phase 1: shadow batches — the database stays live between calls.
    var total: u64 = 0;
    var batch: u32 = 1;
    while (true) : (batch += 1) {
        const done = try db.migrationShadowStep(plan, 2); // small batches on purpose
        if (done == 0) break;
        total += done;
        try out.print("  shadow batch {d}: transformed {d}\n", .{ batch, done });
    }
    try out.print("shadow complete: {d} object(s) prepared\n", .{total});

    // Phase 2: activate — one atomic exclusive window.
    try db.migrationActivate(plan);
    const after = try db.inspect();
    try out.print("activated. epoch {d}, commit seq {d}\n", .{ after.schema_epoch, after.commit_seq });
    try out.print("current layout reads them now: zig build run-museum -- cards\n", .{});
    try out.flush();
}

// ---------------------------------------------------------------------------
// REPL dispatch
// ---------------------------------------------------------------------------

fn dispatch(out: anytype, arena: std.mem.Allocator, db: *zom.Database, line: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, line, " ");
    const cmd = it.next() orelse return;
    const arg = it.rest();

    if (eq(cmd, "help")) {
        try printHelp(out);
    } else if (eq(cmd, "seed")) {
        try out.print("added {d} exhibit(s)\n", .{try model.seed(db)});
    } else if (eq(cmd, "galleries")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        for (try model.listGalleries(&tx)) |g| {
            try out.print("  {s}{s}{s}  founded {s}  {d} exhibit(s)  {s}#{d}{s}\n", .{
                ansi.bold, g.name, ansi.reset, g.founded, g.exhibits, ansi.dim, g.serial, ansi.reset,
            });
        }
    } else if (eq(cmd, "ledger")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const gallery = (try model.findGallery(&tx, arg)) orelse
            return out.print("no such gallery '{s}' (try: galleries)\n", .{arg});
        for (try model.ledgerFor(&tx, gallery)) |e| {
            try out.print("  {s}№{d}{s}  {s} {s}{s}{s}  insured ${s}  acquired {s}  {s}#{d}{s}\n", .{
                ansi.dim,                                       @as(u64, @intCast(e.accession)),
                ansi.reset,                                     e.title,
                ansi.dim,                                       e.detail,
                ansi.reset,                                     e.insured,
                e.acquired,                                     ansi.dim,
                e.serial,                                       ansi.reset,
            });
        }
    } else if (eq(cmd, "what")) {
        const serial = std.fmt.parseInt(u64, arg, 10) catch return out.print("usage: what <serial>\n", .{});
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const ref = model.refFor(model.Exhibit, db.db_id, serial);
        try out.print("  instanceOf Exhibit:   {s}\n", .{boolStr(try tx.instanceOf(ref, model.Exhibit))});
        try out.print("  instanceOf Painting:  {s}\n", .{boolStr(try tx.instanceOf(ref, model.Painting))});
        try out.print("  instanceOf Sculpture: {s}\n", .{boolStr(try tx.instanceOf(ref, model.Sculpture))});
        if (try tx.cast(ref, model.Painting)) |_| {
            try out.print("  cast -> Painting: ok (base-typed ref narrowed)\n", .{});
        } else if (try tx.cast(ref, model.Sculpture)) |_| {
            try out.print("  cast -> Sculpture: ok (base-typed ref narrowed)\n", .{});
        } else {
            try out.print("  cast -> subclasses: null (plain Exhibit)\n", .{});
        }
    } else if (eq(cmd, "fields")) {
        for (db.registry.dynamic.items) |d| {
            try out.print("  {s}  {s}:{s}  class {d}  id {d}\n", .{
                d.name, @tagName(d.kind), if (d.optional) "?" else "", d.class_id, d.property_id,
            });
        }
        if (db.registry.dynamic.items.len == 0) {
            try out.print("  none yet — field add <Class> <name> <kind>\n", .{});
        }
    } else if (eq(cmd, "field")) {
        try dispatchField(out, arena, db, it.rest());
    } else if (eq(cmd, "cards")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        for (try model.listCards(&tx)) |card| {
            try out.print("  {s}  {s}{s}mm{s}  {s}#{d}{s}\n", .{
                card.title, ansi.dim, card.dimensions, ansi.reset, ansi.dim, card.serial, ansi.reset,
            });
        }
    } else if (eq(cmd, "raw")) {
        try dispatchRaw(out, arena, db, it.rest());
    } else if (eq(cmd, "backup")) {
        const dest = if (arg.len > 0) arg else try std.fmt.allocPrintSentinel(arena, "{s}.bak", .{dbPathOf(db)}, 0);
        try db.backupTo(dest);
        try out.print("backed up to {s}\n", .{dest});
    } else if (eq(cmd, "stats")) {
        const info = try db.inspect();
        try out.print(
            \\  schema epoch  {d}
            \\  commit seq    {d}
            \\  objects       {d}
            \\  collections   {d} ({d} entries)
            \\
        , .{ info.schema_epoch, info.commit_seq, info.objects, info.collections, info.collection_entries });
    } else if (eq(cmd, "certify")) {
        var report = try db.certify(arena);
        defer report.deinit();
        if (report.ok()) {
            try out.print("  certified ✓ — {d} object(s), {d} edge(s)\n", .{ report.checked_objects, report.checked_edges });
        } else {
            try out.print("  {d} problem(s):\n", .{report.problems.len});
            for (report.problems) |p| try out.print("    {s} serial={d} {s}\n", .{ @tagName(p.kind), p.serial, p.detail });
        }
    } else {
        try out.print("unknown command: {s} (try help)\n", .{cmd});
    }
}

fn dispatchField(out: anytype, arena: std.mem.Allocator, db: *zom.Database, arg: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, arg, " ");
    const sub = it.next() orelse return out.print("usage: field add|set|get …\n", .{});

    if (eq(sub, "add")) {
        const class_name = it.next() orelse return out.print("usage: field add <Class> <name> <kind>\n", .{});
        const name = it.next() orelse return out.print("usage: field add <Class> <name> <kind>\n", .{});
        const kind_s = it.next() orelse return out.print("usage: field add <Class> <name> <kind>\n", .{});
        const cls = model.classIdForName(class_name) orelse
            return out.print("unknown class '{s}'\n", .{class_name});
        const kind = parseKind(kind_s) orelse
            return out.print("unknown kind '{s}' (text int uint bool decimal date time timestamp)\n", .{kind_s});
        const prop_id = zom.auto_id.hash32(try std.fmt.allocPrint(arena, "{s}.{s}", .{ class_name, name }));
        try db.defineDynamicProperty(.{
            .class_id = cls.id,
            .property_id = prop_id,
            .name = try arena.dupe(u8, name),
            .kind = kind,
        });
        try out.print("defined {s}.{s}:{s} (property id {d})\n", .{ class_name, name, kind_s, prop_id });
    } else if (eq(sub, "set")) {
        const serial = std.fmt.parseInt(u64, it.next() orelse return out.print("usage: field set <serial> <name> <value>\n", .{}), 10) catch
            return out.print("bad serial\n", .{});
        const name = it.next() orelse return out.print("usage: field set <serial> <name> <value>\n", .{});
        const value_s = it.rest();
        const desc = findDynamic(db, name) orelse
            return out.print("no dynamic property '{s}' (field add first)\n", .{name});
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.setDynamic(serial, desc.property_id, try parseDynamicValue(desc.kind, value_s, tx.arena()));
        switch (try tx.commit()) {
            .committed => try out.print("set {s} = {s}\n", .{ name, value_s }),
            .conflict => try out.print("conflict — retry\n", .{}),
        }
    } else if (eq(sub, "get")) {
        const serial = std.fmt.parseInt(u64, it.next() orelse return out.print("usage: field get <serial> <name>\n", .{}), 10) catch
            return out.print("bad serial\n", .{});
        const name = it.next() orelse return out.print("usage: field get <serial> <name>\n", .{});
        const desc = findDynamic(db, name) orelse
            return out.print("no dynamic property '{s}'\n", .{name});
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const value = (try tx.getDynamic(serial, desc.property_id)) orelse
            return out.print("  {s}: <unset>\n", .{name});
        try out.print("  {s} = {s}\n", .{ name, try formatDynamicValue(value, tx.arena()) });
    } else {
        try out.print("unknown field command: {s}\n", .{sub});
    }
}

fn dispatchRaw(out: anytype, arena: std.mem.Allocator, db: *zom.Database, arg: []const u8) !void {
    _ = arena;
    var it = std.mem.tokenizeAny(u8, arg, " ");
    const sub = it.next() orelse return out.print("usage: raw list|get|rename …\n", .{});

    if (eq(sub, "list")) {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const serials = try tx.allInstancesRaw(model.card_class_id, tx.arena());
        for (serials) |s| {
            const raw = try tx.readRaw(s);
            try out.print("  #{d}  class {d}  layout {d}  {d} payload bytes\n", .{ s, raw.class_id, raw.layout_version, raw.payload.len });
        }
        if (serials.len == 0) try out.print("  no cards (try: legacy mode, then evolve)\n", .{});
    } else if (eq(sub, "get")) {
        const serial = std.fmt.parseInt(u64, it.next() orelse return out.print("usage: raw get <serial>\n", .{}), 10) catch
            return out.print("bad serial\n", .{});
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const raw = try tx.readRaw(serial);
        const head = if (raw.payload.len > 24) raw.payload[0..24] else raw.payload;
        try out.print("  class {d}  layout {d}  {d} bytes\n  head: ", .{ raw.class_id, raw.layout_version, raw.payload.len });
        for (head) |b| try out.print("{x:0>2}", .{b});
        try out.print("…\n", .{});
    } else if (eq(sub, "rename")) {
        const serial = std.fmt.parseInt(u64, it.next() orelse return out.print("usage: raw rename <serial> <title>\n", .{}), 10) catch
            return out.print("bad serial\n", .{});
        const title = std.mem.trim(u8, it.rest(), " ");
        const unquoted = if (title.len >= 2 and ((title[0] == '"' and title[title.len - 1] == '"') or (title[0] == '\'' and title[title.len - 1] == '\'')))
            title[1 .. title.len - 1]
        else
            title;
        if (unquoted.len == 0) return out.print("usage: raw rename <serial> <title>\n", .{});
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const raw = try tx.readRaw(serial);
        var card = try zom.codec.decode(model.Card, raw.payload, tx.arena());
        card.title = try tx.arena().dupe(u8, title);
        var payload: std.ArrayList(u8) = .empty;
        try zom.codec.encode(model.Card, tx.arena(), &card, &payload);
        // updateRaw demands the object's OWN class + layout exactly.
        try tx.updateRaw(serial, model.card_class_id, 2, payload.items);
        switch (try tx.commit()) {
            .committed => try out.print("renamed #{d} to '{s}' via updateRaw\n", .{ serial, title }),
            .conflict => try out.print("conflict — retry\n", .{}),
        }
    } else {
        try out.print("unknown raw command: {s}\n", .{sub});
    }
}

// ---------------------------------------------------------------------------
// Dynamic-value helpers
// ---------------------------------------------------------------------------

fn parseKind(s: []const u8) ?zom.DynamicValueKind {
    const map = .{
        .{ "bool", zom.DynamicValueKind.boolean },
        .{ "int", zom.DynamicValueKind.int_signed },
        .{ "uint", zom.DynamicValueKind.int_unsigned },
        .{ "text", zom.DynamicValueKind.text },
        .{ "decimal", zom.DynamicValueKind.decimal },
        .{ "date", zom.DynamicValueKind.date },
        .{ "time", zom.DynamicValueKind.time },
        .{ "timestamp", zom.DynamicValueKind.timestamp },
    };
    inline for (map) |e| {
        if (std.mem.eql(u8, s, e[0])) return e[1];
    }
    return null;
}

fn findDynamic(db: *zom.Database, name: []const u8) ?*const zom.DynamicPropertyDesc {
    for (db.registry.dynamic.items) |d| {
        if (std.mem.eql(u8, d.name, name)) return d;
    }
    return null;
}

fn parseDynamicValue(kind: zom.DynamicValueKind, s: []const u8, arena: std.mem.Allocator) !zom.Transaction.DynamicValue {
    return switch (kind) {
        .boolean => .{ .boolean = std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "1") },
        .int_signed => .{ .int = try std.fmt.parseInt(i64, s, 10) },
        .int_unsigned => .{ .uint = try std.fmt.parseInt(u64, s, 10) },
        .text => .{ .text = try arena.dupe(u8, s) },
        .decimal => blk: {
            // "12.50" → fixed-point units, scale 2.
            var units: i64 = 0;
            var frac: i64 = 0;
            if (std.mem.indexOfScalar(u8, s, '.')) |dot| {
                units = try std.fmt.parseInt(i64, s[0..dot], 10);
                const f = s[dot + 1 ..];
                if (f.len > 0) {
                    frac = try std.fmt.parseInt(i64, f, 10);
                    if (f.len == 1) frac *= 10;
                }
            } else {
                units = try std.fmt.parseInt(i64, s, 10);
            }
            break :blk .{ .decimal = units * 100 + frac };
        },
        .date => .{ .date = try std.fmt.parseInt(i64, s, 10) },
        .time => .{ .time = try std.fmt.parseInt(i64, s, 10) },
        .timestamp => .{ .timestamp = try std.fmt.parseInt(i64, s, 10) },
        .reference => .{ .text = try arena.dupe(u8, s) },
    };
}

fn formatDynamicValue(v: zom.Transaction.DynamicValue, arena: std.mem.Allocator) ![]const u8 {
    return switch (v) {
        .boolean => |b| try std.fmt.allocPrint(arena, "{}", .{b}),
        .int => |i| try std.fmt.allocPrint(arena, "{d}", .{i}),
        .uint => |u| try std.fmt.allocPrint(arena, "{d}", .{u}),
        .text => |t| try std.fmt.allocPrint(arena, "\"{s}\"", .{t}),
        .reference => |o| try std.fmt.allocPrint(arena, "ref#{d}", .{o.serial}),
        .decimal => |units| try std.fmt.allocPrint(arena, "{s}", .{zom.Decimal.fromUnits(units).format(2, try arena.alloc(u8, 24))}),
        .date => |ms| try std.fmt.allocPrint(arena, "{s}", .{zom.Date.fromMillis(ms).formatISO(try arena.alloc(u8, 16))}),
        .time => |ms| try std.fmt.allocPrint(arena, "{s}", .{zom.Time.fromMillis(ms).formatISO(try arena.alloc(u8, 16))}),
        .timestamp => |ms| try std.fmt.allocPrint(arena, "{s}", .{zom.TimeStamp.fromMillis(ms).formatISO(try arena.alloc(u8, 24))}),
    };
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

fn boolStr(b: bool) []const u8 {
    return if (b) "yes" else "no";
}

fn dbPathOf(db: *zom.Database) []const u8 {
    return db.path;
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
