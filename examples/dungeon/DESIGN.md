# dungeon (design)

A tiny multiplayer MUD-style dungeon on the zom runtime.

## Why this example
First example to combine: member-key dictionaries as a **graph edge
index** (exits), **conditional relationships** (open/closed doors), and
**freeze** (the immutable quest log) — on top of the already-shown
surfaces (extent scans, auto-increment, notifications, remote wire).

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
