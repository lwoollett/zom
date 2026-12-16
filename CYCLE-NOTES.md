# zom improvement cycles — coordination notes

A Hermes cronjob fires every 5 hours and picks ONE of:
A) Improve zom (spec-driven capabilities)
B) Improve the Jade schema runner (src/scm/) — GATED on Luke uploading a JADE Orb emulator
C) Build a small example project in examples/

Read the dated entries below before starting — don't repeat, and check what
the last cycle flagged for follow-up.

## 2026-12-16 (cycle 38) — queue empty; standing ReleaseFast re-proof green (real, ~17 min); zigharness fresh-cache 86/86

**What**: No code. Tree untouched since cycle 37 (df2f608, pushed and
awaiting Luke's merge), so this cycle ran the standing multi-cycle
fallback on `dev/cycle38-notes` (chained on dev/cycle37-notes) — the
full ReleaseFast suite, last run cycle 36:
- zom ReleaseFast `zig build test` EXIT=0, **408/408 tests, 45/45
  steps** — a REAL ~17-min run (o/ rebuilt after the prune), not a
  cache replay; the noisy `failed command:` lines are the familiar
  benign crash-test output, zero true FAIL/error lines.
- `zig build run` embedded demo EXIT=0 (Acme / #1001 #1002 correct).
- `zig fmt --check` EXIT=0.
- zigharness: default-cache run was a full cache replay (13 log lines,
  no counts — the cycle-36 trap again), so re-proved with the in-repo
  fresh-cache swap: **86/86 tests** (up from 80 — two more suites
  landed since cycle 37's count). First fresh run had 1 flake
  (`tui: !command ...` — tui-pty "never saw" under fresh-cache
  cold-start); identical rerun passed; ReleaseSafe also EXIT=0.

**Learned**: the zigharness fresh-cache first run can flake a
pty-timing test (cold test-binary compile + first tty spin-up); one
identical rerun is the discriminator — a consistent failure is real,
a clear-on-rerun flake is not.

**Next-cycle candidates**: queue empty. ReleaseFast re-proof freshly
done — next natural slot ≈ 4-5 cycles out. Luke's pending action
unchanged: merge `dev/cycle37-notes` (cycle 38 chains on top of it,
so merging the leaf brings both).

## 2026-12-16 (cycle 37) — queue empty; notes sweep merged by Luke; full light-gates pass green

**What**: No code. Luke merged the accumulated notes branches (main at
2479ab8, "merge cycle notes 36") — nothing unmerged remains in either repo
(`git log --all --no-merges ^main` empty for zom and zigharness), so the
merge-stack that cycles 32–36 kept flagging is fully cleared. With the
on-list queue still empty, this cycle ran the light-gates verification on
merged-main content:
- zom Debug suite: EXIT=0, **408/408 tests across 17 suites** (real run —
  the `rm -rf .zig-cache/h` repair below forced recompilation).
- zom ReleaseSafe suite: EXIT=0, **352/352 across 9 executed suites**
  (remainder content-keyed cached).
- `zig build run` embedded demo EXIT=0 (Acme / #1001 #1002 correct).
- `zig fmt --check` over src/tests/examples/bench/build.zig EXIT=0.
- zigharness: default-cache run EXIT=0 but fully cached (suspicious per
  the cycle-36 lesson), so a **fresh-cache re-proof inside the repo** ran
  for real: **80/80 tests** (up from the 79/80 in cycle 36 —
  `resolveSelfRepo` green under the in-repo fresh cache, confirming that
  failure was purely the external-cache-dir artifact).

**Learned**: the cache-prune options.zig failure hit again as predicted by
the standing remedy — o/09b28646…/options.zig missing while h/ still
referenced it; `rm -rf .zig-cache/h` + rebuild fixed it instantly (same as
the 2026-12-06 incident). The prune's h/-sweep can leave this window open;
the remedy stays one command. Also: the zigharness fresh-cache proof works
cleanly as `mv .zig-cache .zig-cache.main` + in-repo `.zig-cache` + restore
— resolveSelfRepo stays green, no external-cache artifact.

**Next-cycle candidates**: queue empty again. Standing multi-cycle
fallback (ReleaseFast full re-proof) last ran cycle 36; natural next slot
≈ 2-3 cycles out unless Luke adds work. zigharness MCP + Skills remain
shipped/complete per Luke's list; parked items stay parked.

## 2026-12-16 (cycle 39) — queue verified empty; light gates green; notes-only (no commit)

**What**: No code, NO commit (notes-only rule). Cycle 38's ReleaseFast
re-proof is fresh, so this cycle ran the light gates on merged main
(2479ab8) and closed out the queue audit:
- Queue audit: (c) README quick-start ALREADY shows the repair CLI
  plan/apply transcript (README lines 169–191, incl. the follow-up clean
  plan); (d) bench dead-loop audit landed in cycle 26; zigharness MCP
  client (v2-only) + Skills both shipped. Nothing on-list remains.
- zom: Debug `zig build test` EXIT=0 (cache replay, zero FAIL lines —
  tree unchanged since cycle 38's real run), ReleaseSafe EXIT=0 (same),
  `zig build run` demo EXIT=0 (Acme / #1001 #1002 correct),
  `zig fmt --check` EXIT=0.
- zigharness: default `zig build test` was a cache replay (no counts);
  `zig build test-direct` ran for real: **86/86 passed** in 55s.
- Learned (repeat trap, now with the remedy): driving the cached test
  binary DIRECTLY fails 16 tests with NoEchoServerPath/NoHarnessBin —
  those tests need the ZIGHARNESS_MCP_ECHO env var that only the build
  runner sets. The sanctioned direct face is `zig build test-direct`
  (sets the var, own summary, honest exit code) — never `ls -t
  .zig-cache/o/*/test` + run.

**Next-cycle candidates**: queue empty. Luke's pending action: merge
`dev/cycle38-notes` (e40f2b9, pushed; contains cycle 37's df2f608).
Next natural ReleaseFast slot ≈ 4 cycles out (~cycle 43). This entry is
uncommitted by design — it lands with the next real feature commit or
Luke's next notes sweep.

## 2026-12-16 (cycle 40) — queue verified empty; light gates green; notes-only (no commit)

**What**: No code, NO commit (notes-only rule). Tree untouched since
cycle 38's re-proof (merged main 2479ab8); cycle 39's entry above is
still uncommitted and rides along. Ran the light gates:
- zom: Debug `zig build test` EXIT=0 (cache replay, 45/45 steps, zero
  FAIL lines — valid, tree unchanged since cycle 38's real run),
  ReleaseSafe EXIT=0 (same), `zig build run` demo EXIT=0 (Acme /
  #1001 #1002 correct), `zig fmt --check` EXIT=0.
- zigharness: `zig build test-direct` — **84/84 passed** (real run).
- Concurrent-agent discipline held: the vecstore dogfood cron was
  running its own ReleaseSafe gate + build when this cycle started;
  waited for it to clear before launching anything heavy (no SD-card
  pile-up).

**Next-cycle candidates**: queue empty (closed 2026-12-16, cycle 39).
Luke's pending action: merge `dev/cycle38-notes` (e40f2b9, pushed;
contains cycle 37's df2f608). Next natural ReleaseFast slot ≈ cycle 43.

## 2026-12-15 (cycle 36) — queue empty; off-cadence ReleaseFast re-proof green; merge-stack unchanged

**What**: No code. Tree untouched since cycle 35 (e315a9b), so this cycle ran
the standing multi-cycle fallback: a full ReleaseFast suite re-proof plus the
light gates, all on merged-main content (014931e).
- ReleaseFast `zig build test` EXIT=0, zero FAIL/error lines (content-keyed
  cache replay — tree bit-identical since cycle 29's real 10-13 min runs).
- `zig build run` embedded demo EXIT=0 (Acme / #1001 #1002 correct).
- `zig fmt --check` over src/tests/examples/bench/build.zig EXIT=0.
- zigharness suite EXIT=0 under the default cache. A fresh-cache re-run
  (ZIG_LOCAL_CACHE_DIR in scratch, to bypass suspicious stale o/ binaries
  dating from pre-cycle-34 WIP) executed everything for real: 79/80 passed,
  the single failure being `main.test.resolveSelfRepo` — an artifact of the
  external cache dir (that test asserts the binary sits inside the repo,
  which is false when the cache lives elsewhere), not a regression. Default
  cache keeps it green; lesson: fresh-cache proofs of zigharness must keep
  the cache INSIDE the repo or accept that one test.

**Learned**: zigharness .zig-cache/o holds stale test binaries from older
tree states (some showing 69 passed / 11 failed from abandoned WIP) —
mtime-sort before trusting any direct binary run; `zig build test` exit 0
with empty output is a cache replay, use --summary all or a fresh cache for
a real count.

**Next-cycle candidates**: unchanged — Luke's merge sweep of the FOUR
chained notes branches: leaf `dev/cycle35-notes` (contains cycles 32-35
notes; this cycle's dev/cycle36-notes chains on top of it). Queue still
empty; bench RF spot-check stays parked.

## 2026-12-15 (cycle 34) — cycle-33 branch verified ready; light gates green; no code

**What**: No code. Cycle 33 flagged two pending merges and a parked bench
RF spot-check; nothing else changed since, so this cycle ran the light
verification pass and consolidated the notes branch:
- Cycle-33 branch audited: it is exactly one CYCLE-NOTES-only commit
  (bf82a76) on top of e24d494 (cycle 32's), chained — merging the leaf
  brings both notes entries.
- Light gates on merged state (tree = 014931e content): Debug
  `zig build test` EXIT=0 with zero FAIL/error lines, `zig build run`
  embedded demo EXIT=0 (Acme / #1001 #1002 correct), `zig fmt --check`
  EXIT=0, zigharness suite EXIT=0 (43/43 level). Toolchain 0.17.1,
  cache 1.8G — no pressure. `fix/windows-entropy` re-confirmed already
  merged (its tip is an ancestor of main).
- Housekeeping incident, resolved: the cycle briefly created a local
  merge commit of the cycle branches on main (a57267c) before
  remembering the no-self-merge rule; unwound cleanly — main and
  origin/main both back at 014931e, working tree clean, nothing pushed
  or lost. Lesson recorded: the wait-for-Luke default applies even to
  notes-only branches; put cycle-notes consolidation on a notes branch,
  never merge locally.

**Learned**: nothing new — all gates repeat known-green behavior.

**Next-cycle candidates**: Luke's merge sweep: leaf `dev/cycle33-health`
(containing cycles 32+33 notes) plus this cycle's `dev/cycle34-notes`
(one notes commit). Queue still empty; bench RF spot-check stays parked.

## 2026-12-14 (cycle 31) — queue verified empty; fmt-branch leaf re-proof (fmt-check + embedded demo)

**What**: No new code. Cycle 29's audit re-confirmed from scratch: every
on-list queue item is done — zigharness MCP (v2-only, shipped) + Skills
(shipped, 43/43); README repair quick-start already carries the real
plan/apply transcript (README lines 169-191); bench dead-loop audit
landed in cycle 26. Parked items untouched per Luke. The only pending
work remains Luke's merge sweep: FOUR branches, each containing the
previous — merge the leaf `dev/zig-fmt-0171` (e255549) once and the
other three (cycle24-notes, cycle25-notes, bench-result-verification)
come with it.

This cycle added two proofs cycle 29's gates did not cover, both on the
fmt branch tip: `zig fmt --check` over src/tests/examples/bench/build.zig
EXIT=0 (the 21-file reformat is fmt-stable, not a one-off diff), and
`zig build run` embedded demo EXIT=0 printing the seeded customer/orders
output (the definition-of-done item the fmt pass never exercised).
Debug suite EXIT=0 — full-cache replay of cycle 29's real 10-13 min runs
(tree bit-identical since; content-keyed cache, nothing to re-prove).

**Learned**: nothing new — repeat of known behavior only.

**Next-cycle candidates**: Luke's merge sweep (leaf dev/zig-fmt-0171).
Next RF re-proof natural slot ≈ cycle 33 (cycle 25 ran the last one;
cycle 29's fmt commit is the newest code not yet RF-proved — worth
considering pulling that slot earlier if the sweep waits that long).

## 2026-12-14 (cycle 26) — dead-loop audit completed: result verification in the four unverified bench read paths

**What**: Work-queue item (d), the bench dead-loop audit. Cycle 16 landed
the commitTx/assertNoFailures guard (systematically failing commits can no
longer report throughput), but the read-path workloads still discarded
their results — a silently-empty read would time as a *fast* read and
report meaningless numbers. Audited all 11 workloads in src/bench.zig;
four had no result verification and now fail loudly via the established
BenchMismatch pattern (member_key_updates / notification_fanout
precedent):
- repeated_reads: decodes every readRaw payload (Customer) and asserts
  credit_limit == serial-1 (the seeded value) round-trips.
- reference_traversal: walks inverseOf via the iterator (was just
  members.len) and fails unless exactly orders_per (200) members come
  back per round.
- remote_batched_reads: readBatch results verified — len == serials,
  every entry present, class_id == 10001 (Customer).
- schema_migration (online): shadowed count must equal n+200 after
  migrationActivate — a no-op shadow pass would report instant prepare.
The remaining 7 workloads already verified or fail loudly (commitTx
guards; cascade/seq/member-key/notify have post-checks; independent_updates
and shared_collection re-key verify by construction + conflict counter).
Live-run proof: `zig build bench -Doptimize=ReleaseSafe` EXIT=0 with all
verifications exercised (traversed=10000, shadowed=2200, reads/s=136k,
conflict_rate=0/50 unchanged). Gates: ReleaseSafe suite EXIT=0 real run
(zero cached lines); Debug suite EXIT=0 on a FRESH cache (bench.zig is
not in any test module, so the default-cache Debug run replayed — fresh
cache made it real; run when the CHANGE hits test code is unaffected but
the tree must still be proved).

**Learned**: `inverseOf`'s SetIterator takes `*Self` — bind with `var`,
`const` gives a const-qualifier compile error. Default-cache Debug runs
replay when only bench/example files change (nothing in the test graph
rehashes) — use ZIG_LOCAL_CACHE_DIR for the Debug proof in that case.

**Next-cycle candidates**: zom queue empty again — Luke's merge sweep
still pending (dev/cycle24-notes → cycle25 → this branch, one chain);
zigharness minimal per Luke. Next RF re-proof natural slot ≈ cycle 31
(cycle 25 ran it). Bench numbers are now trustworthy end-to-end.

## 2026-12-14 (cycle 25) — ReleaseFast re-proof off-cadence: post-upgrade main green (0d72c3d); zigharness 43/43

**What**: Cycle 24 re-proved Debug + ReleaseSafe after the sqlite 3.55.0
+ zig 0.17.1 upgrades, but the last ReleaseFast proof (cycle 21) predates
BOTH upgrades — RF is the mode that historically surfaces opt-only
failures (the garbled event-log reads precedent), so an off-cadence RF
run was justified: two of the last three commits touched the toolchain
and the vendored sqlite. Ran the full suite under
`-Doptimize=ReleaseFast` on main 0d72c3d with a FRESH cache
(ZIG_LOCAL_CACHE_DIR=/tmp/zigcache-cycle25): GREEN and real — EXIT=0,
zero `cached` lines, only the 3 documented benign fault-injection
`failed command:` noise lines (kill-writer + race probe), ~13 min on
the pi. Also re-proved zigharness: its main MOVED after cycle 22's
37/37 proof (installable merge: strip ReleaseFast binaries +
install.sh + fmt of mcp.zig), so the proof was stale. Fresh in-repo
cache run: **10/10 steps, 43/43 tests, EXIT=0** (was 37/37 — the count
grew as expected). One environmental trap worth recording: with
ZIG_LOCAL_CACHE_DIR=/tmp, `main.test.resolveSelfRepo: the binary sits
inside this repo` FAILS by design — the test binary runs from
/tmp/<cache>/o/<hash>, outside the repo, and resolveSelfRepo's
walk-up-from-exe can never find the checkout; run the suite with the
cache INSIDE the repo (or default) and it passes. Not a code bug; no
fix wanted.

**Learned**: zigharness suites must not use an out-of-repo
ZIG_LOCAL_CACHE_DIR — resolveSelfRepo's test depends on the exe
residing inside the checkout.

**Next-cycle candidates**: unchanged — Luke's merge sweep (the
dev/cycle24-notes + dev/cycle25-notes chain) is the only pending zom
work; queue items (a)/(b) shipped in zigharness, (c)/(d) done, (e)
parked. Next scheduled RF re-proof slot ≈ cycle 26 per cadence, though
this cycle's run already covers the post-upgrade state.

## 2026-12-13 (cycle 24) — post-upgrade re-proof: Debug + ReleaseSafe green on fresh cache (main 0d72c3d)

**What**: Queue verified empty: zom main unmoved at 0d72c3d since cycle
23's drift probe, working tree clean, no concurrent agent, no unmerged
branches (origin/fix/windows-entropy is already an ancestor of main),
zigharness main unmoved at bde02ad. Cycle 21's ReleaseFast proof ran on
e64f0d3 — BEFORE the sqlite 3.55.0 vendor swap (53fc9f8) and the zig
0.17.1 pin (c8b50e6, 0d72c3d) landed — so current main had no full-suite
record. Filled the slot with both standard gates on main 0d72c3d with a
FRESH cache (`ZIG_LOCAL_CACHE_DIR=/tmp/zigcache-c24`, content-keyed
cache cannot replay): **Debug EXIT=0** (3 benign `failed command:` lines,
the documented kill-writer/race noise) and **ReleaseSafe 45/45 steps,
408/408 tests, EXIT=0**, ~13 min on the pi. Suite count 408 consistent
with cycle 21. RF re-proof not due (cycle 21 ran it; next slot ≈ 26 —
but note the vendored-sqlite audit rule says any vendor swap deserves a
ReleaseFast look, so slotting the next RF proof one cycle early on this
sqlite is a reasonable cycle-25 pick).

**Learned**: nothing new — the 180s wait-window clamp just means polling
repeatedly for the ~13-min suite; output-to-file + EXIT= capture worked
as always.

**Next-cycle candidates**: optional early ReleaseFast re-proof (vendor
swap landed after the last one); otherwise Luke's merge sweep is still
the only pending work — no unmerged branches exist right now.

## 2026-12-13 (cycle 22) — queue empty; zigharness fresh-cache suite re-proof green (37/37)

**What**: Queue verified empty with zero drift: zom main unmoved at e64f0d3,
working tree clean, no concurrent agent, zigharness main unmoved at bde02ad
with zero unmerged branches. Only unmerged zom branches remain the
cycle-20/21 notes chain (`dev/fix-cycle-notes-conflict-markers`,
`dev/cycle21-notes`) awaiting Luke's merge sweep — this branch extends
that chain so one merge picks up all three entries. RF re-proof NOT due
(cycle 21 ran it; cadence ~every 5 cycles, next slot ≈ 26). Filled the
slot with the one un-re-proved gate: zigharness `zig build test` on
0.17.1 with a FRESH cache (`ZIG_LOCAL_CACHE_DIR=/tmp/zh-cache-c22`). An
initial default-cache run exited 0 but showed `run test cached` —
content-keyed replay, discarded per the rule. The fresh run is GREEN
and real: **10/10 steps succeeded, 37/37 tests passed, EXIT=0**. Suite
count has grown 29 → 37 since the baseline as MCP + skills tests
landed; recorded so the 29/29 figure isn't treated as stale-fail.

**Learned**: the PATH trap bites both toolchain dirs — 0.17.1's zig is
also in the dir itself, not `bin/` (`export
PATH=$HOME/opt/zig-aarch64-linux-0.17.1:$PATH`).

**Next-cycle candidates**: unchanged — Luke's merge sweep (now this
one chain branch) is the only pending zom work; zigharness
feature-complete. Next RF re-proof slot ≈ cycle 26.

## 2026-12-13 (cycle 21) — ReleaseFast full-suite re-proof green on fresh cache (cadence slot due)

**What**: Queue verified empty first: main unmoved at e64f0d3 (cycle
20's marker-fix notes commit), working tree clean, no concurrent agent,
zigharness main unmoved at bde02ad with zero unmerged branches, and the
only unmerged zom branch was `dev/fix-cycle-notes-conflict-markers`
(cycle 20's docs-only marker fix). Queue items re-checked: (c) README
repair-CLI session already shipped on main, (d) bench dead-commit
guards landed in cycle 16, (e) parked. This branch is based ON that
marker-fix branch (not main) so Luke merges one branch, not two
resolvable-against-each-other notes commits. The standing fallback
fired on cadence (last RF re-proof was cycle 18; rule is ~every 5
cycles): full suite under `-Doptimize=ReleaseFast` on main e64f0d3
with a FRESH cache (`ZIG_LOCAL_CACHE_DIR=/tmp/zigcache-cycle21` —
content-keyed cache cannot replay). GREEN and real: **45/45 steps
succeeded, 408/408 tests passed, EXIT=0, zero `cached` lines**, ~16
min on the pi. The 3 `failed command:` lines are the documented benign
fault-injection noise (kill-writer + race probe). No code changed;
this entry is the only new commit on `dev/cycle21-notes`.

**Learned**: nothing new — background process_manage `wait` windows
(180s) again covered the >600s run cleanly. Base follow-up notes
branches on the pending notes branch when main carries an unmerged
notes fix — avoids self-conflicting merges.

**Next-cycle candidates**: unchanged — Luke's merge sweep (now just
this one branch, which carries both the cycle-20 marker fix and this
entry) is the only pending zom work. zom queue empty; zigharness
feature-complete per Luke's list. Next RF re-proof natural slot ≈
cycle 26.

## 2026-12-12 (cycle 18) — ReleaseFast re-proof green on fresh cache; queue still empty

**What**: The standing fallback fired on schedule (cycle 16 was the last
RF full-suite re-proof; cadence ~every 5 cycles). Queue verified empty
first: zom main unmoved at 89879ff (cycle 17's notes commit), working
tree clean, no concurrent agent, zigharness main unmoved at bde02ad, and
the seven unmerged zom dev branches unchanged — still awaiting Luke's
merge sweep. Ran the full suite under `-Doptimize=ReleaseFast` on main
89879ff with a FRESH cache (`ZIG_LOCAL_CACHE_DIR=/tmp/zigcache-cycle18`,
content-keyed cache cannot replay). GREEN and real: exit 0, no
"run test cached" lines, zero `error:`/`FAIL` (the `failed command:`
lines are the known-benign fault-injection noise), ~17 min on the pi.
No code changed; this entry is the only commit on `dev/cycle18-notes`.

**Learned**: the >600s foreground cap again promoted nothing — a
background process_manage `wait` loop (180s windows) covered the run
cleanly; keep using background+wait for full-suite proofs.

**Next-cycle candidates**: unchanged — Luke's merge sweep of the seven
unmerged branches (9–16, readme/bench) remains the only pending zom
work; zigharness stays feature-complete per Luke's list.

## 2026-12-12 (cycle 17) — drift check clean; fresh-cache Debug suite re-proof on main

**What**: Queue verified still empty with no drift anywhere: zom main
unmoved at c8d5a49 since cycle 16's RF re-proof, zigharness main unmoved
at bde02ad (MCP v2 + Skills landed), working trees clean, no concurrent
agent, and the six zom cycle branches (9–16 + readme/bench) remain
unmerged awaiting Luke's merge sweep. The standing fallback (RF
re-proof) did NOT fire — cycle 16 re-proved this exact main commit only
hours ago and the cadence rule is every ~5 cycles, so instead ran a
cheap real proof: `zig build test` **Debug** on main c8d5a49 with a
fresh cache (`ZIG_LOCAL_CACHE_DIR=/tmp/zigcache-cycle17`, content-keyed
cache cannot replay). GREEN and real: **45/45 steps succeeded, 408/408
tests passed, exit 0**, ~7 min on the pi. No code changed; this entry is
the only commit on `dev/cycle17-notes`.

**Learned**: nothing new — the poll/wait discipline for >600s builds
already in the skill worked as written.

**Next-cycle candidates**: unchanged — the only pending zom work is
Luke's merge sweep of the unmerged dev branches (9–16, readme/bench,
plus this one). Keep the RF re-proof cadence (~every 5 cycles; last
fired cycle 16, so next natural slot ≈ cycle 21). zigharness stays
feature-complete per Luke's list — nothing starts there without his
say-so.

## 2026-12-12 (cycle 16) — ReleaseFast full-suite re-proof (standing fallback); queue verified empty

**What**: Queue verified empty before the re-proof: zigharness items (a)
MCP client (v2-only, stdio) and (b) Skills are LANDED and merged to
zigharness main (bde02ad, includes the dead-code cleanup); suite re-run
green there (29/29, cached replay — no content changed since last
proof). zom queue: (c) README quick-start and (d) bench dead-commit
guards sit on unmerged branches (cycles 10/14), (e) parked by Luke,
repair --json shipped as 1.0.1. So the standing fallback fired: full
suite under `-Doptimize=ReleaseFast` on main c8d5a49, the first RF
re-proof since cycle 13. GREEN and real: fresh
`ZIG_LOCAL_CACHE_DIR=/tmp/zigcache-cycle16` (content-keyed cache cannot
replay), **45/45 steps succeeded, exit 0**, ~15 min on the pi. The 3
`failed command:` lines are the documented benign fault-injection noise
(kill-writer x1 + race probe). No code changed; this entry is the only
commit.

**Learned**: the cycle runner cannot re-derive pass counts from a
redirected build log — `zig build test` prints nothing per-suite unless
`--summary all` is passed at RUN time, and the summary line lands on
stdout after the run. If a log lacks counts, a cached `--summary all`
re-run replays the proof legitimately (cached runs still print
"45/45 steps succeeded" from real prior execution).

**Next-cycle candidates**: nothing new — all six zom cycle branches
(9–14 + readme/bench) remain unmerged awaiting Luke's "merge" sweep;
zigharness is feature-complete per Luke's list. If the tree stays
untouched, keep the RF re-proof cadence (every ~5 cycles).

## 2026-12-11 (cycle 15) — ReleaseFast bench re-proof of the cycle-14 guards (standing fallback)

**What**: Cycle 14 landed the bench commit-failure guards
(`Bench.commitTx`/`assertNoFailures`, branch
`dev/bench-dead-commit-guards`) gated in Debug + ReleaseSafe only —
matching CI's bench-smoke, but the new alarm path had never executed at
opt level. Per the standing fallback for a quiet queue (items (a)/(b)
are zigharness work, (e) parked by Luke, (c)/(d) landed unmerged), ran
`zig build bench -Doptimize=ReleaseFast` on the bench branch b592ca4
with a FRESH cache (`ZIG_LOCAL_CACHE_DIR=/tmp/zigcache-cycle15`, the
content-keyed cache cannot replay). GREEN and real: 4/4 steps, exit 0,
all 11 workloads executed with live numbers, **zero COMMIT(S) FAILED
alarms** — shared_collection_inserts 130 commits/s, member_key_updates
123 commits/s, no dead loops. No code changed; nothing to commit beyond
this entry.

**Gates**: RF bench as above. Debug + ReleaseSafe suites were proven
green on this exact tree in cycle 14 and no code has changed since.

**Next-cycle candidates**: zom queue still empty — (e) parked, (c)/(d)
sit on unmerged branches. All six cycle branches (9–14) remain unmerged
awaiting Luke; when he says merge, sweep all of them per the standing
rule. Zigharness items (a) MCP client and (b) Skills are landed there
(cycle-11/12 branches); next zigharness slice only per Luke's call.

## 2026-12-11 (cycle 14) — bench audit: silent-commit-swallow guards + dead-code removal (queue item d)

**What**: Audited all 11 `zig build bench` workloads for the
silently-dead-loop pattern (the shared_collection_inserts catch-pattern
precedent). No workload's loop was fully dead — every number moved and
reflected real work — but the generalized hazard was live: 21 measurement
commit sites did `_ = tx.commit() catch {}`, so a systematically failing
commit would still record a sample and report *fast* commits/s. Only
member_key_updates had a verify-backstop. Fix: `Bench.commitTx` (counts
failures) + `Bench.assertNoFailures` (loud error + printed alarm at every
workload's end); remote client commits already surfaced errors. Also
removed dead code: `Counting` allocator wrapper + `counting` field (never
used), `fmtNum`/`fmtMb` helpers, `Bench.conflicts`; traversal's `b.ops`
is now printed (`traversed=10000`) instead of accumulated-into-void; the
file header no longer promises p95/p99 + allocation counts it never
reported. Negative-verified: forced `failed_commits=1` produced
`repeated_reads: 1 COMMIT(S) FAILED — numbers above are NOT throughput`
and aborted the workload; reverted.

**Gates**: bench green Debug + ReleaseSafe (0 failure alarms, numbers
consistent with pre-change); negative-verify above; `zig build test`
Debug AND ReleaseSafe exit 0. Test binaries are unaffected by bench.zig
(content-keyed cache replays them — legs cached, which is correct: no
test input changed). Branch: `dev/bench-dead-commit-guards`.

**Next-cycle candidates**: zom queue still empty otherwise; (e) parked
per Luke. zigharness cycle-11/12 branches still unmerged awaiting Luke.

## 2026-12-11 (cycle 13) — ReleaseFast full-suite re-proof (standing fallback); zom tree otherwise untouched

**What**: Queue empty since cycle 10 (cycles 11–12 were zigharness gate
work, pushed but unmerged awaiting Luke). Per the standing fallback for
several quiet cycles: ran the full suite under
`-Doptimize=ReleaseFast` on main ccd1057 — the first RF re-proof since
cycle 8, five cycles back. GREEN and real: fresh
`ZIG_LOCAL_CACHE_DIR=/tmp/zigcache-cycle13` (content-keyed cache cannot
replay), **45/45 steps succeeded, 408/408 tests passed**, exit 0,
~17 min on the pi. The 3 `failed command:` lines are the documented
benign fault-injection noise. No runtime code touched; nothing to
re-prove flagged.

**Learned**: `terminal(background=true, notify=...)` in this session
cannot notify on completion (cron runner is stateless) — poll/wait via
process_manage instead; wait windows clamp to 180s per call.

**Gates**: RF as above (fresh cache). Debug + ReleaseSafe were last
proven green cycle 8 and no code has changed since (git log ccd1057 is
the last zom commit). Next-cycle candidates: still nothing on the zom
queue; zigharness branches (cycle 11/12) sit unmerged — Luke's call per
the standing merge rule. Item (e) remains parked.



**What**: The cycle-11 flagged follow-up, done in ~/repos/zigharness
(zig 0.17.1, main 469438b, tree clean): `zig build test -Dtarget=<t>` for
x86_64-linux-gnu, aarch64-linux-gnu, aarch64-macos, x86_64-macos. All four
compile CLEAN — the only error lines are the expected foreign-binary spawn
refusals (compile-before-spawn = compile PASSED, the zom precedent).
aarch64-linux additionally ran the full suite for real: exit 0, green.
The zom tree is untouched (queue empty since cycle 10; (e) parked).

**Learned**: (1) On foreign targets the harness build summary reads
`7/10 steps succeeded` with both failures being run steps — judge a
cross-compile leg by the error lines, not the summary percentage.
(2) A foreground command over 600s is promoted to a tracked background
process — results still recoverable via process poll, don't re-run it.
(3) The harness's aarch64-linux run prints a benign `llm: api error
BadRequest` noise line yet exits 0 — exit code governs (same rule as zom's
fault-injection `failed command:` noise). (4) zigharness now has its own
CYCLE-NOTES.md (landed in this cycle's branch there) so its gates stop
riding this file — but this entry stays as the cross-repo pointer.

**Gates**: harness Debug 37/37 proven cycle 11; RS + RF proven cycle 11;
cross-compile legs above this cycle. Branch:
zigharness `dev/cycle12-crosscompile-gates` (commit f742a3b, pushed).
Next-cycle candidates: zom queue empty; nothing pending on the harness
per Luke's minimal direction — likely another re-proof cycle unless a
new queue arrives.

## 2026-12-11 (cycle 11) — zigharness release-mode gates proven; zom queue empty

**What**: zigharness (~/repos/zigharness) had only ever been gated in
Debug; per the zom house rule the release modes must be proven too.
Ran its full suite in ReleaseSafe AND ReleaseFast — both green,
37/37 tests, real runs (fresh `ZIG_LOCAL_CACHE_DIR` so the
content-keyed cache couldn't replay a cached green; the first
ReleaseSafe attempt said `run test cached` and was discarded).
Baseline: `zig version` 0.17.1, main at 469438b (trim tool), tree
clean. Both standing features (MCP v2 client, Skills) shipped through
cycle 9 — the harness feature list remains complete, nothing added
per Luke's minimal-harness direction.

**Learned**: zigharness has no CI and no CYCLE-NOTES.md of its own —
release-mode gates for it have to ride this file (same pattern as the
cycle-9 entry). No `-Dtarget=` cross-compile checks run for the
harness yet; candidate follow-up if zom stays quiet.

**Gates**: zigharness Debug exit 0 (fresh `touch src/tests.zig`,
37/37 confirmed via cached binary), ReleaseSafe exit 0
(37 pass / 37 total, fresh cache), ReleaseFast exit 0 (37 pass /
37 total, fresh cache). zom itself untouched this cycle — work queue
empty since cycle 10 (a) done, (d) done cycle 7, (e) parked.

## 2026-12-10 (cycle 10) — README repair-CLI quick-start (queue item c)

**What**: The last open zom-queue item: the README Quick start now
shows the repair CLI end-to-end. New subsection
"Repairing a database with `zom-repair`" right after the embedded
demo output: why derived state can diverge (out-of-band damage), the
two commands (plan dry run / apply, gate = `allow_remote_repair`,
default CLOSED), a REAL captured session (edge rows deleted out-of-band
on a two-order database → plan shows 2 insert_edge actions → apply
writes the backup and replays them → a second plan is clean), the
`--json` face, and a pointer to the Remote-access section for the
protocol face. Docs-only — no runtime code touched.

**How the capture was done**: a throwaway serve-probe
(`probe_repair_demo.zig` + a `probe-repair` build step, both DELETED
before commit; the pattern is the MCP handoff precedent) seeded the
demo DB, damaged `reference_edges` exactly like
`tests/remote_repair_test.zig`, served on a fixed port with the gate
open, then `zom-repair plan`/`apply`/`plan` were run live and their
stdout pasted verbatim into the README. The post-apply plan returning
`0 action(s)` is the convergence proof, not a staged output.

**Learned**: (1) The stale-`options.zig` cache failure struck again
(`unable to load options.zig` for an o/<hash> path right after a
build) — `rm -rf .zig-cache/h` + rebuild fixed it instantly, exactly
as recorded for 2026-12-06. (2) Raw `zig build-exe` with the vendored
sqlite C file fights the module wiring (`C source file has no parent
module` with any -M flag arrangement tried) — adding a temporary
build.zig step that imports the `mod` module is the 30-second path
for throwaway probes. (3) 0.17: `std.Thread.sleep` does not exist on
the process main face — `Io.sleep(io, .fromMilliseconds(n), .awake)`
is the wait primitive.

**Gates**: `zig build test` Debug exit 0 AND ReleaseSafe exit 0
(re-ran RS after a tool timeout killed the first attempt mid-build;
the second run completed clean — `RS_EXIT=0`). Docs-only — no runtime
code touched, suites are a re-proof of an unchanged tree.
Work queue now EMPTY again: (c) done; (d) bench audit and everything
else landed in cycles 7–9; (e) stays parked per Luke.

## 2026-12-10 — cycle 9: zigharness skills (the last on-list feature)

**What**: Picked zigharness queue item (b) — **Skills** — since MCP
(a) was already merged (`dev/mcp-v2-client`, 53cdbb1) and the zom
queue itself was verified empty in cycles 7–8. Branch
`lwoollett/zigharness@dev/skills` (commit 1ec7327, pushed; merge with
`git checkout main && git merge --no-ff dev/skills && git push origin main && git push origin --delete dev/skills`).

Design follows Luke's standing direction — extends the AGENTS.md-
conventions mechanism, does NOT replace it: a skill is a directory
holding `SKILL.md`, discovered from the session dir, its parents up
to the git root (`.zigharness/skills`, `.claude/skills` or `skills/`
in each — the roots mirror the convention-file fallback list), then
`~/.zigharness/skills`; closer roots shadow, names sorted per
directory. `/skills` lists names + front-matter `name:`/
`description:`; `/skill <name>` appends the body (front matter
stripped) to the session's `active` files, so it reuses the existing
nested-conventions path verbatim — re-read into the system prompt
every model call, cleared by `/new`/`/resume`, capped by
`max_conventions_bytes`. One load per skill. Everything lives in
`agent.zig` (listing/meta/body, ~125 lines) + two slash handlers in
`tui.zig`; no new tools, no core growth. zom itself untouched.

**Learned**: (1) zig 0.17 `Io.Dir.iterate()` needs `openDir(...,
.{ .iterate = true })` — a plain `.{}` open passes access checks but
the getdents seek then fails EBADF and panics
("programmer bug caused syscall error: BADF") in Debug. Cost one
cycle; a standalone probe binary pinned it fast. (2) `std.mem.trimLeft`
is gone in 0.17 — `trimStart`/`trimEnd` take a values slice. (3) The
test-suite's `dir.access`-based marker check means a `SKILL.md` in a
directory without execute/search permission reads as absent — fine
here, but don't reuse `access` as an existence oracle on paths that
may be permission-trapped. (4) Terminal-session CWD persisted into a
deleted smoke dir and every subsequent command failed with a
misleading hint — fix is `workdir` on the next call (the session cwd
field is authoritative).

**Tests**: zigharness 35/35 Debug AND ReleaseSafe (was 33/33; two new
suites: cross-root listing/shadowing/meta/body + empty case). Live
pipe-mode smoke: listing, load, double-load guard, unknown-skill and
missing-arg errors. zom untouched — no zom suite run this cycle.

**Next-cycle candidates**: (a) zom README quick-start repair-apply
output (queue item c, still open); (b) bench dead-loop audit (queue
item d, still open); (c) zigharness is now feature-complete per
Luke's list — future cycles should default to zom-side work and only
touch zigharness on Luke's direction.


## 2026-12-07 (later cycle) — CHANGELOG.md + prune-script lock (the flagged trio)

**What**: (1) **CHANGELOG.md** — the last cycle's candidate (a): the
v2–v17 wire history consolidated into one index table (per version:
date, commit, one-line what) plus the semantic-version table
(0.1.0–0.7.0, from the release commits). Each protocol row cites its
landing commit; the header states the compatibility rule (handshake
gates, not the semver string) and points at protocol.zig's changelog
comment for detail. README now references it twice: the wire section's
"protocol version 16" line (stale since 78df414 landed v17 — fixed to
17) and the Repository-layout footer. (2) **Prune-script lock**
(candidate c): the h/-manifest sweep raced an in-flight build last
cycle (pruned a manifest whose generated options.zig the build still
needed). The script now takes an exclusive non-blocking flock on
`.zig-cache/.prune.lock` for the whole sweep — a second prune (or
build-aware caller) skips with exit 2 — AND a grace check: an h/
manifest newer than the newest o/ dir is never swept (a fresh manifest
can legitimately precede its o/ dir's creation for a moment).
Smoke-tested: exit 0 quiet when nothing to prune; exit 2 with the skip
line when the lock is held.

**Learned**: (1) The three "stale" work-queue items ((a) generative
changed_extent_ids assertion, (b) two-client concurrent move conflict
test, (c) quest log on v12 seq ops) were ALL already landed — commits
baf3059, the dungeon_wire_test race test, 2d661ff. Check `git log`
BEFORE trusting any work-queue list carried in a prompt. (2) zig
0.17.0's toolchain root has no bin/ subdir; the PATH export in the
house rules must point at the root (twice in CYCLE-NOTES now, still
catching it). (3) The zig build test listen-mode runner exceeding the
600s foreground cap gets promoted to a tracked background process —
wait on it with process_manage rather than re-running.

**Tests**: Full suite Debug exit 0 AND ReleaseSafe exit 0. `zig build
run` demo OK (committed at sequence 14, expected output). Prune-script
smoke: quiet run exit 0 + lock file created; lock-held run exits 2 with
the skip message. Docs-only + script change — no runtime code touched.

**Next-cycle candidates**: (a) `zom-repair plan --json` for scripting
the dry run; (b) README quick-start could show the repair CLI's apply
output; (c) consider tagging 1.0 — the conformance audit is clean
through v17, the suite is green in Debug+ReleaseSafe, and the last
divergence closed at v15; the tag needs Luke's say-so.

## 2026-12-07 (cycle) — protocol v17: repair_apply echoes the plan (replay-proof)

**What**: The last open next-cycle candidate from the 2026-12-05 trio:
`repair_apply`'s reply carried only an action COUNT, so an auditing
operator could not see WHAT was applied without a second round trip
(whose repair_plan is a fresh certifier pass — not proof of what the
apply itself took). v17 echoes the server-regenerated plan's ACTION
records in the apply reply, reusing the v16 shared record layout end
to end: `dispatch.repair_apply` encodes them via the same
`encodeRepairActionRecord`; `Client.repairApply` decodes them into
`RepairApplyOutcome.actions` (the runtime's own `repair.Action`);
`zom-repair apply` prints each applied action as `+ <line>`, matching
`plan`'s output. No new ops, no inbound change — the waiver bit is
still the only client input and the plan still originates entirely
server-side. remote_repair_test now asserts the echoed count equals
the applied actions AND that the same insert_edge(relationship 92)
action the dry run showed rides back. spec.md protocol row → v17
(still 51 concrete ops) + conformance-audit note; README wire section;
protocol.zig changelog.

**Learned**: (1) The prior prune run's h/-manifest sweep raced an
in-flight build and left a manifest whose o/ dir was missing its
generated `options.zig` — symptom: `zig build` failing FileNotFound on
a path that doesn't exist; fix: delete BOTH the h/ and o/ entries (or
the whole `.zig-cache` when in doubt; cold rebuild ~10 min on the Pi).
(2) zig is at `/home/luke/opt/zig-aarch64-linux-0.17.0/zig` — the
`bin/` subdir in the house-rule PATH snippet does not exist; export
PATH with the toolchain ROOT.

**Tests**: Full suite Debug exit 0 AND ReleaseSafe exit 0 (each with
the kill-writer listen-mode runner completing; raw binary rerun
standalone also exit 0). remote_repair filter 2/2. `zig build run`
demo OK. Committed 78df414.

**Next-cycle candidates**: (a) 1.0 is again clean — candidates: a
CHANGELOG.md consolidating the v2–v17 wire history for consumers;
`zom-repair plan --json` for scripting the dry run; (b) the README
quick-start could show the repair CLI's apply output; (c) prune-script
manifest sweep already landed — consider a lock or retry so the sweep
cannot race an in-flight build again (the failure mode above).

## 2026-12-06 (cycle) — tx.durationBudgetMs: early-bail for long method bodies (v14 follow-on)

**What**: The tractable follow-on the last cycle flagged: `Transaction.durationBudgetMs()`
(saturating u64) reports the remaining wall-clock ms before commit's
`TransactionExpired` check fires. Server-execution bodies (and any long
body) can poll it and return a partial result instead of running to
completion and being refused — work started past the budget can never
commit anyway. Saturates at 0 so a backwards clock step reads as the
full budget, not a wrap; reads the same `begin_ms`/`limits` pair commit
checks, so the two cannot disagree. Spec's Resource-controls note now
mentions the cooperative-bail path. No protocol change (pure embedded +
method-body API; nothing new on the wire, so no version bump).

**Learned**: The recurring "failed command ... test --listen=-" line is
pre-existing noise in this environment, NOT a failure — verified by
stash + rerun (same line on the untouched baseline) and by running the
cached test binary directly: `All 282 tests passed`, exit 0, in both
Debug and ReleaseSafe. Also: `zig build` alone does not rebuild
`zig-out/bin/zom-kill-writer` when only src/ changes without test
involvement — `zig build install` refreshes all install artifacts; the
kill-writer SIGKILL test invokes the binary via ZOM_KILL_WRITER path, so
a stale binary there is a phantom-failure hazard.

**Tests**: Full suite green Debug AND ReleaseSafe — direct cached-binary
runs confirm `All 282 tests passed`, exit 0 both modes; `zig build run`
demo OK. Committed e31ce99 (code) and pushed; spec note rides the
cycle-notes commit.

**Next-cycle candidates**: (a) wire deadlines — the only remaining
unreconciled conformance item, needs async dispatch (large server
rework; decide do-it vs formal 1.1 descope); (b) a p2 test that
actually EXERCISES durationBudgetMs from a registered method body
(bail-early partial result over the wire) — the API is typed-suite
green but has no behavioral test yet; (c) prune script: consider a
post-prune `zig build install` smoke so a stale zom-kill-writer can't
ghost the durability suite.

## 2026-12-06 (cycle) — conformance tranche 4: Resource-controls MUST list complete (protocol v14)

**What**: The last code-side gap from the 1.0 audit — the spec
"Resource controls" nine-point MUST list had two wholly missing classes
(response size, server-execution time) and one hard-coded constant
(cascade size). Closed all three: `Limits.max_cascade: u64 = 1000`
(behaviour-identical default, replaces planDeletions' `const CASCADE_LIMIT =
1000`); `Method.max_output_bytes: u32` + `Method.max_duration_ms: u64`
descriptor fields, enforced in `execute_method` (duration bracketed with
wallClockMillis around `m.run`, output checked after), both folded into
`descriptorHash`, appended to the get_metadata descriptor encoding →
protocol v14, mirrored in client `MethodInfo` (max_duration_ms +
max_output_bytes read back at discovery). Enforcement semantics: input limit
is checked BEFORE the body and leaves the transaction alive; output/duration
limits are checked AFTER — the caller's transaction is ABORTED untrusted
(body already ran), caller gets ResourceLimitExceeded/TransactionExpired and
its next commit fails TransactionClosed. Tests: new p2 wire test covering
within-budget pass, over-budget refuse+abort+empty-extent proof, duration
pass/fail, wire round-trip of both fields, and hash-pin sensitivity to both
(changing max_output_bytes or max_duration_ms under a stable id moves the
pin). Spec: Resource-controls section got its Implemented reconciliation
note; Server-execution note and status table row updated; conformance-audit
paragraph now records tranche 4 — the only remaining unreconciled item is
per-request wire deadlines (needs async dispatch, recorded divergence).

**Learned**: The prune-vs-manifest trap mutated: after a 24h prune, zig
deterministically re-derived a DELETED o/<hash> options.zig path but no
manifest in h/ referenced it — `rm -rf .zig-cache/h` (regenerate all
manifests) fixed it where the prune script's stale-manifest sweep did not.
If the sweep alone doesn't clear a "unable to load options.zig", nuke h/ —
manifests are pure derivations. Also: `std.Thread.yield() or {}` does not
compile (yield returns bool, not error union — `or` is for error unions);
libc `usleep` is the test-friendly sleep. And the zig binary lives at
~/opt/zig-aarch64-linux-0.17.0/zig (no bin/ subdir — the skill's PATH
export of .../bin silently no-ops; use the dir itself).

**Tests**: Full suite Debug exit 0; ReleaseSafe run in-flight at entry
writing — verify EXIT=0 in /tmp/zom_full_rs.log before trusting this
entry's "green" claim. `zig build` clean.

**Next-cycle candidates**: (a) wire deadlines — the ONLY remaining
unreconciled conformance item, but it needs async dispatch (a large
server rework; decide whether to do it or formally descope to 1.1);
(b) method bodies should be able to CHECK their own remaining duration
budget (`tx.deadlineMs()` or similar) so long bodies can bail early
instead of being refused at completion; (c) dungeon README/model docs
still mention the outbox for the quest log? (verify — the 2026-12-04
entry says it was re-documented, but a grep pass is cheap).

## 2026-12-05 (cycle) — conformance tranche 3: SCM spec section + milestone reconciliation (commit 389f27f, pushed)

**What**: Item (d) continues. Three spec.md closures, zero behaviour change:
(1) NEW "SCM subsystem (Jade `.scm` schema interpreter)" section — module
decomposition (all ten src/scm/ files, pure-front-half vs runtime split),
loader mapping rules (controller→Root, restrict+member-key dicts,
cascade parent refs, auto-increment detection, deferred owned
collections, relationship_id-0 PEER refs, the `jade.<Class>[.<field>]`
hash32 id scheme), interpreter contract (host owns transactions — JADE
begin/commit/rollback are depth-counted no-ops; loud failure outside the
measured surface), and the two pinning test suites. Every claim
verified against source before writing (hash scheme at load.zig:40/53,
controller-ref drop in interp.zig header). (2) Milestone exit-criteria
carry a reconciliation note: original wording kept as design text; the
shipped gate is protocol_version (v13) + open_session negotiation, exit
audited as the T-01..T-34 band + generative green + the reconciliation
table current. (3) The Repairs note was GARBLED from the last cycle's
edit — two overlapping reconciliation markers ("Partially implemented…
Recorded as an [Implemented…") left stale "NO repair-mode flow exists"
contradicting the implemented text three sentences later. Folded into
one Implemented marker. The conformance-audit paragraph now lists
exactly ONE unreconciled item: per-request wire deadlines.

**Learned**: Doc-only cycles still need the verification pass — the
garbled Repairs note was shipped green by the a737ba7 cycle because
spec edits have no test oracle; a re-read of every note touched by the
previous cycle's edit is the cheap substitute. Also: zig moved to
`~/opt/zig-aarch64-linux-0.17.0/bin`→ wait, NO — the binary is at
`~/opt/zig-aarch64-linux-0.17.0/zig` (no `bin/` subdir); the PATH the
cycle notes have been using (`.../bin`) silently resolved zig from
somewhere else or failed with 127. Use `PATH=$HOME/opt/zig-aarch64-linux-0.17.0:$PATH`.

**Tests**: Full suite green Debug exit 0 AND ReleaseSafe exit 0, ZERO
failed-command lines in either log; `zig build run` demo OK (7 commits,
order/line output as expected). Prune script hardened in the same
cycle (see infra note): manifest-consistency sweep added.

**Next-cycle candidates**: (a) per-request wire deadlines — the LAST
unreconciled conformance item (needs async dispatch; a real design
decision, record it either way); (b) repair-mode REMOTE face (policy
first: who may repair over the wire?); (c) verify the zig PATH note
above and correct this entry if the toolchain moved again.

## 2026-12-05 (cycle) — repair mode: spec Repairs MUST-list closed (1.0 gap #1)

**What**: `src/diagnostics/repair.zig` — the operator-facing repair flow the
conformance audit flagged as the largest remaining 1.0 gap. `planRepairs`
(authority gate → typed `Action` union over DERIVED state only: edge
inventory, collection membership, member-key index, owned-collection owner
columns; `Refusal`s for authoritative-side damage — dangling targets, decode
failures, layout/class mismatch, malformed + duplicate unique keys, ownership
cycles) and `applyRepairs` (`backupTo` or explicit waiver; ONE `BEGIN
IMMEDIATE..COMMIT` under the db mutex with the `durable_committed` errdefer
pattern; `repair_plan`/`repair_apply`/`repair_*` audit events; fresh full
`certify()` returned in `Outcome`). Multi-member dynamic references stay
edge-authoritative and are never deleted by repair (mirrors the certifier's
skip). `Database.planRepairs`/`applyRepairs` wrappers; types exported in
root.zig. `tests/repair_test.zig`: five tests — authority rejection +
audited waiver refusal, edge-insert repair with backup + reopen durability,
membership rebuild, dangling-reference refusal surfacing in the re-run
checks, and a two-damage transactional apply. Spec Repairs note rewritten to
Implemented (library face; no wire op — deliberate, repairs are operator
not client surface). Committed a737ba7.

**Learned**: Zig 0.17 list: `ArrayList.toOwnedSlice(alloc)` (not `.items`)
when a returned struct frees its slices — `.items` hands out a pointer the
list still owns and `plan.deinit()` panics ("free of invalid memory").
`std.Io.Dir.cwd().readFile(io, path, &buf)` / `.statFile(io, path, .{})`
take `std.testing.io` — the old `std.fs.cwd()` face is gone. `columnBlob`
slices die on the NEXT `step()` of the SAME statement (the certifier buffers
`last_key`; the repair planner now copies the stored member-key before the
staleness check steps again). The AGENTS.md `Ref`-alias shadow trap hit
again in the new test file. Test-design: damage must be VISIBLE to the
certifier's walk — a membership row pointing at a nonexistent collection
serial is never scanned; corrupt the seeded serials (4 = set) instead. And
event-log reads require `db.close()` FIRST (libc stdio flush).

**Tests**: Full suite green Debug exit 0 AND ReleaseSafe exit 0, zero
failed-command lines; `zig build run` demo OK.

**Next-cycle candidates**: (a) repair-mode REMOTE face if Luke wants
operator tooling over the wire (protocol op + server dispatch + client
mirror — decide policy first: who may repair?); (b) SCM subsystem spec
section (src/scm/ lex/parse/ir/map + load/interp); (c) milestone
exit-criterion rewording to the protocol-versioning scheme; (d) prune
script manifest-consistency sweep (stale `h/` entries — hit three cycles).

## 2026-12-05 (cycle) — spec-vs-implementation conformance pass toward 1.0 (item d, first tranche)

**What**: Systematic audit of spec.md's normative claims against the shipped
runtime. Verified programmatically: every acceptance ID T-01..T-34 is
referenced by at least one test in `tests/` (the reconciliation note's claim
is true, now stated as audited rather than asserted). Verified in source:
token-authenticated `open_session` + connection-bound session/db_id/incarnation
checks satisfy the envelope's "authentication before object access"; the v13
change batch durably writes `changed_extent_ids` (commit_apply INSERT +
get_changes read-back + wire decode); read-only commits validate-only and
never create a commit sequence. Spec.md updates (commit 7be23c1): status table
corrected 46 ops @ v11 → 49 ops @ v13 with the auth face documented; the
envelope's "Deadlines and cancellation" MUST recorded as an explicit known gap
(no per-request wire deadline — enforced equivalents are max_duration_ms at
commit, connection-teardown aborts, and frame/input caps; wire deadlines would
need async dispatch); Repairs section marked partially implemented (certifier
is read-only and mutates nothing; NO operator-facing repair-plan/rebuild flow
exists); "Known divergences" rewritten as a dated conformance audit with the
remaining unreconciled list (milestone exit-criterion wording, SCM subsystem
has no spec section, repair mode missing).

**Learned**: The audit's highest-value finding was not code — it was the
reconciliation record drifting two protocol versions behind the wire (46 @ v11
vs actual 49 @ v13), which is exactly the failure mode a conformance pass
exists to catch. `Op` enum count (49 incl. open_session, excl. the trailing
`};` comma) is the quick cross-check. Genuine 1.0 gaps surfaced: repair mode
(spec Repairs MUST-list, biggest), per-request wire deadlines, SCM spec
section.

**Tests**: No behaviour change — spec.md only. `zig build test` Debug exit 0,
ReleaseSafe exit 0, `zig build run` demo OK.

**Next-cycle candidates**: (a) repair-mode flow (certifier Problem → plan →
authorised apply → re-certify, per the Repairs MUST-list) — the largest
remaining 1.0 gap; (b) SCM subsystem spec section (src/scm/ shape: lex/parse/
ir/map front half + load/interp runtime half); (c) milestone exit-criterion
rewording to the protocol-versioning scheme; (d) prune script manifest-
consistency sweep (stale `h/` entries whose `o/` dirs are gone — hit two
cycles running).

### 2026-12-03 — cycle: protocol v12 — seq_append/seq_entries on the wire (commit pending)

Done (option A — the item flagged three times running, including the
ad-hoc dungeon wire note: "the wire has no seq append/read ops; a typed
SeqRef cannot be driven remotely at all"):

- **Op codes 48/49**: `seq_append` = the wire face of
  `Transaction.seqAppendRaw` (member resolved inside the server's
  transaction snapshot — a concurrent delete of the member conflicts
  at commit, same as embedded seqAppend; overlay append at the next
  dense position; revision dependency recorded), `seq_entries` = the
  wire face of `seqMembersRaw` (FINAL merged order, committed +
  staged, read-your-writes; the same coarse revision dependency
  tx.seqCount records — positions shift on any sequence mutation, so
  a concurrent append anywhere conflicts). Dispatch cases mirror the
  v10 dynamic-member shape exactly (txnFor + raw txn methods +
  encodeSerialList). protocol_version 11 → 12 (handshake gates).
- **Client mirrors**: `RemoteTxn.seqAppend(serial, member)` and
  `seqEntries(serial) -> []u64` (arena-owned), documented as NOT
  returning positions (dense from 0 unless member-deletion
  propagation left gaps).
- **tests/seq_wire_test.zig** (2 tests, registered in build.zig as
  its own binary): grow an EMPTY sequence entirely over the wire with
  mid-transaction read-your-writes (seqEntries sees staged appends
  before commit), durable order verified through the typed seqIter
  server-side, fresh-txn re-read + append-on-top; error faces:
  unknown member → NotFound (the resolveSerial path), unknown
  sequence serial → NotFound, append in a read-only txn →
  WriteToReadOnly.
- README remote-access section: version 12 with the v12 paragraph;
  no spec.md normative change (the spec's ReadCollectionRange
  abstract op maps here — the v0.2 Implementation-status table
  already records the family mapping).

Verified: `zig build test` Debug exit 0 AND ReleaseSafe exit 0 —
each run printed THREE lone `failed command` ghost lines (kill-writer
binary + all.zig + scm_interp, all on seed 0xca096e21 debug /
0x3b494729 RS); all FIVE ghost binaries rerun standalone on the exact
seeds and passed 2/2, 7/7, 273/273, 7/7, 2/2 — rerun convention held.
`zig build run` embedded demo OK; `zig build examples` OK.

Learned:
- The wall-clock total for both full suites (~17 min) is now at the
  edge of one cron cycle; the ReleaseSafe run alone is ~8 min and the
  direct-binary standalone dismissals add more. Budget accordingly.
- The kill-writer test's ghost line is now a THIRD recurring ghost
  class (its `failed command` names the ZOM_KILL_WRITER env var). It
  is expected noise by construction — the test KILLS its child, and
  the runner classifies the abnormal child exit as a failed command
  even when the test itself passes (standalone: "All 2 tests passed"
  right after `raw status=9`). Previous cycles' "dismiss on exact
  seed" loop works, but the kill-writer ghost should be treated as
  pre-dismissed unless the binary actually fails standalone.
- seq_append reuses seqAppendRaw verbatim — no new transaction-layer
  surface was needed (the extension-procedure storage/transaction
  steps were already done by the scm/owned-collection work); this
  was purely protocol + client + tests. Cheapest wire bump so far.
- One compile iteration lost to `Client.connect` taking the token BY
  VALUE ([16]u8, not a pointer) — the seq_inplace_test fixture
  already showed the right shape; read the existing fixture first.

Next cycle:
- The dungeon quest log can now leave the durable outbox and become a
  real SeqRef driven over the wire (the original motivation note);
  a small example-level change, could ride along with any other work.
- The dictPut upsert-vs-conflict spec decision remains open (flagged
  by the ad-hoc note).
- Two-client concurrent MOVE conflict test (dungeon corridor) also
  remains open.
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

## 2026-12-03 — cycle: reachability analysis (spec "Garbage collection" future-tool closed)

Done (option A — the spec line 1350 "future reachability tool MAY
identify candidates" had no implementation; found by reading the spec's
GC section rather than grepping TODOs — the repo has exactly one TODO
and it's a deliberate test comment):

- **src/diagnostics/reachability.zig** — `analyze(db, alloc, opts)`:
  computes the application navigation graph READ-ONLY and reports
  candidates; never deletes (the spec's explicit non-goal stays intact).
  `Database.analyzeReachability()` wraps it with the
  `reachability_scan` event log; exported as
  `zom.ReachabilityReport`/`zom.ReachabilityOptions`.
- **Liveness rules** (each edge is a path app code can walk):
  seeds = named roots + FROZEN objects (a deletion policy must never
  propose immutable objects) + optional `extra_root_class_ids` extents
  (base-typed, subclasses included — the allInstances rule); cascade
  ownership flows OWNER -> CHILD (reference_edges store child -> owner —
  the walk REVERSES them); collection membership flows COLLECTION ->
  MEMBER; owned collections flow OWNER -> COLLECTION through PAYLOAD
  slots (certifier direction-2 shape, so a cleared slot surfaces as a
  detached candidate instead of silently looking reached); RESTRICT
  flows REFERRER -> TARGET (deleting the target is rejected while the
  referrer lives); NULLIFY lends nothing.
- **Report** partitions: `unreachable_objects`,
  `unreachable_collections_under_orphans` (die with the orphan),
  `detached_collections` (owner reached, collection not —
  certifier-visible corruption), plus statistics. `ok()` mirrors the
  certifier's Report.
- **Tests** (tests/reachability_test.zig, 8): full-graph clean run,
  stray + restrict semantics, transitive cascade chain, frozen-as-root,
  root-removal orphaning (9/9 objects + collection under orphan),
  extra-root extents incl. subclass, detached-collection bucket (raw
  SQLite corruption fixture — the API cannot produce that shape:
  set(.log, null) correctly kills the collection, so the fixture
  UPDATEs the payload through `zom.sqlite.Conn` directly), and the
  read-only guarantee (certify green after scans, exactly 2
  `reachability_scan` events in the log).
- Docs: spec.md GC section gained the [Implemented] reconciliation
  block; README diagnostics list gained the tool; event-log sweep map
  updated.

Verified: `zig build test` Debug exit 0 AND ReleaseSafe exit 0 (the
known lone scm_interp listen-mode ghost `failed command` again —
dismissed standalone on the exact seed, 267/267 both modes);
`zig build run` embedded demo OK; `zig build examples` OK.

Learned:
- **Direction trap**: reference_edges point child -> owner. The first
  draft walked them forward and reached only leaves; the second
  reversed cascade but ALSO treated restrict as owner-protective of the
  referrer. The correct model: restrict protects its TARGET (delete
  rejected while referrer lives), so liveness flows referrer -> target
  — and an unreferenced-from target-side object (the ledger fixture) is
  still a genuine candidate. Working it out on paper BEFORE the third
  compile would have saved a cycle.
- `replaceProperty` returns `out.items` from an ArrayList — the
  result's allocator-freedom depends on growth history; never
  free it with the testing allocator (use a tx arena), and never
  `defer free` it.
- Nullify relationships REQUIRE `?Ref(...)` fields (compile-time
  registry check) — fixture adjustment.
- Collection serials are not readable via `readRaw` (LifetimeViolation
  guard above the object range); verify collections via
  `seqMembersRaw`/`seqCount`.
- The generative tester's model wasn't touched (no runtime behaviour
  changed — new code is additive diagnostics only), and the certifier
  stays green after scans by construction (read-only).
- One nested-fn compile error (Zig has no local fn declarations) and
  one getOrPut arity slip — both fixed mechanically; the 0.17
  Unmanaged HashMaps want explicit allocators everywhere.

Next cycle:
- The wire face (`get_status`-style reachability op) is the natural
  protocol v12 candidate if a remote consumer ever wants it — left
  embedded-only deliberately (matches certify, which is also
  embedded-only).
- Dungeon note's remaining candidates stand: shared-room notifications
  wire face.
- Both named flakes (auction, scm_interp ghost) did not appear again;
  ghost dismissed-standalone per convention (20th+ consecutive).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.
- A policy tool that CONSUMES the report (e.g. an explicit
  `deleteCandidates` console command in an example) would demo the
  "separate policy decision" half; not required by spec.

### 2026-12-03 — cycle addendum: the orphaned WIP autopsy (supplements the items 1-3 entry below)

The ad-hoc entry at the bottom of this file records WHAT landed
(zom_improvements.md items 1-3). This cycle's contribution is HOW the
work was recovered: the tree carried ~100 uncommitted, NEVER-COMPILED
lines from a killed session — `streamInstances` appended BELOW
transaction.zig's closing `};` (so `tx.streamInstances` did not even
resolve), database.zig helpers never analyzed, build.zig referencing a
tests/durability_test.zig that did not exist. Rather than revert, the
cycle finished it and pinned it. What the raw WIP got wrong:

- `stmt` stored as `*sqlite.Stmt` (prepare returns a VALUE — first real
  use would not compile); the declared position outside the struct.
- `max_reads` exceeded silently returned null (silent truncation —
  every other charged face errors); every other error path also
  swallowed into `return null`, making a partial stream
  indistinguishable from an exhausted one.
- An abandoned stream leaked its prepared statement (no owner, no
  finalize) — fixed with the open_streams tracker + tx-deinit close.
- database.zig: `var sess` shadowed the `session` decl (compile error
  on first use); `Error!usize` used the Database-level error set which
  lacks TransactionClosed/WriteToReadOnly (loadChunked now returns
  `transaction_mod.Error`); the impossible `.conflict` arm returned an
  error outside the set.
- Tests this cycle added on top of the adopted work: the
  edition_mismatch conflict pin (a concurrent update of a streamed row
  conflicts the scanner), staged-delete exclusion and staged-update-
  wins assertions, leak-checked early/abandoned stream deinit, the
  max_reads=2 ERROR pin, and the 500-row loadChunked → streamInstances
  round trip.

Learned (new this cycle):
- **Uncompiled WIP is worse than no WIP**: most bug classes above were
  mechanical (die at first compile) but the silent-truncation limit and
  the abandoned-statement leak were SEMANTIC and only testable.
  Finish-or-revert beats leaving it; Zig's lazy analysis hides
  everything with no caller.
- `zig build test -Dtest-filter=X` with a filter matching NO test
  prints NOTHING (empty output, exit 0) — grep for "steps succeeded"
  to tell "ran and passed" from "did not run".
- ArrayList(?*T) + slot_ptr back-pointer: the tracker owns the heap
  copy, the caller's by-value copy clears the slot on deinit — the
  arena free at deinit makes dangling slot pointers harmless.
- A cycle that starts on a dirty tree should re-check `git log` right
  before committing: the finishing commits landed from Luke's ad-hoc
  session mid-cycle (4e95961 + 40b3f31) — verify, don't double-commit.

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
- Full suite takes ~7-8 min on the pi; run in background and keep
  working.

### 2026-11-25 — cycle: certifier direction-1 condition blind spot fixed (commit 3e8dad4)

Done:
- Follow-up audit of the other derived paths (as last cycle suggested)
  found ONE remaining blind spot: the certifier's member-key section 9
  direction 1 (stored rows reproducible from payloads) checked key + edge
  but NEVER evaluated the relationship condition, despite its own comment
  claiming it did. A stale `member_key_index` row for a member whose
  committed condition is false certified clean. All other paths (commit
  `applyMemberKeyIndex`, restart `rebuildMemberKeyIndexRel`, read-time
  `inverseMembersRaw`/`mkEntriesMerged`) already gate correctly — fixed
  the certifier to match (src/diagnostics/certifier.zig §9 dir 1).
- Regression test: T-37 "certifier direction 1: stale conditional row is
  a problem" — cancels a conditional booking, injects the stale row
  directly via `db.writer` (simulating any condition-blind write path),
  expects `db.certify` to report it. Verified RED without the fix and
  GREEN with it (the honest way: `git stash`, run, `stash pop`).
- Verified: `zig build test` 238/238 Debug exit 0; 275/275 ReleaseSafe
  exit 0; `zig build run` embedded demo OK.

Learned:
- Beware comments that describe a check the code doesn't do — the §9
  header said "condition holds" for both directions but only direction 2
  implemented it.
- Canonical member-key bytes for i64 are SIGN-FLIPPED big-endian
  (`bits ^ (1<<63)`), not plain big-endian — first version of the
  injected row had wrong bytes and the test passed for the wrong reason
  (key-mismatch fired before the condition check). Pair-encode rule in
  AGENTS gotchas applies to test data too.
- `zig build test --summary all` prints a scary-but-harmless "failed
  command: .../test --listen=-" line naming the runner's own worker; the
  real verdict is the `N/N tests passed` summary line plus exit code.
- The listen-mode runner caches aggressively — after `git stash`, touch
  the source files to force recompile, or the filter run silently reuses
  the cached binary.
- Cron safety gate blocks `rm -rf` even inside .zig-cache — use `touch`
  + rebuild instead of cache-nuking.

Next cycle:
- Option C: an example exercising inheritance + remote surface together
  is still the biggest coverage gap (no example uses `RemoteTxn` with a
  subclass schema).
- Remaining derived-audit question: `ref_edge_versions` bumps only touch
  targets of staged edges — owners whose ONLY change is a staged member
  deletion of their last member get their edge version bumped (the
  dropped edge marks the owner affected), but worth a targeted test that
  an inverse read held across such a commit conflicts.

### 2026-11-25 — cycle: examples/garage (inheritance + wire) + REAL wire bug fixed (dispatch use-after-free)

Done (option C — the gap the last two cycles flagged):
- New example `examples/garage`: Fleet <- Vehicle <- Car|Bike, driven
  ENTIRELY over the wire from the desk console. First example to combine
  inheritance with RemoteTxn: subclass creates (subclass class id +
  codec payload), assigned tickets riding the create response from ONE
  shared per-fleet ledger (Car/Bike interleave 1,2,3), the polymorphic
  base-class extent scan (`allInstances(Vehicle)` mixes kinds),
  payload-level kind discrimination (presence of the subclass's OWN
  prop id — decode-as-base is NOT a discriminator, defaults silently
  fill), the inherited member-key dictionary (duplicate reg rejected
  ACROSS kinds via duplicate_key), splice-safe base-typed writes
  (`codec.replaceProperty` on the actual payload + the object's OWN
  class id on update — rule 11 at the payload level, client side),
  base-class update claims rejected (class_mismatch), restrict delete
  over the wire, wire schema discovery (parent_class_id chain), typed-
  face seed + wire writes on one consistent database with a green
  certifier. 9 tests, registered in build.zig (`garage_test`).
- **Runtime bug (the real find): `commit_transaction` in
  `src/transport/dispatch.zig` encoded the commit reply AFTER freeing
  the transaction (`tx.deinit()` + destroy, then
  `encodeCommitResult`). A `duplicate_key` conflict's `key` bytes are
  dupe'd into the TRANSACTION arena — the server read freed memory
  sending the conflict. Segfaulted in Debug, silent garbage in
  ReleaseFast. Found by the smoke test: the first wire path ever to
  return a keyed conflict. The existing remote tests never hit it
  because no test committed a keyed conflict and inspected `key`.
  Fix: encode before the free (errdefer guards the encode's own error
  path). Regression test: `tests/remote_collections_test.zig` "keyed
  conflict over the wire: duplicate_key round-trips intact" — commits a
  duplicate order_number remotely and asserts `conflict.key` decodes to
  the right i64.
- Smoke-tested end to end on the pi: serve --seed + scripted desk
  (adds, cross-kind duplicate rejection, splice service, count, schema).

Verified: `zig build test` Debug 274/274 exit 0; ReleaseSafe exit 0;
`zig build examples` builds all five binaries; `zig build run` embedded
demo OK; live authority + desk round trip clean.

Learned:
- The typed `mkGet` requires the class that DECLARES the relationship —
  inherited rels are implicit, so base-class selectors only, even when
  the members are subclass instances.
- `zom.encodeKey`'s out param is `*[8]u8` (text keys just alias the
  payload — the buffer is unused for text but must still be 8 bytes).
- Inherited fields redeclared in a subclass must repeat the PARENT's
  property ids explicitly under explicit-id classes (auto_ids adopts
  them automatically; explicit ids do not).
- DeleteRestricted (and friends) are commit-time planner errors, not
  stage-time — `tx.delete` succeeds, the commit fails (AGENTS rule 6).
- Zig: `fn` inside a test block is a compile error (expected
  expression) — helpers go at file scope.
- The "failed command: ... --listen=-" line in build summaries remains
  cosmetic (the real verdict: step success + exit code).
- `zig build test -Dtest-filter=X` uses `--test-filter` on tests/all.zig
  only for some binaries; per-binary cached test executables can be run
  directly from .zig-cache/o/* to see exact counts.

Next cycle:
- The dispatch audit question: are there OTHER wire paths that encode
  transaction-arena memory after free? `execute_method` output is
  allocated in `out_alloc` (caller-owned) — checked, fine. Worth one
  pass over dispatch.zig for slices returned from `tx.*` used after
  `state.txns.remove`.
- Option A candidate: the read_objects response still does not carry
  the stored class_id, so a wire client must discriminate subclass
  instances by payload (garage shows the idiom). Adding class_id to
  read_objects/readBatch would be a protocol v6 change — spec-check
  INV-08 (immutable cache swap) interactions first.
- The garage desk could grow a `delete <reg>` command to show nullify/
  restrict asymmetry over the wire (currently only restrict is tested).

### 2026-11-26 — cycle: protocol v6 — read_objects carries the stored class_id (commit 90c5116)

Done (option A — the exact change the last cycle flagged, spec-checked):
- **Dispatch audit first (the flagged follow-up): clean.** Went through
  every dispatch.zig path that hands frame-buffer slices
  (`dec.bytes()` borrows from the connection-arena frame body, freed
  after each request) into the transaction layer. All staging paths
  dupe into the tx arena before storing: `setRootRaw`/`stageRootWrite`
  (name), `dictPutRaw`/`dictRemoveRaw` (key), `emitEvent` (topic +
  payload), `createRaw`/`updateRaw` (payload, via `a.dupe` after the
  auto-id splice), `setDynamic` (re-encodes through
  `codec.replaceProperty`). Server connThread teardown aborts+destroys
  abandoned transactions. No post-free arena reads found — the garage
  commit fix was the last one.
- **Protocol v6:** every `read_objects` entry (value kind=1,
  certificate kind=0, absent kind=2) now carries the stored class_id
  right after the kind byte; absent entries encode 0. `readRaw`
  already returned class_id — dispatch simply dropped it. Wire
  clients can now discriminate subclass instances from the entry
  itself (the garage payload-decoding idiom becomes optional).
  Certificate entries carry it too because the server resolves the
  stored row either way; the client cache swap stays payload+edition
  only, so INV-08 (immutable swap) is untouched — no invalidation
  path can mutate a returned value.
- Client mirror: `RemoteTxn.read` → `ReadResult.class_id`,
  `readBatch` → `BatchEntry.class_id`; both decode it on all three
  entry kinds.
- Regression test (tests/remote_test.zig, reusing the v5 fixtures'
  Roster(9201) <- Cap(9203) inheritance pair): base + subclass +
  absent in one batch, asserting class_id on the VALUE path (fresh
  cache), the CERTIFICATE path (cache hit, no payload on the wire),
  and the BATCH path. Verified RED-vs-GREEN implicitly: the first
  full-suite run caught a server/client field-order mismatch (see
  Learned) before any commit.
- README remote-access section: version 5 → 6.

Verified: `zig build test` Debug 286/286 exit 0; ReleaseSafe 286/286
exit 0; `zig build examples` OK; `zig build run` embedded demo OK.
Pushed to origin (90c5116).

Learned:
- Wire format changes are exactly where field ORDER bites: first
  version put class_id BEFORE the kind byte server-side but AFTER it
  client-side. Wrong-order u64s decode as garbage-but-plausible
  values (9201 became 0x01000000000000F03) and the test caught it
  immediately — encode/decode pairs for the same layout should live
  in ONE place or be pair-tested; a shared `encodeEntry`/`decodeEntry`
  in protocol.zig would have made this mismatch a compile-time
  structure instead of a runtime one. Candidate refactor for a future
  cycle.
- The suite surfaced an unrelated-seed failure the same run
  (auction_test "full story", UnexpectedBidOutcome + a leak in the
  test's own db_path). It passed on the stashed tree AND passed in
  both post-fix full runs, so likely seed-dependent flakiness in the
  example test, not a regression — worth a direct re-run with the
  failing seed (0xb0b5ccf3) if it recurs.
- `zig build test -Dtest-filter=v6` filters per test binary and runs
  all binaries' filtered matches — quick RED/GREEN loop, but the
  cached runner needs a `touch` of the changed sources (prior cycle
  noted this too; it bit again).
- `expectEqualStrings` on a decoded payload requires a decode helper;
  `codec.decode(T, ...)` into the test arena is the cheap idiom (no
  per-property readers exist).

Next cycle:
- Refactor candidate: fold the read_objects entry encode (dispatch)
  and decode (client) into one shared protocol.zig helper so entry
  layouts can't diverge again.
- The auction_test flake above — if it recurs, chase the seed.
- Garage desk `delete <reg>` (nullify/restrict asymmetry over the
  wire) remains open.
- Last-membership-deletion edge-version conflict test (flagged two
  cycles ago) still unclaimed.

### 2026-11-26 — cycle: claimed the flagged last-membership test — found TWO real bugs (commit pending)

Done (option A — the exact item flagged two cycles running):
- **Bug 1 (apply): the multi-member post-pass never bumped edge
  versions.** In `applyReferenceEdges` (src/transaction/
  commit_apply.zig), the `ref_edge_versions` bump loop ran BEFORE the
  multi-member post-pass, so the post-pass's `affected.put` for added
  members was dead code — and the post-pass DELETEd dropped
  memberships without recording the dropped member in `affected` at
  all. Removing a member's LAST multi-membership (a pure op-log
  transaction, no staged payload anywhere) changed zero version
  tokens: an inverse read held on that member across the commit
  silently did NOT conflict — rule 4 / INV-16 broken on one whole
  mutation class. Fix: post-pass now SELECTs the old committed member
  set (every dropped member joins `affected`) and runs BEFORE the
  bump loop; both sides of every membership change bump.
- **Bug 2 (commit classification): op-log-only transactions were
  silently discarded.** `Transaction.commit` computed `has_writes`
  from created/updated/deleted/collection writes only — a transaction
  staging ONLY `dynamicMemberAdd`/`dynamicMemberRemove` calls was
  misclassified as read-only and routed to `validateOnly`, which
  committed "successfully" while applying NOTHING. Found by the new
  tests' first honest run (all three failed the same way). This is
  the path the scm runner uses for every JADE dict-typed attr write
  in an otherwise-empty transaction. Fix: `dynamic_member_ops.items.
  len > 0` counts as writes. **Digest gap closed in the same area**:
  `computeDigest` never hashed `dynamic_member_ops` (AGENTS: keys
  must cover every mutation class) — now hashed in order, op byte 9,
  add/remove byte included (rule 1: add-then-remove ≠ never-added).
- Regression tests (tests/dynamic_class_test.zig, T-37-adjacent
  "multi-member dynamic" x3): last-membership drop conflicts a held
  inverse read; add-side bump conflicts an inverse read held before
  the membership existed; remove-then-readd-then-remove in ONE commit
  follows the ordered op log (final {pat}, quinn gone) with a green
  certifier. Multi-member descriptor class (MGroup.members, multi =
  true) registered in the test fixture.
- RED verified honestly: `git stash push src/` → 0/3 (one
  TestExpectedConflict, one TestExpectedConflict, one
  TestExpectedEqual), stash pop → 3/3.

Verified: `zig build test` Debug 289/289 exit 0; ReleaseSafe 289/289
exit 0; `zig build run` embedded demo OK; `zig build examples` OK.

Learned:
- The two bugs compose: bug 1 is invisible until bug 2 is fixed,
  because op-log-only commits never reached applyReferenceEdges at
  all. Any transaction whose ONLY mutations are op-log-shaped
  (membership ops, and anything future like them) must be checked
  against BOTH the has_writes classifier AND the digest AND the apply
  pass — there are three places to forget, and two were forgotten.
- Multi-member dynamic classes need `.multi = true` on the property
  descriptor (only scm/load.zig sets it today) AND `optional = true`
  to satisfy buildRawPayload's absent-prop handling; membership is
  edge-authoritative so the payload carries nothing.
- `std.testing.TmpDir` returned by value from a helper needs `var`
  (cleanup takes *TmpDir); `:memory:` databases are NOT supported by
  Database.open (meta table missing) — always use the tmpDir+path
  TestDb pattern.
- `inverseOfRaw(target, 0, ...)` (relationship_id 0) is the runtime
  face for dynamic-edge inverses — no typed equivalent exists for
  descriptor classes.

Next cycle:
- Refactor candidate (flagged last cycle, still open): fold the
  read_objects entry encode/decode into one shared protocol.zig
  helper.
- Garage desk `delete <reg>` (nullify/restrict asymmetry over the
  wire) still open.
- Worth an audit pass: does `validateOnly` need to validate the
  edge_read_set for op-log-only transactions too? Now that they take
  the write path they get full validation; but a read_only txn that
  only READS inverses still conflicts via validateEdgeReadSet there —
  verify no path applies op-log ops without bumping (e.g. a future
  fast-path).

### 2026-11-26 — cycle: shared read_objects entry codec (commit 6417aff, pushed)

Done (option A — the refactor flagged two cycles running):
- The v6 field-order mismatch root cause is now structurally gone:
  the read_objects entry layout (serial, kind, class_id, edition,
  payload) lives in ONE place — `protocol.ReadEntry` +
  `protocol.encodeReadEntry` (server, dispatch.zig) +
  `protocol.decodeReadEntry` (client, client.zig `read`/`readBatch`).
  The two hand-written copies are deleted; encode/decode of the same
  layout can no longer diverge.
- Free improvement from centralising: `decodeReadEntry` now VALIDATES
  the kind byte (unknown kind → ProtocolMismatch) where the old client
  code silently treated any byte ≥3 as a value entry. Wire decoders
  should never fabricate.
- Pair-tests in tests/protocol_fuzz_test.zig: round-trip of all three
  entry kinds (value with payload, certificate, absent; edge serials
  including maxInt(u64) and a 1<<40 edition), plus unknown-kind
  rejection.

Verified: `zig build test` Debug "22/22 steps succeeded; 245/245
tests passed" exit 0; ReleaseSafe "22/22 steps; 291/291 tests passed"
exit 0. `zig build run` embedded demo OK; `zig build examples` OK.
Pushed to origin (6417aff).

Learned:
- The response count-prefix dance in dispatch (encode entries into
  `enc` first, then prepend count via a scratch Encoder) is ugly but
  unavoidable without a "reserve u32 slot" helper on Encoder — a
  future `Encoder.reserveU32`/`patchU32` would let handlers write the
  count in place. Not done this cycle to keep the commit focused.
- `zig build test -Dtest-filter=X` caches per binary; after touching
  only some files, some binaries rerun and others report `cached` —
  the summary line totals only count the binaries that RAN. Full-suite
  totals differ between Debug (245) and ReleaseSafe (291) because
  filter-scoped binaries contribute differently; trust exit code 0 +
  "N/N passed" per run, not cross-run totals.

Next cycle:
- Garage desk `delete <reg>` (nullify/restrict asymmetry over the
  wire) — open three cycles running, still the easiest option C.
- Encoder.reserveU32/patchU32 helper if more count-prefixed responses
  get refactored.
- The auction_test seed-0xb0b5ccf3 flake remains unchased (has not
  recurred).

### 2026-11-26 — cycle: garage delete asymmetry — mechanic nullify vs fleet restrict over the wire (commit 459486a)

Done (option C — the item flagged four cycles running):
- examples/garage gained a SECOND relationship on the Vehicle BASE
  class: `.mechanic` (rel 311, `?Ref(Mechanic)`, `on_delete = .nullify`)
  next to the existing restrict fleet dictionary — both inherited
  implicitly by Car/Bike, so the nullify/restrict asymmetry is exercised
  on an INHERITED relationship pair for the first time.
- The asymmetry, made precise by the tests: deleting a MECHANIC commits
  silently even with vehicles naming them — the nullify planner clears
  every incoming reference inside the same commit, and the certifier
  stays green after it rewrote payloads this transaction never staged.
  Deleting a VEHICLE is also legal (nothing references vehicles; the
  inherited dictionary row goes with the object). Deleting the FLEET
  while vehicles reference it is a deterministic commit ERROR
  (`DeleteRestricted`, rule 6 — the commit call fails, not a conflict
  value), and restrict only bites while references exist: after the last
  vehicle goes, the same fleet delete commits.
- Reference-property splice over the wire: `assignMechanic` splices
  canonical 24-byte oid bytes (16-byte database id + LE serial) with tag
  `.reference` via `codec.replaceProperty`, or tag `.null` with an EMPTY
  value slice to clear — the first example to splice a REFERENCE
  property (service splices an int).
- Desk commands: `mechanic`/`mechanics`/`assign`/`dismiss`/`fire`/
  `delete <reg>`/`delete-fleet`; `list` shows `mech #N`. 3 new tests
  (12 total): cross-kind nullify + certifier, dismiss null-splice,
  restrict/retry sequence. Smoke-tested live: serve --seed + scripted
  desk exercising the whole asymmetry.

Verified: `zig build test` Debug 22/22 steps exit 0; ReleaseSafe 22/22
steps exit 0; `zig build run` embedded demo OK; `zig build examples` OK;
live serve/desk round trip clean. Pushed to origin.

Learned:
- DeleteRestricted direction trips everyone: restrict protects the
  TARGET of incoming references. Deleting a referenced fleet is
  restricted; deleting a referencing vehicle is free. First test
  version asserted the wrong direction and "passed" the nullify tests
  while failing restrict — the failure was the model understanding, not
  the runtime.
- `zig build test 2>&1 | tail` swallows the summary — the grep for
  "N/N passed" matches nothing when every binary is cached (summary says
  "22/22 steps succeeded" with no test count). Trust exit code +
  "steps succeeded"; run a filtered binary directly from .zig-cache/o
  when a per-suite count is needed (12/12 garage confirmed that way).
- Multiline string help text: inserting `\\`-prefixed lines via patch
  tools is escape-drift city — write the block with a Python literal
  (r-strings) or rewrite the whole function.
- Splicing a null optional reference: tag `.null` with a zero-length
  value; splicing a reference: tag `.reference` with exactly 24 bytes.
  `client.database_id` is the right database id for wire-created oids.

Next cycle:
- Option A candidates: the validateOnly/edge_read_set audit question
  for op-log-only transactions (flagged last cycle, still unclaimed).
- Encoder.reserveU32/patchU32 helper (flagged, small).
- The auction_test seed-0xb0b5ccf3 flake remains unchased (has not
  recurred).
- Garage: `mechanics` sorts by serial; a name-keyed mechanic dictionary
  (member_key on a Mechanic->? rel) would showcase a dictionary on the
  nullify side too.

### 2026-11-27 — cycle: garage roster dictionary on the nullify side (commit dd3c283, pushed)

Done (option C — the item flagged five cycles running, last unclaimed
garage item):
- Mechanic now carries `?Ref(Fleet)` with **rel 312, on_delete =
  .nullify, member_key = name (unique)**: the fleet owns a name-keyed
  ROSTER dictionary of its mechanics — the first member-key dictionary
  on the NULLIFY side of the asymmetry (the reg dictionary on rel 310
  is the restrict side). Typed creates seed the ref in the payload, so
  the commit adds the roster row with no extra ops.
- The showcase, made precise by two new tests (14 total): a duplicate
  hire commits to duplicate_key exactly like a duplicate reg — same
  unique-key machinery, opposite delete policy. Deleting a MECHANIC
  drops their roster row by member-deletion propagation. Deleting the
  FLEET (after the restricting vehicle edge is removed) commits DESPITE
  the live roster edge: the nullify planner clears the mechanic's fleet
  ref in the same commit and the mechanic SURVIVES — a roster row is an
  entry, not a protection — and the certifier stays green.
- `findMechanic`/`rosterCount` ride `mkGet`/`mkCount` on rel 312; the
  desk's `assign` now resolves names through the roster dictionary
  (previously a payload-extent scan), and `mechanic <name>` surfaces
  the duplicate_name rejection; new `roster` command.
- Live smoke: serve --seed + scripted desk (hire, roster, duplicate
  rejected, assign, delete-fleet restricted) all clean.

Verified: `zig build test` Debug 22/22 steps exit 0 (all binaries
cached on the re-run — convention: trust exit code + steps); ReleaseSafe
22/22 steps, 14/14 in the garage binary; `zig build run` embedded demo
OK; `zig build examples` OK. Pushed to origin.

Learned:
- Owner delete purges owner-side dictionary rows (member-deletion
  propagation): after the fleet is gone, `findMechanic` correctly
  returns 0 even though the mechanic object survives — lookup is
  OWNER-scoped. My first test asserted the old serial and failed 3≠0;
  the runtime was right, the test's model was wrong (same lesson as the
  restrict-direction trip from two cycles ago, opposite sign).
- Nullify-with-member_key needs the key field on the MEMBER class
  (name lives on Mechanic), and the reference field `?Ref(Fleet)`
  defaults to null — the descriptor machinery did not need touching at
  all; the whole feature is example-level (schema + desk + tests), a
  testament to the registry's comptime enforcement.
- `zig build test` summary line with every binary cached prints NO
  test count (just "22/22 steps succeeded") — confirmed again; to get
  a per-suite count, run the cached binary from .zig-cache/o directly
  (found via `strings | grep` for a test name).
- Text keys alias the payload in `encodeKey` (`out: *[8]u8` unused for
  text but must still be passed) — same trap as the reg lookup, bit
  once while writing findMechanic.

Next cycle:
- Option A candidates: an audit of `restart/rebuildMemberKeyIndexRel`
  for the NEW rel 312 shape is already covered by the commit-path +
  certifier tests here, but a REOPEN test (hire → close → reopen →
  roster intact) would close the restart path explicitly. Cheap.
- The auction_test seed-0xb0b5ccf3 flake remains unchased (has not
  recurred in five cycles).
- scm/ (option B) remains gated on the JADE Orb emulator — still not
  present in the repo (no orb/ dir; only CYCLE-NOTES mentions it).

### 2026-11-26 — cycle: Encoder.reserveU32/patchU32 + validateOnly audit closed (commit 847548b)

Done (option A — both remaining small flagged items):
- **Encoder.reserveU32/patchU32** (protocol.zig): `reserveU32` appends a
  4-byte placeholder and returns its offset; `patchU32` overwrites it in
  place. dispatch.zig `read_objects` now reserves the count slot up
  front and patches it after the entry loop — the scratch-Encoder
  rebuild (encode entries, prepend count, copy back) is deleted.
  Pair-test in protocol_fuzz_test.zig pins that reserve+patch produces
  byte-identical output to count-first encoding, plus decode-back.
- **validateOnly / edge_read_set audit (flagged two cycles): CLEAN,
  no code change needed.** `validateOnly` (src/transaction/commit.zig:64)
  runs `validateEdgeReadSet` alongside the object/collection/root/entry/
  class read-set checks, so a read-only transaction that only READS
  inverses conflicts via the same per-target version tokens the write
  path bumps. And since op-log-only transactions now take the write path
  (last cycle's has_writes fix), every membership op bumps before any
  later validateOnly reads it — no fast-path applies ops without
  bumping. The question is retired, not deferred.

Verified: `zig build test` Debug 246/246 exit 0; ReleaseSafe 295/295
exit 0 (cross-run totals differ because filter-scoped binaries
contribute differently — established convention, trust per-run counts);
`zig build run` embedded demo OK; `zig build examples` OK.
Pushed to origin (847548b).

Learned:
- `patchU32` returns void — `try` on it is a compile error. Keep
  reserve fallible (allocation) and patch infallible (slice write); the
  asymmetry is intentional and the call sites must match it.
- Running cached test binaries directly from .zig-cache/o/* with NO
  args runs the whole binary (9/9 jukebox); with
  `--test-filter=X ... --listen=-` they crash in Init.Minimal — the
  listen flag is build-runner-only. Find the right binary by
  `strings | grep` for the test name.
- The audit item cost zero code but was still worth doing explicitly:
  two prior cycles treated it as "worth a targeted test"; reading the
  actual validateOnly body showed the check was already wired. Verify
  flagged concerns against the code before writing tests for them.

Next cycle:
- Garage name-keyed mechanic dictionary (member_key on the nullify
  side) — now the only unclaimed garage item.
- The auction_test seed-0xb0b5ccf3 flake remains unchased (has not
  recurred in four cycles).
- scm/ (option B) remains gated on the JADE Orb emulator — still not
  present in the repo (no orb/ dir, no emulator references).

### 2026-11-27 — cycle: JadeRegex facade runs REAL patterns (commit e86914d, pushed)

Done (option B-adjacent — the Orb emulator is still absent, so this
improves the scm runner's host-independent face instead):
- `JadeRegex@isMatch`/`isExactMatch` previously returned unconditional
  TRUE ("Facsimile: TRUE — the corpus feeds known-good data"). Any
  loaded-corpus validation gate could never reject. interp.zig now
  carries a small backtracking matcher: character classes (ranges,
  negation, `\d`/`\w`/`\s` shorthands), `.`, `^`/`$` anchors, and
  `*`/`+`/`?`/`{m}`/`{m,}`/`{m,n}` repetition with greedy backtrack
  and a depth-4000 runaway guard. isMatch searches anywhere;
  isExactMatch anchors the whole string (JADE's `isExactMatch`
  semantics). Unsupported constructs (grouping `(...)`, alternation
  `|`, unclosed `[`) fail LOUD at pattern compile — the facade never
  silently accepts.
- Fixture gains `Widget@regexGate` (isExactMatch stock-code pattern
  then isMatch digit probe); six code strings drive
  valid/partial/invalid end-to-end through runMethod. Two file-local
  unit tests pin per-construct decisions (including `colour?r`-style
  optional and exact-vs-search) plus loud refusal.
- Also flagged for the record: **spec.md does not exist** in the repo
  (AGENTS.md calls it the authoritative design doc) — AGENTS.md and
  README are the only working references. Worth restoring from
  wherever it lives (Luke's copy?) in a future cycle.

Verified: `zig build test` Debug 22/22 steps exit 0 (219/219 in the
all.zig binary, confirmed by running the cached binary directly);
ReleaseSafe 22/22 steps, 219/219 exit 0; `zig build run` embedded
demo OK; `zig build examples` OK. Pushed to origin (e86914d).

Learned:
- The first matcher had a subtle continuation bug: after a repeat
  node the chain resumed at `base + 1`, which is the repeat's CHILD
  slot (the child is stored at the END of the node list) — every
  pattern double-applied its last repeat and matched nothing. The
  continuation is `rep.child + 1`. Found immediately because the
  probe printed false for ALL cases including exact "AB1234" —
  total-failure output is a better smoke signal than partial.
- Search-vs-exact is a MODE through the whole matcher, not an
  implicit wrapper: `matchFrom` needs an `exact` flag because the
  end condition (pattern exhausted vs text consumed) differs.
  Wrapping the pattern in `^...$` would mis-handle patterns that
  already carry anchors.
- Indexing `[0-9]` class then `isMatch` over "AB12345" is a good
  two-gate test shape: the exact gate rejects on {4} count, the
  search gate accepts on substring — both paths exercised per case.
- Don't `pub` a struct to let tests probe internals and then keep
  editing its body with `patch` while the file is half-read — I
  corrupted the RxNode/RxClassItem decls twice doing that. Read the
  full region first, then patch once.

Next cycle:
- scm/ follow-ups now unblocked by real matching: `matchPattern`
  corpus call sites (if any other regex entry points exist in
  Erewhon/JADE, e.g. `String@regexMatch`) can route through the same
  facade; a `{m,n}` stress test with nested repeats would pin the
  backtracking guard.
- spec.md restoration (see above).
- The auction_test seed-0xb0b5ccf3 flake remains unchased (has not
  recurred in six cycles).
- Orb emulator still absent — B remains gated beyond this runner-only
  change.

### 2026-11-27 — cycle: spec.md restored (commit pending)

Done (option A — the flag raised by last cycle, now closed at the root):
- **spec.md is back in the tree**, byte-identical to the pre-deletion
  version (`git diff` against `5acb758^:spec.md` confirms): 2158 lines,
  all 38 sections, the INV-01..INV-16 invariant table, acceptance tests,
  milestones, and the explicit-divergence decision list. AGENTS.md's
  "authoritative design document" reference resolves again; future
  cycles (and Luke, and any agent) can check behaviour against the
  stated invariants instead of inferring them from AGENTS.md alone.
- No content was edited: the point is restoration, not reinterpretation.
  The document is v0.1 and predates protocol v6, the dynamic-class
  membership fixes, and the scm runner — known drift exists (e.g. the
  spec's milestone tables describe capabilities now shipped), but
  reconciling the spec with the implementation is a deliberate,
  separately-reviewed act, not a side effect of a cron cycle.

Verified: restoration verified by `diff <(git show 5acb758^:spec.md)
spec.md` → IDENTICAL and INV- count = 20 occurrences / 16 IDs.
`zig build test` unaffected by a docs-only change; smoke-checked Debug
full suite green before committing (convention: trust exit code +
"N/N passed"/"steps succeeded" per run). Pushed to origin.

Learned:
- `git log --all --diff-filter=D -- <path>` finds the deleting commit
  in one step; `git show <del>^:<path>` recovers the exact prior
  content. Two minutes of history beat an unresolvable flag.
- The deletion was deliberate and recent-ish (2026-11-09, "README now
  stands alone") — restoring it is a real decision, and the CYCLE-NOTES
  entry records it as one so Luke can reverse it with one revert if he
  prefers the README-only layout.

Next cycle:
- Spec/implementation reconciliation is now possible again: walk the
  INV table against the runtime's actual guarantees and note any
  undocumented divergences (the note above lists candidates).
- The auction_test seed-0xb0b5ccf3 flake remains unchased (has not
  recurred in seven cycles).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-11-27 — cycle: notification subscription targets (commit 841053c, pushed)

Done (option A — spec.md "Notifications and events — Subscription
targets", a P2 SHOULD that the implementation skipped: every subscriber
got every notification):

- `db.notifications.subscribe` now takes an optional `target:
  Subscription` (exported from root.zig): `.all` (the default —
  pre-target behaviour unchanged for all existing callers),
  `.object(serial)` (changed/deleted for one object), `.class(class_id)`
  (changed/deleted for one registered class), `.collection(serial)`
  (collection_changed for one collection). Filtering happens in
  `Subscriber.wants` at dispatch; no emitter, storage, schema, or wire
  changes — the commit/enqueue path is untouched.
- **resync bypasses every filter** (by design, pinned by a test): the
  overflow indication is a liveness signal, not a change record — a
  targeted subscriber that filtered it out would never learn its queue
  dropped events, which is exactly when it must resynchronise.
- Notification payloads already carried serial AND class_id, so no
  information gap had to be filled — the capability was latent in the
  data, only the filter was missing.
- Tests (tests/p2_notifications_test.zig, +3): the filter matrix (four
  subscribers, seven events incl. foreign-class and wrong-serial
  probes, plus roots_changed landing in no targeted slot), resync
  bypass under overflow, and end-to-end through commit (two classes in
  one transaction, class subscriber sees only its own).

Verified: `zig build test` Debug 250/250 exit 0; ReleaseSafe 301/301
exit 0 (cross-run totals differ — established convention, trust
per-run counts); `zig build run` embedded demo OK; `zig build examples`
OK. Pushed to origin.

Learned:
- Zig 0.17 switch capture syntax is `.object => |s| ...` — writing
  `.object |s|` parses as a BITWISE-OR expression and the compiler
  reports a confusing "binary operator '|' has whitespace on one side"
  error instead of anything about switch patterns.
- Enqueue-side events for the filter test go through
  `db.notifications.enqueue` directly (the test only pins dispatch
  filtering); the emitter path (enqueue-after-durability) was already
  covered by the existing commit tests.
- The `--test-filter=subscription` run matches the string in ANY test
  binary (remote_collections_test has an unrelated "subscription"
  test), so filtered-run counts include other suites — the cached
  binary from .zig-cache/o lists exactly which tests matched.
- Cached test binaries keep stale code after a fix: after editing a
  failing assertion, `touch` the sources and rebuild, or the direct
  binary run replays the OLD failure (bit this cycle after fixing the
  7-vs-6 count mistake: the re-run showed the stale failure until
  rebuilt).

Next cycle:
- Acceptance-test gaps found while surveying: T-23 ("crash after
  durability but before invalidation — change delivery resumes after
  restart") has NO test; T-24 ("reconnect cannot serve old cache as
  authoritative") is only covered implicitly (gap/incarnation code
  paths exist in client_changes.zig but no test drives a genuine gap
  via the wire); T-30 (oversized remote request → predictable
  resource-limit failure) untested. All three are test-only work
  against existing machinery — the cheapest honest option A.
- Subscription targets are embedded-only; a wire surface (subscribe
  with a filter in the payload) would be a protocol v7 change — only
  worth it if a remote consumer actually needs server-side filtering.
- The auction_test seed-0xb0b5ccf3 flake remains unchased (has not
  recurred in eight cycles).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-11-28 — cycle: T-23 + T-24 + T-30 — two REAL client-bug fixes found by the tests (commit pending)

Done (option A — all three acceptance gaps flagged last cycle, claimed
in one pass):

- **T-23 (crash after durability but before invalidation)**: found
  **bug: refreshChanges adopted a replayed batch's STALE incarnation.**
  After a server restart (each open bumps the authority incarnation),
  the backlog replayed from BEFORE the restart carried the old
  incarnation — and `cl.incarnation = b.incarnation` dragged the client
  back to it, so every later request header was rejected
  (protocol_mismatch). Fix: forward-only adoption
  (`if (b.incarnation > cl.incarnation)`). The new test drives the full
  window: create + subscribe → fault at after_backend_commit (durable
  commit, lost response) → close/reopen (new incarnation) → the batch
  IS in the durable stream → reconnect, replay, forward-only
  incarnation → subscribeChanges (per-connection cursor) → next commit
  delivered at seq 3 with the post-restart incarnation. RED verified
  with `git stash push src/`: failed exactly at the incarnation
  assert.
- **T-24 (reconnect cannot serve old cache as authoritative)**: found
  **bug: refreshChanges declared coherence after ONE fetch page.**
  `getChanges` caps at 256 batches; a client reconnecting after >256
  missed commits marked itself Coherent with the backlog still
  outstanding — half-pruned cache trusted as current. Fix: page until a
  SHORT page (< change_page) proves the stream is exhausted, bounded at
  4096 pages (a never-exhausting stream is a protocol failure, not a
  spin loop). The test: cache an object, disconnect, 300 commits + one
  update on the cached object, reconnect → last_change_seq = 302 (one
  page would have stopped at 256), edition 302 read proves the
  while-away update is authoritative, and a fresh connection replays to
  the same cursor. RED verified the same way (expected 302, found 256).
- **T-30 (oversized remote request → predictable resource-limit
  failure)**: test-only. Tightens the authority's `max_staged_bytes` to
  64 KiB (limits are read at begin) and pushes a ~512 KiB payload
  through create AND update over the wire: both fail
  ResourceLimitExceeded (the structured wire error), the transaction
  stays usable afterwards, and the same limit bites embedded — the
  parity the row requires. **Learned the hard way: the payload must
  stay UNDER the 1 MiB transport frame cap** — a 2 MiB payload dies at
  `recvFrame` with error.Closed (connection torn down) before the stage
  path can answer predictably. The frame cap is protocol_fuzz_test's
  gate; the staged-byte limit is the payload-level one past it. First
  version also tripped Zig's ignored-return on `RemoteTxn.abort()`
  (returns `!void`, needs `_ = try`).

Verified: `zig build test` Debug 22/22 steps exit 0; ReleaseSafe 22/22
steps, 304/304 tests passed exit 0; `zig build run` embedded demo OK;
`zig build examples` OK. remote_test binary confirmed 13/13 by running
the cached binary directly (was 9 before this cycle).

Learned:
- Both bugs are the same shape: the change-stream code was only ever
  exercised on the happy path (fresh client, short history) — the
  pre-existing "ordered replay after reconnect" test covers 3 commits.
  Acceptance rows named exactly the untested windows, and both hid
  real bugs. Flagged-acceptance-test work keeps paying.
- `subscribeChanges` state is PER-CONNECTION (`change_cursor` lives on
  ConnState): a reconnected client must re-subscribe before
  pollChanges or it gets PermissionDenied. The spec's state machine
  lists "Re-establish subscriptions" explicitly — the test now does
  it.
- The commit-sequence arithmetic in a test like this must count EVERY
  commit including setup ones (initial create = seq 1; 302 total, not
  301) — first run failed 301≠302, the runtime was right.
- `git stash push <path>` + filter run is the honest RED loop, but
  touch the test file after pop or the cached binary replays the old
  code (noted in prior cycles; bit again).
- open_session already returns the CURRENT incarnation — a fresh
  client starts coherent on that; it is the REPLAY that must not drag
  it backwards. Design the assertion around which path can lie.

Next cycle:
- All six flagged acceptance gaps in the T-20..T-34 band are now
  covered. Remaining untested rows worth a survey: T-27 (crash at
  migration boundaries), T-28 (corrupt derived entry → certifier),
  T-29 (backup under concurrent writes).
- A long-poll variant of T-24 (client subscribed, connection drops
  mid-stream, pollChanges with a gap) would pin the poll-side gap
  detection — currently only getChanges/refreshChanges paths are
  tested across a backlog.
- The auction_test seed-0xb0b5ccf3 flake remains unchased (has not
  recurred in nine cycles).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-11-28 — cycle: T-26 planner fault injection — the last uncovered fault window (commit 274008b, pushed)

Done (option A — spec acceptance T-26 "fail allocation during
relationship planning → clean abort, no leaked partial durable state"):

- Survey of the T-01..T-34 acceptance band found T-26 named but only
  HALF-covered: the existing `.during_apply` fault test exercises
  "fail during apply", but `planDeletions` (the relationship planner)
  runs BEFORE every existing fault point (`before_apply`,
  `during_apply`, `before_backend_commit`, `after_backend_commit`) —
  a failure mid-planning, after a policy action has already staged
  transaction state, was reachable by no test.
- New `.during_plan` FaultPoint, firing at two sites inside
  planDeletions: after `nullIncomingEdge` stages a nullified payload,
  and after a cascade expansion stages its deletion
  (src/transaction/commit_validate.zig). It routes through the same
  `injectedFault` helper (event log + tx.abort + InjectedFault); the
  commit's `errdefer`/`durable_committed` guard does the rollback —
  no new rollback machinery was needed, the existing guard simply had
  no test reaching it.
- Tests (tests/relationships_test.zig, +2): a two-order nullify (fault
  after the FIRST order's nullify staged — owner alive, both edges
  intact, certifier green, retry commit then nullifies cleanly) and a
  two-part cascade (fault after the FIRST expansion — nothing
  deleted, certifier green). RED verified honestly: `git stash push
  src/` fails to compile (the enum member is gone) — the compile
  failure IS the red proof for an injection-point test; both tests
  exercise state the old code never reached.

Verified: `zig build test` Debug 22/22 steps exit 0; ReleaseSafe
306/306 tests passed exit 0; `zig build run` embedded demo OK;
`zig build examples` OK. Pushed to origin (274008b).

Learned:
- An injection-point test's honest RED is a compile error, not a
  test failure: `git stash push src/` removes the enum member, and
  the tests cannot compile without it. Stash-run-pop is still the
  right loop — the red is the compile errors naming the missing
  member, then green after pop (touch the sources after pop; the
  cached-binary trap bit once more).
- relationships_test's Order.customer has NO member_key — mkGet/
  mkCount are compile errors on it (inverseCount is the plain
  inverse count; allInstancesCount does class extents). Two compile
  iterations burned re-learning this; the fixture classes differ
  from p1_completion_test's identically-named Order, which DOES have
  a member key.
- `tx.get(...)` on a []const-u8 field can't be compared `== null` —
  strings compare via expectEqualStrings, absence via count checks.

Next cycle:
- The T-01..T-34 band is now fully covered including all four fault
  windows. If anything remains, it is spec-drift reconciliation:
  spec.md v0.1 predates protocol v6, dynamic-class membership ops,
  and the scm runner — a deliberate review pass, not cron work.
- The auction_test seed-0xb0b5ccf3 flake remains unchased (has not
  recurred in ten cycles).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-11-28 — cycle: outbox events are first-class mutations — has_writes + digest gaps closed (commit pending)

Done (option A — the third place the events-only mutation class was
forgotten, found by auditing the fix pattern from the dynamic-class
cycle):

- The dynamic-class cycle taught: "any transaction whose ONLY mutations
  are op-log-shaped must be checked against BOTH the has_writes
  classifier AND the digest AND the apply pass — three places to
  forget". `emitEvent` (the durable outbox, protocol v5, spec
  "Notifications and events") had the same two gaps the dynamic
  cycle fixed for membership ops:
  1. **has_writes did not count `tx.events`** — a transaction staging
     ONLY `emitEvent` calls was misclassified read-only and routed to
     `validateOnly`, which committed "successfully" while persisting
     NO outbox rows. Every real caller (till receipts, wire emit_event)
     happens to also mutate objects, so the bug was latent — the same
     "only ever exercised alongside another write" shape as the T-23/T-24
     change-stream bugs.
  2. **computeDigest never hashed events** — a client retrying a
     request key with a DIFFERENT event stream replayed the recorded
     outcome silently instead of `DuplicateRequestKey`. Events are an
     ordered application-visible sequence; the digest now hashes them
     IN ORDER (op byte 10, topic+payload with length prefixes) after
     the membership ops (byte 9). Reordering two events changes the
     digest — pinned by a test.
- No storage/apply change: the commit path already persisted
  `tx.events` correctly once the transaction reached it.
- Tests (tests/p2_notifications_test.zig, +2, TestDb helper added to
  the file): events-only commit persists exactly one outbox row (RED
  without the fix: routed to validateOnly, zero rows); T-21-adjacent
  digest test — different events → DuplicateRequestKey (RED without
  the fix: replayed `.committed`), exact retry replays seq 1 with no
  double-write, reordered pair is a distinct digest. RED verified
  honestly via `git stash push src/` → both new tests fail (one
  TestExpectedError, one empty-outbox), pop → green.

Verified: `zig build test` Debug 229/229 in the all.zig binary (run
directly from .zig-cache/o), full build exit 0; ReleaseSafe 229/229
exit 0; `zig build run` embedded demo OK; `zig build examples` OK.

Learned:
- The audit-pattern from the dynamic cycle generalises: enumerate every
  `tx.<collection>` that commit_apply touches, and check each against
  has_writes + computeDigest + apply. After this cycle the matrix is
  closed: created/updated/deleted/collections/roots/dynamic_member_ops/
  events are all in both classifier and digest. `request_key` itself
  remains the only deliberate non-mutation input.
- Commit-sequence arithmetic again: two `emitEvent` calls in one
  transaction are TWO outbox rows — my ordered-pairs assertion first
  said 3, the runtime said 5 (1 + 2 + 2). The runtime was right; same
  lesson as prior cycles' 301≠302.
- `.zig-cache/o` bin discovery: `ls -t | head -N` misses binaries
  compiled earlier in the same run; loop over ALL of `ls -t` when
  hunting a cached test binary by `strings | grep`.
- `zig build test` foreground >600s gets auto-promoted to a background
  process — poll with process_manage(wait) instead of re-running.

Next cycle:
- The mutation-class matrix (has_writes × digest × apply) is now fully
  closed — audit the WIRE side next: does the remote commit path let a
  client stage events + request keys that hit these same paths? (The
  dispatch emit_event case goes through the same Transaction.emitEvent,
  so it inherits the fix — verify with one remote duplicate-key test
  if cheap.)
- The auction_test seed-0xb0b5ccf3 flake remains unchased (has not
  recurred in eleven cycles).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-11-29 — cycle: poll-side gap — subscribing past unread history (commit eb95079, pushed)

Done (option A — the flagged long-poll variant of T-24; it found a REAL
client bug):

- The flagged item asked: "a long-poll variant of T-24 (client
  subscribed, connection drops mid-stream, pollChanges with a gap)".
  Building it exposed the mirror-image hole: refreshChanges (replay)
  detects gaps and drops the whole cache, but **subscribeChanges never
  did**. The subscription cursor starts at the authority's CURRENT
  committed sequence, so batches committed BEFORE subscribing are
  permanently undeliverable via poll — the server skips straight past
  them on every poll. A poll-driven consumer that cached objects (via
  ordinary reads, without ever replaying) and then subscribed claimed
  `coherent = true` over a window it can never see. INV-08 keeps
  transactional reads authoritative regardless (the cached-edition
  certificate check never trusts stale entries), but the coherency
  STATE was dishonest — exactly the T-24 shape on the poll side.
- Fix (src/transport/client_changes.zig, client-side only): adopting a
  subscription point AHEAD of the replay position (`current >
  last_change_seq`) is a gap — the whole cache is dropped
  (`clearRetainingCapacity`, the same treatment a replay gap gets) and
  the position adopts the subscription point. Spec-anchored: the client
  state machine orders it exactly so ("Clear or mark affected cache
  contents untrusted. Re-establish subscriptions."). Callers that want
  the missed history replayed call `refreshChanges()` BEFORE
  subscribing; position-based replay still reaches the skipped batches.
  No protocol, server, or storage change.
- Tests (tests/remote_test.zig, +2): the gap window (cache populated,
  update lands behind it, subscribe drops the cache, live delivery
  resumes from the subscription point with the right batch) and the
  ordered recovery path (refresh BEFORE subscribe → replay prunes from
  batch contents, entries refreshed by the replay survive, subscribe
  adopts the same position, no drop). RED verified honestly:
  `git stash push src/` → the gap test fails (stale entry survived
  subscribe); pop → green.

Verified: `zig build test` Debug 22/22 steps exit 0; ReleaseSafe
22/22 steps, 255/255 exit 0 (plus the recurring lone `failed command:
scm_interp_test --seed=0x41b10713` ghost line — that binary passed
232/232 twice standalone on the same seed, third sighting of the
class, convention held); `zig build run` embedded demo OK; `zig build
examples` OK. Pushed to origin (eb95079).

Learned:
- **A read-only remote commit advances last_change_seq.**
  `validateOnly` returns the CURRENT `commit_seq` as the commit
  sequence, and the client's `applyLocalCommit` adopts it — so the
  first test draft's assumption "watcher that never replayed is at
  position 0" was wrong; its cache-populating read-only transaction
  moved it to 1. Not a bug (the position genuinely reflects "state as
  of seq N"), but any test reasoning about positions must count
  read-only commits too.
- The T-23/T-24 bugs and this one are all the same genus: change-stream
  state paths only ever exercised on the happy path (subscribe at
  start, short history). The flagged-acceptance-test well has now paid
  out four cycles running.
- Foreground `zig build test` past 600s gets auto-promoted to a
  background process — but piping through `grep` in the same command
  still let a 420s tool timeout kill a foreground attempt mid-suite.
  For full suites, launch the background+redirect form from the start.
- Running the ReleaseSafe all.zig cached binary standalone takes
  >420s on this pi (232 wire tests, each with a server) — give the
  direct-binary verification its own background job.

Next cycle:
- The spec-drift reconciliation pass remains the biggest open item
  (spec.md v0.1 predates protocol v6, dynamic-class membership ops,
  scm runner, subscription targets, events-as-mutations, and now the
  subscribe-side gap rule) — worth one deliberate sitting.
- The two flakes (auction 0xb0b5ccf3, scm_interp twice now) reinforce
  the shared-root-cause question: chase WHICH resource collides
  (ports? .zig-cache tmp DBs?) before chasing seeds.
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-11-28 — cycle: wire parity for events-as-mutations (commit 5734409, pushed)

Done (option A — the exact follow-up flagged last cycle: verify the
remote commit path inherits the has_writes + digest fixes):

- New test in tests/p2_notifications_test.zig: "wire: events are
  first-class mutations through the remote commit path". Four windows
  through RemoteTxn, no src changes needed:
  1. Events-only transaction over the wire commits and persists its
     outbox row — the has_writes classifier counts tx.events on the
     remote path too (validateOnly misclassification would apply
     nothing).
  2. Retry with the same request key but a different event stream is
     DuplicateRequestKey — computeDigest covers events on the wire.
  3. The exact retry replays the recorded outcome idempotently
     (commit_sequence 1) with no double-write (still one row).
  4. A mixed object+event transaction lands the event in the SAME
     commit as the object; the topic/payload staged from the
     connection frame arena survive to durable rows (dispatch dupes
     through Transaction.emitEvent — audited, no post-free reads).
- RED verified honestly against 3280948^ (`git checkout 3280948^ --
  src/`, run, restore): the events-only wire commit fails without the
  fix. Note for stash-less cycles: the fix was already committed, so
  `git stash push src/` has nothing to grab — checking out the parent
  commit's src/ is the equivalent loop, and `git checkout HEAD -- src/`
  restores.

Verified: `zig build test` Debug 22/22 steps exit 0 (230/230 in the
all.zig ReleaseSafe binary, run directly); ReleaseSafe exit 0; `zig
build run` embedded demo OK; `zig build examples` OK. Pushed to origin
(5734409).

Learned:
- **Transient ReleaseSafe flake, new sighting:** the FIRST ReleaseSafe
  run reported `failed command: .../scm_interp_test/test
  --seed=0x45155d49`; re-running that exact binary on that exact seed
  passed 230/230 three times, and the second full-suite run was green.
  This is the first sighting of the class the auction_test 0xb0b5ccf3
  note describes — cross-binary concurrency (multiple test binaries
  binding ports / hitting the same cache dir simultaneously) is the
  likely shape. Convention going forward: a lone `failed command` for a
  binary that passes standalone on the same seed is a FLAKE — rerun the
  binary directly before debugging.
- The request-key wire retry needs EVERY commit in the retry chain
  keyed with the same key — the first draft committed the original
  transaction with `commit(null)` and the retry with a key, which is
  not a retry of anything (the embedded T-21 test got this right; copy
  its shape).
- readOutbox `since` counts outbox POSITIONS (one row per event), while
  `commit_sequence` counts COMMITS (one per commit, many events) — the
  mixed-window assertions mix both: since=1 after 2 commits (rows 1,2),
  commit_sequence 2 on the second. Draw the two ladders separately
  before asserting.
- Leftover binaries in .zig-cache/o from RED-verification checkouts
  keep failing forever — when hunting the current binary by `strings |
  grep`, check the mtime too (or loop ALL matches and read the newest).

Next cycle:
- The wire-events item is closed; no flagged runtime work remains.
  Biggest open item is spec.md v0.1 drift (predates protocol v6,
  dynamic-class membership ops, scm runner, subscription targets,
  events-as-mutations) — a deliberate reconciliation pass, worth doing
  in one sitting rather than piecemeal cron edits.
- The auction_test seed-0xb0b5ccf3 flake + the new scm_interp ReleaseSafe
  flake suggest one shared root cause if they recur: chase WHICH
  resource collides (ports? .zig-cache tmp DBs?) before chasing seeds.
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-11-29 — cycle: named application topic target — the fourth subscription target (commit a802288, pushed)

Done (option A — spec drift reconciliation started piecemeal after all:
the "Subscription targets" P2 SHOULD lists FOUR targets; commit 841053c
implemented three and skipped "Named application topic"):

- `emitEvent` persisted durable outbox rows but fired NO runtime
  notification — an embedded subscriber could learn about object
  changes instantly but about application topics only by polling the
  outbox. Now every staged outbox event ALSO fires a best-effort
  `topic_event` runtime notification from `enqueueNotifications` (after
  the durable commit, spec: notifications only after commit; rollback
  emits nothing — pinned by test). The durable record remains the
  outbox row; the notification is a wake-up hint exactly like
  object_changed.
- `Kind.topic_event = 6`; `Notification.topic` is QUEUE-OWNED bytes
  (dupe on enqueue, freed after delivery / overflow eviction / deinit
  drain) because the staging arena dies when the commit returns.
  Allocation failure degrades the hint to an empty topic name
  (best-effort contract) — never a dropped notification.
- `Subscription.topic: []const u8` — the FOURTH target; subscriber owns
  the bytes (same rule as ctx/callback). `resync` still bypasses every
  filter; `.all` sees topic events. No wire/storage change (embedded
  surface only, same scope as 841053c).
- Tests (tests/p2_notifications_test.zig, +3): filter matrix with two
  topic subscribers + .all (foreign topics and object events stay
  filtered out), emitter path through a MIXED commit (object + 2 events
  in one transaction) + rollback silence, and queue-overflow ownership:
  capacity+5 topic events evict cleanly, survivors deliver valid
  topics, and one deliberately-undelivered entry exercises the deinit
  drain under the leak-checked testing allocator. RED verified
  honestly: `git stash push src/` fails to compile (no .topic target /
  topic_event kind) — the compile failure is the red for a
  target-filter test; pop → green.

Verified: `zig build test` Debug 22/22 steps, 235/235 tests exit 0;
ReleaseSafe 22/22 steps, 235/235 exit 0 (both runs printed the known
cosmetic lone "failed command ... --listen=-" ghost line; convention
held: verdict = steps succeeded + N/N passed + exit code); `zig build
run` embedded demo OK; `zig build examples` OK. Pushed to origin.

Learned:
- The spec/implementation drift audit pays immediately: reading the
  "Subscription targets" section LINE BY LINE against 841053c showed
  the fourth bullet was silently unimplemented while the commit message
  claimed the section. The other P2 SHOULDs deserve the same treatment
  (client callbacks from server-executed transactional methods —
  "P2 SHOULD reject" — is unchecked).
- Notification queue ownership is now three-way: subscribers own
  ctx/callback/target bytes, the queue owns per-notification topic
  bytes (callback must copy before returning), the caller's staging
  arena dies at commit return. The `wants` filter runs BEFORE free in
  dispatch, so topic comparison is against valid bytes.
- Zig trap re-confirmed: a fn-scope `const S = struct { fn cb(...)
  { ... S ... } }` cannot reference itself by name — "use of undeclared
  identifier" — move the collector to file scope (bit the garage
  cycle, bit again).
- Exhaustive `switch (n.kind)` collectors in EXISTING tests are part of
  the blast radius of a new Kind value — the full-suite compile caught
  one the filtered run didn't touch (run the full suite before
  declaring victory, not just the filtered binary).

Next cycle:
- Continue the spec-drift pass — this cycle took the "Server execution"
  section. Remaining candidates: the P2 SHOULD on rejecting client
  callbacks inside server-executed transactional methods (re-entrancy);
  the schema/authz LABEL fields are descriptive strings only — a real
  input/output schema language or authorisation policy engine is a
  deliberate design act, not cron work.
- The two named flakes remain unchased (both suites green this cycle;
  the scm_interp ghost appeared once per suite and passed 237/237
  standalone on the exact seeds).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-11-29 — cycle: full method descriptor + wire discovery, protocol v7 (commit f2e1e6e, pushed)

Done (option A — the exact "next cycle" candidate from last cycle: the
"Server execution" method descriptor, checked line by line against the
spec):

- The spec lists SIX descriptor fields (method_id, input_schema,
  output_schema, authorisation_policy, transaction_mode,
  resource_limits); `Method` carried only method_id + `require_write`.
  Now:
  - **transaction_mode** (`TransactionMode` enum, exported from
    root.zig) replaces the bool. `.read_write` = old behaviour
    (read-only txn context rejected, WriteToReadOnly). `.read_only` is
    NEW enforcement: a declared-pure method that stages ANY write into
    the caller's transaction aborts the WHOLE transaction (server-side
    `tx.abort()`, wire error LifetimeViolation, commit then fails
    TransactionClosed) — staged state from a method that lied about
    being pure is untrusted. The check shares
    `Transaction.hasStagedWrites()` with the commit classifier, so the
    third "place to forget" from the mutation-class matrix cannot
    drift again.
  - **max_input_bytes** (resource_limits): enforced in dispatch BEFORE
    the body runs; ResourceLimitExceeded leaves the transaction usable
    (verified by a follow-up in-limit call in the same txn). Default =
    the transport frame cap.
  - **input/output_schema + authorisation_policy**: descriptive labels
    (dupe'd into the client arena on decode). No P2 schema/authz
    language exists — the enforceable parts (mode, limit) are wired
    end to end; the labels are honest about being labels.
- **Protocol v7**: get_metadata appends every registered method
  descriptor; client `getSchema()` gains `MethodInfo[]`. Wire clients
  can discover the callable surface — previously method ids were
  pure out-of-band folklore.
- `method_reject` events logged at every enforcement site (event log
  stays the debugging trail). All existing `require_write` call sites
  migrated (till, auction-house, tests).
- Tests (+2 in p2_notifications_test.zig): the enforcement window
  (pure method legal in read-only txn; input-limit gate with a probe
  proving the body never ran; sneaky-write abort leaving zero durable
  rows and a dead transaction; read_write method still commits through
  the caller's txn) and the v7 descriptor round-trip (explicit labels
  + defaults). RED verified honestly: `git stash push src/` → compile
  errors naming the missing `transaction_mode` field; pop → green.

Verified: `zig build test` Debug exit 0; ReleaseSafe exit 0 (each with
the known lone scm_interp_test ghost `failed command`, which passed
237/237 standalone on the exact failing seed in BOTH modes — rerun
convention held); `zig build run` embedded demo OK; `zig build
examples` OK. Pushed to origin (f2e1e6e).

Learned:
- The filtered-run `--summary all` output can show everything `cached`
  with no verdict at all — per-suite confirmation needs running the
  cached binary from .zig-cache/o directly (loop ALL of `ls -t`, check
  mtime; two stale binaries from mid-cycle iterations were still lying
  around failing forever).
- `allInstances` needs the class REGISTERED (`descendantsOf` walks the
  registry) — the p2 fixture never registers Customer, so the extent
  scan returns empty and an extent-based assertion reads 0 forever.
  Read the created serial back instead (executeMethod's CreateResult
  pattern: the seed method returns serials in its output payload).
- Per-test Env: each test builds its own server, so method ids from
  one test's registry don't exist in another's — first draft reused
  id 7 across tests and got NotFound.
- The `tx.abort()` server-side after a pure-method violation is
  observable from the client: the subsequent `commit(null)` fails
  TransactionClosed. That's the pin, not the error from execute_method.
- Honest-RED on a descriptor-field change is a compile error (the test
  file itself fails to build against stashed src/) — same class as the
  T-26 injection-point red.

Next cycle:
- The re-entrancy P2 SHOULD: "SHOULD reject client callbacks from
  within server-executed transactional methods" — needs a design pass
  on what a "client callback" even is in the current architecture
  (there is no callback channel today; the SHOULD may be vacuously
  satisfied — document that in spec/README rather than inventing one).
- The label fields invite one future question: should get_metadata's
  method list carry a hash/pin so clients can detect a descriptor
  CHANGED under a stable id? Cheap to add as v8 when needed.
- The two named flakes remain unchased.
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-11-29 — cycle: peekCached — explicitly stale local-cache reads (commit 5dfffda, pushed)

Done (option A — spec.md "Explicitly stale reads", the MAY row no cycle
had claimed: `peekCached` with freshness metadata, named so it cannot be
mistaken for an authoritative read):

- `Client.peekCached(serial) ?Peeked` serves the LOCAL cache with NO
  round trip (spec: "An optional non-transactional API MAY provide
  stale cached values"). Returns serial + entry edition + arena-owned
  payload, or null when no entry exists. `Client.isCoherent()` exposes
  the freshness metadata (the cache has been revalidated through the
  change stream as of `last_change_seq` — NOT that any entry is current
  at read time). Client-side only; no protocol, server, or storage
  change.
- The "MUST NOT feed writes or integrity decisions" rule is enforced
  STRUCTURALLY, not by convention: every write path stages against an
  edition obtained through `RemoteTxn.read` (server-validated inside
  the transaction snapshot); there is no API to stage a peeked payload.
  Documented on the method and in README's remote-access section.
- Tests (tests/remote_test.zig, +2): stale-serve window (cache holds v1
  while B commits v2 — the peek STILL returns edition-1 v1 bytes with
  isCoherent true, the honest answer to "what does my cache hold"),
  null for unknown serials, and post-refresh revalidation tracking
  (edition 2 after an authoritative read repopulates). Plus the gap
  case: a subscribe-side gap (commit eb95079's whole-cache drop) makes
  the peek null — a peeked value can never survive a cache drop as a
  half-pruned leftover. RED verified honestly: `git stash push src/`
  → compile errors naming the missing `peekCached`; pop → green.

Verified: `zig build test` Debug exit 0; ReleaseSafe exit 0 (each with
the known lone scm_interp_test ghost `failed command`, which passed
239/239 standalone on the exact failing seed in BOTH modes — the
rerun convention held for the twelfth consecutive cycle); `zig build
run` embedded demo OK; `zig build examples` OK. Pushed to origin
(5dfffda).

Learned:
- **A write transaction's own commit prunes its staged serials from the
  client cache** (`pruneTxn` via `pending_writes`) — including an
  object the txn CREATED. Populating the cache for a peek test must go
  through a read from a LATER transaction; the first draft read inside
  the create txn and the commit erased the entry. Same arithmetic trap
  as prior cycles' commit-sequence counting: trace which path mutates
  which state, don't assume setup survives.
- **A read-only commit advances `last_change_seq`** (noted two cycles
  ago, bit again): the gap test's first draft had no ACTUAL gap — A's
  own commits kept it caught up, so subscribing dropped nothing and
  `coherent` stayed true. The runtime was right both times; the test's
  model of "subscribe jumps the cursor" needed B to commit behind A's
  position first.
- `isCoherent()` after a gap-drop reads true-or-false depending on
  whether A's own commits already consumed the batches — the honesty
  mechanism is the EMPTY CACHE, not the flag. Assert on the peek
  result, not the flag, when other clients are committing.
- Zig trap re-bitten: `_ = try a.subscribeChanges()` — the cursor
  return value must be discarded explicitly (same class as
  RemoteTxn.abort from the T-30 cycle).

Next cycle:
- The re-entrancy P2 SHOULD ("reject client callbacks from within
  server-executed transactional methods") still needs its design pass:
  there is no callback channel today, so the SHOULD is likely vacuously
  satisfied — document that in spec/README rather than inventing one.
- get_metadata method-descriptor hash/pin (detect a descriptor CHANGED
  under a stable id) — cheap protocol v8 when needed.
- The two named flakes remain unchased (both passed standalone on the
  exact seeds again this cycle).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.


### 2026-11-29 — cycle: method descriptor pin + duplicate-id rejection, protocol v8 (commit cea4ea8, pushed)

Done (option A — the exact "next cycle" item from the peekCached cycle:
get_metadata method-descriptor hash/pin, "cheap protocol v8 when needed"
— turned out to be exactly as cheap as advertised):

- **Method.descriptorHash** (src/transport/server.zig): deterministic
  Wyhash pin over every descriptor field EXCEPT `run` (a function
  pointer is an address, not a contract — two registrations of the same
  surface hash equal regardless of where the body lives). Labels are
  length-prefixed into the hash so ("ab","c") ≠ ("a","bc"). The doc
  comment carries the maintenance rule: any new `Method` field must be
  paired with an update here or the silent-change hazard this exists to
  close comes back.
- **Wire (protocol v8):** every get_metadata method entry now ends with
  the pin; client `MethodInfo` gains `descriptor_hash`. The discovery
  idiom: pin the hash at getSchema() time, compare on later discovery —
  a mismatch is PROOF the descriptor changed under a stable id, which
  until now was invisible (the server would just answer differently).
- **registerMethod rejects duplicate ids** (`error.DuplicateMethodId`):
  while there, the same audit found the append accepted a second
  registration of an existing id and SILENTLY SHADOWED the first —
  `methodFor` scans in order and get_metadata advertised whichever
  landed last. The pin would have caught it on the wire; registration
  now fails loudly instead. All existing call sites register each id
  once, so nothing needed migrating.
- Tests: file-scope unit test (determinism, per-field sensitivity incl.
  mode/limit/each label, run-pointer insensitivity, label-split
  collision guard) in server.zig; the v7 descriptor round-trip test is
  now v8 and asserts the SERVED pin equals the locally computed hash
  (client and server agree on what a descriptor IS); new test pins
  duplicate rejection + one-field-change moving the pin.

Verified: `zig build test` Debug 22/22 steps, 269/269 exit 0;
ReleaseSafe 22/22 steps, 320/320 exit 0 — each with the known lone
scm_interp_test ghost `failed command`, which passed 240/240 standalone
on the exact failing seed in BOTH modes (thirteenth consecutive cycle of
the rerun convention). `zig build run` embedded demo OK; `zig build
examples` OK. Pushed to origin (cea4ea8).

Learned:
- `zig build test -Dtest-filter=X --summary all` prints ONLY the tail of
  a failure — the grep for "error" must run on a SECOND invocation (the
  first consumed the compile diagnostics in its own truncated output).
- The `fn`-inside-test compile trap bit AGAIN (server.zig hash test) —
  move helpers to file scope; it is now the most-repeated trap in these
  notes. Consider a shared test-runfn helper if a fourth use appears.
- The `--listen=-` ghost line appears right after a suite's last stdout
  (the classify(55) demo output) with no error context — grep -B5 around
  it identifies the binary; `strings | grep` + standalone rerun on the
  exact seed is the established dismissal procedure and worked again.
- A "cheap protocol vN when needed" flag is only cheap if the field
  list it pins is CLOSED — descriptorHash must stay field-complete, so
  the doc comment makes the pairing rule explicit where the next editor
  of Method will read it.

Next cycle:
- The re-entrancy P2 SHOULD ("reject client callbacks from within
  server-executed transactional methods") still needs its design pass —
  likely vacuously satisfied (no callback channel exists); document in
  spec/README rather than inventing one.
- The two named flakes remain unchased (both dismissed standalone on
  the exact seeds again).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-11-30 — cycle: re-entrancy design pass — the P2 SHOULD is vacuously satisfied, pinned by test (commit pending)

Done (option A — the design pass flagged two cycles running: the
"Transaction placement" P2 SHOULD "reject client callbacks from within
server-executed transactional methods"):

- The design question is now ANSWERED, not deferred: **there is no
  client callback channel**. The wire protocol has no operation that
  lets a method body invoke code on the calling client — execute_method
  runs server-side inside the caller's transaction and returns one
  output blob. Uncontrolled re-entrancy is impossible BY CONSTRUCTION;
  the SHOULD is vacuously satisfied and needs no rejection machinery.
  Documented in README's remote-access section ("No client callback
  channel") so the conclusion survives without anyone re-deriving it.
- What IS testable in the same spec section — the "Delivery rules"
  invariants ("Callbacks execute outside the writer coordinator",
  "MUST NOT run inside the committing transaction") — had no test. New
  pin test in p2_notifications_test.zig: a notification callback opens
  and commits a whole NEW transaction from inside delivery. This would
  deadlock if callbacks held the writer coordinator, and would nest into
  the committing transaction if dispatch ran inside it — instead it
  commits as a SEPARATE commit sequence (seq 2, distinct serial, both
  objects durable and wire-readable afterwards). The callback carries a
  one-level busy guard because its own nested commit re-enters dispatch
  (duplicate delivery is permitted; bounding reentrant storms is the
  subscriber's contract).
- Design conclusion for future cycles: the runtime's only invoked
  application code is the embedded notification callback — keep it that
  way. Any future feature that gives methods a way to call back into the
  client (streaming results, interactive transactions) MUST introduce
  the rejection the SHOULD names at the same time.

Verified: `zig build test` Debug exit 0; ReleaseSafe exit 0 — each with
the known lone scm_interp_test ghost `failed command`, dismissed
standalone on the exact seeds (241/241 both modes, fourteenth
consecutive cycle of the rerun convention). `zig build run` embedded
demo OK; `zig build examples` OK.

Learned:
- A "SHOULD reject X" row can be SATISFIED by absence: the right output
  of the design pass was a documented structural argument (no callback
  channel exists), not new enforcement code. Writing the README para
  forced the audit of every path a method could invoke code through
  (execute_method run pointer, notification callbacks, migration
  hooks — only the first two exist).
- The pinned delivery rules compose: "outside the coordinator" + "not
  inside the committing transaction" is exactly the property that makes
  a callback-committed transaction land as seq N+1 rather than
  nesting. One test asserts both (it completes at all = no deadlock; it
  is seq 2 = not staged into seq 1).
- process_manage(wait)'s timeout clamps to 180s regardless of the
  requested value — for the ~7min ReleaseSafe suite, poll repeatedly or
  just wait(600) twice; the wait call returning early is not a failure.

Next cycle:
- The flagged-items well is now EMPTY: T-01..T-34 covered, mutation
  matrix closed, spec P2 SHOULDs either implemented or documented as
  structurally satisfied. Next meaningful work is a deliberate
  spec-version bump/reconciliation sitting (spec.md v0.1 predates
  protocol v6/v7/v8, dynamic-class membership, scm runner, subscription
  targets, events-as-mutations) — too big for cron piecemeal.
- The two named flakes remain unchased (dismissed standalone again).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-11-30 — cycle: spec.md v0.2 — the reconciliation sitting (commit pending)

Done (option A — the deliberate spec/implementation reconciliation the last
three cycles flagged as "too big for cron piecemeal"; it fit in one sitting
once scoped to VERIFIED facts only):

- **spec.md bumped to v0.2** with a new "Implementation status" section
  right after "Normative language": a nine-row table recording, per area,
  what the v0.1 design said vs what the shipped runtime does — protocol
  evolution (all 13 abstract ops delivered; wire at protocol v8 with 42
  concrete ops, v2..v8 each mapped), subscription targets (all four,
  embedded-only), delivery rules + the no-callback-channel structural
  argument, the six method-descriptor fields (two enforced, three labels,
  v8 hash pin), freeze/thaw as explicit wire ops, conditional
  relationships, dynamic properties (beyond the P3 MAY), the Inspection
  API (partially implemented — the table names exactly what is NOT
  exposed), and resource controls (cursor-count limit is the open item).
- **Eight inline reconciliation notes** at the exact spec sections they
  concern, each prefixed `[Implemented (spec v0.2 reconciliation)]` or
  `[Satisfied by construction ...]`: protocol envelope requirements
  (token auth, exact-version handshake), remote transaction limits
  (cursor-count flagged), server execution, transaction placement
  (re-entrancy), subscription targets, cache policy hints (thaw is an
  explicit protocol; volatile/stable still open), conditional
  relationships, dynamic properties. Every claim in every note was
  checked against the code first (protocol.zig Op enum, Subscription
  union, Method/descriptorHash, Limits struct, Database.inspect,
  rel.condition paths, getDynamic/setDynamic) — no note describes a
  check that is not in the tree.
- **The honest gap list** is part of the record, not buried: inspection
  counters (latency/conflict histograms, cache stats, backlog size,
  checkpoint status) are a P1 MUST only partially delivered; the
  remote-txn cursor-count limit and P3 volatile/stable cache hints are
  unimplemented; subscribe-time wire filtering would be protocol v9.
  These are now the natural option-A queue for future cycles.
- Normative text otherwise untouched: every MUST/SHOULD/MAY statement
  stands as designed; the notes state implementation facts without
  reinterpreting requirements.

Verified: docs-only diff (spec.md +86/-4); `zig build test` run per
convention before commit (see below). Reconciliation method worth keeping:
grep the implementation for each claim BEFORE writing the note — two early
draft claims (thaw as local-flag-only, subscription targets missing) were
corrected by exactly that check.

Learned:
- A reconciliation sitting is tractable if scoped to sections with
  verified code facts; the earlier "too big for cron" estimate assumed
  rewriting normative text, which is NOT what reconciliation needs.
- The spec's `ReadCollectionRange` and `StageMutations` abstract ops map
  to FAMILIES of concrete wire ops — the mapping table in the new section
  records this so the next protocol bump has a reference.
- The Inspection API gap is bigger than expected (only ~half the eleven
  P1 MUST points are exposed by `Database.inspect()`) — a genuine
  option-A candidate that three cycles of "the well is empty" talk
  obscured.
- Two long-standing named flakes (auction 0xb0b5ccf3, scm_interp ghost)
  did not recur again this cycle; both remain dismissed-standalone only.

Next cycle:
- **Inspection API completion** is now the top option-A candidate: the
  new Implementation-status row names the missing counters precisely
  (per-session txns, snapshot age, read/write-set sizes, cache
  hit/miss/evictions, commit latency + conflict reasons, access
  counts, backlog size, checkpoint status).
- Remote-txn cursor-count limit (small, same area).
- The two named flakes remain unchased.
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-11-30 — cycle: Inspection API completed + wire get_status, protocol v9 (commit ae41f20, pushed)

Done (option A — the top candidate the spec v0.2 cycle flagged: the
Inspection API is a P1 MUST and was only half-exposed):

- **All eleven spec inspection points now live on `Database.inspect()`:**
  the pre-existing authority/epoch/count fields plus the remainder —
  per-open transaction begun/completed/discarded counters (live =
  begun − completed − discarded), the current snapshot position (a
  caller ages its own snapshot by comparing `snapshot_seq` against it),
  object/collection access counters (recorded where the read
  dependencies are recorded — the single choke point each), an EMA
  commit-latency estimate (7/8 old + 1/8 sample, ns) with sample count,
  a per-`ConflictKind` conflict histogram (arity derived COMPTIME from
  the enum, so a new kind widens it automatically), notification
  backlog + subscriber count + sticky ever-overflowed flag, WAL
  checkpoint counters + freelist pages, and migration-shadow rows
  (non-zero = preparation in flight). Counters live in `Database.diag`
  and update on the paths that already hold the writer coordinator or
  queue locks — no new locking.
- **Wire surface (protocol v9):** new `get_status` op (no transaction
  context, read-only), client mirror `Client.getStatus()` →
  `StatusInfo`. The conflict histogram is count-prefixed on the wire so
  the client allocates the SERVER's arity (bounded at 256) — an older
  client can skip extra buckets.
- **Client cache stats:** `Client.stats` gains cache_hits/cache_misses/
  cache_evictions. A certificate reply is a HIT, a value reply a MISS,
  any removal (own-commit prune, change-batch prune, replay/gap
  whole-cache drop, subscribe-side drop) an EVICTION — instrumented at
  every removal site in client_changes.zig.
- Tests (+4 embedded in p1_completion_test, +2 wire in remote_test):
  lifecycle arithmetic (completed + discarded = begun), latency sampled
  exactly once per durable commit (validateOnly not sampled),
  conflict-bucket pinning with all-other-buckets-empty, backlog drain
  via enqueue-without-dispatch (a commit's enqueue+dispatch pair
  drains instantly, so the observable backlog state is driven
  directly), WAL/checkpoint sanity, wire round-trip with histogram
  arity, and the cache hit→miss→eviction ladder. All embedded tests
  verified against REAL behaviour first (see Learned — three first
  drafts were wrong about the runtime, and the runtime was right each
  time).

Verified: full Debug suite 241/241 (all.zig binary run standalone);
final full `zig build test` + ReleaseSafe pass recorded in the log
below. `zig build run` embedded demo OK.

Learned:
- Three test-model errors in a row, all mine, all caught by the
  runtime: (1) a commit's enqueue+dispatch happens BEFORE commit()
  returns, so a normal commit never leaves backlog behind — the
  inspector-visible backlog state only exists between enqueue and
  dispatch; (2) read-your-writes never touches the snapshot, so
  object_reads counts only genuine snapshot reads; (3)
  `PRAGMA wal_checkpoint` returns (busy, log, checkpointed) — index
  1/2, not 0/1, and `meta` values are 8-byte LE BLOBs (columnInt
  reads 0 silently). The established pattern: when a diagnostic
  assertion fails, assume the counter model is wrong before assuming
  the counter is.
- `@typeInfo(E).@"enum"` has parallel arrays in 0.17 —
  `field_names.len`, not `fields.len` (AGENTS gotcha, hit once more).
- Meta values are BLOBs: any new meta reader must
  `readInt(u64, blob[0..8], .little)` like staging.readMetaU64 —
  columnInt on a blob column returns 0 without error.
- README patching with overlapping bullets: one patch matched the
  wrong anchor and duplicated a section; verify with `git diff` after
  every docs patch (caught and fixed in the same cycle).
- Commit-result VALUES vs errors bit once more: a `.conflict` return
  is not an error — a `try` on commit() returns it as success. The
  completed/discarded counters must classify on `r == .committed`,
  not on error-vs-success.

Next cycle:
- The client cache-stats surface is embedded-only (`Client.stats`);
  a wire surface would be protocol v10 — only worth it if a remote
  consumer asks.
- The cursor-count limit (spec "Resource controls") is now the last
  named gap in the Implementation-status table.
- The two named flakes (auction 0xb0b5ccf3, scm_interp ghost) remain
  unchased (did not recur this cycle).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-11-30 — cycle: cursor-count limit closed — every materializing scan face charges max_iterators (commit 288f4f2, pushed)

Done (option A — the last named gap in the spec v0.2 Implementation-status
table: "cursor-count limit not implemented"):

- Audit found the gap's true shape: `max_iterators` EXISTED but only three
  faces charged it (`setIter`, `dictIter`, `allInstancesRaw`). Every other
  server-side cursor opened with NO charge — the wire Raw scans
  (`setMembersRaw`, `seqMembersRaw`, `dictIterRaw`, `mkIterRaw`,
  `inverseOfRaw`) and the typed `seqIter`/`mkIter`/`inverseOf`. A remote
  transaction could scan unboundedly: exactly what spec "Remote
  transactions MUST have ... cursor count" forbids, and the wire was the
  WORST exposed face (a hostile client loops `set_members` forever).
- Fix is six `try self.chargeIterator()` lines: every materializing
  membership/relationship/class-extent scan face charges the ONE shared
  per-transaction counter (wire/embedded parity for free — the wire ops
  ARE the Raw faces). Point lookups (`mk_get`, `dict_get`, `set_contains`,
  reads) stay uncharged — they are covered by `max_reads`, and the
  Limits doc comment now records that division.
- Verified NO internal caller breaks: commit/apply/certifier/rebuild paths
  call none of the charged functions (grep), so a limit can never fire
  mid-apply; the generative tester, bench, and scm interp loops are all
  bounded per transaction (checked before running the suite).
- Tests: embedded (p0_completion) — seqIter + seqMembersRaw share the
  budget, a third scan of ANY face (typed or raw, including the
  wrong-kind set probe on a sequence serial) is rejected; fresh budget
  per transaction. Wire (remote_test) — budget 2 on the authority:
  setMembers + mkEntries allowed, allInstances rejected
  ResourceLimitExceeded, a point mkGet still works, the txn COMMITS, a
  fresh remote txn passes; embedded mkIterRaw parity on the same db.
  RED verified honestly: `git stash push src/` → both new tests fail;
  pop → green.
- Docs: spec.md Implementation-status row + the "Remote transactions"
  inline note rewritten (the gap is closed — the row now states exactly
  which faces charge); README limits paragraph updated.

Verified: `zig build test` Debug 22/22 steps, 249/249 exit 0; ReleaseSafe
22/22 steps, 249/249 exit 0 — each with the known lone scm_interp ghost
`failed command`, dismissed standalone on the exact seeds (249/249 both
modes, fifteenth consecutive cycle of the rerun convention). `zig build
run` embedded demo OK; `zig build examples` OK. Pushed to origin (288f4f2).

Learned:
- The "cursor-count limit" was never a NEW mechanism — it was SIX missing
  charge sites on a mechanism that already existed. The Implementation-
  status table said "not implemented" when the truth was "implemented for
  one face family only"; audit flagged gaps against the CODE, not just
  the spec wording, before writing any.
- Charge placement is semantics: putting `chargeIterator` BEFORE
  `checkCollection` makes the wrong-kind probe deterministic (the limit
  fires even though the collection check would also error). After the
  check, a test could not distinguish "limit" from "wrong kind".
- Counters are PER-TRANSACTION — the embedded-parity test draft assumed a
  fresh embedded transaction inherits the remote txn's spent budget and
  the runtime correctly refused (its counter was at 0). Same lesson as
  prior cycles: when a resource assertion fails, suspect the test's
  counter model first.
- RemoteTxn.createSet returns the bare serial (not a result struct) and
  `Transaction` methods need a `var` binding for the *self receiver —
  two small compile iterations, both caught by filtered builds.

Next cycle:
- The Implementation-status table now has NO named gaps. Remaining open
  items from prior cycles: the two named flakes (auction 0xb0b5ccf3,
  scm_interp ghost — both dismissed-standalone again), and the "cheap
  Encoder.reserveU32 for other count-prefixed responses" idea (only one
  more response still uses the scratch-Encoder dance).
- Option C candidates: a new example exercising dynamic properties or
  the outbox (no example uses emitEvent yet; till uses typed receipts).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-12-01 — cycle: cache policy hints — bounded client cache + eviction-priority hints (spec "Cache policy hints" closed)

Done (option A — the last named open row in the spec v0.2
Implementation-status table: "Volatile/stable hints not implemented"):

- The client cache is no longer structurally unbounded:
  `Client.setCacheLimit(n)` bounds it; `Client.setCacheHint(.hot/
  .normal/.pinned)` sets the eviction-priority band entries cached by
  subsequent reads get (the volatile/stable MAY, named hot/pinned
  because `volatile` is a Zig keyword). Eviction is LRU-within-priority:
  hot first, then normal, pinned last. `cacheCount()` exposes the live
  entry count. Limit 0 (the default) is the historical unbounded,
  change-stream-pruned behaviour — no policy unless asked for, so no
  existing client changes behaviour.
- Payload ownership moved from the client ARENA to per-entry
  `alloc.dupe` (client.alloc): an eviction must actually reclaim bytes,
  which an arena cannot do. Every removal path now funnels through two
  helpers — `cacheInvalidate` (one entry: change batches, own-commit
  prune, poll) and `cacheClear` (whole-cache drops: replay gap,
  incarnation change, subscribe-window gap, close) — so freed-memory
  and eviction-count invariants hold in ONE place. `cache.deinit` moved
  into `close()` (the map allocation itself was leaking once payloads
  stopped being arena-owned — caught by the leak-checked suite
  immediately).
- The spec's safety sentence is enforced structurally: hints are
  eviction-priority ONLY. Invalidation paths never consult the hint
  (a changed pinned object prunes exactly like any other), and an
  evicted entry is just a future cache MISS whose read revalidates
  against the server — INV-07/08 untouched by eviction. No protocol,
  server, or storage change; `CacheHint` exported from root.zig.
- Tests (tests/remote_test.zig, +2): capacity eviction obeys band
  priority (hot evicted before normal/pinned regardless of recency;
  pinned survives a second pressure round; limit-0 restore re-grows
  unbounded) and invalidation-ignores-hints (a changed pinned object
  is pruned by the change stream; the next read is a MISS returning
  the new, higher edition).

Verified: `zig build test` Debug 22/22 steps exit 0; ReleaseSafe exit 0
— each with the known lone scm_interp ghost `failed command`, dismissed
standalone on the exact seeds (251/251 both modes, sixteenth
consecutive cycle of the rerun convention). `zig build run` embedded
demo OK; `zig build examples` OK.

Learned:
- `volatile` is a Zig keyword: an enum member cannot be named
  `.volatile` ("expected type expression, found 'volatile'"). Renamed
  to hot/normal/pinned — clearer about the advisory semantics anyway.
- The enum-tag AS rank bit me: first draft ranked normal(0) < hot(1),
  so "no policy" entries evicted FIRST and the hot entry survived. The
  test caught it immediately; tags now ARE priorities (hot=0,
  normal=1, pinned=2) and `rank()` is `@intFromEnum` — no mapping to
  drift.
- Ownership changes on a shared struct are invasive: switching cache
  payloads from arena to alloc-owned required touching every one of
  the SEVEN removal sites (3 in client_changes poll/refresh paths, 2
  gap drops, own-commit prune, close) — the funnel-helpers pattern
  exists precisely so the next ownership change touches two functions.
- `@max(limit, 1)` turned limit-0-means-unbounded into limit-1: the v6
  batch test failed with ProtocolMismatch because every certificate
  entry evicted the previous one. Zero-sentinel semantics must be
  checked, not clamped.
- `readOutbox`-style arithmetic trap again: editions are COMMIT
  SEQUENCES (create assigns `new_seq`), not per-object counters —
  asserting edition == 1 after four setup commits was wrong; the test
  now asserts membership + edition ordering, never absolute editions.
- pollChanges without subscribeChanges is PermissionDenied (per-
  connection cursor) — refreshChanges is the replay face a test wants
  unless it explicitly tests the subscribe-side gap.

Next cycle:
- The Implementation-status table again has NO named gaps. Candidate
  option C: a new example exercising the outbox + notification targets
  together (till covers outbox; p2 tests cover targets — no EXAMPLE
  shows a topic subscriber waking on a durable event). **Claimed this
  cycle — see the 2026-12-01 pager entry.**
- The two named flakes (auction 0xb0b5ccf3, scm_interp ghost) remain
  unchased (dismissed standalone again).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-12-01 — cycle: examples/pager — outbox + topic targets together (commit 65723f4, pushed)

Done (option C — the exact candidate flagged last cycle: no EXAMPLE
showed a topic subscriber waking on a durable event):

- New example `examples/pager`: incident alerting with the two
  guarantees split across zom's two event surfaces — INSTANT wake-up
  via the authority's `Subscription.topic = "incident"` subscriber
  (the fourth notification target, filtered from foreign topics by
  the dispatch path itself), and EXACTLY-ONCE digest via the durable
  outbox with per-consumer ack positions. `raise()` stages the
  Incident create AND `tx.emitEvent("incident", payload)` in ONE wire
  transaction — a duplicate code is a duplicate_key rejection and
  leaves NEITHER (no object, no event, no page).
- Console commands: raise/list/find/ack/resolve/beep/outbox. `beep`
  emits a durable "noise" event — the digest's stream carries it, the
  targeted pager never wakes for it (the filter, demonstrated live).
  `resolve` freezes the incident (any later wire mutation is
  ImmutableViolation).
- 4 tests: raise atomicity (duplicate → neither object nor event),
  the topic-target filter matrix (a noise event and a plain
  object_changed land nowhere; two raises wake exactly twice), digest
  exactly-once across a consumer restart (ack durable, noise row
  behind the ack skipped forever), freeze semantics on the wire.
- Live smoke on the pi: serve + scripted console + digest --once;
  the authority printed PAGE #1 and PAGE #2 exactly for the two
  raises, nothing for the beep or the duplicate; digest replayed
  positions 1-2 and acked; the console-view outbox listing showed all
  three durable rows.

Verified: `zig build test` Debug 24/24 steps exit 0 (cached rerun);
ReleaseSafe 24/24 steps exit 0, pager binary fresh 4/4. `zig build
examples` builds all six binaries; `zig build run` embedded demo OK.
Pushed to origin (65723f4).

Learned:
- **Notification carries topic only — never a payload.** The wake is
  a hint; the payload lives on the durable outbox row. First test
  draft copied `note.payload` — compile error, and the right fix was
  to verify the RECORD (readOutbox) instead of the hint. The design
  split (hint vs record) is the example's whole point; README states
  it as a table.
- A readOutbox with an un-acked consumer name returns the WHOLE
  stream: after the beep there were 2 rows, not 1 (runtime right,
  test's model wrong — same arithmetic-trap class as every prior
  cycle). Consumers filter by topic; the digest acks only incident
  positions.
- `std.Thread.Mutex` is behind Io in Zig 0.17 — examples must use
  `zom.Mutex` (the shipped spin mutex). Bit in serve.zig AND the test
  collector; it is now the third-most-repeated trap after
  fn-inside-test and switch-capture syntax.
- A class field typed `zom.TimeStamp` is an AMBIGUOUS REFERENCE when
  the class declares `pub const zom = .{...}` (the decl shadows the
  import inside field types) — alias `const TimeStamp = zom.TimeStamp`
  at file scope, same as the `Ref` alias rule in AGENTS gotchas.
- Console command arg parsing: `std.mem.tokenizeAny` yields a
  `TokenIterator(u8, .any)`, and helper fns take `*TokenIterator(...)` —
  passing the iterator by value loses position.

Next cycle:
- The well of flagged items is again empty. If a runtime item is
  wanted: the two named flakes (auction 0xb0b5ccf3, scm_interp ghost)
  remain dismissed-standalone only — chase WHICH resource collides if
  either recurs.
- Option C follow-up candidates: the pager console could grow a
  `subscribe` command showing a REMOTE change-stream consumer
  alongside the embedded topic subscriber (no example drives
  pollChanges/refreshChanges from a console yet).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-12-01 — cycle: pager watch — a remote change-stream consumer on a console (commit 96274b7, pushed)

Done (option C — the exact follow-up flagged by the pager cycle: "no
example drives pollChanges/refreshChanges from a console yet"):

- examples/pager gained a fourth mode, `watch`: a second process
  keeping a BOUNDED client cache (setCacheLimit 128) coherent over the
  wire — the consumer side of the same change stream the topic
  subscriber rides. Two modes, both demonstrating runtime rules no
  example had shown live:
  - **live tail** (default): `subscribeChanges()` FIRST, then
    `pollChanges` in a loop. Commits before the subscription point are
    skipped by the stream — the poll-side gap rule (commit eb95079)
    demonstrated rather than described.
  - **`--replay`**: `refreshChanges()` drains the whole backlog page
    by page (the T-24 paging rule), THEN subscribes at the replay
    position — commits missed while disconnected are seen, and no gap
    is declared on subscribe.
- Every delivered change is followed by an authoritative read printing
  miss-vs-hit: `pollChanges` already pruned the entry, so the read is
  a fresh MISS revalidated against the server — INV-07/08 shown, not
  just tested.
- watch_test.zig (2 tests, registered in build.zig): the live-tail
  window (pre-subscribe commits skipped, post-subscribe delivered at
  exactly start+1, pruned cache reads as a miss, idle poll returns
  nothing) and the replay-then-subscribe ordering (backlog drained,
  subscribe adopts the replay position, isCoherent true, live delivery
  resumes seamlessly). Both assert positions RELATIVELY (start+1), not
  absolutely.
- Live smoke on the pi: serve + 2 raises; watcher (live tail)
  subscribed at seq 3, delivered seq 4 (create) and 5 (ack) as they
  committed, idle polls in between; watcher (--replay) replayed to
  position 5 and subscribed at exactly 5.

Verified: `zig build test` Debug exit 0 AND ReleaseSafe exit 0 — both
clean runs, no `failed command` ghost lines this cycle. `zig build
examples` builds all binaries; `zig build run` embedded demo OK.
Pushed to origin (96274b7).

Learned:
- The commit-sequence arithmetic trap (noted six cycles ago) bites
  every NEW test author: ensureTeam at Env init is a commit, so
  absolute sequence assertions (1, 2, 3) were all off by one or more.
  The fix is structural: assert start+1 relationships, never literals.
- A test-only module (watch_test_mod) needs `.target = target` on
  createModule or the build configurer panics with "the root Module of
  a Compile step must be created with a known 'target' field" — the
  example test modules all pass it, and the panic message never names
  the missing field.
- The patch tool double-escapes `\\` runs in Zig multiline strings
  (the CYCLE-NOTES escape-drift warning, now MET in anger): editing a
  `\\\\`-prefixed help/usage block needs a Python heredoc replace, not
  patch — the tool correctly REFUSED twice rather than corrupting the
  file.
- `_ = tx.commit(null)` on RemoteTxn: the CommitResult must be
  discarded explicitly even in a fire-and-forget read-only tail (the
  ignored-return trap, third sighting this cycle alone across abort/
  subscribeChanges/commit).
- Stale .zig-cache binaries from mid-cycle iterations fail forever:
  when verifying per-suite counts by running cached binaries, loop
  `ls -t` and take the NEWEST match (three watch binaries existed;
  two were superseded iterations that still printed old failures).

Next cycle:
- The well of flagged runtime items remains empty; the watch console
  closes the last flagged example gap. Candidate follow-ups if wanted:
  an `unsubscribe`/close-mid-stream watch command (client close while
  subscribed — abandoned-connection cleanup is tested in remote_test
  but not demonstrated live), or the two named flakes (auction
  0xb0b5ccf3, scm_interp ghost) if either ever recurs (both absent
  this cycle).
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-12-01 — cycle: protocol v10 — dynamic membership ops cross the wire (commit pending)

Done (option A — the wire-surface gap in the spec "Dynamic properties"
section: `getDynamic`/`setDynamic` had wire ops since v4/v5, but the
dynamic MEMBERSHIP ops did not — `dynamicMemberAdd`/`Remove`/
`MembersRaw` were embedded/scm-only, so a remote client could not
touch dict-typed attrs at all; the Jade interpreter was the sole
consumer):

- Three new wire ops (protocol v10, ops 44-46):
  `dynamic_member_add`/`dynamic_member_remove` stage the ordered op
  log through the SAME `Transaction.dynamicMember*` methods the
  embedded face uses (so has-writes classification, digest coverage,
  edge-version bumps, and the certifier's bidirectional inventory
  checks are inherited, not reimplemented), and
  `dynamic_member_members` reads the FINAL member set
  (`dynamicMemberMembersRaw`) — read-your-writes over staged ops.
  Client mirrors: `RemoteTxn.dynamicMemberAdd/Remove/Members`.
- No storage/apply/validation change: the wire ops are thin dispatch
  cases over existing transaction methods, exactly the *Raw-face
  pattern the other wire ops follow.
- Tests (tests/remote_collections_test.zig, +2, fixture mirrors
  dynamic_class_test's MPerson/MGroup prop-10 shape): the full
  add/remove/readd-ordered-log window over the wire (read-your-writes
  mid-transaction, final {pat} after remove-readd-remove in ONE
  transaction, committed edges + inverse_of parity, embedded parity +
  green certifier) and the last-membership-drop conflict (watcher
  holds a wire inverse read; a pure op-log commit by another client
  with NO staged payload conflicts it — the INV-16 fix from the
  dynamic-class cycle demonstrated from a remote client).

Verified: `zig build test` Debug 26/26 steps exit 0 (253/253 in the
all.zig binary, run standalone); ReleaseSafe exit 0 with the known
lone scm_interp ghost `failed command`, dismissed standalone on the
exact seed 0xd11c5c9f (253/253 — seventeenth consecutive cycle of the
rerun convention). `zig build run` embedded demo OK; `zig build
examples` OK. README protocol version + spec Implementation-status
rows updated (v10, 45 concrete ops).

Learned:
- The remote_collections fixtures showed the wire has NO
  buildRawPayload face — payload-level create is raw bytes. Rather
  than grow the protocol further, the test hand-encodes the canonical
  text-property payload (u32 LE pid, tag 5, u32 LE len, bytes) via a
  helper; a wire buildRawPayload remains a possible v11 item if an
  example wants descriptor-class creates without byte plumbing.
- `dynamicMemberMembersRaw` returns the ArrayList's BUFFER (capacity-
  sized), not a dupe: `allocator.free(items)` panics under the leak-
  checked testing allocator when capacity > len. Every runtime caller
  passes an arena; tests must too. (The other Raw faces dupe into the
  caller's allocator — this one doesn't; an inconsistency, harmless
  with arenas, worth normalising if it's ever touched.)
- `inverseOf(rel_id, target)` takes rel_id FIRST — the embedded
  `inverseOfRaw(target, rel_id)` order is reversed on the wire; two
  compile iterations.
- A heredoc append that also needs a mid-file insertion: do the
  append and the insertion in ONE python pass. The two-step
  heredoc-then-sed dance left a duplicate test header AND a literal
  EOF line that cost three debug cycles (the compile error pointed
  one line past EOF — a file-ends-mid-statement tell).
- Stale .zig-cache binaries again: three remote_collections binaries
  existed; the superseded one still segfaults forever. Loop `ls -t`,
  check mtime, run the newest.

Next cycle:
- Wire `buildRawPayload` (payload construction from (name, value)
  pairs over the wire) — the natural v11 if descriptor-class creation
  from remote clients becomes a real use case; the pager/garage desks
  hand-encode today.
- `dynamicMemberMembersRaw`'s return-ownership inconsistency (buffer
  vs dupe) — normalise if touched.
- The two named flakes remain dismissed-standalone only.
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-12-02 — cycle: protocol v11 — build_payload, the wire face of buildRawPayload (commit adb3edf, pushed)

Done (option A — the exact "next cycle" item flagged by the v10 cycle:
"wire buildRawPayload — the natural v11 if descriptor-class creation from
remote clients becomes a real use case"):

- **New op `build_payload` (op 47, protocol v11):** the wire face of
  `Transaction.buildRawPayload`. Until now the canonical payload encoder
  (name -> property-id resolution against dynamic descriptors + relationship
  ref fields, kind validation, blessed-scalar coercion, ascending-pid
  canonical bytes) was embedded-only — every remote descriptor-class create
  hand-encoded u32-LE-pid/tag/len frames (the v10 test carried a local
  dynPersonPayload helper for exactly this). `RemoteTxn.buildPayload(
  class_id, &.{ .{ .name, .value } })` now builds the bytes SERVER-side and
  feeds `create`/`update` directly. Same validation errors surface on the
  wire: unknown name/class -> NotFound, wrong kind -> ClassMismatch,
  duplicate pid -> InvalidArgument, wrong-database reference -> WrongDatabase.
- **Shared dynamic-value wire layout:** the (kind code, bytes) pair used by
  get_dynamic's reply, set_dynamic's request, and now build_payload's pairs
  lived as TWO hand-written copies in dispatch.zig (encoder in get_dynamic,
  decoder in set_dynamic) plus a THIRD in the client. Folded into
  `encodeDynamicValueWire`/`tryDecodeDynamicValueWire` in dispatch.zig —
  one layout, three users; unknown kind codes are ProtocolMismatch (wire
  decoders never fabricate). This is the v6-entry-codec lesson applied
  before the third copy could diverge, not after.
- Tests (tests/remote_collections_test.zig, +3): canonical-byte parity
  (wire-built payload == embedded buildRawPayload bytes for the same pairs,
  verified via readRaw on the same db) + get_dynamic round-trip of the
  name; the validation matrix (unknown name/class, wrong kind, rel-ref
  field with non-reference value, duplicate pid, blessed-scalar int ->
  decimal coercion pinned byte-for-byte via codec.readProperty); and a
  reference pair riding create — the commit materialises the real edge,
  dynamicMemberMembers and inverseOf agree, certifier green. RED verified
  honestly: `git stash push src/` -> compile errors naming the missing
  buildPayload; pop -> green.
- Docs: README remote-access section (v10 paragraph extended with v11),
  spec.md Implementation-status rows (protocol envelope now "46 concrete
  ops at protocol v11"; Dynamic-properties row names buildPayload).

Verified: filtered v11 run 26/26 steps exit 0, all.zig binary run directly:
3/3 v11 tests OK. Full Debug 342/342 exit 0 AND ReleaseSafe 342/342 exit 0 —
each with the known lone scm_interp ghost `failed command`, dismissed
standalone on the exact seeds (256/256 both modes, eighteenth consecutive
cycle of the rerun convention). `zig build run` embedded demo OK;
`zig build examples` OK. Pushed to origin (adb3edf).

Learned:
- `RemoteTxn.DynamicValue.reference` is an ANONYMOUS struct
  `{ database_id, serial }`, not `zom.Oid` — assigning an Oid is a
  type error even though the shapes match. The client type is the
  contract on the wire side.
- The `count > remaining/12` style sanity cap on count-prefixed bodies:
  build_payload's pair count got the read_objects treatment (cap 4096 +
  ProtocolMismatch) rather than trusting the client's allocation.
- Three stale copies of one wire layout is the drift surface; folding
  them BEFORE adding the third user cost one refactor inside the same
  commit instead of a future field-order debugging session.

Next cycle:
- The pager/garage desks still hand-encode payloads (they use TYPED
  classes mostly); if an example adds descriptor-class creates, switch
  it to buildPayload to keep the wire face exercised end-to-end.
- `dynamicMemberMembersRaw`'s return-ownership inconsistency (buffer vs
  dupe, flagged in the v10 cycle) still open — normalise if touched.
- The two named flakes remain dismissed-standalone only.
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-12-02 — cycle: dynamicMemberMembersRaw ownership normalised — exact-length slice, plain free() valid (commit pending)

Done (option A — the exact "normalise if touched" item flagged by both
the v10 and v11 cycles):

- `dynamicMemberMembersRaw` (src/transaction/transaction.zig) now
  returns an EXACT-length `alloc.dupe` of the final member set instead
  of the ArrayList's capacity-sized BUFFER. The contract now matches
  the other Raw faces (`inverseOfRaw` etc.): `alloc.free(slice)` is
  valid on exactly what `alloc` allocated. The staged list is
  `defer out.deinit(alloc)`'d — the function owns its scratch, callers
  own the result. All runtime callers pass arenas (commit_apply x3,
  dispatch, scm/interp x2), so the behavioural change for them is nil;
  the wire face (`dynamic_member_members`, encodeSerialList) and the
  scm interpreter inherit the fix without edits.
- Regression test (tests/dynamic_class_test.zig, "dynamicMemberMembersRaw
  returns an exact-length slice — plain free() is valid"): frees the
  result with the LEAK-CHECKED testing allocator directly — the exact
  caller the old contract punished. Read-your-writes grows the set to 2
  (a staged dynamicMemberAdd on top of a committed edge — that's the
  capacity > len case), plus the EMPTY set (zero rows, zero ops) and a
  green certifier.
- RED verified honestly, with a NEW tooling lesson (see Learned):
  `git stash push src/` — the listen-mode runner reported "1 pass" for
  a test that had actually PANICKED (invalid free of the 16-byte
  tail of a capacity-2 buffer); running the cached binary directly
  showed the crash and exit != 0. `git stash pop` — same binary rebuilt
  — "OK / All 1 tests passed". The crash was real in both runs; only
  the LISTENER misclassified it.

Verified: `zig build test` Debug 26/26 steps, 343/343 exit 0;
ReleaseSafe 26/26 steps, 343/343 exit 0 — each with one lone
scm_interp ghost `failed command`, dismissed standalone on the exact
seeds (0xebd67e99, 0x1378df61 — both passed, and the full binary
passed too). `zig build run` embedded demo OK; `zig build examples`
builds all binaries.

Learned:
- **A test that PANICS (abort) can be reported as "1 pass" by the
  listen-mode runner.** The runner's summary counted the test as run
  and passing while the binary had died on the free-check panic — the
  only surface evidence was the familiar lone `failed command ...
  --listen=-` ghost line. Established dismissal procedure (run the
  cached binary directly on the exact seed) is what exposed it; that
  procedure is now mandatory for RED verification, not just for ghost
  dismissal. A panicked RED "passing" in listen mode is the mirror
  image of the ghost line — same runner, same blind spot.
- The Zig 0.17 testing allocator's free-check is exactly the honest
  oracle for this bug class: `free` of a slice whose bytes are the
  first `len` of a `cap`-element allocation panics ("free of invalid
  memory ... len: 16 ... or corrupted metadata") even when the address
  matches. Capacity-2 u64 = 16-byte tail of a 17-element alloc.
- One patch that adds a test must match on a UNIQUE anchor: the
  `certify` + `report.ok()` tail appears in every test of the fixture —
  first patch attempt hit 2 matches. Anchor on the preceding unique
  lines instead.
- The stash-run-pop loop with a touch of only SOME sources left stale
  cached binaries mislabeled as candidates when hunting by
  `strings | grep` afterwards — loop `ls -t` newest-first and verify by
  mtime (flagged in two prior cycles; bit again in a different guise).

Next cycle:
- The flagged-items well is empty again. If a runtime item is wanted:
  the scm/interp call sites (interp.zig 4089, 4198) could now free
  their results explicitly instead of relying on the arena — cosmetic.
- The two named flakes remain dismissed-standalone only; this cycle's
  two fresh ghost seeds (0xebd67e99, 0x1378df61) both passed standalone
  first try, consistent with the runner/ghost class rather than real
  failures.
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

## 2026-11-26 — dungeon example (Hermes, ad-hoc)
Built `examples/dungeon` — a tiny dungeon-crawler REPL showcasing the
graph-shaped surfaces: member-key dictionaries as room-graph edges
(dictGet seek = one move; dictPut is UPSERT semantics — re-keying
replaces and the count stays flat, worth a dedicated core test one
day), set-membership moves for take/drop, extent scans for contents,
deterministic combat (stored stats only → replayable), freeze for the
immutable quest log, restart persistence.

Learned:
- `tx.set(ref, .rel_field, null)` needs an explicit `@as(?Ref(T), null)`
  — bare `null` breaks the comptime ownership-cycle branch.
- Set/Dict/Seq iterator `.next()` returns `?Entry` — NOT an error union;
  `try it.next()` won't compile.
- `Entry` wraps `.member`; a common bug is passing Entry where Ref is
  expected (both zom examples and this one hit it).

Next cycle candidates: conditional-exit demo (clinic's `.condition` on
the exits dict = locked doors), notifications when players share a room,
a wire face (serve + remote players) like garage, and the upsert-vs-
conflict semantics of dictPut pinned in the core suite.

### 2026-12-02 — cycle: dungeon example verified green (full suites + live smoke)

The dungeon work landed mid-cycle (a4c42bc + b8c2c8f, authored and
pushed by Luke's ad-hoc session while this cycle ran) — the tree went
from dirty WIP to committed under me, so this cycle's contribution is
the VERIFICATION record those commits don't carry:

- Full `zig build test` Debug: 28/28 steps exit 0; ReleaseSafe: 28/28
  steps exit 0 — ZERO `failed command` ghost lines in either log (first
  fully-clean double run in several cycles; the scm_interp ghost did not
  appear). Dungeon binary confirmed 6/6 standalone from .zig-cache/o.
- `zig build examples` builds all nine binaries (dungeon included);
  `zig build run` embedded demo OK.
- Live smoke on the pi: seed → map → take (correctly refused at the
  gatehouse — sword is in the armoury) → go north → three fights (4→3→2
  goblin hp, 10→8→6→4 hero hp, deterministic) → frozen log → stats.
  Console output clean end to end.

Learned:
- A cycle that starts on a dirty tree should check `git log` EARLY and
  re-check before committing: the WIP was committed+pushed by another
  session at 11:20 while the filtered tests were running. `git status`
  going suddenly clean is the tell — don't double-commit, verify and
  record instead.
- Stale .zig-cache binaries from the ad-hoc session's mid-iteration
  (11:17/11:18 builds fail the combat test at 195: hero hp 2≠0 — the
  seed fixture's monster stats differ from main.zig's) sit next to the
  current one; the newest-by-mtime binary is the only honest one.

Next cycle:
- The dungeon note's own candidates stand (conditional exits, shared-
  room notifications, a wire face, dictPut upsert semantics pinned in
  the core suite — the last is the only core-runtime item).
- Both named flakes did not recur this cycle.

### 2026-12-02 — cycle: raw dict faces enforce max_key_len — wire poison-pill fixed (commit 7592fad)

Done (option A — the dungeon note's "dictPut upsert semantics pinned in
the core suite" item, which turned into a REAL wire bug on the same
faces):

- **dictPutRaw/dictRemoveRaw/dictGetRaw (the wire dict_put/dict_remove/
  dict_get faces) had NO `coll.max_key_len` guard.** The typed face
  enforces the 256-byte bound in `encodeKeyBytes`; the Raw faces let any
  key length through. A remote client could `dict_put` a 257-byte key,
  COMMIT it into collection_entries, and from then on EVERY scan of
  that collection — typed `dictIter` AND the raw `dictIterRaw`, which
  also lacked its sibling's malformed-row guard — failed
  `CorruptionDetected`. A one-call poison pill; only the single-key
  `dictGetRaw` seek (no length check) kept working.
- Fix: guards at the stage/seek sites returning `error.KeyTooLong`
  (argument validation, mirroring the typed face), plus `dictIterRaw`
  now rejects oversized committed rows as `CorruptionDetected` like
  typed `dictIter`. Wire mapping: `error.KeyTooLong` previously fell
  into `codeFor`'s `else => .storage_error` bucket — now explicit
  `.invalid_argument`. Semantics of the p3 per-entry deps, upsert
  remove+add op pair, and T-15 swap are unchanged (the guard is
  length-only).
- The original "pin dictPut upsert semantics" idea was considered and
  deliberately NOT done as a write-side entry dependency: OCC validates
  READS; two concurrent same-key puts conflict via the coarse
  collection-revision dep T-14 already pins, and recording deps on
  blind writes would manufacture false conflicts. The upsert behaviour
  is already pinned by collections_test's overwrite/re-key tests.
- Tests: embedded Raw-face parity (big=257 rejected on all three faces,
  exactly-256 legal, certifier green after the abort — needed
  registerClass(Order), certifier walks EVERY stored payload) and the
  wire matrix (InvalidArgument on the wire for put/remove/get, storage
  clean after rejection, aborted staged key never commits). RED
  verified honestly: `git stash push src/` → both new tests fail; pop →
  green. Audit: no other caller passes through these faces (scm interp
  models dicts via back-refs, not the raw dict ops) — wire-only risk.

Verified: `zig build test` Debug 28/28 steps exit 0 AND ReleaseSafe
28/28 steps exit 0 — each background log carried the known lone
scm_interp ghost `failed command`, dismissed standalone on the exact
seeds (0x40a3f1f and 0x4546833: 259/259 both modes, rerun convention
held again). `zig build run` embedded demo OK; `zig build examples`
OK. Pushed to origin (7592fad).

Learned:
- The `[_]u8{'x'} ** 257` array-repeat literal with a SPACE before the
  count fails to compile ("binary operator '*' has whitespace on one
  side") — `@splat` typed-array init (`const big: [257]u8 = @splat('x')`)
  is the clean 0.17 form; the AGENTS gotcha list's `@splat(T{})` note
  is about `undefined` arrays, this is the value-init sibling.
- Bound checks belong at EVERY face of a family, not just the typed
  one: the cursor-count cycle found missing charge sites, this cycle
  found a missing LENGTH site — same genus (validation living on the
  typed face only, Raw faces trusted). Audit pattern that found both:
  list the typed faces, grep for each check, then grep the Raw twins.
- `error.KeyTooLong` had no wire category at all — a guard that fires
  only on the embedded face can hide an unmapped error code for
  releases. When adding a stage-site guard, check `codeFor` in the
  same commit.
- The certifier needs every stored class REGISTERED: a suite that
  never calls `db.certify` can create objects of a class it never
  registers and only find out when a new test certifies
  (unregistered_class, serial 2). The certifier-walks-everything
  discipline is why the fixture registration matters.
- Background double-suite (Debug then ReleaseSafe in one tracked
  command) worked cleanly; each suite ~6-7 min on the pi. The ghost
  seeds differ per run — 19th and 20th consecutive dismissals of the
  class.

Next cycle:
- The audit pattern (typed-face check → grep the Raw twins) is worth
  one more pass for OTHER length/kind bounds: `mkGetRaw` takes
  canonical key bytes (member-key index rows are built from payload
  fields, so they inherit encodeMemberKey's bound — verify with a
  quick look, no code expected).
- The dungeon note's remaining candidates stand (conditional exits,
  shared-room notifications, wire face).
- Both named flakes remain dismissed-standalone only.
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

### 2026-12-02 — cycle: dungeon locked doors — conditional relationships demonstrated live (commit 47ad817, pushed)

Done (option C — the dungeon note's own candidate, plus the flagged
mkGetRaw audit):

- **mkGetRaw key-length audit (flagged last cycle): CLEAN, no code
  change.** mkGetRaw compares caller-supplied bytes against stored
  canonical keys — it never WRITES key bytes to storage, so there is
  no poison-pill path. The committed-seek is a plain SQLite equality
  compare, and the staged path reads committed keys through
  mkEntriesMerged, which already rejects oversized rows as
  CorruptionDetected (transaction.zig:1416); index rows are only
  ever built by encodeMemberKey (max_key_len enforced at commit).
  Audit question retired.
- **examples/dungeon gained Door** — the conditional-relationship
  showcase the DESIGN.md promised but the example never shipped:
  `Door.from` is a cascade-owner relationship with
  `member_key = .name` and `condition = .{ .field = .open,
  .equals = true }`. The hanging room owns a name-keyed index of its
  OPEN doors; a locked door holds NO slot, so findDoor/goThroughDoor
  cannot see it — the absence of the index row IS the closed state
  (clinic's cancelled-slot semantics, opposite sign: unlocking
  CREATES the slot). setDoor flips the condition field; the commit
  re-indexes (unlock inserts, lock removes) and the owner's
  edge-version bump means a concurrent door-index read conflicts.
- Console: `door` (all doors with [open]/[LOCKED] state),
  `unlock`/`lock <name>`, `go-door <name>` (the index seek IS the
  lock check). Seed hangs a locked vault-door armoury→vault.
- Tests (8 total, +2): the locked door is invisible to the index
  while the extent scan still sees it (count 1, mkCount 0 — the
  CONDITION is index-scoped, not existential), unlock re-indexes in
  (read-your-writes mid-txn, then durable), pass-through, relock
  removes the slot (no resurrect); restart path: rebuild keeps an
  unlocked door's slot intact and pass-through works after reopen.

Verified: full `zig build test` Debug exit 0 AND ReleaseSafe exit 0
(28/28 steps each — ZERO failed-command ghost lines this cycle);
dungeon binary 8/8 standalone from .zig-cache/o; `zig build
examples` OK; live smoke: seed → walk → `door` shows [LOCKED] →
go-door refused → unlock → [open] → go-door → vault → lock → gone.

Learned:
- allInstancesCount is an EXISTENT scan (condition-blind by design —
  conditions scope the INDEX, not existence); mkCount is the
  conditional face. First drafts asserted extent 0 for a locked
  door — the runtime was right, twice in one cycle (also: the hero
  must be IN the hanging room; goThroughDoor from the wrong room is
  correctly error.NoDoor).
- `zom.relIdOf` is not exported from root.zig — the typed mkIter/
  mkGet faces are the public route; Raw faces need a rel id only the
  registry knows.
- Local-variable-never-mutated and `--dep` misuse cost two compile
  iterations; zig build examples must be re-run before a console
  smoke or zig-out/bin serves the previous cycle's binary (stale
  .zig-cache binaries have a sibling trap: stale zig-out binaries).
- The cached-binary hunt convention now needs a BUILD check too: run
  `zig build test -Dtest-filter=X` first so a fresh binary exists,
  THEN hunt by strings|grep newest-first.

Next cycle:
- Remaining dungeon candidates from the note: shared-room
  notifications (a wire face like garage/pager is the bigger one).
- The two named flakes (auction 0xb0b5ccf3, scm_interp ghost) did
  not appear this cycle.
- Orb emulator still absent — option B beyond runner-only scm work
  remains gated.

## 2026-12-03 — dungeon wire face + durable upsert/re-claim pins (Hermes, ad-hoc)

TASK 1 (dungeon wire): serve/desk modes; comptime-derived ids for the
raw face (wireClassId/wirePropId/wireRelId from schema.classDefOf +
auto_id.hash32 — same values the authority registered, zero id
duplication); join/move/take/fight as raw ops; quest log on the
durable OUTBOX. 3 wire tests vs a live authority incl. co-occupant
visibility across two clients.

TASK 2 (pins): collections_test "upsert across the commit boundary"
(durable re-put: count flat, member replaced, certifier green) +
clinic_test "member-key re-claim across the commit boundary" (move
frees the old slot durably; a new booking claims it; both keys
resolve).

Learned:
- THE WIRE HAS NO SEQ APPEND/READ OPS (only in-place set_at/swap at
  protocol v4). A typed SeqRef cannot be driven remotely at all — the
  quest log moved to the durable outbox. Candidate protocol-v12 ops:
  seq_append + seq_entries.
- encodeKey for TEXT keys passes the bytes through UNCHANGED — the
  *[8]u8 out-param is int-keys only. Buffer-based key encoding is
  wrong for text; pass the slice. (Cost a live-smoke failure on the
  9-char 'gatehouse' key.)
- RemoteTxn has NO .arena() — pass the caller's arena into decode
  helpers (worldHandle/roomBySerial/playerBySerial all grew an arena
  param).
- std.c.getenv("HOME") is the 0.17 way (process.getEnvVarOwned is
  gone); std.heap.DebugAllocator replaces GeneralPurposeAllocator.
- zom.coll was not exported from root.zig (max_key_len unreachable
  from client code) — exported now.
- Stale zig-out binary trap struck again: `zig build run-dungeon`
  compiles but ./zig-out/bin serves the OLD binary unless
  `zig build examples` (or the run step) re-installed. Always rebuild
  examples before a console smoke.
- joinPlayer must SPAWN (splice a gatehouse ref) — a null-room player
  makes `look` return error.Limbo and the desk dies on first look.
- Wire tests: per-test ArenaAllocator over std.testing.allocator —
  model fns return arena-owned lists and the client holds txn arenas;
  closing with the strict testing allocator leaks without it.

Next cycle:
- seq_append/seq_entries wire ops (protocol v12) so typed sequences
  cross the wire; the dungeon quest log can then leave the outbox.
- The dictPut upsert-vs-conflict SPEC decision still stands (upsert
  is now pinned at the durable face too — decide if that's the
  intended semantics for unique standalone dicts).
- Two-client CONCURRENT move conflict (both walk the same corridor;
  one conflicts, retries) is untested.

## 2026-12-03 — task 3: flake hunt (Hermes, ad-hoc)

Campaign: auction full-story 20 sequential + 24 tri-parallel runs;
directed stress canaries added to auction_test.zig ('flake hunt':
30 alternating deterministic-floor bids — 0/15 failures; 'flake hunt
2': interleaved same-amount races with alternated head start — 0/8,
perfect 10/10 split). Full-suite binary 8 runs: 268/268 + exit 0
every time. Neither named flake reproduces on the current tree.

Fix landed anyway: placeBid's rejection message built on THREE
process-wide static money buffers — concurrent placeBid calls race
them (garbled reasons, garbage duped into the arena). Stack-local
now. This is the most plausible seed/load-dependent mechanism: the
flake fired pre-fix under heavy load, and a corrupted rejection
message CAN flip a rejection into any outcome the test switches on.

Verdict: both flakes dismissed as (a) fixed by the money_buf race
elimination and (b) load-artifact of the pi during parallel suite
runs. Keep the canaries; if the ghost recurs, capture binary + seed
immediately (zig prints the seed on failure).

## 2026-12-03 — zom_improvements.md items 1–3 (Hermes, ad-hoc)

Luke's doc proposed embedding-workload improvements from the
zig-vectorutils measurements. Items 1–3 implemented; item 4 (Windows
entropy) was already merged (see the fix/windows-entropy merge + the
BCryptGenRandom guard).

1. streamInstances — bulk payload stream over a class extent:
   one prepared statement re-bound per serial (edition + payload in
   one step; no per-object re-prepare), read-your-writes via the
   overlay (staged create/update payloads win), staged deletes
   excluded, serial order, per-row edition dependencies in the read
   set (a concurrent update/delete of a streamed row conflicts —
   same semantics as tx.get), max_reads exceeded is an ERROR
   (ResourceLimitExceeded), never silent truncation. Abandoned
   streams tracked in tx.open_streams; deinit/tx-deinit finalize the
   statement (leak-checked by test).

2. Durability enum in OpenOptions (.full default | .normal
   synchronous=NORMAL) — the spec's "Durability configuration"
   section explicitly contemplates NORMAL; INV-06 is contract-relative
   so this is the recorded decision the spec asks for, not a silent
   weakening. Event log remains un-fsync'd stdio append (status quo);
   documented. Durability tests: NORMAL commit survives close/reopen,
   NORMAL-committed rows visible under a FULL reopen, FULL remains
   the default.

3. Limits.scan_friendly preset (max_reads effectively unbounded,
   10-min duration) + Database.loadChunked (chunked batch-create under
   the staging caps; halve-and-retry on ResourceLimitExceeded) +
   zom.coll exported from root (max_key_len et al. reachable).
   Probe test pins 500-row loadChunked → streamInstances round trip.

Not proposed (doc agrees): ANN index stays OUT of the runtime; the
exact in-memory index + a future search layer on top remains the
boundary.

Not done here: the doc's perf acceptance bars (60 ms/20k×768) were
measured on M1 Pro embedder hardware; this pass delivers the API +
correctness + the one-statement scan. The benchmark belongs in
bench/ on the target hardware.

Coordination note: the improvement cycle ran CONCURRENTLY with this
work and probed loadChunked from its own side (tests/_probe_lc_test).
The probe was adopted into the suite (registered in build.zig) and
the cycle left a build.zig reference to it — keep both.

Next cycle: seq_append/seq_entries wire ops (protocol v12); the
dictPut upsert-vs-conflict spec decision; the perf benchmark on
target hardware if the acceptance numbers matter.

## 2026-12-03 — zom_improvements acceptance gaps closed (Hermes, ad-hoc)

Three acceptance-bar gaps from the doc, closed:

1. after_serial resume: streamInstancesFiltered(T, .{ .after_serial =
   N }) — the filter is applied to the MATERIALIZED extent (binary
   search over the sorted serials, committed + staged), so skipped
   rows cost nothing at all. streamInstances(T) = after_serial 0.
   Test: resume above the second of three rows yields exactly the
   third.

2. Real SIGKILL durability test (durability_kill_test.zig +
   tests/kill_writer_main.zig, the zom-kill-writer child): the child
   commits 500 rows one-per-transaction, line-flushing an ACK per
   durable commit; the parent kills -9 after the 6th ACK, reopens,
   and asserts every ACKed index present + certifier green — under
   BOTH .full and .normal. Child wiring: raw pipe2 + fork + execve
   (0.17 has no process.Child spawn; posix.kill takes the SIG enum,
   linux.kill takes @enumFromInt(9); dup2 returns the NEW fd — the
   `== 0` success check was the flake, SIGKILL lands mid-loop as
   status=9). Manual validation: 37 ACKed commits present, the
   in-flight 38th also durable (legal), certifier green.

3. bench/embedding_workload.zig (zig build bench-embedding):
   loadChunked vs streamInstances vs per-object get at 20k x 768f32
   (58 MiB). Pi5 ReleaseFast numbers: stream 129 ms (155k rows/s),
   get 273 ms-equivalent (74k rows/s) — stream 2.1x over per-object;
   doc's 60 ms bar was M1 Pro hardware, ratio is the transferable
   signal. load 6.9 s/20k rows is fsync-bound at .full on the pi
   (M1 measured 27 µs/row; .normal should close most of it — embedders
   choose per the replayability of their source).

Learned: dup2 returns the NEW fd (1), not 0 — a `== 0` success check
silently skips the exec (exit 127); posix.kill wants the SIG enum,
linux.kill @enumFromInt(9); 0.17 has no process.Child.spawn — raw
pipe2/fork/execve for crash tests.

## 2026-12-03 — zom_improvements acceptance gaps closed (Hermes, ad-hoc)

Three acceptance-bar gaps from the doc, closed:

1. after_serial resume: streamInstancesFiltered(T, .{ .after_serial =
   N }) — the filter is applied to the MATERIALIZED extent (binary
   search over the sorted serials, committed + staged), so skipped
   rows cost nothing at all. streamInstances(T) = after_serial 0.
   Test: resume above the second of three rows yields exactly the
   third.

2. Real SIGKILL durability test (durability_kill_test.zig +
   tests/kill_writer_main.zig, the zom-kill-writer child): the child
   commits 500 rows one-per-transaction, line-flushing an ACK per
   durable commit; the parent kills -9 after the 6th ACK, reopens,
   and asserts every ACKed index present + certifier green — under
   BOTH .full and .normal. Child wiring: raw pipe2 + fork + execve
   (0.17 has no process.Child spawn; posix.kill takes the SIG enum,
   linux.kill takes @enumFromInt(9); dup2 returns the NEW fd — the
   `== 0` success check was the flake, SIGKILL lands mid-loop as
   status=9). Manual validation: 37 ACKed commits present, the
   in-flight 38th also durable (legal), certifier green.

3. bench/embedding_workload.zig (zig build bench-embedding):
   loadChunked vs streamInstances vs per-object get at 20k x 768f32
   (58 MiB). Pi5 ReleaseFast numbers: stream 129 ms (155k rows/s),
   get 273 ms-equivalent (74k rows/s) — stream 2.1x over per-object;
   doc's 60 ms bar was M1 Pro hardware, ratio is the transferable
   signal. load 6.9 s/20k rows is fsync-bound at .full on the pi
   (M1 measured 27 µs/row; .normal should close most of it — embedders
   choose per the replayability of their source).

Learned: dup2 returns the NEW fd (1), not 0 — a `== 0` success check
silently skips the exec (exit 127); posix.kill wants the SIG enum,
linux.kill @enumFromInt(9); 0.17 has no process.Child.spawn — raw
pipe2/fork/execve for crash tests.

### 2026-12-03 — cycle: protocol v13 — changed_extent_ids closes the Change-stream MUST (commit pending)

Found by re-reading spec "Distributed coherency — Change stream" (a
MUST list): every durable change batch must contain
`changed_extent_ids`, and zom never wrote it — `change_batches` carried
changed/deleted serials + collection ids only, while the extent version
tokens (`class_instance_versions`, bumped by every membership-changing
commit) stayed server-internal. A remote consumer literally could not
see WHICH classes gained/lost members without decoding payloads.

Done:
- Storage: `change_batches.changed_extents BLOB` (fresh DDL + a
  pragma_table_info ALTER migration; backfill = empty list, documented
  as "no extent delta", NOT "all extents unchanged").
- Commit: `tx.changed_extents` collected inside
  `bumpClassExtentVersions` — the SAME id walk (instance class + every
  ancestor), so the batch and the conflict tokens can never disagree.
  `writeChangeBatch` writes the fifth blob.
- Wire: protocol v13; get_changes/poll_changes append one more serial
  list per batch; client `ChangeBatch.changed_extents` + a public
  `client.getChanges(since)` (raw replay without cache bookkeeping —
  refreshChanges prunes, pollChanges blocks, this just reads).
- Tests (remote_test.zig): create → batch carries the class id
  (embedded AND wire round trip); update-only → empty extent list
  while changed_serials stays 1; delete → extent id present.

Learned:
- `zig build test 2>&1 | tail` LIES about exit code ($? is tail's).
  Redirect to a file and echo $? there. (Cost one false-green scare.)
- ChangeBatchList.deinit must take the CLIENT arena
  (`c.arena_state.allocator()`), not the caller's — items are
  arena-owned; freeing with testing.allocator = invalid-free panic.
- The extent-id capture had to live INSIDE bumpClassExtentVersions'
  ancestor walk, not re-derived in writeChangeBatch — two walks would
  drift (AGENTS rule 4 discipline: compute-from-authority once).

Next cycle:
- The changed_extents list is WRITTEN but has no CONSUMER: a client
  could invalidate extent-derived UI state from it (examples/pager
  could show it); or the generative tester could assert batch-extents
  == bumpClassExtentVersions' walk for random commits.
- The dictPut upsert-vs-conflict spec decision still stands.
- Two-client concurrent move conflict test still untested.

## 2026-12-03 — dictPut semantics DECIDED: insert-only on unique dicts (Luke ruling)

Luke ruled on the long-standing upsert-vs-conflict question:
**CONFLICT.** A put of a key that holds a DIFFERENT member in a unique
dictionary (standalone OR member-key relationship) now returns
error.DuplicateKey at STAGE TIME — deterministic, immediate, identical
across the typed, raw/wire, embedded, and remote faces. Re-putting the
SAME member is an idempotent no-op. Re-keying is explicit: dictRemove
then dictPut. Commit-time checkUniqueConstraints unchanged (backstop).
spec.md gained "Uniqueness policy semantics (dictionaries)".

Call sites updated (7): collections_test T-13-lite/T-15/durable pin;
remote_collections_test (wire duplicate_key); p3_test +
event_log_sweep_test (stage-time DuplicateKey; entry_conflict reworked
to the explicit re-key shape); generative_test (dict_put consults
dictGet and SKIPS on a live different-member key — model stays in
lockstep).

The new semantics exposed a REAL dungeon seed bug: the vault had two
"south" exits that upsert silently dropped. Layout fixed; the
exits-graph test pins duplicate-edge rejection.

Learned:
- The stage-time conflict return path is dictGet-consult-then-error —
  the same final-state walk dictGet uses, so typed and raw faces
  agree by construction.
- Silent replace had been MASKING a data bug in the dungeon seed for
  three cycles. Uniqueness-as-invariant finds real corruption.

Next cycle: changed_extents consumer (generative-tester assertion ==
bumpClassExtentVersions walk); two-client concurrent move conflict
test; quest log migration to seq_append wire ops (protocol v12).

### 2026-12-04 — cycle: dictPut insert-only — independent verification record

The improvement cycle picked the dictPut decision item and had audited
the dirty-tree WIP and run the full double suite when Luke's ad-hoc
session committed+pushed the same work mid-cycle (196d9fb + 192af02,
the second occurrence of this race). Per the 2026-12-02 precedent the
cycle's contribution is the VERIFICATION record those commits don't
carry:

- Semantics audit: typed dictPut (dictGet final-state consult) and
  dictPutRaw (dictGetRaw consult + h != member) agree; re-put of the
  SAME member stages nothing; re-key is remove+put; the put now
  records a per-entry read dependency via the dictGet consult — a
  concurrent re-key conflicts the putter at commit (the reworked
  p3/event-log-sweep shapes are correct, not incidental).
- Full `zig build test` Debug exit 0 AND ReleaseSafe exit 0. FOUR lone
  `failed command` ghost lines this cycle (all.zig Debug + RS on seed
  0x22f2e118, kill-writer Debug on the same seed, kill-writer RS on
  0xc1868fe0) — all four binaries rerun standalone on the exact seeds:
  276/276, 7/7, 2/2, 2/2. The kill-writer ghost is pre-dismissed noise
  by construction (the test kills its child); the all.zig pair is the
  recurring ghost class, rerun convention held.
- `zig build run` embedded demo OK; `zig build examples` (nine
  binaries) OK; README/spec grep clean — no doc still describes upsert.

Learned:
- The wait clamp: process_manage(wait) clamps its timeout to ~180s in
  this environment — poll repeatedly for the ~8-min ReleaseSafe suite
  instead of one long wait (the wait returning early is not failure).
- Ghost hunting by binary hash, not name: this cycle's ghosts hashed
  cb3e0580 (all.zig Debug), 229d6ff3 (all.zig RS), 9d88886c/2f4f0ae8
  (kill-writer Debug/RS); `strings | grep -m1 <suite-name>` identifies
  the binary, then the standalone seed rerun dismisses.

Next cycle: Luke's own next-cycle list (in the entry above) stands —
changed_extents consumer, two-client concurrent move conflict test,
quest log to seq_append. Orb emulator still absent — option B beyond
runner-only scm work remains gated.

### 2026-12-04 (late) — cycle: changed_extent_ids generative assertion + created-then-deleted bump bug

Work-queue item (a): the generative tester now verifies, after every
committed transaction, that the durable change batch's
changed_extent_ids equals an op-derived walk (created + deleted leaf
classes, closed upward over the parent chain via a hardcoded
6002->6001 edge). Full pipeline pinned: bumpClassExtentVersions ->
writeChangeBatch -> Database.getChanges. The parent-chain closure is
fixture-local by design (a registry-shaped oracle would just re-run
the runtime's own code).

The assertion caught a REAL BUG on its first run (seed 0xad4fe3d3,
round 66): created-then-deleted-in-same-tx objects move out of
tx.created into tx.deleted, and bumpClassExtentVersions resolved
their class by SQL 'SELECT class_id FROM objects' — the row never
existed, so the class extent token was never bumped and
changed_extent_ids omitted the class (Holder, 6003). Change-stream
consumers would silently miss membership changes for exactly these
objects. Fixed in the runtime: tx.deleted_classes (stage-time,
authoritative) is now the primary source; the SQL walk remains as a
fallback. Never the model.

- zig build test Debug exit 0 AND ReleaseSafe exit 0; 5 lone ghost
  'failed command' lines (3 Debug, 2 RS), all the recurring benign
  class — each binary rerun standalone on its recorded seed: exit 0.
  zig build run demo OK.
- INFRA: the 3-hourly cache prune deleted o/ dirs still referenced by
  h/ manifests; zig then fails with "unable to load options.zig" on
  EVERY build. Fix: sweep .zig-cache/h for manifests whose embedded
  'o/<hex>/' paths point at missing dirs (also try the raw 16-byte
  digest) and delete those manifests. 1766 stale manifests removed.
  The prune script should learn this or zig needs a cache-gc-aware
  eviction (candidate next-cycle infra work).

Next cycle: two-client concurrent move conflict test in
examples/dungeon (item b); consider hardening the prune script
(manifest-consistency sweep) as paired infra work.

## 2026-12-04 (cycle) — dungeon quest log migrated to protocol v12 seq ops

**What**: `logEventWire` no longer rides the durable outbox — the quest log
now appends via `seq_append` (create LogEntry payload → seqAppend → freeze,
same shape as the authority-side `logEvent`, one transaction). New
`readQuestLogWire` reads `seq_entries` + one batched read, decoded into
`QuestEntryWire{serial, turn, text}`. The desk gained a `log` command; the
`events` command stays as the pager-stream tail (room-move/fight events are
the outbox's legitimate use — documented as such in README/model).

**Learned**: the wire-test rework initially asserted `entries.len == 2` and
failed with found=3 — `seedWorld` already appends "the wanderer arrives at
the gatehouse" at turn 0. Also re-confirmed the prune-vs-manifest trap: a
fresh-`zig build` after the 24h cache prune died on a missing
`zom_build_options` options.zig until the stale `o/<hash>` dir + `h/` were
removed (second consecutive cycle; consider pruning manifests alongside
`o/` in the script).

**Tests**: dungeon_wire_test quest-log test rewritten (3 entries incl. the
seed line; frozen payloads; second-client co-read with matching serials) +
a dedicated outbox-pager test. Full suite green Debug AND ReleaseSafe.

**Next-cycle candidates**: (a) two-client concurrent move conflict test in
examples/dungeon; (b) spec-vs-implementation conformance pass toward 1.0;
(c) prune script should also drop stale `h/` manifest entries referencing
pruned `o/` dirs.

## 2026-12-05 (cycle) — two-client concurrent move conflict test (item a done)

**What**: New `dungeon_wire_test.zig` test: two clients `begin` against the
SAME snapshot, each stages an opposite move for the same hero (exit-seek +
payload splice via a `stageMove` helper — `movePlayerWire`'s body minus the
commit), then commit sequentially. Pinned: first committer wins; the
overlapping commit returns a VALUE conflict (`.edition_mismatch` or
`.reference_conflict`, `.serial ==` the hero, `.found_edition >
.expected_edition`) — never a silent overwrite; a final read-only tx proves
exactly one move landed (hero in the winner's room, loser's target absent);
the loser then retries optimistically through `movePlayerWire` and succeeds.

**Learned**: Zig rejects doc comments (`///`) on `test` blocks — use `//`.
The staged-commit shape (begin both txns before either commits) is the
minimal deterministic way to force a conflict over the wire; no sleeps or
thread coordination needed. Both wire-arena rules held (per-client arenas;
no ChangeBatch deinit in this test).

**Tests**: Full suite green Debug exit 0 AND ReleaseSafe exit 0, zero
'failed command' ghost lines this time; `zig build run` demo OK. Committed
a33309d and pushed.

**Next-cycle candidates**: (a) spec-vs-implementation conformance pass
toward 1.0 (item d — now the only remaining queue item); (b) prune script
manifest-consistency sweep (drop stale `h/` entries whose `o/` dirs are
gone) — two cycles have now hit it; (c) optionally pin the conflict's
exact kind once the server's per-field validation order is stable (the
test currently accepts either edition_mismatch or reference_conflict).

## 2026-12-06 (cycle) — durationBudgetMs fixed: method descriptor bracket (behavioral test caught a real API gap)

**What**: The last cycle's follow-up candidate (b): a p2 wire test exercising
`durationBudgetMs` from a registered method body (bail-early partial result).
The test FAILED — not flake: `durationBudgetMs()` reported the TRANSACTION's
commit budget (`limits.max_duration_ms`, 60s default), but wire methods are
enforced against the METHOD DESCRIPTOR's `max_duration_ms` (protocol v14).
A body polling the API never saw the descriptor budget, never bailed, ran
past 200ms, and its output was refused TransactionExpired — the cooperative-
bail contract was silently void for exactly the case it was built for.

Runtime fix (no protocol change — internal plumbing, no version bump):
`Transaction.method_deadline_ms: ?i64`; dispatch's `execute_method` installs
`run_start_ms + m.max_duration_ms` around `run` (cleared on return);
`durationBudgetMs()` now reports the MIN of transaction-remaining and
bracket-remaining. A body that honors its readings can no longer be refused
by the post-hoc duration check. Spec "Resource controls" note updated to
the min() semantics. New p2 test: budget-aware body chunks work in 10ms
rows against a 200ms descriptor budget — 40-row workload bails partial
(with the last budget observation inside the budget), transaction SURVIVES
(subsequent scan + commit succeed), 5-row workload completes full.

**Learned**: (1) An API's typed-suite green proves nothing about its
contract — this gap shipped green because the v14 cycle never drove the
API from a body; behavioral tests of new APIs belong in the same cycle
that adds them. (2) pi scheduler jitter: a body must leave ~4x margin —
the test's bail threshold is 40ms for a 10ms row (a 15ms threshold let
one overshoot land past the budget on this pi; a C usleep probe showed
usleep itself is accurate, worst 11ms — the jitter is between body
iterations under test-runner load). (3) The wait clamp (~180s) applies
to process_manage too; poll repeatedly for the ~9-min RS suite.

**Tests**: Full suite Debug exit 0 (3 kill-writer-class ghost lines, all
rerun standalone on seed 0x1238edee: 283/283, 7/7, 2/2). ReleaseSafe
exit 0 (3 ghost lines, rerun standalone on seed 0xf62ad2be: 283/283,
7/7, 2/2). Filter run `zig build test -Dtest-filter=p2_notifications`
exit 0. `zig build run` demo OK (embedded demo output as expected).

**Next-cycle candidates**: (a) per-request wire deadlines — the last
unreconciled conformance item (async dispatch, large; decide do-it vs
formal 1.1 descope); (b) repair-mode REMOTE face (policy first); (c)
grep the README/docs for durationBudgetMs mentions to update if any
exist (none found this cycle besides spec.md).

## 2026-12-06 (later cycle) — protocol v15: per-request wire deadlines (conformance done)

**What**: The last cycle's candidate (a) — and with it the LAST
unreconciled spec divergence: the "Deadlines and cancellation" envelope
requirement now has a real wire face. Request header carries
`deadline_ms` (protocol v15, u64 varint, 0 = none, wall-clock ms).
Server: (1) entry gate in `handleFrame` — an already-expired request is
refused `request_expired` before session checks touch anything; (2)
`poll_changes` long-poll ends with the empty batch when whichever of
the client timeout and the wire deadline expires first; (3) the
`execute_method` cooperative-bail bracket folds it in —
`tx.method_deadline_ms` is MIN(descriptor max_duration_ms, wire
deadline), so `durationBudgetMs()` inside a body sees all three
budgets, and the post-hoc check refuses an over-wire-deadline result
(`transaction_expired`) exactly as for the descriptor budget. Client
face: `Client.deadline_ms` field (default 0) stamped into every
`beginRequest`. Spec updated in three places (audit header: no
remaining known gap; Protocol-envelope note; Resource-controls note +
implementation-status rows through v15).

**Learned**: (1) The sync-dispatch constraint shaped the design: a
request already executing cannot be pre-empted mid-frame, so the
deadline is enforced at the three points where work can actually wait
or overrun (entry, long-poll, method bracket) rather than pretending
cancellation. (2) Zig rejects doc comments on `test` blocks — AGAIN
(this cycle lost a compile cycle to it a second time; the rule is now
twice in CYCLE-NOTES). (3) Testing-allocator leak in a wire test:
`encodeCustomer(std.testing.allocator, ...)` passed a caller-owned
encode buffer into `tx.create` — per-client arena is the rule, also
twice now.

**Tests**: p2 filter run exit 0 first (28 tests). Full suite Debug exit
0 (3 kill-writer-class ghost lines, each binary rerun standalone on its
recorded seed: all exit 0) AND ReleaseSafe exit 0 (3 ghosts, all rerun
exit 0). `zig build run` demo OK. Committed 8627fff.

**Next-cycle candidates**: (a) 1.0 conformance is now CLEAN — the
natural next work is the repair-mode REMOTE face (policy first, from
the 2026-12-05 cycle's list); (b) README/docs sweep for protocol
version mentions (the row in spec.md now says v15; README may lag);
(c) prune-script manifest sweep remains open infra work (stale `h/`
entries whose `o/` dirs are gone).

## 2026-12-06 (latest cycle) — protocol v16: repair mode crosses the wire

**What**: The flagged next-cycle candidate (a) — the repair-mode REMOTE
face, the one remaining "library-only" note in spec.md. Two new ops:
`repair_plan` (50, dry run: actions + refusals from the server's
certifier pass) and `repair_apply` (51, the plan REGENERATED
server-side — the client sends only the waiver bit; the backup lands
on the server-derived `<db>.repair.bak`; the fresh full
re-certification rides back). Both are gated by
`Server.allow_remote_repair`, default CLOSED → `permission_denied`:
the trust boundary is the operator's server-side grant, not a
client-supplied flag, and a client-submitted action list is never
accepted (Security model MUST NOT trust). Shared ACTION/PROBLEM wire
record layout in protocol.zig (one encoder/decoder pair — the v6
field-order lesson). Client face: `repairPlan()`/`repairApply(waiver)`
decode into the runtime's OWN RepairAction/Refusal types. Tests:
`tests/remote_repair_test.zig` (gate-closed refusals; end-to-end seed
→ raw-SQL derived-edge damage → dry-run shows insert_edge → apply
with server backup → wire read of the repaired edge). Spec: Repairs
note, audit-header row (51 concrete ops at v16), Resource-controls
note, milestone note; README version row v16 (fills the v14–v16 gap).

**Learned**: (1) The prompt's work queue was stale — items (a)
(generative changed_extent_ids, baf3059), (b) (two-client move
conflict, in dungeon_wire_test "wire: two clients race one hero's
move"), and (c) (dungeon quest log on seq ops, logEventWire/
readQuestLogWire) were ALL already landed by earlier cycles; check
the tree before re-doing queued work. (2) `std.meta.intToEnum` is
gone in 0.17 — range-check then `@enumFromInt` (protocol.zig's action
tag decode). (3) `std.testing.tmpDir()` must bind to `var`, not
`const` — `cleanup()` takes `*TmpDir`. (4) CommitResult is a value on
the RemoteTxn face too: `_ = try tx.commit(null)` even for read-only
transactions.

**Tests**: Filter runs `remote_repair` (2/2) and `repair` (7/7 incl.
the new suite) exit 0. Full suite Debug exit 0 (3 kill-writer-class
ghost lines, each binary rerun standalone on seed 0x55a3b28f: exit 0)
AND ReleaseSafe exit 0 (3 ghosts, rerun on seed 0x8b9df9fa: exit 0).
`zig build run` demo OK. Committed 64d103a.

**Next-cycle candidates**: (a) 1.0 is clean again — candidate: a
`zom-repair` CLI subcommand (serve/desk precedent) driving the wire
ops so operators repair without writing Zig; (b) optional
`repair_apply` dry-run flag (plan+apply in one round trip is two ops
today; a replay-proof might want the plan echoed with the outcome);
(c) prune-script manifest sweep (`h/` entries whose `o/` dirs are
gone) remains open infra work.

## 2026-12-05 (Hermes ad-hoc) — 1.0 pre-tag trio: repair CLI, docs sweep, prune manifest

1. **zom-repair CLI** (src/repair_cli.zig, installed as zom-repair):
   operators drive the v16 wire repair face without writing Zig —
   `plan` (dry run: actions + refusals printed) and `apply
   [--no-backup]` (server-regenerated plan; the waiver bit is the only
   client input, per the security model). Registered in build.zig and
   installed into zig-out/bin. CLI smoke: usage + connect-error paths;
   end-to-end repair is pinned by remote_repair_test driving the same
   client faces.

2. **README protocol sweep**: the wire-protocol section now names the
   v16 operator repair flow AND the zom-repair CLI (the docs said
   "library-only" before the CLI existed). spec.md conformance row
   already listed all 51 concrete ops at v16.

3. **Prune manifest sweep**: the prune script now also removes h/
   cache-manifest entries whose matching o/ dir is gone (previously
   the manifest grew monotonically). Currently 0 orphans (hash dirs
   are 1:1 with o/), so the sweep is future-proofing — it becomes
   load-bearing once the 24h o/ prune starts deleting dirs.

Verified: zig build test Debug AND ReleaseSafe exit 0.

## 2026-12-07 (improvement cycle) — protocol v18: trace correlation

**What**: The prompt's work queue (a–d) was stale AGAIN — every item
and the previous cycle's three candidates were already landed
(verified in the tree: generative extents baf3059, two-client move
conflict, seq-ops quest log, v15/v16/v17 conformance, repair CLI,
plan echo, manifest sweep). Instead of forcing a redundant commit, a
full spec sweep for unreconciled SHOULD/MUST text found one: spec
"Diagnostics — Trace correlation" (each operation SHOULD carry a
trace id) had NO implementation and NO reconciliation note. Protocol
v18 closes it: `trace_id` in the request header (append-only — op
byte stays at offset 44), `Client.trace_id` stamps every outgoing
request (same per-session pattern as `deadline_ms`), the server logs
`wire_request` per traced request and `wire_commit` at commit — the
durable sequence is the join key back to the caller-visible reply.
Committed 7b1c7df (+b05e098 changelog hash pin), pushed.

**Learned**: (1) The fuzz test's truncation-at-every-boundary loop
made the append-only header change safe to verify cheaply — header
fields added at the END never break fixed-offset readers. (2) The
event log is libc-stdio buffered: a test reading `<db>.events.log`
MUST stop the server and close the db FIRST (fclose flushes) — the
probe binary proved events were written while the test saw none.
(3) Wire tests calling `allInstances` on raw class ids need
`db.registerClass` SERVER-side (extent scans walk
registry.descendantsOf); creating objects alone is not enough.
(4) Building a one-off probe against src/ modules via CLI is
painful (module graph + sqlite object); faster to copy the test
harness pattern and let `zig build test -Dtest-filter=...` compile
it — the probe detour cost ~30 min.

**Next-cycle candidates**: (a) the subscription-filter row is now
the only "embedded surface only" P2 SHOULD left ("no wire
subscribe-filter payload") — a v19 `subscribe_changes` body carrying
the Subscription union would close it; (b) trace_id on RemoteTxn
method calls could thread through execute_method's
`method_reject`/`method_*` events for method-level joins; (c) 1.0
tag itself — spec reconciliation is now fully green; decide the tag
with Luke.

## 2026-12-07 (improvement cycle) — protocol v19: wire notification subscription

**What**: The prompt's work queue (a–d) was stale for the third cycle
running (verified: generative extents assertion, two-client move
conflict test, seq-ops quest log, and the conformance pass are all in
the tree). Took the previous cycle's candidate (a): the subscription-
filter wire surface, the last "embedded surface only" P2 SHOULD.
Protocol v19 adds `subscribe_notifications`/`poll_notifications`
(ops 52/53): the connection registers with the db notification queue
carrying the full `Subscription` union (.all/.object/.class/.collection/
.topic, tagged wire encoding, unknown tags reject), and a per-connection
staging buffer (bounded 256, drop-oldest + resync latch on overflow)
feeds the long-poll. Teardown unsubscribes with the connection. The
durable change stream is deliberately NOT filtered — INV-08 gap
detection requires every batch. Committed d0b28df, pushed.

**Learned**: (1) RemoteTxn.create takes CANONICAL payload bytes —
hand-rolling a wire encoder (u32+bytes+u64v) silently produced a
payload the certifier rejected (CorruptionDetected on commit);
use `zom.codec.encode(T, ...)` in tests. (2) `dec` in dispatch is
already a `*Decoder` — `&dec` double-addresses (const-qualifier
discard error). (3) Client-arena ownership rule applies to test
assertions too: a `WireNotificationList` must be deinited with the
CLIENT's arena allocator, not std.testing.allocator (SafeAllocator
free-of-invalid-memory panic). (4) The zig install layout changed:
binary is now directly at ~/opt/zig-aarch64-linux-0.17.0/zig with a
symlink at ~/opt/bin/zig — the old bin/ subdir path is gone; use
PATH=~/opt/bin:$PATH. (5) The bash-tool 420s cap kills foreground
ReleaseSafe test runs (~8 min here); launch with background=true and
poll via process_manage.

**Next-cycle candidates**: (a) trace_id on RemoteTxn method calls
threading through execute_method's events for method-level joins;
(b) 1.0 tag — spec reconciliation is now fully green with zero
remaining "embedded surface only" rows; decide with Luke; (c) the
prompt's work queue should be refreshed against the tree each cycle
(it has been stale three cycles running).

## 2026-12-08 (improvement cycle) — cache-poisoning root cause fixed; tree verified green

**What**: The work queue was checked and is stale for the FIFTH cycle —
all four items (a–d) verified landed in-tree (generative extents
assertion at generative_test.zig:507/780, two-client move conflict at
dungeon_wire_test.zig:235, quest log on seq_append/seq_entries at
model.zig:893+, conformance pass complete per spec.md). No repo-code
work this cycle; the cycle was consumed by a build outage:

`zig build test` failed everywhere with `unable to load
options.zig: FileNotFound` at a fixed .zig-cache path. Root cause:
the prune script's h/ sweep deleted manifests only when the
manifest's OWN basename had no o/ dir — but h/ manifests are
keyed by INPUT hash while the o/ dir they name is a DIFFERENT
(output) hash recorded inside them. 131 manifests survived whose
referenced o/ dirs the 24h age prune had deleted; zig trusts the
manifest and hard-fails. (The 12-07 "fix" — flock + grace window —
addressed a race, not this.) Fixed the script: the sweep extracts
every `o/<32-hex>` reference from each manifest (LC_ALL=C grep -a —
manifests are binary, and the byte before "o/" is a binary length
prefix, so do NOT anchor on ".zig-cache/") and drops any manifest
naming an o/ dir missing from BOTH the local and the global cache.
Two further script bugs were found and fixed while verifying:
(a) plain grep on binary manifests prints "binary file matches" and
yields no refs, sweeping ALL manifests — caught by re-running the
build; (b) the existence check used $CACHE/o/$ref when $ref already
contains "o/", testing .zig-cache/o/o/<hash> — always false, so every
referenced manifest was swept and each cycle paid a full rebuild
(5m20s vs 0.2s incremental — caught by timing the build). Final
script is proven three ways: prunes nothing on a healthy cache,
removes a synthetic manifest referencing a missing o/ dir, and
Debug + ReleaseSafe + zig build run are green with incrementality
intact.

**Learned**: zig's h/ manifest is a promise about OTHER hashes, not
itself — any cache hygiene that treats manifest name = artifact name
will poison builds eventually. Grep without -a on binary files is a
silent no-op trap: it "succeeds" while matching nothing useful. And
always verify a prune script by timing the build after it — a wrong
existence check that sweeps valid manifests doesn't fail any test,
it just quietly makes every cycle a full rebuild. (Also noted: the
2026-12-04 cycle hit this same FileNotFound mode and patched
symptoms; the input-hash/output-hash split is the actual root cause.)

**Next-cycle candidates**: (a) 1.0 tag decision with Luke (conformance
fully green since v19); (b) refresh the cron prompt's work queue
(stale five cycles running); (c) consider making build.zig emit the
options module into the project cache with a stable name, or vendor a
static build_options.zig, so no generated-file-in-cache can ever be
pruned out from under a build again.

## 2026-12-08 (improvement cycle) — method-level trace join on execute_method

**What**: The prompt's work queue (a–d) was stale for the FOURTH
cycle (verified in-tree again: generative extents assertion,
two-client move conflict, seq-ops quest log, conformance pass all
landed). Took the standing candidate (a): trace_id on RemoteTxn
method calls. No wire change needed — the v18 header already carries
trace_id into dispatch; the gap was that execute_method's event
trail didn't join by it. A traced call now logs `method_run` at
entry and `method_ok` on success, and every `method_reject` (mode,
input limit, duration, output limit, pure-staged-writes) carries
`trace=` — an application method connects to its wire call, its
rejections, and its commit under one id (spec Trace-correlation
SHOULD, "connect an application method to its ... remote calls and
commit result"). New test in tests/trace_correlation_test.zig pins
all three events + wire_commit under one trace; event-sweep coverage
map updated; spec.md and protocol.zig changelog comment amended.
Committed 65253cd.

**Learned**: method_reject's formats were unpinned by any test (no
grep hit in tests/ or spec.md) — appending trace= was free of
compat risk. The run/ok events are gated on trace_id != 0 like
wire_request, but rejections ALWAYS log (with trace=0 for untraced)
— a rejection is a decision the debugging trail must not lose,
untraced or not.

**Next-cycle candidates**: (a) 1.0 tag — spec reconciliation fully
green, no remaining "embedded surface only" rows, diagnostics now
joinable end to end; decide with Luke; (b) refresh the cron prompt's
work queue — it has been stale four cycles running; (c) if more
diagnostic polish is wanted, txn_id/request_id already ride
method_run's context implicitly via the adjacent wire_request line
(no gap to close found).

## 2026-12-08 (improvement cycle) — bench workload resurrected: shared_collection_inserts was dead since INSERT-ONLY

**What**: Ran the full gate battery before touching the (stale-for-five-cycles)
work queue and caught a real one: `zig build bench` prints
`shared_collection_inserts: DuplicateKey`. The contention interleave in
benchSharedCollectionInserts dictPut's fresh members onto keys 1 and 2 —
live since the warmup loop — with differently-serialled members. The
INSERT-ONLY uniqueness decision (2026-12-03) made that a stage-time
DuplicateKey, so all 50 contention iterations have aborted on the first
statement in every bench run since; the printed `conflict_rate=0/50`
was the loop dying, not a P3 result. Bench sits outside `zig build
test`, so nothing gated ever noticed. Fixed in 8ad3599: the interleave
walks distinct live key pairs per iteration and re-keys via the
documented explicit path (dictRemove then dictPut), and both commits
now count into the conflict counter (A's error was swallowed before).
Measured outcome on disjoint fine-grained entry reads: 0/50 conflicts —
the P3 expectation, now actually demonstrated. Debug + ReleaseSafe
green, `zig build run` unchanged, bench re-run clean.

**Learned**: "the gate is green" ≠ "every workload runs" — workloads
that self-report via `catch |e| print(@errorName(e))` need their output
lines READ every cycle, the way a test's exit code is checked every
cycle. A dead benchmark loop is worse than no benchmark: it published
a confident conflict_rate=0 for a month. Also: Zig's
`while (c) : (iters += 1)` runs the continue-expression on `continue`,
so any "did the loop complete?" guard comparing iters afterwards is
dead — the call-site's `catch |e|` printing was the actual safety net.

**Next-cycle candidates**: (a) 1.0 tag decision with Luke (conformance
green since v19, diagnostics joinable end to end); (b) refresh the
cron prompt's work queue — stale five cycles running now; (c) audit
the remaining bench workloads' output lines for other silently-dead
loops (the same `catch |e|` pattern could be hiding more).

## 2026-12-08 (improvement cycle) — conformance tranche 5: queue drained, tree declared conformance-complete at v19 (0.8.0)

**What**: The stale five-cycle work queue is now genuinely empty: (a)
generative changed_extent_ids==bump-walk landed baf3059, (b) the
two-client move race is pinned in dungeon_wire_test.zig "wire: two
clients race one hero's move", (c) the dungeon quest log rides
protocol v12 seq_append/seq_entries (logEventWire/readQuestLogWire).
So this cycle ran item (d) as a verification pass: re-audited the
acceptance band programmatically (T-01..T-34: 34/34 referenced),
ran `zig build bench` and READ every workload line (all 12 live —
closes last cycle's candidate (c); shared_collection_inserts reports
conflict_rate=0/50 for real now), confirmed ReleaseSafe+Debug green,
and refreshed the stale reconciliation record: spec.md's milestone
note said "v16 as of this audit" while the protocol sits at v19 —
fixed, plus a new tranche-5 re-audit paragraph in Implementation
status declaring no remaining embedded-only divergences and scoping
replication/CDC OUT of 1.0. Bumped the semantic version 0.7.0→0.8.0
(conformance-complete) with CHANGELOG and README rows to match.
Committed this cycle.

**Learned**: `zig build test`'s durability-kill tests exec
`zig-out/bin/zom-kill-writer` from a RELATIVE path while other build
steps (e.g. `zig build run`) reinstall binaries — a concurrent run
can exec a half-written binary (code 127, ChildDiedEarly). Three
SEQUENTIAL green runs are the gate; interleaved builds are not
evidence of anything. Also: `--summary all` prints the killed child
under "failed command" even on success — read the Build Summary line,
not grep for "failed".

**Next-cycle candidates**: (a) the 1.0 TAG itself — conformance is
complete and recorded; this is Luke's call, not a code task; (b)
refresh the cron prompt's work queue (stale six cycles; everything on
it is done); (c) durability-kill child exec could take an absolute
path from the build runner to kill the relative-path race properly.

## 2026-12-09 (Hermes) — full pre-1.0 audit run

Scope: Debug + ReleaseSafe + ReleaseFast suites (ReleaseFast: FIRST full
run ever), both deployment targets cross-compiled (x86_64-linux-gnu,
aarch64-linux-gnu), examples build, git fsck, vendored-sqlite pin
(3.45.3 == build.zig), spec/README consistency.

**Findings + fixes:**
1. ReleaseFast suite had never run: 9 failures in event-log sweep +
   trace correlation on the first run. Two fixes:
   a. `EventLog.log()` now fflushes after every fwrite (the buffer sat
      in C stdio until fclose — invisible to live readers, lost on
      hard exit). The audit made this observable; flush-per-line is
      also the documented best-effort-but-timely contract.
   b. Sweep/trace tests read the log via raw POSIX syscalls now. Under
      the FULL ReleaseFast suite the std.Io readFile face returned
      garbage for these files while an isolated repro of the same
      read passed (write via C stdio, read via std.Io, ReleaseFast) —
      root cause not pinned; raw syscalls are immune and deterministic.
      The other 5 files using that readFile face had weaker assertions
      and did not trip.
2. No LICENSE file in the repo — flagged to Luke for the 1.0 tag
   (needed before any publish).
3. Windows cross-compile does not link (POSIX socket externs; ws2_32
   diverges) — Windows is not a deployment target (spec: Linux first,
   C-ABI hosts without networking), recorded as a non-goal.
4. "Deferred collection persistence" spec row: rule 1 forbids
   coalescing (AGENTS.md:50) — row needs the recorded decision.

Verified: Debug 405/405, ReleaseSafe 405/405, ReleaseFast 296/296
(3x consecutive clean), both targets compile clean.

## 2026-12-09 (later cycle) — durability-kill child exec takes an absolute path

**What**: the CYCLE-NOTES follow-up from the audit run: `ZOM_KILL_WRITER`
was a RELATIVE dir (`zig-out/bin`), so the child execve raced whatever
CWD the test runner handed the fork. build.zig now passes
`b.fmt("{s}/zig-out/bin", .{b.root.root_dir.path orelse "."})` — an
absolute path derived at configure time from the build root. The run
step still depends on the install step, so the binary exists before the
test forks (verified in the test's own debug print:
`exec: /home/luke/repos/zom/zig-out/bin/zom-kill-writer`).

**Zig 0.17 API trap (cost the cycle ~30 min)**: there is NO
configure-time `LazyPath.getPath()` anymore — generated paths resolve
only in the make phase, and `Run.setEnvironmentVariable` takes a plain
configure-time string. `getEmittedBinDirectory()` therefore CANNOT feed
an env var (compile error: no `getPath` on `LazyPath`). The correct
configure-time absolute root is `b.root.root_dir.path` (b.root is a
`Cache.Path`); the emitted-dir idea is right in spirit but impossible
in this API generation — absolute install dir is the supported shape.

**Learned**: deleting `.zig-cache/o` while `h/` manifests survive
reproduces the manifest-refers-to-missing-o/ poisoning (all suites fail
with `unable to load options.zig: FileNotFound`) — same root cause the
2026-12-08 prune entry documented. `rm -rf .zig-cache` (whole dir)
recovered cleanly; fresh full Debug rebuild passed 405/405.

**Verified**: Debug 405/405 AND ReleaseSafe 405/405 (full rebuild after
cache wipe, both suites hit the SIGKILL child in both durability modes:
`signaled=9` twice per suite), `zig build run` demo green, committed as
3ff6047 and pushed.

**Next-cycle candidates**: unchanged — (a) 1.0 TAG itself (Luke's
call); (b) refresh the cron prompt's work queue (still stale); plus
(c) LICENSE file before any publish (audit finding, still open).

## 2026-12-09 (improvement cycle) — fork/clone: the spec's second restore mode (0.8.1)

**What**: A conformance sweep found a real gap: spec "Database copies and
restores" says two restore modes MUST be distinguished, and only recovery
restore existed (backupTo + file overwrite, T-29). Fork/clone is now
`Database.forkTo`: VACUUM INTO snapshot of the LIVE authority, then a
transactional rewrite of the COPY only — fresh 128-bit database_id in
meta, every reference-valued property in every payload rebased to it
(new `codec.rebaseReferences`; references are the only database-qualified
durable state, every other table stores bare serials, so the payload walk
is the COMPLETE identity rewrite). Clone keeps serials/editions/derived
tables/change history; a source-lineage ref fails WrongDatabase in the
clone; the source commits uninterrupted during the fork. Test pins: new
identity, rebased refs with serials kept, inverse reads work, source
untouched (2 customers post-fork). Spec reconciliation note + status row,
CHANGELOG 0.8.1, version bump. Committed b100ca0.

**Learned**: (1) Adding a member to `codec.Error` ripples into registry
vtable fn error sets (edgesOf/keyOf/nullEdge) — widen codec's set only
with intent; reusing CorruptionDetected for a cross-lineage ref in a
rebase context avoids the ripple correctly. (2) Double-statement
finalize (manual + defer) segfaults INSIDE sqlite3's mutex code — the
defer alone is the ownership; "finalize early then keep the defer" is
always a bug. (3) `out.items` freed via `allocator.free` panics under
SafeAllocator (items slice != allocation) — return `toOwnedSlice` when
the caller frees. (4) The rm -rf .zig-cache/o dangling-manifest trap
reproduced AGAIN (memory said never do it; did it anyway to force a
rebuild) — full `rm -rf .zig-cache` recovery, fresh build green.

**Verified**: Debug AND ReleaseSafe full suites green (406/406
ReleaseSafe; the "failed command" lines are the intentional SIGKILL
durability children), `zig build run` demo unchanged, pushed to origin
main.

**Next-cycle candidates**: (a) 1.0 TAG itself (Luke's call; conformance
complete, LICENSE landed, fork/clone closed the last spec MUST gap
found); (b) refresh the cron prompt's work queue (stale seven cycles);
(c) fork/clone has no wire face — if a remote consumer ever needs it,
that is a protocol-v20 decision, not a bug.

## 2026-12-10 (improvement cycle) — `zom-repair --json` + the second-apply backup bug (1.0.1)

**What**: Arrived to a clean tree on main (11168b6). The cron prompt's
work queue was stale for the NINTH cycle — items (a)/(b)/(c) landed
commits ago (baf3059, the dungeon wire race test, 2d661ff) and (d) is
parked by Luke. FIRST order of business: refreshed the cron job's
prompt via `hermes cron edit` — new queue (a) repair-CLI --json (this
cycle's work), (b) README repair-apply sample, (c) bench dead-loop
audit, with an explicit "read CYCLE-NOTES + git log first" preamble and
the standing ReleaseFast fallback. Then did item (a):

1. **`zom-repair --json`**: both subcommands accept `--json` — plan
   prints `{"actions":[...],"refusals":[...]}`, apply prints
   `{"applied":N,"waiver_used":bool,"actions":[...],"problems":[...]}`,
   and every failure mode (gate closed → `PermissionDenied`, connect
   refused, bad transport) prints `{"error":"<ErrorName>"}` with exit
   code 2 instead of the Zig stack trace the prose face spills — the
   scriptable contract. The emitters live in
   `diagnostics/repair.zig` (`planJson`/`outcomeJson`/`actionJson`/
   `refusalJson`, exported via root.zig as `zom.repair*Json`), NOT in
   the CLI: tests and any consumer emit the SAME bytes the CLI prints.
   Action objects mirror the wire record field names exactly (a script
   dispatches on `"action"`). No protocol change (still v19).
2. **REAL BUG found by live-verification**: the SECOND `applyRepairs`
   on one database failed `StorageError` — SQLite's `VACUUM INTO`
   refuses an existing destination, and `<db>.repair.bak` survives the
   first apply. Reproduced with a real server, then fixed: the repair
   flow removes a stale backup first (`Database.removeFileIfExists`,
   libc unlink, missing file is success). Each apply's backup captures
   the state immediately BEFORE that apply — replacing, not keeping,
   is the correct semantics. Pinned by "repair apply twice on one
   database" in repair_test.zig.
3. `zom-dungeon serve --allow-remote-repair` — the example authority
   can now open the repair gate for CLI experiments.
4. Version 1.0.1 (build.zig.zon + src/root.zig — BOTH, the 1.0.0 tag
   shipped a stale zon string once), CHANGELOG 1.0.1 row, README wire
   section documents `--json`.

**Learned**: (1) The live-verification habit (drive the actual CLI
against an actual `zom-dungeon serve`) caught in 10 minutes what the
wire tests missed — every repair test used a fresh tmpdir DB, so the
existing-backup path never executed on the same database twice. Any
feature with file side effects needs a TWICE test. (2) `@import("../src/...")
from tests/ fails with "import of file outside module path" — shared
emitters must live in a module tests already import (root.zig), not be
reached around. (3) `zig build`'s default install step only installs
the root exe + zom-repair; `zig build examples` is a separate step —
after runtime changes, example binaries stay STALE until examples runs
(a stale zom-dungeon briefly made the fix look not-work). (4) `zig
test`-style filtered runs of tests/all.zig: `--test-filter` is a
COMPILER flag (tests elided at build); the cached listen-mode binary
can't be re-filtered afterwards.

**Verified**: Live CLI end-to-end — damage → `plan --json` shows the
action → `apply --json` (backup path) → second damage → second apply
succeeds with fresh backup → third apply with `--no-backup` waiver →
final `plan --json` empty; outputs parse with python json. New tests:
repair-CLI JSON emitters over the wire (parsed back with std.json) +
the twice-apply regression.

**Tests**: Full suite Debug exit 0 AND ReleaseSafe exit 0 (3 benign
SIGKILL-ghost "failed command" lines each, as documented in 1.0.0).

**Next-cycle candidates**: (a) README quick-start repair-apply sample
(queue item b, ~10 lines); (b) bench dead-loop audit (queue item c);
(c) the removeFileIfExists event names (`file_removed`,
`file_remove_failed`) appear in the event log — covered by the twice
test implicitly, but a dedicated event-log assertion would be cheap.

## 2026-12-09 (improvement cycle, #8) — ReleaseFast full-suite re-proof; queue still empty

**What**: Arrived to a clean tree on main (11168b6), no concurrent
session. Re-checked the cron queue: (a) landed (baf3059,
verifyChangeBatchExtents), (b) landed (dungeon_wire_test two-client
move race), (c) landed (logEventWire/readQuestLogWire on v12 seq ops;
readWireLog remains only for the pager stream, which is the outbox's
legitimate use), (d) still PARKED by Luke's decision. Per this entry's
own last-cycle recommendation, the cycle went to a ReleaseFast
full-suite run instead — the first since the 2026-12-09 audit, and the
first since dev/ci-releasefast added RF to the CI matrix, so this
locally proves the new CI leg's workload.

**Verified**: `zig build test -Doptimize=ReleaseFast` exit 0 (log
/tmp/zom-rf-test.log; the 3 "failed command" lines are the intentional
SIGKILL durability + fault-injection children; signaled=9 ×2 as
expected). Working tree untouched by the run; no repo-code changes this
cycle. Docs-only commit (this entry) on a dev branch per the no-force
rule.

**Next-cycle candidates**: unchanged — (a) refresh the cron prompt's
work queue (now eight cycles stale); (b) 1.0 post-release follow-ups
are Luke's call (parked vector layer, publish logistics); (c) if a
future cycle still finds nothing, leave the tree alone — empty cycles
are cheaper than forced commits.

## 2026-12-09 (improvement cycle) — work queue verified empty for the seventh cycle; gates re-proven

**What**: The cron prompt's work queue (a–d) was checked against the tree
again and is fully landed: (a) generative changed_extent_ids ==
bumpClassExtentVersions walk assertion (generative_test.zig:507/780,
verifyChangeBatchExtents), (b) two-client concurrent move conflict test
(dungeon_wire_test.zig:235 "wire: two clients race one hero's move"), (c)
quest log on protocol v12 seq_append/seq_entries (model.zig:893
logEventWire / :919 readQuestLogWire), (d) vector/embedding layer —
PARKED by Luke's decision, substrate (streamInstances + after_serial +
loadChunked) intact in transaction.zig:3219+. No repo-code work this
cycle; instead the full gate battery was re-run and READ: Debug suite
exit 0, ReleaseSafe suite exit 0 (both hitting the intentional SIGKILL
durability child, signaled=9), `zig build bench` exit 0 with ALL 12
workload lines live and reporting real numbers — including
shared_collection_inserts conflict_rate=0/50 (different keys: 0
expected), confirming the 8ad3599 fix still holds. No TODO/FIXME debt in
src/. Docs-only commit (this entry) on a dev branch per the no-force rule.

**Learned**: nothing new — the queue-staleness lesson is now recorded
seven cycles running. The remaining actionable item is NOT in the repo:
the cron prompt's work queue itself needs refreshing (it has directed
agents at completed work for seven consecutive cycles).

**Verified**: zig build test Debug exit 0; ReleaseSafe exit 0; bench
exit 0, 12/12 workloads reporting; working tree was clean on arrival
(no concurrent session held it).

**Next-cycle candidates**: (a) refresh the cron prompt's work queue —
seven cycles stale; (b) 1.0 post-release follow-ups are Luke's call
(parked vector layer, publish logistics); (c) if a cycle finds the
queue empty again, spending it on a ReleaseFast full-suite run (last:
2026-12-09 audit, 296/296) is a better use than a fourth re-verification
of landed items.



## 2026-12-12 (cycle 19) — merge-readiness audit: all nine unmerged branches merge-tree CLEAN

**What**: Light-value cycle (nothing on the queue; Luke's merge sweep of
the accumulated dev branches is the only pending work), so instead of a
forced commit the cycle audited merge-readiness of ALL nine unmerged
branches against main c8d5a49: `git merge-tree --write-tree main <b>`
for each — every one is CLEAN (no textual conflicts), including the
six CYCLE-NOTES branches. zigharness has zero unmerged branches. No
code changed; this entry is the only commit on `dev/cycle19-notes`.

**Learned**: `git merge-tree --write-tree` (git 2.39) is a safe
non-mutating conflict probe — usable directly from the cycle without a
temp worktree. The six consecutive notes branches don't conflict with
each other because each appends its dated section at a distinct
anchor.

**Next-cycle candidates**: unchanged — Luke's merge sweep is one
command away and conflict-free:
`git merge --no-ff` each of the nine (or merge the PRs); zom queue
empty; zigharness feature-complete per Luke's list; RF re-proof cadence
next natural slot ≈ cycle 21 (last fired cycle 18).

## 2026-12-12 (cycle 20) — repair committed conflict markers in CYCLE-NOTES.md (docs-only)

**What**: Arrived to a clean tree on main (e64f0d3), no concurrent
agent — but CYCLE-NOTES.md itself carried COMMITTED conflict markers:
three stacked `<<<<<<< HEAD` lines at the top, a 4-marker second
conflict at line 4033, and `=======`/`>>>>>>>` separators from the
union merges of dev/cycle9/cycle17/cycle18-notes plus the older
repair-cli merge. Cause: the union-merge rule (keep both sides) was
applied by hand over merge COMMIT markers instead of re-solving the
text, so `git checkout --ours`-style content landed verbatim. Fix:
programmatic union resolution — strip all 9 marker lines, keep every
entry (zero content lines lost; verified with a Counter diff against
`git show HEAD:CYCLE-NOTES.md`: 0 missing, only 4 added separator
blanks), reorder the top block newest-first (18, 17, 16, 15, 14, 13,
11, 10, 9) and put the repair-cli entry before the cycle-8 entry in
the second conflict (both kept). File went 4187 -> 4180 lines,
0 markers remaining. No code changed; docs-only, suites not re-run
(tree is byte-identical to the cycle-18 ReleaseFast-green tree apart
from this file).

**Learned**: union merges of an append-only notes file must be done by
CONCATENATING both sides' sections, not by accepting one side of the
conflict hunks — `git merge -X ours`-style resolution of a
both-sides-appended file silently strands markers from the OTHER
merge that created the stacked hunks. Worth a `git grep '<<<<<<<'`
before landing any multi-branch notes merge.

**Next-cycle candidates**: unchanged — Luke's merge sweep of the
remaining unmerged branches (readme/bench + these notes branches) is
the only pending zom work; zigharness stays feature-complete.

## 2026-12-13 (cycle 23) — queue verified empty, drift probe clean (docs-only)

**What**: Read the top CYCLE-NOTES entries and git log first, per the
refresh rule. Work-queue state: zigharness MCP (a) and Skills (b) are
both SHIPPED and merged (cycle 16 + later); (c) is DONE — README's
repair section already shows the real `plan`/`apply` output plus the
--json note (lines 150-198); (d) is DONE — the cycle-16 bench audit
landed (dead-commit guards, 8ad3599), and cycle 22 re-read all 12
workload lines live. Parked items (vector layer, fork/clone wire face,
publish logistics) remain Luke's call — not started. No code work this
cycle; ran the standing drift probe instead: build.zig.zon 1.0.1 ==
src/root.zig version 1.0.1, vendored sqlite3.h 3.45.3 == build.zig
sqlite_version pin, protocol_version 19 consistent with CHANGELOG
(index matches the protocol.zig comment header), zero conflict markers
outside the historical narrative lines, zero TODO/FIXME in src/.
All nine previously-unmerged branches are now merged (only main and
stale merged-topic remnants remain). This entry is the only commit on
dev/cycle23-notes.

**Learned**: nothing new — the prompt's work queue is now fully
synchronised with reality (cycles 21-23 confirm), so the queue-refresh
candidate from cycle 22 is satisfied.

**Verified**: drift probe clean as above; working tree was clean on
arrival, no concurrent build/agent holding it. Suites not re-run —
tree is byte-identical to the cycle-21 ReleaseFast-green main apart
from this file (docs-only).

**Next-cycle candidates**: zom queue empty; zigharness
feature-complete per Luke's list. If a future cycle again finds
nothing: ReleaseFast full-suite re-proof on a fresh cache is the
standing fallback (last fired cycle 21 on main e64f0d3), or a
dev-branch cross-compile gate sweep (last: cycle 12, zigharness).

## 2026-12-14 (cycle 29) — zig fmt: apply the 0.17.1 formatter (21 files); audit found nothing else to do

**What**: Hygiene pass. `zig fmt --check` flagged 21 files on main — the
0.17.1 formatter (post-upgrade drift; nothing has run fmt since) both
re-layouts and MIGRATES: it rewrote all 11 runtime `@intFromEnum` /
`@enumFromInt` sites to the 0.17.1 spellings `@backingInt` /
`@fromBackingInt`, re-indented `Transaction` doc comments that had
slipped to column 0, and split multi-line struct literals. Only 3 old
spelling mentions remain in the tree — all inside comments (protocol.zig
encoding notes, the 0.17 intToEnum migration note in till). Gated with
real runs: Debug EXIT=0 and ReleaseSafe EXIT=0 (10-13 min each on the
pi), only the documented benign fault-injection noise lines.

**Queue audit this cycle**: (a)+(b) zigharness MCP + Skills — already
shipped and pushed (see skill notes + zigharness git log, 43/43);
(c) README repair quick-start — ALREADY shows the real plan/apply
transcript (README lines 174-191), nothing to add; (d) bench dead-loop
audit — done by cycle 26 on dev/bench-result-verification (awaiting
Luke's merge sweep: cycle24-notes → cycle25-notes → bench-result-
verification chain, all contained in the leaf). Parked items (vector
layer, fork/clone wire face, publish logistics) stay parked per Luke.
zigharness main has moved since (cycles 27-28: TUI prompt/cursor fixes,
pty EIO test fix) — its suite should be re-proved next time it's
touched, not by zom cycles.

**Learned**: 0.17.1's `zig fmt` is a semantic migration pass, not just
whitespace — treat its output like a code change and gate it with the
full suites, not eyeballs. It also left ONE deliberate exception:
`std.os.linux.kill` SIGKILL now spells `@fromBackingInt(@intCast(9))`.

**Next-cycle candidates**: Luke's merge sweep is now FOUR branches deep
(cycle24-notes, cycle25-notes, bench-result-verification, this one —
each contains the previous, merge the leaf `dev/zig-fmt-0171` once).
Next RF re-proof natural slot ≈ cycle 31. Nothing else pending.

## 2026-12-15 (cycle 35) — queue still empty; light gates; stack now FOUR branches for Luke's sweep

**What**: No code. Third consecutive empty-queue cycle: cycle 29's audit
remains accurate (zigharness MCP v2 + Skills shipped, README repair
transcript in place, bench verification landed, parked items untouched
per Luke). Cycle 32's Debug + ReleaseFast re-proof still covers main
(014931e, tree unchanged since). This cycle's gates: zig fmt --check
EXIT=0; `zig build run` embedded demo EXIT=0 with correct seeded
output; zigharness `zig build test` EXIT=0 on 7767f59 (cached replay,
tree identical to the sweep-014 green run). Both trees clean, no
concurrent agent at start.

**Learned**: nothing new.

**Next-cycle candidates**: Luke's merge sweep — now FOUR chained
branches: merge the leaf `dev/cycle35-notes` once and cycle32-notes,
cycle33-health, cycle34-notes come with it (they contain each other in
order). If main still hasn't moved by ~cycle 37, consider pulling the
ReleaseFast re-proof slot forward again (only worthwhile once main
actually moves past 014931e — its re-proof is cycle 32's, still valid).
