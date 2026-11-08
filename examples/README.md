# zom examples

One application demonstrating the zom Managed Object Runtime end to end:

| Example | UI | Mode | Features demonstrated |
| --- | --- | --- | --- |
| [auction-house](auction-house/) | Terminal ×2 + browser | All three at once | One system: authority (embedded db + wire protocol + HTTP board), auctioneer/bidder consoles as remote clients — optimistic bidding with conflict retry, auto-increment lot/paddle numbering, member-key dictionaries, immutable bids, atomic settle method, live change stream, restart durability |

Run it:

```sh
zig build run-auction-house -- serve --seed   # terminal 1 (authority)
zig build run-auction-house -- bid --as alice # terminal 2 (bidder)
zig build run-auction-house -- house          # terminal 3 (auctioneer)
open http://127.0.0.1:7910                    # browser (live board)
```

Or build the binary: `zig build examples`
