//! xlate.zig — JADE method-body → Zig engine-fn translation (Phase A;
//! plan: docs/plans/method-body-translation.md). Statement-by-
//! statement with explicit `// TODO(xlate):` fallbacks so every
//! emitted function still compiles; coverage = translated statements /
//! total statements.

const std = @import("std");
const ir = @import("scm").ir;
const map = @import("scm").map;
const lookup = @import("xlate_lookup.zig");
const emit_mod = @import("xlate_emit.zig");

const zigFieldName = lookup.zigFieldName;
const Local = emit_mod.Local;

/// The translator entry point lives in xlate_emit.zig (phase split);
/// re-exported here so consumers keep `xlate.translateMethod`.
pub const translateMethod = @import("xlate_emit.zig").translateMethod;

/// foreach emission shape — decides the braces `endforeach` closes.
pub const LoopShape = enum { none, instances, seq, numeric };

/// Open block kinds tracked so closers (endif/endfor/endwhile/
/// endswitch/else) never emit braces their opener never opened.
pub const BlockKind = enum { if_blk, loop, while_blk, switch_blk };

pub const Block = struct {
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

pub const Tok = struct {
    kind: Kind,
    text: []const u8,
    const Kind = enum { ident, str, int, op };
};

pub fn tokenizeLine(alloc: std.mem.Allocator, line: []const u8) ![]Tok {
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
pub const IdxRead = struct { local: []const u8, seq: []const u8, idx: []const u8 };

pub const PrevIdxWrite = struct { seq: []const u8, a: []const u8, val_local: []const u8, line_len: usize };

pub fn recordIdxRead(ctx: *ExprCtx, local: []const u8, seq: []const u8, idx: []const u8) void {
    ctx.idx_reads[3] = ctx.idx_reads[2];
    ctx.idx_reads[2] = ctx.idx_reads[1];
    ctx.idx_reads[1] = ctx.idx_reads[0];
    ctx.idx_reads[0] = .{ .local = local, .seq = seq, .idx = idx };
}

pub fn findIdxRead(ctx: *ExprCtx, local: []const u8, seq: []const u8, idx: []const u8) bool {
    for (ctx.idx_reads) |r| {
        if (r) |rr| {
            if (std.mem.eql(u8, rr.local, local) and std.mem.eql(u8, rr.seq, seq) and std.mem.eql(u8, rr.idx, idx)) return true;
        }
    }
    return false;
}

pub const ExprCtx = struct {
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

    pub fn localType(self: *ExprCtx, name: []const u8) ?[]const u8 {
        for (self.locals) |l| {
            if (std.mem.eql(u8, l.name, name)) return l.type_name;
        }
        return null;
    }

    /// true when the name is a method PARAM (non-nullable Ref).
    pub fn isLoopVar(self: *ExprCtx, name: []const u8) ?[]const u8 {
        for (self.loopvars) |l| {
            if (std.mem.eql(u8, l.name, name)) return l.type_name;
        }
        return null;
    }

    pub fn isParam(self: *ExprCtx, name: []const u8) bool {
        for (self.params) |p| {
            if (std.mem.eql(u8, p.name, name)) return true;
        }
        return false;
    }

    /// The io-ness of a scalar param (emitted as a POINTER — reads and
    /// writes go through `name.*`).
    pub fn paramIsIoScalar(self: *ExprCtx, name: []const u8) bool {
        for (self.params) |p| {
            if (!std.mem.eql(u8, p.name, name)) continue;
            if (!p.io) return false;
            const c = self.a.classByName(p.jade_type);
            return !(c != null and self.a.roleOf(c.?) == .domain);
        }
        return false;
    }

    /// true when name is a wrapped loop var (persists past its loop).
    pub fn isWrappedLoopVar(self: *ExprCtx, name: []const u8) bool {
        for (self.loopvars) |l| {
            if (std.mem.eql(u8, l.name, name)) return l.wrapped;
        }
        return false;
    }

    /// The method's JADE return type ("" when void) — dispatch
    /// statements discard non-void returns.
    pub fn methodRet(self: *ExprCtx, cls: *const ir.Class, name: []const u8) []const u8 {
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
    pub fn methodExists(self: *ExprCtx, cls: *const ir.Class, name: []const u8) bool {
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
pub const XExpr = struct {
    zig: []const u8,
    kind: enum { value, int, str, ref, ref_opt, cond, iter, opt, time, unknown },
};

/// Argument-position zig text: nullable locals unwrap.
pub fn argZig(alloc: std.mem.Allocator, e: XExpr) ![]const u8 {
    if (e.kind == .opt or e.kind == .ref_opt) {
        return std.fmt.allocPrint(alloc, "({s} orelse return error.JadeNull)", .{e.zig});
    }
    return e.zig;
}

pub fn failExpr(ctx: *ExprCtx, why: []const u8) XExpr {
    if (ctx.err == null) ctx.err = why;
    return .{ .zig = "", .kind = .unknown };
}

/// XExpr kind for a JADE scalar type name.
pub fn scalarKind(ty: []const u8) @TypeOf(@as(XExpr, undefined).kind) {
    if (std.mem.eql(u8, ty, "String") or std.mem.eql(u8, ty, "StringUtf8")) return .str;
    if (std.mem.eql(u8, ty, "Integer") or std.mem.eql(u8, ty, "Integer64")) return .int;
    if (std.mem.eql(u8, ty, "Time") or std.mem.eql(u8, ty, "TimeStamp") or std.mem.eql(u8, ty, "Date")) return .time;
    if (std.mem.eql(u8, ty, "Character")) return .value;
    return .ref;
}

/// Kind for a const reference: Integer consts are .int; everything
/// else .value.
pub fn constKind(ctx: *ExprCtx, cls: ?*const ir.Class, name: []const u8) @TypeOf(@as(XExpr, undefined).kind) {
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
pub fn selfFieldRead(ctx: *ExprCtx, name: []const u8) XExpr {
    const fname = zigFieldName(ctx, ctx.cls, name) orelse return failExpr(ctx, "ref skipped in emission (reach via inverse)");
    const z = std.fmt.allocPrint(ctx.alloc, "try tx.get(self, .{s})", .{fname}) catch return failExpr(ctx, "oom");
    return .{ .zig = z, .kind = fieldKind(ctx, ctx.cls, name) };
}

/// Kind of a field read by its JADE attr type (ancestor-aware).
pub fn fieldKind(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) @TypeOf(@as(XExpr, undefined).kind) {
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
