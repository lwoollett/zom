# S4.2 — Compound member keys

Status: DELIVERED (2026-11) — registry field-list declarations + ref
keys, canonical compound encoding (framed strings; single-string keys
keep their raw bytes for index compatibility), `@Tuple`-built key types
with tuple mkGet/mkIter, key_of vtable over property-id lists
(declaration order), commit/certifier/rebuild call sites, T-37 suite,
converter owner-first collapse + non-optional key fields, AnyList
regenerated (still 100%) and re-smoked. No storage change, no new
events, no protocol change (raw mk paths are bytes).

DELIVERY NOTES:
- Zig 0.17 removed `@Type`/`std.meta.Tuple` — tuple types come from the
  `@Tuple(&types)` builtin; `@field` on tuples needs comptime STRING
  names (comptimePrint), not integers.
- keyOfFn must concatenate components in DECLARATION order: iterate the
  property-id list OUTER (runtime loop), the props inner (comptime) —
  props-order concatenation silently mismatches encodeMemberKey.
- Compound string components sort by the length frame first (4-byte
  "idle" before 6-byte "active") — deterministic, NOT content order;
  documented in the spec (range queries would need a different framing).

Plan item S4.2 of
docs/plans/jade-zom-converter.md. Removes the engine-scan enforcement
for multi-field dictionary keys (`contentStateByContentAndUser` in the
converged AnyList is the live example).

## Consumer surface

```zig
const ContentState = struct {
    pub const zom = .{
        .auto_ids = true, .layout_version = 1,
        .relationships = .{
            .content = .{
                .on_delete = .cascade,
                // Single field (unchanged shape):
                //   .member_key = .{ .field = .user, .unique = true },
                // Compound — declaration order IS the key order:
                .member_key = .{ .fields = &.{ .user, .status }, .unique = false },
            },
        },
    };
    status: []const u8,
    user: Ref(User),
    content: Ref(Content),
};

// Lookup (tuple in declaration order; refs passed as refs):
const st = try tx.mkGet(content, ContentState, .content, .{ user, status });
var it = try tx.mkIter(content, ContentState, .content); // entry.key == .{ user, status }
```

## Corpus finding that shaped the design

Every compound MKD in the corpus is **owner-ref-first**:
`ContentStateByContentAndUser (myContent; myUser)`, `ContentStateByStatus
(myContent; status)` — the first key field IS the dictionary's owning
relationship. Such keys COLLAPSE: put the member-key on that
relationship keyed by the REMAINING fields (`myContent;myUser` →
`.content` keyed `.user` alone). What makes that possible is the other
half of S4.2: **ref-typed key fields** (currently rejected — keys must
be i64/u64/string). Native multi-field keys still ship (future schemas
with genuinely independent compound keys), but the corpus maps through
collapse + ref keys.

## Decisions

| # | Decision | Rationale |
|---|---|---|
| D1 | Ref fields (`Ref(T)`, non-optional) are legal key fields; encode the serial as u64 (8-byte big-endian) | unlocks owner-first collapse; serial ordering is total |
| D2 | `.fields = &.{...}` list form; `.field` stays as single-field sugar | back-compat; one code path (single = 1-slice) |
| D3 | Canonical compound encoding: per-field components in declaration order — fixed-width (i64/u64/ref-serial) as 8B big-endian, `[]const u8` as u32-LE length + bytes; concatenated | deterministic total order (component-wise), reversible for `entry.key`, uniqueness = exact blob compare (existing machinery) |
| D4 | `key_of` vtable signature takes `[]const u32` property ids | one encoder for single+compound; call sites wrap singles as `&.{pid}` |
| D5 | mkGet key = positional tuple matching declaration order (comptime length + per-element type check); mkIter `entry.key` = tuple (strings arena-duped) | mirrors declaration; single-field behavior byte-identical to today |
| D6 | No storage change | member_key_index.key is already BLOB |
| D7 | Optional refs rejected as key fields | a null key component is a modelling error; fail at compile time |
| D8 | No new events, no protocol change | raw mk paths are already bytes-based |

## Implementation map (AGENTS order — storage: none)

1. `RelationshipDesc`: `member_key_property_ids: []const u32`,
   `member_key_fields: []const []const u8` (replace the singular
   members; `member_key_property_id` becomes a derived accessor where
   call sites want the first id).
2. Registry validation: accept `.fields`; key field types
   i64/u64/[]const u8/`Ref(T)` (non-optional).
3. `keyOfFn`: multi-id encoder (D3), ref branch.
4. Transaction: `mkGet` (tuple + single), mkIter entry key typing,
   `mkEntriesMerged`, `memberKeyInfo` (slice info).
5. Commit + certifier + registry rebuild: call sites.
6. Tests: T-37 suite — compound round-trip (put/get/iter/uniqueness),
   ref-keyed single field, owner-first collapse equivalence, rekey
   (update a key field), certifier agreement, restart.
7. Converter: compound-MKD mapping rule (collapse when first key is the
   owning ref; scan helper only when not) + AnyList regeneration
   (models change, app call sites unchanged by design).

## Verification bar

`zig build test` + ReleaseSafe green; AnyList regenerated (still 100%),
its suite + smoke green; corpus re-diff quantifies the scan-helper
removals (AnyList −~10 lines, jvsummit's ContentState dicts collapse).
