import assert from "node:assert/strict";
import {
    BridgePlatform,
    EtchV2MobileBridge,
    MediaCodec,
    SemanticActionFlags,
    SemanticActionKind,
    TouchBatchFlags,
    TouchPhase,
    TrackKind,
    decodeDeviceCapsPayload,
    decodeMediaPayload,
    decodeMultiplexPacket,
    decodeSemanticActionPayload,
    decodeTouchBatchPayload,
    encodeDeviceCapsPayload,
    encodeMediaPayload,
    encodeMultiplexPacket,
    encodeSemanticActionPayload,
    encodeTouchBatchPayload,
} from "../hosts/web/etch_v2_bridge.mjs";

function makeRng(seed) {
    let s = seed >>> 0;
    return () => {
        s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
        return s;
    };
}

{
    const pixels = new Uint8Array([0x11, 0x22, 0x33, 0xff, 0x44, 0x55, 0x66, 0xff, 0x77, 0x88, 0x99, 0xff, 0xaa, 0xbb, 0xcc, 0xff]);
    const payload = encodeMediaPayload({
        codec: MediaCodec.RGBA8,
        width: 2,
        height: 2,
        strideBytes: 8,
        dpr: 3.0,
        orientation: 0,
        timestampMs: 1234,
    }, pixels);
    const pkt = encodeMultiplexPacket({
        track: TrackKind.MEDIA_FRAME,
        surfaceId: 7,
        frame: {
            surfaceIncarnation: 42n,
            presentationFrameId: 9n,
            hitTestSnapshotId: 3n,
            actionGen: 5n,
        },
        seq: 1n,
        payload,
    });
    const decoded = decodeMultiplexPacket(pkt);
    assert.equal(decoded.surfaceId, 7);
    assert.equal(decoded.frame.surfaceIncarnation, 42n);
    assert.equal(decoded.frame.presentationFrameId, 9n);
    assert.equal(decoded.frame.hitTestSnapshotId, 3n);
    assert.equal(decoded.frame.actionGen, 5n);
    assert.equal(decoded.seq, 1n);
    assert.equal(decoded.crc32, 0xaebddc78);

    const media = decodeMediaPayload(decoded.payload);
    assert.equal(media.width, 2);
    assert.equal(media.height, 2);
    assert.equal(media.dpr, 3.0);
    assert.deepEqual(Array.from(media.data), Array.from(pixels));

    const tampered = pkt.slice();
    tampered[tampered.length - 1] ^= 0x01;
    assert.throws(() => decodeMultiplexPacket(tampered), /ChecksumMismatch/);

    assert.throws(() => encodeMediaPayload({ width: 2, height: 2, dpr: Number.NaN }, pixels), /InvalidDpr/);
    assert.throws(() => encodeDeviceCapsPayload({ dpr: Number.NaN }), /InvalidDeviceCaps/);
    assert.throws(() => encodeTouchBatchPayload({ points: [{ x: 1, y: 2, pressure: 1.5 }] }), /InvalidTouchPressure/);
    assert.throws(() => encodeSemanticActionPayload({ x: Number.NaN }), /InvalidSemanticAction/);
}

{
    const sentPackets = [];
    const postedMessages = [];
    const receivedFrames = [];

    const bridge = new EtchV2MobileBridge({
        surfaceId: 9,
        transport: { send: (pkt) => sentPackets.push(pkt) },
        sandboxTarget: {
            postMessage: (msg, origin, transfer) => postedMessages.push({ msg, origin, transfer }),
        },
        targetOrigin: "https://review.local",
        onFrame: (ev) => receivedFrames.push(ev),
    });

    const pixels = new Uint8Array(16).fill(0x7f);
    const frame2 = encodeMultiplexPacket({
        track: TrackKind.MEDIA_FRAME,
        surfaceId: 9,
        frame: { surfaceIncarnation: 100n, presentationFrameId: 2n, hitTestSnapshotId: 2n, actionGen: 1n },
        seq: 2n,
        payload: encodeMediaPayload({ codec: MediaCodec.RGBA8, width: 2, height: 2, strideBytes: 8, dpr: 3.0, timestampMs: 32 }, pixels),
    });
    const frame1Stale = encodeMultiplexPacket({
        track: TrackKind.MEDIA_FRAME,
        surfaceId: 9,
        frame: { surfaceIncarnation: 100n, presentationFrameId: 1n, hitTestSnapshotId: 1n, actionGen: 1n },
        seq: 1n,
        payload: encodeMediaPayload({ codec: MediaCodec.RGBA8, width: 2, height: 2, strideBytes: 8, dpr: 3.0, timestampMs: 16 }, pixels),
    });

    const accepted = bridge.ingestWirePacket(frame2);
    assert.equal(accepted.type, "etch:frame");
    assert.equal(receivedFrames.length, 1);
    assert.equal(postedMessages.length, 1);
    assert.equal(postedMessages[0].origin, "https://review.local");
    assert.equal(postedMessages[0].transfer.length, 1);
    assert.equal(postedMessages[0].transfer[0].byteLength, 16);

    const stale = bridge.ingestWirePacket(frame1Stale);
    assert.equal(stale.dropped, true);
    assert.equal(bridge.latestFrame.presentationFrameId, 2n);
    assert.equal(bridge.stats.mediaFramesDroppedStale, 1);

    assert.throws(() => bridge.sendTouchBatch({
        viewportW: 390,
        viewportH: 844,
        points: [{ x: 10, y: 20 }],
    }, { surfaceIncarnation: -1n }), /u64 out of range/);
    bridge.assertInvariants();

    bridge.handleSandboxMessage({
        type: "etch:device_caps",
        platform: BridgePlatform.IOS,
        widthDp: 390,
        heightDp: 844,
        dpr: 3.0,
        safeArea: { top: 59, right: 0, bottom: 34, left: 0 },
        keyboardInsetBottom: 291,
    });
    assert.equal(sentPackets.length, 1);
    const capsPkt = decodeMultiplexPacket(sentPackets[0]);
    assert.equal(capsPkt.track, TrackKind.RELIABLE_INPUT);
    assert.equal(capsPkt.seq, 1n);
    const caps = decodeDeviceCapsPayload(capsPkt.payload);
    assert.equal(caps.widthDp, 390);
    assert.equal(caps.keyboardInsetBottom, 291);

    bridge.handleSandboxMessage({
        type: "etch:touch",
        frameIdentity: bridge.latestFrame,
        flags: TouchBatchFlags.RESOLVE_SPATIAL,
        viewportW: 390,
        viewportH: 844,
        timestampMs: 40,
        points: [{ touchId: 1, phase: TouchPhase.BEGAN, isPrimary: true, x: 50, y: 120 }],
    });
    assert.equal(sentPackets.length, 2);
    const touchPkt = decodeMultiplexPacket(sentPackets[1]);
    assert.equal(touchPkt.seq, 2n);
    assert.equal(touchPkt.frame.presentationFrameId, 2n);
    const batch = decodeTouchBatchPayload(touchPkt.payload);
    assert.equal(batch.points.length, 1);
    assert.equal(batch.points[0].x, 50);
    assert.equal(batch.points[0].y, 120);

    bridge.handleSandboxMessage({
        type: "etch:action",
        actionKind: SemanticActionKind.INVOKE,
        nodeId: 101,
        flags: SemanticActionFlags.ALLOW_REVALIDATE,
    });
    assert.equal(sentPackets.length, 3);
    const actPkt = decodeMultiplexPacket(sentPackets[2]);
    assert.equal(actPkt.seq, 3n);
    const act = decodeSemanticActionPayload(actPkt.payload);
    assert.equal(act.nodeId, 101);
    assert.equal(act.actionKind, SemanticActionKind.INVOKE);

    bridge.assertInvariants();
    bridge.destroy();
    bridge.assertInvariants();
}

{
    const rng = makeRng(0x5eed1234);
    const sent = [];
    const bridge = new EtchV2MobileBridge({
        surfaceId: 3,
        transport: { send: (p) => sent.push(p) },
        sandboxTarget: { postMessage: () => {} },
        targetOrigin: "https://review.local",
    });

    let highestSeq = 0n;
    const pixels = new Uint8Array(16).fill(0x55);

    for (let step = 0; step < 500; step++) {
        const op = rng() % 6;
        if (op === 0 || op === 1) {
            const delta = op === 0 ? BigInt((rng() % 3) + 1) : 0n;
            const seq = op === 0 ? highestSeq + delta : (highestSeq > 1n ? highestSeq - 1n : 1n);
            if (seq > highestSeq) highestSeq = seq;
            const pkt = encodeMultiplexPacket({
                track: TrackKind.MEDIA_FRAME,
                surfaceId: 3,
                frame: {
                    surfaceIncarnation: 1n,
                    presentationFrameId: seq,
                    hitTestSnapshotId: seq,
                    actionGen: 1n,
                },
                seq,
                payload: encodeMediaPayload({ codec: MediaCodec.RGBA8, width: 2, height: 2, strideBytes: 8, dpr: 2.0, timestampMs: step }, pixels),
            });
            bridge.ingestWirePacket(pkt);
        } else if (op === 2) {
            const bad = new Uint8Array(72);
            bad[0] = rng() & 0xff;
            bridge.ingestWirePacket(bad);
        } else if (op === 3) {
            bridge.handleSandboxMessage({
                type: "etch:device_caps",
                platform: (rng() % 2) + 1,
                widthDp: 360 + (rng() % 500),
                heightDp: 640 + (rng() % 500),
                dpr: 1.0 + (rng() % 3),
            });
        } else if (op === 4) {
            bridge.handleSandboxMessage({
                type: "etch:touch",
                frameIdentity: bridge.latestFrame,
                viewportW: 390,
                viewportH: 844,
                points: [{
                    touchId: (rng() % 4) + 1,
                    phase: rng() % 4,
                    isPrimary: true,
                    x: rng() % 390,
                    y: rng() % 844,
                }],
            });
        } else {
            bridge.handleSandboxMessage({
                type: "etch:action",
                actionKind: rng() % 10,
                nodeId: (rng() % 32) + 1,
            });
        }
        bridge.assertInvariants();
    }

    for (let i = 0; i < sent.length; i++) {
        const dec = decodeMultiplexPacket(sent[i]);
        assert.equal(dec.seq, BigInt(i + 1));
    }
    bridge.destroy();
    bridge.assertInvariants();
}


{
    assert.throws(() => new EtchV2MobileBridge({
        surfaceId: 4,
        sandboxTarget: { postMessage: () => {} },
    }), /targetOrigin/);
    assert.throws(() => new EtchV2MobileBridge({
        surfaceId: 4,
        sandboxTarget: { postMessage: () => {} },
        targetOrigin: "*",
    }), /targetOrigin/);

    assert.throws(() => encodeMediaPayload({
        width: 4,
        height: 4,
        dirtyRect: { x: 0.5, y: 0, w: 2, h: 2 },
    }, new Uint8Array(64)), /InvalidDirtyRect/);
    assert.throws(() => encodeDeviceCapsPayload({ keyboardInsetBottom: 1e39 }), /Invalid keyboardInsetBottom/);
    assert.throws(() => encodeTouchBatchPayload({ points: [{ x: 1e39, y: 1 }] }), /NonFiniteTouchCoordinate/);
    assert.throws(() => encodeSemanticActionPayload({ value: 1e39 }), /InvalidSemanticAction/);

    const pooledPixels = Buffer.from([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]);
    const rawBufPkt = Buffer.from(encodeMultiplexPacket({
        track: TrackKind.MEDIA_FRAME,
        surfaceId: 12,
        frame: { surfaceIncarnation: 1n, presentationFrameId: 2n, hitTestSnapshotId: 2n, actionGen: 1n },
        seq: 2n,
        payload: encodeMediaPayload({ codec: MediaCodec.RGBA8, width: 2, height: 2, strideBytes: 8, dpr: 2.0 }, pooledPixels),
    }));

    const posted = [];
    const bridge = new EtchV2MobileBridge({
        surfaceId: 12,
        sandboxTarget: { postMessage: (msg, origin, transfer) => posted.push({ msg, origin, transfer }) },
        targetOrigin: "https://review.local",
    });
    const ev = bridge.ingestWirePacket(rawBufPkt);
    assert.equal(ev.buffer.byteLength, 16);
    assert.equal(posted[0].transfer[0].byteLength, 16);

    const restartPkt = encodeMultiplexPacket({
        track: TrackKind.MEDIA_FRAME,
        surfaceId: 12,
        frame: { surfaceIncarnation: 2n, presentationFrameId: 1n, hitTestSnapshotId: 1n, actionGen: 1n },
        seq: 1n,
        payload: encodeMediaPayload({ codec: MediaCodec.RGBA8, width: 2, height: 2, strideBytes: 8, dpr: 2.0 }, pooledPixels),
    });
    const evRestart = bridge.ingestWirePacket(restartPkt);
    assert.equal(evRestart.type, "etch:frame");
    assert.equal(bridge.rxMediaIncarnation, 2n);
    assert.equal(bridge.rxMediaSeq, 1n);

    const staleOldInc = encodeMultiplexPacket({
        track: TrackKind.MEDIA_FRAME,
        surfaceId: 12,
        frame: { surfaceIncarnation: 1n, presentationFrameId: 9n, hitTestSnapshotId: 9n, actionGen: 1n },
        seq: 9n,
        payload: encodeMediaPayload({ codec: MediaCodec.RGBA8, width: 2, height: 2, strideBytes: 8, dpr: 2.0 }, pooledPixels),
    });
    assert.equal(bridge.ingestWirePacket(staleOldInc).dropped, true);

    assert.throws(() => bridge.handleSandboxMessage({
        type: "etch:touch",
        viewportW: 390,
        viewportH: 844,
        points: [{ x: 10, y: 20 }],
    }), /MissingFrameIdentity/);
    assert.throws(() => bridge.handleSandboxMessage({
        type: "etch:action",
        actionKind: SemanticActionKind.INVOKE,
        flags: SemanticActionFlags.SPATIAL,
        x: 10,
        y: 20,
    }), /MissingFrameIdentity/);

    bridge.transport = { send: () => { throw new Error("SocketDown"); } };
    assert.throws(() => bridge.sendDeviceCaps({ widthDp: 390, heightDp: 844 }), /SocketDown/);
    assert.equal(bridge.txReliableSeq, 0n);
    assert.equal(bridge.stats.reliableSent, 0);
    assert.equal(bridge.latestCaps, null);

    let ws1Listeners = 0;
    let ws1Handler = null;
    const ws1 = {
        addEventListener: (_t, fn) => { ws1Listeners += 1; ws1Handler = fn; },
        removeEventListener: (_t, fn) => { if (ws1Handler === fn) { ws1Listeners -= 1; ws1Handler = null; } },
        send: () => {},
    };
    const ws2 = {
        addEventListener: () => {},
        removeEventListener: () => {},
        send: () => {},
    };
    bridge.attachWebSocket(ws1);
    assert.equal(ws1Listeners, 1);
    bridge.attachWebSocket(ws2);
    assert.equal(ws1Listeners, 0);

    let reentrantPosts = 0;
    const reentrantBridge = new EtchV2MobileBridge({
        surfaceId: 15,
        sandboxTarget: { postMessage: () => { reentrantPosts += 1; } },
        targetOrigin: "https://review.local",
        onFrame: (f) => {
            if (f.seq === 1n) reentrantBridge.destroy();
        },
    });
    const reentrantPkt = encodeMultiplexPacket({
        track: TrackKind.MEDIA_FRAME,
        surfaceId: 15,
        frame: { surfaceIncarnation: 1n, presentationFrameId: 1n, hitTestSnapshotId: 1n, actionGen: 1n },
        seq: 1n,
        payload: encodeMediaPayload({ codec: MediaCodec.RGBA8, width: 2, height: 2, strideBytes: 8, dpr: 2.0 }, pooledPixels),
    });
    reentrantBridge.ingestWirePacket(reentrantPkt);
    assert.equal(reentrantPosts, 0);

    bridge.destroy();
    bridge.assertInvariants();
}

console.log("web_etch_v2_bridge: all golden Zig wire parity, sandbox relay, regression, and 500-step adversary checks passed");
