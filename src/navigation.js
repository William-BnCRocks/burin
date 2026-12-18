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
    const { instance } = await WebAssembly.instantiateStreaming(fetch(new URL("_burin/views.wasm", root)));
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
    let entry = history.state?.burinEntry ?? 0;
    const recent = new Map();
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
        };
    }
    function settle() {
        for (const [el, clamped] of pending) {
            el.scrollTo(...clamped.pos);
            clamped.at = position(el);
            if (near(clamped.at, clamped.pos)) pending.delete(el);
        }
    }
    // Scrolling input states where the reader wants to be even when nothing
    // can move, such as a wheel at a clamped edge or a pan the browser took.
    const scrolling = event => event.type === "wheel" || event.type === "pointercancel" ||
        event.type === "keydown" && !event.altKey && !event.ctrlKey && !event.metaKey &&
        /^(Arrow(Up|Down|Left|Right)|Page(Up|Down)|Home|End| )$/.test(event.key) &&
        !event.target.closest?.("input, textarea, select, button, [contenteditable]");
    // Retry as this view's images load or fail. The last image or ten seconds
    // stop it, as does any reader input, so the view holds still under it.
    // Scrolling input also drops the targets. Other input keeps them, so a
    // link activated or Back taken before anything moves still saves them.
    // Leaving the view or a fragment forgets them as well.
    function follow() {
        if (!pending.size) return;
        const images = Array.from(main.querySelectorAll("img"));
        const watch = new AbortController(), wait = new AbortController();
        const options = { capture: true, passive: true };
        let timer;
        const stop = () => {
            clearTimeout(timer);
            wait.abort();
        };
        const loaded = event => {
            if (!(event.target instanceof HTMLImageElement)) return;
            settle();
            if (!pending.size) forget();
            else if (images.every(img => img.complete)) stop();
        };
        for (const type of ["keydown", "pointerdown", "pointercancel", "wheel"])
            addEventListener(type, event => scrolling(event) ? forget() : stop(), { ...options, signal: watch.signal });
        if (images.some(img => !img.complete)) {
            timer = setTimeout(stop, 10000);
            main.addEventListener("load", loaded, { ...options, signal: wait.signal });
            main.addEventListener("error", loaded, { ...options, signal: wait.signal });
        }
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
    addEventListener("pagehide", () => {
        unfollow();
        if (history.scrollRestoration !== "manual") return;
        try {
            history.replaceState({ ...history.state, burin: snapshot() }, "");
        } catch { /* A document that is no longer active cannot update its entry. */ }
    });
    function restore(saved) {
        // History entries from an older bundle only stored the page offset.
        if (Array.isArray(saved)) saved = { viewport: saved };
        let target = main;
        pending = new Map();
        if (saved) {
            const offsets = new Map(saved.panes);
            for (const el of panes()) {
                const pos = offsets.get(el.dataset.burinScroll);
                if (pos) pending.set(el, { pos });
                if (el.dataset.burinScroll === saved.pane) target = el;
            }
            if (saved.control) {
                for (const el of main.querySelectorAll("[data-burin-id]"))
                    if (el.dataset.burinId === saved.control) target = el;
            }
        }
        main.tabIndex = -1;
        target.focus({ preventScroll: true });
        pending.set(window, { pos: saved?.viewport || [0, 0] });
        settle();
        if (saved) follow();
    }

    function visit(url, back = false) {
        try {
            if (!back && url.href === location.href) return true;
            const outgoing = snapshot();
            forget();
            if (!back) history.replaceState({ ...history.state, burin: outgoing }, "");
            if (!render(url)) return false;
            // Once Wasm replaces the view, Burin restores both the page and its panes.
            // Browser restoration after popstate would overwrite a canceled offset.
            history.scrollRestoration = "manual";
            if (back) {
                recent.delete(entry);
                recent.set(entry, outgoing);
                if (recent.size > 50) recent.delete(recent.keys().next().value);
                entry = history.state?.burinEntry ?? 0;
            } else {
                recent.delete(entry);
                entry = performance.timeOrigin + ":" + generation;
                history.pushState({ burinEntry: entry }, "", url);
            }
            generation++;
            displayed = location.href;
            restore(back ? recent.get(entry) || history.state?.burin : null);
            return true;
        } catch {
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
            forget();
            generation++;
            displayed = url.href;
            return;
        }
        if (!visit(url, true)) location.reload();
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
    if (history.scrollRestoration === "manual" && history.state?.burin) restore(history.state.burin);
    main.setAttribute("data-burin-ready", "");
})().catch(() => { /* Static links and forms remain usable without Wasm. */ });
