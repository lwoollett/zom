//! Platform entropy without dragging Zig 0.17's `Io` interface into the
//! public API (spec deployment targets are Linux; development is macOS;
//! Windows hosts link the runtime through the C ABI).

const std = @import("std");

extern fn arc4random_buf(buf: *anyopaque, n: usize) void;
extern fn getrandom(buf: *anyopaque, n: usize, flags: c_uint) isize;
extern "bcrypt" fn BCryptGenRandom(algorithm: ?*anyopaque, buffer: [*]u8, len: u32, flags: u32) callconv(.winapi) i32;
const BCRYPT_USE_SYSTEM_PREFERRED_RNG: u32 = 0x00000002;

/// Fill `buf` with OS entropy.
pub fn fillRandomBytes(buf: []u8) void {
    switch (@import("builtin").os.tag) {
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => {
            arc4random_buf(buf.ptr, buf.len);
        },
        .windows => {
            // BCryptGenRandom rejects zero-length requests outright — skip
            // instead of panicking on an empty buffer (the BSD arc4random
            // path tolerates len 0; keep fillRandomBytes total).
            if (buf.len == 0) return;
            var done: usize = 0;
            while (done < buf.len) {
                const n: u32 = @intCast(@min(buf.len - done, std.math.maxInt(u32)));
                if (BCryptGenRandom(null, buf.ptr + done, n, BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) {
                    @panic("zom: BCryptGenRandom failed");
                }
                done += n;
            }
        },
        else => {
            var done: usize = 0;
            while (done < buf.len) {
                const n = getrandom(buf.ptr + done, buf.len - done, 0);
                if (n < 0) @panic("zom: getrandom failed");
                done += @intCast(n);
            }
        },
    }
}

extern fn arc4random_uniform(upper: u32) u32;

/// Unbiased uniform draw from `[0, n)` — the bounded-integer companion to
/// `fillRandomBytes` (shuffles, dice, sampling). `n` MUST be > 0.
pub fn randomBelow(n: u32) u32 {
    std.debug.assert(n > 0);
    return switch (@import("builtin").os.tag) {
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => arc4random_uniform(n),
        // Rejection sampling over `fillRandomBytes`: reject the lowest
        // `2^32 mod n` values so the accepted range is an exact multiple
        // of `n` and `v % n` is unbiased (arc4random_uniform's method;
        // `maxInt % n + 1` is `2^32 mod n` in u32 arithmetic).
        else => blk: {
            const threshold: u32 = std.math.maxInt(u32) % n + 1;
            while (true) {
                var b: [4]u8 = undefined;
                fillRandomBytes(&b);
                const v = std.mem.readInt(u32, &b, .little);
                if (v >= threshold) break :blk v % n;
            }
        },
    };
}
