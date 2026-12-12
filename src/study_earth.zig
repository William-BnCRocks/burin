//! An illustrated wind field on an orthographic globe. All coordinates, including
//! the wind guides, are in the same plane as the projected geography.
const std = @import("std");
const Writer = std.Io.Writer;
const burin = @import("instance.zig");
const sdSegment = @import("atlas.zig").sdSegment;

const cx = 720;
const cy = 436;
const radius = 399;
const left = cx - 400;
const top = cy - 400;
const Point = struct { x: f32, y: f32 };
const Hemisphere = struct { x: f32, y: f32, z: f32 };

fn project(lon: f32, lat: f32) Hemisphere {
    const rad = std.math.pi / 180.0;
    const phi = lat * rad;
    const lambda = (lon + 25) * rad;
    const tilt = 25 * rad;
    const north = @sin(phi);
    const forward = @cos(phi) * @cos(lambda);
    return .{
        .x = cx + radius * @cos(phi) * @sin(lambda),
        .y = cy - radius * (north * @cos(tilt) - forward * @sin(tilt)),
        .z = north * @sin(tilt) + forward * @cos(tilt),
    };
}

fn integer(value: f32) i32 {
    return @intFromFloat(@round(value));
}

// SVG linework uses tenths of a pixel. Clip each crossing in 3D so islands on
// the far side never leave chords across the face of the globe.
const Line = struct {
    w: *Writer,
    prev: ?Hemisphere = null,

    fn vertex(self: *Line, p: Hemisphere) !void {
        var start = true;
        if (self.prev) |q| {
            start = q.z < 0;
            if (start != (p.z < 0)) {
                const t = q.z / (q.z - p.z);
                const x = q.x + (p.x - q.x) * t - cx;
                const y = q.y + (p.y - q.y) * t - cy;
                const scale = radius / @sqrt(x * x + y * y);
                try self.point(start, cx + x * scale, cy + y * scale);
                start = false;
            }
        }
        if (p.z >= 0) try self.point(start, p.x, p.y);
        self.prev = p;
    }

    fn point(self: *Line, start: bool, x: f32, y: f32) !void {
        try self.w.print("{c}{d} {d}", .{ @as(u8, if (start) 'M' else ' '), integer(x * 10), integer(y * 10) });
    }
};

fn graticule(w: *Writer) !void {
    for ([_]bool{ false, true }) |major| {
        try w.print("<path stroke-opacity=\"{s}\" d=\"", .{if (major) ".25" else ".14"});
        var lon: i32 = -180;
        while (lon < 180) : (lon += 10) {
            if ((@mod(lon, 30) == 0) != major) continue;
            var line = Line{ .w = w };
            for (0..181) |j| try line.vertex(project(@floatFromInt(lon), @as(f32, @floatFromInt(j)) - 90));
        }
        var lat: i32 = -80;
        while (lat <= 80) : (lat += 10) {
            if ((@mod(lat, 30) == 0) != major) continue;
            var line = Line{ .w = w };
            for (0..361) |i| try line.vertex(project(@as(f32, @floatFromInt(i)) - 180, @floatFromInt(lat)));
        }
        try w.writeAll("\"/>\n");
    }
}

fn coasts(w: *Writer) !usize {
    // Natural Earth, public domain, ne_110m_coastline. The embedded collection
    // contains only LineStrings. Stream its coordinate pairs without a JSON DOM.
    const geo = @embedFile("study_coast.geojson");
    var features = std.mem.splitSequence(u8, geo, "\"coordinates\":[[");
    _ = features.first();
    var count: usize = 0;
    while (features.next()) |feature| {
        const end = std.mem.find(u8, feature, "]]") orelse return error.InvalidCoast;
        var pairs = std.mem.splitSequence(u8, feature[0..end], "],[");
        var line = Line{ .w = w };
        while (pairs.next()) |pair| {
            const comma = std.mem.findScalar(u8, pair, ',') orelse return error.InvalidCoast;
            const lon = try std.fmt.parseFloat(f32, pair[0..comma]);
            const lat = try std.fmt.parseFloat(f32, pair[comma + 1 ..]);
            try line.vertex(project(lon, lat));
        }
        count += 1;
    }
    return count;
}

// Each guide follows the wind. Stations give projected x, y, influence radius
// and relative speed. A spline through the stations supplies Burin capsules.
const Station = struct { f32, f32, f32, f32 };
const guides = [_][]const Station{
    // Labrador low, warm conveyor belt and the curved cold front.
    &.{ .{ 470, 284, 34, 26 }, .{ 488, 316, 45, 59 }, .{ 512, 354, 49, 68 }, .{ 547, 354, 40, 78 }, .{ 593, 310, 37, 76 }, .{ 625, 265, 28, 68 }, .{ 619, 253, 14, 82 }, .{ 582, 257, 13, 76 }, .{ 565, 278, 15, 77 }, .{ 574, 288, 11, 79 }, .{ 589, 262, 9, 49 } },
    &.{ .{ 541, 239, 27, 30 }, .{ 534, 278, 35, 56 }, .{ 557, 308, 28, 76 }, .{ 581, 300, 18, 81 }, .{ 599, 263, 11, 46 }, .{ 590, 260, 9, 38 }, .{ 576, 269, 8, 34 } },
    &.{ .{ 493, 283, 32, 32 }, .{ 508, 317, 32, 62 }, .{ 539, 341, 26, 76 }, .{ 572, 331, 21, 82 }, .{ 610, 284, 19, 75 }, .{ 615, 262, 15, 65 } },
    &.{ .{ 496, 392, 31, 30 }, .{ 544, 369, 38, 68 }, .{ 591, 322, 26, 91 }, .{ 620, 279, 16, 73 }, .{ 622, 255, 13, 65 }, .{ 578, 257, 22, 74 }, .{ 558, 280, 19, 72 }, .{ 578, 298, 13, 81 }, .{ 596, 273, 10, 64 } },
    &.{ .{ 549, 405, 29, 24 }, .{ 588, 356, 39, 58 }, .{ 629, 300, 32, 70 }, .{ 639, 270, 24, 81 }, .{ 612, 249, 23, 69 }, .{ 556, 265, 21, 73 }, .{ 552, 299, 20, 69 }, .{ 573, 310, 14, 78 } },
    &.{ .{ 593, 405, 38, 17 }, .{ 634, 352, 43, 44 }, .{ 654, 296, 30, 61 }, .{ 642, 260, 24, 64 }, .{ 607, 236, 24, 41 } },
    &.{ .{ 496, 414, 19, 13 }, .{ 560, 362, 13, 66 }, .{ 589, 321, 10, 100 }, .{ 613, 286, 8, 80 }, .{ 625, 255, 8, 76 } },
    &.{ .{ 515, 311, 11, 48 }, .{ 533, 337, 10, 80 }, .{ 562, 330, 9, 96 }, .{ 581, 316, 8, 83 } },
    // Trade winds and subtropical return flow.
    &.{ .{ 798, 418, 24, 19 }, .{ 746, 403, 35, 41 }, .{ 682, 428, 41, 42 }, .{ 622, 452, 41, 39 }, .{ 522, 463, 47, 36 }, .{ 422, 447, 50, 48 }, .{ 378, 466, 29, 44 } },
    &.{ .{ 746, 459, 33, 14 }, .{ 659, 484, 62, 33 }, .{ 543, 496, 65, 41 }, .{ 459, 479, 33, 42 }, .{ 412, 464, 32, 49 }, .{ 351, 447, 26, 52 }, .{ 320, 419, 26, 29 } },
    &.{ .{ 797, 493, 17, 22 }, .{ 747, 524, 31, 48 }, .{ 656, 560, 43, 34 }, .{ 565, 575, 35, 29 }, .{ 495, 540, 27, 32 } },
    &.{ .{ 758, 452, 32, 13 }, .{ 702, 476, 32, 25 }, .{ 599, 527, 57, 40 }, .{ 515, 530, 39, 43 }, .{ 489, 512, 32, 36 } },
    &.{ .{ 525, 583, 20, 18 }, .{ 480, 569, 14, 12 }, .{ 450, 533, 20, 16 }, .{ 408, 506, 17, 20 } },
    &.{ .{ 490, 365, 57, 44 }, .{ 447, 397, 38, 45 }, .{ 399, 403, 40, 52 }, .{ 378, 373, 25, 41 }, .{ 392, 317, 29, 48 }, .{ 408, 324, 20, 29 }, .{ 419, 357, 16, 18 } },
    &.{ .{ 359, 323, 12, 8 }, .{ 349, 383, 17, 22 }, .{ 349, 416, 25, 40 }, .{ 371, 395, 10, 29 } },
    &.{ .{ 652, 363, 20, 16 }, .{ 627, 398, 18, 23 }, .{ 642, 411, 14, 21 }, .{ 690, 400, 20, 16 }, .{ 739, 354, 18, 12 } },
    // Greenland, the polar jet and northern Europe.
    &.{ .{ 600, 166, 29, 15 }, .{ 617, 206, 27, 35 }, .{ 663, 226, 27, 50 }, .{ 706, 218, 30, 57 }, .{ 766, 235, 45, 50 }, .{ 796, 225, 15, 35 } },
    &.{ .{ 675, 351, 28, 21 }, .{ 672, 284, 35, 45 }, .{ 696, 251, 40, 41 }, .{ 737, 248, 36, 37 }, .{ 766, 265, 30, 35 } },
    &.{ .{ 724, 332, 13, 13 }, .{ 767, 274, 18, 42 }, .{ 791, 231, 15, 52 }, .{ 778, 195, 13, 65 }, .{ 748, 178, 19, 52 }, .{ 714, 166, 16, 23 } },
    &.{ .{ 639, 208, 9, 27 }, .{ 659, 200, 12, 62 }, .{ 684, 178, 14, 46 }, .{ 698, 177, 10, 26 } },
    &.{ .{ 546, 213, 22, 11 }, .{ 592, 190, 20, 43 }, .{ 638, 151, 24, 48 }, .{ 646, 122, 17, 36 }, .{ 628, 118, 12, 18 } },
    &.{ .{ 667, 186, 22, 26 }, .{ 683, 135, 23, 31 }, .{ 711, 128, 10, 56 }, .{ 728, 132, 8, 27 } },
    &.{ .{ 758, 166, 29, 28 }, .{ 765, 134, 26, 46 }, .{ 806, 101, 27, 56 }, .{ 797, 77, 13, 49 }, .{ 742, 62, 15, 45 }, .{ 678, 72, 20, 36 }, .{ 714, 82, 13, 43 }, .{ 767, 76, 11, 24 } },
    &.{ .{ 536, 101, 11, 22 }, .{ 601, 66, 16, 42 }, .{ 650, 57, 11, 29 } },
    &.{ .{ 450, 214, 18, 16 }, .{ 474, 173, 21, 47 }, .{ 526, 138, 20, 43 }, .{ 585, 111, 11, 24 } },
    &.{ .{ 388, 303, 18, 25 }, .{ 418, 259, 21, 47 }, .{ 468, 220, 23, 43 }, .{ 504, 200, 21, 36 }, .{ 536, 163, 17, 61 }, .{ 569, 139, 17, 19 } },
    &.{ .{ 370, 269, 12, 44 }, .{ 410, 195, 11, 64 }, .{ 469, 121, 14, 42 }, .{ 543, 75, 13, 62 } },
    &.{ .{ 851, 124, 23, 11 }, .{ 858, 175, 21, 43 }, .{ 881, 204, 20, 54 }, .{ 843, 227, 16, 35 }, .{ 806, 202, 20, 26 } },
    &.{ .{ 867, 145, 16, 24 }, .{ 908, 185, 31, 30 }, .{ 955, 220, 23, 35 }, .{ 979, 249, 14, 52 }, .{ 941, 257, 19, 34 } },
    &.{ .{ 891, 85, 14, 13 }, .{ 945, 121, 15, 36 }, .{ 993, 172, 18, 36 }, .{ 1020, 217, 12, 35 } },
    // Mediterranean and Africa.
    &.{ .{ 828, 313, 19, 13 }, .{ 864, 299, 17, 60 }, .{ 892, 321, 20, 61 }, .{ 941, 337, 26, 60 }, .{ 973, 313, 20, 47 }, .{ 954, 290, 17, 33 }, .{ 912, 278, 15, 26 } },
    &.{ .{ 861, 307, 10, 42 }, .{ 888, 326, 11, 70 }, .{ 931, 344, 14, 63 }, .{ 954, 340, 12, 55 } },
    &.{ .{ 1042, 300, 15, 10 }, .{ 1025, 313, 14, 46 }, .{ 1053, 357, 18, 33 }, .{ 1067, 400, 19, 24 } },
    &.{ .{ 792, 392, 18, 21 }, .{ 835, 384, 14, 23 }, .{ 898, 365, 26, 30 }, .{ 957, 381, 20, 22 } },
    &.{ .{ 993, 349, 11, 24 }, .{ 983, 384, 14, 34 }, .{ 993, 414, 10, 38 }, .{ 977, 459, 16, 17 } },
    &.{ .{ 968, 403, 24, 18 }, .{ 945, 464, 32, 32 }, .{ 893, 516, 34, 23 }, .{ 828, 523, 31, 24 } },
    &.{ .{ 937, 407, 22, 11 }, .{ 872, 466, 40, 29 }, .{ 808, 487, 35, 30 }, .{ 766, 471, 24, 20 } },
    &.{ .{ 1057, 384, 19, 12 }, .{ 1040, 447, 20, 31 }, .{ 1007, 483, 27, 24 }, .{ 982, 521, 25, 13 } },
    &.{ .{ 1065, 519, 14, 30 }, .{ 1099, 469, 20, 51 }, .{ 1102, 386, 19, 42 }, .{ 1079, 294, 16, 41 } },
    &.{ .{ 1052, 619, 15, 19 }, .{ 1020, 685, 12, 45 }, .{ 970, 727, 14, 50 } },
    &.{ .{ 807, 429, 20, 9 }, .{ 775, 417, 33, 29 }, .{ 706, 449, 39, 33 }, .{ 638, 482, 56, 38 }, .{ 545, 495, 55, 36 }, .{ 452, 460, 35, 38 } },
    &.{ .{ 760, 494, 30, 17 }, .{ 704, 528, 53, 32 }, .{ 633, 547, 49, 36 }, .{ 559, 562, 41, 31 }, .{ 502, 548, 25, 24 } },
    &.{ .{ 550, 387, 39, 26 }, .{ 535, 411, 24, 20 }, .{ 570, 430, 34, 24 }, .{ 611, 418, 31, 21 } },
    &.{ .{ 781, 330, 19, 19 }, .{ 720, 371, 25, 14 }, .{ 699, 362, 17, 28 }, .{ 747, 338, 13, 22 } },
    &.{ .{ 744, 325, 22, 12 }, .{ 725, 293, 21, 28 }, .{ 740, 276, 28, 27 }, .{ 765, 294, 17, 13 } },
    &.{ .{ 854, 423, 17, 18 }, .{ 827, 441, 24, 26 }, .{ 779, 435, 15, 23 }, .{ 785, 419, 16, 29 } },
    // South Atlantic anticyclone and Southern Ocean westerlies.
    &.{ .{ 913, 568, 16, 15 }, .{ 843, 587, 26, 21 }, .{ 767, 566, 23, 16 }, .{ 696, 585, 27, 23 }, .{ 588, 588, 25, 31 } },
    &.{ .{ 944, 671, 26, 16 }, .{ 893, 602, 32, 28 }, .{ 846, 608, 30, 26 }, .{ 796, 597, 31, 26 }, .{ 743, 587, 37, 21 } },
    &.{ .{ 951, 706, 29, 31 }, .{ 911, 659, 45, 33 }, .{ 827, 653, 50, 33 }, .{ 726, 627, 52, 30 }, .{ 617, 603, 34, 24 } },
    &.{ .{ 929, 713, 25, 24 }, .{ 883, 683, 40, 35 }, .{ 787, 665, 43, 30 }, .{ 689, 657, 48, 34 }, .{ 640, 685, 31, 30 }, .{ 660, 725, 30, 30 }, .{ 722, 730, 30, 22 } },
    &.{ .{ 916, 629, 33, 18 }, .{ 865, 628, 47, 25 }, .{ 754, 616, 47, 29 }, .{ 650, 587, 48, 24 } },
    &.{ .{ 727, 750, 28, 22 }, .{ 698, 703, 45, 25 }, .{ 775, 698, 35, 28 }, .{ 852, 691, 29, 32 }, .{ 913, 721, 30, 22 } },
    &.{ .{ 726, 766, 25, 21 }, .{ 753, 726, 29, 28 }, .{ 811, 704, 31, 32 }, .{ 890, 704, 25, 30 }, .{ 913, 727, 22, 21 } },
    &.{ .{ 536, 745, 24, 23 }, .{ 585, 733, 16, 41 }, .{ 639, 760, 23, 39 }, .{ 694, 773, 26, 58 }, .{ 738, 797, 21, 75 }, .{ 763, 819, 12, 46 } },
    &.{ .{ 538, 807, 18, 22 }, .{ 608, 809, 31, 31 }, .{ 664, 781, 32, 56 }, .{ 713, 789, 29, 65 }, .{ 744, 811, 13, 79 } },
    &.{ .{ 590, 812, 15, 18 }, .{ 646, 818, 20, 50 }, .{ 691, 801, 19, 77 }, .{ 737, 815, 11, 28 }, .{ 769, 813, 22, 55 }, .{ 818, 821, 19, 47 } },
    &.{ .{ 729, 746, 17, 15 }, .{ 760, 794, 22, 58 }, .{ 801, 811, 21, 43 }, .{ 881, 789, 16, 47 }, .{ 916, 758, 23, 55 }, .{ 974, 735, 14, 48 } },
    &.{ .{ 858, 794, 14, 40 }, .{ 818, 793, 14, 27 }, .{ 809, 771, 14, 29 }, .{ 862, 750, 15, 24 }, .{ 889, 767, 16, 27 }, .{ 861, 785, 11, 22 } },
    &.{ .{ 342, 475, 22, 18 }, .{ 372, 573, 31, 36 }, .{ 430, 677, 23, 36 }, .{ 483, 735, 16, 65 }, .{ 555, 794, 17, 24 } },
    &.{ .{ 332, 536, 19, 25 }, .{ 377, 641, 18, 30 }, .{ 441, 711, 17, 52 }, .{ 471, 727, 9, 76 } },
};

fn mix(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

fn hash(x: u32) u32 {
    var h = (x ^ (x >> 16)) *% 0x7feb352d;
    h = (h ^ (h >> 15)) *% 0x846ca68b;
    return h ^ (h >> 16);
}

fn unit(i: u32) f32 {
    return @as(f32, @floatFromInt(hash(i) >> 8)) / 16777216;
}

fn noise(x: f32, y: f32, size: f32) f32 {
    const u = x / size;
    const v = y / size;
    const s = u - @floor(u);
    const t = v - @floor(v);
    const i = @as(u32, @intFromFloat(u)) + 7919 * @as(u32, @intFromFloat(v));
    return mix(mix(unit(i), unit(i + 1), s), mix(unit(i + 7919), unit(i + 7920), s), t) - 0.5;
}

const step = 4;
const n = 800 / step + 1;
const Wind = struct {
    u: f32 = 0,
    v: f32 = 0,
    speed: f32 = 0,

    fn lerp(a: Wind, b: Wind, t: f32) Wind {
        return .{ .u = mix(a.u, b.u, t), .v = mix(a.v, b.v, t), .speed = mix(a.speed, b.speed, t) };
    }
};

fn spline(a: Station, b: Station, c: Station, d: Station, t: f32) Station {
    var s: Station = undefined;
    inline for (0..4) |i| {
        const m = (c[i] - a[i]) * 0.5;
        const k = (d[i] - b[i]) * 0.5;
        const delta = c[i] - b[i];
        s[i] = b[i] + t * (m + t * (3 * delta - 2 * m - k + t * (m + k - 2 * delta)));
    }
    return s;
}

const Field = struct {
    cells: [n][n]Wind,

    fn init(self: *Field) void {
        @memset(&self.cells, @splat(.{}));
        for (guides) |guide| {
            var p = guide[0];
            for (1..guide.len) |i| {
                for (1..9) |j| {
                    const q = spline(guide[i -| 2], guide[i - 1], guide[i], guide[@min(i + 1, guide.len - 1)], @as(f32, @floatFromInt(j)) / 8);
                    self.paint(.{
                        .kind = @backingInt(burin.Kind.segment),
                        .rect = .{ p[0], p[1], q[0], q[1] },
                        .border_width = p[2] + q[2],
                        .fill_rgba = .{ 1, 1, 1, @min(1, (p[3] + q[3]) / 200) },
                    });
                    p = q;
                }
            }
        }
        for (&self.cells, 0..) |*row, j| {
            for (row, 0..) |*wind, i| {
                const x: f32 = @floatFromInt(left + i * step);
                const y: f32 = @floatFromInt(top + j * step);
                // Low-amplitude shear and eddies between the main wind bands.
                const a = noise(x, y, 28);
                const b = noise(x, y, 13);
                const c = noise(y, x, 35);
                const d = noise(y, x, 9);
                wind.u += (c + 0.38 * d) * (0.005 + wind.speed * 0.024);
                wind.v += (a + 0.38 * b) * (0.005 + wind.speed * 0.024);
                const length = @sqrt(wind.u * wind.u + wind.v * wind.v + 0.00000001);
                wind.u /= length;
                wind.v /= length;
                wind.speed = @max(0.015, @max(0.087 + c * 0.10, wind.speed) + 0.084 * a + 0.115 * b + 0.096 * d + 0.075 * noise(x, y, 5));
            }
        }
    }

    fn index(x: f32) usize {
        return @intFromFloat(std.math.clamp(x / step, 0, n - 1));
    }

    // Rasterize only the capsule bounds. Peak coverage gives the speed layer,
    // while the length-weighted tangents give a continuous velocity direction.
    fn paint(self: *Field, segment: burin.Instance) void {
        segment.assertValid();
        const x0, const y0, const x1, const y1 = segment.rect;
        const r = segment.border_width * 0.61;
        const strength = segment.fill_rgba[3];
        for (index(@min(y0, y1) - r - top)..index(@max(y0, y1) + r - top) + 1) |j| {
            const y: f32 = @floatFromInt(top + j * step);
            for (index(@min(x0, x1) - r - left)..index(@max(x0, x1) + r - left) + 1) |i| {
                const x: f32 = @floatFromInt(left + i * step);
                const dist = sdSegment(x, y, x0, y0, x1, y1) / r;
                if (dist >= 1) continue;
                const falloff = 1 - dist * dist;
                const speed = strength * falloff * (0.65 + 0.35 * falloff);
                const influence = speed * speed * speed / r;
                const wind = &self.cells[j][i];
                wind.u += (x1 - x0) * influence;
                wind.v += (y1 - y0) * influence;
                wind.speed = @max(wind.speed, speed);
            }
        }
    }

    fn sample(self: *const Field, p: Point) Wind {
        const x = std.math.clamp((p.x - left) / step, 0, n - 1);
        const y = std.math.clamp((p.y - top) / step, 0, n - 1);
        const i = @min(@as(usize, @intFromFloat(x)), n - 2);
        const j = @min(@as(usize, @intFromFloat(y)), n - 2);
        const s = x - @as(f32, @floatFromInt(i));
        const t = y - @as(f32, @floatFromInt(j));
        return Wind.lerp(Wind.lerp(self.cells[j][i], self.cells[j][i + 1], s), Wind.lerp(self.cells[j + 1][i], self.cells[j + 1][i + 1], s), t);
    }

    const palette = [_][]const u8{
        "171374", "181987", "19238a", "1b2f88", "1c3c87", "1d4985", "1e5684", "1c5c7e", "1c6878", "1d766e", "1f7b60", "1e7e58", "1e8050", "1f8547", "1b8837", "1b8b2d", "20932a", "319626", "54a92b", "84c033", "e5dc72",
    };

    fn shade(cell: Wind) usize {
        return @min(@as(usize, @intFromFloat(cell.speed * 20 + 0.5)), palette.len - 1);
    }

    // Coalesce adjacent samples of each shade into horizontal runs. One small
    // blur reconstructs the continuous field without thousands of DOM nodes.
    fn overlay(self: *const Field, w: *Writer) !void {
        try w.writeAll("<g class=\"wind-color\" fill=\"none\" stroke-width=\"4.3\" filter=\"url(#earth-soft)\">");
        for (palette, 0..) |color, level| {
            try w.print("<path stroke=\"#{s}\" d=\"", .{color});
            for (&self.cells, 0..) |*row, j| {
                const y = top + step * j;
                var i: usize = 0;
                while (i < n) {
                    if (shade(row[i]) != level) {
                        i += 1;
                        continue;
                    }
                    const start = i;
                    while (i < n and shade(row[i]) == level) i += 1;
                    const x = left + step * start - step / 2;
                    const width = (i - start) * step;
                    const dx = @max(@as(i32, @intCast(x)) - cx, cx - @as(i32, @intCast(x + width)), 0);
                    const dy = @as(i32, @intCast(y)) - cy;
                    if (dx * dx + dy * dy < 410 * 410) try w.print("M{d} {d}h{d}", .{ x, y, width });
                }
            }
            try w.writeAll("\"/>\n");
        }
        try w.writeAll("</g>");
    }
};

// Integrate in screen space using the velocity at the midpoint. Longer trails
// in the jet make both the static view and the animated view convey speed.
fn trace(w: *Writer, field: *const Field, start: Point, wind: Wind, length: f32) !void {
    var p = start;
    var v = wind;
    var x = integer(p.x * 10);
    var y = integer(p.y * 10);
    const count: usize = @intFromFloat(@ceil(length / 4));
    const dt = length / @as(f32, @floatFromInt(count));
    for (0..count) |i| {
        const mid = field.sample(.{ .x = p.x + v.u * dt * 0.5, .y = p.y + v.v * dt * 0.5 });
        if (v.u * mid.u + v.v * mid.v < 0.3 or mid.speed < wind.speed * 0.38) break;
        p.x += mid.u * dt;
        p.y += mid.v * dt;
        const nx = integer(p.x * 10);
        const ny = integer(p.y * 10);
        if (i == 0) try w.print("M{d} {d}l", .{ x, y }) else try w.writeByte(' ');
        try w.print("{d} {d}", .{ nx - x, ny - y });
        x = nx;
        y = ny;
        if ((p.x - cx) * (p.x - cx) + (p.y - cy) * (p.y - cy) > 401 * 401) break;
        v = field.sample(p);
    }
}

fn currents(w: *Writer, field: *const Field, animated: bool) !void {
    const phases = if (animated) @as(u32, 11) else 1;
    const seeds: u32 = if (animated) 11800 else 16800;
    const offset: u32 = if (animated) 0 else 1000000;
    for (0..5) |band| {
        for (0..phases) |phase| {
            const alpha = if (animated) [_]u8{ 6, 13, 19, 26, 38 } else [_]u8{ 3, 5, 7, 9, 11 };
            try w.print("<path stroke-opacity=\"0.{d:0>2}\"", .{alpha[band]});
            if (animated) {
                const dash = 53 + band * 35 + (phase * 21) % 48;
                const duration = 6900 - 1300 * band;
                try w.print(" class=\"wind-tracer\" stroke-dasharray=\"{d} {d}\" stroke-dashoffset=\"-{d}\" style=\"animation-duration:{d}ms;animation-delay:-{d}ms\"", .{ dash, 660 - dash, phase * 60, duration, duration * phase / phases });
            }
            try w.writeAll(" d=\"");
            var i: u32 = @intCast(phase);
            while (i < seeds) : (i += phases) {
                const key = offset + 3 * i;
                const dx = 800 * unit(key) - 400;
                const dy = 800 * unit(key + 1) - 400;
                if (dx * dx + dy * dy > radius * radius) continue;
                const p = Point{ .x = cx + dx, .y = cy + dy };
                const wind = field.sample(p);
                if (@min(@as(usize, @intFromFloat(wind.speed * 6)), 4) != band) continue;
                const length = (0.6 + unit(key + 2) * 0.8) * (if (animated) 27 + 72 * wind.speed else 12 + 48 * wind.speed);
                try trace(w, field, p, wind, length);
            }
            try w.writeAll("\"/>\n");
        }
    }
}

fn globe(allocator: std.mem.Allocator, w: *Writer) !void {
    try w.writeAll(
        \\<svg class="earth-globe" xmlns="http://www.w3.org/2000/svg" viewBox="320 36 800 800" role="img" aria-labelledby="earth-title earth-desc">
        \\<title id="earth-title">Wind over the Atlantic</title>
        \\<desc id="earth-desc">An orthographic globe centered on 25° N, 25° W. A broad spiral of fast winds curls around Newfoundland. The trade winds cross the Atlantic toward the Caribbean.</desc>
        \\<defs>
        \\<clipPath id="earth-disk"><circle cx="720" cy="436" r="399"/></clipPath>
        \\<filter id="earth-soft" color-interpolation-filters="sRGB"><feGaussianBlur stdDeviation="1.9"/></filter>
        \\<filter id="earth-detail" color-interpolation-filters="sRGB" x="-1%" y="-1%" width="102%" height="102%">
        \\<feTurbulence type="fractalNoise" baseFrequency=".33" numOctaves="2" seed="15" result="grain"/>
        \\<feDisplacementMap in="SourceGraphic" in2="grain" scale="3.2" xChannelSelector="R" yChannelSelector="G"/></filter>
        \\<filter id="earth-grain" color-interpolation-filters="sRGB" x="0" y="0" width="100%" height="100%">
        \\<feTurbulence type="fractalNoise" baseFrequency=".16" numOctaves="3" seed="5"/>
        \\<feColorMatrix values="0 0 0 0 .4 0 0 0 0 .7 0 0 0 0 .9 .24 0 0 0 -.1"/></filter>
        \\<radialGradient id="earth-limb"><stop offset=".91" stop-color="#05051d" stop-opacity="0"/><stop offset=".989" stop-color="#040620" stop-opacity=".1"/><stop offset="1" stop-color="#000011" stop-opacity=".42"/></radialGradient>
        \\</defs>
        \\<g clip-path="url(#earth-disk)">
        \\<circle cx="720" cy="436" r="399" fill="#171e61"/>
    );
    const field = try allocator.create(Field);
    defer allocator.destroy(field);
    field.init();
    try field.overlay(w);
    try w.writeAll(
        \\<rect x="320" y="36" width="800" height="800" filter="url(#earth-grain)"/>
        \\<g transform="scale(.1)" fill="none" stroke-linecap="round" stroke-linejoin="round">
        \\<g class="earth-grid" stroke="#dee0ed" stroke-width="6.5">
    );
    try graticule(w);
    try w.writeAll("</g><g stroke=\"#cbfff8\" stroke-width=\"5.5\">");
    try currents(w, field, false);
    // Isolate moving dashes from the filtered wind field and coastlines.
    // The three layers share projection, clip and paint order.
    try w.writeAll(
        \\</g></g></g></svg>
        \\<svg class="earth-globe moving" viewBox="320 36 800 800" aria-hidden="true">
        \\<g clip-path="url(#earth-disk)"><g transform="scale(.1)" fill="none" stroke-linecap="round" stroke-linejoin="round" stroke="#effffb" stroke-width="7.6">
    );
    try currents(w, field, true);
    try w.writeAll(
        \\</g></g></svg>
        \\<svg class="earth-globe" viewBox="320 36 800 800" aria-hidden="true">
        \\<g clip-path="url(#earth-disk)"><g filter="url(#earth-detail)"><g transform="scale(.1)" fill="none" stroke-linejoin="round">
    );
    try boundaries(w);
    try w.writeAll("<path stroke=\"#d1d4ff\" stroke-opacity=\".97\" stroke-width=\"11.2\" d=\"");
    try islands(w);
    _ = try coasts(w);
    try w.writeAll(
        \\"/></g></g>
        \\<circle cx="720" cy="436" r="399" fill="url(#earth-limb)"/>
        \\</g></svg>
    );
}

// Generalized inland linework for context at globe scale. Longitude/latitude
// pairs are projected and clipped in exactly the same way as the coastlines.
fn boundaries(w: *Writer) !void {
    const lines = [_][]const [2]i8{
        &.{ .{ -77, 9 }, .{ -77, 7 }, .{ -79, 3 }, .{ -76, 1 }, .{ -75, 0 }, .{ -70, -2 }, .{ -70, -4 }, .{ -74, -4 }, .{ -76, -2 }, .{ -79, -5 }, .{ -81, -4 } },
        &.{ .{ -72, 12 }, .{ -73, 10 }, .{ -72, 7 }, .{ -67, 6 }, .{ -68, 2 }, .{ -67, 1 }, .{ -70, 2 }, .{ -70, -4 }, .{ -73, -7 }, .{ -73, -10 }, .{ -69, -11 }, .{ -69, -17 }, .{ -71, -18 } },
        &.{ .{ -67, 1 }, .{ -66, 4 }, .{ -64, 4 }, .{ -60, 5 }, .{ -61, 7 }, .{ -60, 8 } },
        &.{ .{ -60, 5 }, .{ -60, 2 }, .{ -57, 2 }, .{ -56, 2 }, .{ -54, 2 }, .{ -52, 4 } },
        &.{ .{ -57, 2 }, .{ -58, 5 }, .{ -57, 6 } },
        &.{ .{ -54, 2 }, .{ -54, 6 } },
        &.{ .{ -69, -11 }, .{ -66, -10 }, .{ -61, -13 }, .{ -60, -16 }, .{ -58, -17 }, .{ -58, -20 }, .{ -55, -22 }, .{ -54, -25 }, .{ -58, -29 }, .{ -57, -32 }, .{ -58, -34 } },
        &.{ .{ -57, -30 }, .{ -54, -31 }, .{ -53, -33 } },
        &.{ .{ -58, -20 }, .{ -62, -19 }, .{ -63, -22 }, .{ -58, -25 }, .{ -58, -27 }, .{ -55, -27 }, .{ -54, -25 } },
        &.{ .{ -63, -22 }, .{ -67, -22 }, .{ -69, -25 }, .{ -70, -30 }, .{ -70, -35 }, .{ -71, -38 }, .{ -72, -43 }, .{ -71, -46 }, .{ -73, -50 }, .{ -72, -52 } },
        &.{ .{ -69, -17 }, .{ -68, -19 }, .{ -67, -22 } },
        &.{ .{ -117, 32 }, .{ -111, 31 }, .{ -108, 31 }, .{ -106, 32 }, .{ -104, 29 }, .{ -101, 30 }, .{ -99, 27 }, .{ -97, 26 } },
        &.{ .{ -124, 49 }, .{ -96, 49 }, .{ -95, 49 }, .{ -90, 48 }, .{ -84, 46 }, .{ -82, 43 }, .{ -79, 43 }, .{ -75, 45 }, .{ -71, 45 }, .{ -68, 47 }, .{ -67, 45 } },
        &.{ .{ -93, 15 }, .{ -91, 16 }, .{ -91, 18 }, .{ -89, 18 }, .{ -88, 18 } },
        &.{ .{ -89, 18 }, .{ -89, 15 }, .{ -90, 14 } },
        &.{ .{ -89, 15 }, .{ -88, 16 } },
        &.{ .{ -88, 13 }, .{ -86, 14 }, .{ -83, 15 } },
        &.{ .{ -86, 11 }, .{ -84, 11 }, .{ -83, 11 } },
        &.{ .{ -83, 8 }, .{ -83, 10 } },
        &.{ .{ -15, 28 }, .{ -9, 28 }, .{ -9, 27 }, .{ -5, 30 }, .{ -1, 32 }, .{ -2, 35 } },
        &.{ .{ -17, 21 }, .{ -13, 21 }, .{ -13, 23 }, .{ -12, 23 }, .{ -12, 26 }, .{ -9, 26 }, .{ -9, 28 } },
        &.{ .{ -9, 27 }, .{ -5, 25 }, .{ 2, 20 }, .{ 4, 19 }, .{ 11, 23 }, .{ 10, 30 }, .{ 9, 32 }, .{ 9, 36 }, .{ 8, 37 } },
        &.{ .{ 10, 30 }, .{ 11, 32 }, .{ 11, 33 } },
        &.{ .{ -9, 27 }, .{ -5, 25 }, .{ -6, 16 }, .{ -11, 16 }, .{ -12, 15 }, .{ -16, 16 } },
        &.{ .{ -17, 13 }, .{ -14, 13 }, .{ -16, 13 } },
        &.{ .{ -16, 12 }, .{ -12, 12 }, .{ -12, 15 } },
        &.{ .{ -12, 12 }, .{ -11, 10 }, .{ -8, 11 }, .{ -6, 10 }, .{ -4, 10 }, .{ -3, 12 }, .{ 0, 15 }, .{ 4, 15 }, .{ 4, 19 } },
        &.{ .{ -13, 9 }, .{ -11, 10 }, .{ -10, 7 }, .{ -8, 8 }, .{ -8, 4 } },
        &.{ .{ -10, 7 }, .{ -11, 7 } },
        &.{ .{ -8, 8 }, .{ -8, 11 } },
        &.{ .{ -4, 10 }, .{ 1, 11 }, .{ 2, 12 }, .{ 4, 13 }, .{ 8, 13 }, .{ 10, 14 }, .{ 13, 13 }, .{ 15, 14 }, .{ 16, 20 }, .{ 15, 23 }, .{ 11, 23 } },
        &.{ .{ -3, 10 }, .{ -3, 5 } },
        &.{ .{ 1, 11 }, .{ 1, 6 } },
        &.{ .{ 2, 12 }, .{ 3, 10 }, .{ 3, 6 } },
        &.{ .{ 15, 14 }, .{ 14, 10 }, .{ 12, 7 }, .{ 9, 5 }, .{ 9, 4 } },
        &.{ .{ 14, 10 }, .{ 16, 8 }, .{ 15, 4 }, .{ 16, 2 }, .{ 10, 2 } },
        &.{ .{ 15, 23 }, .{ 16, 23 }, .{ 24, 20 }, .{ 25, 20 }, .{ 25, 31 } },
        &.{ .{ 25, 22 }, .{ 36, 22 } },
        &.{ .{ 24, 20 }, .{ 23, 15 }, .{ 22, 13 }, .{ 23, 10 }, .{ 20, 9 }, .{ 18, 8 }, .{ 16, 8 } },
        &.{ .{ 23, 10 }, .{ 25, 8 }, .{ 27, 5 }, .{ 31, 4 }, .{ 34, 5 }, .{ 36, 4 }, .{ 39, 3 }, .{ 42, 4 }, .{ 41, -2 } },
        &.{ .{ 27, 5 }, .{ 22, 4 }, .{ 18, 4 }, .{ 15, 4 } },
        &.{ .{ 18, 4 }, .{ 18, 0 }, .{ 16, -3 }, .{ 13, -5 }, .{ 12, -5 } },
        &.{ .{ 12, -3 }, .{ 14, -1 }, .{ 13, 2 } },
        &.{ .{ 12, -6 }, .{ 17, -6 }, .{ 20, -7 }, .{ 22, -7 }, .{ 22, -11 }, .{ 24, -11 }, .{ 27, -12 }, .{ 29, -13 }, .{ 30, -9 }, .{ 29, -6 }, .{ 30, 0 }, .{ 31, 4 } },
        &.{ .{ 22, -11 }, .{ 22, -13 }, .{ 24, -13 }, .{ 23, -17 }, .{ 20, -18 }, .{ 14, -17 }, .{ 12, -17 } },
        &.{ .{ 12, -29 }, .{ 17, -29 }, .{ 20, -29 }, .{ 20, -22 }, .{ 21, -22 }, .{ 21, -18 }, .{ 24, -18 }, .{ 26, -18 }, .{ 29, -16 }, .{ 32, -15 }, .{ 33, -11 }, .{ 30, -9 } },
        &.{ .{ 20, -26 }, .{ 23, -26 }, .{ 26, -24 }, .{ 28, -22 }, .{ 26, -18 } },
        &.{ .{ 28, -22 }, .{ 31, -22 }, .{ 32, -17 }, .{ 32, -15 } },
        &.{ .{ 31, -22 }, .{ 32, -26 }, .{ 32, -27 } },
        &.{ .{ -9, 42 }, .{ -6, 42 }, .{ -7, 38 }, .{ -7, 37 } },
        &.{ .{ -2, 43 }, .{ 1, 42 }, .{ 3, 42 } },
        &.{ .{ 2, 51 }, .{ 5, 50 }, .{ 8, 49 }, .{ 7, 47 }, .{ 6, 46 }, .{ 7, 44 }, .{ 8, 44 } },
        &.{ .{ 4, 52 }, .{ 6, 51 }, .{ 7, 53 } },
        &.{ .{ 7, 47 }, .{ 10, 47 }, .{ 12, 47 }, .{ 14, 46 }, .{ 14, 45 } },
        &.{ .{ 10, 55 }, .{ 9, 54 }, .{ 12, 51 }, .{ 14, 51 }, .{ 16, 54 } },
        &.{ .{ 14, 51 }, .{ 12, 50 }, .{ 13, 48 }, .{ 17, 48 }, .{ 19, 49 }, .{ 22, 49 }, .{ 24, 48 }, .{ 29, 46 } },
        &.{ .{ 13, 48 }, .{ 12, 47 } },
        &.{ .{ 14, 46 }, .{ 17, 46 }, .{ 17, 48 } },
        &.{ .{ 17, 46 }, .{ 20, 46 }, .{ 22, 44 }, .{ 26, 44 }, .{ 29, 44 } },
        &.{ .{ 20, 46 }, .{ 22, 48 }, .{ 22, 50 }, .{ 24, 52 }, .{ 23, 54 }, .{ 20, 54 } },
        &.{ .{ 17, 46 }, .{ 19, 43 }, .{ 21, 41 }, .{ 24, 42 }, .{ 27, 42 }, .{ 28, 41 } },
        &.{ .{ 12, 59 }, .{ 12, 62 }, .{ 16, 66 }, .{ 20, 69 }, .{ 24, 68 }, .{ 24, 66 } },
        &.{ .{ 30, 70 }, .{ 28, 67 }, .{ 30, 64 }, .{ 31, 62 }, .{ 28, 60 } },
        &.{ .{ 23, 54 }, .{ 27, 56 }, .{ 27, 59 } },
        &.{ .{ 24, 52 }, .{ 30, 52 }, .{ 33, 53 }, .{ 36, 50 }, .{ 39, 48 }, .{ 38, 47 } },
    };
    try w.writeAll("<path stroke=\"#c0bbef\" stroke-opacity=\".36\" stroke-width=\"7.5\" d=\"");
    for (lines) |points| {
        var line = Line{ .w = w };
        for (points) |p| try line.vertex(project(@floatFromInt(p[0]), @floatFromInt(p[1])));
    }
    try w.writeAll("\"/>");
}

fn islands(w: *Writer) !void {
    // Small island chains omitted at 1:110 million.
    const locations = [_][2]f32{
        .{ -25, 17 },     .{ -24.5, 16.6 }, .{ -23, 16.7 },   .{ -22.8, 16 },   .{ -24.4, 14.9 }, .{ -23.6, 15.1 },
        .{ -18, 27.7 },   .{ -17.8, 28.6 }, .{ -17.2, 28 },   .{ -16.6, 28.3 }, .{ -15.6, 28 },   .{ -14, 28.4 },
        .{ -13.6, 29 },   .{ -17, 32.7 },   .{ -31.2, 39.5 }, .{ -28.7, 38.6 }, .{ -28.3, 38.5 }, .{ -27.1, 38.7 },
        .{ -25.5, 37.8 }, .{ -25.1, 37 },   .{ -64.7, 32.3 }, .{ -64.7, 18.4 }, .{ -63.1, 18 },   .{ -62.7, 17.3 },
        .{ -61.8, 17.1 }, .{ -61.6, 16.2 }, .{ -61.4, 15.4 }, .{ -61, 14.7 },   .{ -61, 13.9 },   .{ -61.2, 13.3 },
        .{ -59.5, 13.1 }, .{ -61.7, 12.1 }, .{ -60.7, 11.2 }, .{ -77.4, 25.1 }, .{ -78.4, 26.5 }, .{ -76.1, 24.4 },
        .{ -75.2, 23.4 }, .{ -73.6, 22.7 }, .{ -71.8, 21.7 }, .{ 2.9, 39.6 },   .{ 4, 40 },       .{ 1.4, 39 },
        .{ 14.4, 35.9 },  .{ -6.8, 62 },    .{ -1.3, 60.3 },  .{ -3, 59 },
    };
    for (locations, 0..) |loc, i| {
        const p = project(loc[0], loc[1]);
        const x = integer(10 * p.x);
        const y = integer(10 * p.y);
        try w.print("M{d} {d}l-6 7 5 6 8 -{d}z", .{ x, y, 6 + i % 6 });
    }
}

pub fn render(allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\<style>
        \\.earth-view {
        \\  position:fixed; inset:0; overflow:hidden; isolation:isolate; color-scheme:dark;
        \\  background:#000005; color:#9d9da0; font:14px/1.4 "Helvetica Neue",Arial,sans-serif;
        \\  --edge:max(32px,env(safe-area-inset-left)); --base:max(12px,env(safe-area-inset-bottom));
        \\}
        \\.earth-globe {position:absolute; top:45.42%; left:50%; transform:translate(-50%,-50%); width:min(96vw,83.333vh); width:min(96vw,83.333dvh); height:auto; display:block}
        \\.earth-globe.moving {will-change:transform}
        \\@keyframes earth-wind {from {stroke-dashoffset:0} to {stroke-dashoffset:-660}}
        \\.earth-view .wind-tracer {animation-name:earth-wind; animation-timing-function:linear; animation-iteration-count:infinite}
        \\.earth-view:has(#earth-pause:checked) .wind-tracer {animation-play-state:paused}
        \\.earth-view:has(#earth-grid:not(:checked)) .earth-grid,
        \\.earth-view:has(#earth-color:not(:checked)) .wind-color,
        \\.earth-view .motion-opt-in {display:none}
        \\.earth-view summary {list-style:none; display:flex; align-items:center; gap:9px; cursor:pointer; min-height:44px; user-select:none}
        \\.earth-view summary::-webkit-details-marker {display:none}
        \\.earth-view summary:hover,.earth-view details[open] summary {color:white}
        \\.earth-view :focus-visible {outline:2px solid #99dfed; outline-offset:3px}
        \\.earth-menu,.earth-app {position:absolute; bottom:var(--base)}
        \\.earth-menu {left:var(--edge); z-index:2}
        \\.earth-menu summary {font-size:20px; font-weight:400; letter-spacing:.1px; gap:10px}
        \\.earth-panel {position:absolute; bottom:100%; left:-10px; background:rgba(4,6,12,.94); color:#bcbcc5; padding:17px 20px;
        \\  width:min(300px,calc(100vw - 40px)); box-sizing:border-box; border-radius:5px; box-shadow:0 1px 12px #0006;
        \\  max-height:calc(100dvh - 84px); overflow:auto}
        \\.earth-panel p {margin:0 0 12px}
        \\.earth-panel strong {font-weight:400; font-size:17px; color:white}
        \\.earth-panel label {display:flex; gap:10px; align-items:center; min-height:40px; cursor:pointer; border-top:1px solid #ffffff19}
        \\.earth-panel label:hover {color:white}
        \\.earth-panel input {margin:0; width:16px; height:16px; accent-color:#79e9c6}
        \\.earth-panel small {display:block; margin-top:10px; font-size:12px; color:#94949e}
        \\.earth-scale {height:4px; margin:4px 0 0; background:linear-gradient(90deg,#202087,#1e7181,#208550,#28942a,#e5dc72)}
        \\.earth-legend {display:flex; justify-content:space-between; font-size:12px; margin:4px 0 12px}
        \\.earth-app {right:max(20px,env(safe-area-inset-right)); display:flex; align-items:center}
        \\.earth-app summary {gap:8px; font-size:14px}
        \\.earth-app .earth-panel {right:0; left:auto; width:min(266px,calc(100vw - 40px))}
        \\.earth-app .app-mark {border-radius:4px; opacity:.7}
        \\.earth-app summary:hover .app-mark {opacity:1}
        \\.earth-view:has(#earth-dismiss:checked) .earth-app {display:none}
        \\.earth-close {position:relative; cursor:pointer; width:40px; height:44px; display:grid; place-items:center}
        \\.earth-close input {position:absolute; inset:0; margin:0; width:100%; height:100%; opacity:0; cursor:pointer}
        \\.earth-close:hover {color:white}
        \\.earth-close:has(:focus-visible) {outline:2px solid #99dfed}
        \\@media(prefers-reduced-motion:reduce) {
        \\  .earth-view .wind-tracer {animation-play-state:paused}
        \\  .earth-view:has(#earth-play:checked) .wind-tracer {animation-play-state:running}
        \\  .earth-view .motion-opt-in {display:flex}
        \\  .earth-view .motion-default {display:none}
        \\}
        \\@media(max-width:620px),(max-height:550px) {
        \\  .earth-view {--edge:max(20px,env(safe-area-inset-left)); --base:max(5px,env(safe-area-inset-bottom))}
        \\  .earth-app {right:max(4px,env(safe-area-inset-right))}
        \\  .earth-app .earth-panel {right:12px}
        \\  .earth-menu[open] + .earth-app {display:none}
        \\}
        \\@media(orientation:portrait) {.earth-globe {top:47%}}
        \\</style>
        \\<section class="earth-view" aria-label="Earth wind study">
    );
    try globe(allocator, writer);
    try writer.writeAll(
        \\<details class="earth-menu">
        \\<summary>earth<svg width="18" height="14" viewBox="0 0 18 14" aria-hidden="true"><path stroke="currentColor" stroke-width="1.8" d="M.5 2h17M.5 7h17M.5 12h17"/></svg></summary>
        \\<div class="earth-panel">
        \\<p><strong>Surface wind</strong><br>25° N &nbsp; 25° W &nbsp; · &nbsp; Orthographic</p>
        \\<p>This fixed illustrative model shows Atlantic wind patterns. It does not show live weather.</p>
        \\<div class="earth-scale"></div><div class="earth-legend"><span>Calm</span><span>Strong wind</span></div>
        \\<label class="motion-default"><input type="checkbox" id="earth-pause">Pause wind</label>
        \\<label class="motion-opt-in"><input type="checkbox" id="earth-play">Animate wind</label>
        \\<label><input type="checkbox" id="earth-grid" checked>Latitude and longitude grid</label>
        \\<label><input type="checkbox" id="earth-color" checked>Wind speed colors</label>
        \\<small>Coastlines from Natural Earth · 1:110 million<br>Inland boundaries and small islands are approximate.</small>
        \\</div></details>
        \\<div class="earth-app">
        \\<details><summary>
        \\<svg class="app-mark" width="20" height="20" viewBox="0 0 20 20" aria-hidden="true">
        \\<defs><radialGradient id="earth-icon"><stop stop-color="#345a7a"/><stop offset=".44" stop-color="#56904b"/><stop offset=".75" stop-color="#85b95c"/><stop offset="1" stop-color="#356c67"/></radialGradient></defs>
        \\<path fill="url(#earth-icon)" d="M0 0h20v20H0z"/>
        \\<path fill="none" stroke="#b4e09e" stroke-width=".7" d="M-1 13Q2 2 9 5C21 10 4 19 6 10Q7 7 10 10M18 0Q5 0 12 4C27 14 6 23 2 14M-2 10Q4 -2 12 2M20 14Q14 23 4 18"/>
        \\</svg>get the app!</summary>
        \\<div class="earth-panel"><p><strong>earth</strong></p>For the original interactive map and app download options, visit <b>earth.nullschool.net</b>.</div>
        \\</details>
        \\<label class="earth-close"><input id="earth-dismiss" type="checkbox" aria-label="Dismiss app notice"><svg width="12" height="12" aria-hidden="true"><path stroke="currentColor" stroke-width="1.4" d="M2 2l8 8M2 10l8-8"/></svg></label>
        \\</div></section>
    );
}

test "orthographic center, north pole, equator and hidden hemisphere" {
    const center = project(-25, 25);
    try std.testing.expectApproxEqAbs(@as(f32, cx), center.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, cy), center.y, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), center.z, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 74.38), project(0, 90).y, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 604.62), project(-25, 0).y, 0.1);
    try std.testing.expect(project(155, -25).z < 0);
    var buf: [128]u8 = undefined;
    var w = Writer.fixed(&buf);
    var line = Line{ .w = &w };
    try line.vertex(project(155, -25));
    try std.testing.expectEqual(@as(usize, 0), w.buffered().len);
    try line.vertex(project(70, 0));
    try line.vertex(project(60, 0));
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "M11190 4360"));
}

test "all embedded Natural Earth lines project into a compact path" {
    var buf: [4096]u8 = undefined;
    var sink = Writer.Discarding.init(&buf);
    try std.testing.expectEqual(@as(usize, 134), try coasts(&sink.writer));
    try std.testing.expect(sink.fullCount() > 20000 and sink.fullCount() < 80000);
}

test "trade winds flow west and the North Atlantic low turns counterclockwise" {
    const allocator = std.testing.allocator;
    const field = try allocator.create(Field);
    defer allocator.destroy(field);
    field.init();
    const west = field.sample(.{ .x = 534, .y = 278 });
    const east = field.sample(.{ .x = 625, .y = 288 });
    const trades = field.sample(.{ .x = 596, .y = 491 });
    try std.testing.expect(west.v > 0 and east.v < 0);
    try std.testing.expect(trades.u < -0.75);
    try std.testing.expect(east.speed > trades.speed);
}

test "self-contained body fragment stays under the SVG size budget" {
    const buf = try std.testing.allocator.alloc(u8, 5_000_000);
    defer std.testing.allocator.free(buf);
    var w = Writer.fixed(buf);
    try render(std.testing.allocator, &w);
    const html = w.buffered();
    try std.testing.expect(std.mem.startsWith(u8, html, "<style>"));
    try std.testing.expect(std.mem.endsWith(u8, html, "</section>"));
    for ([_][]const u8{ "<script", "<main", "<body", "<html", "<image", "<img", "href=" }) |tag| {
        try std.testing.expect(std.mem.find(u8, html, tag) == null);
    }
    for ([_][]const u8{ "stroke-dashoffset", "prefers-reduced-motion", "earth-pause", "earth-grid", "fixed illustrative model" }) |marker| {
        try std.testing.expect(std.mem.find(u8, html, marker) != null);
    }
    var short = Writer.fixed(buf[0..64]);
    try std.testing.expectError(error.WriteFailed, render(std.testing.allocator, &short));
}
