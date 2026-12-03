# zom examples

Applications demonstrating the zom Managed Object Runtime end to end:

| Example | UI | Mode | Features demonstrated |
| --- | --- | --- | --- |
| [auction-house](auction-house/) | Terminal ×2 + browser | All three at once | One system: authority (embedded db + wire protocol + HTTP board), auctioneer/bidder consoles as remote clients — optimistic bidding with conflict retry, auto-increment lot/paddle numbering, member-key dictionaries, immutable bids, atomic settle method, live change stream, restart durability |
| [jukebox](jukebox/) | Terminal (REPL) | Embedded | Collections: persistent sets, multi-dictionaries, ordered sequences with in-place `seqSwap`, owned collection-valued properties, compound member keys, class-extent scans, TimeStamp scalars |
| [museum](museum/) | Terminal (REPL + modes) | Embedded | Schema over time: single inheritance (cast/instanceOf, inherited ledgers + auto-increment), dynamic properties, the raw payload face, online shadow migration between layouts, Date/Decimal scalars, backupTo |
| [till](till/) | Terminal ×3 | Authority + clients | Durability: request-key idempotency with fault-injection crash windows (lookupOutcome recovery, single-use keys, watermarks), durable outbox with per-consumer acks, session + shared transients, notifications, allocateIds |
| [garage](garage/) | Terminal ×2 | Authority + client | Inheritance + the remote wire face together: subclass creates over the wire, one shared per-fleet auto-increment ledger across subclasses, the polymorphic base-class extent scan, payload-level subclass discrimination, the inherited member-key dictionary (cross-kind duplicate regs), splice-safe base-typed writes, base-class update claims rejected, wire schema discovery |
| [pager](pager/) | Terminal ×3 | Authority + clients | Outbox + notification topic targets together: raise (create + durable event atomic in one wire transaction), the authority wakes via a `Subscription.topic` subscriber, exactly-once digest replay with per-consumer acks, payload-rewrite status updates + freeze, duplicate-raise atomicity |
| [dungeon](dungeon/) | Terminal (REPL) + serve/desk | Embedded + authority/clients | The room graph: member-key dictionaries as graph edges (`go north` is one dict seek), take/drop as set-membership moves, deterministic combat (replayable, no RNG/wall clock), freeze for the immutable quest log; the desk drives it over the wire — ref splices, comptime-derived ids, co-occupant visibility across clients, the quest log on the durable outbox |

Run it:

```sh
zig build run-auction-house -- serve --seed   # terminal 1 (authority)
zig build run-auction-house -- bid --as alice # terminal 2 (bidder)
zig build run-auction-house -- house          # terminal 3 (auctioneer)
open http://127.0.0.1:7910                    # browser (live board)
```

Or the jukebox: `zig build run-jukebox -- --seed`; the museum:
`zig build run-museum -- --seed`; the till: `zig build run-till -- serve --stock`; the garage: `zig build run-garage -- serve --seed`; the pager: `zig build run-pager -- serve`.

Or build all seven binaries: `zig build examples`
