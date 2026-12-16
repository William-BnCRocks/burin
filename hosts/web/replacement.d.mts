export interface Version {
    readonly core: number;
    readonly schema: number;
    readonly revision: number;
    readonly setId: number;
}
export interface ApprovedSet extends Version {
    /** Required at startup and for a cold switch. Reuse the same object or omit for hot switches. */
    readonly coreModule?: WebAssembly.Module;
    readonly modules: Readonly<Record<string, WebAssembly.Module>>;
}
export interface EffectReceipt {
    readonly generation: number;
    readonly id: number;
}
export class BurinWasmSession {
    constructor(options: {
        region: number;
        incarnation: number;
        policy: WebAssembly.Module;
        initial: ApprovedSet & { coreModule: WebAssembly.Module };
        allowCold?: boolean;
        maxStateBytes?: number;
    });
    readonly generation: number;
    readonly version: Version;
    acknowledgement(): Uint8Array;
    prepare(bytes: Uint8Array, approved: ApprovedSet): boolean;
    cancel(): boolean;
    activate(): "idle" | "blocked" | "rejected" | "hot" | "cold";
    call(generation: number, name: string, operation: string, ...args: (number | bigint)[]): unknown;
    beginEffect(generation: number): EffectReceipt | null;
    finishEffect(token: EffectReceipt): boolean;
}
export class ReplacementChannel {
    constructor(session: BurinWasmSession, approved: Iterable<ApprovedSet>);
    receive(bytes: Uint8Array): boolean;
    frame(): { result: ReturnType<BurinWasmSession["activate"]>; ack: Uint8Array };
}
