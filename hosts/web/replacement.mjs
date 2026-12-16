// One session per region. Only the host can supply a compiled module set.
// Wire messages are selectors, never executable bytes, URLs or import tables.
const OFFER = 0x31525542, ACK = 0x31415542;
const word = n => Number.isInteger(n) && n > 0 && n <= 0xffffffff;
const matches = (a, b) => a.core === b.core && a.schema === b.schema &&
    a.revision === b.revision && a.setId === b.setId;

// Wasm returns i32 as a signed JS number. Reject absent, fractional and
// out-of-range results before interpreting the bits as a u32.
function asWord(value) {
    if (!Number.isInteger(value) || value < -0x80000000 || value > 0x7fffffff)
        throw new TypeError("Expected a Wasm i32 result");
    return value >>> 0;
}

function isOffer(bytes) {
    return ArrayBuffer.isView(bytes) && bytes.byteLength === 32 &&
        Object.prototype.toString.call(bytes) === "[object Uint8Array]";
}

function descriptor(set) {
    const { core, schema, revision, setId } = set;
    if (![core, schema, revision, setId].every(word)) throw new TypeError("Invalid replacement version");
    return Object.freeze({ core, schema, revision, setId });
}

function approveSet(set, names) {
    const version = descriptor(set);
    const entries = Object.entries(set.modules);
    if (!entries.length || entries.length > 16 || (names && names.size !== entries.length))
        throw new Error("Incomplete module set");
    const modules = new Map();
    for (const [name, module] of entries) {
        if (!name || name === "$core" || (names && !names.has(name)) || WebAssembly.Module.imports(module).length)
            throw new Error("Incompatible module slot");
        modules.set(name, module);
    }
    return { version, modules, coreModule: set.coreModule };
}

function instantiateCore(set) {
    if (WebAssembly.Module.imports(set.coreModule).length) throw new Error("Core must be isolated");
    const e = new WebAssembly.Instance(set.coreModule).exports;
    if (asWord(e.burin_core()) !== set.version.core || !(e.memory instanceof WebAssembly.Memory) ||
        typeof e.burin_save !== "function" || typeof e.burin_buffer !== "function" ||
        typeof e.burin_capacity !== "function") throw new Error("Invalid core ABI");
    return e;
}

function instantiate(set) {
    const instances = new Map();
    for (const [name, module] of set.modules) {
        const e = new WebAssembly.Instance(module).exports;
        if (!(e.memory instanceof WebAssembly.Memory) ||
            asWord(e.burin_core()) !== set.version.core ||
            asWord(e.burin_schema()) !== set.version.schema ||
            asWord(e.burin_revision()) !== set.version.revision)
            throw new Error("Module version mismatch");
        for (const fn of ["burin_save", "burin_buffer", "burin_capacity", "burin_restore", "burin_validate"])
            if (typeof e[fn] !== "function") throw new Error("Missing replacement ABI");
        instances.set(name, e);
    }
    return instances;
}

function buffer(e, size) {
    const ptr = asWord(e.burin_buffer()), cap = asWord(e.burin_capacity());
    if (size > cap || cap > e.memory.buffer.byteLength - ptr) throw new RangeError("Invalid transfer range");
    return new Uint8Array(e.memory.buffer, ptr, size);
}

export class BurinWasmSession {
    #core; #coreModule; #effect;
    #region; #incarnation; #policy; #current; #live; #pending;
    #busy = false;
    #cold;
    #limit;

    constructor({ region, incarnation, policy, initial, allowCold = false, maxStateBytes = 1024 * 1024 }) {
        if (![region, incarnation, maxStateBytes].every(word)) throw new TypeError("Invalid session bounds");
        this.#region = region;
        this.#incarnation = incarnation;
        this.#cold = allowCold === true;
        this.#limit = maxStateBytes;
        const set = approveSet(initial);
        this.#current = set.version;
        this.#core = instantiateCore(set);
        this.#coreModule = set.coreModule;
        if (this.#core.burin_validate() !== 1) throw new Error("Invalid initial core");
        this.#live = instantiate(set);
        for (const e of this.#live.values())
            if (e.burin_validate() !== 1) throw new Error("Invalid initial state");
        this.#policy = new WebAssembly.Instance(policy).exports;
        const v = set.version;
        if (!this.#policy.init(v.core, v.schema, v.revision, v.setId)) throw new Error("Policy init failed");
    }

    get generation() { return this.#policy.generation() >>> 0; }
    get version() { return this.#current; }

    // Send on initial connection, reconnect, and after every accept or rejection.
    acknowledgement() {
        const v = this.#current, bytes = new Uint8Array(32), view = new DataView(bytes.buffer);
        [ACK, this.#region, this.#incarnation, this.generation, v.core, v.schema, v.revision, v.setId]
            .forEach((value, i) => view.setUint32(i * 4, value, true));
        return bytes;
    }

    // Stage off the frame path. A failed stage cannot affect the active or pending set.
    prepare(bytes, approved) {
        if (this.#busy || this.#pending || !isOffer(bytes))
            return false;
        const view = new DataView(bytes.buffer, bytes.byteOffset, 32);
        const [magic, region, incarnation, expected, core, schema, revision, setId] =
            Array.from({ length: 8 }, (_, i) => view.getUint32(i * 4, true));
        if (magic !== OFFER || region !== this.#region || incarnation !== this.#incarnation ||
            expected !== this.generation || revision <= this.#current.revision ||
            setId === this.#current.setId || (core !== this.#current.core && !this.#cold)) return false;
        this.#busy = true;
        try {
            const set = approveSet(approved, this.#live);
            if (!matches(set.version, { core, schema, revision, setId })) return false;
            const hot = core === this.#current.core;
            if (hot && set.coreModule && set.coreModule !== this.#coreModule) return false;
            const nextCore = hot ? this.#core : instantiateCore(set);
            const instances = instantiate(set);
            this.#pending = { expected, version: set.version, instances, nextCore, coreModule: set.coreModule };
            return true;
        } catch {
            return false;
        } finally {
            this.#busy = false;
        }
    }

    cancel() {
        if (this.#busy || !this.#pending) return false;
        this.#pending = null;
        return true;
    }

    // Only call between synchronous input or render passes. Read state here,
    // not at prepare time, so input during staging cannot be lost.
    activate() {
        if (this.#busy || !this.#pending) return "idle";
        const { expected, version: v, instances, nextCore, coreModule } = this.#pending;
        const p = this.#policy;
        const ticket = p.begin(expected, v.core, v.schema, v.revision, v.setId) >>> 0;
        if (!ticket) return "blocked";
        this.#busy = true;
        this.#pending = null;
        try {
            const plan = p.plan(ticket);
            if (plan !== 1 && !(plan === 2 && this.#cold)) throw new Error("No recovery path");
            let remaining = this.#limit;
            const sources = plan === 2 ? [["$core", this.#core], ...this.#live] : this.#live;
            for (const [name, old] of sources) {
                const next = name === "$core" ? nextCore : instances.get(name);
                const size = asWord(old.burin_save());
                if (size === 0xffffffff || size > remaining) throw new RangeError("State budget exceeded");
                remaining -= size;
                buffer(next, size).set(buffer(old, size));
                const ok = plan === 1
                    ? next.burin_restore(this.#current.schema, size)
                    : next.burin_cold(this.#current.core, this.#current.schema, size);
                if (ok !== 1 || next.burin_validate() !== 1) throw new Error("State rejected");
            }
            if (!p.stage(ticket) || !p.commit(ticket)) throw new Error("Commit rejected");
            this.#core = nextCore;
            if (plan === 2) this.#coreModule = coreModule;
            this.#live = instances;
            this.#current = v;
            return plan === 1 ? "hot" : "cold";
        } catch {
            p.abort(ticket);
            return "rejected";
        } finally {
            this.#busy = false;
        }
    }

    // Generation belongs to the originating input, never a late callback's arrival time.
    call(generation, name, operation, ...args) {
        if (this.#busy || generation !== this.generation) throw new Error("Inactive generation");
        if (typeof operation !== "string") throw new TypeError("Expected an operation name");
        const fn = (name === "$core" ? this.#core : this.#live.get(name))?.[operation];
        if (typeof fn !== "function" || operation.startsWith("burin_"))
            throw new Error("Unknown application operation");
        this.#busy = true;
        try { return fn(...args); } finally { this.#busy = false; }
    }

    beginEffect(generation) {
        if (this.#busy || generation !== this.generation) return null;
        const id = this.#policy.begin_effect(generation) >>> 0;
        if (!id) return null;
        this.#effect = Object.freeze({ generation, id });
        return this.#effect;
    }

    finishEffect(token) {
        if (!token || this.#busy || token !== this.#effect ||
            !this.#policy.finish_effect(token.generation, token.id)) return false;
        this.#effect = null;
        return true;
    }
}


// Use a dedicated reliable binary channel. The host controls the registry,
// the delivery of records and the frame boundary. No URLs travel on this path.
export class ReplacementChannel {
    #session;
    #sets;
    constructor(session, approved) {
        this.#session = session;
        this.#sets = new Map();
        for (const set of approved) {
            const version = descriptor(set);
            if (this.#sets.has(version.setId)) throw new TypeError("Duplicate replacement set");
            this.#sets.set(version.setId, { ...version, coreModule: set.coreModule, modules: { ...set.modules } });
        }
    }
    receive(bytes) {
        if (!isOffer(bytes)) return false;
        const id = new DataView(bytes.buffer, bytes.byteOffset, 32).getUint32(28, true);
        const set = this.#sets.get(id);
        return !!set && this.#session.prepare(bytes, set);
    }
    frame() {
        const result = this.#session.activate();
        return { result, ack: this.#session.acknowledgement() };
    }
}
