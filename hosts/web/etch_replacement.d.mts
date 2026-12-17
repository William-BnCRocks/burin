import type { BurinWasmSession, ApprovedSet } from "./replacement.mjs";

type Reply<T extends string> = { result: T, packet: Uint8Array };
export class EtchReplacementReceiver {
    constructor(session: BurinWasmSession, approved: Iterable<ApprovedSet>, surfaceId: number, surfaceIncarnation: bigint);
    reconnect(): Uint8Array | null;
    receive(bytes: Uint8Array | ArrayBuffer): Reply<"rejected" | "replay"> | { result: "prepared" | "pending" };
    frame(): Reply<"hot" | "cold" | "rejected"> | { result: "blocked" };
}
