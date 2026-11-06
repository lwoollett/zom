# Multi-schema emit + domain-owned dictionaries (JadeStudio arc)

**Status: DELIVERED.** The corpus is 5/5 — all four apps
(anylist, dealer, jvsummit, jadestudio) are byte-identical to
converter output, Debug + ReleaseSafe suites green, live smokes pass
(jadestudio: login → albums → album-view → seeded image bytes via the
guid member key). The corpus runner applies per-app overlays
(`<app>/convert.overlay`) and the F4 merge pairing
(`merged_goldens` table).

## The four features (each independently shippable, in this order)

### F1 — TAF rescue

JadeStudio's domain classes subclass `TAFPersistent` (JADE's
transaction-agent framework IS its persistence layer; the hand port
replaced it with zom transactions wholesale). Current `roleOf` bins
every TAF-rooted class as `.taf` → **zero domain classes emitted**.

Rule: a TAF-rooted class with **own domain content** (attrs or refs
beyond the framework fields) is `.domain`. The framework's own classes
(`TAFPersistent` itself, `TAFPersistentTA`, `*TA` transients) stay
dropped.

Field policy on rescued classes:
- `guid` (String[39]) — kept as a plain field (the app assigns; the
  hand port generates it via `orbkit.shortId`).
- `lockedByProcessId` / `lockedTimeStamp` — dropped with a decision
  note (TAF soft-locking machinery; zom transactions subsume it).

### F2 — Controller generalization

Current detection: parent `Controllers`/`ControllerClasses` + owns a
dict. JadeStudio's singleton `JadeStudioRootObject` (parent
TAFPersistent, holds `userByEmail: UserByEmailMKD`, referenced by
`User.myRoot` `explicitEmbeddedInverse`) is the same shape.

Rule: any non-domain class that (a) owns keyed-dictionary refs, (b)
has no domain attrs of its own, and (c) is referenced by domain
classes as an embedded inverse (`myRoot`/`myController`) plays the
controller: it becomes the synthetic Root.

### F3 — Domain-owned dictionaries → per-owner relationship member keys

The JADE idiom the other three apps didn't exercise: dictionaries
owned by DOMAIN classes, not controllers:

```
User {
  albumByName: AlbumByName   explicitInverse;   // MKD of Album, keyed name
  photoByGuid: PhotoByGUID   explicitInverse;   // MKD of Photo, keyed guid
}
AlbumByName completeDefinition ( name Latin1; )
```

The hand port's mapping is the zom-native one (and predates it):

```zig
Album: .relationships = .{
    .user = .{
        .on_delete = .cascade,
        .member_key = .{ .field = .name, .unique = true },  // per-user!
    },
}
```

i.e. a dict owned by class O over elem E keyed by field K → the
E→O relationship carries `member_key = .{ .field = K, .unique = <not
duplicatesAllowed> }`. This is strictly stronger than the synthetic
Root pattern (which is the O = controller special case) and uses the
long-shipped zom member-key-on-any-relationship surface.

Accessors: `mkGet(owner, E, .<rel>, key)` / `mkIter(owner, E, .<rel>)`
helpers named after the DICT (`albumByNameDictionary`) — same
conventions as the controller-owned case (scan fallback when the key
isn't the member-key field; sorted helper for blessed-scalar keys).

### F4 — Multi-schema merge

JadeStudio's app merges `JadeStudioModelSchema` (TAF + domain) and
`JadeStudioOrbSchema` (routes + `Controller`/`HomeController` web
controllers). CLI: `emit a.scm b.scm --out x.zig` (multiple positional
schemas).

Merge semantics (IR level, before Analysis):
- classes/routes/templates/virtualDirs/sources/inverses: union.
- Name collision: framework/builtin shadows dedupe silently (both
  schemas import the same JADE stdlib); any DOMAIN collision = hard
  error (the tool must never silently drop a class).
- The merged Analysis runs exactly as today; the controller is found
  by F2 across BOTH schemas.

## Verification

- Converter unit tests: TAF-rescue fixture + domain-owned-dict fixture
  added to `tools/convert/testdata/`; corpus hashes re-pinned
  CONSCIOUSLY (decisions change; IR/grammar do not).
- Corpus regression: AnyList/Dealer/JVSummit emissions byte-stable
  through F1–F3 (they have no TAF roots and no domain-owned dicts —
  assert 0 diff against the committed models).
- JadeStudio: golden converge (0 diff), app suite green, HTTP smoke
  (the gallery app: login → albums → photos → SSE).

## P2 scaffold (first slice, landed same shift)

`zom-convert scaffold <schemas...> --out <dir>` emits
`routes.generated.zig` — the route table from the IR (JADE
`Orb@addView`/`addRoute`/`addLiveRoute` registrations harvested from
method bodies; VIEW maps to GET). The app's main.zig names its
handler fns after the JADE route classes and dispatches on the
table. Pinned by a mini-fixture test (6 routes; IR hash re-pinned
consciously to `67c232dc6d6cb8b8`).

Next P2 slices: engine stubs from typeSources method signatures,
main.zig + build.zig skeleton, test skeletons, README gen.

## P2 scaffold — COMPLETE app emission (same shift, slice 2)

`zom-convert scaffold <schemas...> --out <dir> --name <app>` emits a
**compiling, runnable app** (8 files): models.zig, routes.generated.zig,
engine_stubs.generated.zig (JADE method bodies as TODO stubs with
faithful signatures — params typed String/Integer/refs/Date/…,
condition methods `!bool`, zero-value returns), main.zig (db open,
registerAll, ensureRoot, route dispatch over the table; unique
handler stubs → 501 TODO; the stubs are compile-checked via a
comptime import), src/tests.zig (smoke: open/register/root — green),
build.zig (apps-dir convention; zom carries its SQLite), README.md
(regen command + route table).

**build.zig.zon is FIRST-GENERATION ONLY**: zig 0.17
registry-validates the package fingerprint (paste the suggestion from
the first `zig build`); regeneration never overwrites the file.

Dogfood: apps/scaffold-demo (conversion repo) is 100% converter
output — builds, tests green, serves the route table (TODO 501s),
regen byte-stable (pinned by a converter-suite determinism test).

## P3 parity harness (same shift)

`zom-orb-conversion/scripts/parity.sh` — the corpus smoke bar: build,
boot (fresh data), the app's live sequence, teardown; bounded curls,
real-binary pids. 5/5 PASS tonight (anylist/dealer/jvsummit/
jadestudio/scaffold-demo). Found + fixed along the way: the anylist
smoke endpoints are the `/submit` forms; SSE liveness = the 15s
keepalive heartbeat (content creates don't touch the activity feed —
state actions do).

## The gate (same shift, closing)

`zom/scripts/gate.sh`: zom Debug + ReleaseSafe suites, demo, corpus
100%, parity 5/5 — one command, the definition of done. The parity
bar gained the restart-persistence phase (S6 complete): stop, reboot
without wiping, re-login (sessions are in-memory by design — the
documented divergence), verify state. 5/5 PASS.
