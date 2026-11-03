//! Canonical object payload codec (spec.md "Storage model — Object records").
//!
//! Encoding rules:
//!   - explicit little-endian byte order, explicit lengths;
//!   - fields are keyed by stable property id and emitted in ascending
//!     property-id order (canonical: equal values encode to equal bytes);
//!   - every record carries a tag, so unknown properties can be skipped
//!     with bounded reads when a layout is read by older code;
//!   - no native struct `memcpy`, no pointers, no allocator state.
//!
//! The payload does NOT include the record header (format version, oid,
//! class id, edition); the storage layer writes those as columns.

const std = @import("std");
const ids = @import("ids.zig");
const schema = @import("schema.zig");

pub const Tag = enum(u8) {
    null = 0,
    boolean = 1,
    int_signed = 2,
    int_unsigned = 3,
    float = 4,
    string = 5,
    reference = 6,
};

pub const Error = error{
    CorruptionDetected,
    OutOfMemory,
};

/// Encode `value` as a canonical property payload, appending to `out`.
pub fn encode(
    comptime T: type,
    alloc: std.mem.Allocator,
    value: *const T,
    out: *std.ArrayList(u8),
) error{OutOfMemory}!void {
    const def = comptime schema.classDefOf(T);
    inline for (def.props) |p| {
        const FT = @FieldType(T, p.name);
        comptime if (!schema.supportedFieldType(FT)) {
            @compileError("unsupported persistent field type for " ++
                @typeName(T) ++ "." ++ p.name ++ ": " ++ @typeName(FT));
        };
        try appendU32(out, alloc, p.id);
        try encodeValue(FT, @field(value, p.name), alloc, out);
    }
}

fn encodeValue(comptime FT: type, v: FT, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    if (FT == bool) {
        try appendTag(out, alloc, .boolean);
        try append(out, alloc, &[1]u8{@intFromBool(v)});
    } else if (FT == i64 or FT == i32 or FT == i16) {
        try appendTag(out, alloc, .int_signed);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, @bitCast(@as(i64, v)), .little);
        try append(out, alloc, &b);
    } else if (FT == u64 or FT == u32 or FT == u16) {
        try appendTag(out, alloc, .int_unsigned);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, @as(u64, v), .little);
        try append(out, alloc, &b);
    } else if (FT == f64) {
        try appendTag(out, alloc, .float);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, @bitCast(v), .little);
        try append(out, alloc, &b);
    } else if (FT == []const u8) {
        try appendTag(out, alloc, .string);
        try appendU32(out, alloc, @intCast(v.len));
        try append(out, alloc, v);
    } else if (comptime ids.isRefType(FT)) {
        try appendTag(out, alloc, .reference);
        try append(out, alloc, &v.oid.database_id);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v.oid.serial, .little);
        try append(out, alloc, &b);
    } else if (@typeInfo(FT) == .optional) {
        if (v) |child| {
            try encodeValue(@typeInfo(FT).optional.child, child, alloc, out);
        } else {
            try appendTag(out, alloc, .null);
        }
    } else {
        comptime unreachable;
    }
}

/// Decode a payload into a `T`. String bytes and reference targets are
/// copied: string slices returned in `T` are allocated with `alloc` and
/// owned by the caller (in practice: the transaction arena).
pub fn decode(comptime T: type, payload: []const u8, alloc: std.mem.Allocator) Error!T {
    var cur = Cursor{ .buf = payload };
    var out: T = undefined;
    var seen: [schema.classDefOf(T).props.len]bool = @splat(false);

    while (!cur.atEnd()) {
        const prop_id = try cur.takeU32();
        const tag = try cur.takeTag();
        // Find the declared field for this property id at runtime.
        const def = comptime schema.classDefOf(T);
        var matched = false;
        inline for (def.props, 0..) |p, i| {
            if (p.id == prop_id) {
                if (seen[i]) return error.CorruptionDetected; // duplicate property
                const FT = @FieldType(T, p.name);
                @field(out, p.name) = try decodeValue(FT, tag, &cur, alloc);
                seen[i] = true;
                matched = true;
            }
        }
        if (!matched) {
            // Unknown property: skip by tag (bounded).
            try skipValue(tag, &cur);
        }
    }

    // Every declared field must have been present or declare a default.
    inline for (comptime schema.classDefOf(T).props, 0..) |p, i| {
        if (!seen[i]) {
            const FT = @FieldType(T, p.name);
            const default = comptime fieldDefault(T, p.name, FT);
            if (default) |d| {
                @field(out, p.name) = d;
            } else {
                return error.CorruptionDetected; // missing property, no default
            }
        }
    }
    return out;
}

fn fieldDefault(comptime T: type, comptime name: []const u8, comptime FT: type) ?FT {
    const sinfo = @typeInfo(T).@"struct";
    for (sinfo.field_names, sinfo.field_attrs) |fname, attrs| {
        if (comptime std.mem.eql(u8, fname, name)) {
            return attrs.defaultValue(FT);
        }
    }
    return null;
}

fn decodeValue(comptime FT: type, tag: Tag, cur: *Cursor, alloc: std.mem.Allocator) Error!FT {
    if (@typeInfo(FT) == .optional) {
        if (tag == .null) return null;
        return try decodeValue(@typeInfo(FT).optional.child, tag, cur, alloc);
    }
    switch (tag) {
        .boolean => {
            if (FT != bool) return error.CorruptionDetected;
            const b = try cur.takeByte();
            return b != 0;
        },
        .int_signed => {
            if (FT != i64 and FT != i32 and FT != i16) return error.CorruptionDetected;
            const raw = try cur.takeI64();
            return @intCast(raw);
        },
        .int_unsigned => {
            if (FT != u64 and FT != u32 and FT != u16) return error.CorruptionDetected;
            const raw = try cur.takeU64();
            return @intCast(raw);
        },
        .float => {
            if (FT != f64) return error.CorruptionDetected;
            return @bitCast(try cur.takeU64());
        },
        .string => {
            if (FT != []const u8) return error.CorruptionDetected;
            const len = try cur.takeU32();
            const bytes = try cur.takeSlice(len);
            return @constCast(try alloc.dupe(u8, bytes));
        },
        .reference => {
            if (comptime !ids.isRefType(FT)) return error.CorruptionDetected;
            var oid: ids.Oid = undefined;
            const db_bytes = try cur.takeSlice(16);
            @memcpy(&oid.database_id, db_bytes);
            oid.serial = try cur.takeU64();
            return FT{ .oid = oid };
        },
        .null => return error.CorruptionDetected, // non-optional field encoded null
    }
}

fn skipValue(tag: Tag, cur: *Cursor) Error!void {
    switch (tag) {
        .null => {},
        .boolean => _ = try cur.takeByte(),
        .int_signed, .int_unsigned, .float => _ = try cur.takeU64(),
        .string => {
            const len = try cur.takeU32();
            _ = try cur.takeSlice(len);
        },
        .reference => _ = try cur.takeSlice(24),
    }
}

pub const PropertyView = struct {
    tag: Tag,
    /// Value bytes without the property id/tag framing.
    value: []const u8,
};

/// Read one property's raw value from a canonical payload (generic:
/// no compile-time class). Returns null when absent.
pub fn readProperty(payload: []const u8, property_id: u32) Error!?PropertyView {
    var cur = Cursor{ .buf = payload };
    while (!cur.atEnd()) {
        const pid = try cur.takeU32();
        const tag = try cur.takeTag();
        const start = cur.pos;
        try skipValue(tag, &cur);
        if (pid == property_id) {
            // Raw value bytes: strings exclude their own length prefix.
            const val_start = if (tag == .string) start + 4 else start;
            return .{ .tag = tag, .value = cur.buf[val_start..cur.pos] };
        }
    }
    return null;
}

/// Replace (or append) one property in a canonical payload, keeping
/// ascending property-id order. Allocates the result with `alloc`.
pub fn replaceProperty(
    alloc: std.mem.Allocator,
    payload: []const u8,
    property_id: u32,
    tag: Tag,
    value: []const u8,
) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var cur = Cursor{ .buf = payload };
    var replaced = false;
    var inserted = false;
    var header: [4]u8 = undefined;
    while (!cur.atEnd()) {
        const pid = try cur.takeU32();
        const tg = try cur.takeTag();
        const start = cur.pos;
        try skipValue(tg, &cur);
        const val = cur.buf[start..cur.pos];

        if (!replaced and pid == property_id) {
            // Emit the replacement in place.
            std.mem.writeInt(u32, &header, property_id, .little);
            try out.appendSlice(alloc, &header);
            try out.append(alloc, @intFromEnum(tag));
            if (tag == .string) {
                var lb: [4]u8 = undefined;
                std.mem.writeInt(u32, &lb, @intCast(value.len), .little);
                try out.appendSlice(alloc, &lb);
            }
            try out.appendSlice(alloc, value);
            replaced = true;
            inserted = true;
            continue;
        }
        if (!inserted and pid > property_id) {
            // Keep ascending order: insert before this property.
            std.mem.writeInt(u32, &header, property_id, .little);
            try out.appendSlice(alloc, &header);
            try out.append(alloc, @intFromEnum(tag));
            if (tag == .string) {
                var lb: [4]u8 = undefined;
                std.mem.writeInt(u32, &lb, @intCast(value.len), .little);
                try out.appendSlice(alloc, &lb);
            }
            try out.appendSlice(alloc, value);
            inserted = true;
        }
        std.mem.writeInt(u32, &header, pid, .little);
        try out.appendSlice(alloc, &header);
        try out.append(alloc, @intFromEnum(tg));
        try out.appendSlice(alloc, val);
    }
    if (!inserted) {
        std.mem.writeInt(u32, &header, property_id, .little);
        try out.appendSlice(alloc, &header);
        try out.append(alloc, @intFromEnum(tag));
        if (tag == .string) {
            var lb: [4]u8 = undefined;
            std.mem.writeInt(u32, &lb, @intCast(value.len), .little);
            try out.appendSlice(alloc, &lb);
        }
        try out.appendSlice(alloc, value);
    }
    return out.items;
}

const Cursor = struct {
    buf: []const u8,
    pos: usize = 0,

    fn atEnd(self: *const Cursor) bool {
        return self.pos >= self.buf.len;
    }

    fn takeSlice(self: *Cursor, len: u32) Error![]const u8 {
        const l: usize = len;
        if (self.pos + l > self.buf.len) return error.CorruptionDetected;
        const s = self.buf[self.pos .. self.pos + l];
        self.pos += l;
        return s;
    }

    fn takeByte(self: *Cursor) Error!u8 {
        const s = try self.takeSlice(1);
        return s[0];
    }

    fn takeU32(self: *Cursor) Error!u32 {
        const s = try self.takeSlice(4);
        return std.mem.readInt(u32, s[0..4], .little);
    }

    fn takeU64(self: *Cursor) Error!u64 {
        const s = try self.takeSlice(8);
        return std.mem.readInt(u64, s[0..8], .little);
    }

    fn takeI64(self: *Cursor) Error!i64 {
        return @bitCast(try self.takeU64());
    }

    fn takeTag(self: *Cursor) Error!Tag {
        const b = try self.takeByte();
        if (b > @backingInt(Tag.reference)) return error.CorruptionDetected;
        return @fromBackingInt(@intCast(b));
    }
};

fn append(out: *std.ArrayList(u8), alloc: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!void {
    try out.appendSlice(alloc, bytes);
}

fn appendTag(out: *std.ArrayList(u8), alloc: std.mem.Allocator, tag: Tag) error{OutOfMemory}!void {
    try out.append(alloc, @backingInt(tag));
}

fn appendU32(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u32) error{OutOfMemory}!void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try out.appendSlice(alloc, &b);
}

test "canonical encoding is deterministic and round-trips" {
    const alloc = std.testing.allocator;
    const DummyOrder = struct {};
    const Customer = struct {
        pub const zom = .{
            .class_id = 9001,
            .layout_version = 3,
            .property_ids = .{ .credit_limit = 2, .name = 1, .main_order = 4 },
        };
        name: []const u8,
        credit_limit: i64,
        main_order: ?ids.Ref(DummyOrder) = null,
    };

    const oid: ids.Oid = .{ .database_id = @splat(0xAB), .serial = 77 };
    const a: Customer = .{ .name = "Acme", .credit_limit = -42, .main_order = ids.Ref(DummyOrder).fromOid(oid) };

    var buf1: std.ArrayList(u8) = .empty;
    defer buf1.deinit(alloc);
    try encode(Customer, alloc, &a, &buf1);
    var buf2: std.ArrayList(u8) = .empty;
    defer buf2.deinit(alloc);
    try encode(Customer, alloc, &a, &buf2);
    try std.testing.expectEqualSlices(u8, buf1.items, buf2.items);

    // Property order in the buffer must be ascending by property id
    // (name=1 emitted before credit_limit=2).
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, buf1.items[0..4], .little));

    const back = try decode(Customer, buf1.items, alloc);
    defer alloc.free(back.name);
    try std.testing.expectEqualStrings("Acme", back.name);
    try std.testing.expectEqual(@as(i64, -42), back.credit_limit);
    try std.testing.expect(back.main_order != null);
    try std.testing.expect(back.main_order.?.oid.eql(oid));
}
