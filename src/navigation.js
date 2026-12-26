// Only handle marked controls once the local Zig views are ready.
(async () => {
    // The document wants only the buttons below.
    if (document.currentScript?.hasAttribute("data-burin-controls")) return;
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
    const session = scope?.hasAttribute("data-burin-session");
    if ((commandIntent || session) && !integrity) return;
    if (integrity != null && (!/^sha256-[A-Za-z0-9+/]{43}=$/.test(integrity) ||
        !("integrity" in Request.prototype))) return;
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
    const { instance } = await WebAssembly.instantiateStreaming(fetch(new URL("_burin/views.wasm", root), integrity ? { integrity } : {}))
        .catch(error => {
            early.abort();
            throw error;
        });
    const app = instance.exports;
    if ((commandIntent && !app.burin_ui_command_get) || (app.burin_ui_command_get && !integrity)) { early.abort(); return; }
    if (!!session !== !!app.burin_ui_session_submit || session &&
        (!app.burin_ui_session_buffer || !app.burin_ui_session_begin || !app.burin_ui_session_edit ||
            !app.burin_ui_session_owner || !app.burin_ui_session_focus || !TextEncoder.prototype.encodeInto)) { early.abort(); return; }
    const decoder = new TextDecoder("utf-8", { fatal: true });
    const encoder = new TextEncoder();
    const bytes = (ptr, len) => new Uint8Array(app.memory.buffer, ptr, len);

    function render(url, beforeMount) {
        if (!url.pathname.startsWith(root.pathname)) return false;
        const path = encoder.encode("/" + url.pathname.slice(root.pathname.length) + url.search);
        // A URL outside the module's input range belongs to the browser.
        // Check before staging any drafts or attempting a local render.
        if (path.length > app.route_cap()) return false;
        const synced = !session || synchronize(0) >= 0;
        bytes(app.route_ptr(), path.length).set(path);
        const size = app.render_view(path.length);
        if (!size && app.view_ok?.() !== 1) {
            // A failed projection of a known page would lose the live model.
            // Older modules only distinguish failure from an empty view.
            const native = app.view_native?.() ?? synced;
            return session && !native ? null : false;
        }
        if (!synced) return null;
        // The Zig app owns this markup and must escape untrusted text.
        const html = decoder.decode(bytes(app.body_ptr(), size));
        const title = decoder.decode(bytes(app.title_ptr(), app.title_len()));
        const template = document.createElement("template");
        template.innerHTML = html;
        pin(template.content, url);
        beforeMount();
        if (session) {
            if (app.burin_ui_session_submit(0, 0) !== 0) return false;
            for (const field of scope.querySelectorAll('input[type="password"][data-burin-id]')) {
                field.value = "";
                field.setCustomValidity("");
            }
        }
        main.replaceChildren(template.content);
        if (session) refreshPosting();
        document.title = title;
        return true;
    }

    // pushState changes how relative URLs resolve, including persistent chrome
    // and newly rendered views before the URL updates. Resolve them explicitly.
    function pin(scope, base) {
        const assets = "img[src], audio[src], video[src], svg image[href], a[data-burin-media]";
        for (const el of scope.querySelectorAll(portable ? "a[href], form[action], " + assets : assets)) {
            const media = el.matches(assets);
            const keys = { form: ["action"], img: ["src"], audio: ["src"], video: ["src", "poster"] }[el.localName] ?? ["href"];
            for (const key of keys) {
                const raw = el.getAttribute(key);
                if (raw === null) continue;
                if (portable && raw.startsWith("/") && !raw.startsWith("//"))
                    el.setAttribute(key, new URL(raw.slice(1).replace(/^(?=\?|$)/, "index.html"), root).href);
                else if (raw.startsWith("./") || (media && !raw.startsWith("/")))
                    el.setAttribute(key, new URL(raw, base).href);
            }
        }
    }
    pin(document, location.href);
    let displayed = location.href;
    let navigation = 0, revision = 0;
    const fields = "input[data-burin-id],textarea[data-burin-id],select[data-burin-id]";
    const owner = (id, previous = 0) => String(app.burin_ui_session_owner(Number(id), previous));
    function synchronize(id, form, partial = false) {
        if (form && (!id || id !== (id >>> 0))) return -1;
        const path = encoder.encode("/" + new URL(displayed).pathname.slice(root.pathname.length));
        if (path.length > app.route_cap()) return -1;
        const ptr = app.burin_ui_session_buffer();
        bytes(ptr, path.length).set(path);
        const capacity = app.burin_ui_session_begin(path.length, innerWidth);
        if (!capacity) return -1;
        // Send native state parent first, including summaries inside closed details.
        for (const node of scope.querySelectorAll("details > summary[data-burin-id]"))
            if (!app.burin_ui_session_edit(Number(node.dataset.burinId), +node.parentElement.open, 1)) return -1;
        for (const node of scope.querySelectorAll(fields)) {
            if (partial && node.form !== form) continue;
            if (!id && node.type === "password") continue;
            const value = node.type === "checkbox" && !node.checked ? "" : node.value;
            const result = encoder.encodeInto(value, bytes(ptr, capacity));
            if (result.read !== value.length) {
                // Restart staging before dispatch. Only Zig can authorize delegation.
                if (!partial && form && node.form !== form && app.burin_ui_session_delegate)
                    return synchronize(id, form, true);
                return -1;
            }
            if (!app.burin_ui_session_edit(Number(node.dataset.burinId), result.written, 0)) return -1;
        }
        const submit = partial ? app.burin_ui_session_delegate : app.burin_ui_session_submit;
        return id && submit(id, Number(document.activeElement?.dataset.burinId) || 0);
    }

    let sheet;
    function updateWorkspace(address) {
        const lengths = new DataView(app.memory.buffer, address, 12);
        let cursor = address + 12;
        function read(index) {
            const length = lengths.getUint32(index * 4, true);
            const text = decoder.decode(bytes(cursor, length));
            cursor += length;
            return text;
        }
        const title = read(0);
        const template = document.createElement("template");
        template.innerHTML = read(1);
        const css = read(2);
        const fragment = template.content;
        pin(fragment, location.href);
        const active = document.activeElement;
        const focus = app.burin_ui_session_focus() >>> 0;
        const pane = active.dataset.burinScroll;
        const selection = active.selectionStart == null ? null :
            [active.selectionStart, active.selectionEnd, active.selectionDirection];
        const viewport = position(window);
        const offsets = new Map(Array.from(scope.querySelectorAll("[data-burin-scroll]"),
            node => [node.dataset.burinScroll, position(node)]));
        forget();
        // A form ordinal can change when rows move. Compare the submission
        // destination and the record owning the control instead.
        function compatible(old, fresh) {
            const id = fresh.dataset.burinId;
            return old && +id > 0 && old.dataset.burinId === id &&
                old.localName === fresh.localName && old.type === fresh.type &&
                old.name === fresh.name && owner(id, 1) === owner(id) &&
                old.form?.method === fresh.form?.method &&
                old.form?.getAttribute("action") === fresh.form?.getAttribute("action") &&
                (!old.matches("button,input[type=checkbox]") || old.value === fresh.value);
        }
        const replacement = focus && fragment.querySelector(`[data-burin-id="${focus}"]`);
        const keepFocus = replacement && compatible(active, replacement);
        let keepSelection = false;
        for (const fresh of fragment.querySelectorAll(fields)) {
            const old = scope.querySelector(`[data-burin-id="${fresh.dataset.burinId}"]`);
            if (!compatible(old, fresh)) continue;
            const value = fresh.type === "password" && fresh.hasAttribute("data-burin-edited")
                ? old.value : fresh.value;
            const changed = old.type === "checkbox" ? old.checked !== fresh.checked : old.value !== value;
            if (old === active) keepSelection = !changed;
            if (changed) old.setCustomValidity("");
            const checked = fresh.checked;
            const selected = fresh.selectedIndex;
            const offset = position(old);
            for (const key of old.getAttributeNames()) if (!fresh.hasAttribute(key)) old.removeAttribute(key);
            for (const attr of fresh.attributes)
                if (old.getAttribute(attr.name) !== attr.value) old.setAttribute(attr.name, attr.value);
            if (old.localName !== "input") old.replaceChildren(...fresh.childNodes);
            // Moving options can change the selected index in both selects.
            if (old.localName === "select") {
                if (selected >= 0) old.selectedIndex = selected;
            } else if (old.value !== value) old.value = value;
            if (old.type === "checkbox") old.checked = checked;
            fresh.replaceWith(old);
            offsets.set(old, offset);
        }
        const next = fragment.querySelector("main[data-burin-view]");
        main.replaceChildren(...next.childNodes);
        next.replaceWith(main);
        scope.replaceChildren(fragment);
        refreshPosting(true);
        document.title = title;
        if (!sheet) {
            sheet = document.createElement("style");
            const link = document.querySelector("head > [data-burin-styles]") ||
                Array.from(document.querySelectorAll('link[rel="stylesheet"]'))
                    .find(el => el.href === new URL("_burin/components.css", root).href);
            if (link) link.replaceWith(sheet);
            else document.head.append(sheet);
        }
        sheet.textContent = portable ? css.replaceAll('src:url("/', 'src:url("' + root.pathname) : css;
        revision++;
        commandPage?.(location, true);
        const target = keepFocus ? scope.querySelector(`[data-burin-id="${focus}"]`) :
            pane ? scope.querySelector(`[data-burin-scroll="${pane}"]`) : active === main ? main : null;
        if (target?.getClientRects().length) {
            target.focus({ preventScroll: true });
            if (keepSelection && selection && target === active) target.setSelectionRange(...selection);
        }
        for (const node of scope.querySelectorAll("[data-burin-scroll]")) {
            const pos = offsets.get(node.dataset.burinScroll);
            if (pos) pending.set(node, { pos });
        }
        for (const [node, pos] of offsets) if (typeof node !== "string") node.scrollTo(...pos);
        pending.set(window, { pos: viewport });
        settle(loaded());
        follow();
    }

    function mountCommands(signal) {
        const { burin_ui_command_get: rawGet, burin_ui_command_event: send,
            burin_ui_command_len: length, burin_ui_command_text: pointer,
            burin_ui_command_page: page } = app;
        if (!send || !length || !pointer || !page ||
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
        // Controls belong to the app. Only enhance buttons in the mounted tree.
        let launchers = [];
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
            const target = [control(get(7, 0)), control(get(9, 0))].find(reachable);
            const anchor = (target || main).getBoundingClientRect();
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
            const previous = mode;
            mode = get(1, 0);
            for (const button of launchers) button.setAttribute("aria-expanded", String(!!mode));
            if (!mode) {
                list.replaceChildren();
                for (const node of [input, list]) node.removeAttribute("aria-activedescendant");
                if (previous) {
                    composing = false;
                    dialog.close();
                    const target = opener !== document.body && reachable(opener) ? opener : control(get(9, 0));
                    opener = null;
                    const next = reachable(target) ? target : Array.from(launchers).find(reachable);
                    if (next) next.focus();
                    else {
                        main.tabIndex = -1;
                        main.focus({ preventScroll: true });
                    }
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
                // Composition keeps this list while a resize can refilter the
                // results, so act only if this position still holds this command.
                const id = get(15, i);
                const current = () => option.parentNode === list && get(15, i) === id;
                option.onclick = () => { if (current()) dispatch(3, i); };
                option.onpointermove = event => {
                    if (event.pointerType === "mouse" && (event.movementX || event.movementY) && i !== selected && current()) dispatch(8, i);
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
            // A summary stays reachable while its own disclosure is closed.
            const scope = node?.localName === "summary" ? node.parentElement : node;
            return node && node.getClientRects().length && !node.closest("[inert]") &&
                !scope?.parentElement?.closest("details:not([open])") &&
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
        }, { capture: true, signal });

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
                } else {
                    const active = document.activeElement;
                    action.click();
                    if (session && !active.isConnected && document.activeElement === document.body) {
                        main.tabIndex = -1;
                        main.focus({ preventScroll: true });
                    }
                }
            }
            return true;
        }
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
        addEventListener("resize", () => {
            app.burin_ui_command_width?.(innerWidth);
            if (mode) {
                syncTargets();
                refresh();
            }
        }, { signal });
        document.addEventListener("scroll", position, { capture: true, signal });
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
        }, { signal });
        signal.onabort = () => {
            launchers = [];
            if (mode) refresh();
            clearTimeout(timer);
            for (const node of [dialog, toast, status, alert]) node.remove();
        };
        return (url, updating) => {
            const path = encoder.encode("/" + url.pathname.slice(root.pathname.length));
            if (path.length > app.route_cap()) return;
            const ptr = app.route_ptr();
            bytes(ptr, path.length).set(path);
            if (!updating) page(ptr, path.length);
            app.burin_ui_command_width?.(innerWidth);
            launchers = scope.querySelectorAll('button[data-burin-palette][data-burin-id]');
            for (const button of launchers) {
                button.dataset.burinCommands = "launcher";
                button.hidden = false;
                button.onclick = () => {
                    if (scope.contains(button) && reachable(button)) dispatch(1, Number(button.dataset.burinId));
                };
            }
            if (session) syncTargets();
            refresh();
        };
    }
    let commands, commandListeners;
    function commandPage(url, updating = false) {
        const enabled = !!app.burin_ui_command_get?.(0, 0);
        if (session) scope.toggleAttribute("data-burin-command-ui", enabled);
        if (!enabled) {
            commandListeners?.abort();
            commandListeners = commands = undefined;
            return;
        }
        if (!commandListeners) {
            commandListeners = new AbortController();
            commands = mountCommands(commandListeners.signal);
        }
        commands?.(url, updating);
    }
    commandPage?.(location);
    const posting = new Map();
    function formKey(form, button) {
        if (session && form.dataset.burinForm && scope.contains(form)) {
            const id = button?.dataset.burinId;
            return id ? JSON.stringify([form.method, form.action, id, owner(id)]) : form;
        }
        if (form.dataset.burinForm) return "component:" + form.dataset.burinForm;
        if (!main.contains(form)) return form;
        const position = Array.prototype.indexOf.call(main.querySelectorAll("form"), form);
        return JSON.stringify([location.pathname, form.action, form.id, position]);
    }
    function formPosting(form) {
        for (const current of posting.values()) if (current === form) return true;
        return false;
    }
    function markPosting(key, form) {
        const previous = posting.get(key);
        if (form === undefined) posting.delete(key);
        else posting.set(key, form);
        if (previous && !formPosting(previous)) previous.removeAttribute("aria-busy");
        form?.setAttribute("aria-busy", "true");
    }
    function refreshPosting(keepOutcomes = false) {
        if (!posting.size && !(keepOutcomes && outcomes.size)) return;
        // Keep the guard even while the record is absent from the workspace.
        for (const key of posting.keys()) markPosting(key, null);
        for (const form of scope.querySelectorAll("form[data-burin-form]")) {
            if (posting.has(form)) markPosting(form, form);
            for (const button of form.querySelectorAll('button[type="submit"][data-burin-id]:not([formaction],[formmethod])')) {
                const key = formKey(form, button);
                if (posting.has(key)) markPosting(key, form);
                // Only a local edit keeps outcomes across a workspace remount.
                const outcome = keepOutcomes && outcomes.get(key);
                if (outcome?.near && !outcome.node.isConnected) form.after(outcome.node);
            }
        }
        if (!keepOutcomes) return;
        for (const [key, outcome] of outcomes) {
            if (!outcome.node.isConnected) main.after(outcome.node);
            // An untagged form cannot be matched again. Release its detached DOM.
            if (typeof key === "object" && !key.isConnected) {
                outcomes.delete(key);
                outcomes.set(Symbol(), outcome);
            }
        }
    }
    function postOutcome(source, start) {
        if (source !== navigation) return "ignore";
        return start === revision ? "visit" : "confirm";
    }
    // Each submission reports on its own node, so a late reply never rewrites
    // another's. A retry replaces its earlier one and navigation clears all.
    const outcomes = new Map();
    function setOutcome(key, node, near) {
        outcomes.get(key)?.node.remove();
        outcomes.delete(key);
        if (node) outcomes.set(key, { node, near });
    }
    function clearOutcomes() {
        for (const { node } of outcomes.values()) node.remove();
        outcomes.clear();
    }
    // Name the action by its authored label, never by drafted values or URLs.
    function actionLabel(button) {
        const text = button?.localName === "input" ? button.value : button?.textContent;
        return (text ?? "").replace(/\s+/g, " ").trim().slice(0, 60);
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
    // Same-document entries count from the one this document loaded in, so
    // the difference between two is the traversal from one to the other.
    // Null marks an entry whose count could not be stored.
    function locate(at = null) {
        const known = history.state?.burinDepth;
        if (Number.isInteger(known)) return known;
        if (at == null) return null;
        try {
            history.replaceState({ ...history.state, burinDepth: at }, "");
        } catch { return null; }
        return at;
    }
    let depth = locate(0);
    // A fragment visited before Wasm loaded may be behind us. Without an
    // index, look for a stack change or the native link that caused the move.
    const entryIndex = () => window.navigation?.currentEntry?.index;
    let lastIndex = entryIndex(), lastLength = history.length, fragmentClick;
    function historyStep(url) {
        const now = entryIndex(), was = lastIndex, changed = history.length !== lastLength;
        const click = fragmentClick;
        fragmentClick = null;
        lastIndex = now;
        lastLength = history.length;
        if (now >= 0 && was >= 0 && now !== was) return now - was;
        const pushed = click && !click.event.defaultPrevented && click.href === url?.href;
        return changed || pushed ? 1 : null;
    }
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
        let raw, records;
        try { raw = sessionStorage.getItem(store); }
        catch { return null; }
        // Only malformed JSON in a successful read can be replaced.
        try { records = JSON.parse(raw); }
        catch (error) { return error instanceof SyntaxError ? list : null; }
        const pair = value => Array.isArray(value) && value.length === 2 && value.every(Number.isFinite);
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
        // Only failed writes hold drops for long. A record one leaves behind
        // loses to the entry's newer state, so past fifty forget the oldest.
        if (drop) {
            const drops = Array.from(dirty.keys()).filter(id => !dirty.get(id).viewport);
            if (drops.length > 50) dirty.delete(drops[0]);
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
            owner: session && main.contains(active) && active.dataset.burinId
                ? owner(active.dataset.burinId) : undefined,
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
                    if (el.dataset.burinId === saved.control &&
                        (!session || saved.owner === owner(saved.control))) target = el;
            }
        }
        if (!skip.size) {
            main.tabIndex = -1;
            // A saved control or pane may now be outside its viewport range.
            if (target !== main && !target.getClientRects().length) target = main;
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

            // Only a replaced view drops the targets. One still shown after a
            // failure keeps them for the pagehide of the full navigation.
            const result = render(url, () => {
                if (!back) history.replaceState({ ...history.state, burin: outgoing }, "");
            });
            if (result === null) {
                notice.textContent = "Could not keep unsaved changes, so this page stayed open.";
                main.after(notice);
                return null;
            }
            if (!result) return false;
            forget();
            notice.remove();
            clearOutcomes();
            shown = true;
            // Once Wasm replaces the view, Burin restores both the page and its panes.
            // Browser restoration after popstate would overwrite a canceled offset.
            history.scrollRestoration = "manual";
            if (back) {
                entry = current();
                depth = locate();
            } else {
                remember(entry, outgoing, true);
                entry = fresh();
                depth = depth == null ? null : depth + 1;
                history.pushState({ burinEntry: entry, burinDepth: depth }, "", url);
                historyStep();
            }
            navigation++;
            displayed = location.href;
            commandPage?.(url);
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

    // The entry a refused traversal is returning to. Arriving there again
    // changes nothing, since its view never left.
    let returning = null;
    addEventListener("popstate", () => {
        const url = new URL(location.href);
        const step = historyStep(url);
        if (returning != null) {
            const left = returning;
            returning = null;
            if (history.state?.burinEntry === left && url.href === displayed) return;
        }
        if (displayed.split("#")[0] === url.href.split("#")[0]) {
            // Fragment hops, #top included, stay native. Their popstate comes
            // before the browser scrolls, so keep where the entry left was.
            // Manual mode stops traversal restoring, so restore the one reached.
            if (entry != null) remember(entry, snapshot());
            const created = history.state?.burinEntry == null;
            const at = created && depth != null && step != null ? depth + step : null;
            navigation++;
            displayed = url.href;
            entry = current();
            depth = locate(at);
            const saved = kept(entry);
            if (history.scrollRestoration === "manual" && saved) restore(saved);
            else forget();
            return;
        }
        const shown = visit(url, true);
        if (shown) return;
        // Go back to the entry still shown, keeping the entries after it.
        const target = locate();
        if (shown === null) {
            if (depth != null && target != null && target !== depth) {
                returning = entry;
                try {
                    history.go(depth - target);
                    return;
                } catch { returning = null; }
            }
            // An unnumbered entry has no reliable traversal distance. Keep
            // the live document even if the browser also refuses URL repair.
            entry = fresh();
            depth = target;
            try {
                history.replaceState({ ...history.state, burinEntry: entry }, "", displayed);
            } catch { /* The draft is still available for correction. */ }
            return;
        }
        // The view shown, partly replaced or not, is not the destination's,
        // so hiding it must not save over the destination entry's state.
        entry = null;
        location.reload();
    });

    document.addEventListener("click", event => {
        if (event.defaultPrevented || event.button !== 0 || event.metaKey ||
            event.ctrlKey || event.shiftKey || event.altKey) return;
        const link = event.target.closest?.("a[href]");
        if (!(link instanceof HTMLAnchorElement) || link.hasAttribute("download")) return;
        const href = link.href;
        if (href.includes("#") && href.split("#")[0] === location.href.split("#")[0]) {
            // A native jump can replace Forward without growing history.
            // Keep the click only for this jump, including a later cancellation.
            if (href !== location.href && (!link.target || link.target.toLowerCase() === "_self")) {
                const click = fragmentClick = { event, href };
                setTimeout(() => { if (fragmentClick === click) fragmentClick = null; }, 0);
            }
            return;
        }
        if (!link.hasAttribute("data-burin-nav") || link.matches("[target],[ping],[data-burin-reload]")) return;
        const url = new URL(href);
        if (local(url) && visit(url) !== false) event.preventDefault();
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
        const key = formKey(form, button);
        if (posting.has(key) || (session && formPosting(form))) return event.preventDefault();
        if (session && scope.contains(form) && button instanceof HTMLButtonElement &&
            button.type === "submit" && button.dataset.burinId && form.dataset.burinForm) {
            let result;
            try {
                result = synchronize(Number(button.dataset.burinId), form);
            } catch {
                result = -1;
            }
            if (result !== 0) {
                event.preventDefault();
                notice.remove();
                if (result === -1) {
                    notice.textContent = "Could not apply this change.";
                    form.after(notice);
                } else updateWorkspace(result >>> 0);
                return;
            }
        }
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
            if (visit(url) !== false) event.preventDefault();
            return;
        }
        event.preventDefault();
        notice.remove();
        setOutcome(key);
        markPosting(key, form);
        const source = navigation;
        const start = revision;
        const label = actionLabel(button);
        const report = document.createElement("p");
        report.setAttribute("role", "alert");
        const controller = new AbortController();
        const timeout = setTimeout(() => controller.abort(), 15000);
        try {
            const response = await fetch(url, { method: "POST", body: params, mode: "same-origin", signal: controller.signal });
            if (!response.redirected || !response.ok) throw Error();
            const outcome = postOutcome(source, start);
            if (outcome === "ignore") return;
            const next = new URL(response.url);
            if (outcome === "visit") {
                const result = local(next) && visit(next);
                if (result === false) location.assign(next);
                if (result !== null) return;
            }
            // The write succeeded. Keep a newer or unsynchronized draft and
            // let the user decide when to open the confirmation.
            report.textContent = label ? `"${label}" received. ` : "Submission received. ";
            if (local(next)) {
                const link = document.createElement("a");
                link.href = next.href;
                link.dataset.burinNav = "";
                link.textContent = "View confirmation";
                report.append(link);
            }
            main.after(report);
            setOutcome(key, report, false);
        } catch {
            // A network error cannot tell us whether the server applied a write.
            const currentForm = posting.get(key);
            const action = label ? `"${label}"` : "submission";
            const subject = currentForm?.isConnected ? action
                : "an earlier submission" + (label ? ` ("${label}")` : "");
            report.textContent = `Could not confirm ${subject}. Check before retrying.`;
            if (currentForm?.isConnected) currentForm.after(report);
            else main.after(report);
            setOutcome(key, report, true);
        } finally {
            clearTimeout(timeout);
            markPosting(key);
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

// Copy and toggle buttons. They need neither Wasm nor the router above, so a
// server-rendered document can link this script just for them. Listeners stay
// on the document and also serve what a fragment, visit or update brings in.
(() => {
    const page = document.documentElement;
    if (page.hasAttribute("data-burin-controls")) return;
    // Without this attribute the stylesheet hides both kinds of button.
    page.setAttribute("data-burin-controls", "");

    function relabel(button, active) {
        const { burinLabel, burinActiveLabel } = button.dataset;
        const label = active ? burinActiveLabel : burinLabel;
        if (label && button.textContent !== label) button.textContent = label;
    }

    // Tells assistive tools about a copy, which moves no focus.
    const status = document.createElement("span");
    status.setAttribute("role", "status");
    status.style.cssText = "position:absolute;width:1px;height:1px;overflow:hidden;clip-path:inset(50%)";
    const timers = new WeakMap();
    async function copy(button) {
        const text = button.dataset.burinCopy;
        try {
            await navigator.clipboard.writeText(text);
        } catch {
            // Plain HTTP has no clipboard API, and a policy can refuse it.
            if (!copySelection(button, text)) return;
        }
        if (!button.dataset.burinActiveLabel) return;
        clearTimeout(timers.get(button));
        relabel(button, true);
        if (!status.isConnected) document.body.append(status);
        status.textContent = button.dataset.burinActiveLabel;
        timers.set(button, setTimeout(() => {
            relabel(button, false);
            status.textContent = "";
        }, 2000));
    }
    function copySelection(button, text) {
        const holder = document.activeElement;
        const field = document.createElement("textarea");
        field.value = text;
        field.readOnly = true;
        field.style.cssText = "position:fixed;top:0;left:0;opacity:0";
        (button.parentNode ?? document.body).append(field);
        field.select();
        let copied = false;
        try {
            copied = document.execCommand("copy");
        } catch { /* Not copied, so the label stays. */ }
        field.remove();
        holder?.focus?.({ preventScroll: true });
        return copied;
    }

    const summaryOf = details => details.querySelector(":scope > summary");
    const targetOf = button => document.querySelector(
        `.burin details > summary[data-burin-id="${button.dataset.burinToggle}"]`)?.parentElement;
    // An open disclosure inside a closed one shows nothing.
    const isOpen = details => !!details?.open && !details.parentElement.closest("details:not([open])");
    function sync() {
        for (const button of document.querySelectorAll("button[data-burin-toggle]")) {
            const active = isOpen(targetOf(button));
            button.setAttribute("aria-expanded", String(active));
            relabel(button, active);
        }
    }
    const openers = new WeakMap();
    function open(details, button) {
        for (let at = details; at; at = at.parentElement.closest("details")) at.open = true;
        if (!details.hasAttribute("data-burin-overlay")) return;
        openers.set(details, button);
        details.querySelector(":scope > [data-burin-box]").focus({ preventScroll: true });
    }
    function close(details) {
        const summary = summaryOf(details), opener = openers.get(details);
        const inside = details.contains(document.activeElement);
        openers.delete(details);
        details.open = false;
        // Return the keyboard to where it came from, never into the closed box.
        if (inside) (opener?.isConnected && !details.contains(opener) ? opener : summary).focus({ preventScroll: true });
    }

    document.addEventListener("click", event => {
        const button = event.target.closest?.("button[data-burin-copy], button[data-burin-toggle]");
        if (!button || event.defaultPrevented) return;
        if (button.hasAttribute("data-burin-copy")) return void copy(button);
        const details = targetOf(button);
        if (!details) return;
        if (isOpen(details)) close(details);
        else open(details, button);
        sync();
    });
    document.addEventListener("keydown", event => {
        // A dialog above the page handles its own Escape.
        if (event.key !== "Escape" || event.defaultPrevented || event.isComposing || event.target.closest?.("dialog[open]")) return;
        // An open overlay can be hidden at this width. It keeps its state, and the key goes to the one on show.
        const details = Array.from(document.querySelectorAll("details[data-burin-overlay][open]"))
            .filter(node => isOpen(node) && node.querySelector(":scope > [data-burin-box]")?.getClientRects().length).at(-1);
        if (!details) return;
        event.preventDefault();
        close(details);
        sync();
    });
    // A summary, the server or a local update can switch a disclosure as well.
    document.addEventListener("toggle", event => {
        // Its next opener may be another one.
        if (!event.target.open) openers.delete(event.target);
        sync();
    }, { capture: true });
    new MutationObserver(sync).observe(page, { childList: true, subtree: true });
    sync();
})();
