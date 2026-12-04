//! P2 pass 3 tests: remote collections, inverses, member-key dictionaries,
//! and change subscription with long-poll push semantics.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;
const SeqRef = zom.SeqRef;

const Customer = struct {
    pub const zom = .{
        .class_id = 9201,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const Order = struct {
    pub const zom = .{
        .class_id = 9202,
        .layout_version = 1,
        .property_ids = .{ .order_number = 1, .amount = 2, .customer = 3 },
        .relationships = .{
            .customer = .{
                .id = 40,
                .cardinality = .one_to_many,
                .on_delete = .nullify,
                .member_key = .{ .field = .order_number, .unique = true },
            },
        },
    };
    order_number: i64,
    amount: f64,
    customer: ?Ref(Customer) = null,
};

/// S4.1 owned-collection holder (payload-level remote test).
const Holder = struct {
    pub const zom = .{
        .class_id = 9203,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .items = 2 },
    };
    name: []const u8,
    items: ?SeqRef(Customer) = null,
};

const token = [16]u8{ 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7 };

const Env = struct {
    path: [:0]u8,
    tmp: std.testing.TmpDir,
    db: *zom.Database,
    server: *zom.Server,

    fn init() !Env {
        const tmp = std.testing.tmpDir(.{});
        const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
        const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
        errdefer db.close();
        try db.registerClass(Customer);
        try db.registerClass(Order);
        try db.registerClass(Holder);
        const server = try zom.Server.start(std.testing.allocator, db, token);
        return .{ .path = path, .tmp = tmp, .db = db, .server = server };
    }

    fn deinit(self: *Env) void {
        self.server.stop();
        self.db.close();
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn client(self: *Env) !*zom.Client {
        return zom.Client.connect(std.testing.allocator, "127.0.0.1", self.server.port(), token);
    }
};

fn expectCommittedSeq(result: zom.CommitResult) !u64 {
    return switch (result) {
        .committed => |c| c.commit_sequence,
        .conflict => return error.TestUnexpectedConflict,
    };
}

fn keyBytes(k: i64) [8]u8 {
    var buf: [8]u8 = undefined;
    _ = zom.encodeKey(i64, k, &buf);
    return buf;
}

test "remote set: membership with overlay, persistence, deletion" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    var set: u64 = 0;
    var m1: u64 = 0;
    var m2: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        set = try tx.createSet(9202);
        m1 = (try tx.create(9202, 1, try encodeOrder(a, 1, 1, null))).serial;
        m2 = (try tx.create(9202, 1, try encodeOrder(a, 2, 2, null))).serial;
        try tx.setAdd(set, m1);
        try tx.setAdd(set, m2);
        try tx.setRemove(set, m2);
        // Read-your-writes through the overlay.
        try std.testing.expect(try tx.setContains(set, m1));
        try std.testing.expect(!try tx.setContains(set, m2));
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    {
        const tx = try c.begin(.read_only);
        const members = try tx.setMembers(set);
        try std.testing.expectEqual(@as(usize, 1), members.len);
        try std.testing.expectEqual(m1, members[0]);
        _ = try tx.commit(null);
    }
    {
        // Delete the collection; it stops resolving.
        const tx = try c.begin(.read_write);
        try tx.deleteCollection(set);
        _ = try expectCommittedSeq(try tx.commit(null));
        const tx2 = try c.begin(.read_only);
        const result = tx2.setMembers(set);
        try std.testing.expectError(error.NotFound, result);
        _ = try tx2.commit(null);
    }
}

test "remote dict: keys as canonical bytes, ordered iteration, overwrite" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    var dict: u64 = 0;
    var o1: u64 = 0;
    var o2: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        dict = try tx.createDict(9202, 1, true); // int_signed keys, unique
        o1 = (try tx.create(9202, 1, try encodeOrder(a, 10, 1, null))).serial;
        o2 = (try tx.create(9202, 1, try encodeOrder(a, 20, 2, null))).serial;
        try tx.dictPut(dict, &keyBytes(20), o2);
        try tx.dictPut(dict, &keyBytes(10), o1);
        // INSERT-ONLY: a put of a live key held by a DIFFERENT member is
        // rejected by the authority at stage time (duplicate_key).
        try std.testing.expectError(zom.Error.DuplicateKey, tx.dictPut(dict, &keyBytes(10), o2));
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    {
        const tx = try c.begin(.read_only);
        const got = try tx.dictGet(dict, &keyBytes(10));
        try std.testing.expect(got != null);
        try std.testing.expectEqual(o1, got.?);
        try std.testing.expect((try tx.dictGet(dict, &keyBytes(999))) == null);

        // Ordered iteration by canonical key bytes (big-endian integers:
        // negative keys sort first).
        const entries = try tx.dictEntries(dict);
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        var kb1: [8]u8 = undefined;
        _ = zom.encodeKey(i64, 10, &kb1);
        try std.testing.expectEqualSlices(u8, &kb1, entries[0].key);
        try std.testing.expectEqual(o1, entries[0].member);
        _ = try tx.commit(null);
    }
}

test "remote inverses and member-key dictionaries from payloads" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    var customer: u64 = 0;
    var order: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        customer = (try tx.create(9201, 1, try encodeCustomer(a, "Acme", 1))).serial;
        order = (try tx.create(9202, 1, try encodeOrder(a, 5, 1, customer))).serial;
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    {
        // Derived inverse computed from the reference-edge inventory.
        const tx = try c.begin(.read_only);
        const members = try tx.inverseOf(40, customer);
        try std.testing.expectEqual(@as(usize, 1), members.len);
        try std.testing.expectEqual(order, members[0]);
        _ = try tx.commit(null);
    }
    {
        // Rekey the member: the member-key dictionary follows the payload.
        const tx = try c.begin(.read_write);
        _ = try tx.read(order);
        try tx.update(order, 9202, 1, try encodeOrder(a, 6, 1, customer));
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    {
        const tx = try c.begin(.read_only);
        const entries = try tx.mkEntries(40, customer);
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        var kb6: [8]u8 = undefined;
        _ = zom.encodeKey(i64, 6, &kb6);
        try std.testing.expectEqualSlices(u8, &kb6, entries[0].key);
        try std.testing.expectEqual(order, entries[0].member);
        _ = try tx.commit(null);
    }
}

test "subscription: long-poll delivers commits made by another client" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();

    const watcher = try env.client();
    defer watcher.close();
    const writer = try env.client();
    defer writer.close();

    var serial: u64 = 0;
    {
        const tx = try watcher.begin(.read_write);
        serial = (try tx.create(9201, 1, try encodeCustomer(a, "v1", 1))).serial;
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    // Subscribe after the first commit.
    const start = try watcher.subscribeChanges();
    try std.testing.expect(start >= 1);

    // Another client commits while the watcher is (about to be) idle.
    {
        const tx = try writer.begin(.read_write);
        _ = try tx.read(serial);
        try tx.update(serial, 9201, 1, try encodeCustomer(a, "v2", 2));
        _ = try expectCommittedSeq(try tx.commit(null));
    }

    // Long-poll returns the missed batch and prunes the watcher's cache.
    const t0 = zom.wallClockMillis();
    const batches = try watcher.pollChanges(2000);
    defer batches.deinit(watcher.arena_state.allocator());
    const elapsed = zom.wallClockMillis() - t0;
    try std.testing.expect(batches.items.len >= 1);
    try std.testing.expect(elapsed < 1500); // returned well before timeout
    try std.testing.expect(watcher.coherent);

    // The next transactional read observes the fresh value (cache pruned).
    {
        const tx = try watcher.begin(.read_only);
        const r = try tx.read(serial);
        const value = try zom.codec.decode(Customer, r.payload, a);
        try std.testing.expectEqualStrings("v2", value.name);
        _ = try tx.commit(null);
    }

    // With no further commits, a short poll times out empty.
    {
        const t1 = zom.wallClockMillis();
        const empty = try watcher.pollChanges(50);
        defer empty.deinit(watcher.arena_state.allocator());
        const took = zom.wallClockMillis() - t1;
        try std.testing.expectEqual(@as(usize, 0), empty.items.len);
        try std.testing.expect(took >= 40);
    }
}

test "remote createDict: bad key kind surfaces as InvalidArgument" {
    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    const tx = try c.begin(.read_write);
    defer tx.abort() catch {};

    // The server maps the embedded error through its wire category and the
    // client raises the symmetric error — never folded into storage_error.
    try std.testing.expectError(error.InvalidArgument, tx.createDict(9202, 0, true));
    try std.testing.expectError(error.InvalidArgument, tx.createDict(9202, 4, true));
}

test "wire dict_put: oversized key is argument validation, not a poison pill" {
    // dictPutRaw previously had NO max_key_len guard: a remote client
    // could stage a 257-byte key that COMMITTED into collection_entries
    // and then failed every later dict scan with CorruptionDetected —
    // a one-call poison pill for the collection. Now the guard fires at
    // the stage site, maps to invalid_argument on the wire, and the
    // collection stays healthy (the transaction commits, later scans
    // iterate normally).
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const c = try env.client();
    defer c.close();

    var dict: u64 = 0;
    var o1: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        dict = try tx.createDict(9202, 1, true);
        o1 = (try tx.create(9202, 1, try encodeOrder(a, 10, 1, null))).serial;
        try tx.dictPut(dict, &keyBytes(10), o1);
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    {
        const tx = try c.begin(.read_write);
        defer tx.abort() catch {};

        // put / remove / get with an oversized key: rejected as
        // InvalidArgument (argument validation, not storage_error).
        const big = try a.alloc(u8, 257); // coll.max_key_len = 256
        @memset(big, 'x');
        try std.testing.expectError(error.InvalidArgument, tx.dictPut(dict, big, o1));
        try std.testing.expectError(error.InvalidArgument, tx.dictRemove(dict, big));
        try std.testing.expectError(error.InvalidArgument, tx.dictGet(dict, big));

        // Exactly-at-the-limit keys remain legal.
        const edge = try a.alloc(u8, 256);
        @memset(edge, 'y');
        try tx.dictPut(dict, edge, o1);
    }
    {
        // The rejected keys never reached storage: the committed state
        // still holds ONLY key 10, and scans stay clean.
        const tx = try c.begin(.read_only);
        const entries = try tx.dictEntries(dict);
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        try std.testing.expectEqual(o1, entries[0].member);
        _ = try tx.commit(null);
    }
    {
        // The in-limit key staged in the aborted txn never committed.
        const tx = try c.begin(.read_write);
        const edge = try a.alloc(u8, 256);
        @memset(edge, 'z');
        try tx.dictPut(dict, edge, o1);
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    {
        const tx = try c.begin(.read_only);
        const entries = try tx.dictEntries(dict);
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        _ = try tx.commit(null);
    }
}

// ---- helpers --------------------------------------------------------------

fn encodeCustomer(alloc: std.mem.Allocator, name: []const u8, credit: i64) ![]const u8 {
    var value = Customer{ .name = name, .credit_limit = credit };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Customer, alloc, &value, &buf);
    return buf.items;
}

fn encodeOrder(alloc: std.mem.Allocator, order_number: i64, amount: f64, customer: ?u64) ![]const u8 {
    // The wire payload carries the reference by serial; the database id
    // component is not authoritative for raw creates (existence is
    // validated by serial at commit).
    const value = Order{
        .order_number = order_number,
        .amount = amount,
        .customer = if (customer) |s|
            Ref(Customer).fromOid(.{ .database_id = @splat(0), .serial = s })
        else
            null,
    };
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Order, alloc, &value, &buf);
    return buf.items;
}

test "remote owned collections: createSeq (v4), payload attach, owner-delete cascade" {
    var env = try Env.init();
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    var tx = try client.begin(.read_write);
    defer tx.abort() catch {};

    // Payload-level create of the holder (property 2 = items, reference
    // tag carries the collection serial).
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    // Canonical payload: prop 1 (name string), prop 2 (reference, 24B).
    const seq_serial = try tx.createSeq(9201); // Customer class id
    try std.testing.expect(seq_serial > 0);

    // property 1: string "holder"
    std.mem.writeInt(u32, buf[n..][0..4], 1, .little);
    n += 4;
    buf[n] = 5; // tag = string
    n += 1;
    std.mem.writeInt(u32, buf[n..][0..4], "holder".len, .little);
    n += 4;
    @memcpy(buf[n..][0.."holder".len], "holder");
    n += "holder".len;
    // property 2: reference to the sequence
    std.mem.writeInt(u32, buf[n..][0..4], 2, .little);
    n += 4;
    buf[n] = 6; // tag = reference
    n += 1;
    @memcpy(buf[n..][0..16], &env.db.db_id);
    n += 16;
    std.mem.writeInt(u64, buf[n..][0..8], seq_serial, .little);
    n += 8;

    const created = try tx.create(9203, 1, buf[0..n]);
    const holder_serial = created.serial;
    try std.testing.expect(created.serial > 0);

    switch (try tx.commit(null)) {
        .committed => {},
        .conflict => return error.TestUnexpectedConflict,
    }

    // The attach landed: owner columns on the collections row.
    {
        var stmt = try env.db.writer.prepare(
            "SELECT owner_serial, owner_property_id FROM collections WHERE serial = ?;",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(seq_serial));
        if (try stmt.step() != .row) return error.StorageError;
        try std.testing.expectEqual(@as(i64, @intCast(holder_serial)), stmt.columnInt(0));
        try std.testing.expectEqual(@as(i64, 2), stmt.columnInt(1));
    }

    // Owner delete cascades the collection over the wire.
    {
        var tx2 = try client.begin(.read_write);
        defer tx2.abort() catch {};
        try tx2.delete(holder_serial);
        switch (try tx2.commit(null)) {
            .committed => {},
            .conflict => return error.TestUnexpectedConflict,
        }
    }
    {
        var stmt = try env.db.writer.prepare("SELECT count(*) FROM collections WHERE serial = ?;");
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(seq_serial));
        if (try stmt.step() != .row) return error.StorageError;
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt(0));
    }
}

fn encodeOrderPayload(alloc: std.mem.Allocator, no: i64, amount: f64, cust: ?zom.Oid) ![]const u8 {
    var v = Order{ .order_number = no, .amount = amount };
    if (cust) |oid| v.customer = Ref(Customer).fromOid(oid);
    var buf: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Order, alloc, &v, &buf);
    return buf.items;
}

test "keyed conflict over the wire: duplicate_key round-trips intact" {
    // Regression: commit_transaction encoded the reply AFTER freeing the
    // transaction, but a duplicate_key conflict's `key` bytes live in
    // the transaction arena — use-after-free, found by examples/garage
    // (the first wire path to surface a keyed conflict). The fix encodes
    // before the free; this test asserts the key bytes arrive correctly
    // (under ReleaseSafe the old code faults here outright).
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    const client = try env.client();
    defer client.close();

    // Register a customer to hold the dictionary (typed face).
    var cust_serial: u64 = 0;
    {
        var session = env.db.session();
        defer session.deinit();
        var t = try session.begin(.read_write);
        defer t.deinit();
        const c = try t.create(Customer, .{ .name = "acme", .credit_limit = 100 });
        try t.setRoot("c", c);
        switch (try t.commit()) {
            .committed => cust_serial = c.oid.serial,
            .conflict => return error.TestUnexpectedConflict,
        }
    }
    const cust_ref = Ref(Customer).fromOid(.{ .database_id = env.db.db_id, .serial = cust_serial });

    // First order commits; the same order_number commits to a
    // duplicate_key conflict whose key bytes cross the wire intact.
    {
        var tx = try client.begin(.read_write);
        defer tx.abort() catch {};
        _ = try tx.create(9202, 1, try encodeOrderPayload(a, 7, 5.0, cust_ref.oid));
        switch (try tx.commit(null)) {
            .committed => {},
            .conflict => return error.TestUnexpectedConflict,
        }
    }
    {
        var tx = try client.begin(.read_write);
        defer tx.abort() catch {};
        _ = try tx.create(9202, 1, try encodeOrderPayload(a, 7, 9.0, cust_ref.oid));
        switch (try tx.commit(null)) {
            .committed => return error.TestUnexpectedConflict,
            .conflict => |cf| {
                try std.testing.expectEqual(zom.ConflictKind.duplicate_key, cf.kind);
                const k = cf.key orelse return error.TestMissingConflictKey;
                try std.testing.expectEqual(@as(i64, 7), try zom.decodeKey(i64, k));
            },
        }
    }
}

// ---------------------------------------------------------------------------
// Protocol v10: dynamic membership ops cross the wire (multi-member
// dict-typed attrs on descriptor-backed classes). Same classes/prop id
// as tests/dynamic_class_test.zig's multi fixture (49705/49706, prop 10)
// — serials are db-scoped so the ids can be shared across suites.
// ---------------------------------------------------------------------------

const dyn_group_class: u64 = 49705;
const dyn_person_class: u64 = 49706;
const dyn_members_prop: u32 = 10;

fn registerMultiFixture(db: *zom.Database) !void {
    try db.registerDynamicClass(.{
        .class_id = dyn_person_class,
        .name = "WMPerson",
        .properties = &.{
            .{ .class_id = dyn_person_class, .property_id = 1, .name = "name", .kind = .text },
        },
    });
    try db.registerDynamicClass(.{
        .class_id = dyn_group_class,
        .name = "WMGroup",
        .properties = &.{
            .{ .class_id = dyn_group_class, .property_id = dyn_members_prop, .name = "members", .kind = .reference, .optional = true, .multi = true },
        },
    });
}

test "v10: dynamic membership add/remove/members over the wire" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    try registerMultiFixture(env.db);
    const c = try env.client();
    defer c.close();

    var g: u64 = 0;
    var p: u64 = 0;
    var q: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        p = (try tx.create(dyn_person_class, 1, try dynPersonPayload(a, "pat"))).serial;
        q = (try tx.create(dyn_person_class, 1, try dynPersonPayload(a, "quinn"))).serial;
        g = (try tx.create(dyn_group_class, 1, "")).serial;
        // Read-your-writes: members() sees the staged adds before commit.
        try tx.dynamicMemberAdd(g, dyn_members_prop, p);
        try tx.dynamicMemberAdd(g, dyn_members_prop, q);
        const staged = try tx.dynamicMemberMembers(g, dyn_members_prop);
        try std.testing.expectEqual(@as(usize, 2), staged.len);
        try std.testing.expectEqual(p, staged[0]);
        try std.testing.expectEqual(q, staged[1]);
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    {
        // Ordered op log in ONE wire transaction: remove pat, re-add
        // pat, remove quinn — final set {pat} (rule 1: sequential walk).
        const tx = try c.begin(.read_write);
        try tx.dynamicMemberRemove(g, dyn_members_prop, p);
        try tx.dynamicMemberAdd(g, dyn_members_prop, p);
        try tx.dynamicMemberRemove(g, dyn_members_prop, q);
        const final = try tx.dynamicMemberMembers(g, dyn_members_prop);
        try std.testing.expectEqual(@as(usize, 1), final.len);
        try std.testing.expectEqual(p, final[0]);
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    {
        // Post-commit state: committed edges reflect the applied log.
        const tx = try c.begin(.read_only);
        const members = try tx.dynamicMemberMembers(g, dyn_members_prop);
        try std.testing.expectEqual(@as(usize, 1), members.len);
        try std.testing.expectEqual(p, members[0]);
        // The inverse (person side) rides the existing inverse_of op:
        // pat is held by g, quinn by nobody.
        const holders = try tx.inverseOf(0, p);
        try std.testing.expectEqual(@as(usize, 1), holders.len);
        try std.testing.expectEqual(g, holders[0]);
        const gone = try tx.inverseOf(0, q);
        try std.testing.expectEqual(@as(usize, 0), gone.len);
        _ = try tx.commit(null);
    }

    // Embedded parity: the same db answers the same final set.
    var session = env.db.session();
    defer session.deinit();
    var etx = try session.begin(.read_only);
    defer etx.deinit();
    // dynamicMemberMembersRaw returns an ArrayList buffer — arena-owned
    // (every runtime caller passes one); a plain free() of items with
    // capacity > len is invalid.
    var emb_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer emb_arena.deinit();
    const emb = try etx.dynamicMemberMembersRaw(g, dyn_members_prop, emb_arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), emb.len);
    try std.testing.expectEqual(p, emb[0]);
    var report = try env.db.certify(std.testing.allocator);
    defer report.deinit();
    try std.testing.expect(report.ok());
}

test "v10: last-membership drop over the wire conflicts a held inverse read" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var env = try Env.init();
    defer env.deinit();
    try registerMultiFixture(env.db);
    const c = try env.client();
    defer c.close();

    var g: u64 = 0;
    var p: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        p = (try tx.create(dyn_person_class, 1, try dynPersonPayload(a, "pat"))).serial;
        g = (try tx.create(dyn_group_class, 1, "")).serial;
        try tx.dynamicMemberAdd(g, dyn_members_prop, p);
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    {
        // Watcher reads the inverse over the wire (edge-version dep on
        // pat), then a second client drops pat's LAST membership — a
        // pure op-log commit, no staged payload anywhere. The watcher's
        // unrelated write must still conflict at commit.
        const watcher = try c.begin(.read_write);
        const holders = try watcher.inverseOf(0, p);
        try std.testing.expectEqual(@as(usize, 1), holders.len);

        const mutator = try c.begin(.read_write);
        try mutator.dynamicMemberRemove(g, dyn_members_prop, p);
        _ = try expectCommittedSeq(try mutator.commit(null));

        _ = try watcher.create(dyn_person_class, 1, try dynPersonPayload(a, "late"));
        const result = try watcher.commit(null);
        switch (result) {
            .conflict => |cf| try std.testing.expectEqual(zom.ConflictKind.reference_conflict, cf.kind),
            .committed => return error.TestExpectedConflict,
        }
    }
}

/// Canonical payload bytes for a dynamic-class object with one text
/// property (property_id 1, name): u32 LE pid, tag byte 5 (string),
/// u32 LE length, bytes — exactly what Transaction.buildRawPayload
/// emits (ascending pid order; a single property is trivially sorted).
/// The wire has no buildRawPayload face (payload-level create is the
/// remote idiom); this keeps the v10 tests about MEMBERSHIP, not
/// payload construction.
fn dynPersonPayload(a: std.mem.Allocator, name: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, 1, .little);
    try buf.appendSlice(a, &header);
    try buf.append(a, 5); // Tag.string
    std.mem.writeInt(u32, &header, @intCast(name.len), .little);
    try buf.appendSlice(a, &header);
    try buf.appendSlice(a, name);
    return buf.items;
}
// ---------------------------------------------------------------------------
// Protocol v11: build_payload — the wire face of Transaction.buildRawPayload.
// A remote transaction builds canonical payload bytes from (name, value)
// pairs, resolved server-side against the registry; the hand-encoder idiom
// dynPersonPayload above becomes unnecessary for descriptor-class creates.
// ---------------------------------------------------------------------------

test "v11: buildPayload creates a descriptor-class object over the wire" {
    var env = try Env.init();
    defer env.deinit();
    try registerMultiFixture(env.db);
    const c = try env.client();
    defer c.close();

    var p: u64 = 0;
    var g: u64 = 0;
    {
        const tx = try c.begin(.read_write);
        // Canonical bytes for the person, built from a NAME not a
        // hand-encoded pid/tag/len frame.
        const p_payload = try tx.buildPayload(dyn_person_class, &.{
            .{ .name = "name", .value = .{ .text = "rema" } },
        });
        p = (try tx.create(dyn_person_class, 1, p_payload)).serial;
        // Empty prop list for the group (all properties are dynamic).
        const g_payload = try tx.buildPayload(dyn_group_class, &.{});
        g = (try tx.create(dyn_group_class, 1, g_payload)).serial;
        _ = try expectCommittedSeq(try tx.commit(null));
    }
    {
        // The built payload round-trips: name reads back via get_dynamic.
        const tx = try c.begin(.read_only);
        const name = (try tx.getDynamic(p, 1)) orelse return error.TestPropertyAbsent;
        try std.testing.expectEqualStrings("rema", name.text);
        _ = try tx.commit(null);
    }
    // Embedded parity: the stored payload equals what the embedded
    // buildRawPayload produces for the same pairs (byte-identical).
    var session = env.db.session();
    defer session.deinit();
    var etx = try session.begin(.read_only);
    defer etx.deinit();
    const r = try etx.readRaw(p);
    const ref_payload = try etx.buildRawPayload(dyn_person_class, &.{
        .{ .name = "name", .value = .{ .text = "rema" } },
    });
    try std.testing.expectEqualSlices(u8, ref_payload, r.payload);
    var report = try env.db.certify(std.testing.allocator);
    defer report.deinit();
    try std.testing.expect(report.ok());
}

test "v11: buildPayload validation — unknown name, wrong kind, duplicate, blessed-scalar coercion" {
    var env = try Env.init();
    defer env.deinit();
    try registerMultiFixture(env.db);
    const c = try env.client();
    defer c.close();

    const tx = try c.begin(.read_write);
    // Unknown name -> NotFound (name resolution is server-side).
    try std.testing.expectError(error.NotFound, tx.buildPayload(dyn_person_class, &.{
        .{ .name = "nope", .value = .{ .text = "x" } },
    }));
    // Wrong kind -> ClassMismatch (descriptor says text, int offered).
    try std.testing.expectError(error.ClassMismatch, tx.buildPayload(dyn_person_class, &.{
        .{ .name = "name", .value = .{ .int = 5 } },
    }));
    // Relationship ref-field name with a non-reference value -> ClassMismatch.
    try std.testing.expectError(error.ClassMismatch, tx.buildPayload(dyn_group_class, &.{
        .{ .name = "members", .value = .{ .int = 7 } },
    }));
    // Duplicate pid (two names resolving to one property) -> InvalidArgument.
    // The group class has only one dynamic property, so register a second
    // class with two to exercise the duplicate path.
    const two_prop: u64 = 49707;
    try env.db.registerDynamicClass(.{
        .class_id = two_prop,
        .name = "WMPair",
        .properties = &.{
            .{ .class_id = two_prop, .property_id = 1, .name = "a", .kind = .text },
            .{ .class_id = two_prop, .property_id = 2, .name = "b", .kind = .text },
        },
    });
    try std.testing.expectError(error.InvalidArgument, tx.buildPayload(two_prop, &.{
        .{ .name = "a", .value = .{ .text = "x" } },
        .{ .name = "a", .value = .{ .text = "y" } },
    }));
    // Blessed-scalar coercion: an int onto a decimal-kind descriptor.
    const scaled: u64 = 49708;
    try env.db.registerDynamicClass(.{
        .class_id = scaled,
        .name = "WMScaled",
        .properties = &.{
            .{ .class_id = scaled, .property_id = 1, .name = "qty", .kind = .decimal },
        },
    });
    const payload = try tx.buildPayload(scaled, &.{
        .{ .name = "qty", .value = .{ .int = 3 } },
    });
    // Canonical decimal encoding: pid 1, tag .decimal, 8-byte LE units.
    try std.testing.expectEqual(@as(usize, 4 + 1 + 8), payload.len);
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, payload[0..4], .little));
    const view = (try zom.codec.readProperty(payload, 1)) orelse return error.TestPropertyAbsent;
    try std.testing.expectEqual(zom.codec.Tag.decimal, view.tag);
    try std.testing.expectEqual(@as(i64, 3), @as(i64, @bitCast(std.mem.readInt(u64, view.value[0..8], .little))));
    // Unknown CLASS -> NotFound.
    try std.testing.expectError(error.NotFound, tx.buildPayload(999999, &.{}));
    _ = try expectCommittedSeq(try tx.commit(null));
}

test "v11: buildPayload reference pair rides create — group members payload via rel ref field" {
    // buildPayload also resolves RELATIONSHIP ref fields (rel.name ==
    // ref field name): a group can be created naming one member, the
    // commit materialises the reference edge, and the dynamic
    // membership read agrees. Descriptor-created objects have the same
    // edge machinery as typed ones.
    var env = try Env.init();
    defer env.deinit();
    try registerMultiFixture(env.db);
    const c = try env.client();
    defer c.close();

    const tx = try c.begin(.read_write);
    const p = (try tx.create(dyn_person_class, 1, try tx.buildPayload(dyn_person_class, &.{
        .{ .name = "name", .value = .{ .text = "sage" } },
    }))).serial;
    const g = (try tx.create(dyn_group_class, 1, try tx.buildPayload(dyn_group_class, &.{
        .{ .name = "members", .value = .{ .reference = .{ .database_id = c.database_id, .serial = p } } },
    }))).serial;
    _ = try expectCommittedSeq(try tx.commit(null));

    const check = try c.begin(.read_only);
    const members = try check.dynamicMemberMembers(g, dyn_members_prop);
    try std.testing.expectEqual(@as(usize, 1), members.len);
    try std.testing.expectEqual(p, members[0]);
    const holders = try check.inverseOf(0, p);
    try std.testing.expectEqual(@as(usize, 1), holders.len);
    try std.testing.expectEqual(g, holders[0]);
    _ = try check.commit(null);
}
