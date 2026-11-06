# Method registry convention (S4.5)

Status: CONVENTION (2026-11). Companion to the converter plan
(docs/plans/jade-zom-converter.md S4.5). The runtime face already
exists (`Server.registerMethod` + `tx.executeMethod` over the wire,
`execute_method = 15`); this document fixes the CONVENTION generated
stubs follow so every port's remote methods look the same.

## The runtime face (already shipped)

```zig
// Server side: one registration per exported method.
try server.registerMethod(.{
    .method_id = 7,             // stable u32, per-app name space
    .require_write = true,      // false = read-only methods
    .run = seedCustomersMethod, // fn (tx, arena, input) ![]const u8
});

// Client side, inside a transaction:
const out = try tx.executeMethod(7, &input); // bytes in, bytes out
```

Methods run INSIDE the caller's transaction: the same begin → execute →
commit envelope as object ops, sharing read-your-writes, conflicts, and
idempotency keys. Input/output are canonical payload bytes — typed
framing is the convention below.

## Convention for generated ports (the MethodTable shape)

Every converter-emitted app exposes a single typed table next to its
models — JADE's `jadeMethodDefinitions` map onto it verbatim, method by
method:

```zig
pub const methods = zom.MethodTable(&.{
    .{ .name = "upsertState", .id = 3001, .write = true,
       .in = UpsertStateIn,  .out = UpsertStateOut,
       .run = engine.upsertState },
    .{ .name = "getRating", .id = 3002, .write = false,
       .in = GetRatingIn,   .out = GetRatingOut,
       .run = engine.getRating },
});

pub fn registerAll(server: *zom.Server) !void {
    try methods.register(server);
}
```

Rules (what "uniform" means):

1. **`id` is a stable u32 per app** — under `auto_ids` apps it derives
   from the JADE `Class::method` name by the same FNV-1a scheme as
   class/property ids (63-bit masked; 0 reserved). Renaming a method is
   a wire change; document it in the app's divergences section.
2. **`in`/`out` are plain structs** of persistent field types ONLY
   (scalars, `[]const u8`, `Ref(T)`, blessed scalars — no
   relationships). They encode with `zom.codec.encode` and decode with
   `zom.codec.decode`; the generated trampoline does exactly that and
   nothing else.
3. **`run` takes `(tx: *zom.Transaction, arena, in: In) !Out`** —
   engine-style: never commits, allocates from the passed arena, and
   returns values (not refs to tx memory).
4. **`write = true` iff the JADE declaration carries `updating`** (or
   the body mutates); read-only methods set `require_write = false` and
   the server rejects them in read-only transactions.
5. **JADE signature preservation**: the original signature (params,
   return type, markers like `updating`/`condition`) stays in the
   generated doc comment for the port audit trail — the stub body is a
   TODO until P2 fills it (bodies stay hand-written by plan non-goal).
6. **Error surface**: engine errors map to `error.MethodFailed` on the
   wire with the Zig error name in the output frame's first byte
   (`0 = ok`, `1 = failed` + u16 name length + name) — one convention
   for every port, no per-app error enums over the wire.

## Non-goals

- No new runtime code — this document only fixes the generated shape.
- No method-level change streaming (methods commit through the normal
  change stream; consumers subscribe as today).
- No dynamic dispatch by NAME over the wire (ids only; names are for
  humans and the audit table).
