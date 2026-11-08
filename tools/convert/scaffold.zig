//! scaffold.zig — P2 app scaffolding: emit a compiling, runnable app
//! skeleton from a parsed schema (models + routes + engine stubs +
//! main + build.zig + README). Everything deterministic; regenerate
//! freely. Method bodies are TODOs with faithful JADE signatures.

const std = @import("std");
const ir = @import("ir.zig");
const map = @import("map.zig");
const emit = @import("emit.zig");
const xlate = @import("xlate.zig");

pub const File = struct {
    path: []const u8,
    body: []const u8,
};

const W = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,

    fn p(self: *W, comptime fmt: []const u8, args: anytype) !void {
        try self.buf.print(self.alloc, fmt, args);
    }
};

/// JADE method param type → Zig (schema classes map to Ref(Class)).
fn zigType(a: *map.Analysis, tn: []const u8) []const u8 {
    if (a.classByName(tn)) |c| {
        if (a.roleOf(c) == .domain) {
            const p = std.fmt.allocPrint(a.alloc, "Ref(models.{s})", .{tn}) catch return "[]const u8";
            return p;
        }
        // JADE Array params: the zom shape is the element SeqRef
        if (a.roleOf(c) == .array and c.elem_class.len > 0) {
            const p = std.fmt.allocPrint(a.alloc, "zom.SeqRef(models.{s})", .{c.elem_class}) catch return "[]const u8";
            return p;
        }
        // TAF transaction agents + transient hook-param classes: the
        // prelude STRUCTS (emitTaStructs), by value. Only PARAM types
        // get structs — locals of these classes keep hand-shape TODOs.
        if (a.roleOf(c) == .taf or a.roleOf(c) == .transient) {
            return tn;
        }
    }
    if (std.mem.eql(u8, tn, "String") or std.mem.eql(u8, tn, "StringUtf8")) return "[]const u8";
    if (std.mem.eql(u8, tn, "Integer") or std.mem.eql(u8, tn, "Integer64")) return "i64";
    if (std.mem.eql(u8, tn, "Boolean")) return "bool";
    if (std.mem.eql(u8, tn, "Character")) return "u8";
    if (std.mem.eql(u8, tn, "Real")) return "f64";
    if (std.mem.eql(u8, tn, "Date")) return "zom.Date";
    if (std.mem.eql(u8, tn, "Time")) return "zom.Time";
    if (std.mem.eql(u8, tn, "TimeStamp")) return "zom.TimeStamp";
    if (std.mem.eql(u8, tn, "Decimal")) return "zom.Decimal";
    if (std.mem.eql(u8, tn, "Binary")) return "[]const u8";
    return "[]const u8"; // unknown JADE type names degrade to text
}

fn zeroValue(zig: []const u8) []const u8 {
    if (std.mem.eql(u8, zig, "[]const u8")) return "\"\"";
    if (std.mem.eql(u8, zig, "i64")) return "0";
    if (std.mem.eql(u8, zig, "bool")) return "false";
    if (std.mem.eql(u8, zig, "f64")) return "0";
    if (std.mem.eql(u8, zig, "zom.Decimal")) return ".{}";
    if (std.mem.eql(u8, zig, "zom.Date")) return ".{}";
    if (std.mem.eql(u8, zig, "zom.Time")) return ".{}";
    if (std.mem.eql(u8, zig, "zom.TimeStamp")) return ".{}";
    return "undefined";
}

/// Zig errors BOTH ways on params: unused must be discarded, used must
/// NOT be ("pointless discard"). The check strips // comments (TODO
/// lines echo source text, so a substring match lies) and matches the
/// name at identifier boundaries.
fn bodyUses(body: []const u8, name: []const u8) bool {
    var i: usize = 0;
    while (i < body.len) {
        // find name at a word boundary outside comments
        const at = std.mem.indexOfPos(u8, body, i, name) orelse return false;
        const before_ok = at == 0 or !std.ascii.isAlphanumeric(body[at - 1]) and body[at - 1] != '_';
        const end = at + name.len;
        const after_ok = end >= body.len or !std.ascii.isAlphanumeric(body[end]) and body[end] != '_';
        if (before_ok and after_ok) {
            // inside a line comment? scan back to the line start for //
            var ls = at;
            while (ls > 0 and body[ls - 1] != '\n') ls -= 1;
            var in_comment = false;
            var j = ls;
            while (j < at) : (j += 1) {
                if (body[j] == '/' and j + 1 < at and body[j + 1] == '/') in_comment = true;
            }
            if (!in_comment) return true;
        }
        i = at + 1;
    }
    return false;
}

/// Domain methods: (class, method) pairs from the IR, schema order.
const MethodRef = struct {
    class: *const ir.Class,
    method: *const ir.Method,
};

fn domainMethods(alloc: std.mem.Allocator, domain: []const *const ir.Class) ![]MethodRef {
    var out: std.ArrayListUnmanaged(MethodRef) = .empty;
    for (domain) |c| {
        for (c.methods) |*m| {
            try out.append(alloc, .{ .class = c, .method = m });
        }
    }
    return out.toOwnedSlice(alloc);
}

pub fn emitApp(alloc: std.mem.Allocator, a: *map.Analysis, app_name: []const u8) ![]File {
    var files: std.ArrayListUnmanaged(File) = .empty;

    // models.zig — the same emission as `emit` mode.
    const models_text = try emit.emitModels(alloc, a);
    try files.append(alloc, .{ .path = "src/models/models.zig", .body = models_text });

    // routes.generated.zig
    const routes_text = try emit.emitRoutes(alloc, a);
    try files.append(alloc, .{ .path = "src/routes.generated.zig", .body = routes_text });

    // engine_stubs.generated.zig
    try files.append(alloc, .{ .path = "src/engine/engine_stubs.generated.zig", .body = try emitEngineStubs(alloc, a) });

    // main.zig, tests.zig, build.zig, README.md
    try files.append(alloc, .{ .path = "src/main.zig", .body = try emitMain(alloc, a, app_name) });
    try files.append(alloc, .{ .path = "src/tests.zig", .body = try emitTests(alloc, a, app_name) });
    try files.append(alloc, .{ .path = "build.zig", .body = try emitBuildZig(alloc, app_name) });
    try files.append(alloc, .{ .path = "build.zig.zon", .body = try emitZon(alloc, app_name) });
    try files.append(alloc, .{ .path = "README.md", .body = try emitReadme(alloc, a, app_name) });

    return files.toOwnedSlice(alloc);
}

fn emitEngineStubs(alloc: std.mem.Allocator, a: *map.Analysis) ![]u8 {
    var w = W{ .alloc = alloc };
    try w.p(
        "//! engine_stubs.generated.zig — GENERATED by zom-convert.\n//! JADE method bodies, TRANSLATED where the translator covers them\n//! (plan: docs/plans/method-body-translation.md); TODO(xlate) lines\n//! mark the hand-fill sites. Regenerate freely.\n\nconst std = @import(\"std\");\nconst zom = @import(\"zom\");\nconst models = @import(\"../models/models.zig\");\nconst orbkit = @import(\"orbkit\");\nconst Ref = zom.Ref;\n\n// --- translation helpers (collection ops from JADE dict methods) ---\n\nfn xlateSeqContains(tx: *zom.Transaction, seq: anytype, elem: anytype) !bool {{\n    var it = try tx.seqIter(seq);\n    while (it.next()) |e| {{\n        if (e.member.oid.serial == elem.oid.serial) return true;\n    }}\n    return false;\n}}\n\nfn xlateSeqAppend(tx: *zom.Transaction, seq: anytype, elem: anytype) !void {{\n    try tx.seqAppend(seq, elem);\n}}\n\nfn xlateSeqRemove(tx: *zom.Transaction, seq: anytype, elem: anytype) !void {{\n    var i: u64 = 0;\n    while (i < try tx.seqCount(seq)) : (i += 1) {{\n        const m = (try tx.seqGet(seq, i)).?;\n        if (m.oid.serial == elem.oid.serial) {{\n            try tx.seqRemoveAt(seq, i);\n            return;\n        }}\n    }}\n}}\n\nfn xlateSeqClear(tx: *zom.Transaction, seq: anytype) !void {{\n    while (try tx.seqCount(seq) > 0) {{\n        try tx.seqRemoveAt(seq, 0);\n    }}\n}}\n\nfn xlateSeqFirst(tx: *zom.Transaction, seq: anytype) !?Ref(@TypeOf(seq).zom_element) {{\n    if (try tx.seqCount(seq) == 0) return null;\n    return try tx.seqGet(seq, 0);\n}}\n\nfn xlateSeqLast(tx: *zom.Transaction, seq: anytype) !?Ref(@TypeOf(seq).zom_element) {{\n    const n = try tx.seqCount(seq);\n    if (n == 0) return null;\n    return try tx.seqGet(seq, n - 1);\n}}\n\nfn xlateRefEq(a: anytype, b: anytype) bool {{\n    return a.oid.serial == b.oid.serial;\n}}\n\nfn xlateSeqRemoveAt(tx: *zom.Transaction, seq: anytype, i: u64) !?Ref(@TypeOf(seq).zom_element) {{\n    const m = try tx.seqGet(seq, i);\n    try tx.seqRemoveAt(seq, i);\n    return m;\n}}\n\nfn xlateB64Encode(alloc: std.mem.Allocator, data: []const u8) error{{OutOfMemory}}![]const u8 {{\n    const enc = std.base64.standard.Encoder;\n    const out = try alloc.alloc(u8, enc.calcSize(data.len));\n    return enc.encode(out, data);\n}}\n\nfn xlateB64Decode(alloc: std.mem.Allocator, text: []const u8) error{{OutOfMemory, StorageError}}![]const u8 {{\n    const dec = std.base64.standard.Decoder;\n    const n = dec.calcSizeForSlice(text) catch return error.StorageError;\n    const out = try alloc.alloc(u8, n);\n    dec.decode(out, text) catch return error.StorageError;\n    return out;\n}}\n\n/// JADE app.generateUuid (VariantMicrosoft) — a v4 UUID string.\nfn xlateUuid(alloc: std.mem.Allocator) ![]const u8 {{\n    const buf = try alloc.alloc(u8, 36);\n    return orbkit.uuidV4(buf[0..36]);\n}}\n\n/// JADE self.beginTimer(delay, Timer_OneShot, tag) — arms the\n/// process-global wheel (orbkit.timers); the app main loop pumps\n/// fireDue and dispatches timerEvent. kind: 0 one-shot, 1 repeating.\nfn xlateBeginTimer(tx: *zom.Transaction, obj: anytype, delay_ms: i64, kind: i64, tag: i64) !void {{\n    _ = tx;\n    orbkit.timers.default.begin(obj.oid.serial, delay_ms, kind != 0, tag);\n}}\n\n/// JADE self.endTimer(tag) — cancels the (serial, tag) timer.\nfn xlateEndTimer(tx: *zom.Transaction, obj: anytype, tag: i64) !void {{\n    _ = tx;\n    _ = orbkit.timers.default.end(obj.oid.serial, tag);\n}}\n\nfn xlateStrPos(s: []const u8, needle: []const u8, from: i64) i64 {{\n    if (needle.len == 0) return if (from <= 1) 1 else 0;\n    const start: usize = if (from > 1) @intCast(from - 1) else 0;\n    if (start >= s.len) return 0;\n    if (std.mem.indexOfPos(u8, s, start, needle)) |at| return @intCast(at + 1);\n    return 0;\n}}\n\nfn xlateStrRPos(s: []const u8, needle: []const u8) i64 {{\n    if (needle.len == 0) return @intCast(s.len + 1);\n    if (std.mem.lastIndexOf(u8, s, needle)) |at| return @intCast(at + 1);\n    return 0;\n}}\n\n/// JADE `s[a:b]` — 1-based INCLUSIVE, b<=0 → to end, clamped.\nfn xlateSlice(s: []const u8, a: i64, b: i64) []const u8 {{\n    const n: i64 = @intCast(s.len);\n    const lo: i64 = if (a < 1) 0 else @min(a - 1, n);\n    const hi: i64 = if (b <= 0) n else @min(b, n);\n    if (lo >= hi) return \"\";\n    return s[@intCast(lo)..@intCast(hi)];\n}}\n\n/// Append every member of `src` into `dst` (JADE Array.copy).\nfn xlateSeqCopy(tx: *zom.Transaction, src: anytype, dst: anytype) !void {{\n    var it = try tx.seqIter(src);\n    while (it.next()) |e| try tx.seqAppend(dst, e.member);\n}}\n\nfn xlateIntStr(alloc: std.mem.Allocator, v: i64) ![]const u8 {{\n    return std.fmt.allocPrint(alloc, \"{{d}}\", .{{v}});\n}}\n\nfn xlateCat(alloc: std.mem.Allocator, parts: anytype) ![]const u8 {{\n    var out: std.ArrayListUnmanaged(u8) = .empty;\n    inline for (parts) |p| try out.print(alloc, \"{{s}}\", .{{p}});\n    return out.toOwnedSlice(alloc);\n}}\n\n/// The JADE iterator protocol (createIterator/next/back/startAtObject/\n/// startAtIndex) over a zom sequence. `back` iterates in reverse\n/// (JADE iterators are bidirectional; corpus use never mixes\n/// directions on one iterator, but the reset keeps it safe).\nfn XlateIter(comptime T: type) type {{\n    return struct {{\n        seq: zom.SeqRef(T),\n        pos: usize = 0,\n        from_end: bool = false,\n\n        const Self = @This();\n\n        pub fn startAtObject(self: *Self, tx: *zom.Transaction, obj: ?Ref(T)) !void {{\n            const n = try tx.seqCount(self.seq);\n            var i: u64 = 0;\n            while (i < n) : (i += 1) {{\n                const m = try tx.seqGet(self.seq, i);\n                if (m != null and obj != null and m.?.oid.serial == obj.?.oid.serial) {{\n                    self.pos = @intCast(i);\n                    self.from_end = false;\n                    return;\n                }}\n            }}\n            self.pos = 0;\n            self.from_end = false;\n        }}\n\n        pub fn startAtIndex(self: *Self, i: i64) void {{\n            self.pos = if (i > 1) @intCast(i - 1) else 0; // JADE 1-based\n            self.from_end = false;\n        }}\n\n        pub fn next(self: *Self, tx: *zom.Transaction) !?Ref(T) {{\n            if (self.from_end) {{\n                self.from_end = false;\n                self.pos = 0;\n            }}\n            if (self.pos >= try tx.seqCount(self.seq)) return null;\n            defer self.pos += 1;\n            return try tx.seqGet(self.seq, self.pos);\n        }}\n\n        pub fn back(self: *Self, tx: *zom.Transaction) !?Ref(T) {{\n            if (!self.from_end) {{\n                self.from_end = true;\n                self.pos = @intCast(try tx.seqCount(self.seq));\n            }}\n            if (self.pos == 0) return null;\n            self.pos -= 1;\n            return try tx.seqGet(self.seq, self.pos);\n        }}\n    }};\n}}\n\n/// JADE transient Array locals (`vars pool: CardArray; create pool\n/// transient;`) — pure memory (nothing persists), 1-BASED `at` like\n/// JADE. Ops map 1:1 to the xlate array-local op emission.\nfn XlateArr(comptime T: type) type {{\n    return struct {{\n        items: std.ArrayListUnmanaged(?Ref(T)) = .empty,\n\n        pub fn clear(self: *@This()) void {{\n            self.items.clearRetainingCapacity();\n        }}\n\n        pub fn size(self: *const @This()) i64 {{\n            return @intCast(self.items.items.len);\n        }}\n\n        pub fn at(self: *const @This(), i: i64) ?Ref(T) {{\n            if (i < 1) return null;\n            const idx: usize = @intCast(i - 1);\n            if (idx >= self.items.items.len) return null;\n            return self.items.items[idx];\n        }}\n\n        pub fn add(self: *@This(), alloc: std.mem.Allocator, x: anytype) !void {{\n            try self.items.append(alloc, x);\n        }}\n\n        /// JADE Array.copy(dst): append all of `seq` into self.\n        pub fn copyFromSeq(self: *@This(), tx: *zom.Transaction, alloc: std.mem.Allocator, seq: anytype) !void {{\n            var it = try tx.seqIter(seq);\n            while (it.next()) |e| try self.items.append(alloc, e.member);\n        }}\n\n        /// JADE Array.copy(dst) between two transient arrays.\n        pub fn copyFromArr(self: *@This(), alloc: std.mem.Allocator, src: *const @This()) !void {{\n            for (src.items.items) |m| try self.items.append(alloc, m);\n        }}\n    }};\n}}\n\n",
        .{},
    );
    const domain = try emit.domainClasses(alloc, a);
    const methods = try domainMethods(alloc, domain);
    if (methods.len == 0) {
        try w.p("// (the schema declares no domain methods)\n", .{});
        return w.buf.toOwnedSlice(alloc);
    }
    try emitTaStructs(&w, alloc, a, methods);
    for (methods) |mr| {
        const m = mr.method;
        const c = mr.class;
        try w.p(
            "/// JADE {s}.{s} ({s}{s}) — fill the body from the source.\npub fn {s}_{s}(tx: *zom.Transaction, self: Ref(models.{s}), alloc: std.mem.Allocator",
            .{ c.name, m.name, if (m.updating) "updating; " else "", if (m.condition) "condition; " else "", try map.snake(alloc, c.name), try map.snake(alloc, m.name), c.name },
        );
        var used: usize = 0;
        for (m.params) |prm| {
            const pt = zigType(a, prm.jade_type);
            // JADE io object refs are reference-semantics already;
            // only scalar outs become pointers. Param names are JADE
            // idents, kept VERBATIM (the translator never renames).
            const is_ref = a.classByName(prm.jade_type) != null;
            if (prm.io and !is_ref) {
                try w.p(", {s}: *{s}", .{ prm.name, pt });
            } else {
                try w.p(", {s}: {s}", .{ prm.name, pt });
            }
            used += 1;
        }
        var ret = if (m.ret.len > 0) zigType(a, m.ret) else "void";
        // JADE methods returning a domain object may return null (absent
        // object) — optionals when the body says `return null`
        {
            var has_body = false;
            for (a.schema.sources) |src| {
                if (std.mem.eql(u8, src.class, c.name) and std.mem.eql(u8, src.method, m.name)) has_body = true;
            }
            if (has_body and m.ret.len > 0) {
                var body_txt: []const u8 = "";
                for (a.schema.sources) |src| {
                    if (std.mem.eql(u8, src.class, c.name) and std.mem.eql(u8, src.method, m.name)) body_txt = src.body;
                }
                if (a.classByName(m.ret)) |rc| {
                    if (a.roleOf(rc) == .domain and std.mem.indexOf(u8, body_txt, "return null") != null) {
                        ret = std.fmt.allocPrint(a.alloc, "?{s}", .{ret}) catch ret;
                    }
                }
            }
        }
        // translated bodies use `try` (tx ops) even on condition/pure
        // methods — every engine fn returns an error union. The set is
        // EXPLICIT: mutual recursion (progressGame ⇄ progressUnstarted)
        // cannot use inferred error sets.
        // JadeFatal: FatalError.raise_ — JADE fatal exceptions map to
        // an error return (xlate statement rule)
        try w.p(") (zom.Error || error{{JadeNull, JadeFatal}})!", .{});
        try w.p("{s} {{\n", .{ret});

        // Translated body when the source exists; P2 TODO stub else.
        var src_body: ?[]const u8 = null;
        for (a.schema.sources) |src| {
            if (std.mem.eql(u8, src.class, c.name) and std.mem.eql(u8, src.method, m.name)) {
                src_body = src.body;
            }
        }
        var emitted_discards = false;
        if (src_body) |body| {
            const x = try xlate.translateMethod(alloc, a, c, m, body);
            // discard what the body truly never references (see
            // bodyUses: comment-stripped, word-boundary)
            var discards: std.ArrayListUnmanaged(u8) = .empty;
            if (!bodyUses(x.body, "tx")) try discards.print(alloc, "    _ = tx;\n", .{});
            if (!bodyUses(x.body, "self")) try discards.print(alloc, "    _ = self;\n", .{});
            if (!bodyUses(x.body, "alloc")) try discards.print(alloc, "    _ = alloc;\n", .{});
            for (m.params) |prm| {
                if (!bodyUses(x.body, prm.name)) {
                    try discards.print(alloc, "    _ = {s};\n", .{prm.name});
                }
            }
            var ends_with_return = false;
            {
                var trimmed = std.mem.trimEnd(u8, x.body, "\n");
                // skip trailing comment lines (epilog/unlock comments
                // follow the last statement in JADE bodies)
                while (std.mem.lastIndexOf(u8, trimmed, "\n")) |nl| {
                    const cand = std.mem.trim(u8, trimmed[nl + 1 ..], " \t\r");
                    if (cand.len == 0 or std.mem.startsWith(u8, cand, "//")) {
                        trimmed = trimmed[0..nl];
                    } else break;
                }
                const last_line = if (std.mem.lastIndexOf(u8, trimmed, "\n")) |nl|
                    std.mem.trimStart(u8, trimmed[nl + 1 ..], " ")
                else
                    std.mem.trimStart(u8, trimmed, " ");
                ends_with_return = std.mem.startsWith(u8, last_line, "return ") or std.mem.eql(u8, last_line, "return;");
            }
            if (discards.items.len > 0) {
                // a body ending in a top-level return makes TRAILING
                // discards unreachable — emit them before the body
                if (ends_with_return) {
                    try w.p("{s}", .{discards.items});
                    try w.p("{s}", .{x.body});
                } else {
                    try w.p("{s}", .{x.body});
                    try w.p("{s}", .{discards.items});
                }
            } else {
                try w.p("{s}", .{x.body});
            }
            // conditional returns alone don't cover the fallthrough —
            // append the zero return unless the body already ends in one
            if (!ends_with_return and m.ret.len > 0) {
                try w.p("    return {s};\n", .{zeroValue(zigType(a, m.ret))});
            }
            emitted_discards = true;
        }
        if (!emitted_discards) {
            try w.p("    _ = tx;\n    _ = self;\n    _ = alloc;\n", .{});
            for (m.params) |prm| {
                try w.p("    _ = {s};\n", .{prm.name});
            }
            try w.p("    // TODO(JADE): body of {s}.{s}\n", .{ c.name, m.name });
            if (m.ret.len > 0) {
                try w.p("    return {s};\n", .{zeroValue(zigType(a, m.ret))});
            }
        }
        try w.p("}}\n\n", .{});
    }
    return w.buf.toOwnedSlice(alloc);
}

/// TAF transaction-agent structs (plan: method-body-translation —
/// the jadestudio TAF hooks). TA classes are TRANSIENT framework
/// carriers typed as hook params (`onCreate(pTA: PhotoTA)`); they
/// materialize here as plain structs — NOT zom objects (nothing
/// persisted, no relationships). Field names are the VERBATIM JADE
/// names (myUser, first_name) so `pTA.myUser` reads translate
/// verbatim. Framework state on TAFPersistentTA (guid, editions,
/// error arrays) is deliberately NOT modeled: domain hooks never
/// touch it — zom transactions subsume it (the TAF rescue mapping).
fn emitTaStructs(w: *W, alloc: std.mem.Allocator, a: *map.Analysis, methods: []const MethodRef) !void {
    var emitted: std.ArrayListUnmanaged([]const u8) = .empty;
    for (methods) |mr| {
        for (mr.method.params) |prm| {
            const c = a.classByName(prm.jade_type) orelse continue;
            const role = a.roleOf(c);
            if (role != .taf and role != .transient) continue;
            var dup = false;
            for (emitted.items) |x| {
                if (std.mem.eql(u8, x, c.name)) dup = true;
            }
            if (dup) continue;
            try emitted.append(alloc, c.name);
        }
    }
    if (emitted.items.len == 0) return;
    try w.p("// --- TAF transaction-agent structs (hook params; verbatim field names) ---\n\n", .{});
    for (emitted.items) |name| {
        const c = a.classByName(name).?;
        if (c.attrs.len == 0 and c.refs.len == 0) {
            try w.p("pub const {s} = struct {{}}; // framework carrier — state not modeled\n\n", .{name});
            continue;
        }
        try w.p("pub const {s} = struct {{\n", .{name});
        for (c.attrs) |at| {
            const ft = structFieldType(at.type_name) orelse {
                // class-typed attrs (framework wrappers like Integer)
                // and glue types stay OUT — reads are honest TODOs
                try w.p("    // {s}: {s} — not modeled (framework/glue type)\n", .{ at.name, at.type_name });
                continue;
            };
            try w.p("    {s}: {s} = {s},\n", .{ at.name, ft, structDefault(ft) });
        }
        for (c.refs) |rr| {
            const rt = a.classByName(rr.target);
            if (rt != null and a.roleOf(rt.?) == .domain) {
                try w.p("    {s}: ?Ref(models.{s}) = null,\n", .{ rr.name, rr.target });
            } else if (rt != null and (a.roleOf(rt.?) == .taf or a.roleOf(rt.?) == .transient) and
                containsName(emitted.items, rr.target))
            {
                // another materialized TA struct (must be in `emitted` —
                // the gate caught a bare TAFPersistent target once)
                try w.p("    {s}: ?{s} = null,\n", .{ rr.name, rr.target });
            } else {
                try w.p("    // {s}: {s} — not modeled (framework/non-domain target)\n", .{ rr.name, rr.target });
            }
        }
        try w.p("}};\n\n", .{});
    }
}

/// TA-struct attr types: SCALARS ONLY (by design — a class-typed
/// attr on a TA is framework state; refs go through the refs loop).
fn structFieldType(tn: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, tn, "String") or std.mem.eql(u8, tn, "StringUtf8") or
        std.mem.eql(u8, tn, "Binary")) return "[]const u8";
    if (std.mem.eql(u8, tn, "Integer") or std.mem.eql(u8, tn, "Integer64")) return "i64";
    if (std.mem.eql(u8, tn, "Boolean")) return "bool";
    if (std.mem.eql(u8, tn, "Real")) return "f64";
    if (std.mem.eql(u8, tn, "Date")) return "zom.Date";
    if (std.mem.eql(u8, tn, "Time")) return "zom.Time";
    if (std.mem.eql(u8, tn, "TimeStamp")) return "zom.TimeStamp";
    if (std.mem.eql(u8, tn, "Decimal")) return "zom.Decimal";
    return null;
}

fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |x| {
        if (std.mem.eql(u8, x, name)) return true;
    }
    return false;
}

fn structDefault(zig: []const u8) []const u8 {
    if (std.mem.eql(u8, zig, "[]const u8")) return "\"\"";
    if (std.mem.eql(u8, zig, "i64")) return "0";
    if (std.mem.eql(u8, zig, "bool")) return "false";
    if (std.mem.eql(u8, zig, "f64")) return "0";
    return ".{}";
}

fn emitMain(alloc: std.mem.Allocator, a: *map.Analysis, app_name: []const u8) ![]u8 {
    var w = W{ .alloc = alloc };
    try w.p(
        "//! main.zig — GENERATED by zom-convert (P2 scaffold).\n//! Runnable skeleton: opens the database, registers the generated\n//! models, and serves the route table. Handler bodies are TODOs.\n\nconst std = @import(\"std\");\nconst zom = @import(\"zom\");\nconst orbkit = @import(\"orbkit\");\nconst models = @import(\"models/models.zig\");\nconst routes = @import(\"routes.generated.zig\");\nconst engine_stubs = @import(\"engine/engine_stubs.generated.zig\");\n\n// Compile gate (plan: method-body-translation): reference every\n// engine fn so all translated bodies type-check on every build.\ncomptime {{\n    @setEvalBranchQuota(100000);\n    for (std.meta.declarations(engine_stubs)) |decl_name| {{\n        _ = &@field(engine_stubs, decl_name);\n    }}\n}}\n\nconst default_port: u16 = 8484;\n\nvar db: *zom.Database = undefined;\nvar session: zom.Session = undefined;\nvar db_mutex: zom.Mutex = .{{}};\n\n/// One stub per JADE route handler in the table; fill in the logic\n/// (see the route class in the .scm typeSources).\n",
        .{},
    );
    // unique handlers, first-appearance order (deterministic)
    var seen: std.ArrayListUnmanaged([]const u8) = .empty;
    for (a.schema.routes) |r| {
        if (r.handler_class.len == 0) continue; // live routes
        var dup = false;
        for (seen.items) |x| {
            if (std.mem.eql(u8, x, r.handler_class)) dup = true;
        }
        if (dup) continue;
        try seen.append(alloc, r.handler_class);
    }
    for (seen.items) |h| {
        const snake = try map.snake(alloc, h);
        try w.p(
            "fn {s}(req: *orbkit.Req) void {{\n    req.sendStatus(501, \"TODO: {s}\");\n}}\n\n",
            .{ snake, h },
        );
    }
    // JADE Orb stylesheets (addStylesheet; <@@ orb-headers @@> links
    // them at /orb-styles/<name>). Fill .content from the harvested
    // paths (embed or read the CSS into the table).
    try w.p("    const stylesheets = [_]orbkit.Stylesheet{{\n", .{});
    try w.p("        // addStylesheet entries (name, source path):\n", .{});
    for (a.schema.stylesheets) |s| {
        try w.p("        // .{{ .name = \"{s}\", .content = \"...\" }},  // {s}\n", .{ s.name, s.path });
    }
    try w.p("    }};\n\n", .{});
    // JADE Orb virtual directories (addVirtualDirectory) — serve with
    // orbkit.Assets; cache = the optional maxAge seconds.
    try w.p("    // Virtual directories (mount -> source path [cache]):\n", .{});
    for (a.schema.virtual_dirs) |v| {
        try w.p("    //   {s} -> {s}{s}\n", .{ v.mount, v.path, if (v.cache_seconds > 0) try std.fmt.allocPrint(alloc, " [cache={d}s]", .{v.cache_seconds}) else "" });
    }
    try w.p("\n", .{});
    try w.p(
        "const App = struct {{\n    fn handle(_: App, req: *orbkit.Req) void {{\n        if (orbkit.serveStylesheet(req, &stylesheets)) return;\n        for (routes.routes) |r| {{\n            if (std.mem.eql(u8, req.method, r.method) and std.mem.eql(u8, req.path, r.path)) {{\n",
        .{},
    );
    for (seen.items, 0..) |h, i| {
        const snake = try map.snake(alloc, h);
        if (i == 0) {
            try w.p("                if (std.mem.eql(u8, r.handler, \"{s}\")) return {s}(req);\n", .{ h, snake });
        } else {
            try w.p("                if (std.mem.eql(u8, r.handler, \"{s}\")) return {s}(req);\n", .{ h, snake });
        }
    }
    try w.p(
        "                return req.sendStatus(501, \"TODO route\");\n            }}\n        }}\n        req.sendStatus(404, \"not found\");\n    }}\n}};\n\npub fn main(init: std.process.Init) !void {{\n    const io = init.io;\n    std.Io.Dir.cwd().createDirPath(io, \"data\") catch {{}};\n\n    const alloc = std.heap.page_allocator;\n    const db_path = \"data/{s}.db\";\n    db = try zom.Database.open(alloc, db_path, .{{ .event_log = .default }});\n    defer db.close();\n    session = db.session();\n    defer session.deinit();\n    try models.registerAll(db);\n\n    {{\n        var tx = try session.begin(.read_write);\n        defer tx.deinit();\n        _ = try models.ensureRoot(&tx);\n        _ = tx.commit() catch {{}};\n    }}\n\n    var server = orbkit.Server(App).open(default_port, .{{}}, App.handle) catch |err| {{\n        std.debug.print(\"{{s}}: cannot bind :{{d}} ({{s}})\\n\", .{{ \"{s}\", default_port, @errorName(err) }});\n        return;\n    }};\n    std.debug.print(\"{{s}}: http://127.0.0.1:{{d}} (db: {{s}}) — scaffold; handlers are TODOs\\n\", .{{ \"{s}\", server.port(), db_path }});\n    server.serve();\n}}\n",
        .{ app_name, app_name, app_name },
    );
    return w.buf.toOwnedSlice(alloc);
}

fn emitTests(alloc: std.mem.Allocator, a: *map.Analysis, app_name: []const u8) ![]u8 {
    _ = a;
    var w = W{ .alloc = alloc };
    try w.p(
        "//! tests.zig — GENERATED by zom-convert (P2 scaffold). Smoke:\n//! the generated models register and the root exists. The comptime\n//! reference of engine_stubs gates every translated body here too.\n\nconst std = @import(\"std\");\nconst zom = @import(\"zom\");\nconst models = @import(\"models/models.zig\");\nconst engine_stubs = @import(\"engine/engine_stubs.generated.zig\");\n\ncomptime {{\n    @setEvalBranchQuota(100000);\n    for (std.meta.declarations(engine_stubs)) |decl_name| {{\n        _ = &@field(engine_stubs, decl_name);\n    }}\n}}\n\ntest \"scaffold smoke: open, register, root\" {{\n    const alloc = std.testing.allocator;\n    var tmp = std.testing.tmpDir(.{{}});\n    defer tmp.cleanup();\n    const db_path = try std.fmt.allocPrintSentinel(alloc, \".zig-cache/tmp/{{s}}/{s}-smoke.db\", .{{ tmp.sub_path }}, 0);\n    defer alloc.free(db_path);\n\n    const db = try zom.Database.open(alloc, db_path, .{{ .event_log = .off }});\n    defer db.close();\n    try models.registerAll(db);\n    var session = db.session();\n    defer session.deinit();\n\n    var tx = try session.begin(.read_write);\n    defer tx.deinit();\n    const root = try models.ensureRoot(&tx);\n    _ = root;\n    _ = tx.commit() catch {{}};\n}}\n",
        .{app_name},
    );
    return w.buf.toOwnedSlice(alloc);
}

fn emitBuildZig(alloc: std.mem.Allocator, app_name: []const u8) ![]u8 {
    var w = W{ .alloc = alloc };
    try w.p(
        "//! build.zig — GENERATED by zom-convert (P2 scaffold).\n//! Apps-directory convention: zom and orbkit as sibling .path deps\n//! (zom carries its vendored SQLite).\n\nconst std = @import(\"std\");\n\npub fn build(b: *std.Build) void {{\n    const target = b.standardTargetOptions(.{{}});\n    const optimize = b.standardOptimizeOption(.{{}});\n\n    const zom_mod = b.dependency(\"zom\", .{{}}).module(\"zom\");\n    const orbkit_mod = b.dependency(\"orbkit\", .{{}}).module(\"orbkit\");\n\n    const exe_mod = b.createModule(.{{\n        .root_source_file = b.path(\"src/main.zig\"),\n        .target = target,\n        .optimize = optimize,\n        .imports = &.{{\n            .{{ .name = \"zom\", .module = zom_mod }},\n            .{{ .name = \"orbkit\", .module = orbkit_mod }},\n        }},\n    }});\n    const exe = b.addExecutable(.{{ .name = \"{s}\", .root_module = exe_mod }});\n    b.installArtifact(exe);\n\n    const tests_mod = b.createModule(.{{\n        .root_source_file = b.path(\"src/tests.zig\"),\n        .target = target,\n        .optimize = optimize,\n        .imports = &.{{\n            .{{ .name = \"zom\", .module = zom_mod }},\n            .{{ .name = \"orbkit\", .module = orbkit_mod }},\n        }},\n    }});\n    const tests = b.addTest(.{{ .root_module = tests_mod }});\n    const run_tests = b.addRunArtifact(tests);\n    const test_step = b.step(\"test\", \"Run {s} tests\");\n    test_step.dependOn(&run_tests.step);\n\n    const run_step = b.step(\"run\", \"Run the {s} app\");\n    const run_cmd = b.addRunArtifact(exe);\n    run_step.dependOn(&run_cmd.step);\n    run_cmd.step.dependOn(b.getInstallStep());\n    run_cmd.addPassthruArgs();\n}}\n",
        .{ app_name, app_name, app_name },
    );
    return w.buf.toOwnedSlice(alloc);
}

/// build.zig.zon (apps-directory .path deps). FIRST-GENERATION ONLY:
/// zig 0.17 registry-validates the package fingerprint (paste the
/// suggestion from the first `zig build`), so regeneration must not
/// overwrite the file.
fn emitZon(alloc: std.mem.Allocator, app_name: []const u8) ![]u8 {
    var w = W{ .alloc = alloc };
    const snake_raw = try map.snake(alloc, app_name);
    // zon pkg names must be identifiers: dashes become underscores.
    const snake = try alloc.dupe(u8, snake_raw);
    for (snake) |*ch| {
        if (ch.* == '-') ch.* = '_';
    }
    try w.p(
        ".{{\n    .name = .{s},\n    .version = \"0.1.0\",\n    // zig requires .fingerprint — run `zig build` once and paste the\n    // suggested value (this file is first-generation: regeneration\n    // never overwrites it).\n    .fingerprint = 0x1,\n    .minimum_zig_version = \"0.17.0\",\n    .dependencies = .{{\n        .zom = .{{ .path = \"../../../zom\" }},\n        .orbkit = .{{ .path = \"../../orbkit\" }},\n    }},\n    .paths = .{{\n        \"build.zig\",\n        \"build.zig.zon\",\n        \"src\",\n    }},\n}}\n",
        .{snake},
    );
    return w.buf.toOwnedSlice(alloc);
}

fn emitReadme(alloc: std.mem.Allocator, a: *map.Analysis, app_name: []const u8) ![]u8 {
    var w = W{ .alloc = alloc };
    try w.p(
        "# {s}\n\nGENERATED by `zom-convert scaffold` (P2) — a runnable skeleton:\ndatabase, models, and route dispatch are real; the JADE method\nbodies are TODO stubs with faithful signatures.\n\n```sh\nzig build run   # http://127.0.0.1:8484 (db: data/{s}.db)\n```\n\nRegenerate everything:\n\n```sh\nzom-convert scaffold <schemas...> --out . --name {s}\n```\n\n## Routes\n\n",
        .{ app_name, app_name, app_name },
    );
    if (a.schema.routes.len == 0) {
        try w.p("(the schema registers no routes)\n", .{});
    } else {
        try w.p("| method | path | JADE handler |\n| --- | --- | --- |\n", .{});
        for (a.schema.routes) |r| {
            const method = if (std.mem.eql(u8, r.verb, "VIEW")) "GET" else r.verb;
            const handler = if (r.handler_class.len == 0) "(live)" else r.handler_class;
            try w.p("| {s} | `{s}` | {s} |\n", .{ method, r.pattern, handler });
        }
    }
    return w.buf.toOwnedSlice(alloc);
}

// cache-buster: explicit error sets for mutual recursion
