# AGENTS.md — working in this repository

Guidance for coding agents (and humans) making changes to zom.
The hard design rules below (with INV-01…INV-16 references where they
appear in comments) are the authoritative invariants — behaviour must
not silently diverge from them. (spec.md was removed at 1.0; history
preserves it via `git show v1.0.0:spec.md` if ever needed. Code
comments reference `INV-xx` invariant numbers — those are the spec's
numbering; resolve via the tagged spec, not this file.

## Commands

```sh
zig build test                            # full suite (Debug) — must pass
zig build -Doptimize=ReleaseSafe test     # must also pass
zig build run                             # embedded demo must still work
zig build bench                           # performance suite (all workloads)
zig build -Doptimize=ReleaseFast bench    # representative numbers
```

Zig **0.17.0** is pinned. SQLite is the **vendored amalgamation** in
`vendor/sqlite` (3.55.0): the expected version is injected as a build
option and cross-checked against `sqlite3_libversion()` at every
`Database.open` — a vendor bump that skips updating `build.zig` fails
loudly.

## Test conventions

- Tests live in `tests/` (fourteen suites), are registered in
  `tests/all.zig`, and import the module as `zom` exactly like a consumer.
  Codec-internal tests stay in `src/model/codec.zig`; `src/root.zig`'s
  `test` block keeps `refAllDecls`. Suites are named after the
  behaviour under test (historical acceptance IDs `T-08`, `T-22`, …
  remain in older suite names).
- Test DBs use the `TestDb` pattern (`std.testing.tmpDir`, event log
  `.off` unless the test is about the event log).
- The generative reference-model tester (`tests/generative_test.zig`)
  compares the runtime against an in-memory model after every commit.
  When it fails, it dumps model-vs-runtime state and `last_ops`:
  **fix the runtime, never the model**, then re-run all seeds.
- Never close a resource manually while a `defer` close is armed, and
  never reuse a committed transaction — both are latent crashes.
- Remote tests: close all clients before `server.stop()` (stop waits for
  connection threads to drain).
- A crashed test binary hangs `zig build test`'s listen-mode runner
  forever — bisect with `zig build test -Dtest-filter=<substring>` or run
  the cached binary directly (`.zig-cache/o/*/test`).

## Hard design rules (regressions are bugs)

1. **Collection overlay deltas are an ORDERED op log applied
   sequentially.** `add`-then-`remove` ends absent even when the snapshot
   disagrees. Overlay reads, commit application, and final-state
   uniqueness checks all share the same sequential walk. No coalescing.
2. **Derived index tables are maintained by repair-pass invariant**
   ("membership row exists iff the member holds ≥1 entry"), never by
   eager per-op cleanup — eager cleanup orphans member-deletion
   propagation.
3. **Relationship planner decisions (restrict/nullify/cascade) read the
   writer connection inside the open write transaction**; nullify-added
   object reads go through `resolveSerial` on the snapshot connection so
   their edition dependencies validate. Cascade expansions share the
   transaction's `max_staged_objects` budget plus a hard cascade limit.
4. **Derived-state reads (inverses, member-key dicts) are computed from
   the authoritative edge inventory and protected by per-target version
   tokens** (`ref_edge_versions`), bumped for every affected target in
   the same commit that changes edges. Member-key dictionaries follow
   this same compute-from-authority pattern.
5. **Fine-grained read dependencies record the value from the COMMITTED
   snapshot, never the transaction's read-your-writes overlay** —
   otherwise a transaction conflicts with its own staged writes.
   Symmetrically, commit-time inventory validation must judge referrers
   by their FINAL staged payload, not the stale committed row.
6. **Conflicts are VALUES** (`CommitResult.conflict` with kind/serial/
   expected/found); deterministic application-rule violations
   (`DeleteRestricted`, `InvalidReference`, `OwnershipCycle`,
   `CascadeLimitExceeded`, `DuplicateRequestKey`) are errors. Every
   value-returning conflict path must `ROLLBACK` the storage transaction
   explicitly — `errdefer` does not fire on success-typed returns. For
   error paths that occur after the durable `COMMIT`, guard the errdefer
   with a `durable_committed`-style flag.
7. **The certifier checks derived↔authoritative agreement in BOTH
   directions** (every stored derived row is reproducible from payloads,
   AND every payload's implied derived rows exist), including dynamic
   (relationship_id 0) references.
8. **Client caches validate by edition certificate inside the server's
   transaction snapshot**; gap or incarnation changes drop the whole
   cache. Stale caches can never serve authoritative values.
9. Ownership cycles are rejected at mutation time, walking the owner
   chain while recording edge-version deps on every node.
10. Performance work **must not** remove read dependencies or skip
    relationship validation to improve numbers.
11. **Inheritance (single)**: base-typed reads resolve through the
    registered hierarchy, but a base-typed WRITE on a subclass instance
    must go through the payload-splice path (`codec.encodePropertyParts`
    + `codec.replaceProperty`) — decoding as the base class and
    re-encoding silently drops subclass properties. Inherited
    relationships are implicit (the ancestor owns the id; subclass
    instances join its dictionaries); redeclaring one is a compile
    error. `updateRaw` requires the object's OWN class exactly.

## Extension procedure (per capability)

1. **Storage first** — append an entry to the `schema_ddl` list in
   `src/runtime/schema.zig`: the fresh-create DDL and the idempotent
   `IF NOT EXISTS` recovery DDL are both GENERATED from that single
   list (mark an entry `.fresh_only = true` only if it must not be
   created on reopen, like `meta`/`objects`/`commit_outcomes`). Column
   additions go through a `pragma_table_info` check + `ALTER`.
   ORDERING TRAP: recovery DDL runs BEFORE column migrations — a new
   index on a to-be-ALTERed column fails every legacy reopen. Make
   such index entries `.fresh_only = true` and create them inside the
   migration, after the ALTERs (the `collections_owner` precedent).
2. **Transaction layer** — the layer is split across
   `src/transaction/`: the public API and typed methods live on
   `Transaction` in `transaction.zig`; shared value/staging types in
   `types.zig`; overlay/resolve helpers in `staging.zig`; the entire
   commit pipeline (validation, apply, digest) in `commit.zig`; snapshot
   iterators in `iterators.zig`. Record dependencies in the matching
   read-set map (objects: serial→edition; collections: serial→revision;
   roots: `root_dep`; inverses: `edge_read_set`; point reads:
   `entry_read_set`); stage writes in overlay maps; extend
   `hasCollectionWrites`, the planner, validation, apply, and
   `computeDigest` (idempotency keys must cover every mutation class).
   Free functions in these files are package-internal — never widen
   `Transaction`'s pub-method surface for plumbing.
3. **Events** — hook `db.event_log.log(...)` for every new decision and
   apply site so `<db>.events.log` stays a complete debugging trail.
4. **Tests** — new file or existing suite, named by acceptance ID,
   registered in `src/root.zig`, green in Debug AND ReleaseSafe with
   zero leaks.
5. **Remote surface** — add a `*Raw` payload-level variant on
   `Transaction` sharing the typed paths, an op code in
   `src/transport/protocol.zig`, a dispatch case in `server.zig`, a
   `RemoteTxn` mirror in `client.zig`, and any client-facing exports in
   `src/root.zig`.

## Zig 0.17 / SQLite gotchas (all of these have bitten)

- No `std.Thread.Mutex`/`Futex` (mutexes are `std.Io.Mutex` and take an
  `Io`) — use `src/runtime/mutex.zig` or accept an `Io` param.
- No clock in `std.time`, no `std.Thread.sleep`, no `std.crypto.random`
  without `Io`: use libc `clock_gettime` (+ per-OS `CLOCK_MONOTONIC`),
  `usleep`, `arc4random_buf`/`getrandom`.
- `@typeInfo(T).@"struct"` uses parallel arrays
  (`field_names`/`field_types`/`field_attrs`, defaults via
  `field_attrs[i].defaultValue(FT)`); enums use `field_names`/
  `field_values`; `std.meta.intToEnum` is gone (range-check then
  `@enumFromInt`); `std.builtin.mode` is gone (`@import("builtin").mode`).
- `Allocator` has no `dupeZ`; `fmt` has no `allocPrintZ` — use
  `allocPrintSentinel(alloc, fmt, args, 0)`. Note `try x catch …`
  double-handling is a compile error.
- `std.testing.*` (tmpDir, expectEqual) is compile-gated to test builds —
  non-test executables need their own helpers.
- `var arr: [N]T = undefined` skips struct field default initializers —
  use `@splat(T{})`.
- Renaming an `extern fn` to dodge a name shadow BREAKS symbol binding —
  use the `@extern` namespace pattern (see `transport/net.zig`).
- Extern struct u32 fields store native endianness — network-order
  fields need `std.mem.nativeToBig` (the `sockaddr_in.addr` trap).
- Memcmp-ordered encoded keys are **big-endian** integers (sign-flip i64);
  property payloads are length-framed little-endian. When two encoders
  exist for one value, they must be byte-identical for ALL values —
  pair-encode them in a test.
- `sqlite3_bind_blob` never matches a TEXT column — `bind_text` for TEXT
  keys. `bind*` uses SQLITE_STATIC semantics: never bind a temporary
  (`&fn_returns_array()`); hoist to a local first. And watch the
  recurring prepared-but-never-stepped statement bug: every `prepare` +
  `bind` needs its `.step()`.
- A class struct's `pub const zom = .{...}` decl shadows a file-level
  `@import("zom")` inside field types — alias `const Ref = zom.Ref;` at
  file scope in app/test code.
- Struct fields must be contiguous — a declaration between fields is a
  compile error (the "declarations are not allowed between container
  fields" trap).
- Deferred thread cleanup must capture dependent pointers BEFORE freeing
  the owner (`const srv = state.server` before `destroy(state)`).
- Subscriber registries need `unsubscribe`; teardowns must deregister.

## Git workflow (2026-12-09)

- **No direct pushes to `main`.** Work on `dev/<topic>` branches; open a PR to merge.
- CI (`ci.yml`) runs only on `v*` tags and PRs — ordinary branch pushes run nothing, so local gates are the gate: Debug + ReleaseSafe suites green before every commit.
- Merge `--no-ff` (or merge the PR); delete merged branches.

## Definition of done

All tests pass in Debug **and** ReleaseSafe with zero leaks;
`zig build run` still works; every new event name appears in the event
log and is covered by a test; the generative tester is green on all
seeds; no silent behaviour change to existing tests; and anything
touching the wire protocol updates both server and client.
