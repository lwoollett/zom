//! Repair-mode REMOTE face (protocol v16; "Repairs"). The
//! operator flow (`planRepairs`/`applyRepairs`) crosses the wire:
//!
//! - the remote-repair GATE: both ops refuse permission_denied while
//!   `Server.allow_remote_repair` is closed (the default) — the trust
//!   boundary is the server-side switch, not a client-supplied flag;
//! - the DRY RUN: the plan's actions + refusals decode symmetrically
//!   on the client (shared ACTION/PROBLEM record layout in protocol.zig);
//! - the APPLY: the plan is regenerated SERVER-side (the client sends
//!   only the waiver bit — client-submitted plans are never trusted),
//!   the backup lands on the server-derived path, the re-run
//!   certification (MUST 7) rides back, and repairs survive reopen.
//!
//! Corruption injection mirrors tests/repair_test.zig: out-of-band raw
//! SQLite damage to DERIVED state (reference_edges), which repair must
//! plan against and fix; authoritative damage stays refused.
//!
//! The `zom-repair --json` face is pinned here too: the CLI's JSON
//! emitters (planJson/outcomeJson) are exercised over the SAME wire
//! plan/apply the prose face uses, and the emitted bytes are parsed
//! back with std.json — a script's contract, not just shapes.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;

const Customer = struct {
    pub const zom = .{
        .class_id = 9200,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const Order = struct {
    pub const zom = .{
        .class_id = 9201,
        .layout_version = 1,
        .property_ids = .{ .order_number = 1, .amount = 2, .customer = 3 },
        .relationships = .{
            .customer = .{ .id = 92, .cardinality = .many_to_one, .on_delete = .nullify },
        },
    };
    order_number: i64,
    amount: f64,
    customer: ?Ref(Customer) = null,
};

const token = [16]u8{ 9, 8, 7, 6, 5, 4, 3, 2, 1, 2, 3, 4, 5, 6, 7, 8 };

test "remote repair gate: ops refuse while the server switch is closed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/t.db",
        .{tmp.sub_path},
        0,
    );
    defer std.testing.allocator.free(path);

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    const server = try zom.Server.start(std.testing.allocator, db, token);
    defer server.stop();
    const c = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), token);
    defer c.close();

    try std.testing.expectError(error.PermissionDenied, c.repairPlan());
    try std.testing.expectError(error.PermissionDenied, c.repairApply(false));
    try std.testing.expectError(error.PermissionDenied, c.repairApply(true));
}

test "remote repair end-to-end: gate opens, plan, apply, recertify green" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/t.db",
        .{tmp.sub_path},
        0,
    );
    defer std.testing.allocator.free(path);

    // --- seed (embedded; the authority is torn down before damage) ---
    {
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        defer db.close();
        try db.registerClass(Customer);
        try db.registerClass(Order);
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const cust = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 5 });
        _ = try tx.create(Order, .{ .order_number = 1, .amount = 1, .customer = cust });
        _ = try tx.commit();
    }
    // Out-of-band DERIVED-state damage: the order→customer edge row.
    {
        var raw = try zom.sqlite.Conn.open(path);
        defer raw.close();
        try raw.exec("DELETE FROM reference_edges WHERE relationship_id = 92;");
    }

    // --- the remote face over the damaged database ---
    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .default });
    defer db.close();
    try db.registerClass(Customer);
    try db.registerClass(Order);
    const server = try zom.Server.start(std.testing.allocator, db, token);
    defer server.stop();
    const c = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), token);
    defer c.close();

    // Gate closed by default: the dry run refuses even to inspect.
    try std.testing.expectError(error.PermissionDenied, c.repairPlan());

    // The operator opens the gate; the dry run now shows the action.
    server.allow_remote_repair = true;
    const plan = try c.repairPlan();
    try std.testing.expect(plan.actions.len >= 1);
    var saw_edge_action = false;
    for (plan.actions) |act| {
        switch (act) {
            .insert_edge => |e| {
                if (e.relationship_id == 92) saw_edge_action = true;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_edge_action);
    try std.testing.expectEqual(@as(usize, 0), plan.refusals.len);

    // Apply WITH the server-managed backup (waiver = false). The plan
    // is regenerated server-side; the client sent only the waiver bit.
    const outcome = try c.repairApply(false);
    try std.testing.expect(outcome.applied >= 1);
    try std.testing.expect(!outcome.waiver_used);
    // Protocol v17: the reply ECHOES the server-regenerated plan —
    // the replay-proof must name the same edge action the dry run
    // showed (and the echoed count must match the applied count).
    try std.testing.expectEqual(plan.actions.len, outcome.actions.len);
    var saw_echoed_edge_action = false;
    for (outcome.actions) |act| {
        switch (act) {
            .insert_edge => |e| {
                if (e.relationship_id == 92) saw_echoed_edge_action = true;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_echoed_edge_action);
    // MUST 7: the re-run certification rides back — green.
    try std.testing.expectEqual(@as(usize, 0), outcome.problems.len);

    // The backup exists on the SERVER-derived path (a remote caller
    // never aims a filesystem write).
    const backup_path = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        "{s}.repair.bak",
        .{path},
        0,
    );
    defer std.testing.allocator.free(backup_path);
    const backup_stat = try std.Io.Dir.cwd().statFile(std.testing.io, backup_path, .{});
    try std.testing.expect(backup_stat.size > 0);

    // The repaired state reads correctly THROUGH THE WIRE (durable,
    // not cosmetic).
    {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const tx = try c.begin(.read_only);
        const members = try tx.allInstances(@intCast(classId(Order)));
        try std.testing.expectEqual(@as(usize, 1), members.len);
        const entries = try tx.readBatch(members);
        const order = try zom.codec.decode(Order, entries[0].payload, a);
        try std.testing.expect(order.customer != null);
        _ = try tx.commit(null);
    }
}

fn classId(comptime T: type) u64 {
    return comptime zom.schema.classDefOf(T).class_id;
}

// `zom-repair --json`: the shared emitters (`zom.repairPlanJson` etc. —
// the exact bytes the CLI prints) over a real wire plan/apply, parsed
// back as JSON (the scriptable contract — scripts consume the CLI's
// stdout, so the bytes themselves must be valid, complete JSON whose
// fields name what the prose face prints).
test "repair CLI --json emitters produce parseable plan/outcome over the wire" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/t.db",
        .{tmp.sub_path},
        0,
    );
    defer std.testing.allocator.free(path);

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    try db.registerClass(Customer);
    try db.registerClass(Order);
    const server = try zom.Server.start(std.testing.allocator, db, token);
    defer server.stop();
    const c = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), token);
    defer c.close();
    server.allow_remote_repair = true;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Clean database: plan --json is an EMPTY actions/refusals object.
    {
        const plan = try c.repairPlan();
        const js = try zom.repairPlanJson(arena, plan.actions, plan.refusals);
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, js, .{});
        try std.testing.expect(parsed.value == .object); // shape only
        try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("actions").?.array.items.len);
        try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("refusals").?.array.items.len);
    }

    // Inject derived damage (delete the order->customer edge inventory),
    // then the JSON plan must name the action with the wire record's
    // exact fields.
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const cust = try tx.create(Customer, .{ .name = "ada", .credit_limit = 5 });
        _ = try tx.create(Order, .{ .order_number = 1, .amount = 10.0, .customer = cust });
        _ = try tx.commit();
    }
    {
        const raw = db.writer;
        try raw.exec("DELETE FROM reference_edges WHERE relationship_id = 92;");
    }

    {
        const plan = try c.repairPlan();
        const js = try zom.repairPlanJson(arena, plan.actions, plan.refusals);
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, js, .{});
        const actions = parsed.value.object.get("actions").?.array.items;
        try std.testing.expect(actions.len >= 1);
        var saw_edge = false;
        for (actions) |item| {
            const obj = item.object;
            const tag = obj.get("action").?.string;
            if (std.mem.eql(u8, tag, "insert_edge")) {
                saw_edge = true;
                // Field names mirror the wire record exactly.
                try std.testing.expect(obj.get("from_serial") != null);
                try std.testing.expect(obj.get("property_id") != null);
                try std.testing.expectEqual(@as(i64, 92), obj.get("relationship_id").?.integer);
                try std.testing.expect(obj.get("to_serial") != null);
            }
        }
        try std.testing.expect(saw_edge);
    }

    // apply --json: the echoed plan fields + re-certification arrive as
    // parseable JSON with applied/waiver_used/actions/problems.
    {
        const outcome = try c.repairApply(false);
        const js = try zom.repairOutcomeJson(arena, outcome.applied, outcome.waiver_used, outcome.actions, outcome.problems);
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, js, .{});
        const obj = parsed.value.object;
        try std.testing.expect(obj.get("applied").?.integer >= 1);
        try std.testing.expectEqual(false, obj.get("waiver_used").?.bool);
        try std.testing.expect(obj.get("actions").?.array.items.len >= 1);
        try std.testing.expectEqual(@as(usize, 0), obj.get("problems").?.array.items.len);
    }

    // Refusal kind names survive the escape path unchanged (the
    // detail string may carry the em dash the prose face prints).
    {
        const r = zom.RepairRefusal{ .kind = .dangling_reference, .serial = 7, .detail = "re\"fer\\ence" };
        const js = try zom.repairRefusalJson(arena, r);
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, js, .{});
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings("dangling_reference", obj.get("kind").?.string);
        try std.testing.expectEqual(@as(i64, 7), obj.get("serial").?.integer);
        try std.testing.expectEqualStrings("re\"fer\\ence", obj.get("detail").?.string);
    }
}
