//! Wire face of the best-effort notification facility (protocol v19;
//! spec "Notifications and events — Subscription targets"). A remote
//! consumer subscribes with the same `Subscription` target union the
//! embedded queue takes, then long-polls its connection's staged hints.
//! This is a WAKE-UP channel, not a durable record: hints may be
//! duplicated, and an overflow delivers a `resync` indication instead of
//! the dropped entries. The durable change stream
//! (`subscribe_changes`/`poll_changes`) is a different, unfiltered
//! mechanism and is NOT touched here.

const std = @import("std");
const protocol = @import("protocol.zig");
const client_mod = @import("client.zig");
const Client = client_mod.Client;
const notifications = @import("../events/notifications.zig");

/// One delivered notification hint (wire shape of the embedded
/// `Notification`). `topic` is arena-owned by the client and valid until
/// the next client-arena reset.
pub const WireNotification = struct {
    kind: notifications.Kind,
    serial: u64 = 0,
    commit_sequence: u64 = 0,
    class_id: u64 = 0,
    topic: []const u8 = &.{},
};

pub const WireNotificationList = struct {
    items: []WireNotification,
    /// True when any delivered entry was a `resync` indication: the
    /// subscriber must resynchronise (re-read state); dropped hints are
    /// unrecoverable by design (best-effort contract).
    resync: bool,

    pub fn deinit(cl: WireNotificationList, alloc: std.mem.Allocator) void {
        for (cl.items) |n| {
            if (n.topic.len > 0) alloc.free(n.topic);
        }
        alloc.free(cl.items);
    }
};

/// Subscribe this connection to the notification facility with `target`.
/// Re-subscribing replaces the target; disconnecting unsubscribes.
pub fn subscribeNotifications(cl: *Client, target: notifications.Subscription) !void {
    const a = cl.arena_state.allocator();
    var enc = protocol.Encoder.init();
    try protocol.encodeSubscriptionTarget(&enc, a, target);
    _ = try cl.request(.subscribe_notifications, enc.buf.items);
}

/// Long-poll the connection's staged notifications until at least one is
/// available or `timeout_ms` elapses. Returns the delivered batch (the
/// caller owns it; `deinit` frees). Requires a prior
/// `subscribeNotifications` on this client's connection.
pub fn pollNotifications(cl: *Client, timeout_ms: u32) !WireNotificationList {
    const a = cl.arena_state.allocator();
    var enc = protocol.Encoder.init();
    try enc.u32v(a, timeout_ms);
    const body = try cl.request(.poll_notifications, enc.buf.items);
    var dec = protocol.Decoder.init(body);
    const count = try dec.u32v();
    const items = try a.alloc(WireNotification, count);
    var resync = false;
    for (items) |*slot| {
        slot.* = .{
            .kind = try kindFromCode(try dec.u8v()),
            .serial = try dec.u64v(),
            .commit_sequence = try dec.u64v(),
            .class_id = try dec.u64v(),
            .topic = try a.dupe(u8, try dec.bytes()),
        };
        if (slot.kind == .resync) resync = true;
    }
    return .{ .items = items, .resync = resync };
}

fn kindFromCode(code: u8) error{ProtocolMismatch}!notifications.Kind {
    const info = @typeInfo(notifications.Kind).@"enum";
    inline for (info.field_values) |v| {
        if (v == code) return @fromBackingInt(@intCast(code));
    }
    return error.ProtocolMismatch;
}
