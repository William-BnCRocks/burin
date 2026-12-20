// Etch browser adapter. Each write targets exactly the surface named by Wasm.
(async () => {
    const $ = selector => document.querySelector(selector);
    const status = $("footer"), stage = $("main"), path = $("#path");
    const appRoot = new URL(location.origin);
    const home = path.defaultValue || "/";
    const motion = matchMedia("(prefers-reduced-motion: reduce)");
    const encoder = new TextEncoder(), decoder = new TextDecoder();
    // A visit that outlives this bound is abandoned and Etch keeps the current page.
    const patience = 5000;
    let views = [], verification = 0, pending = "", uncertain = "";
    const { instance } = await WebAssembly.instantiateStreaming(fetch("/_burin/tester.wasm"),
        {host: {mount: project(mount), field: project(field), highlight: project(highlight),
            present: project(present), summary, request}});
    const etch = instance.exports;
    // An empty Zig slice can carry any address, even one outside memory.
    const text = (ptr, len) => len ? decoder.decode(new Uint8Array(etch.memory.buffer, ptr, len)) : "";
    function send(first, second = "") {
        const a = encoder.encode(first), b = encoder.encode(second);
        if (a.length + b.length > etch.capacity()) throw Error("Etch input exceeds the transfer buffer.");
        const dest = new Uint8Array(etch.memory.buffer, etch.buffer(), a.length + b.length);
        dest.set(a);
        dest.set(b, a.length);
        return [a.length, b.length];
    }
    // Etch keeps a failed view's cursor and remounts it on a later delivery.
    function project(write) {
        return (...args) => {
            try { write(...args); return true; } catch { return false; }
        };
    }
    // A form exposes each named control as a property that hides its own.
    const authored = (node, name) => Element.prototype.getAttribute.call(node, name);
    // A submission whose outcome is unknown stays reported, ahead of any
    // later status, until the next navigation or submission starts.
    const show = message => { status.textContent = (uncertain && uncertain + "  —  ") + message; };
    function requirePeer(ok) {
        if (!ok) throw Error("Etch rejected a viewport operation.");
    }
    function layout() {
        const total = views.reduce((sum, v) => sum + v.width, 0);
        const tallest = Math.max(...views.map(v => v.height));
        const scale = $("#fit").checked ? Math.max(.1, Math.min(1,
            (stage.clientWidth - 16 * (views.length + 1)) / total,
            (stage.clientHeight - 54) / tallest)) : 1;
        stage.style.setProperty("--scale", scale);
        for (const v of views) {
            v.section.style.setProperty("--w", v.width * scale + "px");
            v.section.style.setProperty("--h", v.height * scale + "px");
            v.heading.textContent = v.width + " × " + v.height + "   ·   " + Math.round(scale * 100) + "%";
        }
    }
    // The state each disclosure last showed from its mount or Etch. A toggle
    // event reporting it echoes that write, even once its view has failed.
    const disclosed = new WeakMap();
    const slides = "[data-burin-clock] [data-burin-layer]";
    // What a slide shows: its image sources and text, read without layout.
    const shows = node => [node, ...node.querySelectorAll("[src],[href]")]
        .map(n => n.getAttribute("src") ?? n.getAttribute("href") ?? "").join(" ") + " " + node.textContent;
    // Check the rendered result, not just the producer's frame number.
    function verify(expected) {
        let checked = false;
        for (const view of views) {
            const doc = view.frame.contentDocument, groups = [...doc.querySelectorAll(slides)];
            for (let slot = 0; slot < Math.max(groups.length, view.slides.length); slot++) {
                // Each slot must hold the group this pane mounted there, under
                // the same parent and at the same position among its siblings,
                // so a group that is swapped, moved, replaced or removed is
                // found even where it is hidden.
                const group = groups[slot], mounted = view.slides[slot];
                const placed = group === mounted?.group && mounted.parent.children[mounted.at] === group;
                if (placed && !group.getClientRects().length) continue;
                const type = (group ?? mounted.group).dataset.burinLayer;
                const active = placed ? [...group.children].filter(child => {
                    const painted = doc.defaultView.getComputedStyle(child, type === "dots" ? "::before" : null);
                    return child.getClientRects().length && painted.visibility === "visible" && Number(painted.opacity) > .99;
                }) : [];
                // The painted slide must be the one this pane mounted at that
                // child slot and still show it, so a damaged pane is found
                // whatever its peers show.
                const node = active[0];
                if (active.length !== 1 || node !== group.children[expected] ||
                    node !== mounted.children[expected] || shows(node) !== mounted.shows[expected]) {
                    show("Mismatch at " + view.width + "px · " + type + " · expected slide " + (expected + 1));
                    return;
                }
                checked = true;
            }
        }
        if (checked) status.textContent += "  ·  Verified";
    }
    async function verifyPaint(index, generation) {
        // A stylesheet can finish long after another pane has painted.
        const loaded = await Promise.all(views.map(view => view.stylesReady));
        if (generation !== verification) return;
        if (loaded.includes(false)) {
            show("Stylesheet failed at " + views[loaded.indexOf(false)].width + "px");
            return;
        }
        await new Promise(requestAnimationFrame);
        if (generation !== verification) return;
        // A pane that lost its clock has nothing to wait for. Its slots are
        // reported as missing.
        const fades = views.flatMap(view => (view.frame.contentDocument
            .querySelector("[data-burin-clock]")?.getAnimations({subtree: true}) ?? [])
            .filter(animation => animation.transitionProperty === "opacity"));
        await Promise.allSettled(fades.map(fade => fade.finished));
        if (generation === verification) verify(index);
    }
    function summary(revision, index, count, ptr, len, failed) {
        verification++;
        if (document.activeElement !== path) path.value = text(ptr, len);
        show("Etch  ·  " + views.length + " linked views  ·  Document " + revision +
            (count ? "  ·  Slide " + (index + 1) + " of " + count : "") + (pending ? "  ·  Loading " + pending + "…" : ""));
        // The producer committed, but these views show an older state until a later delivery succeeds.
        if (failed) status.textContent += "  ·  Projection failed at " + views.filter(v => failed >> (v.id - 1) & 1)
            .map(v => v.width + "px").join(", ") + "; retrying on the next update";
        else if (count) verifyPaint(index, verification);
    }
    function present(id, index) {
        const clock = views[id-1].frame.contentDocument.querySelector("[data-burin-clock]");
        clock.style.setProperty("animation", "none", "important");
        clock.style.setProperty("--burin-step", index, "important");
        // A clock can drive images and captions without any radio controls.
        const count = Number(clock.dataset.burinClock.split(",")[0]);
        for (let i = 0; i < count; ++i) {
            clock.style.setProperty("--burin-visibility-" + i, i === index ? "visible" : "hidden", "important");
            clock.style.setProperty("--burin-pointer-" + i, i === index ? "auto" : "none", "important");
        }
        for (const dot of clock.querySelectorAll("input[data-burin-slide]")) {
            dot.checked = Number(dot.value) === index * 2;
            if ((Number(dot.value) >> 1) === index) dot.setAttribute("aria-current", "true");
            else dot.removeAttribute("aria-current");
        }
    }
    function highlight(id, control) {
        const root = views[id-1].root;
        root.querySelector("[data-etch-focus]")?.removeAttribute("data-etch-focus");
        if (control) root.querySelector('[data-burin-id="' + (control >>> 0) + '"]')?.setAttribute("data-etch-focus", "");
    }
    function field(id, key, klen, ptr, len, checked) {
        const doc = views[id-1].frame.contentDocument, name = text(key,klen), value = text(ptr,len);
        // A radio group checks the member its value names and clears the others.
        const group = [...doc.querySelectorAll('[data-etch-group="' + CSS.escape(name) + '"]')];
        if (group.length) {
            const choice = group.find(radio => radio.dataset.etchKey === value);
            if (value && !choice) throw Error("Etch control is missing.");
            for (const radio of group) radio.checked = radio === choice;
            return;
        }
        const control = doc.querySelector('[data-etch-key="' + CSS.escape(name) + '"]');
        if (!control) throw Error("Etch control is missing.");
        if (control.localName === "details") disclosed.set(control, control.open = !!checked);
        else if (control.type === "radio" || control.type === "checkbox") control.checked = !!checked;
        else if (control.value !== value) control.value = value;
    }
    function mount(id, revision, token, route, size, ptr, len, owned) {
        const frame = views[id-1].frame, doc = frame.contentDocument, focused = doc.hasFocus();
        const parsed = new DOMParser().parseFromString(text(ptr, len), "text/html");
        // The iframe inherits the tester's base. Resolve media before insertion,
        // including on replay, using the final route retained by Etch.
        const page = local(text(route, size));
        for (const image of parsed.querySelectorAll("img[src],image[href]")) {
            const name = image.localName === "img" ? "src" : "href";
            const ref = image.getAttribute(name);
            if (!ref || ref.startsWith("#")) continue;
            try {
                const url = local(ref, page);
                if (!ref.startsWith("/")) image.setAttribute(name, url.pathname + url.search + url.hash);
            } catch {
                image.removeAttribute(name);
            }
        }
        const root = doc.importNode(parsed.documentElement, true);
        // Install the listeners before attaching even a cached stylesheet.
        const sheets = [...root.querySelectorAll('link[rel~="stylesheet"]')];
        views[id-1].stylesReady = Promise.all(sheets.map(sheet => new Promise(resolve => {
            sheet.addEventListener("load", () => resolve(true), {once: true});
            sheet.addEventListener("error", () => resolve(false), {once: true});
        }))).then(results => results.every(Boolean));
        // A retired document can blur synchronously while its replacement mounts.
        views[id-1].root = root;
        doc.replaceChild(root, doc.documentElement);
        const forms = [...root.querySelectorAll("form")];
        root.querySelectorAll("form input,form select,form textarea").forEach((node, i) => {
            node.dataset.etchKey = node.dataset.burinId || "slot-" + i;
            // A browser checks one radio per form owner and name. Etch retains
            // that group as one field whose value is the checked member's key.
            if (node.type === "radio" && node.name) node.dataset.etchGroup = "radio-" + forms.indexOf(node.form) + "-" + node.name;
        });
        root.querySelectorAll("details").forEach((node, i) => {
            node.dataset.etchKey = "details-" + i;
            disclosed.set(node, node.open);
        });
        views[id-1].slides = [...root.querySelectorAll(slides)].map(group => {
            const children = [...group.children], parent = group.parentNode;
            return {group, parent, at: [...parent.children].indexOf(group), children, shows: children.map(shows)};
        });
        const current = node => views[id-1]?.root === root && root.contains(node);
        const focus = event => {
            const node = event.target;
            if (!current(node) || !node.dataset.etchKey || !node.dataset.burinId) return;
            requirePeer(etch.focus(id, revision, token, Number(node.dataset.burinId), event.type === "focusin"));
        };
        root.addEventListener("focusin", focus);
        root.addEventListener("focusout", focus);
        const edit = node => {
            const group = node.dataset.etchGroup, key = group ?? node.dataset.etchKey;
            // A queued event can outlive its document or its pane.
            if (!key || !current(node)) return;
            const details = node.localName === "details";
            // Whichever radio reports it, a group sends its current choice or none.
            const choice = group && [...root.querySelectorAll('[data-etch-group="' + CSS.escape(group) + '"]')].find(radio => radio.checked);
            const value = group ? choice?.dataset.etchKey ?? "" : details ? "" : node.value;
            try {
                if (!etch.input(id, revision, token, ...send(key, value), group ? !!choice : details ? node.open : node.checked))
                    throw Error(pending ? "Edit refused while loading. Try again when loading finishes." : "Etch refused this edit.");
            } catch (err) {
                // Etch remounts only this view from its accepted edits.
                const restored = etch.restore(id);
                status.textContent += "  ·  " + err.message + (restored ? " The accepted value is restored." : "");
            }
        };
        root.oninput = root.onchange = event => {
            if (event.target.type === "file" || event.target.type === "hidden" || event.isComposing) return;
            edit(event.target);
        };
        // Some IMEs commit with compositionend and no later noncomposing input.
        root.addEventListener("compositionend", event => edit(event.target));
        // One event reports every change since it was queued, so it is the
        // user's only when the state differs from the last one shown.
        root.addEventListener("toggle", event => {
            if (disclosed.get(event.target) !== event.target.open) edit(event.target);
        }, true);
        root.onclick = event => {
            const link = event.target.closest("a[href]");
            if (link) event.preventDefault();
            if (!current(event.target)) return;
            const dot = event.target.closest("input[data-burin-slide]");
            if (dot) requirePeer(etch.select(id, revision, token, Number(dot.value) >> 1, performance.now()));
            else if (link && !fragment(link.getAttribute("href"))) visit(link.getAttribute("href"), undefined, 0, [id, revision, token], page);
        };
        // A link to a fragment of this document scrolls only this pane, as in
        // a browser: an id or anchor name, or the top for "#" and "#top". It
        // sends no request and leaves the draft and history alone.
        const fragment = href => {
            let url;
            try { url = new URL(href, page); } catch { return false; }
            const rest = new URL(url);
            rest.hash = "";
            if (rest.href !== page.href || url.href === page.href) return false;
            const win = frame.contentWindow, name = url.hash.slice(1);
            let decoded = name;
            try { decoded = decodeURIComponent(name); } catch {}
            // The document's id lookup also finds the root element itself.
            const named = n => doc.getElementById(n) ?? root.querySelector('a[name="' + CSS.escape(n) + '"]');
            const target = name && (named(name) ?? (decoded !== name ? named(decoded) : null));
            if (target) {
                // Align the target in each scrollable ancestor, then in the pane.
                // Unlike scrollIntoView, this cannot move the tester or a sibling.
                // Each scroll is instant, even under scroll-behavior: smooth, so
                // the next measurement sees where it ended. A form's named
                // controls hide its members, so these come from the pane's Element.
                const proto = win.Element.prototype, at = (node, key) => Reflect.get(proto, key, node);
                const rect = node => proto.getBoundingClientRect.call(node);
                for (let box = at(target, "parentElement"); box && box !== root; box = at(box, "parentElement")) {
                    const outer = rect(box), inner = rect(target);
                    proto.scrollTo.call(box, {left: at(box, "scrollLeft") + inner.left - outer.left - at(box, "clientLeft"),
                        top: at(box, "scrollTop") + inner.top - outer.top - at(box, "clientTop"), behavior: "instant"});
                }
                const inner = rect(target);
                win.scrollBy({left: inner.left, top: inner.top, behavior: "instant"});
            } else if (!name || decoded.toLowerCase() === "top") win.scrollTo({left: 0, top: 0, behavior: "instant"});
            return true;
        };
        // Replacing the document drops native focus. Return it to the control
        // whose ring this view owns while the view still has focus, or clear
        // the ring once that control cannot take it.
        if (owned) queueMicrotask(() => {
            const next = current(root) && root.querySelector('[data-burin-id="' + (owned >>> 0) + '"]');
            if (focused && next) next.focus({preventScroll: true});
            if (!next || doc.activeElement !== next) etch.focus(id, revision, token, owned, false);
        });
        root.onsubmit = event => {
            event.preventDefault();
            const form = event.target;
            if (!current(form)) return;
            const data = new URLSearchParams(new FormData(form, event.submitter));
            const action = authored(form, "action") || page.pathname + page.search;
            if (authored(form, "method")?.toLowerCase() === "post") visit(action, data.toString(), 0, [id, revision, token], page);
            else visit(action.replace(/[?#].*/s, "") + "?" + data, undefined, 0, [id, revision, token], page);
        };
        frame.contentWindow.scrollTo(0,0);
    }
    function configure() {
        requirePeer(etch.connect());
        views = [];
        stage.replaceChildren();
        let left = 0;
        views = $("#sizes").value.split(", ").map((size, i) => {
            const [width, height] = size.split("×").map(Number);
            const section = document.createElement("section"), heading = document.createElement("h2");
            const box = document.createElement("div"), frame = document.createElement("iframe");
            frame.title = size;
            frame.width = width;
            frame.height = height;
            frame.sandbox = "allow-same-origin allow-forms";
            box.append(frame);
            section.append(heading, box);
            stage.append(section);
            // An initial about:blank is in quirks mode. Initialize the empty
            // shell once, before importing any generated document nodes.
            const doc = frame.contentDocument;
            doc.open();
            doc.write("<!doctype html><html></html>");
            doc.close();
            // Reuse the app's focus tokens without affecting focus, selection or scroll.
            const ring = new frame.contentWindow.CSSStyleSheet();
            ring.replaceSync(".burin [data-etch-focus]{outline:var(--burin-focus-ring,3px solid CanvasText);outline-offset:var(--burin-focus-offset,3px)}");
            doc.adoptedStyleSheets = [ring];
            requirePeer(etch.attach(i+1, left, width, height));
            left += width;
            return {id:i+1, section, heading, frame, width, height, slides: []};
        });
        layout();
        requirePeer(etch.flush());
    }
    function local(value, base = appRoot) {
        const url = new URL(value, base);
        if (url.protocol !== appRoot.protocol || url.origin !== appRoot.origin || url.username || url.password ||
            url.pathname.startsWith("//") || url.pathname.startsWith("/_burin/")) throw Error("Choose a local app path.");
        return url;
    }
    // Each reason Etch gives for not starting a visit, after "busy".
    const refusals = ["This view is out of date. Use a current view or the toolbar.",
        "The route is too long or is not a local app path.", "There is no earlier page.", "Etch rejected this navigation."];
    // A view passes its own ID, revision and mount token; Etch refuses it unless it is current.
    // Its links and forms resolve against its committed page, the toolbar against the app root.
    function visit(value, body, intent = 0, view, base = appRoot) {
        try {
            const url = intent ? null : local(value, base);
            const sent = send(url ? url.pathname + url.search : "", body), post = body !== undefined;
            const refused = view ? etch.follow(...view, ...sent, post) : etch.visit(intent, ...sent, post);
            if (refused) throw Error(refused === 1 ? "Still loading " + pending + "…" : refusals[refused - 2] ?? refusals[3]);
        } catch (err) { show(err.message); }
    }
    async function request(token, ptr, len, data, size, post) {
        const target = text(ptr,len), abort = new AbortController();
        const timer = setTimeout(() => abort.abort(), patience);
        pending = target;
        uncertain = "";
        stage.setAttribute("aria-busy", "true");
        status.textContent = "Loading " + target + "…";
        let response;
        try {
            response = await fetch(local(target), {
                method: post ? "POST" : "GET", body: post ? new URLSearchParams(text(data,size)) : undefined,
                mode:"same-origin", cache:"no-store", headers:{Accept:"text/html"}, signal: abort.signal});
            // Compare the media type alone, which ignores case and parameters.
            if (response.headers.get("Content-Type")?.split(";")[0].trim().toLowerCase() !== "text/html")
                throw Error("The app returned HTTP " + response.status + " without an HTML view.");
            // Only a 2xx response is a new page. An error page leaves this one,
            // and so does a response without content or with only part of it.
            if (!response.ok || [204, 205, 206].includes(response.status))
                throw Error("The app returned HTTP " + response.status + ".");
            const url = local(response.url), raw = await response.text();
            const doc = new DOMParser().parseFromString(raw, "text/html");
            if (!doc.querySelector(".burin") || doc.querySelector("base,script,iframe,object,embed"))
                throw Error("Expected a script-free Burin document.");
            const clock = doc.querySelector("[data-burin-clock]");
            const [count, interval] = clock ? clock.dataset.burinClock.split(",").map(Number) : [0,0];
            const initial = Number(doc.querySelector("input[data-burin-slide]:checked")?.value || 0) >> 1;
            path.blur();
            pending = "";
            requirePeer(etch.commit(token, ...send(url.pathname + url.search, raw), count, initial, interval, performance.now()));
        } catch (err) {
            // Aborting also releases a response rejected before its body was
            // read, so whether the deadline fired is read first.
            const expired = abort.signal.aborted;
            abort.abort();
            etch.cancel(token);
            let message = err.message;
            if (expired) {
                message = "Timed out loading " + target + " after " + patience / 1000 + " s.";
                if (!post) message += " The current page is unchanged; try again.";
            }
            // Only a direct 405 rejects the submitted method.
            if (post && (response?.status !== 405 || response.redirected))
                uncertain = message += " Check whether the submission was processed before sending again.";
            status.textContent = message;
        } finally {
            clearTimeout(timer);
            pending = "";
            stage.removeAttribute("aria-busy");
        }
    }
    $("#home").onclick = () => visit(home);
    $("#back").onclick = () => visit("", undefined, 1);
    $("#refresh").onclick = () => visit("", undefined, 2);
    path.onkeydown = e => { if (e.key === "Enter") visit(path.value); };
    $("#fit").onchange = layout;
    $("#sizes").onchange = configure;
    new ResizeObserver(layout).observe(stage);
    motion.onchange = () => etch.motion(motion.matches, performance.now());
    configure();
    motion.onchange();
    visit(home);
    // Report a rejected frame and keep the clock running.
    function tick(now) {
        requestAnimationFrame(tick);
        if (!etch.tick(now)) show("Etch rejected an animation frame.");
    }
    requestAnimationFrame(tick);
})().catch(error => { document.querySelector("footer").textContent = error.message; });
