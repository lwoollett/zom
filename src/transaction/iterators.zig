//! Snapshot iterators returned by the collection read API
//! (set / dictionary / sequence iteration over materialized merges).

const ids = @import("../model/ids.zig");

pub fn SetIterator(comptime T: type) type {
    return struct {
        db_id: ids.DatabaseId,
        members: []u64,
        i: usize = 0,

        const Self = @This();
        pub const Entry = struct { member: ids.Ref(T) };
        pub const Element = Entry;

        /// Unified iterator shape (spec "Iterators"): every membership
        /// iterator yields an entry struct with a `.member` field —
        /// `seqIter` adds `.position`, `dictIter`/`mkIter` add `.key`.
        pub fn next(self: *Self) ?Entry {
            if (self.i >= self.members.len) return null;
            const e = Entry{
                .member = ids.Ref(T).fromOid(.{ .database_id = self.db_id, .serial = self.members[self.i] }),
            };
            self.i += 1;
            return e;
        }
    };
}

pub fn DictEntry(comptime T: type, comptime K: type) type {
    return struct {
        key: K,
        member: ids.Ref(T),
    };
}

pub fn DictIterator(comptime T: type, comptime K: type) type {
    return struct {
        entries: []DictEntry(T, K),
        i: usize = 0,

        const Self = @This();
        pub const Element = DictEntry(T, K);

        pub fn next(self: *Self) ?DictEntry(T, K) {
            if (self.i >= self.entries.len) return null;
            const e = self.entries[self.i];
            self.i += 1;
            return e;
        }
    };
}

/// Deterministic sequence iteration over a materialized snapshot+overlay
/// merge; entries ordered by position.
pub fn SeqIterator(comptime T: type) type {
    return struct {
        db_id: ids.DatabaseId,
        entries: []const SeqPos,
        i: usize = 0,

        const Self = @This();
        pub const SeqPos = struct { position: u64, member: u64 };

        pub fn next(self: *Self) ?struct { position: u64, member: ids.Ref(T) } {
            if (self.i >= self.entries.len) return null;
            const e = self.entries[self.i];
            self.i += 1;
            return .{ .position = e.position, .member = ids.Ref(T).fromOid(.{ .database_id = self.db_id, .serial = e.member }) };
        }
    };
}
