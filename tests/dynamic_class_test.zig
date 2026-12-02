//! Descriptor-defined classes (runtime-facsimile Stage 1): classes
//! with no native struct, registered from runtime descriptors. The
//! suite proves the descriptor-driven vtable fns plug into the SAME
//! commit pipeline as typed classes — auto-increment assignment,
//! member-key maintenance (build + unique violation), cascade delete
//! via the reference planner, dynamic reference properties
//! (relationship_id 0), inheritance extents, and the certifier.

const std = @import("std");
const zom = @import("zom");

// Class ids 497xx are unique across the test tree.

const user_class: u64 = 49701;
const album_class: u64 = 49702;
const track_class: u64 = 49703;
const vip_class: u64 = 49704;

// rel id unique across the tree.
const album_user_rel: u32 = 49711;

const TestDb = struct {
    path: [:0]const u8,
    tmp: std.testing.TmpDir,

    fn init() !TestDb {
        const tmp = std.testing.tmpDir(.{});
        const path = try std.fmt.allocPrintSentinel(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/t.db",
            .{tmp.sub_path},
            0,
        );
        return .{ .path = path, .tmp = tmp };
    }

    fn deinit(self: *TestDb) void {
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn open(self: *TestDb) !*zom.Database {
        const db = try zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
        errdefer db.close();
        // DUser: auto-increment id + username.
        try db.registerDynamicClass(.{
            .class_id = user_class,
            .name = "DUser",
            .properties = &.{
                .{ .class_id = user_class, .property_id = 1, .name = "id", .kind = .int_signed },
                .{ .class_id = user_class, .property_id = 2, .name = "username", .kind = .text },
            },
            .auto_props = &.{.{
                .class_id = user_class,
                .property_id = 1,
                .field = "id",
                .signed = true,
            }},
        });
        // DAlbum: owner ref (cascade) with a UNIQUE member key on title —
        // the member key lives on the member (DAlbum) side of the
        // relationship, keyed by DAlbum.title per owner.
        try db.registerDynamicClass(.{
            .class_id = album_class,
            .name = "DAlbum",
            .properties = &.{
                .{ .class_id = album_class, .property_id = 1, .name = "title", .kind = .text },
                .{ .class_id = album_class, .property_id = 2, .name = "genre", .kind = .text, .optional = true },
            },
            .relationships = &.{.{
                .id = album_user_rel,
                .name = "user",
                .property_id = 3,
                .source_class_id = album_class,
                .target_class_id = user_class,
                .cardinality = .one_to_many,
                .policy = .cascade,
                .member_key_property_ids = &.{1},
                .member_key_fields = &.{"title"},
                .member_key_unique = true,
            }},
        });
        // DTrack: a PEER reference (collab) as a descriptor-backed
        // dynamic reference property — no relationship, so it becomes a
        // relationship_id-0 dynamic edge validated by commit.
        try db.registerDynamicClass(.{
            .class_id = track_class,
            .name = "DTrack",
            .properties = &.{
                .{ .class_id = track_class, .property_id = 1, .name = "name", .kind = .text },
                .{ .class_id = track_class, .property_id = 2, .name = "duration", .kind = .int_signed },
                .{ .class_id = track_class, .property_id = 3, .name = "collab", .kind = .reference, .optional = true },
            },
        });
        // DVIP: subclass of DUser — inherits id/username/auto counter,
        // adds tier.
        try db.registerDynamicClass(.{
            .class_id = vip_class,
            .name = "DVIP",
            .parent_class_id = user_class,
            .properties = &.{
                .{ .class_id = vip_class, .property_id = 5, .name = "tier", .kind = .text },
            },
        });
        return db;
    }
};

fn expectCommitted(result: zom.CommitResult) !void {
    switch (result) {
        .committed => {},
        .conflict => |c| {
            std.debug.print("unexpected conflict: {any}\n", .{c});
            return error.TestUnexpectedConflict;
        },
    }
}

test "dynamic class: create with auto id, read back via getDynamic" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const payload = try tx.buildRawPayload(user_class, &.{
            .{ .name = "username", .value = .{ .text = "luke" } },
        });
        const created = try tx.createRaw(user_class, 1, payload);
        try std.testing.expectEqual(@as(u64, 1), created.serial);
        // Auto id assigned (first allocation).
        try std.testing.expectEqual(@as(usize, 1), created.assigned.len);
        try std.testing.expectEqual(@as(u32, 1), created.assigned[0].property_id);
        try std.testing.expectEqual(@as(u64, 1), created.assigned[0].value);

        // Payload round-trip: id + username present, canonical.
        const uname = try tx.getDynamic(created.serial, 2);
        try std.testing.expectEqualStrings("luke", uname.?.text);
        const id_val = try tx.getDynamic(created.serial, 1);
        try std.testing.expectEqual(@as(i64, 1), id_val.?.int);

        try expectCommitted(try tx.commit());
    }
    // Fresh transaction (read-only txs hold their snapshot).
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const uname = try tx.getDynamic(1, 2);
        try std.testing.expectEqualStrings("luke", uname.?.text);
    }
}

test "dynamic class: member key build + unique violation as conflict" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();

    var user_serial: u64 = 0;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const created = try tx.createRaw(user_class, 1, try tx.buildRawPayload(user_class, &.{
            .{ .name = "username", .value = .{ .text = "luke" } },
        }));
        user_serial = created.serial;
        try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.createRaw(album_class, 1, try tx.buildRawPayload(album_class, &.{
            .{ .name = "title", .value = .{ .text = "Abbey Road" } },
            .{ .name = "user", .value = .{ .reference = .{ .database_id = db.db_id, .serial = user_serial } } },
        }));
        try expectCommitted(try tx.commit());
    }
    {
        // Same owner, same title: duplicate member key → conflict value.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.createRaw(album_class, 1, try tx.buildRawPayload(album_class, &.{
            .{ .name = "title", .value = .{ .text = "Abbey Road" } },
            .{ .name = "user", .value = .{ .reference = .{ .database_id = db.db_id, .serial = user_serial } } },
        }));
        const result = try tx.commit();
        try std.testing.expect(result == .conflict);
        try std.testing.expect(result.conflict.kind == .duplicate_key);
    }
    {
        // A DIFFERENT owner may reuse the title.
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const other = try tx.createRaw(user_class, 1, try tx.buildRawPayload(user_class, &.{
            .{ .name = "username", .value = .{ .text = "mara" } },
        }));
        _ = try tx.createRaw(album_class, 1, try tx.buildRawPayload(album_class, &.{
            .{ .name = "title", .value = .{ .text = "Abbey Road" } },
            .{ .name = "user", .value = .{ .reference = .{ .database_id = db.db_id, .serial = other.serial } } },
        }));
        try expectCommitted(try tx.commit());
    }
}

test "dynamic class: update preserves dynamic props; cascade delete via planner" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();

    var user_serial: u64 = 0;
    var album_serial: u64 = 0;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        user_serial = (try tx.createRaw(user_class, 1, try tx.buildRawPayload(user_class, &.{
            .{ .name = "username", .value = .{ .text = "luke" } },
        }))).serial;
        album_serial = (try tx.createRaw(album_class, 1, try tx.buildRawPayload(album_class, &.{
            .{ .name = "title", .value = .{ .text = "Revolver" } },
            .{ .name = "user", .value = .{ .reference = .{ .database_id = db.db_id, .serial = user_serial } } },
        }))).serial;
        try expectCommitted(try tx.commit());
    }
    {
        // updateRaw with a payload that omits `title` — dynamic props
        // are preserved (title survives; genre lands).
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const payload = try tx.buildRawPayload(album_class, &.{
            .{ .name = "genre", .value = .{ .text = "rock" } },
            .{ .name = "user", .value = .{ .reference = .{ .database_id = db.db_id, .serial = user_serial } } },
        });
        try tx.updateRaw(album_serial, album_class, 1, payload);
        try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const title = try tx.getDynamic(album_serial, 1);
        try std.testing.expectEqualStrings("Revolver", title.?.text);
        const genre = try tx.getDynamic(album_serial, 2);
        try std.testing.expectEqualStrings("rock", genre.?.text);
    }
    {
        // Cascade: deleting the owner removes the album (planner walks
        // the descriptor-driven edges_of).
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.deleteBySerial(user_serial);
        try expectCommitted(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const albums = try tx.allInstancesRaw(album_class, std.testing.allocator);
        defer std.testing.allocator.free(albums);
        try std.testing.expectEqual(@as(usize, 0), albums.len);
    }
}

test "dynamic class: peer reference props are validated dynamic edges" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();

    var user_serial: u64 = 0;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        user_serial = (try tx.createRaw(user_class, 1, try tx.buildRawPayload(user_class, &.{
            .{ .name = "username", .value = .{ .text = "luke" } },
        }))).serial;
        _ = try tx.createRaw(track_class, 1, try tx.buildRawPayload(track_class, &.{
            .{ .name = "name", .value = .{ .text = "Rain" } },
            .{ .name = "duration", .value = .{ .int = 197 } },
            .{ .name = "collab", .value = .{ .reference = .{ .database_id = db.db_id, .serial = user_serial } } },
        }));
        try expectCommitted(try tx.commit());
    }
    {
        // A dynamic reference to a NONEXISTENT target is rejected by
        // commit-time reference validation (relationship_id 0 edges
        // are part of the authoritative inventory).
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.createRaw(track_class, 1, try tx.buildRawPayload(track_class, &.{
            .{ .name = "name", .value = .{ .text = "Ghost" } },
            .{ .name = "collab", .value = .{ .reference = .{ .database_id = db.db_id, .serial = 999_999 } } },
        }));
        // A dynamic reference to a NONEXISTENT target is a
        // deterministic error (rule: InvalidReference is an error, not
        // a conflict) — relationship_id 0 edges are part of the
        // authoritative reference inventory.
        try std.testing.expectError(error.InvalidReference, tx.commit());
    }
}

test "dynamic class: inheritance extents and inherited auto counters" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        _ = try tx.createRaw(user_class, 1, try tx.buildRawPayload(user_class, &.{
            .{ .name = "username", .value = .{ .text = "plain" } },
        }));
        const vip = try tx.createRaw(vip_class, 1, try tx.buildRawPayload(vip_class, &.{
            .{ .name = "username", .value = .{ .text = "vip" } },
            .{ .name = "tier", .value = .{ .text = "gold" } },
        }));
        // Inherited auto counter continues the DUser sequence.
        try std.testing.expectEqual(@as(u64, 2), vip.assigned[0].value);
        // Inherited property readable through the subclass instance.
        const tier = try tx.getDynamic(vip.serial, 5);
        try std.testing.expectEqualStrings("gold", tier.?.text);
        try expectCommitted(try tx.commit());
    }
    {
        // Class-extent scan: DUser extent includes the DVIP instance.
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const all = try tx.allInstancesRaw(user_class, std.testing.allocator);
        defer std.testing.allocator.free(all);
        try std.testing.expectEqual(@as(usize, 2), all.len);
    }
}

test "dynamic class: certifier green across the full op mix" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const u = try tx.createRaw(user_class, 1, try tx.buildRawPayload(user_class, &.{
            .{ .name = "username", .value = .{ .text = "luke" } },
        }));
        _ = try tx.createRaw(album_class, 1, try tx.buildRawPayload(album_class, &.{
            .{ .name = "title", .value = .{ .text = "Blue" } },
            .{ .name = "user", .value = .{ .reference = .{ .database_id = db.db_id, .serial = u.serial } } },
        }));
        _ = try tx.createRaw(track_class, 1, try tx.buildRawPayload(track_class, &.{
            .{ .name = "name", .value = .{ .text = "Rain" } },
            .{ .name = "collab", .value = .{ .reference = .{ .database_id = db.db_id, .serial = u.serial } } },
        }));
        try expectCommitted(try tx.commit());
    }
    var report = try db.certify(std.testing.allocator);
    defer report.deinit();
    try std.testing.expect(report.ok());
}

// ---- multi-member dynamic membership and edge-version tokens (INV-16) ----
// Membership lives in the reference-edge inventory (relationship_id 0,
// edge-authoritative). Rule 4: derived-inverse reads depend on the
// target's edge-version token, bumped for every affected target in the
// same commit that changes its edges — including the commit that drops
// a member's LAST membership (no staged payload changes anywhere).

const group_class: u64 = 49705;
const person_class: u64 = 49706;
const group_members_prop: u32 = 10; // multi-member dict-typed ref

fn openMultiTestDb() !struct { db: *zom.Database, path: [:0]const u8, tmp: std.testing.TmpDir } {
    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/t.db",
        .{tmp.sub_path},
        0,
    );
    errdefer {
        std.testing.allocator.free(path);
        tmp.cleanup();
    }
    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    errdefer db.close();
    try db.registerDynamicClass(.{
        .class_id = person_class,
        .name = "MPerson",
        .properties = &.{
            .{ .class_id = person_class, .property_id = 1, .name = "name", .kind = .text },
        },
    });
    try db.registerDynamicClass(.{
        .class_id = group_class,
        .name = "MGroup",
        .properties = &.{
            .{ .class_id = group_class, .property_id = group_members_prop, .name = "members", .kind = .reference, .optional = true, .multi = true },
        },
    });
    return .{ .db = db, .path = path, .tmp = tmp };
}

fn expectCommittedOrDie(result: zom.CommitResult) !void {
    switch (result) {
        .committed => {},
        .conflict => |c| {
            std.debug.print("unexpected conflict: {any}\n", .{c});
            return error.TestUnexpectedConflict;
        },
    }
}

test "multi-member dynamic: dropping a member's LAST membership conflicts an inverse read held across the commit" {
    var t = try openMultiTestDb();
    defer {
        std.testing.allocator.free(t.path);
        t.tmp.cleanup();
        t.db.close();
    }
    const db = t.db;
    var session = db.session();
    defer session.deinit();

    var g_serial: u64 = 0;
    var p_serial: u64 = 0;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        p_serial = (try tx.createRaw(person_class, 1, try tx.buildRawPayload(person_class, &.{
            .{ .name = "name", .value = .{ .text = "pat" } },
        }))).serial;
        g_serial = (try tx.createRaw(group_class, 1, try tx.buildRawPayload(group_class, &.{}))).serial;
        try tx.dynamicMemberAdd(g_serial, group_members_prop, p_serial);
        try expectCommittedOrDie(try tx.commit());
    }
    {
        // Y reads the inverse (person side: which groups hold pat?) —
        // records an edge-version dependency on pat's serial.
        var tx_y = try session.begin(.read_write);
        defer tx_y.deinit();
        const holders = try tx_y.inverseOfRaw(p_serial, 0, std.testing.allocator);
        defer std.testing.allocator.free(holders);
        try std.testing.expectEqual(@as(usize, 1), holders.len);
        try std.testing.expectEqual(g_serial, holders[0]);

        // X removes pat's only membership and commits.
        var tx_x = try session.begin(.read_write);
        defer tx_x.deinit();
        try tx_x.dynamicMemberRemove(g_serial, group_members_prop, p_serial);
        try expectCommittedOrDie(try tx_x.commit());

        // Y commits an unrelated write: the dropped edge must conflict.
        _ = try tx_y.createRaw(person_class, 1, try tx_y.buildRawPayload(person_class, &.{
            .{ .name = "name", .value = .{ .text = "late" } },
        }));
        const result = try tx_y.commit();
        switch (result) {
            .conflict => |c| try std.testing.expectEqual(zom.ConflictKind.reference_conflict, c.kind),
            .committed => return error.TestExpectedConflict,
        }
    }
}

test "multi-member dynamic: adding a member bumps the added target's edge version" {
    var t = try openMultiTestDb();
    defer {
        std.testing.allocator.free(t.path);
        t.tmp.cleanup();
        t.db.close();
    }
    const db = t.db;
    var session = db.session();
    defer session.deinit();

    var g_serial: u64 = 0;
    var p_serial: u64 = 0;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        p_serial = (try tx.createRaw(person_class, 1, try tx.buildRawPayload(person_class, &.{
            .{ .name = "name", .value = .{ .text = "sam" } },
        }))).serial;
        g_serial = (try tx.createRaw(group_class, 1, try tx.buildRawPayload(group_class, &.{}))).serial;
        try expectCommittedOrDie(try tx.commit());
    }
    {
        var tx_y = try session.begin(.read_write);
        defer tx_y.deinit();
        // Inverse read BEFORE the membership exists (empty result still
        // records the dependency).
        const holders = try tx_y.inverseOfRaw(p_serial, 0, std.testing.allocator);
        defer std.testing.allocator.free(holders);
        try std.testing.expectEqual(@as(usize, 0), holders.len);

        var tx_x = try session.begin(.read_write);
        defer tx_x.deinit();
        try tx_x.dynamicMemberAdd(g_serial, group_members_prop, p_serial);
        try expectCommittedOrDie(try tx_x.commit());

        _ = try tx_y.createRaw(person_class, 1, try tx_y.buildRawPayload(person_class, &.{
            .{ .name = "name", .value = .{ .text = "late" } },
        }));
        const result = try tx_y.commit();
        switch (result) {
            .conflict => |c| try std.testing.expectEqual(zom.ConflictKind.reference_conflict, c.kind),
            .committed => return error.TestExpectedConflict,
        }
    }
}

test "multi-member dynamic: certifier green and inventory exact after remove-then-readd in one commit" {
    var t = try openMultiTestDb();
    defer {
        std.testing.allocator.free(t.path);
        t.tmp.cleanup();
        t.db.close();
    }
    const db = t.db;
    var session = db.session();
    defer session.deinit();

    var g_serial: u64 = 0;
    var p_serial: u64 = 0;
    var q_serial: u64 = 0;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        p_serial = (try tx.createRaw(person_class, 1, try tx.buildRawPayload(person_class, &.{
            .{ .name = "name", .value = .{ .text = "pat" } },
        }))).serial;
        q_serial = (try tx.createRaw(person_class, 1, try tx.buildRawPayload(person_class, &.{
            .{ .name = "name", .value = .{ .text = "quinn" } },
        }))).serial;
        g_serial = (try tx.createRaw(group_class, 1, try tx.buildRawPayload(group_class, &.{}))).serial;
        try tx.dynamicMemberAdd(g_serial, group_members_prop, p_serial);
        try tx.dynamicMemberAdd(g_serial, group_members_prop, q_serial);
        try expectCommittedOrDie(try tx.commit());
    }
    {
        // Ordered op log: remove pat, re-add pat, remove quinn — final
        // set is {pat}. Sequential walk, no coalescing (rule 1).
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.dynamicMemberRemove(g_serial, group_members_prop, p_serial);
        try tx.dynamicMemberAdd(g_serial, group_members_prop, p_serial);
        try tx.dynamicMemberRemove(g_serial, group_members_prop, q_serial);
        try expectCommittedOrDie(try tx.commit());
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const holders = try tx.inverseOfRaw(p_serial, 0, std.testing.allocator);
        defer std.testing.allocator.free(holders);
        try std.testing.expectEqual(@as(usize, 1), holders.len);
        const gone = try tx.inverseOfRaw(q_serial, 0, std.testing.allocator);
        defer std.testing.allocator.free(gone);
        try std.testing.expectEqual(@as(usize, 0), gone.len);
    }
    var report = try db.certify(std.testing.allocator);
    defer report.deinit();
    try std.testing.expect(report.ok());
}

test "dynamicMemberMembersRaw returns an exact-length slice — plain free() is valid" {
    var t = try openMultiTestDb();
    defer {
        std.testing.allocator.free(t.path);
        t.tmp.cleanup();
        t.db.close();
    }
    const db = t.db;
    var session = db.session();
    defer session.deinit();

    var g_serial: u64 = 0;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const p_serial = (try tx.createRaw(person_class, 1, try tx.buildRawPayload(person_class, &.{
            .{ .name = "name", .value = .{ .text = "vera" } },
        }))).serial;
        g_serial = (try tx.createRaw(group_class, 1, try tx.buildRawPayload(group_class, &.{}))).serial;
        try tx.dynamicMemberAdd(g_serial, group_members_prop, p_serial);
        try expectCommittedOrDie(try tx.commit());
    }
    {
        // Read-your-writes with the LEAK-CHECKED allocator directly:
        // the old contract returned the ArrayList's capacity-sized
        // BUFFER, so a caller that (validly, per the other Raw faces)
        // calls alloc.free() on capacity > len is invalid free() — the
        // leak checker catches it. The new contract dupes to exactly
        // len; free must be clean, including the EMPTY set (zero ops,
        // zero rows: capacity 0, len 0).
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const r_serial = (try tx.createRaw(person_class, 1, try tx.buildRawPayload(person_class, &.{
            .{ .name = "name", .value = .{ .text = "reid" } },
        }))).serial;
        // Staged op on top of the committed edge: read-your-writes grows
        // the set to 2 — capacity > 1 is where the old buffer-return
        // contract broke plain free().
        try tx.dynamicMemberAdd(g_serial, group_members_prop, r_serial);
        const members = try tx.dynamicMemberMembersRaw(g_serial, group_members_prop, std.testing.allocator);
        defer std.testing.allocator.free(members);
        try std.testing.expectEqual(@as(usize, 2), members.len);

        const empty = try tx.dynamicMemberMembersRaw(g_serial, 99, std.testing.allocator);
        defer std.testing.allocator.free(empty);
        try std.testing.expectEqual(@as(usize, 0), empty.len);
    }
    var report = try db.certify(std.testing.allocator);
    defer report.deinit();
    try std.testing.expect(report.ok());
}
