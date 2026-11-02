//! Minimal demo exercising the P0 slice: objects, a persistent set, a
//! dictionary, a named root, commit, restart, and the structured event log.

const std = @import("std");
const Io = std.Io;
const jom = @import("jom");
// Local alias: class structs declare their own `jom` metadata decl, which
// would shadow the module name inside field types.
const Ref = jom.Ref;

const Customer = struct {
    pub const jom = .{
        .class_id = 1,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const Order = struct {
    pub const jom = .{
        .class_id = 2,
        .layout_version = 1,
        .property_ids = .{ .order_number = 1, .amount = 2, .customer = 3 },
    };
    order_number: i64,
    amount: f64,
    customer: ?Ref(Customer) = null,
};

pub fn main(init: std.process.Init) !void {
    const arena: std.mem.Allocator = init.arena.allocator();

    // Events are logged to /tmp/jom-demo.db.events.log by default
    // (Database.open options: .{ .event_log = .off } to disable).
    const path = try std.fmt.allocPrintSentinel(arena, "/tmp/jom-demo.db", .{}, 0);

    var dict_oid: jom.Oid = undefined;
    {
        const db = try jom.Database.open(arena, path, .{});
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        const customer = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1000 });
        try tx.setRoot("main-customer", customer);

        const orders = try tx.createDict(Order, i64);
        dict_oid = orders.oid;
        const o1 = try tx.create(Order, .{ .order_number = 1001, .amount = 12.5, .customer = customer });
        const o2 = try tx.create(Order, .{ .order_number = 1002, .amount = 7.0, .customer = customer });
        try tx.dictPut(orders, @as(i64, 1002), o2);
        try tx.dictPut(orders, @as(i64, 1001), o1);

        switch (try tx.commit()) {
            .committed => |info| std.debug.print("committed at sequence {d}\n", .{info.commit_sequence}),
            .conflict => |c| {
                std.debug.print("conflict: {any}\n", .{c});
                return error.UnexpectedConflict;
            },
        }
    }
    {
        const db = try jom.Database.open(arena, path, .{});
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();

        const customer = (try tx.getRoot(Customer, "main-customer")).?;
        std.debug.print("root 'main-customer': {s} (credit {d})\n", .{
            try tx.get(customer, .name),
            try tx.get(customer, .credit_limit),
        });

        const orders = jom.DictRef(Order, i64).fromOid(dict_oid);
        std.debug.print("orders by number ({d} entries):\n", .{try tx.dictCount(orders)});
        var it = try tx.dictIter(orders);
        while (it.next()) |entry| {
            std.debug.print("  #{d}: amount {d} -> {s}\n", .{
                entry.key,
                try tx.get(entry.member, .amount),
                try tx.get((try tx.get(entry.member, .customer)).?, .name),
            });
        }
    }
}
