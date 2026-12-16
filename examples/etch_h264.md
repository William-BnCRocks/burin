# Low-delay H.264 over Etch v2

Choose this transport when both endpoints have a compatible video codec. Burin
frames and distributes encoded access units. The host owns encoding, decoding,
delivery, keyframe requests and the fallback choice. Continue using
`EtchFanout.init` and `subscribe` for independent RGBA8, JPEG and WebP images.
That channel rejects H.264 and never sends a delta to an image client.

## Host setup

Set `.codec_mask = .{ .h264 = true }` in the local `WireDeviceCaps` passed to
`MobileReviewBridge.initInPlace` on both ends. A remote capability update cannot
enable a disabled local codec. Only subscribe clients that advertised H.264.
Use separate image and video channels for different capabilities.

```zig
// producer is a *MobileReviewBridge. The hub, surface and storage stay live.
// Keep storage, packet_buf, delivery_buf and access_unit disjoint.
var channel = try EtchFanout.initH264(hub, &producer.surface, storage);
try channel.subscribeH264(client_id, peer_caps.codec_mask);

// Repeat for each output of the host encoder, in decode order.
const packet = try producer.encodeMediaFramePacket(.{
    .codec = .h264,
    .flags = if (is_idr) 1 else 0,
    .width = width,
    .height = height,
    .timestamp_ms = timestamp_ms,
}, access_unit, true, packet_buf);
try channel.publish(packet);
if (try channel.readLatest(client_id, delivery_buf)) |delivery| {
    try send(delivery.bytes);
}
```

Call `readLatest` for each ready client before publishing the next delta. A
successful read advances that client's cursor. If delivery then fails, call
`channel.resetDecoder(client_id)`. On the receiver, call `ingestPacket` first.
Only submit an accepted unit to the decoder. If the decoder loses state, call
`resetH264()` on that bridge and signal the host to request an IDR. Reset keeps
the sequence watermark. After surface recreation initialize a new channel and
resubscribe. Use `disconnectWithFanouts` before reusing a client identity.

## Wire profile

* Keep the v2 multiplex header and 32-byte media header. Codec 3 uses capability
  bit 3. Stride and all dirty fields are zero. The usual dimension and payload
  bounds apply, up to 8192 pixels per dimension and 16 MiB minus 32 bytes per unit.
* Send one Annex B access unit per packet, at most 256 NAL units. Use three- or
  four-byte start codes. Each NAL needs a header and payload. The forbidden bit
  must be clear. IDR, SPS and PPS require a nonzero reference indicator.
* Key flag 1 requires one SPS with profile, constraints and level, then one PPS,
  then one or more IDR slices. Repeat the configuration on every keyframe.
  Flag 0 requires only non-IDR type 1 slices. Either form may start with one
  access-unit delimiter and carry SEI before the first slice. No other NAL types
  or flags are accepted. Convert length-prefixed output to Annex B at the encoder.
* Configure the encoder for low delay without B frames or reordered output.
  The framing checks do not decode slice syntax or verify encoded dimensions.
  The decoder must validate the bitstream and output against the agreed format.
* Wire sequence and presentation IDs increase within a surface incarnation.
  A delta must follow the previous media sequence exactly and retain dimensions,
  orientation and pixel ratio. After a sequence gap or format change, send a
  configured IDR. An IDR can cross a gap. Use periodic IDRs even with feedback.

## Backpressure

The fanout retains one packet in caller storage and fixed state per hub slot.
A late subscriber starts at the next publication. If a subscriber misses a
reference, `pendingBytes` reports zero and `readLatest` returns null until a new
IDR is available. Other clients continue. Check `needsKeyframe(client_id)` to
request an early IDR. On `error.KeyframeRequired` from the publisher or receiver,
stop sending deltas to that endpoint until recovery. No frame queue grows with
latency. Keep the encoder's own in-flight queue bounded separately.

## Browser playback

Pass an `h264Canvas` to `EtchV2MobileBridge` for WebCodecs playback. With a
usable 2D context and decoder APIs, the default advertised mask gains bit 3.
An explicit mask still controls opt-in. Without a canvas or decoder APIs the
bridge clears that bit. Check decoder support for the actual stream profile
and keep an independent image channel available for incompatible clients.

A queued packet has not yet been shown. Input references the last frame drawn
to the canvas. A missing reference or decoder reset requires a new configured
IDR. Use the reliable path for keyframe requests. Keep periodic IDRs enabled
so a lost request cannot stall playback indefinitely.

Run `zig build test-etch -Dsluice=false` and `node tests/web_etch_v2_bridge.mjs`.
The browser tests use a controlled decoder for deterministic timing and drops.
