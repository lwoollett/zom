//! zom-repair — operator CLI for the wire repair face (protocol v16).
//!
//! Plans and applies server-derived repairs against a running zom
//! authority WITHOUT writing Zig: the client sends only the backup
//! decision (waiver bit); the plan is always regenerated server-side
//! from the authority's own certifier pass ("Security model":
//! a client-supplied action list is never accepted).
//!
//! The server must have its remote-repair gate open
//! (`Server.allow_remote_repair = true`) — the trust boundary is the
//! operator's server-side grant, default CLOSED.
//!
//! usage:
//!   zom-repair --host H --port P --token HEX32 plan
//!   zom-repair --host H --port P --token HEX32 apply [--no-backup]
//!   (either subcommand may take --json for machine-readable output)

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");

const usage =
    \\zom-repair — drive the wire repair face against a running authority
    \\
    \\usage:
    \\  zom-repair [--host H] [--port P] [--token HEX32] plan [--json]
    \\  zom-repair [--host H] [--port P] [--token HEX32] apply [--no-backup] [--json]
    \\
    \\  plan             dry run: print the server's repair actions and
    \\                   refused problems; touches nothing
    \\  apply            regenerate + apply the server-side plan (a
    \\                   backup lands on <db>.repair.bak unless
    \\                   --no-backup is given)
    \\  --json           machine-readable output (one JSON object on
    \\                   stdout; scripts should check the exit code)
    \\
    \\The authority must have allow_remote_repair enabled or every
    \\request is refused with permission_denied.
    \\
;

fn parseToken(s: []const u8) ?[16]u8 {
    if (s.len != 32) return null;
    var out: [16]u8 = undefined;
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        out[i] = std.fmt.parseInt(u8, s[i * 2 ..][0..2], 16) catch return null;
    }
    return out;
}

fn fmtAction(arena: std.mem.Allocator, action: zom.RepairAction) ![]const u8 {
    return switch (action) {
        .rebuild_membership => |serial| try std.fmt.allocPrint(arena, "rebuild_membership collection {d}", .{serial}),
        .rebuild_member_key => |mk| try std.fmt.allocPrint(arena, "rebuild_member_key rel={d} member={d}", .{ mk.relationship_id, mk.member_serial }),
        .insert_edge => |e| try std.fmt.allocPrint(arena, "insert_edge {d}.[{d}/rel {d}]->{d}", .{ e.from_serial, e.property_id, e.relationship_id, e.to_serial }),
        .delete_edge => |e| try std.fmt.allocPrint(arena, "delete_edge {d}.[{d}/rel {d}]->{d}", .{ e.from_serial, e.property_id, e.relationship_id, e.to_serial }),
        .clear_collection_owner => |serial| try std.fmt.allocPrint(arena, "clear_collection_owner collection {d}", .{serial}),
        .set_collection_owner => |sc| try std.fmt.allocPrint(arena, "set_collection_owner collection {d} owner {d} (prop {d})", .{ sc.collection_serial, sc.owner_serial, sc.property_id }),
    };
}

fn fmtRefusal(arena: std.mem.Allocator, r: zom.RepairRefusal) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s} serial={d}{s}{s}", .{
        @tagName(r.kind), r.serial,
        if (r.detail.len > 0) " — " else "",
        r.detail,
    });
}

/// JSON face lives in `diagnostics/repair.zig` (shared with the runtime
/// so tests and any consumer emit the SAME bytes): `planJson`,
/// `outcomeJson`, `actionJson`, `refusalJson`. The CLI owns I/O, exit
/// codes, and the prose face only.

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena: std.mem.Allocator = init.arena.allocator();

    var host: []const u8 = "127.0.0.1";
    var port: u16 = 8300;
    var token: [16]u8 = @splat(0x67);
    var mode: []const u8 = "";
    var no_backup = false;
    var as_json = false;

    var args: [64][]const u8 = undefined;
    var nargs: usize = 0;
    {
        var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
        defer it.deinit();
        _ = it.next(); // argv[0]
        while (it.next()) |a| {
            if (nargs < args.len) {
                args[nargs] = a;
                nargs += 1;
            }
        }
    }

    var i: usize = 0;
    while (i < nargs) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--host") and i + 1 < nargs) {
            i += 1;
            host = args[i];
        } else if (std.mem.eql(u8, a, "--port") and i + 1 < nargs) {
            i += 1;
            port = std.fmt.parseInt(u16, args[i], 10) catch return error.BadFlag;
        } else if (std.mem.eql(u8, a, "--token") and i + 1 < nargs) {
            i += 1;
            token = parseToken(args[i]) orelse return error.BadFlag;
        } else if (std.mem.eql(u8, a, "plan") or std.mem.eql(u8, a, "apply")) {
            mode = a;
        } else if (std.mem.eql(u8, a, "--no-backup")) {
            no_backup = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            as_json = true;
        } else {
            try printUsageStderr(io);
            return error.Usage;
        }
    }

    var stdout_buffer: [8192]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;

    if (mode.len == 0) {
        try printUsageStderr(io);
        try out.flush();
        return;
    }

    const client = zom.Client.connect(std.heap.page_allocator, host, port, token) catch {
        if (as_json) {
            try out.print("{{\"error\":\"connect_failed\",\"host\":{s},\"port\":{d}}}\n", .{
                try zom.repairJsonString(arena, host), port,
            });
            try out.flush();
            std.process.exit(2);
        }
        try out.print("cannot connect to the authority at {s}:{d} — is it serving with allow_remote_repair?\n", .{ host, port });
        try out.flush();
        return;
    };
    defer client.close();

    if (std.mem.eql(u8, mode, "plan")) {
        const plan = client.repairPlan() catch |err| {
            // Gate closed (permission_denied) and transport errors are
            // the scriptable failure modes: in --json they come back as
            // ONE error object with a non-zero exit — never a stack trace.
            if (as_json) {
                try out.print("{{\"error\":{s}}}\n", .{try zom.repairJsonString(arena, @errorName(err))});
                try out.flush();
                std.process.exit(2);
            }
            return err;
        };
        if (as_json) {
            // Machine-readable: one JSON object, nothing else on stdout.
            try out.print("{s}\n", .{try zom.repairPlanJson(arena, plan.actions, plan.refusals)});
            try out.flush();
            // Non-zero actions are the normal "work found" case, not a
            // failure — exit 0; a script filters on the actions array.
            return;
        }
        try out.print("{d} action(s), {d} refused problem(s)\n", .{ plan.actions.len, plan.refusals.len });
        for (plan.actions) |action| {
            const line = try fmtAction(arena, action);
            try out.print("  + {s}\n", .{line});
        }
        for (plan.refusals) |r| {
            const line = try fmtRefusal(arena, r);
            try out.print("  ! REFUSED {s}\n", .{line});
        }
        try out.flush();
        return;
    }

    if (std.mem.eql(u8, mode, "apply")) {
        const outcome = client.repairApply(no_backup) catch |err| {
            if (as_json) {
                try out.print("{{\"error\":{s}}}\n", .{try zom.repairJsonString(arena, @errorName(err))});
                try out.flush();
                std.process.exit(2);
            }
            return err;
        };
        if (as_json) {
            try out.print("{s}\n", .{try zom.repairOutcomeJson(arena, outcome.applied, outcome.waiver_used, outcome.actions, outcome.problems)});
            try out.flush();
            return;
        }
        try out.print("applied {d} action(s){s}; {d} leftover problem(s) (refused)\n", .{
            outcome.applied,
            if (outcome.waiver_used) " [NO-BACKUP WAIVER]" else " [backup written]",
            outcome.problems.len,
        });
        for (outcome.actions) |action| {
            const line = try fmtAction(arena, action);
            try out.print("  + {s}\n", .{line});
        }
        for (outcome.problems) |r| {
            const line = try fmtRefusal(arena, r);
            try out.print("  ! {s}\n", .{line});
        }
        try out.flush();
        return;
    }

    try printUsageStderr(io);
    try out.flush();
}

fn printUsageStderr(io: Io) !void {
    var buf: [1024]u8 = undefined;
    var few: Io.File.Writer = .init(.stderr(), io, &buf);
    try few.interface.print("{s}", .{usage});
    try few.interface.flush();
}
