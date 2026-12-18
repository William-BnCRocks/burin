// Standalone PIC object linked by the NDK. Keep safety checks without a second runtime.
const std = @import("std");
pub const panic = std.debug.FullPanic(trap);
fn trap(_: []const u8, _: ?usize) noreturn {
    @trap();
}

// Integer logical edges shared by the instance emitter and the pixel oracle.
const Layout = extern struct {
    width: u32,
    height: u32,
    left: u32,
    right: u32,
    quad_width: u32,
    top: u32,
    quad_height: u32,
    footer_top: u32,
    footer_height: u32,
};

fn layout(w: u32, h: u32) Layout {
    const inset = @min(w / 2, @max(2, w / 12));
    const quad_width = w / 2 -| (inset + inset / 2);
    // At 70% height the inset stays fixed or halves. Neither puts the
    // footer center inside a stretched copy of the previous bar.
    const bottom = std.math.floorPowerOfTwo(u32, @min(128, h / 4));
    const bar = bottom / 4;
    return .{
        .width = w,
        .height = h,
        .left = inset,
        .right = w - inset - quad_width,
        .quad_width = quad_width,
        .top = h / 5,
        .quad_height = h / 3,
        .footer_top = h - bottom - bar,
        .footer_height = bar,
    };
}

// A surface ACK can precede the first frame at the new size.
export fn atlas_layout(w: u32, h: u32, result: *Layout) void {
    result.* = layout(w, h);
}

const Instance = opaque {};
extern fn atlas_emit(user: *anyopaque, geometry: *const Layout, out: **const Instance, count: *u32) void;

export fn atlas_on_frame(user: *anyopaque, _: u32, width: u32, height: u32, _: f32, _: u64, _: ?[*]u8, out: **const Instance, count: *u32) void {
    const geometry = layout(width, height);
    atlas_emit(user, &geometry, out, count);
}
