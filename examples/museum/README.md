# zom-museum

A collection catalogue that exercises the schema-over-time surfaces no
other example touches: **single inheritance**, **dynamic properties**,
the **embedded raw payload face**, and an **online-prepared migration**
between two layouts of one class — plus the `Date`/`Decimal` blessed
scalars, `backupTo`, and the certifier.

```sh
zig build run-museum -- --seed
```

## The model

```text
Gallery
  └── Exhibit (BASE — accession auto-increment per gallery, member key
        |        = accession, unique: BOTH subclasses share one ledger
        |        and one per-gallery counter)
        ├── Painting  (medium, height_cm)
        └── Sculpture (material, weight_kg)

Card — one class id, TWO layouts:
  CardV1 (layout 1: width_mm + height_mm)   ← the `legacy` mode writes these
  Card   (layout 2: dimensions "WxH")       ← the current binary reads these
```

A subclass declares `.inherits = Exhibit` and redeclares the inherited
fields with the parent's types (validated comptime — Zig has no field
inheritance; property ids are the ABI). Subclass instances join the
ancestor's dictionaries implicitly; redeclaring an inherited
relationship is a compile error.

## The migration story (three processes)

```sh
zig build run-museum -- --db m.db legacy   # 1. legacy process writes v1 cards
zig build run-museum -- --db m.db evolve   # 2. shadow batches → activate
zig build run-museum -- --db m.db cards    # 3. current layout reads them
```

- `legacy` registers the v1 layout and writes five cards.
- `evolve` registers **nothing** — the migration plan is self-describing
  (class id + target layout + payload transform). Phase 1
  (`migrationShadowStep`) transforms rows in bounded batches while the
  database stays live; phase 2 (`migrationActivate`) is one atomic
  exclusive window that applies fresh shadows and re-transforms anything
  that changed mid-flight (stale shadow ⇒ live re-transform).
- The current binary then reads v2 rows (`"840x600"` dimensions); a
  v1-registered process gets `SchemaMismatch` — layout versions belong
  to releases.

## Console reference

**collection**: `seed` · `galleries` · `ledger <gallery>` (the inherited
member-key dict — paintings + sculptures in accession order, base-typed
reads, subclass `cast` for the detail line) · `what <serial>`
(`instanceOf` matrix + `cast`)

**dynamic properties** (curator fields, defined at runtime):
`fields` · `field add <Class> <name> <kind>` (text/int/uint/bool/
decimal/date/time/timestamp) · `field set <serial> <name> <value>` ·
`field get <serial> <name>` — decimal takes `"5250.00"`, date/time/
timestamp take epoch-ms units

**raw payload face** (schema-less access): `cards` · `raw list` (serial,
class, layout, payload size) · `raw get <serial>` · `raw rename
<serial> <title>` (`updateRaw` — the object's OWN class only; the
wrong class is a `ClassMismatch` error)

**housekeeping**: `backup [path]` · `stats` (schema epoch included) ·
`certify` · `quit`

Default database: `~/.museum.db` (`--db PATH` to override).

## Testing

`zig build test` includes the museum suite (`museum_test.zig`): the
inherited ledger with cross-subclass per-gallery numbering, the
cast/instanceOf matrix, restrict policy, dynamic properties (define,
set, get, unset — with the certifier green afterwards), the raw face
round-trip and the class-immutability guard, the full migration
(including a mid-flight legacy write forcing a fresh re-transform at
activation, post-activation epoch rejection, and a **post-migration
write through a reopened handle**), backupTo restore, and Date/Decimal
formatting.
