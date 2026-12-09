# Repo-local agent files (zom)

The zom skill family lives in the dotagents repo
(`~/repos/dotagents/skills/`, git@github.com:lwoollett/dotagents.git) —
the SINGLE source of truth. Update skills there, never in these links.

Linked here:

- `zom-runtime` — building apps ON zom (models, transactions,
  collections, bulk streams, durability, remote, concurrency, Zig 0.17
  traps). Current for zom 1.0.0 / protocol v19.
- `jade-to-zom` — porting a JADE/Orb app onto zom.

For coding agents working in THIS repository, read `AGENTS.md` at the
repo root — it is the in-repo authority (hard design rules, extension
procedure, test conventions, Zig/SQLite gotchas, git workflow).

## Workflow (2026-12-09)

- No direct pushes to `main`: work on `dev/<topic>` branches, open PRs.
- CI (`ci.yml`) runs only on `v*` tags and PRs — local gates (Debug +
  ReleaseSafe suites) are the gate for ordinary branch work.

Self-healing on a fresh clone: if a link dangles, restore with

    git clone git@github.com:lwoollett/dotagents.git ~/repos/dotagents
