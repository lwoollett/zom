# zom-auction-house

A live auction house that exercises **all three faces of zom** in one
system: the embedded managed-object database, an HTTP-served live board,
and authenticated remote clients trading over the wire protocol with a
live change stream.

```sh
zig build run-auction-house -- serve --seed    # terminal 1 (authority)
zig build run-auction-house -- bid --as alice  # terminal 2 (bidder)
zig build run-auction-house -- house           # terminal 3 (auctioneer)
open http://127.0.0.1:7910                     # browser (live board)
```

## The floor

![The Saleroom — live auction board](docs/board-desktop.png)

Desktop above; phones reflow to a single column (`docs/board-mobile.png`).
The board is "The Saleroom": warm cream paper, ink typography, one oxblood
accent, Roman lot numerals, dotted-ledger bid lists — a printed catalog that
happens to be live. The terminal consoles mirror it (double-rule masthead,
Roman numerals, dotted leaders). Design notes: `../../.impeccable/DESIGN.md`.

## Bidding from the browser — paddles

The board is not just a monitor: click **collect a paddle** (top right),
claim a name and passphrase, and every open lot grows a bid row on its
ledger line — pre-filled at the floor (`next $X`), written on the dotted
leader, sent as `raise`. Bids travel the same wire path as the terminals
(the authority loops back to itself over TCP), so races, floors and
freezes behave identically. `paddles` in the auctioneer console lists
who holds which number (№ I, № II …). Passphrases are bcrypt-hashed;
sessions are cookie-backed (`HttpOnly`, `SameSite=Strict`), 12h.

## The rostrum & the hammer's pace

The auctioneer can now run the room from the browser: sign in via
**the rostrum** (top right; passphrase from `--house-pass`, printed at
startup, default `rostrum`) and the desk becomes the consignment desk —
title, description, reserve, `consign the lot`. Every lot entry grows
**bring the hammer down** / **thaw · reopen for edits** controls, and the
paddles list sits under the desk.

Lots are **paced**: each consigned lot closes after `--window-secs`
(default 180; seeded lots join when set; `0` = manual close only). The
board counts down under each price — `closes 4:32`, then oxblood
`going once`/`going twice` in the final 30s, `calling it…` at zero.
**Soft close**: a bid landing inside the final 30s pushes the hammer out
to bid-time + 30s, exactly once per bid — sniping just feeds the room.
Scheduled closes run the same settle method as the console, so the
SOLD stamp, winner row and audit trail are identical.

## Architecture

```text
                    ┌─────────────────── serve ────────────────────┐
                    │                                              │
  embedded zom db ──┤── wire authority :7900  (auth, settle method)├── house / bid consoles
  (WAL, durable,    │                                              │    (remote clients)
   event-logged)    │── HTTP board :7910   (reads embedded db)     ├── browser (2s poll)
                    └──────────────────────────────────────────────┘
```

One process owns the database. Auctioneer and bidder consoles are
**remote clients** — separate processes, wire protocol, session auth.
The HTTP board is the kanban-web pattern inside the authority: a
read-only view served straight from the embedded database.

## The domain model

```text
House (singleton, root "house")
  └── Lot    [member key = lot_no, unique]        rel 300
        ├── Bid   [member key = rank = -amount]   rel 301
        └── winner: Bid [plain inverse, nullify]  rel 302
```

Three deliberate modeling choices:

- **`rank` is the negated bid amount.** Member-key dictionaries iterate
  in ascending key order, so ascending rank is descending amount — the
  top bid is always the first entry, and pricing a lot needs only the
  keys, never the payloads.
- **Bids are frozen at creation**, inside the same transaction that
  creates them. A bid can never be edited — not by the bidder, not by
  the auctioneer, not after restart.
- **`settle` freezes the lot** (status + hammer price + winner) into an
  immutable audit record. `tamper` in the auctioneer console proves it:
  `ImmutableViolation`, every time.

## What each zom mechanism does here

| mechanism | in the auction house |
|---|---|
| typed classes | `House` / `Lot` / `Bid` structs with `pub const zom` metadata |
| member-key dictionaries | lots ordered by number; bids ordered highest-first |
| references + cascade | withdrawing a lot deletes its bids atomically |
| freeze / thaw | bids immutable at birth; lots immutable after the hammer |
| optimistic transactions | bids validate their whole read set at commit |
| conflict kinds | losing an outbid race = `collection_conflict` |
| authority methods | `settle` runs server-side, atomic, via `executeMethod` |
| change stream | `watch` redraws the floor on every commit |
| edition caching | `lots` re-reads unchanged objects for ~zero bytes |
| durability | kill the server mid-auction; restart; the frozen audit trail is intact |

## The outbid race

Two bidders, same lot, same moment:

```text
alice: begin → read lot → read bid dictionary → create bid → commit ✓
bob:   begin → read lot → read bid dictionary → create bid → commit ✗
        → collection_conflict (the dictionary changed underneath)
        → re-read fresh state → bid again ✓
```

The losing transaction is *detected* by serializable validation — the
bid dictionary read is a dependency, and it changed. The console
retries transparently and tells you when it happened:

```
outbid race lost ×1 — retried against fresh state
bid accepted: $1,350.00 on lot #1 (serial 7, commit 5) — frozen on arrival
```

## Console reference

**house** (auctioneer): `new <title> | <reserve> [desc]` · `lots` ·
`close <lot#>` (settle + freeze) · `tamper <lot#>` (watch it bounce) ·
`thaw <lot#>` (admin) · `rm <lot#>` (cascade) · `stats` · `quit`

**bid** (bidder): `lots` · `bid <lot#> <amount>` · `rebid <lot#>`
(auto-bid the floor) · `watch` (live floor, redraws on every commit) ·
`ticker` (drain the change stream once) · `stats` (watch `bytes_recv`
stay flat on unchanged data) · `quit`

Both consoles take `--exec "cmd; cmd"` for scripted runs (used by the
smoke tests).

## HTTP board

- `GET /` — the live floor (The Saleroom — live SSE stream with FLIP ledger reordering on outbids, fresh-ink new bids, oxblood sweep on change, SOLD rubber-stamp at the hammer; 2s poll fallback when disconnected)
- `GET /api/state` — JSON snapshot: lots, reserves, statuses, top-3 bids

## Testing

`zig build test` includes the auction integration suite
(`auction_test.zig`): consign → bid race → conflict retry → immutable
bid tamper rejection → settle (sold / passed-in) → lot tamper rejection
→ **restart persistence** (frozen audit trail survives) → thaw →
cascade withdrawal. All against a real authority over real sockets.

## Flags

```sh
serve [--db PATH] [--wire 7900] [--http 7910] [--seed] [--token HEX32]
house|bid [--host 127.0.0.1] [--port 7900] [--token HEX32] [--as NAME] [--exec "..."]
```

The default token is `A7A7…A7` (32 hex chars). Pass the same `--token`
to every process in a custom deployment.
