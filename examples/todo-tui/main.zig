//! todo-tui — an interactive terminal task manager on the jom runtime.
//!
//! Demonstrates (embedded mode): typed classes, cascade deletion,
//! member-key dictionaries, transactions, freeze, roots, and the event
//! log. Run `zig build run-todo` and type `help`.

const std = @import("std");
const Io = std.Io;
const jom = @import("jom");
const Ref = jom.Ref;

// ---------------------------------------------------------------------------
// Model: Project owns Tasks (cascade); tasks indexed by priority.
// ---------------------------------------------------------------------------

const Project = struct {
    pub const jom = .{
        .class_id = 20001,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .created_ms = 2 },
    };
    name: []const u8,
    created_ms: i64,
};

const Task = struct {
    pub const jom = .{
        .class_id = 20002,
        .layout_version = 1,
        .property_ids = .{ .title = 1, .priority = 2, .done = 3, .project = 4 },
        .relationships = .{
            .project = .{
                .id = 100,
                .cardinality = .one_to_many,
                .on_delete = .cascade,
                .member_key = .{ .field = .priority, .unique = false },
            },
        },
    };
    title: []const u8,
    priority: i64,
    done: bool = false,
    project: ?Ref(Project) = null,
};

const App = struct {
    alloc: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    db: *jom.Database,
    session: jom.Session,
    db_path: [:0]const u8,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena: std.mem.Allocator = init.arena.allocator();
    const home = homeDir(arena) catch "/tmp";
    const db_path = try std.fmt.allocPrintSentinel(arena, "{s}/.todo-tui.db", .{home}, 0);

    const db = try jom.Database.open(std.heap.page_allocator, db_path, .{});
    defer db.close();
    try db.registerClass(Project);
    try db.registerClass(Task);

    var stdout_buffer: [4096]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;

    var app = App{
        .alloc = arena,
        .io = io,
        .out = out,
        .db = db,
        .session = db.session(),
        .db_path = db_path,
    };
    defer app.session.deinit();

    try printBanner(out, &app);

    // Line-oriented REPL (byte-at-a-time stdin: robust with pipes).
    var line_buf: [1024]u8 = undefined;
    while (true) {
        try out.print("\n> ", .{});
        try out.flush();
        const line = readLine(&line_buf) orelse break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        var it = std.mem.tokenizeAny(u8, trimmed, " ");
        const cmd = it.next() orelse continue;
        const arg = it.rest();

        if (eq(cmd, "help")) {
            printHelp(out) catch {};
        } else if (eq(cmd, "new")) {
            cmdNewProject(&app, arg) catch |e| printCmdError(out, "new", e);
        } else if (eq(cmd, "add")) {
            cmdAddTask(&app, arg) catch |e| printCmdError(out, "add", e);
        } else if (eq(cmd, "list")) {
            cmdList(&app) catch |e| printCmdError(out, "list", e);
        } else if (eq(cmd, "done")) {
            cmdDone(&app, arg) catch |e| printCmdError(out, "done", e);
        } else if (eq(cmd, "freeze")) {
            cmdFreeze(&app, arg) catch |e| printCmdError(out, "freeze", e);
        } else if (eq(cmd, "rm")) {
            cmdRemoveProject(&app, arg) catch |e| printCmdError(out, "rm", e);
        } else if (eq(cmd, "stats")) {
            cmdStats(&app) catch |e| printCmdError(out, "stats", e);
        } else if (eq(cmd, "quit") or eq(cmd, "q")) {
            try out.print("bye.\n", .{});
            try out.flush();
            return;
        } else {
            try out.print("unknown command: {s} (try help)\n", .{cmd});
        }
        try out.flush();
    }
}

const c_read = @extern(*const fn (c_int, [*]u8, usize) callconv(.c) isize, .{ .name = "read" });

/// Read one line from stdin (blocking; null on EOF).
fn readLine(buf: []u8) ?[]const u8 {
    var len: usize = 0;
    while (len < buf.len) {
        var byte: [1]u8 = undefined;
        const n = c_read(0, &byte, 1);
        if (n <= 0) return if (len > 0) buf[0..len] else null;
        if (byte[0] == '\n') return buf[0..len];
        buf[len] = byte[0];
        len += 1;
    }
    return buf[0..len];
}

fn printCmdError(out: *Io.Writer, cmd: []const u8, e: anyerror) void {
    out.print("{s}: {s}\n", .{ cmd, @errorName(e) }) catch {};
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn homeDir(alloc: std.mem.Allocator) ![]const u8 {
    const home = std.c.getenv("HOME");
    if (home) |h| return std.mem.sliceTo(h, 0);
    return try alloc.dupe(u8, "/tmp");
}

fn printBanner(out: *Io.Writer, app: *App) !void {
    try out.print(
        \\╔══════════════════════════════════════════════╗
        \\║  todo-tui — jom managed-object task manager  ║
        \\╚══════════════════════════════════════════════╝
        \\
    , .{});
    try out.print("db: {s}\n", .{app.db_path});
    const info = try app.db.inspect();
    try out.print("objects: {d}   commits: {d}   incarnation: {d}\n", .{ info.objects, info.commit_seq, info.incarnation });
    try out.print("type 'help' for commands\n", .{});
}

fn printHelp(out: *Io.Writer) !void {
    try out.print(
        \\commands:
        \\  new <name>          create a project
        \\  add <name> <prio> <title...>   add a task (priority 1-5)
        \\  list                show projects with their tasks (by priority)
        \\  done <prio>         mark the task with this priority done
        \\  freeze <prio>       freeze a completed task (immutable)
        \\  rm <name>           delete a project (cascades its tasks)
        \\  stats               database statistics
        \\  quit                exit
        \\
    , .{});
}

fn cmdNewProject(app: *App, name: []const u8) !void {
    if (name.len == 0) return app.out.print("usage: new <name>\n", .{});
    var tx = try app.session.begin(.read_write);
    defer tx.deinit();
    const now: i64 = @intCast(@divTrunc(jom.monotonicNanos(), std.time.ns_per_ms));
    const p = try tx.create(Project, .{ .name = try tx_alloc(app, tx, name), .created_ms = now });
    try tx.setRoot("last-project", p);
    const seq = switch (try tx.commit()) {
        .committed => |c| c.commit_sequence,
        .conflict => return app.out.print("conflict\n", .{}),
    };
    try app.out.print("created project '{s}' (serial {d}, commit {d})\n", .{ name, p.oid.serial, seq });
}

/// Copy a string into the process-lifetime arena so it survives past the
/// stdin buffer that holds the user's input line.
fn tx_alloc(app: *App, tx: anytype, s: []const u8) ![]const u8 {
    _ = tx;
    return try app.alloc.dupe(u8, s);
}

fn cmdAddTask(app: *App, arg: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, arg, " ");
    const project_name = it.next() orelse return app.out.print("usage: add <project> <prio> <title...>\n", .{});
    const prio_s = it.next() orelse return app.out.print("usage: add <project> <prio> <title...>\n", .{});
    const title = std.mem.trim(u8, it.rest(), " ");
    if (title.len == 0) return app.out.print("usage: add <project> <prio> <title...>\n", .{});
    const priority = std.fmt.parseInt(i64, prio_s, 10) catch return app.out.print("priority must be a number\n", .{});

    var tx = try app.session.begin(.read_write);
    defer tx.deinit();

    // Find the project by name through its root.
    const proj = (try tx.getRoot(Project, "last-project"));
    var target: ?Ref(Project) = null;
    if (proj) |p| {
        if (std.mem.eql(u8, try tx.get(p, .name), project_name)) target = p;
    }
    if (target == null) return app.out.print("project '{s}' not found (create it with: new {s})\n", .{ project_name, project_name });

    const t = try tx.create(Task, .{ .title = title, .priority = priority, .project = target });
    const seq = switch (try tx.commit()) {
        .committed => |c| c.commit_sequence,
        .conflict => return app.out.print("conflict\n", .{}),
    };
    try app.out.print("added '{s}' (prio {d}, serial {d}, commit {d})\n", .{ title, priority, t.oid.serial, seq });
}

fn cmdList(app: *App) !void {
    var tx = try app.session.begin(.read_only);
    defer tx.deinit();

    const proj = (try tx.getRoot(Project, "last-project")) orelse {
        try app.out.print("no projects yet — try: new myproject\n", .{});
        return;
    };
    const name = try tx.get(proj, .name);
    try app.out.print("\n{s}\n", .{name});
    try app.out.print("{s}\n", .{"─────────────────────────────────────────"});

    // Member-key dictionary: tasks indexed by priority, ascending.
    var it = try tx.mkIter(proj, Task, .project);
    var count: u64 = 0;
    while (it.next()) |entry| {
        const done = try tx.get(entry.member, .done);
        const title = try tx.get(entry.member, .title);
        const mark: []const u8 = if (done) "✔" else " ";
        try app.out.print("  [{s}] #{d}  {s}\n", .{ mark, entry.key, title });
        count += 1;
    }
    if (count == 0) try app.out.print("  (no tasks — try: add {s} 1 first task)\n", .{name});
    try app.out.print("  {d} task(s), ordered by priority (member-key dictionary)\n", .{count});
    _ = try tx.commit();
}

fn cmdDone(app: *App, prio_s: []const u8) !void {
    const priority = std.fmt.parseInt(i64, prio_s, 10) catch return app.out.print("usage: done <prio>\n", .{});
    var tx = try app.session.begin(.read_write);
    defer tx.deinit();
    const proj = (try tx.getRoot(Project, "last-project")) orelse return app.out.print("no project\n", .{});
    const task = (try tx.mkGet(proj, Task, .project, priority)) orelse {
        return app.out.print("no task with priority {d}\n", .{priority});
    };
    const title = try tx.get(task, .title);
    try tx.set(task, .done, true);
    _ = switch (try tx.commit()) {
        .committed => try app.out.print("done: '{s}'\n", .{title}),
        .conflict => try app.out.print("conflict\n", .{}),
    };
}

fn cmdFreeze(app: *App, prio_s: []const u8) !void {
    const priority = std.fmt.parseInt(i64, prio_s, 10) catch return app.out.print("usage: freeze <prio>\n", .{});
    var tx = try app.session.begin(.read_write);
    defer tx.deinit();
    const proj = (try tx.getRoot(Project, "last-project")) orelse return app.out.print("no project\n", .{});
    const task = (try tx.mkGet(proj, Task, .project, priority)) orelse {
        return app.out.print("no task with priority {d}\n", .{priority});
    };
    try tx.freeze(task);
    _ = switch (try tx.commit()) {
        .committed => try app.out.print("frozen (immutable until thaw; try 'done {d}' now)\n", .{priority}),
        .conflict => try app.out.print("conflict\n", .{}),
    };
    // Demonstrate the rejection:
    var tx2 = try app.session.begin(.read_write);
    defer tx2.deinit();
    tx2.set(task, .done, false) catch |err| {
        if (err == error.ImmutableViolation) {
            try app.out.print("  → mutation rejected: ImmutableViolation ✓\n", .{});
        }
        return;
    };
    try app.out.print("  (unexpected: mutation succeeded)\n", .{});
}

fn cmdRemoveProject(app: *App, name: []const u8) !void {
    var tx = try app.session.begin(.read_write);
    defer tx.deinit();
    const proj = (try tx.getRoot(Project, "last-project")) orelse return app.out.print("no project\n", .{});
    if (!std.mem.eql(u8, try tx.get(proj, .name), name)) {
        return app.out.print("project '{s}' not found\n", .{name});
    }
    const n = try tx.inverseCount(proj, Task, .project);
    try tx.delete(proj); // cascade removes all owned tasks atomically
    const seq = switch (try tx.commit()) {
        .committed => |c| c.commit_sequence,
        .conflict => return app.out.print("conflict\n", .{}),
    };
    try app.out.print("deleted '{s}' and cascaded {d} task(s) (commit {d})\n", .{ name, n, seq });
}

fn cmdStats(app: *App) !void {
    const info = try app.db.inspect();
    try app.out.print(
        \\objects:          {d}
        \\collections:      {d}
        \\reference edges:  {d}
        \\commit sequence:  {d}
        \\incarnation:      {d}
        \\event log:        {s}.events.log
        \\
    , .{ info.objects, info.collections, info.reference_edges, info.commit_seq, info.incarnation, app.db_path });
}
