const std = @import("std");
const Io = std.Io;

const MAX_WASM_BYTES: usize = 32 * 1024 * 1024;

fn escapeHtml(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    for (input) |c| {
        switch (c) {
            '&' => try out.appendSlice(alloc, "&amp;"),
            '<' => try out.appendSlice(alloc, "&lt;"),
            '>' => try out.appendSlice(alloc, "&gt;"),
            '"' => try out.appendSlice(alloc, "&quot;"),
            '\'' => try out.appendSlice(alloc, "&#39;"),
            else => try out.append(alloc, c),
        }
    }
    return out.toOwnedSlice(alloc);
}

pub fn buildSelfContainedHtml(alloc: std.mem.Allocator, wasm_bytes: []const u8, title: []const u8) ![]u8 {
    const safe_title = try escapeHtml(alloc, title);
    defer alloc.free(safe_title);
    const b64_len = std.base64.standard.Encoder.calcSize(wasm_bytes.len);
    const b64_buf = try alloc.alloc(u8, b64_len);
    defer alloc.free(b64_buf);
    const b64 = std.base64.standard.Encoder.encode(b64_buf, wasm_bytes);

    return std.fmt.allocPrint(alloc,
        \\<!doctype html>
        \\<html lang="en">
        \\<head>
        \\<meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width,initial-scale=1">
        \\<title>{s}</title>
        \\<style>
        \\*{{box-sizing:border-box}}
        \\body{{margin:0;padding:16px;background:#0d1015;color:#e6edf3;font-family:system-ui,-apple-system,sans-serif;display:flex;flex-direction:column;align-items:center;gap:12px}}
        \\.bar{{display:flex;flex-wrap:wrap;align-items:center;gap:8px;padding:10px 14px;background:#161b22;border:1px solid #2b3340;border-radius:10px;max-width:980px;width:100%}}
        \\.title{{font-weight:700;font-size:14px;margin-right:auto}}
        \\.btn{{background:#212834;color:#e6edf3;border:1px solid #333e4f;border-radius:7px;padding:6px 10px;font-size:12px;cursor:pointer}}
        \\.btn.active{{background:#2563eb;border-color:#3b82f6;color:#fff}}
        \\.meta{{font-family:ui-monospace,Menlo,monospace;font-size:11px;color:#94a3b8}}
        \\canvas{{border:1px solid #2b3340;border-radius:12px;box-shadow:0 12px 32px rgba(0,0,0,.45);max-width:100%;height:auto;touch-action:none}}
        \\</style>
        \\</head>
        \\<body>
        \\<div class="bar">
        \\  <span class="title">{s}</span>
        \\  <button class="btn active" data-vp="960x540">Desktop 960x540</button>
        \\  <button class="btn" data-vp="390x844">Portrait 390x844</button>
        \\  <button class="btn" data-vp="844x390">Landscape 844x390</button>
        \\  <span class="meta" id="meta">loading...</span>
        \\</div>
        \\<canvas id="burin" width="960" height="540"></canvas>
        \\<script>
        \\const WASM_B64 = "{s}";
        \\const CURSORS = ["default","pointer","text","ew-resize","ns-resize","grab","grabbing","crosshair","not-allowed"];
        \\function decodeB64(s) {{
        \\  const bin = atob(s);
        \\  const out = new Uint8Array(bin.length);
        \\  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
        \\  return out;
        \\}}
        \\(async () => {{
        \\  const {{ instance }} = await WebAssembly.instantiate(decodeB64(WASM_B64), {{}});
        \\  const ex = instance.exports;
        \\  const canvas = document.getElementById("burin");
        \\  const ctx = canvas.getContext("2d");
        \\  const meta = document.getElementById("meta");
        \\  if (ex.burin_preview_init(960, 540) !== 0) {{
        \\    meta.textContent = "init failed";
        \\    return;
        \\  }}
        \\  function present() {{
        \\    const w = ex.burin_preview_width();
        \\    const h = ex.burin_preview_height();
        \\    if (canvas.width !== w || canvas.height !== h) {{ canvas.width = w; canvas.height = h; }}
        \\    const ptr = ex.burin_preview_pixels_ptr() >>> 0;
        \\    const view = new Uint8ClampedArray(ex.memory.buffer, ptr, w * h * 4);
        \\    ctx.putImageData(new ImageData(view, w, h), 0, 0);
        \\    canvas.style.cursor = CURSORS[ex.burin_preview_cursor()] || "default";
        \\    const hash = BigInt.asUintN(64, ex.burin_preview_frame_hash()).toString(16).padStart(16, "0");
        \\    meta.textContent = w + "x" + h + " · " + ex.burin_preview_instance_count() + " inst · #" + hash;
        \\  }}
        \\  function canvasPos(ev) {{
        \\    const r = canvas.getBoundingClientRect();
        \\    const sx = r.width > 0 ? canvas.width / r.width : 1;
        \\    const sy = r.height > 0 ? canvas.height / r.height : 1;
        \\    return [(ev.clientX - r.left) * sx, (ev.clientY - r.top) * sy];
        \\  }}
        \\  canvas.addEventListener("pointermove", (ev) => {{ const [x, y] = canvasPos(ev); if (ex.burin_preview_pointer(0, x, y)) present(); }});
        \\  canvas.addEventListener("pointerleave", () => {{ if (ex.burin_preview_pointer(0, -1, -1)) present(); }});
        \\  canvas.addEventListener("pointerdown", (ev) => {{ if (ev.button !== 0) return; const [x, y] = canvasPos(ev); if (ex.burin_preview_pointer(1, x, y)) present(); }});
        \\  window.addEventListener("pointerup", (ev) => {{ if (ev.button !== 0) return; const [x, y] = canvasPos(ev); if (ex.burin_preview_pointer(2, x, y)) present(); }});
        \\  canvas.addEventListener("wheel", (ev) => {{ ev.preventDefault(); if (ex.burin_preview_scroll(ev.deltaX, ev.deltaY)) present(); }}, {{ passive: false }});
        \\  window.addEventListener("keydown", (ev) => {{
        \\    if (ev.ctrlKey || ev.metaKey || ev.altKey) return;
        \\    if (ev.target && ev.target.closest && ev.target.closest("button,input,textarea,select,a,[contenteditable]")) return;
        \\    if (ev.key.length !== 1) return;
        \\    const code = ev.key.charCodeAt(0);
        \\    if (ex.burin_preview_key(code, 0)) {{ ev.preventDefault(); present(); }}
        \\  }});
        \\  document.querySelectorAll("[data-vp]").forEach((btn) => {{
        \\    btn.addEventListener("click", () => {{
        \\      const [w, h] = btn.dataset.vp.split("x").map(Number);
        \\      if (ex.burin_preview_resize(w, h) === 0) {{
        \\        document.querySelectorAll("[data-vp]").forEach((b) => b.classList.remove("active"));
        \\        btn.classList.add("active");
        \\        present();
        \\      }}
        \\    }});
        \\  }});
        \\  let last = performance.now();
        \\  let carry = 0;
        \\  function loop(now) {{
        \\    carry += Math.min(250, Math.max(0, now - last));
        \\    last = now;
        \\    const dt = Math.floor(carry);
        \\    carry -= dt;
        \\    if (dt > 0 && ex.burin_preview_tick(dt)) present();
        \\    requestAnimationFrame(loop);
        \\  }}
        \\  present();
        \\  requestAnimationFrame(loop);
        \\}})();
        \\</script>
        \\</body>
        \\</html>
        \\
    , .{ safe_title, safe_title, b64 });
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(alloc);
    defer alloc.free(args);

    var wasm_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var title: []const u8 = "Burin Interactive WASM Preview";

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--wasm") and i + 1 < args.len) {
            i += 1;
            wasm_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--title") and i + 1 < args.len) {
            i += 1;
            title = args[i];
        }
    }

    const wp = wasm_path orelse return error.MissingWasmArg;
    const op = out_path orelse return error.MissingOutArg;

    const wasm_bytes = try Io.Dir.cwd().readFileAlloc(io, wp, alloc, .limited(MAX_WASM_BYTES));
    defer alloc.free(wasm_bytes);

    const html = try buildSelfContainedHtml(alloc, wasm_bytes, title);
    defer alloc.free(html);

    if (std.fs.path.dirname(op)) |parent| {
        if (parent.len > 0) {
            try Io.Dir.cwd().createDirPath(io, parent);
        }
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = op, .data = html });
}

test "buildSelfContainedHtml embeds base64 wasm and pixel-exact canvas ImageData host without svg" {
    const fake_wasm = "\x00asm\x01\x00\x00\x00";
    const html = try buildSelfContainedHtml(std.testing.allocator, fake_wasm, "Test Preview");
    defer std.testing.allocator.free(html);
    try std.testing.expect(std.mem.indexOf(u8, html, "AGFzbQEAAAA=") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "putImageData(new ImageData(") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "BigInt.asUintN(64,") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "pointerleave") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "ev.button !== 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "burin_preview_init(960, 540) !== 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "ev.keyCode") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<svg") == null);
    const escaped = try buildSelfContainedHtml(std.testing.allocator, fake_wasm, "<script>alert(1)</script>");
    defer std.testing.allocator.free(escaped);
    try std.testing.expect(std.mem.indexOf(u8, escaped, "<script>alert(1)</script>") == null);
    try std.testing.expect(std.mem.indexOf(u8, escaped, "&lt;script&gt;alert(1)&lt;/script&gt;") != null);
}
