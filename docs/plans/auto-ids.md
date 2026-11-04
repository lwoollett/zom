# Plan: Auto IDs — schema identifiers + auto-increment properties

> **Status: COMPLETE (2026-11) — all phases shipped.** A (schema
> auto-ids, T-31), B-core (embedded auto-increment, T-32), B-remote
> (protocol v2: assigned pairs in the `create_object` response,
> dedicated wire error codes), and phase-4 dogfood (README, generative
> reference model with counter semantics, todo-tui on `auto_ids`,
> auction-house `next_lot_no` reworked onto `.lot_no = .{ .per = .house }`).
> The only deferred item: compile-fail canaries (no harness exists
> in-repo; see Phase A notes). **Migration flag:** auction-house demo
> databases from before the rework must be re-seeded (or their counters
> primed via `primeAutoIdCounter`) — the new per-house counters start at
> 1 and collide with existing keyed lot numbers on the first consign.
> All file/line references are against the v0.3.1 tree.

Two orthogonal features, designed to land in phases so each lands green.

## Feature A — Auto-derived schema ids (`auto_ids`)

**Contract:** with `.auto_ids = true` in the `zom` decl, `class_id`,
`property_ids`, and relationship `.id`s become optional; anything omitted is
derived deterministically at comptime. Explicit values always win (partial
override escape hatch).

```zig
pub const Lot = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,                     // stays manual; it's an evolution ordinal, not identity
        .property_ids = .{ .special = 42 },      // optional partial override (collision hatch)
        .relationships = .{ .house = .{ .cardinality = .one_to_many, ... } }, // .id omitted
    };
};
```

**Derivation (new `src/model/auto_id.zig`, ~40 lines):**

- Own hash implementation — FNV-1a 64 + splitmix64 finalizer, truncated to
  u32 for properties/rels. **Never `std.hash`**: a std implementation change
  across Zig releases would silently renumber existing databases.
  Golden-vector test pins the hash forever.
- `class_id = hash64(@typeName(T))` — file paths don't appear in
  `@typeName`, only container paths, so file moves are safe.
- `property_id = hash32(field_name)` — per-class scope (cross-class reuse is
  already legal today).
- Rel id `= hash32(@typeName(T) ++ "." ++ field_name)` — includes the source
  class because rel ids are *global* (shared edge/member-key tables);
  `by_rel_id` collision detection stays as backstop.

**Why hash derivation (and not a persisted name→id mapping):**
`schema.classDefOf(T)` is invoked `comptime` throughout
`src/model/codec.zig`, so ids must be comptime-derivable. A persisted
name→id registry would stop ids being comptime-known and force a
runtime-ClassDef refactor through codec, staging, commit, and the wire
protocol — a much larger change.

**Rename semantics (INV-12 interaction):** opt-in relaxation — with
`auto_ids`, renaming a class/field changes its id; that's a documented
schema change (bump `layout_version`, unknown props already
decode-as-default). spec.md gets an amendment section stating this trade
explicitly. Classes without `auto_ids` behave byte-identically to today.

**Collision story:** derived property ids colliding within a class →
existing comptime duplicate check fires, with an improved error message
pointing at the override hatch. Cross-class class_id / rel-id collisions →
existing `DuplicateClassId` / `DuplicateRelationshipId` at registration.

**Files:** `src/model/schema.zig` (`classDefOf`: `class_id`/`property_ids`
optional under `auto_ids`), `src/model/registry.zig` (`ownRelDescs`: `.id`
optional under `auto_ids`; `relIdOf` unchanged — resolves through merged
descriptors), `src/model/auto_id.zig` (new), `src/root.zig` re-export.

## Feature B — Auto-increment property values

**Contract:**

```zig
.auto_increment = .{
    .lot_no = .{ .per = .house },   // per-owner scope via a Ref field (owner required at create)
    .order_no = .{},                // per-(class, prop) global counter
}
```

- Eligible: `i64`/`u64` fields. Allocation starts at 1, strictly monotone,
  **never reused** after abort/rollback/crash (extends the INV-02
  philosophy; gaps allowed).
- **Assignment at create time** (not commit): value `0` in the init payload
  means "assign me". This gives embedded read-your-writes immediately.
  Remote `create_object` is already a synchronous round-trip returning the
  serial — extend its response with the assigned `(property_id, value)`
  pairs, so remote read-your-writes (server-side staged txn) also just
  works.
- Non-zero value at create = explicit import: accepted, and the counter's
  durable high-water mark is advanced past it *before* staging (own tiny
  durable txn, like `serial_reserve`) — crash-safe, no future reissue, and
  doubles as the migration path for pre-existing manually-numbered data
  (re-import primes counters; plus an explicit `primeAutoIdCounter` helper).
- **Immutable after create:** `setProperty`/`updateRaw` touching an auto
  prop → new error `AutoIdImmutable` (deterministic error, not a conflict —
  AGENTS rule 6). Payload-final check on the raw path compares the prop's
  value for equality.
- `per` scope: counter identity = `(class_id, property_id, owner_serial)`,
  `0` for global. Owner serials are never reused (INV-02), so identity is
  stable forever. Null `per` ref at create → error `AutoIdScopeRequired`.
  Moving the owner later is legal; the value keeps its original allocation
  (existing unique-key conflict machinery is the backstop).

**Allocator (mirrors the serial reservation pattern in
`database.zig:281` `allocateSerialLocked`):**

- New table
  `auto_id_counters(class_id, property_id, owner_serial, reserved_upto, PRIMARY KEY(...))`
  in **both** DDL sites of `src/runtime/schema.zig` + `pragma_table_info`
  recovery ALTER (AGENTS rule 1).
- `Database.allocateAutoId(class_id, prop_id, owner)` under `db.mutex`:
  in-memory range per counter, reserve-64 durable bump when exhausted —
  same shape as `allocateSerialLocked`. Inherited auto props keep the
  ancestor's counter identity (property ids are retained through the
  hierarchy).

**Why this is safe for the invariants:** assigned values are ordinary
payload bytes; `computeDigest` already hashes staged payloads so
idempotency coverage is free; allocation is an *allocator* read, not a
data read, so no read-dependency is added or removed (rule 10 untouched);
counters are allocator state like the serial HWM — nothing new for the
certifier (INV-07/09 untouched); no planner/validation changes.

**Files:** `src/runtime/schema.zig` (table ×2), `src/runtime/database.zig`
(allocator + `primeAutoIdCounter` + events), `src/model/registry.zig`
(`ClassVTable.auto_props`, comptime decl validation),
`src/transaction/transaction.zig` (`create` comptime walk:
assign-before-encode; `createRaw`: decode→assign→re-encode via existing
`codec.encodePropertyParts`/`replaceProperty`; immutability checks on
update paths), `src/transport/protocol.zig` (2 new error codes,
`create_object` response extension, `protocol_version` 1→2 — both ends
ship together), `src/transport/dispatch.zig` (encode assigned pairs),
`src/transport/client.zig` (`RemoteTxn.create` returns
`{serial, assigned}`), `src/root.zig`.

## Phases

1. **A: schema auto ids** — self-contained, compile-time only, no
   storage/wire. Golden hash test first (canary: the pinned values *must*
   fail if anyone swaps the hash).
2. **B-core (embedded)** — storage table, allocator,
   `create`/`createRaw`/update guards, events, priming.
3. **B-remote** — wire extension both ends, client mirror, parity + fuzz.
4. **Docs & dogfood** — spec.md amendments (auto ids + auto-increment
   sections, new acceptance rows T-31/T-32), README, generative-tester
   model extended with counter semantics, convert `examples/todo-tui` to
   `auto_ids`; optionally rework auction-house `next_lot_no` →
   `auto_increment` (the exact use case it hand-implements; existing demo
   DB resets — flag before doing it).

## Test matrix (`tests/auto_id_test.zig` + `tests/all.zig`)

- A: derived ids == golden pins; partial override; collision compile-fail
  (canary build); inheritance keeps base ids; rel id derivation +
  override; `DuplicateClassId` on forced collision; rename-changes-id
  documented behaviour.
- B: monotone per scope; two owners independent; abort/rollback gaps never
  reused; explicit-value HWM bump + kill-restart between; immutability
  errors (typed + raw); unique member-key integration (`lot_no`-style);
  restart durability; read-your-writes right after create; empty-scope
  error.
- Remote: assigned-values round trip, embedded↔remote parity, protocol
  fuzz extension.
- DoD per AGENTS: Debug + ReleaseSafe green, zero leaks, `zig build run`
  works, generative tester green on all seeds, event names
  (`auto_id_reserve`, `auto_id_alloc`, `auto_id_bump`) covered.

## Key risks

- **Hash drift** → own implementation + golden test (the one irreversible
  failure mode; everything else is recoverable).
- **Remote create_object retry** burns a serial + value — matches existing
  serial semantics (commit-level idempotency covers outcomes), no
  regression; documented.
- **API break**: `createRaw`/`RemoteTxn.create` return types change —
  in-repo only, both ends updated together.

## Phase A implementation notes (as shipped)

Deltas from the design above, discovered while landing Phase A:

- **`hash64` clears its top bit.** The plan's full-range u64 hash traps:
  `commit.zig` binds `class_id` via `@intCast` into a signed SQLite
  INTEGER, so ~half of all hash outputs would panic at commit. zom's
  standing discipline is that persisted u64 ids fit positive i64 (same
  as serials) — so `auto_id.hash64` masks to 63 bits, and the golden
  vectors pin the MASKED values. Property/rel `hash32` ids are
  unaffected (low 32 bits).
- **`relIdOf` DID need changing** (the plan said "unchanged"): it and
  `transaction.memberKeyInfo` read `rel.id` straight from the `zom`
  decl, which no longer exists when `.id` is omitted. Both now resolve
  through `mergedRelDescs` (one path for explicit and derived ids).
- **auto_ids subclasses ADOPT inherited property ids** for redeclared
  same-name/same-type fields (including base overrides, e.g.
  `special = 42`) instead of deriving fresh ones — otherwise a base
  override would double-encode the field under two ids. Matches the
  "identifiers retained through the hierarchy" rule for explicit ids.
- **Derived ids of 0 are compile errors** (class/property/rel): 0 is
  load-bearing (`parent_class_id = 0` means root, member-key
  `property_id = 0` means unkeyed, relationship id 0 is the dynamic
  reference namespace).
- **The property/rel lookups in `ownRelDescs` no longer conflate "id 0"
  with "not found"** — found-flags; explicit id 0 now reports honestly
  from the actual duplicate/reserved checks.
- **Compile-fail canaries are NOT automated.** The repo has no
  compile-fail harness (and `zig build` lacks a first-class
  expect-compile-error step); the duplicate-id/missing-decl compile
  errors share code paths with the explicit-mode checks that also lack
  canaries. Revisit if a harness ever lands.
- **`classDefOf` is comptime-call-only** (its body is `comptime { return
  ... }`), and SUBCLASS `ClassDef`s cannot cross into runtime (their
  `props` slice points into comptime storage) — the T-31 suite asserts
  subclass descriptors inside `comptime` blocks. Both are pre-existing
  behaviours, first exercised by these tests.

## Phase B-core implementation notes (as shipped)

- **Restart gaps match serials exactly.** On first allocation after
  open, a counter resumes ABOVE the durable mark (reserved-but-unissued
  tail burns) — same as `serial_next = hwm + 1`. Tests assert `> 2`, not
  a dense `3`; dense continuation would need a durable write per
  allocation.
- **The explicit-import in-memory skip matters:** when a cached range
  exists and the explicit value sits inside it (value >= cached next),
  the cursor skips to value+1 (burning the gap) or the same value would
  be handed out later. Durable bump only fires when value > durable
  mark.
- **Negative `i64` explicit imports are accepted untouched** — they sit
  below any counter range, so no high-water advance applies (typed and
  raw paths agree).
- **Raw-path assignment preserves nothing exotic:** absent payload
  property = 0 ("assign me") and gets spliced in via
  `codec.replaceProperty` with the DECLARED field's encoding
  (`AutoPropDesc.signed` picks the tag); `codec.readProperty` already
  existed for the scope/value reads.
- **`updateRaw` immutability compares (tag, value bytes) equality** per
  auto prop between old and incoming payload — unchanged value passes,
  anything else (including tag flips) is `AutoIdImmutable`. The typed
  `set` rejects unconditionally (explicit intent to change).
- **Counter identity is (DECLARING class, prop, owner)** — inherited
  auto props carry the ancestor's class id in `AutoPropDesc`, so
  `SubLot` creates join the base counter; subclass redeclaration is a
  compile error (implicit, like relationships).
- **Values >= 2^63 are rejected by `advanceAutoIdHwm`** (StorageError):
  the durable `reserved_upto` is a signed SQLite INTEGER — the same
  persisted-u64-fits-i64 discipline as serials and derived class ids.

## Phase B-remote + dogfood implementation notes (as shipped)

- `createRaw` now returns `RawCreateResult { serial, assigned }`
  (`types.AssignedProp` pairs); `RemoteTxn.create` mirrors it as
  `CreateResult`. In-repo break, ~20 call sites updated (`.serial`
  access) — the compiler enumerates them; sweep with
  `grep -n "= try tx\w*\.create("`.
- The client decoder sanity-caps the assigned-pair count against the
  remaining response body (12 bytes/pair) before allocating — corrupt
  frames return `CorruptionDetected`, not a huge allocation.
- The two new error categories (`auto_id_scope_required`,
  `auto_id_immutable`, protocol v2) fire at CREATE/UPDATE request time,
  not commit — remote scope-missing surfaces on the `create_object`
  round trip itself.
- Generative tester: the model must advance its predicted counter AT
  CREATE-EXECUTION time (not commit-replay) so aborted transactions burn
  values identically to the allocator; verify read-your-writes
  immediately (`tx.get == predicted` before anything else runs).
- **The reseed exposed a real pre-existing runtime bug:** deleting an
  object created in the same transaction left its STAGED collection-delta
  adds committed as dangling member rows (`deleteBySerial`'s
  created-branch early return skipped the purge). Fixed in
  `staging.purgeStagedMemberAdds`, called from both delete paths —
  membership cleanup at the mutation site, NOT delta coalescing (rule 1
  untouched). The generative dict comparison caught it as
  `runtime 14→96, model absent`.
- Auction-house rework side effect: concurrent consignments no longer
  conflict on the house edition (the hand-rolled counter needed a house
  write; the per-house auto counter allocates under the writer mutex).
