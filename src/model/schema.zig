//! Compile-time class descriptors (spec.md "Metadata and schema registry").
//!
//! Application structs declare their persistent metadata via a `zom` decl:

const std = @import("std");
const ids = @import("ids.zig");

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

/// Extract and validate the persistent class descriptor of `T`.
///
/// Validation is compile-time: unsupported field types, property entries
/// naming nonexistent struct fields, and duplicate property ids are
/// `@compileError`s. Stable identifiers are declared explicitly by the
/// application; nothing is derived from Zig type names, declaration order,
/// or struct layout (INV-12).
pub fn classDefOf(comptime T: type) ClassDef {
    comptime {
        if (@typeInfo(T) != .@"struct") {
            @compileError("zom class " ++ @typeName(T) ++ " must be a struct");
        }
        if (!@hasDecl(T, "zom")) {
            @compileError("zom class " ++ @typeName(T) ++ " must declare `pub const zom = .{...}`");
        }
        const j = T.zom;
        const JT = @TypeOf(j);
        if (!@hasField(JT, "class_id")) {
            @compileError("zom class " ++ @typeName(T) ++ " must declare zom.class_id");
        }
        if (!@hasField(JT, "property_ids")) {
            @compileError("zom class " ++ @typeName(T) ++ " must declare zom.property_ids");
        }
        const pid_type = @TypeOf(j.property_ids);
        if (@typeInfo(pid_type) != .@"struct") {
            @compileError("zom.property_ids of " ++ @typeName(T) ++ " must be an anonymous struct literal");
        }

        const pinfo = @typeInfo(pid_type).@"struct";
        var props: [pinfo.field_names.len]PropDef = undefined;
        for (pinfo.field_names, 0..) |pf_name, i| {
            if (!@hasField(T, pf_name)) {
                @compileError("zom.property_ids of " ++ @typeName(T) ++
                    " names field \"" ++ pf_name ++ "\" which the struct does not declare");
            }
            const id = @field(j.property_ids, pf_name);
            if (@TypeOf(id) != u32 and @TypeOf(id) != comptime_int) {
                @compileError("property ids of " ++ @typeName(T) ++ "." ++ pf_name ++ " must be comptime u32");
            }
            props[i] = .{ .id = @as(u32, @intCast(id)), .name = pf_name };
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
                @compileError("duplicate property id " ++ std.fmt.comptimePrint("{d}", .{key.id}) ++
                    " in " ++ @typeName(T));
            }
            props[k] = key;
        }

        const layout_version: u32 = if (@hasField(JT, "layout_version"))
            @as(u32, @intCast(j.layout_version))
        else
            1;

        // Inheritance (spec.md "Inheritance", single): merge the parent
        // chain's properties (identifiers retained) with this class's own.
        const parent_opt = parentTypeOf(T);
        if (parent_opt == null) {
            const frozen = props;
            return .{
                .class_id = @as(u64, @intCast(j.class_id)),
                .layout_version = layout_version,
                .props = &frozen,
            };
        }
        const P = parent_opt.?;
        const pdef = classDefOf(P);
        if (pdef.class_id == @as(u64, @intCast(j.class_id))) {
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
            .class_id = @as(u64, @intCast(j.class_id)),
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
    if (FT == bool or FT == i64 or FT == i32 or FT == i16 or
        FT == u64 or FT == u32 or FT == u16 or FT == f64 or
        FT == []const u8) return true;
    if (comptime ids.isRefType(FT)) return true;
    if (@typeInfo(FT) == .optional) {
        return supportedFieldType(@typeInfo(FT).optional.child);
    }
    return false;
}
