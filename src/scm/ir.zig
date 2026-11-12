//! Converter IR (plan S2): the faithful, source-ordered representation
//! of one .scm file. Mapping decisions live in map.zig, never here.
//! Also dumpable as canonical JSON (stable field order, no timestamps)
//! for corpus-hash pinning and README emission.

const std = @import("std");

pub const ir_version = 1;

pub const JadeType = enum {
    string,
    string_sized,
    string_utf8,
    string_utf8_sized,
    binary,
    binary_sized,
    integer,
    integer64,
    boolean,
    character,
    date,
    time,
    timestamp,
    decimal_scaled, // [precision, scale]
    decimal, // [precision] (TAF process ids etc.)
    class, // some other class name (StringArray, interfaces, ...)
};

pub const Attr = struct {
    name: []const u8,
    jade_type: JadeType,
    type_name: []const u8, // raw source spelling ("StringUtf8", "StringArray", ...)
    size: u32 = 0, // [N] for sized variants
    precision: u32 = 0,
    scale: u32 = 0,
    protected: bool = false,
    readonly: bool = false,
    virtual_: bool = false,
};

pub const Ref = struct {
    name: []const u8,
    target: []const u8, // class or dict class name
    explicit_inverse: bool = false,
    explicit_embedded_inverse: bool = false,
    implicit_member_inverse: bool = false,
    protected: bool = false,
    readonly: bool = false,
    where_class: []const u8 = "",
    where_pred: []const u8 = "",
};

pub const Param = struct {
    name: []const u8,
    jade_type: []const u8,
    io: bool = false,
};

pub const Method = struct {
    name: []const u8,
    params: []const Param = &.{},
    ret: []const u8 = "",
    ret_io: bool = false,
    updating: bool = false,
    condition: bool = false,
    mapping: bool = false,
    type_method: bool = false,
    lock_receiver: bool = false,
    external_name: []const u8 = "", // externalMethodDefinitions
    external_lib: []const u8 = "",
};

pub const Value = union(enum) {
    string: []const u8,
    int: i64,
    char: u8,
};

pub const Const = struct {
    name: []const u8,
    jade_type: []const u8,
    value: Value,
};

pub const Class = struct {
    name: []const u8,
    parent: []const u8 = "",
    transient: bool = false,
    abstract: bool = false,
    duplicates_allowed: bool = false, // MemberKeyDictionary subclasses
    load_factor: u32 = 0,
    attrs: []const Attr = &.{},
    refs: []const Ref = &.{},
    consts: []const Const = &.{},
    methods: []const Method = &.{},
    interfaces: []const []const u8 = &.{}, // implemented (interface syntax, `A is B` map)
    doc: []const u8 = "",
    member_key_fields: []const []const u8 = &.{}, // memberKeyDefinitions
    /// Sort direction per member_key_fields part (true = descending).
    member_key_dirs: []const bool = &.{},
    elem_class: []const u8 = "", // membershipDefinitions `X of Elem`
};

pub const Inverse = struct {
    kind: enum { peer_of, parent_of },
    a_class: []const u8,
    a_ref: []const u8,
    a_automatic: bool = false,
    b_class: []const u8,
    b_ref: []const u8,
    b_automatic: bool = false,
};

pub const Route = struct {
    verb: []const u8, // "VIEW", "GET", "POST", ...
    pattern: []const u8,
    handler_class: []const u8,
    params: []const []const u8 = &.{}, // addViewWithParameters names
    live: bool = false,
    live_expr: []const u8 = "", // collection expression for live routes
    template: []const u8 = "",
};

pub const Template = struct {
    name: []const u8,
    path: []const u8,
    /// Non-empty for DYNAMIC templates (Orb@addDynamicTemplate): the
    /// class whose `render(object) : Binary` produces the fragment.
    handler_class: []const u8 = "",
};

pub const VirtualDir = struct {
    mount: []const u8,
    path: []const u8,
    /// addVirtualDirectory's optional maxAge (Cache-Control seconds).
    cache_seconds: u32 = 0,
};

/// JADE Orb's addStylesheet — CSS auto-linked via <@@ orb-headers @@>.
pub const Stylesheet = struct {
    name: []const u8,
    path: []const u8,
};

pub const Interface = struct {
    name: []const u8,
    parent: []const u8 = "",
};

pub const Source = struct {
    class: []const u8,
    method: []const u8,
    body: []const u8,
};

pub const Schema = struct {
    /// Translatable string resources ($Name) — parsed but NOT part
    /// of the hashed IR dump (corpus hashes predate them).
    translatables: []const Const = &.{},
    jade_version: []const u8 = "",
    name: []const u8 = "",
    parent_schema: []const u8 = "",
    locale: []const u8 = "",
    imports: []const []const u8 = &.{},
    interfaces: []const Interface = &.{},
    classes: []const Class = &.{},
    consts: []const Const = &.{}, // schema-level (categoryDefinition groups)
    inverses: []const Inverse = &.{},
    routes: []const Route = &.{},
    templates: []const Template = &.{},
    stylesheets: []const Stylesheet = &.{},
    virtual_dirs: []const VirtualDir = &.{},
    sources: []const Source = &.{},
};

/// F4 (multi-schema emit): merge two parsed schemas into one. Framework
////builtin class shadows (each schema re-exports the JADE stdlib) dedupe
/// silently; a DOMAIN-name collision is a hard error — the tool must
/// never silently drop a class. Everything else unions in order (a then
/// b), so emission stays deterministic.
pub fn merge(alloc: std.mem.Allocator, a: Schema, b: Schema) !Schema {
    var classes: std.ArrayListUnmanaged(Class) = .empty;
    try classes.appendSlice(alloc, a.classes);
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    for (a.classes, 0..) |*c, i| {
        try seen.put(alloc, c.name, i);
    }
    for (b.classes) |*c| {
        if (seen.get(c.name)) |ai| {
            // Existing class with this name: allow only if BOTH are
            // non-domain (framework shadows re-imported by the second
            // schema). A domain collision is ambiguous app content.
            const a_domain = a.classes[ai].attrs.len > 0 or a.classes[ai].refs.len > 0;
            const b_domain = c.attrs.len > 0 or c.refs.len > 0;
            if (a_domain and b_domain) return error.DomainClassCollision;
            // One side empty: keep the richer definition (the first
            // schema often carries only a header-listed stub).
            if (!a_domain and b_domain) classes.items[ai] = c.*;
            continue;
        }
        try classes.append(alloc, c.*);
        try seen.put(alloc, c.name, classes.items.len - 1);
    }

    var inverses: std.ArrayListUnmanaged(Inverse) = .empty;
    try inverses.appendSlice(alloc, a.inverses);
    try inverses.appendSlice(alloc, b.inverses);
    var translatables: std.ArrayListUnmanaged(Const) = .empty;
    try translatables.appendSlice(alloc, a.translatables);
    try translatables.appendSlice(alloc, b.translatables);
    var routes: std.ArrayListUnmanaged(Route) = .empty;
    try routes.appendSlice(alloc, a.routes);
    try routes.appendSlice(alloc, b.routes);
    var templates: std.ArrayListUnmanaged(Template) = .empty;
    try templates.appendSlice(alloc, a.templates);
    try templates.appendSlice(alloc, b.templates);
    var vdirs: std.ArrayListUnmanaged(VirtualDir) = .empty;
    try vdirs.appendSlice(alloc, a.virtual_dirs);
    try vdirs.appendSlice(alloc, b.virtual_dirs);
    var stylesheets: std.ArrayListUnmanaged(Stylesheet) = .empty;
    try stylesheets.appendSlice(alloc, a.stylesheets);
    try stylesheets.appendSlice(alloc, b.stylesheets);
    var sources: std.ArrayListUnmanaged(Source) = .empty;
    try sources.appendSlice(alloc, a.sources);
    try sources.appendSlice(alloc, b.sources);
    var consts: std.ArrayListUnmanaged(Const) = .empty;
    try consts.appendSlice(alloc, a.consts);
    try consts.appendSlice(alloc, b.consts);

    return .{
        .jade_version = if (a.jade_version.len > 0) a.jade_version else b.jade_version,
        .name = if (a.name.len > 0) a.name else b.name,
        .parent_schema = a.parent_schema,
        .locale = a.locale,
        .imports = a.imports,
        .interfaces = a.interfaces,
        .classes = try classes.toOwnedSlice(alloc),
        .consts = try consts.toOwnedSlice(alloc),
        .inverses = try inverses.toOwnedSlice(alloc),
        .translatables = try translatables.toOwnedSlice(alloc),
        .routes = try routes.toOwnedSlice(alloc),
        .templates = try templates.toOwnedSlice(alloc),
        .virtual_dirs = try vdirs.toOwnedSlice(alloc),
        .stylesheets = try stylesheets.toOwnedSlice(alloc),
        .sources = try sources.toOwnedSlice(alloc),
    };
}

// ---------------------------------------------------------------------------
// Canonical JSON dump (stable order, no timestamps — byte-reproducible).
// Wire form avoids Zig enums/unions in JSON: enums become strings, the
// Value union gets an explicit kind field.
// ---------------------------------------------------------------------------

pub fn dumpJson(alloc: std.mem.Allocator, s: *const Schema) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try dumpSchema(alloc, &out, s);
    return out.toOwnedSlice(alloc);
}

fn jstr(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    // Correct JSON string encoding: escapes quotes, backslashes, and
    // control bytes (corpus template paths contain embedded quotes from
    // `Root & "/x.html"` expressions).
    try out.append(alloc, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            else => {
                if (c < 0x20) {
                    try out.print(alloc, "\\u{x:0>4}", .{c});
                } else {
                    try out.append(alloc, c);
                }
            },
        }
    }
    try out.append(alloc, '"');
}

fn jadeTypeStr(t: JadeType) []const u8 {
    return switch (t) {
        .string => "string",
        .string_sized => "string_sized",
        .string_utf8 => "string_utf8",
        .string_utf8_sized => "string_utf8_sized",
        .binary => "binary",
        .binary_sized => "binary_sized",
        .integer => "integer",
        .integer64 => "integer64",
        .boolean => "boolean",
        .character => "character",
        .date => "date",
        .time => "time",
        .timestamp => "timestamp",
        .decimal_scaled => "decimal_scaled",
        .decimal => "decimal",
        .class => "class",
    };
}

fn dumpSchema(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: *const Schema) !void {
    try out.print(alloc, "{{\"ir_version\":{d},\"jade_version\":", .{ir_version});
    try jstr(alloc, out, s.jade_version);
    try out.print(alloc, ",\"name\":", .{});
    try jstr(alloc, out, s.name);
    try out.print(alloc, ",\"parent_schema\":", .{});
    try jstr(alloc, out, s.parent_schema);
    try out.print(alloc, ",\"locale\":", .{});
    try jstr(alloc, out, s.locale);
    try out.print(alloc, ",\"imports\":[", .{});
    for (s.imports, 0..) |im, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try jstr(alloc, out, im);
    }
    try out.print(alloc, "],\"interfaces\":[", .{});
    for (s.interfaces, 0..) |ifc, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try out.print(alloc, "{{\"name\":", .{});
        try jstr(alloc, out, ifc.name);
        try out.print(alloc, ",\"parent\":", .{});
        try jstr(alloc, out, ifc.parent);
        try out.appendSlice(alloc, "}");
    }
    try out.print(alloc, "],\"classes\":[", .{});
    for (s.classes, 0..) |c, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try dumpClass(alloc, out, &c);
    }
    try out.print(alloc, "],\"schema_consts\":[", .{});
    for (s.consts, 0..) |k, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try out.print(alloc, "{{\"name\":", .{});
        try jstr(alloc, out, k.name);
        try out.print(alloc, ",\"type\":", .{});
        try jstr(alloc, out, k.jade_type);
        switch (k.value) {
            .string => |sv| {
                try out.print(alloc, ",\"kind\":\"string\",\"value\":", .{});
                try jstr(alloc, out, sv);
            },
            .int => |iv| try out.print(alloc, ",\"kind\":\"int\",\"value\":{d}", .{iv}),
            .char => |cv| try out.print(alloc, ",\"kind\":\"char\",\"value\":{d}", .{cv}),
        }
        try out.appendSlice(alloc, "}");
    }
    try out.print(alloc, "],\"inverses\":[", .{});
    for (s.inverses, 0..) |inv, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try out.print(alloc, "{{\"kind\":\"{s}\",\"a_class\":", .{switch (inv.kind) {
            .peer_of => "peerOf",
            .parent_of => "parentOf",
        }});
        try jstr(alloc, out, inv.a_class);
        try out.print(alloc, ",\"a_ref\":", .{});
        try jstr(alloc, out, inv.a_ref);
        try out.print(alloc, ",\"a_automatic\":{},\"b_class\":", .{inv.a_automatic});
        try jstr(alloc, out, inv.b_class);
        try out.print(alloc, ",\"b_ref\":", .{});
        try jstr(alloc, out, inv.b_ref);
        try out.print(alloc, ",\"b_automatic\":{}}}", .{inv.b_automatic});
    }
    try out.print(alloc, "],\"routes\":[", .{});
    for (s.routes, 0..) |r, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try out.print(alloc, "{{\"verb\":", .{});
        try jstr(alloc, out, r.verb);
        try out.print(alloc, ",\"pattern\":", .{});
        try jstr(alloc, out, r.pattern);
        try out.print(alloc, ",\"handler\":", .{});
        try jstr(alloc, out, r.handler_class);
        try out.print(alloc, ",\"params\":[", .{});
        for (r.params, 0..) |p, j| {
            if (j > 0) try out.appendSlice(alloc, ",");
            try jstr(alloc, out, p);
        }
        try out.print(alloc, "],\"live\":{},\"live_expr\":", .{r.live});
        try jstr(alloc, out, r.live_expr);
        try out.print(alloc, ",\"template\":", .{});
        try jstr(alloc, out, r.template);
        try out.appendSlice(alloc, "}");
    }
    try out.print(alloc, "],\"templates\":[", .{});
    for (s.templates, 0..) |t, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try out.print(alloc, "{{\"name\":", .{});
        try jstr(alloc, out, t.name);
        try out.print(alloc, ",\"path\":", .{});
        try jstr(alloc, out, t.path);
        try out.appendSlice(alloc, "}");
    }
    try out.print(alloc, "],\"virtual_dirs\":[", .{});
    for (s.virtual_dirs, 0..) |v, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try out.print(alloc, "{{\"mount\":", .{});
        try jstr(alloc, out, v.mount);
        try out.print(alloc, ",\"path\":", .{});
        try jstr(alloc, out, v.path);
        try out.appendSlice(alloc, "}");
    }
    try out.print(alloc, "],\"sources\":[", .{});
    for (s.sources, 0..) |src, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try out.print(alloc, "{{\"class\":", .{});
        try jstr(alloc, out, src.class);
        try out.print(alloc, ",\"method\":", .{});
        try jstr(alloc, out, src.method);
        try out.appendSlice(alloc, ",\"body\":\"omitted\"}");
    }
    try out.appendSlice(alloc, "]}\n");
}

fn dumpClass(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), c: *const Class) !void {
    try out.print(alloc, "{{\"name\":", .{});
    try jstr(alloc, out, c.name);
    try out.print(alloc, ",\"parent\":", .{});
    try jstr(alloc, out, c.parent);
    try out.print(alloc, ",\"transient\":{},\"abstract\":{},\"duplicates\":{},\"load_factor\":{d}", .{
        c.transient, c.abstract, c.duplicates_allowed, c.load_factor,
    });
    try out.print(alloc, ",\"elem_class\":", .{});
    try jstr(alloc, out, c.elem_class);
    try out.print(alloc, ",\"member_key_fields\":[", .{});
    for (c.member_key_fields, 0..) |f, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try jstr(alloc, out, f);
    }
    try out.print(alloc, "],\"attrs\":[", .{});
    for (c.attrs, 0..) |a, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try out.print(alloc, "{{\"name\":", .{});
        try jstr(alloc, out, a.name);
        try out.print(alloc, ",\"type\":\"{s}\",\"type_name\":", .{jadeTypeStr(a.jade_type)});
        try jstr(alloc, out, a.type_name);
        try out.print(alloc, ",\"size\":{d},\"precision\":{d},\"scale\":{d},\"protected\":{},\"readonly\":{},\"virtual\":{}}}", .{
            a.size, a.precision, a.scale, a.protected, a.readonly, a.virtual_,
        });
    }
    try out.print(alloc, "],\"refs\":[", .{});
    for (c.refs, 0..) |r, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try out.print(alloc, "{{\"name\":", .{});
        try jstr(alloc, out, r.name);
        try out.print(alloc, ",\"target\":", .{});
        try jstr(alloc, out, r.target);
        try out.print(alloc, ",\"explicit_inverse\":{},\"explicit_embedded\":{},\"implicit_member\":{},\"protected\":{},\"readonly\":{},\"where\":\"", .{
            r.explicit_inverse, r.explicit_embedded_inverse, r.implicit_member_inverse, r.protected, r.readonly,
        });
        if (r.where_class.len > 0) {
            try out.print(alloc, "{s}::{s}", .{ r.where_class, r.where_pred });
        }
        try out.appendSlice(alloc, "\"}");
    }
    try out.print(alloc, "],\"consts\":[", .{});
    for (c.consts, 0..) |k, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try out.print(alloc, "{{\"name\":", .{});
        try jstr(alloc, out, k.name);
        try out.print(alloc, ",\"type\":", .{});
        try jstr(alloc, out, k.jade_type);
        switch (k.value) {
            .string => |sv| {
                try out.print(alloc, ",\"kind\":\"string\",\"value\":", .{});
                try jstr(alloc, out, sv);
            },
            .int => |iv| try out.print(alloc, ",\"kind\":\"int\",\"value\":{d}", .{iv}),
            .char => |cv| try out.print(alloc, ",\"kind\":\"char\",\"value\":{d}", .{cv}),
        }
        try out.appendSlice(alloc, "}");
    }
    try out.print(alloc, "],\"methods\":[", .{});
    for (c.methods, 0..) |m, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try out.print(alloc, "{{\"name\":", .{});
        try jstr(alloc, out, m.name);
        try out.print(alloc, ",\"params\":[", .{});
        for (m.params, 0..) |p, j| {
            if (j > 0) try out.appendSlice(alloc, ",");
            try out.print(alloc, "{{\"name\":", .{});
            try jstr(alloc, out, p.name);
            try out.print(alloc, ",\"type\":", .{});
            try jstr(alloc, out, p.jade_type);
            try out.print(alloc, ",\"io\":{}}}", .{p.io});
        }
        try out.print(alloc, "],\"ret\":", .{});
        try jstr(alloc, out, m.ret);
        try out.print(alloc, ",\"ret_io\":{},\"updating\":{},\"condition\":{},\"mapping\":{},\"type_method\":{},\"lock_receiver\":{},\"external\":", .{
            m.ret_io, m.updating, m.condition, m.mapping, m.type_method, m.lock_receiver,
        });
        if (m.external_name.len > 0) {
            try out.print(alloc, "\"{s} in {s}\"", .{ m.external_name, m.external_lib });
        } else {
            try out.appendSlice(alloc, "null");
        }
        try out.appendSlice(alloc, "}");
    }
    try out.print(alloc, "],\"interfaces\":[", .{});
    for (c.interfaces, 0..) |ifc, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        try jstr(alloc, out, ifc);
    }
    try out.print(alloc, "]}}", .{});
}

// ---------------------------------------------------------------------------
// Stable corpus hash (FNV-1a 64 over the canonical dump). Own
// implementation on purpose: no dependency on std.hash stability.
// ---------------------------------------------------------------------------

pub fn fnv1a64(data: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (data) |b| {
        h ^= b;
        h = h *% 0x100000001b3;
    }
    return h;
}

pub fn hash(alloc: std.mem.Allocator, s: *const Schema) !u64 {
    const json = try dumpJson(alloc, s);
    defer alloc.free(json);
    return fnv1a64(json);
}
