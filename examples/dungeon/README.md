# zom-dungeon

A tiny multiplayer dungeon crawler — the room-graph example, now with
both faces:

| Mode | Surface | What it shows |
| --- | --- | --- |
| embedded (no args) | typed REPL | member-key dictionaries as the room GRAPH (exits by direction), take/drop as set-membership moves, extent scans for contents, deterministic combat, freeze for the immutable quest log |
| `serve` | wire authority | the typed seed + the raw face on one database |
| `desk` | remote client | join (create + roster setAdd + spawn splice), `go` as a single dictGet seek + ref splice, take (set moves + lazy pack createSet over the wire), deterministic combat as payload splices, the wire log on the DURABLE OUTBOX, co-occupant visibility across clients, change-stream polling |

```sh
zig build run-dungeon serve --seed                      # terminal 1
zig build run-dungeon desk --exec "join ronan; look; go north; fight"   # terminal 2
zig build run-dungeon desk --exec "join thora; look"    # terminal 3 — sees ronan
```

The wire face names class/property/relationship ids at COMPTIME from
the same auto_ids derivations the authority registered
(`wireClassId`/`wirePropId`/`wireRelId`) — no id redeclaration. Ref
properties are spliced as canonical bytes (garage's assign pattern);
the quest log rides the durable outbox because the protocol has no
seq-append/read ops (deliberate gap, noted in CYCLE-NOTES).

Locked doors: `Door` is the conditional-relationship showcase —
`Door.from` is cascade-owned with `member_key = .name` and
`condition = .open == true`; a locked door has NO index slot, and the
absence of the row IS the lock (clinic's cancelled-slot semantics,
opposite sign).
