const std = @import("std");
const ir = @import("ir.zig");
const map = @import("map.zig");
const lookup = @import("xlate_lookup.zig");
const core = @import("xlate.zig");
const stmt_mod = @import("xlate_stmt.zig");
const expr_mod = @import("xlate_expr.zig");

const Block = core.Block;
const ExprCtx = core.ExprCtx;
const LoopShape = core.LoopShape;
const MethodXlation = core.MethodXlation;
const XExpr = core.XExpr;
const computedMapping = lookup.computedMapping;
const translateStmt = stmt_mod.translateStmt;
pub const Local = struct {
    name: []const u8,
    type_name: []const u8,
    loop: LoopShape = .none,
    wrapped: bool = false,
};

/// true when a local's shape supports plain assignment (decl exists
/// and is mutable — iterators excluded: they bind at createIterator).
pub fn localIsWritable(ctx: *ExprCtx, name: []const u8) bool {
    const ty = ctx.localType(name) orelse return false;
    if (std.mem.eql(u8, ty, "Iterator")) return false; // bound via createIterator
    if (ctx.a.classByName(ty)) |c| {
        return ctx.a.roleOf(c) == .domain;
    }
    return localSupported(ty);
}

/// true when a local can be READ as a plain Zig value.
pub fn localIsReadable(ctx: *ExprCtx, name: []const u8, ty: []const u8) bool {
    if (ctx.a.classByName(ty)) |c| {
        if (isTaStructClass(ctx, c)) return ctx.isParam(name);
        return ctx.a.roleOf(c) == .domain or std.mem.eql(u8, ty, "Iterator");
    }
    return localSupported(ty);
}

/// A transient/TAF class materialized as a prelude struct (scaffold
/// emitTaStructs) — TA-typed HOOK PARAMS only; locals of these classes
/// keep hand-chosen-shape TODOs (no struct is emitted for them).
pub fn isTaStructClass(ctx: *ExprCtx, c: *const ir.Class) bool {
    const r = ctx.a.roleOf(c);
    return r == .taf or r == .transient;
}

pub fn taAttrKind(tn: []const u8) @TypeOf(@as(XExpr, undefined).kind) {
    if (std.mem.eql(u8, tn, "Integer") or std.mem.eql(u8, tn, "Integer64")) return .int;
    if (std.mem.eql(u8, tn, "Boolean")) return .cond;
    if (std.mem.eql(u8, tn, "String") or std.mem.eql(u8, tn, "StringUtf8") or std.mem.eql(u8, tn, "Binary")) return .str;
    return .value;
}

/// Locals whose JADE type has no faithful Zig local shape
/// (Time/Date/TimeStamp/Decimal glue): they emit NO decl, and reads
/// or assignments targeting them stay TODO (honest hand-fill sites).
pub fn localSupported(ty: []const u8) bool {
    if (std.mem.eql(u8, ty, "Integer") or std.mem.eql(u8, ty, "Integer64")) return true;
    if (std.mem.eql(u8, ty, "Boolean")) return true;
    if (std.mem.eql(u8, ty, "String") or std.mem.eql(u8, ty, "StringUtf8")) return true;
    if (std.mem.eql(u8, ty, "Real")) return true;
    if (std.mem.eql(u8, ty, "Iterator")) return true; // decl via createIterator
    if (std.mem.eql(u8, ty, "Time") or std.mem.eql(u8, ty, "TimeStamp") or std.mem.eql(u8, ty, "Date")) return true;
    if (std.mem.eql(u8, ty, "Character")) return true;
    return false;
}

/// The zom type for a time-ish JADE local.
pub fn timeZigType(ty: []const u8) []const u8 {
    if (std.mem.eql(u8, ty, "Date")) return "zom.Date";
    if (std.mem.eql(u8, ty, "TimeStamp")) return "zom.TimeStamp";
    return "zom.Time";
}

pub fn zigLocalDecl(alloc: std.mem.Allocator, a: *map.Analysis, l: Local) ![]const u8 {
    // Iterator locals get their var decl at `x := coll.createIterator()`
    if (std.mem.eql(u8, l.type_name, "Iterator")) return "";
    // Domain class locals are nullable refs; scalars get zero values.
    if (a.classByName(l.type_name)) |c| {
        if (a.roleOf(c) == .domain) {
            return std.fmt.allocPrint(alloc, "    var {s}: ?Ref(models.{s}) = null;\n", .{ l.name, l.type_name });
        }
        // array/dict collection locals: the DECL lives at the
        // `create x transient` line (XlateArr / derived comment) —
        // nothing to emit here
        const r = a.roleOf(c);
        if (r == .array or r == .dict or r == .dyna_dict) return "";
        return std.fmt.allocPrint(alloc, "    // TODO(xlate): local {s} : {s} (hand-chosen shape)\n", .{ l.name, l.type_name });
    }
    if (std.mem.eql(u8, l.type_name, "Time") or std.mem.eql(u8, l.type_name, "TimeStamp") or std.mem.eql(u8, l.type_name, "Date")) {
        return std.fmt.allocPrint(alloc, "    var {s}: {s} = .{{}};\n", .{ l.name, timeZigType(l.type_name) });
    }
    if (std.mem.eql(u8, l.type_name, "Character")) {
        return std.fmt.allocPrint(alloc, "    var {s}: u8 = 0;\n", .{l.name});
    }
    if (!localSupported(l.type_name)) {
        return std.fmt.allocPrint(alloc, "    // TODO(xlate): local {s} : {s}\n", .{ l.name, l.type_name });
    }
    if (std.mem.eql(u8, l.type_name, "Integer") or std.mem.eql(u8, l.type_name, "Integer64")) {
        return std.fmt.allocPrint(alloc, "    var {s}: i64 = 0;\n", .{l.name});
    }
    if (std.mem.eql(u8, l.type_name, "Boolean")) {
        return std.fmt.allocPrint(alloc, "    var {s}: bool = false;\n", .{l.name});
    }
    if (std.mem.eql(u8, l.type_name, "Real")) {
        return std.fmt.allocPrint(alloc, "    var {s}: f64 = 0;\n", .{l.name});
    }
    if (std.mem.eql(u8, l.type_name, "String") or std.mem.eql(u8, l.type_name, "StringUtf8")) {
        return std.fmt.allocPrint(alloc, "    var {s}: []const u8 = \"\";\n", .{l.name});
    }
    return std.fmt.allocPrint(alloc, "    var {s}: ?{s} = null; // TODO(xlate): local type {s}\n", .{ l.name, l.type_name, l.type_name });
}

/// Post-pass: emitted `var NAME: ...` decls that the body never uses
/// are dropped (Zig: unused local), and never-mutated ones become
/// `const` (Zig: local variable is never mutated). Comment text is
/// ignored (TODO lines echo source names).
pub fn pruneDecls(alloc: std.mem.Allocator, body: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var lines = std.mem.splitScalar(u8, body, '\n');
    var all: std.ArrayListUnmanaged([]const u8) = .empty;
    while (lines.next()) |l| try all.append(alloc, l);
    for (all.items, 0..) |l, li| {
        // decl shapes: `var NAME: ...` (locals) and `var NAME = ...`
        // (iterator bindings), any indent
        const ind_len = l.len - std.mem.trimStart(u8, l, " ").len;
        const ind = l[0..ind_len];
        const body_part = l[ind_len..];
        if (!std.mem.startsWith(u8, body_part, "var ")) {
            try out.appendSlice(alloc, l);
            try out.appendSlice(alloc, "\n");
            continue;
        }
        const rest = body_part["var ".len..];
        const terminator: u8 = if (std.mem.indexOfScalar(u8, rest, ':') != null) ':' else '=';
        const term_at = std.mem.indexOfScalar(u8, rest, terminator) orelse {
            try out.print(alloc, "{s}\n", .{l});
            continue;
        };
        const name = std.mem.trim(u8, rest[0..term_at], " \t");
        // scan the other lines (code only, comments stripped)
        var used = false;
        var mutated = false;
        for (all.items, 0..) |other, oi| {
            if (oi == li) continue;
            var code = other;
            if (std.mem.indexOf(u8, code, "//")) |c| code = code[0..c];
            var i: usize = 0;
            while (std.mem.indexOfPos(u8, code, i, name)) |at| {
                // a preceding `.` makes it a field/method access
                // (`models.hand(tx, p)`), not a use of the local
                const before_ok = at == 0 or (!std.ascii.isAlphanumeric(code[at - 1]) and code[at - 1] != '_' and code[at - 1] != '.');
                const end = at + name.len;
                const after_ok = end >= code.len or !std.ascii.isAlphanumeric(code[end]) and code[end] != '_';
                if (before_ok and after_ok) {
                    used = true;
                    // mutation: NAME [space]* = (not ==)
                    var j = end;
                    while (j < code.len and (code[j] == ' ' or code[j] == '\t')) j += 1;
                    if (j < code.len) {
                        const op = code[j];
                        // = (not ==), += -= *= /=
                        if (op == '=' and (j + 1 >= code.len or code[j + 1] != '=')) mutated = true;
                        if ((op == '+' or op == '-' or op == '*' or op == '/') and j + 1 < code.len and code[j + 1] == '=') mutated = true;
                    }
                }
                i = at + 1;
            }
        }
        if (!used) continue; // drop the decl
        if (!mutated and terminator == ':') {
            try out.print(alloc, "{s}const {s}\n", .{ ind, rest });
        } else {
            try out.print(alloc, "{s}\n", .{l});
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Translate the epilog section into a `defer` block (finally
/// semantics; runs after every exit — plan rule 2/3 territory).
pub fn emitEpilogDefer(ctx: *ExprCtx, loopvars: *std.ArrayListUnmanaged(Local), epilog_lines: []const []const u8, out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator) !void {
    if (epilog_lines.len == 0) return;
    var sub: std.ArrayListUnmanaged(u8) = .empty;
    // epilog gets a FRESH block stack (the main body's is mid-flight)
    var epi_blocks: std.ArrayListUnmanaged(Block) = .empty;
    const saved_blocks = ctx.blocks;
    ctx.blocks = &epi_blocks;
    try sub.appendSlice(alloc, "    // JADE epilog — finally-block semantics (runs after every exit)\n    defer {\n");
    for (epilog_lines) |el| {
        _ = try translateStmt(ctx, loopvars, el, &sub, alloc);
    }
    // any unclosed blocks inside the epilog: close them
    while (epi_blocks.items.len > 0) {
        _ = epi_blocks.pop();
        try sub.appendSlice(alloc, "    }\n");
    }
    ctx.blocks = saved_blocks;
    try sub.appendSlice(alloc, "    }\n");
    // defer blocks cannot `try` — `try X;` becomes `X catch {};`
    // (epilog cleanup failures are swallowed; the main path's errors
    // propagate from the body itself)
    const fixed = try rewriteTryForDefer(alloc, sub.items);
    // indent one level deeper
    var it = std.mem.splitScalar(u8, fixed, '\n');
    while (it.next()) |ln| {
        if (ln.len > 0) {
            try out.appendSlice(alloc, "    ");
            try out.appendSlice(alloc, ln);
        }
        try out.appendSlice(alloc, "\n");
    }
}

/// `try X;` → `X catch {};` line-by-line (defer-safe).
pub fn rewriteTryForDefer(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const trimmed = std.mem.trimStart(u8, raw, " ");
        if (std.mem.startsWith(u8, trimmed, "try ") and std.mem.endsWith(u8, trimmed, ";")) {
            const ind_len = raw.len - trimmed.len;
            try out.appendSlice(alloc, raw[0..ind_len]);
            try out.appendSlice(alloc, trimmed["try ".len .. trimmed.len - 1]);
            try out.appendSlice(alloc, " catch {};\n");
        } else {
            try out.appendSlice(alloc, raw);
            try out.appendSlice(alloc, "\n");
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Join `if`/`elseif` continuation lines: a bare `if` (no `then`)
/// absorbs following lines (conditions, `and`/`or` leaders) until the
/// `then` line; likewise `elseif`. Blank/comment lines end nothing.
pub fn joinMultilineConditions(alloc: std.mem.Allocator, body: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var it = std.mem.splitScalar(u8, body, '\n');
    var pending: std.ArrayListUnmanaged(u8) = .empty;
    var in_cond = false;
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (in_cond) {
            if (std.mem.eql(u8, line, "then")) {
                // close the joined condition
                try pending.appendSlice(alloc, " then");
                try out.appendSlice(alloc, pending.items);
                try out.appendSlice(alloc, "\n");
                pending = .empty;
                in_cond = false;
                continue;
            }
            if (line.len > 0) {
                try pending.appendSlice(alloc, " ");
                try pending.appendSlice(alloc, line);
            }
            continue;
        }
        if (std.mem.eql(u8, line, "if")) {
            in_cond = true;
            try pending.appendSlice(alloc, "if");
            continue;
        }
        if (std.mem.startsWith(u8, line, "elseif") and !std.mem.endsWith(u8, line, "then") and std.mem.indexOf(u8, line, " then") == null) {
            in_cond = true;
            try pending.appendSlice(alloc, line);
            continue;
        }
        try out.appendSlice(alloc, line);
        try out.appendSlice(alloc, "\n");
    }
    if (pending.items.len > 0) {
        try out.appendSlice(alloc, pending.items);
        try out.appendSlice(alloc, "\n");
    }
    return out.toOwnedSlice(alloc);
}

pub fn translateMethod(alloc: std.mem.Allocator, a: *map.Analysis, cls: *const ir.Class, method: *const ir.Method, body: []const u8) !MethodXlation {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var locals: std.ArrayListUnmanaged(Local) = .empty;
    var blocks: std.ArrayListUnmanaged(Block) = .empty;
    var iters: std.ArrayListUnmanaged([]const u8) = .empty;
    // params are typed locals (Phase B): create calls and chains read them
    for (method.params) |p| {
        try locals.append(alloc, .{ .name = p.name, .type_name = p.jade_type });
    }
    var loopvars: std.ArrayListUnmanaged(Local) = .empty;
    // names bound by foreach later in the body — don't emit var decls
    var foreach_names: std.ArrayListUnmanaged([]const u8) = .empty;
    {
        var scan = std.mem.splitScalar(u8, body, '\n');
        while (scan.next()) |sl| {
            const t = std.mem.trim(u8, sl, " \t\r");
            if (std.mem.startsWith(u8, t, "foreach ") and std.mem.indexOf(u8, t, " in ") != null) {
                const between = t["foreach ".len..std.mem.indexOf(u8, t, " in ").?];
                const vn = std.mem.trim(u8, between, " \t\r");
                if (vn.len > 0) foreach_names.append(alloc, vn) catch {};
            }
        }
    }
    // JADE `epilog` sections are FINALLY blocks — they run after every
    // exit (including returns). Translate them into a `defer` emitted
    // with the decls, and skip the lines in the main walk.
    var epilog_lines: std.ArrayListUnmanaged([]const u8) = .empty;
    {
        var scan = std.mem.splitScalar(u8, body, '\n');
        var in_epilog = false;
        while (scan.next()) |raw| {
            const t = std.mem.trim(u8, raw, " \t\r");
            if (!in_epilog) {
                if (std.mem.eql(u8, t, "epilog")) in_epilog = true;
                continue;
            }
            if (std.mem.eql(u8, t, "end;") or std.mem.eql(u8, t, "end")) break;
            if (t.len == 0 or std.mem.startsWith(u8, t, "//")) continue;
            try epilog_lines.append(alloc, t);
        }
    }
    var ctx = ExprCtx{ .alloc = alloc, .a = a, .cls = cls, .locals = locals.items, .params = method.params, .method = method.name, .loopvars = loopvars.items, .blocks = &blocks, .iters = &iters };
    var done: usize = 0;
    var total: usize = 0;
    // JADE get/set MAPPING methods over virtual Decimal attrs are
    // subsumed by the emitted computed helpers ({attr}Value/Display)
    if (computedMapping(&ctx, cls, method.name) != null) {
        const body_z = std.fmt.allocPrint(alloc, "    // JADE {s} mapping — subsumed by the computed helper (models.{s}Value)\n", .{ method.name, map.snake(alloc, method.name) catch method.name }) catch "";
        return .{ .body = body_z, .done = 1, .total = 1 };
    }

    // multi-line conditions: JADE allows `if\n  cond\n  and cond\nthen` —
    // join continuation lines into single statements before the walk
    const joined_body = joinMultilineConditions(alloc, body) catch body;
    var lines = std.mem.splitScalar(u8, joined_body, '\n');
    // the parser includes the signature line (`name(params);`) — skip it
    var seen_begin = false;
    if (lines.next()) |first| {
        const f = std.mem.trim(u8, first, " \t\r");
        const is_sig = std.mem.indexOfScalar(u8, f, '(') != null and std.mem.indexOf(u8, f, method.name) == 0;
        if (is_sig) {
            // consumed
        } else if (std.mem.eql(u8, f, "begin")) {
            seen_begin = true;
        } else {
            // not a signature — process it below by re-winding: simplest
            // is to re-split from the start minus this line; instead we
            // just handle it inline here as a statement.
            total += 1;
            const ok0 = try translateStmt(&ctx, &loopvars, f, &out, alloc);
            if (ok0) done += 1;
        }
    }
    var in_vars = false;
    var locals_emitted = false;
    var in_main_epilog = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "//")) continue;
        if (std.mem.eql(u8, line, "vars")) {
            in_vars = true;
            continue;
        }
        if (in_vars) {
            if (std.mem.eql(u8, line, "begin") or std.mem.indexOfScalar(u8, line, ':') == null) {
                // `begin` (or a non-decl line) terminates the vars
                // block — BOTH styles: single-line (`vars x: T; y: U;`)
                // and one-decl-per-line (dealer/jvsummit shape).
                in_vars = false;
                locals_emitted = true;
                for (locals.items) |l| {
                    var is_param = false;
                    for (method.params) |p| {
                        if (std.mem.eql(u8, p.name, l.name)) is_param = true;
                    }
                    // vars-declared foreach names are WRAPPED loop vars:
                    // their decl must exist (loop capture binds into it)
                    if (!is_param) {
                        try out.appendSlice(alloc, try zigLocalDecl(alloc, a, l));
                    }
                }
                if (std.mem.eql(u8, line, "begin")) {
                    seen_begin = true;
                    try emitEpilogDefer(&ctx, &loopvars, epilog_lines.items, &out, alloc);
                    continue;
                }
                continue;
            }
            var parts = std.mem.splitScalar(u8, line, ';');
            while (parts.next()) |p| {
                const decl = std.mem.trim(u8, p, " \t\r");
                if (decl.len == 0) continue;
                const colon = std.mem.indexOfScalar(u8, decl, ':') orelse continue;
                const name = std.mem.trim(u8, decl[0..colon], " \t\r");
                const ty = std.mem.trim(u8, decl[colon + 1 ..], " \t\r");
                if (name.len == 0 or ty.len == 0) continue;
                try locals.append(alloc, .{ .name = name, .type_name = ty });
                ctx.locals = locals.items;
            }
            // a decl line does NOT terminate the block — the next
            // line may be another decl (multi-line vars)
            continue;
        }
        if (!seen_begin) {
            if (std.mem.eql(u8, line, "begin")) {
                seen_begin = true;
                continue;
            }
            // pre-begin lines are declarations (params/vars headers)
            continue;
        }
        if (std.mem.eql(u8, line, "epilog")) {
            in_main_epilog = true;
            continue;
        }
        if (in_main_epilog) continue; // translated into the defer
        if (std.mem.eql(u8, line, "end;")) continue;
        total += 1;
        const ok = try translateStmt(&ctx, &loopvars, line, &out, alloc);
        if (ok) done += 1;
        ctx.loopvars = loopvars.items;
    }
    if (locals.items.len > 0 and !locals_emitted) {
        for (locals.items) |l| {
            var is_param = false;
            for (method.params) |p| {
                if (std.mem.eql(u8, p.name, l.name)) is_param = true;
            }
            if (!is_param) {
                try out.appendSlice(alloc, try zigLocalDecl(alloc, a, l));
            }
        }
    }
    return .{ .body = try pruneDecls(alloc, try out.toOwnedSlice(alloc)), .done = done, .total = total };
}
