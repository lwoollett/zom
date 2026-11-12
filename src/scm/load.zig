//! Runtime schema loader (runtime-facsimile plan Stage 1): maps a
//! parsed JADE `.scm` (src/scm ir.Schema) onto a set of
//! `DynamicClassDesc` declarations ready for
//! `Database.registerDynamicClass`. The mapping decisions MIRROR the
//! converter's emitter (tools/convert/emit.zig) — same role analysis
//! (map.zig), same dictionary rules (controller-owned keyed dicts →
//! synthetic Root with restrict+member-key; explicitEmbeddedInverse
//! parent refs → cascade; owner-first compound keys / F3 domain-owned
//! single keys → member keys), same auto-increment detection
//! (`lastInstance.id + 1` markers in create bodies) — but expressed as
//! runtime descriptors instead of emitted structs.
//!
//! Divergences from the emitter (recorded in `decisions`):
//!   - owned collections (Array/DynaDictionary refs → SeqRef fields)
//!     are deferred: the ref is skipped, not registered;
//!   - PEER references (explicitInverse to domain classes, no
//!     relationship in the emitted apps) register as descriptor-backed
//!     dynamic reference properties — relationship_id-0 edges that
//!     commit validates, slightly STRICTER than the typed surface.

const std = @import("std");
const ir = @import("scm").ir;
const map = @import("scm").map;
const registry = @import("../model/registry.zig");
const auto_id = @import("../model/auto_id.zig");

pub const LoadResult = struct {
    /// Dynamic class declarations in REGISTRATION ORDER (parents
    /// before children; the synthetic Root first when present).
    classes: []registry.DynamicClassDesc,
    /// The controller class name (its singleton became the Root;
    /// `<controller>.firstInstance` resolves to the Root instance).
    controller: []const u8 = "",
    /// Corpus-pinned mapping decisions (same shape as the converter's
    /// decision log — reportable, diffable).
    decisions: map.Decisions,
};

fn classIdOf(alloc: std.mem.Allocator, name: []const u8) !u64 {
    return auto_id.hash32(try std.fmt.allocPrint(alloc, "jade.{s}", .{name}));
}

/// Host-injected classes (JizzSession): property/class ids hashed
/// with the SAME scheme as loader-derived ones.
pub fn hostPropId(alloc: std.mem.Allocator, class_name: []const u8, field: []const u8) !u32 {
    return propIdOf(alloc, class_name, field);
}

pub fn hostClassId(alloc: std.mem.Allocator, class_name: []const u8) !u64 {
    return classIdOf(alloc, class_name);
}

fn propIdOf(alloc: std.mem.Allocator, class_name: []const u8, field: []const u8) !u32 {
    return auto_id.hash32(try std.fmt.allocPrint(alloc, "jade.{s}.{s}", .{ class_name, field }));
}

fn jadeTypeToKind(t: ir.JadeType) ?registry.DynamicValueKind {
    return switch (t) {
        .string, .string_sized, .string_utf8, .string_utf8_sized, .binary, .binary_sized => .text,
        .integer, .integer64 => .int_signed,
        .boolean => .boolean,
        // Character flows as a 1-char string end to end (jtok reads
        // 'x' literals as strings; char constants dupe to text).
        .character => .text,
        .timestamp => .timestamp,
        .date => .date,
        .time => .time,
        .decimal_scaled => .decimal,
        // Decimal[precision] (TAF process ids) — same fixed-point
        // kind, scale 0.
        .decimal => .decimal,
        else => null,
    };
}

fn keyEligible(t: ir.JadeType) bool {
    return t == .integer or t == .integer64 or t == .string or t == .string_utf8 or
        t == .string_sized or t == .string_utf8_sized;
}

/// Find an attr by name on the class or its ancestor chain; returns
/// the attr AND the declaring class name (property ids hash under the
/// DECLARING class, matching inherited-property id semantics).
const DeepAttr = struct { attr: *const ir.Attr, decl_class: []const u8 };

fn keyAttrDeep(a: *const map.Analysis, c: *const ir.Class, name: []const u8) ?DeepAttr {
    var cur: ?*const ir.Class = c;
    var hops: usize = 0;
    while (cur) |cc| : (hops += 1) {
        if (hops > 128) break;
        for (cc.attrs) |*at| {
            if (std.mem.eql(u8, at.name, name)) return .{ .attr = at, .decl_class = cc.name };
        }
        if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
        cur = a.classByName(cc.parent);
    }
    return null;
}

/// A compound-key component may be an ATTR or a REF (S4.2: ref-typed
/// keys encode the member serial). Returns the declaring class for
/// the property-id hash.
const DeepField = struct { decl_class: []const u8 };

fn keyFieldDeep(a: *const map.Analysis, c: *const ir.Class, name: []const u8) ?DeepField {
    var cur: ?*const ir.Class = c;
    var hops: usize = 0;
    while (cur) |cc| : (hops += 1) {
        if (hops > 128) break;
        for (cc.attrs) |*at| {
            if (std.mem.eql(u8, at.name, name)) return .{ .decl_class = cc.name };
        }
        for (cc.refs) |*rf| {
            if (std.mem.eql(u8, rf.name, name)) return .{ .decl_class = cc.name };
        }
        if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
        cur = a.classByName(cc.parent);
    }
    return null;
}

pub const Options = struct {
    /// Serve mode (Stage 3): ALSO register the web layer — route
    /// classes, view controllers, and the controller itself — so the
    /// interpreter can execute route/render methods. Dict-typed refs
    /// on those classes become collection properties (transient
    /// dictionary shapes); refs to dropped targets are skipped.
    include_web: bool = false,
};

pub fn load(alloc: std.mem.Allocator, s: *const ir.Schema) !LoadResult {
    return loadOptions(alloc, s, .{});
}

pub fn loadOptions(alloc: std.mem.Allocator, s: *const ir.Schema, opts: Options) !LoadResult {
    var a = try map.analyze(alloc, s);

    // Controller-owned attr-keyed dictionaries (emit's
    // controllerAttrKeyedDicts, verbatim rules): keyed root
    // relationships. Blessed-scalar keys get a note, not a member key.
    var controller_dicts: std.ArrayListUnmanaged(map.DictView) = .empty;
    for (a.dicts) |d| {
        if (!d.controller_owned or d.dyna or d.keys.len != 1) continue;
        const elem = a.classByName(d.elem) orelse continue;
        const ka = keyAttrDeep(&a, elem, d.keys[0]) orelse continue;
        if (!keyEligible(ka.attr.jade_type)) {
            try a.decisions.add(alloc, d.class.name, "noted", try std.fmt.allocPrint(alloc, "key field {s} not member-key eligible at runtime — unkeyed root relationship", .{ka.attr.name}));
            continue;
        }
        try controller_dicts.append(alloc, .{ .class = d.class, .elem = d.elem, .keys = d.keys, .where_pred = d.where_pred });
    }

    // The set of registered classes: the SHARED domain-class selection
    // (map.domainClasses — same filter the emitter uses) + synthetic
    // Root. The EMITTER inlines the controller into the Root; the
    // RUNTIME also registers the controller class itself (Erewhon's
    // Country is a dict ELEMENT — instances must exist) — its dicts
    // still fold to the Root alongside.
    var order_list: std.ArrayListUnmanaged(*const ir.Class) = .empty;
    {
        const order0 = try map.domainClassesSel(alloc, &a, true);
        try order_list.appendSlice(alloc, order0);
        if (a.controller.len > 0 and a.root_struct) {
            var present = false;
            for (order_list.items) |c| {
                if (std.mem.eql(u8, c.name, a.controller)) present = true;
            }
            if (!present) {
                if (a.classByName(a.controller)) |cc| {
                    try order_list.append(alloc, cc);
                    try a.decisions.add(alloc, cc.name, "controller also registered", "emit inlines it into the Root; the runtime keeps real instances (dict elements)");
                }
            }
        }
    }
    const order = order_list.items;
    // Topological order: parents before children (registerDynamicClass
    // requires the parent first). Fixed-point passes; cycles cannot
    // exist in the scm (JADE rejects them) — cap at classes.len passes.
    var sorted: std.ArrayListUnmanaged(*const ir.Class) = .empty;
    var deferred: std.ArrayListUnmanaged(*const ir.Class) = .empty;
    try deferred.appendSlice(alloc, order);
    var pass: usize = 0;
    while (deferred.items.len > 0) : (pass += 1) {
        if (pass > s.classes.len) return error.ParentCycle;
        var remaining: std.ArrayListUnmanaged(*const ir.Class) = .empty;
        for (deferred.items) |c| {
            var parent_ready = true;
            if (c.parent.len > 0 and !std.mem.eql(u8, c.parent, "?")) {
                // Only parents that are IN the registered set gate
                // ordering; filtered-out bases (empty/controller) do not.
                if (containsClass(order, c.parent)) {
                    parent_ready = containsClass(sorted.items, c.parent);
                }
            }
            if (parent_ready) {
                try sorted.append(alloc, c);
            } else {
                try remaining.append(alloc, c);
            }
        }
        deferred.deinit(alloc);
        deferred = remaining;
    }

    // Serve mode: the web layer (routes, view controllers) joins the
    // registered set; the controller singleton's dictionaries become
    // COLLECTIONS ON THE SYNTHETIC ROOT (ModelController.firstInstance
    // subsumed into it — its methods dispatch through host.controller).
    var web_classes: std.ArrayListUnmanaged(*const ir.Class) = .empty;
    var controller_desc_override: ?registry.DynamicClassDesc = null;
    if (opts.include_web) {
        for (s.classes) |*c| {
            const role = a.roleOf(c);
            if (a.controller.len > 0 and std.mem.eql(u8, c.name, a.controller)) {
                // The controller folds into the Root descriptor (ids
                // hash under "Root"). UNIQUE attr-keyed dict refs
                // (userByUsername, contentByID) are member-key dicts
                // maintained by the elems' root rels — NOT sequences —
                // so they are excluded from collection properties and
                // the interpreter resolves them as keyed dictionaries.
                controller_desc_override = try webClassDesc(alloc, &a, c, s, "Root", true);
                continue;
            }
            // The TAF object family (Erewhon): every *TA/*TI class
            // registers — props arrive via the ancestor walks even
            // when the class itself declares nothing.
            const is_ta = std.mem.endsWith(u8, c.name, "TA") or
                std.mem.eql(u8, c.name, "TransactionImplementor") or std.mem.endsWith(u8, c.name, "TI");
            // JadeRestService descendants: the REST surface — verb-
            // prefix methods (get*/post*/…) served by the HTTP host.
            var is_rest = false;
            // JADE Array roots (ObjectArray…): fieldless but creatable
            // runtime types — `create x transient` targets whose
            // membership the interpreter tracks (the DTO-array
            // surface).
            var is_array = false;
            // Fieldless subclass of a propertied registered family
            // (DTORetailItem under DTOItem): creatable create-transient
            // targets that inherit props.
            var has_attr_ancestor = false;
            {
                var rc: ?*const ir.Class = c;
                var rhops: usize = 0;
                while (rc != null and rhops < 128) : (rhops += 1) {
                    if (rhops > 0 and (rc.?.attrs.len > 0 or rc.?.refs.len > 0)) has_attr_ancestor = true;
                    if (std.mem.eql(u8, rc.?.name, "JadeRestService")) {
                        is_rest = true;
                        break;
                    }
                    if (std.mem.eql(u8, rc.?.name, "ObjectArray") or
                        std.mem.eql(u8, rc.?.name, "Array") or
                        std.mem.endsWith(u8, rc.?.name, "ObjArray"))
                    {
                        is_array = true;
                    }
                    if (rc.?.parent.len == 0 or std.mem.eql(u8, rc.?.parent, "?")) break;
                    rc = a.classByName(rc.?.parent);
                }
            }
            const is_web = is_ta or is_rest or is_array or has_attr_ancestor or role == .route or role == .web or
                (role == .controller and !std.mem.eql(u8, c.name, a.controller)) or
                (role == .transient and c.attrs.len > 0);
            if (!is_web) continue;
            // Route classes instantiate even when empty (methods
            // only); skip only empty non-route chrome.
            if (c.attrs.len == 0 and c.refs.len == 0 and role != .route and !is_ta and !is_rest and !is_array and !has_attr_ancestor) continue;
            try web_classes.append(alloc, c);
            try a.decisions.add(alloc, c.name, "registered (web)", "serve mode: route/view class registered for interpreter dispatch");
        }
    }

    var classes: std.ArrayListUnmanaged(registry.DynamicClassDesc) = .empty;
    const root_struct = a.root_struct and controller_dicts.items.len > 0;
    if (root_struct) {
        if (controller_desc_override) |d| {
            try classes.append(alloc, d);
            try a.decisions.add(alloc, "(root)", "registered", "synthetic Root carries the controller's dictionaries as collections (serve mode)");
        } else {
            try classes.append(alloc, .{
                .class_id = try classIdOf(alloc, "Root"),
                .name = "Root",
            });
            try a.decisions.add(alloc, "(root)", "registered", "synthetic Root for controller-owned keyed dictionaries");
        }
    }
    for (sorted.items) |c| {
        try classes.append(alloc, try classDesc(alloc, &a, c, s, order, controller_dicts.items, root_struct));
    }
    for (web_classes.items) |c| {
        // A web-layer class may already be registered from the domain
        // selection (multi-schema merges can list one class under two
        // roles) — one descriptor per class id.
        var already = false;
        for (classes.items) |d| {
            if (std.mem.eql(u8, d.name, c.name)) already = true;
        }
        if (already) continue;
        try classes.append(alloc, try webClassDesc(alloc, &a, c, s, c.name, false));
    }
    return .{
        .classes = try classes.toOwnedSlice(alloc),
        .controller = a.controller,
        .decisions = a.decisions,
    };
}

fn containsClass(list: []const *const ir.Class, name: []const u8) bool {
    for (list) |c| {
        if (std.mem.eql(u8, c.name, name)) return true;
    }
    return false;
}

fn classDesc(
    alloc: std.mem.Allocator,
    a: *map.Analysis,
    c: *const ir.Class,
    s: *const ir.Schema,
    domain: []const *const ir.Class,
    controller_dicts: []const map.DictView,
    root_struct: bool,
) !registry.DynamicClassDesc {
    var props: std.ArrayListUnmanaged(registry.DynamicPropertyDesc) = .empty;
    var rels: std.ArrayListUnmanaged(registry.RelationshipDesc) = .empty;
    var autos: std.ArrayListUnmanaged(registry.AutoPropDesc) = .empty;
    var colls: std.ArrayListUnmanaged(registry.CollectionPropDesc) = .empty;

    const cid = try classIdOf(alloc, c.name);

    // Scalar attrs (own only — inherited properties arrive via the
    // parent chain at registration).
    for (c.attrs) |at| {
        if (jadeTypeToKind(at.jade_type)) |kind| {
            try props.append(alloc, .{
                .class_id = cid,
                .property_id = try propIdOf(alloc, c.name, at.name),
                .name = at.name,
                .kind = kind,
            });
        } else {
            try a.decisions.add(alloc, c.name, "skipped attr", try std.fmt.allocPrint(alloc, "{s}: {s} has no runtime property kind", .{ at.name, at.type_name }));
        }
    }

    // ANCESTOR attrs (the registry does NOT merge inherited dynamic
    // props into subclass lists): re-register the whole chain under
    // this class. Property ids hash under the DECLARING ancestor —
    // the same scheme the keyed-dict relationships use
    // (keyAttrDeep/mkPids) — so this is idempotent with any
    // parent-chain resolution and member keys on inherited fields
    // (photoByGuid ← TAFPersistent.guid) derive. Nearest declaration
    // wins (shadowing).
    {
        var seen: std.ArrayListUnmanaged([]const u8) = .empty;
        for (c.attrs) |at| try seen.append(alloc, at.name);
        var cur_name = c.parent;
        var hops: usize = 0;
        while (cur_name.len > 0 and !std.mem.eql(u8, cur_name, "?") and hops < 128) : (hops += 1) {
            const anc = a.classByName(cur_name) orelse break;
            for (anc.attrs) |*at| {
                var shadowed = false;
                for (seen.items) |sn| {
                    if (std.mem.eql(u8, sn, at.name)) shadowed = true;
                }
                if (shadowed) continue;
                try seen.append(alloc, at.name);
                if (jadeTypeToKind(at.jade_type)) |kind| {
                    try props.append(alloc, .{
                        .class_id = cid,
                        .property_id = try propIdOf(alloc, anc.name, at.name),
                        .name = at.name,
                        .kind = kind,
                    });
                    try a.decisions.add(alloc, c.name, "inherited attr", try std.fmt.allocPrint(alloc, "{s} ← {s} (unregistered base)", .{ at.name, anc.name }));
                } else {
                    try a.decisions.add(alloc, c.name, "skipped inherited attr", try std.fmt.allocPrint(alloc, "{s}: {s} (from {s}) has no runtime property kind", .{ at.name, at.type_name, anc.name }));
                }
            }
            for (anc.refs) |*rf| {
                var shadowed = false;
                for (seen.items) |sn| {
                    if (std.mem.eql(u8, sn, rf.name)) shadowed = true;
                }
                if (shadowed) continue;
                try seen.append(alloc, rf.name);
                // Inherited reference: a peer-style dynamic reference
                // prop (validated id-0 edges), ids under the DECLARER.
                try props.append(alloc, .{
                    .class_id = cid,
                    .property_id = try propIdOf(alloc, anc.name, rf.name),
                    .name = rf.name,
                    .kind = .reference,
                });
            }
            cur_name = anc.parent;
        }
    }

    // Controller-owned keyed dictionaries: the elem's root ref
    // (restrict + member key), mirroring the emitted `.root`.
    if (root_struct) {
        // ONE root rel per elem, keyed by the LAST-declared dict's
        // field (the converter's rule — the emitted apps' mkGet uses
        // it; the other dicts SCAN, exactly as their scaffold fns do).
        var last_dict: ?map.DictView = null;
        for (controller_dicts) |d| {
            if (std.mem.eql(u8, d.elem, c.name)) {
                if (last_dict == null) last_dict = d;
            }
        }
        for (controller_dicts) |d| {
            if (last_dict == null or d.class != last_dict.?.class) {
                if (std.mem.eql(u8, d.elem, c.name)) {
                    try a.decisions.add(alloc, d.class.name, "scan dict", try std.fmt.allocPrint(alloc, "→ {s} dictionary scans the root membership (keyed by a sibling dict)", .{d.class.name}));
                }
                continue;
            }
            if (!std.mem.eql(u8, d.elem, c.name)) continue;
            const ka = keyAttrDeep(a, c, d.keys[0]) orelse continue;
            const unique = !d.class.duplicates_allowed;
            try rels.append(alloc, .{
                .id = try propIdOf(alloc, c.name, "root"),
                .name = "root",
                .property_id = try propIdOf(alloc, c.name, "root"),
                .source_class_id = cid,
                .target_class_id = try classIdOf(alloc, "Root"),
                .cardinality = .one_to_many,
                .policy = .restrict,
                .member_key_property_ids = try mkPids(alloc, c, &.{.{ .attr = ka.attr, .decl_class = ka.decl_class }}),
                .member_key_fields = try alloc.dupe([]const u8, &.{ka.attr.name}),
                .member_key_unique = unique,
            });
            try a.decisions.add(alloc, d.class.name, "root member key", try std.fmt.allocPrint(alloc, "→ {s}.root keyed {s} (restrict, unique={})", .{ c.name, ka.attr.name, unique }));
        }
    }

    // References.
    for (c.refs) |r| {
        const target = a.classByName(r.target) orelse continue;
        const target_role = a.roleOf(target);
        // Owned collections (JADE Array subclasses and duplicates-
        // allowed dictionaries — the set/ordered-set idiom): the ref
        // becomes a collection-valued property holding the owned
        // seq's serial. Where-filtered and controller-owned dicts are
        // navigation/member-key shapes, NOT owned collections.
        if (target_role == .array or (target_role == .dict and target.duplicates_allowed)) {
            if (r.where_pred.len > 0 or target.elem_class.len == 0) {
                try a.decisions.add(alloc, c.name, "skipped ref", try std.fmt.allocPrint(alloc, "{s}: filtered/unkeyed collection ref not mapped", .{r.name}));
                continue;
            }
            const elem_id = try classIdOf(alloc, target.elem_class);
            try colls.append(alloc, .{
                .property_id = try propIdOf(alloc, c.name, r.name),
                .element_class_id = elem_id,
                .key_kind = .sequence,
            });
            try a.decisions.add(alloc, r.target, "owned seq", try std.fmt.allocPrint(alloc, "{s}.{s} → collection property over {s}", .{ c.name, r.name, target.elem_class }));
            continue;
        }
        if (target_role != .domain) {
            // PEER-PAIRED dictionary ref on a domain class
            // (allAgents of CommissionRate peerOf allCommissionRates
            // of Agent): the membership edge must LAND somewhere —
            // register it as a peer dynamic reference prop so
            // add/remove through either side's dict work (each side
            // stores under its own pid; reads use the same back-ref).
            var peer_paired = false;
            if (target_role == .dict or target_role == .dyna_dict) {
                // PEER-OF pairs only: parentOf owner-side dicts stay
                // resolveDictRef navigation (allCountries of Company).
                for (s.inverses) |inv| {
                    if (inv.kind != .peer_of) continue;
                    if (std.mem.eql(u8, inv.a_class, c.name) and std.mem.eql(u8, inv.a_ref, r.name)) peer_paired = true;
                    if (std.mem.eql(u8, inv.b_class, c.name) and std.mem.eql(u8, inv.b_ref, r.name)) peer_paired = true;
                }
            }
            if (peer_paired and target.elem_class.len > 0) {
                try props.append(alloc, .{
                    .class_id = cid,
                    .property_id = try propIdOf(alloc, c.name, r.name),
                    .name = r.name,
                    .kind = .reference,
                    .optional = true,
                });
                try a.decisions.add(alloc, c.name, "peer dict ref", try std.fmt.allocPrint(alloc, "{s} → peer reference property ({s} membership edge)", .{ r.name, r.target }));
            }
            continue;
        }
        if (std.mem.eql(u8, r.target, a.controller)) continue; // root shape, handled above
        if (r.explicit_embedded_inverse) {
            // Parent ref: cascade ownership, optionally keyed by the
            // dictionary rules (owner-first compound / F3 single).
            var mk_pids: std.ArrayListUnmanaged(u32) = .empty;
            var mk_fields: std.ArrayListUnmanaged([]const u8) = .empty;
            var mk_unique = false;
            for (a.dicts) |d| {
                if (d.dyna) continue;
                if (!std.mem.eql(u8, d.elem, c.name)) continue;
                if (!std.mem.eql(u8, d.owner_class, r.target)) continue;
                if (d.keys.len >= 2 and std.mem.eql(u8, d.keys[0], r.name)) {
                    // Owner-first compound (S4.2): key over the fields
                    // AFTER the owner ref. Components may be attrs OR
                    // refs (ref-typed keys encode the member serial).
                    for (d.keys[1..]) |kf| {
                        const kf2 = keyFieldDeep(a, c, kf) orelse break;
                        try mk_pids.append(alloc, try propIdOf(alloc, kf2.decl_class, kf));
                        try mk_fields.append(alloc, kf);
                    }
                    if (mk_fields.items.len + 1 == d.keys.len) {
                        mk_unique = !d.class.duplicates_allowed;
                        try a.decisions.add(alloc, d.class.name, "native member key", try std.fmt.allocPrint(alloc, "→ {s}.{s} compound keyed (S4.2 collapse)", .{ c.name, r.name }));
                    } else {
                        mk_pids.clearRetainingCapacity();
                        mk_fields.clearRetainingCapacity();
                    }
                } else if (d.keys.len == 1) {
                    // F3 domain-owned single-key dict.
                    const ka = keyAttrDeep(a, c, d.keys[0]) orelse continue;
                    if (!keyEligible(ka.attr.jade_type)) continue;
                    try mk_pids.append(alloc, try propIdOf(alloc, ka.decl_class, ka.attr.name));
                    try mk_fields.append(alloc, ka.attr.name);
                    mk_unique = !d.class.duplicates_allowed;
                    try a.decisions.add(alloc, d.class.name, "native member key", try std.fmt.allocPrint(alloc, "→ {s}.{s} keyed {s} (F3 domain-owned dict)", .{ c.name, r.name, ka.attr.name }));
                }
                if (mk_fields.items.len > 0) break;
            }
            try rels.append(alloc, .{
                .id = try propIdOf(alloc, c.name, r.name),
                .name = r.name,
                .property_id = try propIdOf(alloc, c.name, r.name),
                .source_class_id = cid,
                .target_class_id = try classIdOf(alloc, r.target),
                .cardinality = .one_to_many,
                .policy = .cascade,
                .member_key_property_ids = try mk_pids.toOwnedSlice(alloc),
                .member_key_fields = try mk_fields.toOwnedSlice(alloc),
                .member_key_unique = mk_unique,
            });
        } else {
            // Peer reference: descriptor-backed dynamic reference
            // property (validated relationship_id-0 edge).
            try props.append(alloc, .{
                .class_id = cid,
                .property_id = try propIdOf(alloc, c.name, r.name),
                .name = r.name,
                .kind = .reference,
                .optional = true,
                // Dict-typed peers hold MANY members — membership is
                // edge-authoritative (multi staging), not a payload ref.
                .multi = switch (a.roleOf(a.classByName(r.target) orelse continue)) {
                    .dict, .dyna_dict => true,
                    else => false,
                },
            });
            try a.decisions.add(alloc, c.name, "peer ref", try std.fmt.allocPrint(alloc, "{s} → dynamic reference property (validated id-0 edge){s}", .{ r.name, if (props.items[props.items.len - 1].multi) ", multi-member" else "" }));
        }
    }

    // Auto-increment ids: `Class.lastInstance.id` (or the dict-last
    // `last.id + 1` variant) in create bodies — the emitter's marker
    // scan, verbatim.
    {
        const marker = try std.fmt.allocPrint(alloc, "{s}.lastInstance.id", .{c.name});
        for (s.sources) |src| {
            const hit = std.mem.indexOf(u8, src.body, marker) != null or
                (std.mem.indexOf(u8, src.body, "last.id + 1") != null and
                    std.mem.startsWith(u8, src.class, c.name));
            if (!hit) continue;
            for (c.attrs) |at| {
                if (std.mem.eql(u8, at.name, "id") and (at.jade_type == .integer or at.jade_type == .integer64)) {
                    try autos.append(alloc, .{
                        .class_id = cid,
                        .property_id = try propIdOf(alloc, c.name, "id"),
                        .field = "id",
                        .signed = true,
                    });
                    try a.decisions.add(alloc, c.name, "auto_increment id", "lastInstance.id + 1 in create → auto counter");
                }
            }
            break;
        }
    }

    var parent_id: u64 = 0;
    if (c.parent.len > 0 and !std.mem.eql(u8, c.parent, "?")) {
        // The parent counts only when it is itself a REGISTERED dynamic
        // class (member of the shared domain-class selection).
        if (containsClass(domain, c.parent)) {
            parent_id = try classIdOf(alloc, c.parent);
        }
    }

    // MULTI-MEMBER POST-PASS: every ref (own + ancestors) whose
    // declared TYPE is a dictionary class is many-valued — membership
    // is edge-authoritative. One central pass, whatever branch
    // registered the desc.
    {
        var chain: std.ArrayListUnmanaged([]const u8) = .empty;
        try chain.append(alloc, c.name);
        var cur_name = c.parent;
        var hops: usize = 0;
        while (cur_name.len > 0 and !std.mem.eql(u8, cur_name, "?") and hops < 128) : (hops += 1) {
            try chain.append(alloc, cur_name);
            const anc = a.classByName(cur_name) orelse break;
            cur_name = anc.parent;
        }
        for (chain.items) |cn| {
            const cc = a.classByName(cn) orelse continue;
            const decl_name = cc.name;
            for (cc.refs) |r| {
                const t = a.classByName(r.target) orelse continue;
                const role = a.roleOf(t);
                if (role != .dict and role != .dyna_dict) continue;
                const want_pid = propIdOf(alloc, decl_name, r.name) catch continue;
                for (props.items) |*p| {
                    if (p.property_id == want_pid and p.kind == .reference) {
                        p.multi = true;
                    }
                }
            }
        }
    }

    return .{
        .class_id = cid,
        .name = c.name,
        .parent_class_id = parent_id,
        .properties = try props.toOwnedSlice(alloc),
        .relationships = try rels.toOwnedSlice(alloc),
        .auto_props = try autos.toOwnedSlice(alloc),
        .collection_props = try colls.toOwnedSlice(alloc),
    };
}

/// Serve-mode descriptor for a web-layer class (route/view/controller):
/// scalar attrs become dynamic properties; dictionary/array-typed refs
/// become collection properties (the per-request transient shapes);
/// references to registered domain classes become peer dynamic
/// reference properties; everything else (framework bases) is skipped.
fn webClassDesc(alloc: std.mem.Allocator, a: *map.Analysis, c: *const ir.Class, s: *const ir.Schema, effective_name: []const u8, exclude_keyed_dicts: bool) !registry.DynamicClassDesc {
    var props: std.ArrayListUnmanaged(registry.DynamicPropertyDesc) = .empty;
    var colls: std.ArrayListUnmanaged(registry.CollectionPropDesc) = .empty;
    const cid = try classIdOf(alloc, effective_name);

    for (c.attrs) |at| {
        if (jadeTypeToKind(at.jade_type)) |kind| {
            try props.append(alloc, .{
                .class_id = cid,
                .property_id = try propIdOf(alloc, effective_name, at.name),
                .name = at.name,
                .kind = kind,
            });
        } else if (at.jade_type == .class and (std.mem.endsWith(u8, at.type_name, "Array") or
            std.mem.endsWith(u8, at.type_name, "Dictionary") or
            std.mem.endsWith(u8, at.type_name, "Set") or
            std.mem.endsWith(u8, at.type_name, "List")))
        {
            // Collection-typed ATTRIBUTES (dataSpeakersList:
            // StringArray): untyped collection properties.
            try colls.append(alloc, .{
                .property_id = try propIdOf(alloc, effective_name, at.name),
                .element_class_id = 0,
                .key_kind = .sequence,
            });
            try a.decisions.add(alloc, c.name, "owned seq (web)", try std.fmt.allocPrint(alloc, "{s}.{s} → untyped collection property (attr-typed {s})", .{ c.name, at.name, at.type_name }));
        }
    }
    // ANCESTOR attrs — same rule as classDesc: the registry does not
    // merge inherited dynamic props into subclass lists; ids hash
    // under the DECLARING ancestor (idempotent), nearest wins.
    {
        var seen: std.ArrayListUnmanaged([]const u8) = .empty;
        for (c.attrs) |at| try seen.append(alloc, at.name);
        var cur_name = c.parent;
        var hops: usize = 0;
        while (cur_name.len > 0 and !std.mem.eql(u8, cur_name, "?") and hops < 128) : (hops += 1) {
            const anc = a.classByName(cur_name) orelse break;
            for (anc.attrs) |*at| {
                var shadowed = false;
                for (seen.items) |sn| {
                    if (std.mem.eql(u8, sn, at.name)) shadowed = true;
                }
                if (shadowed) continue;
                try seen.append(alloc, at.name);
                if (jadeTypeToKind(at.jade_type)) |kind| {
                    try props.append(alloc, .{
                        .class_id = cid,
                        .property_id = try propIdOf(alloc, anc.name, at.name),
                        .name = at.name,
                        .kind = kind,
                    });
                } else if (at.jade_type == .class and (std.mem.endsWith(u8, at.type_name, "Array") or
                    std.mem.endsWith(u8, at.type_name, "Dictionary") or
                    std.mem.endsWith(u8, at.type_name, "Set") or
                    std.mem.endsWith(u8, at.type_name, "List")))
                {
                    try colls.append(alloc, .{
                        .property_id = try propIdOf(alloc, anc.name, at.name),
                        .element_class_id = 0,
                        .key_kind = .sequence,
                    });
                }
            }
            for (anc.refs) |*rf| {
                var shadowed = false;
                for (seen.items) |sn| {
                    if (std.mem.eql(u8, sn, rf.name)) shadowed = true;
                }
                if (shadowed) continue;
                try seen.append(alloc, rf.name);
                // Inherited reference: a peer-style dynamic reference
                // prop (validated id-0 edges), ids under the DECLARER.
                try props.append(alloc, .{
                    .class_id = cid,
                    .property_id = try propIdOf(alloc, anc.name, rf.name),
                    .name = rf.name,
                    .kind = .reference,
                });
            }
            cur_name = anc.parent;
        }
    }
    for (c.refs) |r| {
        const target = a.classByName(r.target) orelse {
            // Imported framework collections (StringArray, …) with no
            // IR entry: an UNTYPED collection (element set by use).
            if (std.mem.endsWith(u8, r.target, "Array") or
                std.mem.endsWith(u8, r.target, "Dictionary") or
                std.mem.endsWith(u8, r.target, "Set") or
                std.mem.endsWith(u8, r.target, "List"))
            {
                try colls.append(alloc, .{
                    .property_id = try propIdOf(alloc, effective_name, r.name),
                    .element_class_id = 0,
                    .key_kind = .sequence,
                });
                try a.decisions.add(alloc, c.name, "owned seq (web)", try std.fmt.allocPrint(alloc, "{s}.{s} → untyped collection property (imported {s})", .{ c.name, r.name, r.target }));
            }
            continue;
        };
        const role = a.roleOf(target);
        if (role == .dict or role == .dyna_dict or role == .array) {
            if (target.elem_class.len == 0) {
                // Header-only collection classes (StringArray): no
                // element type — an UNTYPED collection property.
                if (role == .array or role == .dyna_dict) {
                    try colls.append(alloc, .{
                        .property_id = try propIdOf(alloc, effective_name, r.name),
                        .element_class_id = 0,
                        .key_kind = .sequence,
                    });
                    try a.decisions.add(alloc, c.name, "owned seq (web)", try std.fmt.allocPrint(alloc, "{s}.{s} → untyped collection property (header-only {s})", .{ c.name, r.name, r.target }));
                }
                continue;
            }
            // Unique attr-keyed member dictionaries stay DICTS (root-rel
            // membership) when the caller excludes them.
            if (exclude_keyed_dicts and role == .dict and !target.duplicates_allowed and
                target.member_key_fields.len == 1)
            {
                try a.decisions.add(alloc, r.target, "keyed dict (web)", try std.fmt.allocPrint(alloc, "{s}.{s} → member-key dictionary via the root rel", .{ c.name, r.name }));
                continue;
            }
            try colls.append(alloc, .{
                .property_id = try propIdOf(alloc, effective_name, r.name),
                .element_class_id = try classIdOf(alloc, target.elem_class),
                .key_kind = .sequence,
            });
            try a.decisions.add(alloc, r.target, "owned seq (web)", try std.fmt.allocPrint(alloc, "{s}.{s} → collection property over {s}", .{ c.name, r.name, target.elem_class }));
        } else if (role == .framework and (std.mem.eql(u8, r.target, "DynaDictionary") or
            std.mem.eql(u8, r.target, "Dictionary") or std.mem.eql(u8, r.target, "Array")))
        {
            // Untyped dictionary base ref (`x: DynaDictionary`): a
            // collection property with no fixed element class — the
            // assigned value determines it.
            try colls.append(alloc, .{
                .property_id = try propIdOf(alloc, effective_name, r.name),
                .element_class_id = 0,
                .key_kind = .sequence,
            });
            try a.decisions.add(alloc, c.name, "owned seq (web)", try std.fmt.allocPrint(alloc, "{s}.{s} → untyped collection property", .{ c.name, r.name }));
        } else if (role == .domain or role == .transient or role == .route or
            role == .web or (role == .controller and !std.mem.eql(u8, r.target, a.controller)))
        {
            // Peer reference to any registered class (route → user,
            // route → error holder, viewcontroller → current route).
            try props.append(alloc, .{
                .class_id = cid,
                .property_id = try propIdOf(alloc, effective_name, r.name),
                .name = r.name,
                .kind = .reference,
                .optional = true,
            });
        }
        // Controller/framework targets: skipped (the Root subsumes
        // them; framework refs are host state).
    }
    _ = s;
    return .{
        .class_id = cid,
        .name = effective_name,
        .properties = try props.toOwnedSlice(alloc),
        .collection_props = try colls.toOwnedSlice(alloc),
    };
}

fn mkPids(alloc: std.mem.Allocator, c: *const ir.Class, keys: []const DeepAttr) ![]u32 {
    _ = c;
    var out: std.ArrayListUnmanaged(u32) = .empty;
    for (keys) |k| {
        try out.append(alloc, try propIdOf(alloc, k.decl_class, k.attr.name));
    }
    return out.toOwnedSlice(alloc);
}
