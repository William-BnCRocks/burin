const std = @import("std");
const web_preview = @import("web_preview.zig");

var g_runner: web_preview.PreviewRunner(web_preview.DemoController) = .{};

pub export fn burin_preview_init(width: u32, height: u32) i32 {
    return if (g_runner.init(width, height)) 0 else -1;
}

pub export fn burin_preview_resize(width: u32, height: u32) i32 {
    return if (g_runner.resize(width, height)) 0 else -1;
}

pub export fn burin_preview_render() u32 {
    return g_runner.render();
}

pub export fn burin_preview_pixels_ptr() [*]const u8 {
    return &g_runner.pixels;
}

pub export fn burin_preview_width() u32 {
    return g_runner.width;
}

pub export fn burin_preview_height() u32 {
    return g_runner.height;
}

pub export fn burin_preview_pointer(kind: u32, x: f32, y: f32) i32 {
    const pk: web_preview.PointerEventKind = switch (kind) {
        0 => .move,
        1 => .down,
        2 => .up,
        else => return -1,
    };
    return if (g_runner.pointer(pk, x, y)) 1 else 0;
}

pub export fn burin_preview_scroll(dx: f32, dy: f32) i32 {
    return if (g_runner.scroll(dx, dy)) 1 else 0;
}

pub export fn burin_preview_key(key_code: u32, modifiers: u32) i32 {
    return if (g_runner.key(key_code, modifiers)) 1 else 0;
}

pub export fn burin_preview_tick(dt_ms: u32) i32 {
    return if (g_runner.tick(dt_ms)) 1 else 0;
}

pub export fn burin_preview_cursor() u32 {
    return @backingInt(g_runner.cursor);
}

pub export fn burin_preview_frame_hash() u64 {
    return g_runner.frameHash64();
}

pub export fn burin_preview_instance_count() u32 {
    return g_runner.instance_count;
}

test "wasm_preview_api exports init, failure reset, pointer, tick, and frame hash cleanly" {
    try std.testing.expectEqual(@as(i32, -1), burin_preview_init(48, 540));
    try std.testing.expectEqual(@as(u32, 0), burin_preview_width());
    try std.testing.expectEqual(@as(u32, 0), burin_preview_height());
    try std.testing.expectEqual(@as(u32, 0), burin_preview_instance_count());
    try std.testing.expectEqual(@as(u64, 0), burin_preview_frame_hash());
    try std.testing.expectEqual(@as(u32, 0), burin_preview_render());
    try std.testing.expectEqual(@as(i32, -1), burin_preview_resize(640, 420));

    try std.testing.expectEqual(@as(i32, 0), burin_preview_init(640, 420));
    try std.testing.expectEqual(@as(u32, 640), burin_preview_width());
    try std.testing.expectEqual(@as(u32, 420), burin_preview_height());
    try std.testing.expect(burin_preview_instance_count() > 0);
    const h0 = burin_preview_frame_hash();
    try std.testing.expect(h0 != 0);
    _ = burin_preview_pointer(1, 320.0, 72.0);
    try std.testing.expect(burin_preview_frame_hash() != h0);
    try std.testing.expectEqual(@as(i32, 0), burin_preview_resize(390, 844));
    try std.testing.expectEqual(@as(u32, 390), burin_preview_width());
}
