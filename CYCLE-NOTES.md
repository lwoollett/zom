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
