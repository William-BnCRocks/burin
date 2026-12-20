//! Development-only web host. The caller must opt in on a loopback origin.
//! Serve the assets from the same origin as the app, outside production builds.
const std = @import("std");
const Text = []const u8;
/// Optional app-owned preview_assets entries. Paths are root-relative.
pub const Media = struct { path: Text, body: Text };

pub const Asset = struct {
    content_type: Text,
    body: Text,
    policy: Text = "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self'; connect-src 'self'; frame-src 'self'; font-src 'self'; img-src 'self' data:; form-action 'none'",
};

/// Every path served by `asset`, in a stable order.
pub const paths = [_]Text{ "/_burin/tester", "/_burin/tester.js", "/_burin/tester.css", "/_burin/tester.wasm" };

pub fn asset(path: Text, wasm: Text) ?Asset {
    return assetForStart(path, wasm, "/");
}

/// Pass a route from a validated static app.
pub fn assetForStart(path: Text, wasm: Text, comptime start: Text) ?Asset {
    if (std.mem.eql(u8, path, "/_burin/tester")) return .{ .content_type = "text/html; charset=utf-8", .body = shell_before ++ start ++ shell_after };
    if (std.mem.eql(u8, path, "/_burin/tester.js")) return .{ .content_type = "text/javascript", .body = @embedFile("etch_preview.js") };
    if (std.mem.eql(u8, path, "/_burin/tester.css")) return .{ .content_type = "text/css", .body = @embedFile("etch_preview.css") };
    if (std.mem.eql(u8, path, "/_burin/tester.wasm")) return .{ .content_type = "application/wasm", .body = wasm };
    return null;
}

const shell_before =
    \\<!doctype html><html lang="en"><meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width,initial-scale=1">
    \\<title>Burin · Etch preview</title>
    \\<link rel="stylesheet" href="/_burin/tester.css">
    \\<script defer src="/_burin/tester.js"></script>
    \\<header><strong>Burin <span>/ Etch</span></strong>
    \\<button id="back">Back</button><button id="home">Home</button>
    \\<input id="path" aria-label="App path" value="
;
const shell_after =
    \\" spellcheck="false">
    \\<button id="refresh">Refresh</button>
    \\<select id="sizes" aria-label="Viewport sizes">
    \\<option>1440×900, 768×1024, 390×844</option>
    \\<option>1280×900, 390×844</option><option>859×900, 860×900, 861×900</option>
    \\<option>320×700, 390×844, 430×932</option></select>
    \\<label><input id="fit" type="checkbox" checked> Fit</label></header>
    \\<main></main><footer role="status">Starting Etch…</footer></html>
;

test "tester assets resolve only at their stable paths" {
    for (paths) |path| try std.testing.expect(asset(path, "\x00asm") != null);
    try std.testing.expectEqualStrings("\x00asm", asset("/_burin/tester.wasm", "\x00asm").?.body);
    inline for (.{ "/_burin/tester/", "/_burin/tester.js?x", "/_burin/TESTER", "_burin/tester", "/" }) |path|
        try std.testing.expect(asset(path, "") == null);
}
