//! Structured database event logging to a plain append-only logfile
//! (spec.md "Diagnostics and certification — Trace correlation").
//!
//! Every line is a single event:
//!   t=<unix_millis> inc=<incarnation> event=<name> k=v k=v ...
//!
//! The log is best-effort: write failures are swallowed (debug logging must
//! never take the database down), lines are written with one fwrite so they
//! are usually atomic. Uses libc stdio directly to keep the runtime's
//! public API free of the Zig 0.17 `Io` interface.

const std = @import("std");

extern fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern fn fwrite(ptr: [*]const u8, size: usize, n: usize, file: *anyopaque) usize;
extern fn fclose(file: *anyopaque) c_int;

const Timespec = extern struct {
    sec: isize,
    nsec: isize,
};
/// CLOCK_REALTIME (0 on macOS and Linux).
const CLOCK_REALTIME: c_int = 0;
extern fn clock_gettime(clock: c_int, tp: *Timespec) c_int;

pub const EventLog = struct {
    file: ?*anyopaque = null,
    incarnation: u64 = 0,

    /// Open (or create) an append-mode event log. Failure to open disables
    /// logging silently; `enabled()` reflects the outcome.
    pub fn open(path: [:0]const u8, incarnation: u64) EventLog {
        const f = fopen(path.ptr, "ab");
        return .{ .file = f, .incarnation = incarnation };
    }

    pub fn disabled() EventLog {
        return .{};
    }

    pub fn enabled(self: *const EventLog) bool {
        return self.file != null;
    }

    pub fn close(self: *EventLog) void {
        if (self.file) |f| {
            _ = fclose(f);
            self.file = null;
        }
    }

    /// Append one event line. Format string must produce the `key=value`
    /// tail; the timestamp and incarnation prefixes are added here.
    extern "c" fn fflush(file: ?*anyopaque) c_int;

    /// Append one event line and FLUSH the stdio buffer. The flush is
    /// load-bearing: the log is read by other processes (tests, operators
    /// tailing the file) while the writer is live, and without an explicit
    /// flush lines sit in the C stdio buffer until fclose — invisible to
    /// readers and lost entirely on a hard exit (a ReleaseFast build made
    /// this observable: the sweep suite lost `db_open` at read time).
    pub fn log(self: *const EventLog, event: []const u8, comptime fmt: []const u8, args: anytype) void {
        const f = self.file orelse return;
        var buf: [512]u8 = undefined;
        const ms = wallClockMillis();
        const line = std.fmt.bufPrint(&buf, "t={d} inc={d} event={s} " ++ fmt ++ "\n", .{
            ms, self.incarnation, event,
        } ++ args) catch return;
        _ = fwrite(line.ptr, 1, line.len, f);
        _ = fflush(f);
    }

    pub fn logPlain(self: *const EventLog, event: []const u8) void {
        self.log(event, "", .{});
    }
};

const CLOCK_MONOTONIC: c_int = switch (@import("builtin").os.tag) {
    .macos => 6,
    else => 1,
};

/// Monotonic nanoseconds since an arbitrary origin (benchmark timing).
pub fn monotonicNanos() u64 {
    var ts: Timespec = undefined;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(@max(ts.sec, 0))) * std.time.ns_per_s + @as(u64, @intCast(@max(ts.nsec, 0)));
}

pub fn wallClockMillis() i64 {
    // struct timespec is { long tv_sec; long tv_nsec } — isize fields are
    // correctly laid out on both macOS and Linux 64-bit targets.
    var ts: Timespec = undefined;
    if (clock_gettime(CLOCK_REALTIME, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * std.time.ms_per_s + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}
