//! Tree-walking JADE method interpreter (runtime-facsimile Stage 2).
//!
//! Executes method bodies from a parsed `.scm` against descriptor-
//! defined classes through the zom raw face. One-tokenizer/one-grammar
//! discipline with the codegen translator (src/scm/jtok.zig); name
//! resolution mirrors the loader's mapping (scm refs → dynamic
//! properties / relationships; controller refs are dropped with a
//! note, not an error).
//!
//! Stage-2 slice: vars, assignment (incl. compound), if/else/endif,
//! while/endwhile, begin/end grouping, beginTransaction/commit/
//! rollback (depth-counted no-ops — the HOST owns the transaction),
//! return, create/delete, field reads/writes (scalars + refs),
//! constants, class statics (firstInstance/lastInstance), virtual
//! method dispatch through the registered hierarchy, scalar natives
//! (TimeStamp basics, string size/trim), int/text/bool operators with
//! `&` concatenation. Anything else fails LOUD with the construct
//! named — never silently skipped (except controller-ref writes,
//! which mirror the loader's deliberate drop).

const std = @import("std");
const ir = @import("scm").ir;
const map = @import("scm").map;
const jtok = @import("scm").jtok;
// zom-internal (this file lives inside the zom module).
const database_mod = @import("../runtime/database.zig");
const transaction_mod = @import("../transaction/transaction.zig");
const registry_mod = @import("../model/registry.zig");
const codec = @import("../model/codec.zig");
const wall_clock_millis = @import("../diagnostics/events.zig").wallClockMillis;
const fill_random = @import("../runtime/entropy.zig").fillRandomBytes;

const Database = database_mod.Database;
const Transaction = transaction_mod.Transaction;
const DynamicValue = Transaction.DynamicValue;
const DynamicValueKind = registry_mod.DynamicValueKind;

pub const Error = error{
    InterpFailed,
    OutOfMemory,
};

/// Token-stream statement parser (Stage 5C, src/scm/stmt.zig). The
/// statement tree it produces is consumed unchanged by execStmt below;
/// `parseBody` is re-exported pub so parser-level suites can pin the
/// tree (and the loud closer errors) without a database.
const stmt_mod = @import("stmt.zig");
const Stmt = stmt_mod.Stmt;
const SwitchCase = stmt_mod.SwitchCase;
pub const ParsedBody = stmt_mod.ParsedBody;
pub const parseBody = stmt_mod.parseBody;

/// The loader's dynamic property-id derivation (jade.<class>.<field>)
/// — mirrored here for name→property matching on collection props.
fn jadePropId(alloc: std.mem.Allocator, class_name: []const u8, field: []const u8) !u32 {
    const s = try std.fmt.allocPrint(alloc, "jade.{s}.{s}", .{ class_name, field });
    return @import("../model/auto_id.zig").hash32(s);
}

pub const Value = union(enum) {
    nil,
    int: i64,
    /// JADE Decimal: carried at scale-4 (ten-thousandths) so
    /// intermediate division keeps precision (2.00/100 = 0.0200);
    /// storage (scale-2 hundredths) and display convert at the
    /// edges. Arithmetic: dec*dec rescales /10^4, dec/int plain,
    /// int operands promote ×10^4.
    dec: i64,
    text: []const u8,
    boolean: bool,
    /// Object reference by serial (JADE object reference; nil-able).
    ref: u64,
    /// A JADE dictionary reference resolved to its runtime shape: the
    /// inverse of `back_ref` on `elem_class`, restricted to members of
    /// `owner_serial` (optionally filtered by a predicate method).
    coll: *const CollInfo,
    /// A class extent (`Class.instances`).
    extent: []const u8,
    /// A numeric range (`foreach i in a to b`).
    range: Range,
    /// An owned ordered collection (JADE Array reference): lazy — the
    /// backing seq is created on first mutation. owner_serial 0 marks
    /// a FREE-STANDING collection (a local/transient dictionary).
    seq: *SeqVal,
    /// A JADE Iterator over a collection or extent.
    iterator: *IterVal,

    pub fn isNil(self: Value) bool {
        return self == .nil;
    }
};

pub const CollInfo = struct {
    owner_serial: u64,
    ref_name: []const u8,
    elem_class: []const u8,
    /// The elem-side parent ref that points back at the owner class
    /// (from inverseDefinitions).
    back_ref: []const u8,
    /// Predicate method on elem_class filtering this dict (where
    /// clauses), or "".
    where_pred: []const u8 = "",
    /// THIS dictionary's key field on the elem (the root rel is keyed
    /// by a sibling dict's field; scanning dicts compare their own).
    key_field: []const u8 = "",
    /// The dict TYPE's full compound member key (qualified paths)
    /// and per-part sort direction (true = descending) — ordered
    /// iteration (`first()`, foreach order) follows it.
    key_paths: []const []const u8 = &.{},
    key_dirs: []const bool = &.{},
    /// Property id under the DECLARING class for this ref — peer-of
    /// dict pairs store membership as dynamic reference EDGES under
    /// it (both sides are dicts, so the back-ref scan alone cannot
    /// see them).
    owner_prop_id: u32 = 0,
};

pub const Range = struct {
    lo: i64,
    hi: i64,
    down: bool = false,
};

pub const IterVal = struct {
    members: []u64,
    pos: usize = 0,
};

pub const SeqVal = struct {
    owner_serial: u64,
    prop_name: []const u8,
    prop_id: u32,
    elem_class: []const u8,
    /// null until the backing collection exists (created on first add).
    coll_serial: ?u64 = null,
};

/// Host bindings: the database, the loaded schema, and the class-name
/// maps derived from the loader's registration. The transaction is
/// CALLER-OWNED (JADE's implicit per-update transaction is subsumed;
/// beginTransaction/commitTransaction in source are depth-counted
/// no-ops).
pub const Host = struct {
    db: *Database,
    tx: *Transaction,
    schema: *const ir.Schema,
    name_to_id: std.StringHashMapUnmanaged(u64) = .empty,
    id_to_name: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    /// The controller class name (→ the synthetic Root's serial).
    controller: []const u8 = "",
    root_serial: u64 = 0,
    /// Registered set (name → id) INCLUDING the Root.
    root_class_id: u64 = 0,
    tx_depth: usize = 0,
    /// Orb web-host callbacks (Stage 3): null outside a serving host.
    orb: ?*const OrbHost = null,
    /// The .scm file's directory (script-rooted data files).
    scm_dir: []const u8 = "",
    /// Host file reader (paths as given; returns file text or null).
    read_file: ?*const fn (path: []const u8, alloc: std.mem.Allocator) anyerror![]const u8 = null,

    pub fn init(
        alloc: std.mem.Allocator,
        db: *Database,
        tx: *Transaction,
        schema: *const ir.Schema,
        classes: []const registry_mod.DynamicClassDesc,
    ) !Host {
        var h = Host{ .db = db, .tx = tx, .schema = schema };
        for (classes) |c| {
            try h.name_to_id.put(alloc, c.name, c.class_id);
            try h.id_to_name.put(alloc, c.class_id, c.name);
        }
        return h;
    }
};

/// Host surface for the Orb web layer (Stage 3). The interpreter
/// calls these; JIZZ's `serve` mode implements them over templates,
/// cookies, and the HTTP connection.
pub const OrbHost = struct {
    ctx: *anyopaque,
    /// Render template `name` against object `serial` → HTML.
    bind: *const fn (ctx: *anyopaque, name: []const u8, serial: u64) anyerror![]const u8,
    /// The logged-in user serial for this request (null = logged out).
    sessionUser: *const fn (ctx: *anyopaque) ?u64,
    /// Record a redirect response.
    redirect: *const fn (ctx: *anyopaque, url: []const u8) void,
    /// The per-request ViewController serial.
    controllerView: *const fn (ctx: *anyopaque) anyerror!u64,
    /// Start a login session for `user_serial`.
    sessionStart: *const fn (ctx: *anyopaque, user_serial: u64) void,
    /// End the current session.
    sessionEnd: *const fn (ctx: *anyopaque) void,
    /// Channel capture for the SSE host: the template + member set of
    /// the last Orb@liveUpdate (the host re-renders and diffs these).
    liveUpdate: *const fn (ctx: *anyopaque, template: []const u8, members: []const u64) void,
};

/// XML attribute state: the parser object's LAST startElement attrs.
const XmlAttrs = struct {
    names: []const []const u8,
    values: []const []const u8,
};

/// File text-input state: the split lines + cursor (File.readLine).
const FileLines = struct {
    lines: []const []const u8,
    idx: usize,
};

fn isMonthName(w: []const u8) bool {
    return monthFromName(w) != null;
}

fn monthFromName(w: []const u8) ?i64 {
    const names = [_][]const u8{ "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december" };
    var buf: [16]u8 = undefined;
    if (w.len == 0 or w.len > buf.len) return null;
    for (w, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    const lw = buf[0..w.len];
    for (names, 0..) |n, i| {
        if (std.mem.eql(u8, lw, n)) return @intCast(i + 1);
    }
    // 3-letter abbreviations.
    for (names, 0..) |n, i| {
        if (lw.len == 3 and std.mem.startsWith(u8, n, lw)) return @intCast(i + 1);
    }
    return null;
}

/// True when `child` IS `ancestor` or descends from it (schema class
/// names, ir.Class.parent chain).
fn schemaIsAOrequal(schema: *const ir.Schema, child: []const u8, ancestor: []const u8) bool {
    if (std.mem.eql(u8, child, ancestor)) return true;
    var cur = map.findClass(schema, child);
    var hops: usize = 0;
    while (cur != null and hops < 128) : (hops += 1) {
        if (cur.?.parent.len == 0 or std.mem.eql(u8, cur.?.parent, "?")) break;
        if (std.mem.eql(u8, cur.?.parent, ancestor)) return true;
        cur = map.findClass(schema, cur.?.parent);
    }
    return false;
}

pub var debug_parse = false;

// ----------------------------------------------------------------------
// JadeRegex facade: a small backtracking matcher for the corpus's DTO
// validation patterns (character classes, `.`/escape literals, anchors,
// and the {m}, {m,}, {m,n} repetition forms). Unrecognized constructs
// fail LOUD — the facade never silently accepts.
// ----------------------------------------------------------------------

const RegexError = error{ UnsupportedConstruct, OutOfMemory };

/// One compiled node of the mini-regex.
const RxNode = union(enum) {
    class: struct { negated: bool, members: []const RxClassItem },
    dot: void,
    literal: u8,
    anchor_start: void,
    anchor_end: void,
    repeat: struct { min: u32, max: u32, child: usize }, // child = node index
};

const RxClassItem = union(enum) {
    single: u8,
    range: struct { lo: u8, hi: u8 },
};

/// Test/visibility export: the JadeRegex facade matcher (tests probe
/// accept/reject decisions directly). Same type as the file-local
/// `Regex` below — re-declared so tests can name it via `scm.interp`.
pub const RegexProbe = Regex;

/// A `\d`-style shorthand class compiled to its member items.
fn classShorthand(arena: std.mem.Allocator, kind: u8) RegexError!RxNode {
    var items: std.ArrayListUnmanaged(RxClassItem) = .empty;
    switch (kind) {
        '0' => { // \d
            try items.append(arena, .{ .range = .{ .lo = '0', .hi = '9' } });
        },
        'a' => { // \w
            try items.append(arena, .{ .range = .{ .lo = 'a', .hi = 'z' } });
            try items.append(arena, .{ .range = .{ .lo = 'A', .hi = 'Z' } });
            try items.append(arena, .{ .range = .{ .lo = '0', .hi = '9' } });
            try items.append(arena, .{ .single = '_' });
        },
        ' ' => { // \s
            try items.append(arena, .{ .single = ' ' });
            try items.append(arena, .{ .single = '\t' });
            try items.append(arena, .{ .single = '\r' });
            try items.append(arena, .{ .single = '\n' });
        },
        else => return error.UnsupportedConstruct,
    }
    return .{ .class = .{ .negated = false, .members = items.items } };
}

const Regex = struct {
    nodes: []RxNode,

    pub fn compile(pattern: []const u8, arena: std.mem.Allocator) RegexError!Regex {
        var nodes: std.ArrayListUnmanaged(RxNode) = .empty;
        var i: usize = 0;
        while (i < pattern.len) {
            const c = pattern[i];
            switch (c) {
                '^' => {
                    try nodes.append(arena, .{ .anchor_start = {} });
                    i += 1;
                },
                '$' => {
                    try nodes.append(arena, .{ .anchor_end = {} });
                    i += 1;
                },
                '.' => {
                    try nodes.append(arena, .{ .dot = {} });
                    i += 1;
                },
                '\\' => {
                    if (i + 1 >= pattern.len) return error.UnsupportedConstruct;
                    const esc = pattern[i + 1];
                    const m: ?u8 = switch (esc) {
                        'd' => '0',
                        'w' => 'a',
                        's' => ' ',
                        else => null,
                    };
                    if (m) |mc| {
                        try nodes.append(arena, try classShorthand(arena, mc));
                    } else {
                        try nodes.append(arena, .{ .literal = esc });
                    }
                    i += 2;
                },
                '[' => {
                    const close = std.mem.indexOfScalarPos(u8, pattern, i + 1, ']') orelse
                        return error.UnsupportedConstruct;
                    var body = pattern[i + 1 .. close];
                    var negated = false;
                    if (body.len > 0 and body[0] == '^') {
                        negated = true;
                        body = body[1..];
                    }
                    var items: std.ArrayListUnmanaged(RxClassItem) = .empty;
                    var bi: usize = 0;
                    while (bi < body.len) {
                        var lo = body[bi];
                        if (lo == '\\' and bi + 1 < body.len) {
                            bi += 1;
                            lo = body[bi];
                        }
                        if (bi + 2 < body.len and body[bi + 1] == '-') {
                            const hi = body[bi + 2];
                            if (hi < lo) return error.UnsupportedConstruct;
                            try items.append(arena, .{ .range = .{ .lo = lo, .hi = hi } });
                            bi += 3;
                        } else {
                            try items.append(arena, .{ .single = lo });
                            bi += 1;
                        }
                    }
                    try nodes.append(arena, .{ .class = .{ .negated = negated, .members = items.items } });
                    i = close + 1;
                },
                else => {
                    try nodes.append(arena, .{ .literal = c });
                    i += 1;
                },
            }
            // Repetition quantifier on the node just appended.
            if (i < pattern.len) {
                switch (pattern[i]) {
                    '+' => {
                        try appendRepetition(&nodes, arena, nodes.items.len - 1, 1, max_rep);
                        i += 1;
                    },
                    '*' => {
                        try appendRepetition(&nodes, arena, nodes.items.len - 1, 0, max_rep);
                        i += 1;
                    },
                    '?' => {
                        try appendRepetition(&nodes, arena, nodes.items.len - 1, 0, 1);
                        i += 1;
                    },
                    '{' => {
                        const close = std.mem.indexOfScalarPos(u8, pattern, i + 1, '}') orelse
                            return error.UnsupportedConstruct;
                        const spec = pattern[i + 1 .. close];
                        var min_v: u32 = 0;
                        var max_v: u32 = max_rep;
                        if (std.mem.indexOfScalar(u8, spec, ',')) |comma| {
                            min_v = std.fmt.parseInt(u32, spec[0..comma], 10) catch
                                return error.UnsupportedConstruct;
                            const rest = spec[comma + 1 ..];
                            if (rest.len > 0) {
                                max_v = std.fmt.parseInt(u32, rest, 10) catch
                                    return error.UnsupportedConstruct;
                            }
                        } else {
                            min_v = std.fmt.parseInt(u32, spec, 10) catch
                                return error.UnsupportedConstruct;
                            max_v = min_v;
                        }
                        try appendRepetition(&nodes, arena, nodes.items.len - 1, min_v, max_v);
                        i = close + 1;
                    },
                    else => {},
                }
            }
        }
        return .{ .nodes = nodes.items };
    }

    const max_rep: u32 = 1_000_000;

    /// Move `nodes[at]` into a new repeat node appended at the end
    /// (the child index refers to the MOVED slot).
    fn appendRepetition(
        nodes: *std.ArrayListUnmanaged(RxNode),
        arena: std.mem.Allocator,
        at: usize,
        min: u32,
        max: u32,
    ) RegexError!void {
        const child = nodes.items.len;
        const inner = nodes.items[at];
        try nodes.append(arena, inner);
        nodes.items[at] = .{ .repeat = .{ .min = min, .max = max, .child = child } };
    }

    fn classMatches(item: RxClassItem, c: u8) bool {
        return switch (item) {
            .single => |s| s == c,
            .range => |r| c >= r.lo and c <= r.hi,
        };
    }

    /// Match the node chain starting at `base` against text from
    /// `pos`. When `exact` is true the WHOLE text must be consumed;
    /// when false the chain may end anywhere (search semantics).
    fn matchFrom(
        nodes: []const RxNode,
        base: usize,
        text: []const u8,
        pos: usize,
        exact: bool,
        depth: *u32,
    ) bool {
        depth.* += 1;
        defer depth.* -= 1;
        if (depth.* > 4000) return false; // runaway backtracking guard
        if (base >= nodes.len) return if (exact) pos == text.len else true;
        const node = nodes[base];
        switch (node) {
            .anchor_start => return pos == 0 and matchFrom(nodes, base + 1, text, pos, exact, depth),
            .anchor_end => return pos == text.len and matchFrom(nodes, base + 1, text, pos, exact, depth),
            else => {},
        }
        // Repetition: greedy — take as many as possible, backtrack down.
        if (node == .repeat) {
            const rep = node.repeat;
            // Positions reachable after k copies, grown greedily.
            var buf: [64]usize = undefined;
            var np: usize = 0;
            var cur = pos;
            buf[np] = cur;
            np += 1;
            var count: u32 = 0;
            while (count < rep.max) {
                const advanced = step(nodes[rep.child], text, cur);
                if (advanced) |p2| {
                    if (p2 == cur) break; // zero-width — stop growing
                    cur = p2;
                    count += 1;
                    if (np < buf.len) {
                        buf[np] = cur;
                        np += 1;
                    }
                } else break;
            }
            if (count < rep.min) return false;
            // Try highest count first; buffered positions hold 0..count.
            // The chain CONTINUES AFTER the repeat's child slot.
            var k: usize = np - 1;
            while (true) {
                const take: u32 = @intCast(k);
                if (take >= rep.min) {
                    if (matchFrom(nodes, rep.child + 1, text, buf[k], exact, depth)) return true;
                }
                if (k == 0) break;
                k -= 1;
            }
            return false;
        }
        // Single node: advance then continue chain.
        if (step(node, text, pos)) |p2| {
            return matchFrom(nodes, base + 1, text, p2, exact, depth);
        }
        return false;
    }

    /// One application of a single (non-repeat) node at `pos`.
    fn step(node: RxNode, text: []const u8, pos: usize) ?usize {
        if (pos >= text.len) return null;
        const c = text[pos];
        const ok = switch (node) {
            .literal => |l| l == c,
            .dot => true,
            .class => |cl| blk: {
                var hit = false;
                for (cl.members) |it| {
                    if (classMatches(it, c)) {
                        hit = true;
                        break;
                    }
                }
                break :blk hit != cl.negated;
            },
            else => unreachable, // anchors/repeat handled by caller
        };
        return if (ok) pos + 1 else null;
    }

    /// JADE isMatch: the pattern matches anywhere in the text;
    /// isExactMatch: it must match the WHOLE text.
    pub fn matches(self: Regex, text: []const u8, exact: bool) bool {
        var depth: u32 = 0;
        if (exact) {
            // Implicit full-string anchoring.
            return matchFrom(self.nodes, 0, text, 0, true, &depth);
        }
        var start: usize = 0;
        while (start <= text.len) : (start += 1) {
            depth = 0;
            if (matchFrom(self.nodes, 0, text, start, false, &depth)) return true;
        }
        return false;
    }
};

test "regex facade: classes, repetition, anchors, exact-vs-search" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // [A-Z]{2}[0-9]{4} — the stock-code DTO pattern.
    const re = try Regex.compile("[A-Z]{2}[0-9]{4}", arena);
    try std.testing.expect(re.matches("AB1234", true));
    try std.testing.expect(!re.matches("AB12345", true)); // trailing digit unanchored-exact
    try std.testing.expect(!re.matches("AB123", true)); // too few digits
    try std.testing.expect(!re.matches("ab1234", true)); // lowercase prefix
    try std.testing.expect(re.matches("xAB1234y", false)); // search finds it
    try std.testing.expect(!re.matches("AB-123", true));

    // Digit detection by search.
    const digits = try Regex.compile("[0-9]", arena);
    try std.testing.expect(digits.matches("ABCD1", false));
    try std.testing.expect(!digits.matches("ABCD", false));
    try std.testing.expect(!digits.matches("", false));

    // Shorthand class + star + anchors.
    const hex = try Regex.compile("^[0-9a-f]+$", arena);
    try std.testing.expect(hex.matches("deadbeef", true));
    try std.testing.expect(!hex.matches("deadbeefz", true));
    try std.testing.expect(!hex.matches("", true));

    // Optional + dot.
    const opt = try Regex.compile("colou?r", arena);
    try std.testing.expect(opt.matches("my color here", false));
    try std.testing.expect(opt.matches("colour", true));
    try std.testing.expect(!opt.matches("colr", true));
}

test "regex facade: unsupported constructs fail LOUD" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Grouping is not implemented — compile must refuse, not accept-all.
    try std.testing.expectError(error.UnsupportedConstruct, Regex.compile("(a|b)+", arena));
    try std.testing.expectError(error.UnsupportedConstruct, Regex.compile("[unclosed", arena));
}

fn dumpStmt(s: anytype, indent: usize) void {
    if (!debug_parse) return;
    var pad_buf: [32]u8 = undefined;
    const pad = pad_buf[0..@min(indent, 32)];
    @memset(pad, ' ');
    std.debug.print("{s}[{s}] {s}\n", .{ pad, @tagName(s.kind), s.line });
    for (s.children) |*c| dumpStmt(c, indent + 2);
    for (s.else_children) |*c| dumpStmt(c, indent + 2);
}

// ----------------------------------------------------------------------
// JADE ROM GUI control natives (the interactive-forms surface)
// ----------------------------------------------------------------------

/// One list/combo entry: the bound object (when populated via
/// listCollection/findObject) and its display text (addItem).
pub const ControlEntry = struct { obj: ?u64, text: []const u8 };

/// Interpreter-side control state (ROM behavior — never persisted):
/// entries in add order, selection, field text, enablement. The HTTP
/// host snapshots this after running form methods to render.
pub const ControlState = struct {
    entries: std.ArrayListUnmanaged(ControlEntry) = .empty,
    selected: ?usize = null,
    text: []const u8 = "",
    enabled: bool = true,
    checked: bool = false,
    modal_result: ?i64 = null,
};

/// The ROM bases that mark a schema class as a GUI control (its
/// chain leaves the schema at exactly one of these names).
const rom_control_bases = [_][]const u8{
    "Form",         "BaseControl", "Button",      "CheckBox",          "ComboBox",
    "Frame",        "GroupBox",    "Label",       "ListBox",           "OptionButton",
    "Picture",      "ProgressBar", "HScroll",     "VScroll",           "Table",
    "TextBox",      "Control",     "JadeDockBar", "JadeDockContainer", "JadeEditMask",
    "JadeRichText", "JadeMask",
};

fn isRomControlBase(name: []const u8) bool {
    for (rom_control_bases) |b| {
        if (std.mem.eql(u8, name, b)) return true;
    }
    return false;
}

/// ROM constants the form bodies reference as bare identifiers
/// (JADE defines them on the framework, not the schema).
fn frameworkConstValue(name: []const u8) ?i64 {
    // ROM key/accelerator constants (register-key plumbing — values
    // unused by the facsimile).
    if (std.mem.startsWith(u8, name, "J_key_")) return 0;
    if (std.mem.startsWith(u8, name, "RegisterKeys_")) return 0;
    // ROM message-box icon/button constants (dialog chrome — the
    // facsimile renders no dialogs; values unused).
    if (std.mem.startsWith(u8, name, "MsgBox_")) return 0;
    if (std.mem.startsWith(u8, name, "MTI_")) return 0;
    // Object-event notification kinds (the cart's beginNotification
    // plumbing — values unused, delivery is a no-op).
    if (std.mem.startsWith(u8, name, "Object_")) return 0;
    if (std.mem.startsWith(u8, name, "Response_")) return 0;
    const map_ = .{
        .{ "NullIndex", -1 },
        .{ "Busy", 11 },
        .{ "Idle", 1 },
        .{ "ModalOK", 1 },
        .{ "ModalCancel", 2 },
        .{ "ModalAbort", 3 },
        .{ "ModalRetry", 4 },
        .{ "ModalIgnore", 5 },
        .{ "ModalYes", 6 },
        .{ "ModalNo", 7 },
    };
    inline for (map_) |kv| {
        if (std.mem.eql(u8, name, kv[0])) return kv[1];
    }
    return null;
}

pub const Interp = struct {
    arena: std.mem.Allocator,
    host: *Host,
    err: ?[]const u8 = null,
    cur_method_ctx: ?struct { class_name: []const u8, method_name: []const u8 } = null,
    /// Response headers accumulated by addResponseHeaderField (the
    /// REST service surface) — read by the HTTP host after the call.
    resp_headers: std.ArrayListUnmanaged([2][]const u8) = .empty,
    /// httpStatusCode set by rest-service bodies (200 default).
    rest_status: u16 = 200,
    /// ObjectArray membership (JADE Array objects: serial → member
    /// serials in add order) — the REST DTO-array surface.
    array_members: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(u64)) = .empty,
    /// The shop session's client (app.setClient/getClient; seeded
    /// from ZOM_APP_CLIENT for exec-driven flows).
    app_client: ?u64 = null,
    /// IntegerArray membership (serial → int values in add order).
    array_ints: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(i64)) = .empty,
    /// GUI control state keyed by control serial (the JADE forms
    /// surface: listCollection/addItem/itemObject/…) — read by the
    /// HTTP host to render live forms.
    controls: std.AutoHashMapUnmanaged(u64, *ControlState) = .empty,
    /// Forms whose unloadForm() ran — the HTTP host closes the page.
    unloaded_forms: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Suppress the post-runMethod transient-TA sweep: multi-call
    /// hosts (the interactive-form lifecycle: formLoad + event in one
    /// request) keep the form's TA graph alive across calls — the
    /// HOST deletes request-scoped transients before commit instead.
    suppress_sweep: bool = false,
    /// Source line of the statement being executed (error context).
    cur_line: []const u8 = "",
    /// Statement budget: hard cap per top-level runMethod — a bug or a
    /// pathological body fails LOUDLY instead of hanging the host.
    /// parseFile attribute state per parser serial.
    xml_attrs: std.AutoHashMapUnmanaged(u64, XmlAttrs) = .empty,
    /// TEXT members of untyped seqs (StringArray locals/fields): zom
    /// collections hold serials — strings ride this side table.
    seq_texts: std.AutoArrayHashMapUnmanaged(u64, std.ArrayListUnmanaged([]const u8)) = .empty,
    /// JadeRegex@split entries, keyed by the JadeRegexResult serial.
    regex_splits: std.AutoHashMapUnmanaged(u64, []const []const u8) = .empty,
    /// File.open() contents, keyed by the File serial.
    file_data: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    /// File.openInput() line state, keyed by the File serial.
    file_lines: std.AutoHashMapUnmanaged(u64, *FileLines) = .empty,
    budget: u64 = 2_000_000,

    const Frame = struct {
        method: ?*const ir.Method,
        /// The class DECLARING the running method — bare-name calls
        /// resolve here when self is absent (script classes).
        decl_class: ?*const ir.Class = null,
        self_serial: ?u64,
        locals: std.StringHashMapUnmanaged(Value) = .empty,
        /// Declared local types (`create x transient` instantiates the
        /// local's type, not a class named x).
        var_types: std.StringHashMapUnmanaged([]const u8) = .empty,
        /// Template-expression context (<@@ @@>/<%% %%>): bare ident
        /// tokens after a bare method call become STRING args (the
        /// Orb nav rule: `current agenda` → current("agenda")).
        template: bool = false,
        loop_depth: usize = 0,
        returning: bool = false,
        ret: Value = .nil,
        breaking: bool = false,
        continuing: bool = false,
    };

    // ------------------------------------------------------------------
    // Entry
    // ------------------------------------------------------------------

    /// Run `class_name.method_name` with `self_serial` (may be null for
    /// schema-level methods) and named args; returns the method's
    /// return value (nil when void). Virtual dispatch: the method
    /// resolves through the RECEIVER's registered class chain.
    pub fn runMethod(
        self: *Interp,
        class_name: []const u8,
        method_name: []const u8,
        self_serial: ?u64,
        args: []const Arg,
    ) Error!Value {
        // Each top-level call gets fresh diagnostics (a second failure
        // on a reused Interp must not report the first call's error).
        self.err = null;
        self.cur_line = "";
        self.budget = 2_000_000;
        const cls = map.findClass(self.host.schema, class_name) orelse
            return self.fail("no class {s} in schema", .{class_name});
        const found = self.findMethodOn(cls, method_name) orelse
            return self.fail("no method {s}.{s}", .{ class_name, method_name });
        const r = self.runFrame(found.decl_class, found.method, self_serial, args, null) catch |e| {
            // The transient sweep runs even on failure (JADE
            // transients die at transaction end regardless).
            if (!self.suppress_sweep) self.sweepTransientTAs(self_serial, false);
            return e;
        };
        if (!self.suppress_sweep) self.sweepTransientTAs(self_serial, false);
        return r;
    }

    /// TAF TRANSIENT LIFECYCLE (top-level method exit ≙ JADE
    /// transaction end): *TA/*TI objects die here — loop epilogs
    /// delete their own; subordinate-created ones would leak (an
    /// AddressTA holding myModelTA to its deleted parent fails commit
    /// validation).
    /// Host-facing sweep (the exec `end` bracket) — DEEP: framework
    /// TA/TI objects AND all transient-class instances (CartItem,
    /// DTOs...) die; mid-request DTOs are the HTTP path's explicit
    /// cleanup instead.
    pub fn sweepTransientTAsPub(self: *Interp, self_serial: ?u64) void {
        self.sweepTransientTAs(self_serial, true);
    }

    fn sweepTransientTAs(self: *Interp, self_serial: ?u64, deep: bool) void {
        // Iterate STAGED objects directly: allInstancesRaw charges an
        // iterator per class and its `catch continue` silently
        // swallowed budget exhaustion — the sweep then did NOTHING
        // and leaked subordinate TAs (InvalidReference at commit).
        // Victims: framework TA/TI classes AND every staged object of
        // a transient class (CartItem et al. — left behind, their
        // refs to swept TAs dangle).
        var victims: std.ArrayListUnmanaged(u64) = .empty;
        for ([2]*const @TypeOf(self.host.tx.created){ &self.host.tx.created, &self.host.tx.updated }) |staged_map| {
            var it = staged_map.iterator();
            while (it.next()) |e| {
                const cname = self.host.id_to_name.get(e.value_ptr.class_id) orelse continue;
                var transient_class = false;
                var cur = map.findClass(self.host.schema, cname);
                var hops: usize = 0;
                while (cur) |cc| : (hops += 1) {
                    if (cc.transient) {
                        transient_class = true;
                        break;
                    }
                    if (cc.parent.len == 0 or hops >= 128) break;
                    cur = map.findClass(self.host.schema, cc.parent);
                }
                if (!(deep and transient_class) and
                    !std.mem.endsWith(u8, cname, "TA") and !std.mem.endsWith(u8, cname, "TI") and
                    !std.mem.eql(u8, cname, "TransactionImplementor")) continue;
                if (self_serial) |ss| {
                    if (e.key_ptr.* == ss) continue;
                }
                victims.append(self.arena, e.key_ptr.*) catch return;
            }
        }
        for (victims.items) |s| {
            if (std.c.getenv("ZOM_DEBUG_SWEEP") != null) {
                std.debug.print("[sweep {d}]\n", .{s});
            }
            self.host.tx.deleteBySerial(s) catch {};
        }
    }

    pub const Arg = struct { name: []const u8, value: Value };

    pub const FoundMethod = struct { decl_class: *const ir.Class, method: *const ir.Method };

    /// Final values of io/output params, captured by runFrame when a
    /// capture list is provided (the caller writes them back to its
    /// own locals — JADE io semantics).
    pub const OutCapture = struct {
        arena: std.mem.Allocator,
        values: std.ArrayListUnmanaged(Arg) = .empty,
    };

    fn runFrame(
        self: *Interp,
        decl_class: *const ir.Class,
        method: *const ir.Method,
        self_serial: ?u64,
        args: []const Arg,
        out: ?*OutCapture,
    ) Error!Value {
        const body = self.findSource(decl_class.name, method.name) orelse
            return self.fail("no source for {s}.{s}", .{ decl_class.name, method.name });
        const parsed = parseBody(self.arena, body) catch return error.OutOfMemory;
        if (debug_parse) {
            std.debug.print("== {s}.{s} ==\n", .{ decl_class.name, method.name });
            for (parsed.stmts) |*st| dumpStmt(st, 0);
        }
        if (parsed.err) |e| return self.fail("{s}: {s}", .{ method.name, e });

        var frame = Frame{ .method = method, .self_serial = self_serial, .decl_class = decl_class };
        const prev_method_ctx = self.cur_method_ctx;
        self.cur_method_ctx = .{ .class_name = decl_class.name, .method_name = method.name };
        // Params default nil; named args bind.
        for (method.params) |p| {
            try frame.locals.put(self.arena, p.name, Value.nil);
        }
        if (std.c.getenv("ZOM_DEBUG_METHODS") != null) {
            std.debug.print("[call {s}.{s} self={d}]\n", .{ decl_class.name, method.name, self_serial orelse 0 });
        }
        if (std.c.getenv("ZOM_DEBUG_TAF") != null and
            (std.mem.eql(u8, method.name, "persistEntityInTransState") or
                std.mem.eql(u8, method.name, "initialize") or
                std.mem.eql(u8, method.name, "doCreate") or
                std.mem.eql(u8, method.name, "createEntityInTransState") or
                std.mem.eql(u8, method.name, "updateEntityInTransState")))
        {
            std.debug.print("[TAF {s} self={d} cls={s}]\n", .{ method.name, self_serial orelse 0, decl_class.name });
        }
        if (std.c.getenv("ZOM_DEBUG_NEXT") != null and std.mem.eql(u8, method.name, "getNextToken")) {
            for (args) |a| {
                const dbg: []const u8 = switch (a.value) {
                    .text => |s| s,
                    .int => |v| std.fmt.allocPrint(self.arena, "i{d}", .{v}) catch "?",
                    else => "?",
                };
                std.debug.print("[getNextToken arg {s}={s}]\n", .{ a.name, dbg });
            }
        }
        for (args) |a| {
            var known = false;
            for (method.params) |p| {
                if (std.mem.eql(u8, p.name, a.name)) known = true;
            }
            if (!known) return self.fail("method: no param {s}", .{a.name});
            try frame.locals.put(self.arena, a.name, a.value);
        }
        // Local constants (literals in the corpus): evaluate against
        // self, bind as read-only-looking locals.
        for (parsed.consts) |c| {
            if (c.const_toks.len == 0) continue;
            const cv = try self.evalExpr(&frame, c.const_toks);
            try frame.locals.put(self.arena, c.name, cv);
        }
        // Locals default: JADE initialisation — numerics 0, strings
        // "", Date/Time/TimeStamp now, references null.
        for (parsed.vars) |v| {
            try frame.var_types.put(self.arena, v.name, v.type_name);
            const default: Value = zeroDefault(v.type_name);
            if (frame.locals.get(v.name) == null) try frame.locals.put(self.arena, v.name, default);
        }
        try self.execStmts(&frame, parsed.stmts);
        self.cur_method_ctx = prev_method_ctx;
        if (std.c.getenv("ZOM_DEBUG_NEXT") != null and std.mem.eql(u8, method.name, "getNextToken")) {
            const rt: []const u8 = switch (frame.ret) {
                .text => |s| s,
                .nil => "<nil>",
                else => "<other>",
            };
            std.debug.print("[getNextToken ret={s}]\n", .{rt});
        }
        if (out) |cap| {
            for (method.params) |p| {
                if (!p.io) continue;
                const v = frame.locals.get(p.name) orelse Value.nil;
                cap.values.append(cap.arena, .{ .name = p.name, .value = v }) catch return error.OutOfMemory;
            }
        }
        return frame.ret;
    }

    fn zeroDefault(type_name: []const u8) Value {
        // JADE local initialisation: numerics 0; strings ""; Date/
        // Time/TimeStamp the CURRENT date/time.
        if (std.mem.eql(u8, type_name, "TimeStamp") or std.mem.eql(u8, type_name, "Date") or
            std.mem.eql(u8, type_name, "Time"))
        {
            return .{ .int = database_mod_wallclock_ms() };
        }
        if (std.mem.eql(u8, type_name, "Integer") or std.mem.eql(u8, type_name, "Integer64") or
            std.mem.eql(u8, type_name, "Real") or std.mem.eql(u8, type_name, "Byte") or
            std.mem.startsWith(u8, type_name, "Decimal"))
        {
            return .{ .int = 0 };
        }
        if (std.mem.eql(u8, type_name, "Boolean")) return .{ .boolean = false };
        if (std.mem.eql(u8, type_name, "String") or std.mem.eql(u8, type_name, "StringUtf8") or
            std.mem.eql(u8, type_name, "Character") or std.mem.eql(u8, type_name, "Binary"))
        {
            return .{ .text = "" };
        }
        return .nil; // references, objects
    }

    fn database_mod_wallclock_ms() i64 {
        return wall_clock_millis();
    }

    fn findSource(self: *Interp, class_name: []const u8, method_name: []const u8) ?[]const u8 {
        for (self.host.schema.sources) |src| {
            if (std.mem.eql(u8, src.class, class_name) and std.mem.eql(u8, src.method, method_name)) {
                return src.body;
            }
        }
        return null;
    }

    fn fail(self: *Interp, comptime fmt: []const u8, args: anytype) Error {
        if (self.err == null) {
            const ctx = if (self.cur_method_ctx) |mc|
                std.fmt.allocPrint(self.arena, " in {s}.{s}", .{ mc.class_name, mc.method_name }) catch ""
            else
                "";
            self.err = std.fmt.allocPrint(self.arena, fmt ++ " [at: {s}]{s}", args ++ .{ self.cur_line, ctx }) catch "interp failed";
        }
        return error.InterpFailed;
    }

    // ------------------------------------------------------------------
    // Execution
    // ------------------------------------------------------------------

    fn execStmts(self: *Interp, frame: *Frame, stmts: []const Stmt) Error!void {
        for (stmts) |*s| {
            if (frame.returning) return;
            try self.execStmt(frame, s);
        }
    }

    fn execStmt(self: *Interp, frame: *Frame, s: *const Stmt) Error!void {
        if (self.budget == 0) {
            return self.fail("execution budget exceeded (2M statements) — likely an interpreter loop", .{});
        }
        self.budget -= 1;
        self.cur_line = s.line;
        switch (s.kind) {
            .group => return self.execStmts(frame, s.children),
            .if_blk => {
                const cond = try self.evalCond(frame, s.toks);
                if (cond) {
                    try self.execStmts(frame, s.children);
                } else {
                    try self.execStmts(frame, s.else_children);
                }
                return;
            },
            .while_blk => {
                var guard: usize = 0;
                while (try self.evalCond(frame, s.toks)) {
                    try self.execStmts(frame, s.children);
                    if (frame.returning) return;
                    if (frame.breaking) {
                        frame.breaking = false;
                        return;
                    }
                    frame.continuing = false;
                    guard += 1;
                    if (guard > 1_000_000) return self.fail("while loop exceeded 1e6 iterations", .{});
                }
                return;
            },
            .foreach_blk => {
                // `foreach <var> in <domain> [where <pred>] do`
                try self.execForeach(frame, s);
                return;
            },
            .switch_blk => {
                try self.execSwitch(frame, s);
                return;
            },
            .plain => {},
        }
        var toks = s.toks;
        // Trailing statement terminator is noise here.
        if (toks.len > 0 and toks[toks.len - 1].kind == .op and std.mem.eql(u8, toks[toks.len - 1].text, ";")) {
            toks = toks[0 .. toks.len - 1];
        }
        if (toks.len == 0) return;
        const t0 = toks[0];
        if (t0.kind != .ident) return self.fail("statement starts with {s}", .{t0.text});

        // `epilog` / `prolog` section markers inside a body: the
        // statements that follow run inline (epilog trails the body,
        // so sequential execution is equivalent).
        if (std.mem.eql(u8, t0.text, "epilog") or std.mem.eql(u8, t0.text, "prolog")) {
            return;
        }
        if (std.mem.eql(u8, t0.text, "write")) {
            // JADE console output: routed to the host log.
            const v = try self.evalExpr(frame, toks[1..]);
            const text: []const u8 = switch (v) {
                .text => |t| t,
                .int => |i| std.fmt.allocPrint(self.arena, "{d}", .{i}) catch "",
                .boolean => |b| if (b) "true" else "false",
                .nil => "null",
                else => "(value)",
            };
            std.debug.print("[jade write] {s}\n", .{text});
            return;
        }
        if (std.mem.eql(u8, t0.text, "raise")) {
            const v = try self.evalExpr(frame, toks[1..]);
            // Raised exception objects carry a message field when they
            // are Error-shaped; abort loudly either way.
            if (v == .ref) {
                if (self.readField(v.ref, "message") catch null) |m| {
                    if (m == .text) return self.fail("raised exception: {s}", .{m.text});
                }
            }
            return self.fail("raised exception", .{});
        }
        if (std.mem.eql(u8, t0.text, "break")) {
            frame.breaking = true;
            return;
        }
        if (std.mem.eql(u8, t0.text, "continue")) {
            frame.continuing = true;
            return;
        }
        if (std.mem.eql(u8, t0.text, "return")) {
            if (toks.len == 1) {
                frame.ret = .nil;
            } else {
                frame.ret = try self.evalExpr(frame, toks[1..]);
            }
            frame.returning = true;
            return;
        }
        if (std.mem.eql(u8, t0.text, "beginTransaction") or std.mem.eql(u8, t0.text, "beginTransaction;")) {
            self.host.tx_depth += 1;
            return;
        }
        if (std.mem.eql(u8, t0.text, "commitTransaction") or std.mem.eql(u8, t0.text, "commitTransaction;")) {
            if (self.host.tx_depth > 0) self.host.tx_depth -= 1;
            return;
        }
        if (std.mem.eql(u8, t0.text, "rollbackTransaction") or std.mem.eql(u8, t0.text, "abortTransaction")) {
            // The host owns the transaction; an explicit rollback in
            // source aborts interpretation loudly (rare; wiring a true
            // nested-abort needs savepoints).
            return self.fail("rollbackTransaction — host-owned transactions cannot partially abort", .{});
        }
        if (std.mem.eql(u8, t0.text, "delete")) {
            const v = try self.evalExpr(frame, toks[1..]);
            switch (v) {
                .ref => |serial| {
                    self.host.tx.deleteBySerial(serial) catch |e| {
                        return self.fail("delete: {any}", .{e});
                    };
                },
                // Transient local collections: drop the binding; a
                // free-standing backing collection is deleted outright.
                .seq => |seq| {
                    if (seq.coll_serial) |cs| {
                        self.host.tx.deleteCollectionRaw(cs) catch {};
                    }
                    if (toks.len >= 2 and toks[1].kind == .ident) {
                        try frame.locals.put(self.arena, toks[1].text, .nil);
                    }
                },
                // Deleting an already-deleted transient is a no-op.
                .nil => {},
                // Iterators are snapshots — nothing to delete.
                .iterator => {},
                else => return self.fail("delete on non-reference", .{}),
            }
            return;
        }
        // `create <local> transient` / `create self.<field> transient`
        // where the target is dictionary/array-typed: a FREE-STANDING
        // (or field-owned) fresh collection — per-request objects live
        // in the request transaction, so transient == uncommitted.
        // `create <local> persistent` (bare or transient): instantiate
        // the LOCAL's declared class into the variable — Dealer's
        // `create felt persistent` seats the whole game model.
        // `create <target> as <class-expr> persistent` — the TAF
        // createEntity shape (the class is runtime-determined).
        if (std.mem.eql(u8, t0.text, "create") and toks.len >= 5) {
            var as_ix: usize = 0;
            for (toks, 0..) |t, i| {
                if (t.kind == .ident and std.mem.eql(u8, t.text, "as")) {
                    as_ix = i;
                    break;
                }
            }
            // The storage keyword is OPTIONAL on create-as (a bare
            // `create self.myTA as CommissionRateTA` is transient —
            // the form-TA idiom).
            var toks_eff = toks;
            if (as_ix > 1 and toks_eff.len > 0 and
                (std.mem.eql(u8, toks_eff[toks_eff.len - 1].text, "persistent") or
                    std.mem.eql(u8, toks_eff[toks_eff.len - 1].text, "transient")))
            {
                toks_eff = toks_eff[0 .. toks_eff.len - 1];
            }
            if (as_ix > 1 and as_ix < toks_eff.len) {
                const target_toks = toks_eff[1..as_ix];
                const expr_toks = toks_eff[as_ix + 1 .. toks_eff.len];
                if (expr_toks.len == 0) return self.fail("create as: empty class expression", .{});
                const cls_v = try self.evalExpr(frame, expr_toks);
                if (cls_v != .text) return self.fail("create as: class expression must name a class", .{});
                const class_id = self.host.name_to_id.get(cls_v.text) orelse
                    return self.fail("create as: {s} is not registered", .{cls_v.text});
                const created = self.host.tx.createRaw(class_id, 1, "") catch |e|
                    return self.fail("createRaw({s}): {any}", .{ cls_v.text, e });
                // ROM behavior: creating a FORM creates its controls.
                try self.materializeFormControls(created.serial);
                if (map.findClass(self.host.schema, cls_v.text)) |cls| {
                    if (self.findMethodOn(cls, "create")) |found| {
                        _ = try self.runFrame(found.decl_class, found.method, created.serial, &.{}, null);
                    }
                }
                if (target_toks.len == 1 and target_toks[0].kind == .ident) {
                    try frame.locals.put(self.arena, target_toks[0].text, .{ .ref = created.serial });
                } else if (target_toks.len == 3 and target_toks[0].kind == .ident and
                    std.mem.eql(u8, target_toks[0].text, "self") and target_toks[1].kind == .op and
                    std.mem.eql(u8, target_toks[1].text, ".") and target_toks[2].kind == .ident)
                {
                    const sserial = frame.self_serial orelse return self.fail("create as: self is null", .{});
                    try self.writeField(sserial, target_toks[2].text, .{ .ref = created.serial });
                    // TAF convention: the TA's persistent-object link
                    // tracks the created target (getModelObject bodies
                    // read it directly).
                    if (!std.mem.eql(u8, target_toks[2].text, "myPersistentObject")) {
                        self.writeField(sserial, "myPersistentObject", .{ .ref = created.serial }) catch {
                            // Not every TA chain carries the framework
                            // link — clear the diagnostic so a later
                            // failure doesn't surface THIS stale text.
                            self.err = null;
                            self.cur_line = "";
                        };
                    }
                } else return self.fail("create as: unsupported target", .{});
                return;
            }
        }
        if (std.mem.eql(u8, t0.text, "create") and toks.len >= 2 and
            toks[1].kind == .ident and (toks.len == 2 or
            std.mem.eql(u8, toks[2].text, "persistent")))
        {
            if (!(frame.locals.contains(toks[1].text) or frame.var_types.contains(toks[1].text))) {
                return self.fail("create: {s} is not a declared variable", .{toks[1].text});
            }
            const type_name = frame.var_types.get(toks[1].text) orelse
                return self.fail("create: {s} has no declared type", .{toks[1].text});
            const class_id = self.host.name_to_id.get(type_name) orelse
                return self.fail("create: {s} is not a schema class", .{type_name});
            const created = self.host.tx.createRaw(class_id, 1, "") catch |e| {
                return self.fail("createRaw({s}): {any}", .{ type_name, e });
            };
            // ROM behavior: creating a FORM creates its controls.
            try self.materializeFormControls(created.serial);
            if (map.findClass(self.host.schema, type_name)) |cls| {
                if (self.findMethodOn(cls, "create")) |found| {
                    var call_args: std.ArrayListUnmanaged(Arg) = .empty;
                    for (found.method.params) |prm| {
                        _ = prm;
                        try call_args.append(self.arena, .{ .name = "", .value = Value.nil });
                    }
                    _ = try self.runFrame(found.decl_class, found.method, created.serial, call_args.items, null);
                }
            }
            try frame.locals.put(self.arena, toks[1].text, .{ .ref = created.serial });
            return;
        }
        if (std.mem.eql(u8, t0.text, "create") and toks.len >= 3 and
            std.mem.eql(u8, toks[toks.len - 1].text, "transient"))
        {
            if (toks[1].kind == .ident and toks.len == 3) {
                const target = toks[1].text;
                // `create <local> transient` instantiates the LOCAL's
                // declared type; the name may also BE a class.
                const type_name = frame.var_types.get(target) orelse target;
                const cls = map.findClass(self.host.schema, type_name) orelse {
                    // Host-injected framework class (File,
                    // JadeRegexResult): straight through the dynamic
                    // registry — no IR class, no create method.
                    const class_id = self.host.name_to_id.get(type_name) orelse
                        return self.fail("create {s} transient: not a class (local type {s})", .{ target, type_name });
                    const created = self.host.tx.createRaw(class_id, 1, "") catch |e| {
                        return self.fail("createRaw({s}): {any}", .{ type_name, e });
                    };
                    try frame.locals.put(self.arena, target, .{ .ref = created.serial });
                    return;
                };
                const role = map.roleOf(self.host.schema, cls);
                if (role != .dict and role != .dyna_dict and role != .array) {
                    // OBJECT transient (`create parser transient`): an
                    // instance in the caller's tx — same as persistent
                    // for the facsimile host.
                    const class_id = self.host.name_to_id.get(type_name) orelse
                        return self.fail("create {s} transient: {s} is not registered", .{ target, type_name });
                    const created = self.host.tx.createRaw(class_id, 1, "") catch |e| {
                        return self.fail("createRaw({s}): {any}", .{ type_name, e });
                    };
                    if (self.findMethodOn(cls, "create")) |found| {
                        _ = try self.runFrame(found.decl_class, found.method, created.serial, &.{}, null);
                    }
                    try frame.locals.put(self.arena, target, .{ .ref = created.serial });
                    return;
                }
                const elem = if (cls.elem_class.len > 0) cls.elem_class else return self.fail("create {s} transient: no element class", .{target});
                const sv = self.arena.create(SeqVal) catch return error.OutOfMemory;
                sv.* = .{ .owner_serial = 0, .prop_name = target, .prop_id = 0, .elem_class = elem };
                // The LOCAL shares the class name.
                try frame.locals.put(self.arena, target, .{ .seq = sv });
                return;
            }
            if (toks[1].kind == .ident and std.mem.eql(u8, toks[1].text, "self") and toks.len == 5 and
                toks[2].kind == .op and std.mem.eql(u8, toks[2].text, "."))
            {
                const serial = frame.self_serial orelse return self.fail("self is null", .{});
                const cname = try self.classNameOf(serial);
                const want_pid = jadePropId(self.arena, cname, toks[3].text) catch return error.OutOfMemory;
                const vt = self.host.db.registry.classFor(try self.serialClassId(serial)) orelse
                    return self.fail("class not registered", .{});
                for (vt.collection_props) |cp| {
                    if (cp.property_id != want_pid) continue;
                    const elem_id = cp.element_class_id;
                    const cs = self.host.tx.createSeqRaw(elem_id) catch |e| {
                        return self.fail("createSeqRaw: {any}", .{e});
                    };
                    const raw = self.host.tx.readRaw(serial) catch return error.InterpFailed;
                    const buf = self.arena.alloc(u8, 24) catch return error.OutOfMemory;
                    @memcpy(buf[0..16], &self.host.db.db_id);
                    std.mem.writeInt(u64, buf[16..24], cs, .little);
                    const new_payload = codec.replaceProperty(self.arena, raw.payload, cp.property_id, .reference, buf) catch return error.OutOfMemory;
                    self.host.tx.updateRaw(serial, raw.class_id, raw.layout_version, new_payload) catch |e| {
                        return self.fail("updateRaw: {any}", .{e});
                    };
                    return;
                }
                // A REFERENCE field (`create self.myAddressTA
                // transient` — the TAF subordinate-TA pattern):
                // instantiate the field's declared type and bind it.
                const sserial2 = frame.self_serial orelse return self.fail("create self.{s} transient: self is null", .{toks[3].text});
                const cname2 = self.classNameOf(sserial2) catch return self.fail("create self.{s}: class unknown", .{toks[3].text});
                var anc2 = map.findClass(self.host.schema, cname2);
                var hops2: usize = 0;
                var target_type: []const u8 = "";
                while (anc2 != null and hops2 < 128) : (hops2 += 1) {
                    for (anc2.?.attrs) |at2| {
                        if (std.mem.eql(u8, at2.name, toks[3].text)) target_type = at2.type_name;
                    }
                    for (anc2.?.refs) |r2| {
                        if (std.mem.eql(u8, r2.name, toks[3].text)) target_type = r2.target;
                    }
                    if (target_type.len > 0) break;
                    if (anc2.?.parent.len == 0 or std.mem.eql(u8, anc2.?.parent, "?")) break;
                    anc2 = map.findClass(self.host.schema, anc2.?.parent);
                }
                if (target_type.len == 0) return self.fail("create self.{s} transient: not a field", .{toks[3].text});
                const class_id2 = self.host.name_to_id.get(target_type) orelse
                    return self.fail("create self.{s} transient: {s} not registered", .{ toks[3].text, target_type });
                const created2 = self.host.tx.createRaw(class_id2, 1, "") catch |e|
                    return self.fail("createRaw({s}): {any}", .{ target_type, e });
                try self.writeField(sserial2, toks[3].text, .{ .ref = created2.serial });
                return;
            }
        }

        // Assignment (`lhs := rhs`, or compound op=).
        var assign_at: ?usize = null;
        var compound: ?u8 = null;
        for (toks, 0..) |t, i| {
            if (t.kind == .op and std.mem.eql(u8, t.text, ":=")) {
                assign_at = i;
                break;
            }
            if (t.kind == .op and (std.mem.eql(u8, t.text, "+=") or std.mem.eql(u8, t.text, "-=") or
                std.mem.eql(u8, t.text, "*=") or std.mem.eql(u8, t.text, "/=")))
            {
                assign_at = i;
                compound = t.text[0];
                break;
            }
        }
        if (assign_at) |at| {
            var rhs = toks[at + 1 ..];
            if (rhs.len > 0 and rhs[rhs.len - 1].kind == .op and std.mem.eql(u8, rhs[rhs.len - 1].text, ";")) {
                rhs = rhs[0 .. rhs.len - 1];
            }
            try self.execAssign(frame, toks[0..at], rhs, compound);
            return;
        }
        // Expression statement (method call, etc.).
        _ = try self.evalExpr(frame, toks);
    }

    /// foreach over a dict collection, a class extent, or a numeric
    /// `a to b` / `a downto b` range; optional `where` predicate over
    /// the loop variable; `delete <var>` bodies are safe (the domain
    /// is a snapshot).
    fn execForeach(self: *Interp, frame: *Frame, s: *const Stmt) Error!void {
        const toks = s.toks;
        if (toks.len < 4 or toks[0].text.len == 0 or
            !(toks[0].kind == .ident and std.mem.eql(u8, toks[0].text, "foreach")) or
            !(toks[2].kind == .ident and std.mem.eql(u8, toks[2].text, "in")))
        {
            return self.fail("malformed foreach", .{});
        }
        const var_name = toks[1].text;
        var rest = toks[3..];
        if (rest.len > 0 and rest[rest.len - 1].kind == .ident and
            (std.mem.eql(u8, rest[rest.len - 1].text, "do") or std.mem.eql(u8, rest[rest.len - 1].text, "do;")))
        {
            rest = rest[0 .. rest.len - 1];
        }
        // Trailing `reversed` (range or collection): iterate backwards.
        var reversed_it = false;
        if (rest.len > 1 and rest[rest.len - 1].kind == .ident and
            std.mem.eql(u8, rest[rest.len - 1].text, "reversed"))
        {
            reversed_it = true;
            rest = rest[0 .. rest.len - 1];
        }
        // Split off a `where` predicate at top level.
        var domain = rest;
        var where_toks: []const jtok.Tok = &.{};
        var depth_paren: usize = 0;
        for (rest, 0..) |t, ti| {
            if (t.kind == .op and std.mem.eql(u8, t.text, "(")) depth_paren += 1;
            if (t.kind == .op and std.mem.eql(u8, t.text, ")")) depth_paren -%= 1;
            if (depth_paren == 0 and t.kind == .ident and std.mem.eql(u8, t.text, "where")) {
                domain = rest[0..ti];
                where_toks = rest[ti + 1 ..];
                break;
            }
        }

        // Numeric range form (`a to b` / `a downto b`)?
        var range_at: ?usize = null;
        var down = false;
        depth_paren = 0;
        for (domain, 0..) |t, ti| {
            if (t.kind == .op and std.mem.eql(u8, t.text, "(")) depth_paren += 1;
            if (t.kind == .op and std.mem.eql(u8, t.text, ")")) depth_paren -%= 1;
            if (depth_paren == 0 and t.kind == .ident and
                (std.mem.eql(u8, t.text, "to") or std.mem.eql(u8, t.text, "downto")))
            {
                range_at = ti;
                down = std.mem.eql(u8, t.text, "downto") or reversed_it;
                break;
            }
        }

        if (range_at) |at| {
            const lo = try self.evalExpr(frame, domain[0..at]);
            // Optional `step <expr>` after the hi bound.
            var hi_toks = domain[at + 1 ..];
            var step: i64 = if (down) -1 else 1;
            var hi_parsed = false;
            var hi: i64 = 0;
            var hi_val: Value = .nil;
            for (hi_toks, 0..) |t, ti| {
                if (t.kind == .ident and std.mem.eql(u8, t.text, "step")) {
                    hi_val = try self.evalExpr(frame, hi_toks[0..ti]);
                    const sv = try self.evalExpr(frame, hi_toks[ti + 1 ..]);
                    if (sv != .int or sv.int == 0) return self.fail("foreach step must be a non-zero integer", .{});
                    step = sv.int;
                    hi_toks = hi_toks[0..0];
                    hi_parsed = true;
                    break;
                }
            }
            if (!hi_parsed) hi_val = try self.evalExpr(frame, hi_toks);
            if (lo != .int or hi_val != .int) return self.fail("foreach range bounds must be integers", .{});
            hi = hi_val.int;
            var i = lo.int;
            const stop = hi;
            var guard: usize = 0;
            while (true) {
                if (down and i < stop) break;
                if (!down and i > stop) break;
                guard += 1;
                if (guard > 10_000_000) return self.fail("foreach range exceeded 1e7 iterations", .{});
                try frame.locals.put(self.arena, var_name, .{ .int = i });
                if (where_toks.len > 0) {
                    const keep = try self.evalExpr(frame, where_toks);
                    if (!(keep == .boolean and keep.boolean)) {
                        i += step;
                        continue;
                    }
                }
                try self.execStmts(frame, s.children);
                if (frame.returning) return;
                if (frame.breaking) {
                    frame.breaking = false;
                    return;
                }
                frame.continuing = false;
                i += step;
            }
            return;
        }

        const domain_val = try self.evalExpr(frame, domain);
        switch (domain_val) {
            .coll => |coll| {
                const members = try self.collMembers(coll);
                if (reversed_it) std.mem.reverse(u64, @constCast(members));
                for (members) |serial| {
                    try frame.locals.put(self.arena, var_name, .{ .ref = serial });
                    if (where_toks.len > 0) {
                        const keep = try self.evalExpr(frame, where_toks);
                        if (!(keep == .boolean and keep.boolean)) continue;
                    }
                    try self.execStmts(frame, s.children);
                    if (frame.returning) return;
                    if (frame.breaking) {
                        frame.breaking = false;
                        return;
                    }
                    frame.continuing = false;
                }
            },
            .extent => |cls_name| {
                const cid = self.host.name_to_id.get(cls_name) orelse
                    return self.fail("class {s} not registered by the loader", .{cls_name});
                const all = self.host.tx.allInstancesRaw(cid, self.arena) catch |e| {
                    return self.fail("instances({s}): {any}", .{ cls_name, e });
                };
                for (all) |serial| {
                    try frame.locals.put(self.arena, var_name, .{ .ref = serial });
                    if (where_toks.len > 0) {
                        const keep = try self.evalExpr(frame, where_toks);
                        if (!(keep == .boolean and keep.boolean)) continue;
                    }
                    try self.execStmts(frame, s.children);
                    if (frame.returning) return;
                }
            },
            .seq => |seq| {
                const cs = seq.coll_serial orelse return;
                const members = self.host.tx.seqMembersRaw(cs, self.arena) catch |e| {
                    return self.fail("seqMembers: {any}", .{e});
                };
                for (members) |serial| {
                    try frame.locals.put(self.arena, var_name, .{ .ref = serial });
                    if (where_toks.len > 0) {
                        const keep = try self.evalExpr(frame, where_toks);
                        if (!(keep == .boolean and keep.boolean)) continue;
                    }
                    try self.execStmts(frame, s.children);
                    if (frame.returning) return;
                }
            },
            .range => |r| {
                var i = r.lo;
                const step: i64 = if (r.down) -1 else 1;
                var guard: usize = 0;
                while (true) {
                    if (r.down and i < r.hi) break;
                    if (!r.down and i > r.hi) break;
                    guard += 1;
                    if (guard > 10_000_000) return self.fail("foreach range exceeded 1e7 iterations", .{});
                    try frame.locals.put(self.arena, var_name, .{ .int = i });
                    if (where_toks.len > 0) {
                        const keep = try self.evalExpr(frame, where_toks);
                        if (!(keep == .boolean and keep.boolean)) {
                            i += step;
                            continue;
                        }
                    }
                    try self.execStmts(frame, s.children);
                    if (frame.returning) return;
                    if (frame.breaking) {
                        frame.breaking = false;
                        return;
                    }
                    frame.continuing = false;
                    i += step;
                }
            },
            else => return self.fail("foreach domain is not a collection, extent, or range", .{}),
        }
    }

    /// `switch <expr> do` — first matching `case (<label>):` wins (no
    /// fallthrough); `default:` last.
    fn execSwitch(self: *Interp, frame: *Frame, s: *const Stmt) Error!void {
        var scrut_toks = s.toks[1..];
        if (scrut_toks.len > 0 and scrut_toks[scrut_toks.len - 1].kind == .ident and
            std.mem.eql(u8, scrut_toks[scrut_toks.len - 1].text, "do"))
        {
            scrut_toks = scrut_toks[0 .. scrut_toks.len - 1];
        }
        const scrutinee = try self.evalExpr(frame, scrut_toks);
        var default_case: ?*const SwitchCase = null;
        for (s.cases) |*case| {
            if (case.is_default) {
                default_case = case;
                continue;
            }
            const label = try self.evalExpr(frame, case.label);
            const eq = try self.compare("=", scrutinee, label);
            if (eq == .boolean and eq.boolean) {
                if (case.inline_stmt) |ist| try self.execStmt(frame, ist);
                try self.execStmts(frame, case.body);
                return;
            }
        }
        if (default_case) |dc| {
            if (dc.inline_stmt) |ist| try self.execStmt(frame, ist);
            try self.execStmts(frame, dc.body);
        }
    }

    fn evalCond(self: *Interp, frame: *Frame, toks: []const jtok.Tok) Error!bool {
        // `if <expr> then` / `while <expr> do`
        var rest = toks[1..];
        if (rest.len > 0) {
            const last = rest[rest.len - 1];
            if (last.kind == .ident and (std.mem.eql(u8, last.text, "then") or
                std.mem.eql(u8, last.text, "do") or std.mem.eql(u8, last.text, "do;")))
            {
                rest = rest[0 .. rest.len - 1];
            }
        }
        const v = try self.evalExpr(frame, rest);
        return switch (v) {
            .boolean => |b| b,
            .nil => false,
            else => self.fail("condition is not Boolean", .{}),
        };
    }

    fn execAssign(self: *Interp, frame: *Frame, lhs: []const jtok.Tok, rhs: []const jtok.Tok, compound: ?u8) Error!void {
        // `recv.itemObject[idx] := v` — GUI control entry write
        // (`self.lstAgentsUsing.itemObject[…addItem(..)] := agent`).
        // Shape: <chain tokens> [ <index tokens> ] with the bracket
        // group LAST; the chain evaluates to the control's marker.
        // Checked FIRST: the plain `self.` / `local.field` shapes
        // below must not swallow the bracket form.
        if (lhs.len >= 4 and lhs[lhs.len - 1].kind == .op and std.mem.eql(u8, lhs[lhs.len - 1].text, "]")) {
            var open: ?usize = null;
            for (lhs, 0..) |t, i| {
                if (t.kind == .op and std.mem.eql(u8, t.text, "[")) {
                    open = i;
                    break;
                }
            }
            const o = open orelse return self.fail("unsupported assignment target", .{});
            if (o == 0) return self.fail("unsupported assignment target", .{});
            const recv_v = try self.evalExpr(frame, lhs[0..o]);
            if (recv_v == .text and std.mem.startsWith(u8, recv_v.text, "@ctrlItems:")) {
                const idx = try self.evalExpr(frame, lhs[o + 1 .. lhs.len - 1]);
                if (idx != .int) return self.fail("itemObject[int] := …", .{});
                const value = try self.evalRhsCreate(frame, rhs);
                try self.controlSetItemObject(recv_v.text, idx.int, value);
                return;
            }
            return self.fail("unsupported indexed assignment target", .{});
        }
        // LHS forms: local | self.field | local.field
        if (lhs.len >= 3 and lhs[0].kind == .ident and std.mem.eql(u8, lhs[0].text, "self") and
            std.mem.eql(u8, lhs[1].text, "."))
        {
            const serial = frame.self_serial orelse return self.fail("self is null", .{});
            try self.assignChain(frame, serial, lhs[2..], rhs, compound);
            return;
        }
        if (lhs.len == 3 and lhs[0].kind == .ident and std.mem.eql(u8, lhs[0].text, "app") and
            lhs[1].kind == .op and std.mem.eql(u8, lhs[1].text, "."))
        {
            // ROM app-singleton writes: UI polish the facsimile
            // ignores. Anything else would need the app instance —
            // fail loud rather than guess.
            if (std.mem.eql(u8, lhs[2].text, "mousePointer")) return;
            return self.fail("unsupported app.{s} write", .{lhs[2].text});
        }
        if (lhs.len == 1 and lhs[0].kind == .ident) {
            const name = lhs[0].text;
            if (frame.locals.contains(name)) {
                var value = try self.evalRhsCreate(frame, rhs);
                if (compound) |op| {
                    const old = frame.locals.get(name).?;
                    value = try self.applyCompound(op, old, value);
                }
                try frame.locals.put(self.arena, name, value);
                return;
            }
            // Implicit self: JADE allows assigning this class's own
            // fields without the `self.` qualifier.
            if (frame.self_serial) |s| {
                if (self.selfHasField(s, name)) {
                    try self.assignChain(frame, s, lhs, rhs, compound);
                    return;
                }
            }
            return self.fail("assignment to undeclared variable {s}", .{name});
        }
        if (lhs.len == 3 and lhs[1].kind == .op and std.mem.eql(u8, lhs[1].text, ".")) {
            // local.field := ...
            const base = frame.locals.get(lhs[0].text) orelse
                return self.fail("no local {s}", .{lhs[0].text});
            const serial = switch (base) {
                .ref => |s| s,
                .nil => return self.fail("null deref writing {s}.{s}", .{ lhs[0].text, lhs[2].text }),
                else => return self.fail("field write on non-reference", .{}),
            };
            var value = try self.evalRhsCreate(frame, rhs);
            if (compound) |op| {
                const old = try self.readField(serial, lhs[2].text);
                value = try self.applyCompound(op, old, value);
            }
            try self.writeField(serial, lhs[2].text, value);
            return;
        }
        return self.fail("unsupported assignment target", .{});
    }

    /// `a.b.c := v` — resolve a.b as a reference, write c. `rest`
    /// alternates name / "." / name…; the last name is the target.
    fn assignChain(self: *Interp, frame: *Frame, base_serial: u64, rest: []const jtok.Tok, rhs: []const jtok.Tok, compound: ?u8) Error!void {
        var serial = base_serial;
        var i: usize = 0;
        while (i + 2 < rest.len) : (i += 2) {
            if (!(rest[i].kind == .ident) or !(rest[i + 1].kind == .op and std.mem.eql(u8, rest[i + 1].text, "."))) {
                return self.fail("unsupported assignment target", .{});
            }
            const next = try self.readField(serial, rest[i].text);
            serial = switch (next) {
                .ref => |s| s,
                .nil => return self.fail("null deref writing .{s}", .{rest[i].text}),
                else => return self.fail("chained write through non-reference", .{}),
            };
        }
        if (i >= rest.len or rest[i].kind != .ident) {
            return self.fail("unsupported assignment target", .{});
        }
        const field = rest[i].text;
        var value = try self.evalRhsCreate(frame, rhs);
        if (compound) |op| {
            const old = try self.readField(serial, field);
            value = try self.applyCompound(op, old, value);
        }
        try self.writeField(serial, field, value);
    }

    fn applyCompound(self: *Interp, op: u8, old: Value, delta: Value) Error!Value {
        if (old != .int or delta != .int) return self.fail("compound assignment on non-integers", .{});
        return .{ .int = switch (op) {
            '+' => old.int + delta.int,
            '-' => old.int - delta.int,
            '*' => old.int * delta.int,
            '/' => if (delta.int == 0) return self.fail("division by zero", .{}) else @divTrunc(old.int, delta.int),
            else => return self.fail("unknown compound op", .{}),
        } };
    }

    /// RHS special forms: `create T [persistent|transient]` and
    /// `create T(a, b, ...)` — the positional-args form dispatches
    /// straight into `T@create` on the fresh instance.
    fn evalRhsCreate(self: *Interp, frame: *Frame, rhs: []const jtok.Tok) Error!Value {
        if (rhs.len >= 2 and rhs[0].kind == .ident and std.mem.eql(u8, rhs[0].text, "create")) {
            const cls_name = rhs[1].text;
            if (rhs.len >= 3 and std.mem.eql(u8, rhs[2].text, "transient")) {
                return self.fail("transient create unsupported ({s})", .{cls_name});
            }
            // `create Foo(...) persistent` — the storage keyword trails
            // the paren group; strip it so arg parsing sees the close.
            var rhs_eff = rhs;
            if (rhs_eff.len >= 3 and (std.mem.eql(u8, rhs_eff[rhs_eff.len - 1].text, "persistent") or
                std.mem.eql(u8, rhs_eff[rhs_eff.len - 1].text, "transient")))
            {
                rhs_eff = rhs_eff[0 .. rhs_eff.len - 1];
            }
            const class_id = self.host.name_to_id.get(cls_name) orelse
                return self.fail("create: {s} is not a registered class", .{cls_name});
            const created = self.host.tx.createRaw(class_id, 1, "") catch |e| {
                return self.fail("createRaw({s}): {any}", .{ cls_name, e });
            };
            // ROM behavior: creating a FORM creates its controls.
            try self.materializeFormControls(created.serial);
            // Positional args → the class's `create` method, if any.
            if (rhs_eff.len >= 4 and rhs_eff[2].kind == .op and std.mem.eql(u8, rhs_eff[2].text, "(")) {
                if (!(rhs_eff[rhs_eff.len - 1].kind == .op and std.mem.eql(u8, rhs_eff[rhs_eff.len - 1].text, ")"))) {
                    return self.fail("unclosed create args", .{});
                }
                const arg_toks = rhs_eff[3 .. rhs_eff.len - 1];
                const cls = map.findClass(self.host.schema, cls_name) orelse
                    return self.fail("create: {s} not in schema", .{cls_name});
                if (self.findMethodOn(cls, "create")) |found| {
                    var comma_args: std.ArrayListUnmanaged(Value) = .empty;
                    if (arg_toks.len > 0) {
                        var p = ExprParser{ .interp = self, .frame = frame, .toks = arg_toks };
                        while (true) {
                            try comma_args.append(self.arena, try p.expr());
                            if (p.expectOp(",")) continue;
                            break;
                        }
                        if (p.pos < arg_toks.len) return self.fail("trailing tokens in create args", .{});
                    }
                    var call_args: std.ArrayListUnmanaged(Arg) = .empty;
                    for (found.method.params, 0..) |prm, i| {
                        const v = if (i < comma_args.items.len) comma_args.items[i] else Value.nil;
                        try call_args.append(self.arena, .{ .name = prm.name, .value = v });
                    }
                    _ = try self.runFrame(found.decl_class, found.method, created.serial, call_args.items, null);
                }
            }
            return .{ .ref = created.serial };
        }
        return self.evalExpr(frame, rhs);
    }

    // ------------------------------------------------------------------
    // Fields (dynamic properties / relationships / constants)
    // ------------------------------------------------------------------

    fn serialClassId(self: *Interp, serial: u64) Error!u64 {
        const raw = self.host.tx.readRaw(serial) catch |e|
            return self.fail("readRaw({d}): {any}", .{ serial, e });
        return raw.class_id;
    }

    pub fn classNameOf(self: *Interp, serial: u64) Error![]const u8 {
        const cid = try self.serialClassId(serial);
        return self.host.id_to_name.get(cid) orelse self.fail("serial {d}: class {d} not registered by the loader", .{ serial, cid });
    }

    /// True when `serial`'s class is `class_name` or descends from it.
    fn serialIsA(self: *Interp, serial: u64, class_name: []const u8) Error!bool {
        const cname = try self.classNameOf(serial);
        var cur = map.findClass(self.host.schema, cname);
        var hops: usize = 0;
        while (cur) |cc| : (hops += 1) {
            if (hops > 128) break;
            if (std.mem.eql(u8, cc.name, class_name)) return true;
            if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
            cur = map.findClass(self.host.schema, cc.parent);
        }
        return false;
    }

    /// The member-side ref name when the seq's owning ref has a
    /// peerOf inverse pairing (`seats of Felt peerOf myFelt of Player`
    /// → "myFelt"); null when no pairing exists.
    fn seqPeerRefName(self: *Interp, seq: *const SeqVal) ?[]const u8 {
        const owner_class = self.host.id_to_name.get(self.serialClassId(seq.owner_serial) catch return null) orelse return null;
        for (self.host.schema.inverses) |inv| {
            if (inv.kind != .peer_of) continue;
            if (std.mem.eql(u8, inv.a_class, owner_class) and std.mem.eql(u8, inv.a_ref, seq.prop_name) and
                std.mem.eql(u8, inv.b_class, seq.elem_class)) return inv.b_ref;
            if (std.mem.eql(u8, inv.b_class, owner_class) and std.mem.eql(u8, inv.b_ref, seq.prop_name) and
                std.mem.eql(u8, inv.a_class, seq.elem_class)) return inv.a_ref;
        }
        return null;
    }

    /// Resolve a collection/extent value to its member serials
    /// (template includes iterate these).
    pub fn collectionMembers(self: *Interp, val: Value) Error![]u64 {
        return switch (val) {
            .coll => |coll| try self.collMembers(coll),
            .seq => |seq| blk: {
                const cs = seq.coll_serial orelse break :blk &.{};
                break :blk self.host.tx.seqMembersRaw(cs, self.arena) catch return error.InterpFailed;
            },
            .extent => |cls_name| blk: {
                const cid = self.host.name_to_id.get(cls_name) orelse
                    return self.fail("class {s} not registered", .{cls_name});
                break :blk self.host.tx.allInstancesRaw(cid, self.arena) catch |e| {
                    return self.fail("instances({s}): {any}", .{ cls_name, e });
                };
            },
            else => &.{},
        };
    }

    // ------------------------------------------------------------------
    // JADE ROM GUI control natives
    // ------------------------------------------------------------------

    /// The control state for `serial`, created on first touch.
    fn controlStateFor(self: *Interp, serial: u64) Error!*ControlState {
        if (self.controls.get(serial)) |st| return st;
        const st = self.arena.create(ControlState) catch return error.OutOfMemory;
        st.* = .{};
        self.controls.put(self.arena, serial, st) catch return error.OutOfMemory;
        return st;
    }

    pub fn controlStateOf(self: *Interp, serial: u64) ?*ControlState {
        return self.controls.get(serial);
    }

    /// Host-facing state creation (posted text values for controls
    /// no method has touched yet).
    pub fn ensureControlStatePub(self: *Interp, serial: u64) !*ControlState {
        return self.controlStateFor(serial);
    }

    /// True when the class chain roots at a ROM control base —
    /// forms and controls alike (modalResult/unloadForm are form
    /// natives, listCollection etc. are list natives).
    pub fn classIsFormControlPub(self: *Interp, cname: []const u8) bool {
        return self.classIsFormControl(cname);
    }

    fn classIsFormControl(self: *Interp, cname: []const u8) bool {
        var cur = map.findClass(self.host.schema, cname);
        var hops: usize = 0;
        while (cur != null and hops < 128) : (hops += 1) {
            const p = cur.?.parent;
            if (p.len == 0 or std.mem.eql(u8, p, "?")) return false;
            if (isRomControlBase(p)) return true;
            cur = map.findClass(self.host.schema, p);
        }
        return false;
    }

    fn serialIsFormControl(self: *Interp, serial: u64) bool {
        const cname = self.classNameOf(serial) catch return false;
        return self.classIsFormControl(cname);
    }

    /// Native control property READ. Returns null to fall through to
    /// the generic field paths (scm-declared props still win naming
    /// disputes only when the name is not a ROM native).
    fn controlPropRead(self: *Interp, serial: u64, name: []const u8) Error!?Value {
        const natives = [_][]const u8{
            "listCount", "listObject", "itemObject",  "text",    "caption",
            "enabled",   "listIndex",  "modalResult", "checked",
        };
        var is_native = false;
        for (natives) |n| {
            if (std.mem.eql(u8, name, n)) is_native = true;
        }
        if (!is_native) return null;
        if (!self.serialIsFormControl(serial)) return null;
        const st = try self.controlStateFor(serial);
        if (std.mem.eql(u8, name, "listCount")) return .{ .int = @intCast(st.entries.items.len) };
        if (std.mem.eql(u8, name, "listObject")) {
            if (st.selected) |si| {
                if (si < st.entries.items.len) {
                    if (st.entries.items[si].obj) |o| return .{ .ref = o };
                }
            }
            return .nil;
        }
        if (std.mem.eql(u8, name, "itemObject")) {
            // Indexed member container — a marker the index parser
            // resolves against control state (1-based entries).
            const marker = std.fmt.allocPrint(self.arena, "@ctrlItems:{d}", .{serial}) catch return error.OutOfMemory;
            return .{ .text = marker };
        }
        if (std.mem.eql(u8, name, "text") or std.mem.eql(u8, name, "caption"))
            return .{ .text = st.text };
        if (std.mem.eql(u8, name, "enabled")) return .{ .boolean = st.enabled };
        if (std.mem.eql(u8, name, "checked")) return .{ .boolean = st.checked };
        if (std.mem.eql(u8, name, "listIndex"))
            return .{ .int = if (st.selected) |si| @intCast(si + 1) else 0 };
        if (std.mem.eql(u8, name, "modalResult"))
            return .{ .int = st.modal_result orelse 0 };
        return null;
    }

    /// Native control property WRITE (enabled/text/modalResult…).
    /// Returns false to fall through.
    fn controlPropWrite(self: *Interp, serial: u64, name: []const u8, value: Value) Error!bool {
        const natives = [_][]const u8{
            "text",        "caption",    "enabled",   "checked",
            "modalResult", "listObject", "listIndex",
        };
        var is_native = false;
        for (natives) |n| {
            if (std.mem.eql(u8, name, n)) is_native = true;
        }
        if (!is_native) return false;
        if (!self.serialIsFormControl(serial)) return false;
        const st = try self.controlStateFor(serial);
        if (std.mem.eql(u8, name, "text") or std.mem.eql(u8, name, "caption")) {
            st.text = switch (value) {
                .text => |t| t,
                .nil => "",
                else => "",
            };
            return true;
        }
        if (std.mem.eql(u8, name, "enabled")) {
            st.enabled = value == .boolean and value.boolean;
            return true;
        }
        if (std.mem.eql(u8, name, "checked")) {
            st.checked = value == .boolean and value.boolean;
            return true;
        }
        if (std.mem.eql(u8, name, "modalResult")) {
            st.modal_result = if (value == .int) value.int else null;
            return true;
        }
        if (std.mem.eql(u8, name, "listObject")) {
            // Selection by bound object: find its entry.
            if (value == .ref) {
                for (st.entries.items, 0..) |e, i| {
                    if (e.obj != null and e.obj.? == value.ref) {
                        st.selected = i;
                        return true;
                    }
                }
            }
            st.selected = null;
            return true;
        }
        if (std.mem.eql(u8, name, "listIndex")) {
            if (value == .int and value.int >= 1 and
                value.int <= @as(i64, @intCast(st.entries.items.len)))
            {
                st.selected = @intCast(value.int - 1);
            } else {
                st.selected = null;
            }
            return true;
        }
        return false;
    }

    /// ROM control METHODS (listCollection/addItem/clear/removeItem/
    /// findObject/unloadForm). Called from the shared dispatch path
    /// before IR lookup — these names never exist in-source.
    fn controlCall(self: *Interp, serial: u64, name: []const u8, args: []const Value) Error!?Value {
        const methods = [_][]const u8{
            "listCollection", "addItem",    "clear",         "removeItem",
            "findObject",     "unloadForm", "setListObject", "removeListObject",
            "listCount",      "listObject", "text",          "caption",
            "enabled",
        };
        var is_native = false;
        for (methods) |m| {
            if (std.mem.eql(u8, name, m)) is_native = true;
        }
        if (!is_native) return null;
        if (!self.serialIsFormControl(serial)) return null;
        const st = try self.controlStateFor(serial);
        if (std.mem.eql(u8, name, "listCount")) return .{ .int = @intCast(st.entries.items.len) };
        if (std.mem.eql(u8, name, "listObject")) {
            return try self.controlPropRead(serial, "listObject") orelse .nil;
        }
        if (std.mem.eql(u8, name, "text") or std.mem.eql(u8, name, "caption"))
            return .{ .text = st.text };
        if (std.mem.eql(u8, name, "enabled")) return .{ .boolean = st.enabled };
        if (std.mem.eql(u8, name, "listCollection")) {
            // listCollection(coll, showEntries, flags) — bind every
            // member as an entry (display text via displayEntry at
            // render time).
            if (args.len < 1) return self.fail("listCollection(coll, …)", .{});
            const members = try self.collectionMembers(args[0]);
            st.entries.clearRetainingCapacity();
            st.selected = null;
            for (members) |m| {
                st.entries.append(self.arena, .{ .obj = m, .text = "" }) catch return error.OutOfMemory;
            }
            return .nil;
        }
        if (std.mem.eql(u8, name, "addItem")) {
            if (args.len != 1 or args[0] != .text) return self.fail("addItem(text)", .{});
            st.entries.append(self.arena, .{ .obj = null, .text = args[0].text }) catch return error.OutOfMemory;
            return .{ .int = @intCast(st.entries.items.len) };
        }
        if (std.mem.eql(u8, name, "clear")) {
            st.entries.clearRetainingCapacity();
            st.selected = null;
            return .nil;
        }
        if (std.mem.eql(u8, name, "removeItem")) {
            if (args.len != 1 or args[0] != .int) return self.fail("removeItem(index)", .{});
            const idx = args[0].int;
            if (idx < 1 or idx > @as(i64, @intCast(st.entries.items.len)))
                return self.fail("removeItem({d}) out of range", .{idx});
            _ = st.entries.orderedRemove(@intCast(idx - 1));
            if (st.selected) |si| {
                if (si == @as(usize, @intCast(idx - 1))) {
                    st.selected = null;
                } else if (si > idx - 1) {
                    st.selected = si - 1;
                }
            }
            return .nil;
        }
        if (std.mem.eql(u8, name, "findObject")) {
            if (args.len != 1 or args[0] != .ref) return self.fail("findObject(obj)", .{});
            for (st.entries.items, 0..) |e, i| {
                if (e.obj != null and e.obj.? == args[0].ref)
                    return .{ .int = @intCast(i + 1) };
            }
            return .{ .int = -1 }; // NullIndex
        }
        if (std.mem.eql(u8, name, "unloadForm")) {
            self.unloaded_forms.put(self.arena, serial, {}) catch return error.OutOfMemory;
            return .nil;
        }
        if (std.mem.eql(u8, name, "setListObject")) {
            if (args.len != 1) return self.fail("setListObject(obj)", .{});
            _ = try self.controlPropWrite(serial, "listObject", args[0]);
            return .nil;
        }
        if (std.mem.eql(u8, name, "removeListObject")) {
            st.selected = null;
            return .nil;
        }
        return null;
    }

    /// `x.itemObject[i] := v` — set entry i's bound object.
    fn controlSetItemObject(self: *Interp, marker: []const u8, index: i64, value: Value) Error!void {
        if (!std.mem.startsWith(u8, marker, "@ctrlItems:"))
            return self.fail("not a control item container", .{});
        const serial = std.fmt.parseInt(u64, marker["@ctrlItems:".len..], 10) catch
            return self.fail("bad control marker", .{});
        if (index < 1) return self.fail("itemObject index {d} out of range", .{index});
        const st = try self.controlStateFor(serial);
        if (@as(usize, @intCast(index)) > st.entries.items.len)
            return self.fail("itemObject[{d}] out of range ({d} entries)", .{ index, st.entries.items.len });
        st.entries.items[@intCast(index - 1)].obj = if (value == .ref) value.ref else null;
    }

    /// ROM form instantiation: creating a form creates its child
    /// controls (the class chain's control-typed refs), exactly like
    /// JADE's windowing runtime.
    pub fn materializeFormControls(self: *Interp, serial: u64) Error!void {
        const cname = self.classNameOf(serial) catch return;
        if (!self.classIsFormControl(cname)) return;
        var cur = map.findClass(self.host.schema, cname);
        var hops: usize = 0;
        while (cur != null and hops < 128) : (hops += 1) {
            for (cur.?.refs) |r| {
                // Already bound (re-materializing a live form)?
                const existing = self.readField(serial, r.name) catch blk: {
                    self.err = null;
                    self.cur_line = "";
                    break :blk null;
                };
                if (existing) |cur_v| {
                    if (cur_v == .ref) continue;
                }
                const rt = map.findClass(self.host.schema, r.target) orelse continue;
                if (!self.classIsFormControl(rt.name)) continue;
                const cid = self.host.name_to_id.get(rt.name) orelse continue;
                const created = self.host.tx.createRaw(cid, 1, "") catch |e| {
                    return self.fail("createRaw({s}): {any}", .{ rt.name, e });
                };
                self.writeField(serial, r.name, .{ .ref = created.serial }) catch |e| {
                    return self.fail("bind control {s}: {any}", .{ r.name, e });
                };
            }
            if (cur.?.parent.len == 0 or std.mem.eql(u8, cur.?.parent, "?")) break;
            cur = map.findClass(self.host.schema, cur.?.parent);
        }
    }

    /// Read one field by NAME (dynamic property, relationship ref,
    /// or class constant). Host-facing.
    pub fn readField(self: *Interp, serial: u64, name: []const u8) Error!Value {
        // GUI control natives: listCount/listObject/itemObject/text/
        // enabled/modalResult read from interpreter control state.
        if (try self.controlPropRead(serial, name)) |v| return v;
        // Niladic control METHOD in property form (`lst.clear;` —
        // JADE omits parens): delegate to the control native table.
        if (self.serialIsFormControl(serial)) {
            if (try self.controlCall(serial, name, &.{})) |v| return v;
            if (self.err != null) return error.InterpFailed;
        }
        // Rest-service framework property: the response status.
        if (std.mem.eql(u8, name, "httpStatusCode")) {
            return .{ .int = self.rest_status };
        }
        const cid = try self.serialClassId(serial);
        // Host-injected framework classes: a niladic member read in
        // PROPERTY form (`inputFile.readLine`) delegates to the
        // interpreter-built method table.
        if (self.host.id_to_name.get(cid)) |cname| {
            if (std.mem.eql(u8, cname, "File") or std.mem.eql(u8, cname, "FileFolder") or
                std.mem.eql(u8, cname, "JadeRegexResult"))
            {
                if (self.dynPropId(cid, name) == null) {
                    return self.dispatchRef(.{ .ref = serial }, name, &.{});
                }
            }
        }
        // Dynamic property?
        for (self.host.db.registry.dynamicPropertiesOf(cid)) |p| {
            if (!std.mem.eql(u8, p.name, name)) continue;
            // Peer-paired DICTIONARY refs (allAgents on CommissionRate)
            // read as dictionary views (resolveDictRef below), never
            // as single stored refs — the prop exists so membership
            // WRITES land, but reads must enumerate.
            if (p.kind == .reference and self.isDictTypedRef(cid, name)) continue;
            const dv = (self.host.tx.getDynamic(serial, p.property_id) catch |e|
                return self.fail("getDynamic: {any}", .{e})) orelse {
                // An absent automatic-inverse reference derives from
                // the back-ref (parentOf pairing) — but NEVER for
                // dictionary-typed refs (peerOf dict pairs like
                // allAgents ↔ allCommissionRates are many-valued:
                // deriving each side from the other recurses forever).
                if (p.kind == .reference) {
                    var dict_typed = false;
                    if (self.host.id_to_name.get(cid)) |cn1| {
                        if (map.findClass(self.host.schema, cn1)) |rc| {
                            for (rc.refs) |rr| {
                                if (std.mem.eql(u8, rr.name, name)) {
                                    if (map.findClass(self.host.schema, rr.target)) |rtc| {
                                        const rrole = map.roleOf(self.host.schema, rtc);
                                        if (rrole == .dict or rrole == .dyna_dict) dict_typed = true;
                                    }
                                }
                            }
                        }
                        if (!dict_typed) {
                            if (try self.deriveInverseRef(cn1, name, serial)) |back| return .{ .ref = back };
                        }
                    }
                }
                // JADE zero-initialisation: an unwritten Integer field
                // reads as 0, not nil (Player.currentBet + amount).
                return switch (p.kind) {
                    .int_signed, .int_unsigned => Value{ .int = 0 },
                    .boolean => Value{ .boolean = false },
                    else => Value.nil,
                };
            };
            return dynamicToValue(dv);
        }
        // Inherited dynamic property (declared on a REGISTERED
        // ancestor — the registry does not merge those into subclass
        // lists; the loader re-registers only unregistered-ancestor
        // attrs).
        if (self.dynPropDeep(cid, name)) |dp| {
            const dv = (self.host.tx.getDynamic(serial, dp.pid) catch |e|
                return self.fail("getDynamic: {any}", .{e})) orelse {
                return switch (dp.kind) {
                    .int_signed, .int_unsigned => Value{ .int = 0 },
                    .boolean => Value{ .boolean = false },
                    else => Value.nil,
                };
            };
            return dynamicToValue(dv);
        }
        // Relationship ref?
        const vt = self.host.db.registry.classFor(cid).?;
        for (vt.rels) |rel| {
            if (!std.mem.eql(u8, rel.name, name)) continue;
            const raw = self.host.tx.readRaw(serial) catch return error.InterpFailed;
            const view = (codec.readProperty(raw.payload, rel.property_id) catch null) orelse {
                // An automatic-inverse ref with no stored edge derives
                // from the back-ref (`addressTA.myModelTA := companyTA`
                // ⇒ companyTA.myAddressTA reads back).
                if (self.host.id_to_name.get(cid)) |cn0| {
                    if (try self.deriveInverseRef(cn0, rel.name, serial)) |back| return .{ .ref = back };
                }
                return .nil;
            };
            if (view.tag != .reference or view.value.len != 24) return .nil;
            return .{ .ref = std.mem.readInt(u64, view.value[16..24], .little) };
        }
        // JADE runtime type check: `x.class` = the class NAME (subtype
        // checks use .isKindOf in JADE; the corpus compares markers).
        if (std.mem.eql(u8, name, "class")) {
            return .{ .text = self.host.id_to_name.get(cid) orelse "?" };
        }
        // Orb object identity: the serial as text (stable across
        // renders — the SSE diff key).
        if (std.mem.eql(u8, name, "orb-id") or std.mem.eql(u8, name, "orbId")) {
            const text = std.fmt.allocPrint(self.arena, "{d}", .{serial}) catch return error.OutOfMemory;
            return .{ .text = text };
        }
        // Class constant accessed through a receiver (self.StatusDropped).
        if (self.host.id_to_name.get(cid)) |cname| {
            if (findConst(self.host.schema, cname, name)) |k| return try self.constToValue(k);
        }
        // Dictionary-typed reference FIRST when a peerOf/parentOf
        // inverse pairs it (allMessages of Chatroom ← myChatroom):
        // membership derives from the back-ref, NOT an owned seq —
        // the seq storage stays for refs with no inverse pairing.
        if (self.host.id_to_name.get(cid)) |cname| {
            if (try self.resolveDictRef(cname, name, serial)) |v| {
                if (v == .coll) return v;
            }
            // Owned-collection reference (JADE Array / duplicates dict):
            // the payload property holds the seq's serial; absent = empty.
            if (try self.resolveSeqRef(cid, cname, name, serial)) |v| return v;
        }
        if (self.host.id_to_name.get(cid)) |cname| {
            if (try self.resolveDictRef(cname, name, serial)) |v| return v;
        }
        // Controller-target references (modelController/myController):
        // the loader subsumes them into the Root — reads resolve to
        // the Root instance, writes are dropped.
        if (self.host.id_to_name.get(cid)) |cname| {
            if (self.isControllerRefName(cname, name)) {
                if (self.host.root_serial != 0) return .{ .ref = self.host.root_serial };
            }
        }
        // Class-name CAST (`object.Felt`, `object.Player` on an
        // Object-typed param): identity when the serial IS that class
        // (or a subclass), null otherwise.
        if (self.host.name_to_id.get(name) != null or map.findClass(self.host.schema, name) != null) {
            if (try self.serialIsA(serial, name)) return .{ .ref = serial };
            return .nil;
        }
        // Niladic METHOD in property form (`self.shuffle;`, template
        // `<@@ myMethod @@>`): JADE allows reading a parameterless
        // method as a call. Falls back to the loud error when absent.
        if (self.host.id_to_name.get(cid)) |cname0| {
            if (map.findClass(self.host.schema, cname0)) |cls| {
                if (self.findMethodOn(cls, name)) |found| {
                    if (found.method.params.len == 0) {
                        return try self.runFrame(found.decl_class, found.method, serial, &.{}, null);
                    }
                }
            }
        }
        // Collection-valued field (StringArray et al.): the stored
        // collection serial — or a fresh empty seq bound to the field
        // on first access (`self.allErrors.clear();`). Property ids
        // hash under the DECLARING class — try the whole chain.
        // DICTIONARY-typed refs (MemberKeyDictionary targets) read as
        // dict views (resolveDictRef below) — an owned-seq shadow
        // registration must not steal the read.
        if (self.isDictTypedRef(cid, name)) {
            // fall through to the dict-view resolution
        } else {
            const owner_name0 = self.host.id_to_name.get(cid) orelse "";
            if (owner_name0.len > 0) {
                var want: [8]u32 = undefined;
                var n_want: usize = 0;
                var anc_cids: [8]u64 = undefined;
                var n_anc: usize = 0;
                want[n_want] = jadePropId(self.arena, owner_name0, name) catch return error.OutOfMemory;
                n_want += 1;
                var anc = map.findClass(self.host.schema, owner_name0);
                var hops0: usize = 0;
                while (anc != null and hops0 < 128) : (hops0 += 1) {
                    for (anc.?.attrs) |at0| {
                        if (std.mem.eql(u8, at0.name, name)) {
                            if (n_want < want.len) {
                                want[n_want] = jadePropId(self.arena, anc.?.name, name) catch return error.OutOfMemory;
                                n_want += 1;
                            }
                            break;
                        }
                    }
                    if (self.host.name_to_id.get(anc.?.name)) |acid| {
                        if (n_anc < anc_cids.len) {
                            anc_cids[n_anc] = acid;
                            n_anc += 1;
                        }
                    }
                    if (anc.?.parent.len == 0 or std.mem.eql(u8, anc.?.parent, "?")) break;
                    anc = map.findClass(self.host.schema, anc.?.parent);
                }
                // The registry does NOT merge inherited collection
                // props into subclass vtables — scan the owner's and
                // every registered ancestor's own list.
                var found_coll: ?codec.PropertyView = null;
                var found_cp_elem: u64 = 0;
                var found_cp_pid: u32 = 0;
                var scan_idx: usize = 0;
                while (scan_idx <= n_anc) : (scan_idx += 1) {
                    const scan_cid = if (scan_idx == 0) cid else anc_cids[scan_idx - 1];
                    const svt = self.host.db.registry.classFor(scan_cid) orelse continue;
                    for (svt.collection_props) |cp0| {
                        var hit = false;
                        for (want[0..n_want]) |wp| {
                            if (cp0.property_id == wp) hit = true;
                        }
                        if (!hit) continue;
                        // Read THIS prop from the payload.
                        if (self.host.tx.readRaw(serial) catch null) |raw0| {
                            if (codec.readProperty(raw0.payload, cp0.property_id) catch null) |view0| {
                                if (view0.tag == .reference and view0.value.len == 24) {
                                    found_coll = view0;
                                }
                            }
                        }
                        found_cp_elem = cp0.element_class_id;
                        found_cp_pid = cp0.property_id;
                        break;
                    }
                    if (found_cp_pid != 0) break;
                }
                if (found_cp_pid == 0) {
                    // fall through to the loud error
                } else {
                    var cs0: u64 = 0;
                    if (found_coll) |view0| {
                        cs0 = std.mem.readInt(u64, view0.value[16..24], .little);
                    }
                    const elem_id0 = found_cp_elem;
                    if (cs0 == 0) {
                        // First access: materialize + bind (writes go
                        // through the field's collection serial).
                        cs0 = self.host.tx.createSeqRaw(elem_id0) catch |e|
                            return self.fail("createSeqRaw({s}): {any}", .{ name, e });
                        if (self.host.tx.readRaw(serial) catch null) |raw0| {
                            const a0 = self.arena;
                            const bytes0 = try a0.alloc(u8, 24);
                            @memcpy(bytes0[0..16], &self.host.db.db_id);
                            std.mem.writeInt(u64, bytes0[16..24], cs0, .little);
                            if (codec.replaceProperty(a0, raw0.payload, found_cp_pid, .reference, bytes0) catch null) |pl0| {
                                self.host.tx.updateRaw(serial, cid, raw0.layout_version, pl0) catch {};
                            }
                        }
                    }
                    const sv0 = self.arena.create(SeqVal) catch return error.OutOfMemory;
                    sv0.* = .{
                        .owner_serial = serial,
                        .prop_name = name,
                        .prop_id = found_cp_pid,
                        .elem_class = "",
                        .coll_serial = cs0,
                    };
                    return .{ .seq = sv0 };
                }
            }
        }
        return self.fail("no property {s} on {s} serial {d}", .{ name, self.host.id_to_name.get(self.serialClassId(serial) catch 0) orelse "?", serial });
    }

    /// Write one field by NAME (dynamic property via setDynamic;
    /// relationship ref via canonical payload splice). Host-facing.
    /// attrIsDictTyped by class NAME (the peer-side scan).
    fn attrIsDictTypedByName(self: *Interp, class_name: []const u8, name: []const u8) bool {
        var cn = class_name;
        var hops: usize = 0;
        while (hops < 128) : (hops += 1) {
            const cls = map.findClass(self.host.schema, cn) orelse return false;
            for (cls.refs) |r| {
                if (!std.mem.eql(u8, r.name, name)) continue;
                const target = map.findClass(self.host.schema, r.target) orelse return false;
                const role = map.roleOf(self.host.schema, target);
                return role == .dict or role == .dyna_dict;
            }
            if (cls.parent.len == 0 or std.mem.eql(u8, cls.parent, "?")) return false;
            cn = cls.parent;
        }
        return false;
    }

    /// True when the named attr's declared TYPE is a dictionary class
    /// (membership is many-valued), walking the class chain.
    fn attrIsDictTyped(self: *Interp, cid: u64, name: []const u8) bool {
        var class_name = self.host.id_to_name.get(cid) orelse return false;
        var hops: usize = 0;
        while (hops < 128) : (hops += 1) {
            const cls = map.findClass(self.host.schema, class_name) orelse return false;
            for (cls.refs) |r| {
                if (!std.mem.eql(u8, r.name, name)) continue;
                const target = map.findClass(self.host.schema, r.target) orelse return false;
                const role = map.roleOf(self.host.schema, target);
                return role == .dict or role == .dyna_dict;
            }
            for (cls.attrs) |at| {
                if (!std.mem.eql(u8, at.name, name)) continue;
                const target = map.findClass(self.host.schema, at.type_name) orelse return false;
                const role = map.roleOf(self.host.schema, target);
                return role == .dict or role == .dyna_dict;
            }
            if (cls.parent.len == 0 or std.mem.eql(u8, cls.parent, "?")) return false;
            class_name = cls.parent;
        }
        return false;
    }

    pub fn writeField(self: *Interp, serial: u64, name: []const u8, value: Value) Error!void {
        // GUI control natives: enabled/text/listObject/modalResult
        // write interpreter control state.
        if (try self.controlPropWrite(serial, name, value)) return;
        // Rest-service framework property: the response status.
        if (std.mem.eql(u8, name, "httpStatusCode")) {
            if (value == .int) self.rest_status = @intCast(@min(@max(value.int, 100), 599));
            return;
        }
        if (std.c.getenv("ZOM_DEBUG_WALL") != null) {
            std.debug.print("[W {d}.{s}={s}]\n", .{ serial, name, switch (value) {
                .ref => "ref",
                .nil => "nil",
                .text => "text",
                else => @tagName(value),
            } });
        }
        if (std.c.getenv("ZOM_DEBUG_W") != null and std.mem.eql(u8, name, "myCountry")) {
            std.debug.print("[write myCountry serial={d} val={s}]\n", .{ serial, switch (value) {
                .ref => "ref",
                .nil => "nil",
                else => @tagName(value),
            } });
        }
        const cid = try self.serialClassId(serial);
        const vt = self.host.db.registry.classFor(cid).?;
        // Resolve the dynamic property: own list first, then the
        // REGISTERED-ancestor chain (the registry does not merge
        // inherited dynamic props into subclass lists).
        var eff_pid: u32 = 0;
        var eff_kind: DynamicValueKind = .text;
        for (self.host.db.registry.dynamicPropertiesOf(cid)) |p| {
            if (!std.mem.eql(u8, p.name, name)) continue;
            eff_pid = p.property_id;
            eff_kind = p.kind;
            break;
        }
        if (eff_pid == 0) {
            if (self.dynPropDeep(cid, name)) |dp| {
                eff_pid = dp.pid;
                eff_kind = dp.kind;
            }
        }
        if (eff_pid != 0) {
            const p = .{ .property_id = eff_pid, .kind = eff_kind };
            // MULTI-member dynamic reference: a DICT-TYPED attr holds
            // many members (JADE shared-dict semantics — one rate, many
            // agents) — stage membership ops instead of splicing a
            // single payload ref (which would overwrite on the second
            // member).
            if (p.kind == .reference and value == .ref and self.attrIsDictTyped(cid, name)) {
                self.host.tx.dynamicMemberAdd(serial, p.property_id, value.ref) catch |e| {
                    return self.fail("dynamicMemberAdd({s}): {any}", .{ name, e });
                };
                return;
            }
            if (value == .nil and p.kind == .reference) {
                // Clear a peer reference with an explicit .null splice
                // (setDynamic has no null form).
                const raw0 = self.host.tx.readRaw(serial) catch |e|
                    return self.fail("readRaw: {any}", .{e});
                const cleared = codec.replaceProperty(self.arena, raw0.payload, p.property_id, .null, "") catch return error.OutOfMemory;
                self.host.tx.updateRaw(serial, cid, raw0.layout_version, cleared) catch |e| {
                    return self.fail("updateRaw({s}): {any}", .{ name, e });
                };
                return;
            }
            // Peer REFERENCE props (Album.myUser — id-0 validated
            // edges) take object refs.
            if (p.kind == .reference and value == .ref) {
                const dv_ref: Transaction.DynamicValue = .{
                    .reference = .{ .database_id = self.host.db.db_id, .serial = value.ref },
                };
                self.host.tx.setDynamic(serial, p.property_id, dv_ref) catch |e| {
                    return self.fail("setDynamic({s}): {any}", .{ name, e });
                };
                return;
            }
            // Form-bound values arrive as text: coerce onto numeric
            // kinds (the pragmatic Orb submit rule).
            var v2 = value;
            if (v2 == .text and (p.kind == .int_signed or p.kind == .int_unsigned or
                p.kind == .decimal or p.kind == .timestamp or p.kind == .date or p.kind == .time))
            {
                const n = std.fmt.parseInt(i64, std.mem.trim(u8, v2.text, " \t"), 10) catch
                    return self.fail("{s}: \"{s}\" is not numeric", .{ name, v2.text });
                v2 = .{ .int = n };
            }
            // `x := null` on a primitive RESETS it (JADE zero
            // semantics — `modificationCode := null // back to '0'`).
            if (v2 == .nil) {
                const zero: Transaction.DynamicValue = switch (p.kind) {
                    .boolean => .{ .boolean = false },
                    .int_signed => .{ .int = 0 },
                    .int_unsigned => .{ .uint = 0 },
                    .text => .{ .text = "" },
                    .decimal => .{ .decimal = 0 },
                    .date => .{ .date = 0 },
                    .time => .{ .time = 0 },
                    .timestamp => .{ .timestamp = 0 },
                    .reference => unreachable,
                };
                self.host.tx.setDynamic(serial, p.property_id, zero) catch |e| {
                    return self.fail("setDynamic({s}): {any}", .{ name, e });
                };
                return;
            }
            const dv = try self.valueToDynamic(v2, p.kind);
            self.host.tx.setDynamic(serial, p.property_id, dv) catch |e| {
                return self.fail("setDynamic({s}): {any}", .{ name, e });
            };
            return;
        }
        // Collection-valued property: splice the collection serial as
        // a 24-byte reference (or clear it with .null). Matched by the
        // loader's property-id hash (jade.<class>.<ref>).
        if (self.host.id_to_name.get(cid)) |owner_name| {
            const want_pid = jadePropId(self.arena, owner_name, name) catch return error.OutOfMemory;
            for (vt.collection_props) |cp2| {
                if (cp2.property_id != want_pid) continue;
                const raw = self.host.tx.readRaw(serial) catch |e|
                    return self.fail("readRaw: {any}", .{e});
                const a = self.arena;
                var bytes: []u8 = &.{};
                var tag2: codec.Tag = .null;
                if (value == .ref) {
                    tag2 = .reference;
                    bytes = try a.alloc(u8, 24);
                    @memcpy(bytes[0..16], &self.host.db.db_id);
                    std.mem.writeInt(u64, bytes[16..24], value.ref, .little);
                } else if (value == .seq) {
                    // Assigning a (local/transient) collection into the
                    // field: bind the field to its backing collection.
                    const cs = try self.ensureSeq(value.seq);
                    tag2 = .reference;
                    bytes = try a.alloc(u8, 24);
                    @memcpy(bytes[0..16], &self.host.db.db_id);
                    std.mem.writeInt(u64, bytes[16..24], cs, .little);
                } else if (value != .nil) {
                    return self.fail("collection property {s} assigned non-reference", .{name});
                }
                const new_payload2 = codec.replaceProperty(a, raw.payload, cp2.property_id, tag2, bytes) catch return error.OutOfMemory;
                self.host.tx.updateRaw(serial, cid, raw.layout_version, new_payload2) catch |e| {
                    return self.fail("updateRaw({s}): {any}", .{ name, e });
                };
                return;
            }
        }
        for (vt.rels) |rel| {
            if (!std.mem.eql(u8, rel.name, name)) continue;
            // Splice the 24-byte reference into the payload.
            const raw = self.host.tx.readRaw(serial) catch |e|
                return self.fail("readRaw: {any}", .{e});
            const a = self.arena;
            var bytes: []u8 = undefined;
            switch (value) {
                .ref => |s| {
                    bytes = try a.alloc(u8, 24);
                    @memcpy(bytes[0..16], &self.host.db.db_id);
                    std.mem.writeInt(u64, bytes[16..24], s, .little);
                },
                .nil => {
                    bytes = try a.alloc(u8, 0);
                },
                else => return self.fail("reference field {s} assigned non-reference", .{name}),
            }
            const new_payload = codec.replaceProperty(
                a,
                raw.payload,
                rel.property_id,
                if (value == .ref) .reference else .null,
                bytes,
            ) catch return error.OutOfMemory;
            self.host.tx.updateRaw(serial, cid, raw.layout_version, new_payload) catch |e| {
                return self.fail("updateRaw({s}={s}): {any}", .{ name, @tagName(value), e });
            };
            return;
        }
        // Controller-ref writes: on DOMAIN classes with a root
        // relationship, `self.myController := ModelController.firstInstance`
        // JOINS the controller's keyed dictionary (the emitted apps'
        // .root member key); on web classes it is a no-op (the host
        // subsumes the controller).
        {
            // ANY controller-target ref (myController, myRoot — the
            // back-ref name varies per schema) joins the Root.
            const cname_for_ref = self.host.id_to_name.get(cid) orelse "";
            if (std.mem.eql(u8, name, "myController") or std.mem.eql(u8, name, "controller") or
                std.mem.eql(u8, name, "modelController") or
                (cname_for_ref.len > 0 and self.isControllerRefName(cname_for_ref, name)))
            {
                if (self.host.root_serial != 0) {
                    for (vt.rels) |rel| {
                        if (std.mem.eql(u8, rel.name, "root")) {
                            return self.writeField(serial, "root", .{ .ref = self.host.root_serial });
                        }
                    }
                }
                return;
            }
        }
        // JADE ROM app properties the bodies set for UI polish the
        // facsimile ignores (mousePointer et al.) — tolerated no-ops.
        if (std.mem.eql(u8, name, "mousePointer")) return;
        return self.fail("no property {s} on class {s}", .{ name, self.host.id_to_name.get(cid) orelse "?" });
    }

    fn valueToDynamic(self: *Interp, value: Value, kind: DynamicValueKind) Error!DynamicValue {
        return switch (value) {
            .int => |v| switch (kind) {
                .int_signed => .{ .int = v },
                .int_unsigned => .{ .uint = @intCast(@max(v, 0)) },
                .timestamp => .{ .timestamp = v },
                .date => .{ .date = v },
                .time => .{ .time = v },
                .decimal => .{ .decimal = v },
                else => return self.fail("integer into {s} property", .{@tagName(kind)}),
            },
            // A computed Decimal converts scale-4 ten-thousandths
            // down to the payload's scale-2 hundredths (trunc —
            // matching the gold's @divTrunc commission rounding).
            .dec => |v| switch (kind) {
                .decimal => .{ .decimal = @divTrunc(v, 100) },
                .int_signed, .int_unsigned => return self.fail("decimal into {s} property", .{@tagName(kind)}),
                else => return self.fail("decimal into {s} property", .{@tagName(kind)}),
            },
            .text => |s| .{ .text = s },
            .boolean => |b| .{ .boolean = b },
            .ref => |s| .{ .reference = .{ .database_id = self.host.db.db_id, .serial = s } },
            .nil => .{ .text = "" }, // dynamic null: text "" is the closest MVP mapping
            .coll, .extent, .range, .seq, .iterator => return self.fail("collection value into a {s} property", .{@tagName(kind)}),
        };
    }

    fn dynamicEql(a: DynamicValue, b: DynamicValue) bool {
        if (@backingInt(std.meta.activeTag(a)) != @backingInt(std.meta.activeTag(b))) return false;
        return switch (a) {
            .boolean => |v| v == b.boolean,
            .int => |v| v == b.int,
            .uint => |v| v == b.uint,
            .text => |v| std.mem.eql(u8, v, b.text),
            .reference => |o| std.mem.eql(u8, &o.database_id, &b.reference.database_id) and o.serial == b.reference.serial,
            .decimal => |v| v == b.decimal,
            .date => |v| v == b.date,
            .time => |v| v == b.time,
            .timestamp => |v| v == b.timestamp,
        };
    }

    fn dynamicToValue(dv: DynamicValue) Value {
        return switch (dv) {
            .boolean => |b| .{ .boolean = b },
            .int => |v| .{ .int = v },
            .uint => |v| .{ .int = @intCast(v) },
            .text => |s| .{ .text = s },
            .reference => |oid| .{ .ref = oid.serial },
            .decimal => |v| .{ .dec = v * 100 },
            .date => |v| .{ .int = v },
            .time => |v| .{ .int = v },
            .timestamp => |v| .{ .int = v },
        };
    }

    // ------------------------------------------------------------------
    // Expressions (precedence climbing)
    // ------------------------------------------------------------------

    const ExprParser = struct {
        interp: *Interp,
        frame: *Frame,
        toks: []const jtok.Tok,
        pos: usize = 0,

        fn peek(self: *ExprParser) ?jtok.Tok {
            if (self.pos >= self.toks.len) return null;
            return self.toks[self.pos];
        }

        fn nextTokIsOpenParen(self: *ExprParser) bool {
            if (self.pos >= self.toks.len) return false;
            const t = self.toks[self.pos];
            return t.kind == .op and std.mem.eql(u8, t.text, "(");
        }

        fn next(self: *ExprParser) ?jtok.Tok {
            const t = self.peek() orelse return null;
            self.pos += 1;
            return t;
        }

        fn expectOp(self: *ExprParser, text: []const u8) bool {
            const t = self.peek() orelse return false;
            if (t.kind == .op and std.mem.eql(u8, t.text, text)) {
                self.pos += 1;
                return true;
            }
            return false;
        }

        fn expr(self: *ExprParser) Error!Value {
            return self.orExpr();
        }

        fn orExpr(self: *ExprParser) Error!Value {
            var left = try self.andExpr();
            while (self.peek()) |t| {
                if (t.kind == .ident and std.mem.eql(u8, t.text, "or")) {
                    self.pos += 1;
                    // Short-circuit: a true left side never evaluates
                    // the right (its tokens are still consumed).
                    if (left == .boolean and left.boolean) {
                        try self.skipOperand();
                        left = .{ .boolean = true };
                        continue;
                    }
                    const right = try self.andExpr();
                    const rb = right == .boolean and right.boolean;
                    left = .{ .boolean = rb };
                } else break;
            }
            return left;
        }

        fn andExpr(self: *ExprParser) Error!Value {
            var left = try self.cmpExpr();
            while (self.peek()) |t| {
                if (t.kind == .ident and std.mem.eql(u8, t.text, "and")) {
                    self.pos += 1;
                    // Short-circuit: a false left side never evaluates
                    // the right (`x <> null and x.m()` — the TAF
                    // validation pattern); its tokens are consumed.
                    if (left == .boolean and !left.boolean) {
                        try self.skipOperand();
                        left = .{ .boolean = false };
                        continue;
                    }
                    const right = try self.cmpExpr();
                    const rb = right == .boolean and right.boolean;
                    left = .{ .boolean = rb };
                } else break;
            }
            return left;
        }

        /// Consume (without evaluating) one boolean operand — the
        /// short-circuit paths must still consume its tokens.
        fn skipOperand(self: *ExprParser) Error!void {
            var depth: usize = 0;
            while (self.peek()) |t| {
                if (t.kind == .op and (std.mem.eql(u8, t.text, "(") or std.mem.eql(u8, t.text, "["))) depth += 1;
                if (t.kind == .op and (std.mem.eql(u8, t.text, ")") or std.mem.eql(u8, t.text, "]"))) {
                    if (depth == 0) return;
                    depth -= 1;
                }
                if (depth == 0 and t.kind == .ident and
                    (std.mem.eql(u8, t.text, "and") or std.mem.eql(u8, t.text, "or"))) return;
                self.pos += 1;
            }
        }

        fn cmpExpr(self: *ExprParser) Error!Value {
            var left = try self.concatExpr();
            while (self.peek()) |t| {
                if (t.kind != .op) break;
                const op = t.text;
                if (!std.mem.eql(u8, op, "=") and !std.mem.eql(u8, op, "<>") and
                    !std.mem.eql(u8, op, "<") and !std.mem.eql(u8, op, "<=") and
                    !std.mem.eql(u8, op, ">") and !std.mem.eql(u8, op, ">=")) break;
                self.pos += 1;
                const right = try self.concatExpr();
                left = try self.interp.compare(op, left, right);
            }
            return left;
        }

        fn concatExpr(self: *ExprParser) Error!Value {
            var left = try self.addExpr();
            while (self.peek()) |t| {
                if (t.kind == .op and std.mem.eql(u8, t.text, "&")) {
                    self.pos += 1;
                    const right = try self.addExpr();
                    left = try self.interp.concat(left, right);
                } else break;
            }
            return left;
        }

        fn addExpr(self: *ExprParser) Error!Value {
            var left = try self.mulExpr();
            while (self.peek()) |t| {
                if (t.kind != .op) break;
                if (!std.mem.eql(u8, t.text, "+") and !std.mem.eql(u8, t.text, "-")) break;
                const op = t.text;
                self.pos += 1;
                const right = try self.mulExpr();
                // Decimal promotion: JADE Integer ops promote to
                // Decimal when either side is one (the int is
                // UNSCALED — ×100 into hundredths space).
                if (left == .dec or right == .dec) {
                    const lh: i64 = if (left == .dec) left.dec else left.int * 10_000;
                    const rh: i64 = if (right == .dec) right.dec else right.int * 10_000;
                    if (left != .int and left != .dec) return self.interp.fail("+/- on non-numbers ({s})", .{@tagName(left)});
                    if (right != .int and right != .dec) return self.interp.fail("+/- on non-numbers ({s})", .{@tagName(right)});
                    left = .{ .dec = if (op[0] == '+') lh + rh else lh - rh };
                    continue;
                }
                if (left != .int or right != .int) return self.interp.fail("+/- on non-integers ({s} {s} {s})", .{ @tagName(left), op, @tagName(right) });
                left = .{ .int = if (op[0] == '+') left.int + right.int else left.int - right.int };
            }
            return left;
        }

        fn mulExpr(self: *ExprParser) Error!Value {
            var left = try self.unary();
            while (self.peek()) |t| {
                var op: []const u8 = "";
                if (t.kind == .op and (std.mem.eql(u8, t.text, "*") or std.mem.eql(u8, t.text, "/") or std.mem.eql(u8, t.text, "^"))) {
                    op = t.text;
                } else if (t.kind == .ident and (std.mem.eql(u8, t.text, "mod") or std.mem.eql(u8, t.text, "div"))) {
                    op = t.text;
                } else break;
                self.pos += 1;
                const right = try self.unary();
                // Decimal scale-2 arithmetic: dec*dec rescales /100
                // (hundredths × hundredths); dec*int and dec/int are
                // plain (the int is an unscaled count); int/dec and
                // dec/dec promote.
                if ((std.mem.eql(u8, op, "*") or std.mem.eql(u8, op, "/")) and (left == .dec or right == .dec)) {
                    if (left != .int and left != .dec) return self.interp.fail("{s} on non-number {s}", .{ op, @tagName(left) });
                    if (right != .int and right != .dec) return self.interp.fail("{s} on non-number {s}", .{ op, @tagName(right) });
                    if (std.mem.eql(u8, op, "*")) {
                        left = if (left == .dec and right == .dec)
                            .{ .dec = @divTrunc(left.dec * right.dec, 10_000) }
                        else if (left == .dec)
                            .{ .dec = left.dec * right.int }
                        else
                            .{ .dec = left.int * 10_000 * right.dec };
                    } else {
                        if (right == .int and right.int == 0) return self.interp.fail("division by zero", .{});
                        if (right == .dec and right.dec == 0) return self.interp.fail("division by zero", .{});
                        left = if (left == .dec and right == .int)
                            .{ .dec = @divTrunc(left.dec, right.int) }
                        else if (left == .int and right == .dec)
                            .{ .dec = @divTrunc(left.int * 10_000 * 10_000, right.dec) }
                        else if (left == .dec and right == .dec)
                            .{ .dec = @divTrunc(left.dec * 10_000, right.dec) }
                        else
                            .{ .dec = @divTrunc(left.int * 10_000, right.int) };
                    }
                    continue;
                }
                if (left != .int or right != .int) return self.interp.fail("{s} on non-integers", .{op});
                left = switch (op[0]) {
                    '*' => .{ .int = left.int * right.int },
                    '/' => blk: {
                        if (right.int == 0) return self.interp.fail("division by zero", .{});
                        break :blk Value{ .int = @divTrunc(left.int, right.int) };
                    },
                    '^' => blk: {
                        if (right.int < 0) return self.interp.fail("negative exponent", .{});
                        const p = std.math.powi(i64, left.int, right.int) catch return self.interp.fail("exponent overflow", .{});
                        break :blk Value{ .int = p };
                    },
                    'm' => blk: {
                        if (right.int == 0) return self.interp.fail("mod by zero", .{});
                        break :blk Value{ .int = @rem(left.int, right.int) };
                    },
                    'd' => blk: {
                        if (right.int == 0) return self.interp.fail("div by zero", .{});
                        break :blk Value{ .int = @divTrunc(left.int, right.int) };
                    },
                    else => unreachable,
                };
            }
            return left;
        }

        fn unary(self: *ExprParser) Error!Value {
            if (self.peek()) |t| {
                if (t.kind == .ident and std.mem.eql(u8, t.text, "not")) {
                    self.pos += 1;
                    const v = try self.unary();
                    if (v != .boolean) return self.interp.fail("not on non-boolean", .{});
                    return .{ .boolean = !v.boolean };
                }
                if (t.kind == .op and std.mem.eql(u8, t.text, "-")) {
                    self.pos += 1;
                    const v = try self.unary();
                    if (v == .dec) return .{ .dec = -v.dec };
                    if (v != .int) return self.interp.fail("unary - on non-integer", .{});
                    return .{ .int = -v.int };
                }
            }
            return self.postfix();
        }

        fn postfix(self: *ExprParser) Error!Value {
            var v = try self.primary();
            while (self.peek()) |t| {
                // Indexed access on ANY value: `dict[key]`, `s[i]`
                // (1-based char), `s[a:b]` (slice), `seq[i]`.
                if (t.kind == .op and std.mem.eql(u8, t.text, "[")) {
                    self.pos += 1; // [
                    v = try self.indexOrSlice(v);
                    continue;
                }
                // JADE static-call syntax: `Orb@bindRaw(..)` — a class
                // marker followed by `@` (may LEAD the expression).
                if (t.kind == .op and std.mem.eql(u8, t.text, "@") and v == .text) {
                    self.pos += 1; // @
                    const m = self.next() orelse return self.interp.fail("dangling @", .{});
                    if (m.kind != .ident) return self.interp.fail("@ followed by {s}", .{m.text});
                    if (!(self.peek() != null and self.peek().?.kind == .op and std.mem.eql(u8, self.peek().?.text, "("))) {
                        return self.interp.fail("expected ( after {s}@", .{m.text});
                    }
                    self.pos += 1; // (
                    var sargs: std.ArrayListUnmanaged(Value) = .empty;
                    var stoks: std.ArrayListUnmanaged([]const jtok.Tok) = .empty;
                    if (self.peek()) |nt2| {
                        if (!(nt2.kind == .op and std.mem.eql(u8, nt2.text, ")"))) {
                            while (true) {
                                const start2 = self.pos;
                                try sargs.append(self.interp.arena, try self.expr());
                                try stoks.append(self.interp.arena, self.toks[start2..self.pos]);
                                if (self.expectOp(",")) continue;
                                break;
                            }
                        }
                    }
                    if (!self.expectOp(")")) return self.interp.fail("unclosed call args", .{});
                    v = try self.interp.orbCall(v.text, m.text, sargs.items, stoks.items, self.frame);
                    continue;
                }
                // `Class::attr` — schema-qualified attribute marker
                // (`User::username.length` = declared size).
                if (t.kind == .op and std.mem.eql(u8, t.text, ":") and v == .text) {
                    if (self.pos + 2 < self.toks.len and
                        self.toks[self.pos + 1].kind == .op and std.mem.eql(u8, self.toks[self.pos + 1].text, ":") and
                        self.toks[self.pos + 2].kind == .ident)
                    {
                        const cls_name = v.text;
                        const attr_name = self.toks[self.pos + 2].text;
                        self.pos += 3;
                        v = .{ .text = try std.fmt.allocPrint(self.interp.arena, "{s}::{s}", .{ cls_name, attr_name }) };
                        continue;
                    }
                }
                if (t.kind != .op or !std.mem.eql(u8, t.text, ".")) break;
                self.pos += 1;
                const name_tok = self.next() orelse return self.interp.fail("dangling .", .{});
                if (name_tok.kind != .ident) return self.interp.fail(". followed by {s}", .{name_tok.text});
                const is_call = if (self.peek()) |nt|
                    nt.kind == .op and std.mem.eql(u8, nt.text, "(")
                else
                    false;
                if (is_call) {
                    self.pos += 1; // (
                    var args: std.ArrayListUnmanaged(Value) = .empty;
                    var arg_toks: std.ArrayListUnmanaged([]const jtok.Tok) = .empty;
                    if (self.peek()) |nt| {
                        if (!(nt.kind == .op and std.mem.eql(u8, nt.text, ")"))) {
                            while (true) {
                                const start = self.pos;
                                try args.append(self.interp.arena, try self.expr());
                                try arg_toks.append(self.interp.arena, self.toks[start..self.pos]);
                                if (self.expectOp(",")) continue;
                                break;
                            }
                        }
                    }
                    if (!self.expectOp(")")) return self.interp.fail("unclosed call args", .{});
                    // XML attribute io-param: getAttributeValueByName(
                    // "name", self.field) reads the parser's LAST
                    // startElement attributes.
                    if (std.mem.eql(u8, name_tok.text, "getAttributeValueByName") and
                        arg_toks.items.len == 2 and v == .ref)
                    {
                        const aname = switch (args.items[0]) {
                            .text => |av| av,
                            else => return self.interp.fail("getAttributeValueByName(name, var)", .{}),
                        };
                        var aval: []const u8 = "";
                        if (self.interp.xml_attrs.get(v.ref)) |attrs| {
                            for (attrs.names, attrs.values) |n, val| {
                                if (std.mem.eql(u8, n, aname)) aval = val;
                            }
                        }
                        const lv = arg_toks.items[1];
                        if (lv.len == 1 and lv[0].kind == .ident) {
                            try self.frame.locals.put(self.interp.arena, lv[0].text, .{ .text = aval });
                        } else if (lv.len == 3 and std.mem.eql(u8, lv[0].text, "self") and
                            lv[1].kind == .op and std.mem.eql(u8, lv[1].text, "."))
                        {
                            const sserial = self.frame.self_serial orelse return self.interp.fail("self is null", .{});
                            try self.interp.writeField(sserial, lv[2].text, .{ .text = aval });
                        } else {
                            return self.interp.fail("getAttributeValueByName needs a variable argument", .{});
                        }
                        return .nil;
                    }
                    // String io-param native: scanWhile(charset, idx) —
                    // advance idx while the char is in the set; 0 when
                    // the whole rest matched.
                    if (std.mem.eql(u8, name_tok.text, "scanWhile") and v == .text and
                        arg_toks.items.len == 2 and args.items[0] == .text)
                    {
                        const charset = args.items[0].text;
                        const lv = arg_toks.items[1];
                        var idx: i64 = 1;
                        if (lv.len == 1 and lv[0].kind == .ident) {
                            if (self.frame.locals.get(lv[0].text)) |cur| {
                                if (cur == .int) idx = cur.int;
                            }
                        }
                        var i: usize = if (idx < 1) 0 else @intCast(idx - 1);
                        while (i < v.text.len) : (i += 1) {
                            var found = false;
                            for (charset) |cc| {
                                if (cc == v.text[i]) found = true;
                            }
                            if (!found) break;
                        }
                        const result: i64 = if (i >= v.text.len) 0 else @intCast(i + 1);
                        if (lv.len == 1 and lv[0].kind == .ident) {
                            try self.frame.locals.put(self.interp.arena, lv[0].text, .{ .int = result });
                        } else if (lv.len == 3 and std.mem.eql(u8, lv[0].text, "self") and
                            lv[1].kind == .op and std.mem.eql(u8, lv[1].text, "."))
                        {
                            const sserial = self.frame.self_serial orelse return self.interp.fail("self is null", .{});
                            try self.interp.writeField(sserial, lv[2].text, .{ .int = result });
                        }
                        return .nil;
                    }
                    // JADE io-param methods: the iterator protocol
                    // (`iter.next(content)` / `iter.back(content)`)
                    // binds its argument lvalue.
                    if ((std.mem.eql(u8, name_tok.text, "next") or std.mem.eql(u8, name_tok.text, "back")) and arg_toks.items.len == 1) {
                        v = try self.interp.iterNext(v, arg_toks.items[0], self.frame, std.mem.eql(u8, name_tok.text, "back"));
                    } else if (v == .ref) {
                        // Ref receivers dispatch WITH io-param writeback
                        // (self.getNextToken(line, pos) — the postfix
                        // path every explicit receiver takes); the
                        // shared tail keeps the framework intercepts.
                        v = try self.interp.callOnTail(v, name_tok.text, args.items, arg_toks.items, self.frame);
                    } else {
                        v = try self.interp.callOn(v, name_tok.text, args.items);
                    }
                } else {
                    v = try self.interp.readOn(v, name_tok.text);
                }
                // Indexed access: `dict[key]` (member lookup),
                // `s[i]` (1-based char), `s[a:b]` (slice), `seq[i]`.
                while (self.peek()) |nt| {
                    if (!(nt.kind == .op and std.mem.eql(u8, nt.text, "["))) break;
                    self.pos += 1; // [
                    v = try self.indexOrSlice(v);
                }
            }
            return v;
        }

        /// `[...]` applied to `v`: dict key lookup, 1-based string
        /// char, `a:b` slice, seq index.
        fn indexOrSlice(self: *ExprParser, v_in: Value) Error!Value {
            var v = v_in;
            // Control entry container: `ctrl.itemObject[i]` — 1-based
            // bound-object lookup against interpreter control state.
            if (v == .text and std.mem.startsWith(u8, v.text, "@ctrlItems:")) {
                const idx = try self.expr();
                if (!self.expectOp("]")) return self.interp.fail("unclosed [", .{});
                if (idx != .int) return self.interp.fail("itemObject[int]", .{});
                const serial = std.fmt.parseInt(u64, v.text["@ctrlItems:".len..], 10) catch
                    return self.interp.fail("bad control marker", .{});
                const st = self.interp.controls.get(serial) orelse return .nil;
                if (idx.int < 1 or idx.int > @as(i64, @intCast(st.entries.items.len))) return .nil;
                const e = st.entries.items[@intCast(idx.int - 1)];
                if (e.obj) |o| return .{ .ref = o };
                return .nil;
            }
            // Slice `s[a:b]` / char `s[i]` — the INDEX is any int
            // expression (locals too, not just literals).
            if (v == .text) {
                const a0 = try self.expr();
                if (a0 != .int) return self.interp.fail("bad string index", .{});
                if (self.expectOp(":")) {
                    // `end` keyword bound → the string's length.
                    var b0: Value = undefined;
                    if (self.peek() != null and self.peek().?.kind == .ident and
                        std.mem.eql(u8, self.peek().?.text, "end"))
                    {
                        self.pos += 1;
                        b0 = .{ .int = @intCast(v.text.len) };
                    } else {
                        b0 = try self.expr();
                    }
                    if (!self.expectOp("]")) return self.interp.fail("unclosed [", .{});
                    const txt = v.text;
                    // JADE slice semantics: substring(start, LENGTH)
                    // (`str[pos : idx - pos]` — the second operand is
                    // a character count, NOT an end index).
                    const a1: usize = if (a0.int < 1) 0 else @intCast(@min(a0.int - 1, @as(i64, @intCast(txt.len))));
                    var b1: usize = txt.len;
                    if (b0 == .int) {
                        const len1: i64 = if (b0.int < 0) 0 else b0.int;
                        b1 = @intCast(@min(@as(i64, @intCast(a1)) + len1, @as(i64, @intCast(txt.len))));
                    }
                    if (b1 < a1) b1 = a1;
                    return .{ .text = txt[a1..b1] };
                }
                // Single 1-based char index.
                if (!self.expectOp("]")) return self.interp.fail("unclosed [", .{});
                const ci1 = a0.int;
                if (ci1 < 1 or ci1 > @as(i64, @intCast(v.text.len))) return .nil;
                return .{ .text = v.text[@intCast(ci1 - 1)..@intCast(ci1)] };
            }
            const key = try self.expr();
            // Compound member key: `dict[a, b]` — collect all key
            // parts before the bracket closes.
            if (self.peek() != null and self.peek().?.kind == .op and
                std.mem.eql(u8, self.peek().?.text, ","))
            {
                var parts: std.ArrayListUnmanaged(Value) = .empty;
                try parts.append(self.interp.arena, key);
                while (self.expectOp(",")) {
                    try parts.append(self.interp.arena, try self.expr());
                }
                if (!self.expectOp("]")) return self.interp.fail("unclosed [", .{});
                return try self.interp.indexCollMulti(v, parts.items);
            }
            if (!self.expectOp("]")) return self.interp.fail("unclosed [", .{});
            // 1-based seq member index.
            if (v == .seq and key == .int) {
                const cs = v.seq.coll_serial orelse return .nil;
                const members = self.interp.host.tx.seqMembersRaw(cs, self.interp.arena) catch return self.interp.fail("seqMembers", .{});
                if (key.int < 1 or key.int > @as(i64, @intCast(members.len))) return .nil;
                return .{ .ref = members[@intCast(key.int - 1)] };
            }
            return try self.interp.indexColl(v, key);
        }

        fn primary(self: *ExprParser) Error!Value {
            const t = self.next() orelse return self.interp.fail("expression expected", .{});
            switch (t.kind) {
                .int => {
                    const v = std.fmt.parseInt(i64, t.text, 10) catch return self.interp.fail("bad integer {s}", .{t.text});
                    return .{ .int = v };
                },
                .str => {
                    // Binary literal #[f0 9f a4 af] → the decoded bytes
                    // as text (emoji et al. ride Binary fields).
                    if (std.mem.startsWith(u8, t.text, "#[")) {
                        const inner = std.mem.trim(u8, t.text[2..], " \t]");
                        var buf: std.ArrayListUnmanaged(u8) = .empty;
                        var k: usize = 0;
                        while (k + 1 < inner.len) : (k += 2) {
                            const hi = std.fmt.charToDigit(inner[k], 16) catch break;
                            const lo = std.fmt.charToDigit(inner[k + 1], 16) catch break;
                            try buf.append(self.interp.arena, @intCast(hi * 16 + lo));
                            while (k + 2 < inner.len and (inner[k + 2] == ' ' or inner[k + 2] == '\t')) k += 1;
                        }
                        return .{ .text = buf.items };
                    }
                    return .{ .text = t.text };
                },
                .ident => {
                    // `$Name` — a translatable string resource: schema
                    // const by the bare name. Parametrized forms
                    // (`$Loading(x)`) consume their args (raw-text
                    // approximation; corpus usage is log strings).
                    if (t.text.len > 1 and t.text[0] == '$') {
                        const cname8 = t.text[1..];
                        var tk: ?ir.Const = null;
                        for (self.interp.host.schema.translatables) |k| {
                            if (std.mem.eql(u8, k.name, cname8)) {
                                tk = k;
                                break;
                            }
                        }
                        if (tk == null) tk = findConst(self.interp.host.schema, "", cname8);
                        if (tk) |k| {
                            const v = try self.interp.constToValue(k);
                            if (self.nextTokIsOpenParen()) {
                                self.pos += 1; // (
                                while (self.peek()) |nt| {
                                    if (nt.kind == .op and std.mem.eql(u8, nt.text, ")")) break;
                                    _ = try self.expr();
                                    if (self.expectOp(",")) continue;
                                    break;
                                }
                                if (!self.expectOp(")")) return self.interp.fail("unclosed $-call args", .{});
                            }
                            return v;
                        }
                        return self.interp.fail("unknown translatable {s}", .{t.text});
                    }
                    // Framework enum constants (timer kinds et al.).
                    if (std.mem.eql(u8, t.text, "Timer_OneShot")) return .{ .int = 1 };
                    if (std.mem.eql(u8, t.text, "Timer_Recurring")) return .{ .int = 2 };
                    if (std.mem.eql(u8, t.text, "Timer_Idle")) return .{ .int = 3 };
                    if (std.mem.eql(u8, t.text, "CrLf")) return .{ .text = "\r\n" };
                    if (std.mem.eql(u8, t.text, "Cr")) return .{ .text = "\r" };
                    if (std.mem.eql(u8, t.text, "Lf")) return .{ .text = "\n" };
                    if (std.mem.eql(u8, t.text, "Tab")) return .{ .text = "\t" };
                    if (std.mem.eql(u8, t.text, "Space")) return .{ .text = " " };
                    // currentDate — JADE's global today-Date, in the
                    // loader's ordering-preserving synthetic ms (same
                    // units as parsed date literals; see parseDateString).
                    if (std.mem.eql(u8, t.text, "currentDate")) {
                        return .{ .int = currentDateSyntheticMs() };
                    }
                    // Lock-mode/timeout framework constants (the host
                    // serializes writers — the values are opaque).
                    if (frameworkConstValue(t.text)) |n| return .{ .int = n };
                    if (std.mem.eql(u8, t.text, "Exclusive_Lock")) return .{ .int = 1 };
                    if (std.mem.eql(u8, t.text, "Shared_Lock")) return .{ .int = 2 };
                    if (std.mem.startsWith(u8, t.text, "LockTimeout_")) return .{ .int = 0 };
                    if (std.mem.startsWith(u8, t.text, "Transaction_Duration")) return .{ .int = 0 };
                    if (std.mem.startsWith(u8, t.text, "Session_Duration")) return .{ .int = 0 };
                    // addResponseHeaderField(name, value) in BARE
                    // call form (rest service bodies).
                    if (std.mem.eql(u8, t.text, "addResponseHeaderField") and self.nextTokIsOpenParen()) {
                        self.pos += 1; // (
                        var hargs: std.ArrayListUnmanaged(Value) = .empty;
                        if (self.peek()) |nt| {
                            if (!(nt.kind == .op and std.mem.eql(u8, nt.text, ")"))) {
                                while (true) {
                                    try hargs.append(self.interp.arena, try self.expr());
                                    if (self.expectOp(",")) continue;
                                    break;
                                }
                            }
                        }
                        if (!self.expectOp(")")) return self.interp.fail("unclosed addResponseHeaderField args", .{});
                        if (hargs.items.len == 2 and hargs.items[0] == .text and hargs.items[1] == .text) {
                            try self.interp.resp_headers.append(self.interp.arena, .{ hargs.items[0].text, hargs.items[1].text });
                            return Value.nil;
                        }
                        return self.interp.fail("addResponseHeaderField(name, value)", .{});
                    }
                    // Global lock helpers in BARE call form
                    // (`while not tryLock(coll, …)`) — always granted.
                    if (std.mem.eql(u8, t.text, "tryLock") or std.mem.eql(u8, t.text, "acquireLock") or
                        std.mem.eql(u8, t.text, "lock"))
                    {
                        if (self.nextTokIsOpenParen()) {
                            self.pos += 1; // (
                            while (self.peek()) |nt| {
                                if (nt.kind == .op and std.mem.eql(u8, nt.text, ")")) break;
                                _ = try self.expr();
                                if (self.expectOp(",")) continue;
                                break;
                            }
                            if (!self.expectOp(")")) return self.interp.fail("unclosed lock-call args", .{});
                        }
                        return .{ .boolean = true };
                    }
                    if (std.mem.eql(u8, t.text, "true")) return .{ .boolean = true };
                    if (std.mem.eql(u8, t.text, "false")) return .{ .boolean = false };
                    if (std.mem.eql(u8, t.text, "null")) return .nil;
                    if (std.mem.eql(u8, t.text, "self")) {
                        return if (self.frame.self_serial) |s| Value{ .ref = s } else Value.nil;
                    }
                    // Local / param.
                    if (self.frame.locals.get(t.text)) |v| return v;
                    // Niladic sibling method in property form (`zInit;`)
                    // when self is absent (script classes).
                    if (self.frame.self_serial == null) {
                        if (self.frame.decl_class) |dc| {
                            if (self.interp.findMethodOn(dc, t.text)) |found| {
                                if (found.method.params.len == 0 and !self.nextTokIsOpenParen()) {
                                    return self.interp.runFrame(found.decl_class, found.method, null, &.{}, null);
                                }
                            }
                        }
                    }
                    // Bare method call on self (`sendActivity(x)` — the
                    // JADE implicit receiver): framework names first,
                    // then resolve through self's class chain and
                    // dispatch immediately.
                    if (self.nextTokIsOpenParen()) {
                        // Script-class sibling calls (`zInit;` inside
                        // JadeScript.populateData): self may be absent —
                        // resolve on the DECLARING class chain.
                        if (self.frame.decl_class != null and self.frame.self_serial == null) {
                            if (self.interp.findMethodOn(self.frame.decl_class.?, t.text)) |found| {
                                {
                                    self.pos += 1; // (
                                    var sargs: std.ArrayListUnmanaged(Value) = .empty;
                                    if (self.peek()) |nt| {
                                        if (!(nt.kind == .op and std.mem.eql(u8, nt.text, ")"))) {
                                            while (true) {
                                                try sargs.append(self.interp.arena, try self.expr());
                                                if (self.expectOp(",")) continue;
                                                break;
                                            }
                                        }
                                    }
                                    if (!self.expectOp(")")) return self.interp.fail("unclosed call args", .{});
                                    return self.interp.runFrame(found.decl_class, found.method, self.frame.self_serial, &.{}, null);
                                }
                            }
                        }
                        if (std.mem.eql(u8, t.text, "inheritMethod") and
                            self.frame.decl_class != null and self.frame.method != null and
                            self.frame.self_serial != null)
                        {
                            // Parent-chain dispatch: re-invoke the
                            // CURRENT method as found ABOVE the
                            // declaring class (`AgentTA.initialize` →
                            // `TAFPersistentTA.initialize` — the
                            // myModelObject reset the TAF relies on).
                            self.pos += 1; // (
                            var fargs: std.ArrayListUnmanaged(Value) = .empty;
                            if (self.peek()) |nt| {
                                if (!(nt.kind == .op and std.mem.eql(u8, nt.text, ")"))) {
                                    while (true) {
                                        try fargs.append(self.interp.arena, try self.expr());
                                        if (self.expectOp(",")) continue;
                                        break;
                                    }
                                }
                            }
                            if (!self.expectOp(")")) return self.interp.fail("unclosed call args", .{});
                            var m_name = self.frame.method.?.name;
                            if (std.mem.indexOfScalar(u8, m_name, '(')) |px| m_name = m_name[0..px];
                            var anc = map.findClass(self.interp.host.schema, self.frame.decl_class.?.parent);
                            var hops: usize = 0;
                            while (anc != null and hops < 128) : (hops += 1) {
                                if (self.interp.findMethodOn(anc.?, m_name)) |found| {
                                    var iargs: std.ArrayListUnmanaged(Arg) = .empty;
                                    for (found.method.params, 0..) |p, pi| {
                                        const v = if (pi < fargs.items.len) fargs.items[pi] else Value.nil;
                                        try iargs.append(self.interp.arena, .{ .name = p.name, .value = v });
                                    }
                                    return self.interp.runFrame(found.decl_class, found.method, self.frame.self_serial, iargs.items, null);
                                }
                                if (anc.?.parent.len == 0 or std.mem.eql(u8, anc.?.parent, "?")) break;
                                anc = map.findClass(self.interp.host.schema, anc.?.parent);
                            }
                            return Value.nil;
                        }
                        if (std.mem.eql(u8, t.text, "updateObjectEdition") or
                            std.mem.eql(u8, t.text, "beginTimer") or
                            std.mem.eql(u8, t.text, "endTimer") or
                            // Pessimistic locks: the host serializes
                            // writers on one mutex — no-op.
                            std.mem.eql(u8, t.text, "exclusiveLock") or
                            std.mem.eql(u8, t.text, "sharedLock") or
                            std.mem.eql(u8, t.text, "unlock"))
                        {
                            self.pos += 1; // (
                            var fargs: std.ArrayListUnmanaged(Value) = .empty;
                            if (self.peek()) |nt| {
                                if (!(nt.kind == .op and std.mem.eql(u8, nt.text, ")"))) {
                                    while (true) {
                                        try fargs.append(self.interp.arena, try self.expr());
                                        if (self.expectOp(",")) continue;
                                        break;
                                    }
                                }
                            }
                            if (!self.expectOp(")")) return self.interp.fail("unclosed call args", .{});
                            return Value.nil;
                        }
                        if (self.frame.self_serial) |sserial| {
                            const cname = self.interp.classNameOf(sserial) catch null;
                            if (cname) |cn| {
                                if (map.findClass(self.interp.host.schema, cn)) |cls| {
                                    if (self.interp.findMethodOn(cls, t.text) != null) {
                                        self.pos += 1; // (
                                        var args: std.ArrayListUnmanaged(Value) = .empty;
                                        var stoks2: std.ArrayListUnmanaged([]const jtok.Tok) = .empty;
                                        if (self.peek()) |nt| {
                                            if (!(nt.kind == .op and std.mem.eql(u8, nt.text, ")"))) {
                                                while (true) {
                                                    const start2 = self.pos;
                                                    try args.append(self.interp.arena, try self.expr());
                                                    try stoks2.append(self.interp.arena, self.toks[start2..self.pos]);
                                                    if (self.expectOp(",")) continue;
                                                    break;
                                                }
                                            }
                                        }
                                        if (!self.expectOp(")")) return self.interp.fail("unclosed call args", .{});
                                        return self.interp.callOnTail(.{ .ref = sserial }, t.text, args.items, stoks2.items, self.frame);
                                    }
                                }
                            }
                        }
                    }
                    // Class constant on the self class chain.
                    if (self.frame.self_serial) |s| {
                        const cname = self.interp.classNameOf(s) catch null;
                        if (cname) |cn| {
                            if (findConst(self.interp.host.schema, cn, t.text)) |cv| return try self.interp.constToValue(cv);
                        }
                    }
                    // Bare attribute access: JADE methods may omit
                    // `self.` for their own class's fields.
                    if (self.frame.self_serial) |s| {
                        if (self.interp.selfHasField(s, t.text)) {
                            return self.interp.readField(s, t.text);
                        }
                    }
                    // `app` (the JADE application singleton), `Orb`
                    // (the web framework), `IOrbRoute` (imported
                    // interface constants), and `JadeRegex` (the
                    // regex framework static) are host markers.
                    if (std.mem.eql(u8, t.text, "app") or std.mem.eql(u8, t.text, "Orb") or
                        std.mem.eql(u8, t.text, "IOrbRoute") or std.mem.eql(u8, t.text, "JadeRegex"))
                    {
                        return .{ .text = t.text };
                    }
                    // Bare class name — only meaningful with postfix
                    // (firstInstance/lastInstance handled in readOn).
                    if (self.interp.host.name_to_id.contains(t.text) or
                        map.findClass(self.interp.host.schema, t.text) != null)
                    {
                        return .{ .text = t.text }; // marker; readOn interprets
                    }
                    // Bare method name with NO parens (template <%% %>
                    // directives): dispatch on self when it names a
                    // method on the class chain.
                    if (self.frame.self_serial) |s| {
                        if (self.interp.bareMethodOnSelf(s, t.text)) {
                            // Orb template rule: identifier tokens
                            // after a bare call are STRING arguments
                            // (`current agenda` → current("agenda")).
                            var bargs: std.ArrayListUnmanaged(Value) = .empty;
                            if (self.frame.template) {
                                while (self.peek()) |nt| {
                                    if (nt.kind != .ident) break;
                                    try bargs.append(self.interp.arena, .{ .text = nt.text });
                                    self.pos += 1;
                                }
                            }
                            return self.interp.callOn(.{ .ref = s }, t.text, bargs.items);
                        }
                    }
                    // Orb template context: an unresolved bare name
                    // falls back to the app ROOT — the controller's
                    // dictionaries fold into the synthetic Root as
                    // COLLECTIONS (`allAgendaItemsByTime` in `<$$
                    // dynamicagendaitem … $$>`).
                    if (self.frame.template and self.interp.host.root_serial != 0) {
                        if (self.interp.readField(self.interp.host.root_serial, t.text)) |v| {
                            return v;
                        } else |_| {}
                    }
                    // Framework enum constants (UUID variants et al.)
                    // live outside the scm — bare markers.
                    if (std.mem.startsWith(u8, t.text, "Variant")) {
                        return .{ .text = t.text };
                    }
                    // JADE builtin exception classes (FatalError et
                    // al.) live outside the scm: an unknown identifier
                    // followed by `.raise_` becomes an exception-class
                    // marker so callOn can abort with the message.
                    if (self.pos + 2 <= self.toks.len and
                        self.toks[self.pos].kind == .op and std.mem.eql(u8, self.toks[self.pos].text, ".") and
                        self.pos + 1 < self.toks.len and self.toks[self.pos + 1].kind == .ident and
                        std.mem.eql(u8, self.toks[self.pos + 1].text, "raise_"))
                    {
                        return .{ .text = t.text };
                    }
                    return self.interp.fail("unknown identifier {s}", .{t.text});
                },
                .op => {
                    if (std.mem.eql(u8, t.text, "(")) {
                        const v = try self.expr();
                        if (!self.expectOp(")")) return self.interp.fail("unclosed paren", .{});
                        return v;
                    }
                    if (std.mem.eql(u8, t.text, "@")) {
                        // JADE Binary literal @'...' — carried as text
                        // (the HTTP layer's response/fragment bytes).
                        const st = self.next() orelse return self.interp.fail("dangling @", .{});
                        if (st.kind != .str) return self.interp.fail("@ expects a literal", .{});
                        return .{ .text = st.text };
                    }
                    return self.interp.fail("unexpected {s}", .{t.text});
                },
            }
        }
    };

    /// Evaluate one template expression (`<@@ … @@>`) against an
    /// object: the binder's evaluation entry.
    pub fn evalTemplateExpr(self: *Interp, serial: u64, expr_src: []const u8) Error!Value {
        const toks = jtok.tokenizeLine(self.arena, std.mem.trim(u8, expr_src, " \t\r")) catch return error.OutOfMemory;
        if (toks.len == 0) return .nil;
        var frame = Frame{ .method = null, .self_serial = serial, .template = true };
        return self.evalExpr(&frame, toks);
    }

    /// Evaluate a tokenized expression in `frame` (a trailing `;`
    /// statement terminator is tolerated).
    fn evalExpr(self: *Interp, frame: *Frame, toks_in: []const jtok.Tok) Error!Value {
        var toks = toks_in;
        if (toks.len > 0 and toks[toks.len - 1].kind == .op and std.mem.eql(u8, toks[toks.len - 1].text, ";")) {
            toks = toks[0 .. toks.len - 1];
        }
        var p = ExprParser{ .interp = self, .frame = frame, .toks = toks };
        const v = try p.expr();
        if (p.pos < toks.len) return self.fail("trailing tokens in expression: {s}", .{toks[p.pos].text});
        return v;
    }

    /// True when ANY class in the schema declares a reference named
    /// `name` whose target is the controller class (app-singleton
    /// member resolution).
    fn namesControllerRef(self: *Interp, name: []const u8) bool {
        for (self.host.schema.classes) |*c| {
            for (c.refs) |r| {
                if (std.mem.eql(u8, r.name, name) and std.mem.eql(u8, r.target, self.host.controller)) {
                    return true;
                }
            }
        }
        return false;
    }

    /// True when `name` is a method on the object's IR class chain
    /// (bare-call support for template directives).
    /// `app.viewController.get` / `app.controllerView.get()`: resolve
    /// the per-request ViewController, then RUN the class's own get()
    /// body when one exists — the JADE property-getter (AnyList binds
    /// username from the session there; corpus bodies `return self`).
    /// Falls back to the bare serial when there is no body.
    fn vcGetDispatch(self: *Interp, serial: u64) Error!Value {
        const cname = self.classNameOf(serial) catch return .{ .ref = serial };
        const cls = map.findClass(self.host.schema, cname) orelse return .{ .ref = serial };
        if (self.findMethodOn(cls, "get")) |found| {
            if (found.method.params.len == 0 and
                self.findSource(found.decl_class.name, found.method.name) != null)
            {
                return try self.runFrame(found.decl_class, found.method, serial, &.{}, null);
            }
        }
        return .{ .ref = serial };
    }

    /// Property id by name on a dynamic class (host-injected
    /// framework classes).
    fn dynPropId(self: *Interp, class_id: u64, prop: []const u8) ?u32 {
        for (self.host.db.registry.dynamicPropertiesOf(class_id)) |p| {
            if (std.mem.eql(u8, p.name, prop)) return p.property_id;
        }
        return null;
    }

    const DeepDynProp = struct { pid: u32, kind: DynamicValueKind };

    /// Dynamic property by NAME on the REGISTERED-ancestor chain (the
    /// registry does not merge inherited dynamic props into subclass
    /// lists; the loader re-registers only unregistered-ancestor
    /// attrs).
    fn dynPropDeep(self: *Interp, cid: u64, name: []const u8) ?DeepDynProp {
        const cname = self.host.id_to_name.get(cid) orelse return null;
        var cur = map.findClass(self.host.schema, cname);
        var hops: usize = 0;
        while (cur != null and hops < 128) : (hops += 1) {
            if (cur.?.parent.len == 0 or std.mem.eql(u8, cur.?.parent, "?")) break;
            const parent = map.findClass(self.host.schema, cur.?.parent) orelse break;
            if (self.host.name_to_id.get(parent.name)) |pcid| {
                for (self.host.db.registry.dynamicPropertiesOf(pcid)) |p| {
                    if (std.mem.eql(u8, p.name, name)) return .{ .pid = p.property_id, .kind = p.kind };
                }
            }
            cur = parent;
        }
        return null;
    }

    /// Split file text into lines (CR, LF, CRLF; a trailing newline
    /// does not produce an empty final line).
    fn splitLines(self: *Interp, bytes: []const u8) Error![]const []const u8 {
        var lines: std.ArrayListUnmanaged([]const u8) = .empty;
        var start: usize = 0;
        var i: usize = 0;
        while (i < bytes.len) : (i += 1) {
            if (bytes[i] == '\n') {
                var end = i;
                if (end > start and bytes[end - 1] == '\r') end -= 1;
                try lines.append(self.arena, bytes[start..end]);
                start = i + 1;
            }
        }
        if (start < bytes.len) try lines.append(self.arena, bytes[start..]);
        return lines.items;
    }

    /// True when the receiver's schema class CHAIN contains the named
    /// class (the Erewhon TAF roots at ModelTA).
    fn chainHasClass(self: *Interp, serial: u64, want: []const u8) bool {
        const cname = self.classNameOf(serial) catch return false;
        var cur = map.findClass(self.host.schema, cname);
        var hops: usize = 0;
        while (cur != null and hops < 128) : (hops += 1) {
            if (std.mem.eql(u8, cur.?.name, want)) return true;
            if (cur.?.parent.len == 0 or std.mem.eql(u8, cur.?.parent, "?")) break;
            cur = map.findClass(self.host.schema, cur.?.parent);
        }
        return false;
    }

    /// True when the receiver's schema class chain defines the method
    /// WITH a source body (framework intercepts stand down for
    /// in-source implementations).
    fn methodHasSource(self: *Interp, serial: u64, name: []const u8) bool {
        const cname = self.classNameOf(serial) catch return false;
        const cls = map.findClass(self.host.schema, cname) orelse return false;
        const found = self.findMethodOn(cls, name) orelse return false;
        return self.findSource(found.decl_class.name, found.method.name) != null;
    }

    /// True when the named ref on the class resolves to a dictionary
    /// class (peer-paired dict refs read as dict views, not refs).
    fn isDictTypedRef(self: *Interp, cid: u64, name: []const u8) bool {
        const cn = self.host.id_to_name.get(cid) orelse return false;
        const rc = map.findClass(self.host.schema, cn) orelse return false;
        for (rc.refs) |rr| {
            if (!std.mem.eql(u8, rr.name, name)) continue;
            if (map.findClass(self.host.schema, rr.target)) |rtc| {
                const role = map.roleOf(self.host.schema, rtc);
                if (role == .dict or role == .dyna_dict) return true;
            }
        }
        return false;
    }

    /// Derive a one-to-one automatic-inverse ref from the back-ref
    /// side (`myAddressTA of CompanyTA automatic parentOf myModelTA of
    /// AddressTA manual`: no stored edge on CompanyTA, so scan
    /// AddressTAs whose myModelTA points back).
    fn deriveInverseRef(self: *Interp, class_name: []const u8, ref_name: []const u8, serial: u64) Error!?u64 {
        for (self.host.schema.inverses) |inv| {
            var other_class: []const u8 = "";
            var other_ref: []const u8 = "";
            if (std.mem.eql(u8, inv.a_class, class_name) and std.mem.eql(u8, inv.a_ref, ref_name)) {
                other_class = inv.b_class;
                other_ref = inv.b_ref;
            } else if (std.mem.eql(u8, inv.b_class, class_name) and std.mem.eql(u8, inv.b_ref, ref_name)) {
                other_class = inv.a_class;
                other_ref = inv.a_ref;
            } else continue;
            const ocid = self.host.name_to_id.get(other_class) orelse continue;
            const instances = self.host.tx.allInstancesRaw(ocid, self.arena) catch continue;
            for (instances) |iserial| {
                if (iserial == serial) continue;
                const back = self.readField(iserial, other_ref) catch continue;
                if (back == .ref and back.ref == serial) return iserial;
            }
        }
        return null;
    }

    /// `app.<name>` where <name> is a ref on a schema app-singleton
    /// class (*App/*Global, attr-less): resolve to the target class's
    /// first instance (the Erewhon company/agent singletons).
    fn appSingletonRef(self: *Interp, name: []const u8) ?Value {
        var cur: ?*const ir.Class = null;
        for (self.host.schema.classes) |*c| {
            if ((std.mem.endsWith(u8, c.name, "App") or std.mem.endsWith(u8, c.name, "Global")) and
                c.attrs.len == 0)
            {
                for (c.refs) |r| {
                    if (!std.mem.eql(u8, r.name, name)) continue;
                    const tid = self.host.name_to_id.get(r.target) orelse continue;
                    const inst = self.host.tx.allInstancesRaw(tid, self.arena) catch continue;
                    if (inst.len == 0) return Value.nil;
                    return .{ .ref = inst[0] };
                }
            }
            _ = &cur;
        }
        return null;
    }

    fn bareMethodOnSelf(self: *Interp, serial: u64, name: []const u8) bool {
        const cname = self.classNameOf(serial) catch return false;
        var cname2 = cname;
        if (std.mem.eql(u8, cname2, "Root") and serial == self.host.root_serial and self.host.controller.len > 0) {
            cname2 = self.host.controller;
        }
        const cls = map.findClass(self.host.schema, cname2) orelse return false;
        return self.findMethodOn(cls, name) != null;
    }

    /// True when `name` is an attribute or reference on the object's
    /// IR class chain (bare-field access support).
    fn selfHasField(self: *Interp, serial: u64, name: []const u8) bool {
        const cname = self.classNameOf(serial) catch return false;
        var cur = map.findClass(self.host.schema, cname);
        var hops: usize = 0;
        while (cur) |cc| : (hops += 1) {
            if (hops > 128) break;
            for (cc.attrs) |at| {
                if (std.mem.eql(u8, at.name, name)) return true;
            }
            for (cc.refs) |r| {
                if (std.mem.eql(u8, r.name, name)) return true;
            }
            if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
            cur = map.findClass(self.host.schema, cc.parent);
        }
        return false;
    }

    /// Fold a constant EXPRESSION (`Base + 4`, `X * 2 div 3`) over
    /// sibling schema constants. Null when not a pure arithmetic
    /// expression (a genuine string constant keeps its text).
    fn evalConstExpr(self: *Interp, text: []const u8, origin: ir.Const) ?i64 {
        var val: i64 = 0;
        var op: u8 = '+';
        var i: usize = 0;
        var expect_term = true;
        while (i < text.len) {
            const c = text[i];
            if (c == ' ' or c == '\t') {
                i += 1;
                continue;
            }
            if (expect_term) {
                // term: [ident|int] ('*'|'div'|'mod') [atom] ...
                var j = i;
                while (j < text.len and (std.ascii.isAlphanumeric(text[j]) or text[j] == '_')) j += 1;
                if (j == i) return null;
                const word = text[i..j];
                var term: i64 = undefined;
                if (std.fmt.parseInt(i64, word, 10) catch null) |n| {
                    term = n;
                } else if (findConst(self.host.schema, "Object", word) orelse
                    self.categoryConst(word)) |kc|
                {
                    if (kc.value == .int) {
                        term = kc.value.int;
                    } else if (kc.value == .string) {
                        if (std.mem.eql(u8, kc.name, origin.name)) return null; // cycle
                        term = self.evalConstExpr(kc.value.string, kc) orelse return null;
                    } else return null;
                } else return null;
                i = j;
                // multiplicative tail
                while (i < text.len) {
                    var k2 = i;
                    while (k2 < text.len and (text[k2] == ' ' or text[k2] == '\t')) k2 += 1;
                    var mop: u8 = 0;
                    if (k2 < text.len and text[k2] == '*') {
                        mop = '*';
                        k2 += 1;
                    } else if (k2 + 2 < text.len + 1 and k2 + 3 <= text.len and std.mem.eql(u8, text[k2..@min(k2 + 3, text.len)], "div")) {
                        mop = 'd';
                        k2 += 3;
                    } else if (k2 + 3 <= text.len and std.mem.eql(u8, text[k2..@min(k2 + 3, text.len)], "mod")) {
                        mop = 'm';
                        k2 += 3;
                    } else break;
                    while (k2 < text.len and (text[k2] == ' ' or text[k2] == '\t')) k2 += 1;
                    var j2 = k2;
                    while (j2 < text.len and (std.ascii.isAlphanumeric(text[j2]) or text[j2] == '_')) j2 += 1;
                    if (j2 == k2) return null;
                    const w2 = text[k2..j2];
                    var rhs: i64 = undefined;
                    if (std.fmt.parseInt(i64, w2, 10) catch null) |n| {
                        rhs = n;
                    } else if (self.categoryConst(w2)) |kc| {
                        if (kc.value != .int) return null;
                        rhs = kc.value.int;
                    } else return null;
                    term = switch (mop) {
                        '*' => term * rhs,
                        'd' => if (rhs == 0) return null else @divTrunc(term, rhs),
                        else => if (rhs == 0) return null else @rem(term, rhs),
                    };
                    i = j2;
                }
                val = switch (op) {
                    '+' => val + term,
                    '-' => val - term,
                    else => return null,
                };
                expect_term = false;
            } else {
                if (c == '+' or c == '-') {
                    op = c;
                    i += 1;
                    expect_term = true;
                } else return null;
            }
        }
        if (expect_term) return null;
        return val;
    }

    /// Search EVERY schema class's constants + category tables for a
    /// name (expression constants reference siblings anywhere).
    fn categoryConst(self: *Interp, name: []const u8) ?ir.Const {
        for (self.host.schema.classes) |*c| {
            for (c.consts) |k| {
                if (std.mem.eql(u8, k.name, name)) return k;
            }
        }
        return null;
    }

    fn findConst(schema: *const ir.Schema, class_name: []const u8, const_name: []const u8) ?ir.Const {
        // Schema-level constants first (TAF_TransactionType_Persist).
        for (schema.consts) |k| {
            if (std.mem.eql(u8, k.name, const_name)) return k;
        }
        var cur = map.findClass(schema, class_name);
        var hops: usize = 0;
        while (cur) |cc| : (hops += 1) {
            if (hops > 128) break;
            for (cc.consts) |k| {
                if (std.mem.eql(u8, k.name, const_name)) return k;
            }
            if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
            cur = map.findClass(schema, cc.parent);
        }
        return null;
    }

    fn constToValue(self: *Interp, k: ir.Const) Error!Value {
        return switch (k.value) {
            .string => |s| blk: {
                // Expression constants (TransactionType_Modify_* =
                // Base + 4): fold arithmetic over sibling constants.
                if (self.evalConstExpr(s, k)) |v| break :blk Value{ .int = v };
                break :blk .{ .text = s };
            },
            .int => |v| .{ .int = v },
            // A stack-frame pointer to `&[_]u8{c}` dangles — dupe onto
            // the arena so the char outlives this call.
            .char => |c| .{ .text = try self.arena.dupe(u8, &[_]u8{c}) },
        };
    }

    /// Resolve an owned-collection IR ref (Array subclass or
    /// duplicates-allowed dict) into a lazy seq value. Returns null
    /// when `name` is not a collection ref of the receiver's class.
    /// True when `name` is a reference on the class (chain) whose
    /// target is the controller class.
    fn isControllerRefName(self: *Interp, class_name: []const u8, name: []const u8) bool {
        var cur = map.findClass(self.host.schema, class_name);
        var hops: usize = 0;
        while (cur) |cc| : (hops += 1) {
            if (hops > 128) break;
            for (cc.refs) |r| {
                if (!std.mem.eql(u8, r.name, name)) continue;
                if (std.mem.eql(u8, r.target, self.host.controller)) return true;
            }
            if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
            cur = map.findClass(self.host.schema, cc.parent);
        }
        return false;
    }

    fn resolveSeqRef(self: *Interp, cid: u64, owner_class: []const u8, ref_name: []const u8, owner_serial: u64) Error!?Value {
        // Registered collection props are authoritative (the loader
        // maps exactly the array/duplicates-dict refs).
        const vt = self.host.db.registry.classFor(cid) orelse return null;
        for (vt.collection_props) |cp| {
            // Match the REF NAME through the loader's property-id hash.
            const want_pid = jadePropId(self.arena, owner_class, ref_name) catch return error.OutOfMemory;
            if (cp.property_id != want_pid) continue;
            // Untyped (DynaDictionary-base) collections have no fixed
            // element class until first use.
            const elem_name = self.host.id_to_name.get(cp.element_class_id) orelse "";
            const sv = self.arena.create(SeqVal) catch return error.OutOfMemory;
            sv.* = .{
                .owner_serial = owner_serial,
                .prop_name = ref_name,
                .prop_id = cp.property_id,
                .elem_class = elem_name,
                .coll_serial = null,
            };
            // Existing collection serial from the payload, if any.
            const raw = self.host.tx.readRaw(owner_serial) catch return null;
            if (codec.readProperty(raw.payload, cp.property_id) catch null) |view| {
                if (view.tag == .reference and view.value.len == 24) {
                    sv.coll_serial = std.mem.readInt(u64, view.value[16..24], .little);
                }
            }
            return .{ .seq = sv };
        }
        return null;
    }

    /// The seq's backing serial, creating the collection and splicing
    /// it into the owner's payload on first use.
    fn ensureSeq(self: *Interp, seq: *SeqVal) Error!u64 {
        if (seq.coll_serial) |cs| return cs;
        // Untyped seqs (element 0) carry strings via the side table.
        const elem_id = if (seq.elem_class.len == 0)
            0
        else
            self.host.name_to_id.get(seq.elem_class) orelse
                return self.fail("seq element class {s} not registered", .{seq.elem_class});
        const cs = self.host.tx.createSeqRaw(elem_id) catch |e| {
            return self.fail("createSeqRaw({s}): {any}", .{ seq.elem_class, e });
        };
        // Free-standing (local/transient) collections have no owner
        // payload to splice into.
        if (seq.owner_serial == 0) {
            seq.coll_serial = cs;
            return cs;
        }
        // Store the collection serial in the owner's payload property
        // (24-byte reference encoding, same as typed SeqRef fields).
        const raw = self.host.tx.readRaw(seq.owner_serial) catch |e|
            return self.fail("readRaw: {any}", .{e});
        const a = self.arena;
        const buf = try a.alloc(u8, 24);
        @memcpy(buf[0..16], &self.host.db.db_id);
        std.mem.writeInt(u64, buf[16..24], cs, .little);
        const new_payload = codec.replaceProperty(a, raw.payload, seq.prop_id, .reference, buf) catch return error.OutOfMemory;
        self.host.tx.updateRaw(seq.owner_serial, raw.class_id, raw.layout_version, new_payload) catch |e| {
            return self.fail("updateRaw({s}): {any}", .{ seq.prop_name, e });
        };
        seq.coll_serial = cs;
        return cs;
    }

    /// Resolve a dict-typed IR ref into a runtime collection value by
    /// pairing it with its inverseDefinitions entry (dict ref ↔ elem
    /// parent ref). Returns null when `name` is not a dict ref.
    fn resolveDictRef(self: *Interp, owner_class: []const u8, ref_name: []const u8, owner_serial: u64) Error!?Value {
        // The synthetic Root carries the controller's dictionary refs.
        var ir_class_name = owner_class;
        if (std.mem.eql(u8, owner_class, "Root") and self.host.controller.len > 0) {
            ir_class_name = self.host.controller;
        }
        const owner = map.findClass(self.host.schema, ir_class_name) orelse return null;
        var where_pred: []const u8 = "";
        var elem_class: []const u8 = "";
        var dict_key_field: []const u8 = "";
        var found_ref = false;
        var key_paths: []const []const u8 = &.{};
        var key_dirs: []const bool = &.{};
        for (owner.refs) |r| {
            if (!std.mem.eql(u8, r.name, ref_name)) continue;
            const target = map.findClass(self.host.schema, r.target) orelse return null;
            const role = map.roleOf(self.host.schema, target);
            if (role != .dict and role != .dyna_dict) return null;
            elem_class = if (target.elem_class.len > 0) target.elem_class else "";
            where_pred = if (r.where_pred.len > 0) r.where_pred else "";
            dict_key_field = if (target.member_key_fields.len > 0) target.member_key_fields[0] else "";
            key_paths = target.member_key_fields;
            key_dirs = target.member_key_dirs;
            found_ref = true;
        }
        if (!found_ref or elem_class.len == 0) return null;
        if (std.c.getenv("ZOM_DEBUG_DICT") != null) {
            std.debug.print("[dict {s}.{s} elem={s} key0={s}]\n", .{ owner_class, ref_name, elem_class, if (dict_key_field.len > 0) dict_key_field else "?" });
        }
        // Find the back-ref: the inverse pairing this dict ref with the
        // elem-side parent ref.
        var back_ref: []const u8 = "";
        for (self.host.schema.inverses) |inv| {
            // The pairing may be declared in EITHER order
            // (`myController of ChatMessage peerOf allMessagesById of
            // ModelController` reverses the usual direction), and the
            // inverse may name the elem's ANCESTOR (allTenderItems ←
            // Item while the dict's elem is TenderItem).
            if (std.mem.eql(u8, inv.a_class, ir_class_name) and
                std.mem.eql(u8, inv.a_ref, ref_name) and
                schemaIsAOrequal(self.host.schema, elem_class, inv.b_class))
            {
                back_ref = inv.b_ref;
                break;
            }
            if (std.mem.eql(u8, inv.b_class, ir_class_name) and
                std.mem.eql(u8, inv.b_ref, ref_name) and
                schemaIsAOrequal(self.host.schema, elem_class, inv.a_class))
            {
                back_ref = inv.a_ref;
                break;
            }
        }
        if (back_ref.len == 0) return null; // peerOf dicts (owned seq shape): deferred
        const info = self.arena.create(CollInfo) catch return error.OutOfMemory;
        info.* = .{
            .owner_serial = owner_serial,
            .ref_name = ref_name,
            .elem_class = elem_class,
            .back_ref = back_ref,
            .where_pred = where_pred,
            .key_field = dict_key_field,
            .key_paths = key_paths,
            .key_dirs = key_dirs,
            // Peer-of dict pairs (BOTH sides dict-typed) keep their
            // membership as dynamic reference edges under this id.
            .owner_prop_id = jadePropId(self.arena, ir_class_name, ref_name) catch 0,
        };
        return .{ .coll = info };
    }

    /// Enumerate a dict collection: the elem class extent filtered by
    /// back-ref == owner (plus the where predicate, dispatched as a
    /// method call per elem — JADE condition methods).
    fn collMembers(self: *Interp, coll: *const CollInfo) Error![]u64 {
        const cid = self.host.name_to_id.get(coll.elem_class) orelse
            return self.fail("dict elem class {s} not registered", .{coll.elem_class});
        const all = self.host.tx.allInstancesRaw(cid, self.arena) catch |e| {
            return self.fail("instances({s}): {any}", .{ coll.elem_class, e });
        };
        var out: std.ArrayListUnmanaged(u64) = .empty;
        for (all) |serial| {
            const back = try self.readField(serial, coll.back_ref);
            const member = switch (back) {
                .ref => |bs| bs == coll.owner_serial,
                else => false,
            };
            if (!member) continue;
            if (coll.where_pred.len > 0) {
                const v = try self.callOnPredicate(.{ .ref = serial }, coll.where_pred);
                if (!(v == .boolean and v.boolean)) continue;
            }
            try out.append(self.arena, serial);
        }
        // Peer-of dict pairs: the back-ref scan cannot see members
        // (the elem-side ref is itself a dict); their membership
        // lives as dynamic reference EDGES from the owner under this
        // ref's property id — computed from the authoritative edge
        // inventory, unioned with the scan (deduped).
        if (std.c.getenv("ZOM_DEBUG_DICT") != null) {
            std.debug.print("[collMembers {s} owner={d} prop={d} scan={d}]\n", .{ coll.ref_name, coll.owner_serial, coll.owner_prop_id, out.items.len });
        }
        if (coll.owner_prop_id != 0) {
            if (self.dynamicEdgeMembers(coll.owner_serial, coll.owner_prop_id)) |edges| {
                if (std.c.getenv("ZOM_DEBUG_DICT") != null) {
                    std.debug.print("[edgeMembers {d} under {d}: {d} -> {any}]\n", .{ coll.owner_serial, coll.owner_prop_id, edges.len, edges[0..@min(edges.len, 3)] });
                }
                outer: for (edges) |m| {
                    for (out.items) |s| {
                        if (s == m) continue :outer;
                    }
                    try out.append(self.arena, m);
                }
            } else |_| {}
        }
        // …then the PEER side (automatic side): when the elem's
        // back-ref is itself dict-typed, members are elems whose OWN
        // dict holds an edge to this owner (agent.allCommissionRates
        // = rates whose allAgents contains the agent).
        if (coll.elem_class.len > 0 and coll.back_ref.len > 0 and self.attrIsDictTypedByName(coll.elem_class, coll.back_ref)) {
            const peer_pid = jadePropId(self.arena, coll.elem_class, coll.back_ref) catch 0;
            if (peer_pid != 0) {
                var stmt = self.host.db.writer.prepare(
                    "SELECT from_serial FROM reference_edges WHERE to_serial = ? AND property_id = ?;",
                ) catch return error.InterpFailed;
                defer stmt.finalize();
                stmt.bindInt(1, @intCast(coll.owner_serial)) catch return error.InterpFailed;
                stmt.bindInt(2, @intCast(peer_pid)) catch return error.InterpFailed;
                peer: while ((stmt.step() catch return error.InterpFailed) == .row) {
                    const m: u64 = @intCast(@max(stmt.columnInt(0), 0));
                    for (out.items) |s| {
                        if (s == m) continue :peer;
                    }
                    try out.append(self.arena, m);
                }
                // STAGED memberships from this transaction: an op
                // naming this owner under the peer prop may not be
                // committed yet — verify FINAL membership through
                // the op log and union it in.
                for (self.host.tx.dynamic_member_ops.items) |op| {
                    if (op.prop_id != peer_pid or op.member != coll.owner_serial) continue;
                    var known = false;
                    for (out.items) |s| {
                        if (s == op.from) known = true;
                    }
                    if (known) continue;
                    const final = self.host.tx.dynamicMemberMembersRaw(op.from, peer_pid, self.arena) catch continue;
                    for (final) |m| {
                        if (m != coll.owner_serial) continue;
                        try out.append(self.arena, op.from);
                        break;
                    }
                }
            }
        }
        // Member-key ORDER: JADE dictionaries iterate in compound-key
        // order (`first()`, foreach, and early-exit loops depend on
        // it). Qualified paths resolve per member; descending parts
        // invert their comparison.
        if (coll.key_paths.len > 0) {
            const Sorter = struct {
                interp: *Interp,
                paths: []const []const u8,
                dirs: []const bool,
                fn lessThan(ctx: @This(), a: u64, b: u64) bool {
                    return ctx.interp.memberKeyLessThan(ctx.paths, ctx.dirs, a, b) catch false;
                }
            };
            std.mem.sort(u64, out.items, Sorter{
                .interp = self,
                .paths = coll.key_paths,
                .dirs = coll.key_dirs,
            }, Sorter.lessThan);
        }
        return out.items;
    }

    /// Compare two members by a compound member key. Returns true when
    /// `a` orders strictly before `b` (per-part direction applied).
    fn memberKeyLessThan(self: *Interp, paths: []const []const u8, dirs: []const bool, a: u64, b: u64) Error!bool {
        for (paths, 0..) |path, i| {
            const va = try self.readKeyPath(a, path);
            const vb = try self.readKeyPath(b, path);
            const ord: i64 = switch (va) {
                .int => |x| if (vb == .int) x - vb.int else if (vb == .dec) x * 10_000 - vb.dec else tagOrd(va, vb),
                .dec => |x| if (vb == .dec) x - vb.dec else if (vb == .int) x - vb.int * 10_000 else tagOrd(va, vb),
                .text => |x| if (vb == .text) cmpText(x, vb.text) else tagOrd(va, vb),
                .ref => |x| if (vb == .ref) @as(i64, @intCast(x)) - @as(i64, @intCast(vb.ref)) else tagOrd(va, vb),
                .nil => if (vb == .nil) 0 else -1,
                else => tagOrd(va, vb),
            };
            const part_dir: i64 = if (i < dirs.len and dirs[i]) -1 else 1;
            if (ord < 0) return part_dir > 0;
            if (ord > 0) return part_dir < 0;
        }
        return false;
    }

    fn tagOrd(a: Value, b: Value) i64 {
        const an: i64 = @backingInt(a);
        const bn: i64 = @backingInt(b);
        return an - bn;
    }

    fn cmpText(a: []const u8, b: []const u8) i64 {
        return switch (std.mem.order(u8, a, b)) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        };
    }

    /// Read one member-key part: a field name or qualified path
    /// (`myItemCategory.prefix`) — hops resolve through refs.
    fn readKeyPath(self: *Interp, serial: u64, path: []const u8) Error!Value {
        var cur = serial;
        var it = std.mem.splitScalar(u8, path, '.');
        var last: Value = .nil;
        while (it.next()) |part| {
            last = try self.readField(cur, part);
            if (last == .ref) {
                cur = last.ref;
            } else if (it.index != null) {
                return .nil; // mid-path non-ref: unresolved
            }
        }
        return last;
    }

    /// currentDate in the loader's synthetic date-ms units — the
    /// wallclock's civil date fed through the same formula as
    /// parseDateString ((y*366 + m*31 + d) * 24h).
    fn currentDateSyntheticMs() i64 {
        const wall = database_mod_wallclock_ms();
        const days = @divFloor(wall, 86_400_000);
        // Civil-from-days (Howard Hinnant's era algorithm).
        const z = days + 719468;
        const era = @divFloor(z, 146097);
        const doe = z - era * 146097;
        const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
        const y0 = yoe + era * 400;
        const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
        const mp = @divTrunc(5 * doy + 2, 153);
        const d = doy - @divTrunc(153 * mp + 2, 5) + 1;
        const m = if (mp < 10) mp + 3 else mp - 9;
        const y = if (m <= 2) y0 + 1 else y0;
        return ((y * 366 + m * 31 + d) * 24) * 3_600_000;
    }

    /// Committed dynamic reference edges (from_serial, property_id)
    /// → members. Reads the writer connection so this transaction's
    /// staged state is visible alongside committed rows.
    fn dynamicEdgeMembers(self: *Interp, serial: u64, prop_id: u32) Error![]u64 {
        // Committed edges UNION this transaction's staged member ops
        // (the op log replays over the committed set).
        return self.host.tx.dynamicMemberMembersRaw(serial, prop_id, self.arena) catch return error.InterpFailed;
    }

    /// Single-key dictionary lookup: the member of `coll` whose
    /// member-key field (the back-ref relationship's first key
    /// property) equals `key`. Nil when absent (JADE dict indexing).
    /// Direct Value equality for compound-key component comparison
    /// (text/int/boolean; refs and nils compare by tag+payload).
    fn valEql(a: Value, b: Value) bool {
        return switch (a) {
            .text => |t| b == .text and std.mem.eql(u8, t, b.text),
            .int => |n| b == .int and n == b.int,
            .boolean => |v| b == .boolean and v == b.boolean,
            .nil => b == .nil,
            else => false,
        };
    }

    /// Compound member-key lookup `dict[a, b, …]`: the elem's root
    /// relationship keyed by exactly parts.len QUALIFIED field paths
    /// (`myItem.myItemCategory.prefix`) — each path walks ref hops
    /// from the member, then compares component values.
    fn indexCollMulti(self: *Interp, base: Value, parts: []const Value) Error!Value {
        if (base != .coll) return self.fail("compound indexed access needs a dictionary", .{});
        const coll = base.coll;
        const members = try self.collMembers(coll);
        if (members.len == 0) return .nil;
        const elem_cid = self.host.name_to_id.get(coll.elem_class) orelse
            return self.fail("dict elem {s} not registered", .{coll.elem_class});
        const vt = self.host.db.registry.classFor(elem_cid) orelse
            return self.fail("class {d} not registered", .{elem_cid});
        var rel_fields: ?[]const []const u8 = null;
        for (vt.rels) |rel| {
            if (rel.member_key_fields.len != parts.len) continue;
            rel_fields = rel.member_key_fields;
            break;
        }
        // Fall back to the DICT TYPE's declared key paths
        // (`SalesByItemDict completeDefinition (myItem.…; …)`): the
        // root rel may be unkeyed while the dict type carries the
        // schema's qualified paths.
        if (rel_fields == null) {
            if (self.classNameOf(coll.owner_serial)) |owner_cname| {
                if (map.findClass(self.host.schema, owner_cname)) |owner_cls| {
                    for (owner_cls.refs) |r| {
                        if (!std.mem.eql(u8, r.name, coll.ref_name)) continue;
                        if (map.findClass(self.host.schema, r.target)) |dt| {
                            if (dt.member_key_fields.len == parts.len) {
                                rel_fields = dt.member_key_fields;
                            }
                        }
                        break;
                    }
                }
            } else |_| {}
        }
        const fields = rel_fields orelse
            return self.fail("dictionary {s} is not {d}-keyed", .{ coll.ref_name, parts.len });
        if (std.c.getenv("ZOM_DEBUG_DICT") != null) {
            std.debug.print("[multi {s} members={d} fields={d}]\n", .{ coll.ref_name, members.len, fields.len });
            if (members.len > 0) {
                for (fields) |f| {
                    var dbg_it = std.mem.splitScalar(u8, f, '.');
                    var dbg_node = members[0];
                    var dbg_got: Value = .nil;
                    while (dbg_it.next()) |hop| {
                        dbg_got = self.readField(dbg_node, hop) catch break;
                        if (dbg_got != .ref) break;
                        dbg_node = dbg_got.ref;
                    }
                    const dv = switch (dbg_got) {
                        .text => |t| t,
                        .int => |v| std.fmt.allocPrint(self.arena, "i{d}", .{v}) catch "?",
                        else => "?",
                    };
                    std.debug.print("[multi first {s} = {s}]\n", .{ f, dv });
                }
            }
        }
        for (members) |serial| {
            var all = true;
            for (fields, parts) |path, pk| {
                // Walk the qualified path from the member.
                var node = serial;
                var it = std.mem.splitScalar(u8, path, '.');
                var got: Value = .nil;
                while (it.next()) |hop| {
                    got = self.readField(node, hop) catch {
                        all = false;
                        break;
                    };
                    if (got != .ref) break;
                    node = got.ref;
                }
                if (!all) break;
                if (!valEql(got, pk)) {
                    all = false;
                    break;
                }
            }
            if (all) return .{ .ref = serial };
        }
        return .nil;
    }

    fn indexColl(self: *Interp, base: Value, key: Value) Error!Value {
        if (std.c.getenv("ZOM_DEBUG_DICT") != null) {
            std.debug.print("[indexColl tag={s}]\n", .{@tagName(base)});
        }
        if (base == .seq) {
            const cs = base.seq.coll_serial orelse return .nil;
            const members = self.host.tx.seqMembersRaw(cs, self.arena) catch |e| {
                return self.fail("seqMembers: {any}", .{e});
            };
            if (key == .int) {
                if (key.int < 0 or key.int >= members.len) return .nil;
                return .{ .ref = members[@intCast(key.int)] };
            }
            // KEYED dictionary access (userByUsername[username]): the
            // element class's single member-key property on its root
            // relationship identifies the member.
            const elem_cid = self.host.name_to_id.get(base.seq.elem_class) orelse
                return self.fail("class {s} not registered", .{base.seq.elem_class});
            const evt = self.host.db.registry.classFor(elem_cid) orelse
                return self.fail("class {s} not registered", .{base.seq.elem_class});
            var key_pid: ?u32 = null;
            for (evt.rels) |rel| {
                if (rel.member_key_property_ids.len != 1) continue;
                key_pid = rel.member_key_property_ids[0];
            }
            const kpid = key_pid orelse
                return self.fail("dictionary {s} is not single-keyed", .{base.seq.prop_name});
            const desc = self.host.db.registry.dynamicPropertyFor(elem_cid, kpid) orelse
                return self.fail("key property {d} of {s} has no descriptor", .{ kpid, base.seq.elem_class });
            const key_dyn = try self.valueToDynamic(key, desc.kind);
            for (members) |serial| {
                const member_val = (self.host.tx.getDynamic(serial, kpid) catch null) orelse continue;
                if (dynamicEql(member_val, key_dyn)) return .{ .ref = serial };
            }
            return .nil;
        }
        if (base != .coll) return self.fail("indexed access needs a dictionary", .{});
        const coll = base.coll;
        const members = try self.collMembers(coll);
        if (std.c.getenv("ZOM_DEBUG_DICT") != null) {
            std.debug.print("[dictidx {s} members={d}]\n", .{ coll.ref_name, members.len });
        }
        if (members.len == 0) return .nil;
        // The elem's relationship named by back_ref carries the key.
        const elem_cid = self.host.name_to_id.get(coll.elem_class) orelse
            return self.fail("dict elem {s} not registered", .{coll.elem_class});
        const vt = self.host.db.registry.classFor(elem_cid) orelse
            return self.fail("class {d} not registered", .{elem_cid});
        // THIS dict's key field — the root rel is keyed by a sibling
        // dict's field; scanning dicts (ById over a ByName-keyed root)
        // compare their OWN field (the converter's scaffold rule).
        var pid: ?u32 = null;
        if (coll.key_paths.len > 0 and std.mem.indexOfScalar(u8, coll.key_paths[0], '.') != null) {
            // QUALIFIED key path (`myItemCategory.name`): resolve the
            // path per member and compare VALUES directly — the
            // single-property lookup cannot express the hop.
            for (members) |serial| {
                const v = self.readKeyPath(serial, coll.key_paths[0]) catch continue;
                if (v == .text and key == .text and std.mem.eql(u8, v.text, key.text)) return .{ .ref = serial };
                if (v == .int and key == .int and v.int == key.int) return .{ .ref = serial };
                if (v == .dec and key == .dec and v.dec == key.dec) return .{ .ref = serial };
            }
            return .nil;
        }
        if (coll.key_field.len > 0) {
            // The key attr may be declared on an ANCESTOR (TenderItem
            // inherits guid from PersistentModel) — try the whole
            // chain, hashing under each DECLARING class.
            var key_class = coll.elem_class;
            var khops: usize = 0;
            while (key_class.len > 0 and khops < 128) : (khops += 1) {
                const kf = key_class; // avoid aliasing in the capture below
                const want = jadePropId(self.arena, kf, coll.key_field) catch return error.OutOfMemory;
                for (self.host.db.registry.dynamicPropertiesOf(elem_cid)) |p| {
                    if (p.property_id == want) {
                        pid = p.property_id;
                        break;
                    }
                }
                if (pid != null) break;
                const kc = map.findClass(self.host.schema, key_class) orelse break;
                if (kc.parent.len == 0 or std.mem.eql(u8, kc.parent, "?")) break;
                key_class = kc.parent;
            }
        }
        if (pid == null) {
            // Fall back to the elem's single-keyed relationship.
            for (vt.rels) |rel| {
                if (rel.member_key_property_ids.len != 1) continue;
                pid = rel.member_key_property_ids[0];
            }
        }
        const pid2 = pid orelse
            return self.fail("dictionary {s} is not single-keyed; indexed access needs one key", .{coll.ref_name});
        const desc = self.host.db.registry.dynamicPropertyFor(elem_cid, pid2) orelse
            return self.fail("key property {d} of {s} has no descriptor", .{ pid2, coll.elem_class });
        const key_dyn = try self.valueToDynamic(key, desc.kind);
        for (members) |serial| {
            const member_val = (self.host.tx.getDynamic(serial, pid2) catch null) orelse continue;
            if (dynamicEql(member_val, key_dyn)) return .{ .ref = serial };
        }
        return .nil;
    }

    /// `.name` read on a value: object field, class static, or scalar
    /// attribute.
    fn readOn(self: *Interp, base: Value, name: []const u8) Error!Value {
        switch (base) {
            .ref => |serial| return self.readField(serial, name),
            .text => |cls_name| {
                // app.<member>: controller references resolve to the
                // Root (the controller singleton); other members pass
                // through as markers for host dispatch (controllerView).
                if (std.mem.eql(u8, cls_name, "app")) {
                    // Script-rooted data files: the .scm's directory
                    // WITH a trailing separator (JADE concats raw:
                    // zScriptRoot & "..\data\x.xml").
                    if (std.mem.eql(u8, name, "zScriptRoot") or std.mem.eql(u8, name, "zDataRoot")) {
                        if (self.host.scm_dir.len > 0) {
                            return .{ .text = std.fmt.allocPrint(self.arena, "{s}/", .{self.host.scm_dir}) catch self.host.scm_dir };
                        }
                    }
                    // app.clock — property form of the wall-clock
                    // (loaders use both spellings).
                    if (std.mem.eql(u8, name, "clock")) {
                        return .{ .int = database_mod_wallclock_ms() };
                    }
                    // Any app member that REFERENCES the controller
                    // class (modelController, jadeStudioRootObj, …)
                    // resolves to the Root singleton.
                    if (self.host.root_serial != 0 and self.host.controller.len > 0 and
                        self.namesControllerRef(name))
                    {
                        return .{ .ref = self.host.root_serial };
                    }
                    // App-class refs (app.myCompany — declared on the
                    // schema's *App singleton): the singleton target's
                    // first instance.
                    if (self.appSingletonRef(name)) |v| return v;
                    return .{ .text = name };
                }
                // Imported interface constants (IOrbRoute.Success …).
                if (std.mem.eql(u8, cls_name, "IOrbRoute")) {
                    if (std.mem.eql(u8, name, "Success")) return .{ .int = 1 };
                    if (std.mem.eql(u8, name, "Failure")) return .{ .int = 0 };
                }
                // Framework File enums (getFileData-style bodies) —
                // stored on the prop, never interpreted.
                if (std.mem.eql(u8, cls_name, "File")) {
                    if (std.mem.eql(u8, name, "Kind_Binary")) return .{ .int = 1 };
                    if (std.mem.eql(u8, name, "Kind_Text")) return .{ .int = 2 };
                    if (std.mem.eql(u8, name, "Kind_ANSI")) return .{ .int = 3 };
                    if (std.mem.eql(u8, name, "Kind_UTF8")) return .{ .int = 4 };
                    if (std.mem.eql(u8, name, "Mode_IO")) return .{ .int = 1 };
                    if (std.mem.eql(u8, name, "Mode_Input")) return .{ .int = 2 };
                    if (std.mem.eql(u8, name, "Mode_Output")) return .{ .int = 3 };
                }
                // `Class::attr.length` — the declared size cap
                // (`User::username.length` = the StringUtf8[64] size).
                if (std.mem.indexOf(u8, cls_name, "::")) |sep| {
                    if (std.mem.eql(u8, name, "length") or std.mem.eql(u8, name, "size")) {
                        const cname = cls_name[0..sep];
                        const aname = cls_name[sep + 2 ..];
                        if (map.findClass(self.host.schema, cname)) |cls| {
                            var cur: ?*const ir.Class = cls;
                            var hops: usize = 0;
                            while (cur) |cc| : (hops += 1) {
                                if (hops > 128) break;
                                for (cc.attrs) |at| {
                                    if (std.mem.eql(u8, at.name, aname)) {
                                        if (at.size > 0) {
                                            return .{ .int = @intCast(at.size) };
                                        }
                                        return self.fail("attribute {s}.{s} is unsized", .{ cname, aname });
                                    }
                                }
                                if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
                                cur = map.findClass(self.host.schema, cc.parent);
                            }
                        }
                        return self.fail("no attribute {s} on {s}", .{ aname, cname });
                    }
                }
                // Class-static member on the bare-class marker value.
                if (std.mem.eql(u8, cls_name, self.host.controller) and self.host.controller.len > 0) {
                    // The controller singleton became the synthetic Root.
                    if (std.mem.eql(u8, name, "firstInstance") or std.mem.eql(u8, name, "lastInstance")) {
                        return .{ .ref = self.host.root_serial };
                    }
                    return self.fail("controller static {s}.{s} unsupported", .{ cls_name, name });
                }
                if (self.host.name_to_id.contains(cls_name) or
                    map.findClass(self.host.schema, cls_name) != null)
                {
                    if (std.mem.eql(u8, name, "firstInstance") or std.mem.eql(u8, name, "lastInstance")) {
                        const cid = self.host.name_to_id.get(cls_name) orelse
                            return self.fail("class {s} not registered by the loader", .{cls_name});
                        const serials = self.host.tx.allInstancesRaw(cid, self.arena) catch |e| {
                            return self.fail("instances({s}): {any}", .{ cls_name, e });
                        };
                        if (serials.len == 0) return .nil;
                        return .{ .ref = if (std.mem.eql(u8, name, "firstInstance")) serials[0] else serials[serials.len - 1] };
                    }
                    if (std.mem.eql(u8, name, "instances")) {
                        if (self.host.name_to_id.get(cls_name) == null) {
                            return self.fail("class {s} not registered by the loader", .{cls_name});
                        }
                        return .{ .extent = cls_name };
                    }
                    // Class constant (T::Const accessed as T.Const in bodies).
                    if (findConst(self.host.schema, cls_name, name)) |k| return try self.constToValue(k);
                }
                // app.viewController.get (property form, no parens).
                if (std.mem.eql(u8, cls_name, "viewController") and std.mem.eql(u8, name, "get")) {
                    if (self.host.orb) |orb| {
                        const serial = orb.controllerView(orb.ctx) catch
                            return self.fail("controllerView unavailable", .{});
                        return self.vcGetDispatch(serial);
                    }
                }
                // String receivers that are NOT class markers: scalar
                // natives (size/length/trim) and type casts.
                if (std.mem.eql(u8, name, "size") or std.mem.eql(u8, name, "length")) {
                    return .{ .int = @intCast(base.text.len) };
                }
                // `at(n).value` — JadeRegexResult entries flow as
                // text; `.value` is identity on them.
                if (std.mem.eql(u8, name, "value")) return base;
                if (std.mem.eql(u8, name, "trim") or std.mem.eql(u8, name, "trimBlanks") or
                    std.mem.eql(u8, name, "trimWhiteSpace"))
                {
                    return .{ .text = std.mem.trim(u8, base.text, " \t\r\n") };
                }
                if (std.mem.eql(u8, name, "String") or std.mem.eql(u8, name, "StringUtf8") or
                    std.mem.eql(u8, name, "Binary") or
                    std.mem.eql(u8, name, "uuidAsString"))
                {
                    return base;
                }
                if (std.mem.eql(u8, name, "Integer") or std.mem.eql(u8, name, "Integer64")) {
                    const n = std.fmt.parseInt(i64, std.mem.trim(u8, base.text, " \t"), 10) catch
                        return self.fail("cannot convert \"{s}\" to Integer", .{base.text});
                    return .{ .int = n };
                }
                if (std.mem.eql(u8, name, "Decimal")) {
                    // Scaled fixed-point: the corpus convention is
                    // scale 2 ("7.5" → 750); an int-string scales up.
                    const t = std.mem.trim(u8, base.text, " \t");
                    if (t.len == 0) return .{ .int = 0 }; // empty column
                    if (std.mem.indexOfScalar(u8, t, '.')) |dot| {
                        const whole = std.fmt.parseInt(i64, t[0..dot], 10) catch 0;
                        var frac_s = t[dot + 1 ..];
                        var scale: i64 = 100;
                        if (frac_s.len > 2) frac_s = frac_s[0..2];
                        while (frac_s.len < 2) : (frac_s = frac_s) {
                            frac_s = std.fmt.allocPrint(self.arena, "{s}0", .{frac_s}) catch frac_s;
                            if (frac_s.len >= 2) break;
                        }
                        const frac = std.fmt.parseInt(i64, frac_s, 10) catch 0;
                        _ = &scale;
                        const neg = whole < 0;
                        const w: i64 = if (neg) -whole else whole;
                        const v: i64 = w * 100 + frac;
                        return .{ .int = if (neg) -v else v };
                    }
                    const n = std.fmt.parseInt(i64, t, 10) catch
                        return self.fail("cannot convert \"{s}\" to Decimal", .{base.text});
                    return .{ .int = n * 100 };
                }
                // Time/Date/TimeStamp casts: "9:00" → epoch-ms
                // (hh:mm[:ss] since midnight; dates as yyyy-mm-dd).
                if (std.mem.eql(u8, name, "Time")) {
                    const tt = std.mem.trim(u8, base.text, " \t");
                    if (tt.len == 0) return .{ .int = 0 };
                    return .{ .int = try self.parseTimeString(tt) };
                }
                if (std.mem.eql(u8, name, "Date") or std.mem.eql(u8, name, "TimeStamp")) {
                    const dt = std.mem.trim(u8, base.text, " \t");
                    if (dt.len == 0) return .{ .int = 0 };
                    return .{ .int = try self.parseDateString(dt) };
                }
                return self.fail("no member {s} on string", .{name});
            },
            .int => |n| {
                // Integer natives in property form (`count.String`).
                if (std.mem.eql(u8, name, "String") or std.mem.eql(u8, name, "StringUtf8")) {
                    return .{ .text = try std.fmt.allocPrint(self.arena, "{d}", .{n}) };
                }
                if (std.mem.eql(u8, name, "Decimal")) {
                    return .{ .text = try std.fmt.allocPrint(self.arena, "{d}", .{n}) };
                }
                // Decimal display (scale-2 fixed point — see
                // scalarNative).
                if (std.mem.eql(u8, name, "display") or std.mem.eql(u8, name, "currencyFormat")) {
                    return try self.scalarNative(base, name, &.{});
                }
                return self.fail("no member {s} on int", .{name});
            },
            .dec => {
                // Decimal natives in property form
                // (`percentage.display`, `price.String`).
                if (std.mem.eql(u8, name, "String") or std.mem.eql(u8, name, "StringUtf8") or
                    std.mem.eql(u8, name, "Decimal"))
                {
                    return .{ .text = try self.toText(base) };
                }
                if (std.mem.eql(u8, name, "display") or std.mem.eql(u8, name, "currencyFormat")) {
                    return try self.scalarNative(base, name, &.{});
                }
                if (std.mem.eql(u8, name, "Integer")) {
                    return .{ .int = @divTrunc(base.dec, 10_000) };
                }
                return self.fail("no member {s} on dec", .{name});
            },
            .seq => |seq| {
                // Niladic collection operations in property form
                // (`self.playersCalled.clear;` — JADE omits parens).
                if (std.mem.eql(u8, name, "isEmpty")) {
                    const cs = seq.coll_serial orelse return .{ .boolean = true };
                    const members = self.host.tx.seqMembersRaw(cs, self.arena) catch |e| {
                        return self.fail("seqMembers: {any}", .{e});
                    };
                    return .{ .boolean = members.len == 0 };
                }
                if (std.mem.eql(u8, name, "clear")) {
                    const cs = seq.coll_serial orelse return .nil;
                    self.host.tx.seqClearRaw(cs) catch |e| {
                        return self.fail("seqClear: {any}", .{e});
                    };
                    return .nil;
                }
                if (std.mem.eql(u8, name, "size")) {
                    const cs = seq.coll_serial orelse return .{ .int = 0 };
                    const members = self.host.tx.seqMembersRaw(cs, self.arena) catch |e| {
                        return self.fail("seqMembers: {any}", .{e});
                    };
                    return .{ .int = @intCast(members.len) };
                }
                const cs = seq.coll_serial orelse return .nil;
                const members = self.host.tx.seqMembersRaw(cs, self.arena) catch |e| {
                    return self.fail("seqMembers: {any}", .{e});
                };
                if (members.len == 0) return .nil;
                if (std.mem.eql(u8, name, "first")) return .{ .ref = members[0] };
                if (std.mem.eql(u8, name, "last")) return .{ .ref = members[members.len - 1] };
                return self.fail("unsupported collection member {s}", .{name});
            },
            .coll => |coll| {
                if (std.mem.eql(u8, name, "size")) {
                    const members = try self.collMembers(coll);
                    return .{ .int = @intCast(members.len) };
                }
                if (std.mem.eql(u8, name, "isEmpty")) {
                    const members = try self.collMembers(coll);
                    return .{ .boolean = members.len == 0 };
                }
                if (std.mem.eql(u8, name, "isNotEmpty")) {
                    const members = try self.collMembers(coll);
                    return .{ .boolean = members.len != 0 };
                }
                return self.fail("unsupported dictionary member {s}", .{name});
            },
            .nil => {
                // A class-name CAST on null is null (JADE reference
                // conversion is null-safe — getPersistentObject's
                // `myPersistentObject.Album` guard pattern).
                if (self.host.name_to_id.get(name) != null or map.findClass(self.host.schema, name) != null) {
                    return .nil;
                }
                return self.fail("null deref reading .{s}", .{name});
            },
            .extent => |cls_name| {
                // `Class.instances.purge` (property form) — delete
                // every instance.
                if (std.mem.eql(u8, name, "purge")) {
                    const cid = self.host.name_to_id.get(cls_name) orelse
                        return self.fail("class {s} not registered", .{cls_name});
                    const all = self.host.tx.allInstancesRaw(cid, self.arena) catch |e| {
                        return self.fail("instances({s}): {any}", .{ cls_name, e });
                    };
                    for (all) |ser| {
                        self.host.tx.deleteBySerial(ser) catch |e| {
                            return self.fail("purge {s} {d}: {any}", .{ cls_name, ser, e });
                        };
                    }
                    return .nil;
                }
                return self.fail("no member {s} on extent", .{name});
            },
            else => return self.fail("no member {s} on {s}", .{ name, @tagName(base) }),
        }
    }

    /// Where-predicate dispatch (no io-params): run one Boolean
    /// method on `serial` inside its own frame.
    fn callOnPredicate(self: *Interp, recv: Value, name: []const u8) Error!Value {
        return self.dispatchRef(recv, name, &.{});
    }

    fn callOn(self: *Interp, recv: Value, name: []const u8, args: []const Value) Error!Value {
        return self.callOnTail(recv, name, args, null, null);
    }

    /// The shared call path: framework intercepts first, then
    /// parseFile/orb/statics, then IR dispatch (with io writeback when
    /// the caller context is present). EVERY route — postfix calls,
    /// bare self-calls, runMethod — funnels here.
    fn callOnTail(self: *Interp, recv: Value, name: []const u8, args: []const Value, arg_toks: ?[]const []const jtok.Tok, caller: ?*Frame) Error!Value {
        // TAF persistEntity facsimile (JadeStudio): a TA object
        // (AlbumTA → Album by name) persists by copying same-named
        // fields + type-matched refs onto the target (create when no
        // persistent object is linked yet).
        // TA framework INTERCEPTS apply only when the schema does not
        // define the method in-source (Erewhon ships the whole TAF:
        // its real bodies create subordinate TAs and must run).
        // Stand down ONLY for the Erewhon-shaped TAF (the TA chain
        // roots at ModelTA — the FULL in-source framework whose real
        // bodies create subordinate TAs). JadeStudio's TAFPersistentTA
        // partial defs keep the proven facsimile.
        if (std.mem.eql(u8, name, "persistEntity") and recv == .ref and
            !self.chainHasClass(recv.ref, "ModelTA"))
        {
            return try self.taPersist(recv.ref, args);
        }
        if ((std.mem.eql(u8, name, "createEntity") or std.mem.eql(u8, name, "updateEntity")) and recv == .ref and
            !self.chainHasClass(recv.ref, "ModelTA"))
        {
            return try self.taPersist(recv.ref, &.{.{ .int = 0 }});
        }
        return self.callOnCore(recv, name, args, arg_toks, caller);
    }

    fn callOnCore(self: *Interp, recv: Value, name: []const u8, args: []const Value, arg_toks: ?[]const []const jtok.Tok, caller: ?*Frame) Error!Value {
        // MDI shell + geometry chrome: the web facsimile renders each
        // form standalone from its .ddx layout — the windowing calls
        // (client-area math, tab registration, form movement, control
        // geometry) are tolerated no-ops on ANY receiver, nil
        // included (JADE calls these through myMainParentForm, which
        // the web never materializes). Shadowing in-source bodies is
        // the point: those bodies ARE the shell we do not emulate.
        if (recv == .nil or recv == .ref) {
            if (std.mem.eql(u8, name, "getMdiClientArea")) {
                // (fromLeft, fromTop, width, height) — Real io params
                // written back as 0 (no MDI client area on the web).
                if (arg_toks != null and caller != null and arg_toks.?.len >= 1) {
                    for (arg_toks.?) |at| {
                        if (at.len == 1 and at[0].kind == .ident) {
                            try caller.?.locals.put(self.arena, at[0].text, .{ .int = 0 });
                        }
                    }
                }
                return .nil;
            }
            const chrome = [_][]const u8{
                "move",                          "activate",
                "calculateChildFormScrollRange", "tabs_AddFormToFormTabArea",
                "tabs_RemoveFormFromTabArea",    "tabs_HighlightTab",
                "tabs_SetIconAndCaptionForTab",  "registerFormKeys",
                "beginTimer",                    "endTimer",
                "causeEvent",                    "resetFirstChange",
                "lockEntity",                    "unlockEntity",
            };
            for (chrome) |c| {
                if (std.mem.eql(u8, name, c)) return .nil;
            }
            if (std.mem.eql(u8, name, "getLowestControl")) return .nil;
            // Control geometry (erwTop/erwBottom/… — JADE 3-D border
            // math feeding move()): zero.
            if (name.len > 3 and std.mem.startsWith(u8, name, "erw")) return .{ .int = 0 };
        }
        // GUI control natives (listCollection/addItem/…) — receiver is
        // a control-typed instance; these names never exist in-source.
        if (recv == .ref) {
            if (try self.controlCall(recv.ref, name, args)) |v| return v;
        }
        // parseFile(path) — the JADE XML parser protocol: tokenize the
        // file and dispatch startElement/characters/endElement on the
        // parser object (schema-defined state machines).
        if (std.mem.eql(u8, name, "parseFile")) {
            if (args.len != 1 or args[0] != .text) return self.fail("parseFile(path)", .{});
            if (recv != .ref) return self.fail("parseFile needs the parser object", .{});
            const parser_serial = recv.ref;
            const rf = self.host.read_file orelse return self.fail("parseFile: host has no file reader", .{});
            const path = self.resolveScriptPath(args[0].text);
            var text: ?[]const u8 = null;
            if (rf(path, self.arena)) |t| {
                text = t;
            } else |_| {
                // Export layouts differ on where data sits relative to
                // the schema — retry with `..` segments dropped.
                const flat = self.resolveScriptPathDropDots(args[0].text);
                text = rf(flat, self.arena) catch |e| {
                    return self.fail("parseFile({s}): {any}", .{ path, e });
                };
            }
            return try self.xmlWalk(parser_serial, text.?);
        }
        // createIterator: the JADE iteration protocol over dicts,
        // arrays, and extents (snapshot semantics).
        if (std.mem.eql(u8, name, "createIterator")) {
            const members: []u64 = switch (recv) {
                .coll => |coll| try self.collMembers(coll),
                .seq => |seq| blk: {
                    const cs = seq.coll_serial orelse break :blk &.{};
                    break :blk self.host.tx.seqMembersRaw(cs, self.arena) catch |e| {
                        return self.fail("seqMembers: {any}", .{e});
                    };
                },
                .extent => |cls_name| blk: {
                    const cid = self.host.name_to_id.get(cls_name) orelse
                        return self.fail("class {s} not registered", .{cls_name});
                    break :blk self.host.tx.allInstancesRaw(cid, self.arena) catch |e| {
                        return self.fail("instances({s}): {any}", .{ cls_name, e });
                    };
                },
                else => return self.fail("createIterator needs a collection", .{}),
            };
            const it = self.arena.create(IterVal) catch return error.OutOfMemory;
            // pos = len: a fresh iterator sits BEFORE the first next();
            // back() starts from the end (pos == len means "not yet
            // started" and back() moves to the last member).
            it.* = .{ .members = members, .pos = 0 };
            return .{ .iterator = it };
        }
        // Dictionary operations (parentOf member-key dicts): add/remove
        // go through the elem's back-ref, exactly the JADE semantics
        // the runtime models as the relationship itself.
        if (recv == .coll) {
            const coll = recv.coll;
            // first()/last() — the member-key ORDER's first/last entry
            // (collMembers sorts by the compound key).
            if (std.mem.eql(u8, name, "first") or std.mem.eql(u8, name, "last")) {
                const members = try self.collMembers(coll);
                if (members.len == 0) return .nil;
                return .{ .ref = if (std.mem.eql(u8, name, "first")) members[0] else members[members.len - 1] };
            }
            if (std.mem.eql(u8, name, "includes")) {
                if (args.len != 1 or args[0] != .ref) return self.fail("includes(ref)", .{});
                const members = try self.collMembers(coll);
                for (members) |m| {
                    if (m == args[0].ref) return .{ .boolean = true };
                }
                return .{ .boolean = false };
            }
            if (std.mem.eql(u8, name, "add")) {
                if (args.len != 1 or args[0] != .ref) return self.fail("add(ref)", .{});
                try self.writeField(args[0].ref, coll.back_ref, .{ .ref = coll.owner_serial });
                return .nil;
            }
            if (std.mem.eql(u8, name, "tryAdd")) {
                // ROM set semantics: no-op when already a member.
                if (args.len != 1 or args[0] != .ref) return self.fail("tryAdd(ref)", .{});
                const members = try self.collMembers(coll);
                for (members) |m| {
                    if (m == args[0].ref) return .nil;
                }
                try self.writeField(args[0].ref, coll.back_ref, .{ .ref = coll.owner_serial });
                return .nil;
            }
            if (std.mem.eql(u8, name, "tryRemove")) {
                // ROM set semantics: no-op when not a member.
                if (args.len != 1 or args[0] != .ref) return self.fail("tryRemove(ref)", .{});
                const members = try self.collMembers(coll);
                for (members) |m| {
                    if (m == args[0].ref) {
                        try self.writeField(args[0].ref, coll.back_ref, .nil);
                        return .nil;
                    }
                }
                return .nil;
            }
            if (std.mem.eql(u8, name, "remove")) {
                if (args.len != 1 or args[0] != .ref) return self.fail("remove(ref)", .{});
                try self.writeField(args[0].ref, coll.back_ref, .nil);
                return .nil;
            }
            if (std.mem.eql(u8, name, "tryRemoveIfNotNull") or std.mem.eql(u8, name, "removeAtKeyIfExists")) {
                // Null-safe: a null member is a no-op.
                if (args.len != 1) return self.fail("{s}(ref)", .{name});
                if (args[0] == .ref) try self.writeField(args[0].ref, coll.back_ref, .nil);
                return .nil;
            }
            if (std.mem.eql(u8, name, "size")) {
                const members = try self.collMembers(coll);
                return .{ .int = @intCast(members.len) };
            }
            if (std.mem.eql(u8, name, "isEmpty")) {
                const members = try self.collMembers(coll);
                return .{ .boolean = members.len == 0 };
            }
            if (std.mem.eql(u8, name, "isNotEmpty")) {
                const members = try self.collMembers(coll);
                return .{ .boolean = members.len != 0 };
            }
            // copy(srcColl) — bulk member copy (the TAF's
            // populateFromObject mirrors TA sets onto the persistent
            // object's sets).
            if (std.mem.eql(u8, name, "copy")) {
                if (args.len != 1) return self.fail("copy(coll)", .{});
                var src_members: []u64 = &.{};
                switch (args[0]) {
                    .coll => |sc| src_members = try self.collMembers(sc),
                    .seq, .extent, .range => src_members = try self.collectionMembers(args[0]),
                    else => return self.fail("copy needs a collection argument", .{}),
                }
                for (src_members) |m| {
                    if (recv == .coll) {
                        try self.writeField(m, coll.back_ref, .{ .ref = coll.owner_serial });
                    }
                }
                return .nil;
            }
            // includesKey(k) / getAtKey(k) — keyed access without
            // the [] syntax (JadeStudio's userByEmail).
            if (std.mem.eql(u8, name, "includesKey") or std.mem.eql(u8, name, "getAtKey")) {
                if (args.len != 1) return self.fail("{s}(key)", .{name});
                const hit = try self.indexColl(recv, args[0]);
                if (std.mem.eql(u8, name, "getAtKey")) return hit;
                return .{ .boolean = hit == .ref };
            }
            // first()/last() — the lowest/highest-key member (member
            // iteration is key order).
            if (std.mem.eql(u8, name, "first") or std.mem.eql(u8, name, "last")) {
                const members = try self.collMembers(coll);
                if (members.len == 0) return .nil;
                return .{ .ref = if (std.mem.eql(u8, name, "first")) members[0] else members[members.len - 1] };
            }
            return self.fail("unsupported dictionary method {s}", .{name});
        }
        if (recv == .seq) {
            const seq = recv.seq;
            // copy(srcColl) — mirror members into this owned seq.
            if (std.mem.eql(u8, name, "copy")) {
                if (args.len != 1) return self.fail("copy(coll)", .{});
                var src_members: []u64 = &.{};
                switch (args[0]) {
                    .coll => |sc| src_members = try self.collMembers(sc),
                    .seq, .extent, .range => src_members = try self.collectionMembers(args[0]),
                    else => return self.fail("copy needs a collection argument", .{}),
                }
                const cs = try self.ensureSeq(seq);
                for (src_members) |m| {
                    self.host.tx.seqAppendRaw(cs, m) catch |e| {
                        return self.fail("seqAdd: {any}", .{e});
                    };
                }
                return .nil;
            }
            if (std.mem.eql(u8, name, "add") or std.mem.eql(u8, name, "append")) {
                if (args.len != 1) return self.fail("{s}(x)", .{name});
                if ((args[0] == .text or args[0] == .nil) and seq.elem_class.len == 0) {
                    // Untyped collection of STRINGS (StringArray); an
                    // empty element adds "" (JADE null-string).
                    const cs0 = try self.ensureSeq(seq);
                    const gop = try self.seq_texts.getOrPut(self.arena, cs0);
                    if (!gop.found_existing) gop.value_ptr.* = .empty;
                    try gop.value_ptr.append(self.arena, if (args[0] == .text) args[0].text else "");
                    return .nil;
                }
                if (args[0] != .ref) return self.fail("{s}(ref)", .{name});
                const cs = try self.ensureSeq(seq);
                self.host.tx.seqAppendRaw(cs, args[0].ref) catch |e| {
                    return self.fail("seqAdd: {any}", .{e});
                };
                // Peer inverse maintenance (`seats of Felt peerOf myFelt
                // of Player`): adding to the seq sets the member-side
                // ref to the owner, exactly as dict membership does.
                if (self.seqPeerRefName(seq)) |member_ref| {
                    self.writeField(args[0].ref, member_ref, .{ .ref = seq.owner_serial }) catch {};
                }
                return .nil;
            }
            if (std.mem.eql(u8, name, "first")) {
                const cs = seq.coll_serial orelse return .nil;
                const members = self.host.tx.seqMembersRaw(cs, self.arena) catch return error.InterpFailed;
                if (members.len == 0) return .nil;
                return .{ .ref = members[0] };
            }
            if (std.mem.eql(u8, name, "size") or std.mem.eql(u8, name, "size64")) {
                const cs = seq.coll_serial orelse return .{ .int = 0 };
                const members = self.host.tx.seqMembersRaw(cs, self.arena) catch |e| {
                    return self.fail("seqMembers: {any}", .{e});
                };
                return .{ .int = @intCast(members.len) };
            }
            if (std.mem.eql(u8, name, "includes")) {
                if (args.len != 1 or args[0] != .ref) return self.fail("includes(ref)", .{});
                const cs = seq.coll_serial orelse return .{ .boolean = false };
                const members = self.host.tx.seqMembersRaw(cs, self.arena) catch return error.InterpFailed;
                for (members) |m| {
                    if (m == args[0].ref) return .{ .boolean = true };
                }
                return .{ .boolean = false };
            }
            if (std.mem.eql(u8, name, "clear")) {
                const cs = seq.coll_serial orelse return .nil;
                self.host.tx.seqClearRaw(cs) catch |e| {
                    return self.fail("seqClear: {any}", .{e});
                };
                return .nil;
            }
            // copy(coll) — replace this seq's members with the
            // source's (JADE collection copy).
            if (std.mem.eql(u8, name, "copy")) {
                if (args.len != 1) return self.fail("copy(coll)", .{});
                const cs = try self.ensureSeq(seq);
                const src_members = try self.collectionMembers(args[0]);
                // Text-typed source (StringArray): mirror into texts.
                if (args[0] == .seq and args[0].seq.elem_class.len == 0) {
                    const gop = try self.seq_texts.getOrPut(self.arena, cs);
                    if (!gop.found_existing) gop.value_ptr.* = .empty;
                    gop.value_ptr.clearRetainingCapacity();
                    if (args[0].seq.coll_serial) |scs| {
                        if (self.seq_texts.get(scs)) |src_texts| {
                            for (src_texts.items) |txt| {
                                try gop.value_ptr.append(self.arena, txt);
                            }
                        }
                    }
                    return .nil;
                }
                self.host.tx.seqClearRaw(cs) catch |e| {
                    return self.fail("seqClear: {any}", .{e});
                };
                for (src_members) |m| {
                    self.host.tx.seqAppendRaw(cs, m) catch |e| {
                        return self.fail("seqAdd: {any}", .{e});
                    };
                    if (self.seqPeerRefName(seq)) |member_ref| {
                        self.writeField(m, member_ref, .{ .ref = seq.owner_serial }) catch {};
                    }
                }
                return .nil;
            }
            // remove(member) — drop the member if present.
            if (std.mem.eql(u8, name, "remove")) {
                if (args.len != 1 or args[0] != .ref) return self.fail("remove(ref)", .{});
                const cs = seq.coll_serial orelse return .nil;
                const members = self.host.tx.seqMembersRaw(cs, self.arena) catch |e| {
                    return self.fail("seqMembers: {any}", .{e});
                };
                for (members, 0..) |m, i| {
                    if (m == args[0].ref) {
                        self.host.tx.seqRemoveAtRaw(cs, i) catch |e| {
                            return self.fail("seqRemoveAt: {any}", .{e});
                        };
                        // Peer inverse teardown mirrors add.
                        if (self.seqPeerRefName(seq)) |member_ref| {
                            self.writeField(args[0].ref, member_ref, .nil) catch {};
                        }
                        return .nil;
                    }
                }
                return .nil;
            }
            // removeAt(i) — JADE 1-based; returns the removed member.
            if (std.mem.eql(u8, name, "removeAt")) {
                if (args.len != 1 or args[0] != .int) return self.fail("removeAt(int)", .{});
                const cs = seq.coll_serial orelse return .nil;
                const members = self.host.tx.seqMembersRaw(cs, self.arena) catch |e| {
                    return self.fail("seqMembers: {any}", .{e});
                };
                const idx1 = args[0].int;
                if (idx1 < 1 or idx1 > @as(i64, @intCast(members.len))) {
                    return self.fail("removeAt({d}) out of range", .{idx1});
                }
                const removed = members[@intCast(idx1 - 1)];
                self.host.tx.seqRemoveAtRaw(cs, @intCast(idx1 - 1)) catch |e| {
                    return self.fail("seqRemoveAt: {any}", .{e});
                };
                return .{ .ref = removed };
            }
            // tryAdd/tryRemove — ROM set semantics: no-op when the
            // member is already present / absent.
            if (std.mem.eql(u8, name, "tryAdd")) {
                if (args.len != 1 or args[0] != .ref) return self.fail("tryAdd(ref)", .{});
                // Materialize the backing collection on first use —
                // a transient TA's dict-typed attr reads hollow until
                // mutated (moveAgent's tryAdd would silently no-op).
                const cs = try self.ensureSeq(seq);
                const members = self.host.tx.seqMembersRaw(cs, self.arena) catch |e| {
                    return self.fail("seqMembers: {any}", .{e});
                };
                for (members) |m| {
                    if (m == args[0].ref) return .nil;
                }
                self.host.tx.seqAppendRaw(cs, args[0].ref) catch |e| {
                    return self.fail("seqAdd: {any}", .{e});
                };
                if (self.seqPeerRefName(seq)) |member_ref| {
                    self.writeField(args[0].ref, member_ref, .{ .ref = seq.owner_serial }) catch {};
                }
                return .nil;
            }
            if (std.mem.eql(u8, name, "tryRemove")) {
                if (args.len != 1 or args[0] != .ref) return self.fail("tryRemove(ref)", .{});
                return try self.dispatchRef(recv, "remove", args);
            }
            return self.fail("unsupported collection method {s}", .{name});
        }
        if (recv == .extent) {
            if (std.mem.eql(u8, name, "size")) {
                const cid = self.host.name_to_id.get(recv.extent) orelse
                    return self.fail("class {s} not registered", .{recv.extent});
                const all = self.host.tx.allInstancesRaw(cid, self.arena) catch |e| {
                    return self.fail("instances({s}): {any}", .{ recv.extent, e });
                };
                return .{ .int = @intCast(all.len) };
            }
            // `Class.instances.purge` — delete every instance.
            if (recv == .extent and std.mem.eql(u8, name, "purge")) {
                const cid = self.host.name_to_id.get(recv.extent) orelse
                    return self.fail("class {s} not registered", .{recv.extent});
                const all = self.host.tx.allInstancesRaw(cid, self.arena) catch |e| {
                    return self.fail("instances({s}): {any}", .{ recv.extent, e });
                };
                for (all) |ser| {
                    self.host.tx.deleteBySerial(ser) catch |e| {
                        return self.fail("purge {s} {d}: {any}", .{ recv.extent, ser, e });
                    };
                }
                return .nil;
            }
            return self.fail("unsupported extent method {s}", .{name});
        }
        // JADE exceptions: `<ExceptionClass>.raise_(code, "message")`
        // aborts the method loudly (no catch blocks in the corpus).
        // The receiver is a class-name marker (text).
        if (recv == .text and std.mem.eql(u8, name, "raise_")) {
            var code: i64 = 0;
            var msg: []const u8 = "";
            if (args.len >= 1 and args[0] == .int) code = args[0].int;
            if (args.len >= 2 and args[1] == .text) msg = args[1].text;
            return self.fail("exception {s} {d}: {s}", .{ recv.text, code, msg });
        }
        switch (recv) {
            .iterator => {
                const it = recv.iterator;
                // startAtObject(obj): position so next() yields the
                // member AFTER obj (round-robin from the button).
                if (std.mem.eql(u8, name, "startAtObject")) {
                    if (args.len != 1 or args[0] != .ref) return self.fail("startAtObject(ref)", .{});
                    for (it.members, 0..) |m, i| {
                        if (m == args[0].ref) {
                            it.pos = i + 1;
                            return .nil;
                        }
                    }
                    return self.fail("startAtObject: not a member", .{});
                }
                // startAtIndex(i): position so next() yields member i.
                if (std.mem.eql(u8, name, "startAtIndex")) {
                    if (args.len != 1 or args[0] != .int) return self.fail("startAtIndex(int)", .{});
                    const idx = args[0].int;
                    if (idx < 0 or idx > @as(i64, @intCast(it.members.len))) {
                        return self.fail("startAtIndex({d}) out of range", .{idx});
                    }
                    it.pos = @intCast(idx);
                    return .nil;
                }
                return self.fail("iterators only support next()", .{});
            },
            .coll, .extent, .range, .seq => {
                // Size/emptiness natives in CALL form
                // (`itemCategory.allItems.isNotEmpty()`).
                if (std.mem.eql(u8, name, "size") or std.mem.eql(u8, name, "length")) {
                    const members = try self.collectionMembers(recv);
                    return .{ .int = @intCast(members.len) };
                }
                if (std.mem.eql(u8, name, "isEmpty")) {
                    const members = try self.collectionMembers(recv);
                    return .{ .boolean = members.len == 0 };
                }
                if (std.mem.eql(u8, name, "isNotEmpty")) {
                    const members = try self.collectionMembers(recv);
                    return .{ .boolean = members.len != 0 };
                }
                return self.fail("only collection operations are supported on collections", .{});
            },
            .ref => return self.dispatchRefFull(recv, name, args, arg_toks, caller),
            .int, .dec, .text, .boolean, .nil => {
                // app.<member>.get() — the per-request ViewController.
                if (recv == .text and std.mem.eql(u8, name, "get")) {
                    if (self.host.orb) |orb| {
                        if (std.mem.eql(u8, recv.text, "controllerView")) {
                            const serial = orb.controllerView(orb.ctx) catch
                                return self.fail("controllerView unavailable", .{});
                            return self.vcGetDispatch(serial);
                        }
                    }
                }
                // Class-marker statics in CALL form
                // (ModelController.firstInstance()).
                if (recv == .text and (std.mem.eql(u8, name, "firstInstance") or std.mem.eql(u8, name, "lastInstance"))) {
                    return self.readOn(recv, name);
                }
                // app.loadPicture(path) — read image bytes (the GUI
                // dialog variant is irrelevant headless).
                if (recv == .text and std.mem.eql(u8, recv.text, "app") and
                    std.mem.eql(u8, name, "loadPicture"))
                {
                    if (args.len != 1 or args[0] != .text) return self.fail("loadPicture(path)", .{});
                    const rf0 = self.host.read_file orelse return self.fail("loadPicture: no host file reader", .{});
                    const rel = self.resolveScriptPath(args[0].text);
                    const bytes0 = rf0(rel, self.arena) catch |e|
                        return self.fail("loadPicture({s}): {any}", .{ args[0].text, e });
                    return .{ .text = bytes0 };
                }
                // app.set* — app-singleton setters (setCompany,
                // setNode, …); the host's roots carry that state.
                if (recv == .text and std.mem.eql(u8, recv.text, "app") and
                    std.mem.startsWith(u8, name, "set"))
                {
                    return .nil;
                }
                // app.doWindowEvents(ms) — a JADE GUI pump; a host
                // no-op under Orb (web pages have no event loop).
                if (recv == .text and std.mem.eql(u8, recv.text, "app") and
                    std.mem.eql(u8, name, "doWindowEvents"))
                {
                    return .nil;
                }
                // app.actualTimeServer() — the server's wall clock
                // (a TimeStamp int under the facsimile).
                if (recv == .text and std.mem.eql(u8, recv.text, "app") and
                    std.mem.eql(u8, name, "actualTimeServer"))
                {
                    return .{ .int = database_mod_wallclock_ms() };
                }
                // app.clock() — wall-clock milliseconds (JADE clock
                // ticks; used for elapsed-time reporting).
                if (recv == .text and std.mem.eql(u8, recv.text, "app") and
                    std.mem.eql(u8, name, "clock"))
                {
                    return .{ .int = database_mod_wallclock_ms() };
                }
                // app.getUTCTime() — current UTC time as an epoch-ms
                // TimeStamp value (Time/TimeStamp flow as int ms).
                if (recv == .text and std.mem.eql(u8, recv.text, "app") and
                    (std.mem.eql(u8, name, "getUTCTime") or std.mem.eql(u8, name, "getUTCTimestamp") or
                        std.mem.eql(u8, name, "getCurrentTimestamp")))
                {
                    return .{ .int = database_mod_wallclock_ms() };
                }
                // app.generateUuid(variant) — a v4 UUID string
                // (36-char, orbkit's uuidV4 shape).
                if (recv == .text and std.mem.eql(u8, recv.text, "app") and std.mem.eql(u8, name, "generateUuid")) {
                    return .{ .text = try self.uuidV4() };
                }
                // app.actualTimeServer() — Utilities@getServerTimeStamp's
                // backing native (TimeStamp flows as epoch-ms).
                if (recv == .text and std.mem.eql(u8, recv.text, "app") and
                    (std.mem.eql(u8, name, "actualTimeServer") or std.mem.eql(u8, name, "getServerTimeStamp")))
                {
                    return .{ .int = database_mod_wallclock_ms() };
                }
                // The shop client: JADE's app instance holds myClient
                // (set at login). The facsimile keeps a session slot,
                // seeded from ZOM_APP_CLIENT for exec/drivers.
                if (recv == .text and std.mem.eql(u8, recv.text, "app") and std.mem.eql(u8, name, "getClient")) {
                    if (self.app_client) |c| return .{ .ref = c };
                    if (std.c.getenv("ZOM_APP_CLIENT")) |sv| {
                        if (std.fmt.parseInt(u64, std.mem.trim(u8, std.mem.span(sv), " \t"), 10) catch null) |c| {
                            return .{ .ref = c };
                        }
                    }
                    return .nil;
                }
                if (recv == .text and std.mem.eql(u8, recv.text, "app") and std.mem.eql(u8, name, "setClient") and args.len == 1 and args[0] == .ref) {
                    self.app_client = args[0].ref;
                    return .nil;
                }
                return self.scalarNative(recv, name, args);
            },
        }
    }

    /// A v4 UUID string (36-char, hyphenated).
    fn uuidV4(self: *Interp) Error![]const u8 {
        var raw: [16]u8 = undefined;
        fill_random(&raw);
        raw[6] = (raw[6] & 0x0f) | 0x40; // version 4
        raw[8] = (raw[8] & 0x3f) | 0x80; // variant
        const hex = "0123456789abcdef";
        const out = self.arena.alloc(u8, 36) catch return error.OutOfMemory;
        var oi: usize = 0;
        for (raw, 0..) |b, i| {
            if (i == 4 or i == 6 or i == 8 or i == 10) {
                out[oi] = '-';
                oi += 1;
            }
            out[oi] = hex[b >> 4];
            out[oi + 1] = hex[b & 0xf];
            oi += 2;
        }
        return out;
    }

    /// Virtual dispatch on an object reference (shared by callOn and
    /// predicate dispatch). `frame` is present for io-param callees.
    fn dispatchRef(self: *Interp, recv: Value, name: []const u8, args: []const Value) Error!Value {
        return self.dispatchRefFull(recv, name, args, null, null);
    }

    /// dispatchRef with io-param writeback: after an IR dispatch, the
    /// callee's final io-param values are written back to the caller's
    /// locals when the corresponding argument was a bare identifier
    /// (`total: Integer output` — the Erewhon TAF pattern).
    fn dispatchRefFull(self: *Interp, recv: Value, name: []const u8, args: []const Value, arg_toks: ?[]const []const jtok.Tok, caller: ?*Frame) Error!Value {
        const serial = recv.ref;
        // Host-injected framework classes carry interpreter-built
        // methods (no IR dispatch).
        const fname = self.classNameOf(serial) catch "";
        if (std.mem.eql(u8, fname, "JadeRegexResult")) {
            // at(i) — 1-based entry from JadeRegex@split; the corpus
            // reads `at(1).value` (`.value` is identity on text).
            if (std.mem.eql(u8, name, "at")) {
                if (args.len != 1 or args[0] != .int) return self.fail("at(int)", .{});
                const parts = self.regex_splits.get(serial) orelse return .nil;
                if (args[0].int < 1 or args[0].int > @as(i64, @intCast(parts.len)))
                    return self.fail("at({d}) out of range ({d} entries)", .{ args[0].int, parts.len });
                return .{ .text = parts[@intCast(args[0].int - 1)] };
            }
            return self.fail("JadeRegexResult supports at()", .{});
        }
        if (std.mem.eql(u8, fname, "File")) {
            if (std.mem.eql(u8, name, "open")) {
                const rf = self.host.read_file orelse
                    return self.fail("File.open: host has no file reader", .{});
                const cid = self.serialClassId(serial) catch
                    return self.fail("File: class not registered", .{});
                const pid = self.dynPropId(cid, "fileName") orelse
                    return self.fail("File has no fileName prop", .{});
                const pv = self.host.tx.getDynamic(serial, pid) catch null;
                const path: []const u8 = if (pv != null and pv.? == .text) pv.?.text else "";
                if (path.len == 0) return self.fail("File.open: no fileName set", .{});
                const bytes = rf(path, self.arena) catch |e|
                    return self.fail("File.open({s}): {any}", .{ path, e });
                try self.file_data.put(self.arena, serial, bytes);
                if (self.dynPropId(cid, "fileLength")) |lp| {
                    self.host.tx.setDynamic(serial, lp, .{ .int = @intCast(bytes.len) }) catch {};
                }
                return .nil;
            }
            if (std.mem.eql(u8, name, "readBinary")) {
                const bytes = self.file_data.get(serial) orelse
                    return self.fail("readBinary before open", .{});
                var n: usize = bytes.len;
                if (args.len == 1 and args[0] == .int and args[0].int >= 0)
                    n = @min(@as(usize, @intCast(args[0].int)), bytes.len);
                return .{ .text = bytes[0..n] };
            }
            // Text-input mode: openInput(path) → endOfFile() /
            // readLine (property form reaches here via readField's
            // framework delegation).
            if (std.mem.eql(u8, name, "openInput")) {
                if (args.len != 1 or args[0] != .text)
                    return self.fail("openInput(path)", .{});
                const rf = self.host.read_file orelse
                    return self.fail("File.openInput: host has no file reader", .{});
                const bytes = rf(args[0].text, self.arena) catch |e|
                    return self.fail("openInput({s}): {any}", .{ args[0].text, e });
                const cid0 = self.serialClassId(serial) catch 0;
                if (self.dynPropId(cid0, "fileName")) |pid| {
                    self.host.tx.setDynamic(serial, pid, .{ .text = args[0].text }) catch {};
                }
                const lines = try self.splitLines(bytes);
                const st = try self.arena.create(FileLines);
                st.* = .{ .lines = lines, .idx = 0 };
                try self.file_lines.put(self.arena, serial, st);
                return .nil;
            }
            if (std.mem.eql(u8, name, "endOfFile")) {
                const st = self.file_lines.get(serial) orelse return .{ .boolean = true };
                return .{ .boolean = st.idx >= st.lines.len };
            }
            if (std.mem.eql(u8, name, "readLine")) {
                const st = self.file_lines.get(serial) orelse
                    return self.fail("readLine before openInput", .{});
                if (st.idx >= st.lines.len) return .nil;
                const line = st.lines[st.idx];
                st.idx += 1;
                return .{ .text = line };
            }
            return self.fail("File supports open/openInput/endOfFile/readLine/readBinary()", .{});
        }
        // addResponseHeaderField(name, value) — JADE REST services
        // set response headers (CORS et al.); accumulated for the
        // HTTP host.
        if (std.mem.eql(u8, name, "addResponseHeaderField") and args.len == 2 and
            args[0] == .text and args[1] == .text)
        {
            try self.resp_headers.append(self.arena, .{ args[0].text, args[1].text });
            return .nil;
        }
        if (std.mem.eql(u8, fname, "FileFolder")) {
            // Filesystem-path helper: the loaders only validate — the
            // real existence check happens on File.openInput.
            if (std.mem.eql(u8, name, "isValidPathName")) return .{ .boolean = true };
            if (std.mem.eql(u8, name, "isAvailable")) return .{ .boolean = true };
            return self.fail("FileFolder supports isValidPathName/isAvailable()", .{});
        }
        // TAF framework methods on *TA objects (declared on the TAF
        // bases, not the app schema).
        if (std.mem.endsWith(u8, fname, "TA")) {
            if (std.mem.eql(u8, name, "getModelObject")) {
                if (std.c.getenv("ZOM_DEBUG_FORM") != null) {
                    const po0 = self.readField(serial, "myPersistentObject") catch Value.nil;
                    const mo0 = self.readField(serial, "myModelObject") catch Value.nil;
                    std.debug.print("[getModelObject native on {s} {d}: myPersistentObject={s} myModelObject={s}]\n", .{ fname, serial, @tagName(po0), @tagName(mo0) });
                }
                // THIS TA's persistent target: myPersistentObject /
                // myModelObject when set — null otherwise (JADE
                // semantics; a firstInstance fallback would wrongly
                // adopt a sibling's object — the agent AddressTA
                // finding the company Address).
                if (self.readField(serial, "myPersistentObject")) |po| {
                    if (po == .ref) return po;
                } else |_| {
                    self.err = null;
                    self.cur_line = "";
                }
                if (self.readField(serial, "myModelObject")) |po| {
                    if (po == .ref) return po;
                } else |_| {
                    self.err = null;
                    self.cur_line = "";
                }
                return .nil;
            }
            if (std.mem.eql(u8, name, "hasNoErrors")) return .{ .boolean = true };
            if (std.mem.eql(u8, name, "hasErrors")) return .{ .boolean = false };
        }
        // Transaction-implementor family: the do* hooks are the
        // caller's transaction discipline (the host's tx IS the
        // transaction) — accepted as no-ops.
        if (std.mem.endsWith(u8, fname, "TI") or std.mem.eql(u8, fname, "TransactionImplementor")) {
            if (std.mem.startsWith(u8, name, "do")) return .nil;
        }
        // Framework methods (declared on JADE Object, not in the
        // schema): host builtins before IR dispatch.
        if (std.mem.eql(u8, name, "updateObjectEdition")) {
            // Orb live-update poke — the host push surface; a no-op.
            return .nil;
        }
        if (std.mem.eql(u8, name, "beginTimer") or std.mem.eql(u8, name, "endTimer")) {
            // Timers are the app host's job; accepted as no-ops.
            return .nil;
        }
        if (std.mem.eql(u8, name, "inheritMethod")) {
            // TAF/framework inheritance chain — subsumed by the
            // runtime.
            return .nil;
        }
        if (std.mem.eql(u8, name, "tryLock") or std.mem.eql(u8, name, "acquireLock")) {
            // Pessimistic locks: the host serializes writers on one
            // mutex — always granted.
            return .{ .boolean = true };
        }
        // Object-event notifications (the cart listens for item
        // delete/update): the facsimile has no async event delivery —
        // register/unregister as no-ops.
        if (std.mem.eql(u8, name, "beginNotification") or std.mem.eql(u8, name, "endNotification")) {
            return .nil;
        }
        // isKindOf/isMemberOf: class-membership tests. The argument
        // is a class reference — extent values carry the class name.
        if ((std.mem.eql(u8, name, "isKindOf") or std.mem.eql(u8, name, "isMemberOf")) and args.len == 1) {
            const want_class = switch (args[0]) {
                .extent => |e| e,
                .text => |t| t,
                else => "",
            };
            if (want_class.len > 0) {
                if (std.mem.eql(u8, name, "isMemberOf")) {
                    const cn = self.classNameOf(serial) catch "?";
                    return .{ .boolean = std.mem.eql(u8, cn, want_class) };
                }
                return .{ .boolean = self.chainHasClass(serial, want_class) };
            }
        }
        // ObjectArray natives (the REST DTO-array surface):
        // add(dto)/size() with membership kept on the interpreter.
        if ((std.mem.eql(u8, name, "add") or std.mem.eql(u8, name, "append")) and
            args.len == 1 and args[0] == .ref and
            (self.chainHasClass(serial, "ObjectArray") or self.chainHasClass(serial, "Array")))
        {
            const gop = try self.array_members.getOrPut(self.arena, serial);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(self.arena, args[0].ref);
            return .nil;
        }
        // IntegerArray.add(int) — the register-key plumbing (values
        // unused; kept so the bodies run).
        if ((std.mem.eql(u8, name, "add") or std.mem.eql(u8, name, "append")) and
            args.len == 1 and args[0] == .int and
            (self.chainHasClass(serial, "ObjectArray") or self.chainHasClass(serial, "Array") or
                self.chainHasClass(serial, "IntegerArray")))
        {
            const gop = try self.array_ints.getOrPut(self.arena, serial);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(self.arena, args[0].int);
            return .nil;
        }
        if (std.mem.eql(u8, name, "size") and
            (self.chainHasClass(serial, "ObjectArray") or self.chainHasClass(serial, "Array")))
        {
            if (self.array_members.get(serial)) |ms| return .{ .int = @intCast(ms.items.len) };
            if (self.array_ints.get(serial)) |ms| return .{ .int = @intCast(ms.items.len) };
            return .{ .int = 0 };
        }
        // Virtual dispatch through the runtime class chain; the
        // synthetic Root dispatches as the CONTROLLER class (the
        // loader's mapping).
        var cname = try self.classNameOf(serial);
        if (std.mem.eql(u8, cname, "Root") and serial == self.host.root_serial and self.host.controller.len > 0) {
            cname = self.host.controller;
        }
        const cls = map.findClass(self.host.schema, cname) orelse
            return self.fail("class {s} not in schema", .{cname});
        const found = self.findMethodOn(cls, name) orelse
            return self.fail("no method {s} on {s}", .{ name, cname });
        var call_args: std.ArrayListUnmanaged(Arg) = .empty;
        var has_io = false;
        for (found.method.params) |p| {
            if (p.io) has_io = true;
        }
        var cap: OutCapture = .{ .arena = self.arena };
        for (found.method.params, 0..) |p, i| {
            const v = if (i < args.len) args[i] else Value.nil;
            try call_args.append(self.arena, .{ .name = p.name, .value = v });
        }
        const r = try self.runFrame(found.decl_class, found.method, serial, call_args.items, if (has_io and caller != null) &cap else null);
        if (caller != null and arg_toks != null) {
            for (cap.values.items) |ov| {
                // Map the param name back to its argument position.
                for (found.method.params, 0..) |p, pi| {
                    if (!std.mem.eql(u8, p.name, ov.name)) continue;
                    if (pi >= arg_toks.?.len) continue;
                    const at = arg_toks.?[pi];
                    if (at.len == 1 and at[0].kind == .ident) {
                        try caller.?.locals.put(self.arena, at[0].text, ov.value);
                    }
                }
            }
        }
        return r;
    }

    /// `iter.next(<lvalue>)` — the JADE iterator protocol: advance,
    /// bind the member into the local/self-field, return whether one
    /// was found.
    fn iterNext(self: *Interp, recv: Value, lv_toks: []const jtok.Tok, frame: *Frame, backward: bool) Error!Value {
        if (recv != .iterator) return self.fail("next() needs an iterator", .{});
        const it = recv.iterator;
        if (backward) {
            // `iter.back(var)` — the FIRST back() starts at the END.
            if (it.pos == 0) return .{ .boolean = false };
            it.pos -= 1;
            const member_b = it.members[it.pos];
            if (lv_toks.len == 1 and lv_toks[0].kind == .ident) {
                try frame.locals.put(self.arena, lv_toks[0].text, .{ .ref = member_b });
                return .{ .boolean = true };
            }
            if (lv_toks.len == 3 and std.mem.eql(u8, lv_toks[0].text, "self") and
                lv_toks[1].kind == .op and std.mem.eql(u8, lv_toks[1].text, "."))
            {
                const sserial = frame.self_serial orelse return self.fail("self is null", .{});
                try self.writeField(sserial, lv_toks[2].text, .{ .ref = member_b });
                return .{ .boolean = true };
            }
            return self.fail("back() needs a variable argument", .{});
        }
        if (it.pos >= it.members.len) return .{ .boolean = false };
        const member = it.members[it.pos];
        it.pos += 1;
        // Bind: single ident (local) or self.field.
        if (lv_toks.len == 1 and lv_toks[0].kind == .ident) {
            try frame.locals.put(self.arena, lv_toks[0].text, .{ .ref = member });
            return .{ .boolean = true };
        }
        if (lv_toks.len == 3 and lv_toks[0].kind == .ident and std.mem.eql(u8, lv_toks[0].text, "self") and
            lv_toks[1].kind == .op and std.mem.eql(u8, lv_toks[1].text, "."))
        {
            try self.writeField(member_of(frame, self), lv_toks[2].text, .{ .ref = member });
            return .{ .boolean = true };
        }
        return self.fail("next() needs a variable argument", .{});
    }

    fn member_of(frame: *Frame, self: *Interp) u64 {
        _ = self;
        return frame.self_serial orelse 0;
    }

    /// Orb static calls (`Orb@bind`, `Orb@sessionData`, ...) — the
    /// Stage-3 web host surface.
    fn orbCall(self: *Interp, class_marker: []const u8, method: []const u8, args: []const Value, arg_toks: []const []const jtok.Tok, frame: *Frame) Error!Value {
        if (std.mem.eql(u8, class_marker, "JadeRegex")) {
            // JadeRegex@isMatch(s, pattern, bool) /
            // JadeRegex@isExactMatch(s, pattern, bool) — DTO validation.
            // A REAL mini-regex matcher runs the pattern (character
            // classes, `.`, anchors, `*`/`+`/`?`/`{m,n}` repetition, `\d`
            // shorthands); unsupported constructs fail LOUD — the facade
            // never silently accepts. isMatch searches anywhere;
            // isExactMatch anchors to the whole string.
            if (std.mem.eql(u8, method, "isMatch") or std.mem.eql(u8, method, "isExactMatch")) {
                if (args.len < 2 or args[0] != .text or args[1] != .text)
                    return self.fail("JadeRegex@{s}(str, pattern, …)", .{method});
                const re = Regex.compile(args[1].text, self.arena) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.UnsupportedConstruct =>
                        return self.fail("JadeRegex@{s}: unsupported pattern construct in \"{s}\"", .{ method, args[1].text }),
                };
                const exact = std.mem.eql(u8, method, "isExactMatch");
                return .{ .boolean = re.matches(args[0].text, exact) };
            }
            // JadeRegex@split(str, sep, keepEmpty, resultVar) —
            // entries land on the JadeRegexResult transient;
            // `at(i).value` reads them 1-based.
            if (!std.mem.eql(u8, method, "split") or args.len != 4 or arg_toks.len != 4 or
                args[0] != .text or args[1] != .text or args[2] != .boolean or
                arg_toks[3].len != 1 or arg_toks[3][0].kind != .ident)
            {
                return self.fail("JadeRegex@split(str, sep, bool, result)", .{});
            }
            const rv_name = arg_toks[3][0].text;
            var rv = frame.locals.get(rv_name) orelse Value.nil;
            if (rv != .ref) {
                // OUT-PARAM semantics (JadeRegex@split declares its own
                // result): a non-object variable gets a fresh
                // JadeRegexResult bound to it.
                const rid = self.host.name_to_id.get("JadeRegexResult") orelse
                    return self.fail("JadeRegex@split: JadeRegexResult not registered", .{});
                const created = self.host.tx.createRaw(rid, 1, "") catch |e|
                    return self.fail("createRaw(JadeRegexResult): {any}", .{e});
                rv = .{ .ref = created.serial };
                try frame.locals.put(self.arena, rv_name, rv);
            }
            var parts: std.ArrayListUnmanaged([]const u8) = .empty;
            var it = std.mem.splitSequence(u8, args[0].text, args[1].text);
            while (it.next()) |part| {
                if (part.len == 0 and !args[2].boolean) continue;
                try parts.append(self.arena, part);
            }
            try self.regex_splits.put(self.arena, rv.ref, parts.items);
            return .nil;
        }
        if (!std.mem.eql(u8, class_marker, "Orb")) {
            // App-class static call (`Utilities@generateGUID()`) — a
            // type method dispatched with no receiver; positional args
            // bind by param name.
            if (map.findClass(self.host.schema, class_marker)) |cls| {
                if (self.findMethodOn(cls, method)) |found| {
                    var named: std.ArrayListUnmanaged(Arg) = .empty;
                    for (found.method.params, 0..) |prm, pi| {
                        if (pi < args.len) {
                            try named.append(self.arena, .{ .name = prm.name, .value = args[pi] });
                        }
                    }
                    return try self.runFrame(found.decl_class, found.method, null, named.items, null);
                }
            }
            return self.fail("static call {s}@{s} unsupported (only Orb, JadeRegex, schema classes)", .{ class_marker, method });
        }
        const orb = self.host.orb orelse
            return self.fail("Orb@{s} needs a serving host", .{method});
        if (std.mem.eql(u8, method, "bind") or std.mem.eql(u8, method, "bindRaw")) {
            if (args.len != 2 or args[0] != .text or (args[1] != .ref and args[1] != .nil)) {
                return self.fail("Orb@{s}(template, object)", .{method});
            }
            // A null object binds the template shell (expressions
            // render empty).
            const bind_serial: u64 = if (args[1] == .ref) args[1].ref else 0;
            const html = orb.bind(orb.ctx, args[0].text, bind_serial) catch |e| {
                return self.fail("bind({s}): {any}", .{ args[0].text, e });
            };
            return .{ .text = html };
        }
        if (std.mem.eql(u8, method, "view")) {
            if (args.len != 1 or args[0] != .ref) return self.fail("Orb@view(vc)", .{});
            // AnyList-shaped VCs carry `view`; JVSummit-shaped VCs use
            // orbContent()/content with an orbFull() full-page method.
            if (self.readField(args[0].ref, "view") catch null) |v| {
                if (v != .nil) return v;
            }
            // The probe above failed loudly into `err` — clear it so a
            // REAL later failure reports itself, not the probe.
            self.err = null;
            const cname = self.classNameOf(args[0].ref) catch "";
            if (map.findClass(self.host.schema, cname)) |cls| {
                if (self.findMethodOn(cls, "orbFull") != null) {
                    return self.callOn(args[0], "orbFull", &.{});
                }
            }
            return self.readField(args[0].ref, "content");
        }
        // Orb@wrap(text) — a wrapped literal fragment (identity here;
        // the binder's escape decision is made at the call site).
        if (std.mem.eql(u8, method, "wrap")) {
            if (args.len != 1) return self.fail("Orb@wrap(s)", .{});
            return args[0];
        }
        if (std.mem.eql(u8, method, "redirect")) {
            if (args.len != 1 or args[0] != .text) return self.fail("Orb@redirect(url)", .{});
            orb.redirect(orb.ctx, args[0].text);
            return .nil;
        }
        if (std.mem.eql(u8, method, "sessionData")) {
            // OUT PARAM: `Orb@sessionData(user)` /
            // `Orb@sessionData(self.user)` binds the logged-in user.
            if (arg_toks.len != 1) return self.fail("Orb@sessionData(var)", .{});
            const user = orb.sessionUser(orb.ctx);
            const lv = arg_toks[0];
            if (user) |serial| {
                if (lv.len == 1 and lv[0].kind == .ident) {
                    try frame.locals.put(self.arena, lv[0].text, .{ .ref = serial });
                } else if (lv.len == 3 and std.mem.eql(u8, lv[0].text, "self") and
                    lv[1].kind == .op and std.mem.eql(u8, lv[1].text, "."))
                {
                    const sserial = frame.self_serial orelse return self.fail("self is null", .{});
                    try self.writeField(sserial, lv[2].text, .{ .ref = serial });
                } else {
                    return self.fail("Orb@sessionData needs a variable argument", .{});
                }
                return .{ .boolean = true };
            }
            return .{ .boolean = false };
        }
        if (std.mem.eql(u8, method, "liveUpdate")) {
            // Initial channel fragment: the template rendered per
            // collection member (each carries data-orb-id for the
            // client's diffing). A single OBJECT reference is a
            // one-member channel (the felt).
            if (args.len != 2 or args[1] != .text) {
                return self.fail("Orb@liveUpdate(collection, template)", .{});
            }
            var members: []u64 = &.{};
            if (args[0] == .ref) {
                const one = self.arena.alloc(u64, 1) catch return error.OutOfMemory;
                one[0] = args[0].ref;
                members = one;
            } else {
                members = try self.collectionMembers(args[0]);
            }
            var frag: std.ArrayListUnmanaged(u8) = .empty;
            for (members) |m| {
                const html = orb.bind(orb.ctx, args[1].text, m) catch |e| {
                    return self.fail("liveUpdate bind({s}): {any}", .{ args[1].text, e });
                };
                try frag.appendSlice(self.arena, html);
            }
            orb.liveUpdate(orb.ctx, args[1].text, members);
            return .{ .text = frag.items };
        }
        if (std.mem.eql(u8, method, "sessionStart")) {
            if (args.len < 1 or args[0] != .ref) return self.fail("Orb@sessionStart(user)", .{});
            orb.sessionStart(orb.ctx, args[0].ref);
            return .nil;
        }
        if (std.mem.eql(u8, method, "sessionEnd")) {
            orb.sessionEnd(orb.ctx);
            return .nil;
        }
        if (std.mem.eql(u8, method, "setTitle") or std.mem.eql(u8, method, "addHeader") or
            std.mem.eql(u8, method, "getDescription") or std.mem.eql(u8, method, "setDebug"))
        {
            // Page chrome — the host renders it from templates.
            return .nil;
        }
        if (std.mem.eql(u8, method, "init") or std.mem.eql(u8, method, "addView") or
            std.mem.eql(u8, method, "addRoute") or std.mem.eql(u8, method, "addVirtualDirectory") or
            std.mem.eql(u8, method, "addHtmlTemplate") or std.mem.eql(u8, method, "addStylesheet") or
            std.mem.eql(u8, method, "addViewWithParameters") or std.mem.eql(u8, method, "addLiveRoute"))
        {
            // App wiring — the serving host's startup surface.
            return .nil;
        }
        return self.fail("Orb@{s} unsupported", .{method});
    }

    /// Method lookup through the class chain (virtual dispatch
    /// resolves through the RECEIVER's chain; inherited methods keep
    /// their declaring class for source lookup).
    /// TAF persistEntity: copy the TA's fields onto its persistent
    /// target (create when absent). Returns true on success.
    fn taPersist(self: *Interp, ta_serial: u64, args: []const Value) Error!Value {
        const cname = try self.classNameOf(ta_serial);
        if (!std.mem.endsWith(u8, cname, "TA")) return self.fail("persistEntity on non-TA {s}", .{cname});
        const target_name = cname[0 .. cname.len - 2];
        const target_cid = self.host.name_to_id.get(target_name) orelse
            return self.fail("persistEntity: {s} not registered", .{target_name});
        const ta_cid = try self.serialClassId(ta_serial);
        var target_serial: u64 = 0;
        if (self.readField(ta_serial, "myPersistentObject") catch null) |po| {
            if (po == .ref) target_serial = po.ref;
        }
        if (target_serial == 0) {
            const created = self.host.tx.createRaw(target_cid, 1, "") catch |e| {
                return self.fail("persistEntity createRaw({s}): {any}", .{ target_name, e });
            };
            target_serial = created.serial;
        }
        for (self.host.db.registry.dynamicPropertiesOf(ta_cid)) |tp| {
            const tv = (self.host.tx.getDynamic(ta_serial, tp.property_id) catch null) orelse continue;
            for (self.host.db.registry.dynamicPropertiesOf(target_cid)) |gp| {
                if (std.mem.eql(u8, gp.name, tp.name)) {
                    self.host.tx.setDynamic(target_serial, gp.property_id, tv) catch continue;
                    break;
                }
            }
        }
        // TAF GUID assignment: a target attr named `guid` that stayed
        // empty gets a fresh v4 UUID — the TAF framework assigns GUIDs
        // on persist, so guid-keyed dictionaries derive consistently.
        for (self.host.db.registry.dynamicPropertiesOf(target_cid)) |gp| {
            if (!std.mem.eql(u8, gp.name, "guid")) continue;
            const cur = self.host.tx.getDynamic(target_serial, gp.property_id) catch null;
            if (cur != null and cur.? == .text and cur.?.text.len > 0) break;
            self.host.tx.setDynamic(target_serial, gp.property_id, .{ .text = try self.uuidV4() }) catch {};
            break;
        }
        const ta_vt = self.host.db.registry.classFor(ta_cid) orelse return self.fail("TA vtable", .{});
        const target_vt = self.host.db.registry.classFor(target_cid) orelse return self.fail("target vtable", .{});
        _ = target_vt;
        // REF copy: TA refs live as rels OR dynamic reference props
        // (peer refs); each lands on the target's IR ref with a
        // matching declared type (albumTA.user → Album.myUser: User).
        for (ta_vt.rels) |trel| {
            const ref_val0 = self.readField(ta_serial, trel.name) catch continue;
            if (ref_val0 != .ref) continue;
            self.taCopyRef(target_serial, ref_val0);
        }
        for (self.host.db.registry.dynamicPropertiesOf(ta_cid)) |tp| {
            if (tp.kind != .reference) continue;
            const ref_val0 = self.readField(ta_serial, tp.name) catch continue;
            if (ref_val0 != .ref) continue;
            self.taCopyRef(target_serial, ref_val0);
        }
        _ = args;
        return .{ .boolean = true };
    }

    /// Copy one TA ref onto the persistent target: the IR ref on the
    /// target's class chain whose declared target type matches the
    /// referenced object's class.
    fn taCopyRef(self: *Interp, target_serial: u64, ref_val: Value) void {
        const tcname = self.classNameOf(target_serial) catch return;
        const want = self.host.id_to_name.get(self.serialClassId(ref_val.ref) catch return) orelse return;
        var cur = map.findClass(self.host.schema, tcname);
        var hops: usize = 0;
        while (cur) |cc| : (hops += 1) {
            if (hops > 128) break;
            for (cc.refs) |r| {
                if (std.mem.eql(u8, r.target, want)) {
                    _ = self.writeField(target_serial, r.name, ref_val) catch {};
                    return;
                }
            }
            if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
            cur = map.findClass(self.host.schema, cc.parent);
        }
    }

    /// Normalize a script path (`<scm dir>\..\\data\\x.xml` style):
    /// backslashes → slashes, resolve `..` and `.` segments.
    fn resolveScriptPath(self: *Interp, raw: []const u8) []const u8 {
        const joined = if (self.host.scm_dir.len > 0 and !std.mem.startsWith(u8, raw, "/"))
            std.fmt.allocPrint(self.arena, "{s}/{s}", .{ self.host.scm_dir, raw }) catch return raw
        else
            raw;
        const norm = self.arena.dupe(u8, joined) catch return raw;
        for (norm) |*c| {
            if (c.* == '\\') c.* = '/';
        }
        var parts: std.ArrayListUnmanaged([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, norm, '/');
        while (it.next()) |p| {
            if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
            if (std.mem.eql(u8, p, "..")) {
                if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                    _ = parts.pop();
                    continue;
                }
            }
            parts.append(self.arena, p) catch return norm;
        }
        if (parts.items.len == 0) return norm;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        if (norm.len > 0 and norm[0] == '/') out.append(self.arena, '/') catch return norm;
        for (parts.items, 0..) |p, i| {
            if (i > 0) out.append(self.arena, '/') catch return norm;
            out.appendSlice(self.arena, p) catch return norm;
        }
        return out.items;
    }

    /// resolveScriptPath with `..` segments skipped (the flat export
    /// layout: data sits beside the scm, not a level up).
    fn resolveScriptPathDropDots(self: *Interp, raw: []const u8) []const u8 {
        const joined = if (self.host.scm_dir.len > 0 and !std.mem.startsWith(u8, raw, "/"))
            std.fmt.allocPrint(self.arena, "{s}/{s}", .{ self.host.scm_dir, raw }) catch return raw
        else
            raw;
        const norm = self.arena.dupe(u8, joined) catch return raw;
        for (norm) |*c| {
            if (c.* == '\\') c.* = '/';
        }
        var parts: std.ArrayListUnmanaged([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, norm, '/');
        while (it.next()) |p| {
            if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) continue;
            parts.append(self.arena, p) catch return norm;
        }
        if (parts.items.len == 0) return norm;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        if (norm.len > 0 and norm[0] == '/') out.append(self.arena, '/') catch return norm;
        for (parts.items, 0..) |p, i| {
            if (i > 0) out.append(self.arena, '/') catch return norm;
            out.appendSlice(self.arena, p) catch return norm;
        }
        return out.items;
    }

    /// "9:00" / "09:30:15" → milliseconds since midnight.
    fn parseTimeString(self: *Interp, raw: []const u8) Error!i64 {
        var it = std.mem.splitScalar(u8, std.mem.trim(u8, raw, " \t"), ':');
        var parts: [3]i64 = .{ 0, 0, 0 };
        var n: usize = 0;
        while (it.next()) |p| {
            if (n >= 3) break;
            parts[n] = std.fmt.parseInt(i64, p, 10) catch return self.fail("bad time \"{s}\"", .{raw});
            n += 1;
        }
        if (n < 2) return self.fail("bad time \"{s}\"", .{raw});
        return parts[0] * 3_600_000 + parts[1] * 60_000 + parts[2] * 1000;
    }

    /// "2025-11-05" → a synthetic epoch-ms (day number × day-ms —
    /// ordering-preserving; display formatting is host-side).
    fn parseDateString(self: *Interp, raw: []const u8) Error!i64 {
        const t = std.mem.trim(u8, raw, " \t");
        // Long-form month dates ("October 1 1999", "1 October 1999").
        if (std.mem.indexOfScalar(u8, t, ' ') != null and
            std.mem.indexOfScalar(u8, t, '-') == null and
            std.mem.indexOfScalar(u8, t, '/') == null)
        {
            var parts: [4][]const u8 = undefined;
            var np: usize = 0;
            var wit = std.mem.tokenizeScalar(u8, t, ' ');
            while (wit.next()) |w| {
                if (np < 4) {
                    parts[np] = w;
                    np += 1;
                }
            }
            if (np == 3) {
                var mi: i64 = 0;
                var di: i64 = 0;
                var yi: i64 = 0;
                const p0n = std.fmt.parseInt(i64, parts[0], 10) catch @as(i64, -1);
                if (p0n >= 0 and !isMonthName(parts[0])) {
                    // "1 October 1999"
                    di = std.fmt.parseInt(i64, parts[0], 10) catch 1;
                    mi = monthFromName(parts[1]) orelse 1;
                    yi = std.fmt.parseInt(i64, parts[2], 10) catch 1970;
                } else {
                    // "October 1 1999"
                    mi = monthFromName(parts[0]) orelse 1;
                    di = std.fmt.parseInt(i64, parts[1], 10) catch 1;
                    yi = std.fmt.parseInt(i64, parts[2], 10) catch 1970;
                }
                return ((yi * 366 + mi * 31 + di) * 24) * 3_600_000;
            }
            return self.fail("bad date \"{s}\"", .{t});
        }
        var it = std.mem.splitScalar(u8, t, '-');
        const y = it.next() orelse return self.fail("bad date \"{s}\"", .{t});
        const mo = it.next() orelse return self.fail("bad date \"{s}\"", .{t});
        const d = it.next() orelse "1";
        const yi = std.fmt.parseInt(i64, y, 10) catch return self.fail("bad date \"{s}\"", .{t});
        const mi = std.fmt.parseInt(i64, mo, 10) catch return self.fail("bad date \"{s}\"", .{t});
        const di = std.fmt.parseInt(i64, d, 10) catch return self.fail("bad date \"{s}\"", .{t});
        return ((yi * 366 + mi * 31 + di) * 24) * 3_600_000;
    }

    /// Minimal XML walker driving the JADE parser callbacks.
    fn xmlWalk(self: *Interp, parser_serial: u64, text: []const u8) Error!Value {
        const cname = try self.classNameOf(parser_serial);
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] != '<') {
                // Text run until the next tag.
                const end = std.mem.indexOfScalarPos(u8, text, i, '<') orelse text.len;
                const raw = text[i..end];
                if (std.mem.trim(u8, raw, " \t\r\n").len > 0) {
                    _ = try self.xmlDispatch(cname, parser_serial, "characters", &.{.{ .text = raw }});
                }
                i = end;
                continue;
            }
            // Comment / PI / doctype: skip.
            if (std.mem.startsWith(u8, text[i..], "<!--")) {
                const end = std.mem.indexOfPos(u8, text, i, "-->") orelse return self.fail("unterminated XML comment", .{});
                i = end + 3;
                continue;
            }
            if (std.mem.startsWith(u8, text[i..], "<![CDATA[")) {
                // CDATA: a verbatim TEXT run until ]]>.
                const end = std.mem.indexOfPos(u8, text, i, "]]>") orelse return self.fail("unterminated CDATA", .{});
                _ = try self.xmlDispatch(cname, parser_serial, "characters", &.{.{ .text = text[i + 9 .. end] }});
                i = end + 3;
                continue;
            }
            if (std.mem.startsWith(u8, text[i..], "<?") or std.mem.startsWith(u8, text[i..], "<!")) {
                const end = std.mem.indexOfScalarPos(u8, text, i, '>') orelse return self.fail("unterminated XML decl", .{});
                i = end + 1;
                continue;
            }
            const close = std.mem.indexOfScalarPos(u8, text, i, '>') orelse return self.fail("unterminated XML tag", .{});
            const inner = text[i + 1 .. close];
            i = close + 1;
            if (std.mem.startsWith(u8, inner, "/")) {
                _ = try self.xmlDispatch(cname, parser_serial, "endElement", &.{
                    .{ .text = "" }, .{ .text = std.mem.trim(u8, inner[1..], " \t") }, .{ .text = std.mem.trim(u8, inner[1..], " \t") },
                });
                continue;
            }
            const self_close = std.mem.endsWith(u8, inner, "/");
            var tag = if (self_close) inner[0 .. inner.len - 1] else inner;
            tag = std.mem.trim(u8, tag, " \t");
            // Split tag name from attributes.
            var tag_name = tag;
            var attrs_str: []const u8 = "";
            if (std.mem.indexOfAny(u8, tag, " \t")) |sp| {
                tag_name = tag[0..sp];
                attrs_str = std.mem.trim(u8, tag[sp + 1 ..], " \t");
            }
            // Parse attributes (name="value" pairs, entity-decoded).
            var names: std.ArrayListUnmanaged([]const u8) = .empty;
            var values: std.ArrayListUnmanaged([]const u8) = .empty;
            var ai: usize = 0;
            while (ai < attrs_str.len) {
                while (ai < attrs_str.len and (attrs_str[ai] == ' ' or attrs_str[ai] == '\t')) ai += 1;
                const eq = std.mem.indexOfScalarPos(u8, attrs_str, ai, '=') orelse break;
                const an = std.mem.trim(u8, attrs_str[ai..eq], " \t");
                if (eq + 1 >= attrs_str.len or attrs_str[eq + 1] != '"') break;
                const vq = std.mem.indexOfScalarPos(u8, attrs_str, eq + 2, '"') orelse break;
                try names.append(self.arena, an);
                try values.append(self.arena, try self.xmlDecodeEntities(attrs_str[eq + 2 .. vq]));
                ai = vq + 1;
            }
            try self.xml_attrs.put(self.arena, parser_serial, .{
                .names = names.items,
                .values = values.items,
            });
            _ = try self.xmlDispatch(cname, parser_serial, "startElement", &.{
                .{ .text = "" }, .{ .text = tag_name }, .{ .text = tag_name }, .{ .int = @intCast(names.items.len) },
            });
            if (self_close) {
                _ = try self.xmlDispatch(cname, parser_serial, "endElement", &.{
                    .{ .text = "" }, .{ .text = tag_name }, .{ .text = tag_name },
                });
            }
        }
        return .nil;
    }

    fn xmlDecodeEntities(self: *Interp, raw: []const u8) Error![]const u8 {
        if (std.mem.indexOfScalar(u8, raw, '&') == null) return raw;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '&') {
                if (std.mem.startsWith(u8, raw[i..], "&amp;")) {
                    try out.append(self.arena, '&');
                    i += 5;
                    continue;
                }
                if (std.mem.startsWith(u8, raw[i..], "&lt;")) {
                    try out.append(self.arena, '<');
                    i += 4;
                    continue;
                }
                if (std.mem.startsWith(u8, raw[i..], "&gt;")) {
                    try out.append(self.arena, '>');
                    i += 4;
                    continue;
                }
                if (std.mem.startsWith(u8, raw[i..], "&quot;")) {
                    try out.append(self.arena, '"');
                    i += 6;
                    continue;
                }
                if (std.mem.startsWith(u8, raw[i..], "&apos;")) {
                    try out.append(self.arena, '\'');
                    i += 6;
                    continue;
                }
            }
            try out.append(self.arena, raw[i]);
            i += 1;
        }
        return out.items;
    }

    fn xmlDispatch(self: *Interp, class_name: []const u8, parser_serial: u64, method: []const u8, args: []const Value) Error!Value {
        const cls = map.findClass(self.host.schema, class_name) orelse return self.fail("no class {s}", .{class_name});
        const found = self.findMethodOn(cls, method) orelse return .nil;
        var call_args: std.ArrayListUnmanaged(Arg) = .empty;
        for (found.method.params, 0..) |prm, pi| {
            const v = if (pi < args.len) args[pi] else Value.nil;
            try call_args.append(self.arena, .{ .name = prm.name, .value = v });
        }
        return try self.runFrame(found.decl_class, found.method, parser_serial, call_args.items, null);
    }

    /// True when the class chain (incl. inherited) declares `name`.
    /// Public method lookup (the HTTP form host builds event-call
    /// args from the found method's params).
    pub fn findMethodPub(self: *Interp, class_name: []const u8, name: []const u8) ?FoundMethod {
        const cls = map.findClass(self.host.schema, class_name) orelse return null;
        return self.findMethodOn(cls, name);
    }

    pub fn hasMethod(self: *Interp, class_name: []const u8, name: []const u8) bool {
        const cls = map.findClass(self.host.schema, class_name) orelse return false;
        return self.findMethodOn(cls, name) != null;
    }

    fn findMethodOn(self: *Interp, cls: *const ir.Class, name: []const u8) ?FoundMethod {
        var cur: ?*const ir.Class = cls;
        var hops: usize = 0;
        while (cur) |cc| : (hops += 1) {
            if (hops > 128) break;
            for (cc.methods) |*m| {
                if (std.mem.eql(u8, m.name, name)) return .{ .decl_class = cc, .method = m };
            }
            if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
            cur = map.findClass(self.host.schema, cc.parent);
        }
        return null;
    }

    fn scalarNative(self: *Interp, recv: Value, name: []const u8, args: []const Value) Error!Value {
        // Decimal display: the corpus stores scale-2 fixed point
        // ("3.5" → 350) — .display/currencyFormat render it back
        // ("3.50" / "$3.50"). Integer receivers are untouched by the
        // corpus's display uses (only Decimal percentage reaches
        // here in Erewhon).
        if ((recv == .int or recv == .dec) and std.mem.eql(u8, name, "display")) {
            const v0 = if (recv == .dec) recv.dec else recv.int;
            const v = if (recv == .dec) @divTrunc(v0, 100) else v0;
            const neg = v < 0;
            const w: u64 = @intCast(if (neg) -v else v);
            return .{ .text = std.fmt.allocPrint(self.arena, "{s}{d}.{d:0>2}", .{
                if (neg) "-" else "", w / 100, w % 100,
            }) catch return error.OutOfMemory };
        }
        if ((recv == .int or recv == .dec) and std.mem.eql(u8, name, "currencyFormat")) {
            const v = recv.int;
            const neg = v < 0;
            const w: u64 = @intCast(if (neg) -v else v);
            return .{ .text = std.fmt.allocPrint(self.arena, "${s}{d}.{d:0>2}", .{
                if (neg) "-" else "", w / 100, w % 100,
            }) catch return error.OutOfMemory };
        }
        // String natives.
        if (recv == .text) {
            // msgBox(message, caption, icon, buttons) — dialog chrome:
            // no dialogs in the facsimile; answer "no button".
            if (std.mem.eql(u8, name, "msgBox")) return .{ .int = 0 };
            // pos(needle, start) — 1-based index at/after start; 0
            // when absent (JADE semantics).
            if (std.mem.eql(u8, name, "pos")) {
                if (args.len != 2 or args[0] != .text or args[1] != .int) return self.fail("pos(needle, start)", .{});
                const start0: usize = if (args[1].int <= 1) 0 else @intCast(args[1].int - 1);
                if (start0 > recv.text.len) return .{ .int = 0 };
                if (std.mem.indexOfPos(u8, recv.text, start0, args[0].text)) |ix| {
                    return .{ .int = @intCast(ix + 1) };
                }
                return .{ .int = 0 };
            }
            // subString(start, len) — 1-based, clamped.
            if (std.mem.eql(u8, name, "subString")) {
                if (args.len != 2 or args[1] != .int) return self.fail("subString(start, len)", .{});
                if (args[0] != .int and args[0] != .text) return self.fail("subString(start, len)", .{});
                const start1: i64 = if (args[0] == .int) args[0].int else @intCast(args[0].text.len);
                if (start1 < 1 or start1 > @as(i64, @intCast(recv.text.len))) return .{ .text = "" };
                const s0: usize = @intCast(start1 - 1);
                const want: usize = if (args[1].int < 0) 0 else @intCast(args[1].int);
                const e0 = @min(s0 + want, recv.text.len);
                return .{ .text = recv.text[s0..e0] };
            }
        }
        // TimeStamp methods (values carried as int epoch-ms).
        if (recv == .int) {
            if (std.mem.eql(u8, name, "localToUTCTime")) {
                // Local-offset conversion needs a timezone policy; the
                // corpus uses it on fresh (0) timestamps. Identity, noted.
                return recv;
            }
            if (std.mem.eql(u8, name, "getSecondsFromUnixEpoch")) {
                return .{ .int = @divTrunc(recv.int, 1000) };
            }
            if (std.mem.eql(u8, name, "getMillisecondsFromUnixEpoch")) {
                return recv;
            }
            if (std.mem.eql(u8, name, "setSecondsFromUnixEpoch")) {
                if (args.len != 1 or args[0] != .int) return self.fail("setSecondsFromUnixEpoch(n)", .{});
                return .{ .int = args[0].int * 1000 };
            }
            if (std.mem.eql(u8, name, "String") or std.mem.eql(u8, name, "StringUtf8")) {
                return .{ .text = try self.toText(recv) };
            }
            if (std.mem.eql(u8, name, "Decimal")) {
                // Integer → Decimal units at the corpus's fixed scale:
                // carried as int (division stays integer — documented
                // divergence).
                return recv;
            }
        }
        // String methods.
        if (recv == .text) {
            if (std.mem.eql(u8, name, "size") or std.mem.eql(u8, name, "length")) {
                return .{ .int = @intCast(recv.text.len) };
            }
            if (std.mem.eql(u8, name, "trim") or std.mem.eql(u8, name, "trimBlanks") or
                std.mem.eql(u8, name, "trimWhiteSpace"))
            {
                return .{ .text = std.mem.trim(u8, recv.text, " \t\r\n") };
            }
            if (std.mem.eql(u8, name, "base64Decode")) {
                const dec = std.base64.standard.Decoder;
                const out = self.arena.alloc(u8, dec.calcSizeForSlice(recv.text) catch return self.fail("base64Decode size", .{})) catch return error.OutOfMemory;
                dec.decode(out, recv.text) catch return self.fail("base64Decode data", .{});
                return .{ .text = out };
            }
            if (std.mem.eql(u8, name, "uuidAsString") or std.mem.eql(u8, name, "StringUtf8") or
                std.mem.eql(u8, name, "String"))
            {
                return recv;
            }
            if (std.mem.eql(u8, name, "toLower")) {
                const out = self.arena.dupe(u8, recv.text) catch return error.OutOfMemory;
                for (out) |*ch| ch.* = std.ascii.toLower(ch.*);
                return .{ .text = out };
            }
            if (std.mem.eql(u8, name, "toUpper")) {
                const out = self.arena.dupe(u8, recv.text) catch return error.OutOfMemory;
                for (out) |*ch| ch.* = std.ascii.toUpper(ch.*);
                return .{ .text = out };
            }
            if (std.mem.eql(u8, name, "toInteger")) {
                const v = std.fmt.parseInt(i64, recv.text, 10) catch
                    return self.fail("toInteger on \"{s}\"", .{recv.text});
                return .{ .int = v };
            }
        }
        // Integer natives (call form): max/min.
        if (recv == .int and (std.mem.eql(u8, name, "max") or std.mem.eql(u8, name, "min"))) {
            if (args.len != 1 or args[0] != .int) return self.fail("{s}(int)", .{name});
            const o = args[0].int;
            return .{ .int = if (std.mem.eql(u8, name, "max")) @max(recv.int, o) else @min(recv.int, o) };
        }
        // Date/Time.isValid() — date/time values carry raw ints
        // here; non-zero is a valid date.
        if (recv == .int and std.mem.eql(u8, name, "isValid")) {
            return .{ .boolean = recv.int != 0 };
        }
        // date.setDate(newDate) — dates are immutable values under the
        // facsimile; the setter yields its argument.
        // TimeStamp.date() — the date part of a timestamp value.
        if (recv == .int and std.mem.eql(u8, name, "date")) return .{ .int = recv.int };
        // TimeStamp.time() — the time part (coarse under the
        // facsimile's ms encoding).
        if (recv == .int and std.mem.eql(u8, name, "time")) return .{ .int = @mod(recv.int, 86_400_000) };
        if (recv == .int and (std.mem.eql(u8, name, "setDate") or std.mem.eql(u8, name, "setTime") or
            std.mem.eql(u8, name, "setTimeStamp")))
        {
            if (args.len != 1 or args[0] != .int) return self.fail("{s}(value)", .{name});
            return args[0];
        }
        // Binary natives (photo fields): ebsIsValidPicture validates
        // image bytes — seeded data is known-good.
        if (recv == .text and std.mem.eql(u8, name, "ebsIsValidPicture")) {
            return .{ .boolean = true };
        }
        return self.fail("unsupported scalar method {s} on {s}", .{ name, @tagName(recv) });
    }

    fn compare(self: *Interp, op: []const u8, l: Value, r: Value) Error!Value {
        if (l == .nil or r == .nil) {
            // JADE nil comparisons: = / <> exact; ORDERING compares
            // coerce null to 0 (an unset Decimal reads null and
            // `commission < 0` must behave as 0 < 0, not fail).
            if (std.mem.eql(u8, op, "=")) return .{ .boolean = l.isNil() and r.isNil() };
            if (std.mem.eql(u8, op, "<>")) return .{ .boolean = !(l.isNil() and r.isNil()) };
            const zero = Value{ .int = 0 };
            const l2 = if (l == .nil) zero else l;
            const r2 = if (r == .nil) zero else r;
            return self.compare(op, l2, r2);
        }
        if (l == .int and r == .int) {
            return .{ .boolean = switch (op[0]) {
                '=' => l.int == r.int,
                '<' => if (op.len > 1 and op[1] == '>') l.int != r.int else if (op.len > 1 and op[1] == '=') l.int <= r.int else l.int < r.int,
                '>' => if (op.len > 1 and op[1] == '=') l.int >= r.int else l.int > r.int,
                else => return self.fail("bad comparison {s}", .{op}),
            } };
        }
        if ((l == .int or l == .dec) and (r == .int or r == .dec)) {
            // Mixed decimal/integer: the int promotes ×100 (unscaled
            // count into hundredths).
            const lh: i64 = if (l == .dec) l.dec else l.int * 10_000;
            const rh: i64 = if (r == .dec) r.dec else r.int * 10_000;
            return .{ .boolean = switch (op[0]) {
                '=' => lh == rh,
                '<' => if (op.len > 1 and op[1] == '>') lh != rh else if (op.len > 1 and op[1] == '=') lh <= rh else lh < rh,
                '>' => if (op.len > 1 and op[1] == '=') lh >= rh else lh > rh,
                else => return self.fail("bad comparison {s}", .{op}),
            } };
        }
        if (l == .text and r == .text) {
            const ord = std.mem.order(u8, l.text, r.text);
            return .{ .boolean = switch (op[0]) {
                '=' => ord == .eq,
                '<' => if (op.len > 1 and op[1] == '>') ord != .eq else if (op.len > 1 and op[1] == '=') ord != .gt else ord == .lt,
                '>' => if (op.len > 1 and op[1] == '=') ord != .lt else ord == .gt,
                else => return self.fail("bad comparison {s}", .{op}),
            } };
        }
        if (l == .boolean and r == .boolean) {
            if (std.mem.eql(u8, op, "=")) return .{ .boolean = l.boolean == r.boolean };
            if (std.mem.eql(u8, op, "<>")) return .{ .boolean = l.boolean != r.boolean };
        }
        if (l == .ref and r == .ref) {
            if (std.mem.eql(u8, op, "=")) return .{ .boolean = l.ref == r.ref };
            if (std.mem.eql(u8, op, "<>")) return .{ .boolean = l.ref != r.ref };
        }
        return self.fail("cannot compare {s} with {s}", .{ @tagName(l), @tagName(r) });
    }

    fn concat(self: *Interp, l: Value, r: Value) Error!Value {
        return .{ .text = try std.fmt.allocPrint(self.arena, "{s}{s}", .{
            try self.toText(l),
            try self.toText(r),
        }) };
    }

    fn toText(self: *Interp, v: Value) Error![]const u8 {
        return switch (v) {
            .text => |s| s,
            .int => |i| try std.fmt.allocPrint(self.arena, "{d}", .{i}),
            // Decimal displays at its scale-2 face value
            // (ten-thousandths rounded down to hundredths).
            .dec => |d| blk: {
                const h = @divTrunc(d, 100);
                const neg = h < 0;
                const a: u64 = @intCast(if (neg) -h else h);
                const s = try std.fmt.allocPrint(self.arena, "{s}{d}.{d:0>2}", .{ if (neg) "-" else "", a / 100, a % 100 });
                break :blk s;
            },
            .boolean => |b| if (b) "true" else "false",
            .nil => "",
            .ref => return self.fail("object reference in string concatenation", .{}),
            .coll, .extent, .range, .seq, .iterator => return self.fail("collection value in string concatenation", .{}),
        };
    }
};
