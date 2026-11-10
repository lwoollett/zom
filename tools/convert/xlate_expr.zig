const std = @import("std");
const ir = @import("scm").ir;
const map = @import("scm").map;
const core = @import("xlate.zig");
const lookup = @import("xlate_lookup.zig");
const emit_mod = @import("xlate_emit.zig");
const stmt_mod = @import("xlate_stmt.zig");

const ExprCtx = core.ExprCtx;
const Tok = core.Tok;
const XExpr = core.XExpr;
const argZig = core.argZig;
const constKind = core.constKind;
const failExpr = core.failExpr;
const fieldKind = core.fieldKind;
const scalarKind = core.scalarKind;
const selfFieldRead = core.selfFieldRead;
const argList = lookup.argList;
const computedMapping = lookup.computedMapping;
const dictAccessor = lookup.dictAccessor;
const dictElemClass = lookup.dictElemClass;
const fieldExists = lookup.fieldExists;
const hasRootExtent = lookup.hasRootExtent;
const matchBracket = lookup.matchBracket;
const matchParen = lookup.matchParen;
const refTargetClass = lookup.refTargetClass;
const zigFieldName = lookup.zigFieldName;
const isTaStructClass = emit_mod.isTaStructClass;
const localIsReadable = emit_mod.localIsReadable;
const taAttrKind = emit_mod.taAttrKind;
pub fn depthZeroAt(toks: []const Tok, at: usize) bool {
    var d: usize = 0;
    for (toks[0..at]) |t| {
        if (t.kind == .op and (std.mem.eql(u8, t.text, "[") or std.mem.eql(u8, t.text, "("))) d += 1;
        if (t.kind == .op and (std.mem.eql(u8, t.text, "]") or std.mem.eql(u8, t.text, ")"))) d -|= 1;
    }
    return d == 0;
}

pub fn translateExpr(ctx: *ExprCtx, toks: []const Tok, depth: usize) XExpr {
    if (depth > 32) return failExpr(ctx, "expr too deep");
    if (toks.len == 0) return failExpr(ctx, "empty expr");

    // not E
    if (toks.len > 1 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "not")) {
        const inner = translateExpr(ctx, toks[1..], depth + 1);
        if (inner.kind == .unknown) return inner;
        return .{ .zig = std.fmt.allocPrint(ctx.alloc, "!({s})", .{inner.zig}) catch return failExpr(ctx, "oom"), .kind = .cond };
    }

    // E and/or E (lowest precedence, left assoc)
    {
        var i: usize = toks.len;
        while (i > 0) : (i -= 1) {
            const t = toks[i - 1];
            if (t.kind == .ident and (std.mem.eql(u8, t.text, "and") or std.mem.eql(u8, t.text, "or")) and depthZeroAt(toks, i - 1)) {
                const l = translateExpr(ctx, toks[0 .. i - 1], depth + 1);
                const r = translateExpr(ctx, toks[i..], depth + 1);
                if (l.kind == .unknown) return l;
                if (r.kind == .unknown) return r;
                const zop = if (std.mem.eql(u8, t.text, "and")) " and " else " or ";
                return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s}{s}{s}", .{ l.zig, zop, r.zig }) catch return failExpr(ctx, "oom"), .kind = .cond };
            }
        }
    }
    // comparison E (= <>) — non-associative
    {
        var i: usize = toks.len;
        while (i > 0) : (i -= 1) {
            const t = toks[i - 1];
            if (t.kind == .op and (std.mem.eql(u8, t.text, "=") or std.mem.eql(u8, t.text, "<>")) and depthZeroAt(toks, i - 1)) {
                const l = translateExpr(ctx, toks[0 .. i - 1], depth + 1);
                const r = translateExpr(ctx, toks[i..], depth + 1);
                if (l.kind == .unknown) return l;
                if (r.kind == .unknown) return r;
                const zop = if (std.mem.eql(u8, t.text, "=")) " == " else " != ";
                // null comparisons: JADE `x = null` → Zig `x == null` —
                // only valid when the non-null side is nullable (a ref
                // field read or an .opt local); scalars are non-optional
                if (std.mem.eql(u8, l.zig, "null") or std.mem.eql(u8, r.zig, "null")) {
                    const other: XExpr = if (std.mem.eql(u8, l.zig, "null")) r else l;
                    if (other.kind == .int or other.kind == .ref or other.kind == .time) {
                        return failExpr(ctx, "null comparison on non-optional value");
                    }
                    // JADE null STRING vs zom "" — merged at the storage
                    // boundary; null-test becomes an emptiness test
                    if (other.kind == .str) {
                        const z = std.fmt.allocPrint(ctx.alloc, "({s}).len {s} 0", .{ other.zig, if (std.mem.eql(u8, t.text, "=")) "==" else "!=" }) catch return failExpr(ctx, "oom");
                        return .{ .zig = z, .kind = .cond };
                    }
                    return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s}{s}{s}", .{ l.zig, zop, r.zig }) catch return failExpr(ctx, "oom"), .kind = .cond };
                }
                // civil Time values compare on millis
                if (l.kind == .time and r.kind == .time) {
                    const z = std.fmt.allocPrint(ctx.alloc, "({s}).millis {s} ({s}).millis", .{ l.zig, zop, r.zig }) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .cond };
                }
                // ref comparisons compare identity (optionals of
                // structs cannot use ==)
                if (l.kind == .ref_opt or r.kind == .ref_opt or l.kind == .opt or r.kind == .opt or
                    ((l.kind == .ref or r.kind == .ref) and (l.kind != .str and r.kind != .str and l.kind != .int and r.kind != .int)))
                {
                    const lz = argZig(ctx.alloc, l) catch return failExpr(ctx, "oom");
                    const rz = argZig(ctx.alloc, r) catch return failExpr(ctx, "oom");
                    const eq = std.fmt.allocPrint(ctx.alloc, "xlateRefEq({s}, {s})", .{ lz, rz }) catch return failExpr(ctx, "oom");
                    if (std.mem.eql(u8, t.text, "=")) return .{ .zig = eq, .kind = .cond };
                    const ne = std.fmt.allocPrint(ctx.alloc, "!{s}", .{eq}) catch return failExpr(ctx, "oom");
                    return .{ .zig = ne, .kind = .cond };
                }
                // JADE `=` on strings → std.mem.eql; `<>` its negation.
                if (l.kind == .str or r.kind == .str) {
                    const eq = std.fmt.allocPrint(ctx.alloc, "std.mem.eql(u8, {s}, {s})", .{ l.zig, r.zig }) catch return failExpr(ctx, "oom");
                    if (std.mem.eql(u8, t.text, "=")) return .{ .zig = eq, .kind = .cond };
                    const ne = std.fmt.allocPrint(ctx.alloc, "!{s}", .{eq}) catch return failExpr(ctx, "oom");
                    return .{ .zig = ne, .kind = .cond };
                }
                return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s}{s}{s}", .{ l.zig, zop, r.zig }) catch return failExpr(ctx, "oom"), .kind = .cond };
            }
        }
    }
    // relational < <= > >=
    {
        var i: usize = toks.len;
        while (i > 0) : (i -= 1) {
            const t = toks[i - 1];
            if (t.kind == .op and (std.mem.eql(u8, t.text, "<") or std.mem.eql(u8, t.text, "<=") or
                std.mem.eql(u8, t.text, ">") or std.mem.eql(u8, t.text, ">=")) and depthZeroAt(toks, i - 1))
            {
                const l = translateExpr(ctx, toks[0 .. i - 1], depth + 1);
                const r = translateExpr(ctx, toks[i..], depth + 1);
                if (l.kind == .unknown) return l;
                if (r.kind == .unknown) return r;
                // civil Time values order on millis
                if (l.kind == .time and r.kind == .time) {
                    const z = std.fmt.allocPrint(ctx.alloc, "({s}).millis {s} ({s}).millis", .{ l.zig, t.text, r.zig }) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .cond };
                }
                return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s} {s} {s}", .{ l.zig, t.text, r.zig }) catch return failExpr(ctx, "oom"), .kind = .cond };
            }
        }
    }
    // string concat `&` — operands may be strings or integers (the
    // JADE implicit .String); refs are not concatenable.
    {
        var i: usize = toks.len;
        while (i > 0) : (i -= 1) {
            if (toks[i - 1].kind == .op and std.mem.eql(u8, toks[i - 1].text, "&") and depthZeroAt(toks, i - 1)) {
                const l = translateExpr(ctx, toks[0 .. i - 1], depth + 1);
                const r = translateExpr(ctx, toks[i..], depth + 1);
                if (l.kind == .unknown) return l;
                if (r.kind == .unknown) return r;
                if ((l.kind == .int or l.kind == .str) and (r.kind == .int or r.kind == .str)) {
                    const lz = if (l.kind == .int)
                        std.fmt.allocPrint(ctx.alloc, "try xlateIntStr(alloc, {s})", .{l.zig}) catch return failExpr(ctx, "oom")
                    else
                        l.zig;
                    const rz = if (r.kind == .int)
                        std.fmt.allocPrint(ctx.alloc, "try xlateIntStr(alloc, {s})", .{r.zig}) catch return failExpr(ctx, "oom")
                    else
                        r.zig;
                    const z = std.fmt.allocPrint(ctx.alloc, "try xlateCat(alloc, .{{ {s}, {s} }})", .{ lz, rz }) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .str };
                }
                return failExpr(ctx, "concat of non-string operand");
            }
        }
    }
    // additive + -
    {
        var i: usize = toks.len;
        while (i > 0) : (i -= 1) {
            const t = toks[i - 1];
            if (t.kind == .op and (std.mem.eql(u8, t.text, "+") or std.mem.eql(u8, t.text, "-")) and i - 1 > 0 and depthZeroAt(toks, i - 1)) {
                const l = translateExpr(ctx, toks[0 .. i - 1], depth + 1);
                const r = translateExpr(ctx, toks[i..], depth + 1);
                if (l.kind == .unknown) return l;
                if (r.kind == .unknown) return r;
                // Time − Time → the millis difference (JADE duration)
                if (t.text.len == 1 and t.text[0] == '-' and l.kind == .time and r.kind == .time) {
                    const z = std.fmt.allocPrint(ctx.alloc, "({s}).millis - ({s}).millis", .{ l.zig, r.zig }) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .int };
                }
                const kind: @TypeOf(l.kind) = if (l.kind == .int and r.kind == .int) .int else .value;
                return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s} {s} {s}", .{ l.zig, t.text, r.zig }) catch return failExpr(ctx, "oom"), .kind = kind };
            }
        }
    }
    // multiplicative * / mod (JADE `mod` → Zig %)
    {
        var i: usize = toks.len;
        while (i > 0) : (i -= 1) {
            const t = toks[i - 1];
            const is_mul = t.kind == .op and (std.mem.eql(u8, t.text, "*") or std.mem.eql(u8, t.text, "/"));
            const is_mod = t.kind == .ident and std.mem.eql(u8, t.text, "mod");
            if ((is_mul or is_mod) and i - 1 > 0 and depthZeroAt(toks, i - 1)) {
                const l = translateExpr(ctx, toks[0 .. i - 1], depth + 1);
                const r = translateExpr(ctx, toks[i..], depth + 1);
                if (l.kind == .unknown) return l;
                if (r.kind == .unknown) return r;
                const zop: []const u8 = if (is_mod) " % " else std.fmt.allocPrint(ctx.alloc, " {s} ", .{t.text}) catch return failExpr(ctx, "oom");
                const kind: @TypeOf(l.kind) = if (l.kind == .int and r.kind == .int) .int else .value;
                return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s}{s}{s}", .{ l.zig, zop, r.zig }) catch return failExpr(ctx, "oom"), .kind = kind };
            }
        }
    }

    // postfix chain: primary (.ident | .size | .includes(...) | .add(...) ...)*
    const prim = translatePrimary(ctx, toks);
    return prim;
}

pub fn translatePrimary(ctx: *ExprCtx, toks: []const Tok) XExpr {
    if (toks.len == 0) return failExpr(ctx, "empty primary");
    const t0 = toks[0];

    if (t0.kind == .str) {
        if (toks.len > 1) return failExpr(ctx, "trailing tokens after string literal");
        // single-quoted JADE strings may embed double quotes — escape
        // for the emitted Zig literal
        var esc: std.ArrayListUnmanaged(u8) = .empty;
        for (t0.text) |ch| {
            if (ch == '"' or ch == '\\') esc.append(ctx.alloc, '\\') catch return failExpr(ctx, "oom");
            esc.append(ctx.alloc, ch) catch return failExpr(ctx, "oom");
        }
        return .{ .zig = std.fmt.allocPrint(ctx.alloc, "\"{s}\"", .{esc.items}) catch return failExpr(ctx, "oom"), .kind = .str };
    }
    // `@"".Conversion` — JADE empty-name method literal on the empty
    // string; any scalar conversion of "" is ""
    if (t0.kind == .op and std.mem.eql(u8, t0.text, "@") and toks.len == 3 and
        toks[1].kind == .str and toks[2].kind == .ident)
    {
        return .{ .zig = "\"\"", .kind = .str };
    }
    if (t0.kind == .int) {
        // `0.Decimal` — the zero literal is scale-free
        if (toks.len == 3 and toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and
            toks[2].kind == .ident and std.mem.eql(u8, toks[2].text, "Decimal") and
            std.mem.eql(u8, t0.text, "0"))
        {
            return .{ .zig = "zom.Decimal{}", .kind = .value };
        }
        if (toks.len > 1) return failExpr(ctx, "trailing tokens after int literal");
        return .{ .zig = t0.text, .kind = .int };
    }
    if (t0.kind != .ident) return failExpr(ctx, "unexpected token");

    const w = t0.text;
    if (std.mem.eql(u8, w, "true") or std.mem.eql(u8, w, "false") or std.mem.eql(u8, w, "null")) {
        if (toks.len > 1) return failExpr(ctx, "trailing tokens after literal");
        return .{ .zig = w, .kind = .value };
    }

    // create Cls(args) persistent (Phase B: constructor resolution)
    if (std.mem.eql(u8, w, "create") and toks.len >= 2 and toks[1].kind == .ident) {
        return translateCreate(ctx, toks);
    }

    // Cls.instances — iterate all (the generated all-iterator; needs alloc)
    if (toks.len == 3 and toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and
        toks[2].kind == .ident and std.mem.eql(u8, toks[2].text, "instances"))
    {
        const c = ctx.a.classByName(w) orelse return failExpr(ctx, "instances of unknown class");
        if (ctx.a.roleOf(c) != .domain) return failExpr(ctx, "instances of non-domain");
        if (!hasRootExtent(ctx, w)) return failExpr(ctx, "instances without a root extent (per-owner dict)");
        const z = std.fmt.allocPrint(ctx.alloc, "models.all{s}(tx, try models.ensureRoot(tx), alloc)", .{w}) catch return failExpr(ctx, "oom");
        return .{ .zig = z, .kind = .value };
    }

    // Cls.firstInstance / Cls.lastInstance → the singleton helper
    // (long chains rebase onto it: Cls.lastInstance.id + 1)
    if (toks.len >= 3 and toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and
        toks[2].kind == .ident and (std.mem.eql(u8, toks[2].text, "firstInstance") or std.mem.eql(u8, toks[2].text, "lastInstance")) and
        ctx.a.classByName(w) != null)
    {
        const c = ctx.a.classByName(w).?;
        // the controller became the Root: use ensureRoot (checked
        // BEFORE the domain role — the controller is not a domain class)
        if (ctx.a.controller.len > 0 and std.mem.eql(u8, w, ctx.a.controller)) {
            if (toks.len == 3) return .{ .zig = "try models.ensureRoot(tx)", .kind = .ref };
            return chainTail(ctx, "try models.ensureRoot(tx)", ctx.a.classByName("Root") orelse return failExpr(ctx, "no Root class"), toks[4..]);
        }
        if (ctx.a.roleOf(c) != .domain) return failExpr(ctx, "firstInstance of non-domain");
        const getter = std.fmt.allocPrint(ctx.alloc, "try models.get{s}(tx)", .{w}) catch return failExpr(ctx, "oom");
        if (toks.len == 3) {
            // the singleton helper returns ?Ref — nullable at rest
            return .{ .zig = getter, .kind = .ref_opt };
        }
        const unwrapped = std.fmt.allocPrint(ctx.alloc, "({s} orelse return error.JadeNull)", .{getter}) catch return failExpr(ctx, "oom");
        return chainTail(ctx, unwrapped, c, toks[4..]);
    }

    // Cls.CONST → the generated class-prefixed const (base must BE a
    // class — otherwise it's a property chain)
    if (toks.len == 3 and toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and ctx.a.classByName(w) != null) {
        const cc = ctx.a.classByName(w).?;
        if (ctx.a.roleOf(cc) != .domain) return failExpr(ctx, "const on non-domain");
        for (cc.consts) |k| {
            if (std.mem.eql(u8, k.name, toks[2].text)) {
                const cls_sn = map.snake(ctx.alloc, w) catch return failExpr(ctx, "oom");
                const const_sn = map.snake(ctx.alloc, k.name) catch return failExpr(ctx, "oom");
                const z = std.fmt.allocPrint(ctx.alloc, "models.{s}_{s}", .{ cls_sn, const_sn }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
        }
        return failExpr(ctx, "unknown class const");
    }

    // app.<builtin>
    if (toks.len >= 3 and std.mem.eql(u8, w, "app") and toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".")) {
        const fn_name = toks[2].text;
        if (std.mem.eql(u8, fn_name, "getUTCTime") and (toks.len == 3 or
            (toks.len == 5 and toks[3].kind == .op and std.mem.eql(u8, toks[3].text, "(") and
                toks[4].kind == .op and std.mem.eql(u8, toks[4].text, ")"))))
        {
            // JADE app.getUTCTime(): civil Time — epoch millis mod day
            return .{ .zig = "zom.Time{ .millis = @mod(zom.wallClockMillis(), 86_400_000) }", .kind = .time };
        }
        // JADE app.generateUuid(VariantMicrosoft)[.uuidAsString().StringUtf8]
        // — a v4 UUID string; the conversion tail is the string form
        if (std.mem.eql(u8, fn_name, "generateUuid") and toks.len >= 4 and toks[2].kind == .op and std.mem.eql(u8, toks[2].text, "(")) {
            const close = matchParen(toks[2..]) orelse return failExpr(ctx, "unbalanced generateUuid");
            var end_at = 2 + close + 1;
            // optional .uuidAsString() [.StringUtf8] — dropped (string form)
            if (end_at + 4 <= toks.len and toks[end_at].kind == .op and std.mem.eql(u8, toks[end_at].text, ".") and
                toks[end_at + 1].kind == .ident and std.mem.eql(u8, toks[end_at + 1].text, "uuidAsString"))
            {
                end_at += 2; // . uuidAsString
                if (end_at + 2 <= toks.len and toks[end_at].kind == .op and std.mem.eql(u8, toks[end_at].text, "(")) {
                    const c2 = matchParen(toks[end_at..]) orelse return failExpr(ctx, "unbalanced uuidAsString");
                    end_at += 1 + c2 + 1;
                }
                if (end_at + 2 <= toks.len and toks[end_at].kind == .op and std.mem.eql(u8, toks[end_at].text, ".") and toks[end_at + 1].kind == .ident) end_at += 2;
            }
            if (end_at != toks.len) return failExpr(ctx, "trailing tokens after generateUuid");
            return .{ .zig = "try xlateUuid(alloc)", .kind = .str };
        }
        return failExpr(ctx, "app.<framework call> (engine glue)");
    }

    // `X@fn(args)` — JADE schema-utility calls (GameUtils et al).
    if (toks.len >= 4 and toks[1].kind == .op and std.mem.eql(u8, toks[1].text, "@") and
        toks[2].kind == .ident and toks[3].kind == .op and std.mem.eql(u8, toks[3].text, "("))
    {
        const util = t0.text;
        const fname = toks[2].text;
        const close = matchParen(toks[3..]) orelse return failExpr(ctx, "unbalanced @-call");
        if (3 + close + 1 != toks.len) return failExpr(ctx, "trailing tokens after @-call");
        const cargs = argList(ctx, toks[4 .. 3 + close]);
        // array-local args mark a hand-fill site (the JADE array is an
        // XlateArr here; the glue's signature is hand-chosen)
        for (toks[4 .. 3 + close]) |t| {
            if (t.kind == .ident and isArrayLocal(ctx, t.text)) {
                return failExpr(ctx, "@-call with array local (hand-fill site)");
            }
        }
        if (std.mem.eql(u8, util, "GameUtils") and std.mem.eql(u8, fname, "uniformRandom")) {
            if (cargs.len != 2) return failExpr(ctx, "uniformRandom arity");
            if (cargs[0].kind == .unknown) return cargs[0];
            if (cargs[1].kind == .unknown) return cargs[1];
            // inclusive [lo, hi] — the zom port idiom (see the hand
            // port's GameUtils wrapper)
            const z = std.fmt.allocPrint(ctx.alloc, "(@as(i64, zom.randomBelow(@intCast(({s}) - ({s}) + 1))) + ({s}))", .{ cargs[1].zig, cargs[0].zig, cargs[0].zig }) catch return failExpr(ctx, "oom");
            return .{ .zig = z, .kind = .int };
        }
        if (std.mem.eql(u8, util, "Orb") and std.mem.eql(u8, fname, "sessionData")) {
            return failExpr(ctx, "Orb session context lives at the route layer (orbkit.Sessions) — resolve there, pass the object in");
        }
        if (std.mem.eql(u8, util, "Orb") and (std.mem.eql(u8, fname, "bind") or std.mem.eql(u8, fname, "bindRaw"))) {
            return failExpr(ctx, "Orb bind needs the template engine + request context (orbkit.binder, route layer) — hand-fill");
        }
        return failExpr(ctx, "unknown @-call");
    }

    // property chain: base(.seg)* with optional call/membership suffix
    if (toks.len == 1) {
        if (std.mem.eql(u8, w, "self")) return .{ .zig = "self", .kind = .ref };
        // locals/params/loopvars are valid Zig names (kept verbatim)
        if (ctx.localType(w)) |ty| {
            if (ctx.a.classByName(ty)) |c| {
                // Array-class PARAMS are zom SeqRefs — bare reads are the value
                if (ctx.a.roleOf(c) == .array and ctx.isParam(w)) return .{ .zig = w, .kind = .value };
                if (ctx.a.roleOf(c) == .array) return failExpr(ctx, "array local read (hand-fill @-glue site)");
            }
            if (!localIsReadable(ctx, w, ty)) return failExpr(ctx, "read of unsupported-type local");
            if (ctx.a.classByName(ty)) |c| {
                if (ctx.a.roleOf(c) == .domain and !ctx.isParam(w)) return .{ .zig = w, .kind = .opt };
                if (isTaStructClass(ctx, c) and ctx.isParam(w)) return .{ .zig = w, .kind = .value };
            }
            if (ctx.paramIsIoScalar(w)) return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s}.*", .{w}) catch return failExpr(ctx, "oom"), .kind = .ref };
            return .{ .zig = w, .kind = scalarKind(ty) };
        }
        if (ctx.isLoopVar(w) != null) {
            // wrapped loop vars are nullable (?Ref) — plain captures aren't
            return .{ .zig = w, .kind = if (ctx.isWrappedLoopVar(w)) .opt else .ref };
        }
        // JADE allows omitting `self.` — a bare field of the enclosing
        // class resolves as a self-field read
        if (fieldExists(ctx, ctx.cls, w)) {
            return selfFieldRead(ctx, w);
        }
        // JADE timer-kind framework enums (beginTimer's 2nd arg)
        if (std.mem.eql(u8, w, "Timer_OneShot")) return .{ .zig = "0", .kind = .int };
        if (std.mem.eql(u8, w, "Timer_Repeating")) return .{ .zig = "1", .kind = .int };
        // schema-level constant (emitted class-prefixed or bare)
        for (ctx.a.schema.consts) |k| {
            if (std.mem.eql(u8, k.name, w)) {
                const z = std.fmt.allocPrint(ctx.alloc, "models.{s}", .{map.snake(ctx.alloc, w) catch return failExpr(ctx, "oom")}) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = constKind(ctx, null, w) };
            }
        }
        // the method's own class const (unqualified reference)
        for (ctx.cls.consts) |k| {
            if (std.mem.eql(u8, k.name, w)) {
                const z = std.fmt.allocPrint(ctx.alloc, "models.{s}_{s}", .{ map.snake(ctx.alloc, ctx.cls.name) catch return failExpr(ctx, "oom"), map.snake(ctx.alloc, w) catch return failExpr(ctx, "oom") }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = constKind(ctx, ctx.cls, w) };
            }
        }
        return failExpr(ctx, "unknown identifier");
    }

    // Walk the chain: [base, ., seg, (., seg)*] then suffix — but a
    // STRING local may index directly (time[1:pos - 1]) with no dot
    if (toks.len >= 2 and toks[1].kind == .op and std.mem.eql(u8, toks[1].text, "[")) {
        if (ctx.localType(w)) |ty| {
            if (std.mem.eql(u8, ty, "String") or std.mem.eql(u8, ty, "StringUtf8")) {
                return chainScalar(ctx, w, ty, toks[1..]);
            }
        }
    }
    if (!(toks.len >= 3 and toks[1].kind == .op and std.mem.eql(u8, toks[1].text, "."))) {
        return failExpr(ctx, "unhandled expression form");
    }
    const base = toks[0].text;
    const seg = toks[2];
    if (seg.kind != .ident) return failExpr(ctx, "bad property segment");

    // `app.modelController` → the Root
    if (std.mem.eql(u8, base, "app")) {
        if (toks.len == 3) {
            if (std.mem.eql(u8, seg.text, "modelController") or std.mem.eql(u8, seg.text, "root")) {
                return .{ .zig = "try models.ensureRoot(tx)", .kind = .ref };
            }
            return failExpr(ctx, "app.<other> (Phase C)");
        }
        // app.modelController.<dict>... — rebase onto the Root: skip
        // the app.modelController prefix and continue the chain with
        // base = the Root singleton.
        const rest_toks = toks[2..];
        const sub = chainOnRoot(ctx, rest_toks);
        return sub;
    }

    // self.<seg>(...)?  |  local.<seg>(...)? |  obj.<seg>(...)?
    var owner_zig: []const u8 = undefined;
    var owner_cls: ?*const ir.Class = null;
    if (std.mem.eql(u8, base, "self")) {
        owner_zig = "self";
        owner_cls = ctx.cls;
    } else if (ctx.isLoopVar(base)) |ty| {
        if (ctx.isWrappedLoopVar(base)) {
            // wrapped loop var: nullable local — unwrap
            const c = ctx.a.classByName(ty) orelse return failExpr(ctx, "loopvar of unknown class");
            owner_zig = std.fmt.allocPrint(ctx.alloc, "({s} orelse return error.JadeNull)", .{base}) catch return failExpr(ctx, "oom");
            owner_cls = c;
        } else {
            const c = ctx.a.classByName(ty) orelse return failExpr(ctx, "loopvar of unknown class");
            owner_zig = base;
            owner_cls = c;
        }
    } else if (ctx.localType(base)) |ty| {
        // Iterator locals: the JADE iterator protocol (next/back/
        // startAtObject/startAtIndex) on the XlateIter value
        if (std.mem.eql(u8, ty, "Iterator")) {
            return iteratorCall(ctx, base, toks[2..]);
        }
        const c = ctx.a.classByName(ty);
        if (c != null and ctx.a.roleOf(c.?) == .domain) {
            if (ctx.isParam(base)) {
                owner_zig = base; // params are non-nullable Refs
            } else {
                owner_zig = std.fmt.allocPrint(ctx.alloc, "({s} orelse return error.JadeNull)", .{base}) catch return failExpr(ctx, "oom");
            }
            owner_cls = c;
        } else if (c != null and ctx.a.roleOf(c.?) == .array) {
            if (ctx.isParam(base)) {
                // Array params are zom SeqRefs at the boundary (scaffold
                // zigType) — a bare read is the SeqRef value
                if (toks.len == 1) return .{ .zig = base, .kind = .value };
                return arraySeqOp(ctx, base, c.?, toks[2..]);
            }
            // transient array LOCAL (XlateArr; decl at `create x
            // transient`) — bare reads pass to hand-filled @-glue
            if (toks.len == 1) return failExpr(ctx, "array local read (hand-fill @-glue site)");
            return arrayArrOp(ctx, base, c.?, toks[2..]);
        } else if (c != null and (ctx.a.roleOf(c.?) == .dict or ctx.a.roleOf(c.?) == .dyna_dict)) {
            // member-key dict local: DERIVED from keyed members — no
            // storage, no local ops (create keys, delete unkeys)
            return failExpr(ctx, "member-key dict local (derived — no local ops)");
        } else if (c != null and isTaStructClass(ctx, c.?) and ctx.isParam(base)) {
            // TA hook params (TAF transaction agents): prelude
            // STRUCTS by value — member reads are plain field access
            owner_zig = base;
            owner_cls = c;
        } else {
            // scalar local with a conversion suffix (`x.String`) or a
            // method — resolve through chainScalar
            return chainScalar(ctx, base, ty, toks[2..]);
        }
    } else if (fieldExists(ctx, ctx.cls, base)) {
        // JADE implicit self: `field.x...` where field is ours — REBASE
        // onto `self.field.x...` so refs AND dict-typed fields (owned
        // seqs: photos.size, photos.at(1)) resolve through chainTail
        var rebased: std.ArrayListUnmanaged(Tok) = .empty;
        const self_ident = Tok{ .kind = .ident, .text = "self" };
        const dot = Tok{ .kind = .op, .text = "." };
        rebased.appendSlice(ctx.alloc, &.{ self_ident, dot }) catch return failExpr(ctx, "oom");
        rebased.appendSlice(ctx.alloc, toks) catch return failExpr(ctx, "oom");
        return translateExpr(ctx, rebased.items, 0);
    } else {
        return failExpr(ctx, "chain on unknown base");
    }

    // suffix analysis on toks[2..]
    const rest = toks[2..];
    return chainTail(ctx, owner_zig, owner_cls.?, rest);
}

/// Ops on an Array-class PARAM (a zom SeqRef): clear/size/at/add.
pub fn arraySeqOp(ctx: *ExprCtx, base: []const u8, arr_cls: *const ir.Class, rest: []const Tok) XExpr {
    _ = arr_cls;
    if (rest.len < 1 or rest[0].kind != .ident)
        return failExpr(ctx, "bad array-param chain");
    const op = rest[0].text;
    // paren-less property forms
    if (rest.len == 1) {
        if (std.mem.eql(u8, op, "clear") or std.mem.eql(u8, op, "purge")) {
            return .{ .zig = std.fmt.allocPrint(ctx.alloc, "try xlateSeqClear(tx, {s})", .{base}) catch return failExpr(ctx, "oom"), .kind = .value };
        }
        if (std.mem.eql(u8, op, "size")) {
            return .{ .zig = std.fmt.allocPrint(ctx.alloc, "@as(i64, @intCast(try tx.seqCount({s})))", .{base}) catch return failExpr(ctx, "oom"), .kind = .int };
        }
    }
    // call forms: op(args)
    if (rest.len >= 3 and rest[1].kind == .op and std.mem.eql(u8, rest[1].text, "(")) {
        const close = matchParen(rest[1..]) orelse return failExpr(ctx, "unbalanced array op");
        if (1 + close + 1 != rest.len) return failExpr(ctx, "trailing tokens after array op");
        const args = argList(ctx, rest[2 .. 1 + close]);
        if (std.mem.eql(u8, op, "clear") or std.mem.eql(u8, op, "purge")) {
            if (args.len != 0) return failExpr(ctx, "clear arity");
            return .{ .zig = std.fmt.allocPrint(ctx.alloc, "try xlateSeqClear(tx, {s})", .{base}) catch return failExpr(ctx, "oom"), .kind = .value };
        }
        if (std.mem.eql(u8, op, "size") or std.mem.eql(u8, op, "size64")) {
            if (args.len != 0) return failExpr(ctx, "size arity");
            return .{ .zig = std.fmt.allocPrint(ctx.alloc, "@as(i64, @intCast(try tx.seqCount({s})))", .{base}) catch return failExpr(ctx, "oom"), .kind = .int };
        }
        if (std.mem.eql(u8, op, "add") or std.mem.eql(u8, op, "append")) {
            if (args.len != 1 or args[0].kind == .unknown) return failExpr(ctx, "array add arity");
            const az = argZig(ctx.alloc, args[0]) catch return failExpr(ctx, "oom");
            return .{ .zig = std.fmt.allocPrint(ctx.alloc, "try xlateSeqAppend(tx, {s}, {s})", .{ base, az }) catch return failExpr(ctx, "oom"), .kind = .value };
        }
        if (std.mem.eql(u8, op, "at")) {
            if (args.len != 1 or args[0].kind == .unknown) return failExpr(ctx, "array at arity");
            return .{ .zig = std.fmt.allocPrint(ctx.alloc, "try tx.seqGet({s}, @intCast({s} - 1))", .{ base, args[0].zig }) catch return failExpr(ctx, "oom"), .kind = .ref_opt };
        }
        if (std.mem.eql(u8, op, "copy")) {
            // arr.copy(collection) — append a seq's members into the
            // param seq (the hand port's drain-copy, non-destructive)
            if (args.len != 1 or args[0].kind == .unknown) return failExpr(ctx, "copy arity");
            const z = std.fmt.allocPrint(ctx.alloc, "try xlateSeqCopy(tx, {s}, {s})", .{ args[0].zig, base }) catch return failExpr(ctx, "oom");
            return .{ .zig = z, .kind = .value };
        }
    }
    return failExpr(ctx, "unsupported array-param op");
}

/// Ops on a transient array LOCAL (XlateArr prelude wrapper).
pub fn arrayArrOp(ctx: *ExprCtx, base: []const u8, arr_cls: *const ir.Class, rest: []const Tok) XExpr {
    _ = arr_cls;
    if (rest.len < 1 or rest[0].kind != .ident)
        return failExpr(ctx, "bad array-local chain");
    const op = rest[0].text;
    if (rest.len == 1) {
        if (std.mem.eql(u8, op, "clear")) {
            return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s}.clear()", .{base}) catch return failExpr(ctx, "oom"), .kind = .value };
        }
        if (std.mem.eql(u8, op, "size")) {
            return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s}.size()", .{base}) catch return failExpr(ctx, "oom"), .kind = .int };
        }
    }
    if (rest.len >= 3 and rest[1].kind == .op and std.mem.eql(u8, rest[1].text, "(")) {
        const close = matchParen(rest[1..]) orelse return failExpr(ctx, "unbalanced array-local op");
        if (1 + close + 1 != rest.len) return failExpr(ctx, "trailing tokens after array-local op");
        const args = argList(ctx, rest[2 .. 1 + close]);
        if (std.mem.eql(u8, op, "clear")) {
            if (args.len != 0) return failExpr(ctx, "clear arity");
            return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s}.clear()", .{base}) catch return failExpr(ctx, "oom"), .kind = .value };
        }
        if (std.mem.eql(u8, op, "size")) {
            if (args.len != 0) return failExpr(ctx, "size arity");
            return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s}.size()", .{base}) catch return failExpr(ctx, "oom"), .kind = .int };
        }
        if (std.mem.eql(u8, op, "add") or std.mem.eql(u8, op, "append")) {
            if (args.len != 1 or args[0].kind == .unknown) return failExpr(ctx, "array add arity");
            const az = argZig(ctx.alloc, args[0]) catch return failExpr(ctx, "oom");
            return .{ .zig = std.fmt.allocPrint(ctx.alloc, "try {s}.add(alloc, {s})", .{ base, az }) catch return failExpr(ctx, "oom"), .kind = .value };
        }
        if (std.mem.eql(u8, op, "at")) {
            if (args.len != 1 or args[0].kind == .unknown) return failExpr(ctx, "array at arity");
            return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s}.at({s})", .{ base, args[0].zig }) catch return failExpr(ctx, "oom"), .kind = .ref_opt };
        }
        if (std.mem.eql(u8, op, "copy")) {
            // x.copy(dst) — JADE Array.copy(dst): x is itself a
            // transient array local here (seq→arr copies go through
            // the chainTail path) — append x's elements into dst
            const raw = rest[2 .. 1 + close];
            if (raw.len != 1 or raw[0].kind != .ident) return failExpr(ctx, "copy arity");
            if (!isArrayLocal(ctx, raw[0].text)) return failExpr(ctx, "copy target not an array local");
            return .{ .zig = std.fmt.allocPrint(ctx.alloc, "try {s}.copyFromArr(alloc, &{s})", .{ raw[0].text, base }) catch return failExpr(ctx, "oom"), .kind = .value };
        }
    }
    return failExpr(ctx, "unsupported array-local op");
}

/// true when name is a local (or param) whose class has the .array role.
pub fn isArrayLocal(ctx: *ExprCtx, name: []const u8) bool {
    const ty = ctx.localType(name) orelse return false;
    const c = ctx.a.classByName(ty) orelse return false;
    return ctx.a.roleOf(c) == .array;
}

/// true when name is a local (or param) whose class has the .dict or
/// .dyna_dict role (member-key dictionaries — derived, no storage).
pub fn isDictLocal(ctx: *ExprCtx, name: []const u8) bool {
    const ty = ctx.localType(name) orelse return false;
    const c = ctx.a.classByName(ty) orelse return false;
    const r = ctx.a.roleOf(c);
    return r == .dict or r == .dyna_dict;
}

/// Conversion suffixes on scalar locals: `x.String` (int → string).
pub fn chainScalar(ctx: *ExprCtx, base: []const u8, ty: []const u8, rest: []const Tok) XExpr {
    // TimeStamp civil→epoch chain (works for ANY scalar type — the
    // JADE locals here are TimeStamp): x.localToUTCTime()
    // .getSecondsFromUnixEpoch() → epoch millis / 1000
    if (rest.len == 7 and rest[0].kind == .ident and std.mem.eql(u8, rest[0].text, "localToUTCTime") and
        rest[1].kind == .op and std.mem.eql(u8, rest[1].text, "(") and rest[2].kind == .op and std.mem.eql(u8, rest[2].text, ")") and
        rest[3].kind == .op and std.mem.eql(u8, rest[3].text, ".") and
        rest[4].kind == .ident and std.mem.eql(u8, rest[4].text, "getSecondsFromUnixEpoch") and
        rest[5].kind == .op and std.mem.eql(u8, rest[5].text, "(") and rest[6].kind == .op and std.mem.eql(u8, rest[6].text, ")"))
    {
        const z = std.fmt.allocPrint(ctx.alloc, "@divTrunc(({s}).millis, 1000)", .{base}) catch return failExpr(ctx, "oom");
        return .{ .zig = z, .kind = .int };
    }
    if (std.mem.eql(u8, ty, "String") or std.mem.eql(u8, ty, "StringUtf8")) {
        // s[a:b] — JADE 1-based INCLUSIVE slicing (b<=0 → to end)
        if (rest.len >= 2 and rest[0].kind == .op and std.mem.eql(u8, rest[0].text, "[")) {
            const close = matchBracket(rest[0..]) orelse return failExpr(ctx, "unbalanced slice");
            // matchBracket returns the ABSOLUTE index of ']' — the ']'
            // must END the expression (span check: close+1 == len)
            if (close + 1 == rest.len) {
                const inner = rest[1..close];
                var colon_at: ?usize = null;
                for (inner, 0..) |t, i| {
                    if (t.kind == .op and std.mem.eql(u8, t.text, ":")) colon_at = i;
                }
                if (colon_at) |ci| {
                    const a = translateExpr(ctx, inner[0..ci], 0);
                    const b = translateExpr(ctx, inner[ci + 1 ..], 0);
                    if (a.kind == .unknown) return a;
                    if (b.kind == .unknown) return b;
                    const z = std.fmt.allocPrint(ctx.alloc, "xlateSlice({s}, {s}, {s})", .{ base, a.zig, b.zig }) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .str };
                }
            }
        }
        // s.pos(needle[, from]) / s.reversePos(needle) — 1-based, 0=miss;
        // also base64Encode()/base64Decode() with EMPTY parens
        if (rest.len >= 3 and rest[0].kind == .ident and rest[1].kind == .op and
            std.mem.eql(u8, rest[1].text, "("))
        {
            const op = rest[0].text;
            const close = matchParen(rest[1..]) orelse return failExpr(ctx, "unbalanced str call");
            if (1 + close + 1 != rest.len) return failExpr(ctx, "trailing tokens after str call");
            const args = argList(ctx, rest[2 .. 1 + close]);
            if (std.mem.eql(u8, op, "pos")) {
                if (args.len < 1 or args.len > 2) return failExpr(ctx, "pos arity");
                const from = if (args.len == 2) args[1].zig else "1";
                const z = std.fmt.allocPrint(ctx.alloc, "xlateStrPos({s}, {s}, {s})", .{ base, args[0].zig, from }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .int };
            }
            if (std.mem.eql(u8, op, "reversePos")) {
                if (args.len != 1) return failExpr(ctx, "reversePos arity");
                const z = std.fmt.allocPrint(ctx.alloc, "xlateStrRPos({s}, {s})", .{ base, args[0].zig }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .int };
            }
            if (std.mem.eql(u8, op, "base64Encode")) {
                if (args.len != 0) return failExpr(ctx, "base64Encode arity");
                const z = std.fmt.allocPrint(ctx.alloc, "try xlateB64Encode(alloc, {s})", .{base}) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .str };
            }
            if (std.mem.eql(u8, op, "base64Decode")) {
                if (args.len != 0) return failExpr(ctx, "base64Decode arity");
                const z = std.fmt.allocPrint(ctx.alloc, "try xlateB64Decode(alloc, {s})", .{base}) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .str };
            }
            // TimeStamp civil→epoch chain: x.localToUTCTime()
            // .getSecondsFromUnixEpoch() → epoch millis / 1000
            if (std.mem.eql(u8, op, "localToUTCTime") and close == 1) {
                const tail = rest[2 + close ..];
                if (tail.len == 4 and tail[0].kind == .op and std.mem.eql(u8, tail[0].text, ".") and
                    tail[1].kind == .ident and std.mem.eql(u8, tail[1].text, "getSecondsFromUnixEpoch") and
                    tail[2].kind == .op and std.mem.eql(u8, tail[2].text, "(") and tail[3].kind == .op and std.mem.eql(u8, tail[3].text, ")"))
                {
                    const z = std.fmt.allocPrint(ctx.alloc, "@divTrunc(({s}).millis, 1000)", .{base}) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .int };
                }
            }
        }
    }
    if (rest.len == 1 and rest[0].kind == .ident and std.mem.eql(u8, rest[0].text, "String")) {
        if (std.mem.eql(u8, ty, "Integer") or std.mem.eql(u8, ty, "Integer64")) {
            const z = std.fmt.allocPrint(ctx.alloc, "try xlateIntStr(alloc, {s})", .{base}) catch return failExpr(ctx, "oom");
            return .{ .zig = z, .kind = .str };
        }
    }
    return failExpr(ctx, "call on scalar local");
}

/// The JADE iterator protocol on an `Iterator`-typed local. The
/// iterator's `var` decl exists only when its createIterator line
/// translated (ctx.iters) — guard every use on that.
pub fn iteratorCall(ctx: *ExprCtx, name: []const u8, rest: []const Tok) XExpr {
    var alive = false;
    for (ctx.iters.items) |it| {
        if (std.mem.eql(u8, it, name)) alive = true;
    }
    if (!alive) return failExpr(ctx, "iterator used before createIterator");
    if (rest.len < 4 or rest[0].kind != .ident or rest[1].kind != .op or !std.mem.eql(u8, rest[1].text, "("))
        return failExpr(ctx, "bad iterator call");
    const op = rest[0].text;
    const close = matchParen(rest[1..]) orelse return failExpr(ctx, "unbalanced iterator call");
    if (1 + close + 1 != rest.len) return failExpr(ctx, "trailing tokens after iterator call");
    // close is the offset of the matching ')' WITHIN rest[1..] — the
    // args span rest[2 .. 1+close] (rest[2..close] dropped the last arg)
    const args = argList(ctx, rest[2 .. 1 + close]);
    if (std.mem.eql(u8, op, "next") or std.mem.eql(u8, op, "back")) {
        if (args.len != 1 or (args[0].kind != .ref and args[0].kind != .opt)) return failExpr(ctx, "iterator next/back needs an out ref");
        const m = if (std.mem.eql(u8, op, "next")) "next" else "back";
        // boolean expr that also assigns the element into the out var
        const z = std.fmt.allocPrint(ctx.alloc, "(blk: {{ if (try {s}.{s}(tx)) |__jade_it| {{ {s} = __jade_it; break :blk true; }} else break :blk false; }})", .{ name, m, args[0].zig }) catch return failExpr(ctx, "oom");
        return .{ .zig = z, .kind = .cond };
    }
    if (std.mem.eql(u8, op, "startAtObject")) {
        if (args.len != 1 or args[0].kind == .unknown) return failExpr(ctx, "startAtObject arity");
        const z = std.fmt.allocPrint(ctx.alloc, "try {s}.startAtObject(tx, {s})", .{ name, args[0].zig }) catch return failExpr(ctx, "oom");
        return .{ .zig = z, .kind = .value };
    }
    if (std.mem.eql(u8, op, "startAtIndex")) {
        if (args.len != 1 or args[0].kind == .unknown) return failExpr(ctx, "startAtIndex arity");
        const z = std.fmt.allocPrint(ctx.alloc, "{s}.startAtIndex({s})", .{ name, args[0].zig }) catch return failExpr(ctx, "oom");
        return .{ .zig = z, .kind = .value };
    }
    return failExpr(ctx, "unknown iterator op");
}

/// Continue a chain whose base expression is `root_zig` (a Ref).
pub fn chainTail(ctx: *ExprCtx, owner_zig: []const u8, owner_cls: *const ir.Class, rest: []const Tok) XExpr {
    // rest starts at a segment; find suffix: .add()/.remove()/.includes()/.size/(args)
    if (rest.len == 0) return failExpr(ctx, "empty chain tail");
    const seg = rest[0];
    if (seg.kind != .ident) return failExpr(ctx, "bad chain segment");
    const seg_name = seg.text;

    // TA-struct owner (TAF hook params — scaffold emitTaStructs):
    // fields are plain struct members with VERBATIM JADE names — no
    // tx.get, nothing persisted. Only plain field reads are covered;
    // method chains on TA fields (base64Encode) are honest TODOs.
    if (isTaStructClass(ctx, owner_cls)) {
        if (rest.len == 1) {
            for (owner_cls.attrs) |at| {
                if (!std.mem.eql(u8, at.name, seg_name)) continue;
                const z = std.fmt.allocPrint(ctx.alloc, "{s}.{s}", .{ owner_zig, seg_name }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = taAttrKind(at.type_name) };
            }
            for (owner_cls.refs) |rr| {
                if (!std.mem.eql(u8, rr.name, seg_name)) continue;
                const z = std.fmt.allocPrint(ctx.alloc, "{s}.{s}", .{ owner_zig, seg_name }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .ref_opt };
            }
            return failExpr(ctx, "unknown TA field");
        }
        return failExpr(ctx, "method on TA field (framework glue)");
    }

    // plain field read: self.f  (rest.len == 1)
    if (rest.len == 1) {
        // dict-typed ref read → the accessor (a SeqRef value)
        if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
            const z = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
            return .{ .zig = z, .kind = .value };
        }
        // virtual Decimal mapping (readonly/virtual scaled decimal) →
        // the computed helper — the emitter STRIPS the stored field
        // (decisions-authoritative: action "computed helper(s)")
        if (computedMapping(ctx, owner_cls, seg_name)) |cm| {
            const z = std.fmt.allocPrint(ctx.alloc, "try models.{s}Value(tx, {s})", .{ cm, owner_zig }) catch return failExpr(ctx, "oom");
            return .{ .zig = z, .kind = .int };
        }
        // paren-less METHOD on the owner class (JADE drops the
        // parens: `self.myDeck.shuffle` via the nested-ref chain)
        {
            var is_method = false;
            for (owner_cls.methods) |*mm| {
                if (std.mem.eql(u8, mm.name, seg_name)) is_method = true;
            }
            if (is_method) {
                if (!ctx.methodExists(owner_cls, seg_name)) return failExpr(ctx, "dispatch to undeclared method");
                const oc_sn = map.snake(ctx.alloc, owner_cls.name) catch return failExpr(ctx, "oom");
                const om_sn = map.snake(ctx.alloc, seg_name) catch return failExpr(ctx, "oom");
                const z = std.fmt.allocPrint(ctx.alloc, "try {s}_{s}(tx, {s}, alloc)", .{ oc_sn, om_sn, owner_zig }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
        }
        // plain attribute/ref field
        if (fieldExists(ctx, owner_cls, seg_name)) {
            const fname = zigFieldName(ctx, owner_cls, seg_name) orelse return failExpr(ctx, "ref skipped in emission (reach via inverse)");
            const z = std.fmt.allocPrint(ctx.alloc, "try tx.get({s}, .{s})", .{ owner_zig, fname }) catch return failExpr(ctx, "oom");
            return .{ .zig = z, .kind = fieldKind(ctx, owner_cls, seg_name) };
        }
        // `self.CONST` — a class constant through the chain
        {
            var cur: ?*const ir.Class = owner_cls;
            var hops: usize = 0;
            while (cur) |cc| : (hops += 1) {
                if (hops > 128) break;
                for (cc.consts) |k| {
                    if (!std.mem.eql(u8, k.name, seg_name)) continue;
                    const z = std.fmt.allocPrint(ctx.alloc, "models.{s}_{s}", .{ map.snake(ctx.alloc, cc.name) catch return failExpr(ctx, "oom"), map.snake(ctx.alloc, seg_name) catch return failExpr(ctx, "oom") }) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = constKind(ctx, cc, seg_name) };
                }
                if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
                cur = ctx.a.classByName(cc.parent);
            }
        }
        return failExpr(ctx, "unknown field");
    }

    // indexing read: coll[i] on a dict/array-typed ref
    if (rest.len >= 2 and rest[1].kind == .op and std.mem.eql(u8, rest[1].text, "[")) {
        const close = matchBracket(rest[1..]) orelse return failExpr(ctx, "unbalanced index");
        if (1 + close + 1 != rest.len) return failExpr(ctx, "trailing tokens after index");
        const idx = translateExpr(ctx, rest[2 .. 1 + close], 0);
        if (idx.kind == .unknown) return idx;
        if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
            const seq_zig = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
            const z = std.fmt.allocPrint(ctx.alloc, "(try tx.seqGet({s}, @intCast({s} - 1))).?", .{ seq_zig, idx.zig }) catch return failExpr(ctx, "oom");
            return .{ .zig = z, .kind = .ref };
        }
        return failExpr(ctx, "index on non-collection");
    }

    // property-style suffix on a collection ref: coll.first/.last/.size,
    // and int-field conversion `self.rank.String`
    if (rest.len >= 3 and rest[1].kind == .op and std.mem.eql(u8, rest[1].text, ".") and rest[2].kind == .ident) {
        const op = rest[2].text;
        if (rest.len == 3) {
            // virtual Decimal mapping .StringUtf8/.String → the
            // Display helper (scale-formatted, "N/A" when unrated)
            if (std.mem.eql(u8, op, "String") or std.mem.eql(u8, op, "StringUtf8")) {
                if (computedMapping(ctx, owner_cls, seg_name)) |cm| {
                    const z = std.fmt.allocPrint(ctx.alloc, "try models.{s}Display(tx, {s}, try alloc.alloc(u8, 32))", .{ cm, owner_zig }) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .str };
                }
            }
            if (std.mem.eql(u8, op, "Integer")) {
                if (computedMapping(ctx, owner_cls, seg_name)) |cm| {
                    const z = std.fmt.allocPrint(ctx.alloc, "try models.{s}Value(tx, {s})", .{ cm, owner_zig }) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .int };
                }
            }
            if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
                const seq_zig = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
                if (std.mem.eql(u8, op, "size")) {
                    const z = std.fmt.allocPrint(ctx.alloc, "@as(i64, @intCast(try tx.seqCount({s})))", .{seq_zig}) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .int };
                }
                if (std.mem.eql(u8, op, "first")) {
                    const z = std.fmt.allocPrint(ctx.alloc, "try xlateSeqFirst(tx, {s})", .{seq_zig}) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .ref_opt };
                }
                if (std.mem.eql(u8, op, "last")) {
                    const z = std.fmt.allocPrint(ctx.alloc, "try xlateSeqLast(tx, {s})", .{seq_zig}) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .ref_opt };
                }
                // paren-less clear/purge (JADE property-method style:
                // `self.playersCalled.clear`)
                if (std.mem.eql(u8, op, "clear") or std.mem.eql(u8, op, "purge")) {
                    const z = std.fmt.allocPrint(ctx.alloc, "try xlateSeqClear(tx, {s})", .{seq_zig}) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .value };
                }
            }
            if ((std.mem.eql(u8, op, "String") or std.mem.eql(u8, op, "StringUtf8")) and fieldExists(ctx, owner_cls, seg_name) and
                fieldKind(ctx, owner_cls, seg_name) == .str)
            {
                // string→string conversion: identity
                const fname = zigFieldName(ctx, owner_cls, seg_name) orelse return failExpr(ctx, "ref skipped in emission");
                const z = std.fmt.allocPrint(ctx.alloc, "try tx.get({s}, .{s})", .{ owner_zig, fname }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .str };
            }
            if ((std.mem.eql(u8, op, "String") or std.mem.eql(u8, op, "StringUtf8")) and fieldExists(ctx, owner_cls, seg_name) and
                fieldKind(ctx, owner_cls, seg_name) == .int)
            {
                const fname = zigFieldName(ctx, owner_cls, seg_name) orelse return failExpr(ctx, "ref skipped in emission");
                const inner = std.fmt.allocPrint(ctx.alloc, "try tx.get({s}, .{s})", .{ owner_zig, fname }) catch return failExpr(ctx, "oom");
                const z = std.fmt.allocPrint(ctx.alloc, "try xlateIntStr(alloc, {s})", .{inner}) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .str };
            }
        }
    }

    // method-call suffix on the SEGMENT: seg . method ( args )
    // (e.g. user.allLikedMessages.includes(self))
    if (rest.len >= 5 and rest[1].kind == .op and std.mem.eql(u8, rest[1].text, ".") and
        rest[2].kind == .ident and rest[3].kind == .op and std.mem.eql(u8, rest[3].text, "("))
    {
        const op_name = rest[2].text;
        const close = matchParen(rest[3..]) orelse return failExpr(ctx, "unbalanced membership call");
        const after = rest[3 + close + 1 ..];
        // chain tails are only legal where a branch handles them (at)
        if (after.len != 0 and !(std.mem.eql(u8, op_name, "at") and after.len >= 2 and
            after[0].kind == .op and std.mem.eql(u8, after[0].text, "."))) return failExpr(ctx, "trailing tokens after membership call");
        if (3 + close < 4) return failExpr(ctx, "empty membership call");
        const args = argList(ctx, rest[4 .. 3 + close]);
        // coll.first() / coll.last() — parenthesised ends
        if (std.mem.eql(u8, op_name, "first") or std.mem.eql(u8, op_name, "last")) {
            if (args.len != 0) return failExpr(ctx, "first/last arity");
            if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
                const seq_zig = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
                const h = if (std.mem.eql(u8, op_name, "first")) "xlateSeqFirst" else "xlateSeqLast";
                const z = std.fmt.allocPrint(ctx.alloc, "try {s}(tx, {s})", .{ h, seq_zig }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .ref_opt };
            }
            return failExpr(ctx, "first/last on non-collection");
        }
        // coll.size() / coll.size64() — parenthesised size
        if (std.mem.eql(u8, op_name, "size") or std.mem.eql(u8, op_name, "size64")) {
            if (args.len != 0) return failExpr(ctx, "size arity");
            if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
                const seq_zig = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
                const z = std.fmt.allocPrint(ctx.alloc, "@as(i64, @intCast(try tx.seqCount({s})))", .{seq_zig}) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .int };
            }
            return failExpr(ctx, "size on non-collection");
        }
        // coll.createIterator() — the JADE iterator protocol
        if (std.mem.eql(u8, op_name, "createIterator")) {
            if (args.len != 0) return failExpr(ctx, "createIterator arity");
            if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
                const elem = dictElemClass(ctx, owner_cls, seg_name) orelse return failExpr(ctx, "iterator over unresolvable collection");
                const seq_zig = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
                const z = std.fmt.allocPrint(ctx.alloc, "XlateIter(models.{s}){{ .seq = {s}, .pos = 0 }}", .{ elem.name, seq_zig }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .iter };
            }
            return failExpr(ctx, "createIterator on non-collection");
        }
        // coll.at(i) — JADE 1-based positional read; supports a chain
        // tail (photos.at(1).guid.StringUtf8) via the elem class
        if (std.mem.eql(u8, op_name, "at")) {
            if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
                if (args.len != 1 or args[0].kind == .unknown) return failExpr(ctx, "at arity");
                const seq_zig = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
                const z = std.fmt.allocPrint(ctx.alloc, "(try tx.seqGet({s}, @intCast({s} - 1)))", .{ seq_zig, args[0].zig }) catch return failExpr(ctx, "oom");
                if (after.len >= 2 and after[0].kind == .op and std.mem.eql(u8, after[0].text, ".")) {
                    const elem = dictElemClass(ctx, owner_cls, seg_name) orelse return failExpr(ctx, "at over unknown elem");
                    const unwrapped = std.fmt.allocPrint(ctx.alloc, "({s} orelse return error.JadeNull)", .{z}) catch return failExpr(ctx, "oom");
                    return chainTail(ctx, unwrapped, elem, after[1..]);
                }
                return .{ .zig = z, .kind = .ref_opt };
            }
            return failExpr(ctx, "at on non-collection");
        }
        // coll.removeAt(i) — JADE returns the removed member
        if (std.mem.eql(u8, op_name, "removeAt")) {
            if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
                if (args.len != 1 or args[0].kind == .unknown) return failExpr(ctx, "removeAt arity");
                const seq_zig = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
                const z = std.fmt.allocPrint(ctx.alloc, "try xlateSeqRemoveAt(tx, {s}, @intCast({s} - 1))", .{ seq_zig, args[0].zig }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
            return failExpr(ctx, "removeAt on non-collection");
        }
        if (std.mem.eql(u8, op_name, "clear")) {
            if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
                const seq_zig = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
                const z = std.fmt.allocPrint(ctx.alloc, "try xlateSeqClear(tx, {s})", .{seq_zig}) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
        }
        // seg is a METHOD of the owner class → engine dispatch — ONLY
        // when seg is a collection accessor (`self.dict.someOp(...)`);
        // `self.<ref>.<method>` falls through to the nested-chain path
        {
            var is_method = false;
            for (owner_cls.methods) |*mm| {
                if (std.mem.eql(u8, mm.name, op_name)) is_method = true;
            }
            if (is_method and dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name) != null) {
                if (!ctx.methodExists(owner_cls, op_name)) return failExpr(ctx, "dispatch to undeclared method");
                var argz: std.ArrayListUnmanaged(u8) = .empty;
                for (args, 0..) |aa, ai| {
                    if (aa.kind == .unknown) return aa;
                    if (ai > 0) argz.appendSlice(ctx.alloc, ", ") catch return failExpr(ctx, "oom");
                    const az = argZig(ctx.alloc, aa) catch return failExpr(ctx, "oom");
                    argz.appendSlice(ctx.alloc, az) catch return failExpr(ctx, "oom");
                }
                const oc_sn = map.snake(ctx.alloc, owner_cls.name) catch return failExpr(ctx, "oom");
                const om_sn = map.snake(ctx.alloc, op_name) catch return failExpr(ctx, "oom");
                const z = std.fmt.allocPrint(ctx.alloc, "try {s}_{s}(tx, {s}, alloc{s}{s})", .{ oc_sn, om_sn, owner_zig, if (argz.items.len > 0) ", " else "", argz.items }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
        }
        // x.setPropertyValue("name", v) — the JADE name is a LITERAL,
        // resolved to the owner class's field at translate time
        if (std.mem.eql(u8, op_name, "setPropertyValue") or std.mem.eql(u8, op_name, "getPropertyValue")) {
            const raw = rest[4 .. 3 + close];
            if (raw.len == 0 or raw[0].kind != .str) return failExpr(ctx, "setPropertyValue needs a literal name");
            if (std.mem.eql(u8, op_name, "setPropertyValue")) {
                if (args.len != 2 or args[1].kind == .unknown) return failExpr(ctx, "setPropertyValue arity");
                if (!fieldExists(ctx, owner_cls, raw[0].text)) return failExpr(ctx, "setPropertyValue unknown field");
                const fname = zigFieldName(ctx, owner_cls, raw[0].text) orelse return failExpr(ctx, "setPropertyValue skipped field");
                const z = std.fmt.allocPrint(ctx.alloc, "try tx.set({s}, .{s}, {s})", .{ owner_zig, fname, args[1].zig }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
            if (!fieldExists(ctx, owner_cls, raw[0].text)) return failExpr(ctx, "getPropertyValue unknown field");
            const fname = zigFieldName(ctx, owner_cls, raw[0].text) orelse return failExpr(ctx, "getPropertyValue skipped field");
            const z = std.fmt.allocPrint(ctx.alloc, "try tx.get({s}, .{s})", .{ owner_zig, fname }) catch return failExpr(ctx, "oom");
            return .{ .zig = z, .kind = fieldKind(ctx, owner_cls, raw[0].text) };
        }
        // seq.copy(arr) — JADE Array.copy(dst): append every member
        // of this collection into the transient array local
        if (std.mem.eql(u8, op_name, "copy")) {
            // close is ')' offset within rest[3..]; args span rest[4..3+close]
            const raw = rest[4 .. 3 + close];
            if (raw.len != 1 or raw[0].kind != .ident) return failExpr(ctx, "copy arity");
            if (!isArrayLocal(ctx, raw[0].text)) return failExpr(ctx, "copy target not an array local");
            if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
                const seq_zig = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
                const z = std.fmt.allocPrint(ctx.alloc, "try {s}.copyFromSeq(tx, alloc, {s})", .{ raw[0].text, seq_zig }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
            return failExpr(ctx, "copy on non-collection");
        }
        if (std.mem.eql(u8, op_name, "includes") or std.mem.eql(u8, op_name, "add") or
            std.mem.eql(u8, op_name, "remove"))
        {
            if (args.len != 1) return failExpr(ctx, "membership op arity");
            if (args[0].kind == .unknown) return args[0];
            // resolve the collection: dict-ref on this owner → accessor;
            // else if the seg is a plain field it's a zom collection? no —
            // corpus membership is dict-shaped.
            if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
                const seq_zig = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
                if (std.mem.eql(u8, op_name, "includes")) {
                    const z = std.fmt.allocPrint(ctx.alloc, "try xlateSeqContains(tx, {s}, {s})", .{ seq_zig, (argZig(ctx.alloc, args[0]) catch return failExpr(ctx, "oom")) }) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .cond };
                }
                const zop: []const u8 = if (std.mem.eql(u8, op_name, "add")) "Append" else "Remove";
                const z = std.fmt.allocPrint(ctx.alloc, "try xlateSeq{s}(tx, {s}, {s})", .{ zop, seq_zig, (argZig(ctx.alloc, args[0]) catch return failExpr(ctx, "oom")) }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
            return failExpr(ctx, "membership on non-collection field");
        }
        // Not a collection op or collection-dispatched method: when
        // the segment is a REF field the method may dispatch on its
        // TARGET class (`self.myFelt.bet(player, amount)`) — fall
        // through to the nested-chain path at the bottom instead of
        // failing here.
        if (!fieldExists(ctx, owner_cls, seg_name)) return failExpr(ctx, "chain method call (Phase C)");
    }

    // direct call suffix: seg(args)
    if (rest.len >= 2 and rest[1].kind == .op and std.mem.eql(u8, rest[1].text, "(")) {
        const close = matchParen(rest[1..]) orelse return failExpr(ctx, "unbalanced call");
        const after = rest[1 + close + 1 ..];
        if (after.len != 0) return failExpr(ctx, "trailing tokens after call");
        // seg is a METHOD of the owner class → engine dispatch
        // (e.g. player.win(self.pot))
        {
            var is_method = false;
            for (owner_cls.methods) |*mm| {
                if (std.mem.eql(u8, mm.name, seg_name)) is_method = true;
            }
            if (is_method) {
                if (!ctx.methodExists(owner_cls, seg_name)) return failExpr(ctx, "dispatch to undeclared method");
                const d_args = argList(ctx, rest[2 .. 1 + close]);
                var argz: std.ArrayListUnmanaged(u8) = .empty;
                for (d_args, 0..) |aa, ai| {
                    if (aa.kind == .unknown) return aa;
                    if (ai > 0) argz.appendSlice(ctx.alloc, ", ") catch return failExpr(ctx, "oom");
                    const az = argZig(ctx.alloc, aa) catch return failExpr(ctx, "oom");
                    argz.appendSlice(ctx.alloc, az) catch return failExpr(ctx, "oom");
                }
                const oc_sn = map.snake(ctx.alloc, owner_cls.name) catch return failExpr(ctx, "oom");
                const om_sn = map.snake(ctx.alloc, seg_name) catch return failExpr(ctx, "oom");
                const z = std.fmt.allocPrint(ctx.alloc, "try {s}_{s}(tx, {s}, alloc{s}{s})", .{ oc_sn, om_sn, owner_zig, if (argz.items.len > 0) ", " else "", argz.items }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
        }
        // membership ops on dict-typed refs
        if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
            const seq_zig = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
            const arg_e = argList(ctx, rest[2 .. 1 + close]);
            if (arg_e.len != 1) return failExpr(ctx, "membership op arity");
            if (std.mem.eql(u8, seg_name, "add") or std.mem.eql(u8, seg_name, "remove")) {
                const z = std.fmt.allocPrint(ctx.alloc, "try xlateSeq{s}(tx, {s}, {s})", .{ if (std.mem.eql(u8, seg_name, "add")) "Append" else "Remove", seq_zig, arg_e[0].zig }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
            if (std.mem.eql(u8, seg_name, "includes")) {
                const z = std.fmt.allocPrint(ctx.alloc, "try xlateSeqContains(tx, {s}, {s})", .{ seq_zig, arg_e[0].zig }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .cond };
            }
        }
        return failExpr(ctx, "method call (Phase C)");
    }

    // nested chain: owner.seg.next... — resolve seg as a ref to
    // another object, then continue.
    if (fieldExists(ctx, owner_cls, seg_name)) {
        const next_cls = refTargetClass(ctx, owner_cls, seg_name) orelse return failExpr(ctx, "nested chain through non-ref (Phase C)");
        const fname = zigFieldName(ctx, owner_cls, seg_name) orelse return failExpr(ctx, "ref skipped in emission");
        const inner = std.fmt.allocPrint(ctx.alloc, "try tx.get({s}, .{s})", .{ owner_zig, fname }) catch return failExpr(ctx, "oom");
        const inner_unwrapped = std.fmt.allocPrint(ctx.alloc, "({s} orelse return error.JadeNull)", .{inner}) catch return failExpr(ctx, "oom");
        return chainTail(ctx, inner_unwrapped, next_cls, rest[2..]);
    }
    return failExpr(ctx, "unhandled chain");
}

/// app.modelController.<dict chain> — rebase with the Root as owner.
pub fn chainOnRoot(ctx: *ExprCtx, rest: []const Tok) XExpr {
    const root_cls = ctx.a.classByName("Root") orelse return failExpr(ctx, "no Root class");
    return chainTail(ctx, "try models.ensureRoot(tx)", root_cls, rest);
}

pub fn translateCreate(ctx: *ExprCtx, toks: []const Tok) XExpr {
    if (toks.len < 3) return failExpr(ctx, "malformed create");
    // `create Cls ...` names the class; `create var persistent` infers
    // it from the variable's declared type
    var cls_name: []const u8 = toks[1].text;
    if (ctx.a.classByName(cls_name) == null) {
        if (ctx.localType(cls_name)) |ty| {
            cls_name = ty;
        }
    }
    const cls = ctx.a.classByName(cls_name) orelse return failExpr(ctx, "create of unknown class");
    if (ctx.a.roleOf(cls) != .domain) {
        if (ctx.a.roleOf(cls) == .array) return failExpr(ctx, "transient array create (hand-chosen shape)");
        return failExpr(ctx, "create of non-domain");
    }

    var args: []XExpr = &.{};
    var after: usize = toks.len;
    if (toks.len >= 3 and toks[2].kind == .op and std.mem.eql(u8, toks[2].text, "(")) {
        const close = matchParen(toks[2..]) orelse return failExpr(ctx, "unbalanced create args");
        args = argList(ctx, toks[3 .. 2 + close]);
        after = 2 + close + 1;
    }
    // trailing keywords: persistent, transient
    for (toks[after..]) |t| {
        if (t.kind == .ident and (std.mem.eql(u8, t.text, "persistent") or std.mem.eql(u8, t.text, "transient"))) continue;
        return failExpr(ctx, "trailing tokens after create");
    }

    // `create X persistent` (no args): fields are assigned after
    if (args.len == 0) {
        const z = std.fmt.allocPrint(ctx.alloc, "try tx.create(models.{s}, .{{}})", .{cls_name}) catch return failExpr(ctx, "oom");
        return .{ .zig = z, .kind = .ref };
    }

    // resolve Cls.create's param→field assignments
    const mapping = createParamFields(ctx, cls) orelse return failExpr(ctx, "no create-body mapping for Cls (fill by hand)");
    if (mapping.len != args.len) return failExpr(ctx, "create arg count mismatch");

    var fields: std.ArrayListUnmanaged(u8) = .empty;
    for (mapping, args, 0..) |f, arg, i| {
        if (arg.kind == .unknown) return arg;
        // the create body's `self.x := p` names the SCHEMA field —
        // emit the model's name (refs drop the `my` prefix)
        const fname = zigFieldName(ctx, cls, f) orelse return failExpr(ctx, "create field skipped in emission");
        // create struct fields accept optionals (?Ref fields) — pass RAW
        // (unwrapping breaks required member-key refs, which are
        // non-optional reads)
        fields.print(ctx.alloc, "{s}    .{s} = {s},\n", .{ if (i > 0) "" else "", fname, arg.zig }) catch return failExpr(ctx, "oom");
    }
    const z = std.fmt.allocPrint(ctx.alloc, "try tx.create(models.{s}, .{{\n{s}    }})", .{ cls_name, fields.items }) catch return failExpr(ctx, "oom");
    return .{ .zig = z, .kind = .ref };
}

/// The create-body param→field mapping: `self.x := p` lines in the
/// source of Cls.create (positional order).
pub fn createParamFields(ctx: *ExprCtx, cls: *const ir.Class) ?[]const []const u8 {
    // Cls.create's own params — the RHS must be a bare param name for
    // the mapping to be positional-faithful
    var create_params: []const ir.Param = &.{};
    for (cls.methods) |*mm| {
        if (std.mem.eql(u8, mm.name, "create")) create_params = mm.params;
    }
    for (ctx.a.schema.sources) |src| {
        if (!std.mem.eql(u8, src.class, cls.name)) continue;
        if (!std.mem.eql(u8, src.method, "create")) continue;
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, src.body, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            // self.x := <param>;
            if (!std.mem.startsWith(u8, line, "self.")) continue;
            const assign = std.mem.indexOf(u8, line, ":=") orelse continue;
            const lhs = std.mem.trim(u8, line[0..assign], " \t\r");
            const rhs = std.mem.trim(u8, line[assign + 2 ..], " \t\r;");
            // strip "self." prefix
            if (lhs.len <= 5) continue;
            const field = lhs[5..];
            // rhs must be EXACTLY a create param (computed defaults like
            // `self.timestamp := app.getUTCTime()` are NOT forwarded)
            var is_param = false;
            for (create_params) |p| {
                if (std.mem.eql(u8, p.name, rhs)) is_param = true;
            }
            if (!is_param) continue;
            out.append(ctx.alloc, field) catch return null;
        }
        return out.toOwnedSlice(ctx.alloc) catch null;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Statement translation
// ---------------------------------------------------------------------------
