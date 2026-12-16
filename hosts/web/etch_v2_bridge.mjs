export const ETV2_MAGIC = 0x32565445;
export const ETV2_VERSION = 2;
export const ETV2_HEADER_BYTES = 64;
export const MEDIA_HEADER_BYTES = 32;
export const TOUCH_BATCH_HEADER_BYTES = 16;
export const WIRE_TOUCH_POINT_BYTES = 24;
export const DEVICE_CAPS_BYTES = 48;
export const SEMANTIC_ACTION_BYTES = 32;
export const MAX_TOUCH_POINTS = 10;
export const MAX_DIMENSION = 8192;
export const MAX_PAYLOAD_BYTES = 16 * 1024 * 1024;

export const TrackKind = Object.freeze({
    NATIVE_PATCH: 0,
    ETCH_GPU: 1,
    MEDIA_FRAME: 2,
    SEMANTIC_SNAPSHOT: 3,
    RELIABLE_INPUT: 4,
});

export const HeaderFlags = Object.freeze({
    DROPPABLE: 1 << 0,
    RELIABLE: 1 << 1,
});

export const MediaCodec = Object.freeze({
    RGBA8: 0,
    JPEG: 1,
    WEBP: 2,
    H264: 3,
    DIRTY_TILE_RGBA8: 4,
});

export const BridgePlatform = Object.freeze({
    UNKNOWN: 0,
    IOS: 1,
    ANDROID: 2,
    WEB: 3,
    DESKTOP: 4,
});

export const BridgeInputKind = Object.freeze({
    TOUCH_BATCH: 1,
    DEVICE_CAPS: 2,
    SEMANTIC_ACTION: 3,
});

export const TouchPhase = Object.freeze({
    BEGAN: 0,
    MOVED: 1,
    ENDED: 2,
    CANCELLED: 3,
});

export const SemanticActionKind = Object.freeze({
    INVOKE: 0,
    TOGGLE: 1,
    FOCUS: 2,
    SET_VALUE: 3,
    SCROLL: 4,
    NAVIGATE: 5,
    PICK: 6,
    SELECT: 7,
    INSPECT: 8,
    TRANSFORM: 9,
});

export const TouchBatchFlags = Object.freeze({
    RESOLVE_SPATIAL: 1 << 0,
});

export const SemanticActionFlags = Object.freeze({
    SPATIAL: 1 << 0,
    ALLOW_REVALIDATE: 1 << 1,
});

const CRC32_TABLE = (() => {
    const table = new Uint32Array(256);
    for (let i = 0; i < 256; i++) {
        let c = i;
        for (let k = 0; k < 8; k++) {
            c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
        }
        table[i] = c >>> 0;
    }
    return table;
})();

export function crc32Update(crc, bytes, offset = 0, length = bytes.length - offset) {
    let c = crc >>> 0;
    const end = offset + length;
    for (let i = offset; i < end; i++) {
        c = CRC32_TABLE[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
    }
    return c >>> 0;
}

export function computeMultiplexCrc32(headerBytes, payloadBytes) {
    let crc = 0xffffffff;
    crc = crc32Update(crc, headerBytes, 0, 16);
    const zero = new Uint8Array(4);
    crc = crc32Update(crc, zero, 0, 4);
    crc = crc32Update(crc, headerBytes, 20, 44);
    crc = crc32Update(crc, payloadBytes, 0, payloadBytes.length);
    return (crc ^ 0xffffffff) >>> 0;
}

function toBigU64(v) {
    const b = typeof v === "bigint" ? v : BigInt(v ?? 0);
    if (b < 0n || b > 0xffffffffffffffffn) {
        throw new RangeError(`u64 out of range: ${v}`);
    }
    return b;
}

function assertFiniteF32(val, label) {
    if (typeof val !== "number" || !Number.isFinite(val) || !Number.isFinite(Math.fround(val))) {
        throw new RangeError(`Invalid ${label}`);
    }
}

function assertFiniteNonNegative(val, label) {
    assertFiniteF32(val, label);
    if (val < 0) {
        throw new RangeError(`Invalid ${label}`);
    }
}

function expectedFlagsForTrack(track) {
    return track === TrackKind.MEDIA_FRAME ? HeaderFlags.DROPPABLE : HeaderFlags.RELIABLE;
}

export function encodeMultiplexPacket({ track, surfaceId, frame, seq, payload }) {
    const body = payload instanceof Uint8Array ? payload : new Uint8Array(payload);
    if (body.byteLength > MAX_PAYLOAD_BYTES) {
        throw new RangeError("ETV2 payload exceeds 16 MiB cap");
    }
    const packet = new Uint8Array(ETV2_HEADER_BYTES + body.byteLength);
    const view = new DataView(packet.buffer, packet.byteOffset, packet.byteLength);
    view.setUint32(0, ETV2_MAGIC, true);
    view.setUint16(4, ETV2_VERSION, true);
    view.setUint8(6, track & 0xff);
    view.setUint8(7, expectedFlagsForTrack(track));
    view.setUint32(8, surfaceId >>> 0, true);
    view.setUint32(12, body.byteLength >>> 0, true);
    view.setUint32(16, 0, true);
    view.setUint32(20, 0, true);
    view.setBigUint64(24, toBigU64(frame?.surfaceIncarnation ?? 0n), true);
    view.setBigUint64(32, toBigU64(frame?.presentationFrameId ?? 0n), true);
    view.setBigUint64(40, toBigU64(frame?.hitTestSnapshotId ?? 0n), true);
    view.setBigUint64(48, toBigU64(frame?.actionGen ?? 0n), true);
    view.setBigUint64(56, toBigU64(seq ?? 0n), true);
    packet.set(body, ETV2_HEADER_BYTES);
    const crc = computeMultiplexCrc32(packet.subarray(0, ETV2_HEADER_BYTES), body);
    view.setUint32(16, crc, true);
    return packet;
}

export function decodeMultiplexPacket(rawBytes) {
    const bytes = rawBytes instanceof Uint8Array ? rawBytes : new Uint8Array(rawBytes);
    if (bytes.byteLength < ETV2_HEADER_BYTES) {
        throw new Error("TruncatedPacket");
    }
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const magic = view.getUint32(0, true);
    if (magic !== ETV2_MAGIC) throw new Error("InvalidMagic");
    const version = view.getUint16(4, true);
    if (version !== ETV2_VERSION) throw new Error("UnsupportedVersion");
    const track = view.getUint8(6);
    if (track > TrackKind.RELIABLE_INPUT) throw new Error("InvalidTrack");
    const flags = view.getUint8(7);
    if (flags !== expectedFlagsForTrack(track)) throw new Error("InvalidFlags");
    const surfaceId = view.getUint32(8, true);
    const payloadLen = view.getUint32(12, true);
    const expectedCrc = view.getUint32(16, true);
    const reserved = view.getUint32(20, true);
    if (reserved !== 0) throw new Error("InvalidReserved");
    if (payloadLen > MAX_PAYLOAD_BYTES || bytes.byteLength !== ETV2_HEADER_BYTES + payloadLen) {
        throw new Error("PayloadLengthMismatch");
    }
    const payload = bytes.subarray(ETV2_HEADER_BYTES);
    const actualCrc = computeMultiplexCrc32(bytes.subarray(0, ETV2_HEADER_BYTES), payload);
    if (actualCrc !== expectedCrc) throw new Error("ChecksumMismatch");

    return {
        track,
        flags,
        surfaceId,
        payloadLen,
        crc32: expectedCrc,
        frame: {
            surfaceIncarnation: view.getBigUint64(24, true),
            presentationFrameId: view.getBigUint64(32, true),
            hitTestSnapshotId: view.getBigUint64(40, true),
            actionGen: view.getBigUint64(48, true),
        },
        seq: view.getBigUint64(56, true),
        payload,
    };
}

export function encodeMediaPayload(media, frameBytes) {
    const pixels = frameBytes instanceof Uint8Array ? frameBytes : new Uint8Array(frameBytes);
    const codec = media.codec ?? MediaCodec.RGBA8;
    const orientation = media.orientation ?? 0;
    const width = media.width >>> 0;
    const height = media.height >>> 0;
    const strideBytes = (media.strideBytes ?? (codec === MediaCodec.H264 ? 0 : width * 4)) >>> 0;
    const dirtyX = media.dirtyRect?.x ?? 0;
    const dirtyY = media.dirtyRect?.y ?? 0;
    const dirtyW = media.dirtyRect?.w ?? 0;
    const dirtyH = media.dirtyRect?.h ?? 0;
    const dpr = media.dpr ?? 1.0;
    const dprX100 = Math.round(dpr * 100);
    if (!Number.isInteger(codec) || codec < 0 || codec > MediaCodec.DIRTY_TILE_RGBA8) {
        throw new RangeError("InvalidMediaCodec");
    }
    if (!Number.isInteger(orientation) || orientation < 0 || orientation > 3) {
        throw new RangeError("InvalidOrientation");
    }
    if (width === 0 || height === 0 || width > MAX_DIMENSION || height > MAX_DIMENSION) {
        throw new RangeError("InvalidMediaDimensions");
    }
    if (!Number.isFinite(dpr) || !Number.isFinite(dprX100) || dprX100 < 50 || dprX100 > 400) {
        throw new RangeError("InvalidDpr");
    }
    if (!Number.isInteger(dirtyX) || !Number.isInteger(dirtyY) || !Number.isInteger(dirtyW) || !Number.isInteger(dirtyH) ||
        dirtyX < 0 || dirtyY < 0 || dirtyW < 0 || dirtyH < 0 ||
        dirtyX + dirtyW > width || dirtyY + dirtyH > height)
    {
        throw new RangeError("InvalidDirtyRect");
    }
    if (pixels.byteLength === 0 || pixels.byteLength > MAX_PAYLOAD_BYTES - MEDIA_HEADER_BYTES) {
        throw new RangeError("EmptyMediaFrame");
    }
    if (codec === MediaCodec.RGBA8 && (strideBytes < width * 4 || pixels.byteLength < strideBytes * height)) {
        throw new RangeError("InvalidRgba8Stride");
    }
    if (codec === MediaCodec.DIRTY_TILE_RGBA8 && (dirtyW === 0 || dirtyH === 0 || strideBytes < dirtyW * 4 || pixels.byteLength < strideBytes * dirtyH)) {
        throw new RangeError("InvalidDirtyTileStride");
    }
    const out = new Uint8Array(MEDIA_HEADER_BYTES + pixels.byteLength);
    const view = new DataView(out.buffer);
    view.setUint8(0, codec & 0xff);
    view.setUint8(1, orientation & 0xff);
    view.setUint8(2, media.keyframe === false ? 0 : 1);
    view.setUint8(3, 0);
    view.setUint32(4, width, true);
    view.setUint32(8, height, true);
    view.setUint32(12, strideBytes, true);
    view.setUint16(16, dirtyX & 0xffff, true);
    view.setUint16(18, dirtyY & 0xffff, true);
    view.setUint16(20, dirtyW & 0xffff, true);
    view.setUint16(22, dirtyH & 0xffff, true);
    view.setUint16(24, dprX100 & 0xffff, true);
    view.setUint16(26, 0, true);
    view.setUint32(28, (media.timestampMs ?? 0) >>> 0, true);
    out.set(pixels, MEDIA_HEADER_BYTES);
    return out;
}

export function decodeMediaPayload(payload) {
    const bytes = payload instanceof Uint8Array ? payload : new Uint8Array(payload);
    if (bytes.byteLength <= MEDIA_HEADER_BYTES) throw new Error("InvalidMediaHeader");
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const codec = view.getUint8(0);
    if (codec > MediaCodec.DIRTY_TILE_RGBA8) throw new Error("InvalidMediaCodec");
    const orientation = view.getUint8(1);
    if (orientation > 3) throw new Error("InvalidMediaHeader");
    const flags = view.getUint8(2);
    const reserved = view.getUint8(3);
    const width = view.getUint32(4, true);
    const height = view.getUint32(8, true);
    const strideBytes = view.getUint32(12, true);
    const dirtyX = view.getUint16(16, true);
    const dirtyY = view.getUint16(18, true);
    const dirtyW = view.getUint16(20, true);
    const dirtyH = view.getUint16(22, true);
    const dprX100 = view.getUint16(24, true);
    const reserved2 = view.getUint16(26, true);
    const timestampMs = view.getUint32(28, true);
    if (reserved !== 0 || reserved2 !== 0 || width === 0 || height === 0 || width > MAX_DIMENSION || height > MAX_DIMENSION) {
        throw new Error("InvalidMediaHeader");
    }
    if (dprX100 < 50 || dprX100 > 400 || dirtyX + dirtyW > width || dirtyY + dirtyH > height) {
        throw new Error("InvalidMediaHeader");
    }
    const data = bytes.subarray(MEDIA_HEADER_BYTES);
    if (codec === MediaCodec.RGBA8 && (strideBytes < width * 4 || data.byteLength < strideBytes * height)) {
        throw new Error("InvalidMediaHeader");
    }
    if (codec === MediaCodec.DIRTY_TILE_RGBA8 && (dirtyW === 0 || dirtyH === 0 || strideBytes < dirtyW * 4 || data.byteLength < strideBytes * dirtyH)) {
        throw new Error("InvalidMediaHeader");
    }
    return {
        codec,
        orientation,
        keyframe: (flags & 1) !== 0,
        width,
        height,
        strideBytes,
        dirtyRect: { x: dirtyX, y: dirtyY, w: dirtyW, h: dirtyH },
        dpr: dprX100 / 100,
        timestampMs,
        data,
    };
}

export function encodeDeviceCapsPayload(caps) {
    const platform = caps.platform ?? BridgePlatform.IOS;
    const orientation = caps.orientation ?? 0;
    const widthDp = (caps.widthDp ?? 390) >>> 0;
    const heightDp = (caps.heightDp ?? 844) >>> 0;
    const dpr = caps.dpr ?? 3.0;
    const dprX100 = Math.round(dpr * 100);
    const rawMaxTouch = caps.maxTouchPoints ?? MAX_TOUCH_POINTS;
    const top = caps.safeArea?.top ?? 0;
    const right = caps.safeArea?.right ?? 0;
    const bottom = caps.safeArea?.bottom ?? 0;
    const left = caps.safeArea?.left ?? 0;
    const keyboardInsetBottom = caps.keyboardInsetBottom ?? 0;

    if (!Number.isInteger(platform) || platform < 0 || platform > BridgePlatform.DESKTOP) {
        throw new RangeError("InvalidDeviceCaps");
    }
    if (!Number.isInteger(orientation) || orientation < 0 || orientation > 3) {
        throw new RangeError("InvalidDeviceCaps");
    }
    if (widthDp === 0 || heightDp === 0 || widthDp > MAX_DIMENSION || heightDp > MAX_DIMENSION) {
        throw new RangeError("InvalidDeviceCaps");
    }
    if (!Number.isFinite(dpr) || !Number.isFinite(dprX100) || dprX100 < 50 || dprX100 > 400) {
        throw new RangeError("InvalidDeviceCaps");
    }
    if (!Number.isInteger(rawMaxTouch) || rawMaxTouch < 1 || rawMaxTouch > MAX_TOUCH_POINTS) {
        throw new RangeError("InvalidDeviceCaps");
    }
    assertFiniteNonNegative(top, "safeArea.top");
    assertFiniteNonNegative(right, "safeArea.right");
    assertFiniteNonNegative(bottom, "safeArea.bottom");
    assertFiniteNonNegative(left, "safeArea.left");
    assertFiniteNonNegative(keyboardInsetBottom, "keyboardInsetBottom");

    const out = new Uint8Array(DEVICE_CAPS_BYTES);
    const view = new DataView(out.buffer);
    view.setUint8(0, BridgeInputKind.DEVICE_CAPS);
    view.setUint8(1, platform & 0xff);
    view.setUint8(2, orientation & 0xff);
    view.setUint8(3, (caps.codecMask ?? 0x03) & 0xff);
    view.setUint32(4, widthDp, true);
    view.setUint32(8, heightDp, true);
    view.setUint16(12, dprX100, true);
    view.setUint8(14, rawMaxTouch);
    view.setUint8(15, 0);
    view.setFloat32(16, top, true);
    view.setFloat32(20, right, true);
    view.setFloat32(24, bottom, true);
    view.setFloat32(28, left, true);
    view.setFloat32(32, keyboardInsetBottom, true);
    view.setUint16(36, (caps.surfaceCapsMask ?? 0x007f) & 0xffff, true);
    return out;
}

export function decodeDeviceCapsPayload(payload) {
    const bytes = payload instanceof Uint8Array ? payload : new Uint8Array(payload);
    if (bytes.byteLength !== DEVICE_CAPS_BYTES || bytes[0] !== BridgeInputKind.DEVICE_CAPS) {
        throw new Error("InvalidDeviceCaps");
    }
    if (bytes[15] !== 0) throw new Error("InvalidDeviceCaps");
    for (let i = 38; i < DEVICE_CAPS_BYTES; i++) {
        if (bytes[i] !== 0) throw new Error("InvalidDeviceCaps");
    }
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const platform = view.getUint8(1);
    const orientation = view.getUint8(2);
    const widthDp = view.getUint32(4, true);
    const heightDp = view.getUint32(8, true);
    const dprX100 = view.getUint16(12, true);
    const maxTouchPoints = view.getUint8(14);
    const top = view.getFloat32(16, true);
    const right = view.getFloat32(20, true);
    const bottom = view.getFloat32(24, true);
    const left = view.getFloat32(28, true);
    const keyboardInsetBottom = view.getFloat32(32, true);

    if (platform > BridgePlatform.DESKTOP || orientation > 3) throw new Error("InvalidDeviceCaps");
    if (widthDp === 0 || heightDp === 0 || widthDp > MAX_DIMENSION || heightDp > MAX_DIMENSION) {
        throw new Error("InvalidDeviceCaps");
    }
    if (dprX100 < 50 || dprX100 > 400 || maxTouchPoints === 0 || maxTouchPoints > MAX_TOUCH_POINTS) {
        throw new Error("InvalidDeviceCaps");
    }
    if (!Number.isFinite(top) || top < 0 ||
        !Number.isFinite(right) || right < 0 ||
        !Number.isFinite(bottom) || bottom < 0 ||
        !Number.isFinite(left) || left < 0 ||
        !Number.isFinite(keyboardInsetBottom) || keyboardInsetBottom < 0)
    {
        throw new Error("InvalidDeviceCaps");
    }

    return {
        platform,
        orientation,
        codecMask: view.getUint8(3),
        widthDp,
        heightDp,
        dpr: dprX100 / 100,
        maxTouchPoints,
        safeArea: { top, right, bottom, left },
        keyboardInsetBottom,
        surfaceCapsMask: view.getUint16(36, true),
    };
}

export function encodeTouchBatchPayload(batch) {
    const points = batch.points ?? [];
    if (points.length === 0 || points.length > MAX_TOUCH_POINTS) {
        throw new RangeError("InvalidTouchBatch");
    }
    const viewportW = (batch.viewportW ?? 390) >>> 0;
    const viewportH = (batch.viewportH ?? 844) >>> 0;
    if (viewportW === 0 || viewportH === 0 || viewportW > MAX_DIMENSION || viewportH > MAX_DIMENSION) {
        throw new RangeError("InvalidTouchBatch");
    }
    const out = new Uint8Array(TOUCH_BATCH_HEADER_BYTES + points.length * WIRE_TOUCH_POINT_BYTES);
    const view = new DataView(out.buffer);
    view.setUint8(0, BridgeInputKind.TOUCH_BATCH);
    view.setUint8(1, points.length);
    view.setUint16(2, (batch.flags ?? 0) & 0xffff, true);
    view.setUint32(4, (batch.timestampMs ?? 0) >>> 0, true);
    view.setUint32(8, viewportW, true);
    view.setUint32(12, viewportH, true);
    for (let i = 0; i < points.length; i++) {
        const pt = points[i];
        const base = TOUCH_BATCH_HEADER_BYTES + i * WIRE_TOUCH_POINT_BYTES;
        const phase = pt.phase ?? TouchPhase.BEGAN;
        const pressure = pt.pressure ?? 1.0;
        const radiusPx = pt.radiusPx ?? 12.0;
        if (!Number.isInteger(phase) || phase < 0 || phase > TouchPhase.CANCELLED) {
            throw new RangeError("InvalidTouchPhase");
        }
        if (typeof pt.x !== "number" || !Number.isFinite(pt.x) || !Number.isFinite(Math.fround(pt.x)) ||
            typeof pt.y !== "number" || !Number.isFinite(pt.y) || !Number.isFinite(Math.fround(pt.y)))
        {
            throw new RangeError("NonFiniteTouchCoordinate");
        }
        if (typeof pressure !== "number" || !Number.isFinite(pressure) || !Number.isFinite(Math.fround(pressure)) || pressure < 0 || pressure > 1) {
            throw new RangeError("InvalidTouchPressure");
        }
        if (typeof radiusPx !== "number" || !Number.isFinite(radiusPx) || !Number.isFinite(Math.fround(radiusPx)) || radiusPx < 0) {
            throw new RangeError("InvalidTouchRadius");
        }
        view.setUint32(base, (pt.touchId ?? i + 1) >>> 0, true);
        view.setUint8(base + 4, phase & 0xff);
        view.setUint8(base + 5, pt.isPrimary ? 1 : 0);
        view.setUint16(base + 6, 0, true);
        view.setFloat32(base + 8, pt.x, true);
        view.setFloat32(base + 12, pt.y, true);
        view.setFloat32(base + 16, pressure, true);
        view.setFloat32(base + 20, radiusPx, true);
    }
    return out;
}

export function decodeTouchBatchPayload(payload) {
    const bytes = payload instanceof Uint8Array ? payload : new Uint8Array(payload);
    if (bytes.byteLength < TOUCH_BATCH_HEADER_BYTES || bytes[0] !== BridgeInputKind.TOUCH_BATCH) {
        throw new Error("InvalidTouchBatch");
    }
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const count = view.getUint8(1);
    if (count === 0 || count > MAX_TOUCH_POINTS) throw new Error("InvalidTouchBatch");
    if (bytes.byteLength !== TOUCH_BATCH_HEADER_BYTES + count * WIRE_TOUCH_POINT_BYTES) {
        throw new Error("InvalidTouchBatch");
    }
    const viewportW = view.getUint32(8, true);
    const viewportH = view.getUint32(12, true);
    if (viewportW === 0 || viewportH === 0 || viewportW > MAX_DIMENSION || viewportH > MAX_DIMENSION) {
        throw new Error("InvalidTouchBatch");
    }
    const points = [];
    for (let i = 0; i < count; i++) {
        const base = TOUCH_BATCH_HEADER_BYTES + i * WIRE_TOUCH_POINT_BYTES;
        if (bytes[base + 6] !== 0 || bytes[base + 7] !== 0) throw new Error("InvalidTouchBatch");
        const phase = view.getUint8(base + 4);
        const x = view.getFloat32(base + 8, true);
        const y = view.getFloat32(base + 12, true);
        const pressure = view.getFloat32(base + 16, true);
        const radiusPx = view.getFloat32(base + 20, true);
        if (phase > TouchPhase.CANCELLED ||
            !Number.isFinite(x) || !Number.isFinite(y) ||
            !Number.isFinite(pressure) || pressure < 0 || pressure > 1 ||
            !Number.isFinite(radiusPx) || radiusPx < 0)
        {
            throw new Error("InvalidTouchBatch");
        }
        points.push({
            touchId: view.getUint32(base, true),
            phase,
            isPrimary: view.getUint8(base + 5) !== 0,
            x,
            y,
            pressure,
            radiusPx,
        });
    }
    return {
        flags: view.getUint16(2, true),
        timestampMs: view.getUint32(4, true),
        viewportW,
        viewportH,
        points,
    };
}

export function encodeSemanticActionPayload(action) {
    const actionKind = action.actionKind ?? SemanticActionKind.INVOKE;
    const x = action.x ?? 0;
    const y = action.y ?? 0;
    const value = action.value ?? 0;
    if (!Number.isInteger(actionKind) || actionKind < 0 || actionKind > SemanticActionKind.TRANSFORM) {
        throw new RangeError("InvalidSemanticAction");
    }
    if (typeof x !== "number" || !Number.isFinite(x) || !Number.isFinite(Math.fround(x)) ||
        typeof y !== "number" || !Number.isFinite(y) || !Number.isFinite(Math.fround(y)) ||
        typeof value !== "number" || !Number.isFinite(value) || !Number.isFinite(Math.fround(value)))
    {
        throw new RangeError("InvalidSemanticAction");
    }
    const out = new Uint8Array(SEMANTIC_ACTION_BYTES);
    const view = new DataView(out.buffer);
    view.setUint8(0, BridgeInputKind.SEMANTIC_ACTION);
    view.setUint8(1, actionKind & 0xff);
    view.setUint16(2, 0, true);
    view.setUint32(4, (action.nodeId ?? 0) >>> 0, true);
    view.setFloat32(8, x, true);
    view.setFloat32(12, y, true);
    view.setFloat32(16, value, true);
    view.setUint32(20, (action.flags ?? 0) >>> 0, true);
    return out;
}

export function decodeSemanticActionPayload(payload) {
    const bytes = payload instanceof Uint8Array ? payload : new Uint8Array(payload);
    if (bytes.byteLength !== SEMANTIC_ACTION_BYTES || bytes[0] !== BridgeInputKind.SEMANTIC_ACTION) {
        throw new Error("InvalidSemanticAction");
    }
    if (bytes[2] !== 0 || bytes[3] !== 0) throw new Error("InvalidSemanticAction");
    for (let i = 24; i < SEMANTIC_ACTION_BYTES; i++) {
        if (bytes[i] !== 0) throw new Error("InvalidSemanticAction");
    }
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const actionKind = view.getUint8(1);
    const x = view.getFloat32(8, true);
    const y = view.getFloat32(12, true);
    const value = view.getFloat32(16, true);
    if (actionKind > SemanticActionKind.TRANSFORM ||
        !Number.isFinite(x) || !Number.isFinite(y) || !Number.isFinite(value))
    {
        throw new Error("InvalidSemanticAction");
    }
    return {
        actionKind,
        nodeId: view.getUint32(4, true),
        x,
        y,
        value,
        flags: view.getUint32(20, true),
    };
}

// One low-delay Annex B access unit per media packet. Parameter sets travel
// with each IDR, so the decoder never needs a separate avcC description.
function avcProfile(data, keyframe) {
    function prefix(i) {
        if (data[i] || data[i + 1]) return 0;
        if (data[i + 2] === 1) return 3;
        return data[i + 2] === 0 && data[i + 3] === 1 ? 4 : 0;
    }
    let count = 0, codec = null, pps = false, slices = false;
    for (let i = 0; i < data.length;) {
        const start = prefix(i);
        if (!start || ++count > 256) throw new Error("InvalidAnnexB");
        const head = i + start;
        i = head;
        while (i < data.length && !prefix(i)) ++i;
        let end = i;
        while (end > head && data[end - 1] === 0) --end;
        const nal = data[head], type = nal & 31;
        if (end - head < 2 || (nal & 128) ||
            ((type === 5 || type === 7 || type === 8) && !(nal & 96))) throw new Error("InvalidNal");
        if (type === 7 && keyframe && !codec && end - head >= 4) {
            codec = "avc1." + Array.from(data.subarray(head + 1, head + 4),
                b => b.toString(16).padStart(2, "0")).join("");
        } else if (type === 8 && codec && !pps) {
            pps = true;
        } else if (keyframe ? type === 5 && pps : type === 1) {
            slices = true;
        } else if (!(type === 9 && count === 1) && !(type === 6 && !slices)) {
            throw new Error("InvalidAccessUnit");
        }
    }
    if (!slices) throw new Error("MissingSlice");
    return codec;
}

const MAX_VIDEO_IN_FLIGHT = 3;
const VIDEO_DEADLINE_MS = 250;

// Only the decoder owns work in flight. No promises or flushes on the
// reliable input path. A broken prediction chain resumes at the next IDR.
class AvcReceiver {
    constructor(context, bridge) {
        this.context = context;
        this.bridge = bridge;
        this.decoder = null;
        this.pending = new Map();
        this.ticket = 0;
        this.bytes = 0;
    }

    reset() {
        const decoder = this.decoder;
        this.decoder = null;
        this.last = null;
        for (const job of this.pending.values()) clearTimeout(job.timer);
        this.pending.clear();
        this.bytes = 0;
        if (decoder && decoder.state !== "closed") decoder.close();
    }

    fail(decoder, error) {
        if (decoder !== this.decoder) return;
        this.reset();
        this.bridge.onError?.(error);
    }

    output(decoder, frame) {
        try {
            if (decoder !== this.decoder) return;
            const job = this.pending.get(frame.timestamp);
            if (!job) return;
            this.pending.delete(frame.timestamp);
            this.bytes -= job.size;
            clearTimeout(job.timer);
            if (frame.timestamp < this.presented || performance.now() > job.deadline) return;
            if (frame.displayWidth !== job.width || frame.displayHeight !== job.height) {
                throw new Error("UnexpectedVideoDimensions");
            }
            const ctx = this.context;
            if (ctx.canvas.width !== job.width) ctx.canvas.width = job.width;
            if (ctx.canvas.height !== job.height) ctx.canvas.height = job.height;
            ctx.drawImage(frame, 0, 0);
            this.presented = frame.timestamp;
            this.bridge.latestFrame = job.identity;
            this.bridge.stats.videoFramesPresented++;
        } catch (error) {
            this.fail(decoder, error);
        } finally {
            frame.close();
        }
    }

    submit(pkt, media) {
        const { width, height, orientation, dpr, dirtyRect: r, data, keyframe } = media;
        const { surfaceIncarnation, presentationFrameId } = pkt.frame;
        if (!surfaceIncarnation || !presentationFrameId || pkt.payload[2] > 1 ||
            media.strideBytes || r.x || r.y || r.w || r.h) throw new Error("InvalidVideoHeader");
        const codec = avcProfile(data, keyframe);
        const prev = this.last;
        const continuous = prev && prev.surfaceIncarnation === surfaceIncarnation &&
            prev.seq + 1n === pkt.seq && prev.width === width && prev.height === height &&
            prev.dpr === dpr && prev.orientation === orientation;
        const full = this.pending.size >= MAX_VIDEO_IN_FLIGHT || this.bytes + data.length > MAX_PAYLOAD_BYTES;
        if (!continuous || full || (keyframe && codec !== prev.codec)) {
            this.reset();
            if (!keyframe) return full ? "video_backpressure" : "video_needs_keyframe";
        }
        if (!this.decoder) {
            const decoder = new VideoDecoder({
                output: frame => this.output(decoder, frame),
                error: error => this.fail(decoder, error),
            });
            this.decoder = decoder;
            this.presented = 0;
            decoder.configure({ codec, codedWidth: width, codedHeight: height, optimizeForLatency: true });
        }
        const decoder = this.decoder;
        const timestamp = ++this.ticket;
        const chunk = new EncodedVideoChunk({ type: keyframe ? "key" : "delta", timestamp, data });
        const timer = setTimeout(() => {
            if (this.pending.has(timestamp)) this.fail(decoder, new Error("VideoDecodeTimeout"));
        }, VIDEO_DEADLINE_MS);
        this.pending.set(timestamp, {
            identity: { ...pkt.frame }, size: data.length, width, height, timer, deadline: performance.now() + VIDEO_DEADLINE_MS,
        });
        this.bytes += data.length;
        this.last = { seq: pkt.seq, surfaceIncarnation, width, height, orientation, dpr, codec: codec ?? prev.codec };
        decoder.decode(chunk);
        return null;
    }
}

export class EtchV2MobileBridge {
    constructor(options = {}) {
        this.surfaceId = (options.surfaceId ?? 1) >>> 0;
        if (this.surfaceId === 0) throw new RangeError("surfaceId must be non-zero");
        this.transport = options.transport ?? null;
        this.sandboxTarget = options.sandboxTarget ?? null;
        if (this.sandboxTarget != null) {
            if (typeof options.targetOrigin !== "string" || options.targetOrigin.length === 0 || options.targetOrigin === "*") {
                throw new RangeError("targetOrigin must be an explicit non-wildcard origin when sandboxTarget is set");
            }
            this.targetOrigin = options.targetOrigin;
        } else {
            this.targetOrigin = options.targetOrigin ?? null;
        }
        this.onFrame = options.onFrame ?? null;
        this.onExpiredFrame = options.onExpiredFrame ?? null;
        this.onError = options.onError ?? null;
        const context = options.h264Canvas && typeof VideoDecoder === "function" &&
            typeof EncodedVideoChunk === "function" && options.h264Canvas.getContext("2d");
        this.video = context ? new AvcReceiver(context, this) : null;
        this.rxPresentation = 0n;

        this.latestFrame = {
            surfaceIncarnation: 0n,
            presentationFrameId: 0n,
            hitTestSnapshotId: 0n,
            actionGen: 0n,
        };
        this.latestCaps = null;
        this.rxMediaIncarnation = 0n;
        this.rxMediaSeq = 0n;
        this.txReliableSeq = 0n;
        this.closed = false;

        this.stats = {
            mediaFramesReceived: 0,
            videoFramesPresented: 0,
            mediaFramesDroppedStale: 0,
            reliableSent: 0,
            malformedDropped: 0,
            sandboxMessagesHandled: 0,
        };
        this.assertInvariants();
    }

    attachWebSocket(ws) {
        if (this.closed) throw new Error("BridgeClosed");
        if (this._detachWs) {
            this._detachWs();
            this._detachWs = null;
        }
        this.video?.reset();
        this.transport = ws;
        if ("binaryType" in ws) {
            ws.binaryType = "arraybuffer";
        }
        const onMessage = (event) => {
            if (this.closed || this.transport !== ws) return;
            const data = event?.data ?? event;
            if (data instanceof ArrayBuffer || ArrayBuffer.isView(data)) {
                this.ingestWirePacket(data instanceof ArrayBuffer ? new Uint8Array(data) : new Uint8Array(data.buffer, data.byteOffset, data.byteLength));
            }
        };
        if (typeof ws.addEventListener === "function") {
            ws.addEventListener("message", onMessage);
            this._detachWs = () => ws.removeEventListener("message", onMessage);
        } else {
            ws.onmessage = onMessage;
            this._detachWs = () => { ws.onmessage = null; };
        }
        this.assertInvariants();
    }

    ingestWirePacket(rawBytes) {
        if (this.closed) return null;
        let pkt;
        try {
            pkt = decodeMultiplexPacket(rawBytes);
        } catch (err) {
            this.stats.malformedDropped += 1;
            if (this.onError) this.onError(err);
            this.assertInvariants();
            return null;
        }
        if (pkt.surfaceId !== this.surfaceId) {
            this.stats.malformedDropped += 1;
            this.assertInvariants();
            return null;
        }
        if (pkt.track !== TrackKind.MEDIA_FRAME) {
            this.assertInvariants();
            return pkt;
        }
        if (pkt.seq === 0n ||
            pkt.frame.surfaceIncarnation < this.rxMediaIncarnation ||
            (pkt.frame.surfaceIncarnation === this.rxMediaIncarnation && pkt.seq <= this.rxMediaSeq))
        {
            this.stats.mediaFramesDroppedStale += 1;
            this.assertInvariants();
            return { dropped: true, reason: "stale_media_seq", seq: pkt.seq };
        }

        let media;
        try {
            media = decodeMediaPayload(pkt.payload);
        } catch (err) {
            this.stats.malformedDropped += 1;
            if (this.onError) this.onError(err);
            this.assertInvariants();
            return null;
        }

        if (media.codec === MediaCodec.H264) {
            const drop = reason => ({ dropped: true, reason, seq: pkt.seq });
            if (!this.video || (this.latestCaps && !(this.latestCaps.codecMask & (1 << MediaCodec.H264)))) {
                return drop("video_disabled");
            }
            if (pkt.frame.surfaceIncarnation === this.rxMediaIncarnation &&
                pkt.frame.presentationFrameId <= this.rxPresentation) {
                this.stats.mediaFramesDroppedStale++;
                return drop("stale_presentation");
            }
            let reason;
            try {
                reason = this.video.submit(pkt, media);
            } catch (error) {
                this.video.reset();
                this.stats.malformedDropped++;
                this.onError?.(error);
                return null;
            }
            this.rxMediaIncarnation = pkt.frame.surfaceIncarnation;
            this.rxMediaSeq = pkt.seq;
            this.rxPresentation = pkt.frame.presentationFrameId;
            if (reason) return drop(reason);
            this.stats.mediaFramesReceived++;
            // Input stays bound to the last actually drawn frame.
            return { queued: true, seq: pkt.seq };
        }

        this.video?.reset();
        this.rxPresentation = pkt.frame.presentationFrameId;
        this.rxMediaIncarnation = pkt.frame.surfaceIncarnation;
        this.rxMediaSeq = pkt.seq;
        this.latestFrame = { ...pkt.frame };
        this.stats.mediaFramesReceived += 1;

        const exactBytes = new Uint8Array(media.data.byteLength);
        exactBytes.set(media.data);

        const frameEvent = {
            type: "etch:frame",
            surfaceId: this.surfaceId,
            seq: pkt.seq,
            frameIdentity: { ...this.latestFrame },
            codec: media.codec,
            orientation: media.orientation,
            keyframe: media.keyframe,
            width: media.width,
            height: media.height,
            strideBytes: media.strideBytes,
            dirtyRect: media.dirtyRect,
            dpr: media.dpr,
            timestampMs: media.timestampMs,
            buffer: exactBytes.buffer,
        };

        if (this.onFrame) this.onFrame(frameEvent);
        if (!this.closed &&
            this.rxMediaIncarnation === pkt.frame.surfaceIncarnation &&
            this.rxMediaSeq === pkt.seq &&
            this.sandboxTarget &&
            typeof this.sandboxTarget.postMessage === "function")
        {
            const copy = frameEvent.buffer.slice(0);
            this.sandboxTarget.postMessage(
                { ...frameEvent, buffer: copy },
                this.targetOrigin,
                [copy],
            );
        }
        this.assertInvariants();
        return frameEvent;
    }

    sendDeviceCaps(caps) {
        if (this.closed) throw new Error("BridgeClosed");
        const h264 = 1 << MediaCodec.H264;
        const mask = caps.codecMask ?? 0x03;
        const codecMask = this.video ? (caps.codecMask ?? (mask | h264)) : (mask & ~h264);
        const payload = encodeDeviceCapsPayload({ ...caps, codecMask });
        const decodedCaps = decodeDeviceCapsPayload(payload);
        const nextSeq = this.txReliableSeq + 1n;
        const packet = encodeMultiplexPacket({
            track: TrackKind.RELIABLE_INPUT,
            surfaceId: this.surfaceId,
            frame: this.latestFrame,
            seq: nextSeq,
            payload,
        });
        this._sendBinary(packet);
        this.txReliableSeq = nextSeq;
        this.latestCaps = decodedCaps;
        if (!(codecMask & h264)) this.video?.reset();
        this.stats.reliableSent += 1;
        this.assertInvariants();
        return packet;
    }

    sendTouchBatch(batch, frameOverride = null) {
        if (this.closed) throw new Error("BridgeClosed");
        const frame = frameOverride ?? this.latestFrame;
        const payload = encodeTouchBatchPayload(batch);
        const nextSeq = this.txReliableSeq + 1n;
        const packet = encodeMultiplexPacket({
            track: TrackKind.RELIABLE_INPUT,
            surfaceId: this.surfaceId,
            frame,
            seq: nextSeq,
            payload,
        });
        this._sendBinary(packet);
        this.txReliableSeq = nextSeq;
        this.stats.reliableSent += 1;
        this.assertInvariants();
        return packet;
    }

    sendSemanticAction(action, frameOverride = null) {
        if (this.closed) throw new Error("BridgeClosed");
        const frame = frameOverride ?? this.latestFrame;
        const payload = encodeSemanticActionPayload(action);
        const nextSeq = this.txReliableSeq + 1n;
        const packet = encodeMultiplexPacket({
            track: TrackKind.RELIABLE_INPUT,
            surfaceId: this.surfaceId,
            frame,
            seq: nextSeq,
            payload,
        });
        this._sendBinary(packet);
        this.txReliableSeq = nextSeq;
        this.stats.reliableSent += 1;
        this.assertInvariants();
        return packet;
    }

    handleSandboxMessage(message) {
        if (this.closed || !message || typeof message !== "object") return null;
        this.stats.sandboxMessagesHandled += 1;
        switch (message.type) {
            case "etch:device_caps":
                return this.sendDeviceCaps(message.caps ?? message);
            case "etch:touch":
                if (!message.frameIdentity) {
                    throw new RangeError("MissingFrameIdentity");
                }
                return this.sendTouchBatch(message.batch ?? message, message.frameIdentity);
            case "etch:action": {
                const act = message.action ?? message;
                if ((((act.flags ?? 0) & SemanticActionFlags.SPATIAL) !== 0) && !message.frameIdentity) {
                    throw new RangeError("MissingFrameIdentity");
                }
                return this.sendSemanticAction(act, message.frameIdentity ?? null);
            }
            case "etch:expired_frame":
                if (this.onExpiredFrame) this.onExpiredFrame(message);
                this.assertInvariants();
                return message;
            default:
                this.assertInvariants();
                return null;
        }
    }

    _sendBinary(packet) {
        if (this.transport && typeof this.transport.send === "function") {
            this.transport.send(packet);
        }
    }

    destroy() {
        this.video?.reset();
        if (this._detachWs) {
            this._detachWs();
            this._detachWs = null;
        }
        this.transport = null;
        this.sandboxTarget = null;
        this.closed = true;
        this.assertInvariants();
    }

    assertInvariants() {
        if (this.surfaceId === 0) throw new Error("InvariantViolation: surfaceId == 0");
        if (this.rxMediaIncarnation < 0n || this.rxMediaSeq < 0n || this.txReliableSeq < 0n) {
            throw new Error("InvariantViolation: negative sequence");
        }
        if (this.stats.mediaFramesReceived > 0 && this.rxMediaSeq === 0n) {
            throw new Error("InvariantViolation: mediaFramesReceived > 0 with rxMediaSeq == 0");
        }
        if (BigInt(this.stats.reliableSent) !== this.txReliableSeq) {
            throw new Error("InvariantViolation: reliableSent != txReliableSeq");
        }
        if (this.closed && (this.transport !== null || this.sandboxTarget !== null)) {
            throw new Error("InvariantViolation: closed bridge still holds transport/sandbox");
        }
    }
}
