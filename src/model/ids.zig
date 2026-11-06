//! Object identity: database-qualified persistent identifiers and typed
//! references (spec.md "Object identity").
//!
//! Invariants honored here: INV-01 (identity never depends on a memory
//! address) and INV-02 (allocated identities are never reassigned).

const std = @import("std");

/// Identity of one database lineage. Random 128-bit value generated at
/// database creation; never changes for the life of the database.
pub const DatabaseId = [16]u8;

/// Database-qualified persistent object identifier.
///
/// This is an in-memory representation, not a persisted ABI: durable records
/// store the serial and resolve the database identity from database metadata.
pub const Oid = struct {
    database_id: DatabaseId,
    serial: u64,

    pub fn eql(a: Oid, b: Oid) bool {
        return a.serial == b.serial and std.mem.eql(u8, &a.database_id, &b.database_id);
    }

    pub fn format(self: Oid, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        // Short rendering: 4 database-id bytes + serial, enough to correlate
        // in diagnostics without dumping the whole id.
        try writer.print("{x:0>4}:{d}", .{ std.mem.readInt(u16, self.database_id[0..2], .big), self.serial });
    }
};

/// Typed handle to a persistent object of class `T`.
///
/// A handle does not keep the object in cache, does not prove the object
/// exists, and can outlive the transaction that produced it. The class is
/// checked against the registered runtime class when the handle is
/// dereferenced through a transaction.
pub fn Ref(comptime T: type) type {
    return struct {
        oid: Oid,

        /// Marker used by the codec to recognise reference-typed fields.
        pub const zom_ref_target = T;

        const Self = @This();

        pub fn target() type {
            return T;
        }

        pub fn fromOid(oid: Oid) Self {
            return .{ .oid = oid };
        }

        /// Compile-time checked upcast to a parent class ref (spec.md
        /// "Inheritance", single inheritance): zero-cost — the hierarchy
        /// is proven at compile time; runtime checks still apply on
        /// resolution. The mirror of `Transaction.cast` (runtime-checked
        /// downcast).
        pub fn upcast(self: Self, comptime Parent: type) Ref(Parent) {
            comptime {
                const schema = @import("schema.zig");
                if (T != Parent) {
                    var current = T;
                    var found = false;
                    var hops: usize = 0;
                    while (hops < 256) : (hops += 1) {
                        const P = schema.parentTypeOf(current) orelse break;
                        if (P == Parent) {
                            found = true;
                            break;
                        }
                        current = P;
                    }
                    if (!found) {
                        @compileError(@typeName(T) ++ " is not a subclass of " ++ @typeName(Parent));
                    }
                }
            }
            return Ref(Parent).fromOid(self.oid);
        }
    };
}

/// Serials at or above this bound belong to node-shared transients.
pub const shared_serial_base: u64 = 1 << 62;

/// Serials at or above this bound belong to session-local transients and
/// never appear in the persistent namespace. Resolving a persistent handle
/// with such a serial is a lifetime violation (INV-14).
pub const transient_serial_base: u64 = 1 << 63;

/// Typed handle to a session-local transient object of class `T`.
///
/// Deliberately does NOT carry a `zom_ref_target` marker, so it can never
/// be passed where a persistent `Ref` is expected — the type system rejects
/// persistent-to-transient references at compile time (T-05).
pub fn TransientRef(comptime T: type) type {
    return struct {
        serial: u64,

        pub const zom_transient_target = T;
    };
}

/// True when `T` is a `Ref(...)` handle type.
pub fn isRefType(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .@"struct") return false;
    return @hasDecl(T, "zom_ref_target") and @TypeOf(T.zom_ref_target) == type;
}

/// True when `T` is a collection handle type (SetRef/SeqRef/DictRef —
/// owned-collection property fields, S4.1). Recognised via the
/// `zom_collection` marker carried by the handle types; the payload
/// encoding is byte-identical to a reference (database_id + serial).
pub fn isCollectionRefType(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .@"struct") return false;
    return @hasDecl(T, "zom_collection") and @hasDecl(T, "zom_element");
}
