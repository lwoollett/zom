# S4.1 — Collection-valued properties (owned collections)

Status: DELIVERED (2026-11) — schema owner columns + in-place migration
(index created post-ALTER — the fresh_only trap), codec reference-tag
reuse, registry `CollectionPropDesc`, commit walk
(`validateOwnedCollections`/`applyOwnedCollections`), cascade capture
at every payload-loss site (typed delete, `deleteBySerial`, cascade
discard, cascade delete), set-site held-value history, certifier
both-direction check, events (sweep-pinned), `create_sequence` wire op
(protocol v4), T-36 suite + remote parity test, spec section.

DELIVERY NOTES (what the design got wrong, fixed en route):
- Pure commit-side derivation from committed payloads misses SAME-TX
  INTERMEDIATE values (attach a, replace with b before commit: a's
  death is invisible). Held values are recorded at the SET site
  (mutation-site capture, not coalescing — same discipline as the
  member-purge fix).
- `deleteBySerial` (the raw/remote delete path) duplicates the typed
  delete's two branches and initially missed the capture hooks — every
  payload-loss site needs them; grep `discardOwnedCollections` for the
  full set when adding paths.
- Recovery DDL creates indexes before column migrations run: an index
  on a to-be-ALTERed column makes every legacy reopen fail. New-index
  entries that depend on migrated columns must be `fresh_only` and be
  created by the migration itself.

FOLLOW-UP: the generative tester's op palette does not yet create
collection-valued properties (its fixture classes have none, so it
stays green but unexercised) — extend the oracle when the Array-class
converter emission makes owned collections common. The converter now
emits `?SeqRef(T)` owned fields for ByTimeAdded dictionaries;
Array-class emission (`seats: ?SeqRef(Player)`) is the immediate
next step now that the runtime capability exists.

Originally: first P1 item of the converter plan
(docs/plans/jade-zom-converter.md), replacing the `*_seq: i64` +
`collectionFromSerial` indirection the converter emits 5× per app.

## Consumer surface

```zig
pub const Root = struct {
    pub const zom = .{ .auto_ids = true, .layout_version = 2 };
    /// OWNED collection: lifetime bound to the owner's property value.
    activity: ?zom.SeqRef(Activity) = null,
};

const root = try models.ensureRoot(&tx);
const seq  = try tx.createSeq(Activity);          // unowned at birth
try tx.set(root, .activity, seq);                 // attach → OWN
try tx.seqAppend(seq, act1);
const back = (try tx.get(root, .activity)).?;     // ?SeqRef(Activity)
```

`SetRef(T)` and `DictRef(T, K)` fields follow the same shape
(`zom.DictRef(T,K)` implies key-kind match too).

## Semantics (the ownership principle)

OWNED = lifetime bound to a non-null property value. Everything below
follows from that one sentence:

1. **Attach** (`tx.set(owner, .p, coll)` where the declared field type
   is a collection ref): validates + records ownership; the property
   payload stores the collection serial (see Codec).
2. **Owner deletion ⇒ collection deletion** (commit-time planner): the
   owned collection OBJECT and its entries are deleted in the same
   commit. **Members are NOT deleted** — members are independent
   objects whose lifetimes ride their own relationships (the dealer
   CardArray pattern: cards hang off the deck ref, not the array).
3. **Replace** (`tx.set(owner, .p, other)` while non-null): the OLD
   owned collection is deleted at commit; the new one becomes owned.
4. **Set null**: deletes the owned collection at commit (a bound
   collection cannot outlive its slot being non-null).
5. **Exclusive ownership**: attaching a collection already owned (in
   committed owner columns or another tx's staged attach… staged
   attaches are per-tx, so: committed ownership by a DIFFERENT owner
   property) is a DETERMINISTIC ERROR `CollectionAlreadyOwned`
   (application-rule violation, not a conflict — same class as
   `OwnershipCycle`). Theft is a bug, not a feature.
6. **Type match**: declared `SeqRef(Activity)` requires the target
   collection to have `element_class_id == classIdOf(Activity)` and
   key_kind == sequence (dict: + key kind from `K`, uniqueness from
   the declared DictRef usage at create). Mismatch ⇒ `InvalidReference`
   at commit, judged on the FINAL staged payload (INV rule 5).
7. **Locality**: the collection's `database_id` must equal the local
   db (collections are local objects; cross-db serials are invalid).

Not relationships: collection-valued properties do NOT create
`reference_edges`, have no `.on_delete` policy of their own (the
policy IS delete-with-owner), no inverses, no member-key interaction.
They are ownership links, a distinct concept.

## Storage (AGENTS step 1 — storage first)

The spec reserved this in "Persistent collections" (`owner_oid,
owner_property_id, if owned`) — now implemented:

```sql
collections:
  + owner_serial       INTEGER NOT NULL DEFAULT 0,   -- 0 = unowned
  + owner_property_id  INTEGER NOT NULL DEFAULT 0
  + INDEX collections_owner ON (owner_serial)
```

One `schema_ddl` entry edit (fresh DDL + idempotent recovery both
regenerate); existing DBs get the columns via the existing
`pragma_table_info` + `ALTER` path. 0/0 means unowned — no sentinel
object needed.

## Codec

- `ids.zig`: `isCollectionRefType(FT)` — hasDecl `zom_collection`
  (the discriminators already exist on Set/Seq/DictRef).
- `supportedFieldType` accepts `?SetRef(T)`, `?SeqRef(T)`,
  `?DictRef(T,K)` and non-optional variants (non-optional = must be
  non-null at commit, symmetric with `Ref(T)`).
- **Encoding reuses the `.reference` tag byte-for-byte** (24 bytes:
  database_id + serial). The declared field type — not the payload —
  distinguishes collection-valued props, so `readProperty`, raw ops,
  and the wire carry them unchanged. (The legacy i64-serial pattern
  keeps its int encoding; the two coexist; no migration.)
- decode constructs via `fromOid`.

## Transaction layer (AGENTS step 2)

- **Staging**: property values already stage as payload bytes — reads
  need nothing new. New per-tx map
  `owned_collections: { serial → { owner_serial, property_id, replaces_serial? } }`,
  filled by the typed `tx.set`/`tx.create` paths (comptime-detected
  collection ref field), consulted for exclusivity + replace.
- **Read dependencies**: collection-valued props record an
  `entry_read_set`-style dependency? NO — they are WRITES the owner
  performs; reading `tx.get(owner, .p)` reads the owner's payload
  (existing object-edition dependency). The attach's validation reads
  the collections table (revision-token style: record
  `collections.revision`? see Open questions).
- **Commit** (`commit.zig`):
  - `planDeletions`: when an object is deleted, resolve its FINAL
    payload's collection props (staged walk, writer-connection
    discipline for committed rows) + queue owned serials; deleting a
    collection removes `collections` row + `collection_entries` rows;
    recursion safe (members unaffected; nested owned props of deleted
    objects handled by the same queue walk).
  - Apply: upsert owner columns for attaches; delete rows for
    replaced/detached/deleted.
  - `hasCollectionWrites`: must be true for any tx touching owned
    collections (member purge interplay — the delete-of-created trap
    from the auto-ids pass applies here too).
  - `computeDigest`: owned-collection DELETION is a new mutation
    class — the deleted serials enter the digest input (attach/replace
    are already covered by the owner's payload edit, but the deletion
    side is not derivable from the payload alone when the owner is
    ALSO deleted — cover serials explicitly; AGENTS: idempotency keys
    cover every mutation class).
- **Validation order**: same-tx created collections may be attached
  (created_collections map); committed collections validated against
  the writer connection inside the open transaction.

## Events (AGENTS step 3)

- `collection_owned` — serial, owner_serial, property_id (covers
  attach AND replace; replace logs twice: owned by new + deleted old).
- `owned_collection_deleted` — serial, owner_serial, cause
  (owner_deleted | replaced | detached).
- Both registered in `tests/event_log_sweep_test.zig`.

## Remote surface (AGENTS step 5)

- New op `create_sequence` (mirror of the existing set/dict raw ops —
  currently sequences have NO raw create), dispatch case, RemoteTxn
  mirror `createSeq`, client-facing export. `protocol_version` 3 → 4.
- Collection-valued props ride create/update payloads unchanged;
  server-side commit enforces ownership identically (embedded ==
  remote, same code path).

## Certifier (both directions, INV rule 7)

- Every `collections` row with `owner_serial != 0` ⇔ the owner object
  exists and its FINAL payload's `owner_property_id` equals the
  collection's serial (and class layout still declares that prop a
  collection ref).
- Every non-null collection-ref property in a payload ⇔ the target
  row exists with owner columns pointing back.
- Failure = certification error (repair-pass material).

## Generative tester

Oracle: map (owner_serial, property_id) → owned collection serial.
Ops: attach (create+set), replace, detach (null), delete owner,
steal (expect `CollectionAlreadyOwned`), wrong-elem attach (expect
`InvalidReference`), restart. Model vs runtime compared after every
commit; fix the runtime, never the model.

## Tests (AGENTS step 4)

New suite `tests/collection_props_test.zig` (T-36) + sweep entries:

1. Attach/read round-trip; read-your-writes inside the tx.
2. Owner delete cascades: collection + entries gone, members ALIVE
   (assert post-commit — planner applies at commit).
3. Replace deletes old; set-null deletes; re-attach after null works.
4. Exclusivity: second attach of a committed-owned collection errors
   `CollectionAlreadyOwned` (and the tx rolls back cleanly).
5. Wrong element class / wrong kind (Seq vs Set) / cross-db serial →
   `InvalidReference`.
6. Created-then-deleted owner discards its created collection (no
   orphan rows — the purgeStagedMemberAdds trap class).
7. Restart persistence: owner columns survive; certifier green;
   `collectionFromSerial` still resolves.
8. Frozen owner cannot be deleted ⇒ collection survives (transitive).
9. Remote: createSeq + attach + owner-delete cascade over the wire.
10. Digest/idempotency: replayed commit request keys stay distinct.

## Decisions (made here, flagging for review)

| # | Decision | Rationale | Alternative rejected |
|---|---|---|---|
| D1 | Replace/null DELETE the old owned collection | "owned = lifetime bound"; dangling unowned collections are GC garbage nobody asked for | orphan-on-detach (silent garbage) |
| D2 | Exclusive ownership, deterministic error | each owned collection is created FOR its slot; theft is a bug | steal/last-writer-wins (cross-object read-your-writes hole) |
| D3 | Reuse `.reference` tag | payload/wire compat for free; type from declaration | new tag (migration churn, no gain) |
| D4 | No member deletion | members' lifetimes ride their own relationships (dealer cards⇢deck) | member cascade duplicates relationship policies |

## Open questions — RESOLVED

- OQ1: commit-time validation inside the write transaction (AGENTS-3
  discipline) — no read dependency; the remote parity test proves the
  raw path attaches and cascades identically.
- OQ2: `updateRaw`/remote payloads work unchanged — validation is
  payload-derived; proven by the wire test's hand-built payload.
- OQ3: no new counter (collection_props checks ride the existing
  per-object/per-collection passes).

## Spec updates

- "Persistent collections": owned-collections subsection (owner
  columns, lifetime binding, member independence).
- "Deletion and ownership": owned-collection cascade in the ownership
  graph section.
- Wire protocol: version 4, `create_sequence` op.
