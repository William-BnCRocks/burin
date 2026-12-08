const std = @import("std");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const kit = @import("kit.zig");
const apps_studio = @import("apps_studio.zig");
const wasm_bridge = @import("wasm_bridge.zig");
const wasm_island = @import("wasm_island.zig");
const wasm_etch_dom = @import("wasm_etch_dom.zig");
const wasm_showcase = @import("wasm_showcase.zig");

pub const MODE_ATELIER = wasm_showcase.MODE_ATELIER;
pub const MODE_ATELIER_LAB = wasm_showcase.MODE_ATELIER_LAB;
pub const MODE_APEX = wasm_showcase.MODE_APEX;
pub const MODE_PRISM = wasm_showcase.MODE_PRISM;
pub const MODE_LUMEN = wasm_showcase.MODE_LUMEN;
pub const MODE_ORBITAL = wasm_showcase.MODE_ORBITAL;
pub const MODE_POP = wasm_showcase.MODE_POP;
pub const MODE_SPRING_NET = wasm_showcase.MODE_SPRING_NET;
pub const MODE_MYCELIUM = wasm_showcase.MODE_MYCELIUM;
pub const MODE_PHANTASM = wasm_showcase.MODE_PHANTASM;
pub const MODE_AETHER_BALL = wasm_showcase.MODE_AETHER_BALL;
pub const MODE_PIXEL_CHASE = wasm_showcase.MODE_PIXEL_CHASE;
pub const MODE_SANCTUM_FPS = wasm_showcase.MODE_SANCTUM_FPS;
pub const MODE_ETCH = wasm_showcase.MODE_ETCH;
pub const MODE_COUNT = wasm_showcase.MODE_COUNT;

pub const WEBGL2_CANONICAL_VERTEX_GLSL: []const u8 = wasm_bridge.WEBGL2_UBER_VERTEX_GLSL;
pub const WEBGL2_CANONICAL_FRAGMENT_GLSL: []const u8 = wasm_bridge.WEBGL2_UBER_FRAGMENT_GLSL;

// Static BSS state (zero heap allocations, minimal WASM binary size).
var g_showcase: wasm_showcase.ShowcaseState = .{};
var g_etch_dom: wasm_etch_dom.EtchDomBridge = .{};
var g_island: wasm_island.IslandSurface = .{};
var g_atlas: atlas_mod.GlyphAtlas = undefined;
var g_atlas_ready: bool = false;
var g_cmd_scratch: [128]u8 = @splat(0);
var g_resp_scratch: [128]u8 = @splat(0);

pub export fn burin_wasm_init(width: u32, height: u32) i32 {
    const rc = g_showcase.init(width, height, &g_atlas);
    if (rc != 0) return rc;
    g_atlas_ready = true;
    g_etch_dom.init();
    return 0;
}

pub export fn burin_wasm_cmd_ptr() [*]u8 {
    return &g_cmd_scratch;
}

pub export fn burin_wasm_ingest() i32 {
    return g_showcase.ingestCmd(&g_cmd_scratch);
}

pub export fn burin_wasm_resp_buf_ptr() [*]const u8 {
    return &g_resp_scratch;
}

pub export fn burin_wasm_json_buf_ptr() [*]const u8 {
    return g_etch_dom.jsonBufPtr();
}

pub export fn burin_wasm_etch_dispatch() i32 {
    return g_etch_dom.dispatchBytes(&g_cmd_scratch);
}

pub export fn burin_wasm_etch_pop_response() i32 {
    return g_etch_dom.popResponse(&g_resp_scratch);
}

pub export fn burin_wasm_etch_state_hash() u64 {
    return g_etch_dom.stateHash64();
}

pub export fn burin_wasm_etch_semantic_json() u32 {
    return g_etch_dom.semanticJson();
}

pub export fn burin_wasm_html_buf_ptr() [*]const u8 {
    return g_etch_dom.htmlBufPtr();
}

pub export fn burin_wasm_dom_patch_buf_ptr() [*]const u8 {
    return g_etch_dom.domPatchBufPtr();
}

pub export fn burin_wasm_etch_init_web_demo() i32 {
    g_island.phase = 0.0;
    return g_etch_dom.initWebDemo();
}

pub export fn burin_wasm_etch_ssr_html() u32 {
    return g_etch_dom.ssrHtml();
}

pub export fn burin_wasm_etch_ssr_html_chunk(offset: u32) u32 {
    return g_etch_dom.ssrHtmlChunk(offset);
}

pub export fn burin_wasm_etch_drain_dom_patches() u32 {
    return g_etch_dom.drainDomPatches();
}

pub export fn burin_wasm_etch_resync_dom() u32 {
    return g_etch_dom.resyncDom();
}

pub export fn burin_wasm_webgl2_vert_glsl_ptr() [*]const u8 {
    return WEBGL2_CANONICAL_VERTEX_GLSL.ptr;
}

pub export fn burin_wasm_webgl2_vert_glsl_len() u32 {
    return @intCast(WEBGL2_CANONICAL_VERTEX_GLSL.len);
}

pub export fn burin_wasm_webgl2_frag_glsl_ptr() [*]const u8 {
    return WEBGL2_CANONICAL_FRAGMENT_GLSL.ptr;
}

pub export fn burin_wasm_webgl2_frag_glsl_len() u32 {
    return @intCast(WEBGL2_CANONICAL_FRAGMENT_GLSL.len);
}

pub export fn burin_wasm_etch_navigate(ptr: [*]const u8, len: u32) i32 {
    return g_etch_dom.navigate(ptr[0..len]);
}

pub export fn burin_wasm_etch_set_node_href(node_id: u32, ptr: [*]const u8, len: u32) i32 {
    return g_etch_dom.setNodeHref(node_id, ptr[0..len]);
}

pub export fn burin_wasm_etch_invoke_node(node_id: u32) i32 {
    return g_etch_dom.invokeNode(node_id);
}

pub export fn burin_wasm_etch_focus_node(node_id: u32) i32 {
    return g_etch_dom.focusNode(node_id);
}

pub export fn burin_wasm_etch_set_value(node_id: u32, ptr: [*]const u8, len: u32) i32 {
    return g_etch_dom.setValue(node_id, ptr[0..len]);
}

pub export fn burin_wasm_etch_island_instances_ptr() [*]const u8 {
    return g_island.instancesPtr();
}

pub export fn burin_wasm_etch_island_step(width: f32, height: f32, dt_ns: u64) u32 {
    return g_island.stepDemo(width, height, dt_ns, g_etch_dom.etch.comp.route.pathSlice(), g_etch_dom.etch.comp.stateHash64());
}

pub export fn burin_wasm_image_upload_buf_ptr() [*]u8 {
    return g_island.uploadBufPtr();
}

pub export fn burin_wasm_image_upload_buf_cap() u32 {
    return wasm_island.IslandSurface.uploadBufCap();
}

pub export fn burin_wasm_island_reset_image_atlas() void {
    g_island.resetImageAtlas();
}

pub export fn burin_wasm_island_upload_image_rgba(width: u32, height: u32, rgba_ptr: [*]const u8, rgba_len: u32) i32 {
    return g_island.uploadImageRgba(width, height, rgba_ptr[0..rgba_len]);
}

pub export fn burin_wasm_island_image_atlas_ptr() [*]const u8 {
    return g_island.imageAtlasPtr();
}

pub export fn burin_wasm_island_image_atlas_width() u32 {
    return image_atlas_mod.IMG_ATLAS_W;
}

pub export fn burin_wasm_island_image_atlas_height() u32 {
    return image_atlas_mod.IMG_ATLAS_H;
}

pub export fn burin_wasm_island_clear_instances() void {
    g_island.clearInstances();
}

pub export fn burin_wasm_island_add_image_quad(slot: u32, x: f32, y: f32, w: f32, h: f32, radius: f32) i32 {
    return g_island.addImageQuad(slot, x, y, w, h, radius);
}

pub export fn burin_wasm_tile_buf_ptr() [*]const u8 {
    return g_island.tileBufPtr();
}

pub export fn burin_wasm_tile_buf_cap() u32 {
    return wasm_island.IslandSurface.tileBufCap();
}

pub export fn burin_wasm_island_full_buf_ptr() [*]const u8 {
    return &g_showcase.pixels;
}

pub export fn burin_wasm_island_rasterize_tile_rgba(
    scale_factor: f32,
    clear_r: f32,
    clear_g: f32,
    clear_b: f32,
    clear_a: f32,
    tile_x: u32,
    tile_y: u32,
    tile_w: u32,
    tile_h: u32,
) u32 {
    if (!g_atlas_ready) {
        g_atlas.reset();
        g_atlas_ready = true;
    }
    return g_island.rasterizeTileRgba(&g_atlas, scale_factor, clear_r, clear_g, clear_b, clear_a, tile_x, tile_y, tile_w, tile_h);
}

pub export fn burin_wasm_island_rasterize_full_rgba(
    scale_factor: f32,
    clear_r: f32,
    clear_g: f32,
    clear_b: f32,
    clear_a: f32,
    width: u32,
    height: u32,
) u32 {
    if (!g_atlas_ready) {
        g_atlas.reset();
        g_atlas_ready = true;
    }
    return g_island.rasterizeFullRgba(&g_atlas, &g_showcase.pixels, wasm_showcase.MAX_WASM_W, wasm_showcase.MAX_WASM_H, scale_factor, clear_r, clear_g, clear_b, clear_a, width, height);
}

pub export fn burin_wasm_set_mode(mode: u32) void {
    g_showcase.setMode(mode);
}

pub export fn burin_wasm_get_mode() u32 {
    return g_showcase.mode;
}

pub export fn burin_wasm_cursor_kind() u32 {
    return @backingInt(g_showcase.last_cursor);
}

pub export fn burin_wasm_game_state_ptr() [*]const f32 {
    return &g_showcase.game.gpu_uniforms;
}

pub export fn burin_wasm_fps_look(dyaw: f32, dpitch: f32) void {
    g_showcase.game.addFpsLook(dyaw, dpitch);
}

pub export fn burin_wasm_set_paused(paused: u32) void {
    g_showcase.game.paused = (paused != 0);
}

pub export fn burin_wasm_set_game_keys(mask: u8, manual: u32) void {
    g_showcase.game_keys = @bitCast(mask);
    g_showcase.game_manual = (manual != 0);
}

pub export fn burin_wasm_set_fx_mode(fx: u32) void {
    apps_studio.g_phantasm_fx = @intCast(fx % 10);
}

pub export fn burin_wasm_wheel(delta_y: f32) void {
    g_showcase.wheel(delta_y);
}

pub export fn burin_wasm_pointer_down(x: f32, y: f32) void {
    g_showcase.pointerDown(x, y, &g_etch_dom.etch);
}

pub export fn burin_wasm_pointer_move(x: f32, y: f32) void {
    g_showcase.pointerMove(x, y);
}

pub export fn burin_wasm_pointer_up() void {
    g_showcase.pointerUp();
}

pub export fn burin_wasm_key_char(ch: u8) void {
    g_showcase.keyChar(ch);
}

pub export fn burin_wasm_key_enter() void {
    g_showcase.keyEnter();
}

/// Supports 0-char Backspace cleanly (can delete all the way to 0 characters).
pub export fn burin_wasm_key_backspace() void {
    g_showcase.keyBackspace();
}

pub export fn burin_wasm_toggle_theme() void {
    g_showcase.toggleTheme();
}

pub export fn burin_wasm_step(dt_ns: u64) u32 {
    return g_showcase.step(dt_ns, &g_atlas);
}

pub export fn burin_wasm_render_rgba() [*]const u8 {
    return g_showcase.renderRgba(&g_atlas, &g_etch_dom.etch);
}

pub export fn burin_wasm_verify_current_frame() u32 {
    return g_showcase.verifyCurrentFrame();
}

test "all 14 studio apps render cleanly, phantasm supports 0-char backspace and newlines, and cursors resolve" {
    try std.testing.expectEqual(@as(i32, 0), burin_wasm_init(960, 540));

    // Verify Phantasm 0-char Backspace, multi-line Enter/newlines, and 5 FX modes.
    burin_wasm_set_mode(MODE_PHANTASM);
    var k: usize = 0;
    while (k < 200) : (k += 1) {
        burin_wasm_key_backspace();
    }
    try std.testing.expectEqual(@as(u16, 0), apps_studio.g_phantasm_len);
    _ = burin_wasm_render_rgba();
    burin_wasm_key_char('H');
    burin_wasm_key_char('I');
    burin_wasm_key_enter();
    burin_wasm_key_char('2');
    try std.testing.expectEqual(@as(u16, 4), apps_studio.g_phantasm_len);
    try std.testing.expectEqual(@as(u8, '\n'), apps_studio.g_phantasm_buf[2]);

    var fx: u32 = 0;
    while (fx < 5) : (fx += 1) {
        burin_wasm_set_fx_mode(fx);
        _ = burin_wasm_step(16_666_667);
        _ = burin_wasm_render_rgba();
    }

    // Verify all 14 apps render cleanly and pass headless UI verifier.
    var m: u32 = 0;
    while (m < MODE_COUNT) : (m += 1) {
        burin_wasm_set_mode(m);
        _ = burin_wasm_step(16_666_667);
        _ = burin_wasm_render_rgba();
        const v = burin_wasm_verify_current_frame();
        if (v != 0) std.debug.print("MODE {d} VIOLATIONS: {d}\n", .{ m, v });
        try std.testing.expectEqual(@as(u32, 0), v);
    }

    // Verify semantic browser cursor resolution on Atelier slider.
    burin_wasm_set_mode(MODE_ATELIER);
    burin_wasm_pointer_move(760, 336);
    _ = burin_wasm_render_rgba();
    try std.testing.expectEqual(@as(u32, @backingInt(kit.CursorKind.ew_resize)), burin_wasm_cursor_kind());

    // Verify interactive MODE_ETCH toggles, forwards external input, rewinds, and exports semantic JSON.
    burin_wasm_set_mode(MODE_ETCH);
    const h_before = burin_wasm_etch_state_hash();
    burin_wasm_pointer_down(720, 170);
    const h_after = burin_wasm_etch_state_hash();
    try std.testing.expect(h_after != h_before);
    burin_wasm_pointer_down(464, 248);
    try std.testing.expectEqual(@as(f32, 100.0), g_etch_dom.etch.last_local_x);
    try std.testing.expectEqual(@as(f32, 100.0), g_etch_dom.etch.last_local_y);
    const jlen = burin_wasm_etch_semantic_json();
    try std.testing.expect(jlen > 0);
    try std.testing.expect(std.mem.indexOf(u8, g_etch_dom.json_buf[0..jlen], "\"protocol\":\"etch\"") != null);
    _ = burin_wasm_render_rgba();
    try std.testing.expectEqual(@as(u32, 0), burin_wasm_verify_current_frame());
}

test "wasm web demo exports emit SSR HTML5, binary DomPatchRing frames, and WebGL2 island instances" {
    try std.testing.expectEqual(@as(i32, 0), burin_wasm_init(960, 540));
    try std.testing.expectEqual(@as(i32, 0), burin_wasm_etch_init_web_demo());

    const hlen = burin_wasm_etch_ssr_html();
    try std.testing.expect(hlen > 0);
    const html = g_etch_dom.html_buf[0..hlen];
    try std.testing.expect(std.mem.indexOf(u8, html, "href=\"/overview\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "data-burin-island-id=") != null);

    const pbytes = burin_wasm_etch_drain_dom_patches();
    try std.testing.expect(pbytes > 0 and pbytes % 128 == 0);

    const h0 = burin_wasm_etch_state_hash();
    try std.testing.expectEqual(@as(i32, 0), burin_wasm_etch_invoke_node(14));
    try std.testing.expect(burin_wasm_etch_state_hash() != h0);
    try std.testing.expect(burin_wasm_etch_drain_dom_patches() >= 128);

    const val = "gpu-60fps";
    try std.testing.expectEqual(@as(i32, 0), burin_wasm_etch_set_value(17, val.ptr, val.len));
    try std.testing.expect(burin_wasm_etch_drain_dom_patches() >= 128);

    const route = "/telemetry";
    try std.testing.expectEqual(@as(i32, 0), burin_wasm_etch_navigate(route.ptr, route.len));
    const n_inst = burin_wasm_etch_island_step(640.0, 360.0, 16_666_667);
    try std.testing.expectEqual(@as(u32, 32), n_inst);
}
