const std = @import("std");
const assert = std.debug.assert;

pub const MAX_GRID_COLS: u32 = 16;
pub const MAX_GRID_ROWS: u32 = 64;
pub const MAX_GRID_CELLS: u32 = 256;

pub const TrackKind = enum(u8) {
    fixed_px,
    fr,
};

pub const TrackSpec = struct {
    kind: TrackKind = .fr,
    value: f32 = 1.0,

    pub fn px(v: f32) TrackSpec {
        assert(std.math.isFinite(v) and v >= 0.0);
        return .{ .kind = .fixed_px, .value = v };
    }

    pub fn fr(v: f32) TrackSpec {
        assert(std.math.isFinite(v) and v >= 0.0);
        return .{ .kind = .fr, .value = v };
    }
};

pub const CellPlacement = struct {
    id: u32 = 0,
    col: u16 = 0,
    row: u16 = 0,
    col_span: u16 = 1,
    row_span: u16 = 1,
};

pub const SolvedCell = struct {
    id: u32 = 0,
    rect: [4]f32 = .{ 0, 0, 0, 0 },
};

/// Static-capacity 2D grid layout solver supporting mixed fixed-pixel (`px`)
/// and fractional (`fr`) column/row tracks, multi-cell spans, and padding/gap.
/// Zero recursion, zero heap allocations.
pub const GridSolver = struct {
    cols: [MAX_GRID_COLS]TrackSpec = @splat(.{}),
    col_count: u32 = 0,
    rows: [MAX_GRID_ROWS]TrackSpec = @splat(.{}),
    row_count: u32 = 0,

    col_offsets: [MAX_GRID_COLS]f32 = @splat(0.0),
    col_sizes: [MAX_GRID_COLS]f32 = @splat(0.0),
    row_offsets: [MAX_GRID_ROWS]f32 = @splat(0.0),
    row_sizes: [MAX_GRID_ROWS]f32 = @splat(0.0),

    placements: [MAX_GRID_CELLS]CellPlacement = @splat(.{}),
    solved: [MAX_GRID_CELLS]SolvedCell = @splat(.{}),
    cell_count: u32 = 0,

    pub fn reset(self: *GridSolver) void {
        self.col_count = 0;
        self.row_count = 0;
        self.cell_count = 0;
    }

    pub fn setColumns(self: *GridSolver, specs: []const TrackSpec) void {
        assert(specs.len <= MAX_GRID_COLS);
        self.col_count = @intCast(specs.len);
        @memcpy(self.cols[0..specs.len], specs);
    }

    pub fn setRows(self: *GridSolver, specs: []const TrackSpec) void {
        assert(specs.len <= MAX_GRID_ROWS);
        self.row_count = @intCast(specs.len);
        @memcpy(self.rows[0..specs.len], specs);
    }

    pub fn place(self: *GridSolver, item: CellPlacement) error{GridCellsFull}!void {
        assert(item.col_span >= 1 and item.row_span >= 1);
        assert(@as(u32, item.col) + @as(u32, item.col_span) <= self.col_count);
        assert(@as(u32, item.row) + @as(u32, item.row_span) <= self.row_count);
        if (self.cell_count >= MAX_GRID_CELLS) return error.GridCellsFull;
        self.placements[self.cell_count] = item;
        self.cell_count += 1;
    }

    pub fn solve(
        self: *GridSolver,
        origin_x: f32,
        origin_y: f32,
        container_w: f32,
        container_h: f32,
        padding: f32,
        col_gap: f32,
        row_gap: f32,
    ) []const SolvedCell {
        assert(std.math.isFinite(container_w) and container_w >= 0.0);
        assert(std.math.isFinite(container_h) and container_h >= 0.0);
        assert(std.math.isFinite(padding) and padding >= 0.0);
        assert(std.math.isFinite(col_gap) and col_gap >= 0.0);
        assert(std.math.isFinite(row_gap) and row_gap >= 0.0);

        const inner_w = @max(0.0, container_w - padding * 2.0);
        const inner_h = @max(0.0, container_h - padding * 2.0);

        solveAxis(
            self.cols[0..self.col_count],
            origin_x + padding,
            inner_w,
            col_gap,
            self.col_offsets[0..self.col_count],
            self.col_sizes[0..self.col_count],
        );
        solveAxis(
            self.rows[0..self.row_count],
            origin_y + padding,
            inner_h,
            row_gap,
            self.row_offsets[0..self.row_count],
            self.row_sizes[0..self.row_count],
        );

        var i: u32 = 0;
        while (i < self.cell_count) : (i += 1) {
            const p = self.placements[i];
            const c0: u32 = p.col;
            const c1: u32 = c0 + p.col_span - 1;
            const r0: u32 = p.row;
            const r1: u32 = r0 + p.row_span - 1;

            const x = self.col_offsets[c0];
            const y = self.row_offsets[r0];
            const w = (self.col_offsets[c1] + self.col_sizes[c1]) - x;
            const h = (self.row_offsets[r1] + self.row_sizes[r1]) - y;
            self.solved[i] = .{
                .id = p.id,
                .rect = .{ x, y, @max(0.0, w), @max(0.0, h) },
            };
        }
        return self.solved[0..self.cell_count];
    }

    pub fn rectForId(self: *const GridSolver, id: u32) ?[4]f32 {
        var i: u32 = 0;
        while (i < self.cell_count) : (i += 1) {
            if (self.solved[i].id == id) return self.solved[i].rect;
        }
        return null;
    }
};

fn solveAxis(
    tracks: []const TrackSpec,
    start: f32,
    available: f32,
    gap: f32,
    offsets: []f32,
    sizes: []f32,
) void {
    if (tracks.len == 0) return;
    const total_gaps = if (tracks.len > 1) gap * @as(f32, @floatFromInt(tracks.len - 1)) else 0.0;
    var fixed_sum: f32 = 0.0;
    var fr_sum: f32 = 0.0;

    for (tracks) |t| {
        switch (t.kind) {
            .fixed_px => fixed_sum += t.value,
            .fr => fr_sum += t.value,
        }
    }

    const rem = @max(0.0, available - total_gaps - fixed_sum);
    const px_per_fr = if (fr_sum > 0.0) rem / fr_sum else 0.0;

    var cursor = start;
    var i: usize = 0;
    while (i < tracks.len) : (i += 1) {
        const sz = switch (tracks[i].kind) {
            .fixed_px => tracks[i].value,
            .fr => tracks[i].value * px_per_fr,
        };
        offsets[i] = cursor;
        sizes[i] = sz;
        cursor += sz + gap;
    }
}

test "grid solver computes fixed and fractional tracks with multi-column and multi-row spans" {
    var grid: GridSolver = .{};
    grid.reset();
    grid.setColumns(&.{
        TrackSpec.px(200.0),
        TrackSpec.fr(1.0),
        TrackSpec.fr(2.0),
    });
    grid.setRows(&.{
        TrackSpec.px(60.0),
        TrackSpec.fr(1.0),
    });

    try grid.place(.{ .id = 10, .col = 0, .row = 0, .col_span = 3, .row_span = 1 });
    try grid.place(.{ .id = 20, .col = 0, .row = 1, .col_span = 1, .row_span = 1 });
    try grid.place(.{ .id = 30, .col = 1, .row = 1, .col_span = 2, .row_span = 1 });

    // 860 total width, 10 padding -> 840 inner. 2 gaps of 20 = 40 -> 800 for tracks.
    // Col 0 = 200, remaining 600 split 1fr : 2fr -> Col 1 = 200, Col 2 = 400.
    _ = grid.solve(0.0, 0.0, 860.0, 500.0, 10.0, 20.0, 20.0);

    const header = grid.rectForId(10) orelse return error.MissingCell;
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), header[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 840.0), header[2], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 60.0), header[3], 0.01);

    const main_area = grid.rectForId(30) orelse return error.MissingCell;
    // Col 1 starts at 10 + 200 + 20 = 230; width = 200 + 20 + 400 = 620.
    try std.testing.expectApproxEqAbs(@as(f32, 230.0), main_area[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 620.0), main_area[2], 0.01);
}
