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

- Display/serif: `"Iowan Old Style", "Palatino Linotype", Palatino, Georgia, serif` — masthead, titles, big prices. System stack on purpose: the board ships inside a single offline binary; no web fonts. Lot numerals use oldstyle figures (`oldstyle-nums`), the catalog voice.
- Mono (`"SF Mono", ui-monospace, Menlo, Consolas`): the money ledger and the live line only — measurement data.
- Lot numbers are Roman numerals (`LOT I`, `LOT II` …) set large in the serif; terminals render the same numerals (`ui.toRoman`).

## Structure

- Masthead: `HAMMER` letterspaced caps + italic tagline; right-aligned live line (`live · N changes` — N counts changed renders, honest client-side).
- Double rule: 3px + 1px ink lines — the catalog signature.
- Entries, not cards: single column ≤920px; each lot is `LOT numeral | title + italic description + bid ledger | right-aligned price block`; hairline separators. Numerals hang right-aligned into the gutter, hugging the entry like a set catalog; the money amount (28px tabular lining) is the biggest number on the page.
- Ledger rows: rank, ● (oxblood, current leader only), bidder, dotted leader, tabular amount. Winner keeps ● on SOLD.
- Empty state names the cause and the exact console command.
- Colophon: two small-caps truths (`hammer · a live zom auction house` / `board streams live from the authority`).
- Paddles: the masthead's right column stacks the live line over the
  user line (quiet text links `collect a paddle · sign in`; when signed
  in, `№ XVII · name` with the numeral in oxblood + `sign out`). The
  registrar is an inline desk under the double rule — ledger-line
  fields (small-caps label, hairline underline, oxblood focus), italic
  serif title, no card box. Signed-in open lots grow a bid row on the
  ledger line: `your paddle $[input on the dotted leader] raise ·
  next $X` — the bid is literally written on the ledger. `raise` is an
  oxblood-outlined small-caps rectangle (a control, never a pill);
  hover fills it like a stamp. Messages speak the room: `bid accepted
  — paddle № II`, `bid must be at least…`, `the room is too fast —
  try again`. Input fields take plain typeable numbers (no separators);
  displays always use grouped money.
- The rostrum: house sign-in is the same desk in a third mode (house
  passphrase only; when signed in it becomes the consignment desk with
  title/description/reserve ledger-lines and the collected-paddles
  list). House controls are quiet text actions in the price column —
  `bring the hammer down` on open lots, `thaw · reopen for edits` on
  closed ones. The pace: a mono countdown under each price (`closes
  4:32`, oxblood `going once — 0:22` / `going twice — 0:07` inside the
  final 30s, `calling it…` at zero); soft closes push the countdown
  back out. Countdowns tick client-side against a per-push server
  offset.
- Windows live in zom (`Window` class, unique member key `lot_no`,
  monotonic-ms clock domain); the closer thread reuses the settle
  method via the loopback client, so scheduled and manual closes are
  indistinguishable downstream.

## Motion (each explains, none loops)

Updates arrive by server-sent events (`/api/stream`, full state per
commit, ≤250ms server-side poll; EventSource reconnects; 2s poll
fallback while disconnected). On a changed render:

- Changed entry: single oxblood underline sweep under the title
  (scaleX, 0.7s cubic-bezier(0.16,1,0.3,1)); numeral turns oxblood and
  back; the live dot blips once.
- New top bid: that ledger row dries in — fresh-ink tint fading over
  1.8s (color-only, so it survives reduced motion).
- Outbid reorder: persisting ledger rows FLIP (translateY, 0.5s
  expo-out) — the race is visible physics, not a jump-cut.
- The hammer falls: `SOLD` lands as a set rubber stamp (scale 1.8→1,
  rotate -7°→-2°, 0.55s) and stays set; a refresh mid-sale shows the
  settled stamp.

`prefers-reduced-motion` removes all spatial movement (sweep, stamp
scale, FLIP) while keeping the ink tint and state colors legible.
Connection loss: hollow dot + honest `connection lost — retrying`.

## Surfaces

- `::selection` tinted oxblood; scrollbar colored from the palette.
- `Cache-Control: no-store` — a live board is never heuristically cached; the stream endpoint speaks SSE with a 15s keepalive comment.
- Responsive ≤700px: entries stack (numeral inline, price row left-aligned with status pushed right); the desk goes full width, the bid row drops its label and wraps the hint cleanly, nothing clips.
- Accounts: bcrypt (crypt-format) passphrases, random 32-byte cookie
  session tokens (HttpOnly, SameSite=Strict, 12h), registrations and
  bids serialized behind one mutex; HTTP bids reuse the terminal wire
  path via a loopback client. Clear-text only by design: localhost.
- Terminals mirror the world: double-rule masthead (`ui.printMasthead`), Roman numerals, dotted leaders, ● leader marker.
