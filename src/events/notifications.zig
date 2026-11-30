//! Runtime notifications (spec.md "Notifications and events").
//!
//! Best-effort wake-up hints — NOT a durable message queue (that is the
//! outbox). Notifications are enqueued only after a durable commit, are
//! delivered outside the writer coordinator, and may be duplicated. The
//! queue is bounded: overflow sets a resynchronisation indication that is
//! delivered to every subscriber on the next dispatch.

const std = @import("std");
const Mutex = @import("../runtime/mutex.zig").Mutex;

pub const Kind = enum(u8) {
    object_changed = 1,
    object_deleted = 2,
    collection_changed = 3,
    roots_changed = 4,
    /// Queue overflowed: subscribers must resynchronise (re-read state);
    /// this is an indication, not a replay of missed notifications.
    resync = 5,
    /// A durable outbox event committed on an application topic (spec
    /// "Subscription targets": Named application topic). Best-effort
    /// wake-up; the durable record is the outbox row, not this hint.
    topic_event = 6,
};

pub const Notification = struct {
    kind: Kind,
    serial: u64 = 0,
    commit_sequence: u64 = 0,
    /// Changed/deleted object's class (0 when unknown or when `serial`
    /// is a collection — collection_changed serials are collections).
    class_id: u64 = 0,
    /// Topic name for `topic_event` (empty otherwise). QUEUE-OWNED: the
    /// queue dupes it on enqueue and frees it after delivery/eviction —
    /// the staging arena dies when the commit returns.
    topic: []const u8 = "",
};

/// Subscription target (spec.md "Notifications and events — Subscription
/// targets": P2 SHOULD support Object, Class, Collection, Named
/// application topic). The default `.all` preserves the pre-target
/// behaviour (every notification). `resync` indications bypass every
/// filter: they are liveness signals, not change records, and every
/// subscriber must see them.
pub const Subscription = union(enum) {
    /// Every notification (the default).
    all,
    /// object_changed / object_deleted for one object serial.
    object: u64,
    /// object_changed / object_deleted for one registered class.
    class: u64,
    /// collection_changed for one collection serial.
    collection: u64,
    /// topic_event for one named application topic. The bytes are NOT
    /// copied — they must outlive the subscription (like `ctx` and the
    /// callback, the subscriber owns everything the registration names).
    topic: []const u8,
};

pub const Callback = *const fn (ctx: *anyopaque, n: Notification) void;

pub const Subscriber = struct {
    ctx: *anyopaque,
    callback: Callback,
    target: Subscription = .all,

    /// Does this subscriber want `n`? (resync always true).
    pub fn wants(self: Subscriber, n: Notification) bool {
        if (n.kind == .resync) return true;
        return switch (self.target) {
            .all => true,
            .object => |s| s == n.serial and (n.kind == .object_changed or n.kind == .object_deleted),
            .class => |c| c == n.class_id and (n.kind == .object_changed or n.kind == .object_deleted),
            .collection => |s| s == n.serial and n.kind == .collection_changed,
            .topic => |t| std.mem.eql(u8, t, n.topic) and n.kind == .topic_event,
        };
    }
};

/// Fixed-capacity notification ring shared by one database.
pub fn Queue(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        items: [capacity]Notification = undefined,
        head: usize = 0,
        len: usize = 0,
        overflowed: bool = false,
        /// Sticky inspection flag (spec "Notification backlog"): set on
        /// the FIRST overflow and never cleared — an inspector must see
        /// the history even after a dispatch consumed the per-delivery
        /// `overflowed` resync latch above.
        ever_overflowed: bool = false,
        mutex: Mutex = .{},
        subscribers: std.ArrayList(Subscriber) = .empty,
        subscriber_alloc: std.mem.Allocator,

        pub fn init(alloc: std.mem.Allocator) Self {
            return .{ .subscriber_alloc = alloc };
        }

        pub fn deinit(self: *Self) void {
            // Drain undelivered queue-owned topic bytes (non-topic
            // notifications carry none).
            var i: usize = 0;
            while (i < self.len) : (i += 1) {
                self.freeTopic(&self.items[(self.head + i) % capacity]);
            }
            self.subscribers.deinit(self.subscriber_alloc);
        }

        /// Register a best-effort notification callback. Callbacks run
        /// outside all database locks; duplicate delivery is permitted.
        pub fn subscribe(self: *Self, s: Subscriber) !void {
            self.mutex.lock();
            defer self.mutex.unlock();
            try self.subscribers.append(self.subscriber_alloc, s);
        }

        /// Remove a subscriber (by its context pointer); safe to call with
        /// a context that never subscribed.
        pub fn unsubscribe(self: *Self, ctx: *anyopaque) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            var i: usize = 0;
            while (i < self.subscribers.items.len) {
                if (self.subscribers.items[i].ctx == ctx) {
                    _ = self.subscribers.orderedRemove(i);
                } else {
                    i += 1;
                }
            }
        }

        /// Free one notification's queue-owned topic bytes (no-op when
        /// empty — non-topic notifications carry no allocation).
        fn freeTopic(self: *Self, n: *const Notification) void {
            if (n.topic.len > 0) self.subscriber_alloc.free(n.topic);
        }

        /// Inspection API: queued-but-undelivered notification count
        /// (spec "Notification backlog").
        pub fn backlogLen(self: *Self) u64 {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.len;
        }

        /// Inspection API: live subscriber count.
        pub fn subscriberCount(self: *Self) u32 {
            self.mutex.lock();
            defer self.mutex.unlock();
            return @intCast(self.subscribers.items.len);
        }

        /// Inspection API: has the queue ever dropped an entry to
        /// overflow since init? Sticky (unlike the per-dispatch resync
        /// latch) so an inspector sees the history even after delivery.
        pub fn everOverflowed(self: *Self) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.ever_overflowed;
        }

        /// Enqueue one notification; drops the oldest entry on overflow and
        /// latches the resynchronisation indication. Queue-owns the topic
        /// bytes (the staging arena dies with the commit); an allocation
        /// failure degrades to an un-named hint (best-effort contract),
        /// never a dropped callback-wake.
        pub fn enqueue(self: *Self, n_in: Notification) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            var n = n_in;
            if (n.topic.len > 0) {
                n.topic = self.subscriber_alloc.dupe(u8, n_in.topic) catch "";
            }
            if (self.len == capacity) {
                self.freeTopic(&self.items[self.head]);
                self.head = (self.head + 1) % capacity;
                self.len -= 1;
                self.overflowed = true;
                self.ever_overflowed = true;
            }
            self.items[(self.head + self.len) % capacity] = n;
            self.len += 1;
        }

        /// Deliver queued notifications to all subscribers. Runs outside
        /// the writer coordinator: the subscriber list is snapshotted under
        /// the queue lock, then callbacks are invoked without it.
        pub fn dispatch(self: *Self) void {
            self.mutex.lock();
            // Snapshot subscribers (callback registration is rare).
            var subs: std.ArrayList(Subscriber) = .empty;
            defer subs.deinit(self.subscriber_alloc);
            subs.appendSlice(self.subscriber_alloc, self.subscribers.items) catch {
                self.mutex.unlock();
                return;
            };

            var batch: [capacity + 1]Notification = undefined;
            var n: usize = 0;
            if (self.overflowed) {
                batch[n] = .{ .kind = .resync };
                n += 1;
                self.overflowed = false;
            }
            for (0..self.len) |i| {
                batch[n] = self.items[(self.head + i) % capacity];
                n += 1;
            }
            self.head = 0;
            self.len = 0;
            self.mutex.unlock();

            // Delivery contract: callbacks run without the queue lock and
            // receive the notification by value; the queue-owned topic
            // bytes are safe for the duration of the callback and freed
            // afterwards (callbacks must not retain the slice).
            for (0..n) |i| {
                for (subs.items) |s| {
                    if (s.wants(batch[i])) s.callback(s.ctx, batch[i]);
                }
                self.freeTopic(&batch[i]);
            }
        }
    };
}

/// Default capacity (spec: queue capacity is bounded).
pub const default_capacity = 1024;

pub const DefaultQueue = Queue(default_capacity);
