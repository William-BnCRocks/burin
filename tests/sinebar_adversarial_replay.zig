const std = @import("std");
const burin = @import("burin");
const sinebar = @import("sinebar");

const etch = burin.etch;
const etch_v2 = burin.etch_v2;
const etch_v2_bridge = burin.etch_v2_bridge;
const protocol = burin.protocol;
const transport = burin.transport;
const atlas_mod = burin.atlas;
const image_atlas_mod = burin.image_atlas;
const cpu_raster = burin.cpu_raster;
const damage_mod = burin.damage;
const effect_ir = burin.effect_ir;
const gpu = burin.gpu;
const instance = burin.instance;
const theme = burin.theme;

const WireFaultKind = enum(u8) {
    truncated_header,
    truncated_payload,
    misaligned,
    bit_flip_header,
    bit_flip_payload,
    out_of_order_stale,
    duplicate_replay,
};

const WireFaultAction = struct {
    kind: WireFaultKind,
    byte_index: u16,
    bit_mask: u8,
    trunc_len: u16,
    misalign_offset: u8,
};

fn deriveSeed(base_seed: u64, idx: usize) u64 {
    var buf: [16]u8 = undefined;
    std.mem.writeInt(u64, buf[0..8], base_seed, .little);
    std.mem.writeInt(u64, buf[8..16], @as(u64, @intCast(idx)), .little);
    return std.hash.Wyhash.hash(base_seed, &buf);
}

fn readOnceWithSinebarFaults(
    env_inst: *sinebar.Env,
    plan: sinebar.StepFaultPlan,
    src: []const u8,
    dst: []u8,
) struct { bytes_read: usize, hit_error: bool } {
    env_inst.beginStep(plan);
    defer _ = env_inst.endStep();

    var fr = sinebar.FaultReader.initSlice(env_inst, src, &.{});
    var w = std.Io.Writer.fixed(dst);
    const n = fr.reader().stream(&w, .limited(dst.len)) catch {
        return .{ .bytes_read = 0, .hit_error = true };
    };
    return .{ .bytes_read = n, .hit_error = false };
}

fn makeBridgeSnapshotDigest(bridge: *const etch_v2_bridge.MobileReviewBridge) u64 {
    const DigestState = struct {
        surface_id: u32,
        caps_platform: u8,
        caps_orientation: u8,
        caps_width_dp: u32,
        caps_height_dp: u32,
        caps_dpr_x100: u16,
        mobile_vp_w: u32,
        mobile_vp_h: u32,
        rx_media_incarnation: u64,
        rx_media_seq: u64,
        rx_reliable_seq: u64,
        semantic_count: usize,
    };

    const state: DigestState = .{
        .surface_id = bridge.surface.surface_id,
        .caps_platform = @backingInt(bridge.latest_caps.platform),
        .caps_orientation = bridge.latest_caps.orientation,
        .caps_width_dp = bridge.latest_caps.width_dp,
        .caps_height_dp = bridge.latest_caps.height_dp,
        .caps_dpr_x100 = bridge.latest_caps.dpr_x100,
        .mobile_vp_w = bridge.mobile_state.width,
        .mobile_vp_h = bridge.mobile_state.height,
        .rx_media_incarnation = bridge.rx_media_incarnation,
        .rx_media_seq = bridge.rx_media_seq,
        .rx_reliable_seq = bridge.rx_reliable_seq,
        .semantic_count = bridge.surface.action_surface.count,
    };
    return sinebar.canonicalHash(state);
}

fn makeResetTreeCommand(seq: u32) protocol.Command {
    var cmd: protocol.Command = std.mem.zeroes(protocol.Command);
    cmd.header.opcode = @backingInt(protocol.Opcode.reset_tree);
    cmd.header.seq = seq;
    cmd.finalize();
    return cmd;
}

fn makeUpsertCommand(seq: u32, node_id: u32, parent_id: u32, w: f32, h: f32) protocol.Command {
    var cmd: protocol.Command = std.mem.zeroes(protocol.Command);
    cmd.header.opcode = @backingInt(protocol.Opcode.upsert_node);
    cmd.header.seq = seq;
    cmd.payload.upsert_node.node_id = node_id;
    cmd.payload.upsert_node.parent_id = parent_id;
    cmd.payload.upsert_node.width = w;
    cmd.payload.upsert_node.height = h;
    cmd.payload.upsert_node.fill_rgba = .{ 0.2, 0.5, 0.9, 1.0 };
    cmd.finalize();
    return cmd;
}

fn makeCommitCommand(seq: u32, dt_ns: u64) protocol.Command {
    var cmd: protocol.Command = std.mem.zeroes(protocol.Command);
    cmd.header.opcode = @backingInt(protocol.Opcode.commit_frame);
    cmd.header.seq = seq;
    cmd.payload.commit.dt_ns = dt_ns;
    cmd.finalize();
    return cmd;
}

fn applyBridgeTraceRecovery(
    sender: *etch_v2_bridge.MobileReviewBridge,
    pristine: *etch_v2_bridge.MobileReviewBridge,
    victim: *etch_v2_bridge.MobileReviewBridge,
    keyframe_pixels: []const u8,
    pkt_buf: []u8,
    frame_idx: u32,
) !void {
    const recovery_caps: etch_v2_bridge.WireDeviceCaps = .{
        .platform = .ios,
        .width_dp = 390 + (frame_idx % 3) * 16,
        .height_dp = 844 + (frame_idx % 2) * 12,
        .dpr_x100 = if (frame_idx % 2 == 0) 200 else 150,
    };
    const caps_pkt = try sender.encodeDeviceCapsPacket(recovery_caps, pkt_buf);
    const pristine_caps = try pristine.ingestPacket(caps_pkt);
    const victim_caps = try victim.ingestPacket(caps_pkt);
    try std.testing.expectEqual(etch_v2_bridge.IngestOutcomeKind.device_caps_applied, pristine_caps.kind);
    try std.testing.expectEqual(etch_v2_bridge.IngestOutcomeKind.device_caps_applied, victim_caps.kind);

    const keyframe_hdr: etch_v2_bridge.MediaFramePayloadHeader = .{
        .codec = .rgba8,
        .flags = etch_v2_bridge.MediaFramePayloadHeader.FLAG_KEYFRAME,
        .width = 4,
        .height = 4,
        .stride_bytes = 16,
        .dpr_x100 = recovery_caps.dpr_x100,
        .timestamp_ms = 1000 + frame_idx * 16,
    };
    const keyframe_pkt = try sender.encodeMediaFramePacket(keyframe_hdr, keyframe_pixels, true, pkt_buf);

    const pristine_out = try pristine.ingestPacket(keyframe_pkt);
    const victim_out = try victim.ingestPacket(keyframe_pkt);
    try std.testing.expectEqual(etch_v2_bridge.IngestOutcomeKind.media_frame_accepted, pristine_out.kind);
    try std.testing.expectEqual(etch_v2_bridge.IngestOutcomeKind.media_frame_accepted, victim_out.kind);

    pristine.assertInvariants();
    victim.assertInvariants();
    try std.testing.expectEqual(makeBridgeSnapshotDigest(pristine), makeBridgeSnapshotDigest(victim));
}

test "ETV2 wire corruption faults converge byte-for-byte after keyframe with Sinebar FaultReader and SBTR witnesses" {
    const gpa = std.testing.allocator;
    const profile = sinebar.activeAuditProfile();
    const seed_count: usize = if (profile == .deep) 64 else 16;

    const caps: etch_v2_bridge.WireDeviceCaps = .{
        .platform = .ios,
        .width_dp = 390,
        .height_dp = 844,
        .dpr_x100 = 200,
    };

    var witness_steps: [14]sinebar.TraceStep(WireFaultAction) = undefined;
    for (&witness_steps, 0..) |*slot, i| {
        const kind: WireFaultKind = @fromBackingInt(@intCast(@as(u8, @intCast(i % 7))));
        const stream_plan: sinebar.StepFaultPlan = switch (kind) {
            .truncated_header => sinebar.StepFaultPlan.withChannelStreamFault(.read, .partial, 0, 24),
            .truncated_payload => sinebar.StepFaultPlan.withChannelStreamFault(.read, .partial, 0, 80),
            else => switch (i % 3) {
                0 => sinebar.StepFaultPlan.withChannelStreamFault(.read, .peer_eof, 0, 0),
                1 => sinebar.StepFaultPlan.withChannelStreamFault(.read, .rst, 0, 0),
                else => sinebar.StepFaultPlan.withChannelStreamFault(.read, .would_block, 0, 0),
            },
        };
        slot.* = .{
            .action = .{
                .kind = kind,
                .byte_index = @intCast((i * 19 + 3) % 128),
                .bit_mask = @as(u8, 1) << @as(u3, @intCast(i % 8)),
                .trunc_len = if (kind == .truncated_header) 24 else 80,
                .misalign_offset = @intCast(1 + (i % 7)),
            },
            .fault_plan = stream_plan,
        };
    }

    const sbtr_bytes = try sinebar.encodeTrace(WireFaultAction, gpa, &witness_steps);
    defer gpa.free(sbtr_bytes);
    const decoded_witness = try sinebar.decodeTrace(WireFaultAction, gpa, sbtr_bytes);
    defer gpa.free(decoded_witness);
    try std.testing.expectEqual(witness_steps.len, decoded_witness.len);

    const sender = try gpa.create(etch_v2_bridge.MobileReviewBridge);
    defer gpa.destroy(sender);
    const pristine = try gpa.create(etch_v2_bridge.MobileReviewBridge);
    defer gpa.destroy(pristine);
    const victim = try gpa.create(etch_v2_bridge.MobileReviewBridge);
    defer gpa.destroy(victim);

    const pkt_buf = try gpa.alloc(u8, 512);
    defer gpa.free(pkt_buf);
    const corrupt_buf = try gpa.alloc(u8, 520);
    defer gpa.free(corrupt_buf);
    const stale_buf = try gpa.alloc(u8, 512);
    defer gpa.free(stale_buf);

    var frame_a: [4 * 4 * 4]u8 = @splat(0x42);
    var frame_b: [4 * 4 * 4]u8 = @splat(0xA5);
    var frame_kf: [4 * 4 * 4]u8 = @splat(0x7E);
    frame_kf[0] = 0x11;
    frame_kf[63] = 0xEE;

    var trunc_header_hits: usize = 0;
    var trunc_payload_hits: usize = 0;
    var valid_unaligned_hits: usize = 0;
    var stream_fault_hits: usize = 0;

    var seed_idx: usize = 0;
    while (seed_idx < seed_count) : (seed_idx += 1) {
        const seed = deriveSeed(0x4554_5632_CAFE_0001, seed_idx);
        var env_inst = sinebar.Env.init(.{ .seed = seed, .backing_allocator = gpa });

        try sender.initInPlace(7, caps);
        try pristine.initInPlace(7, caps);
        try victim.initInPlace(7, caps);

        const initial_hdr: etch_v2_bridge.MediaFramePayloadHeader = .{
            .codec = .rgba8,
            .flags = etch_v2_bridge.MediaFramePayloadHeader.FLAG_KEYFRAME,
            .width = 4,
            .height = 4,
            .stride_bytes = 16,
            .dpr_x100 = 200,
            .timestamp_ms = 16,
        };
        const init_pkt = try sender.encodeMediaFramePacket(initial_hdr, &frame_a, true, pkt_buf);
        @memcpy(stale_buf[0..init_pkt.len], init_pkt);
        const stale_len = init_pkt.len;

        _ = try pristine.ingestPacket(init_pkt);
        _ = try victim.ingestPacket(init_pkt);
        try std.testing.expectEqual(makeBridgeSnapshotDigest(pristine), makeBridgeSnapshotDigest(victim));

        for (decoded_witness, 0..) |step, step_idx| {
            const live_hdr: etch_v2_bridge.MediaFramePayloadHeader = .{
                .codec = .rgba8,
                .flags = 0,
                .width = 4,
                .height = 4,
                .stride_bytes = 16,
                .dpr_x100 = 200,
                .timestamp_ms = @intCast(32 + step_idx * 16),
            };
            frame_b[0] = @intCast((seed_idx + step_idx) & 0xFF);
            const clean_pkt = try sender.encodeMediaFramePacket(live_hdr, &frame_b, false, pkt_buf);

            _ = try pristine.ingestPacket(clean_pkt);

            switch (step.action.kind) {
                .truncated_header => {
                    const control = readOnceWithSinebarFaults(&env_inst, .{}, clean_pkt, corrupt_buf[0..clean_pkt.len]);
                    try std.testing.expectEqual(clean_pkt.len, control.bytes_read);
                    const faulted = readOnceWithSinebarFaults(&env_inst, step.fault_plan, clean_pkt, corrupt_buf[0..clean_pkt.len]);
                    try std.testing.expectEqual(@as(usize, 24), faulted.bytes_read);
                    try std.testing.expect(faulted.bytes_read < 64);
                    try std.testing.expectError(
                        error.TruncatedPacket,
                        victim.ingestPacket(corrupt_buf[0..faulted.bytes_read]),
                    );
                    trunc_header_hits += 1;
                },
                .truncated_payload => {
                    const control = readOnceWithSinebarFaults(&env_inst, .{}, clean_pkt, corrupt_buf[0..clean_pkt.len]);
                    try std.testing.expectEqual(clean_pkt.len, control.bytes_read);
                    const faulted = readOnceWithSinebarFaults(&env_inst, step.fault_plan, clean_pkt, corrupt_buf[0..clean_pkt.len]);
                    try std.testing.expectEqual(@as(usize, 80), faulted.bytes_read);
                    try std.testing.expect(faulted.bytes_read >= 64 and faulted.bytes_read < clean_pkt.len);
                    try std.testing.expectError(
                        error.PayloadLengthMismatch,
                        victim.ingestPacket(corrupt_buf[0..faulted.bytes_read]),
                    );
                    trunc_payload_hits += 1;
                },
                .misaligned => {
                    const stream_obs = readOnceWithSinebarFaults(&env_inst, step.fault_plan, clean_pkt, corrupt_buf[0..clean_pkt.len]);
                    try std.testing.expect(stream_obs.hit_error or stream_obs.bytes_read == 0);
                    stream_fault_hits += 1;
                    const off: usize = @intCast(step.action.misalign_offset);
                    @memcpy(corrupt_buf[off .. off + clean_pkt.len], clean_pkt);
                    const valid_out = try victim.ingestPacket(corrupt_buf[off .. off + clean_pkt.len]);
                    try std.testing.expectEqual(etch_v2_bridge.IngestOutcomeKind.media_frame_accepted, valid_out.kind);
                    valid_unaligned_hits += 1;

                    corrupt_buf[off + 63] ^= 0x55;
                    try std.testing.expectError(
                        error.ChecksumMismatch,
                        victim.ingestPacket(corrupt_buf[off .. off + clean_pkt.len]),
                    );
                },
                .bit_flip_header => {
                    const stream_obs = readOnceWithSinebarFaults(&env_inst, step.fault_plan, clean_pkt, corrupt_buf[0..clean_pkt.len]);
                    try std.testing.expect(stream_obs.hit_error or stream_obs.bytes_read == 0);
                    stream_fault_hits += 1;
                    @memcpy(corrupt_buf[0..clean_pkt.len], clean_pkt);
                    const idx: usize = @as(usize, step.action.byte_index) % 64;
                    corrupt_buf[idx] ^= if (step.action.bit_mask == 0) 0x01 else step.action.bit_mask;
                    try std.testing.expect(std.meta.isError(victim.ingestPacket(corrupt_buf[0..clean_pkt.len])));
                },
                .bit_flip_payload => {
                    const stream_obs = readOnceWithSinebarFaults(&env_inst, step.fault_plan, clean_pkt, corrupt_buf[0..clean_pkt.len]);
                    try std.testing.expect(stream_obs.hit_error or stream_obs.bytes_read == 0);
                    stream_fault_hits += 1;
                    @memcpy(corrupt_buf[0..clean_pkt.len], clean_pkt);
                    const payload_len = clean_pkt.len - 64;
                    const idx: usize = 64 + (@as(usize, step.action.byte_index) % payload_len);
                    corrupt_buf[idx] ^= if (step.action.bit_mask == 0) 0x80 else step.action.bit_mask;
                    try std.testing.expectError(
                        error.ChecksumMismatch,
                        victim.ingestPacket(corrupt_buf[0..clean_pkt.len]),
                    );
                },
                .out_of_order_stale => {
                    const stream_obs = readOnceWithSinebarFaults(&env_inst, step.fault_plan, clean_pkt, corrupt_buf[0..clean_pkt.len]);
                    try std.testing.expect(stream_obs.hit_error or stream_obs.bytes_read == 0);
                    stream_fault_hits += 1;
                    const out = try victim.ingestPacket(stale_buf[0..stale_len]);
                    try std.testing.expectEqual(etch_v2_bridge.IngestOutcomeKind.media_frame_dropped_stale, out.kind);
                },
                .duplicate_replay => {
                    const stream_obs = readOnceWithSinebarFaults(&env_inst, step.fault_plan, clean_pkt, corrupt_buf[0..clean_pkt.len]);
                    try std.testing.expect(stream_obs.hit_error or stream_obs.bytes_read == 0);
                    stream_fault_hits += 1;
                    const first = try victim.ingestPacket(clean_pkt);
                    try std.testing.expectEqual(etch_v2_bridge.IngestOutcomeKind.media_frame_accepted, first.kind);
                    const dup = try victim.ingestPacket(clean_pkt);
                    try std.testing.expectEqual(etch_v2_bridge.IngestOutcomeKind.media_frame_dropped_stale, dup.kind);
                },
            }

            victim.assertInvariants();
            try applyBridgeTraceRecovery(sender, pristine, victim, &frame_kf, pkt_buf, @intCast(step_idx + 1));
        }
    }

    try std.testing.expect(trunc_header_hits > 0);
    try std.testing.expect(trunc_payload_hits > 0);
    try std.testing.expect(valid_unaligned_hits > 0);
    try std.testing.expect(stream_fault_hits > 0);
}

test "CommandLog wire corruption faults converge byte-for-byte on EtchCompositor after reset keyframe" {
    const gpa = std.testing.allocator;
    const profile = sinebar.activeAuditProfile();
    const seed_count: usize = if (profile == .deep) 64 else 16;

    const pristine = try gpa.create(etch.EtchCompositor);
    defer gpa.destroy(pristine);
    const victim = try gpa.create(etch.EtchCompositor);
    defer gpa.destroy(victim);
    const cmd_log = try gpa.create(transport.CommandLog);
    defer gpa.destroy(cmd_log);

    var seed_idx: usize = 0;
    while (seed_idx < seed_count) : (seed_idx += 1) {
        const seed = deriveSeed(0x434D_444C_4F47_0002, seed_idx);
        var env_inst = sinebar.Env.init(.{ .seed = seed, .backing_allocator = gpa });

        pristine.initInPlace(320, 240);
        victim.initInPlace(320, 240);

        const base_cmds = [_]protocol.Command{
            makeUpsertCommand(1, 1, burin.layout.ROOT_PARENT_ID, 320, 240),
            makeUpsertCommand(2, 2, 1, 140, 44),
            makeCommitCommand(3, 16_666_667),
        };
        for (&base_cmds) |*c| {
            const wire = c.toBytes();
            _ = try pristine.dispatchBytes(&wire);
            _ = try victim.dispatchBytes(&wire);
        }
        try std.testing.expectEqual(pristine.stateHash64(), victim.stateHash64());

        var bad_bytes: [128]u8 = base_cmds[1].toBytes();
        var fault_buf: [128]u8 = undefined;
        const partial_plan = sinebar.StepFaultPlan.withChannelStreamFault(.read, .partial, 0, 48);
        const partial = readOnceWithSinebarFaults(&env_inst, partial_plan, &bad_bytes, &fault_buf);
        try std.testing.expectEqual(@as(usize, 48), partial.bytes_read);
        cmd_log.reset();
        try std.testing.expectError(error.UnalignedStream, cmd_log.decodeStream(fault_buf[0..partial.bytes_read]));

        const flip_idx: usize = @intCast(seed % 128);
        bad_bytes[flip_idx] ^= 0xFF;
        try std.testing.expect(std.meta.isError(victim.dispatchBytes(&bad_bytes)));

        var unaligned_storage: [135]u8 = @splat(0xAA);
        const unaligned_off: usize = 1 + @as(usize, @intCast(seed % 7));
        const valid_cmd = makeUpsertCommand(4, 2, 1, 152, 48);
        const valid_wire = valid_cmd.toBytes();
        @memcpy(unaligned_storage[unaligned_off .. unaligned_off + 128], &valid_wire);
        _ = try pristine.dispatchBytes(&valid_wire);
        _ = try victim.dispatchBytes(unaligned_storage[unaligned_off..][0..128]);
        try std.testing.expectEqual(pristine.stateHash64(), victim.stateHash64());

        unaligned_storage[unaligned_off + 12] ^= 0x01;
        try std.testing.expect(std.meta.isError(victim.dispatchBytes(unaligned_storage[unaligned_off..][0..128])));

        victim.assertInvariants();
        pristine.assertInvariants();
        try std.testing.expectEqual(pristine.stateHash64(), victim.stateHash64());

        const recovery_cmds = [_]protocol.Command{
            makeResetTreeCommand(10),
            makeUpsertCommand(11, 1, burin.layout.ROOT_PARENT_ID, 320, 240),
            makeUpsertCommand(12, 3, 1, 200, 64),
            makeCommitCommand(13, 16_666_667),
        };
        for (&recovery_cmds) |*c| {
            const wire = c.toBytes();
            _ = try pristine.dispatchBytes(&wire);
            _ = try victim.dispatchBytes(&wire);
        }
        victim.assertInvariants();
        pristine.assertInvariants();
        try std.testing.expectEqual(pristine.stateHash64(), victim.stateHash64());
    }
}

const StormFrameParams = struct {
    width: u32,
    height: u32,
    dpr: f32,
    font_px: u16,
    label: []const u8,
};

fn fillTilePixels(buf: []u8, tag: u8) void {
    for (buf, 0..) |*b, idx| {
        b.* = @intCast((idx * 29 +% @as(usize, tag) * 53 +% 17) & 0xFF);
    }
}

fn buildSceneUpload(
    upload: *gpu.FrameUpload,
    ga: *atlas_mod.GlyphAtlas,
    ia: *image_atlas_mod.ImageAtlas,
    params: StormFrameParams,
    img_px: []const u8,
    img_dim: u16,
) !void {
    try ga.setScaleFactor(params.dpr);
    const img_entry = ia.uploadRgba(img_dim, img_dim, img_px) catch blk: {
        ia.reset();
        break :blk try ia.uploadRgba(img_dim, img_dim, img_px);
    };

    upload.reset(params.width, params.height, theme.DARK.bg, 1);
    upload.image_atlas = ia;

    const bg_batch = [_]instance.Instance{
        .{
            .rect = .{ 4, 4, @floatFromInt(params.width - 8), @floatFromInt(params.height - 8) },
            .radii = .{ 6, 6, 6, 6 },
            .fill_rgba = .{ 0.12, 0.16, 0.24, 1.0 },
            .z_order = 1,
        },
        .{
            .rect = .{ 12, 12, 36, 36 },
            .radii = .{
                @floatFromInt(img_entry.x),
                @floatFromInt(img_entry.y),
                @floatFromInt(img_entry.x + img_entry.w),
                @floatFromInt(img_entry.y + img_entry.h),
            },
            .fill_rgba = .{ 1, 1, 1, 1 },
            .kind = @backingInt(instance.Kind.image),
            .z_order = 2,
        },
    };
    const recipe = try effect_ir.EffectRecipe.backdropBlurRefract(
        .{ 10, 10, 80, 48 },
        6.0,
        2.0,
        1.0,
        0.5,
        .{ 0.12, 0.24, 0.42, 0.25 },
        0.25,
    );
    try upload.pushInstancesForEffects(&bg_batch);
    try upload.pushCaptureBackdrop(3);
    try upload.pushEffect(gpu.EffectOp.applyRecipe(3, recipe));

    var text_insts: [32]instance.Instance = undefined;
    var emitted: u32 = 0;
    const style: atlas_mod.TextStyle = .{
        .px_height = params.font_px,
        .color = .{ 0.92, 0.95, 1.0, 1.0 },
    };
    try ga.emitTextStyled(
        &text_insts,
        &emitted,
        params.label,
        16.0,
        56.0,
        style,
        null,
    );
    var ti: usize = 0;
    while (ti < emitted) : (ti += 1) {
        text_insts[ti].z_order = @intCast(4 + ti);
    }
    try upload.pushInstancesForEffects(text_insts[0..emitted]);
}

const RebuildContext = struct {
    upload: *gpu.FrameUpload,
    params: StormFrameParams,
    img_px: []const u8,
    img_dim: u16,
};

fn rebuildAfterDeviceLoss(
    ctx_opaque: ?*anyopaque,
    atlas: ?*atlas_mod.GlyphAtlas,
    image_atlas: ?*image_atlas_mod.ImageAtlas,
) gpu.RecoveryError!void {
    const ctx: *RebuildContext = @ptrCast(@alignCast(ctx_opaque.?));
    buildSceneUpload(ctx.upload, atlas.?, image_atlas.?, ctx.params, ctx.img_px, ctx.img_dim) catch return error.RebuildFailed;
}

test "Compound resize, fractional HiDPI, font-scale, atlas eviction, and GPU device-loss storms satisfy path-independence" {
    const gpa = std.testing.allocator;
    const profile = sinebar.activeAuditProfile();
    const storm_steps: usize = if (profile == .deep) 48 else 20;

    const max_w: u32 = 256;
    const max_h: u32 = 192;
    const max_px_len: usize = @as(usize, max_w) * @as(usize, max_h) * 4;

    const victim_ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(victim_ga);
    victim_ga.initInPlace();
    const victim_ia = try gpa.create(image_atlas_mod.ImageAtlas);
    defer gpa.destroy(victim_ia);
    victim_ia.reset();
    const victim_upload = try gpa.create(gpu.FrameUpload);
    defer gpa.destroy(victim_upload);

    const pristine_ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(pristine_ga);
    pristine_ga.initInPlace();
    const pristine_ia = try gpa.create(image_atlas_mod.ImageAtlas);
    defer gpa.destroy(pristine_ia);
    pristine_ia.reset();
    const pristine_upload = try gpa.create(gpu.FrameUpload);
    defer gpa.destroy(pristine_upload);

    const victim_pix = try gpa.alloc(u8, max_px_len);
    defer gpa.free(victim_pix);
    const victim_backdrop = try gpa.alloc(u8, max_px_len);
    defer gpa.free(victim_backdrop);
    const pristine_pix = try gpa.alloc(u8, max_px_len);
    defer gpa.free(pristine_pix);
    const pristine_backdrop = try gpa.alloc(u8, max_px_len);
    defer gpa.free(pristine_backdrop);

    const tile_dim: u16 = 64;
    const tile_px = try gpa.alloc(u8, @as(usize, tile_dim) * @as(usize, tile_dim) * 4);
    defer gpa.free(tile_px);

    var faultable: gpu.FaultableOracleBackend = .{
        .oracle = .{ .backdrop_scratch = victim_backdrop },
    };
    var damage_tracker: damage_mod.DamageTracker = .{};
    const prev_instances = try gpa.alloc(instance.Instance, gpu.MAX_GPU_INSTANCES);
    defer gpa.free(prev_instances);
    var prev_count: usize = 0;

    const widths = [_]u32{ 160, 200, 240, 256 };
    const heights = [_]u32{ 120, 144, 168, 192 };
    const dprs = [_]f32{ 1.0, 1.25, 1.5, 1.75, 2.0 };
    const fonts = [_]u16{ 10, 14, 20, 28 };
    const labels = [_][]const u8{
        "Burin 1.25x",
        "Atlas 1.50x",
        "HiDPI 1.75x",
        "Reset 2.00x",
    };
    const loss_kinds = [_]gpu.DeviceLossKind{
        .dxgi_device_removed,
        .vk_out_of_date,
        .metal_context_lost,
        .webgl_context_lost,
    };

    var prng = std.Random.DefaultPrng.init(0x5354_4F52_4D33_3700);
    const rand = prng.random();

    var step: usize = 0;
    while (step < storm_steps) : (step += 1) {
        const w = widths[rand.intRangeLessThan(usize, 0, widths.len)];
        const h = heights[rand.intRangeLessThan(usize, 0, heights.len)];
        const dpr = dprs[rand.intRangeLessThan(usize, 0, dprs.len)];
        const font_px = fonts[rand.intRangeLessThan(usize, 0, fonts.len)];

        fillTilePixels(tile_px, @intCast(step & 0xFF));
        if (step % 4 == 0) {
            victim_ga.clearShelf();
        }

        const params: StormFrameParams = .{
            .width = w,
            .height = h,
            .dpr = dpr,
            .font_px = font_px,
            .label = labels[step % labels.len],
        };
        try buildSceneUpload(victim_upload, victim_ga, victim_ia, params, tile_px, tile_dim);

        const cur_slice = victim_upload.instances[0..victim_upload.instance_count];
        damage_tracker.diffInstancesWithAtlases(
            prev_instances[0..prev_count],
            cur_slice,
            @floatFromInt(w),
            @floatFromInt(h),
            victim_ga.generation,
            victim_ia.generation,
        );
        const ratio = damage_tracker.damageRatio(@floatFromInt(w), @floatFromInt(h));
        try std.testing.expect(ratio >= 0.0 and ratio <= 1.0);

        const fb_bytes: usize = @as(usize, w) * @as(usize, h) * 4;
        var victim_fb = cpu_raster.Framebuffer.initScaled(w, h, dpr, victim_pix[0..fb_bytes]);

        if (step % 3 == 0) {
            faultable.armLoss(loss_kinds[step % loss_kinds.len], 1);
        }
        var rebuild_ctx: RebuildContext = .{
            .upload = victim_upload,
            .params = params,
            .img_px = tile_px,
            .img_dim = tile_dim,
        };
        const recoveries = try faultable.resettable().submitWithRecovery(
            victim_upload,
            victim_ga,
            victim_ia,
            &victim_fb,
            2,
            &rebuild_ctx,
            rebuildAfterDeviceLoss,
        );
        if (step % 3 == 0) {
            try std.testing.expectEqual(@as(u32, 1), recoveries);
        }

        prev_count = victim_upload.instance_count;
        @memcpy(prev_instances[0..prev_count], victim_upload.instances[0..prev_count]);
    }

    try std.testing.expect(faultable.reset_state.resets_completed > 0);
    try std.testing.expect(!faultable.reset_state.atlas_invalidated);
    try std.testing.expect(!faultable.reset_state.backdrop_invalidated);

    fillTilePixels(tile_px, 0xEE);
    const final_params: StormFrameParams = .{
        .width = 200,
        .height = 144,
        .dpr = 1.5,
        .font_px = 16,
        .label = "Burin Final",
    };
    const final_bytes: usize = @as(usize, final_params.width) * @as(usize, final_params.height) * 4;

    try buildSceneUpload(victim_upload, victim_ga, victim_ia, final_params, tile_px, tile_dim);
    var victim_final_fb = cpu_raster.Framebuffer.initScaled(
        final_params.width,
        final_params.height,
        final_params.dpr,
        victim_pix[0..final_bytes],
    );
    var final_rebuild: RebuildContext = .{
        .upload = victim_upload,
        .params = final_params,
        .img_px = tile_px,
        .img_dim = tile_dim,
    };
    faultable.armLoss(.webgl_context_lost, 1);
    const final_recoveries = try faultable.resettable().submitWithRecovery(
        victim_upload,
        victim_ga,
        victim_ia,
        &victim_final_fb,
        2,
        &final_rebuild,
        rebuildAfterDeviceLoss,
    );
    try std.testing.expectEqual(@as(u32, 1), final_recoveries);

    try buildSceneUpload(pristine_upload, pristine_ga, pristine_ia, final_params, tile_px, tile_dim);
    var pristine_final_fb = cpu_raster.Framebuffer.initScaled(
        final_params.width,
        final_params.height,
        final_params.dpr,
        pristine_pix[0..final_bytes],
    );
    var pristine_oracle: gpu.CpuOracleBackend = .{ .backdrop_scratch = pristine_backdrop };
    pristine_oracle.backend().submit(pristine_upload, pristine_ga, &pristine_final_fb);

    try std.testing.expectEqual(pristine_final_fb.hash64(), victim_final_fb.hash64());
}
