//! garage_test.zig — integration tests for the garage example.
//!
//! The inheritance + wire story, end to end against a real authority:
//! subclass creates over the wire with tickets from the SHARED ledger,
//! the polymorphic extent scan, payload-level kind discrimination, the
//! inherited member-key dictionary (duplicate regs rejected ACROSS
//! kinds), splice-safe base-typed writes preserving subclass payload,
//! base-class update claims rejected (class_mismatch), restrict delete
//! over the wire, and schema discovery of the parent chain.

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");

const token: [16]u8 = @splat(0x67);

var env_counter: u32 = 0;

const Env = struct {
    path: [:0]u8,
    db: *zom.Database,
    server: *zom.Server,

    fn init(seed: bool) !Env {
        env_counter += 1;
        const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "/tmp/zom-garage-{d}-{d}.db", .{ env_counter, zom.monotonicNanos() }, 0);
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        errdefer db.close();
        try model.registerClasses(db);
        try model.ensureFleet(db);
        if (seed) _ = try model.seed(db);
        const server = try zom.Server.startOn(std.testing.allocator, db, token, 0);
        return .{ .path = path, .db = db, .server = server };
    }

    fn deinit(self: *Env) void {
        self.server.stop();
        self.db.close();
        std.testing.allocator.free(self.path);
    }

    fn client(self: *Env) !*zom.Client {
        return zom.Client.connect(std.testing.allocator, "127.0.0.1", self.server.port(), token);
    }
};

fn expectAdded(outcome: model.AddOutcome) !model.Added {
    return switch (outcome) {
        .added => |a| a,
        else => {
            std.debug.print("unexpected outcome\n", .{});
            return error.TestUnexpectedResult;
        },
    };
}

fn expectHired(outcome: model.AddMechanicOutcome) !model.Hired {
    return switch (outcome) {
        .added => |serial| .{ .serial = serial },
        else => {
            std.debug.print("unexpected mechanic outcome\n", .{});
            return error.TestUnexpectedResult;
        },
    };
}

const hireMechanic = model.hireMechanic;

test "subclass creates over the wire draw tickets from ONE shared ledger" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init(false);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    const car1 = try expectAdded(try model.addCar(client, a, "AAA001", "halcyon", 5, 100));
    const bike1 = try expectAdded(try model.addBike(client, a, "BBB002", "kestrel", 650, 200));
    const car2 = try expectAdded(try model.addCar(client, a, "CCC003", "rover", 4, 300));

    // One per-fleet ledger, kinds interleaved: 1, 2, 3 — not per class.
    try std.testing.expectEqual(@as(i64, 1), car1.ticket);
    try std.testing.expectEqual(@as(i64, 2), bike1.ticket);
    try std.testing.expectEqual(@as(i64, 3), car2.ticket);
}

test "extent scan + payload discrimination: the base class sees both kinds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init(false);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    _ = try expectAdded(try model.addCar(client, a, "AAA001", "halcyon", 5, 100));
    _ = try expectAdded(try model.addBike(client, a, "BBB002", "kestrel", 650, 200));

    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const vehicles = try model.listVehicles(tx, a);
        try std.testing.expectEqual(@as(usize, 2), vehicles.len);
        // serial order: the car was created first.
        try std.testing.expectEqual(model.Kind.car, vehicles[0].kind);
        try std.testing.expectEqualStrings("AAA001", vehicles[0].reg);
        try std.testing.expectEqual(@as(i64, 5), vehicles[0].seats);
        try std.testing.expectEqual(model.Kind.bike, vehicles[1].kind);
        try std.testing.expectEqualStrings("BBB002", vehicles[1].reg);
        try std.testing.expectEqual(@as(i64, 650), vehicles[1].cc);
        // The subclass payload survived the round trip intact.
        try std.testing.expectEqual(@as(i64, 100), vehicles[0].odo_km);
    }

    // The inherited dictionary counts both kinds.
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        try std.testing.expectEqual(@as(u64, 2), try model.fleetCount(tx));
    }
}

test "kindOfPayload is a sound discriminator" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // A Car holding its DEFAULT seats still carries prop_seats.
    const car = model.Car{
        .reg = "ZZZ000",
        .make = "mule",
        .fleet = model.refFor(model.Fleet, @splat(0), 1),
    };
    const car_payload = try model.encodePayload(model.Car, a, &car);
    try std.testing.expectEqual(model.Kind.car, try model.kindOfPayload(car_payload));

    // And a Bike with default cc.
    const bike = model.Bike{
        .reg = "ZZZ000",
        .make = "mule",
        .fleet = model.refFor(model.Fleet, @splat(0), 1),
    };
    const bike_payload = try model.encodePayload(model.Bike, a, &bike);
    try std.testing.expectEqual(model.Kind.bike, try model.kindOfPayload(bike_payload));

    // A payload with neither subclass property is corruption, not a kind.
    const base = model.Vehicle{
        .reg = "ZZZ000",
        .make = "mule",
        .fleet = model.refFor(model.Fleet, @splat(0), 1),
    };
    const base_payload = try model.encodePayload(model.Vehicle, a, &base);
    try std.testing.expectError(error.CorruptionDetected, model.kindOfPayload(base_payload));
}

test "the inherited member-key dictionary rejects duplicate regs ACROSS kinds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init(false);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    _ = try expectAdded(try model.addCar(client, a, "DUP123", "halcyon", 5, 0));

    // Same reg, different subclass: the shared dictionary still says no.
    const again = try model.addBike(client, a, "DUP123", "kestrel", 650, 0);
    try std.testing.expect(again == .rejected);

    // Keyed lookup finds the original, typed correctly.
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const v = (try model.findByReg(tx, a, "DUP123")).?;
        try std.testing.expectEqual(model.Kind.car, v.kind);
        try std.testing.expectEqualStrings("halcyon", v.make);
        try std.testing.expect((try model.findByReg(tx, a, "NOSUCH")) == null);
    }
}

test "service: splice write preserves the subclass payload" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init(false);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    _ = try expectAdded(try model.addBike(client, a, "KEEP1", "kestrel", 650, 10_000));

    const outcome = try model.serviceVehicle(client, a, "KEEP1", 500);
    try std.testing.expect(outcome == .done);
    try std.testing.expectEqual(model.Kind.bike, outcome.done.kind);
    try std.testing.expectEqual(@as(i64, 10_000), outcome.done.old_odo);
    try std.testing.expectEqual(@as(i64, 10_500), outcome.done.new_odo);

    // The splice touched ONLY odo_km: cc, reg, make, ticket all intact.
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const v = (try model.findByReg(tx, a, "KEEP1")).?;
        try std.testing.expectEqual(model.Kind.bike, v.kind);
        try std.testing.expectEqual(@as(i64, 10_500), v.odo_km);
        try std.testing.expectEqual(@as(i64, 650), v.cc);
        try std.testing.expectEqualStrings("kestrel", v.make);
        try std.testing.expectEqual(@as(i64, 1), v.ticket);
    }
}

test "a base-class update claim on a subclass instance is class_mismatch" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init(false);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    _ = try expectAdded(try model.addCar(client, a, "CLM001", "rover", 5, 0));

    const tx = try client.begin(.read_write);
    defer tx.abort() catch {};

    const fleet = (try model.fleetSerial(tx)).?;
    var key_buf: [8]u8 = undefined;
    const key = zom.encodeKey([]const u8, "CLM001", &key_buf);
    const serial = (try tx.mkGet(model.rel_fleet_vehicles, fleet, key)).?;
    const r = try tx.read(serial);

    // Splice the payload correctly but CLAIM the base class id.
    var raw8: [8]u8 = undefined;
    std.mem.writeInt(u64, &raw8, 777, .little);
    const spliced = try zom.codec.replaceProperty(a, r.payload, model.prop_odo_km, .int_signed, &raw8);
    try std.testing.expectError(
        error.ClassMismatch,
        tx.update(serial, model.vehicle_class_id, 1, spliced),
    );
}

test "restrict delete over the wire: a non-empty fleet cannot go" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init(false);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    _ = try expectAdded(try model.addCar(client, a, "DEL001", "rover", 5, 0));

    const tx = try client.begin(.read_write);
    defer tx.abort() catch {};
    const fleet = (try model.fleetSerial(tx)).?;
    try tx.delete(fleet);
    // DeleteRestricted is a deterministic application-rule violation
    // (AGENTS rule 6): an error at commit, not a conflict value.
    const result = tx.commit(null);
    try std.testing.expectError(error.DeleteRestricted, result);
}

test "nullify over the wire: deleting a mechanic clears every vehicle reference" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init(false);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    _ = try expectAdded(try model.addCar(client, a, "NUL001", "halcyon", 5, 0));
    _ = try expectAdded(try model.addBike(client, a, "NUL002", "kestrel", 650, 0));

    const m = try hireMechanic(client, a, "joss");
    // Assign ACROSS kinds — the nullify relationship is inherited too.
    {
        const r1 = try model.assignMechanic(client, a, "NUL001", m.serial);
        try std.testing.expect(r1 == .done);
        const r2 = try model.assignMechanic(client, a, "NUL002", m.serial);
        try std.testing.expect(r2 == .done);
    }
    // The inverse read and the payloads both see two references.
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const roster = try model.listMechanics(tx, a);
        try std.testing.expectEqual(@as(usize, 1), roster.len);
        try std.testing.expectEqual(@as(usize, 2), roster[0].vehicles);
        const v1 = (try model.findByReg(tx, a, "NUL001")).?;
        try std.testing.expectEqual(m.serial, v1.mechanic);
    }

    // DELETE the mechanic: .nullify — silent, no conflict, same commit.
    const outcome = try model.deleteMechanic(client, a, "joss");
    try std.testing.expect(outcome == .deleted);
    try std.testing.expectEqual(@as(usize, 2), outcome.deleted);

    // Both vehicle payloads no longer name a mechanic; the inverse read
    // is empty; the certifier stays green after the planner rewrote two
    // staged payloads it did not stage itself.
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const roster = try model.listMechanics(tx, a);
        try std.testing.expectEqual(@as(usize, 0), roster.len);
        const v1 = (try model.findByReg(tx, a, "NUL001")).?;
        const v2 = (try model.findByReg(tx, a, "NUL002")).?;
        try std.testing.expectEqual(@as(u64, 0), v1.mechanic);
        try std.testing.expectEqual(@as(u64, 0), v2.mechanic);
        // The nullify splice preserved the subclass payloads.
        try std.testing.expectEqual(model.Kind.car, v1.kind);
        try std.testing.expectEqual(model.Kind.bike, v2.kind);
        try std.testing.expectEqual(@as(i64, 5), v1.seats);
        try std.testing.expectEqual(@as(i64, 650), v2.cc);
        var report = try env.db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
}

test "dismiss over the wire: a null splice clears just one reference" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init(false);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    _ = try expectAdded(try model.addCar(client, a, "DIS001", "rover", 4, 0));
    const m = try hireMechanic(client, a, "tara");
    {
        const r = try model.assignMechanic(client, a, "DIS001", m.serial);
        try std.testing.expect(r == .done);
    }
    {
        const r = try model.assignMechanic(client, a, "DIS001", 0);
        try std.testing.expect(r == .done);
    }
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const v = (try model.findByReg(tx, a, "DIS001")).?;
        try std.testing.expectEqual(@as(u64, 0), v.mechanic);
        // The mechanic still exists and now has zero vehicles.
        const roster = try model.listMechanics(tx, a);
        try std.testing.expectEqual(@as(usize, 1), roster.len);
        try std.testing.expectEqual(@as(usize, 0), roster[0].vehicles);
        var report = try env.db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
}

test "restrict over the wire: deleting the fleet while it holds vehicles is DeleteRestricted" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init(false);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    _ = try expectAdded(try model.addCar(client, a, "RES001", "rover", 5, 0));

    // The restrict asymmetry, one direction at a time. First: deleting
    // the FLEET while a vehicle references it is a deterministic commit
    // ERROR (rule 6) — and afterwards the fleet is intact, not
    // half-deleted.
    try std.testing.expectEqual(false, try model.tryDeleteFleet(client));
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        try std.testing.expect((try model.fleetSerial(tx)) != null);
        try std.testing.expectEqual(@as(u64, 1), try model.fleetCount(tx));
        const v = (try model.findByReg(tx, a, "RES001")).?;
        try std.testing.expectEqualStrings("RES001", v.reg);
    }
    // Second: deleting a VEHICLE is legal (nothing references vehicles —
    // the inherited dictionary row goes with the object).
    {
        const d = try model.deleteVehicle(client, "RES001");
        try std.testing.expect(d == .deleted);
    }
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        try std.testing.expectEqual(@as(u64, 0), try model.fleetCount(tx));
    }
    // Now the fleet delete goes through — restrict only bites while
    // references exist.
    try std.testing.expectEqual(true, try model.tryDeleteFleet(client));
}

test "roster dictionary on the NULLIFY side: keyed lookup, duplicate rejection, delete" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init(false);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    // Hire two mechanics; the typed payload carries the fleet ref so
    // the commit adds their name-keyed roster rows.
    const m1 = try expectHired(try model.addMechanic(client, a, "joss"));
    const m2 = try expectHired(try model.addMechanic(client, a, "tara"));
    try std.testing.expect(m1.serial != m2.serial);

    // Duplicate name: the roster's UNIQUE member key (nullify side)
    // rejects at commit with duplicate_key — same shape as the reg
    // dictionary on the restrict side, opposite delete policy.
    const again = try model.addMechanic(client, a, "joss");
    try std.testing.expect(again == .duplicate_name);

    // Keyed lookup in the nullify-side dictionary finds both, and a
    // missing name finds nothing.
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        try std.testing.expectEqual(m1.serial, try model.findMechanic(tx, "joss"));
        try std.testing.expectEqual(m2.serial, try model.findMechanic(tx, "tara"));
        try std.testing.expectEqual(@as(u64, 0), try model.findMechanic(tx, "nope"));
        try std.testing.expectEqual(@as(u64, 2), try model.rosterCount(tx));
    }

    // Deleting a mechanic drops their roster row as part of the delete
    // (member deletion propagation) and the certifier stays green.
    const outcome = try model.deleteMechanic(client, a, "joss");
    try std.testing.expect(outcome == .deleted);
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        try std.testing.expectEqual(@as(u64, 0), try model.findMechanic(tx, "joss"));
        try std.testing.expectEqual(@as(u64, 1), try model.rosterCount(tx));
        var report = try env.db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
}

test "fleet delete: vehicle refs RESTRICT, roster refs NULLIFY — then mechanics survive" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init(false);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    _ = try expectAdded(try model.addCar(client, a, "ASY001", "rover", 5, 0));
    const m = try expectHired(try model.addMechanic(client, a, "joss"));
    {
        const r = try model.assignMechanic(client, a, "ASY001", m.serial);
        try std.testing.expect(r == .done);
    }

    // The fleet now holds BOTH kinds of incoming edge: the vehicle's
    // fleet ref (restrict) AND joss's roster ref (mechanic→fleet,
    // nullify). Restrict wins while ANY restrict edge exists; the
    // nullify-side roster edge does not protect the fleet.
    try std.testing.expectEqual(false, try model.tryDeleteFleet(client));

    // Remove the restricting edge; now the delete commits DESPITE the
    // roster still holding joss — the nullify planner clears it in the
    // same commit and joss SURVIVES with a cleared fleet ref.
    {
        const d = try model.deleteVehicle(client, "ASY001");
        try std.testing.expect(d == .deleted);
    }
    try std.testing.expectEqual(true, try model.tryDeleteFleet(client));

    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        // Joss SURVIVED the fleet delete (nullify, not cascade): the
        // extent scan still sees them...
        const serials = try tx.allInstances(model.mechanic_class_id);
        try std.testing.expectEqual(@as(usize, 1), serials.len);
        // ...with their payload's fleet ref cleared by the planner.
        const r = try tx.read(serials[0]);
        const decoded = try zom.codec.decode(model.Mechanic, r.payload, a);
        try std.testing.expect(decoded.fleet == null);
        // The roster dictionary is gone WITH the fleet: owner-side rows
        // were purged by the member-deletion propagation, so both the
        // keyed lookup and the count come back empty.
        try std.testing.expectEqual(@as(u64, 0), try model.findMechanic(tx, "joss"));
        try std.testing.expectEqual(@as(u64, 0), try model.rosterCount(tx));
        var report = try env.db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
}

test "wire schema discovery reports the inheritance chain" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var env = try Env.init(false);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    const schema = try client.getSchema();
    var saw_car = false;
    var saw_bike = false;
    for (schema.classes) |cls| {
        if (cls.class_id == model.car_class_id) {
            try std.testing.expectEqual(model.vehicle_class_id, cls.parent_class_id);
            saw_car = true;
        }
        if (cls.class_id == model.bike_class_id) {
            try std.testing.expectEqual(model.vehicle_class_id, cls.parent_class_id);
            saw_bike = true;
        }
        if (cls.class_id == model.vehicle_class_id) {
            try std.testing.expectEqual(@as(u64, 0), cls.parent_class_id);
        }
    }
    try std.testing.expect(saw_car and saw_bike);
}

test "embedded seed and wire writes land in one consistent fleet" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Seeded via the TYPED face (serve --seed), driven via the wire.
    var env = try Env.init(true);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    _ = try expectAdded(try model.addBike(client, a, "MIX001", "valkyrie", 1200, 0));

    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const vehicles = try model.listVehicles(tx, a);
        try std.testing.expectEqual(@as(usize, 3), vehicles.len); // 2 seeded + 1 wire
        // Tickets: the embedded seeds drew 1 and 2; the wire bike drew 3
        // — one ledger across BOTH faces.
        try std.testing.expectEqual(@as(i64, 3), vehicles[2].ticket);
        try std.testing.expectEqual(model.Kind.bike, vehicles[2].kind);
        // The certifier stays green: derived rows match payloads across
        // both faces.
        var report = try env.db.certify(std.testing.allocator);
        defer report.deinit();
        try std.testing.expect(report.ok());
    }
}
