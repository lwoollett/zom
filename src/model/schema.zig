//! Compile-time class descriptors (spec.md "Metadata and schema registry").
//!
//! Application structs declare their persistent metadata via a `zom` decl:

const std = @import("std");
const ids = @import("ids.zig");
const auto_id = @import("auto_id.zig");

pub const PropDef = struct {
    id: u32,
    name: []const u8,
};

pub const ClassDef = struct {
    class_id: u64,
    layout_version: u32,
    /// Properties sorted by stable property id (canonical encoding order).
    /// For subclasses this is the MERGED set: inherited properties (with
    /// their base identifiers retained) plus the subclass's own additions.
    props: []const PropDef,
    /// Declared parent class id (0 for root classes).
    parent_class_id: u64 = 0,
};

/// The declared parent type of `T`, or null for a root class
/// (spec.md "Inheritance": single inheritance, `.inherits = Parent`
/// in the `zom` decl).
pub fn parentTypeOf(comptime T: type) ?type {
    comptime {
        if (!@hasDecl(T, "zom")) return null;
        const j = T.zom;
        if (!@hasField(@TypeOf(j), "inherits")) return null;
        const PT = j.inherits;
        if (@TypeOf(PT) != type) {
            @compileError("zom.inherits of " ++ @typeName(T) ++ " must be a class type");
        }
        if (!@hasDecl(PT, "zom")) {
            @compileError("zom.inherits of " ++ @typeName(T) ++ " names a non-zom type " ++ @typeName(PT));
        }
        return PT;
    }
}

/// True when `T` opts into comptime id derivation: `auto_ids = true` in
/// its `zom` decl (spec.md "Metadata and schema registry", opt-in
/// INV-12 relaxation). Explicit ids always win over derived ones.
pub fn autoIds(comptime T: type) bool {
    if (!@hasDecl(T, "zom")) return false;
    const j = T.zom;
    const JT = @TypeOf(j);
    if (!@hasField(JT, "auto_ids")) return false;
    if (@TypeOf(j.auto_ids) != bool) {
        @compileError("zom.auto_ids of " ++ @typeName(T) ++ " must be a bool");
    }
    return j.auto_ids;
}

/// Extract and validate the persistent class descriptor of `T`.
///
/// Validation is compile-time: unsupported field types, property entries
/// naming nonexistent struct fields, and duplicate property ids are
/// `@compileError`s. Stable identifiers are declared explicitly by the
/// application; nothing is derived from Zig type names, declaration order,
/// or struct layout (INV-12).
///
/// Opt-in `auto_ids = true` relaxes that: omitted `class_id` becomes
/// `auto_id.hash64(@typeName(T))`, every struct field becomes a property
/// with `auto_id.hash32(field_name)` unless overridden in `property_ids`
/// (which then acts as a partial-override/collision hatch). Renaming a
/// class or field changes derived ids — a documented schema change.
pub fn classDefOf(comptime T: type) ClassDef {
    comptime {
        // Field-count × property-scan loops (validation, auto_ids
        // derivation with inheritance adoption, merge sort) push large
        // app class graphs past the default 1000-branch quota
        // (zom_issues.md #9).
        @setEvalBranchQuota(1_000_000);
        if (@typeInfo(T) != .@"struct") {
            @compileError("zom class " ++ @typeName(T) ++ " must be a struct");
        }
        if (!@hasDecl(T, "zom")) {
            @compileError("zom class " ++ @typeName(T) ++ " must declare `pub const zom = .{...}`");
        }
        const j = T.zom;
        const JT = @TypeOf(j);
        const auto = autoIds(T);

        const class_id: u64 = if (@hasField(JT, "class_id"))
            @as(u64, @intCast(j.class_id))
        else if (auto) derived: {
            const id = auto_id.hash64(@typeName(T));
            if (id == 0) {
                @compileError("auto_ids derived class id of " ++ @typeName(T) ++
                    " is 0 (reserved); declare an explicit zom.class_id");
            }
            break :derived id;
        } else {
            @compileError("zom class " ++ @typeName(T) ++
                " must declare zom.class_id (or set .auto_ids = true)");
        };

        const has_pids = @hasField(JT, "property_ids");
        if (!has_pids and !auto) {
            @compileError("zom class " ++ @typeName(T) ++
                " must declare zom.property_ids (or set .auto_ids = true)");
        }
        const pid_type = if (has_pids) @TypeOf(j.property_ids) else struct {};
        if (@typeInfo(pid_type) != .@"struct") {
            @compileError("zom.property_ids of " ++ @typeName(T) ++
                " must be an anonymous struct literal");
        }

        const pinfo = @typeInfo(pid_type).@"struct";
        // Validate property_ids entries once (both modes share this).
        for (pinfo.field_names) |pf_name| {
            if (!@hasField(T, pf_name)) {
                @compileError("zom.property_ids of " ++ @typeName(T) ++
                    " names field \"" ++ pf_name ++ "\" which the struct does not declare");
            }
            const pid = @field(j.property_ids, pf_name);
            if (@TypeOf(pid) != u32 and @TypeOf(pid) != comptime_int) {
                @compileError("property ids of " ++ @typeName(T) ++ "." ++ pf_name ++ " must be comptime u32");
            }
        }

        const sinfo = @typeInfo(T).@"struct";
        // Inheritance (spec.md "Inheritance", single) resolves BEFORE own
        // derivation: under auto_ids a redeclared inherited field adopts
        // the inherited id (identifiers are retained through the
        // hierarchy, matching explicit classes); an explicit
        // property_ids override still wins.
        const parent_opt = parentTypeOf(T);
        const parent_props: ?[]const PropDef = if (parent_opt) |P| classDefOf(P).props else null;
        // Without auto_ids the property set is exactly the declared
        // property_ids entries; with auto_ids every struct field is a
        // property and property_ids entries override the derived ids.
        const prop_count = if (auto) sinfo.field_names.len else pinfo.field_names.len;
        var props: [prop_count]PropDef = undefined;
        if (auto) {
            for (sinfo.field_names, 0..) |fname, i| {
                var id: u32 = auto_id.hash32(fname);
                if (parent_props) |pp| {
                    for (pp) |ip| {
                        if (std.mem.eql(u8, ip.name, fname) and
                            @FieldType(T, fname) == @FieldType(parent_opt.?, fname))
                        {
                            id = ip.id;
                        }
                    }
                }
                if (has_pids and @hasField(pid_type, fname)) {
                    id = @as(u32, @intCast(@field(j.property_ids, fname)));
                }
                if (id == 0) {
                    @compileError("auto_ids property id of " ++ @typeName(T) ++ "." ++ fname ++
                        " is 0 (reserved); override it in zom.property_ids");
                }
                props[i] = .{ .id = id, .name = fname };
            }
        } else {
            for (pinfo.field_names, 0..) |pf_name, i| {
                props[i] = .{
                    .id = @as(u32, @intCast(@field(j.property_ids, pf_name))),
                    .name = pf_name,
                };
            }
        }

        // Insertion sort by property id; reject duplicates.
        var i: usize = 1;
        while (i < props.len) : (i += 1) {
            const key = props[i];
            var k: usize = i;
            while (k > 0 and props[k - 1].id > key.id) : (k -= 1) {
                props[k] = props[k - 1];
            }
            if (k > 0 and props[k - 1].id == key.id) {
                const where = "duplicate property id " ++
                    std.fmt.comptimePrint("{d}", .{key.id}) ++ " in " ++ @typeName(T);
                if (auto) {
                    @compileError(where ++
                        " (auto_ids: derived ids collided or an override clashes — override one explicitly in zom.property_ids)");
                } else {
                    @compileError(where);
                }
            }
            props[k] = key;
        }

        const layout_version: u32 = if (@hasField(JT, "layout_version"))
            @as(u32, @intCast(j.layout_version))
        else
            1;

        // Inheritance (spec.md "Inheritance", single): merge the parent
        // chain's properties (identifiers retained) with this class's own
        // (parent chain resolved above the own-property derivation).
        if (parent_opt == null) {
            const frozen = props;
            return .{
                .class_id = class_id,
                .layout_version = layout_version,
                .props = &frozen,
            };
        }
        const P = parent_opt.?;
        const pdef = classDefOf(P);
        if (pdef.class_id == class_id) {
            @compileError("subclass " ++ @typeName(T) ++ " must not reuse its parent's class_id");
        }
        for (pdef.props) |ip| {
            if (!@hasField(T, ip.name)) {
                @compileError("subclass " ++ @typeName(T) ++
                    " must redeclare inherited field \"" ++ ip.name ++
                    "\" (with the parent's type " ++ @typeName(@FieldType(P, ip.name)) ++ ")");
            }
            if (@FieldType(T, ip.name) != @FieldType(P, ip.name)) {
                @compileError("inherited field \"" ++ ip.name ++ "\" of " ++ @typeName(T) ++
                    " is redeclared as " ++ @typeName(@FieldType(T, ip.name)) ++
                    "; the parent declares " ++ @typeName(@FieldType(P, ip.name)) ++
                    " (property identifiers cannot be shadowed with incompatible meaning)");
            }
        }

        var merged: [pdef.props.len + props.len]PropDef = undefined;
        @memcpy(merged[0..pdef.props.len], pdef.props);
        var n: usize = pdef.props.len;
        for (props) |op| {
            var inherited_dup = false;
            for (pdef.props) |ip| {
                if (ip.id == op.id) {
                    if (!std.mem.eql(u8, ip.name, op.name)) {
                        @compileError("property id " ++ std.fmt.comptimePrint("{d}", .{op.id}) ++ " of " ++
                            @typeName(T) ++ " shadows inherited property \"" ++ ip.name ++
                            "\" with a different field");
                    }
                    inherited_dup = true;
                }
            }
            if (!inherited_dup) {
                merged[n] = op;
                n += 1;
            }
        }
        // Insertion sort the merged tail into the sorted inherited prefix;
        // reject duplicates (same id reaching different fields is already
        // rejected above; this catches base-chain collisions).
        var mi: usize = pdef.props.len;
        while (mi < n) : (mi += 1) {
            const key = merged[mi];
            var k: usize = mi;
            while (k > 0 and merged[k - 1].id > key.id) : (k -= 1) {
                merged[k] = merged[k - 1];
            }
            if (k > 0 and merged[k - 1].id == key.id) {
                @compileError("duplicate property id " ++ std.fmt.comptimePrint("{d}", .{key.id}) ++
                    " in " ++ @typeName(T));
            }
            merged[k] = key;
        }

        const frozen = merged[0..n];
        return .{
            .class_id = class_id,
            .layout_version = layout_version,
            .props = frozen,
            .parent_class_id = pdef.class_id,
        };
    }
}

/// Normalize a property selector: `.name` enum literals (spec sketch style)
/// and comptime strings are both accepted.
pub fn fieldName(comptime f: anytype) []const u8 {
    if (@TypeOf(f) == @TypeOf(.enum_literal)) {
        return @tagName(f);
    }
    const FT = @TypeOf(f);
    if (FT == []const u8 or FT == *const [0:0]u8 or FT == *const [1:0]u8) {
        return f;
    }
    @compileError("property selector must be an enum literal or comptime string, got " ++ @typeName(FT));
}

/// True when `FT` is a supported persistent field type.
pub fn supportedFieldType(comptime FT: type) bool {
    if (FT == bool or FT == i64 or FT == i32 or FT == i16 or FT == i8 or
        FT == u64 or FT == u32 or FT == u16 or FT == u8 or FT == f64 or FT == f32 or
        FT == []const u8) return true;
    if (comptime ids.isRefType(FT)) return true;
    if (comptime ids.isCollectionRefType(FT)) return true;
    if (comptime (FT == @import("scalars.zig").Decimal or FT == @import("scalars.zig").Date or
        FT == @import("scalars.zig").Time or FT == @import("scalars.zig").TimeStamp)) return true;
    if (@typeInfo(FT) == .optional) {
        return supportedFieldType(@typeInfo(FT).optional.child);
    }
    return false;
}
