const std = @import("std");
const burin = @import("burin");
const sinebar = @import("sinebar");

const protocol = burin.protocol;
const instance = burin.instance;
const etch = burin.etch;
const etch_v2 = burin.etch_v2;
const transport = burin.transport;

const ProtocolContractDriver = struct {
    pub const Instance = struct {
        seq: u32 = 1,
        hash_acc: u64 = 0x9e37_79b9_7f4a_7c15,
    };

    pub const Snapshot = struct {
        seq: u32,
        hash_acc: u64,
    };

    pub fn init(_: std.mem.Allocator) Instance {
        return .{};
    }

    pub fn step(self: *Instance, step_index: usize) void {
        var cmd: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = self.seq },
            .payload = .{ .create_surface = .{
                .surface_id = @as(u32, @intCast((step_index % 4) + 1)),
                .root_node_id = @as(u32, @intCast(10 + step_index)),
                .bounds = .{ 0, 0, 320, 200 },
            } },
        };
        cmd.finalize();
        const bytes = cmd.toBytes();
        const decoded = protocol.Command.fromBytes(&bytes) catch unreachable;
        self.hash_acc = std.hash.Wyhash.hash(self.hash_acc, std.mem.asBytes(&decoded.header.checksum));
        self.seq +%= 1;
    }

    pub fn snapshot(self: *const Instance) Snapshot {
        return .{ .seq = self.seq, .hash_acc = self.hash_acc };
    }
};

const EtchSurfaceContractSpec = struct {
    pub const sinebar_contract = .{
        .pure_freestanding = true,
        .zero_alloc_step = true,
        .deterministic_replay = true,
    };
};

const EtchSurfaceDriver = struct {
    pub const Instance = struct {
        allocator: std.mem.Allocator,
        comp: *etch.EtchCompositor,
        hub: *transport.EtchHub,
        cid: u32,
        seq: u32 = 1,
    };

    pub const Snapshot = struct {
        state_hash: u64,
        history_len: u32,
        owner_s1: u32,
        owner_s2: u32,
    };

    pub fn init(allocator: std.mem.Allocator) !Instance {
        const comp = try allocator.create(etch.EtchCompositor);
        errdefer allocator.destroy(comp);
        comp.initInPlace(800, 600);

        const hub = try allocator.create(transport.EtchHub);
        errdefer allocator.destroy(hub);
        hub.* = transport.EtchHub.init(comp);

        const cid = try hub.connect();
        return .{
            .allocator = allocator,
            .comp = comp,
            .hub = hub,
            .cid = cid,
        };
    }

    pub fn deinit(self: *Instance) void {
        self.allocator.destroy(self.hub);
        self.allocator.destroy(self.comp);
    }

    pub fn step(self: *Instance, step_index: usize) void {
        const sid: u32 = @as(u32, @intCast((step_index % 2) + 1));
        var cmd: protocol.Command = if ((step_index % 3) != 2) .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = self.seq },
            .payload = .{ .create_surface = .{
                .surface_id = sid,
                .root_node_id = 100 + sid * 10,
                .bounds = .{ 0, 0, 320, 200 },
            } },
        } else .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.destroy_surface), .seq = self.seq },
            .payload = .{ .destroy_surface = .{ .surface_id = sid } },
        };
        self.seq +%= 1;
        cmd.finalize();
        const bytes = cmd.toBytes();
        _ = self.hub.feedClientBytes(self.cid, &bytes) catch {};
        var drain: [512]u8 = undefined;
        _ = self.hub.drainClientBytes(self.cid, &drain);
    }

    pub fn snapshot(self: *const Instance) Snapshot {
        return .{
            .state_hash = self.comp.stateHash64(),
            .history_len = self.comp.history_len,
            .owner_s1 = self.hub.ownerOfSurface(1),
            .owner_s2 = self.hub.ownerOfSurface(2),
        };
    }
};

const DualTrackDriver = struct {
    pub const Instance = struct {
        surface: etch_v2.DualTrackSurface,
        base_incarnation: u64,
    };

    pub const Snapshot = struct {
        incarnation_delta: u64,
        frame_id: u64,
        has_retained_snapshot: bool,
        snapshot_write_cursor: usize,
    };

    pub fn init(_: std.mem.Allocator) Instance {
        const surf = etch_v2.DualTrackSurface.init(1, etch_v2.ActionCapabilities.uiButton(), .media_frame);
        return .{
            .surface = surf,
            .base_incarnation = surf.frame.surface_incarnation,
        };
    }

    pub fn step(self: *Instance, step_index: usize) void {
        const btn = [_]etch_v2.SemanticNode{
            etch_v2.SemanticNode.init(101, "Action", etch_v2.ActionCapabilities.uiButton(), true, .{ 10, 20, 120, 32 }),
        };
        if ((step_index % 4) == 0) {
            self.surface.publishSemantic(&btn);
        } else if ((step_index % 4) == 3) {
            self.surface = etch_v2.DualTrackSurface.init(1, etch_v2.ActionCapabilities.uiButton(), .media_frame);
        } else {
            _ = self.surface.presentFrame(640, 360, 0xABCD, (step_index % 2) == 1);
        }
    }

    pub fn snapshot(self: *const Instance) Snapshot {
        return .{
            .incarnation_delta = self.surface.frame.surface_incarnation -| self.base_incarnation,
            .frame_id = self.surface.frame.presentation_frame_id,
            .has_retained_snapshot = self.surface.has_retained_snapshot,
            .snapshot_write_cursor = self.surface.snapshot_write_cursor,
        };
    }
};

test "sinebar.contract: wire layouts, bounded types, and executable module contracts" {
    const gpa = std.testing.allocator;

    // 1. Comptime wire-layout, bounded-size, and canonical-state contract assertions.
    //    `@setEvalBranchQuota` accommodates the 16-variant `protocol.Command` extern union
    //    until Sinebar raises its internal comptime worklist quota.
    comptime {
        @setEvalBranchQuota(20_000);
        sinebar.contract.assertWireLayout(protocol.Command);
        sinebar.contract.assertWireLayout(protocol.Response);
        sinebar.contract.assertWireLayout(instance.Instance);
        sinebar.contract.assertWireLayout(etch_v2.FrameIdentity);
        sinebar.contract.assertWireLayout(etch_v2.MultiplexHeader);
        sinebar.contract.assertBoundedType(protocol.Command, 128);
        sinebar.contract.assertBoundedType(protocol.Response, 128);
        sinebar.contract.assertBoundedType(instance.Instance, 128);
        sinebar.contract.assertCanonicalState(ProtocolContractDriver.Snapshot);
        sinebar.contract.assertCanonicalState(EtchSurfaceDriver.Snapshot);
        sinebar.contract.assertCanonicalState(DualTrackDriver.Snapshot);
    }

    // 2. Executable module contract verification (`freestanding_verified = true` is backed
    //    by `tests/freestanding_purity.zig` on `x86_64-freestanding-none` in `audit-boundaries`).
    const proto_report = try sinebar.contract.verifyContract(protocol, ProtocolContractDriver, gpa, .{
        .freestanding_verified = true,
        .default_steps = 16,
    });
    try std.testing.expect(proto_report.freestanding_checked);
    try std.testing.expect(proto_report.zero_alloc_step_checked);
    try std.testing.expect(proto_report.deterministic_replay_checked);
    try std.testing.expect(proto_report.replay_hash != null);

    const etch_report = try sinebar.contract.verifyContract(EtchSurfaceContractSpec, EtchSurfaceDriver, gpa, .{
        .freestanding_verified = true,
        .default_steps = 16,
    });
    try std.testing.expect(etch_report.freestanding_checked);
    try std.testing.expect(etch_report.zero_alloc_step_checked);
    try std.testing.expect(etch_report.deterministic_replay_checked);
    try std.testing.expect(etch_report.replay_hash != null);

    const v2_report = try sinebar.contract.verifyContract(EtchSurfaceContractSpec, DualTrackDriver, gpa, .{
        .freestanding_verified = true,
        .default_steps = 16,
    });
    try std.testing.expect(v2_report.freestanding_checked);
    try std.testing.expect(v2_report.zero_alloc_step_checked);
    try std.testing.expect(v2_report.deterministic_replay_checked);
    try std.testing.expect(v2_report.replay_hash != null);
}

test "Sinebar DifferentialOracle verifies MaterialPack CPU parity against independent effect_ir recipes" {
    const gpa = std.testing.allocator;
    const Pack = burin.materials.MaterialPack(&.{
        burin.materials.presets.rect,
        burin.materials.presets.squircle,
        burin.materials.presets.glass,
    });

    const w_px: u32 = 64;
    const h_px: u32 = 48;
    const bg_pix = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(bg_pix);
    const out_a = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(out_a);
    const out_b = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(out_b);

    var y: u32 = 0;
    while (y < h_px) : (y += 1) {
        var x: u32 = 0;
        while (x < w_px) : (x += 1) {
            const off: usize = (y * w_px + x) * 4;
            bg_pix[off] = @intCast((x * 255) / w_px);
            bg_pix[off + 1] = @intCast((y * 255) / h_px);
            bg_pix[off + 2] = if (((x / 8) + (y / 8)) & 1 == 0) 200 else 60;
            bg_pix[off + 3] = 255;
        }
    }

    const bg_fb: burin.cpu_raster.Framebuffer = .{ .width = w_px, .height = h_px, .pixels = bg_pix };
    var fb_a: burin.cpu_raster.Framebuffer = .{ .width = w_px, .height = h_px, .pixels = out_a };
    var fb_b: burin.cpu_raster.Framebuffer = .{ .width = w_px, .height = h_px, .pixels = out_b };

    var rng = std.Random.DefaultPrng.init(0xB041_0300);
    const rand = rng.random();
    var case_idx: u32 = 0;
    while (case_idx < 12) : (case_idx += 1) {
        const mat_id: u8 = @intCast(case_idx % Pack.material_count);
        const rx: f32 = @floatFromInt(rand.uintLessThan(u32, 16));
        const ry: f32 = @floatFromInt(rand.uintLessThan(u32, 12));
        const rw: f32 = @floatFromInt(24 + rand.uintLessThan(u32, 24));
        const rh: f32 = @floatFromInt(16 + rand.uintLessThan(u32, 20));
        const region: [4]f32 = .{ rx, ry, rw, rh };
        const rad_override: ?f32 = if ((case_idx % 4) == 3) 4.0 else null;

        // Build expected EffectRecipe independently of Pack.recipeFor.
        var expected: burin.effect_ir.EffectRecipe = .{ .region = region };
        if (mat_id == 0) {
            expected.corner_radius = rad_override orelse 8.0;
            try expected.push(.{ .kind = .mix, .p0 = 1.0, .color = .{ 0.14, 0.22, 0.36, 1.0 } });
        } else if (mat_id == 1) {
            expected.corner_radius = rad_override orelse 14.0;
            try expected.push(.{ .kind = .mix, .p0 = 1.0, .color = .{ 0.18, 0.44, 0.86, 1.0 } });
            try expected.push(.{ .kind = .rim_specular, .p0 = 0.22, .color = .{ 1.0, 1.0, 1.0, 1.0 } });
        } else {
            expected.corner_radius = rad_override orelse 14.0;
            try expected.push(.{ .kind = .offset_uv, .p0 = 4.0, .p1 = 1.5 });
            try expected.push(.{ .kind = .box_blur, .p0 = 2.5 });
            try expected.push(.{ .kind = .mix, .p0 = 0.18, .color = .{ 0.84, 0.92, 1.0, 0.18 } });
            try expected.push(.{ .kind = .rim_specular, .p0 = 0.28, .color = .{ 1.0, 1.0, 1.0, 1.0 } });
        }

        @memcpy(out_a, bg_pix);
        @memcpy(out_b, bg_pix);
        try Pack.evalCpu(mat_id, region, rad_override, &bg_fb, &fb_a);
        burin.effect_ir.evalCpu(&expected, &bg_fb, &fb_b);
        try std.testing.expectEqualSlices(u8, out_a, out_b);
    }
}
