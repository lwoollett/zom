//! Schema migration: offline `migrateSchema` (one atomic storage
//! transaction) and online preparation (`migrationShadowStep` then
//! `migrationActivate`) — spec.md "Schema evolution". Database keeps
//! thin delegating methods; the logic lives here.

const std = @import("std");
const Database = @import("database.zig").Database;
const Error = @import("database.zig").Error;
const schema_mod = @import("schema.zig");

const le64 = schema_mod.le64;
const metaU64 = schema_mod.metaU64;
const putMetaRaw = schema_mod.putMetaRaw;

/// Offline schema migration (spec "Schema evolution — P1"). Single
/// atomic storage transaction: intent, record transforms, and epoch
/// activation commit together, so a crash leaves either the old or the
/// new coherent schema (T-27). The database must have no open
/// transactions; old-epoch transactions fail validation at commit.
pub fn migrateSchema(db: *Database, plan: MigrationPlan) Error!void {
    db.mutex.lock();
    defer db.mutex.unlock();

    db.event_log.log("migration_start", "target_epoch={d} steps={d}", .{ plan.new_epoch, plan.steps.len });
    try db.writer.exec("BEGIN IMMEDIATE;");
    var rolled_back = false;
    errdefer if (!rolled_back) {
        db.writer.exec("ROLLBACK;") catch {};
    };

    const current_epoch = try metaU64(db, "schema_epoch") orelse 1;
    if (plan.new_epoch <= current_epoch) return error.SchemaMismatch;

    // Migration scratch: transforms and row copies live here; freed
    // wholesale at the end (no per-row ownership bookkeeping).
    var scratch = std.heap.ArenaAllocator.init(db.allocator);
    defer scratch.deinit();

    for (plan.steps) |step| {
        const sql = try std.fmt.allocPrintSentinel(
            db.allocator,
            "SELECT serial, payload FROM objects WHERE class_id = {d};",
            .{step.class_id},
            0,
        );
        defer db.allocator.free(sql);
        var stmt = try db.writer.prepare(sql);
        defer stmt.finalize();
        var rows: std.ArrayList(struct { serial: u64, payload: []u8 }) = .empty;
        while (try stmt.step() == .row) {
            const payload = scratch.allocator().dupe(u8, stmt.columnBlob(1)) catch return error.OutOfMemory;
            try rows.append(scratch.allocator(), .{
                .serial = @intCast(@max(stmt.columnInt(0), 0)),
                .payload = payload,
            });
        }
        for (rows.items) |row| {
            const new_payload: []const u8 = if (step.transform) |tr|
                tr(scratch.allocator(), row.payload) catch return error.SchemaMismatch
            else
                row.payload;
            var upd = try db.writer.prepare(
                "UPDATE objects SET payload = ?, layout_version = ? WHERE serial = ?;",
            );
            defer upd.finalize();
            try upd.bindBlob(1, new_payload);
            try upd.bindInt(2, @intCast(step.new_layout_version));
            try upd.bindInt(3, @intCast(row.serial));
            _ = try upd.step();
        }
        db.event_log.log("migration_step", "class_id={d} rows={d} layout={d}", .{ step.class_id, rows.items.len, step.new_layout_version });
    }

    const epoch_bytes = le64(plan.new_epoch);
    try putMetaRaw(db, "schema_epoch", &epoch_bytes);

    // Fault injection (T-27): failing at the durability boundary must
    // leave the OLD coherent schema.
    if (db.fault_point == .before_backend_commit) {
        db.event_log.log("fault_injected", "point=migration_before_backend_commit", .{});
        try db.writer.exec("ROLLBACK;");
        rolled_back = true;
        return error.InjectedFault;
    }

    try db.writer.exec("COMMIT;");
    db.schema_epoch = plan.new_epoch;
    db.event_log.log("migration_done", "epoch={d}", .{plan.new_epoch});
}

/// Online migration preparation (spec "P3: online preparation").
///
/// Phase 1 — `migrationShadowStep`: while normal transactions run,
/// transform objects into `migration_shadow` in small write
/// transactions (bounded per call). Shadow rows record the source
/// edition they were computed from.
/// Phase 2 — `migrationActivate`: one atomic storage transaction
/// applies the new epoch, re-transforming any object whose shadow is
/// stale (edition moved) or missing. The database stays available to
/// applications between the phases; activation is the only brief
/// exclusive window, exactly like the offline migration.
pub fn migrationShadowStep(db: *Database, plan: MigrationPlan, max_rows: u32) Error!u64 {
    db.mutex.lock();
    defer db.mutex.unlock();

    var scratch = std.heap.ArenaAllocator.init(db.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    var done: u64 = 0;
    for (plan.steps) |step| {
        // Objects of this class not yet shadowed.
        var stmt = try db.writer.prepare(
            \\SELECT o.serial, o.edition, o.payload FROM objects o
            \\WHERE o.class_id = ? AND NOT EXISTS (
            \\  SELECT 1 FROM migration_shadow s WHERE s.serial = o.serial
            \\) LIMIT ?;
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(step.class_id));
        try stmt.bindInt(2, @intCast(max_rows));

        var rows: std.ArrayList(struct { serial: u64, edition: u64, payload: []u8 }) = .empty;
        while (try stmt.step() == .row) {
            try rows.append(a, .{
                .serial = @intCast(@max(stmt.columnInt(0), 0)),
                .edition = @intCast(@max(stmt.columnInt(1), 0)),
                .payload = a.dupe(u8, stmt.columnBlob(2)) catch return error.OutOfMemory,
            });
        }
        if (rows.items.len == 0) continue;

        try db.writer.exec("BEGIN IMMEDIATE;");
        errdefer db.writer.exec("ROLLBACK;") catch {};
        for (rows.items) |row| {
            const new_payload: []const u8 = if (step.transform) |tr|
                tr(a, row.payload) catch return error.SchemaMismatch
            else
                row.payload;
            var ins = try db.writer.prepare(
                "INSERT OR REPLACE INTO migration_shadow(serial, payload, layout_version, source_edition) VALUES(?, ?, ?, ?);",
            );
            defer ins.finalize();
            try ins.bindInt(1, @intCast(row.serial));
            try ins.bindBlob(2, new_payload);
            try ins.bindInt(3, @intCast(step.new_layout_version));
            try ins.bindInt(4, @intCast(row.edition));
            _ = try ins.step();
            done += 1;
        }
        try db.writer.exec("COMMIT;");
    }
    db.event_log.log("migration_shadow_step", "transformed={d}", .{done});
    return done;
}

/// Phase 2: atomically activate the prepared migration. Shadow rows
/// whose source edition still matches are applied verbatim; objects
/// changed during preparation are re-transformed live. Returns the
/// number of objects written from fresh transforms.
pub fn migrationActivate(db: *Database, plan: MigrationPlan) Error!void {
    db.mutex.lock();
    defer db.mutex.unlock();

    var scratch = std.heap.ArenaAllocator.init(db.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    db.event_log.log("migration_activate_start", "target_epoch={d}", .{plan.new_epoch});
    try db.writer.exec("BEGIN IMMEDIATE;");
    errdefer db.writer.exec("ROLLBACK;") catch {};

    const current_epoch = try metaU64(db, "schema_epoch") orelse 1;
    if (plan.new_epoch <= current_epoch) return error.SchemaMismatch;

    var fresh: u64 = 0;
    for (plan.steps) |step| {
        // Apply fresh shadows.
        {
            var stmt = try db.writer.prepare(
                \\UPDATE objects SET payload = (
                \\    SELECT s.payload FROM migration_shadow s
                \\    WHERE s.serial = objects.serial AND s.source_edition = objects.edition
                \\  ), layout_version = ?
                \\WHERE class_id = ? AND EXISTS (
                \\  SELECT 1 FROM migration_shadow s2
                \\  WHERE s2.serial = objects.serial AND s2.source_edition = objects.edition
                \\);
            );
            defer stmt.finalize();
            try stmt.bindInt(1, @intCast(step.new_layout_version));
            try stmt.bindInt(2, @intCast(step.class_id));
            _ = try stmt.step();
        }
        // Re-transform objects without a fresh shadow (changed during
        // preparation, or never shadowed).
        {
            var stmt = try db.writer.prepare(
                \\SELECT serial, payload FROM objects
                \\WHERE class_id = ? AND layout_version != ?;
            );
            defer stmt.finalize();
            try stmt.bindInt(1, @intCast(step.class_id));
            try stmt.bindInt(2, @intCast(step.new_layout_version));
            var rows: std.ArrayList(struct { serial: u64, payload: []u8 }) = .empty;
            while (try stmt.step() == .row) {
                try rows.append(a, .{
                    .serial = @intCast(@max(stmt.columnInt(0), 0)),
                    .payload = a.dupe(u8, stmt.columnBlob(1)) catch return error.OutOfMemory,
                });
            }
            for (rows.items) |row| {
                const new_payload: []const u8 = if (step.transform) |tr|
                    tr(a, row.payload) catch return error.SchemaMismatch
                else
                    row.payload;
                var upd = try db.writer.prepare(
                    "UPDATE objects SET payload = ?, layout_version = ? WHERE serial = ?;",
                );
                defer upd.finalize();
                try upd.bindBlob(1, new_payload);
                try upd.bindInt(2, @intCast(step.new_layout_version));
                try upd.bindInt(3, @intCast(row.serial));
                _ = try upd.step();
                fresh += 1;
            }
        }
    }

    const epoch_bytes = le64(plan.new_epoch);
    try putMetaRaw(db, "schema_epoch", &epoch_bytes);
    try db.writer.exec("DELETE FROM migration_shadow;");
    try db.writer.exec("COMMIT;");
    db.schema_epoch = plan.new_epoch;
    db.event_log.log("migration_activate_done", "epoch={d} fresh_transforms={d}", .{ plan.new_epoch, fresh });
}

/// One migration step: rewrite one class's records to a new layout
/// version, optionally transforming payloads.
pub const MigrationStep = struct {
    class_id: u64,
    new_layout_version: u32,
    /// Decode/encode the payload; null keeps payload bytes unchanged.
    transform: ?*const fn (alloc: std.mem.Allocator, old_payload: []const u8) anyerror![]const u8 = null,
};

pub const MigrationPlan = struct {
    new_epoch: u64,
    steps: []const MigrationStep,
};
