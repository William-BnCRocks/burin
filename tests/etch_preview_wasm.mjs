// Exercise the actual Wasm imports and exports independently of a browser.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const wasm = await readFile("zig-out/etch-preview/_burin/tester.wasm");
const decode = (ptr, len) => Buffer.from(etch.memory.buffer, ptr, len).toString();
const views = new Map();
let failed = 0, missing = 0, visit, request, posted, writes = 0;
const host = {
    request(token, path, size, body, length, post) { visit = token; request = decode(path, size); posted = post && decode(body, length); },
    mount(id, revision, token, path, size, ptr, len) {
        views.set(id, { revision, token, path: decode(path, size), body: decode(ptr, len), focus: 0 });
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
// Why a visit did not start, as returned by visit and follow.
const refused = {none: 0, busy: 1, stale: 2, route: 3};
function attach(id, width) { assert(etch.attach(id, (id - 1) * 1000, width, 900)); }
function all(property, value) {
    for (const view of views.values()) assert.deepEqual(view[property], value);
}

assert(etch.connect());
attach(1, 859);
attach(2, 860);
assert.equal(etch.visit(0, ...send("/" + "a".repeat(2048)), false), refused.route);
assert.equal(request, undefined);
assert.equal(etch.visit(0, ...send("/"), false), refused.none);
assert.equal(etch.visit(2, 0, 0, false), refused.busy);
assert.equal(request, "/");
assert(etch.commit(visit, ...send("/", "document"), 3, 0, 1000, 0));
all("revision", 1n);
assert(etch.input(1, 1n, views.get(1).token, ...send("1", "café"), false));
assert(etch.focus(1, 1n, views.get(1).token, 1, true));
attach(3, 861);
assert(etch.flush());
all("field", ["1", "café"]);
all("focus", 1);
assert.equal(writes, 3);

// A delayed blur from another pane cannot clear the new owner's ring.
assert(etch.focus(3, 1n, views.get(3).token, 0xffffffff, true));
assert(etch.focus(1, 1n, views.get(1).token, 1, false));
all("focus", 0xffffffff);
assert.equal(writes, 3);
assert(!etch.focus(2, 0n, views.get(2).token, 1, true));
const healthy = views.get(3);
missing = 2;
assert(etch.input(1, 1n, views.get(1).token, ...send("1", "next"), false));
assert.equal(failed, 0b010);
assert.deepEqual(healthy.field, ["1", "next"]);
assert(!etch.input(2, 1n, views.get(2).token, ...send("1", "stale"), false));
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

// A failed or unknown view cannot start a request. A current one can.
attach(2, 860);
assert(etch.flush());
const sibling = views.get(1);
missing = 2;
assert(etch.input(1, 1n, views.get(1).token, ...send("1", "kept"), false));
assert.equal(failed, 0b10);
request = undefined;
assert.equal(etch.follow(2, 1n, views.get(2).token, ...send("/stale", "a=1"), true), refused.stale);
assert.equal(etch.follow(1, 2n, views.get(1).token, ...send("/stale"), false), refused.stale);
assert.equal(etch.follow(3, 1n, 0n, ...send("/stale"), false), refused.stale);
assert.equal(etch.follow(1, 1n, views.get(1).token, ...send("/" + "a".repeat(2048)), false), refused.route);
assert.equal(request, undefined);
assert.equal(etch.follow(1, 1n, views.get(1).token, ...send("/save", "method=get"), true), refused.none);
assert.deepEqual([request, posted], ["/save", "method=get"]);
assert(etch.cancel(visit));
// Restoring replays the accepted edits into that view alone.
assert(!etch.restore(2));
assert.equal(failed, 0b10);
missing = 0;
assert(etch.restore(2));
assert.equal(failed, 0);
assert.deepEqual(views.get(2).field, ["1", "kept"]);
assert.equal(views.get(1), sibling);
assert(!etch.restore(9));
// The transfer buffer and field budget count UTF-8 bytes.
const capacity = etch.capacity();
const fits = "é".repeat(capacity / 2 - 1) + "a";
assert(!etch.input(1, 1n, views.get(1).token, ...send("2", fits), false));
all("field", ["1", "kept"]);
assert(etch.input(1, 1n, views.get(1).token, ...send("1", fits), false));
all("field", ["1", fits]);
assert(etch.input(2, 1n, views.get(2).token, ...send("1", "kept"), false));
all("field", ["1", "kept"]);
const old = views.get(1).token;
assert(etch.restore(1));
const current = views.get(1).token;
assert.notEqual(old, current);
assert(!etch.focus(1, 1n, old, 3, true));
assert(!etch.select(1, 1n, old, 2, 0));
assert(!etch.input(1, 1n, old, ...send("1", "lost"), false));
for (const post of [false, true])
    assert.equal(etch.follow(1, 1n, old, ...send("/again"), post), refused.stale);
assert.equal(etch.follow(1, 1n, current, ...send("/again"), false), refused.none);
const canceled = visit;
assert(etch.cancel(canceled));
assert.equal(etch.follow(1, 1n, current, ...send("/again"), false), refused.none);
assert(!etch.cancel(canceled));
assert(!etch.commit(canceled, ...send("/again", "late"), 0, 0, 0, 0));
assert(!etch.input(1, 1n, current, ...send("1", "busy"), false));
assert(etch.focus(1, 1n, current, 4, true));
assert(etch.select(1, 1n, current, 2, 0));
all("field", ["1", "kept"]);
assert(etch.commit(visit, ...send("/redirect", "new"), 0, 0, 0, 0));
all("path", "/redirect");
console.log("Etch Wasm delivery, focus ownership and partial projection recovery passed");

// Drive the browser adapter with stand-in DOM bindings and the same Wasm.
const dashed = key => "data-" + key.replace(/[A-Z]/g, c => "-" + c.toLowerCase());
// Disclosures whose toggle event is queued. A browser coalesces the changes
// before one event into one, which reports the state when it fires.
const toggles = [];
class Element {
    #checked = false;
    #open = false;
    #text;
    constructor(localName, attributes = {}, children = []) {
        Object.assign(this, {localName, attributes: new Map(Object.entries(attributes)), children, listeners: {}});
        this.type = attributes.type ?? localName;
        this.name = attributes.name ?? "";
        this.value = attributes.value ?? "";
        this.checked = "checked" in attributes;
        this.style = {props: new Map(), setProperty(name, value) { this.props.set(name, value); }};
        this.dataset = new Proxy({}, {
            get: (_, key) => this.attributes.get(dashed(key)),
            set: (_, key, value) => (this.attributes.set(dashed(key), String(value)), true),
        });
        for (const child of children) child.parentNode = this;
    }
    get form() { return this.parentNode?.closest("form") ?? null; }
    get textContent() { return this.#text ?? this.children.map(child => child.textContent).join(""); }
    set textContent(text) { this.#text = text; }
    // Rendering here neither collapses whitespace nor hides text.
    get innerText() { return this.textContent; }
    get open() { return this.#open; }
    set open(value) {
        if (this.#open === value) return;
        this.#open = value;
        if (!toggles.includes(this)) toggles.push(this);
    }
    get checked() { return this.#checked; }
    // Checking a radio unchecks the others with the same form owner and name.
    set checked(value) {
        this.#checked = value;
        const name = this.attributes.get("name");
        if (!value || this.type !== "radio" || !name) return;
        let scope = this;
        while (scope.parentNode) scope = scope.parentNode;
        for (const other of scope.querySelectorAll(`input[name="${name}"]`))
            if (other !== this && other.type === "radio" && other.form === this.form) other.#checked = false;
    }
    // Stands in for the generated breakpoint rules: a group can show only from
    // or below a pane width.
    getClientRects() {
        const width = frames.find(frame => frame.contentDocument.documentElement?.contains(this))?.width;
        const from = Number(this.attributes.get("data-from") ?? 0), below = Number(this.attributes.get("data-below") ?? Infinity);
        return width >= from && width < below ? [{}] : [];
    }
    getAnimations() { return []; }
    get parentElement() { return this.parentNode ?? null; }
    // Only an element given room, like overflow:auto content taller than
    // its box, scrolls, and never past that room.
    #scroll = {left: 0, top: 0};
    // A smooth one applies an offset write or a scroll that is not instant
    // only after later reads, here never. Each scroll call is counted.
    get scrollLeft() { return this.#scroll.left; }
    set scrollLeft(value) { this.#move(value, this.scrollTop); }
    get scrollTop() { return this.#scroll.top; }
    set scrollTop(value) { this.#move(this.scrollLeft, value); }
    scrollTo({left, top, behavior}) {
        this.scrolls = (this.scrolls ?? 0) + 1;
        this.#move(left, top, behavior);
    }
    #move(left, top, behavior) {
        if (this.smooth && behavior !== "instant") return;
        this.#scroll = {left: Math.max(0, Math.min(left, this.room?.left ?? 0)), top: Math.max(0, Math.min(top, this.room?.top ?? 0))};
    }
    get clientLeft() { return this.border ?? 0; }
    get clientTop() { return this.border ?? 0; }
    // Each element sits at its box offset within its parent's scrolled
    // content, relative to the pane's viewport.
    // A parent form's named controls cannot hide its geometry here.
    getBoundingClientRect() {
        const parent = this.parentNode, {left, top} = this.box ?? {left: 0, top: 0};
        if (!parent) return {left, top};
        const origin = Element.prototype.getBoundingClientRect.call(parent), at = key => Reflect.get(Element.prototype, key, parent);
        return {left: origin.left + at("clientLeft") + left - at("scrollLeft"),
            top: origin.top + at("clientTop") + top - at("scrollTop")};
    }
    getAttribute(name) { return this.attributes.get(name) ?? null; }
    setAttribute(name, value) { this.attributes.set(name, value); }
    removeAttribute(name) { this.attributes.delete(name); }
    addEventListener(type, listener) { (this.listeners[type] ??= []).push(listener); }
    contains(node) {
        for (; node; node = node.parentNode) if (node === this) return true;
        return false;
    }
    closest(selector) {
        for (let node = this; node; node = node.parentNode) if (matches(node, selector)) return node;
        return null;
    }
    querySelectorAll(selector) {
        return this.children.flatMap(child => [...(matches(child, selector) ? [child] : []), ...child.querySelectorAll(selector)]);
    }
    querySelector(selector) { return this.querySelectorAll(selector)[0] ?? null; }
    // Only a mounted control that is not hidden can take focus.
    focus() {
        let root = this;
        while (root.parentNode) root = root.parentNode;
        const doc = frames.map(frame => frame.contentDocument).find(doc => doc.documentElement === root);
        if (!doc || this.attributes.has("hidden") || doc.activeElement === this) return;
        if (doc.activeElement) fire(doc.activeElement, "focusout");
        doc.activeElement = this;
        fire(this, "focusin");
    }
}
function compound(node, selector) {
    const attr = name => node.attributes.get(name) ?? null;
    return [...selector.matchAll(/^[a-z]+|\.([\w-]+)|\[([\w-]+)(?:(~?=)"([^"]*)")?\]|:checked/g)].every(([token, cls, name, op, value]) =>
        token === ":checked" ? node.checked : cls ? attr("class")?.split(" ").includes(cls) :
        name ? attr(name) !== null && (!op || (op === "=" ? attr(name) === value : attr(name).split(" ").includes(value))) :
        node.localName === token);
}
function matches(node, selector) {
    return selector.split(",").some(part => {
        const [last, ...rest] = part.trim().split(/\s+/).reverse();
        let at = compound(node, last) ? node.parentNode : null;
        for (const step of rest) {
            while (at && !compound(at, step)) at = at.parentNode;
            if (!at) return false;
            at = at.parentNode;
        }
        return compound(node, last);
    });
}
let hidden = "";
const field = (localName, name, id) => new Element(localName, {name, "data-burin-id": String(id), ...(name === hidden && {hidden: ""})});
// Named controls shadow the form's own properties, as in a browser.
function form(attributes, controls) {
    const node = new Element("form", attributes, controls);
    for (const control of controls) if (control.attributes.has("name"))
        Object.defineProperty(node, control.attributes.get("name"), {value: control, configurable: true});
    return node;
}
const page = () => new Element("html", {class: "burin"}, [new Element("body", {}, [
    new Element("a", {href: "/next"}),
    new Element("details", {}, [new Element("summary")]),
    new Element("details", {}, [new Element("summary")]),
    new Element("img", {src: "assets/photo.webp"}),
    new Element("image", {href: "icons.png#cell"}),
    new Element("img", {src: "/fixed.png"}),
    new Element("image", {href: "../_burin/tester"}),
    new Element("img", {src: "//outside.invalid/image"}),
    form({method: "POST", action: "/save?x=1"}, [field("input", "method", 1), field("input", "getAttribute", 2),
        field("input", "action", 3), field("textarea", "note", 4), new Element("button", {name: "go", value: "1"})]),
    form({}, [field("input", "q", 5)]),
    // The second "a" repeats a value. Another form reuses the name.
    form({}, ["a", "b", "a"].map(value => new Element("input", {type: "radio", name: "choice", value}))
        .concat(new Element("input", {type: "radio", value: "alone"}))),
    form({}, [new Element("input", {type: "radio", name: "choice", value: "x", checked: ""}),
        new Element("input", {type: "radio", name: "choice", value: "y"})]),
])]);
// One clock drives images and caption groups with different text. Like the
// fixture, one group shows from 860 px and another, with multiline text,
// below it; a third with its own wording shows only in the widest pane.
const caption = (attributes, ...texts) => new Element("div", {"data-burin-layer": "captions", ...attributes},
    texts.map(textContent => Object.assign(new Element("small"), {textContent})));
const slides = () => new Element("html", {class: "burin"}, [new Element("body", {}, [
    new Element("div", {"data-burin-clock": "3,1000"}, [
        new Element("div", {"data-burin-layer": "images"}, ["/a.png", "/b.png", "/c.png"].map(src => new Element("figure", {}, [new Element("img", {src})]))),
        caption({}, "Mint", "Rose", "Sky"), caption({}, "One", "Two", "Three"),
        caption({"data-from": "860"}, "Mint", "Rose", "Sky"),
        caption({"data-below": "860"}, "Narrow\n    mint", "Narrow\n    rose", "Narrow\n    sky"),
        caption({"data-from": "861"}, "Wide mint", "Wide rose", "Wide sky"),
        new Element("div", {}, [0, 2, 4].map(value => new Element("input", {type: "radio", "data-burin-slide": "", name: "burin-slide", value: String(value)})))]),
    form({method: "POST", action: "/vote"}, [field("input", "pick", 7)]),
])]);
class FormData {
    constructor(form, submitter) {
        this.entries = [...form.querySelectorAll("input,textarea"), ...(submitter ? [submitter] : [])]
            .map(node => [node.attributes.get("name"), node.value]);
    }
    [Symbol.iterator]() { return this.entries[Symbol.iterator](); }
}
class DOMParser {
    parseFromString(raw) {
        assert(raw === "" || raw.startsWith("/"));
        const root = raw === "/slides" ? slides() : raw ? page() : new Element("html"), doc = new Element("#document", {}, [root]);
        doc.documentElement = root;
        return doc;
    }
}
const requests = [], frames = [], media = {matches: true};
let frame;
// The last request's signal and response. Responses keep the Fetch contract:
// ok only for 2xx, with the final URL and whether a redirect was followed.
let failure, deadline, signal, served;
function respond(url, body, {status = 200, type = "text/html; charset=utf-8", redirected = false, headers = {}} = {}) {
    served = new Response(body, {status, headers: {"Content-Type": type, ...headers}});
    return Object.defineProperties(served, {url: {value: String(url)}, redirected: {value: redirected}});
}
async function fetch(url, options) {
    if (typeof url === "string") return null;
    requests.push([options.method, url.pathname + url.search, options.body?.toString()]);
    signal = options.signal;
    served = undefined;
    if (failure === "timeout") return new Promise((_, reject) => {
        options.signal.addEventListener("abort", () => reject(options.signal.reason));
    });
    if (failure === "lost") throw Error("Connection lost");
    if (failure === "body") return respond(url, new ReadableStream({pull(stream) { stream.error(Error("Body interrupted")); }}));
    if (failure === "rejected" || failure === "redirected")
        return respond(url, "", {status: 405, type: "text/plain", redirected: failure === "redirected"});
    if (failure === "outside") return respond("http://elsewhere.invalid/page", "/");
    // An error status can carry a valid script-free document.
    const [code, moved] = failure?.split(" ") ?? [];
    if (code >= 400) return respond(url, url.pathname, {status: Number(code), redirected: !!moved});
    // A partial response whose range alone still parses as a whole page.
    if (code === "206") return respond(url, url.pathname,
        {status: 206, headers: {"Content-Range": "bytes 0-" + (url.pathname.length - 1) + "/4096"}});
    if (code === "204" || code === "205") return respond(url, null, {status: Number(code)});
    if (failure === "created") return respond(url, url.pathname, {status: 201, type: "Text/HTML; Charset=UTF-8"});
    if (failure === "empty") return respond(url, "");
    if (failure === "disguised") return respond(url, url.pathname, {type: "text/plain; charset=utf-8; x=text/html"});
    if (failure === "see other") return respond(new URL("/done.html", url), "/done.html", {redirected: true});
    if (url.pathname === "/missing.html") throw Error("Missing page");
    if (url.pathname === "/start.html") return respond(new URL("/gallery/page.html?x=1", url), "/gallery/page.html", {redirected: true});
    return respond(url, url.pathname);
}
const offsets = (x, y) => typeof x === "object" ? [x.left, x.top, x.behavior] : [x, y];
const status = {textContent: ""}, path = {defaultValue: "/start.html", value: "", blur() {}}, sizes = {value: "1440×900, 768×1024, 390×844"};
const stage = {clientWidth: 3000, clientHeight: 1200, style: {setProperty() {}}, replaceChildren() {}, append() {},
    setAttribute() {}, removeAttribute() {}};
const toolbar = {footer: status, main: stage, "#path": path, "#fit": {}, "#sizes": sizes, "#home": {}, "#back": {}, "#refresh": {}};
const document = {querySelector: selector => toolbar[selector], createElement(tag) {
    const node = {style: {setProperty() {}}, append() {}};
    if (tag !== "iframe") return node;
    frames.push(node);
    // Records the pane's last scroll. The tester window itself has none.
    node.contentWindow = {CSSStyleSheet: class { replaceSync() {} }, Element, scrolled: null,
        // Options carry the behavior. Mounting scrolls with plain coordinates.
        scrollTo(x, y) { this.scrolled = ["to", ...offsets(x, y)]; }, scrollBy(x, y) { this.scrolled = ["by", ...offsets(x, y)]; }};
    // Removing the focused control blurs it while the replacement mounts.
    node.contentDocument = {open() {}, write() {}, close() {}, importNode: root => root, activeElement: null, focused: true,
        hasFocus() { return this.focused; },
        replaceChild(root) {
            const lost = this.activeElement;
            root.parentNode = this.activeElement = null;
            this.documentElement = root;
            if (lost) fire(lost, "focusout");
        },
        querySelector(selector) { return this.documentElement.querySelector(selector); },
        // Unlike an element's querySelector, this includes the root element.
        getElementById(id) {
            const root = this.documentElement;
            return root.getAttribute("id") === id ? root : root.querySelector(`[id="${id}"]`);
        },
        querySelectorAll(selector) { return this.documentElement.querySelectorAll(selector); },
        // The generated stylesheet shows the slide that the clock's properties select.
        defaultView: {getComputedStyle(node) {
            const index = node.parentNode.children.indexOf(node), clock = node.closest("[data-burin-clock]");
            return {opacity: "1", visibility: node.style.props.get("visibility") ??
                clock.style.props.get("--burin-visibility-" + index) ?? (index ? "hidden" : "visible")};
        }}};
    return node;
}};
const scope = {document, fetch, Element, FormData, DOMParser, location: {origin: "http://127.0.0.1"},
    setTimeout(callback, delay) { deadline = {callback, delay}; return deadline; },
    clearTimeout(timer) { if (timer === deadline) deadline = null; },
    WebAssembly: {instantiateStreaming: (_, imports) => WebAssembly.instantiate(wasm, imports)},
    matchMedia: () => media, CSS: {escape: String}, ResizeObserver: class { observe() {} },
    // Slides advance only when a test runs the retained frame callback.
    requestAnimationFrame: callback => callback.name === "tick" ? (frame = callback, 0) : setTimeout(callback)};
const startAdapter = new Function(...Object.keys(scope), await readFile("src/etch_preview.js", "utf8"));
startAdapter(...Object.values(scope));
async function until(done) {
    for (let i = 0; i < 1000 && !done(); i++) await new Promise(resolve => setTimeout(resolve, 1));
    assert(done(), status.textContent);
}
function fire(target, type, extra = {}) {
    const event = {type, target, preventDefault() { this.defaultPrevented = true; }, ...extra};
    for (let node = target; node; node = node.parentNode) {
        for (const listener of node.listeners[type] ?? []) listener(event);
        node["on" + type]?.(event);
    }
    return event;
}
const panes = () => frames.slice(-3).map(frame => frame.contentDocument.documentElement);
const control = (root, name) => root.querySelector(`[name="${name}"]`);
const type = (root, name, value) => fire(Object.assign(control(root, name), {value}), "input");
// Report lengths so a mismatch in a 4 MiB value stays readable.
function shown(name, value) {
    const seen = panes().map(root => control(root, name).value);
    assert(seen.every(text => text === value), `${name}: ${seen.map(text => text.length)} characters, expected ${value.length}`);
}
const loaded = async count => {
    await until(() => requests.length === count && status.textContent.startsWith("Etch") && !status.textContent.includes("Loading"));
    return panes();
};
let roots = await loaded(1);
assert.deepEqual(requests, [["GET", "/start.html", undefined]]);

function checkMedia() {
    for (const root of panes()) {
        assert.deepEqual(root.querySelectorAll("img").map(n => n.getAttribute("src")),
            ["/gallery/assets/photo.webp", "/fixed.png", null]);
        assert.deepEqual(root.querySelectorAll("image").map(n => n.getAttribute("href")),
            ["/gallery/icons.png#cell", null]);
    }
}
checkMedia();

// An oversized edit leaves the transfer buffer untouched, and only its view
// is remounted from the accepted value. Siblings keep their documents.
type(roots[0], "note", fits);
shown("note", fits);
type(roots[0], "note", "é".repeat(capacity / 2));
assert.match(status.textContent, /exceeds the transfer buffer\. The accepted value is restored\.$/);
assert.notEqual(panes()[0], roots[0]);
assert(panes().slice(1).every((root, i) => root === roots[i + 1]));
shown("note", fits);
roots = panes();
type(roots[1], "note", "café");
shown("note", "café");
// An edit that fits the buffer but not the field budget is refused the same way.
type(roots[2], "method", "x".repeat(capacity - 4));
assert.match(status.textContent, /Etch refused this edit\. The accepted value is restored\.$/);
shown("method", "");
shown("note", "café");
assert.equal(requests.length, 1);

// A failed view cannot submit or follow a link. A current one and the toolbar can.
roots = panes();
const breakMiddle = () => {
    control(roots[1], "note").setAttribute("data-etch-key", "lost");
    type(roots[0], "note", "tea");
    assert.match(status.textContent, /Projection failed at 768px/);
};
breakMiddle();
const link = roots[1].querySelector("a");
assert(fire(link, "click").defaultPrevented);
assert(fire(roots[1].querySelector("form"), "submit").defaultPrevented);
assert.match(status.textContent, /This view is out of date/);
assert.equal(requests.length, 1);
path.value = "/edited";
toolbar["#home"].onclick();
type(roots[0], "note", "during success");
assert.match(status.textContent, /Edit refused while loading.*accepted value is restored/);
assert.equal(control(panes()[0], "note").value, "tea");
checkMedia();
roots = await loaded(2);
checkMedia();
assert.deepEqual(requests[1], ["GET", "/start.html", undefined]);
// A field named method cannot turn a POST into a GET, and fields named
// getAttribute or action cannot replace the authored action.
type(roots[2], "method", "get");
type(roots[2], "getAttribute", "x");
type(roots[2], "action", "/elsewhere");
breakMiddle();
const post = roots[2].querySelector("form");
fire(post, "submit", {submitter: control(roots[2], "go")});
roots = await loaded(3);
assert.deepEqual(requests[2], ["POST", "/save?x=1", "method=get&getAttribute=x&action=%2Felsewhere&note=tea&go=1"]);
assert(!/failed/.test(status.textContent), status.textContent);

// Typing into a failed view remounts it from the accepted state.
breakMiddle();
type(roots[1], "note", "unsent");
assert.match(status.textContent, /Etch refused this edit\. The accepted value is restored\.$/);
shown("note", "tea");
assert(!/failed/.test(status.textContent), status.textContent);

// A refused edit keeps keyboard focus on the original control. The shared
// ring never outlives native focus or moves focus into a view that lost it.
const settle = () => new Promise(resolve => setTimeout(resolve));
const rings = () => panes().map(root => root.querySelector("[data-etch-focus]")?.attributes.get("name") ?? null);
const first = frames.at(-3).contentDocument, oversized = "é".repeat(capacity / 2);
control(panes()[0], "note").focus();
assert.deepEqual(rings(), ["note", "note", "note"]);
type(panes()[0], "note", oversized);
await settle();
assert.equal(first.activeElement, control(panes()[0], "note"));
assert.deepEqual(rings(), ["note", "note", "note"]);
first.focused = false;
type(panes()[0], "note", oversized);
await settle();
assert.equal(first.activeElement, null);
assert.deepEqual(rings(), [null, null, null]);
first.focused = true;
control(panes()[0], "note").focus();
hidden = "note";
type(panes()[0], "note", oversized);
await settle();
hidden = "";
assert.equal(first.activeElement, null);
assert.deepEqual(rings(), [null, null, null]);
shown("note", "tea");
// A current view's oversized route is reported as such, from a form or the toolbar.
type(panes()[1], "q", "x".repeat(2048));
fire(panes()[1].querySelectorAll("form")[1], "submit");
assert.match(status.textContent, /^The route is too long or is not a local app path\.$/);
const route = path.value;
path.value = "/" + "x".repeat(2048);
path.onkeydown({key: "Enter"});
assert.match(status.textContent, /^The route is too long or is not a local app path\.$/);
path.value = route;
// Clearing a field projects an empty value everywhere.
type(panes()[1], "q", "");
shown("q", "");
assert(!/failed/.test(status.textContent), status.textContent);
assert.equal(requests.length, 3);

// Each radio group keeps one choice, so returning to an earlier option, a
// repeated value and a nameless radio reach every pane. The other form's
// group with the same name keeps its default.
const radios = (root, form) => root.querySelectorAll("form")[form].querySelectorAll("input");
const pick = (root, form, index) => fire(Object.assign(radios(root, form)[index], {checked: true}), "change");
const picked = (form, expected) => assert.deepEqual(panes().map(root => radios(root, form).map(radio => radio.checked)), [expected, expected, expected]);
picked(3, [true, false]);
pick(panes()[0], 2, 0);
pick(panes()[1], 2, 1);
pick(panes()[2], 2, 0);
picked(2, [true, false, false, false]);
pick(panes()[1], 2, 2);
picked(2, [false, false, true, false]);
pick(panes()[0], 2, 3);
picked(2, [false, false, true, true]);
picked(3, [true, false]);
pick(panes()[2], 3, 1);
pick(panes()[2], 2, 0);
assert(!/failed/.test(status.textContent), status.textContent);

// Retired documents stay inert after a preset change.
const retired = panes();
sizes.value = "859×900, 860×900, 861×900";
sizes.onchange();
shown("note", "tea");
picked(2, [true, false, false, true]);
picked(3, [false, true]);
pick(retired[0], 2, 1);
picked(2, [true, false, false, true]);
assert(fire(retired[0].querySelector("a"), "click").defaultPrevented);
fire(retired[1].querySelector("form"), "submit", {submitter: control(retired[1], "go")});
type(retired[2], "note", "retired");
shown("note", "tea");
assert.equal(requests.length, 3);
// A failed visit retains accepted fields and permits new edits after cancellation.
path.value = "/missing.html";
path.onkeydown({key: "Enter"});
control(panes()[1], "note").focus();
type(panes()[1], "note", "during failure");
assert.match(status.textContent, /Edit refused while loading.*accepted value is restored/);
shown("note", "tea");
await until(() => status.textContent === "Missing page");
assert.equal(frames.at(-2).contentDocument.activeElement, control(panes()[1], "note"));
type(panes()[1], "note", "after failure");
shown("note", "after failure");
// Empty POST action retains the committed query even when the toolbar differs.
path.value = "/missing.html";
path.onkeydown({key: "Enter"});
await until(() => status.textContent === "Missing page");
assert.equal(path.value, "/missing.html");
const empty = panes()[0].querySelectorAll("form")[1];
empty.setAttribute("action", "");
empty.setAttribute("method", "post");
fire(empty, "submit");
await loaded(6);
assert.deepEqual(requests[5], ["POST", "/save?x=1", "q="]);
// A missing GET action replaces the query of the committed page.
path.value = "/draft";
fire(panes()[1].querySelectorAll("form")[1], "submit");
await loaded(7);
assert.deepEqual(requests[6], ["GET", "/save?q=", undefined]);

// A disclosure write queues a toggle that reports the delivered state. A pane
// whose later field keeps failing must not take that echo for an edit and
// remount again, while a genuine toggle, even coalesced with an echo, is sent.
const disclosures = root => root.querySelectorAll("details");
const opened = expected => assert.deepEqual(panes().map(root => disclosures(root).map(node => node.open)), [expected, expected, expected]);
// Bounded only so that a replay loop fails here instead of hanging.
const drain = () => {
    for (let i = 0; i < 8 && toggles.length; i++) fire(toggles.shift(), "toggle");
    return toggles.length;
};
const toggle = (pane, index) => { const node = disclosures(panes()[pane])[index]; node.open = !node.open; };
opened([false, false]);
toggle(0, 0);
toggle(2, 1);
assert.equal(drain(), 0);
opened([true, true]);
const middle = frames.at(-2).contentDocument, sides = [panes()[0], panes()[2]];
let mounts = 0, noteless = true;
// The middle pane keeps mounting documents without the note field.
middle.importNode = root => {
    mounts++;
    const note = control(root, "note");
    if (noteless) note.parentNode.children.splice(note.parentNode.children.indexOf(note), 1);
    return root;
};
control(panes()[1], "note").setAttribute("data-etch-key", "lost");
type(panes()[0], "note", "kept");
assert.match(status.textContent, /Projection failed at 860px;/);
assert.equal(toggles.length, 0);
// The next delivery remounts it, replays both disclosures and fails again.
type(panes()[2], "note", "again");
assert.equal(mounts, 1);
assert.match(status.textContent, /Projection failed at 860px;/);
assert.equal(toggles.length, 2);
assert.equal(drain(), 0);
assert.equal(mounts, 1);
assert.deepEqual([panes()[0], panes()[2]], sides);
// The first genuine toggle in that pane, coalesced with an echo, is refused
// as stale and remounts it once.
type(panes()[0], "note", "echo");
assert.equal(mounts, 2);
toggle(1, 0);
assert.equal(toggles.length, 2);
assert.equal(drain(), 0);
assert.equal(mounts, 3);
assert.match(status.textContent, /Etch refused this edit\.$/);
// A healthy pane sends a toggle coalesced with the echo of a peer's edit.
// Each accepted edit remounts the failing pane once more, and no echo does.
toggle(0, 1);
fire(toggles.shift(), "toggle");
assert.equal(mounts, 4);
assert(toggles.includes(disclosures(panes()[2])[1]));
toggle(2, 1);
assert.equal(drain(), 0);
assert.equal(mounts, 5);
assert.deepEqual([0, 2].map(pane => disclosures(panes()[pane]).map(node => node.open)), [[true, true], [true, true]]);
assert.deepEqual([panes()[0], panes()[2]], sides);
// Once the pane can mount the field, an edit elsewhere recovers it without a request.
noteless = false;
const fetched = requests.length;
type(panes()[2], "note", "healed");
assert.equal(mounts, 6);
assert(!/failed/.test(status.textContent), status.textContent);
assert.equal(drain(), 0);
assert.equal(mounts, 6);
opened([true, true]);
shown("note", "healed");
assert.equal(requests.length, fetched);

// Drive the request deadline without waiting for wall time. Each failure
// leaves the same editable form mounted, with no automatic resubmission.
const retained = panes();
for (const [method, fault, message] of [
    ["GET", "timeout", /Timed out loading .*try again/],
    ["GET", "lost", /^Connection lost$/],
    ["GET", "outside", /^Choose a local app path\.$/],
    ["GET", "500", /^The app returned HTTP 500\.$/],
    ["GET", "empty", /^Expected a script-free Burin document\.$/],
    ["GET", "disguised", /^The app returned HTTP 200 without an HTML view\.$/],
    ["POST", "timeout", /Timed out loading .*after 5 s/],
    ["POST", "lost", /Connection lost/],
    ["POST", "body", /Body interrupted/],
    ["POST", "rejected", /^The app returned HTTP 405 without an HTML view\.$/],
    ["POST", "redirected", /^The app returned HTTP 405 without an HTML view\. Check whether the submission was processed before sending again\.$/],
    ["POST", "405", /^The app returned HTTP 405\.$/],
    ["POST", "422", /^The app returned HTTP 422\. Check whether the submission was processed before sending again\.$/],
    ["POST", "500", /^The app returned HTTP 500\. Check whether the submission was processed before sending again\.$/],
    ["POST", "500 redirected", /^The app returned HTTP 500\. Check whether the submission was processed before sending again\.$/],
    ["POST", "206", /^The app returned HTTP 206\. Check whether the submission was processed before sending again\.$/],
    ["GET", "206", /^The app returned HTTP 206\.$/],
    ["POST", "204", /^The app returned HTTP 204\. Check whether the submission was processed before sending again\.$/],
    ["GET", "205", /^The app returned HTTP 205\.$/],
]) {
    const before = requests.length, draft = method + fault;
    type(retained[0], "note", draft);
    failure = fault;
    if (method === "GET") toolbar["#refresh"].onclick();
    else fire(retained[0].querySelector("form"), "submit");
    assert.equal(requests[before][0], method);
    if (fault === "timeout") {
        assert.equal(deadline.delay, 5000);
        deadline.callback();
    }
    await until(() => !deadline);
    failure = undefined;
    assert.match(status.textContent, message);
    if (method === "POST" && fault !== "rejected" && fault !== "405") {
        assert.match(status.textContent, /Check whether the submission was processed before sending again/);
        assert.doesNotMatch(status.textContent, /try again/i);
    } else assert.doesNotMatch(status.textContent, /submission/);
    assert.equal(requests.length, before + 1);
    // A response rejected before its body is read is released unread.
    assert(signal.aborted);
    if (served && fault !== "body" && fault !== "empty") assert(!served.bodyUsed, fault);
    panes().forEach((root, i) => assert.equal(root, retained[i]));
    shown("note", draft);
}
// A failed Back keeps the page, its edits, focus and history. A POST that
// then succeeds through a redirect commits its final route, and Back returns.
const committed = path.value, middleNote = () => control(retained[1], "note");
middleNote().focus();
type(retained[1], "note", "kept");
failure = "404";
toolbar["#back"].onclick();
await until(() => !deadline);
failure = undefined;
assert.equal(status.textContent, "The app returned HTTP 404.");
panes().forEach((root, i) => assert.equal(root, retained[i]));
shown("note", "kept");
assert.equal(frames.at(-2).contentDocument.activeElement, middleNote());
assert.equal(path.value, committed);
failure = "see other";
fire(retained[0].querySelector("form"), "submit");
failure = undefined;
await loaded(requests.length);
assert.equal(path.value, "/done.html");
assert(panes().every((root, i) => root !== retained[i]));
assert.match(requests.at(-1)[2], /note=kept/);
toolbar["#back"].onclick();
await loaded(requests.length);
assert.deepEqual(requests.at(-1), ["GET", committed, undefined]);
assert.equal(path.value, committed);
// A created page whose media type differs only in case and parameters is new.
const returned = panes();
type(returned[2], "note", "created");
failure = "created";
fire(returned[0].querySelector("form"), "submit");
failure = undefined;
await loaded(requests.length);
assert.deepEqual(requests.at(-1), ["POST", "/save?x=1", "method=&getAttribute=&action=&note=created"]);
assert.equal(path.value, "/save?x=1");
assert(panes().every((root, i) => root !== returned[i]));

// Each pane checks its painted slides against what it mounted, so damage is
// found in any pane, including the first and one where a group shows alone.
const dot = (root, index) => root.querySelectorAll("input[data-burin-slide]")[index];
path.value = "/slides";
path.onkeydown({key: "Enter"});
await until(() => /Slide 1 of 3.*Verified$/.test(status.textContent));
fire(dot(panes()[2], 1), "click");
await until(() => /Slide 2 of 3.*Verified$/.test(status.textContent));
assert(!panes().some(root => root.querySelector("[data-etch-slide]")));
const late = panes()[1].querySelectorAll('[data-burin-layer="captions"]')[1].children;
late[1].style.setProperty("visibility", "hidden");
late[2].style.setProperty("visibility", "visible");
fire(dot(panes()[0], 1), "click");
await until(() => status.textContent === "Mismatch at 860px · captions · expected slide 2");
late[1].style.props.clear();
late[2].style.props.clear();
const verified = async () => {
    fire(dot(panes()[0], 1), "click");
    await until(() => /Slide 2 of 3.*Verified$/.test(status.textContent));
};
async function damaged(pane, group, change, expected) {
    const slide = panes()[pane].querySelectorAll("[data-burin-layer]")[group].children[1];
    const undo = change(slide);
    fire(dot(panes()[0], 1), "click");
    await until(() => status.textContent === expected + " · expected slide 2");
    undo();
    await verified();
}
await verified();
const retext = text => slide => {
    const before = slide.textContent;
    slide.textContent = text;
    return () => { slide.textContent = before; };
};
await damaged(0, 1, retext("Changed"), "Mismatch at 859px · captions");
await damaged(1, 3, retext("Changed"), "Mismatch at 860px · captions");
await damaged(2, 5, retext("Changed"), "Mismatch at 861px · captions");
await damaged(1, 2, retext("One"), "Mismatch at 860px · captions");
await damaged(1, 0, slide => {
    const image = slide.querySelector("img");
    image.setAttribute("src", "/c.png");
    return () => image.setAttribute("src", "/b.png");
}, "Mismatch at 860px · images");
// Each pane checks every slide group against the one it mounted in that slot,
// even when the moved nodes still show what they mounted.
const clockIn = pane => panes()[pane].querySelector("[data-burin-clock]");
const layer = (pane, slot) => panes()[pane].querySelectorAll("[data-burin-layer]")[slot];
function put(parent, index, node) {
    const old = parent.children[index];
    parent.children[index] = node;
    node.parentNode = parent;
    return old;
}
// Exchanging the same two slots again undoes it.
const exchange = (a, i, b, j) => () => {
    put(b, j, put(a, i, b.children[j]));
    return () => put(b, j, put(a, i, b.children[j]));
};
async function broken(pane, change, expected, slide = 1) {
    const undo = change();
    fire(dot(panes()[pane], slide), "click");
    await until(() => status.textContent === expected + " · expected slide " + (slide + 1));
    undo();
    fire(dot(panes()[pane], slide), "click");
    await until(() => new RegExp("Slide " + (slide + 1) + " of 3.*Verified$").test(status.textContent));
}
// Active captions with different text, swapped between two shown groups.
await broken(0, exchange(layer(0, 1), 1, layer(0, 2), 1), "Mismatch at 859px · captions");
await broken(2, exchange(layer(2, 3), 1, layer(2, 5), 1), "Mismatch at 861px · captions");
// Slides swapped while inactive paint correctly until selected in that pane.
{
    const undo = exchange(layer(1, 1), 2, layer(1, 2), 2)();
    await verified();
    fire(dot(panes()[1], 2), "click");
    await until(() => status.textContent === "Mismatch at 860px · captions · expected slide 3");
    undo();
    fire(dot(panes()[1], 2), "click");
    await until(() => /Slide 3 of 3.*Verified$/.test(status.textContent));
}
// Whole groups swapped, including a shown group with one this pane hides.
await broken(1, exchange(clockIn(1), 1, clockIn(1), 2), "Mismatch at 860px · captions");
await broken(0, exchange(clockIn(0), 3, clockIn(0), 4), "Mismatch at 859px · captions");
// The same text in another group: one that shows from 860 px, and its slide.
await broken(0, exchange(clockIn(0), 1, clockIn(0), 3), "Mismatch at 859px · captions");
await broken(1, exchange(layer(1, 1), 1, layer(1, 3), 1), "Mismatch at 860px · captions");
// A group moved, replaced or removed.
await broken(2, () => {
    const clock = clockIn(2), [moved] = clock.children.splice(2, 1);
    clock.children.splice(5, 0, moved);
    return () => clock.children.splice(2, 0, ...clock.children.splice(5, 1));
}, "Mismatch at 861px · captions");
await broken(2, () => {
    const clock = clockIn(2), stand = caption({}, "One", "Rose", "Three"), old = put(clock, 2, stand);
    return () => put(clock, 2, old);
}, "Mismatch at 861px · captions");
// A replacement group that hides at this width, around the mounted slides.
await broken(1, () => {
    const clock = clockIn(1), old = clock.children[1], stand = caption({"data-below": "860"});
    stand.children = old.children;
    for (const slide of old.children) slide.parentNode = stand;
    put(clock, 1, stand);
    return () => { for (const slide of put(clock, 1, old).children) slide.parentNode = old; };
}, "Mismatch at 860px · captions");
// A group moved past an ordinary sibling or into a new parent keeps its
// layer order, whether this pane shows or hides it.
for (const pane of [0, 2]) {
    await broken(pane, exchange(clockIn(pane), 5, clockIn(pane), 6), "Mismatch at " + (859 + pane) + "px · captions");
    await broken(pane, () => {
        const clock = clockIn(pane), wrapper = new Element("div"), group = put(clock, 5, wrapper);
        wrapper.children.push(group);
        group.parentNode = wrapper;
        return () => put(clock, 5, group);
    }, "Mismatch at " + (859 + pane) + "px · captions");
}
for (const pane of [2, 0]) await broken(pane, () => {
    const clock = clockIn(pane), [gone] = clock.children.splice(5, 1);
    return () => clock.children.splice(5, 0, gone);
}, "Mismatch at " + (859 + pane) + "px · captions");
await verified();
// A clock lost after it was presented but before its fades are awaited
// leaves its mounted slots missing.
{
    const clock = clockIn(1), body = clock.parentNode;
    fire(dot(panes()[0], 1), "click");
    assert.match(status.textContent, /Slide 2 of 3/);
    assert.doesNotMatch(status.textContent, /failed/);
    const at = body.children.indexOf(clock);
    body.children.splice(at, 1);
    await until(() => status.textContent === "Mismatch at 860px · images · expected slide 2");
    body.children.splice(at, 0, clock);
    await verified();
}
// A POST whose outcome is unknown stays reported through slide advances,
// edits and selections, until the next navigation starts.
{
    const uncertain = "Connection lost Check whether the submission was processed before sending again.";
    failure = "lost";
    fire(panes()[1].querySelector("form"), "submit");
    await until(() => !deadline);
    failure = undefined;
    assert.equal(status.textContent, uncertain);
    // The warning leads, apart from the delivery and its verification.
    const warned = slide => new RegExp("^" + uncertain.replaceAll(".", "\\.") +
        "  —  Etch  ·  3 linked views  ·  Document \\d+  ·  Slide " + slide + " of 3  ·  Verified$").test(status.textContent);
    media.matches = false;
    media.onchange();
    frame(performance.now() + 1000);
    await until(() => warned(3));
    type(panes()[0], "pick", "a");
    shown("pick", "a");
    await until(() => warned(3));
    fire(dot(panes()[2], 1), "click");
    await until(() => warned(2));
    const lateral = layer(1, 1).children;
    lateral[2].style.setProperty("visibility", "hidden");
    frame(performance.now() + 1000);
    await until(() => status.textContent === uncertain + "  —  Mismatch at 860px · captions · expected slide 3");
    lateral[2].style.props.clear();
    media.matches = true;
    media.onchange();
    path.value = "/slides";
    path.onkeydown({key: "Enter"});
    await until(() => /^Etch .*Slide 1 of 3  ·  Verified$/.test(status.textContent));
    assert(!status.textContent.includes("Check whether"));
}
// Responsive hiding is not damage: each pane shows its own groups.
assert.deepEqual(panes().map(root => root.querySelectorAll('[data-burin-layer="captions"]')
    .filter(group => group.getClientRects().length).length), [3, 3, 4]);
// A remount records the new panes' groups, at other widths.
sizes.value = "861×900, 860×900, 859×900";
status.textContent = "";
sizes.onchange();
fire(dot(panes()[0], 1), "click");
await until(() => /Slide 2 of 3.*Verified$/.test(status.textContent));
await broken(2, exchange(layer(2, 1), 1, layer(2, 2), 1), "Mismatch at 859px · captions");
await broken(0, exchange(layer(0, 3), 1, layer(0, 5), 1), "Mismatch at 861px · captions");
// A shown group's active caption swapped with a hidden group's.
await broken(1, exchange(layer(1, 3), 1, layer(1, 5), 1), "Mismatch at 860px · captions");
sizes.value = "859×900, 860×900, 861×900";
sizes.onchange();
await verified();
// A view's links and form actions resolve against its committed page, here
// the nested final URL of a redirect, and never send a fragment. GET data
// replaces the action's query and POST keeps it. The toolbar resolves from the root.
async function fromRedirected(act) {
    let before = requests.length;
    path.value = "/start.html";
    path.onkeydown({key: "Enter"});
    await loaded(before + 1);
    assert.equal(path.value, "/gallery/page.html?x=1");
    before = requests.length;
    act(panes()[1]);
    return before;
}
const anchor = href => root => {
    const link = root.querySelector("a");
    link.setAttribute("href", href);
    assert(fire(link, "click").defaultPrevented);
};
const search = attributes => root => {
    const node = root.querySelectorAll("form")[1];
    for (const [name, value] of Object.entries(attributes)) node.setAttribute(name, value);
    type(root, "q", "tea");
    fire(node, "submit");
};
for (const [act, expected] of [
    [anchor("next?y=2#top"), ["GET", "/gallery/next?y=2", undefined]],
    [anchor("../up"), ["GET", "/up", undefined]],
    [anchor("?y=3"), ["GET", "/gallery/page.html?y=3", undefined]],
    [anchor("/next"), ["GET", "/next", undefined]],
    [search({action: "search?old=1#top"}), ["GET", "/gallery/search?q=tea", undefined]],
    [search({action: "search#top"}), ["GET", "/gallery/search?q=tea", undefined]],
    [search({action: "#top"}), ["GET", "/gallery/page.html?q=tea", undefined]],
    [search({}), ["GET", "/gallery/page.html?q=tea", undefined]],
    [search({action: ""}), ["GET", "/gallery/page.html?q=tea", undefined]],
    [search({action: "http://127.0.0.1/abs?z=1#top"}), ["GET", "/abs?q=tea", undefined]],
    [search({action: "/save?x=1"}), ["GET", "/save?q=tea", undefined]],
    [search({method: "post", action: "save?keep=1#top"}), ["POST", "/gallery/save?keep=1", "q=tea"]],
    [search({method: "post", action: "#top"}), ["POST", "/gallery/page.html?x=1", "q=tea"]],
    [search({method: "post"}), ["POST", "/gallery/page.html?x=1", "q=tea"]],
    [search({method: "post", action: ""}), ["POST", "/gallery/page.html?x=1", "q=tea"]],
    [search({method: "post", action: "/save?x=1"}), ["POST", "/save?x=1", "q=tea"]],
]) {
    const before = await fromRedirected(act);
    await loaded(before + 1);
    assert.deepEqual(requests.at(-1), expected);
}
// Fields named action and method cannot replace a relative authored action.
await loaded(1 + await fromRedirected(root => {
    const node = root.querySelector("form");
    node.setAttribute("action", "save#top");
    type(root, "method", "get");
    type(root, "action", "/elsewhere");
    fire(node, "submit", {submitter: control(root, "go")});
}));
assert.deepEqual(requests.at(-1).slice(0, 2), ["POST", "/gallery/save"]);
assert.match(requests.at(-1)[2], /^method=get&getAttribute=[^&]*&action=%2Felsewhere&note=[^&]*&go=1$/);
// The local checks still apply after resolution.
for (const act of [anchor("../_burin/tester.wasm"), anchor("http://elsewhere.invalid/page"),
    search({action: "../_burin/tester.wasm"}), search({method: "post", action: "//elsewhere.invalid/save"})]) {
    const before = await fromRedirected(act);
    assert.equal(status.textContent, "Choose a local app path.");
    assert.equal(requests.length, before);
}
await loaded(1 + await fromRedirected(() => {
    path.value = "next";
    path.onkeydown({key: "Enter"});
}));
assert.deepEqual(requests.at(-1), ["GET", "/next", undefined]);
// A fragment of the same document scrolls only the clicked pane: to an id or
// anchor name, raw or decoded, or to the top. A missing or malformed target
// does nothing. None sends a request or disturbs the draft.
await loaded(1 + await fromRedirected(() => toolbar["#refresh"].onclick()));
const marked = panes();
type(marked[1], "note", "draft");
marked[1].querySelectorAll("details")[0].setAttribute("id", "intro");
marked[1].querySelectorAll("details")[0].box = {left: 0, top: 300};
marked[1].querySelectorAll("details")[1].setAttribute("id", "café");
marked[1].querySelectorAll("details")[1].box = {left: 5, top: 600};
const legacy = marked[1].querySelector("a");
legacy.setAttribute("name", "legacy");
legacy.box = {left: 0, top: -20};
const fetchedBefore = requests.length, statusBefore = status.textContent;
for (const [href, scrolled] of [
    ["#intro", ["by", 0, 300, "instant"]],
    ["#café", ["by", 5, 600, "instant"]],
    ["#caf%C3%A9", ["by", 5, 600, "instant"]],
    ["#legacy", ["by", 0, -20, "instant"]],
    ["?x=1#intro", ["by", 0, 300, "instant"]],
    ["page.html?x=1#intro", ["by", 0, 300, "instant"]],
    ["/gallery/page.html?x=1#intro", ["by", 0, 300, "instant"]],
    ["http://127.0.0.1/gallery/page.html?x=1#top", ["to", 0, 0, "instant"]],
    ["#top", ["to", 0, 0, "instant"]],
    ["#TOP", ["to", 0, 0, "instant"]],
    ["#", ["to", 0, 0, "instant"]],
    ["#missing", null],
    ["#%E0%A4%A", null],
    ["#%", null],
]) {
    frames.slice(-3).forEach(frame => { frame.contentWindow.scrolled = null; });
    anchor(href)(marked[1]);
    assert.deepEqual(frames.slice(-3).map(frame => frame.contentWindow.scrolled), [null, scrolled, null], href);
    assert.equal(requests.length, fetchedBefore, href);
    assert.equal(status.textContent, statusBefore, href);
    panes().forEach((root, i) => assert.equal(root, marked[i]));
    shown("note", "draft");
}
// A target outside a nested scroller's view scrolls that scroller to its
// inner edge, within its room, then the pane by what remains on each axis,
// keeping keyboard focus. The article's 2px border offsets both axes. The
// document root itself is also a target, and returns a scrolled pane to its origin.
const body = marked[1].querySelector("body"), deep = new Element("p", {id: "deep"}), below = new Element("p", {id: "late"});
const side = new Element("p", {id: "side"});
const article = new Element("article", {}, [deep, below, side]);
// It scrolls smoothly, so only one instant scroll per container lands before
// the next measurement.
Object.assign(article, {parentNode: body, box: {left: 0, top: 200}, room: {left: 400, top: 1151}, border: 2, smooth: true});
deep.box = {left: 0, top: 1045};
below.box = {left: 0, top: 1300};
side.box = {left: 700, top: 50};
body.children.push(article);
marked[1].setAttribute("id", "whole");
control(marked[1], "note").focus();
const focusedNote = control(marked[1], "note"), statusFocused = status.textContent;
// At (2, 1247), #deep needs 1045 of the article's room and leaves (2, 202).
// At (2, 1502), #late is held at 1151 and leaves (2, 351). At (702, 252),
// #side needs 700 across but gets 400, and 50 down, leaving (302, 202).
for (const [href, [scrollLeft, scrollTop], scrolled, scrolledPane = 0] of [
    ["#deep", [0, 1045], ["by", 2, 202, "instant"]],
    ["?x=1#late", [0, 1151], ["by", 2, 351, "instant"]],
    ["#side", [400, 50], ["by", 302, 202, "instant"]],
    ["#whole", [0, 0], ["by", 0, -500, "instant"], 500],
]) {
    article.scrollTo({left: 0, top: 0, behavior: "instant"});
    article.scrolls = 0;
    marked[1].box = {left: 0, top: -scrolledPane};
    frames.slice(-3).forEach(frame => { frame.contentWindow.scrolled = null; });
    anchor(href)(marked[1]);
    assert.equal(article.scrollTop, scrollTop, href);
    assert.equal(article.scrollLeft, scrollLeft, href);
    assert.equal(article.scrolls, href === "#whole" ? 0 : 1, href);
    assert.deepEqual([body.scrollLeft, body.scrollTop], [0, 0], href);
    assert.deepEqual(frames.slice(-3).map(frame => frame.contentWindow.scrolled), [null, scrolled, null], href);
    assert.equal(frames.at(-2).contentDocument.activeElement, focusedNote, href);
    assert.equal(requests.length, fetchedBefore, href);
    assert.equal(status.textContent, statusFocused, href);
    shown("note", "draft");
}
delete marked[1].box;
// A target inside a scrollable form still aligns there: controls named after
// the members a jump uses hide only the form's own properties. The form
// itself, whose parent is the body, is a target too.
const named = ["scrollTo", "scrollLeft", "scrollTop", "clientLeft", "clientTop", "getBoundingClientRect", "parentElement"]
    .map(name => new Element("input", {name}));
const wanted = new Element("input", {id: "pick", name: "pick"});
const order = form({id: "order"}, [...named, wanted]);
Object.assign(order, {parentNode: body, box: {left: 0, top: 200}, room: {left: 20, top: 500}, border: 1, smooth: true});
wanted.box = {left: 30, top: 900};
body.children.push(order);
assert.equal(order.scrollTo, named[0]);
// At (31, 1101), #pick needs (30, 900) of the form's room, gets (20, 500)
// and leaves (11, 601).
for (const [href, [scrollLeft, scrollTop], scrolled, scrolls] of [
    ["#pick", [20, 500], ["by", 11, 601, "instant"], 1],
    ["#order", [0, 0], ["by", 0, 200, "instant"], 0],
]) {
    Element.prototype.scrollTo.call(order, {left: 0, top: 0, behavior: "instant"});
    order.scrolls = 0;
    frames.slice(-3).forEach(frame => { frame.contentWindow.scrolled = null; });
    anchor(href)(marked[1]);
    assert.deepEqual(["scrollLeft", "scrollTop"].map(key => Reflect.get(Element.prototype, key, order)), [scrollLeft, scrollTop], href);
    assert.equal(order.scrolls, scrolls, href);
    assert.deepEqual([body.scrollLeft, body.scrollTop], [0, 0], href);
    assert.deepEqual(frames.slice(-3).map(frame => frame.contentWindow.scrolled), [null, scrolled, null], href);
    assert.equal(frames.at(-2).contentDocument.activeElement, focusedNote, href);
    assert.equal(requests.length, fetchedBefore, href);
    assert.equal(status.textContent, statusFocused, href);
    panes().forEach((root, i) => assert.equal(root, marked[i]));
    shown("note", "draft");
}
// The same fragment on another document is an ordinary visit, made once.
anchor("page.html#intro")(marked[1]);
await loaded(fetchedBefore + 1);
assert.deepEqual(requests.at(-1), ["GET", "/gallery/page.html", undefined]);
// A retired pane's fragment neither scrolls nor fetches.
frames.slice(-3).forEach(frame => { frame.contentWindow.scrolled = null; });
anchor("#intro")(marked[1]);
assert.equal(frames.at(-2).contentWindow.scrolled, null);
assert.equal(requests.length, fetchedBefore + 1);
// An unconfigured toolbar falls back to the root for startup and Home.
path.defaultValue = "";
const before = requests.length;
startAdapter(...Object.values(scope));
await loaded(before + 1);
assert.deepEqual(requests.at(-1), ["GET", "/", undefined]);
path.value = "/draft";
toolbar["#home"].onclick();
await loaded(before + 2);
assert.deepEqual(requests.at(-1), ["GET", "/", undefined]);
console.log("Etch adapter navigation gates, authored form attributes and edit restoration passed");
