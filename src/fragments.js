// Opt-in enhancement for trusted, server-rendered HTML. The Wasm router
// owns its own history. Never install a second router on its documents.
(() => {
    if (document.querySelector("base,main[data-burin-view]") ||
        !window.fetch || !window.AbortController || !window.SubmitEvent ||
        !("submitter" in SubmitEvent.prototype) || !window.CSS?.escape) return;

    function region(doc, id) {
        if (!id) return null;
        const matches = doc.querySelectorAll("#" + CSS.escape(id));
        return matches.length === 1 && matches[0].matches("[data-burin-region]") ? matches[0] : null;
    }

    function local(url) {
        return url.origin === location.origin && /^https?:$/.test(url.protocol) &&
            !url.username && !url.password && !url.href.includes("#");
    }

    // Only the latest navigation can publish. A pending POST is never
    // retried automatically, even when the connection fails after a write.
    let active;
    let displayed = location.pathname + location.search;
    // History entries can be revisited in either direction. Remember which
    // regions changed in this document, without serializing input or HTML.
    const changed = new Set();
    const posting = new Set();
    const notice = document.createElement("p");
    notice.setAttribute("role", "alert");

    async function visit(target, url, body = null, back = false) {
        const id = target.id;
        const initialFocus = document.activeElement;
        const post = body !== null;
        if (post) posting.add(id);
        active?.abort();
        const request = active = new AbortController();
        const timer = setTimeout(() => request.abort(), 15000);
        notice.remove();
        try {
            const response = await fetch(url, {
                method: post ? "POST" : "GET", body, signal: request.signal, mode: "same-origin",
                headers: { Accept: "text/html" },
            });
            const next = new URL(response.url);
            if (!local(next) || !response.ok || !/^text\/html(?:\s*;|$)/i.test(response.headers.get("Content-Type") || ""))
                throw Error();
            const doc = new DOMParser().parseFromString(await response.text(), "text/html");
            if (active !== request || !target.isConnected) return;
            const swaps = [];
            // Validate all replacements before publishing any of them. When
            // moving through history the departing and arriving regions can differ.
            for (const key of back ? changed : [id]) {
                const old = region(document, key);
                const fresh = region(doc, key);
                if (!old || !fresh || doc.querySelector("base") || fresh.matches("script") ||
                    fresh.querySelector("script")) {
                    // A successful redirect can end on a normal document.
                    // Visit its destination, never retry the original submission.
                    if (post && response.redirected) return location.assign(next);
                    throw Error();
                }
                swaps.push([old, fresh]);
            }
            // A parent replacement already contains the new descendants.
            // Moving an inner node first would remove it from the parsed parent.
            // A change in nesting requires a whole-document navigation.
            const roots = swaps.filter(([old, fresh]) => !swaps.some(([parent, nextParent]) => {
                if (parent === old) return false;
                if (parent.contains(old) !== nextParent.contains(fresh)) throw Error();
                return parent.contains(old);
            }));
            // POST endpoints are not necessarily safe to visit via GET.
            // Only a redirect supplies a destination for browser history.
            if (!back && (!post || response.redirected) && next.href !== location.href) {
                history.replaceState({ ...history.state, burinFragment: id }, "");
                history.pushState({ burinFragment: id }, "", next);
            }
            const focus = document.activeElement;
            const moveFocus = focus === document.body || swaps.some(([old]) => old.contains(focus)) ||
                (!back && focus === initialFocus);
            changed.add(id);
            for (const [old, fresh] of roots) {
                if (old.isConnected) old.replaceWith(fresh);
            }
            displayed = location.pathname + location.search;
            if (doc.title) document.title = doc.title;
            const replacement = region(document, id);
            if (moveFocus && replacement) {
                if (!replacement.hasAttribute("tabindex")) replacement.tabIndex = -1;
                replacement.focus({ preventScroll: true });
            }
        } catch {
            if (active !== request || !target.isConnected) return;
            if (back) location.reload();
            else if (!post) location.assign(url);
            else {
                notice.textContent = "Could not confirm submission. Check before retrying.";
                target.after(notice);
            }
        } finally {
            clearTimeout(timer);
            if (active === request) active = null;
            if (post) posting.delete(id);
        }
    }

    document.addEventListener("click", event => {
        if (event.defaultPrevented || event.button || event.ctrlKey || event.metaKey ||
            event.altKey || event.shiftKey) return;
        const link = event.target.closest?.("a[href][data-burin-fragment]");
        if (!(link instanceof HTMLAnchorElement) ||
            link.matches("[target],[download],[ping],[data-burin-nav],[data-burin-reload]")) return;
        const target = region(document, link.dataset.burinFragment);
        const url = new URL(link.href);
        if (!target || !local(url) || posting.size) return;
        event.preventDefault();
        visit(target, url);
    });

    document.addEventListener("submit", event => {
        const form = event.target;
        const button = event.submitter;
        if (event.defaultPrevented || !(form instanceof HTMLFormElement) ||
            !form.matches("[data-burin-fragment]") || form.matches("[target],[data-burin-nav],[data-burin-reload]") ||
            button?.matches("[formmethod],[formtarget],[formenctype],[formaction],[data-burin-reload],input[type=image]") ||
            !["get", "post"].includes(form.method) || form.enctype !== "application/x-www-form-urlencoded") return;
        const target = region(document, form.dataset.burinFragment);
        const url = new URL(form.getAttribute("action") || location.href, document.baseURI);
        if (!target || !local(url)) return;
        if (posting.has(target.id)) return event.preventDefault();
        if (posting.size) return;
        const data = new FormData(form, button ?? undefined);
        if (button?.name && !data.has(button.name)) return;
        const params = new URLSearchParams();
        const crlf = s => s.replace(/\r\n?|\n/g, "\r\n");
        for (const [name, value] of data) {
            if (typeof value !== "string") return;
            params.append(crlf(name), crlf(value));
        }
        event.preventDefault();
        if (form.method === "get") url.search = params.toString();
        visit(target, url, form.method === "post" ? params : null);
    });

    addEventListener("popstate", event => {
        const target = region(document, event.state?.burinFragment);
        active?.abort();
        active = null;
        if (displayed === location.pathname + location.search) return;
        if (!target || !changed.size) return location.reload();
        const url = new URL(location.href);
        url.hash = "";
        visit(target, url, null, true);
    });
})();
