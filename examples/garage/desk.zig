//! desk.zig — the garage console (remote client).
//!
//! Every command runs through RemoteTxn: subclass creates with assigned
//! tickets riding the create response, the polymorphic extent scan, the
//! inherited member-key dictionary, and the splice-safe odometer write.
//!
//! Run:  zom-garage desk [--host 127.0.0.1] [--port 8300] [--token HEX32]
//!                       [--exec "commands;…"]

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const model = @import("model.zig");
const serve = @import("serve.zig");

const ansi = struct {
    const bold = "\x1b[1m";
    const reset = "\x1b[0m";
};

const Desk = struct {
    client: *zom.Client,
    arena: std.mem.Allocator,
    out: *Io.Writer,
};

const c = struct {
    pub const read = @extern(*const fn (c_int, ?*anyopaque, usize) callconv(.c) isize, .{ .name = "read" });
};

pub fn run(io: Io, arena: std.mem.Allocator, args: []const []const u8) !void {
    var host: []const u8 = "127.0.0.1";
    var port: u16 = model.default_wire_port;
    var token = model.default_token;
    var exec: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--host") and i + 1 < args.len) {
            i += 1;
            host = args[i];
        } else if (std.mem.eql(u8, a, "--port") and i + 1 < args.len) {
            i += 1;
            port = std.fmt.parseInt(u16, args[i], 10) catch return error.BadFlag;
        } else if (std.mem.eql(u8, a, "--token") and i + 1 < args.len) {
            i += 1;
            token = serve.parseToken(args[i]) orelse return error.BadFlag;
        } else if (std.mem.eql(u8, a, "--exec") and i + 1 < args.len) {
            i += 1;
            exec = args[i];
        } else return error.BadFlag;
    }

    const client = zom.Client.connect(std.heap.page_allocator, host, port, token) catch {
        std.debug.print("cannot connect to authority at {s}:{d} — is the garage serving? (zom-garage serve)\n", .{ host, port });
        return;
    };
    defer client.close();

    var stdout_buffer: [8192]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;

    var desk = Desk{ .client = client, .arena = arena, .out = out };

    try printMasthead(out, host, port);

    if (exec) |script| {
        var it = std.mem.splitScalar(u8, script, ';');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " ");
            if (line.len == 0) continue;
            dispatch(&desk, line) catch |e| try out.print("error: {s}\n", .{@errorName(e)});
        }
        try out.flush();
        return;
    }

    var line_buf: [1024]u8 = undefined;
    while (true) {
        try out.print("\ngarage> ", .{});
        try out.flush();
        const line = readLine(&line_buf) orelse break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (eq(trimmed, "quit") or eq(trimmed, "q")) return;
        dispatch(&desk, trimmed) catch |e| try out.print("error: {s}\n", .{@errorName(e)});
        try out.flush();
    }
}

fn printMasthead(out: anytype, host: []const u8, port: u16) !void {
    try out.print(
        "{s}══════════════════════════════════════════════\n" ++
            "GARAGE · inheritance + remote wire face{s}\n" ++
            "══════════════════════════════════════════════{s}\n" ++
            "  authority: {s}:{d}   (type 'help')\n",
        .{ ansi.bold, ansi.reset, ansi.reset, host, port },
    );
}

fn printHelp(out: anytype) !void {
    try out.print(
        \\vehicles (everything through the wire — subclass payloads, shared ledger):
        \\  list                     the fleet: Cars and Bikes via one base-class
        \\                           extent scan, discriminated by payload
        \\  find <reg>               keyed lookup in the INHERITED dictionary
        \\  car <reg> <make> [seats] add a car (subclass create; ticket assigned
        \\                           from the shared per-fleet ledger)
        \\  bike <reg> <make> [cc]   add a bike
        \\  service <reg> <km>       odometer += km — splice write, subclass class id
        \\
        \\mechanics (the nullify side of delete):
        \\  mechanic <name>          hire a mechanic (joins the fleet's
        \\                           name-keyed ROSTER dictionary —
        \\                           duplicates rejected with duplicate_key)
        \\  roster                   the roster dictionary, name-keyed lookup
        \\  mechanics                all mechanics: vehicles naming each
        \\  assign <reg> <name>      mechanic takes the vehicle (ref splice)
        \\  dismiss <reg>            clear the vehicle's mechanic (null splice)
        \\  fire <name>              DELETE the mechanic — every vehicle's
        \\                           reference is silently cleared (.nullify)
        \\
        \\deleting (the asymmetry):
        \\  delete <reg>             delete a vehicle (nothing references
        \\                           vehicles — legal any time)
        \\  delete-fleet             delete the FLEET — rejected with
        \\                           DeleteRestricted while vehicles reference it
        \\  count                    vehicles in the fleet (inherited dictionary size)
        \\schema:
        \\  schema                   wire schema discovery (parent chains)
        \\housekeeping:
        \\  help | quit
        \\
    , .{});
}

fn dispatch(d: *Desk, line: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, line, " ");
    const cmd = it.next() orelse return;
    const out = d.out;

    if (eq(cmd, "help")) {
        try printHelp(out);
    } else if (eq(cmd, "list")) {
        try cmdList(d);
    } else if (eq(cmd, "find")) {
        const reg = it.next() orelse {
            try out.print("usage: find <reg>\n", .{});
            return;
        };
        try cmdFind(d, reg);
    } else if (eq(cmd, "car")) {
        const reg = it.next() orelse {
            try out.print("usage: car <reg> <make> [seats]\n", .{});
            return;
        };
        const make = it.next() orelse {
            try out.print("usage: car <reg> <make> [seats]\n", .{});
            return;
        };
        var seats: i64 = 5;
        if (it.next()) |s| seats = std.fmt.parseInt(i64, s, 10) catch -1;
        if (seats < 1 or seats > 9) {
            try out.print("seats must be 1-9\n", .{});
            return;
        }
        try cmdAdd(d, .car, reg, make, seats);
    } else if (eq(cmd, "bike")) {
        const reg = it.next() orelse {
            try out.print("usage: bike <reg> <make> [cc]\n", .{});
            return;
        };
        const make = it.next() orelse {
            try out.print("usage: bike <reg> <make> [cc]\n", .{});
            return;
        };
        var cc: i64 = 650;
        if (it.next()) |s| cc = std.fmt.parseInt(i64, s, 10) catch -1;
        if (cc < 50 or cc > 2500) {
            try out.print("cc must be 50-2500\n", .{});
            return;
        }
        try cmdAdd(d, .bike, reg, make, cc);
    } else if (eq(cmd, "service")) {
        const reg = it.next() orelse {
            try out.print("usage: service <reg> <km>\n", .{});
            return;
        };
        const km_s = it.next() orelse {
            try out.print("usage: service <reg> <km>\n", .{});
            return;
        };
        const km = std.fmt.parseInt(i64, km_s, 10) catch {
            try out.print("km must be a number\n", .{});
            return;
        };
        if (km < 0 or km > 100_000) {
            try out.print("km must be 0-100000\n", .{});
            return;
        }
        try cmdService(d, reg, km);
    } else if (eq(cmd, "mechanic")) {
        const name = it.next() orelse {
            try out.print("usage: mechanic <name>\n", .{});
            return;
        };
        const outcome = try model.addMechanic(d.client, d.arena, name);
        switch (outcome) {
            .added => |serial| try out.print("  hired {s} (serial {d}) — roster row added\n", .{ name, serial }),
            .duplicate_name => try out.print("  rejected: a mechanic named {s} is already on the roster (duplicate_key)\n", .{name}),
            .conflict_exhausted => try out.print("the desk is busy — try again\n", .{}),
        }
    } else if (eq(cmd, "roster")) {
        try cmdRoster(d);
    } else if (eq(cmd, "mechanics")) {
        try cmdMechanics(d);
    } else if (eq(cmd, "assign")) {
        const reg = it.next() orelse {
            try out.print("usage: assign <reg> <name>\n", .{});
            return;
        };
        const name = it.next() orelse {
            try out.print("usage: assign <reg> <name>\n", .{});
            return;
        };
        try cmdAssign(d, reg, name);
    } else if (eq(cmd, "dismiss")) {
        const reg = it.next() orelse {
            try out.print("usage: dismiss <reg>\n", .{});
            return;
        };
        try cmdAssignSerial(d, reg, 0);
    } else if (eq(cmd, "fire")) {
        const name = it.next() orelse {
            try out.print("usage: fire <name>\n", .{});
            return;
        };
        const outcome = try model.deleteMechanic(d.client, d.arena, name);
        switch (outcome) {
            .deleted => |n| try out.print("  {s} is gone — {d} vehicle reference(s) cleared by .nullify\n", .{ name, n }),
            .no_mechanic => try out.print("no mechanic '{s}'\n", .{name}),
            .conflict_exhausted => try out.print("the desk is busy — try again\n", .{}),
        }
    } else if (eq(cmd, "delete")) {
        const reg = it.next() orelse {
            try out.print("usage: delete <reg>\n", .{});
            return;
        };
        const outcome = try model.deleteVehicle(d.client, reg);
        switch (outcome) {
            .deleted => try out.print("  deleted {s} (dictionary row gone with it)\n", .{reg}),
            .no_vehicle => try out.print("no vehicle '{s}'\n", .{reg}),
            .conflict_exhausted => try out.print("the desk is busy — try again\n", .{}),
        }
    } else if (eq(cmd, "delete-fleet")) {
        const ok = try model.tryDeleteFleet(d.client);
        if (ok) {
            try out.print("  fleet deleted\n", .{});
        } else {
            try out.print("  rejected: vehicles still reference the fleet (.restrict — DeleteRestricted)\n", .{});
        }
    } else if (eq(cmd, "count")) {
        const tx = try d.client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const n = try model.fleetCount(tx);
        try out.print("{d} vehicle(s) in the fleet\n", .{n});
    } else if (eq(cmd, "schema")) {
        try cmdSchema(d);
    } else {
        try out.print("unknown command '{s}' — try 'help'\n", .{cmd});
    }
}

fn cmdList(d: *Desk) !void {
    const tx = try d.client.begin(.read_only);
    defer _ = tx.commit(null) catch {};
    const vehicles = try model.listVehicles(tx, d.arena);
    if (vehicles.len == 0) {
        try d.out.print("the fleet is empty\n", .{});
        return;
    }
    for (vehicles) |v| {
        const kind_bit = if (v.kind == .car)
            std.fmt.allocPrint(d.arena, ", {d} seats", .{v.seats}) catch ""
        else
            std.fmt.allocPrint(d.arena, ", {d} cc", .{v.cc}) catch "";
        const mech_bit = if (v.mechanic != 0)
            std.fmt.allocPrint(d.arena, ", mech #{d}\n", .{v.mechanic}) catch "\n"
        else
            "\n";
        try d.out.print("  #{d} [{s}] {s} {s}  odo {d} km{s}{s}", .{
            v.ticket, @tagName(v.kind), v.make, v.reg, v.odo_km, kind_bit, mech_bit,
        });
    }
}

fn cmdFind(d: *Desk, reg: []const u8) !void {
    const tx = try d.client.begin(.read_only);
    defer _ = tx.commit(null) catch {};
    const v = (try model.findByReg(tx, d.arena, reg)) orelse {
        try d.out.print("no vehicle '{s}'\n", .{reg});
        return;
    };
    switch (v.kind) {
        .car => try d.out.print("  #{d} [car] {s} {s}  odo {d} km, {d} seats\n", .{ v.ticket, v.make, v.reg, v.odo_km, v.seats }),
        .bike => try d.out.print("  #{d} [bike] {s} {s}  odo {d} km, {d} cc\n", .{ v.ticket, v.make, v.reg, v.odo_km, v.cc }),
    }
}

fn cmdAdd(d: *Desk, comptime kind: model.Kind, reg: []const u8, make: []const u8, extra: i64) !void {
    const outcome = switch (kind) {
        .car => try model.addCar(d.client, d.arena, reg, make, extra, 0),
        .bike => try model.addBike(d.client, d.arena, reg, make, extra, 0),
    };
    switch (outcome) {
        .added => |a| try d.out.print("  added {s} {s} — ticket #{d} (serial {d})\n", .{ @tagName(kind), reg, a.ticket, a.serial }),
        .rejected => |reason| try d.out.print("  rejected: {s}\n", .{reason}),
        .conflict_exhausted => try d.out.print("  the ledger is busy — try again\n", .{}),
    }
}

fn cmdService(d: *Desk, reg: []const u8, km: i64) !void {
    const outcome = try model.serviceVehicle(d.client, d.arena, reg, km);
    switch (outcome) {
        .done => |res| {
            try d.out.print("  {s}: odo {d} -> {d} km (write spliced into the {s} payload)\n", .{
                reg, res.old_odo, res.new_odo, @tagName(res.kind),
            });
        },
        .no_vehicle => try d.out.print("no vehicle '{s}'\n", .{reg}),
        .conflict_exhausted => try d.out.print("the desk is busy — try again\n", .{}),
    }
}

fn cmdMechanics(d: *Desk) !void {
    const tx = try d.client.begin(.read_only);
    defer _ = tx.commit(null) catch {};
    const mechanics = try model.listMechanics(tx, d.arena);
    if (mechanics.len == 0) {
        try d.out.print("no mechanics hired\n", .{});
        return;
    }
    for (mechanics) |m| {
        try d.out.print("  {s} (serial {d}) — {d} vehicle(s)\n", .{ m.name, m.serial, m.vehicles });
    }
}

/// Resolve a mechanic name to a serial — through the ROSTER DICTIONARY
/// (the nullify-side member-key lookup), falling back to the extent
/// scan only when the name misses (e.g. pre-roster databases).
fn cmdAssign(d: *Desk, reg: []const u8, name: []const u8) !void {
    var mech: u64 = 0;
    {
        const tx = try d.client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        mech = try model.findMechanic(tx, name);
    }
    if (mech == 0) {
        try d.out.print("no mechanic '{s}' on the roster\n", .{name});
        return;
    }
    try cmdAssignSerial(d, reg, mech);
}

/// The roster dictionary, name-keyed: every mechanic on the roster in
/// serial order, with their live vehicle count.
fn cmdRoster(d: *Desk) !void {
    const tx = try d.client.begin(.read_only);
    defer _ = tx.commit(null) catch {};
    const mechanics = try model.listMechanics(tx, d.arena);
    if (mechanics.len == 0) {
        try d.out.print("roster is empty\n", .{});
        return;
    }
    for (mechanics) |m| {
        const serial = try model.findMechanic(tx, m.name);
        try d.out.print("  {s} (serial {d}) — {d} vehicle(s)\n", .{ m.name, serial, m.vehicles });
    }
}

fn cmdAssignSerial(d: *Desk, reg: []const u8, mech: u64) !void {
    const outcome = try model.assignMechanic(d.client, d.arena, reg, mech);
    switch (outcome) {
        .done => {
            if (mech == 0) {
                try d.out.print("  {s}: mechanic cleared\n", .{reg});
            } else {
                try d.out.print("  {s}: assigned (reference spliced into the payload)\n", .{reg});
            }
        },
        .no_vehicle => try d.out.print("no vehicle '{s}'\n", .{reg}),
        .conflict_exhausted => try d.out.print("the desk is busy — try again\n", .{}),
    }
}

fn cmdSchema(d: *Desk) !void {
    const schema = try d.client.getSchema();
    try d.out.print("{d} class(es), {d} dynamic propert(ies)\n", .{ schema.classes.len, schema.dynamic.len });
    for (schema.classes) |cls| {
        if (cls.parent_class_id == 0) {
            try d.out.print("  class {d} (layout {d})\n", .{ cls.class_id, cls.layout_version });
        } else {
            try d.out.print("  class {d} (layout {d}) inherits {d}\n", .{ cls.class_id, cls.layout_version, cls.parent_class_id });
        }
    }
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn readLine(buf: []u8) ?[]const u8 {
    var n: usize = 0;
    while (n < buf.len) {
        const r = c.read(0, buf[n..].ptr, 1);
        if (r <= 0) return if (n == 0) null else buf[0..n];
        const ch = buf[n];
        if (ch == '\n' or ch == '\r') return buf[0..n];
        n += 1;
    }
    return buf;
}
