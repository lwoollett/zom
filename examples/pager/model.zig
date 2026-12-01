//! model.zig — the pager domain model and the shared remote operations
//! every console (and the test suite) is built on.
//!
//! Class graph:
//!
//!   Team (singleton, root "team")
//!     └── Incident  [rel 400, member key = code (text, unique),
//!                    restrict]
//!
//! Surfaces exercised that no other example touches TOGETHER: the
//! durable outbox and the runtime notification TOPIC TARGET in one
//! story —
//!   • raising an incident stages the Incident object AND a durable
//!     `incident` outbox event in ONE wire transaction (atomic: a
//!     rollback — e.g. a duplicate code — emits nothing at all);
//!   • the authority subscribes with `Subscription.topic = "incident"`:
//!     the fourth notification target, so the on-call pager wakes on
//!     the durable commit without polling, filtered from unrelated
//!     topics by the dispatch path itself;
//!   • the digest process replays the SAME durable stream exactly-once
//!     with its own ack position (the outbox, not the hint, is the
//!     record of truth — the notification may be duplicated or lost).
//!
//! Also exercised: payload-level updates over the wire (decode the
//! actual payload, re-encode, update with the object's OWN class id),
//! freeze-at-resolution (durable immutability, ImmutableViolation on
//! any later mutation), and the unique member-key dictionary.

const std = @import("std");
const zom = @import("zom");
// A class's own `pub const zom = ...` shadows the module name inside
// field types — alias everything used in fields at file scope.
const Ref = zom.Ref;
const TimeStamp = zom.TimeStamp;
const codec = zom.codec;

// ---------------------------------------------------------------------------
// Identifiers (explicit ids so the raw wire face can name everything:
// RemoteTxn ops take class/property/relationship ids, not comptime selectors)
// ---------------------------------------------------------------------------

pub const team_class_id: u64 = 26000;
pub const incident_class_id: u64 = 26001;

pub const rel_team_incidents: u32 = 400;

pub const prop_code: u32 = 1;
pub const prop_title: u32 = 2;
pub const prop_severity: u32 = 3;
pub const prop_status: u32 = 4;
pub const prop_opened_at: u32 = 5;
pub const prop_team: u32 = 6;

/// The application topic every raise publishes to (durable outbox rows
/// AND notification target bytes — both name this exact string).
pub const topic_incident = "incident";
/// An unrelated topic the console can emit to show the filter working:
/// the pager never wakes for it.
pub const topic_noise = "noise";

/// Outbox consumer name for the digest process (its ack position lives
/// on the authority, set-max idempotent).
pub const digest_consumer = "digest";

pub const default_wire_port: u16 = 8400;
pub const default_token = [16]u8{
    0x70, 0x70, 0x70, 0x70, 0x70, 0x70, 0x70, 0x70,
    0x70, 0x70, 0x70, 0x70, 0x70, 0x70, 0x70, 0x70,
};

// ---------------------------------------------------------------------------
// Classes
// ---------------------------------------------------------------------------

pub const Team = struct {
    pub const zom = .{
        .class_id = team_class_id,
        .layout_version = 1,
        .property_ids = .{ .name = 1 },
    };
    name: []const u8 = "on-call",
};

pub const Incident = struct {
    pub const zom = .{
        .class_id = incident_class_id,
        .layout_version = 1,
        .property_ids = .{
            .code = 1,
            .title = 2,
            .severity = 3,
            .status = 4,
            .opened_at = 5,
            .team = 6,
        },
        .relationships = .{
            .team = .{
                .id = rel_team_incidents,
                .cardinality = .one_to_many,
                .on_delete = .restrict,
                .member_key = .{ .field = .code, .unique = true },
            },
        },
    };
    /// Short reference, e.g. "P1-203" — the unique dictionary key.
    code: []const u8,
    title: []const u8,
    /// 1 (critical) .. 3 (low).
    severity: i64,
    /// "open" | "acked" | "resolved".
    status: []const u8 = "open",
    opened_at: TimeStamp,
    team: Ref(Team),
};

pub fn registerClasses(db: *zom.Database) !void {
    try db.registerClass(Team);
    try db.registerClass(Incident);
}

pub fn classIdOf(comptime T: type) u64 {
    return comptime zom.schema.classDefOf(T).class_id;
}

/// Create the Team singleton on first boot (idempotent).
pub fn ensureTeam(db: *zom.Database) !void {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    if (try tx.getRoot(Team, "team")) |_| return;
    const team = try tx.create(Team, .{});
    try tx.setRoot("team", team);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

// ---------------------------------------------------------------------------
// Payload helpers (client side of the wire)
// ---------------------------------------------------------------------------

pub fn encodePayload(comptime T: type, arena: std.mem.Allocator, value: *const T) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try codec.encode(T, arena, value, &buf);
    return buf.items;
}

pub fn refFor(comptime T: type, database_id: [16]u8, serial: u64) Ref(T) {
    return Ref(T).fromOid(.{ .database_id = database_id, .serial = serial });
}

/// The team serial (raw face — remote transactions).
pub fn teamSerial(tx: anytype) !?u64 {
    const root = try tx.getRoot("team");
    return if (root) |r| r.serial else null;
}

// ---------------------------------------------------------------------------
// Raise (wire): create + durable event, atomic in ONE transaction
// ---------------------------------------------------------------------------

pub const RaiseOutcome = union(enum) {
    raised: u64, // the incident serial
    duplicate, // code already exists — a REJECTION, not a retry
    conflict_exhausted,
};

/// Raise an incident over the wire. The object creation and the durable
/// `incident` outbox event are staged in the SAME transaction: the
/// commit makes both visible together, a rollback (duplicate code,
/// conflict) leaves NEITHER. The notification the authority's topic
/// subscriber receives is best-effort — this event row is the record.
pub fn raise(
    client: *zom.Client,
    arena: std.mem.Allocator,
    code: []const u8,
    severity: i64,
    title: []const u8,
) !RaiseOutcome {
    const team = blk: {
        const tx0 = try client.begin(.read_only);
        defer _ = tx0.commit(null) catch {};
        break :blk (try teamSerial(tx0)) orelse return error.NoTeam;
    };

    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        const inc = Incident{
            .code = code,
            .title = title,
            .severity = severity,
            .status = "open",
            .opened_at = TimeStamp.fromMillis(zom.wallClockMillis()),
            .team = refFor(Team, client.database_id, team),
        };
        const payload = try encodePayload(Incident, arena, &inc);
        const res = try tx.create(classIdOf(Incident), 1, payload);

        // The durable event, atomic with the object: one commit, one
        // outbox row, one topic_event hint — or neither.
        var pbuf: [256]u8 = undefined;
        const event_payload = std.fmt.bufPrint(&pbuf, "{{\"code\":\"{s}\",\"severity\":{d},\"title\":\"{s}\",\"serial\":{d}}}", .{
            code, severity, title, res.serial,
        }) catch "{}";
        try tx.emitEvent(topic_incident, event_payload);

        switch (try tx.commit(null)) {
            .committed => return .{ .raised = res.serial },
            .conflict => |cf| {
                if (cf.kind == .duplicate_key) return .duplicate;
                continue;
            },
        }
    }
    return .conflict_exhausted;
}

/// A foreign-topic event from the console: the durable `noise` row is
/// replayed by outbox consumers, but a `"noise"`-targeted notification
/// subscriber would be the only one woken — the pager filters it out.
pub fn beep(client: *zom.Client) !void {
    const tx = try client.begin(.read_write);
    defer tx.abort() catch {};
    try tx.emitEvent(topic_noise, "{\"kind\":\"beep\"}");
    switch (try tx.commit(null)) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }
}

// ---------------------------------------------------------------------------
// Lookup + update (wire): payload-level writes on the object's OWN class
// ---------------------------------------------------------------------------

pub const IncidentView = struct {
    serial: u64,
    code: []const u8,
    title: []const u8,
    severity: i64,
    status: []const u8,
    opened_at: TimeStamp,
};

pub fn decodeView(arena: std.mem.Allocator, serial: u64, payload: []const u8) !IncidentView {
    const inc = try codec.decode(Incident, payload, arena);
    return .{
        .serial = serial,
        .code = inc.code,
        .title = inc.title,
        .severity = inc.severity,
        .status = inc.status,
        .opened_at = inc.opened_at,
    };
}

/// Keyed lookup in the team's dictionary (the unique code member key).
pub fn findByCode(tx: anytype, arena: std.mem.Allocator, code: []const u8) !?IncidentView {
    const team = (try teamSerial(tx)) orelse return error.NoTeam;
    var key_buf: [8]u8 = undefined;
    // Text keys alias the payload; the buffer is unused for text but
    // must still be passed (encodeKey's out param is *[8]u8).
    const key = zom.encodeKey([]const u8, code, &key_buf);
    const serial = (try tx.mkGet(rel_team_incidents, team, key)) orelse return null;
    const r = try tx.read(serial);
    return try decodeView(arena, serial, r.payload);
}

/// Every live incident, serial order, batched through the client's
/// edition-certificate cache.
pub fn listIncidents(tx: anytype, arena: std.mem.Allocator) ![]IncidentView {
    const serials = try tx.allInstances(classIdOf(Incident));
    const entries = try tx.readBatch(serials);
    var out = try arena.alloc(IncidentView, serials.len);
    var n: usize = 0;
    for (serials, 0..) |s, i| {
        if (!entries[i].present) continue;
        out[n] = try decodeView(arena, s, entries[i].payload);
        n += 1;
    }
    return out[0..n];
}

const SetStatusResult = union(enum) {
    done: struct { serial: u64, old: []const u8 },
    no_such_incident,
    conflict_exhausted,
};

/// Move an incident's status by REWRITING THE PAYLOAD: read the actual
/// bytes, decode, re-encode with the new status, update with the
/// object's OWN class id (updateRaw requires exactly that — a stale or
/// wrong class claim is class_mismatch). No inheritance here, so a full
/// decode/re-encode is safe; the property-splice idiom in the garage
/// example covers the inherited case.
fn setStatus(
    client: *zom.Client,
    arena: std.mem.Allocator,
    code: []const u8,
    new_status: []const u8,
    freeze_on_resolve: bool,
) !SetStatusResult {
    var attempt: u8 = 0;
    while (attempt < 6) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(10 * attempt);
        const tx = try client.begin(.read_write);
        defer tx.abort() catch {};

        const current = (try findByCode(tx, arena, code)) orelse return .no_such_incident;
        const r = try tx.read(current.serial);

        var inc = try codec.decode(Incident, r.payload, arena);
        const old = inc.status;
        inc.status = new_status;
        const payload = try encodePayload(Incident, arena, &inc);
        try tx.update(current.serial, classIdOf(Incident), 1, payload);
        // A resolved incident is closed history: frozen at birth of the
        // resolution — any later mutation is ImmutableViolation.
        if (freeze_on_resolve) try tx.freeze(current.serial);

        switch (try tx.commit(null)) {
            .committed => return .{ .done = .{ .serial = current.serial, .old = old } },
            .conflict => {},
        }
    }
    return .conflict_exhausted;
}

pub fn ack(client: *zom.Client, arena: std.mem.Allocator, code: []const u8) !SetStatusResult {
    return setStatus(client, arena, code, "acked", false);
}

pub fn resolve(client: *zom.Client, arena: std.mem.Allocator, code: []const u8) !SetStatusResult {
    return setStatus(client, arena, code, "resolved", true);
}
