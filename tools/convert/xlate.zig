//! xlate.zig — JADE method-body → Zig engine-fn translation (Phase A;
//! plan: docs/plans/method-body-translation.md). Statement-by-
//! statement with explicit `// TODO(xlate):` fallbacks so every
//! emitted function still compiles; coverage = translated statements /
//! total statements.

const std = @import("std");
const ir = @import("ir.zig");
const map = @import("map.zig");

/// foreach emission shape — decides the braces `endforeach` closes.
const LoopShape = enum { none, instances, seq, numeric };

/// Open block kinds tracked so closers (endif/endfor/endwhile/
/// endswitch/else) never emit braces their opener never opened.
const BlockKind = enum { if_blk, loop, while_blk, switch_blk };

const Block = struct {
    kind: BlockKind,
    ok: bool, // opener translated (emitted braces)?
    shape: LoopShape = .none,
    has_default: bool = false, // switch: saw `default:`
    case_failed: bool = false, // switch: a case line failed
};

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
        if (c == '\'') {
            // JADE character literal 'x' — a 1-char string for our
            // purposes (reversePos(':') et al)
            var j = i + 1;
            while (j < line.len and line[j] != '\'') j += 1;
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
            std.mem.eql(u8, two, "<=") or std.mem.eql(u8, two, ">=") or
            std.mem.eql(u8, two, "+=") or std.mem.eql(u8, two, "-=") or
            std.mem.eql(u8, two, "*=") or std.mem.eql(u8, two, "/="))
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

/// A `local := coll[idx]` indexed read (swap-fusion tracking).
const IdxRead = struct { local: []const u8, seq: []const u8, idx: []const u8 };

const PrevIdxWrite = struct { seq: []const u8, a: []const u8, val_local: []const u8, line_len: usize };

fn recordIdxRead(ctx: *ExprCtx, local: []const u8, seq: []const u8, idx: []const u8) void {
    ctx.idx_reads[3] = ctx.idx_reads[2];
    ctx.idx_reads[2] = ctx.idx_reads[1];
    ctx.idx_reads[1] = ctx.idx_reads[0];
    ctx.idx_reads[0] = .{ .local = local, .seq = seq, .idx = idx };
}

fn findIdxRead(ctx: *ExprCtx, local: []const u8, seq: []const u8, idx: []const u8) bool {
    for (ctx.idx_reads) |r| {
        if (r) |rr| {
            if (std.mem.eql(u8, rr.local, local) and std.mem.eql(u8, rr.seq, seq) and std.mem.eql(u8, rr.idx, idx)) return true;
        }
    }
    return false;
}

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
    /// open blocks (if/loop/while/switch) — see Block
    blocks: *std.ArrayListUnmanaged(Block),
    /// Iterator locals whose `x := coll.createIterator()` line
    /// translated (their `var x = ...` decl exists)
    iters: *std.ArrayListUnmanaged([]const u8),
    /// recent `local := coll[idx]` reads (Fisher–Yates swap fusion —
    /// zom_issues #1): ring of the last 4
    idx_reads: [4]?IdxRead = .{ null, null, null, null },
    /// the previous indexed write, when the immediately-preceding
    /// statement was one (adjacency required for fusion)
    prev_idx_write: ?PrevIdxWrite = null,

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

    /// The io-ness of a scalar param (emitted as a POINTER — reads and
    /// writes go through `name.*`).
    fn paramIsIoScalar(self: *ExprCtx, name: []const u8) bool {
        for (self.params) |p| {
            if (!std.mem.eql(u8, p.name, name)) continue;
            if (!p.io) return false;
            const c = self.a.classByName(p.jade_type);
            return !(c != null and self.a.roleOf(c.?) == .domain);
        }
        return false;
    }

    /// true when name is a wrapped loop var (persists past its loop).
    fn isWrappedLoopVar(self: *ExprCtx, name: []const u8) bool {
        for (self.loopvars) |l| {
            if (std.mem.eql(u8, l.name, name)) return l.wrapped;
        }
        return false;
    }

    /// The method's JADE return type ("" when void) — dispatch
    /// statements discard non-void returns.
    fn methodRet(self: *ExprCtx, cls: *const ir.Class, name: []const u8) []const u8 {
        var cur: ?*const ir.Class = cls;
        var hops: usize = 0;
        while (cur) |cc| : (hops += 1) {
            if (hops > 128) break;
            for (cc.methods) |*mm| {
                if (std.mem.eql(u8, mm.name, name)) return mm.ret;
            }
            if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
            cur = self.a.classByName(cc.parent);
        }
        return "";
    }

    /// true when the method (or an ancestor's) exists on the class —
    /// engine dispatches must reference EMITTED fns only.
    fn methodExists(self: *ExprCtx, cls: *const ir.Class, name: []const u8) bool {
        var cur: ?*const ir.Class = cls;
        var hops: usize = 0;
        while (cur) |cc| : (hops += 1) {
            if (hops > 128) break;
            for (cc.methods) |*mm| {
                if (std.mem.eql(u8, mm.name, name)) return true;
            }
            if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
            cur = self.a.classByName(cc.parent);
        }
        return false;
    }
};

/// self.beginTimer(delay, kind, tag) — JADE timers arm the process-
/// global wheel (orbkit.timers via the prelude helper); the app main
/// loop pumps fireDue and dispatches timerEvent.
fn translateBeginTimer(ctx: *ExprCtx, line: []const u8, owner_zig: []const u8, rest: []const Tok, out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator) !bool {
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
fn translateEndTimer(ctx: *ExprCtx, line: []const u8, owner_zig: []const u8, rest: []const Tok, out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator) !bool {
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
const XExpr = struct {
    zig: []const u8,
    kind: enum { value, int, str, ref, ref_opt, cond, iter, opt, time, unknown },
};

/// Argument-position zig text: nullable locals unwrap.
fn argZig(alloc: std.mem.Allocator, e: XExpr) ![]const u8 {
    if (e.kind == .opt or e.kind == .ref_opt) {
        return std.fmt.allocPrint(alloc, "({s} orelse return error.JadeNull)", .{e.zig});
    }
    return e.zig;
}

fn failExpr(ctx: *ExprCtx, why: []const u8) XExpr {
    if (ctx.err == null) ctx.err = why;
    return .{ .zig = "", .kind = .unknown };
}

/// XExpr kind for a JADE scalar type name.
fn scalarKind(ty: []const u8) @TypeOf(@as(XExpr, undefined).kind) {
    if (std.mem.eql(u8, ty, "String") or std.mem.eql(u8, ty, "StringUtf8")) return .str;
    if (std.mem.eql(u8, ty, "Integer") or std.mem.eql(u8, ty, "Integer64")) return .int;
    if (std.mem.eql(u8, ty, "Time") or std.mem.eql(u8, ty, "TimeStamp") or std.mem.eql(u8, ty, "Date")) return .time;
    if (std.mem.eql(u8, ty, "Character")) return .value;
    return .ref;
}

/// Kind for a const reference: Integer consts are .int; everything
/// else .value.
fn constKind(ctx: *ExprCtx, cls: ?*const ir.Class, name: []const u8) @TypeOf(@as(XExpr, undefined).kind) {
    _ = cls;
    for (ctx.cls.consts) |k| {
        if (std.mem.eql(u8, k.name, name)) {
            return if (std.mem.eql(u8, k.jade_type, "Integer") or std.mem.eql(u8, k.jade_type, "Integer64")) .int else .value;
        }
    }
    for (ctx.a.schema.consts) |k| {
        if (std.mem.eql(u8, k.name, name)) {
            return if (std.mem.eql(u8, k.jade_type, "Integer") or std.mem.eql(u8, k.jade_type, "Integer64")) .int else .value;
        }
    }
    return .value;
}

/// A bare `field` (implicit self.field) read.
fn selfFieldRead(ctx: *ExprCtx, name: []const u8) XExpr {
    const fname = zigFieldName(ctx, ctx.cls, name) orelse return failExpr(ctx, "ref skipped in emission (reach via inverse)");
    const z = std.fmt.allocPrint(ctx.alloc, "try tx.get(self, .{s})", .{fname}) catch return failExpr(ctx, "oom");
    return .{ .zig = z, .kind = fieldKind(ctx, ctx.cls, name) };
}

/// Kind of a field read by its JADE attr type (ancestor-aware).
fn fieldKind(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) @TypeOf(@as(XExpr, undefined).kind) {
    var cur: ?*const ir.Class = cls;
    var hops: usize = 0;
    while (cur) |cc| : (hops += 1) {
        if (hops > 128) break;
        for (cc.attrs) |*at| {
            if (std.mem.eql(u8, at.name, name)) return scalarKind(at.type_name);
        }
        for (cc.refs) |*r| {
            if (std.mem.eql(u8, r.name, name)) return .ref_opt; // ?Ref reads
        }
        if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
        cur = ctx.a.classByName(cc.parent);
    }
    return .value; // unknowns degrade to .value
}

/// Translate a JADE expression (token slice) to Zig text.
/// Phase A: literals, comparisons, and/or/not, string concat `&`,
/// arithmetic, self/locals, `.size`, `.includes(e)`, null checks,
/// property reads on self (tx.get).
/// True when the token at `at` sits at bracket-depth 0 (not inside a
/// []/() group): operators inside slices/call args are NOT binary
/// split points (time[1:pos - 1] must not split on the minus).
fn depthZeroAt(toks: []const Tok, at: usize) bool {
    var d: usize = 0;
    for (toks[0..at]) |t| {
        if (t.kind == .op and (std.mem.eql(u8, t.text, "[") or std.mem.eql(u8, t.text, "("))) d += 1;
        if (t.kind == .op and (std.mem.eql(u8, t.text, "]") or std.mem.eql(u8, t.text, ")"))) d -|= 1;
    }
    return d == 0;
}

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
        if (role == .array) {
            // arrays are owned seqs (S4.1) — accessor per field name
            const acc = map.camel(alloc, map.refFieldName(alloc, ref_name) catch return null) catch return null;
            return acc;
        }
        if (role != .dict and role != .dyna_dict) return null;
        // authoritative: the emitter's own decision ("owned seq
        // (duplicates dict)") — reimplementing the predicate drifts
        var has_seq = false;
        for (a.decisions.list.items) |dec| {
            if (std.mem.eql(u8, dec.entity, ref_name) and std.mem.startsWith(u8, dec.action, "owned seq")) has_seq = true;
        }
        if (!has_seq) return null;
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
fn arraySeqOp(ctx: *ExprCtx, base: []const u8, arr_cls: *const ir.Class, rest: []const Tok) XExpr {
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
fn arrayArrOp(ctx: *ExprCtx, base: []const u8, arr_cls: *const ir.Class, rest: []const Tok) XExpr {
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
fn isArrayLocal(ctx: *ExprCtx, name: []const u8) bool {
    const ty = ctx.localType(name) orelse return false;
    const c = ctx.a.classByName(ty) orelse return false;
    return ctx.a.roleOf(c) == .array;
}

/// true when name is a local (or param) whose class has the .dict or
/// .dyna_dict role (member-key dictionaries — derived, no storage).
fn isDictLocal(ctx: *ExprCtx, name: []const u8) bool {
    const ty = ctx.localType(name) orelse return false;
    const c = ctx.a.classByName(ty) orelse return false;
    const r = ctx.a.roleOf(c);
    return r == .dict or r == .dyna_dict;
}

/// Conversion suffixes on scalar locals: `x.String` (int → string).
fn chainScalar(ctx: *ExprCtx, base: []const u8, ty: []const u8, rest: []const Tok) XExpr {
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
fn iteratorCall(ctx: *ExprCtx, name: []const u8, rest: []const Tok) XExpr {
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
fn chainTail(ctx: *ExprCtx, owner_zig: []const u8, owner_cls: *const ir.Class, rest: []const Tok) XExpr {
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

fn matchBracket(toks: []const Tok) ?usize {
    // toks[0] == '['; return index of the matching ']'
    var depth: usize = 0;
    for (toks, 0..) |t, i| {
        if (t.kind == .op and std.mem.eql(u8, t.text, "[")) depth += 1;
        if (t.kind == .op and std.mem.eql(u8, t.text, "]")) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

/// The elem class of a dict/array-typed ref on an owner class (the
/// collection `owner.<ref>` yields).
fn dictElemClass(ctx: *ExprCtx, owner_cls: *const ir.Class, ref_name: []const u8) ?*const ir.Class {
    for (owner_cls.refs) |r| {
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

/// Split comma-separated args and translate each. An EMPTY arg list
/// is zero args (never a phantom "empty expr" entry).
fn argList(ctx: *ExprCtx, toks: []const Tok) []XExpr {
    var out: std.ArrayListUnmanaged(XExpr) = .empty;
    if (toks.len == 0) return out.toOwnedSlice(ctx.alloc) catch &.{};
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

/// The EMITTED Zig field name for a schema field (refs drop the `my`
/// prefix; attrs snake) — null when the ref was SKIPPED in emission
/// (e.g. controller refs on non-keyed classes: "reach via inverse").
/// A virtual Decimal mapping on this class: the emitter strips the
/// stored field and emits {snake}Value/Display/Count helpers instead
/// (decisions-authoritative — same lookup style as zigFieldName's
/// skipped-ref check). Returns the helper prefix, e.g. "rating".
fn computedMapping(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) ?[]const u8 {
    var cur: ?*const ir.Class = cls;
    var hops: usize = 0;
    while (cur) |cc| : (hops += 1) {
        if (hops > 128) break;
        for (cc.attrs) |*at| {
            if (!std.mem.eql(u8, at.name, name)) continue;
            // the EMITTER's own predicate (emit.zig), not the
            // name-keyed decision — ContentState.rating (Integer) must
            // not inherit Content's virtual Decimal mapping decision
            if (at.jade_type == .decimal_scaled and (at.readonly or at.virtual_)) {
                return map.snake(ctx.alloc, name) catch null;
            }
            return null; // the attr exists (stored) on this class
        }
        if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
        cur = ctx.a.classByName(cc.parent);
    }
    return null;
}

/// true when the field is a ref targeting the schema's controller
/// class (dropped in emission — root membership replaces it).
/// True when the field's JADE type is TimeStamp (epoch) — assignments
/// of a civil now-expression coerce to epoch (hand-port convention).
fn fieldIsTimeStamp(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) bool {
    var cur: ?*const ir.Class = cls;
    var hops: usize = 0;
    while (cur) |cc| : (hops += 1) {
        if (hops > 128) break;
        for (cc.attrs) |*at| {
            if (std.mem.eql(u8, at.name, name)) return std.mem.eql(u8, at.type_name, "TimeStamp");
        }
        if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
        cur = ctx.a.classByName(cc.parent);
    }
    return false;
}

fn isControllerRef(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) bool {
    if (ctx.a.controller.len == 0) return false;
    var cur: ?*const ir.Class = cls;
    var hops: usize = 0;
    while (cur) |cc| : (hops += 1) {
        if (hops > 128) break;
        for (cc.refs) |*r| {
            if (std.mem.eql(u8, r.name, name) and std.mem.eql(u8, r.target, ctx.a.controller)) return true;
        }
        if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
        cur = ctx.a.classByName(cc.parent);
    }
    return false;
}

fn zigFieldName(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) ?[]const u8 {
    const is_ref = fieldIsRef(ctx, cls, name);
    if (is_ref) {
        for (ctx.a.decisions.list.items) |dec| {
            if (std.mem.eql(u8, dec.entity, name) and std.mem.eql(u8, dec.action, "skipped ref")) return null;
        }
        // the controller ref becomes the Root link on keyed classes
        if (ctx.a.classByName(cls.name) == null) return null;
        var cur: ?*const ir.Class = cls;
        var hops: usize = 0;
        while (cur) |cc| : (hops += 1) {
            if (hops > 128) break;
            for (cc.refs) |*r| {
                if (!std.mem.eql(u8, r.name, name)) continue;
                if (ctx.a.controller.len > 0 and std.mem.eql(u8, r.target, ctx.a.controller)) {
                    if (hasRootExtent(ctx, cc.name)) return "root";
                    return null; // skipped (reach via inverse)
                }
            }
            if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
            cur = ctx.a.classByName(cc.parent);
        }
        return map.refFieldName(ctx.alloc, name) catch null;
    }
    // computed/unmapped attrs have no zom field (derived helpers
    // instead) — reads/writes stay TODO. Mirrors emit's predicate.
    var cur: ?*const ir.Class = cls;
    var hops: usize = 0;
    while (cur) |cc| : (hops += 1) {
        if (hops > 128) break;
        for (cc.attrs) |*at| {
            if (!std.mem.eql(u8, at.name, name)) continue;
            const row = map.typeRow(at.jade_type);
            if (row.kind == .computed or row.kind == .unmapped) return null;
            if (at.jade_type == .decimal_scaled and (at.readonly or at.virtual_)) return null;
        }
        if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
        cur = ctx.a.classByName(cc.parent);
    }
    return map.snake(ctx.alloc, name) catch null;
}

/// True when Cls has a root-owned extent (the emitted all-iterator):
/// some controller-owned dict yields Cls elements.
fn hasRootExtent(ctx: *ExprCtx, cls_name: []const u8) bool {
    for (ctx.a.dicts) |d| {
        if (!std.mem.eql(u8, d.elem, cls_name)) continue;
        if (ctx.a.controller.len > 0 and std.mem.eql(u8, d.owner_class, ctx.a.controller)) return true;
    }
    return false;
}

/// Ancestor-aware: is this field a REF (optional) rather than an attr?
fn fieldIsRef(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) bool {
    var cur: ?*const ir.Class = cls;
    var hops: usize = 0;
    while (cur) |cc| : (hops += 1) {
        if (hops > 128) break;
        for (cc.refs) |*r| {
            if (std.mem.eql(u8, r.name, name)) return true;
        }
        if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
        cur = ctx.a.classByName(cc.parent);
    }
    return false;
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
fn createParamFields(ctx: *ExprCtx, cls: *const ir.Class) ?[]const []const u8 {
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

/// One logical source line → emitted Zig lines. TODO(xlate) keeps the
/// source so the function stays honest about coverage.
fn translateStmt(ctx: *ExprCtx, loopvars: *std.ArrayListUnmanaged(Local), line_in: []const u8, out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator) !bool {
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
fn isDeclaredVar(ctx: *ExprCtx, name: []const u8) bool {
    if (ctx.isParam(name)) return false;
    if (ctx.localType(name) == null) return false;
    return true;
}

/// Resolve the elem class of a collection expression's dict-ref chain
/// (owner.<dictRef>): find the ref on the owner class, then the dict's
/// elem. Phase B handles owner=self/param/local/loopvar single-hop.
fn collectionElemClass(ctx: *ExprCtx, coll_toks: []const Tok) ?*const ir.Class {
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

fn containsName(names: []const []const u8, n: []const u8) bool {
    for (names) |x| {
        if (std.mem.eql(u8, x, n)) return true;
    }
    return false;
}

/// Print an expression statement, discarding non-void values (the
/// known-void mutation shapes stay bare).
fn printExprStmt(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), zig: []const u8) !void {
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

fn failStmt(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), line: []const u8, why: ?[]const u8) !bool {
    try todoLine(alloc, out, line, why);
    return false;
}

fn todoLine(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), line: []const u8, why: ?[]const u8) !void {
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
fn sanitizeComment(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    const out = try alloc.dupe(u8, s);
    for (out) |*c| {
        if (c.* == '\t' or c.* >= 0x80) c.* = ' ';
    }
    return out;
}

/// Translate one method body (raw JADE text from the IR Source) into
/// Zig function-body lines. Statement coverage counted per source line
/// (excluding blanks/comments/braces).
/// One JADE local: name + type (domain class, scalar, Iterator, or
/// unknown). `loop` records the foreach shape when this local is a
/// loop variable; `wrapped` marks foreach vars that ALSO live in the
/// vars block (JADE semantics: the var persists after the loop) —
/// they get a mutable `var X: ?Ref` instead of the loop capture.
const Local = struct {
    name: []const u8,
    type_name: []const u8,
    loop: LoopShape = .none,
    wrapped: bool = false,
};

/// true when a local's shape supports plain assignment (decl exists
/// and is mutable — iterators excluded: they bind at createIterator).
fn localIsWritable(ctx: *ExprCtx, name: []const u8) bool {
    const ty = ctx.localType(name) orelse return false;
    if (std.mem.eql(u8, ty, "Iterator")) return false; // bound via createIterator
    if (ctx.a.classByName(ty)) |c| {
        return ctx.a.roleOf(c) == .domain;
    }
    return localSupported(ty);
}

/// true when a local can be READ as a plain Zig value.
fn localIsReadable(ctx: *ExprCtx, name: []const u8, ty: []const u8) bool {
    if (ctx.a.classByName(ty)) |c| {
        if (isTaStructClass(ctx, c)) return ctx.isParam(name);
        return ctx.a.roleOf(c) == .domain or std.mem.eql(u8, ty, "Iterator");
    }
    return localSupported(ty);
}

/// A transient/TAF class materialized as a prelude struct (scaffold
/// emitTaStructs) — TA-typed HOOK PARAMS only; locals of these classes
/// keep hand-chosen-shape TODOs (no struct is emitted for them).
fn isTaStructClass(ctx: *ExprCtx, c: *const ir.Class) bool {
    const r = ctx.a.roleOf(c);
    return r == .taf or r == .transient;
}

fn taAttrKind(tn: []const u8) @TypeOf(@as(XExpr, undefined).kind) {
    if (std.mem.eql(u8, tn, "Integer") or std.mem.eql(u8, tn, "Integer64")) return .int;
    if (std.mem.eql(u8, tn, "Boolean")) return .cond;
    if (std.mem.eql(u8, tn, "String") or std.mem.eql(u8, tn, "StringUtf8") or std.mem.eql(u8, tn, "Binary")) return .str;
    return .value;
}

/// Locals whose JADE type has no faithful Zig local shape
/// (Time/Date/TimeStamp/Decimal glue): they emit NO decl, and reads
/// or assignments targeting them stay TODO (honest hand-fill sites).
fn localSupported(ty: []const u8) bool {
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
fn timeZigType(ty: []const u8) []const u8 {
    if (std.mem.eql(u8, ty, "Date")) return "zom.Date";
    if (std.mem.eql(u8, ty, "TimeStamp")) return "zom.TimeStamp";
    return "zom.Time";
}

fn zigLocalDecl(alloc: std.mem.Allocator, a: *map.Analysis, l: Local) ![]const u8 {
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
fn pruneDecls(alloc: std.mem.Allocator, body: []const u8) ![]const u8 {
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
fn emitEpilogDefer(ctx: *ExprCtx, loopvars: *std.ArrayListUnmanaged(Local), epilog_lines: []const []const u8, out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator) !void {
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
fn rewriteTryForDefer(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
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
fn joinMultilineConditions(alloc: std.mem.Allocator, body: []const u8) ![]const u8 {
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
