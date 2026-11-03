//! remote-monitor — a live terminal dashboard connected to a zom authority.
//!
//! `zig build run-monitor` spawns an authority with seeded demo data, then
//! this client subscribes to the change stream and renders a live-updating
//! dashboard. Open a kanban-web instance (or any zom client) against the
//! same database and watch the monitor update in real time.
//!
//! Demonstrates (remote mode): zom.Client connection, session
//! authentication, change subscription with long-poll, remote reads with
//! edition-certificate caching, and the notification fan-out.

const std = @import("std");
const Io = std.Io;
const zom = @import("zom");
// Class metadata (`pub const zom`) shadows the module name inside field types.
const Ref = zom.Ref;

const Customer = struct {
    pub const zom = .{
        .class_id = 22001,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const Order = struct {
    pub const zom = .{
        .class_id = 22002,
        .layout_version = 1,
        .property_ids = .{ .order_number = 1, .amount = 2, .customer = 3 },
        .relationships = .{
            .customer = .{
                .id = 200,
                .cardinality = .one_to_many,
                .on_delete = .cascade,
                .member_key = .{ .field = .order_number, .unique = true },
            },
        },
    };
    order_number: i64,
    amount: f64,
    customer: ?Ref(Customer) = null,
};

const token = [16]u8{ 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3 };

var client: *zom.Client = undefined;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena: std.mem.Allocator = init.arena.allocator();

    var stdout_buffer: [8192]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &fw.interface;

    // Spin up an authority with seed data for the demo.
    const db_path = "/tmp/zom-monitor.db";
    std.Io.Dir.cwd().deleteFile(io, db_path) catch {};

    const db = try zom.Database.open(std.heap.page_allocator, try std.fmt.allocPrintSentinel(arena, "{s}", .{db_path}, 0), .{});
    defer db.close();
    try db.registerClass(Customer);
    try db.registerClass(Order);

    const server = try zom.Server.start(std.heap.page_allocator, db, token);
    defer server.stop();

    try seedDemoData(db, arena);
    try out.print("authority on :{d} (db: {s})\n", .{ server.port(), db_path });

    // Connect and subscribe.
    client = try zom.Client.connect(std.heap.page_allocator, "127.0.0.1", server.port(), token);
    defer client.close();
    const start = try client.subscribeChanges();
    try out.print("subscribed from sequence {d}\n", .{start});

    // Also subscribe a notification listener on the server side.
    const Counters = struct {
        var changed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
        var committed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
    };
    db.notifications.subscribe(.{ .ctx = undefined, .callback = struct {
        fn cb(_: *anyopaque, n: zom.Notification) void {
            if (n.kind == .object_changed) _ = Counters.changed.fetchAdd(1, .monotonic);
        }
    }.cb }) catch {};

    // Render loop: poll for changes, re-read the dashboard data, redraw.
    var round: u64 = 0;
    while (round < 100) : (round += 1) {
        // Long-poll (blocks server-side until a change or 2s timeout).
        const batches = client.pollChanges(2000) catch {
            try out.print("poll failed; retrying…\n", .{});
            continue;
        };

        if (batches.items.len > 0) {
            for (batches.items) |b| {
                try out.print("\n✦ change batch: seq={d} changed={d} deleted={d}\n", .{
                    b.sequence, b.changed_serials.len, b.deleted_serials.len,
                });
            }
        }

        // Draw the dashboard (ANSI clear + rewrite).
        try drawDashboard(out, arena);

        // Every 5 rounds, a writer commits something (demo activity).
        if (round % 5 == 4) {
            try simulateActivity(arena);
        }

        try out.flush();
    }
    try out.print("\nmonitor done. {d} object-change notifications received.\n", .{Counters.changed.load(.monotonic)});
    try out.flush();
}

fn seedDemoData(db: *zom.Database, arena: std.mem.Allocator) !void {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const acme = try tx.create(Customer, .{ .name = "Acme Corp", .credit_limit = 50000 });
    const globex = try tx.create(Customer, .{ .name = "Globex", .credit_limit = 25000 });

    const orders = [_]struct { num: i64, amt: f64, cust: zom.Ref(Customer) }{
        .{ .num = 1001, .amt = 1200.00, .cust = acme },
        .{ .num = 1002, .amt = 340.50, .cust = acme },
        .{ .num = 1003, .amt = 8900.00, .cust = acme },
        .{ .num = 2001, .amt = 2200.00, .cust = globex },
        .{ .num = 2002, .amt = 150.75, .cust = globex },
    };
    for (orders) |o| {
        _ = try tx.create(Order, .{ .order_number = o.num, .amount = o.amt, .customer = o.cust });
    }
    _ = arena;
    _ = switch (try tx.commit()) {
        .committed => {},
        .conflict => {},
    };
}

fn simulateActivity(arena: std.mem.Allocator) !void {
    // A remote writer commits through a second connection; the monitor
    // sees it via the change stream on the next long-poll.
    const writer = zom.Client.connect(std.heap.page_allocator, "127.0.0.1", authority_port, token) catch return;
    defer writer.close();
    const tx = writer.begin(.read_write) catch return;
    defer _ = tx.abort() catch {};

    // Create a new customer object (raw canonical payload: prop 1 = string,
    // prop 2 = i64 — same framing as the property codec).
    var buf: std.ArrayList(u8) = .empty;
    var name_buf: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "writer-{d}", .{activity_counter}) catch return;
    try buf.appendSlice(arena, &[_]u8{ 1, 0, 0, 0, 5 }); // prop id 1 LE, tag string
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(name.len), .little);
    try buf.appendSlice(arena, &len);
    try buf.appendSlice(arena, name);
    try buf.appendSlice(arena, &[_]u8{ 2, 0, 0, 0, 2 }); // prop id 2 LE, tag int_signed
    var val: [8]u8 = undefined;
    std.mem.writeInt(u64, &val, @bitCast(@as(i64, @intCast(1000 + activity_counter))), .little);
    try buf.appendSlice(arena, &val);

    _ = tx.create(22001, 1, buf.items) catch return;
    activity_counter +%= 1;
    _ = tx.commit(null) catch return;
}

var activity_counter: u64 = 0;
var authority_port: u16 = 0;

fn drawDashboard(out: *Io.Writer, arena: std.mem.Allocator) !void {
    // ANSI home + clear from cursor down.
    try out.print("\x1b[H\x1b[J", .{});

    const info = client.stats;
    try out.print(
        \\┌─────────────────────────────────────────────────────────┐
        \\│  zom remote monitor — live change stream                │
        \\├─────────────────────────────────────────────────────────┤
        \\│  round_trips: {d:>6}    bytes_sent: {d:>8}    bytes_recv: {d:>8} │
        \\│  last_change: {d:>6}    coherent: {s:>5}                    │
        \\├─────────────────────────────────────────────────────────┤
        \\
    , .{
        info.round_trips,
        info.bytes_sent,
        info.bytes_received,
        client.last_change_seq,
        if (client.coherent) "yes" else "NO",
    });

    // Read the dashboard data through the client (cached reads use
    // edition certificates — watch bytes_recv stay low on unchanged data).
    const tx = client.begin(.read_only) catch return;
    defer _ = tx.commit(null) catch {};

    // Read a few customer objects (cached after first read).
    var serials: [5]u64 = undefined;
    for (&serials, 0..) |*s, i| s.* = @intCast(i + 1);
    const entries = tx.readBatch(&serials) catch return;

    try out.print("  customers (batched read, edition certificates):\n", .{});
    var total: i64 = 0;
    for (entries) |e| {
        if (!e.present) continue;
        // Decode the name property from the payload (prop id 1 = string).
        const value = zom.codec.decode(Customer, e.payload, arena) catch continue;
        total += value.credit_limit;
        try out.print("    {s:<16} credit_limit: {d:>8}\n", .{ value.name, value.credit_limit });
    }
    try out.print("  ─────────────────────────────────────\n", .{});
    try out.print("    total credit:      {d:>8}\n", .{total});
    try out.print(
        \\└─────────────────────────────────────────────────────────┘
        \\  (waiting for changes… every 5th round writes an update)
        \\
    , .{});
}
