//! zom-convert — JADE .scm → zom scaffold converter (plan P0).
//!
//! Modes:
//!   parse <file.scm>            parse + dump IR JSON + hash (stdout)
//!   emit  <file.scm>            emit models.zig (stdout, or --out path)
//!   diff  <file.scm> --golden <models.zig>
//!                               emit + golden diff + friction report
//!   corpus <dir> [--golden-root <apps-dir>] [--out <dir>]
//!                               every .scm under dir: parse (fail loud),
//!                               hash-pin table, emit, diff where a
//!                               golden app exists, per-app reports.
//!
//! Cross-repo discipline (plan P0): corpus/golden paths are always
//! explicit arguments — never hardcoded sibling repos.

const std = @import("std");
const Io = std.Io;

const lex = @import("scm").lex;
const ir = @import("scm").ir;
const parse = @import("scm").parse;
const map = @import("scm").map;
const front = @import("scm");
const emit = @import("emit.zig");
const scaffold = @import("scaffold.zig");
const xlate = @import("xlate.zig");
const diffmod = @import("diff.zig");

const usage =
    \\usage: zom-convert <mode> [args]
    \\modes:
    \\  parse <file.scm>                    parse, dump IR JSON + hash
    \\  emit  <file.scm> [--out <path>]     emit models.zig
    \\  scaffold <a.scm> [b.scm ..] --out <dir>
    \\                                     emit routes.generated.zig (P2)
    \\  diff  <file.scm> --golden <path> [--report <path>]
    \\  corpus <dir> [--golden-root <dir>] [--out <dir>] [--report <path>]
    \\  forms <a.scm> [b.scm ..] --out <dir>
    \\                                     .ddx forms \u2192 HTML pages
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    var args: [64][]const u8 = undefined;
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

    if (nargs == 0) {
        try out.print("{s}", .{usage});
        try out.flush();
        return;
    }
    const mode = args[0];
    const rest = args[1..nargs];

    run(mode, rest, arena, io, out, err_out) catch |e| {
        if (e == error.ParseFailed) {
            try err_out.print("parse failed: {s}\n", .{parse.last_error});
            try err_out.flush();
        }
        return e;
    };
    try out.flush();
}

fn readFileAlloc(arena: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, Io.Limit.limited(64 << 20));
}

fn writeFile(io: Io, path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn run(
    mode: []const u8,
    args: [][]const u8,
    arena: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    if (std.mem.eql(u8, mode, "parse")) {
        if (args.len < 1) return usageErr(err_out);
        const src = try readFileAlloc(arena, io, args[0]);
        const schema = parse.parse(arena, args[0], src) catch |e| {
            return parseFail(err_out, e);
        };
        const json = try ir.dumpJson(arena, &schema);
        const h = ir.fnv1a64(json);
        try out.print("ir_hash={x:0>16} ir_version={d}\n{s}", .{ h, ir.ir_version, json });
        return;
    }
    if (std.mem.eql(u8, mode, "translate")) {
        var report_path: ?[]const u8 = null;
        var dump_sel: ?[]const u8 = null;
        var scm_t: ?[]const u8 = null;
        var extra_t: std.ArrayListUnmanaged([]const u8) = .empty;
        var skip_which: ?[]const u8 = null;
        for (args) |arg| {
            if (skip_which) |flag| {
                if (std.mem.eql(u8, flag, "--report")) report_path = arg;
                if (std.mem.eql(u8, flag, "--dump")) dump_sel = arg;
                skip_which = null;
                continue;
            }
            if (std.mem.eql(u8, arg, "--report") or std.mem.eql(u8, arg, "--dump")) {
                skip_which = arg;
                continue;
            }
            if (scm_t == null) scm_t = arg else try extra_t.append(arena, arg);
        }
        if (scm_t == null) return usageErr(err_out);
        var schema_t = parse.parse(arena, scm_t.?, try readFileAlloc(arena, io, scm_t.?)) catch |e| return parseFail(err_out, e);
        for (extra_t.items) |p| {
            const next = parse.parse(arena, p, try readFileAlloc(arena, io, p)) catch |e| return parseFail(err_out, e);
            schema_t = try ir.merge(arena, schema_t, next);
        }
        var analysis_t = try map.analyze(arena, &schema_t);
        // the emitter's DECISIONS (owned-seq accessors etc.) are
        // authoritative for the translator — populate them
        _ = try emit.emitModels(arena, &analysis_t);
        const domain = try map.domainClasses(arena, &analysis_t);
        // methods on domain classes, with bodies from sources
        var rep: std.ArrayListUnmanaged(u8) = .empty;
        try rep.print(arena, "# method-body translation report\n\n| class.method | stmts | translated | coverage |\n| --- | --- | --- | --- |\n", .{});
        var n_done: usize = 0;
        var n_total: usize = 0;
        var n_full: usize = 0;
        var n_methods: usize = 0;
        var reasons: std.ArrayListUnmanaged([]const u8) = .empty;
        for (domain) |c| {
            for (schema_t.sources) |src| {
                if (!std.mem.eql(u8, src.class, c.name)) continue;
                n_methods += 1;
                var method_for: *const ir.Method = &ir.Method{ .name = src.method };
                for (c.methods) |*m2| {
                    if (std.mem.eql(u8, m2.name, src.method)) method_for = m2;
                }
                const x = try xlate.translateMethod(arena, &analysis_t, c, method_for, src.body);
                {
                    var bl = std.mem.splitScalar(u8, x.body, '\n');
                    while (bl.next()) |bln| {
                        if (std.mem.indexOf(u8, bln, "TODO(xlate:")) |at| {
                            var rest2 = bln[at + "TODO(xlate:".len ..];
                            const closep = std.mem.indexOfScalar(u8, rest2, ')') orelse rest2.len;
                            try reasons.append(arena, rest2[0..closep]);
                        }
                    }
                }
                n_done += x.done;
                n_total += x.total;
                if (x.full()) n_full += 1;
                const pct: u64 = if (x.total > 0) x.done * 100 / x.total else 100;
                try rep.print(arena, "| {s}.{s} | {d} | {d} | {d}% |\n", .{ c.name, src.method, x.total, x.done, pct });
            }
        }
        const pct_all: u64 = if (n_total > 0) n_done * 100 / n_total else 100;
        try rep.print(arena, "\n**TOTAL**: {d}/{d} statements ({d}%), {d}/{d} methods fully translated\n", .{ n_done, n_total, pct_all, n_full, n_methods });
        // reason histogram (drives the next construct)
        {
            var it = std.StringHashMap(usize).init(arena);
            for (reasons.items) |r| {
                const gop = try it.getOrPut(r);
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
            }
            try rep.print(arena, "\nTODO reasons:\n\n| reason | count |\n| --- | --- |\n", .{});
            var rit = it.iterator();
            while (rit.next()) |e| {
                try rep.print(arena, "| {s} | {d} |\n", .{ e.key_ptr.*, e.value_ptr.* });
            }
        }
        if (dump_sel) |sel| {
            // --dump Class.method — print the raw + translated body
            var d = std.mem.splitScalar(u8, sel, '.');
            const dc = d.next() orelse "";
            const dm = d.next() orelse "";
            for (domain) |c| {
                if (!std.mem.eql(u8, c.name, dc)) continue;
                for (schema_t.sources) |src| {
                    if (!std.mem.eql(u8, src.class, dc)) continue;
                    if (!std.mem.eql(u8, src.method, dm)) continue;
                    var method_for: *const ir.Method = &ir.Method{ .name = src.method };
                    for (c.methods) |*m2| {
                        if (std.mem.eql(u8, m2.name, src.method)) method_for = m2;
                    }
                    const x = try xlate.translateMethod(arena, &analysis_t, c, method_for, src.body);
                    try out.print("=== {s}.{s} ({d}/{d}) ===\n--- JADE ---\n{s}\n--- ZIG ---\n{s}\n", .{ c.name, src.method, x.done, x.total, src.body, x.body });
                }
            }
        }
        if (report_path) |rp| {
            try writeFile(io, rp, rep.items);
            try out.print("wrote {s}\n", .{rp});
        } else {
            try out.print("{s}", .{rep.items});
        }
        return;
    }
    if (std.mem.eql(u8, mode, "scaffold")) {
        var out_dir: ?[]const u8 = null;
        var scm_s: ?[]const u8 = null;
        var skip_s: ?[]const u8 = null;
        var extra_s: std.ArrayListUnmanaged([]const u8) = .empty;
        for (args) |arg| {
            if (skip_s) |flag| {
                if (std.mem.eql(u8, flag, "--out")) out_dir = arg;
                skip_s = null;
                continue;
            }
            if (std.mem.eql(u8, arg, "--out") or std.mem.eql(u8, arg, "--name")) {
                skip_s = arg;
                continue;
            }
            if (scm_s == null) scm_s = arg else try extra_s.append(arena, arg);
        }
        if (scm_s == null or out_dir == null) return usageErr(err_out);
        var schema_s = parse.parse(arena, scm_s.?, try readFileAlloc(arena, io, scm_s.?)) catch |e| return parseFail(err_out, e);
        for (extra_s.items) |p| {
            const next = parse.parse(arena, p, try readFileAlloc(arena, io, p)) catch |e| return parseFail(err_out, e);
            schema_s = try ir.merge(arena, schema_s, next);
        }
        var analysis_s = try map.analyze(arena, &schema_s);
        var name_s: []const u8 = "app";
        for (args, 0..) |arg, i| {
            if (std.mem.eql(u8, arg, "--name") and i + 1 < args.len) name_s = args[i + 1];
        }
        if (name_s.len == 0 or std.mem.eql(u8, name_s, "app")) {
            const stem_s = fileStem(scm_s.?);
            if (std.mem.endsWith(u8, stem_s, "Schema")) {
                name_s = stem_s[0 .. stem_s.len - "Schema".len];
            } else {
                name_s = stem_s;
            }
        }
        const files = try scaffold.emitApp(arena, &analysis_s, name_s);
        for (files) |f| {
            const fp = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ out_dir.?, f.path }, 0);
            // build.zig.zon is FIRST-GENERATION ONLY (zig 0.17
            // registry-validates the package fingerprint; regeneration
            // must not clobber the pasted value).
            if (std.mem.endsWith(u8, f.path, "build.zig.zon")) {
                if (std.Io.Dir.cwd().access(io, fp, .{})) |_| {
                    continue;
                } else |_| {}
            }
            const dir_of = std.fs.path.dirname(fp) orelse ".";
            std.Io.Dir.cwd().createDirPath(io, dir_of) catch {};
            try writeFile(io, fp, f.body);
        }
        try out.print("scaffolded {s}: {d} files ({d} routes)\n", .{ name_s, files.len, schema_s.routes.len });
        return;
    }
    if (std.mem.eql(u8, mode, "emit")) {
        var out_path: ?[]const u8 = null;
        var overlay_path: ?[]const u8 = null;
        var scm: ?[]const u8 = null;
        var skip: ?[]const u8 = null;
        var extra_positionals: std.ArrayListUnmanaged([]const u8) = .empty;
        for (args) |a| {
            if (skip) |flag| {
                if (std.mem.eql(u8, flag, "--out")) out_path = a;
                if (std.mem.eql(u8, flag, "--overlay")) overlay_path = a;
                skip = null;
                continue;
            }
            if (std.mem.eql(u8, a, "--out") or std.mem.eql(u8, a, "--overlay")) {
                skip = a;
                continue;
            }
            if (scm == null) {
                scm = a;
            } else {
                try extra_positionals.append(arena, a);
            }
        }
        var scm_list: std.ArrayListUnmanaged([]const u8) = .empty;
        if (scm) |x| try scm_list.append(arena, x);
        // extra positionals beyond the first are F4 multi-schema inputs
        for (extra_positionals.items) |x| try scm_list.append(arena, x);
        if (scm_list.items.len == 0) return usageErr(err_out);
        var schema = parse.parse(arena, scm_list.items[0], try readFileAlloc(arena, io, scm_list.items[0])) catch |e| return parseFail(err_out, e);
        for (scm_list.items[1..]) |p| {
            const next = parse.parse(arena, p, try readFileAlloc(arena, io, p)) catch |e| return parseFail(err_out, e);
            schema = ir.merge(arena, schema, next) catch {
                try err_out.print("domain class name collision merging {s}\n", .{p});
                try err_out.flush();
                return error.Usage;
            };
        }
        var analysis = try map.analyze(arena, &schema);
        if (overlay_path) |op| {
            const overlay_src = readFileAlloc(arena, io, op) catch {
                try err_out.print("overlay file not readable: {s}\n", .{op});
                try err_out.flush();
                return error.Usage;
            };
            try emit.applyOverlay(arena, &analysis, overlay_src);
        }
        const text = try emit.emitModels(arena, &analysis);
        if (out_path) |p| {
            try writeFile(io, p, text);
            try out.print("wrote {s} ({d} bytes, {d} decisions)\n", .{ p, text.len, analysis.decisions.list.items.len });
        } else {
            try out.print("{s}", .{text});
        }
        return;
    }
    if (std.mem.eql(u8, mode, "diff")) {
        var scm: ?[]const u8 = null;
        var golden: ?[]const u8 = null;
        var report: ?[]const u8 = null;
        var skip: ?[]const u8 = null;
        for (args) |a| {
            if (skip) |flag| {
                if (std.mem.eql(u8, flag, "--golden")) golden = a;
                if (std.mem.eql(u8, flag, "--report")) report = a;
                skip = null;
                continue;
            }
            if (std.mem.eql(u8, a, "--golden") or std.mem.eql(u8, a, "--report")) {
                skip = a;
                continue;
            }
            scm = a;
        }
        if (scm == null or golden == null) return usageErr(err_out);
        const src = try readFileAlloc(arena, io, scm.?);
        const golden_text = try readFileAlloc(arena, io, golden.?);
        const schema = parse.parse(arena, scm.?, src) catch |e| return parseFail(err_out, e);
        var analysis = try map.analyze(arena, &schema);
        const text = try emit.emitModels(arena, &analysis);
        const d = try diffmod.diffLines(arena, text, golden_text);
        const h = try ir.hash(arena, &schema);

        var rep: std.ArrayListUnmanaged(u8) = .empty;
        try diffmod.writeReport(arena, &rep, .{
            .app = appFromScm(scm.?),
            .scm = scm.?,
            .golden = golden.?,
        }, &d, &analysis.decisions, h, schema.classes.len, schema.routes.len);
        // Full diff detail after the report.
        try rep.print(arena, "\n## Diff detail\n\n```diff\n", .{});
        try writeUnified(arena, &rep, &d);
        try rep.print(arena, "```\n", .{});

        if (report) |p| {
            try writeFile(io, p, rep.items);
            try out.print("report: {s}\n", .{p});
        }
        try out.print("{s}", .{rep.items});
        return;
    }
    if (std.mem.eql(u8, mode, "forms")) {
        // .ddx form definitions \u2192 web pages. The .scm chain
        // carries the form-inheritance parents; sibling .ddx files
        // (same basename, then every .ddx in each schema directory)
        // carry the layouts.
        var out_dir: ?[]const u8 = null;
        var scm_files: [16][]const u8 = undefined;
        var nscm: usize = 0;
        var skip_flag: ?[]const u8 = null;
        for (args) |a| {
            if (skip_flag) |f| {
                if (std.mem.eql(u8, f, "--out")) out_dir = a;
                skip_flag = null;
                continue;
            }
            if (std.mem.eql(u8, a, "--out")) {
                skip_flag = a;
                continue;
            }
            if (std.mem.endsWith(u8, a, ".scm") and nscm < scm_files.len) {
                scm_files[nscm] = a;
                nscm += 1;
            }
        }
        const dir = out_dir orelse return usageErr(err_out);
        if (nscm == 0) return usageErr(err_out);

        // Merge the schema chain for form-inheritance parents.
        const first = try readFileAlloc(arena, io, scm_files[0]);
        var schema = parse.parse(arena, scm_files[0], first) catch |e| return parseFail(err_out, e);
        for (scm_files[1..nscm]) |sp| {
            const msrc = readFileAlloc(arena, io, sp) catch continue;
            const more = parse.parse(arena, sp, msrc) catch continue;
            schema = try ir.merge(arena, schema, more);
        }

        var doc = front.ddx.Doc{};
        for (scm_files[0..nscm]) |sp| {
            const dpath = try std.fmt.allocPrintSentinel(arena, "{s}dx", .{sp[0 .. sp.len - 3]}, 0);
            const dsrc = readFileAlloc(arena, io, dpath) catch continue;
            const more = front.ddx.parse(arena, dsrc) catch continue;
            for (more.forms.items) |f| try doc.appendForm(arena, f);
        }
        for (scm_files[0..nscm]) |sp| {
            const dir_path = if (std.mem.lastIndexOfScalar(u8, sp, '/')) |p| sp[0..p] else ".";
            const ddir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
            var d = ddir;
            defer d.close(io);
            var dit = d.iterate();
            while (dit.next(io) catch null) |entry| {
                if (entry.kind == .directory) continue;
                if (!std.mem.endsWith(u8, entry.name, ".ddx")) continue;
                const dpath2 = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir_path, entry.name }, 0) catch continue;
                const dsrc2 = readFileAlloc(arena, io, dpath2) catch continue;
                const more2 = front.ddx.parse(arena, dsrc2) catch continue;
                for (more2.forms.items) |f| try doc.appendForm(arena, f);
            }
        }
        const parent_ctx = struct {
            fn parentOf(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
                const sch: *const ir.Schema = @ptrCast(@alignCast(ctx.?));
                const c = map.findClass(sch, name) orelse return null;
                if (c.parent.len == 0 or std.mem.eql(u8, c.parent, "?")) return null;
                return c.parent;
            }
        };
        try doc.inheritControls(arena, parent_ctx.parentOf, @ptrCast(&schema));

        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
        const index_html = try front.ddx.renderIndexHtml(arena, &doc);
        const ipath = try std.fmt.allocPrintSentinel(arena, "{s}/index.html", .{dir}, 0);
        try writeFile(io, ipath, index_html);
        for (doc.forms.items) |*f| {
            const html = try front.ddx.renderFormHtml(arena, f);
            const p = try std.fmt.allocPrintSentinel(arena, "{s}/{s}.html", .{ dir, f.name }, 0);
            try writeFile(io, p, html);
        }
        try out.print("forms: {d} pages emitted to {s}\n", .{ doc.forms.items.len, dir });
        return;
    }
    if (std.mem.eql(u8, mode, "corpus")) {
        var root: ?[]const u8 = null;
        var golden_root: ?[]const u8 = null;
        var out_dir: ?[]const u8 = null;
        var skip: ?[]const u8 = null;
        for (args) |a| {
            if (skip) |flag| {
                if (std.mem.eql(u8, flag, "--golden-root")) golden_root = a;
                if (std.mem.eql(u8, flag, "--out")) out_dir = a;
                skip = null;
                continue;
            }
            if (std.mem.eql(u8, a, "--golden-root") or std.mem.eql(u8, a, "--out")) {
                skip = a;
                continue;
            }
            root = a;
        }
        if (root == null) return usageErr(err_out);
        return corpus(arena, io, out, err_out, root.?, golden_root, out_dir);
    }
    return usageErr(err_out);
}

fn usageErr(err_out: *Io.Writer) !void {
    try err_out.print("{s}", .{usage});
    try err_out.flush();
    return error.Usage;
}

fn parseFail(err_out: *Io.Writer, e: anyerror) !void {
    if (e != error.OutOfMemory) {}
    try err_out.print("{s}\n", .{parse.last_error});
    try err_out.flush();
    return error.ParseFailed;
}

fn writeUnified(alloc: std.mem.Allocator, rep: *std.ArrayListUnmanaged(u8), d: *const diffmod.Diff) !void {
    // Merge adds/removes back into order by lineno for readability.
    var all: std.ArrayListUnmanaged(diffmod.Hunk) = .empty;
    for (d.removes) |h| try all.append(alloc, h);
    for (d.adds) |h| try all.append(alloc, h);
    std.mem.sort(diffmod.Hunk, all.items, {}, struct {
        fn lt(_: void, x: diffmod.Hunk, y: diffmod.Hunk) bool {
            return x.lineno < y.lineno;
        }
    }.lt);
    for (all.items) |h| {
        const prefix: []const u8 = if (h.kind == .remove) "-" else "+";
        try rep.print(alloc, "{s} {s}\n", .{ prefix, h.line });
    }
}

fn appFromScm(path: []const u8) []const u8 {
    // AnyList/AnyListSchema.scm → AnyList (directory component).
    var p = path;
    if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| p = p[0..i];
    if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| p = p[i + 1 ..];
    return p;
}

const goldens = [_]struct { scm_stem: []const u8, app: []const u8 }{
    .{ .scm_stem = "AnyListSchema", .app = "anylist" },
    .{ .scm_stem = "DealerSchema", .app = "dealer" },
    .{ .scm_stem = "JvsCutSchema", .app = "jvsummit" },
    .{ .scm_stem = "JadeStudioModelSchema", .app = "jadestudio" },
};

/// F4 multi-schema goldens: the app's models come from MERGING the
/// listed schemas (first is primary). Unlisted siblings are subsumed.
const merged_goldens = [_]struct { primary_stem: []const u8, siblings: []const []const u8, app: []const u8 }{
    .{ .primary_stem = "JadeStudioModelSchema", .siblings = &.{"JadeStudioOrbSchema"}, .app = "jadestudio" },
};

fn goldenAppFor(stem: []const u8) ?[]const u8 {
    for (goldens) |g| {
        if (std.mem.eql(u8, g.scm_stem, stem)) return g.app;
    }
    return null;
}

fn corpus(
    arena: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    err_out: *Io.Writer,
    root: []const u8,
    golden_root: ?[]const u8,
    out_dir: ?[]const u8,
) !void {
    var index: std.ArrayListUnmanaged(u8) = .empty;
    try index.print(arena, "# zom-convert corpus report\n\n| scm | ir hash | classes | routes | emitted | golden diff |\n| --- | --- | --- | --- | --- | --- |\n", .{});

    // Collect .scm files (bounded).
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    try collectScm(arena, io, root, &paths);

    for (paths.items) |path| {
        const src = try readFileAlloc(arena, io, path);
        var schema = parse.parse(arena, path, src) catch {
            try err_out.print("FAIL {s}: {s}\n", .{ path, parse.last_error });
            try err_out.flush();
            return error.ParseFailed;
        };
        // F4: merged goldens pull in their sibling schemas (same dir).
        const stem_m = fileStem(path);
        for (merged_goldens) |mg| {
            if (!std.mem.eql(u8, mg.primary_stem, stem_m)) continue;
            for (mg.siblings) |sib| {
                var found: ?[]const u8 = null;
                for (paths.items) |p2| {
                    if (std.mem.eql(u8, fileStem(p2), sib)) found = p2;
                }
                const sib_path = found orelse continue;
                const next = parse.parse(arena, sib_path, try readFileAlloc(arena, io, sib_path)) catch {
                    try err_out.print("FAIL sibling {s}\n", .{sib_path});
                    try err_out.flush();
                    return error.ParseFailed;
                };
                schema = try ir.merge(arena, schema, next);
            }
        }
        var analysis = try map.analyze(arena, &schema);
        const stem0 = fileStem(path);
        if (golden_root) |gr0| {
            if (goldenAppFor(stem0)) |app0| {
                const op = std.fmt.allocPrintSentinel(arena, "{s}/{s}/convert.overlay", .{ gr0, app0 }, 0) catch null;
                if (op) |opp| {
                    if (std.Io.Dir.cwd().access(io, opp, .{})) |_| {
                        const overlay_src = readFileAlloc(arena, io, opp) catch null;
                        if (overlay_src) |osrc| try emit.applyOverlay(arena, &analysis, osrc);
                    } else |_| {}
                }
            }
        }
        const text = try emit.emitModels(arena, &analysis);
        const h = try ir.hash(arena, &schema);

        const stem = fileStem(path);
        var diff_cell: []const u8 = "—";
        var golden_path: ?[]const u8 = null;
        if (golden_root) |gr| {
            if (goldenAppFor(stem)) |app| {
                const gp = try std.fmt.allocPrintSentinel(arena, "{s}/{s}/src/models/models.zig", .{ gr, app }, 0);
                if (std.Io.Dir.cwd().access(io, gp, .{})) |_| {
                    golden_path = gp;
                } else |_| {}
            }
        }

        var d: ?diffmod.Diff = null;
        if (golden_path) |gp| {
            const golden_text = try readFileAlloc(arena, io, gp);
            d = try diffmod.diffLines(arena, text, golden_text);
            const total = d.?.common + d.?.adds.len + d.?.removes.len;
            const pct: u64 = if (total > 0) d.?.common * 100 / total else 0;
            diff_cell = try std.fmt.allocPrint(arena, "{d}% (+{d}/-{d})", .{ pct, d.?.adds.len, d.?.removes.len });
        }

        // Write per-app artifacts when requested.
        if (out_dir) |od| {
            const models_path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}.models.zig", .{ od, stem }, 0);
            try writeFile(io, models_path, text);
            const report_path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}.report.md", .{ od, stem }, 0);
            var rep: std.ArrayListUnmanaged(u8) = .empty;
            try diffmod.writeReport(arena, &rep, .{
                .app = stem,
                .scm = path,
                .golden = if (golden_path) |gp| gp else "",
            }, if (d) |*dd| dd else null, &analysis.decisions, h, schema.classes.len, schema.routes.len);
            try writeFile(io, report_path, rep.items);
        }

        try index.print(arena, "| {s} | `{x:0>16}` | {d} | {d} | {d}B | {s} |\n", .{
            path, h, schema.classes.len, schema.routes.len, text.len, diff_cell,
        });
    }
    try out.print("{s}", .{index.items});
    if (out_dir) |od| {
        const ip = try std.fmt.allocPrintSentinel(arena, "{s}/index.md", .{od}, 0);
        try writeFile(io, ip, index.items);
    }
}

fn fileStem(path: []const u8) []const u8 {
    var p = path;
    if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| p = p[i + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, p, '.')) |i| p = p[0..i];
    return p;
}

fn collectScm(arena: std.mem.Allocator, io: Io, dir_path: []const u8, out_paths: *std.ArrayListUnmanaged([]const u8)) !void {
    // Simple recursive walk via Dir.Iterator (bounded depth).
    try collectScmDepth(arena, io, dir_path, out_paths, 0);
}

fn collectScmDepth(arena: std.mem.Allocator, io: Io, dir_path: []const u8, out_paths: *std.ArrayListUnmanaged([]const u8), depth: usize) !void {
    if (depth > 6) return;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const child = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, entry.name });
        switch (entry.kind) {
            .directory => try collectScmDepth(arena, io, child, out_paths, depth + 1),
            .file => {
                if (std.mem.endsWith(u8, entry.name, ".scm")) {
                    try out_paths.append(arena, child);
                }
            },
            else => {},
        }
    }
}
