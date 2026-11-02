//! Compile-time class descriptors (spec.md "Metadata and schema registry").
//!
//! Application structs declare their persistent metadata via a `jom` decl:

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
    props: []const PropDef,
};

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
            @compileError("jom class " ++ @typeName(T) ++ " must be a struct");
        }
        if (!@hasDecl(T, "jom")) {
            @compileError("jom class " ++ @typeName(T) ++ " must declare `pub const jom = .{...}`");
        }
        const j = T.jom;
        const JT = @TypeOf(j);
        if (!@hasField(JT, "class_id")) {
            @compileError("jom class " ++ @typeName(T) ++ " must declare jom.class_id");
        }
        if (!@hasField(JT, "property_ids")) {
            @compileError("jom class " ++ @typeName(T) ++ " must declare jom.property_ids");
        }
        const pid_type = @TypeOf(j.property_ids);
        if (@typeInfo(pid_type) != .@"struct") {
            @compileError("jom.property_ids of " ++ @typeName(T) ++ " must be an anonymous struct literal");
        }

        const pinfo = @typeInfo(pid_type).@"struct";
        var props: [pinfo.field_names.len]PropDef = undefined;
        for (pinfo.field_names, 0..) |pf_name, i| {
            if (!@hasField(T, pf_name)) {
                @compileError("jom.property_ids of " ++ @typeName(T) ++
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

        const frozen = props;
        return .{
            .class_id = @as(u64, @intCast(j.class_id)),
            .layout_version = layout_version,
            .props = &frozen,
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
