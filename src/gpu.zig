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

    /// Returns true if all currently enqueued instances have non-decreasing `z_order`.
    pub fn hasMonotonicZOrder(self: *const FrameUpload) bool {
        if (self.instance_count > MAX_GPU_INSTANCES) return false;
        const count: usize = self.instance_count;
        if (count <= 1) return true;
        var prev_z = self.instances[0].z_order;
        var i: usize = 1;
        while (i < count) : (i += 1) {
            const z = self.instances[i].z_order;
            if (z < prev_z) return false;
            prev_z = z;
        }
        return true;
    }

    /// Appends `src` instances to the frame upload. Effect-free frames may append independent
    /// draw lists without monotonic `z_order` constraints.
    pub fn pushInstances(self: *FrameUpload, src: []const instance.Instance) error{UploadBufferFull}!void {
        if (self.instance_count + src.len > MAX_GPU_INSTANCES) return error.UploadBufferFull;
        for (src) |*inst| {
            inst.assertValid();
            self.instances[self.instance_count] = inst.*;
            self.instance_count += 1;
        }
    }

    /// Appends `src` instances while enforcing non-decreasing `z_order` across the frame
    /// atomically (required when z-order effect barriers are active).
    pub fn pushInstancesForEffects(self: *FrameUpload, src: []const instance.Instance) error{ UploadBufferFull, NonMonotonicZOrder }!void {
        if (self.instance_count + src.len > MAX_GPU_INSTANCES) return error.UploadBufferFull;
        if (!self.hasMonotonicZOrder()) return error.NonMonotonicZOrder;
        var prev_z: u32 = if (self.instance_count > 0) self.instances[self.instance_count - 1].z_order else 0;
        for (src) |*inst| {
            if (inst.z_order < prev_z) return error.NonMonotonicZOrder;
            prev_z = inst.z_order;
        }
        for (src) |*inst| {
            inst.assertValid();
            self.instances[self.instance_count] = inst.*;
            self.instance_count += 1;
        }
    }

    pub fn pushEffect(self: *FrameUpload, op: EffectOp) error{ EffectQueueFull, InvalidEffect, NonMonotonicZOrder }!void {
        if (!op.isValid()) return error.InvalidEffect;
        if (!self.hasMonotonicZOrder()) return error.NonMonotonicZOrder;
        if (self.effect_count >= MAX_EFFECTS) return error.EffectQueueFull;
        self.effects[self.effect_count] = op;
        self.effect_count += 1;
    }

    pub fn pushCaptureBackdrop(self: *FrameUpload, z_order: u32) error{ EffectQueueFull, NonMonotonicZOrder }!void {
        self.pushEffect(EffectOp.captureBackdrop(z_order)) catch |err| switch (err) {
            error.EffectQueueFull => return error.EffectQueueFull,
            error.NonMonotonicZOrder => return error.NonMonotonicZOrder,
            error.InvalidEffect => unreachable,
        };
    }

    pub fn pushEffectRecipe(self: *FrameUpload, z_order: u32, recipe: effect_ir.EffectRecipe) error{ EffectQueueFull, InvalidEffect, NonMonotonicZOrder }!void {
        try self.pushEffect(EffectOp.applyRecipe(z_order, recipe));
    }

    /// Validates that active effect barriers are valid and compatible with the frame's instance z-order.
    pub fn validateEffects(self: *const FrameUpload) error{ InvalidEffect, NonMonotonicZOrder }!void {
        if (self.effect_count == 0) return;
        if (!self.hasMonotonicZOrder()) return error.NonMonotonicZOrder;
        for (self.activeEffects()) |*op| {
            if (!op.isValid()) return error.InvalidEffect;
        }
    }

    pub fn activeEffects(self: *const FrameUpload) []const EffectOp {
        if (self.effect_count > MAX_EFFECTS) @panic("FrameUpload.effect_count exceeds MAX_EFFECTS");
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

fn slicesOverlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const a_start = @intFromPtr(a.ptr);
    const a_end = a_start + a.len;
    const b_start = @intFromPtr(b.ptr);
    const b_end = b_start + b.len;
    return a_start < b_end and b_start < a_end;
}

/// Built-in deterministic CPU reference backend implementing `RenderBackend`.
pub const CpuOracleBackend = struct {
    scratch: ?[]u8 = null,
    /// Dedicated RGBA8 backdrop snapshot buffer required when `FrameUpload.effects` contains
    /// `.capture_backdrop` or `.apply_recipe` passes. Must not alias `scratch` or `out_fb.pixels`
    /// and must be at least `out_fb.pixels.len` bytes.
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
        if (upload.instance_count > MAX_GPU_INSTANCES) {
            @panic("FrameUpload.instance_count exceeds MAX_GPU_INSTANCES");
        }
        if (!upload.hasMonotonicZOrder()) {
            @panic("CpuOracleBackend effect barriers require monotonic instance z_order");
        }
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

        var needs_backdrop = false;
        for (effects) |*op| {
            if (op.kind == .capture_backdrop or op.kind == .apply_recipe) {
                needs_backdrop = true;
                break;
            }
        }
        const backdrop_buf: ?[]u8 = if (needs_backdrop) blk: {
            const bp = self.backdrop_scratch orelse @panic("CpuOracleBackend requires dedicated backdrop_scratch for effect passes");
            if (bp.len < out_fb.pixels.len) @panic("CpuOracleBackend backdrop_scratch is smaller than out_fb.pixels");
            if (slicesOverlap(bp, out_fb.pixels)) @panic("CpuOracleBackend backdrop_scratch overlaps out_fb.pixels");
            if (self.scratch) |sc| {
                if (slicesOverlap(bp, sc)) @panic("CpuOracleBackend backdrop_scratch overlaps scratch");
            }
            break :blk bp;
        } else null;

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
                        const bp = backdrop_buf.?;
                        @memcpy(bp[0..out_fb.pixels.len], out_fb.pixels);
                        has_backdrop = true;
                    },
                    .apply_recipe => {
                        const bp = backdrop_buf.?;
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

pub const DeviceLossKind = enum(u8) {
    none = 0,
    dxgi_device_removed = 1,
    vk_out_of_date = 2,
    metal_context_lost = 3,
    webgl_context_lost = 4,
};

pub const SubmitError = error{
    DeviceLost,
    SurfaceOutOfDate,
};

pub const RecoveryError = SubmitError || error{
    RebuildFailed,
    RebuildRequired,
    RetryLimitExceeded,
};

pub const BackendResetState = struct {
    epoch: u64 = 0,
    resets_completed: u32 = 0,
    last_loss_kind: DeviceLossKind = .none,
    surface_width: u32 = 0,
    surface_height: u32 = 0,
    atlas_invalidated: bool = false,
    backdrop_invalidated: bool = false,

    pub fn recordLoss(self: *BackendResetState, kind: DeviceLossKind) void {
        std.debug.assert(kind != .none);
        self.last_loss_kind = kind;
        self.atlas_invalidated = true;
        self.backdrop_invalidated = true;
    }

    pub fn completeReset(self: *BackendResetState, width: u32, height: u32) void {
        self.epoch += 1;
        self.resets_completed += 1;
        self.surface_width = width;
        self.surface_height = height;
        self.atlas_invalidated = false;
        self.backdrop_invalidated = false;
    }
};

pub const ResettableBackend = struct {
    render: RenderBackend,
    submit_fallible_fn: *const fn (
        ctx: *anyopaque,
        upload: *const FrameUpload,
        atlas: ?*const atlas_mod.GlyphAtlas,
        out_fb: *cpu_raster.Framebuffer,
    ) SubmitError!void,
    reset_fn: *const fn (
        ctx: *anyopaque,
        width: u32,
        height: u32,
        atlas: ?*atlas_mod.GlyphAtlas,
        image_atlas: ?*image_atlas_mod.ImageAtlas,
    ) void,

    pub fn submitChecked(
        self: ResettableBackend,
        upload: *const FrameUpload,
        atlas: ?*const atlas_mod.GlyphAtlas,
        out_fb: *cpu_raster.Framebuffer,
    ) SubmitError!void {
        return self.submit_fallible_fn(self.render.ctx, upload, atlas, out_fb);
    }

    pub fn reset(
        self: ResettableBackend,
        width: u32,
        height: u32,
        atlas: ?*atlas_mod.GlyphAtlas,
        image_atlas: ?*image_atlas_mod.ImageAtlas,
    ) void {
        self.reset_fn(self.render.ctx, width, height, atlas, image_atlas);
    }

    pub const MAX_RECOVERY_RETRIES: u32 = 8;

    pub fn submitWithRecovery(
        self: ResettableBackend,
        upload: *const FrameUpload,
        atlas: ?*atlas_mod.GlyphAtlas,
        image_atlas: ?*image_atlas_mod.ImageAtlas,
        out_fb: *cpu_raster.Framebuffer,
        max_retries: u32,
        rebuild_ctx: ?*anyopaque,
        rebuild_fn: ?*const fn (ctx: ?*anyopaque, atlas: ?*atlas_mod.GlyphAtlas, image_atlas: ?*image_atlas_mod.ImageAtlas) RecoveryError!void,
    ) RecoveryError!u32 {
        if (max_retries > MAX_RECOVERY_RETRIES) return error.RetryLimitExceeded;
        if ((atlas != null or image_atlas != null) and rebuild_fn == null) return error.RebuildRequired;
        var attempt: u32 = 0;
        while (attempt <= max_retries) : (attempt += 1) {
            if (self.submitChecked(upload, atlas, out_fb)) |_| {
                return attempt;
            } else |err| {
                if (attempt >= max_retries) return err;
                self.reset(out_fb.width, out_fb.height, atlas, image_atlas);
                if (rebuild_fn) |rf| {
                    try rf(rebuild_ctx, atlas, image_atlas);
                }
            }
        }
        unreachable;
    }
};

pub const FaultableOracleBackend = struct {
    oracle: CpuOracleBackend = .{},
    reset_state: BackendResetState = .{},
    armed_loss: DeviceLossKind = .none,
    armed_remaining: u32 = 0,

    pub fn armLoss(self: *FaultableOracleBackend, kind: DeviceLossKind, count: u32) void {
        std.debug.assert(kind != .none and count > 0);
        self.armed_loss = kind;
        self.armed_remaining = count;
    }

    pub fn resettable(self: *FaultableOracleBackend) ResettableBackend {
        return .{
            .render = .{
                .kind = .cpu_reference,
                .ctx = self,
                .submit_fn = submitInfallibleImpl,
            },
            .submit_fallible_fn = submitFallibleImpl,
            .reset_fn = resetImpl,
        };
    }

    fn submitInfallibleImpl(
        ctx: *anyopaque,
        upload: *const FrameUpload,
        atlas: ?*const atlas_mod.GlyphAtlas,
        out_fb: *cpu_raster.Framebuffer,
    ) void {
        const self: *FaultableOracleBackend = @ptrCast(@alignCast(ctx));
        self.oracle.backend().submit(upload, atlas, out_fb);
    }

    fn lossKindToSubmitError(kind: DeviceLossKind) SubmitError {
        return switch (kind) {
            .vk_out_of_date => error.SurfaceOutOfDate,
            .dxgi_device_removed, .metal_context_lost, .webgl_context_lost => error.DeviceLost,
            .none => error.DeviceLost,
        };
    }

    fn submitFallibleImpl(
        ctx: *anyopaque,
        upload: *const FrameUpload,
        atlas: ?*const atlas_mod.GlyphAtlas,
        out_fb: *cpu_raster.Framebuffer,
    ) SubmitError!void {
        const self: *FaultableOracleBackend = @ptrCast(@alignCast(ctx));
        if (self.reset_state.atlas_invalidated or self.reset_state.backdrop_invalidated) {
            if (self.oracle.backdrop_scratch) |bp| {
                @memset(bp, 0xCC);
            }
            @memset(out_fb.pixels, 0);
            return lossKindToSubmitError(self.reset_state.last_loss_kind);
        }
        if (self.armed_remaining > 0 and self.armed_loss != .none) {
            const kind = self.armed_loss;
            self.armed_remaining -= 1;
            if (self.armed_remaining == 0) {
                self.armed_loss = .none;
            }
            self.reset_state.recordLoss(kind);
            if (self.oracle.backdrop_scratch) |bp| {
                @memset(bp, 0xCC);
            }
            @memset(out_fb.pixels, 0);
            return lossKindToSubmitError(kind);
        }
        self.oracle.backend().submit(upload, atlas, out_fb);
    }

    fn resetImpl(
        ctx: *anyopaque,
        width: u32,
        height: u32,
        atlas: ?*atlas_mod.GlyphAtlas,
        image_atlas: ?*image_atlas_mod.ImageAtlas,
    ) void {
        const self: *FaultableOracleBackend = @ptrCast(@alignCast(ctx));
        if (self.oracle.backdrop_scratch) |bp| {
            @memset(bp, 0);
        }
        if (self.oracle.scratch) |sc| {
            @memset(sc, 0);
        }
        if (atlas) |ga| {
            ga.clearShelf();
        }
        if (image_atlas) |ia| {
            ia.reset();
        }
        self.reset_state.completeReset(width, height);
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
    const pixels_no_glass = try gpa.alloc(u8, byte_len);
    defer gpa.free(pixels_no_glass);
    const pixels_a = try gpa.alloc(u8, byte_len);
    defer gpa.free(pixels_a);
    const pixels_b = try gpa.alloc(u8, byte_len);
    defer gpa.free(pixels_b);
    const scratch = try gpa.alloc(u8, byte_len);
    defer gpa.free(scratch);
    const backdrop_scratch = try gpa.alloc(u8, byte_len);
    defer gpa.free(backdrop_scratch);

    upload.reset(w, h, .{ 0.05, 0.08, 0.14, 1.0 }, 1);
    const insts = [_]instance.Instance{
        // Background bar at z=10
        .{
            .rect = .{ 4, 4, 56, 24 },
            .fill_rgba = .{ 0.9, 0.25, 0.2, 1.0 },
            .z_order = 10,
        },
        // Frosted glass backdrop_blur instance at z=15 using `scratch` (must not corrupt `backdrop_scratch`)
        .{
            .rect = .{ 4, 32, 24, 16 },
            .fill_rgba = .{ 0.2, 0.4, 0.8, 0.3 },
            .kind = @backingInt(instance.Kind.backdrop_blur),
            .shadow_blur = 2.0,
            .z_order = 15,
        },
        // Crisp foreground badge at z=30 (strictly above z=20 glass barrier)
        .{
            .rect = .{ 24, 24, 16, 16 },
            .fill_rgba = .{ 0.0, 1.0, 0.0, 1.0 },
            .z_order = 30,
        },
    };
    try upload.pushInstances(&insts);

    var fb_no_glass = cpu_raster.Framebuffer.init(w, h, pixels_no_glass);
    var fb_a = cpu_raster.Framebuffer.init(w, h, pixels_a);
    var fb_b = cpu_raster.Framebuffer.init(w, h, pixels_b);
    var oracle: CpuOracleBackend = .{ .scratch = scratch, .backdrop_scratch = backdrop_scratch };

    // Baseline without glass pass.
    oracle.backend().submit(upload, null, &fb_no_glass);

    const glass = try effect_ir.EffectRecipe.backdropBlurRefract(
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

    oracle.backend().submit(upload, null, &fb_a);
    oracle.backend().submit(upload, null, &fb_b);

    try std.testing.expectEqual(fb_a.hash64(), fb_b.hash64());
    try std.testing.expect(fb_a.hash64() != fb_no_glass.hash64());

    // Interior glass pixel (16, 16) away from foreground badge must differ from no-glass baseline.
    const glass_off: usize = (16 * w + 16) * 4;
    try std.testing.expect(!std.mem.eql(u8, pixels_a[glass_off .. glass_off + 4], pixels_no_glass[glass_off .. glass_off + 4]));

    // Exterior pixel (2, 2) outside glass region [8..56, 8..56] must remain unchanged.
    const ext_off: usize = (2 * w + 2) * 4;
    try std.testing.expectEqualSlices(u8, pixels_no_glass[ext_off .. ext_off + 4], pixels_a[ext_off .. ext_off + 4]);

    // Foreground badge at (32, 32) must remain pure green because z=30 renders after z=20 glass.
    const fg_off: usize = (32 * w + 32) * 4;
    try std.testing.expectEqual(@as(u8, 0), pixels_a[fg_off + 0]);
    try std.testing.expectEqual(@as(u8, 255), pixels_a[fg_off + 1]);
    try std.testing.expectEqual(@as(u8, 0), pixels_a[fg_off + 2]);

    // Reject invalid recipes without panicking.
    const bad_recipe: effect_ir.EffectRecipe = .{ .region = .{ std.math.nan(f32), 0, 16, 16 } };
    try std.testing.expectError(error.InvalidEffect, upload.pushEffectRecipe(25, bad_recipe));

    // Enforce bounded MAX_EFFECTS queue limit.
    while (upload.effect_count < MAX_EFFECTS) {
        try upload.pushCaptureBackdrop(50);
    }
    try std.testing.expectError(error.EffectQueueFull, upload.pushCaptureBackdrop(50));

    upload.reset(w, h, theme.DARK.bg, 2);
    try std.testing.expectEqual(@as(u8, 0), upload.effect_count);
}

test "gpu FrameUpload allows independent draw lists on effect-free frames and rejects non-monotonic z_order when effects are active" {
    const gpa = std.testing.allocator;
    const upload = try gpa.create(FrameUpload);
    defer gpa.destroy(upload);

    upload.reset(32, 32, theme.DARK.bg, 1);

    // 1. Effect-free frame: appending independent draw lists (e.g. second list starting z_order at 0)
    // must succeed with the original error{UploadBufferFull}!void signature.
    const list_a = [_]instance.Instance{
        .{ .rect = .{ 4, 4, 16, 16 }, .fill_rgba = .{ 1, 0, 0, 1 }, .z_order = 10 },
        .{ .rect = .{ 4, 4, 16, 16 }, .fill_rgba = .{ 0, 0, 1, 1 }, .z_order = 30 },
    };
    const list_b = [_]instance.Instance{
        .{ .rect = .{ 4, 4, 16, 16 }, .fill_rgba = .{ 0, 1, 0, 1 }, .z_order = 0 },
    };
    const push_fn: *const fn (*FrameUpload, []const instance.Instance) error{UploadBufferFull}!void = FrameUpload.pushInstances;
    try push_fn(upload, &list_a);
    try push_fn(upload, &list_b);
    try std.testing.expectEqual(@as(u32, 3), upload.instance_count);
    try std.testing.expect(!upload.hasMonotonicZOrder());

    // 2. Instances-then-effect order: pushing an effect onto non-monotonic instances must fail atomically.
    try std.testing.expectError(error.NonMonotonicZOrder, upload.pushCaptureBackdrop(20));
    try std.testing.expectError(error.NonMonotonicZOrder, upload.pushEffect(.{ .kind = .nop, .z_order = 20 }));
    try std.testing.expectEqual(@as(u8, 0), upload.effect_count);

    // Effect-free submit still succeeds and paints list_b last (green).
    var pix_free: [32 * 32 * 4]u8 = undefined;
    var fb_free = cpu_raster.Framebuffer.init(32, 32, &pix_free);
    var oracle: CpuOracleBackend = .{};
    oracle.backend().submit(upload, null, &fb_free);
    const sample_off: usize = (8 * 32 + 8) * 4;
    try std.testing.expectEqual(@as(u8, 255), pix_free[sample_off + 1]);

    // 3. Effect-then-instances order: effect-aware push rejects non-monotonic batches atomically,
    // and validateEffects catches non-monotonic instances pushed via pushInstances after an effect.
    upload.reset(32, 32, theme.DARK.bg, 2);
    try upload.pushEffect(.{ .kind = .nop, .z_order = 20 });
    const bad_batch = [_]instance.Instance{
        .{ .rect = .{ 4, 4, 16, 16 }, .fill_rgba = .{ 1, 0, 0, 1 }, .z_order = 30 },
        .{ .rect = .{ 4, 4, 16, 16 }, .fill_rgba = .{ 0, 0, 1, 1 }, .z_order = 10 },
    };
    try std.testing.expectError(error.NonMonotonicZOrder, upload.pushInstancesForEffects(&bad_batch));
    try std.testing.expectEqual(@as(u32, 0), upload.instance_count);

    try upload.pushInstancesForEffects(&list_a);
    try std.testing.expectEqual(@as(u32, 2), upload.instance_count);
    try std.testing.expectError(error.NonMonotonicZOrder, upload.pushInstancesForEffects(&list_b));
    try std.testing.expectEqual(@as(u32, 2), upload.instance_count);
    try upload.validateEffects();

    // Paint order with no effects matches paint order with a `.nop` effect barrier at z=20.
    var pix_no_fx: [32 * 32 * 4]u8 = undefined;
    var pix_nop_fx: [32 * 32 * 4]u8 = undefined;
    var fb_no_fx = cpu_raster.Framebuffer.init(32, 32, &pix_no_fx);
    var fb_nop_fx = cpu_raster.Framebuffer.init(32, 32, &pix_nop_fx);
    oracle.backend().submit(upload, null, &fb_nop_fx);

    upload.effect_count = 0;
    oracle.backend().submit(upload, null, &fb_no_fx);
    try std.testing.expectEqual(fb_no_fx.hash64(), fb_nop_fx.hash64());

    // Pushing non-monotonic instances after an effect via pushInstances is caught by validateEffects.
    try upload.pushEffect(.{ .kind = .nop, .z_order = 20 });
    try upload.pushInstances(&list_b);
    try std.testing.expectError(error.NonMonotonicZOrder, upload.validateEffects());
}

test "FaultableOracleBackend recovers from device loss during active EffectPass backdrop capture" {
    const gpa = std.testing.allocator;
    const upload = try gpa.create(FrameUpload);
    defer gpa.destroy(upload);

    const w: u32 = 32;
    const h: u32 = 32;
    const px_len: usize = @as(usize, w) * @as(usize, h) * 4;
    const pix_pristine = try gpa.alloc(u8, px_len);
    defer gpa.free(pix_pristine);
    const pix_victim = try gpa.alloc(u8, px_len);
    defer gpa.free(pix_victim);
    const backdrop_pristine = try gpa.alloc(u8, px_len);
    defer gpa.free(backdrop_pristine);
    const backdrop_victim = try gpa.alloc(u8, px_len);
    defer gpa.free(backdrop_victim);

    upload.reset(w, h, theme.DARK.bg, 1);
    const bg_rect = [_]instance.Instance{
        .{
            .rect = .{ 2, 2, 28, 28 },
            .radii = .{ 4, 4, 4, 4 },
            .fill_rgba = .{ 0.15, 0.35, 0.75, 1.0 },
            .z_order = 1,
        },
    };
    const fg_rect = [_]instance.Instance{
        .{
            .rect = .{ 8, 8, 16, 16 },
            .radii = .{ 4, 4, 4, 4 },
            .fill_rgba = .{ 0.9, 0.3, 0.2, 0.85 },
            .z_order = 3,
        },
    };
    const recipe = try effect_ir.EffectRecipe.backdropBlurRefract(
        .{ 6, 6, 20, 20 },
        4.0,
        2.0,
        1.0,
        0.5,
        .{ 0.1, 0.2, 0.4, 0.25 },
        0.3,
    );
    try upload.pushInstancesForEffects(&bg_rect);
    try upload.pushCaptureBackdrop(2);
    try upload.pushEffect(EffectOp.applyRecipe(2, recipe));
    try upload.pushInstancesForEffects(&fg_rect);

    var fb_pristine = cpu_raster.Framebuffer.init(w, h, pix_pristine);
    var pristine_oracle: CpuOracleBackend = .{ .backdrop_scratch = backdrop_pristine };
    pristine_oracle.backend().submit(upload, null, &fb_pristine);

    var fb_victim = cpu_raster.Framebuffer.init(w, h, pix_victim);
    var faultable: FaultableOracleBackend = .{
        .oracle = .{ .backdrop_scratch = backdrop_victim },
    };
    faultable.armLoss(.webgl_context_lost, 2);

    const retries = try faultable.resettable().submitWithRecovery(upload, null, null, &fb_victim, 4, null, null);
    try std.testing.expectEqual(@as(u32, 2), retries);
    try std.testing.expectEqual(@as(u64, 2), faultable.reset_state.epoch);
    try std.testing.expectEqual(@as(u32, 2), faultable.reset_state.resets_completed);
    try std.testing.expectEqual(DeviceLossKind.webgl_context_lost, faultable.reset_state.last_loss_kind);
    try std.testing.expect(!faultable.reset_state.atlas_invalidated);
    try std.testing.expect(!faultable.reset_state.backdrop_invalidated);
    try std.testing.expectEqual(fb_pristine.hash64(), fb_victim.hash64());
}

test "ResettableBackend returns error when recovery retries are exhausted" {
    const gpa = std.testing.allocator;
    const upload = try gpa.create(FrameUpload);
    defer gpa.destroy(upload);
    upload.reset(16, 16, theme.DARK.bg, 1);

    var pix: [16 * 16 * 4]u8 = @splat(0);
    var fb = cpu_raster.Framebuffer.init(16, 16, &pix);
    var faultable: FaultableOracleBackend = .{};
    faultable.armLoss(.dxgi_device_removed, 4);

    try std.testing.expectError(
        error.DeviceLost,
        faultable.resettable().submitWithRecovery(upload, null, null, &fb, 2, null, null),
    );
    try std.testing.expectEqual(@as(u32, 2), faultable.reset_state.resets_completed);
    try std.testing.expect(faultable.reset_state.atlas_invalidated);

    faultable.reset_state.completeReset(0, 0);
    try std.testing.expectEqual(@as(u32, 0), faultable.reset_state.surface_width);
    try std.testing.expectEqual(@as(u32, 0), faultable.reset_state.surface_height);
}

test "ResettableBackend rejects retry counts above MAX_RECOVERY_RETRIES and missing atlas rebuild_fn" {
    const gpa = std.testing.allocator;
    const upload = try gpa.create(FrameUpload);
    defer gpa.destroy(upload);
    upload.reset(16, 16, theme.DARK.bg, 1);

    const ia = try gpa.create(image_atlas_mod.ImageAtlas);
    defer gpa.destroy(ia);
    ia.reset();
    var red_px: [2 * 2 * 4]u8 = .{
        255, 0, 0, 255,
        255, 0, 0, 255,
        255, 0, 0, 255,
        255, 0, 0, 255,
    };
    _ = try ia.uploadRgba(2, 2, &red_px);

    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.initInPlace();

    var pix: [16 * 16 * 4]u8 = @splat(0);
    var fb = cpu_raster.Framebuffer.init(16, 16, &pix);
    var faultable: FaultableOracleBackend = .{};
    faultable.armLoss(.dxgi_device_removed, 1);

    var over_limit: u32 = ResettableBackend.MAX_RECOVERY_RETRIES + 1;
    _ = &over_limit;
    try std.testing.expectError(
        error.RetryLimitExceeded,
        faultable.resettable().submitWithRecovery(upload, null, null, &fb, over_limit, null, null),
    );
    try std.testing.expectEqual(@as(u32, 0), faultable.reset_state.resets_completed);
    try std.testing.expectEqual(@as(u32, 1), faultable.armed_remaining);

    try std.testing.expectError(
        error.RebuildRequired,
        faultable.resettable().submitWithRecovery(upload, null, ia, &fb, 2, null, null),
    );
    try std.testing.expectError(
        error.RebuildRequired,
        faultable.resettable().submitWithRecovery(upload, ga, null, &fb, 2, null, null),
    );
    try std.testing.expectEqual(@as(u32, 0), faultable.reset_state.resets_completed);
    try std.testing.expectEqual(@as(u32, 1), faultable.armed_remaining);
}

test "FaultableOracleBackend keeps failing checked submits until unreset loss is cleared" {
    const gpa = std.testing.allocator;
    const upload = try gpa.create(FrameUpload);
    defer gpa.destroy(upload);
    upload.reset(16, 16, theme.DARK.bg, 1);

    var pix: [16 * 16 * 4]u8 = @splat(0);
    var fb = cpu_raster.Framebuffer.init(16, 16, &pix);
    var faultable: FaultableOracleBackend = .{};
    faultable.armLoss(.vk_out_of_date, 1);

    try std.testing.expectError(
        error.SurfaceOutOfDate,
        faultable.resettable().submitWithRecovery(upload, null, null, &fb, 0, null, null),
    );
    try std.testing.expectEqual(@as(u32, 0), faultable.armed_remaining);
    try std.testing.expectEqual(@as(u64, 0), faultable.reset_state.epoch);
    try std.testing.expect(faultable.reset_state.atlas_invalidated);
    try std.testing.expect(faultable.reset_state.backdrop_invalidated);

    try std.testing.expectError(
        error.SurfaceOutOfDate,
        faultable.resettable().submitChecked(upload, null, &fb),
    );

    const retries = try faultable.resettable().submitWithRecovery(upload, null, null, &fb, 1, null, null);
    try std.testing.expectEqual(@as(u32, 1), retries);
    try std.testing.expectEqual(@as(u64, 1), faultable.reset_state.epoch);
    try std.testing.expectEqual(@as(u32, 1), faultable.reset_state.resets_completed);
    try std.testing.expect(!faultable.reset_state.atlas_invalidated);
    try std.testing.expect(!faultable.reset_state.backdrop_invalidated);
}
