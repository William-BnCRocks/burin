const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");

pub const MAX_COLUMNS: u32 = 12;
pub const MAX_ROWS: u32 = 256;
pub const MAX_CELL_BYTES: u32 = 24;

pub const ColumnAlign = enum(u8) {
    left,
    right,
};

pub const ColumnSpec = struct {
    title: [16]u8 = @splat(0),
    title_len: u8 = 0,
    width: f32 = 100.0,
    align_mode: ColumnAlign = .left,
    numeric: bool = false,

    pub fn init(title_str: []const u8, width: f32, align_mode: ColumnAlign, numeric: bool) ColumnSpec {
        assert(std.math.isFinite(width) and width >= 32.0);
        var c: ColumnSpec = .{
            .width = width,
            .align_mode = align_mode,
            .numeric = numeric,
        };
        const tl: u8 = @intCast(@min(title_str.len, c.title.len));
        @memcpy(c.title[0..tl], title_str[0..tl]);
        c.title_len = tl;
        return c;
    }

    pub fn titleSlice(self: *const ColumnSpec) []const u8 {
        return self.title[0..self.title_len];
    }
};

pub const CellValue = struct {
    text: [MAX_CELL_BYTES]u8 = @splat(0),
    text_len: u8 = 0,
    num: f64 = 0.0,
    accent: ?theme.Color = null,

    pub fn fromText(str: []const u8) CellValue {
        var cv: CellValue = .{};
        const l: u8 = @intCast(@min(str.len, cv.text.len));
        @memcpy(cv.text[0..l], str[0..l]);
        cv.text_len = l;
        return cv;
    }

    pub fn fromNumber(num: f64, formatted: []const u8, accent: ?theme.Color) CellValue {
        assert(std.math.isFinite(num));
        var cv = fromText(formatted);
        cv.num = num;
        cv.accent = accent;
        return cv;
    }

    pub fn textSlice(self: *const CellValue) []const u8 {
        return self.text[0..self.text_len];
    }
};

pub const GridRow = struct {
    id: u32 = 0,
    cells: [MAX_COLUMNS]CellValue = @splat(.{}),
    status_color: theme.Color = .{ 0.20, 0.83, 0.60, 1.0 },
};

/// Static-capacity sortable multi-column data table with deterministic insertion sort,
/// row selection, and zero-allocation `Instance` rendering.
pub const DataGrid = struct {
    columns: [MAX_COLUMNS]ColumnSpec = @splat(.{}),
    col_count: u32 = 0,
    rows: [MAX_ROWS]GridRow = @splat(.{}),
    order: [MAX_ROWS]u16 = @splat(0),
    row_count: u32 = 0,
    sort_col: u32 = 0,
    sort_asc: bool = true,
    selected_row_id: u32 = 0,

    pub fn reset(self: *DataGrid) void {
        self.col_count = 0;
        self.row_count = 0;
        self.sort_col = 0;
        self.sort_asc = true;
        self.selected_row_id = 0;
    }

    pub fn setColumns(self: *DataGrid, specs: []const ColumnSpec) void {
        assert(specs.len >= 1 and specs.len <= MAX_COLUMNS);
        self.col_count = @intCast(specs.len);
        @memcpy(self.columns[0..specs.len], specs);
    }

    pub fn addRow(self: *DataGrid, id: u32, status_color: theme.Color, cells: []const CellValue) error{RowsFull}!void {
        assert(cells.len <= self.col_count);
        if (self.row_count >= MAX_ROWS) return error.RowsFull;
        const idx = self.row_count;
        var r: GridRow = .{ .id = id, .status_color = status_color };
        @memcpy(r.cells[0..cells.len], cells);
        self.rows[idx] = r;
        self.order[idx] = @intCast(idx);
        self.row_count += 1;
    }

    /// Deterministic insertion sort on `order[0..row_count]` by `col_idx`. Zero recursion, zero allocation.
    pub fn sortByColumn(self: *DataGrid, col_idx: u32, ascending: bool) void {
        assert(col_idx < self.col_count);
        self.sort_col = col_idx;
        self.sort_asc = ascending;
        const is_num = self.columns[col_idx].numeric;

        var a: u32 = 1;
        while (a < self.row_count) : (a += 1) {
            const key_idx = self.order[a];
            var b: u32 = a;
            while (b > 0) : (b -= 1) {
                const prev_idx = self.order[b - 1];
                const cmp = compareCells(
                    &self.rows[prev_idx].cells[col_idx],
                    &self.rows[key_idx].cells[col_idx],
                    is_num,
                );
                const out_of_order = if (ascending) (cmp == .gt) else (cmp == .lt);
                if (!out_of_order) break;
                self.order[b] = prev_idx;
            }
            self.order[b] = key_idx;
        }
    }

    pub fn sortedRow(self: *const DataGrid, visible_index: u32) *const GridRow {
        assert(visible_index < self.row_count);
        return &self.rows[self.order[visible_index]];
    }

    pub fn emit(
        self: *const DataGrid,
        ui: *kit.DrawBuilder,
        ga: *atlas_mod.GlyphAtlas,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        first_row: u32,
        max_visible_rows: u32,
    ) !void {
        try ui.card(x, y, w, h, 16.0, true);

        // Header bar.
        const hdr_y = y + 12.0;
        const hdr_h: f32 = 30.0;
        try ui.push(.{
            .rect = .{ x + 12.0, hdr_y, w - 24.0, hdr_h },
            .radii = .{ 8, 8, 8, 8 },
            .fill_rgba = .{ 0.06, 0.09, 0.17, 0.90 },
            .border_rgba = .{ 1.0, 1.0, 1.0, 0.12 },
            .border_width = 1.0,
        });

        var cx: f32 = x + 32.0;
        var ci: u32 = 0;
        while (ci < self.col_count) : (ci += 1) {
            const col_spec = &self.columns[ci];
            const is_sorted = (ci == self.sort_col);
            const hdr_col: theme.Color = if (is_sorted)
                .{ 0.22, 0.74, 0.97, 1.0 }
            else
                .{ 0.58, 0.64, 0.72, 1.0 };

            var label_buf: [24]u8 = undefined;
            const dir_marker: []const u8 = if (!is_sorted) "" else (if (self.sort_asc) " +" else " -");
            const lbl = std.fmt.bufPrint(&label_buf, "{s}{s}", .{ col_spec.titleSlice(), dir_marker }) catch col_spec.titleSlice();
            try ga.emitText(ui.buf, &ui.len, lbl, cx, hdr_y + 9.0, 11, hdr_col, null);
            cx += col_spec.width;
        }

        // Rows.
        const row_h: f32 = 32.0;
        const row_gap: f32 = 4.0;
        var vi: u32 = 0;
        while (vi < max_visible_rows and first_row + vi < self.row_count) : (vi += 1) {
            const row = self.sortedRow(first_row + vi);
            const ry = hdr_y + hdr_h + 8.0 + @as(f32, @floatFromInt(vi)) * (row_h + row_gap);
            if (ry + row_h > y + h - 10.0) break;

            const is_sel = (row.id == self.selected_row_id);
            try ui.push(.{
                .rect = .{ x + 12.0, ry, w - 24.0, row_h },
                .radii = .{ 8, 8, 8, 8 },
                .fill_rgba = if (is_sel) .{ 0.12, 0.25, 0.52, 0.75 } else .{ 0.07, 0.10, 0.18, 0.65 },
                .border_rgba = if (is_sel) .{ 0.22, 0.74, 0.97, 0.75 } else .{ 1.0, 1.0, 1.0, 0.08 },
                .border_width = 1.0,
            });

            // Status indicator dot.
            try ui.push(.{
                .rect = .{ x + 20.0, ry + 12.0, 8.0, 8.0 },
                .radii = .{ 4, 4, 4, 4 },
                .fill_rgba = row.status_color,
            });

            var rcx: f32 = x + 32.0;
            var rci: u32 = 0;
            while (rci < self.col_count) : (rci += 1) {
                const col_spec = &self.columns[rci];
                const cell = &row.cells[rci];
                const tcol = cell.accent orelse .{ 0.89, 0.92, 0.96, 1.0 };
                try ga.emitText(ui.buf, &ui.len, cell.textSlice(), rcx, ry + 10.0, 11, tcol, null);
                rcx += col_spec.width;
            }
        }
    }
};

fn compareCells(a: *const CellValue, b: *const CellValue, numeric: bool) std.math.Order {
    if (numeric) {
        return std.math.order(a.num, b.num);
    }
    return std.mem.order(u8, a.textSlice(), b.textSlice());
}

test "data grid sorts numeric and lexicographic columns deterministically" {
    var dg: DataGrid = .{};
    dg.reset();
    dg.setColumns(&.{
        ColumnSpec.init("SERVICE", 140.0, .left, false),
        ColumnSpec.init("LATENCY", 100.0, .right, true),
    });

    const green: theme.Color = .{ 0.2, 0.8, 0.6, 1.0 };
    try dg.addRow(1, green, &.{ CellValue.fromText("GATEWAY"), CellValue.fromNumber(42.5, "42.5 US", null) });
    try dg.addRow(2, green, &.{ CellValue.fromText("AUTH"), CellValue.fromNumber(12.1, "12.1 US", null) });
    try dg.addRow(3, green, &.{ CellValue.fromText("STORAGE"), CellValue.fromNumber(88.0, "88.0 US", null) });

    // Sort ascending by numeric latency column (col 1): AUTH (12.1), GATEWAY (42.5), STORAGE (88.0)
    dg.sortByColumn(1, true);
    try std.testing.expectEqual(@as(u32, 2), dg.sortedRow(0).id);
    try std.testing.expectEqual(@as(u32, 1), dg.sortedRow(1).id);
    try std.testing.expectEqual(@as(u32, 3), dg.sortedRow(2).id);

    // Sort descending by numeric latency: STORAGE, GATEWAY, AUTH
    dg.sortByColumn(1, false);
    try std.testing.expectEqual(@as(u32, 3), dg.sortedRow(0).id);
    try std.testing.expectEqual(@as(u32, 2), dg.sortedRow(2).id);

    // Sort ascending by lexicographic service column (col 0): AUTH, GATEWAY, STORAGE
    dg.sortByColumn(0, true);
    try std.testing.expectEqual(@as(u32, 2), dg.sortedRow(0).id);
    try std.testing.expectEqual(@as(u32, 1), dg.sortedRow(1).id);
}
