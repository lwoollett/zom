//! Blessed scalar kinds (S4.3): fixed-point `Decimal` and civil-time
//! `Date`/`Time`/`TimeStamp` — one canonical property mapping for JADE
//! ports (plan docs/plans/jade-zom-converter.md S4.3).
//!
//! Encoding: one tag each, 8-byte little-endian (units / epoch-ms).
//! Scale is a per-declaration CONVENTION (documented at the field, e.g.
//! `Decimal[3,1]` stores tenths); helpers take the scale explicitly so
//! the type stays a plain value wrapper.

const std = @import("std");

/// Fixed-point decimal: `units` in the application's declared scale.
/// `Decimal[3,1]` (max 99.9, one fractional digit) stores tenths — the
/// JADE rating pattern: `Decimal.fromUnits(85)` formats as "8.5".
pub const Decimal = struct {
    units: i64 = 0,

    pub fn fromUnits(u: i64) Decimal {
        return .{ .units = u };
    }

    /// Format with `scale` fractional digits ("N.nn"), truncating
    /// toward zero; negative values carry the sign ("-1.25").
    pub fn format(self: Decimal, scale: u6, buf: []u8) []const u8 {
        if (scale == 0) {
            return std.fmt.bufPrint(buf, "{d}", .{self.units}) catch "?";
        }
        var pow: i64 = 1;
        var i: u6 = 0;
        while (i < scale) : (i += 1) pow *= 10;
        const whole = @divTrunc(self.units, pow);
        // Truncation semantics: frac shares the sign of `units`
        // (@mod would floor); print its magnitude beside `whole`.
        const frac = self.units - whole * pow;
        var fbuf: [20]u8 = undefined;
        const ftext = std.fmt.bufPrint(&fbuf, "{d}", .{@abs(frac)}) catch return "?";
        var digits: [20]u8 = undefined;
        var pad: usize = 0;
        while (ftext.len + pad < scale) : (pad += 1) digits[pad] = '0';
        @memcpy(digits[pad..][0..ftext.len], ftext);
        if (self.units < 0) {
            return std.fmt.bufPrint(buf, "-{d}.{s}", .{ -whole, digits[0 .. pad + ftext.len] }) catch "?";
        }
        return std.fmt.bufPrint(buf, "{d}.{s}", .{ whole, digits[0 .. pad + ftext.len] }) catch "?";
    }
};

/// Civil date: epoch milliseconds (UTC midnight of the date).
pub const Date = struct {
    millis: i64 = 0,

    pub fn fromMillis(m: i64) Date {
        return .{ .millis = m };
    }

    /// "YYYY-MM-DD" (UTC).
    pub fn formatISO(self: Date, buf: []u8) []const u8 {
        return civilFormat(self.millis, buf, false) catch "?";
    }
};

/// Civil time: milliseconds since UTC midnight.
pub const Time = struct {
    millis: i64 = 0,

    pub fn fromMillis(m: i64) Time {
        return .{ .millis = m };
    }

    /// "HH:MM:SS" (UTC).
    pub fn formatISO(self: Time, buf: []u8) []const u8 {
        const secs = @divTrunc(self.millis, 1000);
        const s = @mod(secs, 60);
        const m = @mod(@divTrunc(secs, 60), 60);
        const h = @divTrunc(secs, 3600);
        return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ @as(u64, @intCast(h)), @as(u64, @intCast(m)), @as(u64, @intCast(s)) }) catch "?";
    }
};

/// Point in time: epoch milliseconds.
pub const TimeStamp = struct {
    millis: i64 = 0,

    pub fn fromMillis(m: i64) TimeStamp {
        return .{ .millis = m };
    }

    /// "YYYY-MM-DDTHH:MM:SS" (UTC, second precision).
    pub fn formatISO(self: TimeStamp, buf: []u8) []const u8 {
        return civilFormat(self.millis, buf, true) catch "?";
    }
};

/// Days-from-civil algorithm (Howard Hinnant's) inverted for the date
/// part; purely arithmetic so identical across platforms.
fn civilFormat(millis: i64, buf: []u8, with_time: bool) ![]const u8 {
    const secs = @divTrunc(millis, 1000);
    const days = @divFloor(secs, 86400);
    const sod = secs - days * 86400;

    // days -> (y, m, d) civil from days
    var z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097; // [0, 146096]
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const d = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    z = if (m <= 2) y + 1 else y;
    if (z < 0) return error.WriteFailed; // pre-year-0 not formatted

    const yr: u64 = @intCast(z);
    const mo: u64 = @intCast(m);
    const dy: u64 = @intCast(d);
    if (!with_time) {
        return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ yr, mo, dy });
    }
    const hh: u64 = @intCast(@divTrunc(sod, 3600));
    const mm: u64 = @intCast(@mod(@divTrunc(sod, 60), 60));
    const ss: u64 = @intCast(@mod(sod, 60));
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{ yr, mo, dy, hh, mm, ss });
}

test "decimal format" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("8.5", Decimal.fromUnits(85).format(1, &buf));
    try std.testing.expectEqualStrings("8.50", Decimal.fromUnits(850).format(2, &buf));
    try std.testing.expectEqualStrings("-1.25", Decimal.fromUnits(-125).format(2, &buf));
    try std.testing.expectEqualStrings("0.05", Decimal.fromUnits(5).format(2, &buf));
    try std.testing.expectEqualStrings("42", Decimal.fromUnits(42).format(0, &buf));
}

test "civil time format" {
    var buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("00:00:05", Time.fromMillis(5000).formatISO(&buf));
    try std.testing.expectEqualStrings("23:59:59", Time.fromMillis(86399_000).formatISO(&buf));
    try std.testing.expectEqualStrings("01:02:03", Time.fromMillis(3723_000).formatISO(&buf));
}

test "date and timestamp format" {
    var buf: [40]u8 = undefined;
    // 2026-11-06T00:00:00Z == 1793952000s? Compute from a known civil day:
    // 2026-01-01 is day 20454 (days since epoch 1970-01-01).
    const jan1_2026: i64 = 20454 * 86400 * 1000;
    try std.testing.expectEqualStrings("2026-01-01", Date.fromMillis(jan1_2026).formatISO(&buf));
    try std.testing.expectEqualStrings("2026-01-01T00:00:00", TimeStamp.fromMillis(jan1_2026).formatISO(&buf));
    try std.testing.expectEqualStrings("2026-01-01T12:34:56", TimeStamp.fromMillis(jan1_2026 + 45_296_000).formatISO(&buf));
    // End of February (non-leap 2027): 2027-02-28 + 1 day = 2027-03-01.
    const mar1_2027: i64 = (20454 + 365 + 31 + 28) * 86400 * 1000;
    try std.testing.expectEqualStrings("2027-03-01", Date.fromMillis(mar1_2027).formatISO(&buf));
}
