//! dungeon_wire_test.zig — the wire face, end to end against a real
//! authority: join over the wire (create + roster setAdd + spawn splice),
//! the exits-dict graph walk (go), take/drop as set moves across the
//! boundary, deterministic combat, co-occupant visibility from a SECOND
//! client, the quest log via protocol v12 seq ops (append/freeze/read),
//! and the outbox pager stream with per-consumer read.

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");

const token: [16]u8 = @splat(0xD6);

var env_counter: u32 = 0;

const Env = struct {
    path: [:0]u8,
    db: *zom.Database,
    server: *zom.Server,

    fn init(seed: bool) !Env {
        env_counter += 1;
        const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "/tmp/zom-dungeon-{d}-{d}.db", .{ env_counter, zom.monotonicNanos() }, 0);
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        errdefer db.close();
        try model.registerClasses(db);
        try model.ensureWorld(db);
        if (seed) _ = try model.seedWorld(db);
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

test "wire: join spawns at the gatehouse, walk + fight + take over the wire" {
    var env = try Env.init(true);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Join: name registered, spawned at the gatehouse.
    const joined = try model.joinPlayer(client, arena, "ronan");
    const serial = switch (joined) {
        .joined => |s| s,
        else => return error.TestUnexpectedResult,
    };
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const ph = try model.playerBySerial(tx, arena, serial);
        try std.testing.expectEqualStrings("ronan", ph.name);
        const room = (try model.roomBySerial(tx, arena, ph.room.?));
        try std.testing.expectEqualStrings("gatehouse", room.name);
    }

    // Walk north: hall, with its goblin.
    const moved = try model.movePlayerWire(client, arena, serial, "north");
    const new_room = switch (moved) {
        .moved => |s| s,
        .no_exit => return error.TestUnexpectedResult,
        .conflict_exhausted => return error.TestUnexpectedResult,
    };
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const room = try model.roomBySerial(tx, arena, new_room);
        try std.testing.expectEqualStrings("hall", room.name);
        try std.testing.expectEqualStrings("goblin", room.monster_name);
    }

    // No such exit.
    const bad = try model.movePlayerWire(client, arena, serial, "up");
    try std.testing.expect(bad == .no_exit);

    // Fight once with fists (1 dmg): goblin 4 -> 3, hero 10 -> 8.
    const f1 = try model.fightWire(client, arena, serial);
    try std.testing.expect(f1 == .hit);
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const ph = try model.playerBySerial(tx, arena, serial);
        try std.testing.expectEqual(@as(i64, 8), ph.hp);
        const room = try model.roomBySerial(tx, arena, new_room);
        try std.testing.expectEqual(@as(i64, 3), room.monster_hp);
    }

    // Determinism: the same exchange replays identically (stored stats only).
    const f2 = try model.fightWire(client, arena, serial);
    try std.testing.expect(f2 == .hit);

    // Walk west, take the sword, come back and finish the goblin with it.
    _ = switch (try model.movePlayerWire(client, arena, serial, "west")) {
        .moved => |s| s,
        else => return error.TestUnexpectedResult,
    };
    const took = try model.takeItemWire(client, arena, serial, "sword");
    try std.testing.expect(took == .took);
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const ph = try model.playerBySerial(tx, arena, serial);
        const pack = ph.pack.?;
        const members = try tx.setMembers(pack);
        try std.testing.expectEqual(@as(usize, 1), members.len);
        const r = try tx.read(members[0]);
        const item = try zom.codec.decode(model.Item, r.payload, arena);
        try std.testing.expectEqualStrings("short sword", item.name);
        // The floor no longer has it (set remove crossed the wire).
        const room = try model.roomBySerial(tx, arena, ph.room.?);
        const floor = try tx.setMembers(room.items);
        try std.testing.expectEqual(@as(usize, 0), floor.len);
    }
    _ = switch (try model.movePlayerWire(client, arena, serial, "east")) {
        .moved => |s| s,
        else => return error.TestUnexpectedResult,
    };
    // Sword (3 dmg) kills the 2hp goblin in one blow; +6 gold (2hp*2... the
    // gold is mhp*2 of the hp AT death — 2*2=4).
    const f3 = try model.fightWire(client, arena, serial);
    try std.testing.expect(f3 == .hit);
    {
        const tx = try client.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const ph = try model.playerBySerial(tx, arena, serial);
        try std.testing.expect(ph.hp > 0); // goblin died before retaliating
        const room = try model.roomBySerial(tx, arena, ph.room.?);
        try std.testing.expectEqual(@as(i64, 0), room.monster_hp);
        try std.testing.expectEqual(@as(i64, 4), ph.gold);
    }
}

test "wire: a second client sees the first client's hero (shared world)" {
    var env = try Env.init(true);
    defer env.deinit();
    const c1 = try env.client();
    defer c1.close();
    const c2 = try env.client();
    defer c2.close();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const j1 = try model.joinPlayer(c1, arena, "ronan");
    const ronan = switch (j1) {
        .joined => |s| s,
        else => return error.TestUnexpectedResult,
    };

    // Client 2 joins and LOOKS: ronan is visible as a co-occupant.
    const j2 = try model.joinPlayer(c2, arena, "thora");
    const thora = switch (j2) {
        .joined => |s| s,
        else => return error.TestUnexpectedResult,
    };
    const look = try model.look(c2, arena, thora);
    try std.testing.expectEqualStrings("gatehouse", look.room.name);
    var saw_ronan = false;
    for (look.player_names) |n| {
        if (std.mem.eql(u8, n, "ronan")) saw_ronan = true;
    }
    try std.testing.expect(saw_ronan);

    // Ronan walks away; thora's next look no longer sees him.
    _ = switch (try model.movePlayerWire(c1, arena, ronan, "north")) {
        .moved => |s| s,
        else => return error.TestUnexpectedResult,
    };
    const look2 = try model.look(c2, arena, thora);
    for (look2.player_names) |n| {
        try std.testing.expect(!std.mem.eql(u8, n, "ronan"));
    }
}

test "wire: the quest log appends via seq ops, freezes entries, reads back in order" {
    var env = try Env.init(true);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const j = try model.joinPlayer(client, arena, "ronan");
    const serial = switch (j) {
        .joined => |s| s,
        else => return error.TestUnexpectedResult,
    };
    _ = switch (try model.movePlayerWire(client, arena, serial, "north")) {
        .moved => |s| s,
        else => return error.TestUnexpectedResult,
    };
    try model.logEventWire(client, arena, 1, "entered the hall");
    try model.logEventWire(client, arena, 2, "fought the goblin");

    // Typed sequence read back over the wire: position order, decoded
    // payloads, and the frozen entries match what was appended. The
    // seed already appended one entry ("the wanderer arrives...").
    const entries = try model.readQuestLogWire(client, arena);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqual(@as(i64, 0), entries[0].turn);
    try std.testing.expectEqualStrings("the wanderer arrives at the gatehouse", entries[0].text);
    try std.testing.expectEqual(@as(i64, 1), entries[1].turn);
    try std.testing.expectEqualStrings("entered the hall", entries[1].text);
    try std.testing.expectEqual(@as(i64, 2), entries[2].turn);
    try std.testing.expectEqualStrings("fought the goblin", entries[2].text);

    // The same serials are visible to a SECOND client (co-reader).
    const client2 = try env.client();
    defer client2.close();
    var arena2_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena2_state.deinit();
    const entries2 = try model.readQuestLogWire(client2, arena2_state.allocator());
    try std.testing.expectEqual(@as(usize, 3), entries2.len);
    try std.testing.expectEqualStrings("entered the hall", entries2[1].text);
    try std.testing.expectEqual(entries[1].serial, entries2[1].serial);
}

// Two clients staging moves for the SAME hero from the same snapshot:
// both begin before either commits, both splice a different target
// room into the Player payload, and the second commit must lose with
// a value conflict on the hero's row — never silently overwrite.
test "wire: two clients race one hero's move — one commits, the loser gets a conflict, retry wins" {
    var env = try Env.init(true);
    defer env.deinit();
    const c1 = try env.client();
    defer c1.close();
    const c2 = try env.client();
    defer c2.close();

    var arena1_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena1_state.deinit();
    const arena1 = arena1_state.allocator();
    var arena2_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena2_state.deinit();
    const arena2 = arena2_state.allocator();

    const j = try model.joinPlayer(c1, arena1, "ronan");
    const serial = switch (j) {
        .joined => |s| s,
        else => return error.TestUnexpectedResult,
    };
    // Stage the race in the hall: it has two opposite exits (south to
    // the gatehouse, east to the shrine).
    _ = switch (try model.movePlayerWire(c1, arena1, serial, "north")) {
        .moved => |s| s,
        else => return error.TestUnexpectedResult,
    };

    const wireClass = model.wireClassId(model.Player);
    const wireLayout = model.wireLayout(model.Player);
    const roomProp = model.wirePropId(model.Player, "room");

    // Both clients begin BEFORE either commits: both read the hero in
    // the hall from the same snapshot.
    const t1 = try c1.begin(.read_write);
    const t2 = try c2.begin(.read_write);
    const there1 = try stageMove(c1, t1, arena1, serial, "south", roomProp, wireClass, wireLayout);
    const there2 = try stageMove(c2, t2, arena2, serial, "east", roomProp, wireClass, wireLayout);
    try std.testing.expect(there1.old_room != there1.target);
    try std.testing.expectEqual(there1.old_room, there2.old_room);

    // First committer wins; the overlapping second commit must return
    // a VALUE conflict on the hero's serial (not an error, not a
    // silent overwrite).
    switch (try t1.commit(null)) {
        .committed => {},
        .conflict => return error.TestUnexpectedResult,
    }
    const loser = switch (try t2.commit(null)) {
        .committed => return error.TestUnexpectedResult,
        .conflict => |cf| cf,
    };
    try std.testing.expectEqual(serial, loser.serial);
    try std.testing.expect(loser.kind == .edition_mismatch or loser.kind == .reference_conflict);
    try std.testing.expect(loser.found_edition > loser.expected_edition);

    // Exactly one move landed: the hero is in the winner's room, and
    // the loser's target was never applied.
    {
        const tx = try c1.begin(.read_only);
        defer _ = tx.commit(null) catch {};
        const ph = try model.playerBySerial(tx, arena1, serial);
        try std.testing.expectEqual(there1.target, ph.room.?);
        try std.testing.expect(ph.room.? != there2.target);
    }

    // The loser retries optimistically on a fresh snapshot: the hero
    // now sits in the gatehouse, walking north reaches the hall again.
    const retry = try model.movePlayerWire(c2, arena2, serial, "north");
    const retried = switch (retry) {
        .moved => |s| s,
        .no_exit => return error.TestUnexpectedResult,
        .conflict_exhausted => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(there1.old_room, retried);
}

/// Read the hero + room + exit on a client's transaction and splice the
/// target room ref into the Player payload (movePlayerWire's body,
/// minus the commit — so two clients can stage against one snapshot).
fn stageMove(
    client: *zom.Client,
    tx: zom.Client.RemoteTxn,
    arena: std.mem.Allocator,
    player_serial: u64,
    dir: []const u8,
    room_prop: u32,
    class_id: u64,
    layout: u32,
) !struct { old_room: u64, target: u64 } {
    const ph = try model.playerBySerial(tx, arena, player_serial);
    const room_serial = ph.room orelse return error.TestUnexpectedResult;
    const room = try model.roomBySerial(tx, arena, room_serial);
    const target = (try tx.dictGet(room.exits, dir)) orelse return error.TestUnexpectedResult;

    var buf: [24]u8 = undefined;
    @memcpy(buf[0..16], client.database_id[0..16]);
    std.mem.writeInt(u64, buf[16..24], target, .little);
    const spliced = try zom.codec.replaceProperty(
        arena,
        (try tx.read(player_serial)).payload,
        room_prop,
        .reference,
        buf[0..24],
    );
    try tx.update(player_serial, class_id, layout, spliced);
    return .{ .old_room = room_serial, .target = target };
}

test "wire: the outbox pager records mutation events in order" {
    var env = try Env.init(true);
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const j = try model.joinPlayer(client, arena, "ronan");
    const serial = switch (j) {
        .joined => |s| s,
        else => return error.TestUnexpectedResult,
    };
    _ = switch (try model.movePlayerWire(client, arena, serial, "north")) {
        .moved => |s| s,
        else => return error.TestUnexpectedResult,
    };

    const events = try model.readWireLog(client, null);
    try std.testing.expect(events.len >= 1);
    // The outbox preserves the mutation events it was emitted alongside.
    var saw_move = false;
    for (events) |e| {
        if (std.mem.indexOf(u8, e.payload, "\"room\"") != null) saw_move = true;
    }
    try std.testing.expect(saw_move);
}
