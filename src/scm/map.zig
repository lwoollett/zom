//! The executable mapping table (plan S2/S3): JADE surface → zom
//! surface, as DATA. Every judgment the converter makes goes through
//! here and leaves a Decision record, so the golden-diff report can
//! explain every divergence instead of hand-waving.

const std = @import("std");
const ir = @import("ir.zig");

pub const ir_version = ir.ir_version;

// ---------------------------------------------------------------------------
// Attribute type table — one blessed mapping for all ports (plan S4.3
// records the zom-side kinds still to bless; until then these map onto
// plain zom scalars).
// ---------------------------------------------------------------------------

pub const ZomKind = enum {
    text,
    blob,
    int,
    boolean,
    character,
    epoch_ms,
    computed,
    unmapped,
};

pub const TypeRow = struct {
    jade: ir.JadeType,
    zom: []const u8, // emitted Zig type spelling ("" for computed/unmapped)
    kind: ZomKind,
    note: []const u8,
};

pub const type_table = [_]TypeRow{
    .{ .jade = .string, .zom = "[]const u8", .kind = .text, .note = "JADE String → utf-8 slice" },
    .{ .jade = .string_sized, .zom = "[]const u8", .kind = .text, .note = "sized String; cap documented as max-len const when the field is a dictionary key" },
    .{ .jade = .string_utf8, .zom = "[]const u8", .kind = .text, .note = "" },
    .{ .jade = .string_utf8_sized, .zom = "[]const u8", .kind = .text, .note = "sized StringUtf8; cap documented as max-len const when the field is a dictionary key" },
    .{ .jade = .binary, .zom = "[]const u8", .kind = .blob, .note = "Binary → blob slice" },
    .{ .jade = .binary_sized, .zom = "[]const u8", .kind = .blob, .note = "sized Binary; cap not enforced (zom gap: no sized blob kind)" },
    .{ .jade = .integer, .zom = "i64", .kind = .int, .note = "JADE Integer (32-bit) widened to i64 — zom native" },
    .{ .jade = .integer64, .zom = "i64", .kind = .int, .note = "" },
    .{ .jade = .boolean, .zom = "bool", .kind = .boolean, .note = "" },
    .{ .jade = .character, .zom = "u8", .kind = .character, .note = "JADE Character is one byte in the corpus" },
    .{ .jade = .date, .zom = "Date", .kind = .epoch_ms, .note = "blessed Date (S4.3): epoch ms" },
    .{ .jade = .time, .zom = "Time", .kind = .epoch_ms, .note = "blessed Time (S4.3): ms since UTC midnight" },
    .{ .jade = .timestamp, .zom = "TimeStamp", .kind = .epoch_ms, .note = "blessed TimeStamp (S4.3): epoch ms" },
    .{ .jade = .decimal_scaled, .zom = "Decimal", .kind = .epoch_ms, .note = "scaled i64; virtual/readonly decimals become computed helpers instead" },
    .{ .jade = .decimal, .zom = "", .kind = .unmapped, .note = "plain Decimal[p] only appears on TAF classes — dropped with them" },
    .{ .jade = .class, .zom = "", .kind = .unmapped, .note = "class-typed attribute — recorded, not mapped" },
};

pub fn typeRow(t: ir.JadeType) *const TypeRow {
    for (&type_table) |*row| {
        if (row.jade == t) return row;
    }
    return &type_table[type_table.len - 1];
}

// ---------------------------------------------------------------------------
// Class roles
// ---------------------------------------------------------------------------

pub const Role = enum {
    domain, // → zom struct in models.zig
    controller, // holds dictionaries → synthetic Root (when dict owner) / skipped
    route, // route class → main.zig wiring (P2)
    dict, // MemberKeyDictionary subclass
    dyna_dict, // DynaDictionary subclass
    array, // Array subclass (owned seq)
    transient, // transient subclass — nothing persisted
    framework, // engine builtins (Object, Collection, ...)
    schema, // the schema/package/global/session classes themselves
    taf, // TAF framework — dropped wholesale (documented)
    imported, // JadeOrbPackage::… imports
    web, // web-layer (ViewController, sessions, templates)
    unknown,
};

pub const Decision = struct {
    entity: []const u8,
    action: []const u8, // "emitted", "skipped", "helper", "noted", ...
    reason: []const u8,
};

pub const Decisions = struct {
    list: std.ArrayListUnmanaged(Decision) = .empty,

    pub fn add(self: *Decisions, alloc: std.mem.Allocator, entity: []const u8, action: []const u8, reason: []const u8) !void {
        try self.list.append(alloc, .{ .entity = entity, .action = action, .reason = reason });
    }
};

const builtin_classes = [_][]const u8{
    "Object",     "Application",    "Global",              "Collection", "Btree",
    "Dictionary", "DynaDictionary", "MemberKeyDictionary", "Array",      "WebSession",
    "Iterator",   "StringArray",
};

const schema_parents = [_][]const u8{
    "RootSchemaApp", "RootSchemaGlobal", "RootSchemaSession", "RootSchema",
};

pub fn roleOf(s: *const ir.Schema, c: *const ir.Class) Role {
    if (std.mem.indexOfScalar(u8, c.name, ':') != null) return .imported;
    if (std.mem.startsWith(u8, c.name, "TAF")) return .taf;
    for (builtin_classes) |b| {
        if (std.mem.eql(u8, c.name, b)) return .framework;
    }
    // Walk the parent chain. `Object` terminates as domain (Items,
    // Controllers, Routes all sit directly under it); the builtin
    // collection parents carry roles only for DIRECT subclasses.
    var cur: ?*const ir.Class = c;
    var hops: usize = 0;
    while (cur) |cc| : (hops += 1) {
        if (hops > 128) break;
        if (std.mem.startsWith(u8, cc.name, "TAF")) {
            // F1 (TAF rescue): TAF is JadeStudio's persistence BASE —
            // the domain classes subclass TAFPersistent directly. A
            // TAF-rooted class with own attrs/refs is domain content;
            // the framework classes (TAFPersistent, *TA transients)
            // stay dropped. The singleton holding only keyed dicts is
            // the controller (F2, resolved in analyze).
            if (cc.name.ptr == c.name.ptr) {
                return .taf; // the TAF class itself
            }
            if (c.attrs.len > 0 or c.refs.len > 0) {
                return .domain;
            }
            return .taf; // TAF-rooted with no content of its own
        }
        const p = cc.parent;
        if (p.len == 0 or std.mem.eql(u8, p, "?")) return .domain;
        if (std.mem.eql(u8, p, "Object")) {
            // Direct Object subclass: a domain branch base (Items), a
            // controller family, a route family — or transient.
            if (cc.transient) return .transient;
            // A `*Controller` that NO domain class references as its
            // controller (myController/myRoot embedded inverse) is web
            // chrome (JadeStudio's Orb Controller holds Binary page
            // content) — the web layer, not model classes.
            if (std.mem.endsWith(u8, cc.name, "Controller")) {
                var referenced = false;
                for (s.classes) |*dc| {
                    if (std.mem.eql(u8, dc.name, cc.name)) continue;
                    for (dc.refs) |dr| {
                        if (std.mem.eql(u8, dr.target, cc.name) and (dr.explicit_embedded_inverse or dr.explicit_inverse)) referenced = true;
                    }
                }
                if (!referenced) return .web;
            }
            return .domain;
        }
        if (std.mem.eql(u8, p, "Controllers") or std.mem.eql(u8, p, "ControllerClasses")) return .controller;
        if (std.mem.eql(u8, p, "Routes") or std.mem.eql(u8, p, "RouteBase") or
            std.mem.eql(u8, p, "ViewRoutes") or std.mem.eql(u8, p, "DynamicTemplateBase")) return .route;
        if (std.mem.eql(u8, p, "MemberKeyDictionary")) return .dict;
        if (std.mem.eql(u8, p, "DynaDictionary")) return .dyna_dict;
        if (std.mem.eql(u8, p, "Array")) return .array;
        if (std.mem.eql(u8, p, "WebSession")) return .web;
        for (schema_parents) |sp| {
            if (std.mem.eql(u8, p, sp)) return .schema;
        }
        if (cc.transient) return .transient;
        cur = findClass(s, p);
    }
    return .domain;
}

pub fn findClass(s: *const ir.Schema, name: []const u8) ?*const ir.Class {
    if (name.len == 0) return null;
    for (s.classes) |*c| {
        if (std.mem.eql(u8, c.name, name)) return c;
    }
    return null;
}

/// Transient through inheritance (ItemsTransient → Error).
pub fn isTransient(s: *const ir.Schema, c: *const ir.Class) bool {
    var cur: ?*const ir.Class = c;
    var hops: usize = 0;
    while (cur) |cc| : (hops += 1) {
        if (hops > 128) break;
        if (cc.transient) return true;
        cur = findClass(s, cc.parent);
    }
    return false;
}

// ---------------------------------------------------------------------------
// Naming helpers (JADE CamelCase → Zig)
// ---------------------------------------------------------------------------

/// CamelCase → snake_case ("TypeMovie" → "type_movie", "myController" →
/// "my_controller", "ID" suffixes lower: "contentID" → "content_id").
pub fn snake(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (name, 0..) |ch, i| {
        if (std.ascii.isUpper(ch)) {
            // Underscore before an uppercase run unless it starts the
            // name or follows another underscore; collapse runs like
            // "ID" → "id" (no underscore inside).
            const prev_lower_or_digit = i > 0 and (std.ascii.isLower(name[i - 1]) or std.ascii.isDigit(name[i - 1]));
            const next_lower = i + 1 < name.len and std.ascii.isLower(name[i + 1]);
            const prev_underscore = i > 0 and name[i - 1] == '_';
            if (i > 0 and !prev_underscore and (prev_lower_or_digit or next_lower)) {
                try out.append(alloc, '_');
            }
            try out.append(alloc, std.ascii.toLower(ch));
        } else {
            try out.append(alloc, ch);
        }
    }
    return out.toOwnedSlice(alloc);
}

/// snake_case → lowerCamelCase ("content_id" → "contentId").
pub fn camel(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var up = false;
    for (name) |ch| {
        if (ch == '_') {
            up = true;
            continue;
        }
        try out.append(alloc, if (up) std.ascii.toUpper(ch) else ch);
        up = false;
    }
    return out.toOwnedSlice(alloc);
}

/// strip a leading "my" and snake_case: myUser → user, myController →
/// controller.
pub fn refFieldName(alloc: std.mem.Allocator, ref_name: []const u8) ![]const u8 {
    var n = ref_name;
    if (std.mem.startsWith(u8, n, "my") and n.len > 2 and std.ascii.isUpper(n[2])) n = n[2..];
    return snake(alloc, n);
}

// ---------------------------------------------------------------------------
// Analysis: dictionaries, controller ownership, keys
// ---------------------------------------------------------------------------

pub const DictInfo = struct {
    class: *const ir.Class,
    owner_class: []const u8, // class holding the dict-typed ref
    ref_name: []const u8,
    elem: []const u8,
    keys: []const []const u8,
    duplicates: bool,
    where_pred: []const u8, // filtered dict (conditional inverse)
    dyna: bool,
    /// true when owner is the app's controller (→ Root + member_key)
    controller_owned: bool,
};

pub const DictView = struct {
    class: *const ir.Class,
    elem: []const u8,
    keys: []const []const u8,
    where_pred: []const u8,
};

pub const Analysis = struct {
    alloc: std.mem.Allocator,
    schema: *const ir.Schema,
    roles: []Role,
    controller: []const u8, // the (first) controller class owning dicts; "" if none
    root_struct: bool, // emit a synthetic Root
    dicts: []DictInfo,
    decisions: Decisions = .{},
    /// App-owned overlay fields (S4-era divergence class): class name →
    /// verbatim field lines spliced into the emitted struct AFTER the
    /// schema-derived fields (port-added state the JADE schema lacks —
    /// timers, turn tracking).
    overlay_fields: std.StringHashMapUnmanaged([]const []const u8) = .empty,
    /// Controller attr-keyed dicts whose key is a blessed scalar (not
    /// member-key material): they emit sorted-iteration helpers
    /// (`<name>(tx, root, alloc)`) instead of mkGet lookups.
    sorted_key_dicts: std.ArrayListUnmanaged(DictView) = .empty,

    pub fn roleOf(self: *const Analysis, c: *const ir.Class) Role {
        for (self.schema.classes, self.roles) |*cc, r| {
            if (std.mem.eql(u8, cc.name, c.name)) return r;
        }
        return .unknown;
    }

    pub fn classByName(self: *const Analysis, name: []const u8) ?*const ir.Class {
        return findClass(self.schema, name);
    }

    /// Dict infos whose elem is `elem` and owner is the controller.
    pub fn controllerDictsFor(self: *const Analysis, elem: []const u8) []const DictInfo {
        var out: std.ArrayListUnmanaged(DictInfo) = .empty;
        for (self.dicts) |d| {
            if (d.controller_owned and std.mem.eql(u8, d.elem, elem)) {
                // borrow into arena; fine for P0 tool lifetime
                out.append(self.alloc, d) catch {};
            }
        }
        return out.toOwnedSlice(self.alloc) catch &.{};
    }
};

pub fn analyze(alloc: std.mem.Allocator, s: *const ir.Schema) !Analysis {
    var a = Analysis{
        .alloc = alloc,
        .schema = s,
        .roles = try alloc.alloc(Role, s.classes.len),
        .controller = "",
        .root_struct = false,
        .dicts = &.{},
    };
    for (s.classes, 0..) |*c, i| {
        a.roles[i] = roleOf(s, c);
    }

    // Find every dict-typed ref and resolve its dict info.
    var dicts: std.ArrayListUnmanaged(DictInfo) = .empty;
    for (s.classes) |*owner| {
        for (owner.refs) |r| {
            const target = findClass(s, r.target) orelse continue;
            const role = a.roleOf(target);
            if (role != .dict and role != .dyna_dict) continue;
            try dicts.append(alloc, .{
                .class = target,
                .owner_class = owner.name,
                .ref_name = r.name,
                .elem = if (target.elem_class.len > 0) target.elem_class else "",
                .keys = target.member_key_fields,
                .duplicates = target.duplicates_allowed,
                .where_pred = r.where_pred,
                .dyna = role == .dyna_dict,
                .controller_owned = false,
            });
        }
    }

    // The controller: the class that OWNS keyed dictionary refs. The
    // classic shape is Controllers-family (ModelController); F2 adds
    // the bare-singleton shape (JadeStudioRootObject: no attrs of its
    // own, parents TAFPersistent, referenced via embedded inverse).
    for (s.classes) |*c| {
        const role = a.roleOf(c);
        var is_dict_elem = false;
        for (dicts.items) |*d| {
            if (std.mem.eql(u8, d.elem, c.name)) is_dict_elem = true;
        }
        // A real controller is never a DICTIONARY ELEMENT: Erewhon's
        // Country/Region own keyed dicts AND live in them (their own
        // attrs are inherited → attrs.len == 0) — the bare-singleton
        // heuristic alone would crown Country as the controller and
        // re-root every region.
        const is_controller_shape = (role == .controller or
            (role != .dict and role != .dyna_dict and role != .array and
                role != .framework and role != .imported and
                c.attrs.len == 0)) and !is_dict_elem;
        if (!is_controller_shape) continue;
        for (dicts.items) |*d| {
            if (std.mem.eql(u8, d.owner_class, c.name)) {
                d.controller_owned = true;
                if (a.controller.len == 0) a.controller = c.name;
                a.root_struct = true;
            }
        }
    }

    a.dicts = try dicts.toOwnedSlice(alloc);
    return a;
}

// ---------------------------------------------------------------------------
// Domain-class selection (shared by the emitter and the runtime loader
// — ONE source of truth for "which scm classes become zom classes")
// ---------------------------------------------------------------------------

pub fn domainClasses(alloc: std.mem.Allocator, a: *Analysis) ![]const *const ir.Class {
    return domainClassesSel(alloc, a, false);
}

/// `for_runtime`: the runtime loader KEEPS concrete classes with no
/// own fields (Erewhon's RetailItem — everything inherited from Item,
/// but the TAF instantiates it); the emitter skips them (codegen has
/// nothing to emit for an empty class — the corpus gate pins this).
pub fn domainClassesSel(alloc: std.mem.Allocator, a: *Analysis, for_runtime: bool) ![]const *const ir.Class {
    var out: std.ArrayListUnmanaged(*const ir.Class) = .empty;
    for (a.schema.classes) |*c| {
        if (a.roleOf(c) != .domain) continue;
        if (a.controller.len > 0 and std.mem.eql(u8, c.name, a.controller)) {
            try a.decisions.add(alloc, c.name, "inlined", "the bare singleton owning keyed dicts → synthetic Root (F2)");
            continue;
        }
        if (isTransientDomain(a, c)) {
            try a.decisions.add(alloc, c.name, "skipped", "transient subclass of a domain branch");
            continue;
        }
        if (c.attrs.len == 0 and c.refs.len == 0 and !(for_runtime and !c.abstract)) {
            try a.decisions.add(alloc, c.name, "skipped", "empty domain base (no fields)");
            continue;
        }
        // Multi-schema merges can list the same framework class twice
        // (JadeXMLCDATA in two schemas' dumps) — one registration.
        var dup = false;
        for (out.items) |prev| {
            if (std.mem.eql(u8, prev.name, c.name)) dup = true;
        }
        if (dup) continue;
        try out.append(alloc, c);
    }
    return out.toOwnedSlice(alloc);
}

fn isTransientDomain(a: *Analysis, c: *const ir.Class) bool {
    // A class whose role resolved to domain but which sits under a
    // transient ancestor (Error under ItemsTransient).
    var cur: ?*const ir.Class = c;
    var hops: usize = 0;
    while (cur) |cc| : (hops += 1) {
        if (hops > 128) break;
        if (cc.transient and a.roleOf(cc) != .schema) return true;
        cur = a.classByName(cc.parent);
    }
    return false;
}
