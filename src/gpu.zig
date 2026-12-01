const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const cpu_raster = @import("cpu_raster.zig");
const theme = @import("theme.zig");

pub const MAX_GPU_INSTANCES: u32 = 4096;
pub const MAX_DIRTY_ATLAS_RECTS: u32 = 64;

/// 16-byte uniform block matching `ViewportUniform` in `shaders/uber.wgsl` and `shaders/uber.metal`.
pub const ViewportUniform = extern struct {
    viewport_w: f32,
    viewport_h: f32,
    atlas_w: f32,
    atlas_h: f32,
};

comptime {
    assert(@sizeOf(ViewportUniform) == 16);
}

pub const DirtyAtlasRect = extern struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
};

pub const BackendKind = enum(u8) {
    cpu_reference = 0,
    metal = 1,
    wgpu = 2,
};

/// Batched per-frame GPU upload packet (zero heap allocation after startup).
pub const FrameUpload = struct {
    uniform: ViewportUniform = .{
        .viewport_w = 0,
        .viewport_h = 0,
        .atlas_w = @floatFromInt(atlas_mod.ATLAS_W),
        .atlas_h = @floatFromInt(atlas_mod.ATLAS_H),
    },
    instances: [MAX_GPU_INSTANCES]instance.Instance = @splat(.{}),
    instance_count: u32 = 0,
    dirty_atlas: [MAX_DIRTY_ATLAS_RECTS]DirtyAtlasRect = @splat(.{ .x = 0, .y = 0, .w = 0, .h = 0 }),
    dirty_atlas_count: u32 = 0,
    clear_color: theme.Color = theme.DARK.bg,
    frame_index: u64 = 0,
    image_atlas: ?*const image_atlas_mod.ImageAtlas = null,

    pub fn reset(self: *FrameUpload, width: u32, height: u32, clear: theme.Color, frame_index: u64) void {
        assert(width > 0 and height > 0);
        theme.assertValidColor(clear);
        self.uniform = .{
            .viewport_w = @floatFromInt(width),
            .viewport_h = @floatFromInt(height),
            .atlas_w = @floatFromInt(atlas_mod.ATLAS_W),
            .atlas_h = @floatFromInt(atlas_mod.ATLAS_H),
        };
        self.instance_count = 0;
        self.dirty_atlas_count = 0;
        self.clear_color = clear;
        self.frame_index = frame_index;
        self.image_atlas = null;
    }

    pub fn pushInstances(self: *FrameUpload, src: []const instance.Instance) error{UploadBufferFull}!void {
        if (self.instance_count + src.len > MAX_GPU_INSTANCES) return error.UploadBufferFull;
        for (src) |*inst| {
            inst.assertValid();
            self.instances[self.instance_count] = inst.*;
            self.instance_count += 1;
        }
    }

    pub fn markAtlasDirty(self: *FrameUpload, rect: DirtyAtlasRect) void {
        assert(@as(u32, rect.x) + @as(u32, rect.w) <= atlas_mod.ATLAS_W);
        assert(@as(u32, rect.y) + @as(u32, rect.h) <= atlas_mod.ATLAS_H);
        if (self.dirty_atlas_count < MAX_DIRTY_ATLAS_RECTS) {
            self.dirty_atlas[self.dirty_atlas_count] = rect;
            self.dirty_atlas_count += 1;
        }
    }

    pub fn instanceBytes(self: *const FrameUpload) []const u8 {
        const slice = self.instances[0..self.instance_count];
        return std.mem.sliceAsBytes(slice);
    }

    pub fn uniformBytes(self: *const FrameUpload) *const [16]u8 {
        return std.mem.asBytes(&self.uniform);
    }
};

/// VTable interface for pluggable render backends (CPU oracle, native Metal, wgpu).
pub const RenderBackend = struct {
    kind: BackendKind,
    ctx: *anyopaque,
    submit_fn: *const fn (
        ctx: *anyopaque,
        upload: *const FrameUpload,
        atlas: ?*const atlas_mod.GlyphAtlas,
        out_fb: *cpu_raster.Framebuffer,
    ) void,

    pub fn submit(
        self: RenderBackend,
        upload: *const FrameUpload,
        atlas: ?*const atlas_mod.GlyphAtlas,
        out_fb: *cpu_raster.Framebuffer,
    ) void {
        self.submit_fn(self.ctx, upload, atlas, out_fb);
    }
};

/// Built-in deterministic CPU reference backend implementing `RenderBackend`.
pub const CpuOracleBackend = struct {
    scratch: ?[]u8 = null,

    pub fn backend(self: *CpuOracleBackend) RenderBackend {
        return .{
            .kind = .cpu_reference,
            .ctx = self,
            .submit_fn = submitImpl,
        };
    }

    fn submitImpl(
        ctx: *anyopaque,
        upload: *const FrameUpload,
        atlas: ?*const atlas_mod.GlyphAtlas,
        out_fb: *cpu_raster.Framebuffer,
    ) void {
        const self: *CpuOracleBackend = @ptrCast(@alignCast(ctx));
        cpu_raster.rasterizeWithAtlases(
            out_fb,
            upload.instances[0..upload.instance_count],
            upload.clear_color,
            atlas,
            upload.image_atlas,
            self.scratch,
        );
    }
};

test "gpu frame upload batches instances and submits through RenderBackend vtable" {
    const gpa = std.testing.allocator;
    const upload = try gpa.create(FrameUpload);
    defer gpa.destroy(upload);

    upload.reset(64, 64, theme.DARK.bg, 1);
    const insts = [_]instance.Instance{
        .{
            .rect = .{ 8, 8, 48, 48 },
            .radii = .{ 8, 8, 8, 8 },
            .fill_rgba = theme.DARK.accent,
        },
    };
    try upload.pushInstances(&insts);
    upload.markAtlasDirty(.{ .x = 0, .y = 0, .w = 32, .h = 32 });
    try std.testing.expectEqual(@as(usize, 128), upload.instanceBytes().len);
    try std.testing.expectEqual(@as(u32, 1), upload.dirty_atlas_count);

    const ia = try gpa.create(image_atlas_mod.ImageAtlas);
    defer gpa.destroy(ia);
    ia.reset();
    var img_px: [2 * 2 * 4]u8 = .{
        220, 40, 80, 255,
        220, 40, 80, 255,
        220, 40, 80, 255,
        220, 40, 80, 255,
    };
    const entry = try ia.uploadRgba(2, 2, &img_px);
    upload.image_atlas = ia;
    const img_inst = [_]instance.Instance{.{
        .rect = .{ 2, 2, 4, 4 },
        .radii = .{
            @floatFromInt(entry.x),
            @floatFromInt(entry.y),
            @floatFromInt(entry.x + entry.w),
            @floatFromInt(entry.y + entry.h),
        },
        .fill_rgba = .{ 1, 1, 1, 1 },
        .kind = @backingInt(instance.Kind.image),
    }};
    try upload.pushInstances(&img_inst);

    var pixels: [64 * 64 * 4]u8 = undefined;
    var fb = cpu_raster.Framebuffer.init(64, 64, &pixels);
    var oracle: CpuOracleBackend = .{};
    oracle.backend().submit(upload, null, &fb);
    try std.testing.expect(fb.hash64() != 0);
    const sample_off: usize = (3 * 64 + 3) * 4;
    try std.testing.expectEqual(@as(u8, 220), pixels[sample_off + 0]);

    upload.reset(64, 64, theme.DARK.bg, 2);
    try std.testing.expect(upload.image_atlas == null);
}
