import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createContext, runInContext, runInNewContext } from "node:vm";

// Exercise the private helpers without starting the navigation script.
const source = readFileSync(new URL("../src/navigation.js", import.meta.url), "utf8");
const helpers = source.slice(source.indexOf("    const posting ="), source.indexOf("    // popstate fires"));
const owners = new Map([["1", "10"], ["2", "20"], ["3", "30"]]);
let forms = [];
const attached = new Map();
class Element {
    constructor(localName) {
        this.localName = localName;
        this.dataset = {};
        this.children = [];
    }
    setAttribute(name, value) { this[name] = value; }
    set textContent(value) { this.children = [value]; }
    get textContent() { return this.children.map(child => child.textContent ?? child).join(""); }
    append(...children) {
        for (const child of children) {
            child.remove?.();
            this.children.push(child);
        }
    }
    remove() {
        attached.delete(this);
        for (const node of liveNodes()) node.children = node.children.filter(child => child !== this);
    }
    get isConnected() { return liveNodes().includes(this); }
}

function liveNodes() {
    const nodes = [...attached.keys()].filter(node => attached.get(node).isConnected);
    for (const node of nodes) nodes.push(...node.children.filter(child => child instanceof Element));
    return nodes;
}

const context = createContext({
    document: { baseURI: "https://example.test/", createElement: name => new Element(name) },
    session: true, navigation: 0, revision: 1,
    owner: id => owners.get(id),
    scope: { contains: form => forms.includes(form), querySelectorAll: () => forms },
});
const { posting, formKey, formPosting, markPosting, refreshPosting, postOutcome } = runInContext(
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
    after(node) { node.remove(); attached.set(node, this); }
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
const requests = [], visits = [];
let submit, response, prevented;
context.document.addEventListener = (_, fn) => { submit = fn; };
const sendForm = target => submit({ target, submitter: target.buttons[0], preventDefault() { prevented++; } });
function reset() {
    attached.clear();
    prevented = requests.length = visits.length = 0;
}
Object.assign(context, {
    URL, URLSearchParams, AbortController, setTimeout, clearTimeout,
    HTMLFormElement: Form, HTMLButtonElement: Button,
    synchronize: () => 0,
    FormData: class { *[Symbol.iterator]() {} },
    local: url => url.origin === "https://example.test" && !url.hash, visit: url => visits.push(url.href),
    main: { isConnected: true, after: Form.prototype.after },
    fetch: async (_, options) => { requests.push(options.method); return response; },
});
runInContext(source.slice(startSubmit, endSubmit), context);

for (const scenario of ["back", "remount", "removed", "late success"]) {
    const original = record(1, ["1", "2"], "");
    forms = [original];
    reset();
    response = { ok: scenario !== "back", redirected: scenario === "late success", url: "https://example.test/done" };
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
        assert.equal(attached.size, 0);
    } else {
        assert.equal(attached.size, 1, scenario);
        const [[warning, anchor]] = attached;
        assert.equal(anchor, current ?? context.main);
        if (current) assert.equal(warning.textContent, "Could not confirm submission. Check before retrying.");
        else assert.match(warning.textContent, /Could not confirm .*submission.*Check before retrying\./i);
    }
}

function deferredPost(form) {
    let finish;
    response = new Promise(resolve => { finish = resolve; });
    const pending = sendForm(form);
    assert(form.busy);
    return result => { finish(result); return pending; };
}

const confirmation = "https://example.test/receipts/42?view=full";
function checkConfirmation() {
    const links = liveNodes().filter(node => node.localName === "a");
    assert.equal(links.length, 1);
    assert.equal(links[0].textContent, "View confirmation");
    assert.equal(links[0].href, confirmation);
}

function checkWarning(form) {
    const warnings = [...attached].filter(([node, anchor]) =>
        anchor.isConnected && /could not confirm/i.test(node.textContent));
    assert.equal(warnings.length, 1);
    const [[warning, anchor]] = warnings;
    assert.equal(warning.textContent.match(/check before retrying/gi)?.length, 1);
    if (form.isConnected) assert.equal(anchor, form);
    else {
        assert.equal(anchor, context.main);
        assert.match(warning.textContent, /earlier|previous|archive/i);
    }
    return warning;
}

for (const failureFirst of [false, true]) {
    reset();
    const first = record(1, ["1"], "private draft");
    first.action = "/archive";
    first.buttons[0].textContent = "Archive";
    forms = [first];
    const fail = deferredPost(first);
    context.navigation++;
    const second = record(1, ["2"], "");
    second.buttons[0].textContent = "Send";
    forms = [second];
    refreshPosting();
    const succeed = deferredPost(second);
    context.revision++;
    if (failureFirst) {
        await fail({ ok: false });
        checkWarning(first);
        assert(second.busy);
    }
    await succeed({ ok: true, redirected: true, url: confirmation });
    if (!failureFirst) {
        checkConfirmation();
        await fail({ ok: false });
    }
    checkConfirmation();
    const warning = checkWarning(first);
    assert.match(warning.textContent, /earlier submission.*Archive/);
    assert.doesNotMatch(warning.textContent, /private draft|\/archive/);
    // A local workspace refresh replaces both anchors without navigating.
    attached.clear();
    forms = [record(1, ["2"], "new draft")];
    refreshPosting(true);
    checkConfirmation();
    assert.equal(checkWarning(first), warning);
    runInContext("clearOutcomes()", context);
    assert.equal(liveNodes().length, 0);
    assert.equal(prevented, 2);
    assert.deepEqual(requests, ["POST", "POST"]);
    assert.deepEqual(visits, []);
    assert(!first.busy && !second.busy && posting.size === 0);
}

reset();
forms = [record(1, ["1"], "")];
for (let attempt = 0; attempt < 2; attempt++) {
    await deferredPost(forms[0])({ ok: false });
    checkWarning(forms[0]);
    assert(!forms[0].busy && posting.size === 0);
    forms = [record(2, ["1"], "edited")];
    refreshPosting(true);
    checkWarning(forms[0]);
}
assert.deepEqual(requests, ["POST", "POST"]);
assert.deepEqual(visits, []);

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
