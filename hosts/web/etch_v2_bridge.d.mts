export const ETV2_MAGIC: 0x32565445;
export const ETV2_VERSION: 2;
export const ETV2_HEADER_BYTES: 64;
export const MEDIA_HEADER_BYTES: 32;
export const TOUCH_BATCH_HEADER_BYTES: 16;
export const WIRE_TOUCH_POINT_BYTES: 24;
export const DEVICE_CAPS_BYTES: 48;
export const SEMANTIC_ACTION_BYTES: 32;
export const MAX_TOUCH_POINTS: 10;
export const MAX_DIMENSION: 8192;
export const MAX_PAYLOAD_BYTES: 16777216;

export const TrackKind: Readonly<{
    NATIVE_PATCH: 0;
    ETCH_GPU: 1;
    MEDIA_FRAME: 2;
    SEMANTIC_SNAPSHOT: 3;
    RELIABLE_INPUT: 4;
}>;

export const HeaderFlags: Readonly<{
    DROPPABLE: 1;
    RELIABLE: 2;
}>;

export const MediaCodec: Readonly<{
    RGBA8: 0;
    JPEG: 1;
    WEBP: 2;
    H264: 3;
    DIRTY_TILE_RGBA8: 4;
}>;

export const BridgePlatform: Readonly<{
    UNKNOWN: 0;
    IOS: 1;
    ANDROID: 2;
    WEB: 3;
    DESKTOP: 4;
}>;

export const BridgeInputKind: Readonly<{
    TOUCH_BATCH: 1;
    DEVICE_CAPS: 2;
    SEMANTIC_ACTION: 3;
}>;

export const TouchPhase: Readonly<{
    BEGAN: 0;
    MOVED: 1;
    ENDED: 2;
    CANCELLED: 3;
}>;

export const SemanticActionKind: Readonly<{
    INVOKE: 0;
    TOGGLE: 1;
    FOCUS: 2;
    SET_VALUE: 3;
    SCROLL: 4;
    NAVIGATE: 5;
    PICK: 6;
    SELECT: 7;
    INSPECT: 8;
    TRANSFORM: 9;
}>;

export const TouchBatchFlags: Readonly<{
    RESOLVE_SPATIAL: 1;
}>;

export const SemanticActionFlags: Readonly<{
    SPATIAL: 1;
    ALLOW_REVALIDATE: 2;
}>;

export interface FrameIdentity {
    surfaceIncarnation: bigint;
    presentationFrameId: bigint;
    hitTestSnapshotId: bigint;
    actionGen: bigint;
}

export interface DecodedMultiplexPacket {
    track: number;
    flags: number;
    surfaceId: number;
    payloadLen: number;
    crc32: number;
    frame: FrameIdentity;
    seq: bigint;
    payload: Uint8Array;
}

export interface DirtyRect {
    x: number;
    y: number;
    w: number;
    h: number;
}

export interface MediaPayloadInput {
    codec?: number;
    orientation?: number;
    keyframe?: boolean;
    width: number;
    height: number;
    strideBytes?: number;
    dirtyRect?: Partial<DirtyRect>;
    dpr?: number;
    timestampMs?: number;
}

export interface DecodedMediaPayload {
    codec: number;
    orientation: number;
    keyframe: boolean;
    width: number;
    height: number;
    strideBytes: number;
    dirtyRect: DirtyRect;
    dpr: number;
    timestampMs: number;
    data: Uint8Array;
}

export interface SafeAreaInsets {
    top: number;
    right: number;
    bottom: number;
    left: number;
}

export interface DeviceCaps {
    platform?: number;
    orientation?: number;
    codecMask?: number;
    widthDp?: number;
    heightDp?: number;
    dpr?: number;
    maxTouchPoints?: number;
    safeArea?: Partial<SafeAreaInsets>;
    keyboardInsetBottom?: number;
    surfaceCapsMask?: number;
}

export interface DecodedDeviceCaps {
    platform: number;
    orientation: number;
    codecMask: number;
    widthDp: number;
    heightDp: number;
    dpr: number;
    maxTouchPoints: number;
    safeArea: SafeAreaInsets;
    keyboardInsetBottom: number;
    surfaceCapsMask: number;
}

export interface TouchPointInput {
    touchId?: number;
    phase?: number;
    isPrimary?: boolean;
    x: number;
    y: number;
    pressure?: number;
    radiusPx?: number;
}

export interface DecodedTouchPoint {
    touchId: number;
    phase: number;
    isPrimary: boolean;
    x: number;
    y: number;
    pressure: number;
    radiusPx: number;
}

export interface TouchBatchInput {
    flags?: number;
    timestampMs?: number;
    viewportW?: number;
    viewportH?: number;
    points: TouchPointInput[];
}

export interface DecodedTouchBatch {
    flags: number;
    timestampMs: number;
    viewportW: number;
    viewportH: number;
    points: DecodedTouchPoint[];
}

export interface SemanticActionInput {
    actionKind?: number;
    nodeId?: number;
    x?: number;
    y?: number;
    value?: number;
    flags?: number;
}

export interface DecodedSemanticAction {
    actionKind: number;
    nodeId: number;
    x: number;
    y: number;
    value: number;
    flags: number;
}

export interface EtchFrameEvent {
    type: "etch:frame";
    surfaceId: number;
    seq: bigint;
    frameIdentity: FrameIdentity;
    codec: number;
    orientation: number;
    keyframe: boolean;
    width: number;
    height: number;
    strideBytes: number;
    dirtyRect: DirtyRect;
    dpr: number;
    timestampMs: number;
    buffer: ArrayBuffer;
}

export interface EtchV2MobileBridgeOptions {
    surfaceId?: number;
    /** Opt into low-delay Annex B H.264 on a dedicated canvas. Video is drawn
     * directly, without raw onFrame/sandbox delivery. The default caps mask
     * adds H.264 when WebCodecs is available. Explicit masks can disable it. */
    h264Canvas?: HTMLCanvasElement | OffscreenCanvas | null;
    transport?: { send(data: Uint8Array): void } | null;
    sandboxTarget?: { postMessage(message: unknown, targetOrigin: string, transfer?: Transferable[]): void } | null;
    targetOrigin?: string;
    onFrame?: ((event: EtchFrameEvent) => void) | null;
    onExpiredFrame?: ((event: Record<string, unknown>) => void) | null;
    onError?: ((error: Error) => void) | null;
}

export function crc32Update(crc: number, bytes: Uint8Array, offset?: number, length?: number): number;
export function computeMultiplexCrc32(headerBytes: Uint8Array, payloadBytes: Uint8Array): number;
export function encodeMultiplexPacket(opts: {
    track: number;
    surfaceId: number;
    frame?: Partial<FrameIdentity>;
    seq: bigint | number;
    payload: Uint8Array | ArrayBufferLike;
}): Uint8Array;
export function decodeMultiplexPacket(rawBytes: Uint8Array | ArrayBufferLike): DecodedMultiplexPacket;
export function encodeMediaPayload(media: MediaPayloadInput, frameBytes: Uint8Array | ArrayBufferLike): Uint8Array;
export function decodeMediaPayload(payload: Uint8Array | ArrayBufferLike): DecodedMediaPayload;
export function encodeDeviceCapsPayload(caps: DeviceCaps): Uint8Array;
export function decodeDeviceCapsPayload(payload: Uint8Array | ArrayBufferLike): DecodedDeviceCaps;
export function encodeTouchBatchPayload(batch: TouchBatchInput): Uint8Array;
export function decodeTouchBatchPayload(payload: Uint8Array | ArrayBufferLike): DecodedTouchBatch;
export function encodeSemanticActionPayload(action: SemanticActionInput): Uint8Array;
export function decodeSemanticActionPayload(payload: Uint8Array | ArrayBufferLike): DecodedSemanticAction;

export class EtchV2MobileBridge {
    surfaceId: number;
    latestFrame: FrameIdentity;
    latestCaps: DecodedDeviceCaps | null;
    rxMediaIncarnation: bigint;
    rxMediaSeq: bigint;
    txReliableSeq: bigint;
    closed: boolean;
    stats: {
        mediaFramesReceived: number;
        videoFramesPresented: number;
        mediaFramesDroppedStale: number;
        reliableSent: number;
        malformedDropped: number;
        sandboxMessagesHandled: number;
    };

    constructor(options?: EtchV2MobileBridgeOptions);
    attachWebSocket(ws: WebSocket): void;
    ingestWirePacket(rawBytes: Uint8Array | ArrayBufferLike): EtchFrameEvent | DecodedMultiplexPacket | { queued: true; seq: bigint } | { dropped: true; reason: string; seq: bigint } | null;
    sendDeviceCaps(caps: DeviceCaps): Uint8Array;
    sendTouchBatch(batch: TouchBatchInput, frameOverride?: FrameIdentity | null): Uint8Array;
    sendSemanticAction(action: SemanticActionInput, frameOverride?: FrameIdentity | null): Uint8Array;
    handleSandboxMessage(message: Record<string, unknown>): unknown;
    destroy(): void;
    assertInvariants(): void;
}
