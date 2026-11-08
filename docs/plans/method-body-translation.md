# Method-body translation (JADE → Zig)

The last converter frontier: translate the JADE method bodies
(typeSources) into Zig engine-function bodies against the generated
models, replacing the P2 TODO stubs.

## Status

| Phase | Scope | State |
| --- | --- | --- |
| **A** | expression core, assignment, if/else, literals, self-field access | **DELIVERED** (`75f7304`) |
| **B** | create/constructor resolution, dict membership, singletons, foreach | **DELIVERED** (`75f7304`, `6e29a7d`) |
| **C** | method-call dispatch, loops, iterator protocol, delete, switch | **DELIVERED** (`7fe68f1`) |
| **D** | corpus coverage gate | **DONE for the convertible corpus** — jvsummit 74%, anylist 77%, dealer 74% (target ≥70%), zero failed compiles; jadestudio 29% (then) |
| **E** | TAF hook params as prelude structs (`inheritMethod`, implicit self-field writes), ref-field method dispatch (`self.myFelt.bet(...)`) | **DELIVERED** — jadestudio 29→82%, dealer 74→76% |

**The compile gate is real and green**: scaffolded `main.zig` and
`tests.zig` reference every engine fn (a comptime walk of the module's
declarations), so every translated body type-checks on every build.
All four gate apps live in the conversion repo —
`apps/xlate-demo` (jvsummit), `apps/xlate-dealer`,
`apps/xlate-anylist`, `apps/xlate-jadestudio` — each builds and
passes `zig build test`.

### Coverage (domain-class statements, `zom-convert translate`)

| App | Statements | Translated | Coverage | Methods fully translated |
| --- | --- | --- | --- | --- |
| JVSummit | 152 | 138 | **90%** | 15/21 |
| AnyList | 103 | 100 | **97%** | 23/25 |
| Dealer | 597 | 570 | **95%** | 54/62 |
| JadeStudio (merged) | 34 | 33 | **97%** | 8/9 |

(AnyList's statement total shrank 116→103: get/set MAPPING methods
over virtual Decimal attrs are subsumed whole by the computed helpers
and count 1/1.)

**Jadestudio's TAF hooks translate (Phase E)**: the TA classes
(`AlbumTA`/`PhotoTA`/`UserTA`, role `.transient`) materialize as
plain Zig STRUCTS in the engine prelude (scaffold `emitTaStructs`:
param-driven, scalar attrs + domain refs, VERBATIM field names;
framework state on `TAFPersistentTA` deliberately unmodeled), hook
params carry them by value, `inheritMethod` no-ops (the TAF chain
base is framework state zom subsumes), and implicit self-field
writes (`email := pTA.email`) emit `tx.set(self, ...)`. What remains
honestly TODO on jadestudio: `pTA.photo.base64Encode` (scalar-method
chain), `app.*` route glue, and `photos.size`/`photos.at(i)` on
owned-seq fields (getFirstPhotoGuid). **The TAF orchestration engine
(~70 methods: doCreate/persistEntity/lockForCreate/checkEdition)
stays a permanent non-goal** — the controllers' `create XTA →
persistEntity` blocks map to direct `tx.create` route glue (the hand
port's shape), and zom's transactions/conflicts subsume the
framework's job.

### What Phase C delivered (and the bugs the real gate flushed)

Making the gate real exposed that the previous "compile proof" was
hollow — the generated app never imported the stubs file, and the
emitted bodies had never compiled. The fixes, all in `7fe68f1`:

- **vars parsing**: multi-line blocks survive past the first decl;
  `:=` accepts binary RHS; identifiers stay verbatim (snake-casing
  renamed loop vars out of existence).
- **block-stack discipline**: every opener (if/foreach/while/switch)
  pushes; closers mirror what actually opened. Statements inside
  failed blocks comment out — a mid-block `return` can no longer
  strand trailing statements as unreachable.
- **new forms**: `switch` (int labels + class/schema consts;
  no-default switches get `else => {}`), `while`/`endwhile`,
  `elseif`, numeric `foreach i in a to b [reversed]` (+ compound
  `+=` assignment), `delete obj`, multi-line `if` conditions,
  `self.CONST`, implicit self-field bases.
- **iterator protocol**: `XlateIter` prelude type (next/back with
  JADE cursor semantics, startAtObject/startAtIndex);
  `iter := coll.createIterator()` binds a real var;
  `iter.next(var)` works in condition position (labeled block).
- **epilog = finally**: JADE epilog sections translate to `defer`
  (with `try` rewritten to `catch {}`).
- **collections**: `.first/.last/.size()/.size64()/.removeAt(i)/[i]`
  read + indexed write via accessors and prelude helpers.
- **dispatch**: cross-class receivers through ref chains; dispatches
  verify the method exists; non-void statement results discarded;
  the self-dispatch no longer shadows `self.<ref>.<method>`.
- **typing fidelity**: string equality via `std.mem.eql`; concat `&`
  via allocator threading (every engine fn takes `alloc`);
  `.String` conversions; explicit error sets (`zom.Error ||
  error{JadeNull}`) so mutually recursive methods compile;
  emitted-name fidelity (`zigFieldName` mirrors the emitter:
  refFieldName, skipped refs, computed attrs, controller→root);
  `dictAccessor` is decisions-authoritative (translate mode runs the
  emission pass to populate decisions); `Cls.instances` only when
  the class has a root-owned extent; foreach loop vars that persist
  past the loop bind a mutable wrapper var.

## Mapping rules (the contract, as delivered)

1. **Method shape**: `pub fn <class>_<method>(tx, self:
   Ref(models.Cls), alloc: std.mem.Allocator, params...)`. Domain
   params are `Ref(models.Cls)` VALUES; io scalars are pointers
   (reads/writes through `name.*`). Returns `(zom.Error ||
   error{JadeNull})!T` (explicit — recursion); `?Ref(models.Cls)`
   when the body returns null.
2. **Transactions**: `beginTransaction`/`commitTransaction` map to
   comments — the CALLER owns the zom transaction. **Epilog sections
   are finally blocks** → `defer`.
3. **exclusiveLock + epilog unlock**: comment (zom transactions
   serialize writes).
4. **`updateObjectEdition`/`touch`** on any receiver: no-op comment.
5. **Dict membership**: only DUPLICATES-dict owned seqs (the
   emitter's own "owned seq" decision is authoritative) and Array
   refs get the accessor + `xlateSeq*` helpers. Member-key-mapped,
   where-dicts, unkeyed navigation-sugar dicts → TODO (hand-chosen
   shapes — the mini-fixture pin asserts this honestly now).
6. **`create Cls(args) persistent`**: arg→field mapping from Cls's
   own create body, counting ONLY `self.x := <param>` assignments
   (computed defaults are not forwarded). Bare `create var
   persistent` infers the class from the variable's type and
   rebinds it.
7. **Singletons**: `Cls.firstInstance`/`lastInstance` → `models.getCls`
   (long chains rebase); the controller → `models.ensureRoot(tx)`;
   `Cls.instances` → the all-iterator slice (only with a root-owned
   extent).
8. **Null discipline**: nullable reads are `.opt`/`.ref_opt` kinds —
   raw for null-checks and optional assignments, unwrapped
   (`orelse return error.JadeNull`) at argument/value sites. Null
   comparisons on non-optional values TODO honestly. Ref equality
   via `xlateRefEq` (identity by serial).
9. **String concat `&`**: `xlateCat(alloc, ...)` with int operands
   through `xlateIntStr` (covers `.String` conversions).
10. **Untranslatable statement** → `// TODO(xlate:<reason>): <source
    line>` — the function still compiles (zero-value returns when
    the body has none). Coverage is measured per statement.
11. **Method dispatch**: `self.m(...)` → engine fn (verified
    declared); `owner.m(...)` through ref chains → the owner's
    engine fn; bare `m(...)` same-class only.

## Tooling

- `tools/convert/xlate.zig` — the translator (tokenizer,
  recursive-descent expression parser with XExpr kinds, statement
  emitter with block-stack discipline, per-statement fallbacks).
- `zom-convert translate <schemas...> [--report p]` — per-method
  coverage + TODO-reason histogram (runs the emission pass first so
  the emitter's decisions are available). `--dump Class.method`
  prints the raw JADE beside the translated Zig.
- The scaffold emits TRANSLATED bodies into
  `engine_stubs.generated.zig` (with the `xlateSeq*`/`XlateIter`
  helper prelude); the comptime declaration walk in main.zig AND
  tests.zig makes compilation the gate.

## Validation

- Every translated body compiles — the REAL gate, dogfooded by all
  four `apps/xlate-*` (build + test green).
- `zig/scripts/gate.sh` green: zom Debug+ReleaseSafe, demo, corpus
  5/5 byte-identical, parity 5/5.
- The mini fixture pins the honest member-key-dict toggle shape
  (rule 5); corpus emission stays byte-stable (bodies flow only into
  scaffold/engine output, never models.zig).

## Remaining known gaps (all honest TODOs, hand-fill sites)

- Where-filtered foreach SHIPPED (inverse-scan + inline predicate);
  JADE timers SHIPPED (orbkit.timers wheel + xlateBeginTimer/
  EndTimer prelude); app.generateUuid → xlateUuid (orbkit.uuidV4);
  setPropertyValue("literal") resolves at translate time.
  Remaining honest TODOs, hand-fill sites: `Orb@sessionData` (session
  context is route-layer, orbkit.Sessions), `Orb@bind` (SSE hub is
  route-layer, orbkit.sse), `HandEvaluator`-style schema utilities
  taking arrays (the glue's array shape is hand-chosen), method-local
  `constants` sections, member-key dict locals (`.purge`), and
  jadestudio's TAF orchestration engine (permanent non-goal, above).
