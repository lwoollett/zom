# Surface brief — auction-house browser board + terminals

Scope: the live floor at `/` served by `zom-auction-house serve` (embedded
HTML in `examples/auction-house/serve.zig`) and the console renderers in
`examples/auction-house/ui.zig`. Visitor mode: **Operate** — the room is
monitored at a glance; signed-in paddle holders bid from the same page
(the registrar desk + per-lot ledger bid rows, added 2026-11 without
changing the committed world).

## Direction contract

THESIS: the floor reads as a printed auction catalog — lots as ledger
entries under a masthead, not a dashboard of cards. Refuses: dark
dashboard + status pills + card grid.

OWN-WORLD: warm paper ground, ink, hairline rules; one oxblood accent
reserved for live moments (current leader, hammer price, change blip).
Serif display (Iowan/Palatino/Georgia), mono only for the money ledger.
Roman lot numerals; double-rule masthead.

PACING: lots close on windows (--window-secs), soft-close extends 30s
per late bid; countdowns in the price block; the rostrum (house
sign-in) consigns, hammers, and thaws from the browser.

STORY: the visitor glances, sees which lot leads and at what price, and
feels the room's pace through the change blip — no interaction needed.

FIRST VIEWPORT: masthead (HAMMER + live · changes counter), double rule,
then single-column catalog entries: LOT numeral | title/description +
bid ledger with dotted leaders | right-aligned price block + status.
Empty state names the cause and the console command. One authored
motion: changed entries get an oxblood underline sweep under the title,
once per change; the live dot blips per changed poll; no loops.

FORM: user-selected direction "The Saleroom" (session question, preview
approved). Code-led.

FINISH: unreviewed and undocumented is unfinished; this build ends with
the finish review, the verdict, DESIGN.md, and every shipping raster
carrying its provenance.
