# Method-body translation (JADE → Zig)

**Status: Phases A+B DELIVERED (75f7304); C partial.** The
translated bodies COMPILE — the scaffold's comptime import is the
gate. Coverage (domain statements): jvsummit **78%** (6 methods
fully translated; `upvote` matches the hand port's shape), dealer
52%, anylist 56%, jadestudio-merged 32%. Dogfood:
`apps/xlate-demo` (jvsummit scaffold, 76→78% translated bodies)
builds and passes its tests. The mini fixture pins a full toggle
translation (`ContentState.toggleWatching`, IR hash re-pinned to
`83361133c6e6b1ba`). `zom-convert translate <schemas...>` reports
per-method coverage + a TODO-reason histogram; `--dump Class.method`
shows raw vs translated. The last converter frontier:
translate the JADE method bodies (typeSources) into Zig engine-function
bodies against the generated models, replacing the P2 TODO stubs.

## Why now / why it's tractable

- The corpus census: **249 bodies**, median **231 chars** (max 4.8KB —
  one giant XML parser). The statement surface is ~8 forms; the
  expression grammar is small (see below).
- The four hand ports are a **semantic oracle**: the same bodies,
  human-translated (jvsummit's `toggleUpvote`, dealer's `createFelt`,
  anylist's engine fns).
- Everything a body touches — classes, fields, dicts-as-relationships,
  singletons, constructors — is already in the IR and already emitted
  correctly as models. Translation is the last mile.

## Scope and non-goals

**In scope:** methods on DOMAIN classes (the classes the converter
emits). **Out of scope, permanently:** route/web bodies
(`render`/`bind`/`addHtmlTemplate`/`sessionData` — re-architected into
orbkit handlers), TAF framework internals, the XML parsers (replaced by
Zig parsing in every hand port).

## The corpus grammar (from the census)

Statements: assignment (`x := e`), `if e then / else / endif`,
`for ... endfor`, `while ... do ... endwhile`, `beginTransaction` /
`commitTransaction`, `exclusiveLock(e)` + `epilog unlock(e)`,
`create Cls(args) persistent`, `delete obj`, `return e`, method calls.

Expressions: property chains (`self.field`, `app.modelController.dict`,
`user.allLikedMessages`), literals (String/Integer/Boolean/null),
comparisons (`=`, `<>`, `<`, `<=`, `>`, `>=`), `and/or/not`, string
concat `&`, arithmetic `+ - *`, `.size`, `.includes(e)`,
`.add(e)`, `.remove(e)`, `Cls.firstInstance`, `Cls.lastInstance`,
`.next` (iterator step), `createIterator`.

## Mapping rules (the contract)

1. **Method shape** (already in P2 stubs): `pub fn <class>_<method>(tx,
   self: Ref(Cls), params...)` — JADE `io` params become pointers.
2. **Transactions**: a JADE `beginTransaction/commitTransaction` pair
   maps to a comment — the CALLER owns the zom transaction (the route
   handler's tx). Nested/independent txn semantics are a documented
   divergence.
3. **exclusiveLock + epilog unlock**: comment (zom transactions
   serialize writes; the JADE lock protocol is subsumed).
4. **`self.updateObjectEdition(self)`** and edition bookkeeping: no-op
   comment (zom tracks editions automatically).
5. **Dict membership**: `d.add(x)` / `d.remove(x)` / `d.includes(x)` —
   resolve through the converter's dict mapping table: owned-seq dicts
   → `tx.seqAppend`/`seqRemove`/iterate; member-key dicts → the
   elem→owner ref set/unset + `mkGet`/scan; where-dicts → TODO (the
   scan-helper shape is hand-chosen).
6. **`create Cls(args) persistent`**: arg→field mapping resolved from
   Cls's own `create` body (the `self.x := param` assignments there) →
   `tx.create(Cls, .{ .field = arg, ... })`. Constructor chains
   (`create` calling inherited create) resolve through the parent.
7. **`Cls.firstInstance`** → the generated `getCls(tx)` singleton
   helper (`app.modelController` → `models.ensureRoot`'s Root).
8. **Null discipline**: JADE refs are nullable; Zig `?Ref(C)` —
   comparisons against `null` → `== null`; use sites unwrap with
   `orelse` + an explicit runtime error for unsound unwraps (`try`
   a `NotFound`-style error via a generated `_unwrap` helper or
   `return error.NullDeref` — documented divergence).
9. **String concat `&`** → `std.fmt.allocPrint` with an allocator
   param (generated fns take `alloc` when any body needs it).
10. **Untranslatable statement** → keep the line as
    `// TODO(xlate): <source line>` — the function still compiles
    (reachable TODOs return zero values). Coverage is measured by
    statement count, not function count.

## Phases

**A — Expression core + assignment + if/else + literals + self-field
access.** Lexer reuse (lex.zig already tokenizes bodies), a recursive-
descent JADE expression parser, the Zig emitter. Deliverable:
`zom-convert translate <schemas...> --report` — per-body status table;
engine stubs carry translated bodies where fully covered.

**B — create/constructor resolution + dict membership + singletons.**
The mapping table from map.zig drives membership lowering; create-arg
resolution consults other bodies (the closure noted above).

**C — loops, iterator protocol, method-call dispatch**
(`self.otherMethod(...)` → the generated `<class>_<method>` engine fn),
delete cascade notes.

**D — Corpus coverage gate**: translate all four apps' domain bodies,
compile them against the models (the scaffold's comptime import does
this for free), and pin the coverage table in this doc. Target:
≥70% of domain-body statements translated with zero failed compiles;
the rest are explicit TODO(xlate) lines.

## Validation

- Every translated body compiles (comptime import in the scaffold).
- Oracle spot-checks: a fixed list of (app, method) pairs where the
  hand port exists; the translated body must agree on the semantic
  shape (the test asserts it compiles + a human-reviewed diff table in
  this doc, not byte equality — the hand ports chose different
  structures, e.g. the upvoter seq living on the message).
- The gate (scripts/gate.sh) stays green; corpus emission byte-stable
  (bodies only flow into scaffold/engine output, never models.zig).

## Divergences (documented, deliberate)

- Transactions: caller-owned (rule 2) — JADE's nested begin/commit
  inside a method becomes a comment.
- Null unwraps: explicit error over JADE's silent null propagation.
- Exception paths (`Error(...)`, signal/exception blocks): TODO(xlate)
  in Phases A–C; revisit only if the corpus needs them.
