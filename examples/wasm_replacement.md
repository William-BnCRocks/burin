# Live Wasm replacement

Run `zig build replacement -Dsluice=false` for the web host, types and policy
in zig-out/web. Run `zig build test-replacement -Dsluice=false` to build four
real modules and exercise the transaction. See [the Zig module](../tests/replacement_fixture.zig)
and [the two-slot host](../tests/web_replacement.mjs).

## Write a module in Zig

Use `burin.replacement.exportBehavior(.{ .core = 1, .schema = 1, .revision = 1 }, 4096, @This())`
at comptime. Export application operations normally. Implement these public functions.

* `save(out: []u8) !usize` writes a bounded, portable snapshot and returns the
  number of bytes written. Leave live state unchanged even if a later slot fails.
* `restore(schema: u32, bytes: []const u8) !void` imports a supported previous
  schema on a fresh instance. Reject unknown schemas and malformed lengths.
* `validate() bool` checks the instance before publication.
* Optional `cold(core: u32, schema: u32, bytes: []const u8) !void` recovers
  across core ABIs. Every slot and the new core must support this for recovery.

Keep handles, rendering, effects and input ownership in the host. Transfer values
and stable IDs only. Use trusted, precompiled, import-free modules. The snapshot
budget (1 MiB by default, shared by all migrating instances) bounds transfer,
not module execution time or heap allocation.

## Deliver an update

Give each live region a BurinWasmSession and a ReplacementChannel with locally
approved sets. Use one to sixteen named behavior slots. Use a fresh incarnation
on restart. Keep set IDs immutable and revisions increasing. Compile candidates
off the frame path. The wire cannot supply code, imports or a URL.

Send `session.acknowledgement()` on connection and reconnect. A Zig peer decodes
it with `burin.replacement.Ack.decode` and sends an encoded Offer for that same
region, incarnation and generation. Use a dedicated, negotiated reliable channel
alongside Etch. These records do not change existing Etch input or media packets.
Each record is eight little-endian u32 words, starting with BUR1 (offer) or BUA1
(ack), then region, incarnation, generation, core ABI, schema, revision and set ID.

Pass the record to `channel.receive(bytes)`. On refusal, reply with the live ack.
On acceptance call `channel.frame()` between input/render passes and return its
ack. A blocked offer stays staged until the current effect finishes or the host
cancels it. Never treat a staged revision as active. Route actions through
`session.call` with the generation captured when the action was created.

A compatible update retains the core and migrates all behaviors together. A new
core ABI requires an explicit allowCold opt-in and fresh core. Cold callbacks
receive the previous active set's schema, even if its core survived several hot
switches. A failed migration keeps the previous set live without retrying cold.
Keep the original effect receipt until the effect is confirmed or reconciled.
A timeout alone cannot establish success. The session does not replay effects.

Native embedders can use `burin.replacement.Session(State)` for the same
transaction decisions. They supply the Wasm engine, instance lifetimes, trusted
registry, transport and serialized frame boundary. This example runs the Wasm
instances in the browser.
