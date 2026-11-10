//! Minimal TCP transport over libc BSD sockets (spec.md "Remote access and
//! execution" transport boundary).
//!
//! Zig 0.17 moved networking behind the `Io` interface; this runtime keeps
//! its API Io-free (same policy as sqlite/entropy bindings), so sockets are
//! bound directly against libc — portable across the macOS development host
//! and the Linux deployment target. Blocking sockets + one thread per
//! connection; SIGPIPE is ignored at init.

const std = @import("std");

pub const Error = error{
    SocketFailed,
    BindFailed,
    ListenFailed,
    AcceptFailed,
    ConnectFailed,
    Closed,
    ProtocolMismatch,
};

pub const AF_INET: c_int = 2;
pub const SOCK_STREAM: c_int = 1;

const sockaddr = extern struct {
    family: u16,
    data: [14]u8,
};

const sockaddr_in = extern struct {
    family: u16,
    port: u16, // network byte order
    addr: u32, // network byte order
    zero: [8]u8 = @splat(0),
};

const c = struct {
    pub const socket = @extern(*const fn (c_int, c_int, c_int) callconv(.c) c_int, .{ .name = "socket" });
    pub const bind = @extern(*const fn (c_int, *const sockaddr, c_uint) callconv(.c) c_int, .{ .name = "bind" });
    pub const listen = @extern(*const fn (c_int, c_int) callconv(.c) c_int, .{ .name = "listen" });
    pub const accept = @extern(*const fn (c_int, ?*sockaddr, ?*c_uint) callconv(.c) c_int, .{ .name = "accept" });
    pub const connect = @extern(*const fn (c_int, *const sockaddr, c_uint) callconv(.c) c_int, .{ .name = "connect" });
    pub const send = @extern(*const fn (c_int, [*]const u8, usize, c_int) callconv(.c) isize, .{ .name = "send" });
    pub const recv = @extern(*const fn (c_int, [*]u8, usize, c_int) callconv(.c) isize, .{ .name = "recv" });
    pub const close = @extern(*const fn (c_int) callconv(.c) c_int, .{ .name = "close" });
    pub const shutdown = @extern(*const fn (c_int, c_int) callconv(.c) c_int, .{ .name = "shutdown" });
    pub const signal = @extern(*const fn (c_int, usize) callconv(.c) usize, .{ .name = "signal" });
    pub const setsockopt = @extern(*const fn (c_int, c_int, c_int, *const anyopaque, c_uint) callconv(.c) c_int, .{ .name = "setsockopt" });
    pub const getsockname = @extern(*const fn (c_int, *sockaddr, *c_uint) callconv(.c) c_int, .{ .name = "getsockname" });
};

var sigpipe_ignored = std.atomic.Value(bool).init(false);

fn ignoreSigpipe() void {
    if (sigpipe_ignored.load(.monotonic)) return;
    // SIGPIPE = 13, SIG_IGN = 1.
    _ = c.signal(13, 1);
    sigpipe_ignored.store(true, .monotonic);
}

pub fn htons(v: u16) u16 {
    return @byteSwap(v);
}

fn inetAddr(a: u8, b: u8, cc: u8, d: u8) u32 {
    // The extern field stores this value in native memory layout; the wire
    // needs a.b.c.d in ascending memory bytes, so produce the big-endian
    // representation (byte-swapped on little-endian targets).
    const host_order = (@as(u32, a) << 24) | (@as(u32, b) << 16) | (@as(u32, cc) << 8) | d;
    return std.mem.nativeToBig(u32, host_order);
}

/// Parse "a.b.c.d" into a network-order address.
pub fn parseIpv4(text: []const u8) !u32 {
    var parts: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, text, '.');
    var n: usize = 0;
    while (it.next()) |p| {
        if (n >= 4) return error.ProtocolMismatch;
        parts[n] = std.fmt.parseInt(u8, p, 10) catch return error.ProtocolMismatch;
        n += 1;
    }
    if (n != 4) return error.ProtocolMismatch;
    return inetAddr(parts[0], parts[1], parts[2], parts[3]);
}

const SOL_SOCKET: c_int = switch (@import("builtin").os.tag) {
    .macos => 0xffff,
    else => 1,
};
const SO_REUSEADDR: c_int = switch (@import("builtin").os.tag) {
    .macos => 4,
    else => 2,
};
const SHUT_RDWR: c_int = switch (@import("builtin").os.tag) {
    .macos => 1,
    else => 2,
};

/// A listening TCP socket bound to an OS-chosen (or given) port.
pub const Listener = struct {
    fd: c_int,
    port: u16,

    /// Bind and listen; port 0 picks a free port (available as `.port`).
    pub fn open(port: u16) Error!Listener {
        ignoreSigpipe();
        const fd = c.socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return error.SocketFailed;

        const one: c_int = 1;
        _ = c.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, @ptrCast(&one), @sizeOf(c_int));

        var addr = sockaddr_in{
            .family = AF_INET,
            .port = htons(port),
            .addr = inetAddr(127, 0, 0, 1), // loopback authority
        };
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(sockaddr_in)) != 0) {
            _ = c.close(fd);
            return error.BindFailed;
        }
        if (c.listen(fd, 16) != 0) {
            _ = c.close(fd);
            return error.ListenFailed;
        }

        var bound: sockaddr_in = undefined;
        var len: c_uint = @sizeOf(sockaddr_in);
        if (c.getsockname(fd, @ptrCast(&bound), &len) != 0) {
            _ = c.close(fd);
            return error.BindFailed;
        }
        return .{ .fd = fd, .port = htons(bound.port) };
    }

    /// Interrupt any blocking accept() on this listener. On Linux,
    /// close() alone leaves a blocked accept() hanging; shutdown()
    /// wakes it with an error on both platforms.
    pub fn shutdown(self: Listener) void {
        _ = c.shutdown(self.fd, SHUT_RDWR);
    }

    pub fn close(self: Listener) void {
        _ = c.close(self.fd);
    }

    /// Accept one blocking connection.
    pub fn accept(self: Listener) Error!Conn {
        ignoreSigpipe();
        const fd = c.accept(self.fd, null, null);
        if (fd < 0) return error.AcceptFailed;
        return .{ .fd = fd };
    }
};

/// A blocking, byte-stream connection.
pub const Conn = struct {
    fd: c_int,

    pub fn open(host: []const u8, port: u16) Error!Conn {
        ignoreSigpipe();
        const addr_val = parseIpv4(host) catch return error.ConnectFailed;
        const fd = c.socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        var addr = sockaddr_in{
            .family = AF_INET,
            .port = htons(port),
            .addr = addr_val,
        };
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(sockaddr_in)) != 0) {
            _ = c.close(fd);
            return error.ConnectFailed;
        }
        return .{ .fd = fd };
    }

    pub fn close(self: Conn) void {
        _ = c.close(self.fd);
    }

    /// Send exactly `bytes.len` bytes.
    pub fn sendAll(self: Conn, bytes: []const u8) Error!void {
        var sent: usize = 0;
        while (sent < bytes.len) {
            const n = c.send(self.fd, bytes.ptr + sent, bytes.len - sent, 0);
            if (n <= 0) return error.Closed;
            sent += @intCast(n);
        }
    }

    /// Receive whatever is available (one recv call) into `buf`;
    /// 0 means the peer closed.
    pub fn recvPart(self: Conn, buf: []u8) Error!usize {
        const n = c.recv(self.fd, buf.ptr, buf.len, 0);
        if (n <= 0) return error.Closed;
        return @intCast(n);
    }

    /// Receive exactly `buf.len` bytes.
    pub fn recvAll(self: Conn, buf: []u8) Error!void {
        var got: usize = 0;
        while (got < buf.len) {
            const n = c.recv(self.fd, buf.ptr + got, buf.len - got, 0);
            if (n <= 0) return error.Closed;
            got += @intCast(n);
        }
    }
};
