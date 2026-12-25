// Host controls for embedded same-origin pages. Only documents with an embed
// or an action load this. Buttons follow browser events, never their clicks,
// because Escape, the embedded page and the browser can change the state too.
(() => {
    const surfaces = document.querySelectorAll("[data-burin-surface]");
    const actions = document.querySelectorAll("button[data-burin-action]");
    const targetOf = button =>
        document.querySelector(`[data-burin-surface][data-burin-id="${button.dataset.burinTarget}"]`);
    const frameOf = surface => surface.querySelector(":scope > iframe");
    const focus = surface => frameOf(surface).focus({ preventScroll: true });
    const mouse = matchMedia("(any-pointer: fine)");
    const labels = new Map(Array.from(actions, button => [button, button.textContent]));

    // The frame itself fills the screen when the embedded page asks for it.
    const filling = () => document.fullscreenElement?.closest("[data-burin-surface]") ?? null;
    // Null after the frame visits another origin.
    const lockedIn = surface => frameOf(surface).contentDocument?.pointerLockElement;
    const kinds = {
        fullscreen: {
            supported: () => document.fullscreenEnabled === true,
            active: surface => filling() === surface,
            toggle: surface => filling() === surface
                ? document.exitFullscreen() : surface.requestFullscreen({ navigationUI: "hide" }),
        },
        pointer_lock: {
            supported: () => "requestPointerLock" in Element.prototype && mouse.matches,
            active: surface => !!lockedIn(surface),
            toggle: surface => {
                const doc = frameOf(surface).contentDocument;
                if (doc?.pointerLockElement) return doc.exitPointerLock();
                // Older browsers return undefined and report only by event.
                return doc && lockTarget(doc).requestPointerLock();
            },
        },
    };

    function sync() {
        for (const button of actions) {
            const surface = targetOf(button), kind = kinds[button.dataset.burinAction];
            const active = !!surface && kind.active(surface);
            const label = active && button.dataset.burinActiveLabel || labels.get(button);
            button.hidden = !surface || !kind.supported();
            button.setAttribute("aria-pressed", String(active));
            if (button.textContent !== label) button.textContent = label;
        }
    }

    // A lock on the frame element would send the embedded page nothing. Prefer
    // the element that page last locked itself, then its largest canvas.
    const asked = new WeakMap();
    function lockTarget(doc) {
        const last = asked.get(doc);
        if (last?.isConnected) return last;
        let best = doc.body || doc.documentElement, area = 0;
        for (const canvas of doc.querySelectorAll("canvas")) {
            const { width, height } = canvas.getBoundingClientRect();
            if (width * height > area) [best, area] = [canvas, width * height];
        }
        return best;
    }

    // Each load brings a new document, which reports its own lock events.
    const known = new WeakSet();
    function loaded(surface) {
        const frame = frameOf(surface), doc = frame.contentDocument;
        if (doc && !known.has(doc)) {
            known.add(doc);
            doc.addEventListener("pointerlockchange", () => {
                if (doc.pointerLockElement) asked.set(doc, doc.pointerLockElement);
                sync();
            });
            doc.addEventListener("pointerlockerror", sync);
        }
        sync();
        const holder = document.activeElement;
        if (frame.hasAttribute("data-burin-focus") && (!holder || holder === document.body || holder === frame)) focus(surface);
    }

    let current = null, pressed, hint, timer;
    function clearHint() {
        clearTimeout(timer);
        hint?.remove();
        hint = null;
    }
    // Only the hint covers the embed, and only for three seconds. Without a
    // keyboard it is a button, and the system's own exit gesture stays.
    function showHint(surface, { burinHint, burinTouchHint }) {
        const touch = matchMedia("(pointer: coarse)").matches;
        hint = document.createElement(touch ? "button" : "div");
        hint.setAttribute("data-burin-exit", "");
        if (touch) {
            hint.type = "button";
            hint.onclick = () => document.exitFullscreen();
        } else hint.setAttribute("role", "status");
        hint.textContent = touch ? burinTouchHint : burinHint;
        surface.append(hint);
        timer = setTimeout(clearHint, 3000);
    }
    document.addEventListener("fullscreenchange", () => {
        const next = filling(), previous = current;
        current = next;
        sync();
        if (next === previous) return;
        clearHint();
        // A page that filled the screen itself says how to leave on its own.
        if (next && next === document.fullscreenElement && pressed && targetOf(pressed) === next)
            showHint(next, pressed.dataset);
        focus(next || previous);
    });
    document.addEventListener("fullscreenerror", sync);

    document.addEventListener("click", event => {
        const button = event.target.closest?.("button[data-burin-action]");
        const surface = button && targetOf(button);
        if (!surface) return;
        if (button.dataset.burinAction === "fullscreen") pressed = button;
        // The browser grants a lock only to a focused document.
        focus(surface);
        try {
            kinds[button.dataset.burinAction].toggle(surface)?.catch(sync);
        } catch {
            sync();
        }
    });

    const forwarded = Array.from(surfaces, frameOf).filter(frame => frame.hasAttribute("data-burin-src"));
    addEventListener("hashchange", () => {
        for (const { contentWindow } of forwarded) {
            try {
                const [page, hash = ""] = contentWindow.location.href.split("#");
                // Replacing without any "#" would load the page again.
                if ("#" + hash !== (location.hash || "#")) contentWindow.location.replace(page + (location.hash || "#"));
            } catch { /* The frame has moved to another origin. */ }
        }
    });

    for (const surface of surfaces) {
        const frame = frameOf(surface);
        frame.addEventListener("load", () => loaded(surface));
        const doc = frame.contentDocument;
        if (doc?.readyState === "complete" && doc.URL !== "about:blank") loaded(surface);
    }
    for (const frame of forwarded) {
        const url = new URL(frame.dataset.burinSrc, document.baseURI);
        url.search = location.search;
        url.hash = location.hash;
        frame.src = url.href;
    }
    mouse.addEventListener("change", sync);
    sync();
})();
