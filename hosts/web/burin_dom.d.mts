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
 * Default WebGL2 GLSL ES 3.00 fragment shader emitting straight RGBA (`vec4(rgb, a)`).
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
  /**
   * Fragment shader source. Outputs straight RGBA (`fragColor = vec4(rgb, a)`) by default,
   * or premultiplied RGBA (`fragColor = vec4(rgb * a, a)`) when `premultipliedFragmentOutput: true`
   * is configured on `BurinWebGL2Island`.
   */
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
   * Set `premultipliedFragmentOutput: true` for custom shaders that already output premultiplied RGBA.
   */
  fragmentGlsl?: string;
  /**
   * When `false` (the default), `drawInstances` blends with `gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA`
   * expecting straight-alpha RGBA fragment output. Set to `true` for custom `fragmentGlsl`
   * shaders that output premultiplied RGBA (`fragColor = vec4(rgb * a, a)`).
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

export declare class BurinWebGL2Island {
  canvas: HTMLCanvasElement;
  gl: WebGL2RenderingContext;
  vertexGlsl: string;
  fragmentGlsl: string;
  premultipliedFragmentOutput: boolean;
  contextLost: boolean;
  glyphSize: [number, number];
  imageSize: [number, number];

  constructor(
    canvas: HTMLCanvasElement,
    vertexGlslOrOptions?: string | BurinWebGL2IslandOptions | BurinWasmShaderExports,
    fragmentGlsl?: string,
  );

  uploadGlyphAtlasR8(width: number, height: number, r8Bytes: Uint8Array | null): void;
  uploadImageAtlasRgba(width: number, height: number, rgbaBytes: Uint8Array | null): void;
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
