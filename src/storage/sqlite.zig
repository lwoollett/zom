//! Minimal binding to the vendored, pinned SQLite amalgamation plus a small
//! connection/statement wrapper (spec.md "Storage model — Reference backend").
//!
//! Bindings are hand-written extern declarations against the stable C API;
//! the amalgamation in vendor/sqlite is compiled into the module by build.zig
//! and its version is cross-checked at runtime in Database.open.

const std = @import("std");

pub const sqlite3 = opaque {};
pub const sqlite3_stmt = opaque {};

pub const SQLITE_OK: c_int = 0;
pub const SQLITE_BUSY: c_int = 5;
pub const SQLITE_ROW: c_int = 100;
pub const SQLITE_DONE: c_int = 101;

const SQLITE_OPEN_READWRITE: c_int = 0x00000002;
const SQLITE_OPEN_CREATE: c_int = 0x00000004;
const SQLITE_OPEN_FULLMUTEX: c_int = 0x00010000;

const SQLITE_NULL: c_int = 5;

const Destructor = ?*const fn (?*anyopaque) callconv(.c) void;

extern fn sqlite3_libversion() [*:0]const u8;
extern fn sqlite3_open_v2(filename: [*:0]const u8, ppDb: *?*sqlite3, flags: c_int, zVfs: ?[*:0]const u8) c_int;
extern fn sqlite3_close_v2(db: ?*sqlite3) c_int;
extern fn sqlite3_exec(db: ?*sqlite3, sql: [*:0]const u8, callback: ?*const anyopaque, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
extern fn sqlite3_prepare_v2(db: ?*sqlite3, zSql: [*]const u8, nByte: c_int, ppStmt: *?*sqlite3_stmt, pzTail: ?*?[*]const u8) c_int;
extern fn sqlite3_step(stmt: ?*sqlite3_stmt) c_int;
extern fn sqlite3_reset(stmt: ?*sqlite3_stmt) c_int;
extern fn sqlite3_clear_bindings(stmt: ?*sqlite3_stmt) c_int;
extern fn sqlite3_finalize(stmt: ?*sqlite3_stmt) c_int;
extern fn sqlite3_bind_int64(stmt: ?*sqlite3_stmt, idx: c_int, value: i64) c_int;
extern fn sqlite3_bind_blob(stmt: ?*sqlite3_stmt, idx: c_int, value: ?*const anyopaque, n: c_int, destructor: Destructor) c_int;
extern fn sqlite3_bind_text(stmt: ?*sqlite3_stmt, idx: c_int, value: [*]const u8, n: c_int, destructor: Destructor) c_int;
extern fn sqlite3_column_int64(stmt: ?*sqlite3_stmt, col: c_int) i64;
extern fn sqlite3_column_type(stmt: ?*sqlite3_stmt, col: c_int) c_int;
extern fn sqlite3_column_blob(stmt: ?*sqlite3_stmt, col: c_int) ?*const anyopaque;
extern fn sqlite3_column_bytes(stmt: ?*sqlite3_stmt, col: c_int) c_int;
extern fn sqlite3_errmsg(db: ?*sqlite3) [*:0]const u8;
extern fn sqlite3_busy_timeout(db: ?*sqlite3, ms: c_int) c_int;

pub const Error = error{StorageError};

pub fn libVersionString() []const u8 {
    return std.mem.sliceTo(sqlite3_libversion(), 0);
}

pub const StepResult = enum { row, done };

pub const Conn = struct {
    handle: *sqlite3,

    pub fn open(path: [:0]const u8) Error!Conn {
        var h: ?*sqlite3 = null;
        const flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX;
        if (sqlite3_open_v2(path.ptr, &h, flags, null) != SQLITE_OK) {
            if (h) |opened| _ = sqlite3_close_v2(opened);
            return error.StorageError;
        }
        const conn = Conn{ .handle = h.? };
        _ = sqlite3_busy_timeout(conn.handle, 5000);
        return conn;
    }

    pub fn close(self: Conn) void {
        _ = sqlite3_close_v2(self.handle);
    }

    pub fn exec(self: Conn, sql: [:0]const u8) Error!void {
        if (sqlite3_exec(self.handle, sql.ptr, null, null, null) != SQLITE_OK) {
            logErr(self);
            return error.StorageError;
        }
    }

    pub fn prepare(self: Conn, sql: []const u8) Error!Stmt {
        var stmt: ?*sqlite3_stmt = null;
        if (sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len), &stmt, null) != SQLITE_OK) {
            logErr(self);
            return error.StorageError;
        }
        return .{ .handle = stmt.? };
    }

    fn logErr(self: Conn) void {
        std.log.scoped(.zom_sqlite).err("sqlite error: {s}", .{self.errmsg()});
    }

    pub fn errmsg(self: Conn) []const u8 {
        return std.mem.sliceTo(sqlite3_errmsg(self.handle), 0);
    }
};

pub const Stmt = struct {
    handle: *sqlite3_stmt,

    pub fn finalize(self: Stmt) void {
        _ = sqlite3_finalize(self.handle);
    }

    pub fn reset(self: Stmt) void {
        _ = sqlite3_reset(self.handle);
    }

    /// Reset and clear parameter bindings: ready the statement for reuse.
    pub fn resetForReuse(self: Stmt) void {
        _ = sqlite3_reset(self.handle);
        _ = sqlite3_clear_bindings(self.handle);
    }

    pub fn bindInt(self: Stmt, idx: c_int, value: i64) Error!void {
        if (sqlite3_bind_int64(self.handle, idx, value) != SQLITE_OK) return error.StorageError;
    }

    /// Bind a blob with SQLITE_STATIC semantics: SQLite keeps the pointer
    /// (no copy). The caller MUST keep `data` alive until the statement is
    /// stepped, reset, or finalized. Every call site in this codebase steps
    /// immediately within the scope that owns the buffer.
    pub fn bindBlob(self: Stmt, idx: c_int, data: []const u8) Error!void {
        const ptr: ?*const anyopaque = if (data.len == 0) @ptrCast(&empty) else @ptrCast(data.ptr);
        if (sqlite3_bind_blob(self.handle, idx, ptr, @intCast(data.len), null) != SQLITE_OK) {
            return error.StorageError;
        }
    }

    var empty: [1]u8 = .{0};

    /// Bind a UTF-8 string with SQLITE_STATIC semantics (see bindBlob).
    pub fn bindText(self: Stmt, idx: c_int, data: []const u8) Error!void {
        if (sqlite3_bind_text(self.handle, idx, data.ptr, @intCast(data.len), null) != SQLITE_OK) {
            return error.StorageError;
        }
    }

    pub fn step(self: Stmt) Error!StepResult {
        return switch (sqlite3_step(self.handle)) {
            SQLITE_ROW => .row,
            SQLITE_DONE => .done,
            else => error.StorageError,
        };
    }

    pub fn columnInt(self: Stmt, col: c_int) i64 {
        return sqlite3_column_int64(self.handle, col);
    }

    pub fn columnIsNull(self: Stmt, col: c_int) bool {
        return sqlite3_column_type(self.handle, col) == SQLITE_NULL;
    }

    pub fn columnBlob(self: Stmt, col: c_int) []const u8 {
        if (sqlite3_column_type(self.handle, col) == SQLITE_NULL) return &.{};
        const ptr = sqlite3_column_blob(self.handle, col) orelse return &.{};
        const len: usize = @intCast(sqlite3_column_bytes(self.handle, col));
        return @as([*]const u8, @ptrCast(ptr))[0..len];
    }
};
