//! model.zig — the till domain model, server methods, and shared
//! operations.
//!
//! The durability showcase:
//!
//!   Register (singleton, root "register")
//!     └── Item   [member key = sku, unique]      prices are Decimal
//!     └── Charge (frozen at birth, created only by the server-executed
//!                 charge method — always paired with a durable outbox
//!                 "receipt" event and a client RequestKey)
//!
//! Surfaces exercised that no other example touches: request-key
//! idempotency across all four fault-injection windows (the crash
//! window `after_backend_commit` resolved via lookupOutcome),
//! collectOutcomes watermarks (replays rejected with RequestExpired),
//! the durable outbox with per-consumer ack positions, node-shared
//! transients (the register state, visible to every connection),
//! in-process notifications, and client-side serial reservation
//! (allocateIds — disjoint ticket ranges per terminal).

const std = @import("std");
const zom = @import("zom");
// A class's own `pub const zom = ...` shadows the module name inside
// field types — alias everything used in fields at file scope.
const Ref = zom.Ref;
const TimeStamp = zom.TimeStamp;
const Decimal = zom.Decimal;

pub const default_wire_port: u16 = 8100;
pub const default_token = [16]u8{ 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3, 0xE3 };
pub const method_charge: u32 = 410;
pub const method_arm_fault: u32 = 411;
/// Explicit ids so the raw wire face can name them (RemoteTxn ops take
/// rel ids, not comptime selectors).
pub const rel_item_register: u32 = 900;
pub const rel_charge_register: u32 = 901;

// ---------------------------------------------------------------------------
// Classes (auto_ids)
// ---------------------------------------------------------------------------

pub const Register = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };
    name: []const u8 = "front",
    opened: TimeStamp,
};

pub const Item = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .property_ids = .{ .sku = 1, .name = 2, .price = 3, .register = 4 },
        .relationships = .{
            .register = .{
                .id = rel_item_register,
                .cardinality = .one_to_many,
                .on_delete = .restrict,
                .member_key = .{ .field = .sku, .unique = true },
            },
        },
    };
    sku: []const u8,
    name: []const u8,
    price: Decimal, // scale 2 units
    register: Ref(Register),
};

pub const Charge = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .relationships = .{
            .register = .{
                .id = rel_charge_register,
                .cardinality = .one_to_many,
                .on_delete = .restrict,
            },
        },
    };
    /// Ticket number from the terminal's RESERVED serial range
    /// (allocateIds) — unique across terminals by construction.
    ticket: u64,
    total_cents: i64,
    lines: []const u8, // "sku xN@cents;…" snapshot at charge time
    paid_at: TimeStamp,
    register: Ref(Register),
};

/// Node-shared transient: live register state, visible to every session
/// and connection on the authority (never durable — a restart resets it,
/// which is exactly right for "is the drawer open").
pub const RegisterState = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };
    open: bool = true,
    sales: u64 = 0,
    last_ticket: u64 = 0,
};

pub fn registerClasses(db: *zom.Database) !void {
    try db.registerClass(Register);
    try db.registerClass(Item);
    try db.registerClass(Charge);
    try db.registerClass(RegisterState);
}

pub fn classIdOf(comptime T: type) u64 {
    return comptime zom.schema.classDefOf(T).class_id;
}

/// Create the Register singleton + shared state on first boot.
pub fn ensureRegister(db: *zom.Database) !void {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    if (try tx.getRoot(Register, "register")) |_| return;
    const reg = try tx.create(Register, .{ .opened = TimeStamp.fromMillis(zom.wallClockMillis()) });
    try tx.setRoot("register", reg);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

// Per-database shared-state slots (fixed, allocation-free: tests run
// Envs in parallel within one binary — a single global serial would
// cross databases).
const SharedSlot = struct { db: *zom.Database, serial: u64 };
var shared_slots: [16]SharedSlot = @splat(.{ .db = undefined, .serial = 0 });

/// The shared RegisterState transient (created on first boot; shared
/// transients die with the process, so recreate when missing — the
/// cached serial is validated against THIS database).
pub fn ensureSharedState(db: *zom.Database) !zom.TransientRef(RegisterState) {
    if (sharedStateRef(db)) |st| {
        if (db.getSharedTransient(st, .open)) |_| {
            return st;
        } else |_| {}
    }
    const ref = try db.createSharedTransient(RegisterState, .{});
    for (&shared_slots) |*s| {
        if (s.serial == 0) {
            s.* = .{ .db = db, .serial = ref.serial };
            return ref;
        }
    }
    return error.OutOfMemory; // >16 databases in one process
}

pub fn sharedStateRef(db: *zom.Database) ?zom.TransientRef(RegisterState) {
    for (shared_slots) |s| {
        if (s.serial != 0 and s.db == db) {
            return zom.TransientRef(RegisterState){ .serial = s.serial };
        }
    }
    return null;
}

// ---------------------------------------------------------------------------
// Stock
// ---------------------------------------------------------------------------

const seed_stock = [_]struct { sku: []const u8, name: []const u8, units: i64 }{
    .{ .sku = "flat-white", .name = "flat white", .units = 450 },
    .{ .sku = "long-black", .name = "long black", .units = 400 },
    .{ .sku = "croissant", .name = "croissant", .units = 380 },
    .{ .sku = "banana-bread", .name = "banana bread", .units = 520 },
    .{ .sku = "sparkling", .name = "sparkling water", .units = 300 },
};

/// Load the starter stock (idempotent by sku member key).
pub fn seedStock(db: *zom.Database) !usize {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const reg = (try tx.getRoot(Register, "register")) orelse return error.NoRegister;
    var added: usize = 0;
    for (seed_stock) |s| {
        if (try tx.mkGet(reg, Item, .register, s.sku)) |_| continue;
        _ = try tx.create(Item, .{
            .sku = s.sku,
            .name = s.name,
            .price = Decimal.fromUnits(s.units),
            .register = reg,
        });
        added += 1;
    }
    switch (try tx.commit()) {
        .committed => return added,
        .conflict => return error.Conflict,
    }
}

// ---------------------------------------------------------------------------
// Charge wire encoding (method input/output)
// ---------------------------------------------------------------------------

pub const ChargeInput = struct {
    ticket: u64,
    total_cents: i64,
    /// Client-supplied paid-at (epoch ms), captured ONCE before the
    /// first attempt: a replay must re-send the identical payload, and
    /// digest-matched idempotency requires deterministic re-execution
    /// — a method that embeds wall-clock at run time can never replay.
    paid_at_ms: i64,
    lines: []const u8,
};

pub fn encodeChargeInput(buf: []u8, in: ChargeInput) []const u8 {
    std.mem.writeInt(u64, buf[0..8], in.ticket, .little);
    std.mem.writeInt(u64, buf[8..16], @as(u64, @bitCast(in.total_cents)), .little);
    std.mem.writeInt(u64, buf[16..24], @as(u64, @bitCast(in.paid_at_ms)), .little);
    @memcpy(buf[24..][0..in.lines.len], in.lines);
    return buf[0 .. 24 + in.lines.len];
}

pub fn decodeChargeInput(input: []const u8) ChargeInput {
    if (input.len < 24) return .{ .ticket = 0, .total_cents = 0, .paid_at_ms = 0, .lines = "" };
    return .{
        .ticket = std.mem.readInt(u64, input[0..8], .little),
        .total_cents = @bitCast(std.mem.readInt(u64, input[8..16], .little)),
        .paid_at_ms = @bitCast(std.mem.readInt(u64, input[16..24], .little)),
        .lines = input[24..],
    };
}

// ---------------------------------------------------------------------------
// Server-executed methods (registered by the authority)
// ---------------------------------------------------------------------------

/// Charge: create the frozen Charge record and the durable receipt event
/// in ONE transaction — the client's request key makes the whole thing
/// idempotent across crashes.
pub fn chargeRun(tx: *zom.Transaction, input: []const u8, out_alloc: std.mem.Allocator) anyerror![]const u8 {
    const in = decodeChargeInput(input);
    const reg = try tx.getRoot(Register, "register") orelse return error.NoRegister;

    const charge = try tx.create(Charge, .{
        .ticket = in.ticket,
        .total_cents = in.total_cents,
        .lines = in.lines,
        .paid_at = TimeStamp.fromMillis(in.paid_at_ms),
        .register = reg,
    });
    // Receipts are immutable from birth.
    try tx.freeze(charge);

    // Durable outbox event, atomic with the charge: the shipper process
    // consumes it with its own ack position.
    var rbuf: [192]u8 = undefined;
    const receipt = std.fmt.bufPrint(&rbuf, "{{\"ticket\":{d},\"total_cents\":{d},\"lines\":\"{s}\"}}", .{
        in.ticket, in.total_cents, in.lines,
    }) catch "{}";
    try tx.emitEvent("receipt", receipt);

    // Node-shared register state (never durable; resets on restart).
    if (sharedStateRef(tx.db)) |st| {
        const sales = try tx.db.getSharedTransient(st, .sales);
        try tx.db.setSharedTransient(st, .sales, sales + 1);
        try tx.db.setSharedTransient(st, .last_ticket, in.ticket);
    }

    const out = try out_alloc.alloc(u8, 8);
    std.mem.writeInt(u64, out[0..8], charge.oid.serial, .little);
    return out;
}

pub const FaultCode = enum(u8) {
    none = 0,
    before_apply = 1,
    during_apply = 2,
    before_backend_commit = 3,
    after_backend_commit = 4,
};

/// Arm a fault-injection window for the NEXT commit on the authority.
/// `after_backend_commit` is the crash window: the commit IS durable but
/// the response is lost (the terminal must resolve via lookupOutcome).
pub var armed_fault: FaultCode = .none;
pub var armed_at_seq: u64 = 0;

pub fn armFaultRun(tx: *zom.Transaction, input: []const u8, out_alloc: std.mem.Allocator) anyerror![]const u8 {
    if (input.len < 1) return error.BadInput;
    if (input[0] > 4) return error.BadInput; // range-check, then @enumFromInt (0.17)
    const code: FaultCode = @fromBackingInt(@intCast(input[0]));
    armed_fault = code;
    armed_at_seq = (try tx.db.inspect()).commit_seq;
    tx.db.fault_point = switch (code) {
        .none => .none,
        .before_apply => .before_apply,
        .during_apply => .during_apply,
        .before_backend_commit => .before_backend_commit,
        .after_backend_commit => .after_backend_commit,
    };
    const out = try out_alloc.alloc(u8, 1);
    out[0] = @backingInt(code);
    return out;
}

/// Watchdog (authority background thread): a fault stays armed only
/// until a commit lands, then clears — one crash window per arm.
pub fn faultWatchdog(db: *zom.Database) void {
    if (armed_fault == .none) return;
    const info = db.inspect() catch return;
    if (info.commit_seq > armed_at_seq) {
        db.fault_point = .none;
        armed_fault = .none;
    }
}

// ---------------------------------------------------------------------------
// Money + listing helpers
// ---------------------------------------------------------------------------

pub fn fmtMoney(buf: []u8, cents: i64) []const u8 {
    return Decimal.fromUnits(cents).format(2, buf);
}

pub const ItemView = struct { serial: u64, sku: []const u8, name: []const u8, units: i64 };

/// Stock list via the typed face (authority-side, embedded session).
pub fn listStock(db: *zom.Database) ![]ItemView {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    const reg = (try tx.getRoot(Register, "register")) orelse return error.NoRegister;
    const cap = try tx.mkCount(reg, Item, .register);
    var out = try db.allocator.alloc(ItemView, cap);
    var n: usize = 0;
    var it = try tx.mkIter(reg, Item, .register);
    while (it.next()) |e| {
        const sku = try tx.get(e.member, .sku);
        const dupe_sku = try db.allocator.dupe(u8, sku);
        const dupe_name = try db.allocator.dupe(u8, try tx.get(e.member, .name));
        out[n] = .{
            .serial = e.member.oid.serial,
            .sku = dupe_sku,
            .name = dupe_name,
            .units = (try tx.get(e.member, .price)).units,
        };
        n += 1;
    }
    return out[0..n];
}

/// Charges via the raw wire face (inside an open remote transaction;
/// decoded strings are arena-owned — consume before the tx deinits).
pub fn listCharges(tx: anytype, arena: std.mem.Allocator) ![]Charge {
    const serials = try tx.allInstances(classIdOf(Charge));
    var out: std.ArrayList(Charge) = .empty;
    for (serials) |s| {
        const raw = tx.read(s) catch continue; // absent: skip
        const c = zom.codec.decode(Charge, raw.payload, arena) catch continue;
        try out.append(arena, c);
    }
    return out.items;
}
