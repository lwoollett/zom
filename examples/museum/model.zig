//! model.zig — the museum domain model and shared operations.
//!
//! Schema-over-time showcase:
//!
//!   Gallery
//!     └── Exhibit (BASE: accession auto-increment per gallery, member
//!                   key = accession, unique — inherited by subclasses)
//!           ├── Painting  (medium, height_cm)
//!           └── Sculpture (material, weight_kg)
//!
//!   Card — the migration pair. `CardV1` (legacy layout 1: width/height
//!   as two integer fields) and `Card` (layout 2: one dimensions text
//!   field) share one class id, property ids, and relationship id, so a
//!   payload transform is the ONLY difference. The `evolve` mode runs
//!   the online-prepared migration (shadow batches → activate); the
//!   current binary reads the v2 layout, the `legacy` mode writes v1.
//!
//! Surfaces exercised that no other example touches: single inheritance
//! (`.inherits`, base-typed reads, `cast`, `instanceOf`, inherited
//! member-key dictionaries and auto-increment counters), dynamic
//! properties (`defineDynamicProperty`/`get`/`set`), the embedded raw
//! payload face (`createRaw`/`readRaw`/`updateRaw`/`allInstancesRaw`),
//! migration (`migrationShadowStep`/`migrationActivate`), the `Date`
//! and `Decimal` blessed scalars, and `backupTo`.

const std = @import("std");
const zom = @import("zom");
// A class's own `pub const zom = ...` shadows the module name inside
// field types — alias everything used in fields at file scope.
const Ref = zom.Ref;
const Date = zom.Date;
const Decimal = zom.Decimal;

// ---------------------------------------------------------------------------
// Classes (auto_ids: ids derive from names)
// ---------------------------------------------------------------------------

pub const Gallery = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };
    name: []const u8,
    founded: Date,
};

/// The base class. The accession counter and the per-gallery member-key
/// dictionary are declared HERE — both subclasses join the same ledger
/// and the same per-gallery numbering without redeclaring anything.
pub const Exhibit = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .auto_increment = .{
            .accession = .{ .per = .gallery },
        },
        .relationships = .{
            .gallery = .{
                .cardinality = .one_to_many,
                .on_delete = .restrict,
                .member_key = .{ .field = .accession, .unique = true },
            },
        },
    };
    title: []const u8,
    accession: i64, // 0 = assign-me (per-gallery, shared across subclasses)
    acquired: Date,
    insured: Decimal, // units, scale 2 (12_500_00 == $12,500.00)
    gallery: Ref(Gallery),
};

pub const Painting = struct {
    pub const zom = .{
        .auto_ids = true,
        .inherits = Exhibit,
        .layout_version = 1,
    };
    // Inherited fields, redeclared with the parent's types (validated
    // comptime against the parent chain — Zig has no field inheritance).
    title: []const u8,
    accession: i64,
    acquired: Date,
    insured: Decimal,
    gallery: Ref(Gallery),
    // Own properties.
    medium: []const u8,
    height_cm: i64 = 0,
};

pub const Sculpture = struct {
    pub const zom = .{
        .auto_ids = true,
        .inherits = Exhibit,
        .layout_version = 1,
    };
    title: []const u8,
    accession: i64,
    acquired: Date,
    insured: Decimal,
    gallery: Ref(Gallery),
    material: []const u8,
    weight_kg: f64 = 0,
};

// ---------------------------------------------------------------------------
// The migration pair (explicit ids: ONE class id, two layouts)
// ---------------------------------------------------------------------------

pub const card_class_id: u64 = 24000;
pub const card_gallery_rel: u32 = 305;

/// Legacy layout (v1). Only the `legacy` mode registers and writes it.
pub const CardV1 = struct {
    pub const zom = .{
        .class_id = card_class_id,
        .layout_version = 1,
        .property_ids = .{ .title = 1, .width_mm = 2, .height_mm = 3, .gallery = 4 },
        .relationships = .{
            .gallery = .{
                .id = card_gallery_rel,
                .cardinality = .one_to_many,
                .on_delete = .restrict,
            },
        },
    };
    title: []const u8,
    width_mm: i64,
    height_mm: i64,
    gallery: Ref(Gallery),
};

/// Current layout (v2): dimensions collapsed into one text field. The
/// registered class of every normal museum process.
pub const Card = struct {
    pub const zom = .{
        .class_id = card_class_id,
        .layout_version = 2,
        .property_ids = .{ .title = 1, .dimensions = 2, .gallery = 4 },
        .relationships = .{
            .gallery = .{
                .id = card_gallery_rel,
                .cardinality = .one_to_many,
                .on_delete = .restrict,
            },
        },
    };
    title: []const u8,
    /// "WxH" millimetres (written by the v1→v2 transform).
    dimensions: []const u8,
    gallery: Ref(Gallery),
};

/// The v1→v2 payload transform: decode as the legacy layout, re-encode
/// as the current one. Property ids are shared, so only the changed
/// fields move.
fn cardV1toV2(alloc: std.mem.Allocator, old_payload: []const u8) anyerror![]const u8 {
    const v1 = try zom.codec.decode(CardV1, old_payload, alloc);
    var dim_buf: [48]u8 = undefined;
    const dims = try alloc.dupe(u8, std.fmt.bufPrint(&dim_buf, "{d}x{d}", .{
        @as(u64, @intCast(v1.width_mm)),
        @as(u64, @intCast(v1.height_mm)),
    }) catch "?");
    const v2 = Card{ .title = v1.title, .dimensions = dims, .gallery = v1.gallery };
    var out: std.ArrayList(u8) = .empty;
    try zom.codec.encode(Card, alloc, &v2, &out);
    return out.items;
}

/// The museum's migration plan (epoch bumped by the caller).
pub fn migrationPlan(new_epoch: u64) zom.MigrationPlan {
    return .{
        .new_epoch = new_epoch,
        .steps = &.{
            .{
                .class_id = card_class_id,
                .new_layout_version = 2,
                .transform = cardV1toV2,
            },
        },
    };
}

// ---------------------------------------------------------------------------
// Registration (per mode — the layouts must not be registered together)
// ---------------------------------------------------------------------------

pub fn registerCurrent(db: *zom.Database) !void {
    try db.registerClass(Gallery);
    try db.registerClass(Exhibit);
    try db.registerClass(Painting);
    try db.registerClass(Sculpture);
    try db.registerClass(Card);
}

/// The legacy registrar (v1 card layout). Same class id, layout 1 —
/// registering both layouts on one database handle is a duplicate-class
/// error, which is the point: layout versions belong to releases.
pub fn registerLegacy(db: *zom.Database) !void {
    try db.registerClass(Gallery);
    try db.registerClass(CardV1);
}

// ---------------------------------------------------------------------------
// Seed data
// ---------------------------------------------------------------------------

/// Fixed civil dates (epoch-ms of UTC midnight) so output is stable.
fn y2k(year: i64, month: i64, day: i64) Date {
    // Days-from-civil (Howard Hinnant), then ms.
    const y: i64 = if (month <= 2) year - 1 else year;
    const era: i64 = @divFloor(y, 400);
    const yoe: i64 = y - era * 400;
    const m: i64 = month;
    const doy: i64 = @divTrunc(153 * (m + (if (m > 2) @as(i64, -3) else 9)) + 2, 5) + day - 1;
    const doe: i64 = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    const days: i64 = era * 146097 + doe - 719468;
    return Date.fromMillis(days * 86_400_000);
}

pub fn seed(db: *zom.Database) !usize {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    var added: usize = 0;
    const west = try tx.create(Gallery, .{ .name = "West Wing", .founded = y2k(1923, 4, 12) });
    const east = try tx.create(Gallery, .{ .name = "East Vault", .founded = y2k(1978, 9, 3) });

    const paintings = [_]struct { t: []const u8, m: []const u8, h: i64, i: i64, d: Date, g: Ref(Gallery) }{
        .{ .t = "Coastal Light", .m = "oil on linen", .h = 121, .i = 4_500_000, .d = y2k(2019, 3, 8), .g = west },
        .{ .t = "The Quarry", .m = "gouache", .h = 76, .i = 980_000, .d = y2k(2021, 11, 2), .g = west },
        .{ .t = "Night Harbour", .m = "oil on panel", .h = 45, .i = 2_100_000, .d = y2k(2023, 6, 19), .g = east },
    };
    for (paintings) |p| {
        _ = try tx.create(Painting, .{
            .title = p.t,
            .accession = 0, // assign-me: the shared per-gallery counter
            .acquired = p.d,
            .insured = Decimal.fromUnits(p.i),
            .gallery = p.g,
            .medium = p.m,
            .height_cm = p.h,
        });
        added += 1;
    }

    const sculptures = [_]struct { t: []const u8, m: []const u8, w: f64, i: i64, d: Date, g: Ref(Gallery) }{
        .{ .t = "Standing Figure", .m = "bronze", .w = 214.5, .i = 12_000_000, .d = y2k(2018, 1, 30), .g = west },
        .{ .t = "River Stone", .m = "basalt", .w = 88.0, .i = 350_000, .d = y2k(2022, 8, 14), .g = east },
    };
    for (sculptures) |s| {
        _ = try tx.create(Sculpture, .{
            .title = s.t,
            .accession = 0,
            .acquired = s.d,
            .insured = Decimal.fromUnits(s.i),
            .gallery = s.g,
            .material = s.m,
            .weight_kg = s.w,
        });
        added += 1;
    }

    switch (try tx.commit()) {
        .committed => return added,
        .conflict => return error.Conflict,
    }
}

/// Seed legacy cards in V1 layout (the `legacy` mode).
pub fn seedLegacy(db: *zom.Database, gallery_name: []const u8) !usize {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const gallery = (try findGallery(&tx, gallery_name)) orelse
        try tx.create(Gallery, .{ .name = gallery_name, .founded = y2k(1970, 1, 1) });

    const cards = [_]struct { t: []const u8, w: i64, h: i64 }{
        .{ .t = "Framed Survey Map", .w = 840, .h = 600 },
        .{ .t = "Blueprint, North Face", .w = 1189, .h = 841 },
        .{ .t = "Visitor Leaflet, 1923", .w = 210, .h = 297 },
        .{ .t = "Escalation Notice", .w = 297, .h = 420 },
        .{ .t = "Watercolour Study", .w = 560, .h = 430 },
    };
    for (cards) |c| {
        _ = try tx.create(CardV1, .{
            .title = c.t,
            .width_mm = c.w,
            .height_mm = c.h,
            .gallery = gallery,
        });
    }
    switch (try tx.commit()) {
        .committed => return cards.len,
        .conflict => return error.Conflict,
    }
}

// ---------------------------------------------------------------------------
// Queries
// ---------------------------------------------------------------------------

pub fn findGallery(tx: anytype, name: []const u8) !?Ref(Gallery) {
    var it = try tx.allInstances(Gallery);
    while (it.next()) |e| {
        if (std.mem.eql(u8, try tx.get(e.member, .name), name)) return e.member;
    }
    return null;
}

pub const GalleryView = struct { serial: u64, name: []const u8, founded: []const u8, exhibits: u64 };

pub fn listGalleries(tx: anytype) ![]GalleryView {
    const cap = try tx.allInstancesCount(Gallery);
    var out = try tx.arena().alloc(GalleryView, cap);
    var n: usize = 0;
    var it = try tx.allInstances(Gallery);
    while (it.next()) |e| {
        var fbuf: [16]u8 = undefined;
        out[n] = .{
            .serial = e.member.oid.serial,
            .name = try tx.get(e.member, .name),
            .founded = try tx.arena().dupe(u8, (try tx.get(e.member, .founded)).formatISO(&fbuf)),
            .exhibits = try tx.mkCount(e.member, Exhibit, .gallery),
        };
        n += 1;
    }
    return out[0..n];
}

pub const LedgerEntry = struct {
    accession: i64,
    serial: u64,
    title: []const u8,
    kind: []const u8,
    detail: []const u8,
    insured: []const u8,
    acquired: []const u8,
};

/// One gallery's acquisition ledger: the INHERITED member-key
/// dictionary, ascending accession, mixed subclasses, base-typed reads.
/// `detail` peeks at subclass properties via `cast`.
pub fn ledgerFor(tx: anytype, gallery: Ref(Gallery)) ![]LedgerEntry {
    const cap = try tx.mkCount(gallery, Exhibit, .gallery);
    var out = try tx.arena().alloc(LedgerEntry, cap);
    var n: usize = 0;
    var it = try tx.mkIter(gallery, Exhibit, .gallery);
    while (it.next()) |e| {
        var ibuf: [24]u8 = undefined;
        var abuf: [16]u8 = undefined;
        const insured = (try tx.get(e.member, .insured)).format(2, &ibuf);
        const acquired = (try tx.get(e.member, .acquired)).formatISO(&abuf);
        var kind: []const u8 = "exhibit";
        var detail: []const u8 = "";
        if (try tx.cast(e.member, Painting)) |p| {
            kind = "painting";
            detail = try std.fmt.allocPrint(tx.arena(), "{s}, {d} cm", .{ try tx.get(p, .medium), @as(u64, @intCast(try tx.get(p, .height_cm))) });
        } else if (try tx.cast(e.member, Sculpture)) |s| {
            kind = "sculpture";
            detail = try std.fmt.allocPrint(tx.arena(), "{s}, {d} kg", .{ try tx.get(s, .material), try tx.get(s, .weight_kg) });
        }
        out[n] = .{
            .accession = e.key,
            .serial = e.member.oid.serial,
            .title = try tx.get(e.member, .title),
            .kind = kind,
            .detail = detail,
            .insured = try tx.arena().dupe(u8, insured),
            .acquired = try tx.arena().dupe(u8, acquired),
        };
        n += 1;
    }
    return out[0..n];
}

pub const CardView = struct { serial: u64, title: []const u8, dimensions: []const u8 };

pub fn listCards(tx: anytype) ![]CardView {
    const serials = try tx.allInstancesRaw(card_class_id, tx.arena());
    var out = try tx.arena().alloc(CardView, serials.len);
    var n: usize = 0;
    for (serials) |s| {
        const raw = try tx.readRaw(s);
        const card = zom.codec.decode(Card, raw.payload, tx.arena()) catch continue;
        out[n] = .{ .serial = s, .title = card.title, .dimensions = card.dimensions };
        n += 1;
    }
    return out[0..n];
}

// ---------------------------------------------------------------------------
// Class-name → id (for the dynamic-property REPL commands)
// ---------------------------------------------------------------------------

pub fn classIdForName(name: []const u8) ?struct { id: u64, label: []const u8 } {
    const map = .{
        .{ "Gallery", comptime classIdOf(Gallery) },
        .{ "Exhibit", comptime classIdOf(Exhibit) },
        .{ "Painting", comptime classIdOf(Painting) },
        .{ "Sculpture", comptime classIdOf(Sculpture) },
        .{ "Card", comptime classIdOf(Card) },
    };
    inline for (map) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return .{ .id = entry[1], .label = entry[0] };
    }
    return null;
}

fn classIdOf(comptime T: type) u64 {
    return comptime zom.schema.classDefOf(T).class_id;
}

pub fn refFor(comptime T: type, database_id: [16]u8, serial: u64) Ref(T) {
    return Ref(T).fromOid(.{ .database_id = database_id, .serial = serial });
}
