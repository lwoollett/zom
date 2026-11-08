//! model.zig — the jukebox domain model and shared operations.
//!
//! Class graph:
//!
//!   Library (singleton, root "library")
//!     ├── crate  : SetRef(Track)           owned set (S4.1)
//!     └── genres : DictRef(Track, str)     owned multi-dictionary (S4.1)
//!   Artist
//!     └── Track  [member key = (album, track_no), unique — S4.2]
//!   Playlist
//!     └── tracks : SeqRef(Track)           owned sequence (S4.1);
//!                 deleting the playlist deletes the sequence
//!
//! Surfaces exercised that the auction-house does not touch: persistent
//! sets, unique/multi dictionaries, ordered sequences with in-place ops
//! (`seqSwap` — S4.4), owned collection-valued properties, compound
//! member keys, class-extent scans (`allInstances`), and the TimeStamp
//! blessed scalar.

const std = @import("std");
const zom = @import("zom");
// A class's own `pub const zom = ...` shadows the module name inside
// field types — alias the handle types at file scope.
const Ref = zom.Ref;
const SetRef = zom.SetRef;
const DictRef = zom.DictRef;
const SeqRef = zom.SeqRef;
const TimeStamp = zom.TimeStamp;

// ---------------------------------------------------------------------------
// Classes (auto_ids: class/property/relationship ids derive from names)
// ---------------------------------------------------------------------------

pub const Library = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };
    name: []const u8 = "main",
    /// The crate: an owned SET of tracks (S4.1 — its lifetime is bound
    /// to this property value).
    crate: ?SetRef(Track) = null,
    /// Secondary index: every track filed under its genre. A MULTI
    /// dictionary — many tracks share a key.
    genres: ?DictRef(Track, []const u8) = null,
};

pub const Artist = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };
    name: []const u8,
};

pub const Track = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .relationships = .{
            .artist = .{
                .cardinality = .one_to_many,
                .on_delete = .cascade,
                // Compound member key (S4.2): one (album, track_no) per
                // artist. Album components order by length frame, then
                // bytes; track_no orders numerically within an album.
                .member_key = .{ .fields = &.{ .album, .track_no }, .unique = true },
            },
        },
    };
    title: []const u8,
    album: []const u8,
    track_no: i64,
    duration_secs: i64,
    genre: []const u8,
    added: TimeStamp,
    artist: Ref(Artist),
};

pub const Playlist = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
    };
    name: []const u8,
    created: TimeStamp,
    /// The running order: an owned SEQUENCE (S4.1). `pl del` deletes the
    /// playlist object and the sequence dies with it — entries, never
    /// members.
    tracks: ?SeqRef(Track) = null,
};

pub fn registerClasses(db: *zom.Database) !void {
    try db.registerClass(Library);
    try db.registerClass(Artist);
    try db.registerClass(Track);
    try db.registerClass(Playlist);
}

/// Create the Library singleton and its two owned collections on first
/// boot (idempotent).
pub fn ensureLibrary(db: *zom.Database) !void {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    if (try tx.getRoot(Library, "library")) |_| return;
    const crate = try tx.createSet(Track);
    const genres = try tx.createDictMulti(Track, []const u8);
    const lib = try tx.create(Library, .{ .crate = crate, .genres = genres });
    try tx.setRoot("library", lib);
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

/// The library ref inside an open transaction.
pub fn libraryRef(tx: anytype) !?Ref(Library) {
    return try tx.getRoot(Library, "library");
}

// ---------------------------------------------------------------------------
// Views
// ---------------------------------------------------------------------------

pub const ArtistView = struct { serial: u64, name: []const u8, tracks: u64 };

pub const TrackView = struct {
    serial: u64,
    title: []const u8,
    album: []const u8,
    track_no: i64,
    duration_secs: i64,
    genre: []const u8,
    artist: []const u8,
};

pub const CatalogEntry = struct {
    album: []const u8,
    track_no: i64,
    view: TrackView,
};

pub const PlaylistView = struct {
    serial: u64,
    name: []const u8,
    entries: u64,
    total_secs: i64,
};

fn trackView(tx: anytype, ref: Ref(Track)) !TrackView {
    return .{
        .serial = ref.oid.serial,
        .title = try tx.get(ref, .title),
        .album = try tx.get(ref, .album),
        .track_no = try tx.get(ref, .track_no),
        .duration_secs = try tx.get(ref, .duration_secs),
        .genre = try tx.get(ref, .genre),
        .artist = try tx.get((try tx.get(ref, .artist)), .name),
    };
}

// ---------------------------------------------------------------------------
// Library queries
// ---------------------------------------------------------------------------

/// All artists with their track counts (class-extent scan + derived
/// member-key counts).
pub fn listArtists(tx: anytype) ![]ArtistView {
    var n: usize = 0;
    var it = try tx.allInstances(Artist);
    const cap = try tx.allInstancesCount(Artist);
    var out = try tx.arena().alloc(ArtistView, cap);
    while (it.next()) |e| {
        out[n] = .{
            .serial = e.member.oid.serial,
            .name = try tx.get(e.member, .name),
            .tracks = try tx.mkCount(e.member, Track, .artist),
        };
        n += 1;
    }
    return out[0..n];
}

/// Find an artist by exact name (extent scan).
pub fn findArtist(tx: anytype, name: []const u8) !?Ref(Artist) {
    var it = try tx.allInstances(Artist);
    while (it.next()) |e| {
        if (std.mem.eql(u8, try tx.get(e.member, .name), name)) return e.member;
    }
    return null;
}

/// One artist's catalog, member-key order: album groups (length-framed
/// string order), track_no ascending inside each group.
pub fn catalogFor(tx: anytype, artist: Ref(Artist)) ![]CatalogEntry {
    const cap = try tx.mkCount(artist, Track, .artist);
    var out = try tx.arena().alloc(CatalogEntry, cap);
    var n: usize = 0;
    var it = try tx.mkIter(artist, Track, .artist);
    while (it.next()) |e| {
        out[n] = .{
            .album = e.key[0],
            .track_no = e.key[1],
            .view = try trackView(tx, e.member),
        };
        n += 1;
    }
    return out[0..n];
}

/// Case-insensitive substring test (std.ascii lost its helper in 0.17).
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        const candidate = haystack[i .. i + needle.len];
        var match = true;
        for (candidate, needle) |ch, n| {
            if (std.ascii.toLower(ch) != std.ascii.toLower(n)) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

/// Substring search over the whole track extent (`allInstances`).
pub fn searchTracks(tx: anytype, needle: []const u8) ![]TrackView {
    const cap = try tx.allInstancesCount(Track);
    var out = try tx.arena().alloc(TrackView, cap);
    var n: usize = 0;
    var it = try tx.allInstances(Track);
    while (it.next()) |e| {
        const t = try trackView(tx, e.member);
        if (containsIgnoreCase(t.title, needle) or
            containsIgnoreCase(t.album, needle) or
            containsIgnoreCase(t.artist, needle) or
            containsIgnoreCase(t.genre, needle))
        {
            out[n] = t;
            n += 1;
        }
    }
    return out[0..n];
}

/// A track by serial, or null (extent seek — honest about the cost:
/// keyed access is what member-key dictionaries are for).
pub fn trackBySerial(tx: anytype, serial: u64) !?TrackView {
    var it = try tx.allInstances(Track);
    while (it.next()) |e| {
        if (e.member.oid.serial == serial) return try trackView(tx, e.member);
    }
    return null;
}

/// Genre → track count, ascending by key (dictionary iteration).
pub const GenreCount = struct { genre: []const u8, count: usize };

pub fn genreSummary(tx: anytype, library: Ref(Library)) ![]GenreCount {
    const dict = (try tx.get(library, .genres)).?;
    var it = try tx.dictIter(dict);
    var out: std.ArrayList(GenreCount) = .empty;
    var prev: ?[]const u8 = null;
    while (it.next()) |e| {
        if (prev != null and std.mem.eql(u8, prev.?, e.key)) {
            out.items[out.items.len - 1].count += 1;
        } else {
            try out.append(tx.arena(), .{ .genre = e.key, .count = 1 });
            prev = e.key;
        }
    }
    return out.items;
}

/// All tracks in one genre (multi-dictionary: iterate, filter by key).
pub fn genreTracks(tx: anytype, library: Ref(Library), genre: []const u8) ![]TrackView {
    const dict = (try tx.get(library, .genres)).?;
    var it = try tx.dictIter(dict);
    var out: std.ArrayList(TrackView) = .empty;
    while (it.next()) |e| {
        if (!std.mem.eql(u8, e.key, genre)) continue;
        try out.append(tx.arena(), try trackView(tx, e.member));
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// Crate (owned set)
// ---------------------------------------------------------------------------

pub fn crateAdd(db: *zom.Database, track_serial: u64) !void {
    var session = db.session();
    defer session.deinit();
    var attempt: u8 = 0;
    while (attempt < 4) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(5);
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const lib = (try libraryRef(&tx)) orelse return error.NoLibrary;
        const crate = (try tx.get(lib, .crate)).?;
        var found = false;
        var it = try tx.allInstances(Track);
        while (it.next()) |e| {
            if (e.member.oid.serial != track_serial) continue;
            try tx.setAdd(crate, e.member);
            found = true;
        }
        if (!found) return error.NoSuchTrack;
        switch (try tx.commit()) {
            .committed => return,
            .conflict => continue,
        }
    }
    return error.Raced;
}

pub fn crateRemove(db: *zom.Database, track_serial: u64) !bool {
    var session = db.session();
    defer session.deinit();
    var attempt: u8 = 0;
    while (attempt < 4) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(5);
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const lib = (try libraryRef(&tx)) orelse return error.NoLibrary;
        const crate = (try tx.get(lib, .crate)).?;
        var removed = false;
        var it = try tx.allInstances(Track);
        while (it.next()) |e| {
            if (e.member.oid.serial != track_serial) continue;
            try tx.setRemove(crate, e.member);
            removed = true;
        }
        switch (try tx.commit()) {
            .committed => return removed,
            .conflict => continue,
        }
    }
    return error.Raced;
}

pub fn crateList(tx: anytype, library: Ref(Library)) ![]TrackView {
    const crate = (try tx.get(library, .crate)).?;
    var it = try tx.setIter(crate);
    var out: std.ArrayList(TrackView) = .empty;
    while (it.next()) |e| {
        try out.append(tx.arena(), try trackView(tx, e.member));
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// Playlists (owned sequences, in-place ops)
// ---------------------------------------------------------------------------

pub fn findPlaylist(tx: anytype, name: []const u8) !?Ref(Playlist) {
    var it = try tx.allInstances(Playlist);
    while (it.next()) |e| {
        if (std.mem.eql(u8, try tx.get(e.member, .name), name)) return e.member;
    }
    return null;
}

pub fn listPlaylists(tx: anytype) ![]PlaylistView {
    const cap = try tx.allInstancesCount(Playlist);
    var out = try tx.arena().alloc(PlaylistView, cap);
    var n: usize = 0;
    var it = try tx.allInstances(Playlist);
    while (it.next()) |e| {
        var entries: u64 = 0;
        var total: i64 = 0;
        if (try tx.get(e.member, .tracks)) |seq| {
            entries = try tx.seqCount(seq);
            var sit = try tx.seqIter(seq);
            while (sit.next()) |se| total += try tx.get(se.member, .duration_secs);
        }
        out[n] = .{
            .serial = e.member.oid.serial,
            .name = try tx.get(e.member, .name),
            .entries = entries,
            .total_secs = total,
        };
        n += 1;
    }
    return out[0..n];
}

/// A playlist's running order with positions (sequence iteration).
pub const SeqEntry = struct { position: u64, view: TrackView };

pub fn playlistEntries(tx: anytype, playlist: Ref(Playlist)) ![]SeqEntry {
    const seq = (try tx.get(playlist, .tracks)) orelse return &.{};
    var it = try tx.seqIter(seq);
    var out: std.ArrayList(SeqEntry) = .empty;
    while (it.next()) |e| {
        try out.append(tx.arena(), .{ .position = e.position, .view = try trackView(tx, e.member) });
    }
    return out.items;
}

pub const PlOp = enum { append, insert_at, remove_at, swap };

/// One in-place playlist edit. `swap` is the S4.4 showcase: positions a
/// and b exchange without rewriting the tail (`seqSwap`), where
/// insert/remove shift it (`seqInsertAt` / `seqRemoveAt`).
pub fn playlistEdit(db: *zom.Database, name: []const u8, op: PlOp, a: u64, b: u64) !void {
    var session = db.session();
    defer session.deinit();
    var attempt: u8 = 0;
    while (attempt < 4) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(5);
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const pl = (try findPlaylist(&tx, name)) orelse return error.NoSuchPlaylist;
        const seq = (try tx.get(pl, .tracks)) orelse return error.EmptyPlaylist;
        switch (op) {
            .append => {
                var found = false;
                var it = try tx.allInstances(Track);
                while (it.next()) |e| {
                    if (e.member.oid.serial != a) continue;
                    try tx.seqAppend(seq, e.member);
                    found = true;
                }
                if (!found) return error.NoSuchTrack;
            },
            .insert_at => try tx.seqInsertAt(seq, a, try trackRefFor(&tx, b)),
            .remove_at => try tx.seqRemoveAt(seq, a),
            .swap => try tx.seqSwap(seq, a, b),
        }
        switch (try tx.commit()) {
            .committed => return,
            .conflict => continue,
        }
    }
    return error.Raced;
}

fn trackRefFor(tx: anytype, serial: u64) !Ref(Track) {
    var it = try tx.allInstances(Track);
    while (it.next()) |e| {
        if (e.member.oid.serial == serial) return e.member;
    }
    return error.NoSuchTrack;
}

pub fn playlistNew(db: *zom.Database, name: []const u8) !void {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();
    if (try findPlaylist(&tx, name)) |_| return error.PlaylistExists;
    const seq = try tx.createSeq(Track);
    _ = try tx.create(Playlist, .{
        .name = name,
        .created = zom.TimeStamp.fromMillis(zom.wallClockMillis()),
        .tracks = seq,
    });
    switch (try tx.commit()) {
        .committed => {},
        .conflict => return error.Conflict,
    }
}

/// Delete a playlist: the owned sequence dies with it (entries, never
/// members — the tracks stay in the library).
pub fn playlistDelete(db: *zom.Database, name: []const u8) !u64 {
    var session = db.session();
    defer session.deinit();
    var attempt: u8 = 0;
    while (attempt < 4) : (attempt += 1) {
        if (attempt > 0) zom.sleepMs(5);
        var tx = try session.begin(.read_write);
        defer tx.deinit();
        const pl = (try findPlaylist(&tx, name)) orelse return error.NoSuchPlaylist;
        var entries: u64 = 0;
        if (try tx.get(pl, .tracks)) |seq| entries = try tx.seqCount(seq);
        try tx.delete(pl);
        switch (try tx.commit()) {
            .committed => return entries,
            .conflict => continue,
        }
    }
    return error.Raced;
}

// ---------------------------------------------------------------------------
// Seed data
// ---------------------------------------------------------------------------

pub const SeedArtist = struct {
    name: []const u8,
    albums: []const SeedAlbum,
};

pub const SeedAlbum = struct {
    name: []const u8,
    genre: []const u8,
    tracks: []const SeedTrack,
};

pub const SeedTrack = struct {
    title: []const u8,
    secs: i64,
};

pub const seed_data = [_]SeedArtist{
    .{ .name = "Coltrane", .albums = &.{
        .{ .name = "A Love Supreme", .genre = "jazz", .tracks = &.{
            .{ .title = "Acknowledgement", .secs = 452 },
            .{ .title = "Resolution", .secs = 426 },
            .{ .title = "Pursuance", .secs = 663 },
            .{ .title = "Psalm", .secs = 437 },
        } },
        .{ .name = "Giant Steps", .genre = "jazz", .tracks = &.{
            .{ .title = "Giant Steps", .secs = 283 },
            .{ .title = "Countdown", .secs = 349 },
            .{ .title = "Spiral", .secs = 367 },
        } },
    } },
    .{ .name = "Aretha", .albums = &.{
        .{ .name = "Amazing Grace", .genre = "soul", .tracks = &.{
            .{ .title = "Mary Don't You Weep", .secs = 429 },
            .{ .title = "Precious Memories", .secs = 311 },
            .{ .title = "How I Got Over", .secs = 458 },
        } },
    } },
    .{ .name = "Nina", .albums = &.{
        .{ .name = "Pastel Blues", .genre = "soul", .tracks = &.{
            .{ .title = "Be My Husband", .secs = 234 },
            .{ .title = "Sinnerman", .secs = 643 },
            .{ .title = "Ain't No Use", .secs = 341 },
        } },
    } },
    .{ .name = "The J.B.'s", .albums = &.{
        .{ .name = "Live at the Apollo", .genre = "funk", .tracks = &.{
            .{ .title = "Get Up (I Feel Like Being A Sex Machine)", .secs = 318 },
            .{ .title = "Super Bad", .secs = 505 },
            .{ .title = "Get Up, Get Into It, Get Involved", .secs = 437 },
            .{ .title = "Soul Power", .secs = 527 },
        } },
    } },
};

/// Load the seed library. Idempotent per artist: skips artists that
/// already exist. Every track is also filed into the genre dict.
pub fn seed(db: *zom.Database) !usize {
    var session = db.session();
    defer session.deinit();
    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const lib = (try libraryRef(&tx)) orelse return error.NoLibrary;
    const genres = (try tx.get(lib, .genres)).?;
    const added_at = zom.TimeStamp.fromMillis(zom.wallClockMillis());
    var added: usize = 0;

    for (seed_data) |sa| {
        if (try findArtist(&tx, sa.name)) |_| continue;
        const artist = try tx.create(Artist, .{ .name = sa.name });
        for (sa.albums) |album| {
            for (album.tracks, 0..) |st, i| {
                const track = try tx.create(Track, .{
                    .title = st.title,
                    .album = album.name,
                    .track_no = @intCast(i + 1),
                    .duration_secs = st.secs,
                    .genre = album.genre,
                    .added = added_at,
                    .artist = artist,
                });
                // Secondary index: file under the genre (multi-dict).
                try tx.dictPut(genres, album.genre, track);
                added += 1;
            }
        }
    }
    switch (try tx.commit()) {
        .committed => return added,
        .conflict => return error.Conflict,
    }
}

// ---------------------------------------------------------------------------
// Formatting
// ---------------------------------------------------------------------------

/// "m:ss" (or "h:mm:ss" past the hour).
pub fn fmtDuration(buf: []u8, secs: i64) []const u8 {
    if (secs < 0) return "?";
    const s: u64 = @intCast(secs);
    if (s >= 3600) {
        return std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ s / 3600, (s / 60) % 60, s % 60 }) catch "?";
    }
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ s / 60, s % 60 }) catch "?";
}
