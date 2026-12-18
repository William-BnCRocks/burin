// Only handle marked controls once the local Zig views are ready.
(async () => {
    const main = document.querySelector("main[data-burin-view]");
    if (!main || document.querySelectorAll("main[data-burin-view]").length !== 1 ||
        document.querySelector("base") || !window.WebAssembly ||
        !WebAssembly.instantiateStreaming || !window.SubmitEvent ||
        !("submitter" in SubmitEvent.prototype)) return;
    // The static documents already have working relative links under file://.
    // Browsers restrict file fetches, so leave navigation to those documents.
    if (location.protocol === "file:") return;
    const script = document.currentScript;
    const portable = script?.getAttribute("src")?.startsWith("./");
    const root = portable ? new URL("../", script.src) : new URL("/", location.href);
    if (root.origin !== location.origin || !location.pathname.startsWith(root.pathname)) return;
    // Scrolling input states where the reader wants to be even when nothing
    // can move, such as a wheel at a clamped edge or a pan the browser took.
    // Ctrl+Home and Ctrl+End scroll too, while Alt+Left still only goes Back.
    const scrolling = event => event.type === "wheel" || event.type === "pointercancel" ||
        event.type === "keydown" && !event.altKey && !event.metaKey &&
        (event.ctrlKey ? /^(Home|End)$/ : /^(Arrow(Up|Down|Left|Right)|Page(Up|Down)|Home|End| )$/).test(event.key) &&
        !event.target.closest?.("input, textarea, select, button, [contenteditable]");
    // The reader can scroll before the views are ready. Startup restoration
    // then leaves each region they moved, or tried to, and the focus to them.
    const touched = new Set(), early = new AbortController();
    for (const type of ["scroll", "keydown", "wheel", "pointercancel"])
        addEventListener(type, event => {
            const el = event.target;
            if (event.type === "scroll") touched.add(el === document ? window : el);
            else if (scrolling(event)) touched.add(el.closest?.("[data-burin-scroll]") || window);
        }, { capture: true, passive: true, signal: early.signal });
    const { instance } = await WebAssembly.instantiateStreaming(fetch(new URL("_burin/views.wasm", root)))
        .catch(error => {
            early.abort();
            throw error;
        });
    const app = instance.exports;
    const decoder = new TextDecoder("utf-8", { fatal: true });
    const encoder = new TextEncoder();
    const bytes = (ptr, len) => new Uint8Array(app.memory.buffer, ptr, len);

    function render(url) {
        if (!url.pathname.startsWith(root.pathname)) return false;
        const path = encoder.encode("/" + url.pathname.slice(root.pathname.length) + url.search);
        if (path.length > app.route_cap()) return false;
        bytes(app.route_ptr(), path.length).set(path);
        const size = app.render_view(path.length);
        if (!size) return false;
        // The Zig app owns this markup and must escape untrusted text.
        const html = decoder.decode(bytes(app.body_ptr(), size));
        const title = decoder.decode(bytes(app.title_ptr(), app.title_len()));
        const template = document.createElement("template");
        template.innerHTML = html;
        pin(template.content, url);
        main.replaceChildren(template.content);
        document.title = title;
        return true;
    }

    // pushState changes how relative URLs resolve, including persistent chrome
    // and newly rendered views before the URL updates. Resolve them explicitly.
    function pin(scope, base) {
        const selector = portable
            ? "a[href], form[action], img[src], svg image[href]"
            : "img[src], svg image[href]";
        for (const el of scope.querySelectorAll(selector)) {
            const media = el.localName === "img" || el.localName === "image";
            const key = el.localName === "form" ? "action" : el.localName === "img" ? "src" : "href";
            const raw = el.getAttribute(key);
            if (portable && raw.startsWith("/") && !raw.startsWith("//"))
                el.setAttribute(key, new URL(raw.slice(1) || "index.html", root).href);
            else if (raw.startsWith("./") || (media && !raw.startsWith("/")))
                el.setAttribute(key, new URL(raw, base).href);
        }
    }
    pin(document, location.href);
    let displayed = location.href;
    let generation = 0;
    // Page content is replaced on navigation. Generated keys are scoped by
    // page and form ordinal, including the persistent panel's own scope.
    const posting = new Set();
    function formKey(form) {
        if (form.dataset.burinForm) return "component:" + form.dataset.burinForm;
        if (!main.contains(form)) return form;
        const position = Array.prototype.indexOf.call(main.querySelectorAll("form"), form);
        return JSON.stringify([location.pathname, form.action, form.id, position]);
    }
    const notice = document.createElement("p");
    notice.setAttribute("role", "alert");
    // popstate fires after the history index changes. Remember the outgoing
    // view by entry, not URL, so Forward can restore it even on repeated routes.
    // Ids are unique per document, so entries from earlier loads in this tab
    // never collide, and an entry first seen without one is given one.
    let ids = 0;
    const fresh = () => performance.timeOrigin + ":" + ids++;
    function current() {
        let id = history.state?.burinEntry;
        if (id == null) {
            id = fresh();
            try {
                history.replaceState({ ...history.state, burinEntry: id }, "");
            } catch { /* The entry stays unnamed, so nothing is kept for it. */ }
        }
        return id;
    }
    let entry = current();
    // Each snapshot is stamped with a version: the time in milliseconds, raised
    // past every version this document has seen, so it grows across loads too.
    // Of two kept for an entry the higher is newer. History from an older
    // bundle has none, so it loses to any stamped one.
    let clock = 0;
    const version = saved => Number.isFinite(saved?.version) ? saved.version : -Infinity;
    const seen = saved => { clock = Math.max(clock, version(saved)); };
    const stamp = () => clock = Math.max(clock + 1, Math.floor(performance.timeOrigin + performance.now()));
    // A reload drops this document but keeps the tab's history. Carry entries
    // left by popstate, whose own state can no longer change, in this tab's
    // storage for this bundle. Without storage they last as long as the page.
    const store = "burin-history:" + root.href;
    function load() {
        const list = new Map();
        try {
            const pair = value => Array.isArray(value) && value.length === 2 && value.every(Number.isFinite);
            const records = JSON.parse(sessionStorage.getItem(store));
            if (Array.isArray(records)) for (const record of records.slice(-50)) {
                if (!Array.isArray(record)) continue;
                const [id, saved] = record;
                if (typeof id === "string" && pair(saved?.viewport) && Array.isArray(saved.panes) &&
                    (saved.version === undefined || Number.isFinite(saved.version)) &&
                    saved.panes.every(p => Array.isArray(p) && typeof p[0] === "string" && pair(p[1]))) {
                    list.set(id, saved);
                    seen(saved);
                }
            }
        } catch { return null; }
        return list;
    }
    let recent = load() ?? new Map();
    // Storage and the entry's own state can each be stale, after a failed
    // write or a popstate that could not update the state, so the newer wins.
    function kept(id) {
        const record = recent.get(id), state = history.state?.burin;
        seen(record);
        seen(state);
        return record && version(record) >= version(state) ? record : state;
    }
    // This document's changes since it last wrote storage, only a version where
    // it dropped an entry. Other loads in this tab, such as those after this
    // page went into the back-forward cache, write too, so only these go over
    // theirs, and only where theirs are older.
    const dirty = new Map();
    function remember(id, saved, drop = false) {
        // Storage can only hold an entry dropped here if this page has it.
        if (drop && !recent.has(id)) return;
        recent.delete(id);
        dirty.delete(id);
        dirty.set(id, drop ? { version: saved.version } : saved);
        if (!drop) recent.set(id, saved);
        if (recent.size > 50) {
            // Fifty newer changes here would push it out of storage as well.
            const oldest = recent.keys().next().value;
            recent.delete(oldest);
            dirty.delete(oldest);
        }
    }
    function merged() {
        const list = load();
        if (!list) return null;
        for (const [id, saved] of dirty) {
            if (version(list.get(id)) > version(saved)) continue;
            list.delete(id);
            if (saved.viewport) list.set(id, saved);
        }
        while (list.size > 50) list.delete(list.keys().next().value);
        return list;
    }
    function keep() {
        // A failed read gives no basis for overwriting another document's
        // records. On write failure keep both the prior data and our edits.
        const list = merged();
        if (!list) return;
        try {
            if (list.size) sessionStorage.setItem(store, JSON.stringify(Array.from(list)));
            else sessionStorage.removeItem(store);
            recent = list;
            dirty.clear();
        } catch { /* Retry on the next hide. */ }
    }
    const panes = () => main.querySelectorAll("[data-burin-scroll]");
    // Offsets still clamped by images without dimensions, and where each region
    // was left. Until the reader moves one, leaving the view keeps its target.
    let pending = new Map();
    let unfollow = () => {}, unwatch = () => {};
    const position = el => el === window ? [scrollX, scrollY] : [el.scrollLeft, el.scrollTop];
    const near = (a, b) => Math.abs(a[0] - b[0]) < 1 && Math.abs(a[1] - b[1]) < 1;
    function snapshot() {
        const active = document.activeElement;
        const offset = el => {
            const at = position(el), clamped = pending.get(el);
            return clamped && near(at, clamped.at) ? clamped.pos : at;
        };
        return {
            viewport: offset(window),
            panes: Array.from(panes(), el => [el.dataset.burinScroll, offset(el)]),
            control: main.contains(active) ? active.dataset.burinId : undefined,
            pane: main.contains(active) ? active.dataset.burinScroll : undefined,
            version: stamp(),
        };
    }
    const extent = el => el === window
        ? [document.documentElement.scrollWidth, document.documentElement.scrollHeight]
        : [el.scrollWidth, el.scrollHeight];
    function settle(final) {
        for (const [el, clamped] of pending) {
            // Scroll again only once the region has grown since the last try.
            const size = extent(el);
            if (!final && clamped.size && near(size, clamped.size)) continue;
            clamped.size = size;
            el.scrollTo(...clamped.pos);
            clamped.at = position(el);
            // A late image above the restored offset can move the browser's
            // scroll anchor even if the first attempt already reached it.
            if (near(clamped.at, clamped.pos) && (final || near(clamped.pos, [0, 0]))) pending.delete(el);
        }
    }
    // Web fonts swap in after the view first lays out and can reflow it as
    // much as an image. Only layout starts their loads, so check after it.
    const fonts = () => document.fonts?.status === "loading";
    const loaded = () => !fonts() && Array.from(document.images).every(img => img.complete);
    // Retry as the document's images load or fail, including the persistent
    // panel's, which a full load fetches again, and once the fonts loading
    // after layout are ready. The last of these or ten seconds stop it, as
    // does any reader input, so the view holds still under it.
    // Scrolling input also drops the targets. Other input keeps them, so a
    // link activated or Back taken before anything moves still saves them.
    // Leaving the view or a fragment forgets them as well.
    function follow() {
        if (!pending.size) return;
        const images = Array.from(document.images);
        const watch = new AbortController(), wait = new AbortController();
        const options = { capture: true, passive: true };
        let timer, typesetting = fonts();
        const stop = () => {
            clearTimeout(timer);
            wait.abort();
        };
        const update = () => {
            const final = !typesetting && images.every(img => img.complete);
            settle(final);
            if (!pending.size) forget();
            else if (final) stop();
        };
        const image = event => {
            if (event.target instanceof HTMLImageElement) update();
        };
        for (const type of ["keydown", "pointerdown", "pointercancel", "wheel"])
            addEventListener(type, event => scrolling(event) ? forget() : stop(), { ...options, signal: watch.signal });
        if (typesetting || images.some(img => !img.complete)) {
            timer = setTimeout(stop, 10000);
            document.addEventListener("load", image, { ...options, signal: wait.signal });
            document.addEventListener("error", image, { ...options, signal: wait.signal });
        }
        // The promise cannot be removed, so a stopped wait just ignores it.
        if (typesetting) document.fonts.ready.then(() => {
            if (wait.signal.aborted) return;
            typesetting = false;
            update();
        });
        unfollow = stop;
        unwatch = () => {
            stop();
            watch.abort();
        };
    }
    function forget() {
        unwatch();
        pending = new Map();
    }
    // Manual restoration also stops the browser restoring this entry when a
    // full navigation returns to it without bfcache, so keep where it was left.
    // Storage is written only here, once per hide, never as the reader scrolls.
    addEventListener("pagehide", event => {
        unfollow();
        if (history.scrollRestoration !== "manual") return;
        // The current entry's own state is newer than anything kept for it.
        // A document that is no longer active cannot update its entry, though.
        // After a failed visit no entry owns the view shown, and the one it
        // came from is already kept, so only storage is written.
        if (entry != null) {
            const saved = snapshot();
            try {
                history.replaceState({ ...history.state, burin: saved }, "");
                // Reload may already have copied the old history state. Keep
                // the last offsets for the new document in the tab as well.
                remember(entry, saved, event.persisted);
            } catch {
                remember(entry, saved);
            }
        }
        // Merge over what storage holds now, which may be newer than this page.
        keep();
    });
    // Shown again from the back-forward cache, the page picks up what other
    // loads kept and resumes the targets the reader has not dropped.
    addEventListener("pageshow", event => {
        if (!event.persisted) return;
        recent = merged() ?? recent;
        unwatch();
        settle(loaded());
        follow();
    });
    // Startup skips the regions the reader touched first, and then the focus.
    function restore(saved, skip = new Set()) {
        // History entries from an older bundle only stored the page offset.
        if (Array.isArray(saved)) saved = { viewport: saved };
        let target = main;
        forget();
        if (saved) {
            const offsets = new Map(saved.panes);
            for (const el of panes()) {
                const pos = offsets.get(el.dataset.burinScroll);
                if (pos && !skip.has(el)) pending.set(el, { pos });
                if (el.dataset.burinScroll === saved.pane) target = el;
            }
            if (saved.control) {
                for (const el of main.querySelectorAll("[data-burin-id]"))
                    if (el.dataset.burinId === saved.control) target = el;
            }
        }
        if (!skip.size) {
            main.tabIndex = -1;
            target.focus({ preventScroll: true });
        }
        if (!skip.has(window)) pending.set(window, { pos: saved?.viewport || [0, 0] });
        extent(window); // Layout first, so the view's fonts have started loading.
        settle(!saved || loaded());
        if (saved) follow();
    }

    function visit(url, back = false) {
        let shown = false;
        try {
            if (!back && url.href === location.href) return true;
            const outgoing = snapshot();
            // History has already moved on popstate, so keep the entry left
            // before rendering. A failure, even midway, then reloads with it.
            if (back) remember(entry, outgoing);
            else history.replaceState({ ...history.state, burin: outgoing }, "");
            // Only a replaced view drops the targets. One still shown after a
            // failure keeps them for the pagehide of the full navigation.
            if (!render(url)) return false;
            forget();
            shown = true;
            // Once Wasm replaces the view, Burin restores both the page and its panes.
            // Browser restoration after popstate would overwrite a canceled offset.
            history.scrollRestoration = "manual";
            if (back) {
                entry = current();
            } else {
                remember(entry, outgoing, true);
                entry = fresh();
                history.pushState({ burinEntry: entry }, "", url);
            }
            generation++;
            displayed = location.href;
            restore(back ? kept(entry) : null);
            return true;
        } catch {
            // The full navigation that follows must not save the new view
            // over the entry left, whose offsets are already kept.
            if (shown) entry = null;
            return false;
        }
    }

    function local(url) {
        return url.origin === location.origin && /^https?:$/.test(url.protocol) &&
            !url.hash && !url.username && !url.password;
    }

    addEventListener("popstate", () => {
        const url = new URL(location.href);
        if (displayed.split("#")[0] === url.href.split("#")[0]) {
            // Fragment hops, #top included, stay native. Their popstate comes
            // before the browser scrolls, so keep where the entry left was.
            // Manual mode stops traversal restoring, so restore the one reached.
            if (entry != null) remember(entry, snapshot());
            generation++;
            displayed = url.href;
            entry = current();
            const saved = kept(entry);
            if (history.scrollRestoration === "manual" && saved) restore(saved);
            else forget();
            return;
        }
        if (visit(url, true)) return;
        // The view shown, partly replaced or not, is not the destination's,
        // so hiding it must not save over the destination entry's state.
        entry = null;
        location.reload();
    });

    document.addEventListener("click", event => {
        if (event.defaultPrevented || event.button !== 0 || event.metaKey ||
            event.ctrlKey || event.shiftKey || event.altKey) return;
        const link = event.target.closest?.("a[data-burin-nav][href]");
        if (!(link instanceof HTMLAnchorElement) ||
            link.matches("[download],[target],[ping],[data-burin-reload]")) return;
        const url = new URL(link.href);
        if (local(url) && visit(url)) event.preventDefault();
    });

    // Unsupported forms keep the browser's native validation and submission.
    document.addEventListener("submit", async event => {
        const form = event.target;
        const button = event.submitter;
        if (event.defaultPrevented || !(form instanceof HTMLFormElement) ||
            !form.matches("form[data-burin-nav]") || form.matches("[target],[data-burin-reload]") ||
            button?.matches("[formaction],[formtarget],[formmethod],[formenctype],[data-burin-reload],input[type=image]") ||
            form.enctype !== "application/x-www-form-urlencoded" ||
            !["get", "post"].includes(form.method)) return;
        const url = new URL(form.getAttribute("action") || location.href, document.baseURI);
        if (!local(url)) return;
        const key = formKey(form);
        if (posting.has(key)) return event.preventDefault();
        const data = new FormData(form, button ?? undefined);
        if (button?.name && !data.has(button.name)) return;
        const params = new URLSearchParams();
        const crlf = text => text.replace(/\r\n|\r|\n/g, "\r\n");
        for (const [key, value] of data) {
            if (typeof value !== "string") return;
            params.append(crlf(key), crlf(value));
        }
        if (form.method === "get") {
            url.search = params.toString();
            if (visit(url)) event.preventDefault();
            return;
        }
        event.preventDefault();
        notice.remove();
        posting.add(key);
        form.setAttribute("aria-busy", "true");
        const start = generation;
        const controller = new AbortController();
        const timeout = setTimeout(() => controller.abort(), 15000);
        try {
            const response = await fetch(url, { method: "POST", body: params, mode: "same-origin", signal: controller.signal });
            if (!response.redirected || !response.ok) throw Error();
            if (generation !== start) return;
            const next = new URL(response.url);
            if (!local(next) || !visit(next)) location.assign(next);
        } catch {
            // A network error cannot tell us whether the server applied a write.
            notice.textContent = "Could not confirm submission. Check before retrying.";
            if (form.isConnected) form.after(notice);
            else main.after(notice);
        } finally {
            clearTimeout(timeout);
            posting.delete(key);
            form.removeAttribute("aria-busy");
        }
    });
    early.abort();
    const left = kept(entry);
    if (history.scrollRestoration === "manual" && left) {
        // A reader may already be typing in the static document without
        // having scrolled. Keep that control visible and focused.
        const active = document.activeElement;
        if (active && active !== document.body && active !== document.documentElement) {
            touched.add(window);
            const pane = active.closest("[data-burin-scroll]");
            if (pane) touched.add(pane);
        }
        restore(left, touched);
    }
    main.setAttribute("data-burin-ready", "");
})().catch(() => { /* Static links and forms remain usable without Wasm. */ });
