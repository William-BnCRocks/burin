//! Optional, Zero-Allocation Native Text Measurement Hook & Deterministic Fallback.
//!
//! Enables Tier 1 mobile hosts (iOS CoreText `CTFramesetterSuggestFrameSizeWithConstraints`,
//! Android `StaticLayout.Builder`) to supply proportional system font metrics to Burin's
//! `LayoutArena` and `MobileState` without heap allocation, while keeping headless Zig tests
//! 100% deterministic when no native callback is registered.

const std = @import("std");
const assert = std.debug.assert;

/// Maximum supported logical dimension for measured text output.
pub const MAX_DIMENSION: f32 = 1_000_000.0;
/// Maximum supported font size in logical points.
pub const MAX_FONT_SIZE: f32 = 16_384.0;
/// Default line-height multiplier for deterministic fallback measurement (matches TextBlock).
pub const DEFAULT_LINE_HEIGHT_MULT: f32 = 1.4;

/// C-ABI compatible measured text dimensions in logical points.
pub const TextMetrics = extern struct {
    width_pt: f32 = 0.0,
    height_pt: f32 = 0.0,
};

comptime {
    assert(@sizeOf(TextMetrics) == 8);
}

/// Optional zero-allocation native text measurement callback (CoreText on iOS, StaticLayout on Android).
/// Return 0 on success and write finite non-negative logical point dimensions to `out_width_pt`/`out_height_pt`.
/// Any non-zero return or invalid output falls back cleanly to Burin's deterministic default measurement.
pub const MeasureTextFn = *const fn (
    user_data: ?*anyopaque,
    text_ptr: [*]const u8,
    text_len: u32,
    max_width_pt: f32,
    font_size_pt: f32,
    weight: u8,
    out_width_pt: *f32,
    out_height_pt: *f32,
) callconv(.c) i32;

/// Optional native text measurer paired with an opaque host context pointer.
pub const TextMeasurer = struct {
    callback: ?MeasureTextFn = null,
    user_data: ?*anyopaque = null,

    pub fn measure(
        self: TextMeasurer,
        text: []const u8,
        max_width_pt: f32,
        font_size_pt: f32,
        weight: u8,
    ) TextMetrics {
        if (text.len == 0) return .{};
        if (!std.math.isFinite(font_size_pt) or font_size_pt <= 0.0) return .{};

        const clamped_font = @min(font_size_pt, MAX_FONT_SIZE);
        const clamped_max_w: f32 = if (std.math.isFinite(max_width_pt) and max_width_pt > 0.0)
            clampDim(max_width_pt)
        else
            0.0;
        const clamped_weight: u8 = @min(weight, 3);

        if (self.callback) |cb| {
            if (text.len <= std.math.maxInt(u32)) {
                var out_w: f32 = std.math.nan(f32);
                var out_h: f32 = std.math.nan(f32);
                const rc = cb(
                    self.user_data,
                    text.ptr,
                    @intCast(text.len),
                    clamped_max_w,
                    clamped_font,
                    clamped_weight,
                    &out_w,
                    &out_h,
                );
                if (rc == 0 and
                    std.math.isFinite(out_w) and std.math.isFinite(out_h) and
                    out_w >= 0.0 and out_h >= 0.0 and
                    out_w <= MAX_DIMENSION and out_h <= MAX_DIMENSION)
                {
                    return .{ .width_pt = out_w, .height_pt = out_h };
                }
            }
        }
        return measureTextDefault(text, clamped_max_w, clamped_font, clamped_weight);
    }
};

fn clampDim(v: f32) f32 {
    if (!std.math.isFinite(v) or v <= 0.0) return 0.0;
    return @min(v, MAX_DIMENSION);
}

fn defaultCodepointAdvance(cp: u21, font_size_pt: f32, weight_scale: f32) f32 {
    if (cp == ' ') return font_size_pt * 0.33 * weight_scale;
    if (cp == '\t') return font_size_pt * 1.32 * weight_scale;
    if (cp == 'i' or cp == 'l' or cp == 'I' or cp == '!' or cp == '|' or cp == '.' or cp == ',' or cp == ':' or cp == ';') {
        return font_size_pt * 0.36 * weight_scale;
    }
    if (cp == 'm' or cp == 'M' or cp == 'w' or cp == 'W') {
        return font_size_pt * 0.78 * weight_scale;
    }
    if (cp >= 0x1100 and (cp <= 0x115F or
        (cp >= 0x2E80 and cp <= 0xA4CF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE10 and cp <= 0xFE6F) or
        (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0x1F300 and cp <= 0x1FAFF)))
    {
        return font_size_pt * 1.0 * weight_scale;
    }
    return font_size_pt * 0.60 * weight_scale;
}

const DecodedCp = struct { cp: u21, len: usize };

fn decodeUtf8Safe(bytes: []const u8) DecodedCp {
    assert(bytes.len > 0);
    const seq_len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (seq_len > bytes.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(bytes[0..seq_len]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = seq_len };
}

/// Deterministic zero-allocation fallback text measurement used when no native callback is registered.
pub fn measureTextDefault(text: []const u8, max_width_pt: f32, font_size_pt: f32, weight: u8) TextMetrics {
    if (text.len == 0) return .{};
    if (!std.math.isFinite(font_size_pt) or font_size_pt <= 0.0) return .{};

    const clamped_font = @min(font_size_pt, MAX_FONT_SIZE);
    const wrap_w: f32 = if (std.math.isFinite(max_width_pt) and max_width_pt > 0.0)
        clampDim(max_width_pt)
    else
        0.0;
    const weight_scale: f32 = switch (@min(weight, 3)) {
        0 => 1.0,
        1 => 1.02,
        2 => 1.04,
        else => 1.06,
    };
    const line_h = clamped_font * DEFAULT_LINE_HEIGHT_MULT;

    var line_count: u32 = 1;
    var line_w: f32 = 0.0;
    var max_line_w: f32 = 0.0;
    var pending_ws_wrap: bool = false;

    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b == '\r') {
            i += 1;
            continue;
        }
        if (b == '\n') {
            max_line_w = @max(max_line_w, line_w);
            line_w = 0.0;
            pending_ws_wrap = false;
            line_count +|= 1;
            i += 1;
            continue;
        }
        if (b == ' ' or b == '\t') {
            const sp_adv = defaultCodepointAdvance(b, clamped_font, weight_scale);
            if (wrap_w > 0.0 and line_w > 0.0 and (@as(f64, line_w) + @as(f64, sp_adv) > @as(f64, wrap_w))) {
                // Defer line break until subsequent visible text arrives so trailing spaces
                // or spaces before '\n' never introduce phantom blank lines.
                pending_ws_wrap = true;
            } else if (!pending_ws_wrap) {
                line_w = clampDim(line_w + sp_adv);
            }
            i += 1;
            continue;
        }

        // Commit any deferred soft-wrap before placing the next visible word.
        if (pending_ws_wrap) {
            max_line_w = @max(max_line_w, line_w);
            line_w = 0.0;
            line_count +|= 1;
            pending_ws_wrap = false;
        }

        // Measure contiguous non-whitespace word in f64 so large widths near MAX_DIMENSION
        // do not saturate and mask hard-wrapping.
        var word_end = i;
        var word_w_f64: f64 = 0.0;
        while (word_end < text.len) {
            const wb = text[word_end];
            if (wb == ' ' or wb == '\t' or wb == '\n' or wb == '\r') break;
            const dec = decodeUtf8Safe(text[word_end..]);
            word_w_f64 += @as(f64, defaultCodepointAdvance(dec.cp, clamped_font, weight_scale));
            word_end += dec.len;
        }
        const word_w: f32 = if (word_w_f64 >= @as(f64, MAX_DIMENSION))
            MAX_DIMENSION
        else
            @floatCast(word_w_f64);
        const word_exceeds_wrap = wrap_w > 0.0 and word_w_f64 > @as(f64, wrap_w);

        if (wrap_w > 0.0 and line_w > 0.0 and (@as(f64, line_w) + word_w_f64 > @as(f64, wrap_w))) {
            max_line_w = @max(max_line_w, line_w);
            line_w = 0.0;
            line_count +|= 1;
        }

        if (word_exceeds_wrap) {
            // Hard-wrap overly wide token on codepoint boundaries, always advancing >= 1 codepoint per line.
            var wi = i;
            while (wi < word_end) {
                const dec = decodeUtf8Safe(text[wi..word_end]);
                const adv = defaultCodepointAdvance(dec.cp, clamped_font, weight_scale);
                if (line_w > 0.0 and line_w + adv > wrap_w) {
                    max_line_w = @max(max_line_w, line_w);
                    line_w = 0.0;
                    line_count +|= 1;
                }
                line_w = clampDim(line_w + adv);
                wi += dec.len;
            }
        } else {
            line_w = clampDim(line_w + word_w);
        }

        i = word_end;
    }

    max_line_w = @max(max_line_w, line_w);
    const total_h = clampDim(line_h * @as(f32, @floatFromInt(line_count)));
    return .{
        .width_pt = clampDim(@ceil(max_line_w)),
        .height_pt = clampDim(@ceil(total_h)),
    };
}

test "measureTextDefault handles wrapping, newlines, UTF-8, and invalid inputs deterministically" {
    const empty = measureTextDefault("", 200.0, 14.0, 0);
    try std.testing.expectEqual(@as(f32, 0.0), empty.width_pt);
    try std.testing.expectEqual(@as(f32, 0.0), empty.height_pt);

    const bad_font = measureTextDefault("hello", 200.0, std.math.nan(f32), 0);
    try std.testing.expectEqual(@as(f32, 0.0), bad_font.height_pt);

    const single = measureTextDefault("Burin mobile", 0.0, 14.0, 0);
    try std.testing.expect(single.width_pt > 40.0);
    try std.testing.expectApproxEqAbs(@ceil(@as(f32, 14.0 * DEFAULT_LINE_HEIGHT_MULT)), single.height_pt, 0.01);

    const wrapped = measureTextDefault("Proportional system fonts wrap multi-line mobile cards cleanly", 120.0, 14.0, 0);
    try std.testing.expect(wrapped.width_pt <= 120.0);
    try std.testing.expect(wrapped.height_pt > single.height_pt * 2.5);

    const explicit_nl = measureTextDefault("Line A\nLine B\nLine C", 0.0, 14.0, 0);
    try std.testing.expectApproxEqAbs(@ceil(@as(f32, 3.0 * 14.0 * DEFAULT_LINE_HEIGHT_MULT)), explicit_nl.height_pt, 0.01);

    const cjk = measureTextDefault("日本語のテキスト計測", 60.0, 14.0, 0);
    try std.testing.expect(cjk.width_pt > 0.0 and cjk.width_pt <= 60.0);
    try std.testing.expect(cjk.height_pt > single.height_pt);
}

test "measureTextDefault defers trailing whitespace wrap, handles MAX_DIMENSION words, and rejects partial callback writes" {
    // Overflowing trailing space must not create a blank line.
    const trailing = measureTextDefault("WW ", 16.0, 10.0, 0);
    try std.testing.expectApproxEqAbs(@ceil(@as(f32, 10.0 * DEFAULT_LINE_HEIGHT_MULT)), trailing.height_pt, 0.01);

    // Space before explicit newline must match the same two-line height as without space.
    const with_sp = measureTextDefault("A \nB", 9.0, 10.0, 0);
    const no_sp = measureTextDefault("A\nB", 9.0, 10.0, 0);
    try std.testing.expectApproxEqAbs(no_sp.height_pt, with_sp.height_pt, 0.01);

    // "A B" still wraps to two lines at 9pt width.
    const ab = measureTextDefault("A B", 9.0, 10.0, 0);
    try std.testing.expectApproxEqAbs(no_sp.height_pt, ab.height_pt, 0.01);

    // Oversized word at MAX_DIMENSION must still hard-wrap onto >= 2 lines.
    const huge_word = "WWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW";
    const huge = measureTextDefault(huge_word, MAX_DIMENSION, 16_000.0, 0);
    try std.testing.expect(huge.height_pt > @ceil(@as(f32, 16_000.0 * DEFAULT_LINE_HEIGHT_MULT)));

    // Callback that returns 0 without writing out_height_pt must fall back cleanly.
    const partialCb = struct {
        fn cb(
            _: ?*anyopaque,
            _: [*]const u8,
            _: u32,
            _: f32,
            _: f32,
            _: u8,
            out_w: *f32,
            _: *f32,
        ) callconv(.c) i32 {
            out_w.* = 40.0;
            return 0;
        }
    }.cb;
    const m: TextMeasurer = .{ .callback = partialCb, .user_data = null };
    const expected = measureTextDefault("hello", 100.0, 14.0, 0);
    const actual = m.measure("hello", 100.0, 14.0, 0);
    try std.testing.expectApproxEqAbs(expected.width_pt, actual.width_pt, 0.01);
    try std.testing.expectApproxEqAbs(expected.height_pt, actual.height_pt, 0.01);
}
