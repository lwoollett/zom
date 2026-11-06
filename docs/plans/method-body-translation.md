# Method-body translation (JADE → Zig)

The last converter frontier: translate the JADE method bodies
(typeSources) into Zig engine-function bodies against the generated
models, replacing the P2 TODO stubs.

## Status

| Phase | Scope | State |
| --- | --- | --- |
| **A** | expression core, assignment, if/else, literals, self-field access | **DELIVERED** (`75f7304`) |
| **B** | create/constructor resolution, dict membership, singletons, foreach | **DELIVERED** (`75f7304`, `6e29a7d`) |
| **C** | method-call dispatch, loops, iterator protocol, delete | **PARTIAL** — self/owner/bare same-class dispatch + foreach (seqs and `Cls.instances`) shipped; cross-class receivers, `while`, iterator `.next`/`createIterator`, `delete` remain |
| **D** | corpus coverage gate | jvsummit past target; dealer/anylist/jadestudio below — see the table |

**The compile gate is the proof:** the scaffold's `comptime` import of
`engine_stubs.generated.zig` makes every translated body type-check at
build time. `apps/xlate-demo` (zom-orb-conversion) — a jvsummit
scaffold with translated bodies — builds and passes its tests.

### Coverage (domain-class statements, `zom-convert translate`)

| App | Statements | Translated | Coverage | Methods fully translated |
| --- | --- | --- | --- | --- |
| JVSummit | 155 | 122 | **78%** | 6/21 |
| AnyList | 123 | 70 | 56% | 1/25 |
| Dealer | 623 | 330 | 52% | 8/62 |
| JadeStudio (merged) | 34 | 11 | 32% | 0/9 |

Phase D target: **≥70% of domain statements per app, zero failed
compiles**; jvsummit is there. The mini fixture pins a full toggle
translation (`ContentState.toggleWatching`; IR hash
`83361133c6e6b1ba`).

## Why it's tractable

- The corpus census: **249 bodies**, median **231 chars** (max 4.8KB —
  one giant XML parser). ~8 statement forms; a small expression
  grammar.
- The four hand ports are a **semantic oracle**: the same bodies,
  human-translated (jvsummit's `toggleUpvote`, dealer's `createFelt`,
  anylist's engine fns).
- Everything a body touches — classes, fields, dicts-as-relationships,
  singletons, constructors — is already in the IR and already emitted
  correctly as models. Translation is the last mile.

## Scope and non-goals

**In scope:** methods on DOMAIN classes (the classes the converter
emits). **Out of scope, permanently:** route/web bodies
(`render`/`bind`/`addHtmlTemplate`/`sessionData` — re-architected
into orbkit handlers), TAF framework internals, the XML parsers
(replaced by Zig parsing in every hand port).

## The corpus grammar (from the census)

Statements: assignment (`x := e`), `if e then / else / endif`,
`foreach v in coll do ... endforeach`, `for ... endfor`,
`while ... do ... endwhile`, `beginTransaction` / `commitTransaction`,
`exclusiveLock(e)` + `epilog unlock(e)`, `create Cls(args) persistent`,
`delete obj`, `return e`, `write`/`writeln`, `break`, method calls.

Expressions: property chains (`self.field`, `app.modelController.dict`,
`user.allLikedMessages`), literals (String/Integer/Boolean/null),
comparisons (`=`, `<>`, `<`, `<=`, `>`, `>=`), `and/or/not`, string
concat `&`, arithmetic `+ - *`, `.size`, `.includes(e)`, `.add(e)`,
`.remove(e)`, `.clear`, `Cls.firstInstance`, `Cls.lastInstance`,
`Cls.instances`, `Cls.CONST`, schema-level consts, `.next` (iterator
step), `createIterator`.

## Mapping rules (the contract, as delivered)

1. **Method shape**: `pub fn <class>_<method>(tx, self: Ref(Cls),
   params...)`. Domain-class params are `Ref(Cls)` VALUES (JADE object
   refs are reference-semantics); `io` pointerizes only scalars.
2. **Transactions**: `beginTransaction`/`commitTransaction` map to
   comments — the CALLER owns the zom transaction (the route
   handler's tx). Nested/independent txn semantics are a documented
   divergence.
3. **exclusiveLock + epilog unlock**: comment (zom transactions
   serialize writes; the JADE lock protocol is subsumed).
4. **`self.updateObjectEdition(self)`** and edition bookkeeping: no-op
   comment (zom tracks editions automatically).
5. **Dict membership** (`d.add(x)` / `d.remove(x)` / `d.includes(x)` /
   `d.clear` / `d.size`): lowered through the converter's accessor
   table — owned-seq dicts (and Array refs) → the generated
   `<refName>(tx, owner)` accessor + the `xlateSeq*` helpers emitted in
   the engine prelude; member-key-mapped and where-dicts → TODO (their
   shapes are hand-chosen).
6. **`create Cls(args) persistent`**: arg→field mapping resolved from
   Cls's own `create` body (its `self.x := param` assignments,
   positional) → `tx.create(models.Cls, .{...})`. Parenless creates
   work too.
7. **Singletons**: `Cls.firstInstance` → the generated `getCls(tx)`
   helper; `app.modelController` → `models.ensureRoot(tx)`.
   `Cls.instances` → the all-iterator slice (foreach emits a plain
   `for` loop).
8. **Null discipline**: JADE refs are nullable; Zig `?Ref(C)`.
   Unwrapping a nullable local mid-chain emits
   `(x orelse return error.JadeNull)` — an explicit runtime error over
   JADE's silent null propagation (documented divergence).
9. **String concat `&`**: TODO in the shipped phases — needs allocator
   threading through generated fns (Phase A+).
10. **Untranslatable statement** → `// TODO(xlate:<reason>): <source
    line>` — the function still compiles (zero-value returns when the
    body has none). Coverage is measured per statement, not per
    function.
11. **Method dispatch**: `self.m(...)` → `try <class>_<m>(tx, self,
    ...)`; `owner.m(...)` (typed base) → the owner class's engine fn;
    bare `m(...)` dispatches same-class only — cross-class implicit
    receivers are TODO (unsound to emit without the receiver).

## Tooling

- `tools/convert/xlate.zig` — the translator (tokenizer,
  recursive-descent expression parser, statement emitter,
  per-statement fallbacks with reasons).
- `zom-convert translate <schemas...> [--report p]` — per-method
  coverage table + a TODO-reason histogram (drives what to build
  next). `--dump Class.method` prints the raw JADE beside the
  translated Zig.
- The scaffold (`scaffold` mode) emits TRANSLATED bodies into
  `engine_stubs.generated.zig` (with the `xlateSeq*` helper prelude);
  the comptime import in main.zig makes compilation the gate.

## Validation

- Every translated body compiles (the comptime import; dogfooded by
  `apps/xlate-demo`).
- Oracle spot-checks: the pinned mini-fixture toggle covers the full
  loop (vars typing, txn comments, membership via accessors, returns);
  the corpus spot-checks happen in review (hand ports chose different
  structures — semantic shape, not byte equality).
- The gate (`zom/scripts/gate.sh`) stays green; corpus emission stays
  byte-stable (bodies flow only into scaffold/engine output, never
  models.zig).

## Remaining work (Phase C rest + D)

1. `while` loops + the JADE iterator protocol (`.next`,
   `createIterator` — dealer's card streams).
2. `delete obj` → `tx.delete` with cascade notes.
3. String concat `&` via allocator threading (Phase A+).
4. Cross-class receivers where derivable (first-arg-of-owner-type
   heuristic) — else permanent TODO.
5. Push dealer (52%) and anylist (56%) past 70%: dealer's residue is
   the iterator protocol; anylist's is concat + a few framework
   calls.
6. jadestudio (32%): small body count — the TAF `onCreate`/
   `setCommonProperties` pairs need param-forwarding through the
   constructor chain (rule 6's parent resolution).

## Divergences (documented, deliberate)

- Transactions: caller-owned (rule 2).
- Null unwraps: explicit `error.JadeNull` over silent propagation.
- Exception paths (`Error(...)`, signal/exception blocks): TODO(xlate)
  — revisit only if the corpus needs them.
