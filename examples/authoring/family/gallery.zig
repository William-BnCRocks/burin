const std = @import("std");
const Writer = std.Io.Writer;

pub fn draw(w: *Writer) !void {
    var sky = std.Random.Xoshiro256.init(81);
    const rng = sky.random();
    try w.writeAll(
        \\<svg aria-hidden="true" viewBox="0 0 900 400" preserveAspectRatio="none" style="position:absolute;inset:0;width:100%;height:68%" fill="#fff5cc">
        \\<path stroke="#fff5cc" stroke-linecap="round" stroke-width="2.2" opacity=".65" d="
    );
    for (0..100) |_| {
        try w.print("M{d} {d}h.2", .{ rng.uintLessThan(u16, 900), rng.uintLessThan(u16, 324) });
    }
    try w.writeAll(
        \\"/><path d="M66 151q2 21 15 22-13 1-15 22-2-21-15-22 13-1 15-22M705 194q2 14 12 15-10 1-12 15-2-14-12-15 10-1 12-15M829 37q1 11 9 12-8 1-9 12-1-11-9-12 8-1 9-12"/>
        \\</svg>
        \\<div aria-hidden="true" style="position:absolute;left:50%;top:39%;height:33%;aspect-ratio:1;transform:translateX(-50%);border-radius:50%;background:linear-gradient(#fffce4,#ffe2ae 55%,#ffb187);box-shadow:0 0 30px #ffce90,0 0 80px #ff98c2;outline:1px solid #fff3e38c;outline-offset:min(2.6cqw,22px)"></div>
        \\<svg aria-hidden="true" viewBox="0 0 900 400" preserveAspectRatio="none" style="position:absolute;inset:0;width:100%;height:68%">
    );
    // Successively closer ridges, with a little broken rock along the skyline.
    try ridge(w, rng, "#bd68b0", &.{ 232, 298, 276, 305, 298, 340, 332, 371, 380, 346, 334, 290, 271, 260, 203, 216 });
    try ridge(w, rng, "#8741ad", &.{ 246, 302, 331, 312, 352, 361, 381, 394, 410, 359, 373, 325, 300, 319, 288, 253 });
    try ridge(w, rng, "#492390", &.{ 301, 314, 354, 347, 372, 377, 389, 407, 410, 386, 379, 345, 347, 322, 306, 274 });
    try ridge(w, rng, "#23124f", &.{ 323, 351, 364, 393, 402, 410, 412, 410, 416, 420, 401, 387, 369, 362, 331, 326 });
    try w.writeAll(
        \\</svg>
        \\<div aria-hidden="true" style="position:absolute;inset:40% 0 32%;background:radial-gradient(ellipse 42% 76% at 50% 100%,#ffcca0aa,#fb91b548 53%,transparent)"></div>
        \\<svg aria-hidden="true" viewBox="0 0 900 190" preserveAspectRatio="none" style="position:absolute;inset:68% 0 0;width:100%;height:32%;background:radial-gradient(ellipse 27% 72% at 50% 0,#ffe0aa,#eb80b5 23%,#9255db77 63%,transparent),linear-gradient(#8848d6,#482287 30%,#25114f 61%,#170c38)" stroke-linecap="round">
        \\<path stroke="#dfabf9" opacity=".46" d="
    );
    for (0..100) |_| {
        try w.print("M{d} {d}h{d}", .{ rng.uintLessThan(u16, 900), rng.uintLessThan(u8, 90), rng.uintLessThan(u8, 53) + 4 });
    }
    try w.writeAll(
        \\"/><path stroke="#fff1bb" stroke-width="2" d="
    );
    for (0..60) |i| {
        const spread: u16 = @intCast(92 - i);
        const x = 450 - spread + rng.uintLessThan(u16, spread * 2);
        const width = rng.uintLessThan(u16, spread / 2);
        try w.print("M{d} {d}h{d}", .{ x - width / 2, i * i / 44, width });
    }
    try w.writeAll("\"/></svg>");
}

fn ridge(w: *Writer, rng: std.Random, color: []const u8, heights: *const [16]i16) !void {
    try w.print("<path fill=\"{s}\" d=\"M0 430", .{color});
    for (heights[0..15], heights[1..], 0..) |a, b, i| {
        for (0..10) |j| {
            const y = a + @divTrunc((b - a) * @as(i16, @intCast(j)), 10);
            try w.print(" {d} {d}", .{ i * 60 + j * 6, y + rng.intRangeAtMost(i16, -5, 5) });
        }
    }
    try w.print(" 900 {d}V430Z\"/>", .{heights[15]});
}
