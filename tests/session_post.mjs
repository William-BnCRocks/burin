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
const { posting, formKey, formPosting, markPosting, refreshPosting, postOutcome } = runInNewContext(
    helpers + "({ posting, formKey, formPosting, markPosting, refreshPosting, postOutcome })", context);

class Button {
    constructor(burinId, value) {
        this.dataset = { burinId };
        this.type = "submit";
        this.value = value;
    }
    matches() { return false; }
}

class Form {
    constructor(position, ids, draft) {
        this.dataset = { burinForm: "1-" + position };
        this.method = "post";
        this.action = "/save";
        this.buttons = ids.map(id => new Button(id, draft));
        this.attributes = new Map();
    }
    querySelectorAll() { return this.buttons; }
    setAttribute(name, value) { this.attributes.set(name, value); }
    removeAttribute(name) { this.attributes.delete(name); }
    get busy() { return this.attributes.get("aria-busy") === "true"; }
    get enctype() { return "application/x-www-form-urlencoded"; }
    matches(selector) { return selector === "form[data-burin-nav]"; }
    getAttribute(name) { return this[name]; }
    get isConnected() { return forms.includes(this); }
    after(node) { alerts.push([this, node.textContent]); }
}

function record(position, ids, draft) {
    return new Form(position, ids, draft);
}

const a = record(1, ["1", "3"], "old"), b = record(2, ["2"], "");
forms = [a, b];
const key = formKey(a, a.buttons[1]);
const otherKey = formKey(b, b.buttons[0]);
markPosting(key, a);
assert(a.busy && formPosting(a));
assert(!posting.has(formKey(a, a.buttons[0])));
assert(!posting.has(otherKey));
markPosting(otherKey, b);

const moved = record(2, ["3"], "edited"), other = record(1, ["2"], "");
forms = [other, moved];
refreshPosting();
assert(!a.busy && !b.busy && moved.busy && other.busy);
assert.equal(posting.get(key), moved);

const expanded = record(2, ["3", "1"], "edited");
forms = [other, expanded];
refreshPosting();
assert(!moved.busy && expanded.busy && formPosting(expanded));
assert(!posting.has(formKey(expanded, expanded.buttons[1])));
owners.set("1", "11");
refreshPosting();
assert(expanded.busy);

const sibling = record(2, ["1"], "");
forms = [other, sibling];
refreshPosting();
assert(!expanded.busy && !formPosting(sibling));
assert.equal(posting.get(key), null);
forms = [other, moved];
refreshPosting();
assert(moved.busy && posting.get(key) === moved);

owners.set("3", "31");
refreshPosting();
assert(!moved.busy && !formPosting(moved) && other.busy);
const reused = formKey(moved, moved.buttons[0]);
assert(!posting.has(reused));
markPosting(reused, moved);
markPosting(key);
assert(moved.busy && other.busy);
moved.action = "/archive";
refreshPosting();
assert(!moved.busy && !posting.has(formKey(moved, moved.buttons[0])));
moved.action = "/save";
moved.method = "get";
refreshPosting();
assert(!moved.busy);
moved.method = "post";
refreshPosting();
assert(moved.busy);
markPosting(reused);
assert(!moved.busy && other.busy);
markPosting(otherKey);
assert(!other.busy && posting.size === 0);

assert.equal(postOutcome(0, 1), "visit");
context.revision++;
assert.equal(postOutcome(0, 1), "confirm");
context.session = false;
assert.equal(formKey(moved, moved.buttons[0]), "component:1-2");
context.session = true;

// Capture the real submit listener. The synthetic fetch yields at await, so
// navigation and remounts below happen while the write is still pending.
const startSubmit = source.indexOf('    document.addEventListener("submit"');
const endSubmit = source.indexOf("    early.abort();", startSubmit);
assert(startSubmit !== -1 && endSubmit > startSubmit);
const alerts = [], requests = [], visits = [];
let submit, response;
Object.assign(context, {
    URL, URLSearchParams, AbortController, setTimeout, clearTimeout,
    HTMLFormElement: Form, HTMLButtonElement: Button,
    synchronize: () => 0,
    FormData: class { *[Symbol.iterator]() {} },
    document: { baseURI: "https://example.test/", addEventListener: (_, fn) => { submit = fn; } },
    local: () => true, visit: url => visits.push(url.href),
    notice: { remove() { this.textContent = ""; } }, main: { after: Form.prototype.after },
    fetch: async (_, options) => { requests.push(options.method); return response; },
});
runInNewContext(source.slice(startSubmit, endSubmit), context);

for (const scenario of ["back", "remount", "removed", "late success"]) {
    const original = record(1, ["1", "2"], "");
    forms = [original];
    alerts.length = requests.length = visits.length = 0;
    response = { ok: scenario !== "back", redirected: scenario === "late success", url: "https://example.test/done" };
    let prevented = 0;
    const sendForm = target => submit({ target, submitter: target.buttons[0], preventDefault() { prevented++; } });
    const pending = sendForm(original);
    assert(original.busy);
    if (scenario === "remount") {
        context.revision++;
        // Another action removed the sibling submitter while the write was pending.
        forms = [record(2, ["1"], "edited")];
    } else {
        context.navigation += 2; // Leave and return via Back.
        if (scenario === "removed") forms = [];
    }
    refreshPosting();
    const current = forms[0];
    if (current) {
        assert(current.busy);
        await sendForm(current);
    }
    await pending;
    assert.equal(prevented, current ? 2 : 1);
    assert.deepEqual(requests, ["POST"]);
    assert.deepEqual(visits, []);
    assert(!original.busy && !current?.busy && posting.size === 0);
    if (scenario === "late success") {
        assert.equal(context.notice.textContent, "");
        assert.equal(alerts.length, 0);
    } else {
        assert.equal(alerts.length, 1, scenario);
        assert.equal(alerts[0][0], current ?? context.main);
        assert.equal(alerts[0][1], "Could not confirm submission. Check before retrying.");
    }
}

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
