# Repo-local skill links (zom)

The zom skill family is mirrored here as symlinks into the dotagents
repo (`~/.agents/skills/`, git@github.com:lwoollett/dotagents.git) —
the SINGLE source of truth. Update skills there, never in the links.

- `zom-runtime` — building apps on zom (models, transactions,
  collections, remote, concurrency, Zig 0.17 traps)
- `zom-convert-xlate-pass` — extending/debugging the JADE translator
  (`tools/convert/xlate*.zig` phase files, compile gates, coverage)
- `zom-issues-pass` — working a zom_issues.md triage file
- `zom-repo-checkup` — periodic repo health gate + audits
- `jade-to-zom` — porting a JADE/Orb app onto zom

Self-healing on a fresh clone: if a link dangles, restore with

    git clone git@github.com:lwoollett/dotagents.git ~/.agents
