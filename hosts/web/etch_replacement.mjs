import { decodeMultiplexPacket, encodeMultiplexPacket, TrackKind } from "./etch_v2_bridge.mjs";
import { ReplacementChannel } from "./replacement.mjs";

const equal = (a, b) => a.length === b.length && a.every((v, i) => v === b[i]);

// Keep this receiver across reconnects and use one owner per session.
// Only a negotiated reliable replacement stream may supply packets here.
export class EtchReplacementReceiver {
    #surface; #lifetime; #session; #channel; #live;
    #seq = 0n; #pending; #last;

    constructor(session, approved, surfaceId, surfaceIncarnation) {
        if (!Number.isInteger(surfaceId) || surfaceId <= 0 || surfaceId > 0xffffffff ||
            typeof surfaceIncarnation !== "bigint" || surfaceIncarnation <= 0n ||
            surfaceIncarnation > 0xffffffffffffffffn) throw new Error("InvalidRoute");
        this.#surface = surfaceId;
        this.#lifetime = surfaceIncarnation;
        this.#session = session;
        this.#channel = new ReplacementChannel(session, approved);
        this.#live = session.acknowledgement();
    }

    #checkLive() {
        if (!equal(this.#live, this.#session.acknowledgement())) throw new Error("SessionChanged");
    }

    reconnect() {
        this.#checkLive();
        if (!this.#last) return null;
        return encodeMultiplexPacket({ track: TrackKind.RELIABLE_INPUT, surfaceId: this.#surface,
            frame: { surfaceIncarnation: this.#lifetime }, seq: this.#seq, payload: this.#live });
    }

    #settle(result) {
        this.#last = this.#pending;
        this.#pending = null;
        this.#seq++;
        this.#live = this.#session.acknowledgement();
        return { result, packet: this.reconnect() };
    }

    receive(bytes) {
        this.#checkLive();
        if (bytes.byteLength !== 96) throw new Error("InvalidSize");
        const { track, surfaceId, frame, seq, payload } = decodeMultiplexPacket(bytes);
        if (track !== TrackKind.RELIABLE_INPUT || surfaceId !== this.#surface ||
            frame.surfaceIncarnation !== this.#lifetime || frame.presentationFrameId ||
            frame.hitTestSnapshotId || frame.actionGen) throw new Error("WrongRoute");
        const view = new DataView(payload.buffer, payload.byteOffset, payload.byteLength);
        if (!seq || view.getUint32(0, true) !== 0x31525542 ||
            !equal(payload.subarray(4, 12), this.#live.subarray(4, 12))) throw new Error("InvalidOffer");
        for (let offset = 12; offset < 32; offset += 4)
            if (!view.getUint32(offset, true)) throw new Error("InvalidOffer");
        if (seq === this.#seq) {
            if (!equal(this.#last, payload)) throw new Error("SequenceConflict");
            return { result: "replay", packet: this.reconnect() };
        }
        if (seq !== this.#seq + 1n) throw new Error("SequenceGap");
        if (this.#pending) {
            if (!equal(this.#pending, payload)) throw new Error("SequenceConflict");
            return { result: "pending" };
        }
        this.#pending = new Uint8Array(payload);
        if (this.#session.generation === 0xffffffff || !this.#channel.receive(this.#pending))
            return this.#settle("rejected");
        return { result: "prepared" };
    }

    frame() {
        this.#checkLive();
        if (!this.#pending) throw new Error("NoCandidate");
        const { result } = this.#channel.frame();
        if (result === "blocked") return { result };
        return this.#settle(result === "idle" ? "rejected" : result);
    }
}
