// Exercise the actual Wasm imports and exports independently of a browser.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const wasm = await readFile("zig-out/etch-preview/_burin/tester.wasm");
const decode = (ptr, len) => Buffer.from(etch.memory.buffer, ptr, len).toString();
const views = new Map();
let failed = 0, missing = 0, request, writes = 0;
const host = {
    request(path, size) { request = decode(path, size); },
    mount(id, revision, ptr, len) {
        views.set(id, { revision, body: decode(ptr, len), focus: 0 });
        return true;
    },
    field(id, key, length, value, size) {
        if (missing === id) return false;
        const view = views.get(id);
        view.field = [decode(key, length), decode(value, size)];
        writes++;
        return true;
    },
    highlight(id, control) { views.get(id).focus = control >>> 0; return true; },
    present(id, index) { views.get(id).slide = index; return true; },
    summary(rev, index, count, ptr, len, mask) { failed = mask; },
};
const { instance } = await WebAssembly.instantiate(wasm, { host });
const etch = instance.exports;
function send(a, b = "") {
    const data = Buffer.from(a + b);
    assert(data.length <= etch.capacity());
    Buffer.from(etch.memory.buffer, etch.buffer(), data.length).set(data);
    return [Buffer.byteLength(a), Buffer.byteLength(b)];
}
function attach(id, width) { assert(etch.attach(id, (id - 1) * 1000, width, 900)); }
function all(property, value) {
    for (const view of views.values()) assert.deepEqual(view[property], value);
}

assert(etch.connect());
attach(1, 859);
attach(2, 860);
assert(!etch.visit(0, ...send("/" + "a".repeat(2048)), false));
assert.equal(request, undefined);
assert(etch.visit(0, ...send("/"), false));
assert.equal(request, "/");
assert(etch.commit(...send("/", "document"), 3, 0, 1000, 0));
all("revision", 1n);
assert(etch.input(1, 1n, ...send("1", "café"), false));
assert(etch.focus(1, 1n, 1, true));
attach(3, 861);
assert(etch.flush());
all("field", ["1", "café"]);
all("focus", 1);
assert.equal(writes, 3);

// A delayed blur from another pane cannot clear the new owner's ring.
assert(etch.focus(3, 1n, 0xffffffff, true));
assert(etch.focus(1, 1n, 1, false));
all("focus", 0xffffffff);
assert.equal(writes, 3);
assert(!etch.focus(2, 0n, 1, true));
const healthy = views.get(3);
missing = 2;
assert(etch.input(1, 1n, ...send("1", "next"), false));
assert.equal(failed, 0b010);
assert.deepEqual(healthy.field, ["1", "next"]);
assert(!etch.input(2, 1n, ...send("1", "stale"), false));
missing = 0;
assert(etch.tick(1000));
assert.equal(failed, 0);
assert.equal(views.get(3), healthy);
all("field", ["1", "next"]);
all("focus", 0xffffffff);
all("slide", 1);

assert(etch.connect());
views.clear();
attach(1, 390);
assert(etch.flush());
all("body", "document");
all("field", ["1", "next"]);
all("slide", 1);
all("focus", 0);
console.log("Etch Wasm delivery, focus ownership and partial projection recovery passed");
