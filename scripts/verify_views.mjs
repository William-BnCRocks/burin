// Compare actual client renders against the script-free main on every route.
import { readFileSync, readdirSync } from "node:fs";
import { join, relative } from "node:path";
import { strict as assert } from "node:assert";

const [, , site, binary] = process.argv;
const { instance } = await WebAssembly.instantiate(readFileSync(binary));
const app = instance.exports;
const decoder = new TextDecoder("utf-8", { fatal: true });
function bytes(ptr, len) {
    return new Uint8Array(app.memory.buffer, ptr, len);
}
function pages(dir) {
    return readdirSync(dir, { withFileTypes: true }).flatMap(entry => {
        const name = join(dir, entry.name);
        if (entry.isDirectory()) return pages(name);
        return name.endsWith(".html") ? [name] : [];
    });
}
const files = pages(site);
assert(files.length > 0, "no static routes");
for (const file of files) {
    const name = relative(site, file).replaceAll("\\", "/");
    const route = name === "index.html" ? "/" : "/" + name;
    const html = readFileSync(file, "utf8");
    const path = new TextEncoder().encode(route);
    assert(path.length <= app.route_cap(), route + " exceeds route capacity");
    bytes(app.route_ptr(), path.length).set(path);
    const len = app.render_view(path.length);
    // The router leaves a page with an embed or an action to the browser.
    if (html.includes('/_burin/surface-v1.js"></script>') && app.view_native() === 1) {
        console.log("verified", route, "as its own document");
        continue;
    }
    assert.equal(app.view_ok(), 1, route + " Wasm render failed");
    const body = decoder.decode(bytes(app.body_ptr(), len));
    const title = decoder.decode(bytes(app.title_ptr(), app.title_len()));
    const root = "./" + "../".repeat(name.split("/").length - 1);
    const rebased = body.replace(/ (href|action|src)="\/([^"]*)"/g,
        (_, attr, rest) => ' ' + attr + '="' + root + (/^(\?|$)/.test(rest) ? "index.html" : "") + rest + '"');
    const escaped = title.replaceAll("&", "&amp;").replaceAll("<", "&lt;")
        .replaceAll(">", "&gt;").replaceAll('"', "&quot;").replaceAll("'", "&#39;");
    assert(html.includes("<main data-burin-view>" + rebased + "</main>"), route + " body mismatch");
    assert(html.includes("<title>" + escaped + "</title>"), route + " title mismatch");
    assert.equal(app.render_view(0), 0, "accepted invalid route length");
    assert.equal(app.view_ok(), 0, "invalid route reused last render");
    console.log("verified", route, len, "bytes");
}
