# zom — Managed Object Runtime for Zig

A JADE-inspired object-management runtime: application objects, durable
storage, relationships, collections, transactions, caches, and remote
access as **one coherent system** — not a serialisation library with an
object cache attached.

Implemented in Zig 0.17 against [`spec.md`](spec.md) (the authoritative
design document). Storage runs on a vendored, pinned SQLite 3.45.3
(WAL mode, `synchronous=FULL`). No Zig compiler fork, no transparent
persistence magic: every operation with an I/O or durability effect is an
explicit runtime call.

```text
Application
    |
Generated model API (comptime-typed) / raw payload API (wire-level)
    |
Session / transaction / managed references
    |
Object Manager — identity, planner, collections, caches, notifications
    |
Transactional storage interface  ->  SQLite reference backend
    |
(TCP authority daemon + remote clients — same semantics, P2)
```

## Feature summary

| Milestone | Capabilities |
|---|---|
| **P0 — persistent core** | Stable OIDs (never reused), typed refs, canonical property codec, snapshot transactions with serializable optimistic validation, editions, persistent sets/dicts, durable idempotent commit outcomes, request-key retention watermarks, restart recovery, per-transaction resource limits, fault injection, generative reference-model testing |
| **P1 — local manager** | Automatic inverses, member-key dictionaries, deletion policies (restrict / nullify / cascade), ownership with cycle rejection, **single inheritance** (hierarchy-checked casting, base-typed reads, polymorphic field writes), reference-edge inventory, process-local & node-shared transients, offline + online-prepared schema migration, logical certifier, consistent backup, inspection API |
| **P2 — distributed runtime** | Authenticated TCP authority daemon, remote sessions/transactions, batched reads with **edition certificates**, client cache with gap/resync handling, ordered durable change stream with long-poll subscription, registered server execution, runtime notifications, durable outbox |
| **P3 — advanced** | Conditional relationships, descriptor-backed dynamic properties, immutable objects (`freeze` / authority-level `thaw`), fine-grained per-entry collection conflict tracking, online migration preparation (shadow + atomic activation) |

All acceptance, semantic, generative, fault-injection, and remote
test suites pass in Debug **and** ReleaseSafe with zero leaks.

## Quickstart

```sh
zig build test              # full test suite (Debug)
zig build -Doptimize=ReleaseSafe test
zig build run               # embedded demo: objects, dictionary, roots, restart
zig build bench             # performance evaluation suite (all spec workloads)
zig build -Doptimize=ReleaseFast bench   # representative numbers
```

The demo binary (`src/main.zig`) exercises the typed API end to end;
every database also appends a structured event log to
`<path>.events.log` (disable via `Database.open(..., .{ .event_log = .off })`).

Full example applications live in [`examples/`](examples/) — including
[`examples/auction-house/`](examples/auction-house/), a live auction house
that combines all three deployment faces in one system: an authority
(embedded database + wire protocol + HTTP live board), auctioneer and
bidder consoles as remote clients with optimistic bidding, conflict
retry, immutable audit records, a change-stream watch mode, and restart
durability.

```sh
zig build run-auction-house -- serve --seed    # the authority
zig build run-auction-house -- bid --as alice   # a bidder console
zig build run-auction-house -- house            # the auctioneer console
```

## The API in one look

```zig
const Customer = struct {
    pub const zom = .{
        .class_id = 2001,                       // stable, explicit ids
        .layout_version = 1,
        .property_ids = .{ .name = 1, .credit_limit = 2 },
    };
    name: []const u8,
    credit_limit: i64,
};

const Order = struct {
    pub const zom = .{
        .class_id = 2002,
        .layout_version = 1,
        .property_ids = .{ .order_number = 1, .amount = 2, .customer = 3 },
        .relationships = .{
            .customer = .{
                .id = 20,
                .cardinality = .one_to_many,
                .on_delete = .nullify,
                .member_key = .{ .field = .order_number, .unique = true },
                // .condition = .{ .field = .status, .equals = 1 },  // P3
            },
        },
    };
    order_number: i64,
    amount: f64,
    customer: ?zom.Ref(Customer) = null,
};

const db = try zom.Database.open(alloc, "app.db", .{});
defer db.close();
try db.registerClass(Customer);
try db.registerClass(Order);

var session = db.session();
var tx = try session.begin(.read_write);
defer tx.deinit();

const customer = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1000 });
const order = try tx.create(Order, .{ .order_number = 1, .amount = 9.0, .customer = customer });
try tx.setRoot("main-customer", customer);

// Derived state, computed from authoritative edges:
var it = try tx.mkIter(customer, Order, .customer);   // keyed by order_number
try tx.inverseCount(customer, Order, .customer);

switch (try tx.commit()) {
    .committed => |c| std.debug.print("seq {d}\n", .{c.commit_sequence}),
    .conflict => |c| std.debug.print("{any}\n", .{c}),  // conflicts are VALUES
}
```

Single inheritance is declared in the `zom` metadata (base property ids
are retained; the subclass redeclares inherited Zig fields with the
parent's types):

```zig
const Dog = struct {
    pub const zom = .{
        .class_id = 2003,
        .inherits = Animal,               // single inheritance
        .layout_version = 1,
        .property_ids = .{ .barks = 4 },  // additions only; base ids retained
    };
    name: []const u8,                     // inherited fields, redeclared
    tag_no: i64,
    kennel: ?zom.Ref(Owner) = null,
    barks: bool,
};

// Base-typed views see subclass instances (reads, roots, dictionaries,
// inverses); writes of inherited fields splice the payload safely.
const as_animal = dog.upcast(Animal);            // compile-time checked
const as_dog = try tx.cast(as_animal, Dog);      // runtime hierarchy check
try std.testing.expect(as_dog != null);
```

### Auto ids & auto-increment (opt-in)

With `auto_ids = true`, class/property/relationship ids are derived
comptime from names (own FNV-1a 64 + splitmix64 — never `std.hash` —
pinned by golden tests). Every struct field becomes a property;
`property_ids` becomes a partial-override/collision hatch; explicit
values always win. The trade: **renaming a class or field changes its
derived id** — that is a schema change (bump `layout_version`).

```zig
const Lot = struct {
    pub const zom = .{
        .auto_ids = true,                        // derive omitted ids
        .layout_version = 1,
        .relationships = .{
            .house = .{                           // rel id derived (global scope)
                .on_delete = .restrict,
                .member_key = .{ .field = .lot_no, .unique = true },
            },
        },
        .auto_increment = .{
            .lot_no = .{ .per = .house },        // per-owner counter
            .qty = .{},                          // global per-(class, prop)
        },
    };
    lot_no: u64 = 0,                             // 0 at create = "assign me"
    qty: i64 = 0,
    house: ?zom.Ref(House) = null,
};

const lot = try tx.create(Lot, .{ .house = house });
try std.testing.expectEqual(@as(u64, 1), try tx.get(lot, .lot_no));
```

Auto-increment values assign at **create time** (embedded read-your-
writes immediately; remote `create` responses carry the assigned
`(property_id, value)` pairs). Counters are strictly monotone per
scope, **never reused** across abort/rollback/crash (durable range
reservations, gaps allowed — the same discipline as serials). A
non-zero value at create is an explicit import that advances the
counter's durable mark first (the migration path; see also
`db.primeAutoIdCounter`). Values are immutable afterwards (`set` →
`AutoIdImmutable`); a null `.per` scope at create is
`AutoIdScopeRequired`.

Remote mode is the same semantics over TCP:

```zig
const server = try zom.Server.start(alloc, db, auth_token);
const client = try zom.Client.connect(alloc, "127.0.0.1", server.port(), auth_token);
const tx = try client.begin(.read_write);
const res = try tx.create(class_id, layout, payload_bytes);
// res.serial: server-allocated; res.assigned: auto-increment values
const result = try tx.commit(.{ .client_id = id, .request_id = rid, .request_seq = 1 });
```

## Relationships and cardinality

Relationship declarations carry deletion policies, optional conditions,
and optional member keys (keyed dictionaries derived from edges).
Two rules that are easy to miss:

- **`one_to_one` is unique on BOTH endpoints.** At most one referencing
  object per target holds at commit — two sources pointing at the same
  target conflict with `duplicate_key`. The shape "many children each
  point at one shared parent" (e.g. each rate row points at its agent,
  and an agent has one rate *per category*) is a **`one_to_many`**
  relationship, optionally with a member-key dictionary for keyed
  lookup — not `one_to_one`.
- **Member-key dictionaries are read-your-writes.** `mkGet` / `mkIter`
  (and the raw/wire `mkEntries`) reflect the reading transaction's
  staged final state: a member created, rekeyed, or deleted earlier in
  the same transaction is visible immediately, never served stale from
  the committed index.

## Iterators: one entry shape

Every membership iterator yields an entry struct whose `.member` is a
typed ref — no bare-ref iterators, no per-API conventions:

| Call | `it.next()` yields |
|---|---|
| `tx.allInstances(T)` | `?struct { member: Ref(T) }` |
| `tx.inverseOf(target, S, .f)` / `tx.setIter(set)` | `?struct { member: Ref(T) }` |
| `tx.seqIter(seq)` | `?struct { position: u64, member: Ref(T) }` |
| `tx.dictIter(dict)` / `tx.mkIter(owner, S, .f)` | `?struct { key: K, member: Ref(T) }` |

`allInstances(T)` enumerates the class extent (base class + registered
subclasses, deterministic serial order, read-your-writes) with no
member-key or collection in sight; concurrent instance creation/deletion
conflicts the scanning transaction with `.instance_conflict`.

## Concurrency (embedded)

- One `Database` may be shared across threads; commits and serial /
  auto-increment allocation serialise on the database's internal writer
  mutex.
- `session.begin(...)` is safe to call concurrently from many threads on
  ONE `Session` — each transaction owns a private snapshot connection
  and arena. Session-local transients (`createTransient` and friends)
  are unsynchronized: use one session per thread if you use transients.
- A `Transaction`, its iterators, and its slices are
  **single-thread-affine** — never cross threads with them.
- Don't `deinit` a `Session`/`Database` while its transactions are live.
- The runtime does NOT protect application-level read-modify-write
  invariants spanning transactions (e.g. `next_pos = max + 1`):
  serialise them with a `zom.Mutex`, or lean on optimistic conflicts and
  retry. See `examples/kanban-web` for the pattern.

## Practical notes & gotchas

- **Clocks.** `zom.monotonicNanos()` for elapsed-time domains;
  `zom.wallClockMillis()` for calendar facts (closure dates, sale
  timestamps). Both are exported from the root module — applications
  never hand-roll `clock_gettime` bindings.
- **When `registerClass` matters.** Payload-only classes (plain
  properties, collections keyed by element class) work without it, but
  **register every persistent class**: relationships (inverses,
  member-key dictionaries), deletion policies, inheritance casts, and
  commit-time reference validation all resolve through the registry —
  an unregistered relationship field fails the commit with
  `InvalidReference`.
- **Supported field types.** `bool`, `i8..i64`, `u8..u64`, `f32`, `f64`,
  `[]const u8`, `Ref(T)`/`?Ref(T)`. Narrow ints encode in the canonical
  8-byte form; `f32` widens to `f64` (exact) — one payload shape for
  all widths. Collection dict KEYS stay `i64`/`u64`/`[]const u8`.
- **String lifetimes.** `tx.get` returns slices owned by the
  transaction arena — valid until the transaction ends. Copy
  (`dupe`) anything that outlives it.
- **Entropy.** `zom.fillRandomBytes(buf)` — platform-fallback crypto
  bytes; Zig 0.17 has no `std.crypto.random` without an `Io`, so get
  yours here instead of re-declaring the externs. For bounded draws use
  `zom.randomBelow(n)` (unbiased `[0, n)`; shuffles, dice, sampling).
- **Sleeping.** `zom.sleepMs(ms)` — the libc `usleep` wrapper the
  runtime itself uses; `std.Thread.sleep` does not exist in 0.17, so
  don't re-declare the extern per app.
- **`@intCast` into `anytype` parameters.** `tx.set(ref, .field,
  @intCast(x))` cannot compile (an `anytype` parameter gives the cast no
  result type). Write `@as(FieldType, @intCast(x))` — usually
  `@as(i64, @intCast(x))` or `@as(u64, @intCast(x))`.
- **Collection handles persist by serial.** Store the oid's serial
  (e.g. as an `i64` property) and reconstruct with
  `tx.collectionFromSerial(zom.SeqRef(T), serial)` — no internals.
- **Method bodies get scratch memory.** A registered method's
  `run(tx, input, out_alloc)` should allocate intermediate structures
  (key arrays, candidate lists) with `tx.arena()` — transaction-lifetime
  scratch — reserving `out_alloc` for the bytes returned to the caller.
- **Remote commit is bind-then-switch.** `tx.commit(null)` returns an
  error union, so `switch (tx.commit(null) catch {})` does not compile
  (the `catch {}` makes the operand void). Bind first, then switch:

  ```zig
  const result = tx.commit(null) catch |err| return err;
  switch (result) { .committed => ..., .conflict => |c| ... }
  ```

  The embedded `tx.commit()` has the same shape (`Error!CommitResult`):
  `switch (try tx.commit())` works when conflicts propagate as errors,
  but handling a conflict VALUE requires binding first. Conflicts are
  values by design — they are expected outcomes with structured
  payloads (kind / serial / expected / found), not exceptional control
  flow, so every `catch {}` that silently discards one is a bug.
- **Deleting a created object runs the full planner at commit.** Create,
  create children, delete the parent in one transaction: cascade
  children are discarded with it, nullify children commit cleared,
  restrict referrers reject the commit (T-34). The serial is burned;
  read-your-writes may still show staged children until the commit —
  the planner finalises inside `commit()`.

- **`Server.stop()` waits for clients.** Every connected `zom.Client`
  must be `close()`d before `stop()` returns — the server waits for all
  connection threads to drain. The discipline: register
  `defer server.stop()` FIRST and `defer client.close()` after it, so
  LIFO closes clients first. A forgotten close manifests as `stop()`
  waiting (1 ms poll loop), not an error.
- **A crashed test binary hangs `zig build test`** (the listen-mode
  runner never notices the dead process). Bisect with
  `zig build test -Dtest-filter=<substring>`, or run the cached binary
  directly: `.zig-cache/o/*/test`.

## Measured performance

ReleaseFast, desktop-class hardware (see `zig build bench` for the
labelled report; no target is asserted without declared settings):

| Workload | Result |
|---|---|
| Independent durable commits | ~3.8k/s (p50 ≈ 260 µs) |
| Point reads | ~515k reads/s |
| Inverse traversal (200 members) | p50 ≈ 117 µs |
| Remote batched reads (200 objects) | p50 ≈ 819 µs, warm batches −53% bytes via certificates |
| Offline / online migration | ~550k / ~356k objects/s |

## Repository layout

```text
spec.md                  authoritative specification
build.zig                build + test + bench steps; vendored sqlite compile
vendor/sqlite/           pinned SQLite 3.45.3 amalgamation
src/
  model/                 ids (Oid/Ref), schema descriptors, codec, registry
  runtime/               Database core, storage schema (DDL/meta), migration,
                         sessions, transients, mutex
  transaction/           transaction core, types, staging helpers, commit
                         pipeline, snapshot iterators
  collection/            set/dict deltas, canonical keys
  storage/sqlite.zig     hand-written bindings (pinned version checked at open)
  transport/             libc TCP, wire protocol, authority server + dispatch,
                         client + change-stream cache coherence
  events/                bounded notifications
  diagnostics/           event log, logical certifier
  bench.zig              performance evaluation harness
tests/                   acceptance / behaviour / generative suites
                         (registered in tests/all.zig)
examples/                todo-tui, kanban-web, remote-monitor, auction-house
```

Design boundaries, invariants (INV-01…INV-16), and the acceptance-test
matrix live in [`spec.md`](spec.md). Guidance for working in this repo
(build/test commands, hard design rules, gotchas) is in
[`AGENTS.md`](AGENTS.md).
