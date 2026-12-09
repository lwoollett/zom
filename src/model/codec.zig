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
const scalars = @import("scalars.zig");
const schema = @import("schema.zig");

pub const Tag = enum(u8) {
    null = 0,
    boolean = 1,
    int_signed = 2,
    int_unsigned = 3,
    float = 4,
    string = 5,
    reference = 6,
    /// S4.3 blessed scalars: 8-byte little-endian units / epoch-ms.
    decimal = 7,
    date = 8,
    time = 9,
    timestamp = 10,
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

/// Encode one field value as (tag, value bytes) for `replaceProperty` —
/// used by the polymorphic typed-set path to update base-class fields on
/// subclass instances without decoding as the base class (which would
/// drop subclass properties). Byte-identical (id aside) to what `encode`
/// writes for the same value — `replaceProperty` adds the id and,
/// for strings, the length prefix.
pub const PropertyParts = struct { tag: Tag, value: []const u8 };

pub fn encodePropertyParts(comptime FT: type, value: FT, alloc: std.mem.Allocator) error{OutOfMemory}!PropertyParts {
    if (comptime @typeInfo(FT) == .optional) {
        const Child = @typeInfo(FT).optional.child;
        if (value) |child| return encodePropertyParts(Child, child, alloc);
        return .{ .tag = .null, .value = &.{} };
    }
    if (FT == bool) {
        return .{ .tag = .boolean, .value = try alloc.dupe(u8, &[_]u8{@intFromBool(value)}) };
    }
    if (FT == i64 or FT == i32 or FT == i16 or FT == i8) {
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, @bitCast(@as(i64, value)), .little);
        return .{ .tag = .int_signed, .value = try alloc.dupe(u8, &raw) };
    }
    if (FT == u64 or FT == u32 or FT == u16 or FT == u8) {
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, @as(u64, value), .little);
        return .{ .tag = .int_unsigned, .value = try alloc.dupe(u8, &raw) };
    }
    if (FT == f64 or FT == f32) {
        // f32 widens to f64 (exact) — one canonical float tag/width.
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, @bitCast(@as(f64, value)), .little);
        return .{ .tag = .float, .value = try alloc.dupe(u8, &raw) };
    }
    if (FT == []const u8) {
        return .{ .tag = .string, .value = value };
    }
    if (FT == scalars.Decimal) {
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, @bitCast(value.units), .little);
        return .{ .tag = .decimal, .value = try alloc.dupe(u8, &raw) };
    }
    if (FT == scalars.Date or FT == scalars.Time or FT == scalars.TimeStamp) {
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, @bitCast(value.millis), .little);
        return .{
            .tag = if (FT == scalars.Date) .date else if (FT == scalars.Time) .time else .timestamp,
            .value = try alloc.dupe(u8, &raw),
        };
    }
    if (comptime (ids.isRefType(FT) or ids.isCollectionRefType(FT))) {
        var raw: [24]u8 = undefined;
        @memcpy(raw[0..16], &value.oid.database_id);
        std.mem.writeInt(u64, raw[16..24], value.oid.serial, .little);
        return .{ .tag = .reference, .value = try alloc.dupe(u8, &raw) };
    }
    comptime unreachable;
}

fn encodeValue(comptime FT: type, v: FT, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    if (FT == bool) {
        try appendTag(out, alloc, .boolean);
        try append(out, alloc, &[1]u8{@intFromBool(v)});
    } else if (FT == i64 or FT == i32 or FT == i16 or FT == i8) {
        try appendTag(out, alloc, .int_signed);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, @bitCast(@as(i64, v)), .little);
        try append(out, alloc, &b);
    } else if (FT == u64 or FT == u32 or FT == u16 or FT == u8) {
        try appendTag(out, alloc, .int_unsigned);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, @as(u64, v), .little);
        try append(out, alloc, &b);
    } else if (FT == f64 or FT == f32) {
        // f32 widens to f64 (exact) — one canonical float tag/width.
        try appendTag(out, alloc, .float);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, @bitCast(@as(f64, v)), .little);
        try append(out, alloc, &b);
    } else if (FT == []const u8) {
        try appendTag(out, alloc, .string);
        try appendU32(out, alloc, @intCast(v.len));
        try append(out, alloc, v);
    } else if (FT == scalars.Decimal) {
        try appendTag(out, alloc, .decimal);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, @bitCast(v.units), .little);
        try append(out, alloc, &b);
    } else if (FT == scalars.Date or FT == scalars.Time or FT == scalars.TimeStamp) {
        try appendTag(out, alloc, if (FT == scalars.Date) .date else if (FT == scalars.Time) .time else .timestamp);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, @bitCast(v.millis), .little);
        try append(out, alloc, &b);
    } else if (comptime (ids.isRefType(FT) or ids.isCollectionRefType(FT))) {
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
            if (FT != i64 and FT != i32 and FT != i16 and FT != i8) return error.CorruptionDetected;
            const raw = try cur.takeI64();
            return @intCast(raw);
        },
        .int_unsigned => {
            if (FT != u64 and FT != u32 and FT != u16 and FT != u8) return error.CorruptionDetected;
            const raw = try cur.takeU64();
            return @intCast(raw);
        },
        .float => {
            if (FT != f64 and FT != f32) return error.CorruptionDetected;
            const wide: f64 = @bitCast(try cur.takeU64());
            return if (FT == f32) @as(FT, @floatCast(wide)) else wide;
        },
        .string => {
            if (FT != []const u8) return error.CorruptionDetected;
            const len = try cur.takeU32();
            const bytes = try cur.takeSlice(len);
            return @constCast(try alloc.dupe(u8, bytes));
        },
        .reference => {
            if (comptime !ids.isRefType(FT) and !ids.isCollectionRefType(FT)) return error.CorruptionDetected;
            var oid: ids.Oid = undefined;
            const db_bytes = try cur.takeSlice(16);
            @memcpy(&oid.database_id, db_bytes);
            oid.serial = try cur.takeU64();
            return FT{ .oid = oid };
        },
        .decimal => {
            if (FT != scalars.Decimal) return error.CorruptionDetected;
            return scalars.Decimal{ .units = @bitCast(try cur.takeU64()) };
        },
        .date => {
            if (FT != scalars.Date) return error.CorruptionDetected;
            return scalars.Date{ .millis = @bitCast(try cur.takeU64()) };
        },
        .time => {
            if (FT != scalars.Time) return error.CorruptionDetected;
            return scalars.Time{ .millis = @bitCast(try cur.takeU64()) };
        },
        .timestamp => {
            if (FT != scalars.TimeStamp) return error.CorruptionDetected;
            return scalars.TimeStamp{ .millis = @bitCast(try cur.takeU64()) };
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
        .decimal, .date, .time, .timestamp => _ = try cur.takeU64(),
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
            try out.append(alloc, @backingInt(tag));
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
            try out.append(alloc, @backingInt(tag));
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
        try out.append(alloc, @backingInt(tg));
        try out.appendSlice(alloc, val);
    }
    if (!inserted) {
        std.mem.writeInt(u32, &header, property_id, .little);
        try out.appendSlice(alloc, &header);
        try out.append(alloc, @backingInt(tag));
        if (tag == .string) {
            var lb: [4]u8 = undefined;
            std.mem.writeInt(u32, &lb, @intCast(value.len), .little);
            try out.appendSlice(alloc, &lb);
        }
        try out.appendSlice(alloc, value);
    }
    return out.items;
}

/// Rewrite every reference-valued property in a canonical payload from
/// `old_db_id` to `new_db_id`, preserving all other bytes' semantics
/// (property ids, order, tags). Reference values are the ONLY
/// database-qualified durable state (every other table stores bare
/// serials), so this is the complete fork/clone identity rewrite (spec
/// "Database copies and restores"). Allocates the result with `alloc`;
/// returns `payload` itself when no reference needs rebasing.
pub fn rebaseReferences(
    alloc: std.mem.Allocator,
    payload: []const u8,
    old_db_id: ids.DatabaseId,
    new_db_id: ids.DatabaseId,
) Error![]const u8 {
    // Cheap pre-pass: most payloads contain no references at all —
    // avoid the copy in that case; a reference to a DIFFERENT lineage
    // cannot be rebased and is corruption (forks clone whole lineages).
    {
        var probe = Cursor{ .buf = payload };
        var any = false;
        while (!probe.atEnd()) {
            const tag = blk: {
                _ = try probe.takeU32();
                break :blk try probe.takeTag();
            };
            const start = probe.pos;
            try skipValue(tag, &probe);
            if (tag != .reference) continue;
            const val = payload[start..probe.pos];
            if (val.len != 24) return error.CorruptionDetected;
            if (!std.mem.eql(u8, val[0..16], &old_db_id)) return error.CorruptionDetected;
            any = true;
        }
        if (!any) return payload;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var cur = Cursor{ .buf = payload };
    var header: [4]u8 = undefined;
    while (!cur.atEnd()) {
        const pid = try cur.takeU32();
        const tag = try cur.takeTag();
        const start = cur.pos;
        try skipValue(tag, &cur);
        std.mem.writeInt(u32, &header, pid, .little);
        try out.appendSlice(alloc, &header);
        try out.append(alloc, @backingInt(tag));
        if (tag == .reference) {
            const val = payload[start..cur.pos];
            if (val.len != 24) return error.CorruptionDetected;
            try out.appendSlice(alloc, &new_db_id);
            try out.appendSlice(alloc, val[16..24]); // serial untouched
        } else {
            try out.appendSlice(alloc, payload[start..cur.pos]);
        }
    }
    return try out.toOwnedSlice(alloc);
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
        if (b > @backingInt(Tag.timestamp)) return error.CorruptionDetected;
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

test "encodePropertyParts + replaceProperty are byte-identical to encode" {
    // Two encoders exist for one value (whole-payload encode vs the
    // property-splice path used by polymorphic base-class writes): they
    // must produce identical bytes for ALL values.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const T = struct {
        pub const zom = .{ .class_id = 77, .layout_version = 1, .property_ids = .{ .num = 1, .label = 2, .note = 3 } };
        num: i64,
        label: []const u8,
        note: ?[]const u8 = null,
    };

    const cases = [_]T{
        .{ .num = -42, .label = "rex", .note = "a" },
        .{ .num = 0, .label = "", .note = null },
        .{ .num = std.math.maxInt(i64), .label = "long label with spaces", .note = "" },
    };
    for (cases) |case| {
        // Replace `num` in a payload whose num differs: result must equal
        // a direct encode of the same value.
        const starter = T{ .num = 12345, .label = case.label, .note = case.note };
        var start_buf: std.ArrayList(u8) = .empty;
        try encode(T, a, &starter, &start_buf);

        const parts = try encodePropertyParts(i64, case.num, a);
        const got = try replaceProperty(a, start_buf.items, 1, parts.tag, parts.value);

        var want: std.ArrayList(u8) = .empty;
        try encode(T, a, &case, &want);
        try std.testing.expectEqualSlices(u8, want.items, got);

        // Same for a string property and an optional-null property.
        const sparts = try encodePropertyParts([]const u8, case.label, a);
        const sgot = try replaceProperty(a, start_buf.items, 2, sparts.tag, sparts.value);
        var swant: std.ArrayList(u8) = .empty;
        try encode(T, a, &T{ .num = starter.num, .label = case.label, .note = case.note }, &swant);
        try std.testing.expectEqualSlices(u8, swant.items, sgot);

        const FT = @FieldType(T, "note");
        const nparts = try encodePropertyParts(FT, case.note, a);
        const ngot = try replaceProperty(a, start_buf.items, 3, nparts.tag, nparts.value);
        var nwant: std.ArrayList(u8) = .empty;
        try encode(T, a, &T{ .num = starter.num, .label = starter.label, .note = case.note }, &nwant);
        try std.testing.expectEqualSlices(u8, nwant.items, ngot);
    }

    // Insertion keeps ascending id order: adding id 1 to a payload that
    // only holds ids 2 and 3 places it first.
    const OnlyHigh = struct {
        pub const zom = .{ .class_id = 78, .layout_version = 1, .property_ids = .{ .label = 2, .note = 3 } };
        label: []const u8,
        note: ?[]const u8 = null,
    };
    var high_buf: std.ArrayList(u8) = .empty;
    try encode(OnlyHigh, a, &.{ .label = "x", .note = null }, &high_buf);
    const iparts = try encodePropertyParts(i64, @as(i64, 5), a);
    const igot = try replaceProperty(a, high_buf.items, 1, iparts.tag, iparts.value);

    const Full = struct {
        pub const zom = .{ .class_id = 79, .layout_version = 1, .property_ids = .{ .num = 1, .label = 2, .note = 3 } };
        num: i64,
        label: []const u8,
        note: ?[]const u8 = null,
    };
    var full_want: std.ArrayList(u8) = .empty;
    try encode(Full, a, &.{ .num = 5, .label = "x", .note = null }, &full_want);
    try std.testing.expectEqualSlices(u8, full_want.items, igot);
}
