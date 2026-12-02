# dungeon (design)

A tiny multiplayer MUD-style dungeon on the zom runtime.

## Why this example
First example to combine: member-key dictionaries as a **graph edge
index** (exits), **conditional relationships** (locked doors), and
**freeze** (the immutable quest log) — on top of the already-shown
surfaces (extent scans, auto-increment, notifications, remote wire).

## Doors (conditional relationships, added 2026-12-02)
`Door` hangs in a room via `from` (cascade owner, member_key = name,
condition = `open == true`). The owner's door index only lists OPEN
doors: a locked door holds no member-key slot, so `findDoor` /
`goThroughDoor` cannot see it — the ABSENCE of the index row is the
closed state (clinic's cancelled-slot semantics, opposite sign).
`unlock` flips the condition field; the commit re-indexes the row in
(or out, on `lock`) and bumps the owner's edge-version token, so a
concurrent door-index read conflicts. Console: `door`, `unlock`,
`lock`, `go-door`.

## Class graph
  World (singleton, root "dungeon")
    ├── rooms : DictRef(Room, str)      unique member key = room name
    ├── players : SetRef(Player)        owned set
    └── log : SeqRef(LogEntry)          immutable quest log (frozen)

  Room
    ├── exits : DictRef(Room, str)      unique member key = direction
    └── occupants : SetRef(Player)      inverse of player.room

  Player
    ├── room : ?Ref(Room)               inverse member-key? plain rel
    ├── name (unique via world index)
    └── hp, inventory : SetRef(Item)

  Item  (name, kind, atk/def bonuses)

  LogEntry (frozen at create: turn no, text)

## Mechanics
- `go <dir>` — transactional move: member-key seek on room exits;
  conditional door (condition = .open) rejects with conflict when shut.
- `take` / `drop` / `inv` — set membership moves item between player
  and room extent (dynamic props for item stats).
- `fight` — server-executed method (deterministic damage from stored
  stats, no wall-clock — replayable via request keys).
- notifications: moving into a room notifies its occupants (wire demo).
