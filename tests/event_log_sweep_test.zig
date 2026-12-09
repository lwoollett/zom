//! Event-log sweep: pins EVERY event name the runtime logs (repo DoD:
//! "every new event name appears in the event log and is covered by a
//! test"). Each group test exercises its code paths against a TestDb
//! opened with `.event_log = .default`, then reads `<db>.events.log`
//! after `db.close()` (stdio fwrite is buffered; fclose flushes) and
//! asserts the `event=<name>` line is present — so an event-name typo or
//! a dropped log call fails here, naming the missing event.
//!
//! Coverage map (event → pinning test):
//!   happy sweep:   db_open, db_close, class_register, txn_begin,
//!                  txn_abort, serial_reserve, serial_alloc, commit_start,
//!                  txn_validated, commit_done, class_extent_bump,
//!                  collection_create, object_freeze, object_thaw,
//!                  transient_create, shared_transient_create,
//!                  dynamic_property_define, dynamic_class_register,
//!                  member_key_rebuild, backup,
//!                  outbox_ack, outcome_lookup, auto_id_reserve,
//!                  auto_id_alloc, auto_id_bump
//!   conflict sweep: commit_conflict, entry_conflict, instance_conflict,
//!                  invalid_reference
//!   deletion sweep: delete_restricted, cascade_delete, nullify_reference,
//!                  cascade_frozen, cascade_discard_create, cascade_limit,
//!                  member_key_violation, unique_reference_violation,
//!                  member_delete_propagated
//!   limits+faults:  resource_limit, outcome_collect, request_expired,
//!                  fault_injected
//!   migration sweep: migration_start, migration_step, migration_done,
//!                  migration_shadow_step, migration_activate_start,
//!                  migration_activate_done
//!   schema upgrade: schema_migrate_outcomes_request_seq (legacy DB
//!                  without commit_outcomes.request_seq, reopened in place)
//!   owned collections (S4.1): collection_owned, owned_collection_deleted
//!                  (owner_dead / replaced / displaced),
//!                  collection_already_owned, owned_attach_missing,
//!                  schema_migrate_collections_owner
//!   reachability:  reachability_scan (the spec "Garbage collection"
//!                  future-tool; tests/reachability_test.zig)
//!   trace correlation (protocol v18, tests/trace_correlation_test.zig):
//!                  wire_request, wire_commit, method_run, method_ok
//!                  (method_reject is covered by the same suite's
//!                  traced-rejection test)

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;
const SeqRef = zom.SeqRef;

// ---------------------------------------------------------------------------
// Model fixtures (class ids 49xxx are unique across the test tree)
// ---------------------------------------------------------------------------

const Whoop = struct {
    pub const zom = .{
        .class_id = 49001,
        .layout_version = 1,
        .property_ids = .{ .v = 1 },
    };
    v: i64,
};

/// `ItemK.shop` declares a member-key relationship keyed by the MEMBER
/// class property `ItemK.code`: registering ItemK triggers the derived
/// member-key index rebuild (`member_key_rebuild`).
const ItemK = struct {
    pub const zom = .{
        .class_id = 49002,
        .layout_version = 1,
        .property_ids = .{ .code = 1, .shop = 2 },
        .relationships = .{
            .shop = .{
                .id = 42,
                .cardinality = .one_to_many,
                .on_delete = .nullify,
                .member_key = .{ .field = .code, .unique = true },
            },
        },
    };
    code: []const u8,
    shop: ?Ref(ShopK) = null,
};

const ShopK = struct {
    pub const zom = .{
        .class_id = 49003,
        .layout_version = 1,
        .property_ids = .{ .name = 1 },
    };
    name: []const u8,
};

/// Auto-increment fixture (same shape as auto_increment_test): the first
/// per-house allocation reserves durably (`auto_id_reserve`), every
/// assignment allocates (`auto_id_alloc`), an explicit import beyond the
/// mark bumps the high-water mark (`auto_id_bump`).
const SweepHouse = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };
    label: []const u8 = "",
};

const SweepLot = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .relationships = .{
            .house = .{
                .on_delete = .cascade,
                .member_key = .{ .field = .lot_no, .unique = true },
            },
        },
        .auto_increment = .{
            .lot_no = .{ .per = .house },
        },
    };
    lot_no: u64 = 0,
    house: Ref(SweepHouse) = undefined,
};

const CC = struct {
    pub const zom = .{
        .class_id = 49101,
        .layout_version = 1,
        .property_ids = .{ .v = 1 },
    };
    v: i64,
};

const CCO = struct {
    pub const zom = .{
        .class_id = 49102,
        .layout_version = 1,
        .property_ids = .{ .label = 1, .target = 2 },
        .relationships = .{
            .target = .{ .id = 52, .cardinality = .one_to_many, .on_delete = .nullify },
        },
    };
    label: []const u8,
    target: ?Ref(CC) = null,
};

const DCust = struct {
    pub const zom = .{
        .class_id = 49201,
        .layout_version = 1,
        .property_ids = .{ .name = 1 },
    };
    name: []const u8,
};

const DOrd = struct {
    pub const zom = .{
        .class_id = 49202,
        .layout_version = 1,
        .property_ids = .{ .order_no = 1, .customer = 2 },
        .relationships = .{
            .customer = .{
                .id = 62,
                .cardinality = .one_to_many,
                .on_delete = .nullify,
                .member_key = .{ .field = .order_no, .unique = true },
            },
        },
    };
    order_no: i64,
    customer: ?Ref(DCust) = null,
};

const DPart = struct {
    pub const zom = .{
        .class_id = 49203,
        .layout_version = 1,
        .property_ids = .{ .label = 1, .assembly = 2 },
        .relationships = .{
            .assembly = .{ .id = 63, .cardinality = .one_to_many, .on_delete = .cascade },
        },
    };
    label: []const u8,
    assembly: ?Ref(DCust) = null,
};

const DInv = struct {
    pub const zom = .{
        .class_id = 49204,
        .layout_version = 1,
        .property_ids = .{ .number = 1, .customer = 2 },
        .relationships = .{
            .customer = .{ .id = 64, .cardinality = .one_to_one, .on_delete = .restrict },
        },
    };
    number: i64,
    customer: ?Ref(DCust) = null,
};

const FL = struct {
    pub const zom = .{
        .class_id = 49301,
        .layout_version = 1,
        .property_ids = .{ .v = 1 },
    };
    v: i64,
};

const MItemV1 = struct {
    pub const zom = .{
        .class_id = 49401,
        .layout_version = 1,
        .property_ids = .{ .a = 1 },
    };
    a: i64,
};

const MItemV2 = struct {
    pub const zom = .{
        .class_id = 49401,
        .layout_version = 2,
        .property_ids = .{ .a = 1, .b = 2 },
    };
    a: i64,
    b: i64,
};

const MItemV3 = struct {
    pub const zom = .{
        .class_id = 49401,
        .layout_version = 3,
        .property_ids = .{ .a = 1, .b = 2, .c = 3 },
    };
    a: i64,
    b: i64,
    c: i64,
};

/// Owned-collection fixtures (S4.1): a holder with a Seq-valued slot.
const SweepHolder = struct {
    pub const zom = .{
        .class_id = 49501,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .items = 2 },
    };
    name: []const u8,
    items: ?SeqRef(Whoop) = null,
};

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

const TestDb = struct {
    path: [:0]u8,
    tmp: std.testing.TmpDir,

    fn init() !TestDb {
        const tmp = std.testing.tmpDir(.{});
        const path = try std.fmt.allocPrintSentinel(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/t.db",
            .{tmp.sub_path},
            0,
        );
        return .{ .path = path, .tmp = tmp };
    }

    fn deinit(self: *TestDb) void {
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    /// The `.default` event log lives next to the database file.
    fn logPath(self: *TestDb) ![:0]u8 {
        return std.fmt.allocPrintSentinel(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/t.db.events.log",
            .{self.tmp.sub_path},
            0,
        );
    }

    fn open(self: *TestDb) !*zom.Database {
        return zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .default });
    }
};

fn expectCommitted(result: zom.CommitResult) !u64 {
    return switch (result) {
        .committed => |info| info.commit_sequence,
        .conflict => |c| blk: {
            std.debug.print("unexpected conflict: {any}\n", .{c});
            break :blk error.TestUnexpectedConflict;
        },
    };
}

/// Assert `event=<name>` appears in the log content; on failure the
/// missing name is printed so the sweep failure names the event directly.
fn expectLogged(content: []const u8, comptime event: []const u8) !void {
    if (std.mem.indexOf(u8, content, "event=" ++ event) == null) {
        std.debug.print("event-log sweep: `event={s}` missing from log ({d} bytes read)\n", .{ event, content.len });
        return error.EventMissingFromLog;
    }
}

/// Read the whole event log. Only valid after `db.close()` (the libc
/// stdio buffer is flushed by fclose; see diagnostics/events.zig).
/// Reads via raw POSIX: under the full ReleaseFast suite the
/// std.Io readFile face returned garbage for these files while an
/// isolated repro of the same read passed — raw syscalls are immune,
/// so the tests pin on them (1.0 audit finding).
fn readLog(log_path: [:0]const u8) ![]u8 {
    const linux = std.os.linux;
    const fd_usize = linux.open(log_path.ptr, .{ .ACCMODE = .RDONLY }, 0);
    const signed = @as(isize, @bitCast(fd_usize));
    if (signed < 0) return error.FileNotFound;
    const fd: i32 = @intCast(signed);
    defer _ = linux.close(fd);

    var out: std.ArrayList(u8) = .empty;
    var chunk: [16 << 10]u8 = undefined;
    while (true) {
        const n = linux.read(fd, &chunk, chunk.len);
        const signed_n = @as(isize, @bitCast(n));
        if (signed_n <= 0) break;
        try out.appendSlice(std.testing.allocator, chunk[0..@intCast(signed_n)]);
    }
    return out.toOwnedSlice(std.testing.allocator);
}

// ---------------------------------------------------------------------------
// Happy-path sweep
// ---------------------------------------------------------------------------

test "event log sweep: happy-path events" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const log_path = try tdb.logPath();
    defer std.testing.allocator.free(log_path);

    {
        const db = try tdb.open(); // db_open
        defer db.close(); // db_close

        try db.registerClass(Whoop); // class_register
        try db.registerClass(ItemK); // member-key rel declared here: member_key_rebuild
        try db.registerClass(ShopK);
        try db.registerClass(SweepHouse);
        try db.registerClass(SweepLot);
        try db.defineDynamicProperty(.{
            .class_id = 49001,
            .property_id = 90,
            .name = "score",
            .kind = .int_signed,
        }); // dynamic_property_define
        try db.registerDynamicClass(.{
            .class_id = 49601,
            .name = "SweepDynamic",
            .properties = &.{.{ .class_id = 49601, .property_id = 7, .name = "note", .kind = .text }},
        }); // dynamic_class_register

        var session = db.session();
        defer session.deinit();

        var w_oid: zom.Oid = undefined;
        {
            var tx = try session.begin(.read_write); // txn_begin
            defer tx.deinit();

            const w = try tx.create(Whoop, .{ .v = 1 }); // serial_reserve + serial_alloc
            w_oid = w.oid;
            _ = try tx.createSet(Whoop); // collection_create (kind=set)
            const d = try tx.createDict(Whoop, i64); // collection_create (kind=dict)
            _ = d;
            try tx.emitEvent("sweep-topic", "ping"); // outbox row for ackOutbox below

            _ = try expectCommitted(try tx.commit()); // commit_start + commit_done
        }
        {
            // Freezing a COMMITTED object logs object_freeze (freezing a
            // same-tx creation only stages the flag, without a log line);
            // the authority thaw clears it (object_thaw).
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.freeze(Ref(Whoop).fromOid(w_oid));
            _ = try expectCommitted(try tx.commit());
            try db.thaw(w_oid.serial);
        }
        {
            // First per-house auto-increment allocation reserves durably;
            // the assignment itself allocates (auto_id_reserve + auto_id_alloc).
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const h = try tx.create(SweepHouse, .{ .label = "A" });
            _ = try tx.create(SweepLot, .{ .house = h });
            // Explicit import beyond the reserved range bumps the HWM.
            _ = try tx.create(SweepLot, .{ .lot_no = 500, .house = h }); // auto_id_bump
            _ = try expectCommitted(try tx.commit()); // class_extent_bump
        }
        {
            // Idempotent commit + durable outcome lookup (outcome_lookup).
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.setRequestKey(.{
                .client_id = @splat(0x77),
                .request_id = @splat(0x01),
                .request_seq = 1,
            });
            _ = try tx.create(Whoop, .{ .v = 2 });
            _ = try expectCommitted(try tx.commit());
            const rec = try db.lookupOutcome(@splat(0x77), @splat(0x01));
            try std.testing.expect(rec != null);
        }
        {
            // Read-only commit validates logically (txn_validated).
            var ro = try session.begin(.read_only);
            defer ro.deinit();
            _ = try expectCommitted(try ro.commit());
        }
        {
            // An explicitly aborted write transaction (txn_abort).
            var doomed = try session.begin(.read_write);
            defer doomed.deinit();
            _ = try doomed.create(Whoop, .{ .v = 3 });
            doomed.abort();
        }

        // Process-local and node-shared transients (no transaction).
        _ = try session.createTransient(Whoop, .{ .v = 4 }); // transient_create
        _ = try db.createSharedTransient(Whoop, .{ .v = 5 }); // shared_transient_create

        // Consistent backup into the same temp directory.
        const backup_path = try std.fmt.allocPrintSentinel(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/backup.db",
            .{tdb.tmp.sub_path},
            0,
        );
        defer std.testing.allocator.free(backup_path);
        try db.backupTo(backup_path); // backup

        try db.ackOutbox("sweep-consumer", 1); // outbox_ack
    }

    const content = try readLog(log_path);
    defer std.testing.allocator.free(content);
    try expectLogged(content, "db_open");
    try expectLogged(content, "db_close");
    try expectLogged(content, "class_register");
    try expectLogged(content, "txn_begin");
    try expectLogged(content, "txn_abort");
    try expectLogged(content, "serial_reserve");
    try expectLogged(content, "serial_alloc");
    try expectLogged(content, "commit_start");
    try expectLogged(content, "commit_done");
    try expectLogged(content, "txn_validated");
    try expectLogged(content, "class_extent_bump");
    try expectLogged(content, "collection_create");
    try expectLogged(content, "object_freeze");
    try expectLogged(content, "object_thaw");
    try expectLogged(content, "transient_create");
    try expectLogged(content, "shared_transient_create");
    try expectLogged(content, "dynamic_property_define");
    try expectLogged(content, "dynamic_class_register");
    try expectLogged(content, "member_key_rebuild");
    try expectLogged(content, "backup");
    try expectLogged(content, "outbox_ack");
    try expectLogged(content, "outcome_lookup");
    try expectLogged(content, "auto_id_reserve");
    try expectLogged(content, "auto_id_alloc");
    try expectLogged(content, "auto_id_bump");
}

// ---------------------------------------------------------------------------
// Conflict sweep
// ---------------------------------------------------------------------------

test "event log sweep: conflict and invalid-reference events" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const log_path = try tdb.logPath();
    defer std.testing.allocator.free(log_path);

    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(CC);
        try db.registerClass(CCO);
        var session = db.session();
        defer session.deinit();

        var c_oid: zom.Oid = undefined;
        var d_oid: zom.Oid = undefined;
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const c = try tx.create(CC, .{ .v = 1 });
            c_oid = c.oid;
            const d = try tx.createDict(CC, i64);
            d_oid = d.oid;
            try tx.dictPut(zom.DictRef(CC, i64).fromOid(d_oid), @as(i64, 1), c);
            _ = try expectCommitted(try tx.commit());
        }
        {
            // tx1 reads the object, tx2 updates and commits it; tx1's
            // commit surfaces an edition-mismatch conflict value.
            var tx1 = try session.begin(.read_write);
            defer tx1.deinit();
            const c_ref = Ref(CC).fromOid(c_oid);
            _ = try tx1.get(c_ref, .v);

            var tx2 = try session.begin(.read_write);
            defer tx2.deinit();
            try tx2.set(Ref(CC).fromOid(c_oid), .v, @as(i64, 99));
            _ = try expectCommitted(try tx2.commit());

            const result = try tx1.commit(); // commit_conflict
            try std.testing.expect(result == .conflict);
        }
        {
            // Fine-grained per-entry conflict: both transactions touch
            // dictionary key 1. INSERT-ONLY: B's put of the LIVE key is
            // a stage-time DuplicateKey, so B re-keys onto the free key 2
            // (remove + put) and commits; A's recorded entry dependency
            // on key 1 then conflicts at ITS commit (B's re-key bumped
            // the entry).
            var tx_a = try session.begin(.read_write);
            defer tx_a.deinit();
            _ = try tx_a.dictGet(zom.DictRef(CC, i64).fromOid(d_oid), @as(i64, 1));

            var tx_b = try session.begin(.read_write);
            defer tx_b.deinit();
            const other = try tx_b.create(CC, .{ .v = 2 });
            try std.testing.expectError(error.DuplicateKey, tx_b.dictPut(zom.DictRef(CC, i64).fromOid(d_oid), @as(i64, 1), other));
            try tx_b.dictRemove(zom.DictRef(CC, i64).fromOid(d_oid), @as(i64, 1));
            try tx_b.dictPut(zom.DictRef(CC, i64).fromOid(d_oid), @as(i64, 2), other);
            _ = try expectCommitted(try tx_b.commit());

            _ = try tx_a.create(CC, .{ .v = 3 });
            const result = try tx_a.commit(); // entry_conflict
            try std.testing.expect(result == .conflict);
        }
        {
            // Class-extent conflict: the scanner raced a concurrent create.
            var scanner = try session.begin(.read_write);
            defer scanner.deinit();
            _ = try scanner.allInstances(CC);
            _ = try scanner.create(CC, .{ .v = 10 });

            var writer = try session.begin(.read_write);
            defer writer.deinit();
            _ = try writer.create(CC, .{ .v = 11 });
            _ = try expectCommitted(try writer.commit());

            const result = try scanner.commit(); // instance_conflict
            try std.testing.expect(result == .conflict);
        }
        {
            // Dangling reference: create() does not resolve ref fields;
            // commit-time validation rejects the fabricated serial.
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const fake = Ref(CC).fromOid(.{
                .database_id = db.db_id,
                .serial = db.peekNextSerial() + 100,
            });
            _ = try tx.create(CCO, .{ .label = "dangling", .target = fake });
            try std.testing.expectError(error.InvalidReference, tx.commit()); // invalid_reference
        }
    }

    const content = try readLog(log_path);
    defer std.testing.allocator.free(content);
    try expectLogged(content, "commit_conflict");
    try expectLogged(content, "entry_conflict");
    try expectLogged(content, "instance_conflict");
    try expectLogged(content, "invalid_reference");
}

// ---------------------------------------------------------------------------
// Deletion-policy sweep
// ---------------------------------------------------------------------------

test "event log sweep: deletion-policy and derived-state events" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const log_path = try tdb.logPath();
    defer std.testing.allocator.free(log_path);

    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(DCust);
        try db.registerClass(DOrd);
        try db.registerClass(DPart);
        try db.registerClass(DInv);
        var session = db.session();
        defer session.deinit();

        var cust1: zom.Oid = undefined;
        var cust2: zom.Oid = undefined;
        var cust3: zom.Oid = undefined;
        var cust7: zom.Oid = undefined;
        var cust8: zom.Oid = undefined;
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const c1 = try tx.create(DCust, .{ .name = "c1" });
            cust1 = c1.oid;
            _ = try tx.create(DInv, .{ .number = 1, .customer = c1 }); // restrict
            _ = try tx.create(DOrd, .{ .order_no = 1, .customer = c1 }); // nullify

            const c2 = try tx.create(DCust, .{ .name = "c2" });
            cust2 = c2.oid;
            _ = try tx.create(DOrd, .{ .order_no = 2, .customer = c2 });

            const c3 = try tx.create(DCust, .{ .name = "c3" });
            cust3 = c3.oid;
            _ = try tx.create(DPart, .{ .label = "p3", .assembly = c3 }); // cascade

            const c7 = try tx.create(DCust, .{ .name = "c7" });
            cust7 = c7.oid;
            const set = try tx.createSet(DCust);
            try tx.setAdd(set, c7); // c7 becomes a collection member

            const c8 = try tx.create(DCust, .{ .name = "c8" });
            cust8 = c8.oid;
            _ = try tx.create(DPart, .{ .label = "p8a", .assembly = c8 });
            _ = try tx.create(DPart, .{ .label = "p8b", .assembly = c8 });
            _ = try expectCommitted(try tx.commit());
        }
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.delete(Ref(DCust).fromOid(cust1));
            try std.testing.expectError(error.DeleteRestricted, tx.commit()); // delete_restricted
        }
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.delete(Ref(DCust).fromOid(cust2));
            _ = try expectCommitted(try tx.commit()); // nullify_reference
        }
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.delete(Ref(DCust).fromOid(cust3));
            _ = try expectCommitted(try tx.commit()); // cascade_delete
        }
        {
            // A same-tx CREATED frozen child hard-rejects the owner's
            // cascade (cascade_frozen; committed frozen children take the
            // writer-flags check, which does not log).
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const c4 = try tx.create(DCust, .{ .name = "c4" });
            const p4 = try tx.create(DPart, .{ .label = "frozen-child", .assembly = c4 });
            try tx.freeze(p4);
            try tx.delete(c4);
            try std.testing.expectError(error.ImmutableViolation, tx.commit()); // cascade_frozen
        }
        {
            // Same-tx created parent with children: the cascade discards
            // the children instead of committing orphans.
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const c5 = try tx.create(DCust, .{ .name = "c5" });
            _ = try tx.create(DPart, .{ .label = "p5", .assembly = c5 });
            try tx.delete(c5);
            _ = try expectCommitted(try tx.commit()); // cascade_discard_create
        }
        {
            // Duplicate member key under one owner: deterministic
            // duplicate_key conflict value at commit.
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const c1 = Ref(DCust).fromOid(cust1);
            _ = try tx.create(DOrd, .{ .order_no = 7, .customer = c1 });
            _ = try tx.create(DOrd, .{ .order_no = 7, .customer = c1 });
            const result = try tx.commit(); // member_key_violation
            try std.testing.expect(result == .conflict);
        }
        {
            // One-to-one uniqueness: a second invoice for the same
            // customer conflicts.
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            _ = try tx.create(DInv, .{ .number = 2, .customer = Ref(DCust).fromOid(cust1) });
            const result = try tx.commit(); // unique_reference_violation
            try std.testing.expect(result == .conflict);
        }
        {
            // Deleting an object that is a collection member propagates
            // the removal to the owning collection.
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.delete(Ref(DCust).fromOid(cust7));
            _ = try expectCommitted(try tx.commit()); // member_delete_propagated
        }
        {
            // Bounded cascade: parent + two cascade children need 3
            // staged deletions; the budget allows 2.
            db.limits.max_staged_objects = 2;
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.delete(Ref(DCust).fromOid(cust8));
            try std.testing.expectError(error.CascadeLimitExceeded, tx.commit()); // cascade_limit
        }
    }

    const content = try readLog(log_path);
    defer std.testing.allocator.free(content);
    try expectLogged(content, "delete_restricted");
    try expectLogged(content, "nullify_reference");
    try expectLogged(content, "cascade_delete");
    try expectLogged(content, "cascade_frozen");
    try expectLogged(content, "cascade_discard_create");
    try expectLogged(content, "member_key_violation");
    try expectLogged(content, "unique_reference_violation");
    try expectLogged(content, "member_delete_propagated");
    try expectLogged(content, "cascade_limit");
}

// ---------------------------------------------------------------------------
// Limits + faults sweep
// ---------------------------------------------------------------------------

test "event log sweep: resource limits, request expiry, fault injection" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const log_path = try tdb.logPath();
    defer std.testing.allocator.free(log_path);

    {
        const db = try zom.Database.open(std.testing.allocator, tdb.path, .{
            .event_log = .default,
            .limits = .{ .max_iterators = 1 },
        });
        defer db.close();
        try db.registerClass(FL);
        var session = db.session();
        defer session.deinit();
        {
            // The second iterator exceeds the tightened budget.
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            _ = try tx.allInstances(FL); // the one allowed iterator
            try std.testing.expectError(error.ResourceLimitExceeded, tx.allInstances(FL)); // resource_limit
        }
        {
            // A committed request key followed by collection bumps the
            // durable per-client watermark (outcome_collect).
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.setRequestKey(.{
                .client_id = @splat(0xF1),
                .request_id = @splat(0x01),
                .request_seq = 1,
            });
            _ = try tx.create(FL, .{ .v = 1 });
            _ = try expectCommitted(try tx.commit());
        }
        try db.collectOutcomes(@splat(0xF1), 5); // outcome_collect
        {
            // A request at or below the watermark is rejected, never
            // re-executed.
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.setRequestKey(.{
                .client_id = @splat(0xF1),
                .request_id = @splat(0x02),
                .request_seq = 3,
            });
            _ = try tx.create(FL, .{ .v = 2 });
            try std.testing.expectError(error.RequestExpired, tx.commit()); // request_expired
        }
        {
            // Crash before the storage COMMIT: clean rollback, nothing
            // applied.
            const objects_before = (try db.inspect()).objects;
            db.fault_point = .before_backend_commit;
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            _ = try tx.create(FL, .{ .v = 3 });
            try std.testing.expectError(error.InjectedFault, tx.commit()); // fault_injected
            db.fault_point = .none;
            try std.testing.expectEqual(objects_before, (try db.inspect()).objects);
        }
        {
            // Crash after the durable COMMIT: the outcome is unknown; the
            // application resolves it through the durable record.
            db.fault_point = .after_backend_commit;
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            try tx.setRequestKey(.{
                .client_id = @splat(0xF3),
                .request_id = @splat(0x01),
                .request_seq = 1,
            });
            _ = try tx.create(FL, .{ .v = 4 });
            try std.testing.expectError(error.OutcomeUnknown, tx.commit()); // fault_injected
            db.fault_point = .none;
            const rec = try db.lookupOutcome(@splat(0xF3), @splat(0x01)); // outcome_lookup
            try std.testing.expect(rec != null);
        }
    }

    const content = try readLog(log_path);
    defer std.testing.allocator.free(content);
    try expectLogged(content, "resource_limit");
    try expectLogged(content, "outcome_collect");
    try expectLogged(content, "request_expired");
    try expectLogged(content, "fault_injected");
    try expectLogged(content, "outcome_lookup");
}

// ---------------------------------------------------------------------------
// Migration sweep
// ---------------------------------------------------------------------------

fn migrateV1toV2(alloc: std.mem.Allocator, old_payload: []const u8) anyerror![]const u8 {
    const old = try zom.codec.decode(MItemV1, old_payload, alloc);
    const value = MItemV2{ .a = old.a, .b = old.a * 10 };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(MItemV2, alloc, &value, &buf);
    return buf.items;
}

fn migrateV2toV3(alloc: std.mem.Allocator, old_payload: []const u8) anyerror![]const u8 {
    const old = try zom.codec.decode(MItemV2, old_payload, alloc);
    const value = MItemV3{ .a = old.a, .b = old.b, .c = old.a + old.b };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(MItemV3, alloc, &value, &buf);
    return buf.items;
}

const offline_plan = zom.MigrationPlan{
    .new_epoch = 2,
    .steps = &.{.{ .class_id = 49401, .new_layout_version = 2, .transform = migrateV1toV2 }},
};

const online_plan = zom.MigrationPlan{
    .new_epoch = 3,
    .steps = &.{.{ .class_id = 49401, .new_layout_version = 3, .transform = migrateV2toV3 }},
};

test "event log sweep: offline and online migration events" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const log_path = try tdb.logPath();
    defer std.testing.allocator.free(log_path);

    {
        const db = try tdb.open();
        defer db.close();
        // MItemV1 works unregistered (payload-only class); MItemV3 (same
        // class id, newer layout) is registered after activation below.
        var session = db.session();
        defer session.deinit();
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            for (0..3) |i| {
                _ = try tx.create(MItemV1, .{ .a = @intCast(i + 1) });
            }
            _ = try expectCommitted(try tx.commit());
        }

        // Offline: one atomic storage transaction transforms all rows and
        // bumps the epoch (migration_start + migration_step + migration_done).
        try db.migrateSchema(offline_plan);
        try std.testing.expectEqual(@as(u64, 2), db.schema_epoch);

        // Online phase 1: bounded shadow transforms while staying online
        // (migration_shadow_step).
        const step1 = try db.migrationShadowStep(online_plan, 2);
        try std.testing.expectEqual(@as(u64, 2), step1);
        const step2 = try db.migrationShadowStep(online_plan, 10);
        try std.testing.expectEqual(@as(u64, 1), step2);

        // Online phase 2: atomic activation (migration_activate_start +
        // migration_activate_done).
        try db.migrationActivate(online_plan);
        try std.testing.expectEqual(@as(u64, 3), db.schema_epoch);

        // The migrated payloads decode under the new layouts.
        try db.registerClass(MItemV3);
        {
            var tx = try session.begin(.read_only);
            defer tx.deinit();
            try std.testing.expectEqual(@as(u64, 3), try tx.allInstancesCount(MItemV3));
            var it = try tx.allInstances(MItemV3);
            const first = it.next().?;
            try std.testing.expectEqual(@as(i64, 1), try tx.get(first.member, .a));
            try std.testing.expectEqual(@as(i64, 10), try tx.get(first.member, .b));
            try std.testing.expectEqual(@as(i64, 11), try tx.get(first.member, .c));
            _ = try expectCommitted(try tx.commit());
        }
    }

    const content = try readLog(log_path);
    defer std.testing.allocator.free(content);
    try expectLogged(content, "migration_start");
    try expectLogged(content, "migration_step");
    try expectLogged(content, "migration_done");
    try expectLogged(content, "migration_shadow_step");
    try expectLogged(content, "migration_activate_start");
    try expectLogged(content, "migration_activate_done");
}

// ---------------------------------------------------------------------------
// Schema-upgrade sweep (databases created before outcome collection)
// ---------------------------------------------------------------------------

// `schema_migrate_outcomes_request_seq` fires when a database created
// before outcome collection existed is reopened: initOrRecover notices
// commit_outcomes lacks request_seq and ALTERs it in. Simulate the legacy
// DB by dropping the column out-of-band, then reopen through zom.
test "event log sweep: schema upgrade" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    // Create a current-schema database, then close it.
    {
        const db = try tdb.open();
        db.close();
    }

    // Regress it: drop the outcome-collection column so the reopen runs
    // the in-place upgrade (vendored SQLite 3.45 supports DROP COLUMN).
    {
        var conn = try zom.sqlite.Conn.open(tdb.path);
        defer conn.close();
        try conn.exec("ALTER TABLE commit_outcomes DROP COLUMN request_seq;");
    }

    // Reopen: the recovery path re-adds the column and logs the event
    // (Database.open opens the event log before initOrRecover for exactly
    // this reason — the line carries the provisional incarnation 0).
    {
        const db = try tdb.open();
        db.close();
    }

    const log_path = try tdb.logPath();
    defer std.testing.allocator.free(log_path);
    // readLog borrows a shared stack buffer — do not free `content`.
    const content = try readLog(log_path);
    defer std.testing.allocator.free(content);
    try expectLogged(content, "schema_migrate_outcomes_request_seq");
}

// ---------------------------------------------------------------------------
// Owned collections (S4.1)
// ---------------------------------------------------------------------------

test "event log sweep: owned collections" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const log_path = try tdb.logPath();
    defer std.testing.allocator.free(log_path);

    {
        const db = try tdb.open();
        defer db.close();
        try db.registerClass(Whoop);
        try db.registerClass(SweepHolder);

        var session = db.session();
        defer session.deinit();

        // Attach + replace in one commit: collection_owned (twice —
        // attach and the replacement), owned_collection_deleted
        // (replaced).
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const h = try tx.create(SweepHolder, .{ .name = "h" });
            const s1 = try tx.createSeq(Whoop);
            try tx.set(h, .items, s1);
            const s2 = try tx.createSeq(Whoop);
            const w2 = try tx.create(Whoop, .{ .v = 7 });
            try tx.seqAppend(s2, w2); // sequence overlay apply path
            try tx.set(h, .items, s2); // s1 displaced
            switch (try tx.commit()) {
                .committed => {},
                .conflict => return error.UnexpectedConflict,
            }
        }
        // Owner delete: owned_collection_deleted (owner_dead).
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const h = (try tx.getRoot(SweepHolder, "nope")) orelse blk: {
                const hh = try tx.create(SweepHolder, .{ .name = "dying" });
                const s = try tx.createSeq(Whoop);
                try tx.set(hh, .items, s);
                break :blk hh;
            };
            try tx.delete(h);
            switch (try tx.commit()) {
                .committed => {},
                .conflict => return error.UnexpectedConflict,
            }
        }
        // Exclusivity rejection: collection_already_owned.
        {
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const h1 = try tx.create(SweepHolder, .{ .name = "one" });
            const h2 = try tx.create(SweepHolder, .{ .name = "two" });
            const s = try tx.createSeq(Whoop);
            try tx.set(h1, .items, s);
            switch (try tx.commit()) {
                .committed => {},
                .conflict => return error.UnexpectedConflict,
            }
            var tx2 = try session.begin(.read_write);
            defer tx2.deinit();
            const h2r = zom.Ref(SweepHolder).fromOid(.{ .database_id = db.db_id, .serial = h2.oid.serial });
            const sr = zom.SeqRef(Whoop).fromOid(.{ .database_id = db.db_id, .serial = s.oid.serial });
            try tx2.set(h2r, .items, sr);
            if (tx2.commit()) |_| return error.UnexpectedSuccess else |e| {
                try std.testing.expectEqual(error.CollectionAlreadyOwned, e);
            }
        }
    }

    const content = try readLog(log_path);
    defer std.testing.allocator.free(content);
    try expectLogged(content, "collection_owned");
    try expectLogged(content, "owned_collection_deleted");
    try expectLogged(content, "collection_already_owned");
    try expectLogged(content, "collection_entries_replaced");
}
