const std = @import("std");
const ir = @import("ir.zig");
const map = @import("map.zig");
const core = @import("xlate.zig");
const lookup = @import("xlate_lookup.zig");
const emit_mod = @import("xlate_emit.zig");
const expr_mod = @import("xlate_expr.zig");

const BlockKind = core.BlockKind;
const ExprCtx = core.ExprCtx;
const Tok = core.Tok;
const argZig = core.argZig;
const findIdxRead = core.findIdxRead;
const recordIdxRead = core.recordIdxRead;
const tokenizeLine = core.tokenizeLine;
const argList = lookup.argList;
const dictAccessor = lookup.dictAccessor;
const fieldExists = lookup.fieldExists;
const fieldIsRef = lookup.fieldIsRef;
const fieldIsTimeStamp = lookup.fieldIsTimeStamp;
const hasRootExtent = lookup.hasRootExtent;
const isControllerRef = lookup.isControllerRef;
const matchBracket = lookup.matchBracket;
const matchParen = lookup.matchParen;
const refTargetClass = lookup.refTargetClass;
const zigFieldName = lookup.zigFieldName;
const isDictLocal = expr_mod.isDictLocal;
const translateExpr = expr_mod.translateExpr;
const Local = emit_mod.Local;
const localIsWritable = emit_mod.localIsWritable;
pub fn translateBeginTimer(ctx: *ExprCtx, line: []const u8, owner_zig: []const u8, rest: []const Tok, out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator) !bool {
    const close = matchParen(rest) orelse return failStmt(alloc, out, line, "unbalanced beginTimer");
    // rest starts AT '(': close is its offset here — span is close+1
    if (close + 1 != rest.len) return failStmt(alloc, out, line, "trailing tokens after beginTimer");
    const args = argList(ctx, rest[1..close]);
    if (args.len != 3) return failStmt(alloc, out, line, "beginTimer arity");
    for (args) |a| {
        if (a.kind == .unknown) return failStmt(alloc, out, line, ctx.err);
    }
    try out.print(alloc, "    try xlateBeginTimer(tx, {s}, {s}, {s}, {s});\n", .{ owner_zig, args[0].zig, args[1].zig, args[2].zig });
    return true;
}

/// self.endTimer(tag) — cancels the (serial, tag) timer.
pub fn translateEndTimer(ctx: *ExprCtx, line: []const u8, owner_zig: []const u8, rest: []const Tok, out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator) !bool {
    const close = matchParen(rest) orelse return failStmt(alloc, out, line, "unbalanced endTimer");
    // rest starts AT '(': close is its offset here — span is close+1
    if (close + 1 != rest.len) return failStmt(alloc, out, line, "trailing tokens after endTimer");
    const args = argList(ctx, rest[1..close]);
    if (args.len != 1) return failStmt(alloc, out, line, "endTimer arity");
    if (args[0].kind == .unknown) return failStmt(alloc, out, line, ctx.err);
    try out.print(alloc, "    try xlateEndTimer(tx, {s}, {s});\n", .{ owner_zig, args[0].zig });
    return true;
}

/// A parsed JADE expression reduced to (zig_text, kind). `.opt` is a
/// NULLABLE local/loopvar read: raw for null-checks and optional
/// assignments, unwrapped (orelse error.JadeNull) at arg/value sites.
pub fn translateStmt(ctx: *ExprCtx, loopvars: *std.ArrayListUnmanaged(Local), line_in: []const u8, out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator) !bool {
    var line = std.mem.trim(u8, line_in, " \t\r");
    if (line.len == 0) return true;
    if (std.mem.startsWith(u8, line, "//")) {
        try out.print(alloc, "    {s}\n", .{try sanitizeComment(alloc, line)});
        return true;
    }
    // inline trailing comments (`stmt; // note`) — cut at // outside
    // string literals (the tokenizer has no comment token)
    {
        var cut: ?usize = null;
        var in_str = false;
        var k: usize = 0;
        while (k + 1 < line.len) : (k += 1) {
            if (line[k] == '"') in_str = !in_str;
            if (!in_str and line[k] == '/' and line[k + 1] == '/') {
                cut = k;
                break;
            }
        }
        if (cut) |c| line = std.mem.trimEnd(u8, line[0..c], " \t\r");
    }
    // trailing `;` is JADE statement punctuation
    if (std.mem.endsWith(u8, line, ";")) line = std.mem.trim(u8, line[0 .. line.len - 1], " \t\r");

    ctx.err = null; // per-statement: report THIS line's failure
    const toks = try tokenizeLine(alloc, line);
    // swap-fusion needs the two writes ADJACENT — a non-write
    // statement (that isn't the read feeding it) invalidates pairing;
    // simplest safe rule: only indexed WRITES may follow a write
    const is_idx_write_stmt = toks.len > 3 and toks[0].kind == .ident and
        (std.mem.eql(u8, toks[0].text, "self") or ctx.localType(toks[0].text) != null or ctx.isLoopVar(toks[0].text) != null) and
        toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and toks[2].kind == .ident and
        toks[3].kind == .op and std.mem.eql(u8, toks[3].text, "[");
    if (!is_idx_write_stmt) ctx.prev_idx_write = null;

    // inside an untranslated block: keep everything as comments so a
    // mid-block `return` can't strand following statements; openers
    // still push failed blocks so their closers stay balanced
    if (ctx.blocks.items.len > 0) {
        const top = &ctx.blocks.items[ctx.blocks.items.len - 1];
        if (!top.ok) {
            const w0 = if (toks.len > 0 and toks[0].kind == .ident) toks[0].text else "";
            const is_closer = std.mem.eql(u8, w0, "endif") or std.mem.eql(u8, w0, "else") or
                std.mem.eql(u8, w0, "elseif") or std.mem.eql(u8, w0, "endforeach") or
                std.mem.eql(u8, w0, "endfor") or std.mem.eql(u8, w0, "endwhile") or
                std.mem.eql(u8, w0, "endswitch") or std.mem.eql(u8, w0, "case") or
                std.mem.eql(u8, w0, "default");
            if (!is_closer) {
                const is_opener = std.mem.eql(u8, w0, "if") or std.mem.eql(u8, w0, "foreach") or
                    std.mem.eql(u8, w0, "while") or std.mem.eql(u8, w0, "switch");
                if (is_opener) {
                    const kind: BlockKind = if (std.mem.eql(u8, w0, "if"))
                        .if_blk
                    else if (std.mem.eql(u8, w0, "foreach"))
                        .loop
                    else if (std.mem.eql(u8, w0, "while"))
                        .while_blk
                    else
                        .switch_blk;
                    try ctx.blocks.append(alloc, .{ .kind = kind, .ok = false });
                }
                try out.print(alloc, "    // JADE {s}\n", .{try sanitizeComment(alloc, std.mem.trim(u8, line, " \t\r"))});
                return false;
            }
        }
    }

    // `self.field := expr` → tx.set
    if (toks.len > 2 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "self") and
        toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and
        toks[2].kind == .ident and toks.len > 3 and toks[3].kind == .op and std.mem.eql(u8, toks[3].text, ":="))
    {
        const field = toks[2].text;
        const val = translateExpr(ctx, toks[4..], 0);
        if (val.kind != .unknown) {
            // null only stores into OPTIONAL fields (refs); scalar
            // attrs are non-optional in the emitted models
            if (std.mem.eql(u8, val.zig, "null") and !fieldIsRef(ctx, ctx.cls, field)) {
                try todoLine(alloc, out, line, "null into non-optional field");
                return false;
            }
            const fname = zigFieldName(ctx, ctx.cls, field) orelse {
                // controller-ref writes are subsumed: root membership
                // is fixed at creation (the ref was skipped in emission)
                if (isControllerRef(ctx, ctx.cls, field)) {
                    try out.print(alloc, "    // JADE {s} := … — controller ref subsumed by root membership\n", .{field});
                    return true;
                }
                try todoLine(alloc, out, line, "ref skipped in emission (reach via inverse)");
                return false;
            };
            // civil now → epoch for TimeStamp fields (hand-port convention:
            // timestamp := app.getUTCTime() stores wallClockMillis)
            var val_zig = val.zig;
            if (val.kind == .time and fieldIsTimeStamp(ctx, ctx.cls, field) and
                std.mem.indexOf(u8, val.zig, "wallClockMillis") != null)
            {
                val_zig = "zom.TimeStamp{ .millis = zom.wallClockMillis() }";
            }
            try out.print(alloc, "    try tx.set(self, .{s}, {s});\n", .{ fname, val_zig });
            return true;
        }
        try todoLine(alloc, out, line, ctx.err);
        return false;
    }

    // `x.coll[i] := v` — indexed write on a dict/array-typed ref
    if (toks.len > 5 and toks[0].kind == .ident and
        (std.mem.eql(u8, toks[0].text, "self") or ctx.localType(toks[0].text) != null or ctx.isLoopVar(toks[0].text) != null) and
        toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and toks[2].kind == .ident and
        toks[3].kind == .op and std.mem.eql(u8, toks[3].text, "["))
    {
        const close = matchBracket(toks[3..]) orelse {
            try todoLine(alloc, out, line, "unbalanced index write");
            return false;
        };
        if (3 + close + 1 < toks.len and toks[3 + close + 1].kind == .op and std.mem.eql(u8, toks[3 + close + 1].text, ":=")) {
            const base = toks[0].text;
            const coll = toks[2].text;
            const idx = translateExpr(ctx, toks[4 .. 3 + close], 0);
            const val = translateExpr(ctx, toks[3 + close + 2 ..], 0);
            if (idx.kind != .unknown and val.kind != .unknown) {
                var owner_cls2: ?*const ir.Class = null;
                var owner_zig2: []const u8 = base;
                if (std.mem.eql(u8, base, "self")) {
                    owner_cls2 = ctx.cls;
                } else if (ctx.isLoopVar(base)) |ty| {
                    owner_cls2 = ctx.a.classByName(ty);
                } else if (ctx.localType(base)) |ty| {
                    owner_cls2 = ctx.a.classByName(ty);
                    if (owner_cls2 != null and !ctx.isParam(base)) {
                        owner_zig2 = std.fmt.allocPrint(alloc, "({s} orelse return error.JadeNull)", .{base}) catch return failStmt(alloc, out, line, "oom");
                    }
                }
                if (owner_cls2 != null) {
                    if (dictAccessor(alloc, ctx.a, owner_cls2.?, coll)) |acc| {
                        const seq_zig = std.fmt.allocPrint(alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig2 }) catch return failStmt(alloc, out, line, "oom");
                        const val_zig = argZig(alloc, val) catch return failStmt(alloc, out, line, "oom");
                        // Fisher–Yates swap fusion (zom_issues #1): two
                        // ADJACENT writes `seq[a] := x_b; seq[b] := x_a`
                        // where x_a/x_b were read from seq at a/b lower
                        // to ONE tx.seqSwap (O(n²) staged deltas → O(1))
                        if (ctx.prev_idx_write) |pw| {
                            // cross pattern: cur val was READ at the PREV
                            // position, prev val was READ at the CUR one
                            const cross = pw.val_local.len > 0 and val.kind == .opt and
                                findIdxRead(ctx, val.zig, pw.seq, pw.a) and
                                findIdxRead(ctx, pw.val_local, pw.seq, idx.zig) and
                                std.mem.eql(u8, pw.seq, seq_zig) and !std.mem.eql(u8, pw.a, idx.zig);
                            if (cross) {
                                // drop the previous seqSetAt line, emit the swap
                                out.items.len -= pw.line_len;
                                try out.print(alloc, "    try tx.seqSwap({s}, @intCast({s} - 1), @intCast({s} - 1));\n", .{ seq_zig, pw.a, idx.zig });
                                ctx.prev_idx_write = null;
                                return true;
                            }
                        }
                        const before = out.items.len;
                        try out.print(alloc, "    try tx.seqSetAt({s}, @intCast({s} - 1), {s});\n", .{ seq_zig, idx.zig, val_zig });
                        ctx.prev_idx_write = .{ .seq = seq_zig, .a = idx.zig, .val_local = if (val.kind == .opt) val.zig else "", .line_len = out.items.len - before };
                        return true;
                    }
                }
                try todoLine(alloc, out, line, "indexed write on non-collection");
                return false;
            }
            try todoLine(alloc, out, line, ctx.err);
            return false;
        }
    }

    // `x.field := e` where x is a ref (param/local/loopvar)
    if (toks.len > 4 and toks[0].kind == .ident and toks[1].kind == .op and
        std.mem.eql(u8, toks[1].text, ".") and toks[2].kind == .ident and
        toks[3].kind == .op and std.mem.eql(u8, toks[3].text, ":=") and
        (ctx.localType(toks[0].text) != null or ctx.isLoopVar(toks[0].text) != null))
    {
        const base = toks[0].text; // verbatim — JADE idents are valid Zig
        const field = toks[2].text;
        const val = translateExpr(ctx, toks[4..], 0);
        if (val.kind != .unknown) {
            const fcls: *const ir.Class = blk: {
                if (ctx.isLoopVar(base)) |ty| break :blk ctx.a.classByName(ty) orelse ctx.cls;
                if (ctx.localType(base)) |ty| break :blk ctx.a.classByName(ty) orelse ctx.cls;
                break :blk ctx.cls;
            };
            if (std.mem.eql(u8, val.zig, "null") and !fieldIsRef(ctx, fcls, field)) {
                try todoLine(alloc, out, line, "null into non-optional field");
                return false;
            }
            const fname = zigFieldName(ctx, fcls, field) orelse {
                try todoLine(alloc, out, line, "ref skipped in emission (reach via inverse)");
                return false;
            };
            var owner_zig: []const u8 = base;
            const wrapped_loopvar = ctx.isLoopVar(base) != null and ctx.isWrappedLoopVar(base);
            if (!ctx.isParam(base) and (ctx.isLoopVar(base) == null or wrapped_loopvar)) {
                owner_zig = std.fmt.allocPrint(alloc, "({s} orelse return error.JadeNull)", .{base}) catch return failStmt(alloc, out, line, "oom");
            }
            try out.print(alloc, "    try tx.set({s}, .{s}, {s});\n", .{ owner_zig, fname, val.zig });
            return true;
        }
        try todoLine(alloc, out, line, ctx.err);
        return false;
    }

    // `local += e` and friends (compound assignment on i64 locals)
    {
        var cat: ?usize = null;
        var cop: []const u8 = "";
        for (toks, 0..) |t, i| {
            if (t.kind == .op and (std.mem.eql(u8, t.text, "+=") or std.mem.eql(u8, t.text, "-=") or
                std.mem.eql(u8, t.text, "*=") or std.mem.eql(u8, t.text, "/=")))
            {
                cat = i;
                cop = t.text;
                break;
            }
        }
        if (cat) |i| {
            if (i == 1 and toks[0].kind == .ident) {
                const name = toks[0].text;
                const val = translateExpr(ctx, toks[i + 1 ..], 0);
                if (val.kind != .unknown and localIsWritable(ctx, name) and
                    (ctx.localType(name) != null and std.mem.eql(u8, ctx.localType(name).?, "Integer")))
                {
                    try out.print(alloc, "    {s} {s} {s};\n", .{ name, cop, val.zig });
                    return true;
                }
            }
            try todoLine(alloc, out, line, ctx.err orelse "compound assign target");
            return false;
        }
    }

    // `local := expr` (the := may sit anywhere — binary RHS)
    {
        var assign_at: ?usize = null;
        for (toks, 0..) |t, i| {
            if (t.kind == .op and std.mem.eql(u8, t.text, ":=")) {
                assign_at = i;
                break;
            }
        }
        if (assign_at) |i| {
            const target_toks = toks[0..i];
            if (target_toks.len == 1 and target_toks[0].kind == .ident) {
                const name = target_toks[0].text;
                const val = translateExpr(ctx, toks[i + 1 ..], 0);
                if (val.kind == .iter) {
                    // `iter := coll.createIterator()` — the iterator's
                    // var decl (Iterator locals emit none)
                    try ctx.iters.append(alloc, name);
                    try out.print(alloc, "    var {s} = {s};\n", .{ name, val.zig });
                    return true;
                }
                // implicit self-field write (`email := ...` — JADE
                // drops the `self.`): not a local/loopvar, but a field
                // of the enclosing class
                if (val.kind != .unknown and ctx.localType(name) == null and
                    ctx.isLoopVar(name) == null and fieldExists(ctx, ctx.cls, name))
                {
                    if (std.mem.eql(u8, val.zig, "null") and !fieldIsRef(ctx, ctx.cls, name)) {
                        try todoLine(alloc, out, line, "null into non-optional field");
                        return false;
                    }
                    const fname = zigFieldName(ctx, ctx.cls, name) orelse {
                        try todoLine(alloc, out, line, "ref skipped in emission (reach via inverse)");
                        return false;
                    };
                    try out.print(alloc, "    try tx.set(self, .{s}, {s});\n", .{ fname, val.zig });
                    return true;
                }
                if (val.kind != .unknown and localIsWritable(ctx, name)) {
                    // io scalar params are pointers — assign through
                    const deref: []const u8 = if (ctx.paramIsIoScalar(name)) ".*" else "";
                    // swap-fusion: record `local := base.coll[idx]` reads
                    if (!ctx.paramIsIoScalar(name)) {
                        const rt = toks[i + 1 ..];
                        if (rt.len == 6 and rt[0].kind == .ident and rt[1].kind == .op and std.mem.eql(u8, rt[1].text, ".") and
                            rt[2].kind == .ident and rt[3].kind == .op and std.mem.eql(u8, rt[3].text, "[") and
                            rt[5].kind == .op and std.mem.eql(u8, rt[5].text, "]"))
                        {
                            var read_cls: ?*const ir.Class = null;
                            var read_owner: []const u8 = rt[0].text;
                            if (std.mem.eql(u8, rt[0].text, "self")) {
                                read_cls = ctx.cls;
                            } else if (ctx.localType(rt[0].text)) |ty| {
                                read_cls = ctx.a.classByName(ty);
                                if (!ctx.isParam(rt[0].text)) read_owner = std.fmt.allocPrint(alloc, "({s} orelse return error.JadeNull)", .{rt[0].text}) catch read_owner;
                            }
                            if (read_cls != null) {
                                if (dictAccessor(alloc, ctx.a, read_cls.?, rt[2].text)) |acc| {
                                    const seq_zig = std.fmt.allocPrint(alloc, "try models.{s}(tx, {s})", .{ acc, read_owner }) catch "";
                                    if (seq_zig.len > 0) recordIdxRead(ctx, name, seq_zig, rt[4].text);
                                }
                            }
                        }
                    }
                    try out.print(alloc, "    {s}{s} = {s};\n", .{ name, deref, val.zig });
                    return true;
                }
                if (val.kind != .unknown and !localIsWritable(ctx, name)) {
                    try todoLine(alloc, out, line, "assignment to unsupported-type local");
                    return false;
                }
                try todoLine(alloc, out, line, ctx.err);
                return false;
            }
            // multi-token target (e.g. a `case X: stmt` line whose
            // inline body contains :=) — not an assignment statement;
            // fall through to the remaining handlers
        }
    }

    // `if expr then` — block stack: closers must mirror the opener
    if (toks.len >= 2 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "if") and
        toks[toks.len - 1].kind == .ident and std.mem.eql(u8, toks[toks.len - 1].text, "then"))
    {
        const cond = translateExpr(ctx, toks[1 .. toks.len - 1], 0);
        if (cond.kind != .unknown) {
            try out.print(alloc, "    if ({s}) {{\n", .{cond.zig});
            try ctx.blocks.append(alloc, .{ .kind = .if_blk, .ok = true });
            return true;
        }
        try ctx.blocks.append(alloc, .{ .kind = .if_blk, .ok = false });
        try todoLine(alloc, out, line, ctx.err);
        return false;
    }
    // `elseif expr then` (JADE single word) / `else if expr then`
    if (toks.len >= 3 and toks[0].kind == .ident and
        (std.mem.eql(u8, toks[0].text, "elseif") or
            (std.mem.eql(u8, toks[0].text, "else") and toks.len >= 4 and toks[1].kind == .ident and std.mem.eql(u8, toks[1].text, "if"))) and
        toks[toks.len - 1].kind == .ident and std.mem.eql(u8, toks[toks.len - 1].text, "then"))
    {
        const cond_start: usize = if (std.mem.eql(u8, toks[0].text, "elseif")) 1 else 2;
        const opened = ctx.blocks.items.len > 0 and ctx.blocks.items[ctx.blocks.items.len - 1].kind == .if_blk and ctx.blocks.items[ctx.blocks.items.len - 1].ok;
        if (opened) {
            const cond = translateExpr(ctx, toks[cond_start .. toks.len - 1], 0);
            if (cond.kind != .unknown) {
                try out.print(alloc, "    }} else if ({s}) {{\n", .{cond.zig});
                return true;
            }
            // cond failed: no braces (depth unchanged); endif still
            // closes the original if
            try todoLine(alloc, out, line, ctx.err);
            return false;
        }
        try out.print(alloc, "    // JADE elseif (parent if untranslated)\n", .{});
        return true;
    }
    if (toks.len == 1 and toks[0].kind == .ident) {
        const w = toks[0].text;
        if (std.mem.eql(u8, w, "else")) {
            if (ctx.blocks.pop()) |b| {
                if (b.kind == .if_blk and b.ok) {
                    try out.print(alloc, "    }} else {{\n", .{});
                    // re-open: the endif still needs its closer
                    try ctx.blocks.append(alloc, .{ .kind = .if_blk, .ok = true });
                    return true;
                }
                try ctx.blocks.append(alloc, b);
            }
            try out.print(alloc, "    // JADE else (parent if untranslated)\n", .{});
            return true;
        }
        if (std.mem.eql(u8, w, "endif")) {
            if (ctx.blocks.pop()) |b| {
                if (b.kind == .if_blk and b.ok) {
                    try out.print(alloc, "    }}\n", .{});
                    return true;
                }
                try out.print(alloc, "    // JADE endif (if untranslated)\n", .{});
                return true;
            }
            try out.print(alloc, "    // JADE endif (stray)\n", .{});
            return true;
        }
        if (std.mem.eql(u8, w, "endwhile")) {
            if (ctx.blocks.pop()) |b| {
                if (b.kind == .while_blk and b.ok) {
                    try out.print(alloc, "    }}\n", .{});
                    return true;
                }
                try out.print(alloc, "    // JADE endwhile (while untranslated)\n", .{});
                return true;
            }
            try out.print(alloc, "    // JADE endwhile (stray)\n", .{});
            return true;
        }
        if (std.mem.eql(u8, w, "endswitch")) {
            if (ctx.blocks.pop()) |b| {
                if (b.kind == .switch_blk and b.ok) {
                    if (!b.has_default) try out.print(alloc, "    else => {{}},\n", .{});
                    try out.print(alloc, "    }}\n", .{});
                    return true;
                }
                try out.print(alloc, "    // JADE endswitch (switch untranslated)\n", .{});
                return true;
            }
            try out.print(alloc, "    // JADE endswitch (stray)\n", .{});
            return true;
        }
        if (std.mem.eql(u8, w, "begin")) {
            return true; // JADE block scoping — Zig braces come from if/for
        }
        if (std.mem.eql(u8, w, "end")) {
            return true;
        }
        // transactions: caller owns the zom txn (plan rule 2)
        if (std.mem.eql(u8, w, "beginTransaction")) {
            try out.print(alloc, "    // JADE beginTransaction — the caller owns the zom transaction\n", .{});
            return true;
        }
        if (std.mem.eql(u8, w, "commitTransaction")) {
            try out.print(alloc, "    // JADE commitTransaction — committed by the caller\n", .{});
            return true;
        }
    }

    // `while expr do` / `endwhile`
    if (toks.len >= 3 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "while") and
        toks[toks.len - 1].kind == .ident and std.mem.eql(u8, toks[toks.len - 1].text, "do"))
    {
        const cond = translateExpr(ctx, toks[1 .. toks.len - 1], 0);
        if (cond.kind != .unknown) {
            try out.print(alloc, "    while ({s}) {{\n", .{cond.zig});
            try ctx.blocks.append(alloc, .{ .kind = .while_blk, .ok = true });
            return true;
        }
        try ctx.blocks.append(alloc, .{ .kind = .while_blk, .ok = false });
        try todoLine(alloc, out, line, ctx.err);
        return false;
    }

    // `switch expr do` / `case label: stmts` / `default:` / `endswitch`
    if (toks.len >= 3 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "switch") and
        toks[toks.len - 1].kind == .ident and std.mem.eql(u8, toks[toks.len - 1].text, "do"))
    {
        const operand = translateExpr(ctx, toks[1 .. toks.len - 1], 0);
        if (operand.kind != .unknown) {
            try out.print(alloc, "    switch ({s}) {{\n", .{operand.zig});
            try ctx.blocks.append(alloc, .{ .kind = .switch_blk, .ok = true });
            return true;
        }
        try ctx.blocks.append(alloc, .{ .kind = .switch_blk, .ok = false });
        try todoLine(alloc, out, line, ctx.err);
        return false;
    }
    if (toks.len >= 2 and toks[0].kind == .ident and
        (std.mem.eql(u8, toks[0].text, "case") or std.mem.eql(u8, toks[0].text, "default")))
    {}
    if (toks.len >= 2 and toks[0].kind == .ident and
        (std.mem.eql(u8, toks[0].text, "case") or std.mem.eql(u8, toks[0].text, "default")) and
        ctx.blocks.items.len > 0)
    {
        const top = &ctx.blocks.items[ctx.blocks.items.len - 1];
        if (top.kind == .switch_blk and top.ok) {
            const is_default = std.mem.eql(u8, toks[0].text, "default");
            // find the label/body separator ':'
            var colon: ?usize = null;
            var depth: usize = 0;
            for (toks, 0..) |t, i| {
                if (i == 0) continue;
                if (t.kind == .op and std.mem.eql(u8, t.text, "(")) depth += 1;
                if (t.kind == .op and std.mem.eql(u8, t.text, ")")) depth -|= 1;
                if (depth == 0 and t.kind == .op and std.mem.eql(u8, t.text, ":")) {
                    colon = i;
                    break;
                }
            }
            const colon_at = colon orelse {
                top.case_failed = true;
                try todoLine(alloc, out, line, "case without label separator");
                return false;
            };
            // label: int literal or a class/schema const
            var label: ?[]const u8 = null;
            if (!is_default) {
                const ltoks = toks[1..colon_at];
                if (ltoks.len == 1 and ltoks[0].kind == .int) {
                    label = ltoks[0].text;
                } else if (ltoks.len == 1 and ltoks[0].kind == .ident) {
                    const cname = ltoks[0].text;
                    for (ctx.cls.consts) |k| {
                        if (std.mem.eql(u8, k.name, cname)) {
                            label = std.fmt.allocPrint(alloc, "models.{s}_{s}", .{ try map.snake(alloc, ctx.cls.name), try map.snake(alloc, cname) }) catch null;
                        }
                    }
                    if (label == null) {
                        for (ctx.a.schema.consts) |k| {
                            if (std.mem.eql(u8, k.name, cname)) {
                                label = std.fmt.allocPrint(alloc, "models.{s}", .{try map.snake(alloc, cname)}) catch null;
                            }
                        }
                    }
                }
                if (label == null) {
                    top.case_failed = true;
                    try todoLine(alloc, out, line, "unresolvable case label");
                    return false;
                }
            } else {
                top.has_default = true;
            }
            const prong = if (is_default) "else" else label.?;
            try out.print(alloc, "    {s} => {{\n", .{prong});
            // body statements (same line, ';'-separated)
            var body = std.mem.trim(u8, line[std.mem.indexOf(u8, line, ":").? + 1 ..], " \t\r");
            if (std.mem.endsWith(u8, body, ";")) body = std.mem.trim(u8, body[0 .. body.len - 1], " \t\r");
            if (body.len > 0) {
                var sub: std.ArrayListUnmanaged(u8) = .empty;
                var si: usize = 0;
                while (si < body.len) {
                    // quote-aware statement split (';' inside strings)
                    var j = si;
                    var in_str = false;
                    var end: ?usize = null;
                    while (j < body.len) : (j += 1) {
                        if (body[j] == '"') in_str = !in_str;
                        if (body[j] == ';' and !in_str) {
                            end = j;
                            break;
                        }
                    }
                    const seg_txt = if (end) |e| body[si..e] else body[si..];
                    si = if (end) |e| e + 1 else body.len;
                    const p = std.mem.trim(u8, seg_txt, " \t\r");
                    if (p.len == 0) continue;
                    _ = try translateStmt(ctx, loopvars, p, &sub, alloc);
                }
                // indent the sub-emission one level deeper
                var iter_lines = std.mem.splitScalar(u8, sub.items, '\n');
                while (iter_lines.next()) |ln| {
                    if (ln.len > 0) try out.print(alloc, "    {s}\n", .{ln}) else try out.print(alloc, "\n", .{});
                }
            }
            try out.print(alloc, "    }},\n", .{});
            return true;
        }
        // switch untranslated — keep the case as a comment
        try out.print(alloc, "    // JADE {s}\n", .{try sanitizeComment(alloc, std.mem.trim(u8, line, " \t\r"))});
        return true;
    }

    // app.<rootAlias>.<memberKeyDict>.add(x) / .tryRemove(x) — the
    // dict is DERIVED from keyed members: create keys (the member's
    // key field), delete unkeys via propagation — no local op
    if (toks.len >= 8 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "app") and
        toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and toks[2].kind == .ident and
        toks[3].kind == .op and std.mem.eql(u8, toks[3].text, ".") and toks[4].kind == .ident and
        toks[5].kind == .op and std.mem.eql(u8, toks[5].text, ".") and toks[6].kind == .ident and
        (std.mem.eql(u8, toks[6].text, "add") or std.mem.eql(u8, toks[6].text, "tryRemove")) and
        toks[7].kind == .op and std.mem.eql(u8, toks[7].text, "("))
    {
        const dict_name = toks[4].text;
        // the dict ref may sit on the synthetic Root OR on the
        // controller class it came from (F2)
        var is_mk_dict = false;
        for ([_]?*const ir.Class{ ctx.a.classByName("Root"), ctx.a.classByName(ctx.a.controller) }) |maybe| {
            const root_cls = maybe orelse continue;
            for (root_cls.refs) |r| {
                if (!std.mem.eql(u8, r.name, dict_name)) continue;
                const t = ctx.a.classByName(r.target) orelse continue;
                const role = ctx.a.roleOf(t);
                if (role == .dict or role == .dyna_dict) is_mk_dict = true;
            }
        }
        if (is_mk_dict) {
            try out.print(alloc, "    // JADE app.{s}.{s} — member-key dict derived from keyed members (no-op)\n", .{ dict_name, toks[6].text });
            return true;
        }
        return failStmt(alloc, out, line, "app dict op on non-keyed ref");
    }
    // `delete obj` — domain refs delete; iterators/arrays are no-ops
    // (zom has no transient objects)
    if (toks.len == 2 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "delete")) {
        const target = toks[1].text;
        if (ctx.localType(target)) |ty| {
            if (std.mem.eql(u8, ty, "Iterator")) {
                try out.print(alloc, "    // JADE delete iterator — subsumed (zom seq iterators are values)\n", .{});
                return true;
            }
            const c = ctx.a.classByName(ty);
            if (c != null and ctx.a.roleOf(c.?) == .array) {
                try out.print(alloc, "    // JADE delete {s} — XlateArr is arena memory (no-op)\n", .{target});
                return true;
            }
            if (isDictLocal(ctx, target)) {
                try out.print(alloc, "    // JADE delete {s} — member-key dict is derived (no-op)\n", .{target});
                return true;
            }
            if (c != null and ctx.a.roleOf(c.?) == .domain) {
                const owner_zig: []const u8 = if (ctx.isParam(target)) target else "";
                if (owner_zig.len > 0) {
                    try out.print(alloc, "    try tx.delete({s});\n", .{target});
                } else {
                    try out.print(alloc, "    try tx.delete(({s} orelse return error.JadeNull));\n", .{target});
                }
                return true;
            }
        }
        // expression target (self.x, chains) — translate and delete
        const val = translateExpr(ctx, toks[1..], 0);
        if (val.kind != .unknown) {
            try out.print(alloc, "    try tx.delete(({s} orelse return error.JadeNull));\n", .{val.zig});
            return true;
        }
        try todoLine(alloc, out, line, ctx.err);
        return false;
    }

    // `return expr` / bare `return`
    if (toks.len >= 1 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "return")) {
        if (toks.len == 1) {
            try out.print(alloc, "    return;\n", .{});
            return true;
        }
        const val = translateExpr(ctx, toks[1..], 0);
        if (val.kind != .unknown) {
            // nullable locals unwrap at return (engine fns return Ref)
            const rz = argZig(ctx.alloc, val) catch return failStmt(alloc, out, line, "oom");
            try out.print(alloc, "    return {s};\n", .{rz});
            return true;
        }
        try todoLine(alloc, out, line, ctx.err);
        return false;
    }

    // JADE concurrency/edition no-ops (plan rules 3-4: zom
    // transactions subsume the lock protocol; editions auto-track)
    if (toks[0].kind == .ident) {
        const w0 = toks[0].text;
        if (std.mem.eql(u8, w0, "exclusiveLock") or std.mem.eql(u8, w0, "unlock")) {
            try out.print(alloc, "    // JADE {s} — subsumed by zom transaction isolation\n", .{w0});
            return true;
        }
        if (std.mem.eql(u8, w0, "self") and toks.len >= 3 and toks[1].kind == .op and
            std.mem.eql(u8, toks[1].text, ".") and toks[2].kind == .ident)
        {
            if (std.mem.eql(u8, toks[2].text, "updateObjectEdition") or
                std.mem.eql(u8, toks[2].text, "touch"))
            {
                try out.print(alloc, "    // JADE edition bookkeeping — automatic in zom\n", .{});
                return true;
            }
            // through a ref chain: self.<ref>.updateObjectEdition(...)
            if (toks.len >= 5 and toks[3].kind == .op and std.mem.eql(u8, toks[3].text, ".") and
                (std.mem.eql(u8, toks[4].text, "updateObjectEdition") or std.mem.eql(u8, toks[4].text, "touch")))
            {
                try out.print(alloc, "    // JADE edition bookkeeping — automatic in zom\n", .{});
                return true;
            }
            // JADE timers: self.beginTimer(ms, kind, tag) / self.endTimer(tag)
            if (std.mem.eql(u8, toks[2].text, "beginTimer") and toks.len >= 5 and toks[3].kind == .op and std.mem.eql(u8, toks[3].text, "(")) {
                return try translateBeginTimer(ctx, line, "self", toks[3..], out, alloc);
            }
            if (std.mem.eql(u8, toks[2].text, "endTimer") and toks.len >= 4 and toks[3].kind == .op and std.mem.eql(u8, toks[3].text, "(")) {
                return try translateEndTimer(ctx, line, "self", toks[3..], out, alloc);
            }
            // self.<ref>.beginTimer(...) / endTimer(...)
            if (toks.len >= 6 and toks[3].kind == .op and std.mem.eql(u8, toks[3].text, ".") and toks[4].kind == .ident and
                toks[5].kind == .op and std.mem.eql(u8, toks[5].text, "("))
            {
                if (std.mem.eql(u8, toks[4].text, "beginTimer") or std.mem.eql(u8, toks[4].text, "endTimer")) {
                    if (!fieldExists(ctx, ctx.cls, toks[2].text)) return failStmt(alloc, out, line, "timer owner not a field");
                    const target = refTargetClass(ctx, ctx.cls, toks[2].text) orelse return failStmt(alloc, out, line, "timer owner not a ref");
                    _ = target;
                    const fname = zigFieldName(ctx, ctx.cls, toks[2].text) orelse return failStmt(alloc, out, line, "timer owner skipped in emission");
                    const owner_zig = std.fmt.allocPrint(ctx.alloc, "(try tx.get(self, .{s}) orelse return error.JadeNull)", .{fname}) catch return failStmt(alloc, out, line, "oom");
                    if (std.mem.eql(u8, toks[4].text, "beginTimer")) {
                        return try translateBeginTimer(ctx, line, owner_zig, toks[5..], out, alloc);
                    }
                    return try translateEndTimer(ctx, line, owner_zig, toks[5..], out, alloc);
                }
            }
        }
        // timers on a local/param owner: <local>.beginTimer(...) etc
        if (ctx.localType(w0) != null and toks.len >= 5 and toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and
            toks[2].kind == .ident and (std.mem.eql(u8, toks[2].text, "beginTimer") or std.mem.eql(u8, toks[2].text, "endTimer")) and
            toks[3].kind == .op and std.mem.eql(u8, toks[3].text, "("))
        {
            var owner_zig: []const u8 = w0;
            if (!ctx.isParam(w0)) owner_zig = std.fmt.allocPrint(ctx.alloc, "({s} orelse return error.JadeNull)", .{w0}) catch return failStmt(alloc, out, line, "oom");
            if (std.mem.eql(u8, toks[2].text, "beginTimer")) {
                return try translateBeginTimer(ctx, line, owner_zig, toks[3..], out, alloc);
            }
            return try translateEndTimer(ctx, line, owner_zig, toks[3..], out, alloc);
        }
        if (std.mem.eql(u8, w0, "inheritMethod")) {
            // JADE super-call. TAF hook chains bottom out at
            // TAFPersistentTA's onCreate — pure framework state
            // (guid/locking/editions) zom subsumes; no-op. A DOMAIN
            // parent hook would dispatch; the corpus has none.
            try out.print(alloc, "    // JADE inheritMethod — TAF chain base is framework state (no-op)\n", .{});
            return true;
        }
        // FatalError.raise_(code, "msg") — JADE fatal exception: abort
        // the operation. Maps to the JadeFatal error every engine fn
        // can return (the scaffold error set); the code/message ride
        // along as a comment.
        if (std.mem.eql(u8, w0, "FatalError") and toks.len >= 4 and toks[1].kind == .op and
            std.mem.eql(u8, toks[1].text, ".") and toks[2].kind == .ident and
            std.mem.startsWith(u8, toks[2].text, "raise"))
        {
            var note: []const u8 = "";
            for (toks) |t| {
                if (t.kind == .str and t.text.len > 0) note = t.text;
            }
            try out.print(alloc, "    return error.JadeFatal; // {s}\n", .{note});
            return true;
        }
    }

    // self.method(args) / self.method — dispatch to the generated
    // engine fn <class>_<method>(tx, self, ...) — the method must be
    // DECLARED (emitted); inherited/framework calls stay TODO
    if (toks.len >= 3 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "self") and
        toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and toks[2].kind == .ident)
    {
        const mname = toks[2].text;
        var args_zig: std.ArrayListUnmanaged(u8) = .empty;
        if (toks.len >= 5 and toks[3].kind == .op and std.mem.eql(u8, toks[3].text, "(")) {
            const close = matchParen(toks[3..]) orelse 0;
            if (close == 0) return failStmt(alloc, out, line, "unbalanced self-call");
            if (3 + close + 1 != toks.len) return failStmt(alloc, out, line, "trailing after self-call");
            const args = argList(ctx, toks[4 .. 3 + close]);
            for (args, 0..) |aa, ai| {
                if (aa.kind == .unknown) return failStmt(alloc, out, line, ctx.err);
                if (ai > 0) try args_zig.appendSlice(alloc, ", ");
                try args_zig.appendSlice(alloc, try argZig(alloc, aa));
            }
        } else if (toks.len != 3) {
            // not a direct self-call (e.g. self.dict.add(x)) — fall
            // through to the general expression path
            const val0 = translateExpr(ctx, toks, 0);
            if (val0.kind != .unknown) {
                try printExprStmt(alloc, out, val0.zig);
                return true;
            }
            return failStmt(alloc, out, line, ctx.err);
        }
        if (!ctx.methodExists(ctx.cls, mname)) return failStmt(alloc, out, line, "self-dispatch to undeclared method");
        const cls_snake = try map.snake(alloc, ctx.cls.name);
        const m_snake = try map.snake(alloc, mname);
        const discard: []const u8 = if (ctx.methodRet(ctx.cls, mname).len > 0) "_ = " else "";
        try out.print(alloc, "    {s}try {s}_{s}(tx, self, alloc{s}{s});\n", .{ discard, cls_snake, m_snake, if (args_zig.items.len > 0) ", " else "", args_zig.items });
        return true;
    }

    // foreach v in <coll> do — the JADE dealer loop form. Every
    // foreach line pushes a loop block; endforeach pops it and closes
    // by shape (instances: 1 brace, seqIter/numeric: 2).
    // `foreach v in coll WHERE pred do` — filtered iteration over a
    // dict-typed ref: inline inverse scan + predicate guard (the dict
    // itself is navigation sugar — member-key dicts have no seq).
    if (toks.len >= 5 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "foreach") and
        toks[2].kind == .ident and std.mem.eql(u8, toks[2].text, "in") and
        toks[toks.len - 1].kind == .ident and std.mem.eql(u8, toks[toks.len - 1].text, "do"))
    {
        const vname = toks[1].text;
        var coll_toks = toks[3 .. toks.len - 1];
        var where_toks: ?[]const Tok = null;
        {
            // split at the LAST `where` (predicates may not contain it)
            var wi: ?usize = null;
            for (coll_toks, 0..) |t, i| {
                if (t.kind == .ident and std.mem.eql(u8, t.text, "where")) wi = i;
            }
            if (wi) |w| {
                where_toks = coll_toks[w + 1 ..];
                coll_toks = coll_toks[0..w];
            }
        }
        if (where_toks) |pred| {
            // owner expr = coll chain minus the trailing dict segment
            if (coll_toks.len >= 3 and coll_toks[coll_toks.len - 2].kind == .op and
                std.mem.eql(u8, coll_toks[coll_toks.len - 2].text, "."))
            {
                const owner_toks = coll_toks[0 .. coll_toks.len - 2];
                const elem = collectionElemClass(ctx, coll_toks) orelse
                    return failStmt(alloc, out, line, "where-foreach over unresolvable elem");
                // the owner expr must be a Ref: resolve via translateExpr
                const owner_val = translateExpr(ctx, owner_toks, 0);
                if (owner_val.kind == .unknown) return failStmt(alloc, out, line, ctx.err);
                // the elem's ref back to the owner class (parentOf partner)
                var owner_cls2 = ctx.a.classByName(ctx.cls.name);
                if (std.mem.eql(u8, owner_toks[0].text, "self")) owner_cls2 = ctx.cls;
                var ref_field: ?[]const u8 = null;
                if (owner_cls2) |oc| {
                    for (elem.refs) |*r| {
                        if (std.mem.eql(u8, r.target, oc.name)) ref_field = map.refFieldName(alloc, r.name) catch null;
                    }
                }
                const rf = ref_field orelse return failStmt(alloc, out, line, "where-foreach without parent ref");
                // register the loopvar FIRST so the predicate resolves
                try loopvars.append(alloc, .{ .name = vname, .type_name = elem.name, .wrapped = isDeclaredVar(ctx, vname) });
                ctx.loopvars = loopvars.items;
                const pred_e = translateExpr(ctx, pred, 0);
                if (pred_e.kind == .unknown) {
                    try ctx.blocks.append(alloc, .{ .kind = .loop, .ok = false });
                    try todoLine(alloc, out, line, ctx.err);
                    return false;
                }
                const wrapped_wq = isDeclaredVar(ctx, vname);
                if (wrapped_wq) {
                    try out.print(alloc, "    var it_{s} = try tx.inverseOf({s}, models.{s}, .{s});\n    while (it_{s}.next()) |entry_{s}| {{\n        {s} = entry_{s}.member;\n        if ({s}) {{\n", .{ vname, owner_val.zig, elem.name, rf, vname, vname, vname, vname, pred_e.zig });
                } else {
                    try out.print(alloc, "    var it_{s} = try tx.inverseOf({s}, models.{s}, .{s});\n    while (it_{s}.next()) |entry_{s}| {{\n        const {s} = entry_{s}.member;\n        if ({s}) {{\n", .{ vname, owner_val.zig, elem.name, rf, vname, vname, vname, vname, pred_e.zig });
                }
                try ctx.blocks.append(alloc, .{ .kind = .loop, .ok = true, .shape = .seq });
                return true;
            }
            return failStmt(alloc, out, line, "where-foreach base shape");
        }
        // numeric range: `foreach i in <lo> to <hi> [reversed] do`
        {
            var to_at: ?usize = null;
            var reversed = false;
            for (coll_toks, 0..) |t, i| {
                if (t.kind == .ident and std.mem.eql(u8, t.text, "to") and to_at == null) to_at = i;
            }
            if (to_at) |ta| {
                var hi_toks = coll_toks[ta + 1 ..];
                if (hi_toks.len >= 2 and hi_toks[hi_toks.len - 1].kind == .ident and std.mem.eql(u8, hi_toks[hi_toks.len - 1].text, "reversed")) {
                    reversed = true;
                    hi_toks = hi_toks[0 .. hi_toks.len - 1];
                }
                const lo = translateExpr(ctx, coll_toks[0..ta], 0);
                const hi = translateExpr(ctx, hi_toks, 0);
                if (lo.kind != .unknown and hi.kind != .unknown) {
                    const wrapped = isDeclaredVar(ctx, vname);
                    try loopvars.append(alloc, .{ .name = vname, .type_name = "Integer", .wrapped = wrapped });
                    ctx.loopvars = loopvars.items;
                    const ctr = std.fmt.allocPrint(alloc, "{s}__it", .{vname}) catch return failStmt(alloc, out, line, "oom");
                    if (reversed) {
                        if (wrapped) {
                            try out.print(alloc, "    {{\n        var {s}: i64 = {s};\n        while ({s} >= {s}) : ({s} -= 1) {{\n            {s} = {s};\n", .{ ctr, hi.zig, ctr, lo.zig, ctr, vname, ctr });
                        } else {
                            try out.print(alloc, "    {{\n        var {s}: i64 = {s};\n        while ({s} >= {s}) : ({s} -= 1) {{\n            const {s} = {s};\n", .{ ctr, hi.zig, ctr, lo.zig, ctr, vname, ctr });
                        }
                    } else {
                        if (wrapped) {
                            try out.print(alloc, "    {{\n        var {s}: i64 = {s};\n        while ({s} <= {s}) : ({s} += 1) {{\n            {s} = {s};\n", .{ ctr, lo.zig, ctr, hi.zig, ctr, vname, ctr });
                        } else {
                            try out.print(alloc, "    {{\n        var {s}: i64 = {s};\n        while ({s} <= {s}) : ({s} += 1) {{\n            const {s} = {s};\n", .{ ctr, lo.zig, ctr, hi.zig, ctr, vname, ctr });
                        }
                    }
                    try ctx.blocks.append(alloc, .{ .kind = .loop, .ok = true, .shape = .numeric });
                    return true;
                }
            }
        }
        // Cls.instances → the all-iterator slice (plain for loop)
        if (coll_toks.len == 3 and coll_toks[0].kind == .ident and
            coll_toks[1].kind == .op and std.mem.eql(u8, coll_toks[1].text, ".") and
            coll_toks[2].kind == .ident and std.mem.eql(u8, coll_toks[2].text, "instances"))
        {
            const c = ctx.a.classByName(coll_toks[0].text) orelse {
                try ctx.blocks.append(alloc, .{ .kind = .loop, .ok = false });
                return failStmt(alloc, out, line, "instances of unknown class");
            };
            // foreach instances guard mirrors the emission predicate
            if (ctx.a.roleOf(c) == .domain and hasRootExtent(ctx, c.name)) {
                const wrapped = isDeclaredVar(ctx, vname);
                try loopvars.append(alloc, .{ .name = vname, .type_name = c.name, .wrapped = wrapped });
                ctx.loopvars = loopvars.items;
                if (wrapped) {
                    // JADE semantics: the vars-declared loop var persists
                    // after the loop — bind a mutable var per iteration
                    const cap = std.fmt.allocPrint(alloc, "__{s}_capture", .{vname}) catch return failStmt(alloc, out, line, "oom");
                    try out.print(alloc, "    for (models.all{s}(tx, try models.ensureRoot(tx), alloc)) |{s}| {{\n        {s} = {s};\n", .{ c.name, cap, vname, cap });
                } else {
                    try out.print(alloc, "    for (models.all{s}(tx, try models.ensureRoot(tx), alloc)) |{s}| {{\n", .{ c.name, vname });
                }
                try ctx.blocks.append(alloc, .{ .kind = .loop, .ok = true, .shape = .instances });
                return true;
            }
        }
        const coll = translateExpr(ctx, coll_toks, 0);
        if (coll.kind != .unknown) {
            // the collection's elem type: dict-ref on the chain owner —
            // resolve via the accessor's dict elem (look up the ref)
            if (collectionElemClass(ctx, coll_toks)) |elem| {
                const wrapped = isDeclaredVar(ctx, vname);
                try loopvars.append(alloc, .{ .name = vname, .type_name = elem.name, .wrapped = wrapped });
                ctx.loopvars = loopvars.items;
                if (wrapped) {
                    // bind each element into the persistent var
                    try out.print(alloc, "    {{\n        var it_{s} = try tx.seqIter({s});\n        while (it_{s}.next()) |entry_{s}| {{\n            {s} = entry_{s}.member;\n", .{ vname, coll.zig, vname, vname, vname, vname });
                } else {
                    try out.print(alloc, "    {{\n        var it_{s} = try tx.seqIter({s});\n        while (it_{s}.next()) |entry_{s}| {{\n            const {s} = entry_{s}.member;\n", .{ vname, coll.zig, vname, vname, vname, vname });
                }
                try ctx.blocks.append(alloc, .{ .kind = .loop, .ok = true, .shape = .seq });
                return true;
            }
        }
        try ctx.blocks.append(alloc, .{ .kind = .loop, .ok = false });
        return failStmt(alloc, out, line, "foreach over unresolvable collection");
    }
    if (toks.len == 1 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "break")) {
        // only inside a TRANSLATED loop (otherwise it would escape the fn)
        var in_loop = false;
        for (ctx.blocks.items) |b| {
            if (b.kind == .loop and b.ok) in_loop = true;
        }
        if (in_loop) {
            try out.print(alloc, "    break;\n", .{});
            return true;
        }
        try out.print(alloc, "    // JADE break (loop untranslated)\n", .{});
        return true;
    }
    if (toks.len == 1 and toks[0].kind == .ident and (std.mem.eql(u8, toks[0].text, "endfor") or std.mem.eql(u8, toks[0].text, "endforeach"))) {
        if (ctx.blocks.pop()) |b| {
            if (b.kind == .loop and b.ok) {
                switch (b.shape) {
                    .instances => try out.print(alloc, "    }}\n", .{}),
                    .seq, .numeric => try out.print(alloc, "        }}\n    }}\n", .{}),
                    .none => try out.print(alloc, "    }}\n", .{}),
                }
                return true;
            }
            try out.print(alloc, "    // JADE endforeach (foreach untranslated)\n", .{});
            return true;
        }
        try out.print(alloc, "    // JADE endforeach (stray)\n", .{});
        return true;
    }

    // write/writeln — console output (dev logging in the JADE source)
    if (toks[0].kind == .ident and (std.mem.eql(u8, toks[0].text, "write") or std.mem.eql(u8, toks[0].text, "writeln"))) {
        const nl: []const u8 = if (std.mem.eql(u8, toks[0].text, "writeln")) "\\n" else "";
        if (toks.len == 2) {
            const e = translateExpr(ctx, toks[1..], 0);
            if (e.kind != .unknown) {
                try out.print(alloc, "    std.debug.print(\"{{any}}{s}\", .{{{s}}});\n", .{ nl, e.zig });
                return true;
            }
        }
        try out.print(alloc, "    // JADE {s}: {s}\n", .{ toks[0].text, try sanitizeComment(alloc, line) });
        return true;
    }

    // `X.updateObjectEdition(...)` / `X.touch(...)` on any receiver —
    // zom tracks editions automatically (plan rule 4)
    if (toks.len >= 4 and toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and
        toks[2].kind == .ident and
        (std.mem.eql(u8, toks[2].text, "updateObjectEdition") or std.mem.eql(u8, toks[2].text, "touch")))
    {
        try out.print(alloc, "    // JADE edition bookkeeping ({s}) — automatic in zom\n", .{std.mem.trim(u8, line, " \t\r")});
        return true;
    }

    // `app.doWindowEvents(n)` — JADE UI pump; no UI in zom ports
    if (toks.len >= 4 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "app") and
        toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and toks[2].kind == .ident and
        std.mem.eql(u8, toks[2].text, "doWindowEvents"))
    {
        try out.print(alloc, "    // JADE app.doWindowEvents — no UI pump in zom\n", .{});
        return true;
    }

    // bare call `name(args)` — a method declared on exactly one domain
    // class: dispatch to its engine fn with self of THAT class. The
    // receiver is implicit in JADE; when the method is on our own
    // class, self dispatch.
    if (toks.len >= 4 and toks[0].kind == .ident and toks[1].kind == .op and
        std.mem.eql(u8, toks[1].text, "(") and ctx.localType(toks[0].text) == null and
        ctx.isLoopVar(toks[0].text) == null)
    {
        const mname = toks[0].text;
        const close = matchParen(toks[1..]) orelse return failStmt(alloc, out, line, "unbalanced bare call");
        if (1 + close + 1 == toks.len) {
            const args = argList(ctx, toks[2 .. 1 + close]);
            var argz: std.ArrayListUnmanaged(u8) = .empty;
            var args_ok = true;
            for (args, 0..) |aa, ai| {
                if (aa.kind == .unknown) args_ok = false;
                if (ai > 0) argz.appendSlice(alloc, ", ") catch {};
                argz.appendSlice(alloc, aa.zig) catch {};
            }
            if (args_ok) {
                // our own class first (implicit self)
                for (ctx.cls.methods) |*mm| {
                    if (std.mem.eql(u8, mm.name, mname)) {
                        var argz_final: std.ArrayListUnmanaged(u8) = .empty;
                        for (args, 0..) |aa, ai| {
                            if (ai > 0) argz_final.appendSlice(alloc, ", ") catch {};
                            argz_final.appendSlice(alloc, try argZig(alloc, aa)) catch {};
                        }
                        const z = std.fmt.allocPrint(alloc, "try {s}_{s}(tx, self, alloc{s}{s})", .{ map.snake(alloc, ctx.cls.name) catch return failStmt(alloc, out, line, "oom"), map.snake(alloc, mname) catch return failStmt(alloc, out, line, "oom"), if (argz_final.items.len > 0) ", " else "", argz_final.items }) catch return failStmt(alloc, out, line, "oom");
                        const discard: []const u8 = if (ctx.methodRet(ctx.cls, mname).len > 0) "_ = " else "";
                        try out.print(alloc, "    {s}{s};\n", .{ discard, z });
                        return true;
                    }
                }
                // Cross-class receivers are implicit in JADE and not
                // derivable — TODO (the engine fn needs self: Ref(Owner)).
                return failStmt(alloc, out, line, "cross-class implicit receiver");
            }
        }
    }

    // bare `create var persistent` — rebinds the variable to a fresh
    // object (fields are assigned after)
    if (toks.len == 3 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "create") and
        toks[2].kind == .ident and (std.mem.eql(u8, toks[2].text, "persistent") or std.mem.eql(u8, toks[2].text, "transient")))
    {
        const name = toks[1].text;
        if (ctx.localType(name)) |ty| {
            const c = ctx.a.classByName(ty);
            if (c != null and ctx.a.roleOf(c.?) == .domain) {
                if (!localIsWritable(ctx, name) and ctx.isLoopVar(name) == null) {
                    try todoLine(alloc, out, line, "create into unwritable local");
                    return false;
                }
                try out.print(alloc, "    {s} = try tx.create(models.{s}, .{{}});\n", .{ name, ty });
                return true;
            }
            // transient ARRAY local — the XlateArr prelude wrapper
            // (pure memory; JADE transient arrays never persist)
            if (c != null and ctx.a.roleOf(c.?) == .array and c.?.elem_class.len > 0) {
                try out.print(alloc, "    var {s} = XlateArr(models.{s}){{}};\n", .{ name, c.?.elem_class });
                return true;
            }
            // member-key DICT local — derived from keyed members
            const r = if (c) |cc| ctx.a.roleOf(cc) else .unknown;
            if (c != null and (r == .dict or r == .dyna_dict)) {
                try out.print(alloc, "    // {s}: {s} — derived from keyed members (no local storage)\n", .{ name, ty });
                return true;
            }
        }
        try todoLine(alloc, out, line, "bare create of unknown target");
        return false;
    }

    // expression statement (e.g. a membership mutation call)
    {
        const val = translateExpr(ctx, toks, 0);
        if (val.kind != .unknown) {
            try printExprStmt(alloc, out, val.zig);
            return true;
        }
    }

    try todoLine(alloc, out, line, ctx.err);
    return false;
}

/// true when a local is a vars-declared (non-param) local — the JADE
/// loop vars that ALSO live in `vars` persist after their loop.
pub fn isDeclaredVar(ctx: *ExprCtx, name: []const u8) bool {
    if (ctx.isParam(name)) return false;
    if (ctx.localType(name) == null) return false;
    return true;
}

/// Resolve the elem class of a collection expression's dict-ref chain
/// (owner.<dictRef>): find the ref on the owner class, then the dict's
/// elem. Phase B handles owner=self/param/local/loopvar single-hop.
pub fn collectionElemClass(ctx: *ExprCtx, coll_toks: []const Tok) ?*const ir.Class {
    // bare array-class local/param (`pile: CardArray` — a SeqRef at
    // the boundary): elem straight from the array class
    if (coll_toks.len == 1 and coll_toks[0].kind == .ident) {
        if (ctx.localType(coll_toks[0].text)) |ty| {
            if (ctx.a.classByName(ty)) |c| {
                if (ctx.a.roleOf(c) == .array and c.elem_class.len > 0) {
                    return ctx.a.classByName(c.elem_class);
                }
            }
        }
        return null;
    }
    if (coll_toks.len != 3) return null;
    if (coll_toks[1].kind != .op or !std.mem.eql(u8, coll_toks[1].text, ".")) return null;
    const base = coll_toks[0].text;
    const ref_name = coll_toks[2].text;
    var owner_cls: ?*const ir.Class = null;
    if (std.mem.eql(u8, base, "self")) {
        owner_cls = ctx.cls;
    } else if (ctx.isLoopVar(base)) |ty| {
        owner_cls = ctx.a.classByName(ty);
    } else if (ctx.localType(base)) |ty| {
        owner_cls = ctx.a.classByName(ty);
    }
    const oc = owner_cls orelse return null;
    for (oc.refs) |r| {
        if (!std.mem.eql(u8, r.name, ref_name)) continue;
        const target = ctx.a.classByName(r.target) orelse return null;
        const role = ctx.a.roleOf(target);
        if (role == .array) {
            return ctx.a.classByName(target.elem_class);
        }
        if (role != .dict and role != .dyna_dict) return null;
        for (ctx.a.dicts) |d| {
            if (std.mem.eql(u8, d.class.name, r.target)) {
                return ctx.a.classByName(d.elem);
            }
        }
    }
    return null;
}

pub fn containsName(names: []const []const u8, n: []const u8) bool {
    for (names) |x| {
        if (std.mem.eql(u8, x, n)) return true;
    }
    return false;
}

/// Print an expression statement, discarding non-void values (the
/// known-void mutation shapes stay bare).
pub fn printExprStmt(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), zig: []const u8) !void {
    const known_void = std.mem.indexOf(u8, zig, "xlateSeqAppend(") != null or
        std.mem.indexOf(u8, zig, "xlateSeqRemove(") != null or
        std.mem.indexOf(u8, zig, "xlateSeqClear(") != null or
        std.mem.indexOf(u8, zig, "xlateSeqRemoveAt(") != null or
        std.mem.indexOf(u8, zig, "tx.seqRemoveAt(") != null or
        std.mem.indexOf(u8, zig, "tx.seqSetAt(") != null or
        std.mem.indexOf(u8, zig, ".startAtObject(") != null or
        std.mem.indexOf(u8, zig, ".startAtIndex(") != null;
    const discard: []const u8 = if (known_void) "" else "_ = ";
    try out.print(alloc, "    {s}{s};\n", .{ discard, zig });
}

pub fn failStmt(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), line: []const u8, why: ?[]const u8) !bool {
    try todoLine(alloc, out, line, why);
    return false;
}

pub fn todoLine(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), line: []const u8, why: ?[]const u8) !void {
    // Zig forbids tab bytes in comments — sanitize the echoed source
    const clean = try sanitizeComment(alloc, std.mem.trim(u8, line, " \t\r"));
    if (why) |w| {
        try out.print(alloc, "    // TODO(xlate:{s}): {s}\n", .{ w, clean });
    } else {
        try out.print(alloc, "    // TODO(xlate): {s}\n", .{clean});
    }
}

/// Tabs and non-ASCII (em-dashes in JADE comments) are illegal in Zig
/// comments — replace with spaces.
pub fn sanitizeComment(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    const out = try alloc.dupe(u8, s);
    for (out) |*c| {
        if (c.* == '\t' or c.* >= 0x80) c.* = ' ';
    }
    return out;
}
