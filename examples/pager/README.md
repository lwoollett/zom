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

## Tests

`pager_test.zig` (run with the full suite): raise atomicity (duplicate
→ neither object nor event), the topic-target filter matrix (noise +
object_changed land nowhere, two raises wake exactly twice), digest
exactly-once across a consumer restart, payload rewrite + freeze
semantics.
