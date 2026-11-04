//! model.zig — the auction-house domain model and the shared remote
//! operations every console (and the test suite) is built on.
//!
//! Class graph:
//!
//!   House (singleton, root "house")
//!     └── Lot    [rel 300, member key = lot_no (unique)]
//!           ├── Bid   [rel 301, member key = rank (non-unique)]
//!           └── winner: Bid [rel 302, plain inverse, nullify]
//!
//! `rank` is the negated bid amount: member-key dictionaries iterate in
//! ascending key order, so ascending rank is descending amount — the top
//! bid is always the first entry, and the keys alone (no payloads) are
//! enough to price a lot.

const std = @import("std");
const zom = @import("zom");
// Class metadata (`pub const zom`) shadows the module name inside types.
const Ref = zom.Ref;

// ---------------------------------------------------------------------------
// Identifiers
// ---------------------------------------------------------------------------

pub const house_class_id: u64 = 23000;
pub const lot_class_id: u64 = 23001;
pub const bid_class_id: u64 = 23002;
pub const user_class_id: u64 = 23003;
pub const window_class_id: u64 = 23004;

pub const rel_house_lots: u32 = 300;
pub const lot_no_prop: u32 = 5; // Lot.lot_no (auto-increment per house)
pub const rel_lot_bids: u32 = 301;
pub const rel_lot_winner: u32 = 302;
pub const rel_house_users: u32 = 303;
pub const rel_house_windows: u32 = 304;

pub const method_settle: u32 = 400;

pub const default_wire_port: u16 = 7900;
pub const default_http_port: u16 = 7910;
pub const default_token = [16]u8{ 0xA7, 0xA7, 0xA7, 0xA7, 0xA7, 0xA7, 0xA7, 0xA7, 0xA7, 0xA7, 0xA7, 0xA7, 0xA7, 0xA7, 0xA7, 0xA7 };

/// Minimum step a new bid must clear over the current top bid.
pub const min_increment_cents: i64 = 100;

pub const status_open: i64 = 0;
pub const status_sold: i64 = 1;
pub const status_passed: i64 = 2;

pub fn statusName(status: i64) []const u8 {
    return switch (status) {
        status_open => "OPEN",
        status_sold => "SOLD",
        status_passed => "PASSED",
        else => "??",
    };
}

// ---------------------------------------------------------------------------
// Classes
// ---------------------------------------------------------------------------

pub const House = struct {
    pub const zom = .{
        .class_id = house_class_id,
        .layout_version = 1,
        .property_ids = .{ .name = 1 },
    };
    name: []const u8 = "phillips",
};

pub const Lot = struct {
    pub const zom = .{
        .class_id = lot_class_id,
        .layout_version = 1,
        .property_ids = .{
            .title = 1,
            .description = 2,
            .reserve_cents = 3,
            .status = 4,
            .lot_no = lot_no_prop,
            .created_ms = 6,
            .winner_bid = 7,
            .hammer_cents = 8,
            .house = 9,
        },
        .auto_increment = .{
            .lot_no = .{ .per = .house },
        },
        .relationships = .{
            .house = .{
                .id = rel_house_lots,
                .cardinality = .one_to_many,
                .on_delete = .restrict,
                .member_key = .{ .field = .lot_no, .unique = true },
            },
            .winner_bid = .{
                .id = rel_lot_winner,
                .cardinality = .one_to_one,
                .on_delete = .nullify,
            },
        },
    };
    title: []const u8,
    description: []const u8 = "",
    reserve_cents: i64,
    status: i64 = status_open,
    lot_no: i64,
    created_ms: i64 = 0,
    winner_bid: ?Ref(Bid) = null,
    hammer_cents: i64 = 0,
    house: Ref(House),
};

pub const Bid = struct {
    pub const zom = .{
        .class_id = bid_class_id,
        .layout_version = 1,
        .property_ids = .{
            .bidder = 1,
            .amount_cents = 2,
            .rank = 3,
            .created_ms = 4,
            .lot = 5,
        },
        .relationships = .{
            .lot = .{
                .id = rel_lot_bids,
                .cardinality = .one_to_many,
                .on_delete = .cascade,
                .member_key = .{ .field = .rank, .unique = false },
            },
        },
    };
    bidder: []const u8,
    amount_cents: i64,
    /// Negated amount: ascending member-key order == descending bid.
    rank: i64,
    created_ms: i64 = 0,
    lot: Ref(Lot),
};

/// A paddle holder — the web bidder's account. The passphrase is a
/// bcrypt string hash; the paddle number is the unique member key,
/// allocated sequentially by the registrar.
pub const User = struct {
    pub const zom = .{
        .class_id = user_class_id,
        .layout_version = 1,
        .property_ids = .{
            .name = 1,
            .passphrase_hash = 2,
            .paddle_no = 3,
            .created_ms = 4,
            .house = 5,
        },
        .relationships = .{
            .house = .{
                .id = rel_house_users,
                .cardinality = .one_to_many,
                .on_delete = .restrict,
                .member_key = .{ .field = .paddle_no, .unique = true },
            },
        },
    };
    name: []const u8,
    passphrase_hash: []const u8,
    paddle_no: i64,
    created_ms: i64 = 0,
    house: Ref(House),
};

/// A lot's closing window (the hammer's pace). One per lot, keyed by
/// lot_no; `closes_ms` is monotonic-milliseconds in the authority's
/// clock domain (the only process that reads it meaningfully). No
/// string fields — safe to copy out of a transaction by value.
pub const Window = struct {
    pub const zom = .{
        .class_id = window_class_id,
        .layout_version = 1,
        .property_ids = .{
            .lot_no = 1,
            .closes_ms = 2,
            .extends_count = 3,
            .created_ms = 4,
            .house = 5,
        },
        .relationships = .{
            .house = .{
                .id = rel_house_windows,
                .cardinality = .one_to_many,
                .on_delete = .restrict,
                .member_key = .{ .field = .lot_no, .unique = true },
            },
        },
    };
    lot_no: i64,
    closes_ms: i64,
    extends_count: i64 = 0,
    created_ms: i64 = 0,
    house: Ref(House),
};

/// A bid landing inside the final soft-close window pushes the hammer
/// this far out (classic anti-sniping soft close).
pub const soft_close_ms: i64 = 30_000;

pub fn registerClasses(db: *zom.Database) !void {
    try db.registerClass(House);
    try db.registerClass(Lot);
    try db.registerClass(Bid);
    try db.registerClass(User);
    try db.registerClass(Window);
}

/// Create the House singleton on first boot (idempotent).
pub fn ensureHouse(db: *zom.Database) !void {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    if (try tx.getRoot(House, "house")) |_| return; // already there
    const house = try tx.create(House, .{});
    try tx.setRoot("house", house);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

// ---------------------------------------------------------------------------
// Money
// ---------------------------------------------------------------------------

/// "$1,234.56" (fits in 24 bytes for any i64 cents value).
pub fn fmtMoney(buf: []u8, cents: i64) []const u8 {
    const neg = cents < 0;
    const abs: u64 = @intCast(if (neg) -cents else cents);
    const dollars = abs / 100;
    const rem = abs % 100;
    var digits: [20]u8 = undefined;
    const n = std.fmt.bufPrint(&digits, "{d}", .{dollars}) catch return "?";
    var i: usize = 0;
    if (i < buf.len) {
        buf[i] = '$';
        i += 1;
    }
    if (neg and dollars > 0) {
        if (i < buf.len) {
            buf[i] = '-';
            i += 1;
        }
    }
    var d: usize = 0;
    while (d < n.len) : (d += 1) {
        if (d > 0 and (n.len - d) % 3 == 0) {
            if (i < buf.len) {
                buf[i] = ',';
                i += 1;
            }
        }
        if (i < buf.len) {
            buf[i] = digits[d];
            i += 1;
        }
    }
    const tail = std.fmt.bufPrint(buf[i..], ".{d:0>2}", .{rem}) catch return "?";
    return buf[0 .. i + tail.len];
}

/// Parse "120", "120.5" or "120.50" into cents.
pub fn parseMoney(s: []const u8) ?i64 {
    var dollars: []const u8 = s;
    var cents: []const u8 = "0";
    if (std.mem.indexOfScalar(u8, s, '.')) |dot| {
        dollars = s[0..dot];
        cents = s[dot + 1 ..];
        if (cents.len > 2) return null;
    }
    const d = std.fmt.parseInt(i64, dollars, 10) catch return null;
    var frac: i64 = 0;
    if (cents.len == 1) {
        frac = std.fmt.parseInt(i64, cents, 10) catch return null;
        frac *= 10;
    } else if (cents.len == 2) {
        frac = std.fmt.parseInt(i64, cents, 10) catch return null;
    }
    if (d < 0 or frac < 0) return null;
    return d * 100 + frac;
}

// ---------------------------------------------------------------------------
// Shared views + payload helpers
// ---------------------------------------------------------------------------

pub const LotView = struct {
    serial: u64,
    lot: Lot,
};

pub const BidView = struct {
    serial: u64,
    bid: Bid,
};

/// Encode a typed value into a canonical payload for the raw remote ops.
pub fn encodePayload(comptime T: type, arena: std.mem.Allocator, value: *const T) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(T, arena, value, &buf);
    return buf.items;
}

pub fn refFor(comptime T: type, database_id: [16]u8, serial: u64) Ref(T) {
    return Ref(T).fromOid(.{ .database_id = database_id, .serial = serial });
}

/// The house serial (raw face — remote transactions): getRoot(name).
pub fn houseSerial(tx: anytype) !?u64 {
    const root = try tx.getRoot("house");
    return if (root) |r| r.serial else null;
}

/// The house ref (typed face — embedded transactions): getRoot(T, name).
pub fn houseRef(tx: anytype) !?Ref(House) {
    return try tx.getRoot(House, "house");
}

/// Sort raw member-key entries by ascending decoded i64 key (rank):
/// the first entries are the highest bids.
fn rankLess(_: void, a: zom.Client.RemoteTxn.RawEntry, b: zom.Client.RemoteTxn.RawEntry) bool {
    const ka = zom.decodeKey(i64, a.key) catch return false;
    const kb = zom.decodeKey(i64, b.key) catch return false;
    return ka < kb;
}

/// All lots ordered by lot_no (ascending). One readBatch for payloads —
/// unchanged lots are served from the client's edition cache.
pub fn listLots(tx: anytype, arena: std.mem.Allocator) ![]LotView {
    const house = (try houseSerial(tx)) orelse return error.NoHouse;
    const raw = try tx.mkEntries(rel_house_lots, house);
    var serials = try arena.alloc(u64, raw.len);
    for (raw, 0..) |e, i| serials[i] = e.member;
    const entries = try tx.readBatch(serials);
    var out = try arena.alloc(LotView, raw.len);
    var n: usize = 0;
    for (raw, 0..) |e, i| {
        if (!entries[i].present) continue;
        const lot = zom.codec.decode(Lot, entries[i].payload, arena) catch continue;
        out[n] = .{ .serial = e.member, .lot = lot };
        n += 1;
    }
    // mkEntries is ordered by key (lot_no); keep a guaranteed order even
    // when entries were missing.
    const items = out[0..n];
    std.mem.sort(LotView, items, {}, struct {
        fn less(_: void, a: LotView, b: LotView) bool {
            return a.lot.lot_no < b.lot.lot_no;
        }
    }.less);
    return items;
}

/// The top `max` bids on a lot, highest amount first.
pub fn topBids(tx: anytype, arena: std.mem.Allocator, lot_serial: u64, max: usize) ![]BidView {
    const raw = try tx.mkEntries(rel_lot_bids, lot_serial);
    const sorted = try arena.dupe(zom.Client.RemoteTxn.RawEntry, raw);
    std.mem.sort(zom.Client.RemoteTxn.RawEntry, sorted, {}, rankLess);
    const count = @min(max, sorted.len);
    var serials = try arena.alloc(u64, count);
    for (sorted[0..count], 0..) |e, i| serials[i] = e.member;
    const entries = try tx.readBatch(serials);
    var out = try arena.alloc(BidView, count);
    var n: usize = 0;
    for (serials, 0..) |s, i| {
        if (!entries[i].present) continue;
        const bid = zom.codec.decode(Bid, entries[i].payload, arena) catch continue;
        out[n] = .{ .serial = s, .bid = bid };
        n += 1;
    }
    return out[0..n];
}

/// Current top bid amount on a lot (0 when no bids), from keys alone.
pub fn topBidCents(tx: anytype, lot_serial: u64) !i64 {
    const raw = try tx.mkEntries(rel_lot_bids, lot_serial);
    var best: i64 = 0;
    for (raw) |e| {
        const rank = zom.decodeKey(i64, e.key) catch continue;
        const amount = -rank;
        if (amount > best) best = amount;
    }
    return best;
}

// ---------------------------------------------------------------------------
// Console operations (shared by the REPLs and the tests)
// ---------------------------------------------------------------------------

pub const BidOutcome = union(enum) {
    accepted: struct { serial: u64, commit: u64, attempts: u8 },
    rejected: []const u8, // domain reason (lot closed, under minimum…)
    conflict_exhausted,
};

/// Place a bid as an optimistic remote transaction. Losing an outbid race
/// surfaces as a collection conflict on the lot's bid dictionary; the
/// operation retries against fresh state.
pub fn placeBid(
    client: *zom.Client,
    arena: std.mem.Allocator,
    bidder: []const u8,
    lot_no: i64,
    amount_cents: i64,
) !BidOutcome {
    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) sleepMs(10 * attempt);

        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        // Read set: house root, the lot dictionary, the lot itself, and
        // the bid dictionary — all validated at commit.
        const lot = (try findLotByNo(tx, arena, lot_no)) orelse
            return .{ .rejected = "no such lot" };
        if (lot.lot.status != status_open)
            return .{ .rejected = "lot is closed" };

        const top = try topBidCents(tx, lot.serial);
        const floor = if (top > 0) top + min_increment_cents else lot.lot.reserve_cents;
        if (amount_cents < floor) {
            var buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "bid must be at least {s} (top {s}, min step {s})", .{
                fmtMoney(&money_buf_1, floor),
                fmtMoney(&money_buf_2, top),
                fmtMoney(&money_buf_3, min_increment_cents),
            }) catch "bid too low";
            return .{ .rejected = try arena.dupe(u8, msg) };
        }

        const now: i64 = @intCast(@divTrunc(zom.monotonicNanos(), std.time.ns_per_ms));
        const value = Bid{
            .bidder = bidder,
            .amount_cents = amount_cents,
            .rank = -amount_cents,
            .created_ms = now,
            .lot = refFor(Lot, client.database_id, lot.serial),
        };
        const payload = try encodePayload(Bid, arena, &value);
        const bid_serial = (try tx.create(bid_class_id, 1, payload)).serial;
        // Bids are immutable from birth: freeze within the same
        // transaction that creates them.
        try tx.freeze(bid_serial);

        switch (try tx.commit(null)) {
            .committed => |cm| return .{ .accepted = .{ .serial = bid_serial, .commit = cm.commit_sequence, .attempts = attempt + 1 } },
            .conflict => |cf| {
                if (attempt == 5) std.log.debug("bid conflict: {s}(serial={d}, expected={d}, found={d})", .{ @tagName(cf.kind), cf.serial, cf.expected_edition, cf.found_edition });
                continue; // lost the race — re-read and retry
            },
        }
    }
    return .conflict_exhausted;
}

var money_buf_1: [24]u8 = undefined;
var money_buf_2: [24]u8 = undefined;
var money_buf_3: [24]u8 = undefined;

pub fn findLotByNo(tx: anytype, arena: std.mem.Allocator, lot_no: i64) !?LotView {
    const lots = try listLots(tx, arena);
    for (lots) |l| {
        if (l.lot.lot_no == lot_no) return l;
    }
    return null;
}

/// Create a lot (auctioneer). Allocation of the lot number races with
/// other auctioneers on the House object's edition; retried.
pub fn createLot(
    client: *zom.Client,
    arena: std.mem.Allocator,
    title: []const u8,
    description: []const u8,
    reserve_cents: i64,
) !union(enum) { created: LotView, conflict_exhausted } {
    const house_serial = blk: {
        const tx0 = try client.begin(.read_only);
        defer _ = tx0.commit(null) catch {};
        break :blk (try houseSerial(tx0)) orelse return error.NoHouse;
    };

    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        const now: i64 = @intCast(@divTrunc(zom.monotonicNanos(), std.time.ns_per_ms));
        var value = Lot{
            .title = title,
            .description = description,
            .reserve_cents = reserve_cents,
            .lot_no = 0, // assign-me: the authority numbers the lot per house
            .created_ms = now,
            .house = refFor(House, client.database_id, house_serial),
        };
        const res = try tx.create(lot_class_id, 1, try encodePayload(Lot, arena, &value));
        for (res.assigned) |ap| {
            if (ap.property_id == lot_no_prop) value.lot_no = @intCast(ap.value);
        }
        switch (try tx.commit(null)) {
            .committed => return .{ .created = .{ .serial = res.serial, .lot = value } },
            .conflict => {},
        }
    }
    return .conflict_exhausted;
}

pub const SettleResult = struct {
    status: u8, // 1 sold, 2 passed in
    winner_serial: u64, // 0 when passed in
    hammer_cents: i64,
    bid_count: u32,
};

/// Close a lot by running the authority-registered settle method inside
/// the caller's write transaction (atomic: status + winner + freeze).
pub fn settleLot(client: *zom.Client, lot_serial: u64) !SettleResult {
    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};
        var input: [8]u8 = undefined;
        std.mem.writeInt(u64, &input, lot_serial, .little);
        const out = try tx.executeMethod(method_settle, &input);
        if (out.len < 21) return error.BadMethodOutput;
        switch (try tx.commit(null)) {
            .committed => {},
            .conflict => continue,
        }
        const st = out[0];
        if (st == 3) return error.LotNotOpen; // encoded outcome (see settleRun)
        return .{
            .status = st,
            .winner_serial = std.mem.readInt(u64, out[1..9], .little),
            .hammer_cents = @bitCast(std.mem.readInt(u64, out[9..17], .little)),
            .bid_count = std.mem.readInt(u32, out[17..21], .little),
        };
    }
    return error.ConflictExhausted;
}

// ---------------------------------------------------------------------------
// Paddles (web bidders)
// ---------------------------------------------------------------------------

pub const UserView = struct { serial: u64, user: User };

pub const RegisterOutcome = union(enum) {
    created: UserView,
    name_taken,
};

fn paddleLess(_: void, a: UserView, b: UserView) bool {
    return a.user.paddle_no < b.user.paddle_no;
}

/// All paddle holders, ascending paddle number (raw face — remote
/// transactions: the auctioneer's `paddles` console command).
pub fn listUsers(tx: anytype, arena: std.mem.Allocator) ![]UserView {
    const house = (try houseSerial(tx)) orelse return error.NoHouse;
    const raw = try tx.mkEntries(rel_house_users, house);
    var serials = try arena.alloc(u64, raw.len);
    for (raw, 0..) |e, i| serials[i] = e.member;
    const entries = try tx.readBatch(serials);
    var out = try arena.alloc(UserView, raw.len);
    var n: usize = 0;
    for (raw, 0..) |e, i| {
        if (!entries[i].present) continue;
        const user = zom.codec.decode(User, entries[i].payload, arena) catch continue;
        out[n] = .{ .serial = e.member, .user = user };
        n += 1;
    }
    const items = out[0..n];
    std.mem.sort(UserView, items, {}, paddleLess);
    return items;
}

/// Register a paddle holder through the embedded session (the HTTP
/// registrar). Typed face. Paddle numbers are allocated max+1; the name
/// uniqueness check runs against the live dictionary, the HTTP layer
/// serialises registrations behind one mutex, and the unique member key
/// on paddle_no backstops races at commit.
pub fn registerUser(
    db: *zom.Database,
    arena: std.mem.Allocator,
    name: []const u8,
    passphrase_hash: []const u8,
) !RegisterOutcome {
    _ = arena;
    var session = db.session();
    defer session.deinit();
    var attempt: u8 = 0;
    while (attempt < 4) : (attempt += 1) {
        if (attempt > 0) sleepMs(5);
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const house = (try houseRef(&tx)) orelse return error.NoHouse;

        var max_paddle: i64 = 0;
        var it = try tx.mkIter(house, User, .house);
        while (it.next()) |entry| {
            const existing = try tx.get(entry.member, .name);
            if (std.mem.eql(u8, existing, name)) return .{ .name_taken = {} };
            const p = try tx.get(entry.member, .paddle_no);
            if (p > max_paddle) max_paddle = p;
        }

        const value = User{
            .name = name,
            .passphrase_hash = passphrase_hash,
            .paddle_no = max_paddle + 1,
            .created_ms = @intCast(@divTrunc(zom.monotonicNanos(), std.time.ns_per_ms)),
            .house = house,
        };
        const ref = try tx.create(User, value);
        switch (try tx.commit()) {
            .committed => return .{ .created = .{ .serial = ref.oid.serial, .user = value } },
            .conflict => continue,
        }
    }
    return error.Raced;
}

/// Look up a paddle holder by name (embedded, read-only, typed face).
/// Returned strings are duped into `arena` — transaction memory dies
/// with the tx.
pub fn findUser(db: *zom.Database, arena: std.mem.Allocator, name: []const u8) !?UserView {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    const house = (try houseRef(&tx)) orelse return null;
    var it = try tx.mkIter(house, User, .house);
    while (it.next()) |entry| {
        const existing = try tx.get(entry.member, .name);
        if (std.mem.eql(u8, existing, name)) {
            return .{ .serial = entry.member.oid.serial, .user = .{
                .name = try arena.dupe(u8, existing),
                .passphrase_hash = try arena.dupe(u8, try tx.get(entry.member, .passphrase_hash)),
                .paddle_no = try tx.get(entry.member, .paddle_no),
                .created_ms = try tx.get(entry.member, .created_ms),
                .house = house,
            } };
        }
    }
    return null;
}

// ---------------------------------------------------------------------------
// Lot windows (the hammer's pace)
// ---------------------------------------------------------------------------

pub const HammerDecision = struct { close: bool, new_closes_ms: ?i64 };

/// The pure close rule, shared by the authority's closer thread and the
/// tests. When the window is due, a top bid that landed inside the final
/// soft-close span pushes the hammer out to bid_time + soft_close (once
/// per extension); otherwise the hammer falls.
pub fn hammerDecision(now_ms: i64, closes_ms: i64, last_bid_ms: i64) HammerDecision {
    if (now_ms < closes_ms) return .{ .close = false, .new_closes_ms = null };
    if (last_bid_ms > 0 and last_bid_ms > closes_ms - soft_close_ms) {
        const proposed = last_bid_ms + soft_close_ms;
        if (proposed > now_ms) return .{ .close = false, .new_closes_ms = proposed };
    }
    return .{ .close = true, .new_closes_ms = null };
}

/// All windows (embedded, typed face). No strings — values copy safely.
pub fn listWindows(db: *zom.Database, alloc: std.mem.Allocator) ![]Window {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();
    const house = (try houseRef(&tx)) orelse return error.NoHouse;
    var out: std.ArrayList(Window) = .empty;
    errdefer out.deinit(alloc);
    var it = try tx.mkIter(house, Window, .house);
    while (it.next()) |entry| {
        try out.append(alloc, .{
            .lot_no = try tx.get(entry.member, .lot_no),
            .closes_ms = try tx.get(entry.member, .closes_ms),
            .extends_count = try tx.get(entry.member, .extends_count),
            .created_ms = try tx.get(entry.member, .created_ms),
            .house = house,
        });
    }
    return try out.toOwnedSlice(alloc);
}

/// The window governing `lot_no`, or null (embedded, typed face).
pub fn windowForLot(tx: anytype, lot_no: i64) !?Window {
    const house = (try houseRef(tx)) orelse return null;
    var it = try tx.mkIter(house, Window, .house);
    while (it.next()) |entry| {
        if (try tx.get(entry.member, .lot_no) == lot_no) {
            return .{
                .lot_no = lot_no,
                .closes_ms = try tx.get(entry.member, .closes_ms),
                .extends_count = try tx.get(entry.member, .extends_count),
                .created_ms = try tx.get(entry.member, .created_ms),
                .house = house,
            };
        }
    }
    return null;
}

/// Create or adjust a lot's window (embedded, typed face). Retried on
/// conflict; the unique lot_no member key backstops duplicate creates.
pub fn setWindow(db: *zom.Database, lot_no: i64, closes_ms: i64) !void {
    var session = db.session();
    defer session.deinit();
    var attempt: u8 = 0;
    while (attempt < 4) : (attempt += 1) {
        if (attempt > 0) sleepMs(5);
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const house = (try houseRef(&tx)) orelse return error.NoHouse;
        var ref_out: ?Ref(Window) = null;
        var it = try tx.mkIter(house, Window, .house);
        while (it.next()) |entry| {
            if (try tx.get(entry.member, .lot_no) == lot_no) ref_out = entry.member;
        }
        if (ref_out) |ref| {
            try tx.set(ref, .closes_ms, closes_ms);
        } else {
            _ = try tx.create(Window, .{
                .lot_no = lot_no,
                .closes_ms = closes_ms,
                .extends_count = 0,
                .created_ms = @intCast(@divTrunc(zom.monotonicNanos(), std.time.ns_per_ms)),
                .house = house,
            });
        }
        switch (try tx.commit()) {
            .committed => return,
            .conflict => continue,
        }
    }
    return error.Raced;
}

/// Bump the extends counter when the closer thread soft-closes a lot.
pub fn noteExtend(db: *zom.Database, lot_no: i64, closes_ms: i64) !void {
    var session = db.session();
    defer session.deinit();
    var attempt: u8 = 0;
    while (attempt < 4) : (attempt += 1) {
        if (attempt > 0) sleepMs(5);
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const house = (try houseRef(&tx)) orelse return error.NoHouse;
        var it = try tx.mkIter(house, Window, .house);
        while (it.next()) |entry| {
            if (try tx.get(entry.member, .lot_no) == lot_no) {
                try tx.set(entry.member, .closes_ms, closes_ms);
                try tx.set(entry.member, .extends_count, try tx.get(entry.member, .extends_count) + 1);
                break;
            }
        }
        switch (try tx.commit()) {
            .committed => return,
            .conflict => continue,
        }
    }
    return error.Raced;
}

/// Delete a lot and (via the cascade policy) all of its bids.
/// Bids are frozen at birth (immutable audit trail) and cascade
/// refuses frozen children (spec "Deletion and ownership"), so the
/// whole cascade set is authority-thawed first — the sanctioned way to
/// destroy frozen history.
pub fn removeLot(client: *zom.Client, lot_serial: u64) !void {
    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};
        const bid_serials = try tx.inverseOf(rel_lot_bids, lot_serial);
        for (bid_serials) |s| try client.thaw(s);
        try client.thaw(lot_serial);
        try tx.delete(lot_serial);
        switch (try tx.commit(null)) {
            .committed => return,
            .conflict => {},
        }
    }
    return error.ConflictExhausted;
}

// ---------------------------------------------------------------------------
// libc helpers
// ---------------------------------------------------------------------------

const c = struct {
    pub const usleep = @extern(*const fn (c_uint) callconv(.c) void, .{ .name = "usleep" });
};

pub fn sleepMs(ms: u32) void {
    c.usleep(ms * 1000);
}
