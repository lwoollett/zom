# zom-pager — incident alerting

The **outbox + notification topic target** showcase: the pair of
surfaces no other example exercises TOGETHER.

## The story

An on-call team needs two different guarantees from one event stream:

- **Instant wake-up** when a critical incident is raised — best-effort
  is fine (a missed page is caught up on later), but it must arrive
  the moment the commit lands, and unrelated topics must not wake
  anyone.
- **Exactly-once digest** of every incident ever raised — the durable
  record, replayable after any crash, with per-consumer positions.

zom gives each guarantee its own mechanism, atomically attached to one
commit:

| Guarantee | Mechanism | Where in this example |
| --- | --- | --- |
| Instant, filtered wake-up | Notification **topic target** (`Subscription.topic` — the fourth target) | `serve.zig` subscribes to `"incident"`; the dispatch path filters everything else (object changes, foreign topics) |
| Durable, exactly-once | The **outbox** with per-consumer ack positions | `digest.zig` reads `readOutbox("digest", …)` and acks set-max idempotently |
| Remote cache coherence | The **change stream**: `subscribeChanges` + `pollChanges` (live tail) or `refreshChanges` first (replay) | `watch.zig` — see below |
| Atomic attach | `tx.create(...)` + `tx.emitEvent("incident", payload)` in ONE transaction | `model.zig` `raise()` — a rollback (duplicate code) leaves neither |

## Surfaces exercised

- `Transaction.emitEvent` / `RemoteTxn.emitEvent` — the durable outbox
  (events-as-first-class-mutations: the has_writes classifier and the
  commit digest both cover them).
- `Subscription.topic` — notification filtering on a named application
  topic; subscriber-owned topic bytes; resync still bypasses.
- Outbox consumers: positions survive a consumer restart; acks are
  set-max idempotent; replay is idempotent.
- Unique member-key dictionary on the raise path (`duplicate_key`
  rejection = nothing durable, no event, no page).
- Payload-level status updates over the wire (decode the ACTUAL
  payload, re-encode, update with the object's OWN class id), and
  freeze-at-resolve (`ImmutableViolation` on any later mutation).
- Optimistic-conflict retry loops over the wire.

## Run it

```sh
zig build run-pager -- serve                       # terminal 1 (authority)
zig build run-pager -- console --exec "raise P1-203 1 database down; list; ack P1-203"
zig build run-pager -- digest --once               # the durable replay
```

Watch the authority print `PAGE #1` while the console commits the
raise — then `resolve P1-203` and try mutating it.

`beep` emits a durable `"noise"` event: the digest's stream carries it,
the `"incident"`-targeted pager never wakes for it — the filter,
demonstrated live.

## watch — the remote change-stream consumer

`watch.zig` is a second process keeping a bounded client cache coherent
over the wire — the consumer side of the same stream the topic
subscriber rides. Two modes:

- **live tail** (default): `subscribeChanges()` FIRST, then
  `pollChanges` in a loop. Only commits from the subscription point
  onward are delivered; anything committed before the subscribe is
  skipped by the stream (the poll-side gap rule — the runtime drops
  the cache if the subscription point is ahead of the replay
  position, so coherence is never claimed over an invisible window).
- **`--replay`**: `refreshChanges()` drains the whole backlog page by
  page (pruning the cache from the batch contents — the T-24 lesson:
  a FULL page may have a successor), THEN subscribes at the replay
  position. Every incident committed while the watcher was away is
  seen, and live delivery resumes seamlessly from there.

```sh
zig build run-pager -- watch                        # live tail
zig build run-pager -- watch --replay               # drain history, then subscribe
```

Each delivered change is followed by an authoritative read showing
`miss` (the batch pruned the entry) — `pollChanges` invalidates before
the print, so the read revalidates against the server rather than
serving anything stale (INV-07/08 in action).

## Tests

`pager_test.zig` (run with the full suite): raise atomicity (duplicate
→ neither object nor event), the topic-target filter matrix (noise +
object_changed land nowhere, two raises wake exactly twice), digest
exactly-once across a consumer restart, payload rewrite + freeze
semantics. `watch_test.zig`: the live-tail window (pre-subscribe
commits skipped, post-subscribe delivered at start+1) and the
replay-then-subscribe ordering (backlog drained, subscribe adopts the
replay position, no gap, live delivery resumes).
