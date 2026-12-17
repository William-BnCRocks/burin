# Live Wasm replacement

Run `zig build replacement -Dsluice=false` for the web host, types and policy
in zig-out/web. Run `zig build test-replacement -Dsluice=false` to build five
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

## Run the same modules natively

The optional `burin.replacement_native` host loads the Wasmtime C API at
runtime. Link the host with libc. No engine is fetched or linked by default.
Run the [native integration example](../tests/replacement_native.zig) with
a trusted absolute path to the shared library. CI uses Wasmtime 51.0.0.

```sh
zig build test-replacement-native -Dsluice=false -Dwasmtime-lib=/absolute/path/libwasmtime.so
```

```zig
const native = burin.replacement_native;
var vm = try native.Engine.open(library_path);
defer vm.close();
var session = try native.Session.init(&vm, .{
    .region = 7,
    .incarnation = 11,
    .allow_cold = true,
}, initial_set);
defer session.deinit();

// At receipt, select locally approved bytes for the offered set ID.
try session.prepare(offer_bytes, approved_set);
// At a frame boundary, after outstanding effects have settled.
const plan = try session.activate();
const ack = try session.acknowledgement();
```

Keep the engine at a stable address and serialize calls on one owner thread.
Each instance owns a Wasmtime store. Prepare compiles and instantiates a
candidate synchronously, so schedule it outside time-critical rendering.
The host supplies transport, input routing, UI rendering and the approved
module registry. Never load a library path or module bytes from a wire offer.
The host must establish resource and execution bounds before approval.

A Set names 1–16 unique slots of 1–64 bytes each. Include core_module at
startup and on a cold transition. Omit it on hot transitions. For compatible
web and native operations use up to eight i32 arguments and one i32 result.
Call beginEffect with the current generation and retain the entire returned
receipt for finishEffect. Reusing a region and incarnation after restart
invalidates receipt isolation. A Busy activation leaves the candidate ready
for retry. Migration or validation errors discard it and preserve the old ack.

## Bundled mobile behavior

On Android and iOS the same native Session uses a statically linked wasm3
interpreter. Select from trusted modules packaged with the app. Keep each
module's immutable bytes alive until the instance is destroyed. No network
payload is treated as code. Keep rendering, input, navigation, and native
view identity on the host. Apply the update between two UI passes and use
the new generation when invoking the next pass. The same selected value can
drive native controls, a mixed UI or the GPU instance stream.

Pass an empty string to Engine.open on mobile. The host links wasm3 core
sources, excluding m3_api_* adapters. Compile all interpreter objects with
`-Dd_m3MaxDuplicateFunctionImpl=16`. The compiler can fold multiple identical
functions into one, including the four constant exports in the initial
fixture. A three-alias engine loses the fourth name and fails validation.

Run the native migration suite with the mobile backend on a development host.

```sh
git clone --branch v0.5.0 --depth 1 https://github.com/wasm3/wasm3.git zig-out/wasm3
WASM3_DIR="$PWD/zig-out/wasm3" sh tests/mobile_interpreter.sh
```

The desktop parity run uses `burin.replacement_native.interpreted()`. It
requires a C compiler, Zig 0.17.1 and the same static engine as mobile.
Applications that do not use the interpreter need no additional library.
The interpreter path is for bounded, trusted, bundled modules. It does not
provide execution deadlines or a general remote plugin loader.
