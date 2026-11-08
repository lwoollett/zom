//! Collection-valued properties — owned collections (S4.1,
//! docs/plans/s4-1-collection-props.md).
//!
//! The ownership principle under test: an owned collection's lifetime is
//! bound to a non-null property value. Owner death, replacement, and
//! detach all delete the collection (object + entries, never members);
//! attaches validate existence, element/kind match, and exclusivity as
//! deterministic errors at commit.

const std = @import("std");
const zom = @import("zom");
const Ref = zom.Ref;
const SeqRef = zom.SeqRef;
const DictRef = zom.DictRef;

const Root = struct {
    pub const zom = .{
        .class_id = 31001,
        .layout_version = 1,
        .property_ids = .{ .label = 1, .activity = 2 },
    };
    label: []const u8,
    activity: ?SeqRef(Activity) = null,
};

const Activity = struct {
    pub const zom = .{
        .class_id = 31002,
        .layout_version = 1,
        .property_ids = .{ .message = 1 },
    };
    message: []const u8,
};

const Note = struct {
    pub const zom = .{
        .class_id = 31003,
        .layout_version = 1,
        .property_ids = .{ .text = 1 },
    };
    text: []const u8,
};

const Other = struct {
    pub const zom = .{
        .class_id = 31004,
        .layout_version = 1,
        .property_ids = .{ .name = 1, .notes = 2 },
    };
    name: []const u8,
    notes: ?DictRef(Note, []const u8) = null,
};

const TestDb = struct {
    path: [:0]u8,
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

    fn open(self: *const TestDb) !*zom.Database {
        const db = try zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
        try db.registerClass(Root);
        try db.registerClass(Activity);
        try db.registerClass(Note);
        try db.registerClass(Other);
        return db;
    }
};

fn countCollections(db: *zom.Database, serial: u64) !i64 {
    var stmt = try db.writer.prepare("SELECT count(*) FROM collections WHERE serial = ?;");
    defer stmt.finalize();
    try stmt.bindInt(1, @intCast(serial));
    if (try stmt.step() != .row) return error.StorageError;
    return stmt.columnInt(0);
}

fn countEntries(db: *zom.Database, serial: u64) !i64 {
    var stmt = try db.writer.prepare("SELECT count(*) FROM collection_entries WHERE collection_serial = ?;");
    defer stmt.finalize();
    try stmt.bindInt(1, @intCast(serial));
    if (try stmt.step() != .row) return error.StorageError;
    return stmt.columnInt(0);
}

test "T-36 owned collections: attach, read, owner columns" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const root = try tx.create(Root, .{ .label = "main" });
    const seq = try tx.createSeq(Activity);
    try tx.seqAppend(seq, try tx.create(Activity, .{ .message = "hello" }));
    try tx.seqAppend(seq, try tx.create(Activity, .{ .message = "world" }));
    try tx.set(root, .activity, seq);

    // Read-your-writes: the property reads back inside the tx.
    const back = (try tx.get(root, .activity)).?;
    try std.testing.expectEqual(@as(u64, 2), try tx.seqCount(back));

    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }

    // The certifier agrees: owned attach columns, sequence keys (kind 4,
    // 8-byte positions), and payload→row agreement in both directions.
    {
        var report = try db.certify(std.testing.allocator);
        defer report.deinit();
        if (!report.ok()) {
            for (report.problems) |p| std.debug.print("cert problem: {s} serial={d} {s}\n", .{ @tagName(p.kind), p.serial, p.detail });
        }
        try std.testing.expect(report.ok());
    }

    // Owner columns landed.
    {
        var stmt = try db.writer.prepare(
            "SELECT owner_serial, owner_property_id FROM collections WHERE serial = ?;",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(seq.oid.serial));
        if (try stmt.step() != .row) return error.StorageError;
        try std.testing.expectEqual(@as(i64, @intCast(root.oid.serial)), stmt.columnInt(0));
        try std.testing.expectEqual(@as(i64, 2), stmt.columnInt(1)); // property id
    }
}

test "T-36 owner delete cascades the collection, never the members" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var member_serial: u64 = 0;
    var seq_serial: u64 = 0;
    {
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const root = try tx.create(Root, .{ .label = "dying" });
        const seq = try tx.createSeq(Activity);
        const m = try tx.create(Activity, .{ .message = "survives" });
        member_serial = m.oid.serial;
        seq_serial = seq.oid.serial;
        try tx.seqAppend(seq, m);
        try tx.set(root, .activity, seq);
        try tx.delete(root);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }
    // The collection + entries are gone; the member object is ALIVE.
    try std.testing.expectEqual(@as(i64, 0), try countCollections(db, seq_serial));
    try std.testing.expectEqual(@as(i64, 0), try countEntries(db, seq_serial));
    {
        var stmt = try db.writer.prepare("SELECT count(*) FROM objects WHERE serial = ?;");
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(member_serial));
        if (try stmt.step() != .row) return error.StorageError;
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt(0));
    }
}

test "T-36 replace deletes the old owned collection; detach (null) too" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const root = try tx.create(Root, .{ .label = "r" });
    const a = try tx.createSeq(Activity);
    try tx.set(root, .activity, a);
    const b = try tx.createSeq(Activity);
    try tx.set(root, .activity, b); // replace: a dies at commit (both are same-tx creates: no row ever lands)
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }
    try std.testing.expectEqual(@as(i64, 0), try countCollections(db, a.oid.serial));
    try std.testing.expectEqual(@as(i64, 1), try countCollections(db, b.oid.serial));

    // Detach: b's lifetime was bound to the non-null slot.
    {
        var tx2 = try session.begin(.read_write);
        defer tx2.deinit();
        const root2 = (try tx2.getRoot(Root, "nope")) orelse try refRoot(&tx2, root.oid.serial);
        try tx2.set(root2, .activity, null);
        switch (try tx2.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }
    try std.testing.expectEqual(@as(i64, 0), try countCollections(db, b.oid.serial));
}

fn refRoot(tx: *zom.Transaction, serial: u64) !Ref(Root) {
    return Ref(Root).fromOid(.{ .database_id = tx.db.db_id, .serial = serial });
}

test "T-36 exclusivity: a committed-owned collection cannot be re-attached" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const r1 = try tx.create(Root, .{ .label = "first" });
    const r2 = try tx.create(Root, .{ .label = "second" });
    const seq = try tx.createSeq(Activity);
    try tx.set(r1, .activity, seq);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }

    var tx2 = try session.begin(.read_write);
    defer tx2.deinit();
    const rr1 = try refRoot(&tx2, r1.oid.serial);
    const rr2 = try refRoot(&tx2, r2.oid.serial);
    const sref = zom.SeqRef(Activity).fromOid(.{ .database_id = db.db_id, .serial = seq.oid.serial });

    // Detach from the first owner, then steal for the second within one
    // commit: exclusivity is judged on COMMITTED owner columns, so the
    // steal errors (split into two commits to hand over).
    try tx2.set(rr1, .activity, null);
    try tx2.set(rr2, .activity, sref);
    try std.testing.expectError(error.CollectionAlreadyOwned, tx2.commit());
    // The failed commit rolled the storage transaction back cleanly.
}

test "T-36 handover across two commits: detach then attach" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const r1 = try tx.create(Root, .{ .label = "first" });
    const r2 = try tx.create(Root, .{ .label = "second" });
    const seq = try tx.createSeq(Activity);
    try tx.set(r1, .activity, seq);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }

    // Commit 1: detach (collection deleted with the slot).
    {
        var tx2 = try session.begin(.read_write);
        defer tx2.deinit();
        try tx2.set(try refRoot(&tx2, r1.oid.serial), .activity, null);
        switch (try tx2.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }
    try std.testing.expectEqual(@as(i64, 0), try countCollections(db, seq.oid.serial));

    // A freed (never-owned) fresh collection attaches cleanly.
    var tx3 = try session.begin(.read_write);
    defer tx3.deinit();
    const seq2 = try tx3.createSeq(Activity);
    try tx3.set(try refRoot(&tx3, r2.oid.serial), .activity, seq2);
    switch (try tx3.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }
    try std.testing.expectEqual(@as(i64, 1), try countCollections(db, seq2.oid.serial));
}

test "T-36 type match: wrong element class and wrong kind reject at commit" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();

    // A set of Activity attached to a SeqRef(Activity) field: kind mismatch.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const root = try tx.create(Root, .{ .label = "r" });
        const set = try tx.createSet(Activity);
        try tx.set(root, .activity, zom.SeqRef(Activity).fromOid(set.oid));
        try std.testing.expectError(error.InvalidReference, tx.commit());
    }
    // A dict of Note through a different class's field: element mismatch.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const root = try tx.create(Root, .{ .label = "r2" });
        const dict = try tx.createDict(Note, []const u8);
        try tx.set(root, .activity, zom.SeqRef(Activity).fromOid(dict.oid));
        try std.testing.expectError(error.InvalidReference, tx.commit());
    }
    // A dangling serial rejects too.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const root = try tx.create(Root, .{ .label = "r3" });
        try tx.set(root, .activity, zom.SeqRef(Activity).fromOid(.{ .database_id = db.db_id, .serial = 999999 }));
        try std.testing.expectError(error.InvalidReference, tx.commit());
    }
}

test "T-36 dict-valued property round-trips and cascades" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const other = try tx.create(Other, .{ .name = "holder" });
    const dict = try tx.createDict(Note, []const u8);
    const n1 = try tx.create(Note, .{ .text = "first" });
    try tx.dictPut(dict, "a", n1);
    try tx.set(other, .notes, dict);

    const back = (try tx.get(other, .notes)).?;
    const got = (try tx.dictGet(back, "a")).?;
    try std.testing.expectEqual(n1.oid.serial, got.oid.serial);

    try tx.delete(other);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }
    try std.testing.expectEqual(@as(i64, 0), try countCollections(db, dict.oid.serial));
    try std.testing.expectEqual(@as(i64, 0), try countEntries(db, dict.oid.serial));
    // The member note survives (member independence).
    {
        var stmt = try db.writer.prepare("SELECT count(*) FROM objects WHERE serial = ?;");
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(n1.oid.serial));
        if (try stmt.step() != .row) return error.StorageError;
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt(0));
    }
}

test "T-36 created-then-deleted owner discards its created collection" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const root = try tx.create(Root, .{ .label = "ephemeral" });
    const seq = try tx.createSeq(Activity);
    try tx.set(root, .activity, seq);
    try tx.delete(root);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }
    // No orphan collection row: the never-committed owner's attach and
    // the collection itself are both gone.
    try std.testing.expectEqual(@as(i64, 0), try countCollections(db, seq.oid.serial));
}

test "T-36 restart persistence: owner columns and collection survive" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var seq_serial: u64 = 0;
    var root_serial: u64 = 0;
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const root = try tx.create(Root, .{ .label = "persist" });
        const seq = try tx.createSeq(Activity);
        try tx.seqAppend(seq, try tx.create(Activity, .{ .message = "one" }));
        try tx.set(root, .activity, seq);
        try tx.setRoot("root", root);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
        seq_serial = seq.oid.serial;
        root_serial = root.oid.serial;
    }
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const root = (try tx.getRoot(Root, "root")).?;
        const seq = (try tx.get(root, .activity)).?;
        try std.testing.expectEqual(seq_serial, seq.oid.serial);
        try std.testing.expectEqual(@as(u64, 1), try tx.seqCount(seq));

        // Certifier-style both-direction spot check on the writer.
        var stmt = try db.writer.prepare(
            "SELECT count(*) FROM collections WHERE serial = ? AND owner_serial = ? AND owner_property_id = ?;",
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(seq_serial));
        try stmt.bindInt(2, @intCast(root_serial));
        try stmt.bindInt(3, 2);
        if (try stmt.step() != .row) return error.StorageError;
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt(0));
    }
}

test "T-36 regression: unrelated update between attach and delete still cascades" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();

    var root_serial: u64 = 0;
    var seq_serial: u64 = 0;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const root = try tx.create(Root, .{ .label = "a" });
        const seq = try tx.createSeq(Activity);
        try tx.set(root, .activity, seq);
        root_serial = root.oid.serial;
        seq_serial = seq.oid.serial;
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }
    // Unrelated update commits in between.
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.set(try refRoot(&tx, root_serial), .label, "b");
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        try tx.delete(try refRoot(&tx, root_serial));
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }
    try std.testing.expectEqual(@as(i64, 0), try countCollections(db, seq_serial));
}

test "T-36 shrink after attach persists (generative log_shrink repro)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();

    var a1: Ref(Root) = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        a1 = try tx.create(Root, .{ .label = "main" });
        const seq = try tx.createSeq(Activity);
        try tx.seqAppend(seq, try tx.create(Activity, .{ .message = "one" }));
        try tx.set(a1, .activity, seq);
        _ = try tx.commit();
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const seq = (try tx.get(a1, .activity)).?;
        try std.testing.expectEqual(@as(u64, 1), try tx.seqCount(seq));
        try tx.seqRemoveAt(seq, 0);
        try std.testing.expectEqual(@as(u64, 0), try tx.seqCount(seq)); // read-your-writes
        _ = try tx.commit();
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const seq = (try tx.get(a1, .activity)).?;
        const n = try tx.seqCount(seq);
        if (n != 0) {
            std.debug.print("SHRINK REPRO: expected 0 after commit, got {d}\n", .{n});
            return error.ShrinkNotPersisted;
        }
    }
}

test "T-36 seqRemoveAt + member delete in one tx (generative repro)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();

    var root: Ref(Root) = undefined;
    var member: Ref(Activity) = undefined;
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        root = try tx.create(Root, .{ .label = "main" });
        member = try tx.create(Activity, .{ .message = "one" });
        const seq = try tx.createSeq(Activity);
        try tx.seqAppend(seq, member);
        try tx.set(root, .activity, seq);
        _ = try tx.commit();
    }
    {
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const seq = (try tx.get(root, .activity)).?;
        // staged in-place removal AND member deletion in ONE tx
        // (delete FIRST — the generative interleaving)
        try tx.delete(member);
        try tx.seqRemoveAt(seq, 0);
        _ = try tx.commit();
    }
    {
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const seq = (try tx.get(root, .activity)).?;
        const n = try tx.seqCount(seq);
        if (n != 0) {
            std.debug.print("REMOVEAT+DELETE REPRO: expected 0 after commit, got {d}\n", .{n});
            return error.RemoveAtAndDeleteMismatch;
        }
    }
}
