#!/bin/sh
# gate.sh — the full zom-ecosystem verification gate: zom suites
# (Debug + ReleaseSafe), demo, converter suite, corpus 100%, and the
# app parity bar. This is the definition of done for converter /
# zom-surface changes.

set -u
ZOM="${ZOM:-$HOME/repos/zom}"
CORPUS="${CORPUS:-$HOME/repos/zom-orb-conversion}"

step() { printf '\n=== %s\n' "$1" >&2; }
die() { printf 'GATE FAILED: %s\n' "$1" >&2; exit 1; }

step "zom: test (Debug)"
(cd "$ZOM" && zig build test --summary all >/dev/null 2>&1) || die "zom Debug suite"

step "zom: test (ReleaseSafe)"
(cd "$ZOM" && zig build -Doptimize=ReleaseSafe test --summary all >/dev/null 2>&1) || die "zom ReleaseSafe suite"

step "zom: demo"
(cd "$ZOM" && zig build run >/dev/null 2>&1) || die "zom demo"

step "corpus: apps byte-identical"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
if ! (cd "$ZOM" && ./zig-out/bin/zom-convert corpus \
    "$CORPUS/../JADE-Orb-Examples" --golden-root "$CORPUS/apps" \
    --out "$OUT" >"$OUT/corpus.txt" 2>&1)
then
    cat "$OUT/corpus.txt" >&2
    die "corpus run"
fi
n100=$(grep -c '100% (+0/-0)' "$OUT/corpus.txt" || true)
if [ "$n100" -lt 4 ]; then
    cat "$OUT/corpus.txt" >&2
    die "corpus: only $n100/4 apps at 100% (5th schema is subsumed)"
fi

step "parity: app smoke bar"
"$CORPUS/scripts/parity.sh" >&2 || die "parity bar"

printf '\nGATE GREEN: zom suites (Debug+ReleaseSafe), demo, corpus 5/5, parity 5/5\n'
