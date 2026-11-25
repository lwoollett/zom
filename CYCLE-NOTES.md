# zom improvement cycles — coordination notes

A Hermes cronjob fires every 5 hours and picks ONE of:
A) Improve zom (spec-driven capabilities)
B) Improve the Jade schema runner (src/scm/) — GATED on Luke uploading a JADE Orb emulator
C) Build a small example project in examples/

Read the dated entries below before starting — don't repeat, and check what
the last cycle flagged for follow-up.

## Cycle log

### 2026-10-28 — baseline (Hermes setup cycle, not an agent cycle)
- Zig 0.17.0 installed at ~/opt/bin/zig (aarch64-linux)
- `zig build` passes clean (no changes needed)
- Full test suite run started — long first build on ARM (cold cache), result pending in /tmp/zom-test2.log
- Repo state: matches origin/main, clean tree

### 2026-10-28 — KNOWN BROKEN STATE (fix me first, option A)
`zig build test` FAILS: 8 compile errors, all in examples/clinic.
Root cause: `Appointment.practitioner: Ref(Practitioner)` is non-optional, but the
relationship declares `on_delete = .nullify`. Current registry enforces at comptime:
nullify requires `?Ref(...)`. The example predates that enforcement.
CORE RUNTIME IS FINE — the failure is example-only (17/20 build steps pass).

Fix (option A, first job):
1. `Appointment.practitioner: ?Ref(Practitioner)` in model.zig:91
2. Update ~36 `practitioner` usages in model.zig + clinic_test.zig:
   - booking path must unwrap the optional after create (it's always set on create)
   - view mapping at model.zig:148 needs a null branch
   - clinic_test.zig:296 uses `.ref()` on AppointmentView — update to the new view shape
3. Two unused local constants: model.zig:233 (`appt`), model.zig:331 (`cap`) — remove or use `_ =`.
4. `zig build test` must pass clean, then commit "clinic: optional practitioner ref (nullify)".

### 2026-11-25 — cycle: clinic fixed + REAL runtime bug found via the example

Done (commit a1216d6, pushed):
- examples/clinic completed and green (11 tests): `Appointment.practitioner`
  made `?Ref(Practitioner)` (nullify), booking path unwraps after lookup,
  view shows "(none)" for nullified appts.
- Example bugs fixed along the way: `book()` returned the commit SEQUENCE
  where callers expected the appointment serial (now returns
  `appt.oid.serial`); `reconfirm` surfaces `duplicate_key` as
  `.DoubleBooked`; `dayAgenda` filters cancelled.
- **Runtime bug (the real find):** `Database.rebuildMemberKeyIndexRel`
  (reopen path, src/runtime/database.zig ~line 560) re-indexed every
  reference edge WITHOUT evaluating the relationship condition — after a
  restart, cancelled appointments re-held their conditional member-key
  slots. Commit path (`applyMemberKeyIndex`) and certifier (§9 dir 2)
  both evaluate the condition; rebuild now does too (key_of on the
  condition property vs `expected_key`, skip when it doesn't hold).
- Regression test: `tests/compound_member_key_test.zig` "T-37 conditional
  member key: restart must not resurrect released slots" (cancel →
  reopen → slot free, certifier green).

Verified: `zig build test` 209/209 Debug, 274/274 ReleaseSafe;
`zig build run` + `zig build examples` OK.

Learned:
- The example that broke on a comptime check exposed a check the runtime
  itself didn't do on one path. Examples are cheap bug detectors — worth
  building more (option C) with that in mind.
- The registry's nullify-requires-optional rule is comptime-enforced;
  any new example must declare `?Ref(...)` for nullify relationships.
- Explicit error sets on model fns (`BookError!u64`) fight the runtime's
  wide error unions; map non-protocol errors to an `.Internal` variant.
- mkGet single-field keys take the bare value (`@as(i64, 900)`), compound
  take a tuple — don't guess.
- Careful with `git checkout --` mid-cycle: it reverted re-applied test
  edits once. Re-check `git status` after any restore.

Next cycle:
- Option C candidates: booking/inventory-style example exercising
  inheritance (rule 11) or remote surface — neither is covered by any
  example yet.
- The condition-eval fix is one path; consider an audit of other derived
  rebuild paths (inverses, ref_edge_versions) for the same
  committed-payload-vs-authority blind spots.
- Full suite takes ~7-8 min on the pi; run in background and keep
  working.
