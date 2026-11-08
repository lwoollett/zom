//! museum_test.zig — schema-over-time coverage for the museum example:
//! inherited member-key ledgers and auto-increment counters, cast /
//! instanceOf / base-typed reads, deletion policy, dynamic properties,
//! the embedded raw payload face, the legacy→v2 online migration
//! (shadow batches, stale-shadow re-transform, activate), Date/Decimal
//! scalars, backupTo, and certifier agreement.

const std = @import("std");
const zom = @import("zom");
const model = @import("model.zig");

const Ref = zom.Ref;
const Date = zom.Date;
const Decimal = zom.Decimal;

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
        try model.registerCurrent(db);
        return db;
    }

    fn openLegacy(self: *const TestDb) !*zom.Database {
        const db = try zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
        try model.registerLegacy(db);
        return db;
    }

    /// The evolve mode registers NOTHING — the migration plan is
    /// self-describing (class id + target layout + transform).
    fn openBare(self: *const TestDb) !*zom.Database {
        return try zom.Database.open(std.testing.allocator, self.path, .{ .event_log = .off });
    }
};

test "inherited ledger: mixed subclasses, shared per-gallery numbering" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();

    const west = (try model.findGallery(&tx, "West Wing")).?;
    const east = (try model.findGallery(&tx, "East Vault")).?;

    // Base-typed dictionary: mkCount through Exhibit covers BOTH
    // subclasses — the inherited relationship joins them into one
    // ledger per gallery.
    try std.testing.expectEqual(@as(u64, 3), try tx.mkCount(west, model.Exhibit, .gallery));
    try std.testing.expectEqual(@as(u64, 2), try tx.mkCount(east, model.Exhibit, .gallery));

    const ledger = try model.ledgerFor(&tx, west);
    try std.testing.expectEqual(@as(usize, 3), ledger.len);

    // Ascending accession, and the numbers were allocated ACROSS
    // subclasses from one per-gallery counter: painting 1, painting 2,
    // sculpture 3 (creation order).
    try std.testing.expectEqual(@as(i64, 1), ledger[0].accession);
    try std.testing.expectEqual(@as(i64, 2), ledger[1].accession);
    try std.testing.expectEqual(@as(i64, 3), ledger[2].accession);
    try std.testing.expectEqualStrings("painting", ledger[0].kind);
    try std.testing.expectEqualStrings("painting", ledger[1].kind);
    try std.testing.expectEqualStrings("sculpture", ledger[2].kind);

    // East numbering is independent (1, 2).
    const east_ledger = try model.ledgerFor(&tx, east);
    try std.testing.expectEqual(@as(i64, 1), east_ledger[0].accession);
    try std.testing.expectEqual(@as(i64, 2), east_ledger[1].accession);

    // Base-typed reads through the ledger refs.
    try std.testing.expectEqualStrings("Coastal Light", ledger[0].title);
    try std.testing.expectEqualStrings("45000.00", ledger[0].insured);
    try std.testing.expectEqualStrings("2019-03-08", ledger[0].acquired);
}

test "cast, instanceOf, upcast: hierarchy-checked narrowing" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_only);
    defer tx.deinit();

    const west = (try model.findGallery(&tx, "West Wing")).?;
    const ledger = try model.ledgerFor(&tx, west);
    const painting_ref = model.refFor(model.Exhibit, db.db_id, ledger[0].serial);
    const sculpture_ref = model.refFor(model.Exhibit, db.db_id, ledger[2].serial);

    try std.testing.expect(try tx.instanceOf(painting_ref, model.Exhibit));
    try std.testing.expect(try tx.instanceOf(painting_ref, model.Painting));
    try std.testing.expect(!(try tx.instanceOf(painting_ref, model.Sculpture)));
    try std.testing.expect(try tx.instanceOf(sculpture_ref, model.Sculpture));
    try std.testing.expect(!(try tx.instanceOf(sculpture_ref, model.Painting)));

    // Cast narrows a base-typed ref; wrong-subclass cast is null.
    const as_painting = (try tx.cast(painting_ref, model.Painting)).?;
    try std.testing.expectEqualStrings("oil on linen", try tx.get(as_painting, .medium));
    try std.testing.expect((try tx.cast(painting_ref, model.Sculpture)) == null);

    // upcast + base-typed property read.
    const as_exhibit = (try tx.cast(painting_ref, model.Painting)).?.upcast(model.Exhibit);
    try std.testing.expectEqualStrings("Coastal Light", try tx.get(as_exhibit, .title));
}

test "restrict: a stocked gallery refuses deletion" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const west = (try model.findGallery(&tx, "West Wing")).?;
    try tx.delete(west);
    try std.testing.expectError(error.DeleteRestricted, tx.commit());
}

test "dynamic properties: define, set, get, unset, certify stays green" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();
    _ = try model.seed(db);

    const cls = model.classIdForName("Painting").?;
    try db.defineDynamicProperty(.{
        .class_id = cls.id,
        .property_id = zom.auto_id.hash32("Painting.provenance"),
        .name = "provenance",
        .kind = .text,
    });
    try db.defineDynamicProperty(.{
        .class_id = cls.id,
        .property_id = zom.auto_id.hash32("Painting.estimate"),
        .name = "estimate",
        .kind = .decimal,
    });

    var session = db.session();
    defer session.deinit();
    var rtx = try session.begin(.read_only);
    defer rtx.deinit();
    const west = (try model.findGallery(&rtx, "West Wing")).?;
    const ledger = try model.ledgerFor(&rtx, west);
    const painting = ledger[0].serial;
    const prov_id = zom.auto_id.hash32("Painting.provenance");
    const est_id = zom.auto_id.hash32("Painting.estimate");

    // Unset reads null.
    try std.testing.expect((try rtx.getDynamic(painting, prov_id)) == null);

    var wtx = try session.begin(.read_write);
    defer wtx.deinit();
    try wtx.setDynamic(painting, prov_id, .{ .text = "private collection, Zurich" });
    try wtx.setDynamic(painting, est_id, .{ .decimal = 5_250_000 });
    switch (try wtx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }

    var vtx = try session.begin(.read_only);
    defer vtx.deinit();
    const prov = (try vtx.getDynamic(painting, prov_id)).?;
    try std.testing.expectEqualStrings("private collection, Zurich", prov.text);
    const est = (try vtx.getDynamic(painting, est_id)).?;
    try std.testing.expectEqual(@as(i64, 5_250_000), est.decimal);

    var report = try db.certify(std.testing.allocator);
    defer report.deinit();
    if (!report.ok()) {
        for (report.problems) |p| std.debug.print("cert problem: {s} serial={d} {s}\n", .{ @tagName(p.kind), p.serial, p.detail });
    }
    try std.testing.expect(report.ok());
}

test "raw face: createRaw, readRaw, updateRaw (own class only)" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const gallery = try tx.create(model.Gallery, .{ .name = "Annex", .founded = Date.fromMillis(0) });

    // createRaw: payload-level create, no typed struct needed at the
    // call site (the schema-less client path).
    const card = model.Card{ .title = "Site Plan", .dimensions = "420x297", .gallery = gallery };
    var payload: std.ArrayList(u8) = .empty;
    try zom.codec.encode(model.Card, tx.arena(), &card, &payload);
    const created = try tx.createRaw(model.card_class_id, 2, payload.items);
    const serial = created.serial;

    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }

    var rtx = try session.begin(.read_only);
    defer rtx.deinit();
    const serials = try rtx.allInstancesRaw(model.card_class_id, rtx.arena());
    try std.testing.expectEqual(@as(usize, 1), serials.len);
    const raw = try rtx.readRaw(serial);
    try std.testing.expectEqual(model.card_class_id, raw.class_id);
    try std.testing.expectEqual(@as(u32, 2), raw.layout_version);
    const back = try zom.codec.decode(model.Card, raw.payload, rtx.arena());
    try std.testing.expectEqualStrings("420x297", back.dimensions);

    // updateRaw with a class that is not the object's OWN → rejected.
    var wtx = try session.begin(.read_write);
    defer wtx.deinit();
    const gallery_class_id = comptime zom.schema.classDefOf(model.Gallery).class_id;
    try std.testing.expectError(error.ClassMismatch, wtx.updateRaw(serial, gallery_class_id, 2, payload.items));

    var renamed = back;
    renamed.title = "Site Plan (revised)";
    var payload2: std.ArrayList(u8) = .empty;
    try zom.codec.encode(model.Card, wtx.arena(), &renamed, &payload2);
    try wtx.updateRaw(serial, model.card_class_id, 2, payload2.items);
    switch (try wtx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }
}

test "migration: legacy v1 cards -> shadow batches -> activate -> v2 reads" {
    var tdb = try TestDb.init();
    defer tdb.deinit();

    // Phase 0: a legacy process writes five v1-layout cards.
    {
        const db = try tdb.openLegacy();
        defer db.close();
        try std.testing.expectEqual(@as(usize, 5), try model.seedLegacy(db, "West Wing"));
    }

    // Phase 1a: bare handle (no classes registered) shadows in batches.
    {
        const db = try tdb.openBare();
        defer db.close();
        const epoch = (try db.inspect()).schema_epoch;
        const plan = model.migrationPlan(epoch + 1);

        var total: u64 = 0;
        const batch = try db.migrationShadowStep(plan, 2);
        try std.testing.expectEqual(@as(u64, 2), batch); // batch 1
        total += batch;
        total += try db.migrationShadowStep(plan, 2); // batch 2
        try std.testing.expectEqual(@as(u64, 4), total);

        // A legacy process updates one card mid-flight — its shadow is
        // now stale and activation must re-transform it live.
        {
            const ldb = try tdb.openLegacy();
            defer ldb.close();
            var session = ldb.session();
            defer session.deinit();
            var tx = try session.begin(.read_write);
            defer tx.deinit();
            const serials = try tx.allInstancesRaw(model.card_class_id, tx.arena());
            // Update the first card's title through the v1 layout.
            const raw = try tx.readRaw(serials[0]);
            var v1 = try zom.codec.decode(model.CardV1, raw.payload, tx.arena());
            v1.title = "Framed Survey Map (annotated)";
            var payload: std.ArrayList(u8) = .empty;
            try zom.codec.encode(model.CardV1, tx.arena(), &v1, &payload);
            try tx.updateRaw(serials[0], model.card_class_id, 1, payload.items);
            switch (try tx.commit()) {
                .committed => {},
                .conflict => return error.UnexpectedConflict,
            }
        }

        total += try db.migrationShadowStep(plan, 2); // final card
        try std.testing.expectEqual(@as(u64, 5), total);

        // Phase 2: activate — stale shadows re-transform fresh.
        try db.migrationActivate(plan);
        const after = try db.inspect();
        try std.testing.expectEqual(epoch + 1, after.schema_epoch);

        // Re-activating the same epoch is rejected.
        try std.testing.expectError(error.SchemaMismatch, db.migrationActivate(plan));
    }

    // Phase 3: the current binary reads v2 — dimensions collapsed, the
    // mid-flight title update survived.
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();

        const serials = try tx.allInstancesRaw(model.card_class_id, tx.arena());
        try std.testing.expectEqual(@as(usize, 5), serials.len);
        for (serials) |s| {
            const raw = try tx.readRaw(s);
            try std.testing.expectEqual(@as(u32, 2), raw.layout_version);
            const card = try zom.codec.decode(model.Card, raw.payload, tx.arena());
            if (std.mem.eql(u8, card.title, "Framed Survey Map (annotated)")) {
                try std.testing.expectEqualStrings("840x600", card.dimensions);
            }
        }
        // Every card carries the transformed shape.
        const cards = try model.listCards(&tx);
        try std.testing.expectEqual(@as(usize, 5), cards.len);
    }

    // Restart AFTER the migration must be able to WRITE: the reopened
    // handle reloads the schema epoch (a regression here fails every
    // commit on this handle with SchemaMismatch).
    {
        const db = try tdb.open();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const serials = try tx.allInstancesRaw(model.card_class_id, tx.arena());
        const raw = try tx.readRaw(serials[0]);
        var card = try zom.codec.decode(model.Card, raw.payload, tx.arena());
        card.title = "post-migration edit";
        var payload: std.ArrayList(u8) = .empty;
        try zom.codec.encode(model.Card, tx.arena(), &card, &payload);
        try tx.updateRaw(serials[0], model.card_class_id, 2, payload.items);
        switch (try tx.commit()) {
            .committed => {},
            .conflict => return error.UnexpectedConflict,
        }
    }

    // Phase 4: a v1-registered process can no longer read the migrated
    // rows — layout 1 vs stored 2 is a SchemaMismatch.
    {
        const db = try tdb.openLegacy();
        defer db.close();
        var session = db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        const serials = try tx.allInstancesRaw(model.card_class_id, tx.arena());
        const ref = model.refFor(model.CardV1, db.db_id, serials[0]);
        try std.testing.expectError(error.SchemaMismatch, tx.get(ref, .title));
    }
}

test "backupTo writes a restorable copy" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    {
        const db = try tdb.open();
        defer db.close();
        _ = try model.seed(db);
        const dest = try std.fmt.allocPrintSentinel(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/backup.db",
            .{tdb.tmp.sub_path},
            0,
        );
        defer std.testing.allocator.free(dest);
        try db.backupTo(dest);
        // The proof of a backup: open it and read the collection back.
        const bdb = try zom.Database.open(std.testing.allocator, dest, .{ .event_log = .off });
        defer bdb.close();
        try model.registerCurrent(bdb);
        var session = bdb.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        try std.testing.expectEqual(@as(u64, 5), try tx.allInstancesCount(model.Exhibit));
    }
}

test "Decimal and Date scalars format and round-trip" {
    var tdb = try TestDb.init();
    defer tdb.deinit();
    const db = try tdb.open();
    defer db.close();

    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    const gallery = try tx.create(model.Gallery, .{ .name = "Q", .founded = Date.fromMillis(0) });
    _ = try tx.create(model.Painting, .{
        .title = "T",
        .accession = 0,
        .acquired = Date.fromMillis(1_700_000_000_000), // 2023-11-14
        .insured = Decimal.fromUnits(-125_50), // -$125.50
        .gallery = gallery,
        .medium = "oil",
    });
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.UnexpectedConflict,
    }

    var rtx = try session.begin(.read_only);
    defer rtx.deinit();
    const ledger = try model.ledgerFor(&rtx, gallery);
    try std.testing.expectEqualStrings("-125.50", ledger[0].insured);
    try std.testing.expectEqualStrings("2023-11-14", ledger[0].acquired);
}
