import type { BurinDomHost, BurinWebGL2Island } from "./burin_dom.mjs";

export declare const OVERLAY_RECT_SIZE = 36;
export declare const EFFECT_COMMAND_SIZE = 48;
export declare const MAX_FIELD_SLOTS = 32;
export declare const MAX_URL_LEN = 2048;
export declare const MAX_EFFECTS = 16;
export declare const MAX_RANDOM_BYTES = 65536;
export declare const COMPANION_CALL_PREFIX = "burin_companion_call_";

export declare const OVERLAY_FOCUS: number;
export declare const OVERLAY_DISABLED: number;
export declare const OVERLAY_CLEAR: number;

export declare const EFFECT_CROSS_ORIGIN: number;
export declare const EFFECT_TO_COMPANION: number;
export declare const EFFECT_WIPE_BODY: number;
export declare const EFFECT_LOCK_ON_BLUR: number;

export declare const EffectOp: Readonly<{
  none: 0;
  http_fetch: 1;
  random_bytes: 2;
  sha256_digest: 3;
  file_download: 4;
  open_file_picker: 5;
  clipboard_write: 6;
  idle_timer_config: 7;
  companion_call: 8;
}>;
export declare const HttpMethod: Readonly<{ get: 0; post: 1; put: 2; patch: 3; delete: 4; head: 5 }>;
export declare const EffectOutcome: Readonly<{ ok: 0; rejected: 1; failed: 2; too_large: 3; cancelled: 4 }>;
export declare const LockReason: Readonly<{ explicit: 0; pagehide: 1; blur: 2; idle: 3; dispose: 4 }>;

export interface BurinOverlayRect {
  slotIndex: number;
  visible: boolean;
  flags: number;
  x: number;
  y: number;
  w: number;
  h: number;
  fontSize: number;
}

export interface BurinWireSlice {
  ptr: number;
  len: number;
}

export interface BurinEffectCommand {
  op: number;
  flags: number;
  method: number;
  requestId: number;
  slotIndex: number;
  value: number;
  target: BurinWireSlice;
  meta: BurinWireSlice;
  body: BurinWireSlice;
}

export declare function decodeOverlayRect(view: DataView, offset: number): BurinOverlayRect;
export declare function decodeEffectCommand(view: DataView, offset: number): BurinEffectCommand;
export declare function resolveUrl(raw: string, base: string, crossOrigin?: boolean): string;

/** App exports. Every function is optional. `src/web_app.zig` documents them. */
export interface BurinAppExports {
  memory: WebAssembly.Memory;
  burin_wasm_init?: (width: number, height: number) => number;
  burin_wasm_etch_island_step?: (width: number, height: number, dtNs: bigint) => number;
  burin_wasm_etch_island_instances_ptr?: () => number;
  burin_wasm_etch_drain_dom_patches?: () => number;
  burin_wasm_dom_patch_buf_ptr?: () => number;
  burin_wasm_etch_invoke_node?: (nodeId: number) => number;
  burin_wasm_etch_focus_node?: (nodeId: number) => number;
  burin_wasm_etch_set_value?: (nodeId: number, ptr: number, len: number) => number;
  burin_wasm_etch_navigate?: (ptr: number, len: number) => number;
  burin_wasm_pointer_down?: (x: number, y: number) => void;
  burin_wasm_pointer_move?: (x: number, y: number) => void;
  burin_wasm_pointer_up?: () => void;
  burin_wasm_wheel?: (deltaY: number) => void;
  burin_wasm_key_char?: (byte: number) => void;
  burin_wasm_key_enter?: () => void;
  burin_wasm_key_backspace?: () => void;
  burin_wasm_cursor_kind?: () => number;
  burin_app_resize?: (width: number, height: number, scale: number) => void;
  burin_app_key?: (keyCode: number, down: number, modifiers: number) => number;
  burin_app_glyph_atlas_ptr?: () => number;
  burin_app_image_atlas_ptr?: () => number;
  burin_app_overlay_ptr?: () => number;
  burin_app_overlay_count?: () => number;
  burin_app_effects_ptr?: () => number;
  burin_app_effects_count?: () => number;
  burin_app_effects_ack?: (count: number) => void;
  burin_app_input_ptr?: () => number;
  burin_app_input_cap?: () => number;
  burin_app_effect_done?: (requestId: number, outcome: number, value: number, len: number) => void;
  burin_app_field_input?: (slotIndex: number, len: number) => void;
  burin_app_lock?: (reason: number) => void;
}

export interface BurinCompanionExports {
  memory: WebAssembly.Memory;
  burin_companion_input_ptr?: () => number;
  burin_companion_input_cap?: () => number;
  burin_companion_output_ptr?: () => number;
  burin_companion_output_cap?: () => number;
  burin_companion_receive?: (op: number, slotIndex: number, len: number) => void;
  burin_companion_wipe?: () => void;
  [call: `burin_companion_call_${string}`]: (len: number) => number;
}

export interface BurinAppHostOptions {
  app: BurinAppExports;
  companion?: BurinCompanionExports | null;
  dom: typeof import("./burin_dom.mjs");
  canvas: HTMLCanvasElement;
  mirror: HTMLElement;
  fields: HTMLElement;
  /** Defaults to `console.error`. */
  onError?: (error: unknown) => void;
}

export declare class BurinAppHost {
  app: BurinAppExports;
  companion: BurinCompanionExports | null;
  canvas: HTMLCanvasElement;
  slots: HTMLElement[];
  island: BurinWebGL2Island;
  dom: BurinDomHost;
  disposed: boolean;
  onError: (error: unknown) => void;

  constructor(options: BurinAppHostOptions);

  /** Throws after a complete `dispose` when the app module refuses to start. */
  start(): void;
  frame(now: number): void;
  placeOverlays(): void;
  pumpEffects(): void;
  /** Takes a `LockReason`, `explicit` by default. */
  lock(reason?: number): void;
  dispose(): void;
}

export interface BurinBootConfig {
  appWasmUrl: string;
  companionWasmUrl?: string | null;
  /** Defaults to burin_dom.mjs beside this module. */
  domHostUrl?: string | null;
  onError?: (error: unknown) => void;
}

export declare function readBootConfig(script: Element): {
  appWasmUrl: string | null;
  companionWasmUrl: string | null;
  domHostUrl: string | null;
};
export declare function bootBurinApp(config: BurinBootConfig): Promise<BurinAppHost>;
