import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { runInNewContext } from "node:vm";

const source = readFileSync(new URL("../src/navigation.js", import.meta.url), "utf8");
function section(from, until) {
    const start = source.indexOf(from);
    const end = source.indexOf(until, start);
    assert(start >= 0 && end > start, from);
    return source.slice(start, end);
}
const adapter = [
    section("function render(url,", "// pushState changes"),
    section("function synchronize(", "let sheet;"),
    section("let ids = 0;", "// Each snapshot"),
    section("function visit(url,", 'document.addEventListener("submit"'),
    "({ visit, get displayed() { return displayed }, get returning() { return returning } })",
].join("\n");
const wasm = await WebAssembly.compile(readFileSync(process.argv[2]));
const root = new URL("https://example.test/");
const help = new URL("help.html", root);
const draft = "x".repeat(4097);
const noop = () => {};

function exercise(indexed, early, forward = 0, marked = true) {
    const app = new WebAssembly.Instance(wasm).exports;
    const entries = (early ? ["", "#one", "#two"] : [""]).map(path =>
        ({ href: new URL(path, root).href, state: null }));
    let index = entries.length - 1;
    let popstate, click, warning;
    const moves = [], timers = [];
    const location = new URL(entries[index].href);
    location.reload = () => assert.fail("unexpected reload");
    const history = {
        get length() { return entries.length; },
        get state() { return entries[index].state; },
        replaceState(state, _, url = location.href) {
            location.href = new URL(url, location.href).href;
            entries[index] = { href: location.href, state };
        },
        pushState(state, _, url) {
            index++;
            entries.length = index;
            this.replaceState(state, _, url);
        },
        go(delta) { moves.push(delta); },
    };
    // Deliver the user's traversal, then any asynchronous return requested by the adapter.
    function traverse(delta) {
        moves.length = 0;
        for (let i = 0; i <= moves.length; i++) {
            assert(i < 3, "repeated history traversal");
            const next = index + (i ? moves[i - 1] : delta);
            if (next < 0 || next >= history.length) continue;
            index = next;
            location.href = entries[index].href;
            popstate();
        }
    }

    const editor = () => ({ type: "text", dataset: { burinId: "1" }, value: "" });
    let input = editor();
    class HTMLAnchorElement {
        constructor(hash) {
            this.href = new URL(hash, location).href;
        }
        hasAttribute(name) {
            return name === "href" || (name === "data-burin-nav" && marked);
        }
        matches(selector) {
            return selector.split(",").some(part =>
                [...part.matchAll(/\[([\w-]+)\]/g)].every(([, name]) => this.hasAttribute(name)));
        }
        closest(selector) { return this.matches(selector) ? this : null; }
    }
    function clickFragment(hash, options = {}) {
        const target = new HTMLAnchorElement(hash);
        const event = { target, button: 0, defaultPrevented: false, ...options,
            preventDefault() { assert.fail("fragment click must stay native"); } };
        click(event);
        return event;
    }
    const document = {
        title: "Tasks",
        createElement: () => ({ get content() { return this.innerHTML; } }),
        addEventListener(type, listener) { if (type === "click") click = listener; },
    };
    const runtime = runInNewContext(adapter, {
        app, URL, root, history, location, document, HTMLAnchorElement, session: true, innerWidth: 720,
        setTimeout(callback) { timers.push(callback); },
        window: indexed ? { navigation: { currentEntry: { get index() { return index; } } } } : {},
        performance: { timeOrigin: 1 }, displayed: location.href, navigation: 0,
        addEventListener(type, listener) { if (type === "popstate") popstate = listener; },
        encoder: new TextEncoder(), decoder: new TextDecoder(),
        bytes: (ptr, len) => new Uint8Array(app.memory.buffer, ptr, len),
        fields: "editors",
        scope: { querySelectorAll: selector => selector === "editors" && input ? [input] : [] },
        main: {
            replaceChildren(html) { input = html.includes('data-burin-id="1"') ? editor() : null; },
            after(node) { warning = node.textContent; },
        },
        notice: { remove() { warning = null; } },
        snapshot: () => ({}), remember: noop, forget: noop, kept: noop, restore: noop,
        pin: noop, refreshPosting: noop, clearOutcomes: noop, commandPage: noop,
    });

    function refuse(delta, preserve) {
        const before = structuredClone(entries);
        const original = index;
        const field = input;
        field.value = draft;
        traverse(delta);
        if (preserve || moves.length) assert.deepEqual(moves, [-delta]);
        assert.equal(location.href, before[original].href);
        assert.equal(runtime.displayed, location.href);
        assert.equal(runtime.returning, null);
        assert.equal(history.length, before.length);
        assert.equal(document.title, "Tasks");
        assert.match(warning, /Could not keep unsaved changes/);
        assert.equal(input, field);
        assert.equal(input.value, draft);
        if (preserve) {
            assert.equal(index, original);
            assert.deepEqual(structuredClone(entries), before);
            field.value = "edited";
            traverse(delta);
            assert.equal(location.href, help.href);
            assert.equal(document.title, "Task help");
            assert.equal(warning, null);
        }
    }

    assert.equal(runtime.visit(help), true);
    assert.equal(document.title, "Task help");
    if (early) {
        for (const hash of ["#two", "#one", ""]) {
            // No click below actually navigates. Back reaches an older fragment.
            if (hash === "#one") {
                if (early === "modified") clickFragment(hash, { ctrlKey: true });
                if (early === "canceled") clickFragment(hash).defaultPrevented = true;
                if (early === "expired") {
                    clickFragment(hash);
                    for (const callback of timers.splice(0)) callback();
                }
            }
            traverse(-1);
            assert.equal(location.href, root.href + hash);
            if (!indexed && hash !== "#two") assert.equal(history.state.burinDepth, undefined);
        }
        refuse(3, indexed);
    } else if (forward) {
        const originalHelp = history.state.burinEntry;
        assert.equal(runtime.visit(root), true);
        assert.equal(runtime.visit(help), true);
        if (forward === 2) {
            history.pushState(null, "", "#old");
            popstate();
        }
        traverse(-forward);
        assert.equal(location.href, root.href);
        const length = history.length;
        const href = clickFragment("#new").target.href;
        assert.equal(location.href, root.href);
        // Native fragment navigation discards Forward before delivering popstate.
        history.pushState(null, "", href);
        popstate();
        assert.equal(history.length, length - forward + 1);
        assert.equal(index, 3);
        assert.equal(location.href, root.href + "#new");
        refuse(-2, true);
        assert.equal(index, 1);
        assert.equal(history.state.burinEntry, originalHelp);
    } else {
        assert.equal(runtime.visit(root), true);
        for (const hash of ["#one", "#two"]) {
            history.pushState(null, "", hash);
            popstate();
        }
        refuse(-3, true);
        traverse(3);
        assert.equal(runtime.visit(help), true);
        traverse(-3);
        assert.equal(location.href, root.href);
        refuse(3, true);
    }
}

for (const indexed of [true, false]) {
    for (const early of ["modified", "canceled", "expired"]) exercise(indexed, early);
    exercise(indexed, false);
    for (const forward of [1, 2]) {
        exercise(indexed, false, forward);
        exercise(indexed, false, forward, false);
    }
}
