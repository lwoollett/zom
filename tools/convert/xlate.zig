//! xlate.zig — JADE method-body → Zig engine-fn translation (Phase A;
//! plan: docs/plans/method-body-translation.md). Statement-by-
//! statement with explicit `// TODO(xlate):` fallbacks so every
//! emitted function still compiles; coverage = translated statements /
//! total statements.

const std = @import("std");
const ir = @import("ir.zig");
const map = @import("map.zig");

pub const StmtResult = struct {
    zig: []const u8, // emitted Zig line(s); empty when skipped whole
    todo: bool, // line kept as TODO(xlate)
};

pub const MethodXlation = struct {
    /// Full function body (between the braces), Zig source.
    body: []const u8,
    /// statements translated / total (coverage)
    done: usize,
    total: usize,
    /// true when every statement translated
    pub fn full(self: MethodXlation) bool {
        return self.total > 0 and self.done == self.total;
    }
};

// ---------------------------------------------------------------------------
// JADE body tokenizer (line-oriented; statements end at newline or `;`)
// ---------------------------------------------------------------------------

const Tok = struct {
    kind: Kind,
    text: []const u8,
    const Kind = enum { ident, str, int, op };
};

fn tokenizeLine(alloc: std.mem.Allocator, line: []const u8) ![]Tok {
    var out: std.ArrayListUnmanaged(Tok) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (c == ' ' or c == '\t') {
            i += 1;
            continue;
        }
        if (c == '"') {
            var j = i + 1;
            while (j < line.len and line[j] != '"') j += 1;
            try out.append(alloc, .{ .kind = .str, .text = line[i + 1 .. @min(j, line.len)] });
            i = j + 1;
            continue;
        }
        if (std.ascii.isDigit(c)) {
            var j = i;
            while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
            try out.append(alloc, .{ .kind = .int, .text = line[i..j] });
            i = j;
            continue;
        }
        if (std.ascii.isAlphanumeric(c) or c == '_') {
            var j = i;
            while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '_')) j += 1;
            try out.append(alloc, .{ .kind = .ident, .text = line[i..j] });
            i = j;
            continue;
        }
        // multi-char operators first
        const two = line[i..@min(i + 2, line.len)];
        if (std.mem.eql(u8, two, ":=") or std.mem.eql(u8, two, "<>") or
            std.mem.eql(u8, two, "<=") or std.mem.eql(u8, two, ">="))
        {
            try out.append(alloc, .{ .kind = .op, .text = two });
            i += 2;
            continue;
        }
        try out.append(alloc, .{ .kind = .op, .text = line[i .. i + 1] });
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// Expression translation (Phase A subset)
// ---------------------------------------------------------------------------

const ExprCtx = struct {
    alloc: std.mem.Allocator,
    a: *map.Analysis,
    cls: *const ir.Class, // `self`'s class
    err: ?[]const u8 = null, // first failure reason
    locals: []const Local = &.{},
    params: []const ir.Param = &.{},
    /// loop variables introduced by foreach (typed Refs)
    loopvars: []const Local = &.{},
    method: []const u8 = "",

    fn localType(self: *ExprCtx, name: []const u8) ?[]const u8 {
        for (self.locals) |l| {
            if (std.mem.eql(u8, l.name, name)) return l.type_name;
        }
        return null;
    }

    /// true when the name is a method PARAM (non-nullable Ref).
    fn isLoopVar(self: *ExprCtx, name: []const u8) ?[]const u8 {
        for (self.loopvars) |l| {
            if (std.mem.eql(u8, l.name, name)) return l.type_name;
        }
        return null;
    }

    fn isParam(self: *ExprCtx, name: []const u8) bool {
        for (self.params) |p| {
            if (std.mem.eql(u8, p.name, name)) return true;
        }
        return false;
    }
};

/// A parsed JADE expression reduced to (zig_text, kind).
const XExpr = struct {
    zig: []const u8,
    kind: enum { value, ref, cond, unknown },
};

fn failExpr(ctx: *ExprCtx, why: []const u8) XExpr {
    if (ctx.err == null) ctx.err = why;
    return .{ .zig = "", .kind = .unknown };
}

/// Translate a JADE expression (token slice) to Zig text.
/// Phase A: literals, comparisons, and/or/not, string concat `&`,
/// arithmetic, self/locals, `.size`, `.includes(e)`, null checks,
/// property reads on self (tx.get).
fn translateExpr(ctx: *ExprCtx, toks: []const Tok, depth: usize) XExpr {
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
            if (t.kind == .ident and (std.mem.eql(u8, t.text, "and") or std.mem.eql(u8, t.text, "or"))) {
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
            if (t.kind == .op and (std.mem.eql(u8, t.text, "=") or std.mem.eql(u8, t.text, "<>"))) {
                const l = translateExpr(ctx, toks[0 .. i - 1], depth + 1);
                const r = translateExpr(ctx, toks[i..], depth + 1);
                if (l.kind == .unknown) return l;
                if (r.kind == .unknown) return r;
                const zop = if (std.mem.eql(u8, t.text, "=")) " == " else " != ";
                // null comparisons: JADE `x = null` → Zig `x == null`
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
                std.mem.eql(u8, t.text, ">") or std.mem.eql(u8, t.text, ">=")))
            {
                const l = translateExpr(ctx, toks[0 .. i - 1], depth + 1);
                const r = translateExpr(ctx, toks[i..], depth + 1);
                if (l.kind == .unknown) return l;
                if (r.kind == .unknown) return r;
                return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s} {s} {s}", .{ l.zig, t.text, r.zig }) catch return failExpr(ctx, "oom"), .kind = .cond };
            }
        }
    }
    // string concat `&`
    {
        var i: usize = toks.len;
        while (i > 0) : (i -= 1) {
            if (toks[i - 1].kind == .op and std.mem.eql(u8, toks[i - 1].text, "&")) {
                const l = translateExpr(ctx, toks[0 .. i - 1], depth + 1);
                const r = translateExpr(ctx, toks[i..], depth + 1);
                if (l.kind == .unknown) return l;
                if (r.kind == .unknown) return r;
                // TODO(xlate-alloc): string concat needs an allocator —
                // Phase A marks it; Phase A+ wires `alloc` through.
                return failExpr(ctx, "string concat needs alloc (Phase A+)");
            }
        }
    }
    // additive + -
    {
        var i: usize = toks.len;
        while (i > 0) : (i -= 1) {
            const t = toks[i - 1];
            if (t.kind == .op and (std.mem.eql(u8, t.text, "+") or std.mem.eql(u8, t.text, "-")) and i - 1 > 0) {
                const l = translateExpr(ctx, toks[0 .. i - 1], depth + 1);
                const r = translateExpr(ctx, toks[i..], depth + 1);
                if (l.kind == .unknown) return l;
                if (r.kind == .unknown) return r;
                return .{ .zig = std.fmt.allocPrint(ctx.alloc, "{s} {s} {s}", .{ l.zig, t.text, r.zig }) catch return failExpr(ctx, "oom"), .kind = .value };
            }
        }
    }

    // postfix chain: primary (.ident | .size | .includes(...) | .add(...) ...)*
    const prim = translatePrimary(ctx, toks);
    return prim;
}

fn isSnakeableIdent(t: Tok) bool {
    return t.kind == .ident;
}

/// Resolve `owner.refname` where refname is a dict-typed ref on the
/// owner class: return the generated accessor name (camel of the ref
/// field) when the converter emitted an owned seq for it.
fn dictAccessor(alloc: std.mem.Allocator, a: *map.Analysis, owner_cls: *const ir.Class, ref_name: []const u8) ?[]const u8 {
    for (owner_cls.refs) |r| {
        if (!std.mem.eql(u8, r.name, ref_name)) continue;
        const target = a.classByName(r.target) orelse return null;
        const role = a.roleOf(target);
        if (role != .dict and role != .dyna_dict and role != .array) return null;
        // owner-side seq emission conditions (mirrors emit.zig): not
        // where-filtered, not member-key-mapped — approximated by: the
        // dict has keys (keyed set) and they're not single-ref... For
        // the corpus: emit the accessor name; compile-time validates.
        const acc = map.camel(alloc, map.refFieldName(alloc, ref_name) catch return null) catch return null;
        return acc;
    }
    return null;
}

fn translatePrimary(ctx: *ExprCtx, toks: []const Tok) XExpr {
    if (toks.len == 0) return failExpr(ctx, "empty primary");
    const t0 = toks[0];

    if (t0.kind == .str) {
        if (toks.len > 1) return failExpr(ctx, "trailing tokens after string literal");
        return .{ .zig = std.fmt.allocPrint(ctx.alloc, "\"{s}\"", .{t0.text}) catch return failExpr(ctx, "oom"), .kind = .value };
    }
    if (t0.kind == .int) {
        if (toks.len > 1) return failExpr(ctx, "trailing tokens after int literal");
        return .{ .zig = t0.text, .kind = .value };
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
        const z = std.fmt.allocPrint(ctx.alloc, "models.all{s}(tx, try models.ensureRoot(tx), alloc)", .{w}) catch return failExpr(ctx, "oom");
        return .{ .zig = z, .kind = .value };
    }

    // Cls.firstInstance / Cls.lastInstance → the singleton helper
    if (toks.len == 3 and toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and
        toks[2].kind == .ident and (std.mem.eql(u8, toks[2].text, "firstInstance") or std.mem.eql(u8, toks[2].text, "lastInstance")))
    {
        const c = ctx.a.classByName(w) orelse return failExpr(ctx, "unknown class in firstInstance");
        if (ctx.a.roleOf(c) != .domain) return failExpr(ctx, "firstInstance of non-domain");
        // the controller became the Root: use ensureRoot
        if (ctx.a.controller.len > 0 and std.mem.eql(u8, w, ctx.a.controller)) {
            return .{ .zig = "try models.ensureRoot(tx)", .kind = .ref };
        }
        const getter = std.fmt.allocPrint(ctx.alloc, "try models.get{s}(tx)", .{w}) catch return failExpr(ctx, "oom");
        return .{ .zig = getter, .kind = .ref };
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
        if (std.mem.eql(u8, fn_name, "getUTCTime") and toks.len == 3) {
            return .{ .zig = "zom.wallClockMillis()", .kind = .value };
        }
        return failExpr(ctx, "app.<framework call> (engine glue)");
    }

    // property chain: base(.seg)* with optional call/membership suffix
    if (toks.len == 1) {
        if (std.mem.eql(u8, w, "self")) return .{ .zig = "self", .kind = .ref };
        // locals/params/loopvars are valid Zig names
        if (ctx.localType(w) != null or ctx.isLoopVar(w) != null) {
            return .{ .zig = map.snake(ctx.alloc, w) catch return failExpr(ctx, "oom"), .kind = .ref };
        }
        // schema-level constant (emitted class-prefixed or bare)
        for (ctx.a.schema.consts) |k| {
            if (std.mem.eql(u8, k.name, w)) {
                const z = std.fmt.allocPrint(ctx.alloc, "models.{s}", .{map.snake(ctx.alloc, w) catch return failExpr(ctx, "oom")}) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
        }
        // the method's own class const (unqualified reference)
        for (ctx.cls.consts) |k| {
            if (std.mem.eql(u8, k.name, w)) {
                const z = std.fmt.allocPrint(ctx.alloc, "models.{s}_{s}", .{ map.snake(ctx.alloc, ctx.cls.name) catch return failExpr(ctx, "oom"), map.snake(ctx.alloc, w) catch return failExpr(ctx, "oom") }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
        }
        return failExpr(ctx, "unknown identifier");
    }

    // Walk the chain: [base, ., seg, (., seg)*] then suffix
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
        const c = ctx.a.classByName(ty) orelse return failExpr(ctx, "loopvar of unknown class");
        owner_zig = base;
        owner_cls = c;
    } else if (ctx.localType(base)) |ty| {
        const c = ctx.a.classByName(ty);
        if (c != null and ctx.a.roleOf(c.?) == .domain) {
            if (ctx.isParam(base)) {
                owner_zig = base; // params are non-nullable Refs
            } else {
                owner_zig = std.fmt.allocPrint(ctx.alloc, "({s} orelse return error.JadeNull)", .{base}) catch return failExpr(ctx, "oom");
            }
            owner_cls = c;
        } else {
            return failExpr(ctx, "field access on non-ref local (Phase C)");
        }
    } else {
        return failExpr(ctx, "chain on unknown base (param typing: Phase C)");
    }

    // suffix analysis on toks[2..]
    const rest = toks[2..];
    return chainTail(ctx, owner_zig, owner_cls.?, rest);
}

/// Continue a chain whose base expression is `root_zig` (a Ref).
fn chainTail(ctx: *ExprCtx, owner_zig: []const u8, owner_cls: *const ir.Class, rest: []const Tok) XExpr {
    // rest starts at a segment; find suffix: .add()/.remove()/.includes()/.size/(args)
    if (rest.len == 0) return failExpr(ctx, "empty chain tail");
    const seg = rest[0];
    if (seg.kind != .ident) return failExpr(ctx, "bad chain segment");
    const seg_name = seg.text;

    // plain field read: self.f  (rest.len == 1)
    if (rest.len == 1) {
        // dict-typed ref read → the accessor (a SeqRef value)
        if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
            const z = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
            return .{ .zig = z, .kind = .value };
        }
        // plain attribute/ref field
        if (fieldExists(ctx, owner_cls, seg_name)) {
            const z = std.fmt.allocPrint(ctx.alloc, "try tx.get({s}, .{s})", .{ owner_zig, map.snake(ctx.alloc, seg_name) catch return failExpr(ctx, "oom") }) catch return failExpr(ctx, "oom");
            return .{ .zig = z, .kind = .value };
        }
        return failExpr(ctx, "unknown field");
    }

    // method-call suffix on the SEGMENT: seg . method ( args )
    // (e.g. user.allLikedMessages.includes(self))
    if (rest.len >= 5 and rest[1].kind == .op and std.mem.eql(u8, rest[1].text, ".") and
        rest[2].kind == .ident and rest[3].kind == .op and std.mem.eql(u8, rest[3].text, "("))
    {
        const op_name = rest[2].text;
        const close = matchParen(rest[3..]) orelse return failExpr(ctx, "unbalanced membership call");
        const after = rest[3 + close + 1 ..];
        if (after.len != 0) return failExpr(ctx, "trailing tokens after membership call");
        if (3 + close < 4) return failExpr(ctx, "empty membership call");
        const args = argList(ctx, rest[4 .. 3 + close]);
        if (std.mem.eql(u8, op_name, "clear")) {
            if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
                const seq_zig = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
                const z = std.fmt.allocPrint(ctx.alloc, "try xlateSeqClear(tx, {s})", .{seq_zig}) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
        }
        // seg is a METHOD of the owner class → engine dispatch
        {
            var is_method = false;
            for (owner_cls.methods) |*mm| {
                if (std.mem.eql(u8, mm.name, op_name)) is_method = true;
            }
            if (is_method) {
                const m_args = argList(ctx, rest[4 .. 3 + close]);
                var argz: std.ArrayListUnmanaged(u8) = .empty;
                for (m_args, 0..) |aa, ai| {
                    if (aa.kind == .unknown) return aa;
                    if (ai > 0) argz.appendSlice(ctx.alloc, ", ") catch return failExpr(ctx, "oom");
                    argz.appendSlice(ctx.alloc, aa.zig) catch return failExpr(ctx, "oom");
                }
                const oc_sn = map.snake(ctx.alloc, owner_cls.name) catch return failExpr(ctx, "oom");
                const om_sn = map.snake(ctx.alloc, op_name) catch return failExpr(ctx, "oom");
                const z = std.fmt.allocPrint(ctx.alloc, "try {s}_{s}(tx, {s}{s}{s})", .{ oc_sn, om_sn, owner_zig, if (argz.items.len > 0) ", " else "", argz.items }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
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
                    const z = std.fmt.allocPrint(ctx.alloc, "try xlateSeqContains(tx, {s}, {s})", .{ seq_zig, args[0].zig }) catch return failExpr(ctx, "oom");
                    return .{ .zig = z, .kind = .cond };
                }
                const zop: []const u8 = if (std.mem.eql(u8, op_name, "add")) "Append" else "Remove";
                const z = std.fmt.allocPrint(ctx.alloc, "try xlateSeq{s}(tx, {s}, {s})", .{ zop, seq_zig, args[0].zig }) catch return failExpr(ctx, "oom");
                return .{ .zig = z, .kind = .value };
            }
            return failExpr(ctx, "membership on non-collection field");
        }
        return failExpr(ctx, "chain method call (Phase C)");
    }

    // direct call suffix: seg(args)
    if (rest.len >= 2 and rest[1].kind == .op and std.mem.eql(u8, rest[1].text, "(")) {
        const close = matchParen(rest[1..]) orelse return failExpr(ctx, "unbalanced call");
        const after = rest[1 + close + 1 ..];
        if (after.len != 0) return failExpr(ctx, "trailing tokens after call");
        // membership ops on dict-typed refs
        if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
            const seq_zig = std.fmt.allocPrint(ctx.alloc, "try models.{s}(tx, {s})", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
            const arg_e = argList(ctx, rest[2 .. close]);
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

    // `.size` on a dict-typed ref → seqCount
    if (rest.len == 2 and rest[1].kind == .ident and std.mem.eql(u8, rest[1].text, "size")) {
        if (dictAccessor(ctx.alloc, ctx.a, owner_cls, seg_name)) |acc| {
            const z = std.fmt.allocPrint(ctx.alloc, "try tx.seqCount(try models.{s}(tx, {s}))", .{ acc, owner_zig }) catch return failExpr(ctx, "oom");
            return .{ .zig = z, .kind = .value };
        }
        return failExpr(ctx, ".size on non-collection (Phase C)");
    }

    // nested chain: owner.seg.next... — resolve seg as a ref to
    // another object, then continue.
    if (fieldExists(ctx, owner_cls, seg_name)) {
        const next_cls = refTargetClass(ctx, owner_cls, seg_name) orelse return failExpr(ctx, "nested chain through non-ref (Phase C)");
        const inner = std.fmt.allocPrint(ctx.alloc, "try tx.get({s}, .{s})", .{ owner_zig, map.snake(ctx.alloc, seg_name) catch return failExpr(ctx, "oom") }) catch return failExpr(ctx, "oom");
        const inner_unwrapped = std.fmt.allocPrint(ctx.alloc, "({s} orelse return error.JadeNull)", .{inner}) catch return failExpr(ctx, "oom");
        return chainTail(ctx, inner_unwrapped, next_cls, rest[1..]);
    }
    return failExpr(ctx, "unhandled chain");
}

/// app.modelController.<dict chain> — rebase with the Root as owner.
fn chainOnRoot(ctx: *ExprCtx, rest: []const Tok) XExpr {
    const root_cls = ctx.a.classByName("Root") orelse return failExpr(ctx, "no Root class");
    return chainTail(ctx, "try models.ensureRoot(tx)", root_cls, rest);
}

fn matchParen(toks: []const Tok) ?usize {
    // toks[0] == '('; return index of the matching ')'
    var depth: usize = 0;
    for (toks, 0..) |t, i| {
        if (t.kind == .op and std.mem.eql(u8, t.text, "(")) depth += 1;
        if (t.kind == .op and std.mem.eql(u8, t.text, ")")) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

/// Split comma-separated args and translate each.
fn argList(ctx: *ExprCtx, toks: []const Tok) []XExpr {
    var out: std.ArrayListUnmanaged(XExpr) = .empty;
    var start: usize = 0;
    var depth: usize = 0;
    for (toks, 0..) |t, i| {
        if (t.kind == .op and std.mem.eql(u8, t.text, "(")) depth += 1;
        if (t.kind == .op and std.mem.eql(u8, t.text, ")")) depth -|= 1;
        if (depth == 0 and t.kind == .op and std.mem.eql(u8, t.text, ",") and i > start) {
            out.append(ctx.alloc, translateExpr(ctx, toks[start..i], 0)) catch return &.{};
            start = i + 1;
        }
    }
    if (toks.len == 0 or start < toks.len) {
        out.append(ctx.alloc, translateExpr(ctx, toks[start..], 0)) catch return &.{};
    }
    return out.toOwnedSlice(ctx.alloc) catch &.{};
}

fn fieldExists(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) bool {
    // ancestor-aware: TAF-rescued classes inherit guid etc.
    var cur: ?*const ir.Class = cls;
    var hops: usize = 0;
    while (cur) |cc| : (hops += 1) {
        if (hops > 128) break;
        for (cc.attrs) |*at| {
            if (std.mem.eql(u8, at.name, name)) return true;
        }
        for (cc.refs) |*r| {
            if (std.mem.eql(u8, r.name, name)) return true;
        }
        if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
        cur = ctx.a.classByName(cc.parent);
    }
    return false;
}

fn refTargetClass(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) ?*const ir.Class {
    for (cls.refs) |*r| {
        if (std.mem.eql(u8, r.name, name)) {
            return ctx.a.classByName(r.target);
        }
    }
    return null;
}

/// `create Cls(args) persistent` → tx.create(Cls, .{...}) with the
/// arg→field mapping resolved from Cls's own create body (its
/// `self.f := param` assignments, positional).
fn translateCreate(ctx: *ExprCtx, toks: []const Tok) XExpr {
    if (toks.len < 4) return failExpr(ctx, "malformed create");
    const cls_name = toks[1].text;
    const cls = ctx.a.classByName(cls_name) orelse return failExpr(ctx, "create of unknown class");
    if (ctx.a.roleOf(cls) != .domain) return failExpr(ctx, "create of non-domain");

    var args: []XExpr = &.{};
    var after: usize = toks.len;
    if (toks[2].kind == .op and std.mem.eql(u8, toks[2].text, "(")) {
        const close = matchParen(toks[2..]) orelse return failExpr(ctx, "unbalanced create args");
        args = argList(ctx, toks[3 .. 2 + close]);
        after = 2 + close + 1;
    }
    // trailing keywords: persistent, transient
    for (toks[after..]) |t| {
        if (t.kind == .ident and (std.mem.eql(u8, t.text, "persistent") or std.mem.eql(u8, t.text, "transient"))) continue;
        return failExpr(ctx, "trailing tokens after create");
    }

    // resolve Cls.create's param→field assignments
    const mapping = createParamFields(ctx, cls) orelse return failExpr(ctx, "no create-body mapping for Cls (fill by hand)");
    if (mapping.len != args.len) return failExpr(ctx, "create arg count mismatch");

    var fields: std.ArrayListUnmanaged(u8) = .empty;
    for (mapping, args, 0..) |f, arg, i| {
        if (arg.kind == .unknown) return arg;
        const fname = map.snake(ctx.alloc, f) catch return failExpr(ctx, "oom");
        fields.print(ctx.alloc, "{s}    .{s} = {s},\n", .{ if (i > 0) "" else "", fname, arg.zig }) catch return failExpr(ctx, "oom");
    }
    const z = std.fmt.allocPrint(ctx.alloc, "try tx.create(models.{s}, .{{\n{s}    }})", .{ cls_name, fields.items }) catch return failExpr(ctx, "oom");
    return .{ .zig = z, .kind = .ref };
}

/// The create-body param→field mapping: `self.x := p` lines in the
/// source of Cls.create (positional order).
fn createParamFields(ctx: *ExprCtx, cls: *const ir.Class) ?[]const []const u8 {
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
            if (!std.mem.endsWith(u8, lhs, "" )) {}
            // strip "self." prefix
            if (lhs.len <= 5) continue;
            const field = lhs[5..];
            // rhs must be a bare param name (setUser → user mapping done
            // by matching the create signature order is too clever;
            // simple corpus shape: rhs is exactly the param)
            out.append(ctx.alloc, field) catch return null;
            _ = rhs;
        }
        return out.toOwnedSlice(ctx.alloc) catch null;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Statement translation
// ---------------------------------------------------------------------------

/// One logical source line → emitted Zig lines. TODO(xlate) keeps the
/// source so the function stays honest about coverage.
fn translateStmt(ctx: *ExprCtx, loopvars: *std.ArrayListUnmanaged(Local), line_in: []const u8, out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator) !bool {
    var line = std.mem.trim(u8, line_in, " \t\r");
    if (line.len == 0) return true;
    if (std.mem.startsWith(u8, line, "//")) {
        try out.print(alloc, "    {s}\n", .{line});
        return true;
    }
    // trailing `;` is JADE statement punctuation
    if (std.mem.endsWith(u8, line, ";")) line = std.mem.trim(u8, line[0 .. line.len - 1], " \t\r");

    ctx.err = null; // per-statement: report THIS line's failure
    const toks = try tokenizeLine(alloc, line);

    // `self.field := expr` → tx.set
    if (toks.len > 2 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "self") and
        toks[1].kind == .op and std.mem.eql(u8, toks[1].text, ".") and
        toks[2].kind == .ident and toks.len > 3 and toks[3].kind == .op and std.mem.eql(u8, toks[3].text, ":="))
    {
        const field = toks[2].text;
        const val = translateExpr(ctx, toks[4..], 0);
        if (val.kind != .unknown) {
            try out.print(alloc, "    try tx.set(self, .{s}, {s});\n", .{ try map.snake(alloc, field), val.zig });
            return true;
        }
        try todoLine(alloc, out, line, ctx.err);
        return false;
    }

    // `x.field := e` where x is a ref (param/local/loopvar)
    if (toks.len > 4 and toks[0].kind == .ident and toks[1].kind == .op and
        std.mem.eql(u8, toks[1].text, ".") and toks[2].kind == .ident and
        toks[3].kind == .op and std.mem.eql(u8, toks[3].text, ":=") and
        (ctx.localType(toks[0].text) != null or ctx.isLoopVar(toks[0].text) != null))
    {
        const base = try map.snake(alloc, toks[0].text);
        const field = toks[2].text;
        const val = translateExpr(ctx, toks[4..], 0);
        if (val.kind != .unknown) {
            try out.print(alloc, "    try tx.set({s}, .{s}, {s});\n", .{ base, try map.snake(alloc, field), val.zig });
            return true;
        }
        try todoLine(alloc, out, line, ctx.err);
        return false;
    }

    // `local := expr`
    if (toks.len > 1 and toks[toks.len - 2].kind == .op and std.mem.eql(u8, toks[toks.len - 2].text, ":=")) {
        // find the := position (first)
        for (toks, 0..) |t, i| {
            if (t.kind == .op and std.mem.eql(u8, t.text, ":=")) {
                const target_toks = toks[0..i];
                if (target_toks.len == 1 and target_toks[0].kind == .ident) {
                    const val = translateExpr(ctx, toks[i + 1 ..], 0);
                    if (val.kind != .unknown) {
                        try out.print(alloc, "    {s} = {s};\n", .{ try map.snake(alloc, target_toks[0].text), val.zig });
                        return true;
                    }
                }
                break;
            }
        }
        try todoLine(alloc, out, line, ctx.err);
        return false;
    }

    // `if expr then`
    if (toks.len >= 2 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "if") and
        toks[toks.len - 1].kind == .ident and std.mem.eql(u8, toks[toks.len - 1].text, "then"))
    {
        const cond = translateExpr(ctx, toks[1 .. toks.len - 1], 0);
        if (cond.kind != .unknown) {
            try out.print(alloc, "    if ({s}) {{\n", .{cond.zig});
            return true;
        }
        try todoLine(alloc, out, line, ctx.err);
        return false;
    }
    if (toks.len == 4 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "else") and
        toks[1].kind == .ident and std.mem.eql(u8, toks[1].text, "if"))
    {
        // `else if expr then` → `} else if (...) {`
        if (toks[toks.len - 1].kind == .ident and std.mem.eql(u8, toks[toks.len - 1].text, "then")) {
            const cond = translateExpr(ctx, toks[2 .. toks.len - 1], 0);
            if (cond.kind != .unknown) {
                try out.print(alloc, "    }} else if ({s}) {{\n", .{cond.zig});
                return true;
            }
        }
        try todoLine(alloc, out, line, ctx.err);
        return false;
    }
    if (toks.len == 1 and toks[0].kind == .ident) {
        const w = toks[0].text;
        if (std.mem.eql(u8, w, "else")) {
            try out.print(alloc, "    }} else {{\n", .{});
            return true;
        }
        if (std.mem.eql(u8, w, "endif")) {
            try out.print(alloc, "    }}\n", .{});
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

    // `return expr` / bare `return`
    if (toks.len >= 1 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "return")) {
        if (toks.len == 1) {
            try out.print(alloc, "    return;\n", .{});
            return true;
        }
        const val = translateExpr(ctx, toks[1..], 0);
        if (val.kind != .unknown) {
            try out.print(alloc, "    return {s};\n", .{val.zig});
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
        }
    }

    // self.method(args) / self.method — dispatch to the generated
    // engine fn <class>_<method>(tx, self, ...)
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
                try args_zig.appendSlice(alloc, aa.zig);
            }
        } else if (toks.len != 3) {
            // not a direct self-call (e.g. self.dict.add(x)) — fall
            // through to the general expression path
            const val0 = translateExpr(ctx, toks, 0);
            if (val0.kind != .unknown) {
                try out.print(alloc, "    {s};\n", .{val0.zig});
                return true;
            }
            return failStmt(alloc, out, line, ctx.err);
        }
        const cls_snake = try map.snake(alloc, ctx.cls.name);
        const m_snake = try map.snake(alloc, mname);
        try out.print(alloc, "    try {s}_{s}(tx, self{s}{s});\n", .{ cls_snake, m_snake, if (args_zig.items.len > 0) ", " else "", args_zig.items });
        return true;
    }

    // foreach v in <coll> do — the JADE dealer loop form
    if (toks.len >= 6 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "foreach") and
        toks[2].kind == .ident and std.mem.eql(u8, toks[2].text, "in") and
        toks[toks.len - 1].kind == .ident and std.mem.eql(u8, toks[toks.len - 1].text, "do"))
    {
        const vname = toks[1].text;
        const coll_toks = toks[3 .. toks.len - 1];
        // Cls.instances → the all-iterator slice (plain for loop)
        if (coll_toks.len == 3 and coll_toks[0].kind == .ident and
            coll_toks[1].kind == .op and std.mem.eql(u8, coll_toks[1].text, ".") and
            coll_toks[2].kind == .ident and std.mem.eql(u8, coll_toks[2].text, "instances"))
        {
            const c = ctx.a.classByName(coll_toks[0].text) orelse return failStmt(alloc, out, line, "instances of unknown class");
            if (ctx.a.roleOf(c) == .domain) {
                try loopvars.append(alloc, .{ .name = vname, .type_name = c.name });
                ctx.loopvars = loopvars.items;
                try out.print(alloc, "    for (models.all{s}(tx, try models.ensureRoot(tx), alloc)) |{s}| {{\n", .{ c.name, vname });
                return true;
            }
        }
        const coll = translateExpr(ctx, coll_toks, 0);
        if (coll.kind != .unknown) {
            // the collection's elem type: dict-ref on the chain owner —
            // resolve via the accessor's dict elem (look up the ref)
            if (collectionElemClass(ctx, coll_toks)) |elem| {
                try loopvars.append(alloc, .{ .name = vname, .type_name = elem.name });
                ctx.loopvars = loopvars.items;
                try out.print(alloc, "    {{\n        var it_{s} = try tx.seqIter({s});\n        while (it_{s}.next()) |entry_{s}| {{\n            const {s} = entry_{s}.member;\n", .{ vname, coll.zig, vname, vname, vname, vname });
                return true;
            }
        }
        return failStmt(alloc, out, line, "foreach over unresolvable collection");
    }
    if (toks.len == 1 and toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "break")) {
        try out.print(alloc, "    break;\n", .{});
        return true;
    }
    if (toks.len == 1 and toks[0].kind == .ident and (std.mem.eql(u8, toks[0].text, "endfor") or std.mem.eql(u8, toks[0].text, "endforeach"))) {
        try out.print(alloc, "        }}\n    }}\n", .{});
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
        try out.print(alloc, "    // JADE {s}: {s}\n", .{ toks[0].text, line });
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
                        const z = std.fmt.allocPrint(alloc, "try {s}_{s}(tx, self{s}{s})", .{ map.snake(alloc, ctx.cls.name) catch return failStmt(alloc, out, line, "oom"), map.snake(alloc, mname) catch return failStmt(alloc, out, line, "oom"), if (argz.items.len > 0) ", " else "", argz.items }) catch return failStmt(alloc, out, line, "oom");
                        try out.print(alloc, "    {s};\n", .{z});
                        return true;
                    }
                }
                // Cross-class receivers are implicit in JADE and not
                // derivable — TODO (the engine fn needs self: Ref(Owner)).
                return failStmt(alloc, out, line, "cross-class implicit receiver");
            }
        }
    }

    // expression statement (e.g. a membership mutation call)
    {
        const val = translateExpr(ctx, toks, 0);
        if (val.kind != .unknown) {
            try out.print(alloc, "    {s};\n", .{val.zig});
            return true;
        }
    }

    try todoLine(alloc, out, line, ctx.err);
    return false;
}

/// Resolve the elem class of a collection expression's dict-ref chain
/// (owner.<dictRef>): find the ref on the owner class, then the dict's
/// elem. Phase B handles owner=self/param/local/loopvar single-hop.
fn collectionElemClass(ctx: *ExprCtx, coll_toks: []const Tok) ?*const ir.Class {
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

fn containsName(names: []const []const u8, n: []const u8) bool {
    for (names) |x| {
        if (std.mem.eql(u8, x, n)) return true;
    }
    return false;
}

fn failStmt(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), line: []const u8, why: ?[]const u8) !bool {
    try todoLine(alloc, out, line, why);
    return false;
}

fn todoLine(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), line: []const u8, why: ?[]const u8) !void {
    if (why) |w| {
        try out.print(alloc, "    // TODO(xlate:{s}): {s}\n", .{ w, std.mem.trim(u8, line, " \t\r") });
    } else {
        try out.print(alloc, "    // TODO(xlate): {s}\n", .{std.mem.trim(u8, line, " \t\r")});
    }
}

/// Translate one method body (raw JADE text from the IR Source) into
/// Zig function-body lines. Statement coverage counted per source line
/// (excluding blanks/comments/braces).
/// A JADE local: name + type (domain class, scalar, or unknown).
const Local = struct {
    name: []const u8,
    type_name: []const u8,
};

fn zigLocalDecl(alloc: std.mem.Allocator, a: *map.Analysis, l: Local) ![]const u8 {
    // Domain class locals are nullable refs; scalars get zero values.
    if (a.classByName(l.type_name)) |c| {
        if (a.roleOf(c) == .domain) {
            return std.fmt.allocPrint(alloc, "    var {s}: ?Ref({s}) = null;\n", .{ l.name, l.type_name });
        }
    }
    if (std.mem.eql(u8, l.type_name, "Integer") or std.mem.eql(u8, l.type_name, "Integer64")) {
        return std.fmt.allocPrint(alloc, "    var {s}: i64 = 0;\n", .{l.name});
    }
    if (std.mem.eql(u8, l.type_name, "Boolean")) {
        return std.fmt.allocPrint(alloc, "    var {s}: bool = false;\n", .{l.name});
    }
    if (std.mem.eql(u8, l.type_name, "String") or std.mem.eql(u8, l.type_name, "StringUtf8")) {
        return std.fmt.allocPrint(alloc, "    var {s}: []const u8 = \"\";\n", .{l.name});
    }
    return std.fmt.allocPrint(alloc, "    var {s}: ?{s} = null; // TODO(xlate): local type {s}\n", .{ l.name, l.type_name, l.type_name });
}

pub fn translateMethod(alloc: std.mem.Allocator, a: *map.Analysis, cls: *const ir.Class, method: *const ir.Method, body: []const u8) !MethodXlation {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var locals: std.ArrayListUnmanaged(Local) = .empty;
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
    var ctx = ExprCtx{ .alloc = alloc, .a = a, .cls = cls, .locals = locals.items, .params = method.params, .method = method.name, .loopvars = loopvars.items };
    var done: usize = 0;
    var total: usize = 0;

    var lines = std.mem.splitScalar(u8, body, '\n');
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
                // blank/begin terminates the vars block
                in_vars = false;
                locals_emitted = true;
                for (locals.items) |l| {
                    var is_param = false;
                    for (method.params) |p| {
                        if (std.mem.eql(u8, p.name, l.name)) is_param = true;
                    }
                    if (!is_param and !containsName(foreach_names.items, l.name)) {
                        try out.appendSlice(alloc, try zigLocalDecl(alloc, a, l));
                    }
                }
                if (std.mem.eql(u8, line, "begin")) {
                    seen_begin = true;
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
            if (std.mem.endsWith(u8, line, ";")) {
                in_vars = false;
                locals_emitted = true;
                for (locals.items) |l| {
                    var is_param = false;
                    for (method.params) |p| {
                        if (std.mem.eql(u8, p.name, l.name)) is_param = true;
                    }
                    if (!is_param and !containsName(foreach_names.items, l.name)) {
                        try out.appendSlice(alloc, try zigLocalDecl(alloc, a, l));
                    }
                }
            }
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
            try out.print(alloc, "    // JADE epilog (unlock etc. — subsumed by zom transactions)\n", .{});
            continue;
        }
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
            if (!is_param and !containsName(foreach_names.items, l.name)) {
                try out.appendSlice(alloc, try zigLocalDecl(alloc, a, l));
            }
        }
    }
    return .{ .body = try out.toOwnedSlice(alloc), .done = done, .total = total };
}
