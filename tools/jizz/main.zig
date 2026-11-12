//! zom-jizz — JIZZ, the JADE Interpreter for Zig Zom: the runtime-
//! facsimile host (Stages 1-2). Loads a `.scm`, registers descriptor-
//! defined classes, drives objects through the raw face, and executes
//! method bodies (`call Class.method`) through the interpreter.
//! Formerly zom-scmshell; same surface:
//! load a JADE `.scm` at runtime, register its schema as descriptor
//! classes, and drive objects headless (create/get/set/list/find/del,
//! certifier) through the raw face.
//!
//!   zom-jizz <schema.scm> [--db path] [--exec "cmd; cmd; ..."]
//!
//! Without --exec it reads commands from stdin (one per line). The
//! transaction is implicit: the first command opens a read-write
//! transaction; `commit`/`rollback` close it (uncommitted work rolls
//! back at quit). Reference values are `@<serial>`, `@root`, or
//! `@last`.

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
const serve_mod = @import("serve.zig");

const usage =
    \\usage: zom-jizz <schema.scm> [--db <path>] [--exec "cmd; cmd; ..."]
    \\commands:
    \\  classes | props <Class> | decisions
    \\  create <Class> [k=v ...]     values: "text" | 123 | @serial/@root/@last | true/false
    \\  get <serial> | list <Class> | find <Class> k=v | del <serial>
    \\  set <serial> [k=v ...]
    \\  commit | rollback | certify | quit
    \\
;

/// Host file reader for parseFile (data XMLs beside the schema).
fn readScriptFile(path: []const u8, alloc: std.mem.Allocator) anyerror![]const u8 {
    const io = host_io orelse return error.NoIo;
    return std.Io.Dir.cwd().readFileAlloc(io.*, path, alloc, .limited(16 << 20));
}

const Shell = struct {
    arena: std.mem.Allocator,
    db: *zom.Database,
    session: zom.Session,
    tx: ?zom.Transaction = null,
    by_name: std.StringHashMapUnmanaged(u64) = .empty,
    decisions: zom.scm.map.Decisions = .{},
    schema: *const zom.scm.ir.Schema,
    classes: []const zom.DynamicClassDesc = &.{},
    controller: []const u8 = "",
    scm_dir: []const u8 = "",
    root_serial: u64 = 0,
    last_serial: u64 = 0,
    /// begin/end bracket: transient sweep suppressed until `end`.
    suppress_sweep: bool = false,
    out: *Io.Writer,

    fn ensureTx(self: *Shell) !*zom.Transaction {
        if (self.tx == null) self.tx = try self.session.begin(.read_write);
        return &self.tx.?;
    }

    fn endTx(self: *Shell) void {
        if (self.tx) |*t| {
            t.deinit();
            self.tx = null;
        }
    }
};

var host_io: ?*std.Io = null;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    var args: [16][]const u8 = undefined;
    var nargs: usize = 0;
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer it.deinit();
    _ = it.next(); // argv[0]
    while (it.next()) |a| {
        if (nargs >= args.len) break;
        args[nargs] = a;
        nargs += 1;
    }

    var stdout_buffer: [1 << 16]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;
    var stderr_buffer: [4096]u8 = undefined;
    var few: std.Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const err_out = &few.interface;

    if (nargs < 1) {
        try out.print("{s}", .{usage});
        try out.flush();
        return;
    }
    host_io = @constCast(&io);
    const scm_path = args[0];
    var db_path: []const u8 = "jizz.db";
    var exec_script: ?[]const u8 = null;
    var serve_dir: ?[]const u8 = null;
    var emit_forms: ?[]const u8 = null;
    var serve_port: u16 = 8123;
    var i: usize = 1;
    while (i < nargs) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--db") and i + 1 < nargs) {
            i += 1;
            db_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--dump-parse")) {
            zom.scm.interp.debug_parse = true;
        } else if (std.mem.eql(u8, args[i], "--exec") and i + 1 < nargs) {
            i += 1;
            exec_script = args[i];
        } else if (std.mem.eql(u8, args[i], "--serve") and i + 1 < nargs) {
            i += 1;
            serve_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--port") and i + 1 < nargs) {
            i += 1;
            serve_port = std.fmt.parseInt(u16, args[i], 10) catch 8123;
        } else if (std.mem.eql(u8, args[i], "--emit-forms") and i + 1 < nargs) {
            i += 1;
            emit_forms = args[i];
        }
    }

    // Parse + load the schema (serve mode registers the web layer).
    // Multiple .scm positional paths MERGE (the converter's emit rule:
    // the first schema dominates on clashes).
    const src = try std.Io.Dir.cwd().readFileAlloc(io, scm_path, arena, Io.Limit.limited(64 << 20));
    var schema = zom.scm.parse.parse(arena, scm_path, src) catch {
        try err_out.print("jizz: parse failed: {s}\n", .{zom.scm.parse.last_error});
        try err_out.flush();
        return error.ParseFailed;
    };
    {
        var mi: usize = 1;
        while (mi < nargs) : (mi += 1) {
            if (std.mem.endsWith(u8, args[mi], ".scm")) {
                const msrc = std.Io.Dir.cwd().readFileAlloc(io, args[mi], arena, Io.Limit.limited(64 << 20)) catch continue;
                const more = zom.scm.parse.parse(arena, args[mi], msrc) catch {
                    try err_out.print("jizz: parse failed: {s}\n", .{zom.scm.parse.last_error});
                    try err_out.flush();
                    return error.ParseFailed;
                };
                schema = try zom.scm.ir.merge(arena, schema, more);
            }
        }
    }
    // Sibling .ddx form exports: same basename as each .scm (the
    // JADE round-trip convention). Parsed once, shared by serve mode
    // (/forms pages) and --emit-forms.
    var ddx_doc = zom.scm.ddx.Doc{};
    // Class chains for form inheritance may live in schemas the
    // serving chain doesn't merge (the View schema) — parse each
    // discovered .ddx's sibling .scm into a LOOKUP-ONLY schema set.
    var ddx_side_schemas: [16]*zom.scm.ir.Schema = undefined;
    var n_side: usize = 0;
    {
        var si: usize = 0;
        var scm_paths: [16][]const u8 = undefined;
        var nscm: usize = 0;
        if (std.mem.endsWith(u8, scm_path, ".scm") and nscm < scm_paths.len) {
            scm_paths[nscm] = scm_path;
            nscm += 1;
        }
        while (si < nargs) : (si += 1) {
            if (std.mem.endsWith(u8, args[si], ".scm") and nscm < scm_paths.len) {
                scm_paths[nscm] = args[si];
                nscm += 1;
            }
        }
        for (scm_paths[0..nscm]) |sp| {
            if (sp.len < 4) continue;
            var dbuf: [512]u8 = undefined;
            if (sp.len + 1 > dbuf.len) continue;
            @memcpy(dbuf[0 .. sp.len - 4], sp[0 .. sp.len - 4]);
            @memcpy(dbuf[sp.len - 4 .. sp.len], ".ddx");
            const dpath = dbuf[0..sp.len];
            const dsrc = std.Io.Dir.cwd().readFileAlloc(io, dpath, arena, Io.Limit.limited(64 << 20)) catch continue;
            const more = zom.scm.ddx.parse(arena, dsrc) catch continue;
            for (more.forms.items) |f| try ddx_doc.appendForm(arena, f);
        }
        // Every OTHER .ddx sibling in each schema directory too: form
        // layouts can live in a schema the scm chain doesn't include
        // (Erewhon's View schema carries all forms; the REST chain
        // loads 4 schemas).
        for (scm_paths[0..nscm]) |sp| {
            const dir_path = if (std.mem.lastIndexOfScalar(u8, sp, '/')) |p| sp[0..p] else ".";
            const ddir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
            var d = ddir;
            defer d.close(io);
            var dit = d.iterate();
            while (dit.next(io) catch null) |entry| {
                if (entry.kind == .directory) continue;
                if (!std.mem.endsWith(u8, entry.name, ".ddx")) continue;
                const dpath2 = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir_path, entry.name }, 0) catch continue;
                // Same-basename sibling already parsed above.
                if (sp.len >= dpath2.len and std.mem.eql(u8, sp[0 .. sp.len - 4], dpath2[0..dpath2.len])) continue;
                const dsrc2 = std.Io.Dir.cwd().readFileAlloc(io, dpath2, arena, Io.Limit.limited(64 << 20)) catch continue;
                const more2 = zom.scm.ddx.parse(arena, dsrc2) catch continue;
                for (more2.forms.items) |f| try ddx_doc.appendForm(arena, f);
                if (n_side < ddx_side_schemas.len) {
                    const spath = std.fmt.allocPrintSentinel(arena, "{s}scm", .{dpath2[0 .. dpath2.len - 3]}, 0) catch continue;
                    const ssrc = std.Io.Dir.cwd().readFileAlloc(io, spath, arena, Io.Limit.limited(64 << 20)) catch continue;
                    if (zom.scm.parse.parse(arena, spath, ssrc)) |side_val| {
                        const side = try arena.create(zom.scm.ir.Schema);
                        side.* = side_val;
                        ddx_side_schemas[n_side] = side;
                        n_side += 1;
                    } else |_| {}
                }
            }
        }
    }

    // Form inheritance: an empty subclass layout adopts its parent
    // form's controls (the schema class chain carries subclassOf).
    const DdxParentCtx = struct {
        main: *const zom.scm.ir.Schema,
        sides: []const *zom.scm.ir.Schema,
        fn parentOf(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var c = zom.scm.map.findClass(self.main, name);
            if (c == null) for (self.sides) |s| {
                c = zom.scm.map.findClass(s, name);
                if (c != null) break;
            };
            const cc = c orelse return null;
            if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) return null;
            return cc.parent;
        }
    };
    var ddx_ctx = DdxParentCtx{ .main = &schema, .sides = ddx_side_schemas[0..n_side] };
    try ddx_doc.inheritControls(arena, DdxParentCtx.parentOf, @ptrCast(&ddx_ctx));

    // Interactive forms: merge the GUI subset of each side schema
    // (form classes + control subclasses) into the runtime schema
    // so their methods RUN. `ir.merge` would reject the whole file
    // (`ErewhonRestService` is a domain class in BOTH the View and
    // ExternalInterfaces schemas), and the GUI-era service families
    // must never shadow the serving chain — merge class-by-class,
    // skipping every class whose ancestry roots outside the GUI.
    for (ddx_side_schemas[0..n_side]) |side| {
        schema = try mergeGuiSubset(arena, schema, side);
    }

    // The web layer registers in BOTH modes: serve needs routes, exec
    // needs transient parser/controller classes (seeding scripts).
    const loaded = try zom.scm.load.loadOptions(arena, &schema, .{ .include_web = true });

    const db_path_z = try std.fmt.allocPrintSentinel(arena, "{s}", .{db_path}, 0);
    const db = zom.Database.open(init.gpa, db_path_z, .{
        .limits = .{
            .max_iterators = 5_000_000,
            .max_reads = 5_000_000,
            .max_staged_objects = 1_000_000,
            // Erewhon seeds photo binaries (58 retail + tender items).
            .max_staged_bytes = 512 << 20,
        },
    }) catch |e| {
        try err_out.print("jizz: cannot open db {s}: {any}\n", .{ db_path, e });
        try err_out.flush();
        return e;
    };
    defer db.close();
    var by_name: std.StringHashMapUnmanaged(u64) = .empty;
    // Host-injected framework classes shadow any same-named schema
    // class (JADE's File et al. — the host provides the behavior).
    const host_injected = [_][]const u8{ "File", "JadeRegexResult", "FileFolder", "JizzSession" };
    for (loaded.classes) |desc| {
        var shadowed = false;
        for (host_injected) |hn| {
            if (std.mem.eql(u8, desc.name, hn)) shadowed = true;
        }
        if (shadowed) continue;
        db.registerDynamicClass(desc) catch |e| {
            try err_out.print("jizz: registerDynamicClass({s}) failed: {any}\n", .{ desc.name, e });
            try err_out.flush();
            return e;
        };
        try by_name.put(arena, desc.name, desc.class_id);
    }
    // GUI control classes (the merged View-schema subset): empty
    // transients the loader's web pass skips — but forms hold refs
    // TO them and the HTTP host instantiates them. Bare descriptors;
    // behavior is interpreter-side control state, zom-level parents
    // stay 0 (ROM ancestry lives only in the IR).
    var gui_control_descs: std.ArrayListUnmanaged(zom.DynamicClassDesc) = .empty;
    for (schema.classes) |*c| {
        if (by_name.contains(c.name)) continue;
        if (!rootsAtRomControlBase(&schema, c)) continue;
        const cid = zom.scm.load.hostClassId(arena, c.name) catch return error.OutOfMemory;
        db.registerDynamicClass(.{ .class_id = cid, .name = c.name }) catch |e| {
            try err_out.print("jizz: registerDynamicClass({s}) failed: {any}\n", .{ c.name, e });
            try err_out.flush();
            return e;
        };
        try by_name.put(arena, c.name, cid);
        try gui_control_descs.append(arena, .{ .class_id = cid, .name = c.name });
    }
    // Host session class: cookie tokens PERSIST in the db (a restart
    // keeps logged-in users logged in — real JADE stores WebSession
    // objects the same way). `vc` links the row to the session's OWN
    // ViewController instance (app.viewController is per-WebSession
    // in JADE — view state outlives requests and restarts).
    const session_class_id = zom.scm.load.hostClassId(arena, "JizzSession") catch return error.OutOfMemory;
    db.registerDynamicClass(.{
        .class_id = session_class_id,
        .name = "JizzSession",
        .properties = &.{
            .{ .class_id = session_class_id, .property_id = try zom.scm.load.hostPropId(arena, "JizzSession", "token"), .name = "token", .kind = .text },
            .{ .class_id = session_class_id, .property_id = try zom.scm.load.hostPropId(arena, "JizzSession", "user"), .name = "user", .kind = .reference },
            .{ .class_id = session_class_id, .property_id = try zom.scm.load.hostPropId(arena, "JizzSession", "vc"), .name = "vc", .kind = .reference },
        },
    }) catch |e| {
        try err_out.print("jizz: registerDynamicClass(JizzSession) failed: {any}\n", .{e});
        try err_out.flush();
        return e;
    };
    // Framework facsimile classes with interpreter-implemented
    // methods: `File` — binary reads for getFileData-style bodies
    // (fileName/kind/mode/fileLength props; open()/readBinary());
    // `JadeRegexResult` — JadeRegex@split out-param rows.
    const file_class_id = zom.scm.load.hostClassId(arena, "File") catch return error.OutOfMemory;
    const file_desc = zom.DynamicClassDesc{
        .class_id = file_class_id,
        .name = "File",
        .properties = &.{
            .{ .class_id = file_class_id, .property_id = try zom.scm.load.hostPropId(arena, "File", "fileName"), .name = "fileName", .kind = .text },
            .{ .class_id = file_class_id, .property_id = try zom.scm.load.hostPropId(arena, "File", "kind"), .name = "kind", .kind = .int_signed },
            .{ .class_id = file_class_id, .property_id = try zom.scm.load.hostPropId(arena, "File", "mode"), .name = "mode", .kind = .int_signed },
            .{ .class_id = file_class_id, .property_id = try zom.scm.load.hostPropId(arena, "File", "fileLength"), .name = "fileLength", .kind = .int_signed },
            .{ .class_id = file_class_id, .property_id = try zom.scm.load.hostPropId(arena, "File", "allowCreate"), .name = "allowCreate", .kind = .boolean },
            .{ .class_id = file_class_id, .property_id = try zom.scm.load.hostPropId(arena, "File", "allowReplace"), .name = "allowReplace", .kind = .boolean },
            .{ .class_id = file_class_id, .property_id = try zom.scm.load.hostPropId(arena, "File", "allowReadOnly"), .name = "allowReadOnly", .kind = .boolean },
            .{ .class_id = file_class_id, .property_id = try zom.scm.load.hostPropId(arena, "File", "endOfLine"), .name = "endOfLine", .kind = .text },
        },
    };
    db.registerDynamicClass(file_desc) catch |e| {
        try err_out.print("jizz: registerDynamicClass(File) failed: {any}\n", .{e});
        try err_out.flush();
        return e;
    };
    const regex_class_id = zom.scm.load.hostClassId(arena, "JadeRegexResult") catch return error.OutOfMemory;
    const regex_desc = zom.DynamicClassDesc{
        .class_id = regex_class_id,
        .name = "JadeRegexResult",
        .properties = &.{},
    };
    db.registerDynamicClass(regex_desc) catch |e| {
        try err_out.print("jizz: registerDynamicClass(JadeRegexResult) failed: {any}\n", .{e});
        try err_out.flush();
        return e;
    };
    const folder_class_id = zom.scm.load.hostClassId(arena, "FileFolder") catch return error.OutOfMemory;
    const folder_desc = zom.DynamicClassDesc{
        .class_id = folder_class_id,
        .name = "FileFolder",
        .properties = &.{
            .{ .class_id = folder_class_id, .property_id = try zom.scm.load.hostPropId(arena, "FileFolder", "fileName"), .name = "fileName", .kind = .text },
        },
    };
    db.registerDynamicClass(folder_desc) catch |e| {
        try err_out.print("jizz: registerDynamicClass(FileFolder) failed: {any}\n", .{e});
        try err_out.flush();
        return e;
    };
    // The interpreter's class list: scm classes + the injected
    // framework classes, so `create x transient` and bare class
    // markers resolve them like schema classes.
    const host_classes = try arena.alloc(zom.DynamicClassDesc, loaded.classes.len + gui_control_descs.items.len + 3);
    @memcpy(host_classes[0..loaded.classes.len], loaded.classes);
    @memcpy(host_classes[loaded.classes.len .. loaded.classes.len + gui_control_descs.items.len], gui_control_descs.items);
    host_classes[loaded.classes.len + gui_control_descs.items.len] = file_desc;
    host_classes[loaded.classes.len + gui_control_descs.items.len + 1] = regex_desc;
    host_classes[loaded.classes.len + gui_control_descs.items.len + 2] = folder_desc;
    // The .scm's directory (script-rooted data files, addHtmlTemplate
    // fallbacks).
    const scm_dir = if (std.mem.lastIndexOfScalar(u8, scm_path, '/')) |p| scm_path[0..p] else ".";
    var shell = Shell{
        .arena = arena,
        .db = db,
        .session = db.session(),
        .out = out,
        .by_name = by_name,
        .decisions = loaded.decisions,
        .schema = &schema,
        .classes = host_classes,
        .controller = loaded.controller,
        .scm_dir = scm_dir,
    };
    defer shell.session.deinit();
    defer shell.endTx();

    // Ensure the Root instance exists (synthetic root object).
    if (shell.by_name.get("Root")) |root_class| {
        const t = try shell.ensureTx();
        const existing = try t.allInstancesRaw(root_class, arena);
        if (existing.len == 0) {
            const created = try t.createRaw(root_class, 1, "");
            shell.root_serial = created.serial;
            try out.print("root created serial={d}\n", .{created.serial});
        } else {
            shell.root_serial = existing[0];
            try out.print("root serial={d}\n", .{shell.root_serial});
        }
    }

    // --emit-forms DIR: write one HTML page per form + an index (the
    // conversion artifact for .ddx form definitions).
    if (emit_forms) |dir| {
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
        const index_html = try zom.scm.ddx.renderIndexHtml(arena, &ddx_doc);
        {
            const p = try std.fmt.allocPrintSentinel(arena, "{s}/index.html", .{dir}, 0);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = index_html });
        }
        for (ddx_doc.forms.items) |*f| {
            const html = try zom.scm.ddx.renderFormHtml(arena, f);
            const p = try std.fmt.allocPrintSentinel(arena, "{s}/{s}.html", .{ dir, f.name }, 0);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = html });
        }
        try out.print("emitted {d} forms to {s}\n", .{ ddx_doc.forms.items.len, dir });
        try out.flush();
    }
    if (serve_dir) |dir| {
        // Stage 3: serve the app over HTTP (routes from the scm IR,
        // templates from the app dir, sessions via cookie).
        var server = try serve_mod.Server.open(init.gpa, io, db, &schema, host_classes, loaded.controller, schema.routes, dir, serve_port, session_class_id);
        server.ddx_forms = &ddx_doc;
        if (server.by_name.get("Root")) |rc| {
            const vt = db.registry.classFor(rc).?;
            std.debug.print("jizz serve: Root class {d}: {d} props, {d} colls, {d} rels\n", .{ rc, db.registry.dynamicPropertiesOf(rc).len, vt.collection_props.len, vt.rels.len });
        }
        // Pre-create the Root so firstInstance resolves.
        var session0 = db.session();
        defer session0.deinit();
        {
            var tx0 = try session0.begin(.read_write);
            defer tx0.deinit();
            if (server.by_name.get("Root")) |root_class| {
                const existing = try tx0.allInstancesRaw(root_class, arena);
                if (existing.len == 0) {
                    _ = try tx0.createRaw(root_class, 1, "");
                }
            }
            const result = try tx0.commit();
            if (result != .committed) return error.RootCommitFailed;
        }
        // Cache the root serial for template evaluation.
        {
            var tx1 = try session0.begin(.read_only);
            defer tx1.deinit();
            if (server.by_name.get("Root")) |root_class| {
                const existing = try tx1.allInstancesRaw(root_class, arena);
                if (existing.len > 0) server.cached_root = existing[0];
            }
        }
        try server.run();
        return;
    }

    if (exec_script) |script| {
        var lines = std.mem.splitScalar(u8, script, ';');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (try runCommand(&shell, std.mem.trim(u8, line, " \t\r\n"))) break;
        }
    } else {
        var in_buffer: [1 << 16]u8 = undefined;
        var fr: std.Io.File.Reader = .init(.stdin(), io, &in_buffer);
        while (true) {
            try out.print("jizz> ", .{});
            try out.flush();
            const line = fr.interface.takeDelimiterExclusive('\n') catch break;
            if (line.len == 0) break;
            const cmd = std.mem.trim(u8, line, " \t\r\n");
            if (cmd.len == 0) continue;
            if (try runCommand(&shell, cmd)) break;
        }
    }
    try out.flush();
}

/// Returns true when the shell should stop (`quit`).
fn runCommand(sh: *Shell, cmd: []const u8) !bool {
    const out = sh.out;
    var toks: [32][]const u8 = undefined;
    var ntok: usize = 0;
    {
        // Whitespace tokenizer that keeps double-quoted spans (with
        // quotes) as single tokens — parseAssign strips the quotes.
        var pos: usize = 0;
        while (pos < cmd.len and ntok < toks.len) {
            while (pos < cmd.len and (cmd[pos] == ' ' or cmd[pos] == '\t')) pos += 1;
            if (pos >= cmd.len) break;
            if (cmd[pos] == '"') {
                const end = std.mem.indexOfScalarPos(u8, cmd, pos + 1, '"') orelse break;
                toks[ntok] = cmd[pos .. end + 1];
                ntok += 1;
                pos = end + 1;
            } else {
                const start = pos;
                while (pos < cmd.len and cmd[pos] != ' ' and cmd[pos] != '\t') {
                    // A quote inside a token (title="Two Words") spans
                    // to its closing quote — the space inside is data.
                    if (cmd[pos] == '"') {
                        if (std.mem.indexOfScalarPos(u8, cmd, pos + 1, '"')) |qend| {
                            pos = qend;
                        } else break;
                    }
                    pos += 1;
                }
                toks[ntok] = cmd[start..pos];
                ntok += 1;
            }
        }
    }
    if (ntok == 0) return false;
    const op = toks[0];
    const rest = toks[1..ntok];

    // begin/end — JADE transaction bracketing for multi-call units
    // of work (the shop cart): the transient sweep fires at top-level
    // method exit ≙ transaction end, so a driver composing several
    // calls into ONE unit arms the bracket; `end` sweeps once.
    if (std.mem.eql(u8, op, "begin")) {
        sh.suppress_sweep = true;
        try out.print("begun\n", .{});
        return false;
    }
    if (std.mem.eql(u8, op, "end")) {
        sh.suppress_sweep = false;
        if (sh.ensureTx()) |t| {
            var host = try zom.scm.interp.Host.init(sh.arena, sh.db, t, sh.schema, sh.classes);
            host.root_serial = sh.root_serial;
            host.controller = sh.controller;
            var interp = zom.scm.interp.Interp{ .arena = sh.arena, .host = &host };
            interp.sweepTransientTAsPub(null);
        } else |_| {}
        try out.print("ended\n", .{});
        return false;
    }

    if (std.mem.eql(u8, op, "call")) {
        // call <Class.method> <serial|last|root> [param=value ...]
        if (ntok < 2 or std.mem.indexOfScalar(u8, rest[0], '.') == null) {
            try out.print("call <Class.method> <serial|last|root> [p=v ...]\n", .{});
            return false;
        }
        const dot = std.mem.indexOfScalar(u8, rest[0], '.').?;
        const class_name = rest[0][0..dot];
        const method_name = rest[0][dot + 1 ..];
        var self_serial: ?u64 = null;
        var arg_base: usize = 1;
        if (ntok >= 2 and rest.len >= 2) {
            // A second token that parses as a serial (digits/root/last)
            // is the receiver; k=v tokens never parse as one.
            if (parseSerial(sh, rest[1])) |s| {
                self_serial = s;
                arg_base = 2;
            }
        }
        var args: std.ArrayListUnmanaged(zom.scm.interp.Interp.Arg) = .empty;
        for (rest[arg_base..]) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            const pname = kv[0..eq];
            const pval = parseScalarValue(sh, kv[eq + 1 ..]) orelse {
                try out.print("bad arg {s}\n", .{kv});
                return false;
            };
            try args.append(sh.arena, .{ .name = pname, .value = pval });
        }
        const t = sh.ensureTx() catch {
            try out.print("cannot open transaction\n", .{});
            return false;
        };
        var host = try zom.scm.interp.Host.init(sh.arena, sh.db, t, sh.schema, sh.classes);
        host.root_serial = sh.root_serial;
        host.controller = sh.controller;
        host.scm_dir = sh.scm_dir;
        host.read_file = readScriptFile;
        var interp = zom.scm.interp.Interp{ .arena = sh.arena, .host = &host };
        interp.suppress_sweep = sh.suppress_sweep;
        const result = interp.runMethod(class_name, method_name, self_serial, args.items) catch |e| {
            try out.print("interp: {any}: {s}\n", .{ e, interp.err orelse "" });
            return false;
        };
        try out.print("=> ", .{});
        switch (result) {
            .nil => try out.print("null", .{}),
            .int => |v| try out.print("{d}", .{v}),
            .dec => |v| blk: {
                const h = @divTrunc(v, 100);
                const neg = h < 0;
                const a: u64 = @intCast(if (neg) -h else h);
                try out.print("{s}{d}.{d:0>2}", .{ if (neg) "-" else "", a / 100, a % 100 });
                break :blk;
            },
            .text => |v| try out.print("\"{s}\"", .{v}),
            .boolean => |v| try out.print("{}", .{v}),
            .ref => |v| try out.print("@{d}", .{v}),
            .coll => |v| try out.print("<dict {s}>", .{v.ref_name}),
            .extent => |v| try out.print("<instances {s}>", .{v}),
            .range => |v| try out.print("<range {d}..{d}>", .{ v.lo, v.hi }),
            .seq => |v| try out.print("<seq {s}>", .{v.prop_name}),
            .iterator => try out.print("<iterator>", .{}),
        }
        try out.print("\n", .{});
        return false;
    }
    if (std.mem.eql(u8, op, "quit")) return true;
    if (std.mem.eql(u8, op, "classes")) {
        var it2 = sh.by_name.iterator();
        while (it2.next()) |e| {
            try out.print("{s} ({d})\n", .{ e.key_ptr.*, e.value_ptr.* });
        }
        return false;
    }
    if (std.mem.eql(u8, op, "decisions")) {
        for (sh.decisions.list.items) |d| {
            try out.print("{s}: {s} — {s}\n", .{ d.entity, d.action, d.reason });
        }
        return false;
    }
    if (std.mem.eql(u8, op, "props")) {
        if (ntok < 2) {
            try out.print("props <Class>\n", .{});
            return false;
        }
        const cid = sh.by_name.get(rest[0]) orelse {
            try out.print("no class {s}\n", .{rest[0]});
            return false;
        };
        const vt = sh.db.registry.classFor(cid).?;
        for (sh.db.registry.dynamicPropertiesOf(cid)) |p| {
            try out.print("  {s}: {s} (pid {d})\n", .{ p.name, @tagName(p.kind), p.property_id });
        }
        for (vt.rels) |rel| {
            if (rel.member_key_property_ids.len > 0) {
                try out.print("  {s}: ref -> rel {d} ({s}, keyed", .{ rel.name, rel.id, @tagName(rel.policy) });
                for (rel.member_key_fields) |f| try out.print(" {s}", .{f});
                try out.print(", unique={})\n", .{rel.member_key_unique});
            } else {
                try out.print("  {s}: ref -> rel {d} ({s})\n", .{ rel.name, rel.id, @tagName(rel.policy) });
            }
        }
        return false;
    }
    if (std.mem.eql(u8, op, "commit")) {
        if (sh.tx) |*t| {
            const result = try t.commit();
            switch (result) {
                .committed => try out.print("committed\n", .{}),
                .conflict => |c| try out.print("conflict: {any}\n", .{c}),
            }
            sh.endTx();
        } else {
            try out.print("no open transaction\n", .{});
        }
        return false;
    }
    if (std.mem.eql(u8, op, "rollback")) {
        if (sh.tx != null) {
            sh.endTx();
            try out.print("rolled back\n", .{});
        } else {
            try out.print("no open transaction\n", .{});
        }
        return false;
    }
    if (std.mem.eql(u8, op, "certify")) {
        sh.endTx();
        var report = try sh.db.certify(sh.arena);
        if (report.ok()) {
            try out.print("certified: {d} objects, {d} edges OK\n", .{ report.checked_objects, report.checked_edges });
        } else {
            for (report.problems) |p| try out.print("PROBLEM: {s}: serial={d} {s}\n", .{ @tagName(p.kind), p.serial, p.detail });
        }
        return false;
    }
    if (std.mem.eql(u8, op, "create")) {
        if (ntok < 2) {
            try out.print("create <Class> [k=v ...]\n", .{});
            return false;
        }
        const cid = sh.by_name.get(rest[0]) orelse {
            try out.print("no class {s}\n", .{rest[0]});
            return false;
        };
        var props: std.ArrayListUnmanaged(zom.Transaction.RawProp) = .empty;
        for (rest[1..]) |kv| {
            const parsed = parseAssign(sh, kv) catch {
                try out.print("bad value {s}\n", .{kv});
                return false;
            };
            try props.append(sh.arena, .{ .name = parsed.name, .value = parsed.value });
        }
        const t = sh.ensureTx() catch {
            try out.print("cannot open transaction\n", .{});
            return false;
        };
        const payload = t.buildRawPayload(cid, props.items) catch |e| {
            try out.print("buildRawPayload: {any}\n", .{e});
            return false;
        };
        const created = t.createRaw(cid, 1, payload) catch |e| {
            try out.print("createRaw: {any}\n", .{e});
            return false;
        };
        sh.last_serial = created.serial;
        // ROM behavior: creating a FORM creates its controls — the
        // interpreter owns that, so shell creates materialize too
        // (serve mode reuses the same helper).
        {
            var host = try zom.scm.interp.Host.init(sh.arena, sh.db, t, sh.schema, sh.classes);
            var interp = zom.scm.interp.Interp{ .arena = sh.arena, .host = &host };
            interp.materializeFormControls(created.serial) catch {
                try out.print("materialize: {s}\n", .{interp.err orelse "?"});
            };
            if (std.c.getenv("ZOM_DEBUG_FORM") != null) {
                const cn = interp.classNameOf(created.serial) catch "??";
                try out.print("[form {s} isControl={}]\n", .{ cn, interp.classIsFormControlPub(cn) });
            }
        }
        try out.print("created {s} serial={d}", .{ rest[0], created.serial });
        for (created.assigned) |ap| try out.print(" (auto {d}={d})", .{ ap.property_id, ap.value });
        try out.print("\n", .{});
        return false;
    }
    if (std.mem.eql(u8, op, "get")) {
        if (ntok < 2) return false;
        const serial = parseSerial(sh, rest[0]) orelse {
            try out.print("bad serial\n", .{});
            return false;
        };
        const t = sh.ensureTx() catch {
            try out.print("cannot open transaction\n", .{});
            return false;
        };
        dumpObject(sh, t, serial) catch |e| {
            try out.print("get: {any}\n", .{e});
        };
        return false;
    }
    if (std.mem.eql(u8, op, "list") or std.mem.eql(u8, op, "find")) {
        if (ntok < 2) return false;
        const cid = sh.by_name.get(rest[0]) orelse {
            try out.print("no class {s}\n", .{rest[0]});
            return false;
        };
        var want_name: []const u8 = "";
        var want: zom.DynamicValue = undefined;
        if (std.mem.eql(u8, op, "find")) {
            if (ntok < 3) {
                try out.print("find <Class> k=v\n", .{});
                return false;
            }
            const parsed = parseAssign(sh, rest[1]) catch {
                try out.print("bad value\n", .{});
                return false;
            };
            want_name = parsed.name;
            want = parsed.value;
        }
        const t = sh.ensureTx() catch {
            try out.print("cannot open transaction\n", .{});
            return false;
        };
        const serials = t.allInstancesRaw(cid, sh.arena) catch |e| {
            try out.print("list: {any}\n", .{e});
            return false;
        };
        var shown: usize = 0;
        for (serials) |serial| {
            if (want_name.len > 0) {
                const pid = propIdByName(sh, cid, want_name) orelse {
                    try out.print("no prop {s}\n", .{want_name});
                    return false;
                };
                const v = (t.getDynamic(serial, pid) catch continue) orelse continue;
                if (!dynamicEql(v, want)) continue;
            }
            dumpObject(sh, t, serial) catch continue;
            shown += 1;
            if (shown >= 50) {
                try out.print("... (capped at 50)\n", .{});
                break;
            }
        }
        if (shown == 0) try out.print("(none)\n", .{});
        return false;
    }
    if (std.mem.eql(u8, op, "set")) {
        if (ntok < 3) {
            try out.print("set <serial> k=v ...\n", .{});
            return false;
        }
        const serial = parseSerial(sh, rest[0]) orelse {
            try out.print("bad serial\n", .{});
            return false;
        };
        const t = sh.ensureTx() catch {
            try out.print("cannot open transaction\n", .{});
            return false;
        };
        for (rest[1..]) |kv| {
            const parsed = parseAssign(sh, kv) catch {
                try out.print("bad value {s}\n", .{kv});
                return false;
            };
            const raw = t.readRaw(serial) catch |e| {
                try out.print("readRaw: {any}\n", .{e});
                return false;
            };
            const pid = propIdByName(sh, raw.class_id, parsed.name) orelse
                relPropIdByName(sh, raw.class_id, parsed.name) orelse
                {
                    try out.print("no prop {s}\n", .{parsed.name});
                    return false;
                };
            setAnyProp(sh, t, serial, pid, parsed.value) catch |e| {
                try out.print("set: {any}\n", .{e});
                return false;
            };
        }
        try out.print("staged\n", .{});
        return false;
    }
    if (std.mem.eql(u8, op, "del")) {
        if (ntok < 2) return false;
        const serial = parseSerial(sh, rest[0]) orelse {
            try out.print("bad serial\n", .{});
            return false;
        };
        const t = sh.ensureTx() catch {
            try out.print("cannot open transaction\n", .{});
            return false;
        };
        t.deleteBySerial(serial) catch |e| {
            try out.print("delete: {any}\n", .{e});
            return false;
        };
        try out.print("staged delete {d}\n", .{serial});
        return false;
    }
    try out.print("unknown command {s}\n", .{op});
    return false;
}

const Assign = struct { name: []const u8, value: zom.DynamicValue };

fn parseScalarValue(sh: *Shell, raw: []const u8) ?zom.scm.interp.Value {
    if (raw.len > 0 and raw[0] == '"') {
        if (raw.len < 2 or raw[raw.len - 1] != '"') return null;
        return .{ .text = raw[1 .. raw.len - 1] };
    }
    if (raw.len > 0 and raw[0] == '@') {
        const serial = parseSerial(sh, raw[1..]) orelse return null;
        return .{ .ref = serial };
    }
    if (std.mem.eql(u8, raw, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, raw, "false")) return .{ .boolean = false };
    if (std.fmt.parseInt(i64, raw, 10)) |v| {
        return .{ .int = v };
    } else |_| {}
    return .{ .text = raw };
}

fn parseAssign(sh: *Shell, kv: []const u8) !Assign {
    const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return error.BadAssign;
    const name = kv[0..eq];
    const raw = kv[eq + 1 ..];
    if (raw.len > 0 and raw[0] == '"') {
        if (raw.len < 2 or raw[raw.len - 1] != '"') return error.BadAssign;
        return .{ .name = name, .value = .{ .text = raw[1 .. raw.len - 1] } };
    }
    if (raw.len > 0 and raw[0] == '@') {
        const serial = parseSerial(sh, raw[1..]) orelse return error.BadAssign;
        return .{ .name = name, .value = .{ .reference = .{ .database_id = sh.db.db_id, .serial = serial } } };
    }
    if (std.mem.eql(u8, raw, "true")) return .{ .name = name, .value = .{ .boolean = true } };
    if (std.mem.eql(u8, raw, "false")) return .{ .name = name, .value = .{ .boolean = false } };
    if (std.fmt.parseInt(i64, raw, 10)) |v| {
        return .{ .name = name, .value = .{ .int = v } };
    } else |_| {}
    return .{ .name = name, .value = .{ .text = raw } };
}

fn parseSerial(sh: *Shell, s: []const u8) ?u64 {
    if (std.mem.eql(u8, s, "root")) return sh.root_serial;
    if (std.mem.eql(u8, s, "last")) return sh.last_serial;
    if (s.len > 0 and s[0] == '@') return parseSerial(sh, s[1..]);
    return std.fmt.parseInt(u64, s, 10) catch null;
}

/// Write one property by id: dynamic properties through setDynamic;
/// relationship refs through a canonical payload splice (same bytes
/// the interpreter writes).
fn setAnyProp(sh: *Shell, t: *zom.Transaction, serial: u64, pid: u32, value: zom.DynamicValue) !void {
    if (sh.db.registry.dynamicPropertyFor((try t.readRaw(serial)).class_id, pid) != null) {
        return t.setDynamic(serial, pid, value);
    }
    const raw = try t.readRaw(serial);
    const vt = sh.db.registry.classFor(raw.class_id) orelse return error.NotFound;
    var is_rel = false;
    for (vt.rels) |rel| {
        if (rel.property_id == pid) is_rel = true;
    }
    if (!is_rel) return error.NotFound;
    var bytes: []const u8 = &.{};
    var tag: zom.codec.Tag = .null;
    if (value == .reference) {
        tag = .reference;
        const buf = try sh.arena.alloc(u8, 24);
        @memcpy(buf[0..16], &sh.db.db_id);
        std.mem.writeInt(u64, buf[16..24], value.reference.serial, .little);
        bytes = buf;
    }
    const new_payload = try zom.codec.replaceProperty(sh.arena, raw.payload, pid, tag, bytes);
    try t.updateRaw(serial, raw.class_id, raw.layout_version, new_payload);
}

fn propIdByName(sh: *Shell, class_id: u64, name: []const u8) ?u32 {
    for (sh.db.registry.dynamicPropertiesOf(class_id)) |p| {
        if (std.mem.eql(u8, p.name, name)) return p.property_id;
    }
    return null;
}

fn relPropIdByName(sh: *Shell, class_id: u64, name: []const u8) ?u32 {
    const vt = sh.db.registry.classFor(class_id) orelse return null;
    for (vt.rels) |rel| {
        if (std.mem.eql(u8, rel.name, name)) return rel.property_id;
    }
    return null;
}

fn dumpObject(sh: *Shell, t: *zom.Transaction, serial: u64) !void {
    const out = sh.out;
    const raw = try t.readRaw(serial);
    const cid = raw.class_id;
    var name: []const u8 = "?";
    var itn = sh.by_name.iterator();
    while (itn.next()) |e| {
        if (e.value_ptr.* == cid) name = e.key_ptr.*;
    }
    try out.print("[{d}] {s}", .{ serial, name });
    for (sh.db.registry.dynamicPropertiesOf(cid)) |p| {
        if (try t.getDynamic(serial, p.property_id)) |v| {
            try out.print(" {s}=", .{p.name});
            try printValue(out, v);
        }
    }
    const vt = sh.db.registry.classFor(cid).?;
    for (vt.rels) |rel| {
        if (try zom.codec.readProperty(raw.payload, rel.property_id)) |vw| {
            if (vw.tag == .reference and vw.value.len == 24) {
                try out.print(" {s}=@{d}", .{ rel.name, std.mem.readInt(u64, vw.value[16..24], .little) });
            }
        }
    }
    try out.print("\n", .{});
}

fn printValue(out: *Io.Writer, v: zom.DynamicValue) !void {
    switch (v) {
        .text => |s| try out.print("\"{s}\"", .{s}),
        .int => |i| try out.print("{d}", .{i}),
        .uint => |u| try out.print("{d}", .{u}),
        .boolean => |b| try out.print("{}", .{b}),
        .reference => |oid| try out.print("@{d}", .{oid.serial}),
        .decimal, .date, .time, .timestamp => |x| try out.print("{d}", .{x}),
    }
}

fn dynamicEql(a: zom.DynamicValue, b: zom.DynamicValue) bool {
    if (@backingInt(std.meta.activeTag(a)) != @backingInt(std.meta.activeTag(b))) return false;
    return switch (a) {
        .text => |s| std.mem.eql(u8, s, b.text),
        .int => |v| v == b.int,
        .uint => |v| v == b.uint,
        .boolean => |v| v == b.boolean,
        .reference => |o| std.mem.eql(u8, &o.database_id, &b.reference.database_id) and o.serial == b.reference.serial,
        .decimal => |v| v == b.decimal,
        .date => |v| v == b.date,
        .time => |v| v == b.time,
        .timestamp => |v| v == b.timestamp,
    };
}

// ----------------------------------------------------------------------
// Interactive forms: GUI-subset merge of side schemas
// ----------------------------------------------------------------------

/// Non-GUI ancestry roots: a side-schema class whose ancestor chain
/// reaches any of these never merges (the serving chain's versions
/// own those families; `ErewhonRestService` colliding as a DOMAIN
/// class is the loud case, the rest are app/session/test layers).
fn isGuiFamilyRoot(name: []const u8) bool {
    const skipped = [_][]const u8{
        "JadeRestService",  "JadeWebServiceProvider", "JadeWebConsumer",
        "JadeWebForms",     "JadeTestCase",           "JadeScript",
        "JadeSpaceMonitor", "JadeASCIIFile",
    };
    for (skipped) |s| {
        if (std.mem.eql(u8, name, s)) return false;
    }
    // Schema App/Global/Session families (ErewhonViewSchemaApp →
    // ErewhonModelSchemaApp — the db's app instance stays as-is).
    if (std.mem.endsWith(u8, name, "SchemaApp")) return false;
    if (std.mem.endsWith(u8, name, "SchemaGlobal")) return false;
    if (std.mem.endsWith(u8, name, "SchemaSession")) return false;
    return true;
}

/// Walk `c`'s ancestor chain across `side` then `base`; false when
/// any ancestor roots outside the GUI families.
fn guiAncestryOk(side: *const zom.scm.ir.Schema, base: *const zom.scm.ir.Schema, c: *const zom.scm.ir.Class) bool {
    var cur: ?*const zom.scm.ir.Class = c;
    var hops: usize = 0;
    while (cur != null and hops < 256) : (hops += 1) {
        const p = cur.?.parent;
        if (p.len == 0 or std.mem.eql(u8, p, "?")) return true;
        if (!isGuiFamilyRoot(p)) return false;
        cur = zom.scm.map.findClass(side, p) orelse zom.scm.map.findClass(base, p);
        // An unknown parent is a JADE ROM framework class (Button,
        // Form, …) — exactly the GUI surface we want.
        if (cur == null) return true;
    }
    return true;
}

/// Merge only the GUI classes of `side` into `base`: new names only,
/// GUI ancestry only. Routes/templates/vdirs/stylesheets/inverses
/// stay `base`-only; translatables (string constants like
/// `$AgentCommissionRates` used by form methods) merge by name.
fn mergeGuiSubset(alloc: std.mem.Allocator, base: zom.scm.ir.Schema, side: *const zom.scm.ir.Schema) !zom.scm.ir.Schema {
    var out = base;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(alloc);
    // Arena-owned: no deinit (freeing would rewind arena memory the
    // returned schema's slices still point into).
    var classes: std.ArrayListUnmanaged(zom.scm.ir.Class) = .empty;
    try classes.appendSlice(alloc, base.classes);
    for (base.classes) |*c| try seen.put(alloc, c.name, {});
    var appended: std.ArrayListUnmanaged([]const u8) = .empty;
    // Base class-name → index into `classes` (for partial defs).
    var base_idx: std.StringHashMapUnmanaged(usize) = .empty;
    for (base.classes, 0..) |*c, i| try base_idx.put(alloc, c.name, i);
    for (side.classes) |*c| {
        if (seen.contains(c.name)) {
            // PARTIAL DEFINITION: the side schema bolts extra methods
            // onto an existing class (the View schema's `display` on
            // Model CommissionRate). Append methods absent from the
            // whole base chain, with their sources.
            if (base_idx.get(c.name)) |bi| {
                var new_methods: std.ArrayListUnmanaged(zom.scm.ir.Method) = .empty;
                try new_methods.appendSlice(alloc, classes.items[bi].methods);
                for (c.methods) |*m| {
                    if (chainHasMethod(&base, c.name, m.name)) continue;
                    try new_methods.append(alloc, m.*);
                    try appended.append(alloc, c.name);
                }
                if (new_methods.items.len != classes.items[bi].methods.len) {
                    classes.items[bi].methods = new_methods.items;
                }
            }
            continue;
        }
        if (!guiAncestryOk(side, &base, c)) continue;
        try classes.append(alloc, c.*);
        try seen.put(alloc, c.name, {});
        try appended.append(alloc, c.name);
    }
    out.classes = classes.items;
    // Method SOURCES for exactly the appended classes (method bodies
    // live in the flat sources list, not on the class).
    var sources: std.ArrayListUnmanaged(zom.scm.ir.Source) = .empty;
    try sources.appendSlice(alloc, base.sources);
    for (side.sources) |*src| {
        var is_appended = false;
        for (appended.items) |n| {
            if (std.mem.eql(u8, n, src.class)) is_appended = true;
        }
        if (!is_appended) continue;
        try sources.append(alloc, src.*);
    }
    out.sources = sources.items;
    var translatables: std.ArrayListUnmanaged(zom.scm.ir.Const) = .empty;
    try translatables.appendSlice(alloc, base.translatables);
    for (side.translatables) |*k| {
        var dup = false;
        for (base.translatables) |*existing| {
            if (std.mem.eql(u8, existing.name, k.name)) {
                dup = true;
                break;
            }
        }
        if (!dup) try translatables.append(alloc, k.*);
    }
    out.translatables = translatables.items;
    return out;
}

/// JADE ROM GUI control bases — the unknown-parent anchors that mark
/// a side-schema class as a GUI control (ErewhonButton → Button).
const rom_control_bases = [_][]const u8{
    "Form",         "BaseControl", "Button",      "CheckBox",          "ComboBox",
    "Frame",        "GroupBox",    "Label",       "ListBox",           "OptionButton",
    "Picture",      "ProgressBar", "HScroll",     "VScroll",           "Table",
    "TextBox",      "Control",     "JadeDockBar", "JadeDockContainer", "JadeEditMask",
    "JadeRichText", "JadeMask",
};

/// True when `c`'s ancestor chain ends at a ROM control base (the
/// chain leaves the schema at exactly one of those names).
fn rootsAtRomControlBase(s: *const zom.scm.ir.Schema, c: *const zom.scm.ir.Class) bool {
    var cur: ?*const zom.scm.ir.Class = c;
    var hops: usize = 0;
    while (cur != null and hops < 128) : (hops += 1) {
        const p = cur.?.parent;
        if (p.len == 0 or std.mem.eql(u8, p, "?")) return false;
        for (rom_control_bases) |b| {
            if (std.mem.eql(u8, p, b)) return true;
        }
        cur = zom.scm.map.findClass(s, p) orelse return false;
    }
    return false;
}

/// True when `class_name`'s ancestor chain (in `base`) declares
/// `method_name` — partial-definition merge skips known methods.
fn chainHasMethod(base: *const zom.scm.ir.Schema, class_name: []const u8, method_name: []const u8) bool {
    var cur = zom.scm.map.findClass(base, class_name);
    var hops: usize = 0;
    while (cur != null and hops < 128) : (hops += 1) {
        for (cur.?.methods) |*m| {
            if (std.mem.eql(u8, m.name, method_name)) return true;
        }
        if (cur.?.parent.len == 0 or std.mem.eql(u8, cur.?.parent, "?")) return false;
        cur = zom.scm.map.findClass(base, cur.?.parent);
    }
    return false;
}
