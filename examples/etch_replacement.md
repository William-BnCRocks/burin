# Live replacement over an Etch connection

Use this channel to select an approved Wasm set already present on a client.
The client keeps running its current UI during preparation. The sender learns
which set actually became live, including after a disconnect. See the
[native TCP example](../tests/etch_replacement_loopback.zig) and
[Zig behavior contract](wasm_replacement.md).

## Establish the channel

Both endpoints must opt in to replacement version 1 and agree on a dedicated,
ordered, reliable stream for one route. Use an authenticated transport and
authorize the sender for that route. A CRC detects corruption and provides
no authentication. Keep existing touch, semantic and presentation traffic on
its own streams. If either endpoint lacks support, leave its live UI alone.

Bind the Etch surface ID and 64-bit surface incarnation independently from
the application region and 32-bit region incarnation. Exchange the initial
live descriptor when establishing the session. Keep sender and receiver state
across stream reconnects. If either endpoint loses that state, establish a
fresh lifetime and agree on the actual live descriptor before new offers.

## Register locally approved sets

```zig
const channel = burin.etch_replacement;
const native = burin.replacement_native;
var registry: channel.Registry(native.Set, 8) = .{};
try registry.approve(next_set);
var receiver = try channel.Receiver.init(route, &session);
var sender = try channel.Sender.init(route, initial_ack);
const request = try sender.offer(next_set.version, next_set.set_id);
```

Run each endpoint on a serialized owner thread. Supply trusted, resource-bounded
local modules, and keep their bytes immutable and alive while registered.
IDs are unique per registry. Each lookup checks both ID and the complete
version. The transport carries no URLs, executable bytes or loader instructions.

1. Send the request as one binary message. For TCP, keep a buffered reader and
   call `channel.readPacket(&reader.interface)` for each 96-byte record.
   Close the stream on a read or framing error.
2. Call `receiver.receive(&session, &registry, &packet)`. On `.reply`, send
   the included packet immediately. On `.prepared`, schedule a frame boundary.
   A duplicate during preparation returns `.pending` and needs no second job.
3. At the boundary, call `receiver.frame(&session)`. If an effect is busy,
   reconcile its original receipt before retrying. Send the resulting reply
   packet. A stale version, denied set, or failed migration reports the
   unchanged descriptor. Corrupt or misrouted frames consume no sequence.
4. Call `sender.accept(&packet)`. Only the exact next live descriptor or the
   unchanged previous descriptor settles a pending request. On reconnect,
   send `receiver.reconnect(&session)` if present. If the sender still has an
   outstanding offer, resend `sender.retry()` verbatim. An exact duplicate of
   the last settled request returns its report without another migration.

## Prepare on a desktop worker

For Wasmtime, use the same registry and sender with a worker receiver. Keep
the receiver at a stable address and give it exclusive control of replacement
on the session. Ordinary input and effect completion stay on the UI thread.

```zig
var worker = try channel.WorkerReceiver(native).init(route, &session);
defer worker.deinit();

// When a packet arrives, forward any immediate refusal or replay.
const receipt = try worker.receive(&registry, &packet);
if (receipt == .reply) try send(receipt.reply.packet);

// Once between frames, forward the result if it is ready.
if (try worker.frame()) |reply| try send(reply.packet);
```

A pending offer starts at most one worker. Repeated packets share that job.
While the worker compiles and validates isolated stores, keep drawing and
accepting input. A null frame result means there is no reply yet. Activation
samples the latest state only when pending effects have finished. Reconnect
with `worker.reconnect()` to report the last settled generation.

Keep approved module slices, names and bytes immutable and alive until the
job finishes. Shut down the receiver before the session and engine. Shutdown
joins the worker and discards an unfinished replacement, so it can wait for
a slow compiler. On interpreter hosts the same receiver prepares synchronously and still activates at a frame boundary. No interpreter store crosses threads.

## Wire layout

All integers use little-endian order. Each packet is the existing 64-byte
Etch v2 MultiplexHeader followed by exactly 32 bytes. Use reliable_input
(track 4, flags 2), zero reserved bits, the negotiated surface identity,
and zero presentation, hit-test and action fields. The CRC covers all 96
bytes with bytes 16 through 19 zeroed. The first offer sequence is 1. Each
settled offer advances it once, including a rejection. Replies echo it.

| Payload word | Offer | Acknowledgement |
| --- | --- | --- |
| 0 | BUR1 | BUA1 |
| 1–2 | Region, incarnation | Same |
| 3 | Expected generation | Live generation |
| 4–7 | Proposed core, schema, revision, set ID | Live core, schema, revision, set ID |

All payload words are nonzero u32 values. One request may be outstanding.
Sequence and generation counters never wrap. Rotate the session lifetime on
exhaustion.

## Reproduce

```sh
zig build test-etch-replacement -Dsluice=false
zig build test-etch-replacement -Dsluice=false -Dwasmtime-lib=/absolute/path/libwasmtime.so
zig build etch-replacement-peer -Dsluice=false
peer=zig-out/bin/etch-replacement-peer
"$peer" sequence packets 4
"$peer" offer offer.bin 7 11 1 9 42 1 1 1 2 2
"$peer" ack ack.bin 7 11 1 9 42 2 1 1 2 2
"$peer" check ack.bin 7 11 1 9 42 2 1 1 2 2
```

The last three commands take a file, surface ID, surface incarnation, sequence,
region, region incarnation, generation, core, schema, revision and set ID.
The sequence command generates four offers for the same route, starting at
generation 1 with each successive revision and set ID one higher.

## Browser owner

Import `EtchReplacementReceiver` from `etch_replacement.mjs` and give it
the live BurinWasmSession, approved sets, numeric surface ID and bigint
surface incarnation. Keep one receiver for the session. Pass binary
messages to `receive`. Send any returned packet immediately. On
`prepared`, call `frame()` between input and rendering, then send its
packet. A blocked frame keeps the candidate until the outstanding effect
is reconciled. Never call activate directly on a session owned by this
receiver. On reconnect send the most recent `reconnect()` packet if present.
The browser implementation uses the same route, CRC, sequence and retry
rules as Zig. The socket, trust policy and frame scheduler belong to the host.

## Proposal for opt-in artifact staging

This is a draft for Etch owner review. Production replacement v1 selects
resident sets only. The [native delivery trial](../tests/live_refresh/README.md#remote-native-delivery)
appends bytes to an offer for benchmarking. Do not send that format to a v1
receiver or change its fixed 96-byte record.

A host with an authenticated Etch session could stage missing artifacts on
a separate reliable stream before using the existing offer. The transport,
storage and approval decisions stay in the host. No UI frame waits for a
network read. No peer can nominate a URL or install an approval.

1. Both endpoints explicitly agree on staging support for one authenticated
   route and lifetime. Without mutual support, use resident sets only.
   An absent module leaves the current UI live. Never infer support from a
   payload length, client platform or failed selection.
2. The receiver checks a local manifest for the exact route, set ID, complete
   version and ordered module names, lengths and SHA-256 digests. Reject an
   unknown set before allocating space. Cap module count, bytes per module,
   total staged bytes across routes, concurrent transfers and elapsed time.
   Use the lower of advertised and local limits. Reserve the entire set budget
   first. Keep at most one transfer per route.
3. The receiver requests only missing approved modules. Bind every chunk to
   the lifetime, transfer, module and next offset. Reject gaps, overlap and
   excess bytes. An interrupted transfer discards partial bytes and releases
   its reservation. A retry starts a fresh transfer. Ignore late completions
   from a retired lifetime.
4. Verify every module before publishing the complete immutable set to the
   local registry on its owner thread. Recheck approval and lifetime there.
   Pin storage through preparation and use. Staging success reports availability
   only. It neither advances the selector sequence nor acknowledges activation.
5. Send the ordinary v1 offer against the current live generation. The existing
   receiver owns migration, pending effects and activation between frames.
   Keep the last good UI serving input on any failure. After a lost activation
   reply use the original reconnect and retry rules, never a second migration.

### Decisions and acceptance evidence

Before enabling this lane, agree with Etch owners on capability discovery,
stream binding, record encoding, budget defaults, expiry and cancellation.
Define explicit outcomes for denial, exhaustion and a lost staging receipt.
A staged set must remain distinguishable from a live one on every retry.

Use the native sender and receiver above as a control. Keep a v1-only peer
connected alongside a staging peer. Delay each phase independently, including
past expiry, and disconnect before and after the last chunk, registry publish,
activation and acknowledgement. Reconnect with and without retained state.
Repeat with a missing second module, stale route, changed approval and full
budget. Assert bounded memory, input continuity, no partial activation, one
migration per accepted offer and independent receipts per client. Record
transfer, preparation, deferred activation and missed frame deadlines separately.
