const std = @import("std");
const assert = std.debug.assert;
const cpu_raster = @import("cpu_raster.zig");
const theme = @import("theme.zig");

pub const ParityReport = struct {
    total_pixels: u32,
    mismatched_pixels: u32,
    max_channel_delta: u8,
    mean_abs_error: f64,
    passed: bool,
};

/// Compares a reference framebuffer (CPU oracle) against a candidate framebuffer (GPU readback or replay).
/// Zero heap allocations.
pub fn compareFramebuffers(
    reference: *const cpu_raster.Framebuffer,
    candidate: *const cpu_raster.Framebuffer,
    max_channel_delta_allowed: u8,
    max_mismatch_ratio: f64,
) ParityReport {
    assert(reference.width == candidate.width);
    assert(reference.height == candidate.height);
    assert(reference.pixels.len == candidate.pixels.len);
    assert(max_mismatch_ratio >= 0.0 and max_mismatch_ratio <= 1.0);

    const total_pixels: u32 = reference.width * reference.height;
    var mismatched: u32 = 0;
    var max_delta: u8 = 0;
    var sum_abs_err: u64 = 0;

    var i: usize = 0;
    while (i < reference.pixels.len) : (i += 4) {
        var pix_max: u8 = 0;
        var c: usize = 0;
        while (c < 4) : (c += 1) {
            const a = reference.pixels[i + c];
            const b = candidate.pixels[i + c];
            const d: u8 = if (a >= b) a - b else b - a;
            if (d > pix_max) pix_max = d;
            sum_abs_err += d;
        }
        if (pix_max > max_delta) max_delta = pix_max;
        if (pix_max > max_channel_delta_allowed) {
            mismatched += 1;
        }
    }

    const ratio: f64 = if (total_pixels > 0)
        @as(f64, @floatFromInt(mismatched)) / @as(f64, @floatFromInt(total_pixels))
    else
        0.0;
    const mae: f64 = if (reference.pixels.len > 0)
        @as(f64, @floatFromInt(sum_abs_err)) / @as(f64, @floatFromInt(reference.pixels.len))
    else
        0.0;

    return .{
        .total_pixels = total_pixels,
        .mismatched_pixels = mismatched,
        .max_channel_delta = max_delta,
        .mean_abs_error = mae,
        .passed = ratio <= max_mismatch_ratio,
    };
}

test "differential parity check distinguishes exact match, small AA delta, and divergence" {
    var p1: [16 * 16 * 4]u8 = undefined;
    var p2: [16 * 16 * 4]u8 = undefined;
    var fb1 = cpu_raster.Framebuffer.init(16, 16, &p1);
    var fb2 = cpu_raster.Framebuffer.init(16, 16, &p2);
    fb1.clear(theme.DARK.bg);
    fb2.clear(theme.DARK.bg);

    const exact = compareFramebuffers(&fb1, &fb2, 0, 0.0);
    try std.testing.expect(exact.passed);
    try std.testing.expectEqual(@as(u8, 0), exact.max_channel_delta);

    fb2.pixels[0] +%= 1;
    const aa_ok = compareFramebuffers(&fb1, &fb2, 2, 0.0);
    try std.testing.expect(aa_ok.passed);
    try std.testing.expectEqual(@as(u8, 1), aa_ok.max_channel_delta);

    fb2.pixels[4] ^= 0xFF;
    const failed = compareFramebuffers(&fb1, &fb2, 2, 0.0);
    try std.testing.expect(!failed.passed);
    try std.testing.expectEqual(@as(u32, 1), failed.mismatched_pixels);
}
