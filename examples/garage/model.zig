//! model.zig — the garage domain model and the shared remote operations
//! every console (and the test suite) is built on.
//!
//! Class graph (the inheritance + wire showcase):
//!
//!   Fleet (singleton, root "fleet")
//!     └── Vehicle  [BASE: rel 310, member key = reg (text, unique),
//!                   auto-increment ticket per fleet — BOTH inherited
//!                   implicitly by the subclasses]
//!           ├── Car  (seats)
//!           └── Bike (cc)
//!
//! Surfaces exercised that no other example touches TOGETHER: single
//! inheritance driven entirely over the WIRE —
//!   • subclass creates through RemoteTxn.create with the SUBCLASS
//!     class id and a codec payload (inherited fields redeclared with
//!     the parent's property ids);
//!   • the shared auto-increment counter: a Car and a Bike draw tickets
//!     from the SAME per-fleet ledger, assigned values ride the create
//!     response;
//!   • the polymorphic class-extent scan: allInstances(Vehicle) over
//!     the wire returns Cars and Bikes mixed;
//!   • payload-level subclass discrimination (presence of the subclass
//!     property id — decode-as-base always "succeeds" via defaults, so
//!     it is NOT a discriminator);
//!   • base-typed writes done right: updating odo_km on a Car splices
//!     the property's canonical bytes into the actual payload
//!     (codec.replaceProperty) — decoding as Vehicle and re-encoding
//!     would silently strip seats/cc (AGENTS rule 11, at the payload
//!     level, on the client side of the wire);
//!   • the runtime's own enforcement: RemoteTxn.update claims a class
//!     id, and updateRaw on the authority rejects a base-class claim on
//!     a subclass instance with class_mismatch;
//!   • the inherited member-key dictionary across subclasses: mkGet /
//!     mkCount on rel 310 finds both kinds, and a duplicate reg commits
//!     to a duplicate_key conflict even across kinds;
//!   • restrict delete over the wire (a non-empty fleet cannot go);
//!   • schema discovery: getSchema reports the parent_class_id chain.

const std = @import("std");
const zom = @import("zom");
// A class's own `pub const zom = ...` shadows the module name inside
// field types — alias everything used in fields at file scope.
const Ref = zom.Ref;
const codec = zom.codec;

// ---------------------------------------------------------------------------
// Identifiers (explicit ids so the raw wire face can name everything:
// RemoteTxn ops take class/property/relationship ids, not comptime selectors)
// ---------------------------------------------------------------------------

pub const fleet_class_id: u64 = 25000;
pub const vehicle_class_id: u64 = 25001;
pub const car_class_id: u64 = 25002;
pub const bike_class_id: u64 = 25003;
pub const mechanic_class_id: u64 = 25004;

pub const rel_fleet_vehicles: u32 = 310;
pub const rel_vehicle_mechanic: u32 = 311;
pub const rel_mechanic_fleet: u32 = 312;

pub const prop_reg: u32 = 1;
pub const prop_make: u32 = 2;
pub const prop_odo_km: u32 = 3;
pub const prop_ticket: u32 = 4;
pub const prop_fleet: u32 = 5;
pub const prop_seats: u32 = 6;
pub const prop_cc: u32 = 7;
pub const prop_mechanic: u32 = 8;
/// Mechanic's own property id for its fleet reference (prop 1 is name).
pub const prop_mech_fleet: u32 = 2;

pub const default_wire_port: u16 = 8300;
pub const default_token = [16]u8{
    0x6D, 0x6D, 0x6D, 0x6D, 0x6D, 0x6D, 0x6D, 0x6D,
    0x6D, 0x6D, 0x6D, 0x6D, 0x6D, 0x6D, 0x6D, 0x6D,
};

// ---------------------------------------------------------------------------
// Classes
// ---------------------------------------------------------------------------

pub const Fleet = struct {
    pub const zom = .{
        .class_id = fleet_class_id,
        .layout_version = 1,
        .property_ids = .{ .name = 1 },
    };
    name: []const u8 = "main",
};

/// The BASE class. The relationship (with its unique reg member key and
/// restrict policy) and the per-fleet ticket counter are declared HERE —
/// both subclasses join the same dictionary and the same ledger without
/// redeclaring anything (inherited relationships and auto-increments are
/// implicit; redeclaring either is a compile error).
///
/// `.mechanic` is the nullify side of the asymmetry: deleting a Mechanic
/// silently clears the optional reference on every vehicle that named
/// them (S4.2), while deleting a vehicle that a fleet still holds is a
/// hard restrict — both policies live on the SAME base class and are
/// inherited implicitly, and both are exercised over the wire.
pub const Vehicle = struct {
    pub const zom = .{
        .class_id = vehicle_class_id,
        .layout_version = 1,
        .property_ids = .{
            .reg = 1,
            .make = 2,
            .odo_km = 3,
            .ticket = 4,
            .fleet = 5,
            .mechanic = 8,
        },
        .auto_increment = .{
            .ticket = .{ .per = .fleet },
        },
        .relationships = .{
            .fleet = .{
                .id = rel_fleet_vehicles,
                .cardinality = .one_to_many,
                .on_delete = .restrict,
                .member_key = .{ .field = .reg, .unique = true },
            },
            .mechanic = .{
                .id = rel_vehicle_mechanic,
                .cardinality = .one_to_many,
                .on_delete = .nullify,
            },
        },
    };
    reg: []const u8,
    make: []const u8,
    odo_km: i64 = 0,
    ticket: i64 = 0, // 0 = assign-me (per fleet, shared across subclasses)
    fleet: Ref(Fleet),
    mechanic: ?Ref(Mechanic) = null,
};

pub const Car = struct {
    pub const zom = .{
        .class_id = car_class_id,
        .layout_version = 1,
        .inherits = Vehicle,
        // Inherited fields redeclared with the PARENT's ids (validated
        // comptime against the chain); seats is the subclass's own.
        .property_ids = .{
            .reg = 1,
            .make = 2,
            .odo_km = 3,
            .ticket = 4,
            .fleet = 5,
            .seats = 6,
            .mechanic = 8,
        },
    };
    reg: []const u8,
    make: []const u8,
    odo_km: i64 = 0,
    ticket: i64 = 0,
    fleet: Ref(Fleet),
    mechanic: ?Ref(Mechanic) = null,
    seats: i64 = 2,
};

pub const Bike = struct {
    pub const zom = .{
        .class_id = bike_class_id,
        .layout_version = 1,
        .inherits = Vehicle,
        .property_ids = .{
            .reg = 1,
            .make = 2,
            .odo_km = 3,
            .ticket = 4,
            .fleet = 5,
            .cc = 7,
            .mechanic = 8,
        },
    };
    reg: []const u8,
    make: []const u8,
    odo_km: i64 = 0,
    ticket: i64 = 0,
    fleet: Ref(Fleet),
    mechanic: ?Ref(Mechanic) = null,
    cc: i64 = 50,
};

/// The target of the nullify relationship. Comptime enforces the same
/// rule the clinic example hit: nullify requires the reference field to
/// be `?Ref(...)`.
///
/// `.fleet` puts a member-key DICTIONARY on the nullify side for the
/// first time: the fleet owns a name-keyed roster of its mechanics
/// (unique), yet deleting the fleet NULLIFIES rather than restricts —
/// mechanics survive, their `?Ref` simply clears (a roster row is an
/// entry, not a protection). Typed creates seed `fleet` so mechanics
/// join the dictionary; the duplicate-name rejection is `duplicate_key`.
pub const Mechanic = struct {
    pub const zom = .{
        .class_id = mechanic_class_id,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .fleet = prop_mech_fleet },
        .relationships = .{
            .fleet = .{
                .id = rel_mechanic_fleet,
                .cardinality = .one_to_many,
                .on_delete = .nullify,
                .member_key = .{ .field = .name, .unique = true },
            },
        },
    };
    name: []const u8,
    fleet: ?Ref(Fleet) = null,
};

pub fn registerClasses(db: *zom.Database) !void {
    try db.registerClass(Fleet);
    try db.registerClass(Vehicle);
    try db.registerClass(Car);
    try db.registerClass(Bike);
    try db.registerClass(Mechanic);
}

/// Create the Fleet singleton on first boot (idempotent).
pub fn ensureFleet(db: *zom.Database) !void {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    if (try tx.getRoot(Fleet, "fleet")) |_| return;
    const fleet = try tx.create(Fleet, .{});
    try tx.setRoot("fleet", fleet);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

/// Starter stock through the TYPED face (the authority side shows both
/// faces working on one database; the desk drives the same classes over
/// the wire).
pub fn seed(db: *zom.Database) !usize {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const fleet = (try tx.getRoot(Fleet, "fleet")) orelse return error.NoFleet;
    // Seeded via the TYPED face. Existence checks go through the BASE
    // class: inherited relationships are implicit (the ancestor owns the
    // rel id and the dictionary; subclasses join it), so Vehicle is the
    // class that declares `.fleet` for the typed mkGet.
    const starters = [_]struct { kind: enum { car, bike }, reg: []const u8 }{
        .{ .kind = .car, .reg = "ABC111" },
        .{ .kind = .bike, .reg = "XYZ999" },
    };
    var added: usize = 0;
    for (starters) |s| {
        switch (s.kind) {
            .car => {
                if (try tx.mkGet(fleet, Vehicle, .fleet, s.reg)) |_| continue;
                _ = try tx.create(Car, .{
                    .reg = s.reg,
                    .make = "halcyon",
                    .odo_km = 41_000,
                    .ticket = 0,
                    .fleet = fleet,
                    .seats = 5,
                });
            },
            .bike => {
                if (try tx.mkGet(fleet, Vehicle, .fleet, s.reg)) |_| continue;
                _ = try tx.create(Bike, .{
                    .reg = s.reg,
                    .make = "kestrel",
                    .odo_km = 12_500,
                    .ticket = 0,
                    .fleet = fleet,
                    .cc = 650,
                });
            },
        }
        added += 1;
    }
    switch (try tx.commit()) {
        .committed => return added,
        .conflict => return error.Conflict,
    }
}

// ---------------------------------------------------------------------------
// Payload helpers (client side of the wire)
// ---------------------------------------------------------------------------

pub const Kind = enum { car, bike };

pub fn classIdOf(kind: Kind) u64 {
    return switch (kind) {
        .car => car_class_id,
        .bike => bike_class_id,
    };
}

/// Encode a typed value into a canonical payload for the raw remote ops.
pub fn encodePayload(comptime T: type, arena: std.mem.Allocator, value: *const T) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(T, arena, value, &buf);
    return buf.items;
}

pub fn refFor(comptime T: type, database_id: [16]u8, serial: u64) Ref(T) {
    return Ref(T).fromOid(.{ .database_id = database_id, .serial = serial });
}

/// The fleet serial (raw face — remote transactions).
pub fn fleetSerial(tx: anytype) !?u64 {
    const root = try tx.getRoot("fleet");
    return if (root) |r| r.serial else null;
}

/// SUBCLASS DISCRIMINATION on a raw payload: decode-as-base always
/// "succeeds" (unknown subclass properties are skipped, inherited fields
/// fall back to defaults), so presence of the subclass's OWN property id
/// is the only sound test. codec.encode writes every declared property —
/// even when it holds its default — so a Car payload always carries
/// prop_seats and a Bike payload always carries prop_cc.
pub fn kindOfPayload(payload: []const u8) !Kind {
    if (try zom.codec.readProperty(payload, prop_seats)) |_| return .car;
    if (try zom.codec.readProperty(payload, prop_cc)) |_| return .bike;
    return error.CorruptionDetected; // neither own property: not a garage object
}

pub const VehicleView = struct {
    serial: u64,
    ticket: i64,
    kind: Kind,
    reg: []const u8,
    make: []const u8,
    odo_km: i64,
    seats: i64 = 0, // cars only
    cc: i64 = 0, // bikes only
    /// Serial of the assigned mechanic, 0 = none (the nullify side of
    /// the asymmetry: deleting the mechanic clears this everywhere).
    mechanic: u64 = 0,
};

/// Decode a raw payload into a view. Only call after `kindOfPayload`.
pub fn decodeVehicleView(arena: std.mem.Allocator, serial: u64, kind: Kind, payload: []const u8) !VehicleView {
    return switch (kind) {
        .car => blk: {
            const c = try zom.codec.decode(Car, payload, arena);
            break :blk .{
                .serial = serial,
                .ticket = c.ticket,
                .kind = .car,
                .reg = c.reg,
                .make = c.make,
                .odo_km = c.odo_km,
                .seats = c.seats,
                .mechanic = if (c.mechanic) |m| m.oid.serial else 0,
            };
        },
        .bike => blk: {
            const b = try zom.codec.decode(Bike, payload, arena);
            break :blk .{
                .serial = serial,
                .ticket = b.ticket,
                .kind = .bike,
                .reg = b.reg,
                .make = b.make,
                .odo_km = b.odo_km,
                .cc = b.cc,
                .mechanic = if (b.mechanic) |m| m.oid.serial else 0,
            };
        },
    };
}

// ---------------------------------------------------------------------------
// Remote operations (the desk's vocabulary, shared with the tests)
// ---------------------------------------------------------------------------

pub const Added = struct { serial: u64, ticket: i64 };

pub const AddOutcome = union(enum) {
    added: Added,
    rejected: []const u8, // domain reason (reg already taken…)
    conflict_exhausted,
};

pub fn addCar(client: *zom.Client, arena: std.mem.Allocator, reg: []const u8, make: []const u8, seats: i64, odo_km: i64) !AddOutcome {
    return addImpl(.car, client, arena, reg, make, odo_km, seats, 0);
}

pub fn addBike(client: *zom.Client, arena: std.mem.Allocator, reg: []const u8, make: []const u8, cc: i64, odo_km: i64) !AddOutcome {
    return addImpl(.bike, client, arena, reg, make, odo_km, 0, cc);
}

/// Create a subclass instance over the wire. The per-fleet ticket
/// allocation races on the fleet's ledger; a duplicate reg (taken by a
/// Car OR a Bike — the dictionary is inherited) surfaces as a
/// duplicate_key conflict and is a REJECTION, not a retry.
fn addImpl(
    comptime kind: Kind,
    client: *zom.Client,
    arena: std.mem.Allocator,
    reg: []const u8,
    make: []const u8,
    odo_km: i64,
    seats: i64,
    cc: i64,
) !AddOutcome {
    const fleet = blk: {
        const tx0 = try client.begin(.read_only);
        defer _ = tx0.commit(null) catch {};
        break :blk (try fleetSerial(tx0)) orelse return error.NoFleet;
    };

    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        const payload = switch (kind) {
            .car => blk: {
                const v = Car{
                    .reg = reg,
                    .make = make,
                    .odo_km = odo_km,
                    .ticket = 0, // assign-me: the shared per-fleet ledger
                    .fleet = refFor(Fleet, client.database_id, fleet),
                    .seats = seats,
                };
                break :blk try encodePayload(Car, arena, &v);
            },
            .bike => blk: {
                const v = Bike{
                    .reg = reg,
                    .make = make,
                    .odo_km = odo_km,
                    .ticket = 0,
                    .fleet = refFor(Fleet, client.database_id, fleet),
                    .cc = cc,
                };
                break :blk try encodePayload(Bike, arena, &v);
            },
        };

        // SUBCLASS class id on the wire: the authority stores exactly
        // this class, so the extent scan and casts see the real kind.
        const res = try tx.create(classIdOf(kind), 1, payload);
        var ticket: i64 = 0;
        for (res.assigned) |ap| {
            if (ap.property_id == prop_ticket) ticket = @intCast(ap.value);
        }
        switch (try tx.commit(null)) {
            .committed => return .{ .added = .{ .serial = res.serial, .ticket = ticket } },
            .conflict => |cf| {
                if (cf.kind == .duplicate_key)
                    return .{ .rejected = "reg already in the fleet" };
                continue; // ticket-ledger race — re-read and retry
            },
        }
    }
    return .conflict_exhausted;
}

/// The polymorphic class-extent scan over the wire: every live Vehicle,
/// Cars and Bikes mixed, in serial order, batched through the client's
/// edition-certificate cache.
pub fn listVehicles(tx: anytype, arena: std.mem.Allocator) ![]VehicleView {
    const serials = try tx.allInstances(vehicle_class_id);
    const entries = try tx.readBatch(serials);
    var out = try arena.alloc(VehicleView, serials.len);
    var n: usize = 0;
    for (serials, 0..) |s, i| {
        if (!entries[i].present) continue;
        const kind = try kindOfPayload(entries[i].payload);
        out[n] = try decodeVehicleView(arena, s, kind, entries[i].payload);
        n += 1;
    }
    return out[0..n];
}

/// Keyed lookup in the INHERITED member-key dictionary: one dictionary
/// serves both subclasses.
pub fn findByReg(tx: anytype, arena: std.mem.Allocator, reg: []const u8) !?VehicleView {
    const fleet = (try fleetSerial(tx)) orelse return error.NoFleet;
    var key_buf: [8]u8 = undefined;
    if (reg.len > key_buf.len) return error.InvalidArgument;
    const key = zom.encodeKey([]const u8, reg, &key_buf);
    const serial = (try tx.mkGet(rel_fleet_vehicles, fleet, key)) orelse return null;
    const r = try tx.read(serial);
    const kind = try kindOfPayload(r.payload);
    return try decodeVehicleView(arena, serial, kind, r.payload);
}

pub const ServiceResult = struct {
    serial: u64,
    kind: Kind,
    old_odo: i64,
    new_odo: i64,
};

/// Odometer update on a possibly-subclass instance — the base-typed
/// write done RIGHT over the wire: read the actual payload, splice the
/// odo_km property's canonical bytes in place (codec.replaceProperty),
/// and update with the object's OWN class id. Decoding as Vehicle and
/// re-encoding would strip seats/cc; claiming class_id = Vehicle on the
/// update would be rejected by the authority (class_mismatch).
pub fn serviceVehicle(
    client: *zom.Client,
    arena: std.mem.Allocator,
    reg: []const u8,
    add_km: i64,
) !union(enum) { done: ServiceResult, no_vehicle, conflict_exhausted } {
    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        const fleet = (try fleetSerial(tx)) orelse return error.NoFleet;
        var key_buf: [8]u8 = undefined;
        const key = zom.encodeKey([]const u8, reg, &key_buf);
        const serial = (try tx.mkGet(rel_fleet_vehicles, fleet, key)) orelse return .no_vehicle;

        const r = try tx.read(serial);
        const kind = try kindOfPayload(r.payload);
        const view = try decodeVehicleView(arena, serial, kind, r.payload);

        var raw8: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw8, @bitCast(view.odo_km + add_km), .little);
        const spliced = try zom.codec.replaceProperty(
            arena,
            r.payload,
            prop_odo_km,
            .int_signed,
            &raw8,
        );
        // The object's OWN class id — not the base — is what updateRaw
        // requires (AGENTS rule 11); anything else is class_mismatch.
        try tx.update(serial, classIdOf(kind), 1, spliced);
        switch (try tx.commit(null)) {
            .committed => return .{ .done = .{
                .serial = serial,
                .kind = kind,
                .old_odo = view.odo_km,
                .new_odo = view.odo_km + add_km,
            } },
            .conflict => {},
        }
    }
    return .conflict_exhausted;
}

/// How many vehicles the fleet holds (the inherited dictionary's size —
/// both subclasses count).
pub fn fleetCount(tx: anytype) !u64 {
    const fleet = (try fleetSerial(tx)) orelse return error.NoFleet;
    return try tx.mkCount(rel_fleet_vehicles, fleet);
}

/// How many mechanics the fleet's roster holds (the NULLIFY-side
/// dictionary's size).
pub fn rosterCount(tx: anytype) !u64 {
    const fleet = (try fleetSerial(tx)) orelse return error.NoFleet;
    return try tx.mkCount(rel_mechanic_fleet, fleet);
}

// ---------------------------------------------------------------------------
// Mechanics + delete: the nullify/restrict asymmetry, over the wire
// ---------------------------------------------------------------------------

pub const MechanicView = struct {
    serial: u64,
    name: []const u8,
    vehicles: usize,
};

/// All mechanics (a plain extent scan over the wire) with the live count
/// of vehicles currently naming each.
pub fn listMechanics(tx: anytype, arena: std.mem.Allocator) ![]MechanicView {
    const serials = try tx.allInstances(mechanic_class_id);
    var out = try arena.alloc(MechanicView, serials.len);
    var n: usize = 0;
    for (serials) |s| {
        const r = try tx.read(s);
        const m = try zom.codec.decode(Mechanic, r.payload, arena);
        out[n] = .{
            .serial = s,
            .name = m.name,
            .vehicles = (try tx.inverseOf(rel_vehicle_mechanic, s)).len,
        };
        n += 1;
    }
    return out[0..n];
}

pub const AddMechanic = struct { serial: u64 };

pub const AddMechanicOutcome = union(enum) {
    added: u64,
    /// Duplicate name — the fleet's roster dictionary (nullify side,
    /// unique member_key) rejected it via duplicate_key.
    duplicate_name,
    conflict_exhausted,
};

/// Convenience wrapper for callers that treat any non-added outcome as
/// an error (tests with a single mechanic name).
pub const Hired = struct { serial: u64 };

pub fn hireMechanic(client: *zom.Client, arena: std.mem.Allocator, name: []const u8) !Hired {
    return switch (try addMechanic(client, arena, name)) {
        .added => |serial| .{ .serial = serial },
        .duplicate_name => error.DuplicateName,
        .conflict_exhausted => error.Conflict,
    };
}

/// Create a mechanic WITH a fleet roster reference (typed payload
/// carries the `?Ref`, so the name-keyed roster dictionary picks the
/// new member up at commit). A duplicate name in the same fleet
/// commits to a duplicate_key conflict — the roster's unique
/// member key, on the NULLIFY side of the asymmetry.
pub fn addMechanic(
    client: *zom.Client,
    arena: std.mem.Allocator,
    name: []const u8,
) !AddMechanicOutcome {
    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        const fleet = (try fleetSerial(tx)) orelse return error.NoFleet;
        const m = Mechanic{
            .name = name,
            .fleet = refFor(Fleet, client.database_id, fleet),
        };
        const res = try tx.create(mechanic_class_id, 1, try encodePayload(Mechanic, arena, &m));
        switch (try tx.commit(null)) {
            .committed => return .{ .added = res.serial },
            .conflict => |cf| {
                if (cf.kind == .duplicate_key) return .duplicate_name;
                continue; // roster ledger race — retry
            },
        }
    }
    return .conflict_exhausted;
}

/// Keyed lookup in the NULLIFY-side dictionary: the fleet's roster,
/// keyed by mechanic name, finds the mechanic serial (0 = none).
pub fn findMechanic(tx: anytype, name: []const u8) !u64 {
    const fleet = (try fleetSerial(tx)) orelse return error.NoFleet;
    var key_buf: [8]u8 = undefined; // text keys alias the payload; the buffer is unused but must exist
    const roster_key = zom.encodeKey([]const u8, name, &key_buf);
    return (try tx.mkGet(rel_mechanic_fleet, fleet, roster_key)) orelse 0;
}

/// Assign (or reassign) `mechanic_serial` to the vehicle with `reg` —
/// the splice write again, but on the REFERENCE property (tag
/// .reference, 24-byte oid value). `mechanic_serial = 0` clears.
pub fn assignMechanic(
    client: *zom.Client,
    arena: std.mem.Allocator,
    reg: []const u8,
    mechanic_serial: u64,
) !union(enum) { done: void, no_vehicle, conflict_exhausted } {
    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        const fleet = (try fleetSerial(tx)) orelse return error.NoFleet;
        var key_buf: [8]u8 = undefined;
        const key = zom.encodeKey([]const u8, reg, &key_buf);
        const serial = (try tx.mkGet(rel_fleet_vehicles, fleet, key)) orelse return .no_vehicle;

        const r = try tx.read(serial);
        const kind = try kindOfPayload(r.payload);

        // Canonical bytes for the reference property: 16-byte database
        // id + little-endian serial (0 = null → tag .null, empty value).
        var raw24: [24]u8 = undefined;
        var tag: codec.Tag = .null;
        if (mechanic_serial != 0) {
            @memcpy(raw24[0..16], client.database_id[0..16]);
            std.mem.writeInt(u64, raw24[16..24], mechanic_serial, .little);
            tag = .reference;
        }
        const spliced = try zom.codec.replaceProperty(
            arena,
            r.payload,
            prop_mechanic,
            tag,
            raw24[0..if (mechanic_serial != 0) 24 else 0],
        );
        try tx.update(serial, classIdOf(kind), 1, spliced);
        switch (try tx.commit(null)) {
            .committed => return .done,
            .conflict => {},
        }
    }
    return .conflict_exhausted;
}

/// Delete a vehicle by reg. Nothing references vehicles, so this is
/// LEGAL even while the fleet "holds" it — the inherited dictionary row
/// goes with the object. The contrast with the fleet delete below is the
/// direction of the reference.
pub fn deleteVehicle(client: *zom.Client, reg: []const u8) !union(enum) { deleted, no_vehicle, conflict_exhausted } {
    var attempt: u8 = 0;
    while (attempt < 3) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        const fleet = (try fleetSerial(tx)) orelse return error.NoFleet;
        var key_buf: [8]u8 = undefined;
        const key = zom.encodeKey([]const u8, reg, &key_buf);
        const serial = (try tx.mkGet(rel_fleet_vehicles, fleet, key)) orelse return .no_vehicle;

        try tx.delete(serial);
        switch (try tx.commit(null)) {
            .committed => return .deleted,
            .conflict => continue,
        }
    }
    return .conflict_exhausted;
}

/// The RESTRICT side of the asymmetry: try to delete the FLEET while
/// vehicles still reference it. Returns true when the delete committed
/// (fleet empty), false when the commit failed with DeleteRestricted —
/// a deterministic application-rule ERROR (AGENTS rule 6), not a
/// conflict value: the commit call itself fails.
pub fn tryDeleteFleet(client: *zom.Client) !bool {
    const tx = try client.begin(.read_write);
    defer tx.abort() catch {};
    const fleet = (try fleetSerial(tx)) orelse return error.NoFleet;
    try tx.delete(fleet);
    const result = tx.commit(null);
    return if (result) |_| true else |err| switch (err) {
        error.DeleteRestricted => false,
        else => err,
    };
}

pub const DeleteMechanicOutcome = union(enum) {
    /// Committed; `nulled` vehicles had their reference cleared by the
    /// nullify planner inside the SAME commit.
    deleted: usize,
    no_mechanic,
    conflict_exhausted,
};

/// Delete a mechanic. With vehicles still naming them, the nullify
/// planner silently clears every incoming reference in the same commit
/// — no error, no conflict. The inverse read (vehicles per mechanic)
/// drops to zero, and the vehicles' payloads no longer carry the ref.
pub fn deleteMechanic(
    client: *zom.Client,
    arena: std.mem.Allocator,
    name: []const u8,
) !DeleteMechanicOutcome {
    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        // Extent scan + payload match: mechanics are unkeyed.
        const serials = try tx.allInstances(mechanic_class_id);
        var target: ?u64 = null;
        for (serials) |s| {
            const r = try tx.read(s);
            const m = try zom.codec.decode(Mechanic, r.payload, arena);
            if (std.mem.eql(u8, m.name, name)) target = s;
        }
        const mech = target orelse return .no_mechanic;
        const before = (try tx.inverseOf(rel_vehicle_mechanic, mech)).len;

        try tx.delete(mech);
        switch (try tx.commit(null)) {
            .committed => return .{ .deleted = before },
            .conflict => {},
        }
    }
    return .conflict_exhausted;
}
