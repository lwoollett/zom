# Changelog

Consolidated history of the zom wire protocol and semantic releases,
for consumers deciding when a client/server pair is compatible.

- **Wire compatibility** is gated by `protocol.protocol_version`
  (`src/transport/protocol.zig`), checked in the handshake — not by the
  zom semantic version string. A client and server at different protocol
  versions refuse to pair unless the handshake accepts them.
- The authoritative per-version detail lives in the changelog comment at
  the top of `src/transport/protocol.zig`; this file is the index.

## Protocol versions

| Ver | Date | Commit | What |
|-----|------|--------|------|
| v1 | 2026-11-03 | a49ff58 | Initial remote face: the 13 abstract envelope ops as concrete wire ops, token auth, session ids, wire error mapping (as `jom` v0.1.0). |
| v2 | 2026-11-05 | 8cdee7d | Auto-ids + auto-increment properties cross the wire (zom v0.4.0). |
| v3 | 2026-11-05 | c94fcc8 | Class-extent scans (`allInstances`), planner discard (zom v0.5.0). |
| v4 | 2026-11-07 | 125a1fc | Blessed scalars + S4.4 in-place sequence ops (`create_collection` kind=2; old servers route unknown kinds to dict, so the bump gates v4 clients away from v3 servers). |
| v5 | 2026-11-10 | 027a264 | Durable outbox `emit_event`, keyed member-dictionary seeks, `get_metadata` schema discovery. |
| v6 | 2026-11-26 | 90c5116 | `read_objects` entries (and certificates) carry the STORED `class_id` — subclass instances discriminable without decoding payloads. |
| v7 | 2026-11-29 | f2e1e6e | `get_metadata` carries registered method descriptors (transaction_mode, resource limits, schema labels) — wire discovery of the callable surface. |
| v8 | 2026-11-29 | cea4ea8 | Per-descriptor `descriptor_hash` pin (changed-under-stable-id is detectable); duplicate method ids rejected at registration. |
| v9 | 2026-11-30 | ae41f20 | `get_status` — the server's full diagnostic snapshot over the wire (Inspection API). |
| v10 | 2026-12-01 | 734a4ca | Dynamic membership ops (`dynamic_member_add`/`remove`/`members`) — dict-typed attributes on descriptor-backed classes drivable remotely. |
| v11 | 2026-12-02 | adb3edf | `build_payload` — canonical payload construction from (name, value) pairs server-side (wire face of `Transaction.buildRawPayload`). |
| v12 | 2026-12-03 | 7b30978 | `seq_append` + `seq_entries` — typed sequences growable and readable in position order over the wire. |
| v13 | 2026-12-03 | f0fd4a7 | Change batches carry `changed_extent_ids` (spec Change-stream MUST, written in full). |
| v14 | 2026-12-06 | cc21c06 | Method descriptors carry `max_output_bytes`/`max_duration_ms`; `Limits.max_cascade` — Resource-controls MUST list complete. |
| v15 | 2026-12-06 | 8627fff | Request header carries `deadline_ms` (dispatch-entry refusal, long-poll bound, method-bracket fold) — "Deadlines and cancellation" envelope requirement. |
| v16 | 2026-12-06 | 64d103a | `repair_plan`/`repair_apply` — the operator repair flow crosses the wire: plan regenerated server-side, gated by `Server.allow_remote_repair` (default CLOSED), backup path server-derived. |
| v17 | 2026-12-07 | 78df414 | `repair_apply`'s reply echoes the regenerated plan's ACTION records — the apply is a replay-proof (WHAT was applied, not just a count). |
| v18 | 2026-12-07 | 7b1c7df | Request header carries `trace_id` (spec Trace correlation) — `wire_request`/`wire_commit` events join an application method's wire calls to its durable commit sequence in `<db>.events.log`. |
| v19 | 2026-12-07 | d0b28df | `subscribe_notifications` + `poll_notifications` — the best-effort notification facility (spec Subscription targets) crosses the wire with its target union (.all/.object/.class/.collection/.topic); overflow degrades to `resync`; the durable change stream stays unfiltered. |

All concrete ops at v19 deliver the spec's 13 abstract operations.

## Semantic versions

| Ver | Date | Notes |
|-----|------|-------|
| 0.1.0 | 2026-11-03 | `jom` — managed object runtime for Zig. |
| 0.3.0 | 2026-11-05 | Single inheritance; Erewhon build fixes. |
| 0.5.0 | 2026-11-05 | Class-extent scans, planner discard, protocol v3. |
| 0.5.1 | 2026-11-06 | Taxonomy, DDL source, event sweep. |
| 0.6.0 | 2026-11-07 | S4 arc: collection properties, compound keys, blessed scalars, in-place sequence ops, JADE converter. |
| 0.7.0 | 2026-11-09 | Sequence overlays. |
| 0.8.0 | 2026-12-08 | Conformance-complete at protocol v19: repair flow (v16/v17), trace correlation (v18), wire notifications (v19); acceptance band T-01..T-34 fully referenced, generative tester green (5 seeds, Debug+ReleaseSafe), all bench workloads live. |
| 0.8.1 | 2026-12-09 | Fork/clone (`Database.forkTo`): the spec's second restore mode — VACUUM INTO copy with a fresh database identity and payload reference rebase (`codec.rebaseReferences`); clone is an independent lineage. Embedded-surface API only; no protocol change. |
| 1.0.0 | 2026-12-09 | First stable release. Protocol v19 (51 concrete wire ops), conformance-clean acceptance band T-01..T-34, repair CLI (`zom-repair plan`/`apply`), `streamInstances`, `Durability` contract (`.full` default), `loadChunked` + `zom.coll`, fork/clone restore, event-log flush-per-line, BSD 3-Clause licensed. Known-benign: kill-writer "failed command" ghosts (~3 per full parallel suite run, pass standalone on the same seed). |
| 1.0.1 | 2026-12-10 | Post-release fixes: `zom-repair --json` (machine-readable plan/apply/error output, exit 2 on failure); the SECOND repair apply on one database no longer fails StorageError (a stale `<db>.repair.bak` is removed before `VACUUM INTO`); `Database.removeFileIfExists`; `zom-dungeon serve --allow-remote-repair`. No protocol change (still v19). |
