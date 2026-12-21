import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { runInNewContext } from "node:vm";

// Exercise the private helpers without starting the navigation script.
const source = readFileSync(new URL("../src/navigation.js", import.meta.url), "utf8");
const helpers = source.slice(source.indexOf("    const posting ="), source.indexOf("    const notice ="));
const owners = new Map([["1", "10"], ["2", "20"], ["3", "30"]]);
let forms = [];
const context = {
    session: true, navigation: 0, revision: 1,
    owner: id => owners.get(id),
    scope: { contains: form => forms.includes(form), querySelectorAll: () => forms },
};
const { posting, formKey, markPosting, refreshPosting, postOutcome } = runInNewContext(
    helpers + "({ posting, formKey, markPosting, refreshPosting, postOutcome })", context);

function record(position, ids, draft) {
    const attributes = new Map();
    return {
        dataset: { burinForm: "1-" + position }, method: "post", action: "/save", draft,
        querySelectorAll: () => ids.map(burinId => ({ dataset: { burinId }, value: draft })),
        setAttribute: (name, value) => attributes.set(name, value),
        removeAttribute: name => attributes.delete(name),
        get busy() { return attributes.get("aria-busy") === "true"; },
    };
}

const a = record(1, ["1", "3"], "old"), b = record(2, ["2"], "");
forms = [a, b];
const key = formKey(a);
markPosting(key, a);
assert(a.busy);
assert(!posting.has(formKey(b)));
const moved = record(2, ["3", "1"], "edited"), other = record(1, ["2"], "");
forms = [other, moved];
refreshPosting();
assert(!a.busy && moved.busy && !other.busy);
assert(posting.has(formKey(moved)));
assert(!posting.has(formKey(other)));
markPosting(formKey(other), other);
assert(other.busy && moved.busy);

owners.set("3", "31");
refreshPosting();
assert(!moved.busy && other.busy);
const reused = formKey(moved);
assert(!posting.has(reused));
markPosting(reused, moved);
markPosting(key);
assert(moved.busy && other.busy);
moved.action = "/archive";
refreshPosting();
assert(!moved.busy && !posting.has(formKey(moved)));
moved.action = "/save";
refreshPosting();
assert(moved.busy);
markPosting(reused);
assert(!moved.busy && other.busy);
markPosting(formKey(other));
assert(!other.busy && posting.size === 0);

assert.equal(postOutcome(0, 1), "visit");
context.revision++;
assert.equal(postOutcome(0, 1), "confirm");
context.navigation++;
assert.equal(postOutcome(0, 1), "ignore");
context.navigation++; // Going back to the same entry does not revive a stale response.
assert.equal(postOutcome(0, 1), "ignore");
context.session = false;
assert.equal(formKey(moved), "component:1-2");

// Drive the adapter with the real Zig disclosure fixture. A field from a
// separate form may prevent a local commit, but only Zig can delegate a POST.
const { instance } = await WebAssembly.instantiate(readFileSync(process.argv[2]));
const app = instance.exports;
const send = {}, local = {};
const draft = { type: "text", value: "", dataset: { burinId: "4" }, form: local };
const recordField = { type: "text", value: "First", dataset: { burinId: "8" }, form: send };
const inputs = [draft, recordField];
const startSync = source.indexOf("    function synchronize(");
const endSync = source.indexOf("    let sheet;", startSync);
assert(startSync !== -1 && endSync > startSync);
const sync = runInNewContext(source.slice(startSync, endSync) + "synchronize", {
    app, URL, root: new URL("https://example.test/"), displayed: "https://example.test/",
    innerWidth: 720, document: {}, encoder: new TextEncoder(), fields: "editors",
    bytes: (ptr, len) => new Uint8Array(app.memory.buffer, ptr, len),
    scope: { querySelectorAll: selector => selector === "editors" ? inputs : [] },
});
assert.equal(app.burin_ui_session_owner(0, 0), 0n);
const first = app.burin_ui_session_owner(8, 0);
assert.equal(app.burin_ui_command_get(0, 0), 0);
for (const tooLong of ["x".repeat(4097), "é".repeat(2049)]) {
    draft.value = tooLong;
    assert.equal(sync(14, send), 0);
    assert.equal(sync(10, send), -1);
    assert.equal(sync(6, local), -1);
    assert.equal(sync(99, send), -1);
    assert.equal(app.burin_ui_session_owner(8, 0), first);
    assert.equal(app.burin_ui_command_get(0, 0), 0);
    recordField.value = tooLong;
    assert.equal(sync(14, send), -1);
    recordField.value = "First";
    inputs.reverse();
}
draft.value = "x".repeat(4096);
assert(sync(10, send) > 0);
assert.notEqual(app.burin_ui_session_owner(8, 0), first);
assert(app.burin_ui_command_get(0, 0) > 0);
assert(sync(10, send) > 0);
assert.equal(app.burin_ui_session_owner(8, 0), first);
assert.equal(app.burin_ui_command_get(0, 0), 0);
