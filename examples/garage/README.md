# garage — inheritance + the remote wire face

A small fleet-management system demonstrating the one combination no
other example touches: **single inheritance driven entirely over the
wire**. The museum shows inheritance embedded; the auction house and
till show the wire face — garage puts them together.

## The model

```
Fleet (singleton, root "fleet")
  └── Vehicle  [BASE: rel 310, member key = reg (unique, restrict),
                rel 311 mechanic (?Ref, nullify),
                auto-increment ticket per fleet]
        ├── Car  (seats)
        └── Bike (cc)
Mechanic (name, ?Ref(Fleet)) — rel 312 fleet, member key = name (unique,
  NULLIFY): the fleet's name-keyed ROSTER dictionary lives on the nullify
  side — duplicate hires commit to duplicate_key, but a roster row never
  protects the fleet from deletion.
```

Everything interesting is INHERITED: the relationship, its unique
member-key dictionary, and the per-fleet ticket counter are declared on
`Vehicle`; both subclasses join the same dictionary and draw from the
same ledger without redeclaring anything.

## What the wire round trip proves

- **Subclass creates** — `RemoteTxn.create` carries the SUBCLASS class
  id and a codec payload; inherited fields ride along with the parent's
  property ids.
- **Assigned tickets ride the create response** — a Car and a Bike draw
  1, 2, 3 from ONE per-fleet ledger (protocol v2 `assigned` pairs).
- **Polymorphic extent scan** — `allInstances(Vehicle)` over the wire
  returns Cars and Bikes mixed; the client discriminates kind by
  presence of the subclass's OWN property id (`decode-as-base` always
  "succeeds" via defaults, so it is NOT a discriminator).
- **The inherited dictionary serves both kinds** — `mkGet`/`mkCount` on
  the base relationship; a duplicate reg commits to a `duplicate_key`
  conflict even ACROSS kinds.
- **Base-typed writes done right** — the odometer update reads the
  actual payload, splices `odo_km` bytes in place
  (`codec.replaceProperty`), and updates with the object's OWN class
  id. Decoding as Vehicle and re-encoding would strip `seats`/`cc`
  (AGENTS rule 11, client side of the wire); claiming the base class id
  is rejected by the authority (`class_mismatch`).
- **The nullify/restrict delete asymmetry, over the wire** — deleting a
  MECHANIC succeeds silently even with vehicles naming them: the nullify
  planner clears every incoming reference in the same commit (and the
  certifier stays green after it rewrote payloads the transaction never
  staged). Deleting the FLEET while any vehicle references it is a
  deterministic commit ERROR (`DeleteRestricted`, AGENTS rule 6) — not a
  conflict value. Both policies are declared on the SAME base class and
  inherited implicitly; assigning/clearing the mechanic is a reference
  splice (`codec.replaceProperty` with tag `.reference` / `.null`).
- **A member-key dictionary on the NULLIFY side** — the roster: each
  mechanic carries `?Ref(Fleet)` with `member_key = name (unique)`, so
  the fleet owns a name-keyed dictionary of its mechanics (typed
  `mkGet`/`mkCount` on rel 312), a duplicate hire commits to
  `duplicate_key` — yet deleting the fleet nullifies instead of
  restricting: a roster row is an entry, not a protection, and the
  mechanic survives with its reference cleared.
- **Schema discovery** — `getSchema` reports the parent_class_id chain.
- **Both faces, one database** — `serve --seed` seeds through the typed
  face; the desk drives the same classes over the wire; tickets and the
  dictionary stay consistent across both, and the certifier stays green.

## Run it

```sh
zig build run-garage -- serve --seed       # terminal 1 (authority)
zig build run-garage -- desk               # terminal 2 (remote console)
```

Or scripted:

```sh
zig build run-garage -- desk --exec "list; car DEF222 rover 4; bike GGG888 valkyrie 1200; service DEF222 250; list; schema"
```

Desk commands: `list`, `find <reg>`, `car <reg> <make> [seats]`,
`bike <reg> <make> [cc]`, `service <reg> <km>`, `mechanic <name>`,
`roster`, `mechanics`, `assign <reg> <name>`, `dismiss <reg>`,
`fire <name>`, `delete <reg>`, `delete-fleet`, `count`, `schema`.
