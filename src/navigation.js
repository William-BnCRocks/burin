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
    // Bind persistent controls and the initial view to the exact command module.
    // Fetch integrity works on HTTP too. Invalid metadata can be ignored by Fetch.
    const scope = main.closest(".burin");
    const commandIntent = scope?.hasAttribute("data-burin-command-ui");
    const integrity = scope?.getAttribute("data-burin-wasm");
    if (commandIntent && !integrity) return;
    if (integrity != null && (!/^sha256-[A-Za-z0-9+/]{43}=$/.test(integrity) ||
        !("integrity" in Request.prototype))) return;
    const response = fetch(new URL("_burin/views.wasm", root), integrity ? { integrity } : {});
    const { instance } = await WebAssembly.instantiateStreaming(response);
    const app = instance.exports;
    if ((commandIntent && !app.burin_ui_command_get) || (app.burin_ui_command_get && !integrity)) return;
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
        main.innerHTML = html;
        document.title = title;
        if (portable) pin(main);
        return true;
    }

    // pushState changes how relative links resolve, including the header and
    // any form in the persistent panel. Pin these before the first transition.
    function pin(scope) {
        for (const el of scope.querySelectorAll("a[href], form[action]")) {
            const key = el.tagName === "A" ? "href" : "action";
            const raw = el.getAttribute(key);
            if (raw.startsWith("/") && !raw.startsWith("//"))
                el.setAttribute(key, new URL(raw.slice(1) || "index.html", root).href);
            else if (raw.startsWith("./"))
                el.setAttribute(key, new URL(raw, location.href).href);
        }
    }
    if (portable) pin(document);
    let displayed = location.href;
    let generation = 0;
    function mountCommands() {
        const { burin_ui_command_get: rawGet, burin_ui_command_event: send,
            burin_ui_command_len: length, burin_ui_command_text: pointer,
            burin_ui_command_page: page } = app;
        if (!rawGet?.(0, 0) || !send || !length || !pointer || !page ||
            !window.HTMLDialogElement?.prototype.showModal) return;
        // Wasm i32 results carry u32 identifiers as signed JavaScript numbers.
        const get = (kind, index) => rawGet(kind, index) >>> 0;
        function text(kind, index = 0) {
            const size = length(kind, index);
            return decoder.decode(bytes(pointer(kind, index), size));
        }
        function element(tag, part, parent, role) {
            const node = document.createElement(tag);
            node.dataset.burinCommands = part;
            if (role) node.setAttribute("role", role);
            if (tag === "button") node.type = "button";
            parent.append(node);
            return node;
        }
        let nextAriaId = 0;
        function identify(node, part) {
            if (!node.id || document.querySelectorAll(`[id="${node.id}"]`).length !== 1) {
                let id;
                do { id = "burin-command-" + part + "-" + nextAriaId++; }
                while (document.getElementById(id));
                node.id = id;
            }
            return node.id;
        }
        const control = id => id && document.querySelector(`[data-burin-id="${id}"]`);
        const header = scope.querySelector(":scope > header");
        const launcher = element("button", "launcher", header || scope);
        if (!header) scope.prepend(launcher);
        launcher.setAttribute("aria-haspopup", "dialog");
        const dialog = element("dialog", "overlay", document.body);
        const title = element("h2", "title", dialog);
        identify(title, "title");
        dialog.setAttribute("aria-labelledby", title.id);
        const close = element("button", "close", dialog);
        close.textContent = "×";
        close.setAttribute("aria-label", "Close");
        const body = element("p", "description", dialog);
        const input = element("input", "query", dialog, "combobox");
        input.setAttribute("aria-labelledby", title.id);
        input.setAttribute("aria-autocomplete", "list");
        input.setAttribute("aria-expanded", "true");
        input.autocomplete = "off";
        const list = element("div", "results", dialog, "listbox");
        identify(list, "results");
        list.setAttribute("aria-labelledby", title.id);
        // Keep keyboard focus on the combobox when clicking disabled options.
        list.onmousedown = event => {
            if (mode === 1 && event.target !== list) event.preventDefault();
        };
        input.setAttribute("aria-controls", list.id);
        const toast = element("div", "toast", document.body);
        const message = element("span", "message", toast);
        const status = element("span", "announcement", document.body, "status");
        const alert = element("span", "urgent", document.body, "alert");
        for (const region of [status, alert]) {
            region.style.cssText = "position:absolute;width:1px;height:1px;overflow:hidden;clip-path:inset(50%)";
        }
        let dismiss = element("button", "dismiss", toast);
        dismiss.textContent = "×";
        dismiss.setAttribute("aria-label", "Dismiss notification");

        let mode = 0, opener, composing = false;
        let sequence, timer, started, announced = 0;
        function refreshToast() {
            const push = get(11, 0);
            if (push !== announced) {
                announced = push;
                status.textContent = alert.textContent = "";
                if (push) (get(12, 0) ? alert : status).textContent = text(7);
            }
            const next = get(5, 0);
            if (sequence === next) return;
            clearTimeout(timer);
            // A press belongs to the notice it started on, even across expiry.
            const previous = dismiss;
            const current = previous.cloneNode(true);
            current.onclick = () => { if (dismiss === current) dispatch(7); };
            dismiss = current;
            previous.replaceWith(dismiss);
            sequence = next;
            message.textContent = next ? text(4) : "";
            dismiss.hidden = !next;
            if (!next) return;
            started = performance.now();
            function schedule() {
                timer = setTimeout(() => {
                    if (sequence !== next) return;
                    advanceNotices();
                    refreshToast();
                    if (sequence === next) schedule();
                }, Math.min(0x7fffffff, Math.max(1, get(8, 0))));
            }
            schedule();
        }

        function position() {
            if (mode !== 2) return;
            const anchor = (control(get(7, 0)) || launcher).getBoundingClientRect();
            const { width, height } = dialog.getBoundingClientRect();
            const below = anchor.bottom + 8;
            const top = below + height <= innerHeight - 8 ? below : anchor.top - height - 8;
            dialog.style.left = Math.max(8, Math.min(anchor.left, innerWidth - width - 8)) + "px";
            dialog.style.top = Math.max(8, Math.min(top, innerHeight - height - 8)) + "px";
        }

        function refresh() {
            // New page fragments may reuse an ID held by persistent controls.
            const titleId = identify(title, "title");
            const listId = identify(list, "results");
            for (const node of [dialog, input, list]) node.setAttribute("aria-labelledby", titleId);
            input.setAttribute("aria-controls", listId);
            const label = text(0);
            if (launcher.textContent !== label) launcher.textContent = label;
            const previous = mode;
            mode = get(1, 0);
            launcher.setAttribute("aria-expanded", String(!!mode));
            if (!mode) {
                list.replaceChildren();
                for (const node of [input, list]) node.removeAttribute("aria-activedescendant");
                if (previous) {
                    composing = false;
                    dialog.close();
                    const target = opener?.isConnected ? opener : control(get(9, 0));
                    (target?.isConnected && target !== document.body ? target : launcher).focus();
                }
                // Live regions outside the modal are available again after close.
                refreshToast();
                return;
            }
            refreshToast();
            if (!previous) opener = document.activeElement;
            // A toast tick must leave an in-progress composition untouched.
            if (composing && previous === mode) return;
            const search = mode === 1;
            dialog.dataset.burinCommands = search ? "search" : "popover";
            title.textContent = text(1);
            body.textContent = search ? "" : text(5);
            body.hidden = !body.textContent;
            input.hidden = !search;
            list.tabIndex = search ? -1 : 0;
            if (search && !composing) {
                const query = text(6);
                if (input.value !== query) input.value = query;
            }
            const selected = get(3, 0);
            const count = get(2, 0);
            const owner = search ? input : list;
            input.removeAttribute("aria-activedescendant");
            list.removeAttribute("aria-activedescendant");
            list.replaceChildren();
            for (let i = 0; i < count; i++) {
                const option = element("div", "item", list, "option");
                identify(option, "item");
                option.setAttribute("aria-selected", String(i === selected && !!get(4, i)));
                option.textContent = text(2, i);
                if (!get(4, i)) {
                    option.setAttribute("aria-disabled", "true");
                    continue;
                }
                const shortcut = text(3, i);
                if (shortcut) element("kbd", "shortcut", option).textContent = shortcut;
                option.onclick = () => dispatch(3, i);
                option.onpointermove = event => {
                    if (event.pointerType === "mouse" && (event.movementX || event.movementY) && i !== selected) dispatch(8, i);
                };
                if (i === selected) owner.setAttribute("aria-activedescendant", option.id);
            }
            if (search) {
                dialog.style.removeProperty("left");
                dialog.style.removeProperty("top");
            }
            if (!dialog.open) dialog.showModal();
            position();
            if (previous !== mode) owner.focus();
            list.children[selected]?.scrollIntoView({ block: "nearest" });
        }

        function advanceNotices() {
            const elapsed = Math.floor(performance.now() - started);
            if (elapsed > 0) {
                send(6, Math.min(elapsed, 0xffffffff), 0, 0);
                started += elapsed;
            }
        }

        function reachable(node) {
            return node && node.getClientRects().length && !node.closest("[inert], details:not([open])") &&
                !node.matches(":disabled") && getComputedStyle(node).visibility === "visible";
        }
        function syncTargets() {
            const count = get(13, 0);
            for (let i = 0; i < count; i++) {
                const id = get(14, i);
                if (id) send(reachable(control(id)) ? 11 : 10, id, 0, 0);
            }
        }
        document.addEventListener("toggle", event => {
            if (mode && event.target instanceof HTMLDetailsElement) {
                syncTargets();
                refresh();
            }
        }, true);

        function dispatch(kind, arg = 0, ptr = 0, size = 0) {
            if (sequence && (kind === 3 || kind === 5 || kind === 7)) {
                advanceNotices();
                if (kind === 7 && get(5, 0) !== sequence) {
                    refreshToast();
                    return true;
                }
                refreshToast();
            }
            if (kind === 1 || kind === 3 || kind === 5) syncTargets();
            if (!mode && kind === 5) send(9, Number(document.activeElement?.dataset.burinId) || 0, 0, 0);
            const result = send(kind, arg, ptr, size);
            if (!result) return false;
            const action = result === 2 && control(get(10, 0));
            refresh();
            if (reachable(action)) {
                if (action instanceof HTMLSelectElement && action.options.length) {
                    action.selectedIndex = (action.selectedIndex + 1) % action.options.length;
                    action.dispatchEvent(new Event("change", { bubbles: true }));
                } else action.click();
            }
            return true;
        }
        launcher.onclick = () => dispatch(1);
        close.onclick = () => dispatch(4);
        dialog.oncancel = event => {
            event.preventDefault();
            if (!composing) dispatch(4);
        };
        dialog.onpointerdown = event => {
            if (event.target !== dialog) return;
            const box = dialog.getBoundingClientRect();
            if (event.clientX < box.left || event.clientX > box.right ||
                event.clientY < box.top || event.clientY > box.bottom) {
                event.preventDefault();
                dispatch(4);
            }
        };
        addEventListener("resize", position);
        document.addEventListener("scroll", position, true);
        function query() {
            const value = encoder.encode(input.value);
            if (value.length > app.route_cap()) {
                input.value = text(6);
                return;
            }
            const ptr = app.route_ptr();
            bytes(ptr, value.length).set(value);
            if (!dispatch(2, 0, ptr, value.length)) input.value = text(6);
        }
        input.oncompositionstart = () => { composing = true; };
        input.oncompositionend = () => {
            composing = false;
            if (mode === 1) query();
        };
        input.oninput = event => {
            if (!composing && !event.isComposing && input.value !== text(6)) query();
        };
        document.addEventListener("keydown", event => {
            if (event.defaultPrevented || event.repeat || event.isComposing || composing ||
                event.keyCode === 229 || event.getModifierState("AltGraph")) return;
            const { key, target, shiftKey, ctrlKey, altKey, metaKey } = event;
            const modified = ctrlKey || altKey || metaKey;
            let code = { Enter: 13, Escape: 27, ArrowUp: 38, ArrowDown: 40 }[key];
            if (!code) {
                if (!modified) return;
                const digit = shiftKey && /^Digit[0-9]$/.test(event.code);
                const binding = digit ? event.code.slice(-1) : key;
                if (!/^[a-z0-9]$/i.test(binding)) return;
                code = binding.toLowerCase().charCodeAt(0);
            } else if (!mode || (target === close && key !== "Escape")) return;
            const editable = target.isContentEditable || target.matches?.("input:not([type=checkbox]), textarea, select");
            if (dispatch(5, code | shiftKey << 8 | ctrlKey << 9 | altKey << 10 |
                metaKey << 11 | editable << 12)) event.preventDefault();
        });
        return url => {
            const path = encoder.encode("/" + url.pathname.slice(root.pathname.length));
            if (path.length > app.route_cap()) return;
            const ptr = app.route_ptr();
            bytes(ptr, path.length).set(path);
            page(ptr, path.length);
            refresh();
        };
    }
    const commandPage = mountCommands();
    commandPage?.(location);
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
    function snapshot() {
        const active = document.activeElement;
        return {
            viewport: [scrollX, scrollY],
            panes: Array.from(panes(), el => [el.dataset.burinScroll, [el.scrollLeft, el.scrollTop]]),
            control: main.contains(active) ? active.dataset.burinId : undefined,
            pane: main.contains(active) ? active.dataset.burinScroll : undefined,
        };
    }
    function restore(saved) {
        // History entries from an older bundle only stored the page offset.
        if (Array.isArray(saved)) saved = { viewport: saved };
        let target = main;
        if (saved) {
            const offsets = new Map(saved.panes);
            for (const el of panes()) {
                const pos = offsets.get(el.dataset.burinScroll);
                if (pos) el.scrollTo(...pos);
                if (el.dataset.burinScroll === saved.pane) target = el;
            }
            if (saved.control) {
                for (const el of main.querySelectorAll("[data-burin-id]"))
                    if (el.dataset.burinId === saved.control) target = el;
            }
        }
        main.tabIndex = -1;
        target.focus({ preventScroll: true });
        scrollTo(...(saved?.viewport || [0, 0]));
    }

    function visit(url, back = false) {
        try {
            if (!back && url.href === location.href) return true;
            const outgoing = snapshot();
            if (!back) history.replaceState({ ...history.state, burin: outgoing }, "");
            if (!render(url)) return false;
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
            commandPage?.(url);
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
    main.setAttribute("data-burin-ready", "");
})().catch(() => { /* Static links and forms remain usable without Wasm. */ });
