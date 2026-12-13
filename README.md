# zom

A managed object runtime for Zig. Objects, relationships, collections,
transactions, notifications, and remote access form **one coherent
system** — not a serialisation library with a cache. Define a domain
model, create managed objects, manipulate them through transactions, and
the runtime enforces persistence, identity, relationship integrity, and
concurrency rules. (Inspired by JADE's integrated object-management
model; no JADE file or source compatibility.)

- **Version** 1.0.0 · **Zig** 0.17.0 (pinned) · **Storage** vendored
  SQLite 3.55.0 amalgamation (WAL, `synchronous=FULL`) — no system
  SQLite dependency, cross-checked at every `Database.open`.
- Everything below lives in one dependency: `zom`.

## What you get

- **Stable identity** — database-qualified OIDs with never-reused
  serials; typed references (`Ref(T)`, `?Ref(T)`) with commit-time class
  checking.
- **Snapshot transactions** — serializable optimistic validation,
  read-your-writes overlay, per-transaction resource limits, and a
  bulk payload stream (`streamInstances`) for warm-up scans: one
  prepared statement for the whole class extent, read-your-writes
  honoured, per-row edition dependencies recorded.
- **Configurable durability** — `OpenOptions.durability`: `.full`
  (WAL + `synchronous=FULL`, the default — every commit survives power
  loss) or `.normal` (`synchronous=NORMAL` — survives process crash;
  recent commits may be lost on power loss; for embedders whose source
  data can be replayed), verified by a real SIGKILL-mid-commit test
  under both modes. Plus `Limits.scan_friendly` for bulk scans,
  `Database.loadChunked` for chunked batch loads, and
  `streamInstancesFiltered(T, .{ .after_serial = N })` for warm-index
  catch-up (streams only rows above a serial).
- **Conflicts are values, never silent reruns** — `commit()` returns a
  `CommitResult` union; deterministic rule violations are errors.
- **Durable idempotent commits** — request keys make retries safe; every
  commit outcome can be looked up after a crash.
- **Persistent collections** — sets, dictionaries (unique or multi), and
  ordered sequences, first-class and transactional.
- **Restore modes** — recovery restore (`backupTo` + reopen) and
  fork/clone (`Database.forkTo`: VACUUM INTO snapshot with a fresh
  database identity, references rebased — the clone is an independent
  lineage).
- **Relationships with automatic maintenance** — inverses, member-key
  dictionaries, conditional inverses, and deletion policies
  (`restrict` / `nullify` / `cascade`) with ownership-cycle rejection.
- **Single inheritance** — subclasses join ancestor dictionaries and
  relationships implicitly.
- **Auto-increment properties** — global or per-owner scopes, assigned
  atomically at create.
- **Immutable objects** (`freeze`/`thaw`), **process-local and
  node-shared transients**, **dynamic properties**, and blessed scalar
  types (`Decimal`, `Date`, `Time`, `TimeStamp`).
- **Change notifications**, a structured per-database **event log**, a
  durable **event outbox**, and a logical **certifier**.
- **Remote access** — an authenticated TCP authority serving the same
  semantics: server + client with edition-certificate caching, an
  ordered durable change stream, and server-executed methods.
- **Schema migration** — offline plans, plus online-prepared shadow
  migration. **Restart recovery** with authority incarnations.

## Quick start

Add the dependency (or use a `.path = "..."` entry for a local checkout):

```sh
zig fetch --save git+https://github.com/lwoollett/zom#v1.0.0
```

```zig
// build.zig
const zom_dep = b.dependency("zom", .{ .target = target, .optimize = optimize });
root_module.addImport("zom", zom_dep.module("zom"));
```

Declare classes as plain structs with a `zom` metadata declaration:

```zig
const std = @import("std");
const zom = @import("zom");
// A class's own `pub const zom = ...` shadows the module name inside
// field types — alias Ref at file scope.
const Ref = zom.Ref;

const Customer = struct {
    pub const zom = .{
        .auto_ids = true, // derive class/property ids from names
        .layout_version = 1,
    };
    name: []const u8,
    credit_limit: i64,
};

const Order = struct {
    pub const zom = .{
        .auto_ids = true,
        .layout_version = 1,
        .relationships = .{
            .customer = .{
                .cardinality = .one_to_many,
                .on_delete = .restrict,
            },
        },
    };
    order_number: i64,
    amount: f64,
    customer: ?Ref(Customer) = null,
};
```

Open the database, register the model, and transact:

```zig
pub fn main(init: std.process.Init) !void {
    const arena: std.mem.Allocator = init.arena.allocator();
    const path = try std.fmt.allocPrintSentinel(arena, "/tmp/zom-demo.db", .{}, 0);

    const db = try zom.Database.open(arena, path, .{});
    defer db.close();
    try db.registerClass(Customer);
    try db.registerClass(Order);

    var session = db.session();
    defer session.deinit();

    var tx = try session.begin(.read_write);
    defer tx.deinit();

    const customer = try tx.create(Customer, .{ .name = "Acme", .credit_limit = 1000 });
    try tx.setRoot("main-customer", customer);
    const o1 = try tx.create(Order, .{
        .order_number = 1001,
        .amount = 12.5,
        .customer = customer,
    });
    _ = o1;

    switch (try tx.commit()) {
        .committed => |info| std.debug.print("committed at sequence {d}\n", .{info.commit_sequence}),
        .conflict => |c| std.debug.print("conflict: {}\n", .{c}),
    }
}
```

Reopen later and read it back — `zig build run` in this repo runs a
slightly larger embedded demo (objects, a dictionary, a named root,
commit, restart):

```text
committed at sequence 1
root 'main-customer': Acme (credit 1000)
orders by number (2 entries):
  #1001: amount 12.5 -> Acme
  #1002: amount 7 -> Acme
```

### Repairing a database with `zom-repair`

Derived indexes are rebuilt, not trusted — if out-of-band damage (a
manual `sqlite3` edit, a restore from a partial backup) leaves them
divergent from the payloads, the certifier detects it and the wire
repair face regenerates the missing state server-side. The
**`zom-repair`** CLI drives that flow without writing Zig; the server
must be serving with `allow_remote_repair = true` (default CLOSED).

```sh
# dry run — prints the server's plan, touches nothing
zom-repair --host 127.0.0.1 --port 8300 --token HEX32 plan
# apply it — a backup lands on <db>.repair.bak unless --no-backup
zom-repair --host 127.0.0.1 --port 8300 --token HEX32 apply
```

A real session against an authority whose `order → customer` edge
rows were deleted out-of-band (`DELETE FROM reference_edges WHERE
relationship_id = 92;` on a two-order database):

```text
$ zom-repair --host 127.0.0.1 --port 8377 --token … plan
2 action(s), 0 refused problem(s)
  + insert_edge 2.[3/rel 92]->1
  + insert_edge 3.[3/rel 92]->1

$ zom-repair --host 127.0.0.1 --port 8377 --token … apply
applied 2 action(s) [backup written]; 0 leftover problem(s) (refused)
  + insert_edge 2.[3/rel 92]->1
  + insert_edge 3.[3/rel 92]->1

$ zom-repair --host 127.0.0.1 --port 8377 --token … plan
0 action(s), 0 refused problem(s)
```

Each subcommand also takes `--json` for machine-readable output (one
JSON object on stdout, `{"error":...}` with exit 2 on a refused or
failed request — scripts check the exit code). See [Remote
access](#remote-access) for the protocol-level face (`repairPlan` /
`repairApply`) and the trust model behind the gate.

## Model declarations

The `pub const zom = .{ ... }` decl on each struct is the entire schema
language:

| Field | Meaning |
| --- | --- |
| `.class_id = n` | Explicit stable class id. Optional when `auto_ids` is on. |
| `.auto_ids = true` | Derive class, property, and relationship ids from names (stable per name) — no hand-numbering. |
| `.layout_version = n` | Payload layout epoch; used by migration. |
| `.property_ids = .{ .field = n, ... }` | Explicit stable property ids (or derived under `auto_ids`). |
| `.inherits = Parent` | Single inheritance: subclass instances join the ancestor's dictionaries; redeclaring an inherited relationship is a compile error. |
| `.relationships = .{ ... }` | Reference-field declarations (below). |
| `.auto_increment = .{ ... }` | Auto-increment property declarations (below). |

Supported field types: `bool`, `i8`–`i64`, `u8`–`u64`, `f32` (widens to
a canonical `f64`), `f64`, `[]const u8`, `Ref(T)` / `?Ref(T)`,
collection refs (`SetRef(T)`, `DictRef(T, K)`, `SeqRef(T)` — owned
collections whose lifetime follows the owner), and the blessed scalars
`zom.Decimal` (fixed-point), `zom.Date`, `zom.Time`, `zom.TimeStamp`
(civil/epoch milliseconds, formatting included).

Properties are addressed at comptime by field name — `tx.get(o, .name)`
— and encoded canonically by property id, so payload layouts are stable
across process restarts and the wire.

### Relationships

```zig
.relationships = .{
    .project = .{                      // the reference FIELD name
        .id = 300,                     // optional under auto_ids
        .cardinality = .one_to_many,   // or .one_to_one
        .on_delete = .cascade,         // .restrict | .nullify | .cascade
        .member_key = .{ .field = .priority, .unique = false },
        // .condition = .{ .field = .active, .equals = true },  // conditional inverse
    },
},
```

- `on_delete` governs **incoming** references when a target is deleted:
  `.restrict` rejects the delete while references exist, `.nullify`
  clears optional references on referrers, `.cascade` makes the referrer
  owned (at most one owner per object; cycles rejected; atomic cascade
  within the commit budget).
- `member_key` maintains a **dictionary per owner** keyed by the
  declared source fields (compound keys via `.fields = .{ .a, .b }`),
  iterated in ascending key order. `.unique = true` makes duplicate keys
  a commit-time conflict.
- The reference field is authoritative; inverses, member-key
  dictionaries, and the edge inventory are derived and repaired at
  commit.

Read relationships from either side:

```zig
// inverses of Customer.customer:
var it = try tx.inverseOf(customer, Order, .customer); // who references me
const n = try tx.inverseCount(customer, Order, .customer);
// the owner's member-key dictionary:
var mk = try tx.mkIter(customer, Order, .customer);    // (key, member) pairs in key order
```

### Auto-increment properties

```zig
.auto_increment = .{
    .lot_no = .{ .per = .house },  // counter scoped per owner (a Ref field)
    .qty = .{},                    // global counter for this property
},
```

A `0` in the create payload means "assign me" (allocation happens at
create time); a non-zero value is an explicit import that advances the
durable high-water mark first. Values are immutable after create.
Inherited declarations keep the ancestor's counter identity across
subclasses.

## Transactions and conflicts

```zig
var tx = try session.begin(.read_write); // or .read_only
defer tx.deinit();                       // abort() to discard early
```

Core surface (see `src/transaction/transaction.zig` for the full list,
including `*Raw` payload-level variants of everything):

| Area | Methods |
| --- | --- |
| Objects | `create`, `get`, `set`, `delete`, `cast`, `instanceOf`, `readEdition`, `freeze` |
| Roots | `getRoot`, `setRoot`, `removeRoot` |
| Sets | `createSet`, `setAdd`, `setRemove`, `setContains`, `setIter`, `setCount` |
| Dicts | `createDict`, `createDictMulti`, `dictPut`, `dictRemove`, `dictGet`, `dictIter`, `dictCount` |
| Sequences | `createSeq`, `seqAppend`, `seqInsertAt`, `seqRemoveAt`, `seqSetAt`, `seqSwap`, `seqGet`, `seqIter`, `seqCount` |
| Derived | `inverseOf`, `inverseCount`, `inverseContains`, `mkIter`, `mkGet`, `mkContains`, `mkCount`, `allInstances` |
| Events | `emitEvent` (durable outbox, atomic with the commit) |
| Commit | `setRequestKey`, `commit` |

Transactions read from a committed snapshot with a read-your-writes
overlay. At `commit()`, every recorded read dependency is validated
against the current authoritative state; anything that moved yields a
conflict **value** and the storage transaction rolls back:

```zig
switch (try tx.commit()) {
    .committed => |info| ...,
    .conflict => |c| {
        // c.kind, c.serial, c.expected_edition, c.found_edition
        // (c.key/rel_id/owner_serial for duplicate_key)
        return retryTheTransaction();
    },
}
```

| `ConflictKind` | Meaning |
| --- | --- |
| `edition_mismatch` | Object edition changed since it was read. |
| `absence_violated` | Object was absent when read, exists at validation. |
| `concurrent_delete` | Object was present when read, since deleted. |
| `collection_conflict` | Collection revision changed. |
| `root_conflict` | Root directory revision changed. |
| `duplicate_key` | Final-state uniqueness failed (unique dict / member key). |
| `reference_conflict` | Incoming-reference set changed since an inverse read. |
| `entry_conflict` | One dictionary entry changed since it was read. |
| `instance_conflict` | Class extent changed since `allInstances`. |

**Idempotency:** attach a `RequestKey` (`client_id`, `request_id`,
monotonic `request_seq`) before commit. If the connection dies after the
durable `COMMIT`, replaying the same key returns the recorded outcome
instead of applying the mutation twice (`lookupOutcome`,
`collectOutcomes`). Two rules govern replay: the commit digest covers
created serials, so a re-executed **create** under the same key can never
digest-match — it is rejected with `DuplicateRequestKey` (never a double
apply; resolve lost responses through `lookupOutcome`, and re-execute only
when the outcome is *absent* — a proven rollback). And digest-matched
replay requires deterministic re-execution: a method embedding wall-clock
at run time can never replay — pass timestamps in the request payload.

Every transaction is bounded (`Limits`): max duration 60 s, 100 k
recorded reads, 10 k staged objects, 16 MiB staged payload, 1 k
server-side cursors — every materializing scan (typed iterators and the
Raw faces the wire uses) charges the same counter — tune via
`OpenOptions.limits`.

## Storage and concurrency model

- One **authority** process opens a database file read-write. Inside the
  process, sessions are serialized by a database mutex; SQLite runs in
  WAL mode with `synchronous=FULL`.
- Other processes/nodes never open the SQLite files — they connect over
  TCP (below). Remote application nodes get the same semantics through
  the authority.
- Serials are allocated from a durable range allocator and never reused;
  restart recovery bumps an authority incarnation so stale caches
  invalidate.

## Remote access

```zig
// authority side
const server = try zom.Server.start(alloc, db, auth_token); // or startOn(alloc, db, token, port)
defer server.stop();
std.debug.print("listening on {d}\n", .{server.port()});

// register server-executed methods (clients send an id + payload, never code):
try server.registerMethod(.{
    .method_id = settle_method_id,
    .run = settleLot, // fn (tx: *zom.Transaction, input: []const u8, out_alloc) ![]const u8
});
```

```zig
// client side
const client = try zom.Client.connect(alloc, "127.0.0.1", port, auth_token);
defer client.close();

var tx = client.begin(.read_write);
_ = try tx.create(class_id, layout_version, payload); // payload-level mirror of Transaction
const result = try tx.read(serial);                   // + readBatch with edition-certificate caching
try tx.commit(.{ .client_id = id, .request_id = rid, .request_seq = seq });
```

- Token-authenticated TCP, protocol version 17 (wire handshake gates
  compatibility, not the zom version string — the per-version history is
  indexed in [CHANGELOG.md](CHANGELOG.md)). v10 put the dynamic
  MEMBERSHIP ops on the wire (spec "Dynamic properties"):
  `tx.dynamicMemberAdd/Remove(serial, property_id, member)` stage the
  ordered op log and `tx.dynamicMemberMembers(serial, property_id)`
  reads the FINAL member set — remote clients can drive dict-typed
  attributes on descriptor-backed classes with the same guarantees
  (has-writes classification, digest coverage, edge-version bumps)
  the embedded face has always had. v11 adds `build_payload`
  (`tx.buildPayload(class_id, .{ .{ .name = ..., .value = ... } })`) —
  the wire face of `Transaction.buildRawPayload`: canonical payload
  bytes are constructed SERVER-side from (name, value) pairs, with the
  same name resolution (dynamic descriptors + relationship ref fields),
  kind validation, and blessed-scalar coercion as setDynamic. Remote
  clients no longer hand-encode canonical bytes to create
  descriptor-class objects. v12 completes the sequence surface:
  `tx.seqAppend(serial, member)` grows a sequence at the next dense
  position (the wire face of `seqAppendRaw` — member resolved inside
  the server's transaction snapshot) and `tx.seqEntries(serial)` reads
  the FINAL merged order (committed + staged, read-your-writes). Until
  v12 only the S4.4 in-place ops (set_at/swap) crossed the wire — a
  remote client could not grow a sequence or read its order at all.
  v13 closes a spec-MUST gap in the change stream: every durable
  change batch now carries `changed_extent_ids` (spec "Distributed
  coherency — Change stream") — the class ids whose extent version
  tokens the commit bumped (instance class AND every walked ancestor).
  `client.getChanges(since)` returns the raw replay (arena-owned); the
  field is advisory for cache purposes (an extent change alone never
  invalidates cached payloads — editions gate those). v14 added
  per-method `max_output_bytes`/`max_duration_ms` descriptor limits;
  v15 added per-request `deadline_ms` (deadlines and cancellation).
  v16 puts the operator REPAIR flow on the wire
  (`client.repairPlan()` dry run, `client.repairApply(waiver)`): the
  plan is regenerated SERVER-side from its own certifier pass (a
  client-submitted plan is never accepted), the backup lands on a
  server-derived path, and both ops are gated by
  `Server.allow_remote_repair` which defaults CLOSED — a remote
  session gets repair powers only when the operator opens the gate.
  Operators drive the same flow without writing Zig via the
  **`zom-repair`** CLI (`plan` dry run, `apply [--no-backup]`; either
  subcommand takes `--json` for machine-readable output — one JSON
  object on stdout, `{"error":...}` with exit 2 on a refused or
  failed request — so scripts can drive the flow and check the exit
  code).
  v17 makes the apply reply a replay-proof: the server-regenerated
  plan's ACTION records ride back in `RepairApplyOutcome.actions` —
  WHAT was applied, not just a count (the CLI prints them).
  v18 adds trace correlation (spec "Diagnostics — Trace
  correlation"): set `client.trace_id` to a non-zero id and every
  outgoing request header carries it; the server logs a
  `wire_request` event per traced request and a `wire_commit` event
  at commit (trace, durable sequence, outcome kind) — the sequence
  in `<db>.events.log` joins an application method's wire calls to
  the commit result the caller saw. Untraced traffic (trace_id 0,
  the default) logs neither event.
  v19 puts the best-effort NOTIFICATION facility (spec
  "Notifications and events — Subscription targets") on the wire:
  `client.subscribeNotifications(.all/.object/.class/.collection/
  .topic)` registers the connection's target and
  `client.pollNotifications(ms)` long-polls its staged hints.
  Overflow degrades to a `resync` indication (the consumer must
  resynchronise), duplicates are permitted, and the subscription
  dies with the connection. The DURABLE change stream
  (`subscribeChanges`/`pollChanges`) is a separate mechanism and
  stays unfiltered — coherency replay must see every batch.
- The client caches reads and validates them by edition certificate
  inside the server's transaction snapshot — stale caches never serve
  authoritative values. Every read (`read`, `readBatch`) carries the
  stored class_id (protocol v6), so subclass instances are
  discriminated by wire value instead of payload decoding. For UI
  paths that must not block on the wire, `client.peekCached(serial)`
  serves the LOCAL cache with no round trip (spec "Explicitly stale
  reads"): it may return a stale or absent entry and must never feed
  writes or integrity decisions — only server-validated reads stage.
  The cache can be bounded (`client.setCacheLimit(n)`) with
  eviction-priority hints (`client.setCacheHint(.hot/.normal/.pinned)`,
  spec "Cache policy hints"): hints are advisory — invalidation always
  prunes regardless of hint, and an evicted entry simply revalidates
  on its next read.
- **Registered server methods** carry the full spec descriptor:
  `transaction_mode` (a `.read_only` method cannot stage writes into
  the caller's transaction — the transaction is aborted if it tries),
  `max_input_bytes` (enforced before the body runs), plus
  input/output schema and authorisation-policy labels. `getSchema()`
  (protocol v8) returns every registered method descriptor **with a
  deterministic `descriptor_hash` pin** over its fields — hold it from
  discovery and compare later: a mismatch means the descriptor changed
  under a stable method id. `registerMethod` rejects duplicate ids
  outright (a re-register used to shadow the first silently), so wire
  clients discover the callable surface and can DETECT it moving.
- **No client callback channel** (spec "Transaction placement", P2
  SHOULD on rejecting client callbacks from server-executed methods):
  the protocol has no operation that lets a method invoke code on the
  calling client — a method body runs server-side in the caller's
  transaction and returns one output blob, so uncontrolled re-entrancy
  is impossible by construction. The only application code the runtime
  invokes is the embedded notification callback, and its delivery rules
  are pinned by test: callbacks run OUTSIDE the writer coordinator and
  never inside the committing transaction (a callback may safely open
  and commit its own separate transaction from within delivery).
- **Server diagnostics over the wire** (protocol v9 `get_status`,
  spec "Diagnostics — Inspection API"): `client.getStatus()` returns
  the authority's runtime counters — transaction
  begun/completed/discarded, durable commits, per-`ConflictKind`
  conflict histogram, commit-latency estimate, object/collection
  access counts, notification backlog and subscriber count, WAL
  checkpoint and freelist status, and migration-shadow rows. The
  embedded `Database.inspect()` exposes the same snapshot plus the
  object/collection/edge/outcome totals. Counters are per-open
  (in-memory); durable history stays in the event log.
- **Ordered change stream:** `subscribeChanges()` → cursor,
  `pollChanges(timeout_ms)` → durable change batches.
- **Event outbox:** events staged with `tx.emitEvent` are persisted
  atomically with the commit and consumed via `readOutbox` /
  `ackOutbox` with per-consumer positions.
- `client.allocateIds(count)` reserves serial ranges client-side;
  `client.thaw`, `client.executeMethod`, roots, collections, inverses,
  dynamic properties — all mirrored over the wire.
- Remote transactions stage **durable outbox events** (`tx.emitEvent` —
  atomic with the commit), seek member-key dictionaries by key
  (`tx.mkGet`/`tx.mkCount`), and `client.getSchema()` discovers the
  registered classes and dynamic-property descriptors — no hardcoded
  property ids on either side (protocol v5).

## Events, notifications, diagnostics

- **Event log** — every decision and apply site is logged to
  `<db path>.events.log` by default (`OpenOptions{ .event_log = .off }`
  or `.path = "..."` to change). A complete debugging trail.
- **Notifications** — best-effort in-process delivery after durability:
  subscribe a callback to `db.notifications`, call `dispatch` from your
  event loop. Kinds: `object_changed`, `object_deleted`,
  `collection_changed`.
- **Certifier** — `db.certify(alloc)` returns a `Report` checking
  derived state against authoritative payloads in **both** directions
  (every stored derived row is reproducible, and every payload's implied
  derived rows exist), including dynamic references.
- **Reachability analysis** — `db.analyzeReachability(alloc, opts)`
  walks the navigation graph from named roots + frozen objects
  (cascade ownership, collection membership, owned-collection slots,
  restrict references) and reports unreachable-object candidates.
  Read-only, event-logged; deletion stays your policy decision.
- **Inspection** — `db.inspect()` reports incarnation, commit sequence,
  schema epoch, serial watermarks, and row counts; `db.backupTo(path)`
  takes a backup.

## Schema migration

Registering classes on reopen is routine (new tables/indexes are created
idempotently; column additions go through `pragma_table_info` + `ALTER`).
For layout changes, build a `MigrationPlan` and either apply it offline
(`db.migrateSchema(plan)`) or prepare it online:
`db.migrationShadowStep(plan, max_rows)` converts rows in batches
against live traffic, then `db.migrationActivate(plan)` switches over.

## Examples

Several applications exercise the surfaces end to end:

**[auction-house](examples/auction-house/)** (`zig build run-auction-house`) —
a live auction in one binary: an embedded authority serving both the wire
protocol and an HTTP live board (`http://127.0.0.1:7910`), with
auctioneer/bidder consoles as remote clients. Optimistic bidding with
conflict retry, auto-increment lot and paddle numbering, member-key
dictionaries, immutable bids, an atomic server-executed settle method,
the live change stream, and restart durability.

**[jukebox](examples/jukebox/)** (`zig build run-jukebox`) — a music
library REPL covering the collection surfaces: persistent sets,
unique/multi dictionaries, ordered sequences with O(1) in-place
`seqSwap`, owned collection-valued properties (a playlist's sequence
dies with it), compound member keys, `allInstances` scans, and the
`certifier`.

**[museum](examples/museum/)** (`zig build run-museum`) — a catalogue
REPL for schema-over-time: single inheritance (base-typed ledgers,
`cast`/`instanceOf`, inherited auto-increment counters), runtime
dynamic properties, the embedded raw payload face, and an
online-prepared migration between two layouts of one class (shadow
batches → atomic activate), plus `Date`/`Decimal` scalars and
`backupTo`.

**[till](examples/till/)** (`zig build run-till`) — a point of sale
for the durability surfaces: request-key idempotency with fault-
injection crash windows (`lookupOutcome` recovery, single-use keys,
collection watermarks), the durable outbox consumed by a separate
shipper process with per-consumer ack positions, session-local and
node-shared transients, the notification feed, and client-side serial
reservation (`allocateIds`).

**[pager](examples/pager/)** (`zig build run-pager`) — the outbox +
notification showcase: raise (create + durable event atomic in one wire
transaction), a `Subscription.topic` subscriber waking the authority,
exactly-once digest replay with per-consumer acks, payload-rewrite
status updates + freeze, duplicate-raise atomicity.

**[dungeon](examples/dungeon/)** (`zig build run-dungeon`) — a tiny
dungeon crawler where the member-key dictionaries index the room graph
(`go north` is one dict seek), take/drop are set-membership moves,
combat is deterministic (stored stats only — replayable under request
keys, no RNG or wall clock), and the quest log is a sequence of frozen
entries: immutable history the runtime itself enforces.

Build them all with `zig build examples`.

## Benchmarks

`zig build bench` runs every workload (latencies in µs); use
`zig build -Doptimize=ReleaseFast bench` for representative numbers:
repeated reads, traversal, independent updates, shared-collection
inserts, in-place sequence storms, member-key updates, cascade deletes,
remote reads, notifications, long readers, migration.

## Testing

```sh
zig build test                         # full suite (Debug) — must pass
zig build -Doptimize=ReleaseSafe test  # must also pass
```

Twenty-three suites under `tests/` cover the acceptance milestones
(P0–P3), collections and sequences, relationships, inheritance,
auto-id/auto-increment, remote parity (embedded vs. wire),
protocol fuzzing, event-log sweeps, and a **generative tester** that
replays random operation sequences against an in-memory reference model
and compares state after every commit.

## Repository layout

```text
src/
  model/        class metadata, registry, canonical codec, scalars, auto-id
  runtime/      Database, Session, schema DDL, migration, entropy, mutex
  storage/      SQLite bindings (vendored amalgamation in vendor/sqlite)
  transaction/  Transaction API + commit pipeline (validate/apply/digest)
  collection/   persistent sets, dictionaries, sequences
  transport/    TCP net, protocol, server, client, change stream
  events/       notification queues
  diagnostics/  event log, certifier
tests/          twenty-three test suites (registered in tests/all.zig)
examples/       auction-house (remote/durability), jukebox (collections), museum (schema over time), till (idempotency/outbox/transients), pager (outbox/topics), dungeon (graph/freeze)
```

The semantic version lives in `src/root.zig` (`zom.version`); wire
compatibility is gated separately by `zom.protocol.protocol_version` —
the per-version history is indexed in [CHANGELOG.md](CHANGELOG.md).

## License

[BSD 3-Clause](LICENSE) — copyright Luke Woollett.
