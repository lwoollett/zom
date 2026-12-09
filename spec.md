# Managed Object Runtime Specification

**Document version:** 1.0 (matches `zom.version` 1.0.0; protocol v19)
**Status:** Implemented specification — the Implementation-status table is the source of truth for what shipped  
**Implementation language:** Zig  
**Working name:** Managed Object Runtime — MOR  
**Primary inspiration:** JADE’s integrated object-management model  
**Compatibility target:** Behavioural concepts, not JADE database formats, APIs, or internal implementation

## Purpose

Implement a runtime in which application objects, persistent storage, relationships, collections, transactions, caches, and distributed access form one coherent system.

The intended developer experience is:

> Define a domain model, create managed objects, manipulate them through transactions, and let the runtime enforce persistence, identity, relationship integrity, and concurrency rules.

This specification defines a proposed implementation. Algorithms, storage layouts, consistency guarantees, and APIs below are **design decisions**, not claims about JADE’s proprietary internals.

### Normative language

- **MUST:** Required for the relevant implementation milestone.
- **SHOULD:** Expected unless an alternative is documented and tested.
- **MAY:** Optional.
- **P0:** Initial correct embedded implementation.
- **P1:** Complete local object-management model.
- **P2:** Distributed runtime.
- **P3:** Advanced platform capabilities.

A milestone MUST NOT advertise guarantees belonging to a later milestone.

## Implementation status

This section is the reconciliation record between this document (v0.1 design) and the
shipped runtime (semantic version in `src/root.zig`; wire compatibility gated separately
by `protocol.protocol_version`). Normative text above is unchanged except where an
inline note marks it; the notes below state what the implementation actually does.

| Area | Spec said | Implementation status |
|---|---|---|
| Protocol envelope & operations | 13 abstract operations (`OpenSession` … `AllInstances`) | All 13 delivered; the wire carries 53 concrete ops at protocol v19 (v2 auto-ids/auto-increment, v3 class-extent scans, v4 blessed scalars + S4.4 in-place sequence ops, v5 durable outbox `emit_event` + keyed member-dictionary seeks + schema metadata, v6 `read_objects` carries the stored `class_id`, v7 full method descriptors + wire discovery, v8 per-descriptor hash pin + duplicate-id rejection, v9 `get_status` diagnostics, v10 dynamic membership ops on the wire, v11 `build_payload` — server-side canonical payload construction from (name, value) pairs, the wire face of `Transaction.buildRawPayload`; v12 `seq_append`/`seq_entries`; v13 the change batch carries `changed_extent_ids` — the spec's Change-stream MUST list is now written in full; v14 method descriptors carry `max_output_bytes`/`max_duration_ms`; v15 the request header carries `deadline_ms` — the spec's "Deadlines and cancellation" envelope requirement; v16 `repair_plan`/`repair_apply` — the Repairs operator flow crosses the wire, server-replanned and gate-gated; v17 `repair_apply`'s reply echoes the server-regenerated plan's ACTION records — the replay-proof shows WHAT was applied, not just a count; v18 the request header carries `trace_id` — the spec's Trace-correlation envelope requirement; v19 `subscribe_notifications`/`poll_notifications` — the Subscription-targets union crosses the wire). "StageMutations" is realised as individual stage ops; "ReadCollectionRange" as the set/dict/mk entry + seek ops. Authentication precedes object access exactly as the envelope requires: `open_session` carries a 16-byte token checked against the authority's token; every subsequent request on that connection must echo the connection-bound session id (mismatch → `permission_denied`), plus db_id and incarnation cross-checks. |
| Subscription targets (P2 SHOULD) | object, class, collection, named topic | All four implemented (`Subscription` union: `.all` / `.object` / `.class` / `.collection` / `.topic`); resync bypasses every filter by design. Wire surface since protocol v19 (`subscribe_notifications`/`poll_notifications`): a remote consumer registers the connection's target and long-polls its staged hints; overflow degrades to `resync`, duplicates permitted. The DURABLE change stream (`subscribe_changes`/`poll_changes`) stays unfiltered — coherency replay must see every batch (INV-08). |
| Delivery rules | callbacks outside the coordinator, not inside the committing transaction | Pinned by test; the runtime's only invoked application code is the embedded notification callback. There is no client callback channel: the wire protocol has no operation that lets a method body invoke code on the calling client, so the re-entrancy SHOULD below is satisfied by construction. |
| Server execution descriptor | six descriptor fields | All six exist. `transaction_mode` (`.read_only`/`.read_write`) and `resource_limits.max_input_bytes` are enforced in dispatch; `input_schema`/`output_schema`/`authorisation_policy` are descriptive labels only — no P2 schema or authorisation language exists. get_metadata advertises every descriptor with a hash pin so a changed-under-stable-id descriptor is detectable. |
| Cache policy hints | thaw "requires an explicit protocol" | Freeze/thaw are explicit wire operations (freeze_object/thaw_object); `flag_immutable` rejects mutation. Volatile/stable hints are implemented as CLIENT eviction-priority hints (`CacheHint`: hot/normal/pinned + a bounded `cache_limit` with LRU-within-priority eviction) — advisory only: an evicted entry is a future revalidating miss, invalidation never honours the hint, and correctness never assumes pinned objects never change. |
| Conditional relationships (P3 MAY) | conditional inverse membership | Implemented: `relationship.condition` (property-equality, satisfying every "Initial conditions MUST" bullet), evaluated at commit apply, member-key indexing, restart rebuild, inverse reads, and certified both directions. |
| Database copies and restores | two restore modes MUST be distinguished | Both exist: recovery restore = backup-then-overwrite (T-29, new incarnation on restart); fork/clone = `Database.forkTo` (VACUUM INTO copy + fresh database identity + payload reference rebase via `codec.rebaseReferences`; clone is an independent lineage — source refs fail `WrongDatabase` in it). |
| Dynamic properties (P3 MAY) | runtime-added fields | Implemented beyond the MAY: `tx.getDynamic`/`tx.setDynamic` + wire ops, plus dynamic membership ops (`dynamicMemberAdd`/`Remove`) used by the Jade schema interpreter; dynamic ops are first-class mutation classes (counted in `has_writes`, digested, applied, version-bumped). Protocol v10 puts the membership ops on the wire (`dynamic_member_add`/`remove`/`members`); protocol v11 adds `build_payload` — `RemoteTxn.buildPayload` builds canonical payloads from (name, value) pairs server-side (the wire face of `Transaction.buildRawPayload`), so a remote transaction creates descriptor-class objects without hand-encoding bytes. |
| Inspection API (P1 MUST) | eleven inspection points | `Database.inspect()` exposes ALL eleven points: authority state, epochs, object/collection/edge/outcome counts, per-open transaction begun/completed/discarded counters, snapshot position, object/collection access counts, commit-latency estimate + per-`ConflictKind` conflict histogram, notification backlog/subscribers, WAL checkpoint + freelist status, migration-shadow state; the wire `get_status` op (protocol v9) serves the same snapshot remotely. |
| Resource controls | lifetime, read-set, staged-byte, cursor limits | `Limits` enforces max_duration_ms, max_reads, max_staged_objects, max_staged_bytes, max_cascade (the deletion planner's expansion budget), and max_iterators per transaction; the wire adds per-method `max_input_bytes` and a 1 MiB frame cap, plus protocol v14 per-method `max_output_bytes` and `max_duration_ms` on registered methods (response size and server-execution time — enforced in execute_method, hash-pinned, discoverable via get_metadata), and protocol v15 per-request `deadline_ms` in the request header (refused at dispatch entry when already expired; bounds the poll_changes long-poll and the execute_method bracket — the "Deadlines and cancellation" envelope requirement). `max_iterators` is the cursor-count limit: every materializing scan face (typed `setIter`/`dictIter`/`seqIter`/`mkIter`/`inverseOf`/`allInstances` and the Raw wire faces `setMembersRaw`/`seqMembersRaw`/`dictIterRaw`/`mkIterRaw`/`inverseOfRaw`) charges one shared per-transaction counter; point lookups (`mk_get`, `dict_get`, `set_contains`, reads) are covered by `max_reads` instead. The Raw dict faces enforce `max_key_len` at the stage/seek site (`KeyTooLong` → wire `invalid_argument`), so an oversized remote key can never commit and poison later scans. |

Conformance audit 2026-12-05: the acceptance-test band (T-01..T-34) was verified
programmatically — every ID is referenced by at least one test in `tests/`, and
the S4 arc now HAS spec sections (S4.2 compound/reference member keys, S4.3
blessed scalar kinds, S4.4 in-place sequence operations) rather than living only
in the README. Repair mode is Implemented as of commit a737ba7 (see the Repairs
section). Also reconciled since the first audit: the SCM subsystem has a spec
section (below "Dynamic properties"), the milestone exit-criteria carry a
reconciliation note mapping them onto the protocol-versioning scheme (both
2026-12-05, tranche 3), and the Resource-controls nine-point MUST list is
implemented in full (2026-12-06, tranche 4: `Limits.max_cascade` replaces the
hard-coded cascade constant; protocol v14 descriptor limits `max_output_bytes`
and `max_duration_ms` close the response-size and server-execution-time rows).
The last divergence — per-request wire deadlines — closed with protocol v15
(`deadline_ms` in the request header: dispatch-entry refusal, long-poll bound,
method-bracket fold; see the Protocol-envelope row). The Repairs section's
remaining nuance — a library-only operator flow — closed with protocol v16
(`repair_plan`/`repair_apply`, server-replan + server-side gate; see the
Repairs note); the apply reply's plan echo (v17) closes the follow-up
replay-proof nuance — an operator auditing an apply sees the exact ACTION
records the server's regenerated plan took, without a second round trip.
The Trace-correlation SHOULD closed with protocol v18: the request
header carries a client-chosen `trace_id` (0 = untraced, the default;
`Client.trace_id` stamps every outgoing request of a traced span, the
same per-session stamping as `deadline_ms`), the server appends a
`wire_request` event (trace, op, request_id, status) per traced
request, and `commit_transaction` appends `wire_commit` (trace, seq,
outcome) whose committed `seq=` is the join key back to the
caller-visible reply — pinned end-to-end by
`tests/trace_correlation_test.zig`. `execute_method` joins the same
trace id: a traced call logs `method_run` at entry and `method_ok` on
success, and every `method_reject` (mode, input limit, duration,
output limit, staged-writes) carries `trace=` — an application
method connects to its wire call, its rejections, and its commit
under one id (same test suite).

Re-audit 2026-12-08 (conformance pass tranche 5): the acceptance band
was re-verified programmatically — T-01..T-34 are ALL referenced by
tests on this tree (34/34), the generative tester runs five seeds in
Debug AND ReleaseSafe, and every `zig build bench` workload runs to
completion (the December bench sweep found and fixed a silently-dead
contention loop; CI's bench-smoke job now guards this). The P2
Subscription-targets SHOULD closed with protocol v19
(`subscribe_notifications`/`poll_notifications`; the durable change
stream stays unfiltered per INV-08). No remaining "embedded surface
only" divergences are recorded; the milestone reconciliation note's
protocol-version reference is kept current (see "Implementation
milestones"). Remaining pre-1.0 candidates are decisions, not gaps:
the 1.0 tag itself and any P3 Optional rows left unimplemented
(replication/CDC adapters) stay explicitly out of scope for 1.0.

## Design boundaries

### Starting assumptions

| Area | Decision |
|---|---|
| Application integration | Zig library first; daemon and client library later |
| Database authority | One authoritative writer coordinator per database |
| Storage | Existing transactional engine initially |
| Reference backend | SQLite in WAL mode |
| Persistent object access | Typed handles and explicit runtime calls |
| Transaction model | Snapshot reads with serializable optimistic validation |
| Relationship maintenance | Runtime-managed and transactionally atomic |
| Object lifetime | Persistent, process-local transient, node-shared transient |
| Distribution | Remote access to one authoritative database |
| Initial deployment | Linux, with portability maintained at subsystem boundaries |
| Compatibility | No requirement to open existing JADE databases |
| Language implementation | No Zig compiler fork |

Using an existing storage engine is deliberate: the initial project should implement **object-management semantics**, not simultaneously invent a page manager, B-tree implementation, WAL, and recovery system.

SQLite supports concurrent readers but only one writer at a time; its WAL mode also requires database-file access to remain on the same host, rather than through a network filesystem.[SQLite isolation](https://sqlite.org/isolation.html) [SQLite WAL](https://www.sqlite.org//wal.html)

Remote application nodes MUST therefore communicate with the MOR authority, not open its SQLite files.

### Initial non-goals

- JADE source compatibility.
- JADE database-file compatibility.
- Transparent persistence of arbitrary Zig structs.
- Automatic interception of `object.field = value`.
- Arbitrary distributed transactions.
- Multi-primary writes.
- Automatic sharding.
- An IDE or visual GUI framework.
- A general-purpose query optimiser.
- Hot replacement of arbitrary compiled Zig code.
- A tracing garbage collector for the application heap.
- Automatic persistence of operating-system resources.

## Capability roadmap

| Capability | P0 | P1 | P2 | P3 |
|---|---:|---:|---:|---:|
| Stable object identity | Required | | | |
| Persistent objects | Required | | | |
| Process-local transients | Required | | | |
| Typed references | Required | | | |
| Transactions and recovery | Required | | | |
| Object editions | Required | | | |
| Basic persistent sets/dictionaries | Required | | | |
| Automatic inverses | Delivered | Required | declared relationships maintain inverses automatically (`RelationshipDesc`) | |
| Automatic member-key maintenance | Delivered | Required | member-key dictionaries maintained from relationship edges (`mk` ops) | |
| Ownership and cascading deletion | Delivered | Required | restrict / nullify / cascade policies with ownership-cycle rejection | |
| Deferred collection persistence | Decided against | Required | intentional non-goal: digest rule 1 forbids coalescing, so every collection op is a durable mutation (AGENTS.md "No coalescing") | |
| Shared transients | Delivered | Required | node-shared transients with get/set field access (`getSharedTransient`) | |
| Metadata inspection and certification | Delivered | Required | `inspect()` introspection + logical certifier (`certify`) | |
| Offline schema migration | | Required | | |
| Remote object access | | | Required | |
| Node caches and invalidation | | | Required | |
| Notifications | | | Required | |
| Registered server execution | | | Required | |
| Conditional inverses | | | | Required |
| Advanced cache policies | | | | Required |
| Dynamic properties | | | | Required |
| Online migration preparation | | | | Required |
| Replication and CDC integrations | | | | Optional |

## Architecture

### Logical components

```text
Application
    |
Generated model API
    |
Session / transaction / managed references
    |
Object Manager
    +-- Metadata registry
    +-- Object identity and lifecycle
    +-- Transaction coordinator
    +-- Relationship planner
    +-- Collection manager
    +-- Object cache
    +-- Notification/outbox manager
    +-- Diagnostics and certifier
    |
Transactional storage interface
    |
SQLite reference backend
```

P2 adds a transport boundary:

```text
Application node                         Database authority
----------------                         ------------------
Generated model API
Client Object Manager
Node object cache
Session / transaction proxy
        |
        +---------- authenticated RPC --> Server Object Manager
                                          Transaction coordinator
                                          Relationship planner
                                          Storage backend
```

Embedded and remote modes MUST expose the same application-level semantics.

Network failures may add failure modes, but MUST NOT silently weaken transaction isolation or relationship integrity.

### Runtime entities

| Entity | Responsibility |
|---|---|
| Database | Durable identity namespace, catalogue, objects, collections, commit history |
| Authority | Owns database coordination and accepts commits |
| Node | Runtime instance with a cache and shared-transient namespace |
| Session | Authenticated application context and process-local transient namespace |
| Transaction | Snapshot, read dependencies, staged changes, resource budget |
| Schema | Versioned logical model and stable metadata identifiers |

A session MUST NOT implicitly mean an OS thread.

Sessions and transactions MUST have documented thread-affinity or
synchronisation rules. P0 transactions SHOULD be single-thread-affine.

zom's concrete contract (embedded slice):

- One `Database` MAY be shared across threads; commits and serial /
  auto-increment allocation serialise on the database's writer mutex.
- `Session.begin` MAY be called concurrently from any number of threads
  on one `Session`: each transaction opens a private snapshot connection
  and arena and touches no mutable session state. Session-local
  transient methods (`createTransient`, transient reads) are NOT
  synchronised: use one session per thread for transients.
- A `Transaction` (and any view, iterator, or slice it produced) is
  single-thread-affine: it MUST NOT cross threads.
- A `Session` / `Database` MUST NOT be destroyed while transactions
  begun from it are live.
- Application-level read-modify-write invariants across transactions are
  NOT protected by the runtime: serialise them (a `zom.Mutex`) or rely on
  optimistic conflicts and retry.

## Fundamental invariants

The following are non-negotiable.

| ID | Invariant |
|---|---|
| INV-01 | Persistent identity never depends on a memory address |
| INV-02 | An allocated persistent identity is never reassigned to another object |
| INV-03 | Persistent mutation occurs only through an active write transaction |
| INV-04 | Uncommitted changes are invisible to other transactions |
| INV-05 | Object changes, inverse changes, index changes, and deletion effects commit atomically |
| INV-06 | A successful write commit is durable under the configured durability contract |
| INV-07 | Cache eviction never deletes a persistent object |
| INV-08 | Cache invalidation never mutates a value already returned to application code |
| INV-09 | Relationship-derived state is reproducible from authoritative model state |
| INV-10 | Failed validation leaves no partial persistent changes |
| INV-11 | Durable records contain no process-local pointers |
| INV-12 | Schema and field identifiers remain stable across renames |
| INV-13 | A network timeout is not interpreted as proof of rollback |
| INV-14 | Persistent objects cannot reference transient objects |
| INV-15 | Read-only transactions participate in consistency validation |
| INV-16 | Every supported access path records the dependencies needed to validate its results |

INV-16 includes failed lookups, empty ranges, collection counts, and class enumeration—not only objects that happened to be returned.

## Object identity

### Persistent identifiers

Use a database-qualified identifier:

```zig
pub const Oid = struct {
    database_id:  [secure.jadeworld](https://secure.jadeworld.com/developer-centre/JADE2025/Docs/DotNetDev.pdf)u8,
    serial: u64,
};
```

This is an in-memory representation, not a persisted ABI.

Requirements:

- `database_id` identifies the database lineage.
- `serial` is allocated monotonically.
- Serial values MUST NOT be reused after deletion or rollback.
- Equality compares both components.
- Class identity MUST be stored in object metadata, not encoded into a mutable memory address.
- Cross-database references MUST be rejected in the initial implementation.
- An absent reference MUST use an optional value rather than a magic valid OID.

### Allocation

The authority MUST allocate identifiers.

To avoid a durable write for every allocation, it MAY reserve serial ranges:

1. Acquire the writer coordinator.
2. Read the durable allocation high-water mark.
3. Persist a higher high-water mark.
4. Commit that reservation durably.
5. Allocate from the reserved range in memory.

Unused reserved identifiers may be lost after a crash. They MUST NOT be reused.

Aborting object creation invalidates the object but does not return its identifier to the allocator.

### Handles

Application code MUST hold typed handles, not persistent-object pointers.

Conceptual interface:

```zig
pub fn Ref(comptime T: type) type {
    return struct {
        oid: Oid,
    };
}
```

A handle:

- Does not keep an object in cache.
- Does not prove the object exists.
- Does not bypass authorisation.
- Does not contain an authoritative object edition.
- Can outlive the transaction that produced it.
- MUST be checked against the registered runtime class when dereferenced.

A `Ref(Base)` MAY resolve to a registered subtype. A `Ref(Unrelated)` MUST fail.

### Database copies and restores

Two restore modes MUST be distinguished:

- **Recovery restore:** Preserves database identity, but starts a new authority incarnation and invalidates old sessions.
- **Fork/clone:** Creates a new database identity and rewrites internal database-qualified references.

> [Implemented 2026-12-09] Recovery restore is the documented
> backup-then-overwrite flow (T-29: `backupTo` produces the coherent copy;
> restoring is replacing the database file, which restarts the authority
> with a new incarnation and invalidates old sessions). Fork/clone is
> `Database.forkTo`: a `VACUUM INTO` snapshot of the live authority, then
> a transactional rewrite of the COPY only — a fresh 128-bit database
> identity in `meta`, and every reference-valued property in every object
> payload rebased to it (`codec.rebaseReferences`; references are the only
> database-qualified durable state, all other tables store bare serials).
> Serials, editions, derived tables and change history carry over
> unchanged; the clone's Oids are the source's serials under the new
> identity, a source-lineage ref fails with `WrongDatabase` in the clone,
> and the source keeps committing uninterrupted (pinned by the
> "forkTo clones with a NEW identity" test in `tests/p1_completion_test.zig`).

Two writable authorities MUST NOT serve the same database lineage concurrently without an explicit replication/fencing protocol.

## Object lifetime

### Persistent objects

Persistent objects:

- Survive process termination.
- Participate in durable transactions.
- May reference persistent objects in the same database.
- Are deleted explicitly or through configured ownership rules.
- Are not deleted merely because they are unreachable from application variables.

### Class-extent enumeration (`allInstances`)

Enumerating the instances of a class MUST NOT require a member-key
dictionary, collection, or any schema shape dictated by the query.

`allInstances(T)` returns every live instance of `T` — including
instances of REGISTERED subclasses (the base-typed extent) — in
deterministic serial order, merged with the reading transaction's staged
creations and minus its staged deletions. Unregistered subclasses are
invisible to a base-typed extent.

The read records a dependency on the class-extent version token of `T`
(the committed value at the transaction's snapshot). Every commit that
creates or deletes an instance of a class MUST bump that class's token
AND every registered ancestor's token in the same commit; an unchanged
token at validation time proves the extent unchanged. Concurrent
instance creation/deletion conflicts the scanning transaction with
`instance_conflict` (a VALUE, never an error). Updates that do not change
membership MUST NOT bump the token.

The wire surface mirrors this as `AllInstances` (class id in, serial list
out) with the same server-side dependency recording.

### Process-local transients

Process-local transients:

- Belong to a session.
- Do not enter durable storage.
- Are destroyed when the session closes.
- May reference persistent objects and objects within their own permitted transient scope.
- MUST NOT become visible to another session accidentally.

Explicit destruction SHOULD be available to avoid retaining temporary working populations for an entire long-running session.

### Node-shared transients

Node-shared transients:

- Belong to one runtime node.
- Are visible to authorised sessions within that node.
- Use a local transactional coordinator.
- Are lost when the node terminates.
- MUST NOT reference session-local transients.
- MUST NOT be represented as persistent OIDs.

### Reference compatibility

| Source | Persistent target | Same-session transient | Same-node shared transient |
|---|---:|---:|---:|
| Persistent | Allowed | Forbidden | Forbidden |
| Session transient | Allowed | Allowed | Allowed |
| Node-shared transient | Allowed | Forbidden | Allowed |

Other-session and other-node transient references are forbidden.

### Transaction domains

Persistent transactions and shared-transient transactions are separate domains.

P1 MUST reject a request that attempts to atomically mutate both domains.

The runtime MUST NOT imply atomicity between a durable database commit and a later in-memory update.

## Metadata and schema registry

### Stable identifiers

Every schema, class, property, relationship, and index MUST have an explicit stable identifier.

Identifiers MUST NOT be derived solely from:

- Zig type names.
- Source file paths.
- Declaration order.
- Struct field offsets.
- A compiler’s internal representation.

Names are presentation metadata. Identifiers define persistent meaning.

#### Opt-in derived identifiers (`auto_ids` — INV-12 relaxation)

A class MAY declare `auto_ids = true` in its `zom` decl. Under that
opt-in, the explicit-identifier requirement above is relaxed for that
class only:

- an omitted `class_id` is derived as `auto_id.hash64(@typeName(T))`;
- every struct field becomes a property with
  `auto_id.hash32(field_name)` unless its id is overridden in
  `property_ids` (which then acts as a partial-override/collision
  hatch);
- an omitted relationship `.id` is derived as
  `auto_id.hash32(@typeName(T) ++ "." ++ field_name)` — relationship
  ids are global, so the source class name scopes the field name.

Derivation is deterministic and comptime-only: zom's own FNV-1a 64 with
a splitmix64 finalizer (`zom.auto_id`), pinned by golden-vector tests —
never `std.hash`, whose implementation may change across Zig releases
and silently renumber databases. Derived ids are constrained to the
positive signed-64-bit range (the storage-safe discipline for every
persisted u64 id). Explicit values always win, and a subclass RETAINS
inherited property ids however they were assigned.

The trade: under `auto_ids`, renaming a class or field CHANGES its
derived id. A rename is therefore a schema change — bump
`layout_version`; unknown properties decode as default. Classes
without `auto_ids` behave byte-identically to the explicit-only rules
above.

### Class descriptors

Each class descriptor MUST contain:

```text
class_id
schema_id
display_name
base_class_id, if any
layout_version
properties[]
relationships[]
indexes[]
registered_methods[]
allocation_limits
```

### Property descriptors

Each property MUST define:

```text
property_id
display_name
value_kind
optional
default_value
reference_target, if applicable
relationship_id, if applicable
read/write permissions
validation constraints
```

P0 value kinds SHOULD include:

- Boolean.
- Signed and unsigned fixed-width integers.
- Floating point.
- UTF-8 string.
- Byte string.
- Enumeration with stable numeric tags.
- Optional value.
- Persistent reference.
- Embedded value record.

Collection properties refer to managed collection objects rather than embedding an unbounded array in the owner record.

### Blessed scalar kinds (S4.3)

Fixed-point decimals and civil time are codec-native property kinds with
ONE canonical mapping for JADE ports:

- `zom.Decimal` — `units: i64` in the declaration's scale (a per-field
  convention, documented at the field; `Decimal[3,1]` stores tenths).
  Formatting is explicit-scale (`format(2, buf)` → "N.nn", truncation
  semantics).
- `zom.Date` / `zom.Time` / `zom.TimeStamp` — `millis: i64` (UTC
  midnight of the date / ms since UTC midnight / epoch ms) with
  ISO-formatting helpers.

Codec tags `decimal=7, date=8, time=9, timestamp=10` (8-byte
little-endian payloads); dynamic properties carry kinds 6–9 over the
wire (protocol v4). These kinds are NOT eligible as member-key or
collection-key fields (keys stay i64/u64/text/ref-serial).

### In-place sequence operations (S4.4)

`seqSetAt(seq, position, member)` replaces the member at a position and
`seqSwap(seq, a, b)` exchanges two positions — constant staged-op
count, no shifting of other entries (the dealer rebuild-shuffle becomes
a fallback pattern). Raw variants carry the wire ops `seq_set_at=38`
and `seq_swap=39` (protocol v4). Insert/remove keep their shifting
semantics and linear staged-op cost.

### Compile-time and runtime metadata

Generated Zig APIs MAY use compile-time reflection. Runtime metadata MUST be an ordinary data representation that inspectors, migration tools, and servers can read without recovering Zig compiler types.

Zig types are compile-time values, so dynamically registering a runtime class must not be confused with constructing a new native Zig type at runtime. [ziglang](https://ziglang.org/documentation/0.17.0/)

### Inheritance

P1 supports single inheritance.

Requirements:

- Base properties retain their identifiers.
- A subtype may add properties.
- Casting checks the registered class hierarchy.
- Property identifiers cannot be shadowed with incompatible meaning.
- Changing an existing object’s class is forbidden initially.
- Native Zig struct embedding MUST NOT define the persistent inheritance ABI.

Implemented semantics:

- A subclass declares `.inherits = Parent` in its `zom` decl and
  redeclares inherited FIELDS with the parent's types (Zig has no field
  inheritance); the redeclaration is validated at compile time against
  the parent chain, as are property-id collisions and class-id reuse.
- The parent must be registered before the subclass
  (`ParentNotRegistered` otherwise).
- Base-typed reads (`get`, roots, relationship member dictionaries,
  inverses) accept instances of the declared class or any subclass;
  payload decoding is property-id keyed, so subclass properties are
  simply invisible to base-typed reads.
- A base-typed WRITE of an inherited property on a subclass instance
  splices the property bytes into the actual payload — it must never
  decode as the base class and re-encode (that would drop subclass
  properties, a class change by stealth).
- Inherited relationships are implicit: the declaring ancestor owns the
  relationship id, and subclass instances join its inverse and
  member-key dictionaries (one dictionary per relationship, spanning
  subclasses). A subclass redeclaring an inherited relationship is a
  compile error.
- Casting: `ref.upcast(Parent)` is compile-time checked;
  `tx.cast(ref, Sub)` / `tx.instanceOf(ref, T)` check the registered
  hierarchy at runtime.
- Raw updates (`updateRaw`) must name the object's OWN class exactly —
  the class-change guard.

Schema-layer method extensions can be added later through a method registry. They do not require rewriting existing object records.

## Auto-increment properties

A class MAY declare auto-increment properties in its `zom` decl:

```zig
.auto_increment = .{
    .lot_no = .{ .per = .house },  // per-owner scope (a Ref field)
    .order_no = .{},               // per-(class, property) global scope
},
```

Semantics:

- Eligible fields: `i64` / `u64` declared properties. Inherited auto
  properties are implicit (the declaring ancestor owns the counter
  identity, so base and subclass creates share one counter); redeclaring
  one in a subclass is a compile error.
- **Assignment at create time.** Value 0 in the create payload means
  "assign me": the value is allocated and staged before encoding, so
  embedded reads observe it immediately (read-your-writes). Raw-path
  creates (`createRaw`) splice the same canonical bytes; an absent
  payload property counts as 0.
- **Never reused.** Allocation is strictly monotone per scope starting
  at 1, mirroring serial reservation: durable range reservations in
  `auto_id_counters` advance BEFORE values are handed out, so aborts,
  rollbacks, and crashes can lose only unissued gaps, never reissue.
  Counter identity is (declaring class id, property id, owner serial);
  owner serial 0 is the global scope. Owner serials are never reused
  (INV-02), so scoped identities are stable forever. Moving the scope
  reference later is legal; the value keeps its original allocation
  (unique member-key constraints remain the backstop).
- **Explicit imports.** A non-zero value at create is accepted verbatim
  and advances the counter's durable high-water mark BEFORE staging —
  crash-safe, never reissued. This is the migration path for
  pre-existing manually-numbered data, alongside the explicit
  `primeAutoIdCounter` helper. Negative `i64` imports pass through
  untouched (they sit below any counter range).
- **Immutable after create.** Any subsequent change is a deterministic
  error (`AutoIdImmutable`), not a conflict: typed writes to an auto
  property are rejected outright; raw updates (`updateRaw`) are judged
  by the final payload (an unchanged value passes).
- A `per` scope reference that is null at create is the deterministic
  error `AutoIdScopeRequired`.
- Assigned values are ordinary payload bytes: idempotency digests cover
  them for free, allocation is allocator state (not a data read — no
  read-dependency changes), and nothing new is derivable state, so the
  certifier is unaffected.

## Zig integration

### Managed access

The public API MUST make operations with persistence, allocation, validation, or I/O effects explicit.

Conceptual example:

```zig
var tx = try session.begin(.read_write);
defer tx.deinit();

const customer = try tx.create(Customer, .{
    .name = "Acme",
});

const order = try tx.create(Order, .{
    .order_number = 1001,
    .customer = customer,
});

try tx.set(order, .status, .approved);

const result = try tx.commit();
```

This is an API design sketch, not a claim of compilable implementation.

Generated accessors SHOULD provide compile-time checking of property names and value types.

### No mutable persistent pointers

The supported API MUST NOT return `*T` pointing directly into authoritative persistent state.

Otherwise this would bypass:

- Dirty tracking.
- Inverse maintenance.
- Index maintenance.
- Validation.
- Authorisation.
- Transaction rollback.

Read operations SHOULD return one of:

- A scalar value.
- A copied immutable snapshot.
- An explicitly scoped immutable view.
- A typed managed reference.

P0 SHOULD prefer copied values over borrowed views.

### Memory ownership

All APIs returning allocated values MUST document the allocator and release responsibility.

Zig requires explicit memory-management discipline; allocation failure must be handled rather than assumed impossible. [ziglang](https://ziglang.org/intro/overview/)

Recommended ownership model:

| Allocation | Owner |
|---|---|
| Transaction overlay | Transaction arena |
| Decoded cache entry | Node cache allocator |
| Session transients | Session allocator |
| Shared transients | Node allocator |
| Returned owned snapshot | Caller-provided allocator |
| RPC frame | Request/response scope |

A transaction ending MUST invalidate transaction-owned views.

Because this is not enforced by a borrow checker, unsafe escape paths MUST be isolated and prominently documented.

## Storage model

### Reference backend

P0 SHOULD use one SQLite database containing all atomic state.

Conceptual tables:

| Table | Contents |
|---|---|
| `database_meta` | Database identity, commit sequence, allocation high-water mark |
| `schema_catalog` | Versioned descriptors |
| `objects` | OID, class, edition, layout version, encoded payload |
| `collections` | Collection identity, descriptor, revision |
| `collection_entries` | Ordered keys and member identifiers |
| `reference_edges` | Authoritative incoming/outgoing strong-reference inventory |
| `class_extents` | Class enumeration membership |
| `dependency_versions` | Collection, extent, and catalogue validation tokens |
| `commit_outcomes` | Durable idempotency results |
| `change_batches` | Ordered committed mutation descriptions |
| `outbox` | Optional durable application events |

These are logical structures. They do not require one SQL table per application class.

### Object records

Every persisted object record MUST include:

```text
format_version
oid
class_id
layout_version
edition
flags
payload_length
payload
```

Field payloads SHOULD use stable property identifiers.

Encoding requirements:

- Explicit byte order.
- Explicit lengths.
- Bounded decoding.
- Unknown-field handling defined by format version.
- No direct `memcpy` of a native struct into durable storage.
- No allocator state, function pointers, mutexes, file descriptors, or raw addresses.
- Canonical encoding where values affect equality or index ordering.

### Durability configuration

The reference backend SHOULD use WAL mode with `synchronous=FULL`; SQLite documents that FULL adds a WAL synchronisation on each commit, while NORMAL can lose recent transactions after power loss.[SQLite WAL](https://www.sqlite.org//wal.html)

The durability contract MUST state assumptions about the filesystem, storage device, and correct implementation of synchronisation calls.

The project MUST pin a supported backend version and maintain a dependency-update policy. It MUST NOT rely on an arbitrary system SQLite version without checking it.

### Backend abstraction

The storage interface MUST provide:

```text
open_snapshot()
read_object(snapshot, oid)
read_collection(snapshot, collection_id, range)
read_dependency(snapshot, token)
begin_atomic_write()
validate_dependencies(write_tx, read_set)
apply_mutations(write_tx, mutation_batch)
persist_outcome(write_tx, outcome)
commit_atomic_write()
rollback_atomic_write()
backup()
integrity_check()
```

A backend that cannot implement these guarantees MUST NOT be presented as interchangeable.

## Transaction semantics

### Required guarantee

P0 MUST provide:

> Snapshot-based reads, read-your-writes, and serializable validation at successful commit.

Both read-only and read-write transactions MUST validate.

Before validation succeeds, application results are tentative. Irreversible external effects MUST NOT be performed on the assumption that a transaction will commit.

### Snapshot establishment

At transaction begin:

1. Open a storage read transaction.
2. Perform a read that establishes its snapshot.
3. Read the database commit sequence and schema epoch within that snapshot.
4. Record them as `snapshot_seq` and `schema_epoch`.

With the SQLite backend, the snapshot remains tied to that read connection.

The transaction MUST NOT assemble its initial view from unrelated current-state reads.

### Read set

Every authoritative read MUST record a validation dependency.

| Operation | Dependency |
|---|---|
| Read object | OID and edition |
| Missing object lookup | Absence of that OID |
| Read collection entry | Collection revision, initially |
| Empty collection/range query | Collection revision |
| Collection count | Collection revision |
| Enumerate class | Relevant class-extent revision |
| Named root lookup | Root-directory revision |
| Metadata lookup | Schema epoch or descriptor revision |

P0/P1 SHOULD use coarse collection revisions. This may cause unnecessary aborts, but avoids incorrect predicate handling.

### Write set

Writes are staged privately.

The write set contains:

```text
created_objects
updated_objects
deleted_objects
relationship_deltas
collection_deltas
reference_edge_deltas
extent_deltas
application_events
```

Updating an existing object MUST establish its base edition, even if application code did not explicitly read it first.

### Read-your-writes

Reads MUST combine:

```text
snapshot state
+ transaction object overlay
+ transaction collection overlay
- staged deletions
```

An object created in a transaction MUST be immediately readable in that transaction.

A deleted object MUST be immediately unavailable within that transaction.

## Commit protocol

### Coordinator

P0 uses a single writer coordinator.

Application transactions may execute concurrently, but durable commit processing is serialised.

The coordinator MUST NOT be held while:

- Calling arbitrary application code.
- Performing remote HTTP requests.
- Waiting for user input.
- Delivering callbacks.
- Running unbounded computation.

### Commit algorithm

```text
1. Confirm transaction is active and within resource limits.
2. Finalise the transaction-local relationship and collection plan.
3. Acquire writer coordinator.
4. Begin a fresh storage write transaction.
5. Check idempotency key and request digest.
6. Validate schema epoch.
7. Validate all point-read dependencies.
8. Validate collection, extent, root, and metadata dependencies.
9. Validate uniqueness and reference constraints.
10. Allocate next commit sequence.
11. Apply objects, references, collections, and extents.
12. Persist change batch and durable outbox records.
13. Persist successful commit outcome.
14. Commit storage transaction durably.
15. Release writer coordinator.
16. Publish cache invalidations and wake event delivery.
17. Return committed result.
```

The earlier read snapshot MUST NOT be upgraded into a writer and assumed current. Validation operates against a fresh write transaction.

All state in steps 11–13 MUST be committed in one storage transaction.

### Validation failure

A dependency mismatch MUST:

- Abort the proposed commit.
- Leave durable application state unchanged.
- Return a structured conflict.
- Require a fresh transaction for retry.

The runtime MUST NOT silently rerun application code.

### Read-only commits

Read-only transactions acquire the coordinator briefly and validate their dependencies against current committed state.

If validation succeeds, they commit logically without creating a new application commit sequence.

If validation fails, their results MUST NOT be advertised as a successfully validated consistent read.

### Example: write skew

Initial state:

```text
doctor A is on call
doctor B is on call
```

Transaction X reads both and disables A. Transaction Y reads both and disables B.

After X commits, Y’s read dependency on A no longer matches.

Y MUST abort even though X and Y modified different objects.

## Commit outcomes and retries

### Outcome representation

Commit MUST distinguish:

```text
committed:
    commit_sequence
    transaction_id
    result_metadata

aborted:
    reason
    conflict_details

unknown:
    transaction_id
    recovery_instructions
```

A transport timeout can produce `unknown`.

The runtime MUST NOT return “aborted” merely because the response was lost.

### Idempotency

Each commit request MUST include:

```text
client_identity
request_sequence or unique request_id
transaction_id
request_digest
```

The authority MUST atomically store its successful outcome with the application changes.

A retry with the same key and digest MUST return the recorded result.

A retry with the same key and a different digest MUST fail.

### Retention

Outcome retention MUST have an explicit policy.

After detailed outcome records are collected, durable per-client rejection watermarks or equivalent fencing MUST prevent old requests from being executed again.

“Delete the deduplication row and allow the same request ID again” is forbidden.

An absent outcome does not prove failure while an older request can still be in flight.

## Object editions

Each committed object has a monotonically advancing edition.

P0 SHOULD use the object’s most recent modifying commit sequence as its edition.

Rules:

- Creation assigns the creation commit sequence.
- An actual persisted change advances the edition.
- Rollback does not advance it.
- No-op assignments SHOULD NOT advance it.
- Deletion prevents future successful resolution of the OID.

Expose:

```text
read_edition(ref)
require_edition(ref, expected)
refresh(ref)
```

These support user-edit conflict detection without holding a transaction open throughout a human editing session.

Edition checking MUST NOT imply automatic merge behaviour.

## Persistent collections

### Required types

P0:

- `PersistentSet<T>`
- `PersistentDictionary<K, T>`

P1:

- `MemberKeyDictionary<T>`
- `PersistentSequence<T>`

Collections MUST be first-class managed objects with:

```text
collection_oid
owner_oid, if owned
owner_property_id, if owned
element_type
key_descriptor
uniqueness_policy
revision
```

### Uniqueness policy semantics (dictionaries)

A put of a key that ALREADY holds a member in a unique dictionary
(standalone `createDict` OR a member-key relationship dictionary)
conflicts at commit with `duplicate_key`. Uniqueness is an invariant:
a silent replace would corrupt the modeled constraint (one appointment
per slot, one mechanic per vehicle, one row per index key) and hide
lost-update bugs. Re-keying is remove + put (or the T-15 two-put swap);
clients that want replace-by-key check `dictGet` first and remove
explicitly.

Decided 2026-12-03: dictPut is INSERT-ONLY on unique dictionaries,
everywhere (same-transaction, durable, and remote faces alike).

### Ordering

The comparator MUST be deterministic and versioned.

P0 SHOULD support:

- Fixed-width integers.
- Stable enum values.
- Byte strings.
- Explicitly defined UTF-8 byte ordering.
- Composite keys.

Locale-dependent collation SHOULD be deferred until its versioning and migration implications are implemented.

Floating-point keys SHOULD initially be rejected to avoid underspecified NaN and signed-zero behaviour.

### Duplicate keys

- Unique dictionaries reject duplicate final keys.
- Non-unique dictionaries order by `(key, member_oid)`.
- Sets prevent duplicate member identity.

Uniqueness is a property of the final committed state, not necessarily every intermediate staged operation.

A valid transaction that swaps two unique keys SHOULD therefore be possible.

### Iterators

An iterator MUST operate over:

```text
snapshot collection entries
merged with transaction-local deltas
```

Requirements:

- Deterministic ordering.
- Explicit resource ownership.
- No raw persistent entry pointers.
- Defined behaviour after local mutation.

Every membership iterator yields an ENTRY STRUCT with a `member` field
holding a typed ref — sequence iterators add `position`, keyed iterators
add `key`. No iterator yields a bare ref: one call convention for all
membership iteration (`setIter`, `seqIter`, `dictIter`, `mkIter`,
`inverseOf`, `allInstances`).

P0 SHOULD invalidate an iterator when its transaction mutates the same collection.

Server-side cursors MUST have time and resource limits.

## Relationships and inverses

### Relationship descriptors

A relationship MUST specify:

```text
relationship_id
endpoint classes
endpoint property IDs
cardinality
canonical writable endpoint
derived endpoint
optional/required rules
ownership policy
deletion policy
member-key definition, if any
```

Initial cardinalities:

- One-to-one.
- One-to-many.
- Many-to-many.

### Canonical state

Every relationship MUST have one authoritative representation.

Recommended choices:

| Relationship | Authoritative representation |
|---|---|
| One-to-one | Canonical reference endpoint |
| One-to-many | Child’s owner/reference endpoint |
| Many-to-many | Canonical relation-edge set |

Reverse collections and lookup indexes are derived state.

This prevents two independent writable representations from disagreeing about which one defines the relationship.

A one-to-one relationship enforces uniqueness on BOTH endpoints: at most one referencing object per target in the final committed edge set. The shape “many children each point at one shared parent” is a ONE-TO-MANY relationship (optionally with a member-key dictionary for keyed lookup), never a one-to-one — modelling it as one-to-one fails at commit with a `duplicate_key` conflict as soon as two children share the target.

### Mutation behaviour

Setting:

```text
order.customer = new_customer
```

through the managed API MUST:

1. Read the existing relationship.
2. Validate source and target classes.
3. Validate permitted lifetimes.
4. Stage removal from the old inverse.
5. Stage addition to the new inverse.
6. Update the canonical reference.
7. Update the reference-edge inventory.
8. Make the final relationship visible within the transaction.

All effects MUST commit atomically.

### Automatic endpoint writes

P1 SHOULD make derived inverse endpoints read-only through ordinary property assignment.

Convenience methods such as:

```text
customer.orders.add(order)
```

MAY be generated, but MUST translate into mutation of the canonical relationship—not independently modify the derived collection.

### Relationship propagation

Internal inverse updates MUST NOT recursively invoke the public setter indefinitely.

The planner SHOULD maintain normalised desired state and apply idempotent internal deltas.

Repeated operations must reduce to their final result:

```text
A -> B -> C
```

must not leave stale membership in B.



### Compound member keys and reference keys (S4.2)

A relationship's member key may declare an ORDERED field list —
`.member_key = .{ .fields = &.{ .status, .name }, .unique = ... }` —
and key fields may be non-optional `Ref(T)` fields (encoded as the
member serial, unsigned order). `.field` remains single-field sugar.

Canonical compound encoding: components concatenate in declaration
order; i64/u64/ref-serial components are 8-byte big-endian, `[]const u8`
components are a u32-LE length frame followed by the bytes. The
encoding is reversible (`mkIter` yields tuple keys) and deterministic;
note the ordering is LENGTH-then-content per string component, not pure
content order. Single-field string keys keep their historical RAW byte
encoding (index compatibility).

Lookups pass a positional tuple in declaration order
(`tx.mkGet(owner, T, .rel, .{ user, status })`); uniqueness compares the
full composite blob (existing machinery). The certifier reproduces
composite keys from payloads in both directions, as for single keys.

A corpus pattern worth naming: JADE compound dictionaries whose FIRST
key is the owning relationship collapse to a member key on that
relationship keyed by the REMAINING fields (requires ref keys) — the
converter maps them this way.

## Member-key maintenance

A member-key dictionary derives keys from registered member properties.

Example:

```text
Customer.ordersByNumber:
    members = orders whose customer is this customer
    key = Order.order_number
    unique = true
```

Changing `Order.order_number` MUST stage:

- Removal of the old key.
- Insertion of the final key.
- Final uniqueness validation.
- A collection revision change.

The metadata registry MUST maintain a dependency map:

```text
property_id -> affected relationship/index descriptors
```

The runtime MUST NOT discover affected indexes by scanning every class or collection on each assignment.

Member-key dictionary reads (`mkGet`, `mkIter`, and their raw/wire
equivalents) MUST reflect the reading transaction's staged final state
— a member created, rekeyed, or deleted earlier in the same transaction
is visible immediately (INV-04 hides uncommitted state from OTHER
transactions, not from the writer). Committed index rows of staged
members MUST NOT be served stale.

### Reparenting and rekeying

A transaction may change both owner and key.

The planner MUST compare:

```text
membership/key in the snapshot
against
membership/key in final transaction state
```

It MUST NOT rely on the order in which setters happened to be called.

## Deferred collection persistence

Deferral changes when derived mutations are physically written, not what the transaction logically sees.

P1 MUST maintain transaction-local collection deltas.

Requirements:

- Application reads see pending changes.
- Durable collection entries are updated during commit.
- Redundant operations are coalesced.
- Uniqueness is checked against final state.
- Rollback drops all pending changes.
- Dependency validation still protects against concurrent modifications.

Example:

```text
add X
remove X
```

may reduce to no durable mutation.

Rekey:

```text
A -> B -> C
```

may reduce to removing A and inserting C.

The runtime MUST NOT describe deferral as lock-free or contention-free.

## Deletion and ownership

### Deletion policies

Each strong relationship MUST define one of:

| Policy | Behaviour |
|---|---|
| Restrict | Reject deletion while prohibited references exist |
| Nullify | Clear permitted optional references |
| Cascade | Delete owned children |
| Remove membership | Remove corresponding relation edges |

P1 MUST maintain an indexed inventory of incoming strong references.

Deletion MUST NOT require scanning the entire object database.

Deletion policies apply uniformly to committed AND same-transaction
state. Deleting an object created earlier in the same transaction routes
the (never-persisted, still-burned) serial through the commit-time
planner, so references from objects staged in that same transaction
receive full policy semantics: cascade children are discarded with it,
nullify children commit with cleared references, and restrict referrers
fail the commit. A same-transaction cascade is transitive.

Deletion policies are finalised at commit time (the planner runs inside
the commit): read-your-writes inside the deleting transaction may still
observe staged children until the commit applies.

### Ownership graph

P1 SHOULD require:

- At most one owning parent per object.
- No ownership cycles.
- Explicit transfer of ownership.
- One transaction for an ownership transfer.

Parent-child deletion MUST be atomic.

If the cascade exceeds configured limits, return `CascadeLimitExceeded` before partial application.

Frozen objects MUST NOT be deleted — including by cascade expansion.
Destroying frozen history requires an explicit authority thaw first. A
cascade reaching a frozen child fails atomically with
`ImmutableViolation` at mutation time (the same rule as direct
deletion and nullification), never a silent partial deletion.

Large archival/deletion jobs MUST be explicit resumable jobs with weaker, documented batch atomicity—not silently broken into commits.

### Collection members

Deleting a member MUST remove its maintained memberships.

Deleting an owner MUST remove or delete its owned collection objects according to metadata.

Empty collections MAY remain until their owner is deleted.

### Owned collections (collection-valued properties)

A collection-valued property is a struct field typed `?SeqRef(T)`,
`?SetRef(T)`, or `?DictRef(T, K)` (optional or not). The payload
encoding is byte-identical to a reference (database id + serial); the
DECLARED field type carries the ownership semantics. Such a property is
an OWNERSHIP link, not a relationship: no reference edge, no inverse,
no member-key interaction, no `.on_delete` policy of its own.

The ownership principle: an owned collection's lifetime is bound to a
non-null property value.

- Attaching (`tx.set(owner, .p, coll)`) validates at commit — inside
  the write transaction, on the final staged payload — that the target
  exists, matches the declared element class and key kind, and is not
  owned by a different owner property. Violations are deterministic
  errors (`InvalidReference`, `CollectionAlreadyOwned`), not conflicts.
- Deleting the owner (directly, by cascade, or created-then-deleted in
  one transaction) deletes the owned collection object and its entries
  in the same commit. MEMBERS ARE NEVER deleted — member lifetimes ride
  their own relationships.
- Replacing or nulling the property deletes the previously owned
  collection at commit. Values displaced mid-transaction (attached and
  replaced before commit) die equally: their deaths are recorded at the
  mutation site, never inferred from committed payloads alone.
- Ownership is exclusive: handover requires two commits (detach, then
  attach the freed collection).
- The `collections` owner columns (`owner_serial`, `owner_property_id`;
  0/0 = unowned) are authoritative; the certifier verifies agreement in
  BOTH directions with owner payloads. A mid-transaction frozen owner
  still cannot be deleted, transitively protecting its collections.

### Garbage collection

P1 MUST NOT automatically delete persistent objects simply because no persistent root currently reaches them.

A future reachability tool MAY identify candidates, but deletion remains a separate policy decision.

> [Implemented (spec v0.2 reconciliation)] The reachability tool exists:
> `Database.analyzeReachability()` (embedded diagnostics, the certifier's
> contract — writer connection under the db mutex, read-only, every scan
> event-logged as `reachability_scan`). It computes the application
> navigation graph from named roots + frozen objects over cascade
> ownership (owner → child), collection membership (collection →
> member), owned-collection payload slots (owner → collection), and
> RESTRICT references (referrer → target: deleting the target is
> rejected while the referrer lives, so a live referrer keeps its target
> off the candidate list; nullify lends no liveness). The report
> partitions candidates into unreachable objects, owned collections
> dying with unreachable owners, and detached owned collections (a
> payload slot cleared without the collection dying — certifier-visible
> corruption). Nothing is ever deleted; `Options.extra_root_class_ids`
> lets an application extend the seed set with base-typed extents
> (subclasses included). Deletion remains a separate policy decision.

## Cache design

### Cache layers

Separate:

1. Encoded object cache.
2. Decoded immutable object cache.
3. Transaction-local mutable overlay.
4. Metadata cache.
5. Optional collection-page cache.

A cache entry MUST include:

```text
database identity
authority incarnation
oid
edition
layout version
immutable bytes/value
memory cost
pin count
invalidation state
```

### Immutable entries

A cached committed version MUST be immutable.

Refreshing an object creates or selects a different version.

Invalidation MUST NOT rewrite memory underneath a reader.

Eviction MUST wait until no active view pins that entry.

### Correctness-first access

In P2, invalidation is an optimisation, not sufficient proof that a cached value belongs to a transaction’s snapshot.

For the baseline protocol:

1. Transaction reads through its authoritative server snapshot.
2. Client sends the cached edition, if available.
3. Server resolves the object within that snapshot.
4. Server returns either the matching edition certificate or the required value.
5. Client reuses cached bytes only if the snapshot version matches.

Repeated reads within one transaction may use the transaction’s established read entry.

Batch read/validation operations SHOULD reduce round trips.

### Explicitly stale reads

An optional non-transactional API MAY provide stale cached values:

```text
peekCached(ref)
```

It MUST return freshness metadata and be named so it cannot be mistaken for an authoritative read.

Such values MUST NOT be used automatically for writes or integrity decisions.

## Distributed coherency

### Change stream

Every successful modifying commit MUST create an ordered durable change batch containing:

```text
commit_sequence
authority_incarnation
schema_epoch
changed_object_ids
deleted_object_ids
changed_collection_ids
changed_extent_ids
```

Publishing occurs after durability.

The publisher MUST be able to reconstruct missed delivery from the durable batches.

### Client state machine

```text
Disconnected
    -> Connecting
    -> Synchronising
    -> Coherent
    -> GapDetected
    -> Synchronising
```

On a gap, changed authority incarnation, or expired replay cursor:

- Stop treating previous coherency state as valid.
- Clear or mark affected cache contents untrusted.
- Re-establish subscriptions.
- Resume authoritative validation.

### Ordering

Change batches MUST be delivered in commit order or expose enough sequencing information to detect gaps and reordering.

Duplicate invalidations MUST be harmless.

A disconnected node MUST NOT continue serving supposedly current transactional reads without an explicit, separately implemented lease protocol.

### Cache policy hints

P3 MAY add:

- Volatile.
- Stable.
- Immutable.

Initially:

- Stable is only an eviction/prefetch hint.
- Immutable objects reject mutation.
- A “thaw” operation requires an explicit protocol and MUST NOT be simulated by changing a local flag.

> [Implemented (spec v0.2 reconciliation)] Freeze/thaw ARE an explicit
> protocol (freeze_object/thaw_object wire operations over `flag_immutable`);
> mutation of a frozen object is rejected. Volatile/stable hints are
> implemented as CLIENT eviction-priority hints (`Client.setCacheHint`:
> hot evicts first, pinned last, under an optional `Client.setCacheLimit`
> bound with LRU-within-priority eviction). They are advisory only: a
> pinned entry is still pruned by every invalidation path, an evicted
> entry is just a future cache MISS whose read revalidates against the
> server, and correctness does not depend on pinned objects never
> changing.

Correctness MUST NOT depend on an unsupported assumption that stable objects never change.

## Notifications and events

### Separate mechanisms

Provide two distinct facilities:

| Facility | Contract |
|---|---|
| Runtime notification | Best-effort wake-up/invalidation hint |
| Durable event/outbox | Persisted event with replay and acknowledgement |

Runtime notifications MUST NOT masquerade as a durable message queue.

### Subscription targets

P2 SHOULD support:

- Object.
- Class.
- Collection.
- Named application topic.

> [Implemented (spec v0.2 reconciliation)] All four targets exist on the
> embedded `Subscription` union (plus `.all`, the default). Filtering happens
> at dispatch in `Subscriber.wants`; the overflow `resync` indication
> bypasses every filter, by design. Emission only after commit (below) is
> pinned by test. Protocol v19 puts the target on the wire:
> `subscribe_notifications` carries the union, `poll_notifications`
> long-polls the connection's staged hints (overflow degrades to `resync`,
> duplicates permitted; the subscription dies with the connection). The
> durable change stream (`subscribe_changes`/`poll_changes`) remains
> UNFILTERED — coherency replay requires every batch (INV-08).

Notifications are emitted only after commit.

Transaction rollback emits no committed-change notification.

### Delivery rules

- Callbacks execute outside the writer coordinator.
- Callbacks MUST NOT run inside the committing transaction.
- Queue capacity is bounded.
- Overflow produces a resynchronisation indication.
- Duplicate delivery is permitted.
- Durable event consumers acknowledge positions.
- Consumer retries MUST be idempotent.

Exactly-once external side effects are not promised.

## Remote access and execution

### Protocol envelope

Every request MUST include:

```text
protocol_version
database_id
authority_incarnation
session_id
request_id
operation
payload_length
payload
```

Requirements:

- Explicit length limits.
- Authentication before object access (token-authenticated TCP; the authority is the enforceable trust boundary).
- Deadlines and cancellation.
- Version negotiation (the handshake gates on `protocol_version` exactly; a mismatch is a `protocol_mismatch` structured error).
- Structured errors.
- No native Zig memory layout on the wire.

### Initial operations

```text
OpenSession
BeginTransaction
AllocateObjectIds
ReadObjects
ReadCollectionRange
StageMutations
CommitTransaction
AbortTransaction
GetCommitOutcome
SubscribeChanges
GetMetadata
ExecuteRegisteredMethod
AllInstances
```

Remote transactions MUST have maximum lifetime, read-set size, staged-byte size, and cursor count.

> [Implemented (spec v0.2 reconciliation)] Lifetime, read-set, staged-object and
> staged-byte limits are enforced (`Limits` + per-method `max_input_bytes`). The
> cursor-count limit is `max_iterators`: every materializing scan face — the typed
> iterators AND the Raw faces the wire uses — charges one shared per-transaction
> counter (see "Implementation status").
>
> Deadlines and cancellation: protocol v15 puts a per-request `deadline_ms` field
> in the request header (0 = none; wall-clock milliseconds). The server refuses a
> request that arrives already past its deadline at dispatch entry
> (`request_expired`, before any transaction is touched); inside dispatch the
> deadline additionally bounds the two blocking spots — the `poll_changes`
> long-poll wait (the poll returns the empty batch when whichever of the client
> timeout and the wire deadline expires first) and the `execute_method`
> cooperative-bail bracket (a body's `durationBudgetMs()` reads the MIN of the
> transaction budget, the descriptor bracket, and the wire deadline, so a
> budget-aware body also finishes inside the caller's deadline; an overrun body
> is refused `transaction_expired` as before). Dispatch remains synchronous: a
> request already executing cannot be interrupted mid-frame — the deadline bounds
> the waits above, and connection teardown aborts every transaction the
> connection owned. True pre-emption of in-flight dispatch would require async
> dispatch and remains out of scope.

### Server execution

Server execution MUST invoke pre-registered operations.

A method descriptor includes:

```text
method_id
input_schema
output_schema
authorisation_policy
transaction_mode
resource_limits
```

P2 MUST NOT accept arbitrary Zig code from clients.

> [Implemented (spec v0.2 reconciliation)] All six descriptor fields exist.
> `transaction_mode` and the `resource_limits` triple — `max_input_bytes`
> (checked before the body runs), `max_output_bytes` and
> `max_duration_ms` (checked when it returns; protocol v14) — are
> enforced; the three schema/authz fields are descriptive labels (no P2
> schema or authorisation language exists). get_metadata advertises each
> descriptor with a hash pin over every field including the limits, so a
> descriptor that changes under a stable method id is detectable by
> clients; duplicate method ids are rejected at registration. No client
> callback channel exists — see "Transaction placement" below.

### Transaction placement

An object transaction has exactly one authority.

A server method MAY execute inside that transaction when it uses the same authoritative context.

Calling unrelated remote services does not extend the database transaction to those services.

P2 SHOULD reject client callbacks from within server-executed transactional methods to avoid uncontrolled reentrancy.

> [Satisfied by construction (spec v0.2 reconciliation)] There is no client
> callback channel: execute_method runs server-side inside the caller's
> transaction and returns one output blob; no wire operation lets a method
> body invoke code on the calling client. Uncontrolled re-entrancy is
> impossible; no rejection machinery is needed. Any future feature that
> gives methods a way to call back into the client MUST introduce the
> rejection at the same time.

## Schema evolution

### P1: controlled offline migration

P1 MUST support:

- Property rename preserving ID.
- Class rename preserving ID.
- Adding optional properties.
- Adding properties with deterministic defaults.
- Explicit conversion functions.
- Index rebuild.
- Inverse rebuild.
- Migration progress and restart.

### Migration sequence

```text
1. Enter maintenance mode.
2. Stop new transactions.
3. Drain or abort existing transactions.
4. Validate migration plan.
5. Persist migration intent.
6. Transform records and rebuild derived structures.
7. Run logical certification.
8. Atomically activate the new schema epoch.
9. Reopen the database.
```

Large migrations MAY use multiple storage transactions, but the database MUST remain unavailable to normal application operations until the new model is fully activated.

Crash recovery MUST resume or explicitly roll back the migration.

### Compatibility rules

- Renames do not allocate new identifiers.
- Removed property identifiers remain reserved.
- Type changes require a conversion rule.
- New clients MUST check schema compatibility.
- Old sessions MUST not continue writing against an incompatible epoch.
- Cached decoded values MUST be associated with their layout version.

### P3: online preparation

A later implementation MAY:

1. Build shadow structures while the old schema remains active.
2. Capture intervening changes.
3. Catch up.
4. Drain affected transactions.
5. Switch schema epoch atomically.

This is not a promise of zero-downtime arbitrary code and schema replacement.

## Conditional relationships

P3 MAY support conditional inverse membership.

Initial conditions MUST be:

- Pure.
- Deterministic.
- Bounded.
- Based on declared properties of the source object.
- Free of network access, clock access, random values, and database queries.

Example:

```text
Customer.openOrders contains Order
when:
    Order.customer == Customer
    and Order.status == open
```

Changing any declared dependency MUST recalculate membership.

Conditions involving arbitrary traversals or unrelated objects require a more general dependency system and are out of scope initially.

> [Implemented (spec v0.2 reconciliation)] Conditional inverse membership
> exists (`relationship.condition`, property-equality form — satisfying
> every "Initial conditions MUST" bullet). The condition is evaluated at
> commit apply, at member-key indexing, at the restart rebuild, at inverse
> reads, and is checked by the logical certifier in BOTH directions; a
> condition-blind write path is a certifiable defect (regression-tested).

## Dynamic properties

P3 MAY support runtime-added fields using descriptor-backed property storage.

Requirements:

- Stable property IDs.
- Explicit value kinds.
- Validation.
- Reference tracking.
- Encoding.
- Authorisation.
- Migration/export behaviour.

A dynamic property is not a runtime addition to the native Zig struct layout.

> [Implemented (spec v0.2 reconciliation)] `tx.getDynamic`/`tx.setDynamic`
> exist on both the embedded and wire surfaces (get_dynamic/set_dynamic ops),
> with stable property ids and value-kind validation. Dynamic MEMBERSHIP ops
> (dictionary-style member add/remove on descriptor-backed properties) power
> the Jade schema interpreter; they are first-class mutation classes — counted
> by the commit write-classifier, hashed into the idempotency digest, applied
> in the commit pipeline, and version-bumped for dependency tracking.

Generated static APIs and generic dynamic APIs MAY coexist:

```text
tx.getDynamic(ref, property_id)
tx.setDynamic(ref, property_id, value)
```

Dynamic reference properties MUST obey the same lifetime and integrity rules as static references.

## SCM subsystem (Jade `.scm` schema interpreter)

zom embeds a JADE `.scm` schema front half and a runtime schema
interpreter (`src/scm/`) so an existing JADE application's schema —
class/attribute/reference/method declarations — can be loaded and its
method bodies EXECUTED against descriptor-backed dynamic classes,
without generating Zig structs. It is the runtime-facsimile track of
the compatibility target stated in the Purpose section: behavioural
concepts, never JADE database formats. This section describes the
shipped shape; it is a subsystem description, not a new conformance
surface — the runtime invariants (INV-01…INV-16) apply unchanged to
every transaction the interpreter drives.

### Module decomposition

```text
src/scm/
  scm.zig    standalone module root (re-exported as zom.scm) — the
             PURE front half imports no zom-runtime types
  lex.zig    .scm schema tokenizer (corpus grammar; BOM-tolerant;
             fails loud on unexpected characters)
  parse.zig  recursive-descent parser → IR; unknown sections,
             modifiers, or statement shapes are ERRORS with file:line,
             never silent skips; typeSources method bodies are scanned
             at character level (balanced braces, string/char-aware)
  ir.zig     source-ordered IR (Schema/Class/Attr/Ref/Method …);
             dumpable as canonical JSON for corpus-hash pinning;
             mapping decisions live in map.zig, never here
  map.zig    the JADE → zom mapping TABLE (attribute type table,
             reference role analysis) as data; every mapping judgment
             leaves a Decision record so a golden-diff report can
             explain every divergence
  jtok.zig   JADE method-body tokenizer — ONE tokenizer shared by the
             converter's translator and the runtime interpreter, so a
             statement the codegen accepts parses identically at
             runtime
  stmt.zig   token-stream statement parser (newlines insignificant;
             closers TYPE-CHECKED against the block being closed — a
             mismatched `end*` fails loudly with a line number)
  load.zig   runtime loader: maps the parsed IR onto
             `DynamicClassDesc` declarations for
             `Database.registerDynamicClass`, mirroring the
             converter's emitter (same role analysis, same dictionary
             rules, same auto-increment detection)
  interp.zig tree-walking method interpreter executing `.scm` method
             bodies through the zom raw face
  ddx.zig    `.ddx` form-definition (XML) parsing + HTML rendering —
             layout only; behaviour stays in the .scm methods
```

### Loader mapping rules

`load.zig` (entry `load`/`loadOptions` → `LoadResult`: registration-
ordered classes, parents before children, synthetic Root first when a
controller class is present, plus the decision log):

- Controller class singleton → the schema Root;
  `<controller>.firstInstance` resolves to it.
- Keyed dictionaries owned by the controller → synthetic Root with
  restrict + member-key relationships.
- `explicitEmbeddedInverse` parent refs → cascade-owned relationships.
- Owner-first compound keys / domain-owned single keys → member keys.
- Auto-increment detection from `lastInstance.id + 1` markers in
  create bodies (see "Auto-increment properties").
- Owned collections (Array/DynaDictionary refs) are DEFERRED — the
  ref is skipped and recorded, not registered (recorded divergence
  from the converter's emitter).
- PEER references (`explicitInverse` to domain classes) register as
  descriptor-backed dynamic reference properties — relationship_id-0
  edges the commit pipeline validates, slightly STRICTER than the
  typed surface.

Class and property ids are derived by the same `auto_id.hash32`
scheme as the converter (`jade.<Class>` / `jade.<Class>.<field>`),
so a converter-generated application and an interpreted one agree on
ids.

### Interpreter contract

The interpreter executes method bodies against descriptor-defined
classes through the raw transaction face; the HOST owns transactions —
`beginTransaction`/`commit`/`rollback` inside JADE method bodies are
depth-counted no-ops, never nested transaction control. Supported
surface: vars/constants, assignment (incl. compound), if/elseif/else,
while, foreach, switch/case, begin/end grouping, return, create/
delete, field reads/writes (scalars + references), class statics
(`firstInstance`/`lastInstance`), virtual method dispatch through the
registered inheritance hierarchy, scalar natives, int/text/bool
operators with `&` concatenation. Anything outside the measured
surface fails LOUD with the construct named — never silently skipped
(the one deliberate exception: controller-ref writes are dropped with
a note, mirroring the loader). Every method body executes inside a
host-provided zom transaction, so snapshots, validation, editions,
and the certifier see interpreter writes exactly as if a native
client had made them.

### Testing

`tests/scm_load_test.zig` (mapping/registration decisions) and
`tests/scm_interp_test.zig` (method execution) pin the subsystem; the
interpreter is also exercised by the full-suite generative and
remote suites through the examples that drive it.

## Diagnostics and certification

### Inspection API

P1 MUST expose:

- Database identity and authority state.
- Active sessions and transactions.
- Snapshot age.
- Read-set and write-set sizes.
- Cache entries, hits, misses, and evictions.
- Commit latency and conflict reasons.
- Collection access counts.
- Object fetch counts.
- Migration state.
- Notification backlog.
- Storage checkpoint status.

Inspectors MUST enforce authorisation and avoid exposing sensitive payloads by default.

> [Implemented (spec v0.2 reconciliation)] `Database.inspect()` exposes
> authority state (incarnation, commit/schema epochs), object/collection/
> entry/edge/outcome counts, and registration totals — and, as of the
> v0.2 diagnostics work, ALL remaining points: per-open transaction
> begun/completed/discarded counters (live = begun − completed −
> discarded), the current snapshot position (compare a transaction's
> `snapshot_seq` against it for snapshot age), read/write-set access
> counters (object reads and collection revision dependencies recorded),
> an EMA commit-latency estimate with sample count, a per-`ConflictKind`
> conflict histogram, notification backlog/subscriber/overflow counters,
> WAL checkpoint + freelist storage status, and the migration-shadow row
> count (non-zero = migration preparation in flight). The wire serves
> the same snapshot through the `get_status` op (protocol v9) —
> `Client.getStatus()` — so remote consumers inspect without embedded
> access. Client-side cache hit/miss/eviction counters live on
> `Client.stats` (a certificate reply is a hit, a value reply a miss, a
> pruned entry an eviction). Counters are per-open and in-memory;
> durable history remains in the event log and `commit_outcomes`.

### Trace correlation

Each operation SHOULD carry:

```text
trace_id
session_id
transaction_id
request_id
object_id, when relevant
class_id, when relevant
```

A developer SHOULD be able to connect an application method to its object reads, collection accesses, remote calls, and commit result.

### Logical certifier

The certifier MUST check:

- Object decoding and class validity.
- Property conformance.
- Reference target existence.
- Reference target class compatibility.
- Inverse consistency.
- Member-key correctness.
- Unique-key constraints.
- Collection ordering.
- Ownership acyclicity.
- Class-extent membership.
- Reference-edge inventory consistency.

### Repairs

Default mode is read-only.

Repair mode MUST:

1. Require explicit authority.
2. Produce a repair plan.
3. Identify authoritative versus derived state.
4. Require a backup or explicit waiver.
5. Apply repairs transactionally.
6. Record an audit entry.
7. Re-run relevant checks.

Derived indexes may be rebuilt automatically.

Ambiguous business data MUST NOT be “repaired” by guessing.

> [Implemented (spec v0.2 reconciliation, audited 2026-12-05)] The
> logical certifier (`Database.certify()`, `src/diagnostics/certifier.zig`)
> implements the read-only DEFAULT: it checks decoding/class validity, reference
> existence + class compatibility, edge↔payload agreement, membership
> inventory, collection-key well-formedness, unique-dictionary constraints, and
> ownership acyclicity — reporting structured `Problem`s, never mutating.
> The operator-facing
> repair flow lives in `src/diagnostics/repair.zig`
> (`Database.planRepairs` / `Database.applyRepairs`, exported through
> `src/root.zig`): explicit-authority gate (MUST 1), typed repair plan
> over derived state only (MUST 2-3), `backupTo` or explicit waiver
> (MUST 4), one transactional apply on the writer (MUST 5), structured
> `repair_*` audit events (MUST 6), and a fresh full certifier run
> returned in the outcome (MUST 7). Authoritative-side damage (dangling
> reference targets, decode failures, business keys, ownership cycles)
> is REFUSED, never guessed. Remote surface (protocol v16): the flow
> now also crosses the wire — `repair_plan` (dry run: actions +
> refusals) and `repair_apply` (the plan is REGENERATED server-side;
> the client sends only the backup decision, the backup lands on the
> server-derived `<db>.repair.bak` path, and the fresh full
> re-certification rides back in the reply). Both wire ops are gated
> by a server-side switch that defaults CLOSED
> (`Server.allow_remote_repair` → `permission_denied`): the trust
> boundary is the operator's server-side grant, never a
> client-supplied flag (spec "Security model"). A client-submitted
> action list is never accepted — the same MUST NOT trust rule that
> governs inverse deltas and permission claims.

## Security model

### Trust boundary

Embedded applications share a process with the runtime and can potentially corrupt its memory. The runtime cannot sandbox arbitrary native Zig code within that process.

The remote authority is the enforceable security boundary.

### Server enforcement

The authority MUST validate:

- Authentication.
- Database access.
- Class/property operation permissions.
- Registered-method permissions.
- Object access.
- Mutation value types.
- Reference validity.
- Request size.
- Transaction limits.

A valid OID is not an authorisation token.

Client-provided metadata, dirty flags, inverse deltas, or permission claims MUST NOT be trusted as authoritative.

### Relationship side effects

The authority MUST derive automatic relationship effects itself.

Applications require permission to perform the initiating business mutation, and the server’s policy MUST explicitly permit the corresponding automatic integrity maintenance.

Clients MUST NOT gain arbitrary write access by labelling a mutation “inverse maintenance.”

## Failure and recovery

### Required failure cases

| Failure | Required behaviour |
|---|---|
| Application exits before commit | No persistent application changes |
| Authority exits before durable commit | Recovery leaves no partial transaction |
| Authority exits after commit, before response | Outcome query returns committed |
| Response is lost | Retry returns original result |
| Client disconnects | Transaction expires and resources are released |
| Invalidation is lost | Gap/revalidation prevents stale authoritative use |
| Disk fills | Commit fails or becomes explicitly indeterminate; no false success |
| Storage I/O reports ambiguous completion | Fence writes and recover before resolving outcome |
| Corrupt record is encountered | Structured corruption error; do not fabricate default data |
| Migration crashes | Resume or recover maintenance state |
| Event consumer crashes | Resume from acknowledged position |

### Recovery sequence

```text
1. Acquire exclusive authority ownership.
2. Open storage and perform backend recovery.
3. Establish a new authority incarnation.
4. Inspect incomplete migration/maintenance state.
5. Load and validate metadata.
6. Restore durable outcome and change-stream positions.
7. Start background services.
8. Accept sessions.
```

Old sessions and transaction IDs MUST NOT remain valid after authority restart.

### Backup

P1 MUST provide a consistent backup API.

Copying only the main database file while WAL activity continues is not an acceptable backup implementation; SQLite treats the WAL as part of the database’s persistent state.[SQLite WAL](https://www.sqlite.org//wal.html)

Every release candidate MUST pass a backup-and-restore test.

## Error model

Define stable error categories, separate from diagnostic text.

Suggested categories:

```text
NotFound
WrongDatabase
ClassMismatch
SchemaMismatch
TransactionRequired
TransactionClosed
TransactionExpired
WriteConflict
CollectionConflict
DuplicateKey
InvalidReference
LifetimeViolation
OwnershipCycle
DeleteRestricted
CascadeLimitExceeded
PermissionDenied
ResourceLimitExceeded
OutOfMemory
StorageUnavailable
CorruptionDetected
ProtocolMismatch
OutcomeUnknown
```

Errors SHOULD identify relevant OIDs, property IDs, and dependency tokens where disclosure is permitted.

Conflict responses SHOULD explain what changed without leaking inaccessible object data.

`duplicate_key` conflicts MUST name the relationship (`rel_id`) and the
dictionary owner or shared target (`owner_serial`) whose final state
holds the duplicate, and SHOULD carry the duplicated key bytes
(`key`) when known. The legacy `serial`/`expected_edition`/
`found_edition` triple keeps its positional encoding for compatibility;
diagnostics and new code SHOULD read the dedicated fields.

## Resource controls

Every transaction MUST have limits on:

- Duration.
- Objects read.
- Objects staged.
- Encoded bytes.
- Relationship propagation work.
- Cascade size.
- Collection iterator count.
- Response size.
- Server-execution time.

> [Implemented (spec v0.2 reconciliation, audited 2026-12-06)] All nine
> limit classes exist. `Limits` bounds duration (`max_duration_ms`,
> checked at commit), objects read (`max_reads`), objects staged
> (`max_staged_objects`), encoded bytes (`max_staged_bytes`), cascade
> size (`max_cascade`, the deletion-planner's expansion budget —
> default 1000), and the collection iterator count (`max_iterators`,
> one shared counter over every materializing scan face, typed and
> Raw). Relationship propagation work shares the staged-object budget
> (cascade expansions are staged deletions; see `planDeletions`).
> Response size and server-execution time are REGISTERED-METHOD
> descriptor limits (protocol v14): `resource_limits.max_output_bytes`
> and `resource_limits.max_duration_ms`, enforced in `execute_method`,
> covered by the descriptor hash pin, and carried to clients by
> `get_metadata` discovery — an over-limit output or over-limit
> execution time refuses the result and aborts the caller's
> transaction (the body already ran, so its staged state is untrusted),
> whereas the input limit is checked before the body and leaves the
> transaction alive. A body that wants to finish INSIDE its budget
> polls `tx.durationBudgetMs()` — the MIN of the remaining commit-
> expiry budget and, during `execute_method`, the current method
> descriptor's `max_duration_ms` bracket (installed by dispatch around
> `run`) — and bails early with a partial result: work started past
> the budget can never commit anyway, and a body that honors its
> readings is never refused by the post-hoc duration check. Per-request WIRE
> deadlines are protocol v15: every request header carries `deadline_ms`
> (0 = none) — the server refuses an already-expired request at dispatch
> entry, bounds the `poll_changes` long-poll wait and the execute_method
> bracket with it, and `Client.deadline_ms` stamps it onto every outgoing
> request (see "Remote access and execution — Deadlines and cancellation";
> in-flight frames are still not pre-empted — synchronous dispatch,
> teardown remains the hung-body bound).

Long-lived SQLite snapshots can prevent checkpoint completion and allow the WAL to grow, so snapshot lifetime MUST be bounded and observable.[SQLite WAL](https://www.sqlite.org//wal.html)

Eviction and transaction cancellation MUST not invalidate memory still legitimately owned by application code.

The runtime SHOULD reject work predictably before exhausting node memory.

## Suggested module layout

```text
src/
  root.zig

  model/
    ids.zig
    values.zig
    descriptors.zig
    registry.zig
    generated_api.zig

  runtime/
    database.zig
    node.zig
    session.zig
    handles.zig
    lifecycle.zig

  transaction/
    transaction.zig
    read_set.zig
    write_set.zig
    validation.zig
    coordinator.zig
    outcomes.zig

  object/
    records.zig
    codec.zig
    editions.zig

  relationship/
    planner.zig
    inverses.zig
    reference_edges.zig
    ownership.zig
    conditions.zig

  collection/
    descriptors.zig
    keys.zig
    overlay.zig
    iterator.zig

  cache/
    object_cache.zig
    immutable_entry.zig
    eviction.zig
    coherency.zig

  storage/
    interface.zig
    sqlite.zig
    backup.zig

  transport/
    protocol.zig
    client.zig
    server.zig
    authentication.zig

  events/
    notifications.zig
    change_stream.zig
    outbox.zig

  schema/
    migration.zig
    compatibility.zig

  diagnostics/
    metrics.zig
    tracing.zig
    inspector.zig
    certifier.zig

tests/
  unit/
  integration/
  model/
  crash/
  protocol/
  migration/
  workloads/
```

Pin the compiler version and dependency hashes. Compiler upgrades MUST be explicit, separately tested changes rather than incidental build-environment updates.

## Acceptance tests

These tests define release gates, not optional examples.

| ID | Scenario | Expected result |
|---|---|---|
| T-01 | Create object, commit, restart | Same OID and values resolve |
| T-02 | Create object, abort | OID does not resolve and is never reused |
| T-03 | Evict object from cache | Handle still resolves through storage |
| T-04 | Resolve object through wrong typed handle | Class mismatch |
| T-05 | Persist transient reference | Lifetime violation |
| T-06 | Two transactions update same edition | At most one commits without retry |
| T-07 | Write-skew scenario | One transaction aborts |
| T-08 | Empty collection query followed by concurrent insert | Dependency conflict |
| T-09 | Failed root-name lookup followed by concurrent insertion | Dependency conflict |
| T-10 | Read-only transaction observes objects changed concurrently | Commit validation rejects inconsistent/stale dependency set |
| T-11 | Assign child to parent | Both endpoints agree after commit |
| T-12 | Reparent child multiple times | Only final inverse membership remains |
| T-13 | Change indexed member key | Old entry removed; new entry resolves |
| T-14 | Concurrent unique-key insertion | One succeeds; other rejects |
| T-15 | Swap two unique member keys in one transaction | Succeeds if final state is valid |
| T-16 | Abort after inverse maintenance | No relationship side effects persist |
| T-17 | Delete parent with owned children | Entire configured cascade is atomic |
| T-18 | Create ownership cycle | Rejected |
| T-19 | Delete referenced object with restrict policy | Rejected |
| T-20 | Lose commit response | Outcome lookup resolves original result |
| T-21 | Retry same key with changed request | Rejected |
| T-22 | Retry expired, collected request | Rejected; never re-executed |
| T-23 | Crash after durability but before invalidation | Change delivery resumes after restart |
| T-24 | Disconnect cache client during updates | Reconnect cannot serve old cache as authoritative |
| T-25 | Invalidate object with active immutable reader | Existing returned value remains unchanged |
| T-26 | Fail allocation during relationship planning | Clean abort; no leaked partial durable state |
| T-27 | Crash at each migration boundary | Old or new coherent schema, or explicit maintenance recovery |
| T-28 | Corrupt derived dictionary entry | Certifier detects it |
| T-29 | Backup under concurrent writes, then restore | Coherent restored database |
| T-30 | Oversized cascade or remote request | Predictable resource-limit failure |
| T-31 | Class with `auto_ids`: derive class/property/relationship ids, partial override, inheritance | Deterministic ids, overrides win, inherited ids retained; rename documented as schema change |
| T-32 | Auto-increment property: per-owner + global scopes, abort/restart, explicit import | Monotone never-reused values; imports prime counters durably; later changes rejected as `AutoIdImmutable` |
| T-33 | Class-extent scan (`allInstances`): base + subclass instances, read-your-writes, concurrent create/delete | Deterministic serial-order extent; concurrent membership changes conflict as `instance_conflict`; updates do not conflict |
| T-34 | Delete a parent created in the same transaction (cascade / nullify / restrict children staged in that transaction) | Cascade children never commit; nullify children commit cleared; restrict rejects the commit |

### Generative testing

The project SHOULD implement a small reference model using ordinary in-memory maps.

Generate random sequences of:

- Object creation.
- Property updates.
- Relationship assignment.
- Rekeying.
- Collection changes.
- Deletion.
- Commit and abort.

Compare committed runtime state against the reference model after every successful transaction.

### Crash testing

Inject failures around:

- Outcome persistence.
- Mutation application.
- Backend commit.
- Response transmission.
- Change publication.
- Migration checkpoints.

Process-kill testing alone is not sufficient to simulate all power-loss and partial-I/O conditions. Storage fault injection SHOULD be used for the durability contract.

## Performance evaluation

No throughput target is asserted until measured on declared hardware and durability settings.

Benchmark at least:

| Workload | Primary measurement |
|---|---|
| Repeated object reads | Fetch latency, decode cost, cache efficiency |
| Reference traversal | Fetch count and batch effectiveness |
| Independent object updates | Commit throughput |
| Shared collection inserts | Contention and validation abort rate |
| Member-key updates | Relationship/index overhead |
| Parent-child deletion | Work amplification and transaction size |
| Remote batched reads | Round trips and transferred bytes |
| Notification fan-out | Backlog and delivery latency |
| Long-running readers | Snapshot age and WAL growth |
| Schema migration | Conversion rate and maintenance duration |

Report:

- Median, p95, and p99 latency.
- Throughput.
- Conflict rate.
- Allocations and peak memory.
- Storage growth.
- Bytes transferred.
- Durability configuration.
- Dataset size and access distribution.

Performance work MUST NOT remove read dependencies or skip relationship validation to improve benchmark numbers.

## Implementation milestones

### P0: persistent object core

Deliver:

- Metadata registration.
- Stable OIDs.
- Typed references.
- Object codec.
- Persistent creation/read/update/delete.
- Process-local transients.
- Snapshot transactions.
- Serializable validation.
- Basic persistent collections.
- Durable commit outcomes.
- Restart recovery.
- Fault-injection harness.

**Exit criterion:** T-01 through T-10, T-20 through T-22, and relevant recovery tests pass.

> [Reconciled 2026-12-05 (conformance pass tranche 3)] All four milestones are
> DELIVERED on this tree; the wording above predates the wire-protocol
> versioning scheme and is kept as the original design text. The shipped
> compatibility gate is the protocol version in
> `src/transport/protocol.zig` (`protocol_version`, v19 as of the
> 2026-12-08 re-audit) plus
> the schema-stability rules in "Metadata and schema registry": a release
> pins ONE protocol version, cross-checked against the vendored SQLite
> amalgamation version at every `Database.open`, and clients negotiate
> through `open_session`. Milestone exit is now audited as: the acceptance
> band T-01..T-34 referenced by tests in `tests/` (verified programmatically
> in the conformance audit), the generative tester green on all seeds in
> Debug AND ReleaseSafe, and the reconciliation table in "Implementation
> status" current with the shipped protocol version.

Do not begin distributed caching until this core is demonstrably correct.

### P1: complete local manager

Deliver:

- Automatic inverses.
- Member-key dictionaries.
- Deferred collection persistence.
- Reference-edge tracking.
- Ownership and cascading deletion.
- Shared transients.
- Offline migrations.
- Logical certifier.
- Inspection and tracing.
- Backup/restore.

**Exit criterion:** Local object, relationship, migration, and certification acceptance tests pass under randomised workloads.

### P2: distributed object runtime

Deliver:

- Authenticated authority daemon.
- Remote sessions and transactions.
- Batched object operations.
- Node caches.
- Snapshot-aware cache validation.
- Ordered invalidation stream.
- Reconnect/resynchronisation.
- Registered server execution.
- Runtime notifications.
- Durable outbox.

**Exit criterion:** Embedded and remote modes pass the same semantic test suite, plus disconnect, retry, and replay tests.

### P3: advanced capabilities

Deliver selectively:

- Conditional relationships.
- Runtime dynamic properties.
- More efficient cache validation or leases.
- Finer-grained collection conflict tracking.
- Online migration preparation.
- Read-only replica integration.
- CDC adapters.
- Schema-layer method extensions.

Each optimisation MUST preserve the earlier invariants or explicitly introduce a separately named consistency mode.

## Decisions that must remain explicit

Before implementation diverges from this specification, record an architecture decision for:

- Changing isolation guarantees.
- Introducing mutable borrowed object pointers.
- Allowing disconnected writes.
- Adding multiple writer authorities.
- Making inverse endpoints independently writable.
- Permitting arbitrary relationship conditions.
- Mixing persistent and transient transaction domains.
- Changing identity or encoding formats.
- Weakening durability.
- Removing durable retry protection.
- Adding automatic persistent garbage collection.

The central engineering rule is:

> **Build a transactional managed-object graph, not a serialisation library with an object cache attached.**

The essential contract is that a mutation to a managed object has one coordinated meaning across its durable state, references, inverse relationships, collection keys, editions, cache visibility, and diagnostics.
