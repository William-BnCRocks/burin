export declare const DOM_PATCH_MAGIC = 0xB0D7;
export declare const PATCH_SIZE = 128;
export declare const PATCH_FLAG_CHECKED: number;
export declare const PATCH_FLAG_FOCUSABLE: number;
export declare const PATCH_FLAG_FOCUSED: number;
export declare const PATCH_FLAG_RESYNC_BEGIN: number;
export declare const PATCH_FLAG_RESYNC_END: number;
export declare const PATCH_FLAG_TOGGLED: number;
export declare const ETCH_STAGE_ROOT_ID = 0xFFFFFFFE;

export type BurinDomPatchErrorCode =
  | "PATCH_BUFFER_TOO_LARGE"
  | "PATCH_OP_LIMIT_EXCEEDED"
  | "NODE_LIMIT_EXCEEDED"
  | "SURFACE_LIMIT_EXCEEDED"
  | "ISLAND_LIMIT_EXCEEDED"
  | "RESYNC_STATE_LIMIT_EXCEEDED"
  | "INVALID_NODE_ID"
  | "INVALID_ROLE"
  | "INVALID_RECT"
  | "INVALID_PARENT_SELF"
  | "INVALID_PARENT_MISSING"
  | "INVALID_PARENT_LEAF"
  | "INVALID_PARENT_CYCLE"
  | "TREE_DEPTH_EXCEEDED";

export interface BurinDomPatchLimits {
  maxPatchBytes?: number;
  maxPatchOps?: number;
  maxRetainedNodes?: number;
  maxRetainedSurfaces?: number;
  maxRetainedIslands?: number;
  maxResyncTrackedIds?: number;
  maxTreeDepth?: number;
}

export declare const DEFAULT_DOM_PATCH_LIMITS: Readonly<Required<BurinDomPatchLimits>>;

export declare class BurinDomPatchError extends Error {
  code: BurinDomPatchErrorCode;
  patchIndex: number;
  nodeId: number;
  parentId: number;
  surfaceId: number;
  limit: number | null;
  actual: number | null;
  constructor(code: BurinDomPatchErrorCode, message: string, details?: Record<string, unknown>);
}

export interface BurinPatchValidationResult {
  ok: boolean;
  patches?: BurinDecodedPatch[];
  error?: BurinDomPatchError;
}

export declare const OP_SET_TEXT = 1;
export declare const OP_SET_CHECKED = 2;
export declare const OP_SET_FOCUS = 3;
export declare const OP_SET_RECT = 4;
export declare const OP_INSERT_NODE = 5;
export declare const OP_REMOVE_NODE = 6;
export declare const OP_SET_HREF = 7;
export declare const OP_PUSH_ROUTE = 8;
export declare const OP_REPLACE_ROUTE = 9;
export declare const OP_MOUNT_ISLAND = 10;
export declare const OP_RESYNC = 11;
export declare const OP_REMOVE_SURFACE = 12;

export declare const ROLE_TAG: Readonly<{
  0: "div";
  1: "button";
  2: "button";
  3: "p";
  4: "span";
  5: "div";
  6: "h2";
  7: "nav";
  8: "a";
  9: "input";
  10: "canvas";
  11: "div";
  12: "button";
  [role: number]: string | undefined;
}>;
export declare const ROLE_NAME: Readonly<{
  0: "container";
  1: "button";
  2: "switch_ctrl";
  3: "text";
  4: "badge";
  5: "panel";
  6: "heading";
  7: "nav";
  8: "link";
  9: "input";
  10: "canvas_island";
  11: "tablist";
  12: "tab";
  [role: number]: string | undefined;
}>;

export declare const WEBGL2_UBER_VERTEX_GLSL: string;
/**
 * Default WebGL2 fragment shader. Only multiply images emit premultiplied RGBA.
 */
export declare const WEBGL2_UBER_FRAGMENT_GLSL: string;

export interface BurinDecodedPatch {
  op: number;
  role: number;
  nodeId: number;
  parentId: number;
  surfaceId: number;
  rect: [number, number, number, number];
  flags: number;
  text: string;
}

export interface BurinWebGL2Shaders {
  vertexGlsl: string;
  /** Source as supplied by Wasm or the built-in fallback. Blend options do not rewrite it. */
  fragmentGlsl: string;
}

export interface BurinWasmShaderExports {
  memory?: WebAssembly.Memory;
  burin_wasm_webgl2_vert_glsl_ptr?: () => number;
  burin_wasm_webgl2_vert_glsl_len?: () => number;
  burin_wasm_webgl2_frag_glsl_ptr?: () => number;
  burin_wasm_webgl2_frag_glsl_len?: () => number;
}

export interface BurinWebGL2IslandOptions {
  wasmExports?: BurinWasmShaderExports;
  vertexGlsl?: string;
  /**
   * Custom WebGL2 fragment shader source. By default (`premultipliedFragmentOutput = false`),
   * `BurinWebGL2Island` blends straight-alpha fragment output (`fragColor = vec4(rgb, a)`) using
   * `gl.blendFuncSeparate(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA)`.
   * Both draw methods throw TypeError before submitting a frame containing multiply images
   * with a custom straight-alpha shader. This also applies to positional and Wasm sources.
   * The exact built-in source supports multiply by premultiplying only those images.
   */
  fragmentGlsl?: string;
  /**
   * When `false` (the default), `drawInstances` blends with `gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA`
   * expecting straight-alpha RGBA fragment output. Set to `true` for custom `fragmentGlsl`
   * shaders that output premultiplied RGBA (`fragColor = vec4(rgb * a, a)`) for every
   * instance, including multiply images. This selects ONE for ordinary RGB blending.
   * Leave false for the built-in shader.
   */
  premultipliedFragmentOutput?: boolean;
}

export interface BurinResyncEvent {
  binary?: boolean;
}

export interface BurinDomHostCallbacks {
  onClick?: (nodeId: number, target: Element) => void;
  onInput?: (nodeId: number, value: string) => void;
  onKeyDown?: (nodeId: number, key: string, event: KeyboardEvent) => void;
  onFocus?: (nodeId: number, target: Element) => void;
  onRouteChange?: (path: string, nodeId: number, fromPopState: boolean) => void;
  onMountIsland?: (
    nodeId: number,
    canvas: HTMLCanvasElement,
    logicalWidth: number,
    logicalHeight: number,
    devicePixelRatio: number,
  ) => void;
  onUnmountIsland?: (nodeId: number) => void;
  onResync?: (event?: BurinResyncEvent) => void;
  onPatchError?: (error: BurinDomPatchError) => void;
}

export interface BurinDomHostOptions {
  root: HTMLElement | DocumentFragment | Element;
  externalRoots?: Array<HTMLElement | DocumentFragment | Element>;
  callbacks?: BurinDomHostCallbacks;
  limits?: BurinDomPatchLimits | null;
}

export interface BurinApplyPatchOptions {
  suppressRouteHistory?: boolean;
  throwOnError?: boolean;
}

export declare function isSafeHref(url: string): boolean;
export declare function normalizeDomPatchLimits(overrides?: BurinDomPatchLimits | null): Readonly<Required<BurinDomPatchLimits>>;
export declare function decodePatchBuffer(bytes: Uint8Array, limits?: (BurinDomPatchLimits & { throwOnError?: boolean }) | null): BurinDecodedPatch[];
export declare function readWasmWebGL2Shaders(wasmExports?: BurinWasmShaderExports | null): BurinWebGL2Shaders;

export interface BurinWebGL2SuspendOptions {
  releaseContext?: boolean;
}

export declare class BurinWebGL2Island {
  canvas: HTMLCanvasElement;
  gl: WebGL2RenderingContext | null;
  vertexGlsl: string;
  fragmentGlsl: string;
  premultipliedFragmentOutput: boolean;
  contextLost: boolean;
  suspended: boolean;
  destroyed: boolean;
  glyphSize: [number, number];
  imageSize: [number, number];

  constructor(
    canvas: HTMLCanvasElement,
    vertexGlslOrOptions?: string | BurinWebGL2IslandOptions | BurinWasmShaderExports,
    fragmentGlsl?: string,
  );

  suspend(opts?: BurinWebGL2SuspendOptions): boolean;
  resume(): boolean;
  uploadGlyphAtlasR8(width: number, height: number, r8Bytes: Uint8Array | null): void;
  uploadImageAtlasRgba(width: number, height: number, rgbaBytes: Uint8Array | null): void;
  /** Offer the latest animation frame. False means skipped; retry with fresh bytes next tick.
   * At most two submissions are outstanding. Never retains a view into Wasm memory. */
  tryDrawInstances(
    logicalW: number,
    logicalH: number,
    instanceBytes: Uint8Array,
    clearRgba?: [number, number, number, number],
  ): boolean;
  /** Immediate draw for snapshots and callers that manage their own submission policy. */
  drawInstances(
    logicalW: number,
    logicalH: number,
    instanceBytes: Uint8Array,
    clearRgba?: [number, number, number, number],
  ): void;
  destroy(): void;
}

export declare class BurinDomHost {
  root: HTMLElement | DocumentFragment | Element;
  externalRoots: Array<HTMLElement | DocumentFragment | Element>;
  callbacks: BurinDomHostCallbacks;
  nodes: Map<number, HTMLElement>;
  islands: Map<number, HTMLCanvasElement>;
  resizeObserver: ResizeObserver | null;
  focusedNodeId: number;
  limits: Readonly<Required<BurinDomPatchLimits>>;
  lastError: BurinDomPatchError | null;

  constructor(options: BurinDomHostOptions);

  reindex(): void;
  validatePatchBuffer(bytes: Uint8Array): BurinPatchValidationResult;
  applyPatchBuffer(bytes: Uint8Array, opts?: BurinApplyPatchOptions): number;
  destroy(): void;
}

export declare const GLB_MAGIC = 0x46546C67;
export declare const GLB_VERSION_2 = 2;
export declare const GLB_CHUNK_JSON = 0x4E4F534A;
export declare const GLB_CHUNK_BIN = 0x004E4942;

export interface BurinGlbParseOptions {
  maxBytes?: number;
  maxVertices?: number;
  maxJsonBytes?: number;
  maxChunks?: number;
  maxJsonDepth?: number;
  maxJsonNodes?: number;
  maxBuffers?: number;
  maxBufferViews?: number;
  maxAccessors?: number;
  maxMeshes?: number;
  maxPrimitives?: number;
  maxNodes?: number;
  maxMaterials?: number;
  maxAnimations?: number;
}

export declare const DEFAULT_GLB_LIMITS: Readonly<Required<BurinGlbParseOptions>>;
export declare function normalizeGlbLimits(overrides?: BurinGlbParseOptions | null): Readonly<Required<BurinGlbParseOptions>>;

export interface BurinGlbSummary {
  meshCount: number;
  nodeCount: number;
  materialCount: number;
  animationCount: number;
  accessorCount: number;
  bufferViewCount: number;
  totalPrimitives: number;
  bufferByteLength: number;
}

export interface BurinParsedGlb {
  version: 2;
  byteLength: number;
  json: Record<string, unknown>;
  binChunk: Uint8Array;
  summary: BurinGlbSummary;
}

export declare function parseGlbContainer(
  input: Uint8Array | ArrayBuffer | ArrayBufferView,
  options?: BurinGlbParseOptions,
): BurinParsedGlb;

export declare function buildGlbContainer(
  jsonObj: Record<string, unknown>,
  binBytes?: Uint8Array | ArrayBuffer | ArrayBufferView | null,
): Uint8Array;

export interface BurinSurfaceMessageTarget {
  postMessage: (message: unknown, transfer?: Transferable[]) => void;
  addEventListener?: (type: string, listener: (ev: MessageEvent) => void) => void;
  removeEventListener?: (type: string, listener: (ev: MessageEvent) => void) => void;
  start?: () => void;
}

export interface BurinAssetRegistrationSpec {
  bytes: Uint8Array | ArrayBuffer | ArrayBufferView;
  mimeType?: string;
  kind?: string;
  parseGlb?: boolean;
  maxVertices?: number;
  glbLimits?: BurinGlbParseOptions;
  oneShot?: boolean;
}

export interface BurinRegisteredAssetInfo {
  assetId: string;
  byteLength: number;
  mimeType: string;
  glbSummary: BurinGlbSummary | null;
}

export interface BurinAttachSurfaceConfig {
  target?: BurinSurfaceMessageTarget | null;
  allowedAssets?: string[];
  usesWebGL2?: boolean;
  island?: BurinWebGL2Island | null;
  initiallySuspended?: boolean;
  releaseContextOnSuspend?: boolean;
  enforceSuspendAck?: boolean;
  maxDeliveredBytes?: number;
  maxAssetDeliveries?: number;
}

export interface BurinScenePoseEvent {
  surfaceId: number | string;
  leaseId: number;
  assetId: string;
  glbSummary: BurinGlbSummary | null;
  camera: Record<string, unknown> | null;
  animationTime: number;
}

export interface BurinSurfaceAssetLeaseHostOptions {
  maxActiveWebGL2Contexts?: number;
  maxLeasesPerSurface?: number;
  maxSingleAssetBytes?: number;
  maxTotalAssetBytes?: number;
  maxDeliveredBytesPerSurface?: number;
  maxTotalDeliveredBytes?: number;
  maxAssetDeliveriesPerSurface?: number;
  maxTotalAssetDeliveries?: number;
  glbLimits?: BurinGlbParseOptions;
  evictionTimeoutMs?: number;
  onScenePose?: (event: BurinScenePoseEvent) => void;
  onEvictSurface?: (surfaceId: number | string, reason: string) => void;
  onLifecycleChange?: (
    surfaceId: number | string,
    state: "suspended" | "resumed",
    reason: string,
    activeContexts: number,
  ) => void;
}

export declare class BurinSurfaceAssetLeaseHost {
  maxActiveWebGL2Contexts: number;
  maxLeasesPerSurface: number;
  maxSingleAssetBytes: number;
  maxTotalAssetBytes: number;
  maxDeliveredBytesPerSurface: number;
  maxTotalDeliveredBytes: number;
  maxAssetDeliveriesPerSurface: number;
  maxTotalAssetDeliveries: number;
  glbLimits: Readonly<Required<BurinGlbParseOptions>>;
  evictionTimeoutMs: number;
  totalAssetBytes: number;
  totalDeliveredBytes: number;
  totalDeliveredCount: number;

  constructor(options?: BurinSurfaceAssetLeaseHostOptions);

  registerAsset(assetId: string, spec: BurinAssetRegistrationSpec): BurinRegisteredAssetInfo;
  unregisterAsset(assetId: string): boolean;
  attachSurface(surfaceId: number | string, config?: BurinAttachSurfaceConfig): unknown;
  detachSurface(surfaceId: number | string): boolean;
  activeWebGL2ContextCount(): number;
  suspendSurface(surfaceId: number | string, reason?: string): boolean;
  resumeSurface(surfaceId: number | string): boolean;
  activateSurface(surfaceId: number | string): boolean;
  handleSurfaceMessage(boundSurfaceId: number | string, msg: Record<string, unknown>): Record<string, unknown> | null;
  destroy(): void;
}
