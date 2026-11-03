# DESIGN — zom auction-house board

The Saleroom: the live floor reads as a printed auction catalog, not a
dashboard. Chosen by the user over trading-floor dark and gallery-white
directions (2026-11-02 session).

## Palette

| Token | Value | Role |
|---|---|---|
| `--paper` | `#f6f1e5` | warm cream ground, the whole page |
| `--ink` | `#221d15` | primary text |
| `--ink-2` | `#6e6455` | secondary text, labels, colophon |
| `--hairline` | `#d8cfb8` | rules, ledger separators, dotted leaders |
| `--oxblood` | `#701f24` | the ONE accent — live dot, current-leader marker, hammer price, change sweep |

Status is typography, never chrome: OPEN = ink, SOLD = oxblood,
PASSED = italic secondary. No pills, no capsules, no card borders.

## Type

- Display/serif: `"Iowan Old Style", "Palatino Linotype", Palatino, Georgia, serif` — masthead, titles, big prices. System stack on purpose: the board ships inside a single offline binary; no web fonts.
- Mono (`"SF Mono", ui-monospace, Menlo, Consolas`): the money ledger and the live line only — measurement data.
- Lot numbers are Roman numerals (`LOT I`, `LOT II` …) set large in the serif; terminals render the same numerals (`ui.toRoman`).

## Structure

- Masthead: `HAMMER` letterspaced caps + italic tagline; right-aligned live line (`live · N changes` — N counts observed changed polls, honest client-side).
- Double rule: 3px + 1px ink lines — the catalog signature.
- Entries, not cards: single column ≤920px; each lot is `LOT numeral | title + italic description + bid ledger | right-aligned price block`; hairline separators.
- Ledger rows: rank, ● (oxblood, current leader only), bidder, dotted leader, tabular amount. Winner keeps ● on SOLD.
- Empty state names the cause and the exact console command.
- Colophon: two small-caps truths (`hammer · a live zom auction house` / `board refreshes every 2 seconds`).

## Motion (one authored moment)

On a poll whose data changed: each changed entry's title gets a single
oxblood underline sweep (scaleX, 0.7s cubic-bezier(0.16,1,0.3,1)); the
live dot blips once. No loops; `prefers-reduced-motion` collapses the
sweep to a static underline. Connection loss: hollow dot + honest
`connection lost — retrying`.

## Surfaces

- `::selection` tinted oxblood; scrollbar colored from the palette.
- `Cache-Control: no-store` — a live board is never heuristically cached.
- Responsive ≤700px: entries stack (numeral inline, price row left-aligned with status pushed right).
- Terminals mirror the world: double-rule masthead (`ui.printMasthead`), Roman numerals, dotted leaders, ● leader marker.
