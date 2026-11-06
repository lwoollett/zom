//! Runtime relationship registry (spec.md "Relationships and inverses",
//! "Metadata and schema registry").
//!
//! Classes declare relationships in their comptime `zom` metadata; this
//! module turns those declarations into ordinary runtime data plus a small
//! per-class vtable so the commit-time planner can walk payloads of any
//! registered class without compile-time type information.
//!
//! Canonical state: the reference FIELD on the source object is the single
//! authoritative representation. The reference-edge inventory is derived
//! and maintained at commit; inverse collections are computed from it.

const std = @import("std");
const ids = @import("ids.zig");
const schema = @import("schema.zig");
const codec = @import("codec.zig");
const auto_id = @import("auto_id.zig");
const coll = @import("../collection/collections.zig");

pub const Error = error{
    DuplicateClassId,
    DuplicateRelationshipId,
    InvalidRelationshipDeclaration,
    NotFound,
    ClassMismatch,
    ParentNotRegistered,
    OutOfMemory,
    CorruptionDetected,
};

pub const Cardinality = enum { one_to_one, one_to_many };

/// Deletion policy applied to INCOMING references when the target object
/// is deleted (spec.md "Deletion and ownership").
pub const Policy = enum {
    /// Reject deletion while references exist.
    restrict,
    /// Clear optional references on the referencing objects.
    nullify,
    /// Delete the referencing objects (ownership: at most one owner per
    /// object, cycles rejected, atomic cascade).
    cascade,
};

/// Conditional inverse membership (spec "Conditional relationships"):
/// a pure, deterministic predicate over one declared property of the
/// SOURCE (member) object. Stored as canonical key bytes so evaluation is
/// a byte comparison — no runtime code, no network, clock, or queries.
pub const Condition = struct {
    property_id: u32,
    expected_key: []const u8,
};

pub const RelationshipDesc = struct {
    id: u32,
    name: []const u8,
    property_id: u32,
    source_class_id: u64,
    target_class_id: u64,
    cardinality: Cardinality,
    policy: Policy,
    condition: ?Condition = null,
    /// Member-key dictionary (spec "Member-key maintenance"): key
    /// properties on the SOURCE (member) class, declaration order; empty
    /// when not keyed. Single-field `.field` declarations are one-element
    /// slices (S4.2 generalised the shape).
    member_key_property_ids: []const u32 = &.{},
    member_key_fields: []const []const u8 = &.{},
    member_key_unique: bool = false,
};

pub const Edge = struct {
    property_id: u32,
    relationship_id: u32,
    to_serial: u64,
};

/// Auto-increment property declaration (spec "Auto-increment
/// properties"): `auto_increment = .{ .field = .{}, .scoped = .{ .per =
/// .owner_ref } }` in the `zom` decl. Value 0 in a create payload means
/// "assign me" (allocation happens at create time); non-zero is an
/// explicit import that advances the counter's durable high-water mark
/// first. Immutable after create. Counter identity is (declaring class
/// id, property id, owner serial) — inherited declarations keep the
/// ancestor's identity across subclasses.
pub const AutoPropDesc = struct {
    /// DECLARING class (counter identity stays with the ancestor for
    /// inherited auto properties).
    class_id: u64,
    property_id: u32,
    field: []const u8,
    /// Owner-scope property id (a Ref field), or 0 for global scope.
    scope_property_id: u32 = 0,
    scope_field: ?[]const u8 = null,
    /// Field type is i64 (int_signed payload encoding) vs u64.
    signed: bool = false,
};

pub const ClassVTable = struct {
    class_id: u64,
    layout_version: u32,
    /// Declared parent class (0 for roots); the registry carries the
    /// same link for hierarchy checks (spec.md "Inheritance").
    parent_class_id: u64 = 0,
    /// All relationships reachable from this class: inherited from the
    /// parent chain (same ids, declared by the ancestor) plus own.
    rels: []const RelationshipDesc,
    /// All auto-increment properties reachable from this class:
    /// inherited (ancestor's identity) plus own.
    auto_props: []const AutoPropDesc = &.{},
    /// Extract all reference edges from a canonical payload.
    edges_of: *const fn (payload: []const u8, alloc: std.mem.Allocator) Error![]const Edge,
    /// Return a new payload with one reference field nulled. Returns null
    /// when the field is already null. The result is allocated with `alloc`.
    null_edge: *const fn (payload: []const u8, property_id: u32, alloc: std.mem.Allocator) Error!?[]const u8,
    /// Canonical member-key bytes for one property id of this class, or
    /// null when the property is absent from the payload.
    key_of: *const fn (payload: []const u8, property_ids: []const u32, alloc: std.mem.Allocator) Error!?[]const u8,
    /// Collection-valued properties reachable from this class (own +
    /// inherited — classDefOf merges parent props): targets of the
    /// owned-collection lifetime rule (S4.1).
    collection_props: []const CollectionPropDesc = &.{},
};

/// Runtime metadata for one collection-valued property (S4.1): what the
/// commit-time ownership validation checks a non-null property value
/// against — the target collection's element class and key kind.
pub const CollectionPropDesc = struct {
    property_id: u32,
    element_class_id: u64,
    key_kind: coll.KeyKind,
};

pub const DynamicValueKind = enum(u8) {
    boolean = 1,
    int_signed = 2,
    int_unsigned = 3,
    text = 4,
    reference = 5,
    /// S4.3 blessed scalars (wire codes 6-9; protocol v4).
    decimal = 6,
    date = 7,
    time = 8,
    timestamp = 9,
};

/// Descriptor-backed runtime property (spec "Dynamic properties"): stable
/// id, explicit kind, validation, and reference tracking. Not a runtime
/// addition to any native struct layout — values live in the canonical
/// payload keyed by property id.
pub const DynamicPropertyDesc = struct {
    class_id: u64,
    property_id: u32,
    name: []const u8,
    kind: DynamicValueKind,
    optional: bool = false,
};

pub const Registry = struct {
    alloc: std.mem.Allocator,
    by_class: std.AutoHashMapUnmanaged(u64, *const ClassVTable) = .empty,
    /// class_id -> declared parent class_id (spec.md "Inheritance").
    parent_of: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    dynamic: std.ArrayList(*DynamicPropertyDesc) = .empty,
    dynamic_by_class: std.AutoHashMapUnmanaged(u64, std.ArrayList(*DynamicPropertyDesc)) = .empty,
    by_rel_id: std.AutoHashMapUnmanaged(u32, *const RelationshipDesc) = .empty,
    /// relationship id -> owner class vtable (for staged-payload walks).
    rel_owner: std.AutoHashMapUnmanaged(u32, *const ClassVTable) = .empty,
    /// Dense list for ordered scans (certifier).
    rel_list: std.ArrayList(*const RelationshipDesc) = .empty,
    /// Vtables allocated by registerClass, freed in deinit.
    allocated: std.ArrayList(*ClassVTable) = .empty,

    pub fn init(alloc: std.mem.Allocator) Registry {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Registry) void {
        for (self.dynamic.items) |d| {
            self.alloc.free(d.name);
            self.alloc.destroy(d);
        }
        self.dynamic.deinit(self.alloc);
        var dit = self.dynamic_by_class.valueIterator();
        while (dit.next()) |list| list.deinit(self.alloc);
        self.dynamic_by_class.deinit(self.alloc);
        for (self.allocated.items) |vt| self.alloc.destroy(vt);
        self.allocated.deinit(self.alloc);
        self.by_class.deinit(self.alloc);
        self.parent_of.deinit(self.alloc);
        self.by_rel_id.deinit(self.alloc);
        self.rel_owner.deinit(self.alloc);
        self.rel_list.deinit(self.alloc);
    }

    pub fn registerClass(self: *Registry, comptime T: type) Error!void {
        const vt = comptime classVTable(T);
        if (self.by_class.contains(vt.class_id)) return error.DuplicateClassId;
        if (vt.parent_class_id != 0) {
            // The parent must be registered first: hierarchy checks and
            // inherited relationship ids resolve through it.
            if (self.by_class.get(vt.parent_class_id) == null) return error.ParentNotRegistered;
        }
        try self.parent_of.put(self.alloc, vt.class_id, vt.parent_class_id);
        for (vt.rels) |rel| {
            // Inherited relationship ids are already registered by the
            // ancestor (verbatim descriptors); only NEW ids register here.
            if (self.by_rel_id.contains(rel.id)) {
                const existing = self.by_rel_id.get(rel.id).?;
                if (existing.source_class_id != rel.source_class_id or
                    existing.property_id != rel.property_id)
                {
                    return error.DuplicateRelationshipId;
                }
                continue;
            }
            // A same-id rel from an unrelated class is a collision.
            if (self.rel_owner.contains(rel.id) and
                self.rel_owner.get(rel.id).?.class_id != vt.parent_class_id)
            {
                return error.DuplicateRelationshipId;
            }
        }
        const stored = self.alloc.create(ClassVTable) catch return error.OutOfMemory;
        stored.* = vt;
        self.allocated.append(self.alloc, stored) catch {
            self.alloc.destroy(stored);
            return error.OutOfMemory;
        };
        self.by_class.put(self.alloc, vt.class_id, stored) catch return error.OutOfMemory;
        for (stored.rels) |*rel| {
            if (self.by_rel_id.contains(rel.id)) continue; // inherited: ancestor owns it
            self.by_rel_id.put(self.alloc, rel.id, rel) catch return error.OutOfMemory;
            self.rel_owner.put(self.alloc, rel.id, stored) catch return error.OutOfMemory;
            self.rel_list.append(self.alloc, rel) catch return error.OutOfMemory;
        }
    }

    pub fn classFor(self: *const Registry, class_id: u64) ?*const ClassVTable {
        return self.by_class.get(class_id);
    }

    /// Declared parent class id, or null for roots / unknown classes.
    pub fn parentClassIdOf(self: *const Registry, class_id: u64) ?u64 {
        return self.parent_of.get(class_id);
    }

    /// True when `class_id` is `ancestor_id` or one of its subclasses
    /// (spec.md "Inheritance": casting checks the registered class
    /// hierarchy). Unknown classes match nothing but themselves.
    pub fn isSubclassOf(self: *const Registry, class_id: u64, ancestor_id: u64) bool {
        if (class_id == ancestor_id) return true;
        var current = class_id;
        var hops: usize = 0;
        while (hops < 256) : (hops += 1) {
            const parent = self.parent_of.get(current) orelse return false;
            if (parent == ancestor_id) return true;
            current = parent;
        }
        return false;
    }

    /// The registered class-extent id set for `ancestor_id`: the class
    /// itself plus every registered subclass (class-extent scans — spec
    /// "Read set": enumerate class). Caller owns the returned slice.
    /// Unregistered classes appear only when another registered class
    /// names them as an ancestor.
    pub fn descendantsOf(self: *const Registry, ancestor_id: u64, alloc: std.mem.Allocator) std.mem.Allocator.Error![]u64 {
        var out: std.ArrayList(u64) = .empty;
        errdefer out.deinit(alloc);
        var it = self.by_class.iterator();
        while (it.next()) |e| {
            if (self.isSubclassOf(e.key_ptr.*, ancestor_id)) try out.append(alloc, e.key_ptr.*);
        }
        return out.toOwnedSlice(alloc);
    }

    /// Define (or redefine) a dynamic property descriptor. Applications
    /// re-declare descriptors at startup alongside registerClass; VALUES
    /// persist in object payloads across restarts.
    pub fn defineDynamicProperty(self: *Registry, desc: DynamicPropertyDesc) Error!void {
        for (self.dynamic.items) |d| {
            if (d.class_id == desc.class_id and d.property_id == desc.property_id) {
                return error.DuplicateRelationshipId; // stable ids are never redefined
            }
        }
        const stored = self.alloc.create(DynamicPropertyDesc) catch return error.OutOfMemory;
        errdefer self.alloc.destroy(stored);
        stored.* = .{
            .class_id = desc.class_id,
            .property_id = desc.property_id,
            .name = self.alloc.dupe(u8, desc.name) catch return error.OutOfMemory,
            .kind = desc.kind,
            .optional = desc.optional,
        };
        self.dynamic.append(self.alloc, stored) catch return error.OutOfMemory;
        const gop = self.dynamic_by_class.getOrPut(self.alloc, desc.class_id) catch return error.OutOfMemory;
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        gop.value_ptr.append(self.alloc, stored) catch return error.OutOfMemory;
    }

    pub fn dynamicPropertyFor(self: *const Registry, class_id: u64, property_id: u32) ?*const DynamicPropertyDesc {
        const list = self.dynamic_by_class.get(class_id) orelse return null;
        for (list.items) |d| {
            if (d.property_id == property_id) return d;
        }
        return null;
    }

    pub fn dynamicPropertiesOf(self: *const Registry, class_id: u64) []const *DynamicPropertyDesc {
        const list = self.dynamic_by_class.get(class_id) orelse return &.{};
        return list.items;
    }

    /// All registered relationship descriptors (certifier scans).
    pub fn relationships(self: *const Registry) []const *const RelationshipDesc {
        return self.rel_list.items;
    }

    /// All auto-increment properties reachable from a registered class
    /// (own + inherited; empty for unknown classes).
    pub fn autoPropsOf(self: *const Registry, class_id: u64) []const AutoPropDesc {
        const vt = self.by_class.get(class_id) orelse return &.{};
        return vt.auto_props;
    }

    pub fn relationship(self: *const Registry, rel_id: u32) ?*const RelationshipDesc {
        return self.by_rel_id.get(rel_id);
    }
};

/// Comptime relationship id of `T.field_sel` (used for typed inverse
/// reads). Resolves through the merged descriptors (own + inherited),
/// so explicit and auto_ids-derived ids share one path: a relationship
/// declared by an ancestor resolves through its declaration with the
/// same id.
pub fn relIdOf(comptime T: type, comptime field_sel: anytype) u32 {
    const field_name = comptime schema.fieldName(field_sel);
    for (comptime mergedRelDescs(T)) |rel| {
        if (std.mem.eql(u8, rel.name, field_name)) return rel.id;
    }
    @compileError(@typeName(T) ++ " has no relationship \"" ++ field_name ++ "\"");
}

/// Build the runtime vtable for a class with relationship declarations.
///
/// Declaration format inside `pub const zom`:
///   .relationships = .{
///       .customer = .{ .id = 10, .cardinality = .one_to_many,
///                      .on_delete = .nullify },
///   },
/// The target class is the referenced type of the field; `on_delete =
/// .cascade` marks ownership. With `zom.auto_ids = true` an omitted
/// `.id` is derived as `auto_id.hash32(@typeName(T) ++ "." ++ field)`
/// (relationship ids are global — the source class scopes the name);
/// explicit ids always win.
/// Relationship descriptors DECLARED by `T` itself (no inherited rels).
pub fn ownRelDescs(comptime T: type) []const RelationshipDesc {
    comptime {
        // App class graphs (Erewhon: 12+ classes, 24 relationships, with
        // inheritance chains) push these per-field prop scans past the
        // default 1000-branch quota; see zom_issues.md #9.
        @setEvalBranchQuota(1_000_000);
        const def = schema.classDefOf(T);
        const j = T.zom;
        const has_rels = @hasField(@TypeOf(j), "relationships");

        const rels_info: []const RelationshipDesc = if (has_rels) build: {
            const rels = j.relationships;
            const R = @TypeOf(rels);
            const rfields = @typeInfo(R).@"struct".field_names;
            var out: [rfields.len]RelationshipDesc = undefined;
            for (rfields, 0..) |rname, i| {
                const rel = @field(rels, rname);
                const RT = @TypeOf(rel);
                const rel_id: u32 = if (@hasField(RT, "id"))
                    @as(u32, @intCast(rel.id))
                else if (schema.autoIds(T)) derived: {
                    const id = auto_id.hash32(@typeName(T) ++ "." ++ rname);
                    if (id == 0) {
                        @compileError("auto_ids derived relationship id of " ++ @typeName(T) ++ "." ++ rname ++
                            " is 0 (reserved); declare an explicit .id");
                    }
                    break :derived id;
                } else {
                    @compileError("relationship " ++ @typeName(T) ++ "." ++ rname ++
                        " must declare .id (or enable zom.auto_ids)");
                };
                if (!@hasField(RT, "on_delete")) {
                    @compileError("relationship " ++ @typeName(T) ++ "." ++ rname ++ " must declare .on_delete (.restrict/.nullify/.cascade)");
                }
                const FT = @FieldType(T, rname);
                const target = refTargetOf(FT) orelse
                    @compileError("relationship field " ++ @typeName(T) ++ "." ++ rname ++ " must be Ref(...) or ?Ref(...)");
                const policy: Policy = switch (rel.on_delete) {
                    .restrict => .restrict,
                    .nullify => .nullify,
                    .cascade => .cascade,
                    else => @compileError("relationship " ++ @typeName(T) ++ "." ++ rname ++ ": on_delete must be .restrict, .nullify, or .cascade"),
                };
                if (policy == .nullify and @typeInfo(FT) != .optional) {
                    @compileError("relationship " ++ @typeName(T) ++ "." ++ rname ++ " with on_delete = .nullify must use an optional ?Ref(...) field");
                }
                const cardinality: Cardinality = if (@hasField(RT, "cardinality") and rel.cardinality == .one_to_one)
                    .one_to_one
                else
                    .one_to_many;
                // Find the property id of this field (declared, or
                // derived under auto_ids; 0 is a legal value, so found is
                // tracked separately).
                var pid: u32 = 0;
                var pid_found = false;
                for (def.props) |p| {
                    if (std.mem.eql(u8, p.name, rname)) {
                        pid = p.id;
                        pid_found = true;
                    }
                }
                if (!pid_found) {
                    @compileError("relationship field " ++ @typeName(T) ++ "." ++ rname ++ " must appear in zom.property_ids");
                }
                var mk_pids: []const u32 = &.{};
                var mk_fields: []const []const u8 = &.{};
                var mk_unique = false;
                if (@hasField(RT, "member_key")) {
                    const mk = rel.member_key;
                    const MK = @TypeOf(mk);
                    // `.field` is single-field sugar; `.fields` is the
                    // ordered compound list (S4.2). Exactly one applies.
                    const names: []const []const u8 = blk: {
                        if (@hasField(MK, "fields")) {
                            if (@hasField(MK, "field")) {
                                @compileError("member_key of " ++ @typeName(T) ++ "." ++ rname ++ " declares both .field and .fields; pick one");
                            }
                            var ns: []const []const u8 = &.{};
                            for (mk.fields) |f| {
                                ns = ns ++ &[_][]const u8{schema.fieldName(f)};
                            }
                            if (ns.len == 0) {
                                @compileError("member_key .fields of " ++ @typeName(T) ++ "." ++ rname ++ " is empty");
                            }
                            break :blk ns;
                        }
                        if (!@hasField(MK, "field")) {
                            @compileError("member_key of " ++ @typeName(T) ++ "." ++ rname ++ " must declare .field or .fields");
                        }
                        break :blk &[_][]const u8{schema.fieldName(mk.field)};
                    };
                    // Key properties live on the MEMBER (source) class;
                    // ref-typed keys encode the member serial (S4.2).
                    var pids: []const u32 = &.{};
                    for (names) |kname| {
                        var found = false;
                        for (def.props) |tp| {
                            if (std.mem.eql(u8, tp.name, kname)) {
                                pids = pids ++ &[_]u32{tp.id};
                                found = true;
                            }
                        }
                        if (!found) {
                            @compileError("member_key field \"" ++ kname ++ "\" is not a declared property of " ++ @typeName(T));
                        }
                        const KT = @FieldType(T, kname);
                        const key_ok = (KT == i64 or KT == u64 or KT == []const u8 or
                            (ids.isRefType(KT) and @typeInfo(KT) != .optional));
                        if (!key_ok) {
                            @compileError("member_key field " ++ @typeName(T) ++ "." ++ kname ++ " must be i64, u64, []const u8, or a non-optional Ref");
                        }
                    }
                    mk_pids = pids;
                    mk_fields = names;
                    mk_unique = @hasField(MK, "unique") and mk.unique;
                }
                var cond: ?Condition = null;
                if (@hasField(RT, "condition")) {
                    const cd = rel.condition;
                    const CD = @TypeOf(cd);
                    if (!@hasField(CD, "field") or !@hasField(CD, "equals")) {
                        @compileError("condition of " ++ @typeName(T) ++ "." ++ rname ++ " must declare .field and .equals");
                    }
                    const cname = schema.fieldName(cd.field);
                    var cpid: u32 = 0;
                    var cpid_found = false;
                    var ckind: u8 = 0; // 1=bool 2=i64 3=u64 4=text
                    for (def.props) |tp| {
                        if (std.mem.eql(u8, tp.name, cname)) {
                            cpid = tp.id;
                            cpid_found = true;
                        }
                    }
                    const CT = @FieldType(T, cname);
                    if (CT == bool) {
                        ckind = 1;
                    } else if (CT == i64 or CT == i32 or CT == i16 or CT == i8) {
                        ckind = 2;
                    } else if (CT == u64 or CT == u32 or CT == u16 or CT == u8) {
                        ckind = 3;
                    } else if (CT == []const u8) {
                        ckind = 4;
                    } else {
                        @compileError("condition field " ++ @typeName(T) ++ "." ++ cname ++ " must be bool, integer, or string");
                    }
                    if (!cpid_found) {
                        @compileError("condition field \"" ++ cname ++ "\" is not a declared property of " ++ @typeName(T));
                    }
                    cond = .{ .property_id = cpid, .expected_key = conditionKey(CT, cd.equals) };
                }
                out[i] = .{
                    .id = rel_id,
                    .name = rname,
                    .property_id = pid,
                    .source_class_id = def.class_id,
                    .target_class_id = schema.classDefOf(target).class_id,
                    .cardinality = cardinality,
                    .policy = policy,
                    .member_key_property_ids = mk_pids,
                    .member_key_fields = mk_fields,
                    .member_key_unique = mk_unique,
                    .condition = cond,
                };
            }
            const frozen = out;
            break :build &frozen;
        } else &.{};
        return rels_info;
    }
}

/// All relationship descriptors reachable from `T`: inherited from the
/// parent chain (verbatim — the declaring ancestor owns the id) plus
/// own. A subclass redeclaring an inherited relationship name or id is
/// a compile error (inherited relationships are implicit).
pub fn mergedRelDescs(comptime T: type) []const RelationshipDesc {
    comptime {
        @setEvalBranchQuota(1_000_000);
        const own = ownRelDescs(T);
        const parent_opt = schema.parentTypeOf(T);
        if (parent_opt == null) return own;
        const inherited = mergedRelDescs(parent_opt.?);
        for (own) |orel| {
            for (inherited) |irel| {
                if (std.mem.eql(u8, orel.name, irel.name)) {
                    @compileError("relationship \"" ++ orel.name ++ "\" of " ++ @typeName(T) ++
                        " is inherited from " ++ @typeName(parent_opt.?) ++
                        "; inherited relationships are implicit — remove the redeclaration");
                }
                if (orel.id == irel.id) {
                    @compileError("relationship id " ++ std.fmt.comptimePrint("{d}", .{orel.id}) ++
                        " of " ++ @typeName(T) ++ " collides with inherited relationship \"" ++
                        irel.name ++ "\"");
                }
            }
        }
        var all: [inherited.len + own.len]RelationshipDesc = undefined;
        @memcpy(all[0..inherited.len], inherited);
        @memcpy(all[inherited.len..], own);
        const frozen = all;
        return &frozen;
    }
}

/// Auto-increment descriptors DECLARED by `T` itself (no inherited).
/// Declaration format inside `pub const zom`:
///   .auto_increment = .{
///       .lot_no = .{ .per = .house },  // per-owner scope
///       .order_no = .{},              // per-(class, prop) global
///   },
/// Fields must be declared i64/u64 properties; `.per` must name a
/// Ref(...) / ?Ref(...) property of T.
pub fn ownAutoProps(comptime T: type) []const AutoPropDesc {
    comptime {
        // Same quota rationale as ownRelDescs (zom_issues.md #9).
        @setEvalBranchQuota(1_000_000);
        const def = schema.classDefOf(T);
        const j = T.zom;
        const JT = @TypeOf(j);
        if (!@hasField(JT, "auto_increment")) return &.{};
        const ai = j.auto_increment;
        if (@typeInfo(@TypeOf(ai)) != .@"struct") {
            @compileError("zom.auto_increment of " ++ @typeName(T) ++ " must be an anonymous struct literal");
        }
        const afields = @typeInfo(@TypeOf(ai)).@"struct".field_names;
        var out: [afields.len]AutoPropDesc = undefined;
        for (afields, 0..) |fname, i| {
            const spec = @field(ai, fname);
            var pid: u32 = 0;
            var found = false;
            for (def.props) |p| {
                if (std.mem.eql(u8, p.name, fname)) {
                    pid = p.id;
                    found = true;
                }
            }
            if (!found) {
                @compileError("auto_increment field \"" ++ fname ++ "\" is not a declared property of " ++ @typeName(T));
            }
            const FT = @FieldType(T, fname);
            if (FT != i64 and FT != u64) {
                @compileError("auto_increment field " ++ @typeName(T) ++ "." ++ fname ++ " must be i64 or u64");
            }
            var scope_pid: u32 = 0;
            var scope_field: ?[]const u8 = null;
            if (@hasField(@TypeOf(spec), "per")) {
                const per_name = schema.fieldName(spec.per);
                var sfound = false;
                for (def.props) |p| {
                    if (std.mem.eql(u8, p.name, per_name)) {
                        scope_pid = p.id;
                        sfound = true;
                    }
                }
                if (!sfound) {
                    @compileError("auto_increment .per field \"" ++ per_name ++
                        "\" is not a declared property of " ++ @typeName(T));
                }
                const ST = @FieldType(T, per_name);
                const scope_ok = ids.isRefType(ST) or
                    (@typeInfo(ST) == .optional and ids.isRefType(@typeInfo(ST).optional.child));
                if (!scope_ok) {
                    @compileError("auto_increment .per field " ++ @typeName(T) ++ "." ++ per_name ++
                        " must be Ref(...) or ?Ref(...)");
                }
                scope_field = per_name;
            }
            out[i] = .{
                .class_id = def.class_id,
                .property_id = pid,
                .field = fname,
                .scope_property_id = scope_pid,
                .scope_field = scope_field,
                .signed = FT == i64,
            };
        }
        const frozen = out;
        return &frozen;
    }
}

/// All auto-increment descriptors reachable from `T`: inherited from
/// the parent chain (the declaring ancestor owns the counter identity)
/// plus own. A subclass redeclaring an inherited auto property is a
/// compile error (inherited auto properties are implicit, like
/// relationships).
pub fn mergedAutoProps(comptime T: type) []const AutoPropDesc {
    comptime {
        // Same quota rationale as mergedRelDescs (zom_issues.md #9).
        @setEvalBranchQuota(1_000_000);
        const own = ownAutoProps(T);
        const parent_opt = schema.parentTypeOf(T);
        if (parent_opt == null) return own;
        const inherited = mergedAutoProps(parent_opt.?);
        for (own) |oa| {
            for (inherited) |ia| {
                if (std.mem.eql(u8, oa.field, ia.field)) {
                    @compileError("auto_increment property \"" ++ oa.field ++ "\" of " ++ @typeName(T) ++
                        " is inherited from " ++ @typeName(parent_opt.?) ++
                        "; inherited auto properties are implicit — remove the redeclaration");
                }
            }
        }
        var all: [inherited.len + own.len]AutoPropDesc = undefined;
        @memcpy(all[0..inherited.len], inherited);
        @memcpy(all[inherited.len..], own);
        const frozen = all;
        return &frozen;
    }
}

pub fn classVTable(comptime T: type) ClassVTable {
    comptime {
        const def = schema.classDefOf(T);
        return .{
            .class_id = def.class_id,
            .layout_version = def.layout_version,
            .parent_class_id = def.parent_class_id,
            .rels = mergedRelDescs(T),
            .auto_props = mergedAutoProps(T),
            .edges_of = edgesOfFn(T),
            .null_edge = nullEdgeFn(T),
            .key_of = keyOfFn(T),
            .collection_props = collectionPropsOf(T),
        };
    }
}

/// Comptime-derived collection-prop descriptors: one per field whose
/// declared type is a collection handle (SetRef/SeqRef/DictRef, optional
/// or not). Inherited fields included via classDefOf's merged props.
fn collectionPropsOf(comptime T: type) []const CollectionPropDesc {
    const def = comptime schema.classDefOf(T);
    comptime {
        var out: [def.props.len]CollectionPropDesc = undefined;
        var n: usize = 0;
        for (def.props) |p| {
            var FT = @FieldType(T, p.name);
            if (@typeInfo(FT) == .optional) FT = @typeInfo(FT).optional.child;
            if (!ids.isCollectionRefType(FT)) continue;
            const elem_def = schema.classDefOf(FT.zom_element);
            out[n] = .{
                .property_id = p.id,
                .element_class_id = elem_def.class_id,
                .key_kind = switch (FT.zom_collection) {
                    .set => coll.KeyKind.set,
                    .sequence => coll.KeyKind.sequence,
                    .dict => coll.KeyTypeFor(FT.zom_key),
                    else => @compileError("unknown zom_collection marker on " ++ @typeName(FT)),
                },
            };
            n += 1;
        }
        const final = out[0..n].*;
        return &final;
    }
}

fn refTargetOf(comptime FT: type) ?type {
    if (comptime ids.isRefType(FT)) return FT.zom_ref_target;
    if (@typeInfo(FT) == .optional) {
        const child = @typeInfo(FT).optional.child;
        if (comptime ids.isRefType(child)) return child.zom_ref_target;
    }
    return null;
}

fn edgesOfFn(comptime T: type) *const fn ([]const u8, std.mem.Allocator) Error![]const Edge {
    return struct {
        fn edgesOf(payload: []const u8, alloc: std.mem.Allocator) Error![]const Edge {
            // Merged set: inherited relationships (same ids as the
            // declaring ancestor) plus own — subclass payloads emit
            // inherited edges too.
            const rels = comptime mergedRelDescs(T);
            const value = try codec.decode(T, payload, alloc);
            var out: std.ArrayList(Edge) = .empty;
            inline for (rels) |rel| {
                const field_ref = @field(value, rel.name);
                const FT = @FieldType(T, rel.name);
                const maybe: ?ids.Oid = if (@typeInfo(FT) == .optional)
                    (if (field_ref) |r| r.oid else null)
                else
                    field_ref.oid;
                if (maybe) |oid| {
                    out.append(alloc, .{
                        .property_id = rel.property_id,
                        .relationship_id = rel.id,
                        .to_serial = oid.serial,
                    }) catch return error.OutOfMemory;
                }
            }
            return out.items;
        }
    }.edgesOf;
}

/// Canonical condition bytes for a comptime equality value (must match
/// the runtime key_of encoding: 1 byte bool, big-endian ints, raw text).
fn conditionKey(comptime FT: type, comptime equals: anytype) []const u8 {
    if (FT == bool) {
        return &[_]u8{@intFromBool(equals)};
    }
    if (FT == []const u8) {
        const s: []const u8 = equals;
        return s;
    }
    // Integer: big-endian 8 bytes, sign-flipped exactly like the runtime
    // dict-key encoding (encodeKey flips the top bit for ALL signed values).
    const v: i64 = @intCast(equals);
    const bits: u64 = @as(u64, @bitCast(v)) ^ (@as(u64, 1) << 63);
    const frozen: [8]u8 = @bitCast(bits);
    var out: [8]u8 = undefined;
    for (0..8) |i| out[i] = frozen[8 - 1 - i];
    const final = out;
    return &final;
}

const collections_mod = @import("../collection/collections.zig");

/// Canonical key bytes for the listed property ids, in order (S4.2:
/// one id = classic single key, several = compound). Components:
/// i64/u64 8-byte big-endian (u64 order), Ref fields the serial as u64,
/// []const u8 a u32-LE length frame + bytes. Reversible, deterministic
/// component-wise total order, exact-blob uniqueness.
fn keyOfFn(comptime T: type) *const fn ([]const u8, []const u32, std.mem.Allocator) Error!?[]const u8 {
    return struct {
        fn keyOf(payload: []const u8, property_ids: []const u32, alloc: std.mem.Allocator) Error!?[]const u8 {
            const def = comptime schema.classDefOf(T);
            const value = try codec.decode(T, payload, alloc);
            var out: std.ArrayListUnmanaged(u8) = .empty;
            var matched: usize = 0;
            // Outer loop over property_ids (runtime order): components
            // concatenate in DECLARATION order (encodeMemberKey agrees);
            // the inner loop is comptime so each branch is typed.
            for (property_ids) |want| {
                inline for (def.props) |p| {
                    if (p.id == want) {
                        matched += 1;
                        const FT = @FieldType(T, p.name);
                        const raw = @field(value, p.name);
                        if (FT == i64) {
                            var buf: [8]u8 = undefined;
                            const enc = collections_mod.encodeKey(i64, raw, &buf);
                            try out.appendSlice(alloc, enc);
                        } else if (FT == u64) {
                            var buf: [8]u8 = undefined;
                            const enc = collections_mod.encodeKey(u64, raw, &buf);
                            try out.appendSlice(alloc, enc);
                        } else if (comptime ids.isRefType(FT)) {
                            var buf: [8]u8 = undefined;
                            const enc = collections_mod.encodeKey(u64, raw.oid.serial, &buf);
                            try out.appendSlice(alloc, enc);
                        } else if (FT == []const u8) {
                            if (raw.len > collections_mod.max_key_len) return error.CorruptionDetected;
                            if (property_ids.len == 1) {
                                // Single-field string keys keep the historical
                                // RAW byte encoding (existing index rows and
                                // mkGet's encodeKey agree on it); framing
                                // applies only inside compound keys.
                                try out.appendSlice(alloc, raw);
                            } else {
                                var lb: [4]u8 = undefined;
                                std.mem.writeInt(u32, &lb, @intCast(raw.len), .little);
                                try out.appendSlice(alloc, &lb);
                                try out.appendSlice(alloc, raw);
                            }
                        } else if (FT == bool) {
                            // Conditions (not member keys) still route through
                            // key_of with a single id; keep the 1-byte form.
                            try out.append(alloc, @intFromBool(raw));
                        }
                    }
                }
            }
            if (matched != property_ids.len) return null; // a key property absent from this payload
            return out.toOwnedSlice(alloc) catch return error.OutOfMemory;
        }
    }.keyOf;
}

fn nullEdgeFn(comptime T: type) *const fn ([]const u8, u32, std.mem.Allocator) Error!?[]const u8 {
    return struct {
        fn nullEdge(payload: []const u8, property_id: u32, alloc: std.mem.Allocator) Error!?[]const u8 {
            const def = comptime schema.classDefOf(T);
            var value = try codec.decode(T, payload, alloc);
            inline for (def.props) |p| {
                if (p.id == property_id) {
                    const FT = @FieldType(T, p.name);
                    if (@typeInfo(FT) != .optional) return error.InvalidRelationshipDeclaration;
                    if (@field(value, p.name) == null) return null;
                    @field(value, p.name) = null;
                    var buf: std.ArrayList(u8) = .empty;
                    codec.encode(T, alloc, &value, &buf) catch return error.OutOfMemory;
                    return buf.items;
                }
            }
            return error.InvalidRelationshipDeclaration;
        }
    }.nullEdge;
}
