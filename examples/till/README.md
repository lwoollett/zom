# zom-till

A point of sale built around the **durability** surfaces no other
example touches: request-key idempotency with real crash windows, the
durable outbox with per-consumer ack positions, node-shared and
session-local transients, the notification feed, and client-side serial
reservation.

```sh
zig build run-till -- serve --stock                        # terminal 1
zig build run-till -- till --exec "scan flat-white; charge --crash; charges; replay"
zig build run-till -- shipper --once                       # receipts
```

## The crash window, end to end

Every charge carries a `RequestKey` (one client id per terminal, a fresh
request id per charge, a monotonic sequence). `charge --crash` arms the
authority's `after_backend_commit` fault-injection point: the commit IS
durable (WAL, synchronous=FULL) but the response is lost. A lost
response is **not** proof of rollback — the terminal resolves it with
`lookupOutcome` and reports exactly one charge on the book:

```text
charging ticket 7 (8.30)…
  RECOVERED — durable all along (serial 3, method said 11); one charge, no double.
```

The `replay` command re-sends the identical mutation under the same key
and teaches the sharper rule: request keys are **single-use**. A
re-executed create burns a fresh serial, so its digest can never match
the recorded one — zom rejects with `DuplicateRequestKey` rather than
double-apply. Re-execution is only safe when the outcome is *absent*
(a proven rollback — `before_backend_commit` in the test suite).

Two more idempotency rules the tests pin:

- **Determinism**: the paid-at timestamp is supplied by the terminal and
  captured once, because digest-matched replay requires deterministic
  re-execution — a method embedding wall-clock at run time can never
  replay.
- **Watermarks**: after `collectOutcomes` advances the per-client
  watermark, replays of collected requests are rejected with
  `RequestExpired` and never re-executed.

## The three processes

- **serve** — embedded database + wire authority + the server-executed
  `charge` method (create frozen Charge + `emitEvent("receipt")` in one
  transaction) + the node-shared register state (a shared transient:
  visible to every connection, gone on restart — right for "is the
  drawer open") + the notification feed + the fault watchdog.
- **till** — a terminal: cart, `stock` (readBatch with edition
  certificates), `charge [--crash]`, `replay`, `reserve` (`allocateIds`
  — ticket ranges are disjoint across terminals by construction),
  `promo` (dynamic properties over the wire), `arm` (all four fault
  points).
- **shipper** — the outbox consumer: `readOutbox(consumer, null, n)`
  resumes after its acked position, `ackOutbox` is set-max idempotent,
  and a restart re-reads from the last ack — exactly-once shipping.

## Testing

`zig build test` includes the till suite: the happy path (frozen
receipt, shared-state advance, outbox event, notification), the crash
window (OutcomeUnknown → lookupOutcome → single-use-key replay
rejection), `before_backend_commit` (nothing durable → clean retry
executes once), watermarks (`RequestExpired` after `collectOutcomes`),
outbox positions across consumer restarts, disjoint `allocateIds`
ranges, dynamic properties over the wire, session-transient isolation,
and shared-transient cross-connection visibility.
