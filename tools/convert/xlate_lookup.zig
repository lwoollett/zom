const std = @import("std");
const ir = @import("scm").ir;
const map = @import("scm").map;
const core = @import("xlate.zig");
const expr_mod = @import("xlate_expr.zig");

const ExprCtx = core.ExprCtx;
const Tok = core.Tok;
const XExpr = core.XExpr;
const translateExpr = expr_mod.translateExpr;
pub fn isSnakeableIdent(t: Tok) bool {
    return t.kind == .ident;
}

/// Resolve `owner.refname` where refname is a dict-typed ref on the
/// owner class: return the generated accessor name (camel of the ref
/// field) when the converter emitted an owned seq for it.
pub fn dictAccessor(alloc: std.mem.Allocator, a: *map.Analysis, owner_cls: *const ir.Class, ref_name: []const u8) ?[]const u8 {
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

pub fn dictElemClass(ctx: *ExprCtx, owner_cls: *const ir.Class, ref_name: []const u8) ?*const ir.Class {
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
pub fn argList(ctx: *ExprCtx, toks: []const Tok) []XExpr {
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
pub fn computedMapping(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) ?[]const u8 {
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
pub fn fieldIsTimeStamp(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) bool {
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

pub fn isControllerRef(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) bool {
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

pub fn zigFieldName(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) ?[]const u8 {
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
pub fn hasRootExtent(ctx: *ExprCtx, cls_name: []const u8) bool {
    for (ctx.a.dicts) |d| {
        if (!std.mem.eql(u8, d.elem, cls_name)) continue;
        if (ctx.a.controller.len > 0 and std.mem.eql(u8, d.owner_class, ctx.a.controller)) return true;
    }
    return false;
}

/// Ancestor-aware: is this field a REF (optional) rather than an attr?
pub fn fieldIsRef(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) bool {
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

pub fn fieldExists(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) bool {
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

pub fn refTargetClass(ctx: *ExprCtx, cls: *const ir.Class, name: []const u8) ?*const ir.Class {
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
pub fn matchParen(toks: []const Tok) ?usize {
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

pub fn matchBracket(toks: []const Tok) ?usize {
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
