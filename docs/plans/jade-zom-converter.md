# JADE → zom converter — surface map & phased plan

Status: P0 DELIVERED; P1 COMPLETE THROUGH S4.4 (S4.1 owned
collections, S4.2 compound member keys, S4.3 blessed scalars, S4.4 seq
in-place ops — design docs docs/plans/s4-*.md). Remaining P1: S4.5
convention doc, generative-tester oracle extension, dealer/jvsummit
regeneration.
Spans two repos: the
converter tool lives in zom itself (`tools/convert/` — decided
2026-11, see Open decisions); the runtime surface items land in zom
per AGENTS extension procedure.

## Goal

Mechanize ~70% of a JADE/Orb app port: parse the schema, emit the full
composable scaffold (models, collections, roots, route table, web
wiring, test skeletons, README mapping table) plus typed method stubs.
Method BODIES stay hand-written (translating Jade source is a Jade
compiler, not a converter — out of scope).

## Non-goals

- No Jade-language method translation (stubs only, with the original
  signature in a doc comment).
- No runtime/dynamic class registration in zom (`registerDynamicClass`)
  — codegen onto comptime structs keeps type safety where hand-written
  engine code lives anyway; the four golden ports prove the shape.
- No .ddx-driven config conversion beyond a documented checklist
  (.ddx is XML app metadata: pipes, web settings — 102 lines for
  AnyList, read once, mostly ignored).

## Existing assets (all local, all reusable)

| Asset | Where | Role |
| --- | --- | --- |
| JADE source corpus (5 .scm) | `~/repos/JADE-Orb-Examples` | parser test inputs |
| Hand-ported golden set (4 apps) | `~/repos/zom-orb-conversion/apps/*` | golden-diff targets (deliberately kept diffable) |
| orbkit (binder/sessions/SSE/assets) | `zom-orb-conversion/orbkit` | emitted-code target library |
| Mapping tables (skill + 4 READMEs) | `jade-to-zom` skill | seed of the executable mapping table |
| zom 0.5.1 | `~/repos/zom` | runtime target (auto_ids, member_key, auto_increment, allInstances, roots, freeze, dynamic props, raw ops) |
| jom | `~/repos/jom` | zom's predecessor — reference only, not used |

## S1 — Source surface: the .scm grammar (measured across the corpus)

Sections and observed counts (5 files: AnyList, DealerApp, JvsCut,
JadeStudioModel, JadeStudioOrb):

| Section | Count | Converter use |
| --- | --- | --- |
| `typeHeaders` | 5 | class list, subclassOf chains, modifiers (`transient`, `sharedTransientAllowed`, `loadFactor`) |
| `attributeDefinitions` | 69 | fields: `Integer`, `Integer64`, `Decimal`, `Boolean`, `StringUtf8[N]` (sized!), `Binary` (blob), `Character`, `Date`, `Time`, `Timestamp`; modifiers `protected`/`keepLatest` |
| `referenceDefinitions` | 56 | refs incl. `explicitInverse` dictionary-typed refs |
| `jadeMethodDefinitions` | 141 | method SIGNATURES (+ `updating` marker) → stub inventory |
| `constantDefinitions` | 15 (+1 nested) | `pub const` on structs |
| `memberKeyDefinitions` | 4 | dictionaries: key exprs incl. compound |
| `inverseDefinitions` | 4 | explicit inverse wiring |
| `membershipDefinitions` | 5 | Array/collection classes |
| `importedPackageDefinitions` (+nested) | 4 | Orb interfaces (`IOrbRoute`, `IOrbTemplate`, …) → route/template table extraction |
| `localeDefinitions` / `translatableStringDefinitions` | 5 / 1 | JadeStudio i18n — pass-through or ignore (decide per app) |
| `databaseDefinitions`/`databaseFileDefinitions`/`classMapDefinitions` | 5 each | IGNORE (storage layout) |
| `externalMethodDefinitions` | 1 | flag + stub |
| `.ddx` sidecars | 3 | XML app metadata — pipe/port check only |

KEY DISCOVERY: **routes are schema classes** — `RouteBrowse subclassOf
Routes` implementing `IOrbRoute`, one class per route. The route table
is therefore EXTRACTABLE from schema + method sources, not hand-derived.

## S2 — IR surface (`convert/ir.zig`, also dumpable as JSON)

```text
Schema {
  classes: []Class { name, parent, modifiers, is_transient,
                     attributes: []Attr { name, jade_type, optional },
                     refs: []Ref { name, target, explicit_inverse },
                     constants: []Const, methods: []MethodSig }
  dicts: []Dict { name, owner, elem_class, key_expr | key_fields, unique }
  arrays: []Array { name, elem_class, ordered }
  roots: []Root { name, class }            // firstInstance singletons
  routes: []Route { class, url_pattern, verb }   // from IOrbRoute impls
  map_table: []MappingRow                  // the executable mapping table
}
```

The mapping table becomes DATA (jade_type → zom kind → note), versioned
(`ir_version`), and emitted into each app's README. Round-trip test:
parse → IR → dump → parse → equal.

## S3 — Codegen surface (per app, emitted into the existing scaffold)

1. `models.zig` — auto_ids structs, relationships (`.on_delete` from
   JADE semantics), `.member_key`, `.auto_increment`, constants as
   `pub const`, seq/dict accessor helpers (until S4.1 lands).
2. `engine.zig` — tx-first stubs per `jadeMethodDefinitions` entry:
   original signature + `updating` marker in the doc comment, TODO body.
3. `main.zig` — orbkit Server wiring, route table (from S2), sessions,
   `@embedFile` asset table.
4. `src/web/` — templates copied VERBATIM (Orb directive syntax intact),
   `orb-script.js`.
5. `engine_test.zig` + `tests.zig` skeletons.
6. `README.md` — generated mapping table + divergences section.

## S4 — zom runtime surface (ranked by golden-diff reduction)

Each lands per AGENTS extension procedure: schema_ddl (both generated
DDLs come free) → transaction layer → events → tests → remote.

1. **Collection-valued properties** (zom_issues #2): `cards:
   SeqRef(Card)` / `DictRef` as a first-class owned property —
   codec kind, staging, commit-time ownership/cascade integration,
   member-propagation, remote op. Replaces the `*_seq: i64` +
   `collectionFromSerial` indirection (5× per app). Deepest change:
   interacts with the ownership planner (commit.zig); design doc first.
2. **Compound member keys**: `.member_key = .{ .fields = &.{.user,
   .content} }` — multi-field keys encode canonically (order fixed,
   length-framed). Removes engine-scan enforcement.
3. **Blessed scalar kinds**: `Decimal` (scaled i64 + per-property scale
   table), `Date`/`Time`/`Timestamp` (epoch i64 ms + helpers), `Blob`
   ([]const u8 is already it — document). Codec-native property kinds +
   protocol + DynamicValueKind; ONE mapping blessed for all ports.
4. **Seq in-place ops** (zom_issues #1): `seqSetAt`/`seqInsertAt`/
   `seqSwap` without full-delta quadratic cost; dealer's
   rebuild-shuffle workaround becomes the fallback pattern.
5. **Method registry convention**: a typed `zom.MethodTable` shape so
   generated remote-method stubs are uniform (server face exists:
   `executeMethod`).
6. **(Optional) import helpers**: two-phase loader (create with null
   refs → `updateRaw` to wire), OID→serial mapping dict convention,
   `primeAutoIdCounter` already exists.

## S5 — orbkit surface (mostly complete)

Exists: binder (`@@`/`%%`/`$$`), sessions, LiveHub SSE (silent initial
sync, per-sub tick), assets, router (`:param`).
Gaps: none blocking; the converter just emits registrations against it.

## S6 — Verification surface (the acceptance harness)

- **Golden-diff**: converter output vs the four hand ports' `models.zig`
  (then routes, then full trees). Bar, per app (decided 2026-11):
  - **AnyList: zero-diff convergence.** The hand port's generated files
    are REPLACED by converter output once the diff is clean, and stay
    generated from then on — AnyList is the executable spec of the
    mapping table.
  - DealerApp, JvsCut, JadeStudio: every divergence must be either a
    documented mapping decision or a zom gap ticket (S4 work item).
  Run via the opt-in convert step (`--golden ~/repos/zom-orb-conversion/apps`).
- Per-app: `zig build test` + ReleaseSafe, `zig build`, curl smoke of
  the full user flow, SSE probe (`curl -N`), restart persistence.
- Corpus regression: all 5 .scm files parse to stable IR (hash-pinned),
  via the opt-in convert step against `--corpus ~/repos/JADE-Orb-Examples`;
  unit tests use vendored fixtures only.

## S7 — Data/seed surface (reshaped by .ddx finding)

`.ddx` is config, not data; the example apps seed via CODE
(`instances.purge` + init methods in typeSources). So: no bulk-import
format to support. The converter emits a `seed.zig` skeleton mirroring
each JADE seed method (stub, hand-filled), and S4.6 is optional.

## Phases

**P0 — Executable mapping table (no zom changes). DELIVERED.**
  .scm parser for the corpus grammar (S1) → IR (S2) → models.zig +
  accessor codegen (S3.1) → golden-diff report. Tool: `tools/convert/`
  (executable `zom-convert`, `zig build convert`); modes `parse` / `emit`
  / `diff` / `corpus`.

  Cross-repo discipline (consequence of the zom home): corpus and
  golden-set paths are CLI args (`--corpus`, `--golden`, `--out`),
  never hardcoded siblings. `zig build test` stays self-contained —
  parser/IR/round-trip unit tests run against small .scm fixtures
  vendored under `tools/convert/testdata/`; the full 5-file hash-pinned
  corpus regression and the golden diff run via the explicit convert
  step against the real repos (opt-in, not part of the default suite):

  ```sh
  zig build convert-run -- corpus ~/repos/JADE-Orb-Examples \
      --golden-root ~/repos/zom-orb-conversion/apps --out <dir>
  ```

  Corpus hash baseline (FNV-1a over canonical IR JSON; re-pin
  CONSCIOUSLY on grammar/IR change — the mini fixture's hash is pinned
  in `tools/convert/tests.zig`; hashes moved post-S4.1 because the
  canonical JSON escaping became correct). *AnyList is now 100% BY
  CONSTRUCTION — the golden file IS converter output (the convergence
  milestone: app builds, suite green, curl+SSE smoke + restart
  persistence pass). Convergence changes beyond regeneration, all
  app-side: const renames (`content_type_movie`,
  `content_state_status_*`), `stateFor`→`contentStateByContentAndUser`
  (arg order: content first),
  `statesByStatus`→`contentStatesByStatus`, uniform-optional refs
  (unwrap `?Ref` at render sites), and the password hash stored as
  `salt$hash` inside the single generated `password` field
  (hash-at-rest preserved; field count is cosmetic). The where-ref
  GROUPING bug (four refs emitting duplicate helpers) was found by
  this convergence and fixed in the converter. **Dealer is the second
  convergence: `models.zig` is byte-identical to converter output, the
  engine suite is green, and the live smoke (startgame → bet → fold →
  SSE felt) passes on the regenerated models.** Its regeneration added
  three converter features: `X.firstInstance` singletons emit
  named-root `getX` helpers (schema-observable from method sources);
  member-key emission checks KEY ELIGIBILITY (blessed scalars like
  TimeStamp are not key material — Felt's timestamp-keyed dict degrades
  to the all-iterator with a note); and a `--overlay` file splices
  app-owned port-added fields (Dealer's `deadline_ms`/`current_turn`)
  verbatim at regeneration. Port-added consts and field defaults
  stayed app-side ON PURPOSE (they are game rules, not schema state:
  `max_seats`, blinds, `starting_stack`, `turn_timer_ms` live in
  `engine/game.zig`; creation sets `game_state`/`stack` explicitly —
  the README's regeneration section documents every rename). Dealer
  call sites now use generated names (`community_cards`,
  `players_called/folded`, class-prefixed consts;
  `createFelt`/`seatList`/seq helpers relocated to the engine).
  JVSummit/JadeStudio drop at their regenerations (Array-owned
  `?SeqRef(T)` fields now emit — S4.1 follow-up), then S4.2 compound
  keys. **JVSummit is the third convergence (byte-identical, 7/7
  engine tests, full HTTP smoke: login → agenda (15 items) → chat →
  upvote → SSE).** Its regeneration drove five more converter rules,
  each a discovered JADE idiom: (1) blessed-scalar-keyed controller
  dicts emit SORTED helpers (mkIter + sort by key — the dict's
  iteration order is the app contract; `agendaByTime` →
  `agendaItemByTimeDictionarySorted`); (2) dictionary-TYPED references
  on domain classes are JADE's set/ordered-set idiom — they emit owned
  `?SeqRef` fields (allMessages, allLikingUsers, allSavingUsers;
  `manual peerOf` peers stay app-maintained as in JADE); (3) a
  controller dict whose key ≠ the root member-key field emits a SCAN
  helper (chatroomsById scans; chatroomsByName mkGets — only the
  member-key field can mkGet); (4) the JADE sequential-id conventions
  (`<Class>.lastInstance.id + 1` in create, or the exclusiveLock +
  `last.id + 1` dict-last variant) map to zom `auto_increment` —
  without it populate's default-id creates collide on the member key
  (duplicate_key with key 0); (5) array/time-dict accessor names are
  camel (allMessages) matching the mkGet helpers. App side: jvsummit's
  logic helpers moved to `engine.zig` (chatMessages/upvoters/
  ratingByUser/time utils), schema-faithful field names (speaker_*,
  agenda_title, user_account on RatingInfo), and Time/TimeStamp
  blessed scalars wrap at call sites (`.{ .millis = ... }`). Remaining:
  JadeStudio ×2 — **scoped as the next arc: the multi-schema case**.
  The hand models merge JadeStudioModelSchema (TAF framework + 4
  domain classes: User, Album, Photo + JadeStudioRootObject) and
  JadeStudioOrbSchema (routes + Controller/HomeController — the
  controller there is `HomeController`, NOT `ModelController`).
  **DELIVERED (docs/plans/multi-schema-emit.md): the corpus is 5/5** —
  jadestudio's models are byte-identical to the MERGED
  ModelSchema+OrbSchema emit. The arc landed four features: F1 TAF
  rescue (domain classes under TAFPersistent, guid materialized,
  locks dropped), F2 controller generalization (bare singleton
  owning keyed dicts becomes the synthetic Root), F3 domain-owned
  dicts become member keys on elem-to-owner relationships
  (User.albumByName to Album.user keyed name, unique per user — the
  JADE idiom the other apps never exercised), F4 IR merge
  (framework shadows dedupe, domain collisions hard-error). Two
  corpus-stability rules found on the way: where-filtered and
  single-REF-keyed/unkeyed dict refs are navigation sugar (scan
  helpers / elem inverse, no collection field), and
  controller_owned never suppresses a DOMAIN owner's own collection
  ref (Deck.allCards). The unreferenced Orb web Controller (Binary
  chrome) drops as the web layer. Corpus runner: per-app overlays +
  the merged_goldens pairing.

  | scm | ir hash | classes | routes | first golden diff |
  | --- | --- | --- | --- | --- |
  | AnyListSchema | `e777e9b13ec8fb82` | 59 | 18 | 36% (+97/−151)* |
  | DealerSchema | `e35fec031221d487` | 54 | 6 | 17% (+200/−122) |
  | JvsCutSchema | `46501fcbfd740026` | 80 | 17 | 25% (+194/−168) |
  | JadeStudioModelSchema | `8f490be00877c13d` | 49 | 0 | 6% (+136/−15) |
  | JadeStudioOrbSchema | `a1f54981ca0be01e` | 35 | 11 | 13% (+123/−27) |

  First-diff friction (quantified; feeds P1 sizing):
  - naming conventions: uniform `<class>_<const>` prefixes vs the hand
    ports' ad-hoc names (`type_movie` vs `content_type_movie`), helper
    names (`statesByStatus` vs `contentStatesByStatus`) — pure renames.
  - AnyList structural residue: hand-port security fixup
    (password_hash+salt — kept by design, documented divergence),
    field-order differences, const-derived field defaults.
  - Dealer/JVSummit/JadeStudio: Array classes (S4.1) and compound/
    ref-keyed dicts (S4.2) dominate — exactly the P1 order.
  - Grammar surprises handled by the parser (all found by fail-loud):
    `setModifiedTimeStamp` noise at every nesting level (JVSummit),
    `@"…"` verbatim strings, typed + directed member-key expressions
    (`name Latin1;`, `rank descending;`), top-level `constantDefinitions`
    with `categoryDefinition` groups (TAF tables, negative values),
    `externalMethodSources` inside typeSources, `//` comments in method
    bodies (containing quotes/apostrophes), `input`/`output` param
    directions, `final`/`persistentAllowed` typeHeaders modifiers.
  - Key semantic find: dyna-dict membership is AUTHORITATIVE in the
    `create` method body (`self.setMembership(X)`), NOT in
    membershipDefinitions (which says `of Object`); the parser harvests
    it from typeSources.

  Known P0 gap (deliberate): IR JSON dump exists (canonical, hash-
  pinned) but the dump→load leg of the round-trip is not implemented —
  no P0 consumer; add the loader when P2 README gen needs it.

**P1 — zom surface, in golden-diff order.** S4.3 landed as blessed
scalar kinds (`zom.Decimal`, `zom.Date`/`Time`/`TimeStamp`; codec tags
7-10, dynamic kinds 6-9, protocol v4; T-38 suite; converter rows emit
alias types with `.{}` defaults; mini fixture pins the emission). S4.4
landed as `seqSetAt`/`seqSwap` (+ raw + wire ops 38/39; T-39 suite).
Original order below: S4.1 → S4.2 → S4.3 → S4.4
  (+ S4.5 convention doc). Each independently shippable; each reduces
  the golden diff. Regenerate + re-diff after every landing.

**P2 — Full scaffold:** engine stubs (S3.2), routes + main + assets
  (S3.3/4), test skeletons, README gen. Golden target: regenerating an
  app from source compiles and passes its engine tests modulo
  method-body TODOs.

**P3 — Seed skeletons + parity harness** (S7, S6 scripts): seed.zig
  stubs, scripted smoke/SSE/restart bar, CI wiring.

## Risks / unknowns

- .scm grammar beyond the corpus: 5 files prove the example surface,
  not JADE's (translatableStrings, externals already appear once each).
  Parser must fail LOUD on unknown constructs (never skip silently).
- `StringUtf8[N]` sized strings: length cap enforcement belongs in the
  generated engine or as a blessed attribute kind — decide in P0.
- S4.1 touches the ownership planner + certifier both directions —
  budget a design doc + generative-tester oracle extension.
- Upstream JADE-Orb-Examples is a live repo: pin a commit.

## Open decisions

1. RESOLVED (2026-11): converter lives in **zom `tools/convert/`**,
   versioned and released with the runtime it targets. Consequence:
   cross-repo inputs are parameters, not paths (see P0); the golden set
   and orbkit stay in `zom-orb-conversion` untouched.
2. RESOLVED (2026-11): **converge AnyList** — zero-diff bar; converter
   output becomes the hand port's generated files and stays in sync.
   The other three keep documented divergences (mapping decision or
   zom gap ticket).
3. OPEN: sized strings + Decimal scale: engine-enforced vs codec-native —
   decide with P0 evidence.
