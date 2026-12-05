const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const cpu_raster = @import("cpu_raster.zig");
const effect_ir = @import("effect_ir.zig");
const theme = @import("theme.zig");

pub const MAX_GPU_INSTANCES: u32 = 4096;
pub const MAX_DIRTY_ATLAS_RECTS: u32 = 64;
pub const MAX_EFFECTS: usize = effect_ir.MAX_EFFECTS;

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

/// Generic host barrier primitives for bounded z-order effect passes.
/// Host shims implement only `capture_backdrop` (one reusable offscreen scene snapshot)
/// and evaluate `apply_recipe` against the captured backdrop.
pub const EffectPassKind = enum(u8) {
    nop = 0,
    capture_backdrop = 1,
    apply_recipe = 2,
};

/// Bounded z-order anchored effect barrier stored statically in `FrameUpload.effects`.
pub const EffectOp = struct {
    kind: EffectPassKind = .nop,
    z_order: u32 = 0,
    recipe: effect_ir.EffectRecipe = .{},

    pub fn captureBackdrop(z_order: u32) EffectOp {
        return .{
            .kind = .capture_backdrop,
            .z_order = z_order,
            .recipe = .{},
        };
    }

    pub fn applyRecipe(z_order: u32, recipe: effect_ir.EffectRecipe) EffectOp {
        var r = recipe;
        r.z_order = z_order;
        return .{
            .kind = .apply_recipe,
            .z_order = z_order,
            .recipe = r,
        };
    }

    pub fn isValid(self: *const EffectOp) bool {
        return switch (self.kind) {
            .nop, .capture_backdrop => true,
            .apply_recipe => self.recipe.isValid(),
        };
    }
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
    effects: [MAX_EFFECTS]EffectOp = @splat(.{}),
    effect_count: u8 = 0,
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
        self.effect_count = 0;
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

    pub fn pushEffect(self: *FrameUpload, op: EffectOp) error{EffectQueueFull}!void {
        if (self.effect_count >= MAX_EFFECTS) return error.EffectQueueFull;
        assert(op.isValid());
        self.effects[self.effect_count] = op;
        self.effect_count += 1;
    }

    pub fn pushCaptureBackdrop(self: *FrameUpload, z_order: u32) error{EffectQueueFull}!void {
        try self.pushEffect(EffectOp.captureBackdrop(z_order));
    }

    pub fn pushEffectRecipe(self: *FrameUpload, z_order: u32, recipe: effect_ir.EffectRecipe) error{EffectQueueFull}!void {
        try self.pushEffect(EffectOp.applyRecipe(z_order, recipe));
    }

    pub fn activeEffects(self: *const FrameUpload) []const EffectOp {
        assert(self.effect_count <= MAX_EFFECTS);
        return self.effects[0..self.effect_count];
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
    /// Optional dedicated RGBA8 backdrop snapshot buffer for `FrameUpload.effects`.
    /// Falls back to `scratch` when null.
    backdrop_scratch: ?[]u8 = null,

    pub fn backend(self: *CpuOracleBackend) RenderBackend {
        return .{
            .kind = .cpu_reference,
            .ctx = self,
            .submit_fn = submitImpl,
        };
    }

    fn drawInstanceBand(
        self: *const CpuOracleBackend,
        out_fb: *cpu_raster.Framebuffer,
        instances: []const instance.Instance,
        atlas: ?*const atlas_mod.GlyphAtlas,
        image_atlas: ?*const image_atlas_mod.ImageAtlas,
        min_z_exclusive: ?u32,
        max_z_inclusive: ?u32,
    ) void {
        var i: usize = 0;
        while (i < instances.len) {
            const z = instances[i].z_order;
            const above_min = if (min_z_exclusive) |lo| z > lo else true;
            const below_max = if (max_z_inclusive) |hi| z <= hi else true;
            if (!above_min or !below_max) {
                i += 1;
                continue;
            }
            const start = i;
            i += 1;
            while (i < instances.len) : (i += 1) {
                const nz = instances[i].z_order;
                const n_above = if (min_z_exclusive) |lo| nz > lo else true;
                const n_below = if (max_z_inclusive) |hi| nz <= hi else true;
                if (!n_above or !n_below) break;
            }
            cpu_raster.rasterizeOverlayWithAtlases(
                out_fb,
                instances[start..i],
                atlas,
                image_atlas,
                self.scratch,
            );
        }
    }

    fn submitWithEffects(
        self: *const CpuOracleBackend,
        upload: *const FrameUpload,
        atlas: ?*const atlas_mod.GlyphAtlas,
        out_fb: *cpu_raster.Framebuffer,
    ) void {
        const effects = upload.activeEffects();
        const instances = upload.instances[0..upload.instance_count];
        out_fb.clear(upload.clear_color);

        // Stable insertion sort of effect indices by `z_order` (bounded to MAX_EFFECTS = 16).
        var order: [MAX_EFFECTS]u8 = undefined;
        var idx: usize = 0;
        while (idx < effects.len) : (idx += 1) {
            order[idx] = @intCast(idx);
        }
        var i: usize = 1;
        while (i < effects.len) : (i += 1) {
            const key = order[i];
            const key_z = effects[key].z_order;
            var j: usize = i;
            while (j > 0 and effects[order[j - 1]].z_order > key_z) : (j -= 1) {
                order[j] = order[j - 1];
            }
            order[j] = key;
        }

        const backdrop_buf = self.backdrop_scratch orelse self.scratch;
        if (backdrop_buf) |bp| {
            assert(bp.len >= out_fb.pixels.len);
        }
        var has_backdrop = false;
        var prev_z: ?u32 = null;

        var cursor: usize = 0;
        while (cursor < effects.len) {
            const cur_z = effects[order[cursor]].z_order;
            self.drawInstanceBand(out_fb, instances, atlas, upload.image_atlas, prev_z, cur_z);

            while (cursor < effects.len and effects[order[cursor]].z_order == cur_z) : (cursor += 1) {
                const op = &effects[order[cursor]];
                switch (op.kind) {
                    .nop => {},
                    .capture_backdrop => {
                        if (backdrop_buf) |bp| {
                            @memcpy(bp[0..out_fb.pixels.len], out_fb.pixels);
                            has_backdrop = true;
                        }
                    },
                    .apply_recipe => {
                        if (backdrop_buf) |bp| {
                            if (!has_backdrop) {
                                @memcpy(bp[0..out_fb.pixels.len], out_fb.pixels);
                                has_backdrop = true;
                            }
                            const snap_fb = cpu_raster.Framebuffer.initScaled(
                                out_fb.width,
                                out_fb.height,
                                out_fb.scale_factor,
                                bp[0..out_fb.pixels.len],
                            );
                            effect_ir.evalCpu(&op.recipe, &snap_fb, out_fb);
                        } else {
                            effect_ir.evalCpu(&op.recipe, out_fb, out_fb);
                        }
                    },
                }
            }
            prev_z = cur_z;
        }

        // Render any instances strictly above the final effect barrier.
        self.drawInstanceBand(out_fb, instances, atlas, upload.image_atlas, prev_z, null);
    }

    fn submitImpl(
        ctx: *anyopaque,
        upload: *const FrameUpload,
        atlas: ?*const atlas_mod.GlyphAtlas,
        out_fb: *cpu_raster.Framebuffer,
    ) void {
        const self: *CpuOracleBackend = @ptrCast(@alignCast(ctx));
        if (upload.effect_count == 0) {
            cpu_raster.rasterizeWithAtlases(
                out_fb,
                upload.instances[0..upload.instance_count],
                upload.clear_color,
                atlas,
                upload.image_atlas,
                self.scratch,
            );
            return;
        }
        self.submitWithEffects(upload, atlas, out_fb);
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
    try std.testing.expectEqual(@as(u8, 0), upload.effect_count);
}

test "gpu FrameUpload executes z-order EffectPass barriers deterministically via CpuOracleBackend" {
    const gpa = std.testing.allocator;
    const upload = try gpa.create(FrameUpload);
    defer gpa.destroy(upload);

    const w: u32 = 64;
    const h: u32 = 64;
    const byte_len: usize = w * h * 4;
    const pixels_a = try gpa.alloc(u8, byte_len);
    defer gpa.free(pixels_a);
    const pixels_b = try gpa.alloc(u8, byte_len);
    defer gpa.free(pixels_b);
    const scratch = try gpa.alloc(u8, byte_len);
    defer gpa.free(scratch);

    upload.reset(w, h, .{ 0.05, 0.08, 0.14, 1.0 }, 1);
    const insts = [_]instance.Instance{
        // Background bar at z=10
        .{
            .rect = .{ 4, 4, 56, 24 },
            .fill_rgba = .{ 0.9, 0.25, 0.2, 1.0 },
            .z_order = 10,
        },
        // Crisp foreground badge at z=30 (strictly above z=20 glass barrier)
        .{
            .rect = .{ 24, 24, 16, 16 },
            .fill_rgba = .{ 0.0, 1.0, 0.0, 1.0 },
            .z_order = 30,
        },
    };
    try upload.pushInstances(&insts);

    const glass = effect_ir.EffectRecipe.backdropBlurRefract(
        .{ 8, 8, 48, 48 },
        8.0,
        2.0,
        3.0,
        1.0,
        .{ 0.8, 0.9, 1.0, 0.2 },
        0.25,
    );
    try upload.pushCaptureBackdrop(20);
    try upload.pushEffectRecipe(20, glass);

    var fb_a = cpu_raster.Framebuffer.init(w, h, pixels_a);
    var fb_b = cpu_raster.Framebuffer.init(w, h, pixels_b);
    var oracle: CpuOracleBackend = .{ .backdrop_scratch = scratch };
    oracle.backend().submit(upload, null, &fb_a);
    oracle.backend().submit(upload, null, &fb_b);

    try std.testing.expectEqual(fb_a.hash64(), fb_b.hash64());

    // Foreground badge at (32, 32) must remain pure green because z=30 renders after z=20 glass.
    const fg_off: usize = (32 * w + 32) * 4;
    try std.testing.expectEqual(@as(u8, 0), pixels_a[fg_off + 0]);
    try std.testing.expectEqual(@as(u8, 255), pixels_a[fg_off + 1]);
    try std.testing.expectEqual(@as(u8, 0), pixels_a[fg_off + 2]);

    // Enforce bounded MAX_EFFECTS queue limit.
    while (upload.effect_count < MAX_EFFECTS) {
        try upload.pushCaptureBackdrop(50);
    }
    try std.testing.expectError(error.EffectQueueFull, upload.pushCaptureBackdrop(50));

    upload.reset(w, h, theme.DARK.bg, 2);
    try std.testing.expectEqual(@as(u8, 0), upload.effect_count);
}
