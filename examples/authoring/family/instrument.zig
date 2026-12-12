const std = @import("std");
const grid = @import("burin").grid;
const Writer = std.Io.Writer;

pub fn draw(w: *Writer) !void {
    try w.writeAll(
        \\<div aria-hidden="true" style="position:absolute;inset:0 5% 85%;display:flex;align-items:center;gap:.7em;font:bold clamp(10px,2.2cqw,18px) 'Courier New',monospace;letter-spacing:.1em">
        \\<span style="width:.72em;aspect-ratio:1;border-radius:50%;background:#ff7138;box-shadow:0 0 .8em #ff5c2488"></span>LIVE
        \\<svg viewBox="0 0 96 10" preserveAspectRatio="xMaxYMid meet" style="width:34%;max-height:50%;margin-left:auto" fill="none" stroke-width="4" stroke-dasharray="2.8 1.2"><path stroke="#384044" d="M0 2H96M0 8H96"/><path stroke="#a9f8c5" d="M0 2H68M0 8H56"/><path stroke="#ff7138" d="M68 2H80M56 8H64"/></svg>
        \\</div>
        \\<svg aria-hidden="true" viewBox="0 0 720 226" preserveAspectRatio="none" style="position:absolute;left:5%;width:90%;top:15%;height:44%;background:radial-gradient(ellipse at center,#103831,#071816 72%);box-shadow:0 1px #485152,0 -2px 1px #030809" fill="none">
    );
    try graticule(w);
    // Superimposed sweeps share the trigger point at (450,113).
    try w.writeAll(
        \\<g stroke="#69ffbb" stroke-width="1.55">
    );
    var i: i32 = -14;
    while (i <= 14) : (i += 1) {
        if (i == 0) {
            try w.writeAll(
                \\<path stroke="#e6ffac" stroke-width="2.6" style="filter:drop-shadow(0 0 4px #7fff84)"
            );
        } else {
            const opacity = 0.92 - @as(f32, @floatFromInt(@abs(i))) * 0.047;
            try w.print("<path opacity=\"{d:.2}\"", .{opacity});
        }
        try w.print(
            \\ d="M0 113C70 113 80 {d} {d} 113S220 {d} {d} 113S335 {d} {d} 113Q422 {d} 450 113C504 {d} {d} {d} 596 113S680 113 720 113"/>
        , .{
            41 + i * 4,
            152 - i,
            188 - i * 4,
            280 + i * 2,
            32 + i * 4,
            388 - i,
            206 - i * 5,
            -17 + i * 8,
            535 + i * 2,
            218 - i * 8,
        });
    }
    try w.writeAll(
        \\</g>
        \\<path stroke="#ff7945" stroke-width="1.5" stroke-dasharray="5 4" d="M450 0V226"/><path fill="#ff7945" d="M440 0h20l-10 12zM440 226h20l-10-12z"/><circle fill="#ff7945" stroke="#111919" stroke-width="2" cx="450" cy="113" r="6"/>
        \\</svg>
    );
}

fn graticule(w: *Writer) !void {
    var layout: grid.GridSolver = .{};
    layout.setColumns(&@as([16]grid.TrackSpec, @splat(.{})));
    layout.setRows(&@as([6]grid.TrackSpec, @splat(.{})));
    _ = layout.solve(0, 0, 720, 226, 0, 0, 0);

    try w.writeAll("<path stroke=\"#295147\" d=\"");
    for (layout.col_offsets[0..layout.col_count]) |x|
        try w.print("M{d} 0v226", .{x});
    for (layout.row_offsets[0..layout.row_count]) |y|
        try w.print("M0 {d:.1}h720", .{y});
    try w.writeAll(
        \\"/><path stroke="#599380" d="M0 113h720M360 0v226
    );
    for (layout.col_offsets[0..layout.col_count]) |x| {
        for (0..5) |tick| {
            const dx = layout.col_sizes[0] * @as(f32, @floatFromInt(tick)) / 5;
            try w.print("M{d} 109v8", .{x + dx});
        }
    }
    try w.writeAll("\"/>");
}
