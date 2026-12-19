const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const layout = @import("layout.zig");
const Instance = instance.Instance;
const Kind = instance.Kind;

pub const GRID_COLS: u32 = 30;
pub const GRID_ROWS: u32 = 17;
pub const TILE_SIZE: u32 = 32;
pub const MAX_CELLS: u32 = GRID_COLS * GRID_ROWS; // 510 tiles covering 960x544
pub const MAX_BIN_NODES: u32 = 4096;
pub const MAX_CELL_ENTRIES: u32 = 16384;

pub const Error = error{
    TooManyInstances,
    BinOverflow,
};

pub const CellRange = struct {
    start: u32 = 0,
    count: u16 = 0,
    pad: u16 = 0,
};

/// Static-capacity 2D spatial tile accelerator for O(1) per-tile SDF instance
/// culling and sub-microsecond pointer hit-testing.
/// Zero heap allocations, zero recursion, explicit upper bounds.
pub const SpatialGrid = struct {
    viewport_w: u32 = 960,
    viewport_h: u32 = 540,
    cols: u32 = GRID_COLS,
    rows: u32 = GRID_ROWS,
    has_atlas_baseline: bool = false,
    last_glyph_atlas_gen: u32 = 0,
    last_image_atlas_gen: u32 = 0,
    last_glyph_atlas_ptr: usize = 0,
    last_image_atlas_ptr: usize = 0,
    /// Frame inputs outside the draw list that the retained pixels depend on.
    last_scale_factor: f32 = 1,
    last_clear: [4]f32 = @splat(0),
    last_backdrop_scratch: bool = false,
    cells: [MAX_CELLS]CellRange = @splat(.{}),
    counts: [MAX_CELLS]u16 = @splat(0),
    cursors: [MAX_CELLS]u32 = @splat(0),
    entries: [MAX_CELL_ENTRIES]u16 = @splat(0),
    entry_count: u32 = 0,
    instance_count: u32 = 0,

    fn tileCount(extent: u32, limit: u32) u32 {
        assert(extent > 0);
        return @min(limit, 1 + (extent - 1) / TILE_SIZE);
    }

    pub fn init(viewport_w: u32, viewport_h: u32) SpatialGrid {
        assert(viewport_w > 0 and viewport_h > 0);
        const cols: u32 = tileCount(viewport_w, GRID_COLS);
        const rows: u32 = tileCount(viewport_h, GRID_ROWS);
        assert(cols > 0 and rows > 0);
        assert(@as(usize, cols) * @as(usize, rows) <= MAX_CELLS);
        return .{
            .viewport_w = viewport_w,
            .viewport_h = viewport_h,
            .cols = cols,
            .rows = rows,
        };
    }

    /// Retargets the grid to a new viewport in place, keeping atlas baselines.
    /// A size change empties the bins and returns true.
    pub fn setViewport(self: *SpatialGrid, viewport_w: u32, viewport_h: u32) bool {
        assert(viewport_w > 0 and viewport_h > 0);
        if (viewport_w == self.viewport_w and viewport_h == self.viewport_h) return false;
        self.viewport_w = viewport_w;
        self.viewport_h = viewport_h;
        self.cols = tileCount(viewport_w, GRID_COLS);
        self.rows = tileCount(viewport_h, GRID_ROWS);
        self.reset();
        return true;
    }

    pub fn reset(self: *SpatialGrid) void {
        const active_cells: usize = @as(usize, self.cols) * @as(usize, self.rows);
        assert(active_cells <= MAX_CELLS);
        @memset(self.cells[0..active_cells], .{});
        @memset(self.counts[0..active_cells], 0);
        @memset(self.cursors[0..active_cells], 0);
        self.entry_count = 0;
        self.instance_count = 0;
    }

    /// Whether the CPU raster leaves every pixel untouched. It skips rect and
    /// image layers at or below 0.001 alpha, but a specular rim paints without
    /// any of them, and other kinds blend any positive fill, which moves
    /// color bytes over a transparent clear.
    fn paintsNothing(inst: *const Instance, k: Kind) bool {
        if (inst.border_rgba[3] > 0.001 or inst.shadow_rgba[3] > 0.001) return false;
        return switch (k) {
            .backdrop_blur => false,
            .rect => !inst.specularRimEnabled() and inst.fill_rgba[3] <= 0.001,
            .image => inst.fill_rgba[3] <= 0.001,
            else => inst.fill_rgba[3] <= 0,
        };
    }

    fn expandedBounds(inst: *const Instance, vw: f32, vh: f32) ?[4]f32 {
        const k = std.enums.fromInt(Kind, inst.kind) orelse return null;
        if (paintsNothing(inst, k)) return null;
        const pad = if (k == .rect) inst.rectVisualPad() else inst.border_width + inst.shadow_blur * 1.5 + @abs(inst.shadow_offset_x) + @abs(inst.shadow_offset_y) + 2.0;
        var bx0: f32 = 0;
        var by0: f32 = 0;
        var bx1: f32 = 0;
        var by1: f32 = 0;
        switch (k) {
            .segment => {
                bx0 = @min(inst.rect[0], inst.rect[2]) - pad;
                by0 = @min(inst.rect[1], inst.rect[3]) - pad;
                bx1 = @max(inst.rect[0], inst.rect[2]) + pad;
                by1 = @max(inst.rect[1], inst.rect[3]) + pad;
            },
            .shard => {
                bx0 = @min(@min(inst.rect[0], inst.rect[2]), inst.radii[0]) - pad;
                by0 = @min(@min(inst.rect[1], inst.rect[3]), inst.radii[1]) - pad;
                bx1 = @max(@max(inst.rect[0], inst.rect[2]), inst.radii[0]) + pad;
                by1 = @max(@max(inst.rect[1], inst.rect[3]), inst.radii[1]) + pad;
                if (inst.clipEnabled()) {
                    if (inst.clip_rect[2] <= 0.0 or inst.clip_rect[3] <= 0.0) return null;
                    bx0 = @max(bx0, inst.clip_rect[0]);
                    by0 = @max(by0, inst.clip_rect[1]);
                    bx1 = @min(bx1, inst.clip_rect[0] + inst.clip_rect[2]);
                    by1 = @min(by1, inst.clip_rect[1] + inst.clip_rect[3]);
                }
            },
            .arc => {
                const r = inst.rect[2] + inst.rect[3] + inst.radii[2] + pad;
                bx0 = inst.rect[0] - r;
                by0 = inst.rect[1] - r;
                bx1 = inst.rect[0] + r;
                by1 = inst.rect[1] + r;
            },
            else => {
                bx0 = inst.rect[0] - pad;
                by0 = inst.rect[1] - pad;
                bx1 = inst.rect[0] + inst.rect[2] + pad;
                by1 = inst.rect[1] + inst.rect[3] + pad;
            },
        }
        const x0 = @max(0.0, bx0);
        const y0 = @max(0.0, by0);
        const x1 = @min(vw, bx1);
        const y1 = @min(vh, by1);
        if (x1 <= x0 or y1 <= y0) return null;
        return .{ x0, y0, x1, y1 };
    }

    fn cellSpan(self: *const SpatialGrid, bounds: [4]f32) [4]u32 {
        const ts: f32 = @floatFromInt(TILE_SIZE);
        const c0: u32 = @min(self.cols - 1, @as(u32, @intFromFloat(@max(0.0, @floor(bounds[0] / ts)))));
        const r0: u32 = @min(self.rows - 1, @as(u32, @intFromFloat(@max(0.0, @floor(bounds[1] / ts)))));
        const c1: u32 = @min(self.cols - 1, @as(u32, @intFromFloat(@max(0.0, @floor(@max(0.0, bounds[2] - 0.001) / ts)))));
        const r1: u32 = @min(self.rows - 1, @as(u32, @intFromFloat(@max(0.0, @floor(@max(0.0, bounds[3] - 0.001) / ts)))));
        assert(c0 <= c1 and c1 < self.cols);
        assert(r0 <= r1 and r1 < self.rows);
        return .{ c0, r0, c1, r1 };
    }

    /// Two-pass counting bin build over `instances`:
    /// Pass 1 counts per-cell overlap; Pass 2 computes prefix offsets and writes sorted painter order.
    pub fn build(self: *SpatialGrid, instances: []const Instance) Error!void {
        if (instances.len > MAX_BIN_NODES) return Error.TooManyInstances;
        self.reset();
        self.instance_count = @intCast(instances.len);

        const vw: f32 = @floatFromInt(self.viewport_w);
        const vh: f32 = @floatFromInt(self.viewport_h);

        // Pass 1: count entries per tile.
        var idx: usize = 0;
        while (idx < instances.len) : (idx += 1) {
            const b = expandedBounds(&instances[idx], vw, vh) orelse continue;
            const span = self.cellSpan(b);
            var r: u32 = span[1];
            while (r <= span[3]) : (r += 1) {
                var c: u32 = span[0];
                while (c <= span[2]) : (c += 1) {
                    const cell_idx = r * self.cols + c;
                    self.counts[cell_idx] +|= 1;
                }
            }
        }

        // Prefix sum across active cells.
        const active_cells: u32 = self.cols * self.rows;
        var running: u32 = 0;
        var ci: u32 = 0;
        while (ci < active_cells) : (ci += 1) {
            const cnt = self.counts[ci];
            if (running + @as(u32, cnt) > MAX_CELL_ENTRIES) return Error.BinOverflow;
            self.cells[ci] = .{ .start = running, .count = cnt };
            self.cursors[ci] = running;
            running += @as(u32, cnt);
        }
        self.entry_count = running;
        assert(self.entry_count <= MAX_CELL_ENTRIES);

        // Pass 2: populate painter-ordered instance indices into each tile slice.
        idx = 0;
        while (idx < instances.len) : (idx += 1) {
            const b = expandedBounds(&instances[idx], vw, vh) orelse continue;
            const span = self.cellSpan(b);
            var r: u32 = span[1];
            while (r <= span[3]) : (r += 1) {
                var c: u32 = span[0];
                while (c <= span[2]) : (c += 1) {
                    const cell_idx = r * self.cols + c;
                    const write_pos = self.cursors[cell_idx];
                    assert(write_pos < self.entry_count);
                    self.entries[write_pos] = @intCast(idx);
                    self.cursors[cell_idx] = write_pos + 1;
                }
            }
        }
    }

    /// Returns the painter-ordered slice of instance indices overlapping tile `(col, row)`.
    pub fn queryTile(self: *const SpatialGrid, col: u32, row: u32) []const u16 {
        if (col >= self.cols or row >= self.rows) return &.{};
        const cell = self.cells[row * self.cols + col];
        return self.entries[cell.start .. cell.start + @as(u32, cell.count)];
    }

    /// Returns the topmost (reverse-painter) instance index whose `rect` contains `(px, py)`.
    pub fn hitTestTopmost(self: *const SpatialGrid, instances: []const Instance, px: f32, py: f32) ?u16 {
        if (!std.math.isFinite(px) or !std.math.isFinite(py) or px < 0.0 or py < 0.0) return null;
        if (px >= @as(f32, @floatFromInt(GRID_COLS * TILE_SIZE)) or py >= @as(f32, @floatFromInt(GRID_ROWS * TILE_SIZE))) return null;
        const ts: f32 = @floatFromInt(TILE_SIZE);
        const col: u32 = @intFromFloat(@floor(px / ts));
        const row: u32 = @intFromFloat(@floor(py / ts));
        const bucket = self.queryTile(col, row);
        var i: usize = bucket.len;
        while (i > 0) {
            i -= 1;
            const inst_idx = bucket[i];
            assert(inst_idx < instances.len);
            const inst = &instances[inst_idx];
            if (layout.instanceContainsPoint(inst, px, py)) return inst_idx;
        }
        return null;
    }
};

test "spatial grid two-pass prefix binning and reverse-painter hit test" {
    var insts: [4]Instance = @splat(.{});
    insts[0] = .{ .node_id = 10, .rect = .{ 10, 10, 50, 50 }, .fill_rgba = .{ 1, 1, 1, 1.0 } };
    insts[1] = .{ .node_id = 20, .rect = .{ 20, 20, 50, 50 }, .fill_rgba = .{ 1, 1, 1, 1.0 } }; // overlaps insts[0] on top
    insts[2] = .{ .node_id = 30, .rect = .{ 500, 300, 40, 40 }, .fill_rgba = .{ 1, 1, 1, 1.0 } };
    insts[3] = .{ .node_id = 40, .rect = .{ 10, 10, 50, 50 }, .fill_rgba = .{ 0, 0, 0, 0.0 } }; // invisible, culled

    var grid = SpatialGrid.init(960, 540);
    try grid.build(&insts);
    try std.testing.expect(grid.entry_count > 0);

    // Topmost hit at (25, 25) must return index 1 (node 20), not index 0 or invisible index 3.
    const hit_overlap = grid.hitTestTopmost(&insts, 25.0, 25.0);
    try std.testing.expectEqual(@as(?u16, 1), hit_overlap);

    // Hit at (12, 12) is only inside insts[0].
    const hit_base = grid.hitTestTopmost(&insts, 12.0, 12.0);
    try std.testing.expectEqual(@as(?u16, 0), hit_base);

    // Hit at distant tile (510, 310) hits insts[2].
    const hit_far = grid.hitTestTopmost(&insts, 510.0, 310.0);
    try std.testing.expectEqual(@as(?u16, 2), hit_far);

    // Empty region returns null in O(1).
    try std.testing.expectEqual(@as(?u16, null), grid.hitTestTopmost(&insts, 850.0, 480.0));
}

test "spatial grid hitTestTopmost respects instance clip_rect" {
    var insts: [2]Instance = @splat(.{});
    insts[0] = .{ .node_id = 10, .rect = .{ 0, 0, 64, 64 }, .fill_rgba = .{ 1, 0, 0, 1 } };
    insts[1] = .{
        .node_id = 20,
        .rect = .{ 0, 0, 64, 64 },
        .clip_rect = .{ 0, 0, 8, 8 },
        .flags = Instance.FLAG_CLIP_ENABLED,
        .fill_rgba = .{ 0, 1, 0, 1 },
    };
    var grid = SpatialGrid.init(128, 128);
    try grid.build(&insts);
    try std.testing.expectEqual(@as(?u16, 1), grid.hitTestTopmost(&insts, 4.0, 4.0));
    try std.testing.expectEqual(@as(?u16, 0), grid.hitTestTopmost(&insts, 24.0, 24.0));
    try std.testing.expectEqual(@as(?u16, 0), grid.hitTestTopmost(&insts, 8, 4));
    try std.testing.expectEqual(@as(?u16, 0), grid.hitTestTopmost(&insts, 4, 8));
}

test "spatial grid uses the same edge rule as linear picking" {
    const linear = @import("hit_test.zig");
    var insts = [_]Instance{
        .{ .node_id = 1, .rect = .{ 0, 0, 50, 50 }, .fill_rgba = .{ 1, 0, 0, 1 } },
        .{ .node_id = 2, .rect = .{ 5, 5, 15, 15 }, .fill_rgba = .{ 0, 1, 0, 1 } },
    };
    var grid = SpatialGrid.init(128, 128);
    for ([_]u32{ 0, layout.FLAG_LAYOUT_HIT }) |flags| {
        insts[1].flags = flags;
        try grid.build(&insts);
        for ([_][2]f32{ .{ 20, 12 }, .{ 12, 20 }, .{ 20, 20 } }) |pt| {
            const idx = grid.hitTestTopmost(&insts, pt[0], pt[1]).?;
            try std.testing.expectEqual(@as(u16, if (flags == 0) 1 else 0), idx);
            try std.testing.expectEqual(linear.hitTest(&insts, pt[0], pt[1]).?, insts[idx].node_id);
        }
    }
}

test "spatial grid viewport retarget respects the cap and empties stale bins" {
    const insts = [_]Instance{.{ .rect = .{ 100, 70, 20, 20 }, .fill_rgba = .{ 1, 1, 1, 1 } }};
    var grid = SpatialGrid.init(129, 99);
    try grid.build(&insts);
    grid.has_atlas_baseline = true;
    try std.testing.expect(!grid.setViewport(129, 99));
    try std.testing.expectEqual(@as(usize, 1), grid.queryTile(3, 2).len);
    try std.testing.expect(grid.setViewport(33, 37));
    try std.testing.expectEqual(@as(u32, 2), grid.cols);
    try std.testing.expectEqual(@as(u32, 2), grid.rows);
    try std.testing.expectEqual(@as(usize, 0), grid.queryTile(3, 2).len);
    try std.testing.expect(grid.has_atlas_baseline);
    try std.testing.expect(grid.setViewport(std.math.maxInt(u32), std.math.maxInt(u32)));
    try std.testing.expectEqual(GRID_COLS, grid.cols);
    try std.testing.expectEqual(GRID_ROWS, grid.rows);
    try std.testing.expect(grid.setViewport(129, 99));
    try grid.build(&insts);
    try std.testing.expectEqual(@as(?u16, 0), grid.hitTestTopmost(&insts, 110, 80));
}
