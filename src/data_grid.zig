const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");
const virtual_list = @import("virtual_list.zig");

pub const MAX_COLUMNS: u32 = 12;
pub const MAX_ROWS: u32 = 256;
pub const MAX_CELL_BYTES: u32 = 24;
pub const MAX_TITLE_BYTES: u32 = 32;

pub const ColumnAlign = enum(u8) {
    left,
    right,
};

pub const ColumnSpec = struct {
    title: [MAX_TITLE_BYTES]u8 = @splat(0),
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
        const tl: u8 = @intCast(virtual_list.utf8SafePrefixLen(title_str, c.title.len));
        @memcpy(c.title[0..tl], title_str[0..tl]);
        c.title_len = tl;
        return c;
    }

    pub fn titleSlice(self: *const ColumnSpec) []const u8 {
        return self.title[0..self.title_len];
    }
};

/// Visual and layout styling for `DataGridType` and `VirtualDataGrid`.
/// Defaults match Burin's original dark telemetry grid appearance.
pub const GridStyle = struct {
    draw_card: bool = true,
    card_elevated: bool = true,
    card_radius: f32 = 16.0,
    padding_x: f32 = 12.0,
    padding_y: f32 = 12.0,
    header_height: f32 = 30.0,
    header_gap: f32 = 8.0,
    header_radius: f32 = 8.0,
    row_height: f32 = 32.0,
    row_gap: f32 = 4.0,
    row_radius: f32 = 8.0,
    header_px: u16 = 11,
    cell_px: u16 = 11,
    show_status_dot: bool = true,
    status_dot_size: f32 = 8.0,
    /// Horizontal offset from the inner row left edge (`x + padding_x`) to column 0.
    cell_inset_x: f32 = 20.0,
    /// Inner horizontal padding used for right-aligned cells and column clipping.
    cell_pad_right: f32 = 8.0,
    show_scrollbar: bool = true,
    scrollbar_width: f32 = 5.0,
    header_fill: theme.Color = .{ 0.06, 0.09, 0.17, 0.90 },
    header_border: theme.Color = .{ 1.0, 1.0, 1.0, 0.12 },
    header_text: theme.Color = .{ 0.58, 0.64, 0.72, 1.0 },
    header_sorted_text: theme.Color = .{ 0.22, 0.74, 0.97, 1.0 },
    row_fill: theme.Color = .{ 0.07, 0.10, 0.18, 0.65 },
    row_alt_fill: ?theme.Color = null,
    row_border: theme.Color = .{ 1.0, 1.0, 1.0, 0.08 },
    row_selected_fill: theme.Color = .{ 0.12, 0.25, 0.52, 0.75 },
    row_selected_border: theme.Color = .{ 0.22, 0.74, 0.97, 0.75 },
    cell_text: theme.Color = .{ 0.89, 0.92, 0.96, 1.0 },
    scrollbar_track: theme.Color = .{ 1.0, 1.0, 1.0, 0.06 },
    scrollbar_thumb: theme.Color = .{ 0.58, 0.64, 0.72, 0.45 },

    /// Derives a coherent light or dark `GridStyle` from Burin `ThemeTokens`.
    pub fn fromTheme(tokens: *const theme.ThemeTokens) GridStyle {
        var s: GridStyle = .{};
        s.header_fill = tokens.surface_elevated;
        s.header_border = tokens.border;
        s.header_text = tokens.text_muted;
        s.header_sorted_text = tokens.accent;
        s.row_fill = tokens.surface;
        s.row_alt_fill = .{
            tokens.surface_elevated[0],
            tokens.surface_elevated[1],
            tokens.surface_elevated[2],
            tokens.surface_elevated[3] * 0.72,
        };
        s.row_border = tokens.border;
        s.row_selected_fill = .{
            tokens.accent[0],
            tokens.accent[1],
            tokens.accent[2],
            0.22,
        };
        s.row_selected_border = tokens.accent;
        s.cell_text = tokens.text_primary;
        s.scrollbar_track = .{
            tokens.border[0],
            tokens.border[1],
            tokens.border[2],
            0.18,
        };
        s.scrollbar_thumb = .{
            tokens.text_muted[0],
            tokens.text_muted[1],
            tokens.text_muted[2],
            0.55,
        };
        return s;
    }

    pub fn safeRowHeight(self: *const GridStyle) f32 {
        return if (std.math.isFinite(self.row_height) and self.row_height >= 8.0) self.row_height else 32.0;
    }

    pub fn safeRowGap(self: *const GridStyle) f32 {
        return if (std.math.isFinite(self.row_gap) and self.row_gap >= 0.0) self.row_gap else 0.0;
    }

    pub fn safeHeaderHeight(self: *const GridStyle) f32 {
        return if (std.math.isFinite(self.header_height) and self.header_height >= 8.0) self.header_height else 30.0;
    }
};

/// Compile-time capacity configuration for `DataGridType`.
pub const GridConfig = struct {
    max_columns: u32 = MAX_COLUMNS,
    max_rows: u32 = MAX_ROWS,
    max_cell_bytes: u32 = MAX_CELL_BYTES,
};

/// Parameterized owned cell value with UTF-8-safe truncation up to `max_bytes`.
pub fn CellValueType(comptime max_bytes: u32) type {
    comptime {
        assert(max_bytes >= 1 and max_bytes <= std.math.maxInt(u16));
    }
    return struct {
        const Self = @This();
        pub const MAX_BYTES: u32 = max_bytes;
        const LenType = if (max_bytes <= std.math.maxInt(u8)) u8 else u16;

        text: [max_bytes]u8 = @splat(0),
        text_len: LenType = 0,
        num: f64 = 0.0,
        accent: ?theme.Color = null,

        pub fn fromText(str: []const u8) Self {
            var cv: Self = .{};
            const l: usize = virtual_list.utf8SafePrefixLen(str, cv.text.len);
            @memcpy(cv.text[0..l], str[0..l]);
            cv.text_len = @intCast(l);
            return cv;
        }

        pub fn fromNumber(num: f64, formatted: []const u8, accent: ?theme.Color) Self {
            assert(std.math.isFinite(num));
            var cv = fromText(formatted);
            cv.num = num;
            cv.accent = accent;
            return cv;
        }

        pub fn textSlice(self: *const Self) []const u8 {
            return self.text[0..self.text_len];
        }
    };
}

pub const CellValue = CellValueType(MAX_CELL_BYTES);

pub fn GridRowType(comptime max_columns: u32, comptime max_cell_bytes: u32) type {
    comptime {
        assert(max_columns >= 1 and max_columns <= MAX_COLUMNS);
    }
    return struct {
        id: u32 = 0,
        cells: [max_columns]CellValueType(max_cell_bytes) = @splat(.{}),
        status_color: theme.Color = .{ 0.20, 0.83, 0.60, 1.0 },
    };
}

pub const GridRow = GridRowType(MAX_COLUMNS, MAX_CELL_BYTES);

/// Zero-copy cell slice used by `VirtualDataGrid` so visible rows can render arbitrarily long
/// UTF-8 cell strings without fixed per-cell byte caps.
pub const CellView = struct {
    text: []const u8 = "",
    accent: ?theme.Color = null,
};

/// Zero-copy row projection returned by a `VirtualDataGrid` row provider callback.
pub const RowView = struct {
    id: u32 = 0,
    status_color: theme.Color = .{ 0.20, 0.83, 0.60, 1.0 },
    cells: []const CellView = &.{},
};

const GridLayout = struct {
    header_rect: [4]f32,
    body_rect: [4]f32,
};

fn computeGridLayout(x: f32, y: f32, w: f32, h: f32, style: *const GridStyle) GridLayout {
    const px = if (std.math.isFinite(style.padding_x) and style.padding_x >= 0.0) style.padding_x else 12.0;
    const py = if (std.math.isFinite(style.padding_y) and style.padding_y >= 0.0) style.padding_y else 12.0;
    const hdr_h = style.safeHeaderHeight();
    const hdr_gap = if (std.math.isFinite(style.header_gap) and style.header_gap >= 0.0) style.header_gap else 8.0;
    const inner_w = @max(0.0, w - px * 2.0);
    const hdr_y = y + py;
    const body_y = hdr_y + hdr_h + hdr_gap;
    const body_bottom = @max(body_y, y + h - @max(py - 2.0, 0.0));
    return .{
        .header_rect = .{ x + px, hdr_y, inner_w, hdr_h },
        .body_rect = .{ x + px, body_y, inner_w, @max(0.0, body_bottom - body_y) },
    };
}

fn intersectRect(a: [4]f32, b: [4]f32) [4]f32 {
    const x0 = @max(a[0], b[0]);
    const y0 = @max(a[1], b[1]);
    const x1 = @min(a[0] + a[2], b[0] + b[2]);
    const y1 = @min(a[1] + a[3], b[1] + b[3]);
    return .{ x0, y0, @max(0.0, x1 - x0), @max(0.0, y1 - y0) };
}

fn emitChromeAndHeader(
    ui: *kit.DrawBuilder,
    columns: []const ColumnSpec,
    sort_col: u32,
    sort_asc: bool,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    style: *const GridStyle,
) !GridLayout {
    if (style.draw_card) {
        try ui.card(x, y, w, h, style.card_radius, style.card_elevated);
    }

    const layout = computeGridLayout(x, y, w, h, style);
    const hdr = layout.header_rect;
    if (hdr[2] <= 0.0 or hdr[3] <= 0.0) return layout;

    try ui.push(.{
        .rect = hdr,
        .radii = .{ style.header_radius, style.header_radius, style.header_radius, style.header_radius },
        .fill_rgba = style.header_fill,
        .border_rgba = style.header_border,
        .border_width = 1.0,
    });

    const hdr_px: u16 = @max(@as(u16, 6), style.header_px);
    const hdr_text_y = hdr[1] + @max(0.0, (hdr[3] - @as(f32, @floatFromInt(hdr_px))) * 0.5);
    const hdr_right = hdr[0] + hdr[2];
    const inset_x = if (std.math.isFinite(style.cell_inset_x) and style.cell_inset_x >= 0.0) style.cell_inset_x else 20.0;
    const pad_r = if (std.math.isFinite(style.cell_pad_right) and style.cell_pad_right >= 0.0) style.cell_pad_right else 8.0;

    var cx: f32 = hdr[0] + inset_x;
    for (columns, 0..) |*col_spec, ci_usize| {
        const ci: u32 = @intCast(ci_usize);
        if (cx >= hdr_right) break;
        const is_sorted = (ci == sort_col);
        const hdr_col = if (is_sorted) style.header_sorted_text else style.header_text;

        var label_buf: [MAX_TITLE_BYTES + 4]u8 = undefined;
        const dir_marker: []const u8 = if (!is_sorted) "" else (if (sort_asc) " +" else " -");
        const lbl = std.fmt.bufPrint(&label_buf, "{s}{s}", .{ col_spec.titleSlice(), dir_marker }) catch col_spec.titleSlice();

        const avail_w = @max(0.0, @min(col_spec.width, hdr_right - cx));
        const clip = [4]f32{ cx, hdr[1], @max(0.0, avail_w - 2.0), hdr[3] };
        const tx = switch (col_spec.align_mode) {
            .left => cx,
            .right => blk: {
                const tw = ui.atlas.measureWidthWeighted(lbl, hdr_px, .regular);
                break :blk @max(cx, cx + @max(0.0, avail_w - pad_r) - tw);
            },
        };
        try ui.emitText(lbl, tx, hdr_text_y, hdr_px, hdr_col, clip);
        cx += col_spec.width;
    }

    return layout;
}

fn emitRowView(
    ui: *kit.DrawBuilder,
    columns: []const ColumnSpec,
    row: RowView,
    row_index: u32,
    is_selected: bool,
    body_rect: [4]f32,
    ry: f32,
    row_w: f32,
    style: *const GridStyle,
) !void {
    const row_h = style.safeRowHeight();
    const base_fill = if (row_index % 2 == 1) (style.row_alt_fill orelse style.row_fill) else style.row_fill;
    try ui.push(.{
        .rect = .{ body_rect[0], ry, row_w, row_h },
        .radii = .{ style.row_radius, style.row_radius, style.row_radius, style.row_radius },
        .fill_rgba = if (is_selected) style.row_selected_fill else base_fill,
        .border_rgba = if (is_selected) style.row_selected_border else style.row_border,
        .border_width = 1.0,
    });

    if (style.show_status_dot and style.status_dot_size > 0.0) {
        const dot_s = @min(style.status_dot_size, row_h);
        const dot_r = dot_s * 0.5;
        try ui.push(.{
            .rect = .{
                body_rect[0] + 8.0,
                ry + (row_h - dot_s) * 0.5,
                dot_s,
                dot_s,
            },
            .radii = .{ dot_r, dot_r, dot_r, dot_r },
            .fill_rgba = row.status_color,
        });
    }

    const cell_px: u16 = @max(@as(u16, 6), style.cell_px);
    const text_y = ry + @max(0.0, (row_h - @as(f32, @floatFromInt(cell_px))) * 0.5);
    const inset_x = if (std.math.isFinite(style.cell_inset_x) and style.cell_inset_x >= 0.0) style.cell_inset_x else 20.0;
    const pad_r = if (std.math.isFinite(style.cell_pad_right) and style.cell_pad_right >= 0.0) style.cell_pad_right else 8.0;
    const row_right = body_rect[0] + row_w;

    var rcx: f32 = body_rect[0] + inset_x;
    for (columns, 0..) |*col_spec, ci| {
        if (rcx >= row_right) break;
        if (ci >= row.cells.len) break;
        const cell = row.cells[ci];
        const tcol = cell.accent orelse style.cell_text;
        const avail_w = @max(0.0, @min(col_spec.width, row_right - rcx));
        const cell_clip = intersectRect(body_rect, .{ rcx, ry, @max(0.0, avail_w - 2.0), row_h });
        if (cell_clip[2] > 0.0 and cell_clip[3] > 0.0 and cell.text.len > 0) {
            const tx = switch (col_spec.align_mode) {
                .left => rcx,
                .right => blk: {
                    const tw = ui.atlas.measureWidthWeighted(cell.text, cell_px, .regular);
                    break :blk @max(rcx, rcx + @max(0.0, avail_w - pad_r) - tw);
                },
            };
            try ui.emitText(cell.text, tx, text_y, cell_px, tcol, cell_clip);
        }
        rcx += col_spec.width;
    }
}

fn emitScrollbar(
    ui: *kit.DrawBuilder,
    body_rect: [4]f32,
    scroll_y: f64,
    total_height: f64,
    style: *const GridStyle,
) !void {
    if (!style.show_scrollbar) return;
    const body_h64: f64 = @floatCast(body_rect[3]);
    if (body_rect[2] <= 8.0 or body_rect[3] <= 8.0 or total_height <= body_h64) return;

    const sb_w = std.math.clamp(style.scrollbar_width, 3.0, 12.0);
    const sb_x = body_rect[0] + body_rect[2] - sb_w;
    const sb_r = sb_w * 0.5;
    try ui.push(.{
        .rect = .{ sb_x, body_rect[1], sb_w, body_rect[3] },
        .radii = .{ sb_r, sb_r, sb_r, sb_r },
        .fill_rgba = style.scrollbar_track,
    });

    const ratio = body_h64 / total_height;
    const raw_thumb_h: f32 = @floatCast(body_h64 * ratio);
    const thumb_h = @min(body_rect[3], @max(18.0, raw_thumb_h));
    const max_scroll = @max(1.0, total_height - body_h64);
    const scroll_t: f32 = @floatCast(std.math.clamp(scroll_y / max_scroll, 0.0, 1.0));
    const thumb_y = body_rect[1] + scroll_t * (body_rect[3] - thumb_h);
    try ui.push(.{
        .rect = .{ sb_x, thumb_y, sb_w, thumb_h },
        .radii = .{ sb_r, sb_r, sb_r, sb_r },
        .fill_rgba = style.scrollbar_thumb,
    });
}

fn hitTestHeaderCommon(
    columns: []const ColumnSpec,
    style: *const GridStyle,
    px: f32,
    py: f32,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
) ?u32 {
    if (!std.math.isFinite(px) or !std.math.isFinite(py)) return null;
    const layout = computeGridLayout(x, y, w, h, style);
    const hdr = layout.header_rect;
    if (px < hdr[0] or px >= hdr[0] + hdr[2] or py < hdr[1] or py >= hdr[1] + hdr[3]) return null;

    const inset_x = if (std.math.isFinite(style.cell_inset_x) and style.cell_inset_x >= 0.0) style.cell_inset_x else 20.0;
    var cx: f32 = hdr[0] + inset_x;
    for (columns, 0..) |*col_spec, ci| {
        if (px >= cx and px < cx + col_spec.width) return @intCast(ci);
        cx += col_spec.width;
    }
    return null;
}

/// Deterministic, zero-allocation, zero-recursion O(N log N) in-place heapsort over an index
/// slice `order` using `lessThan(ctx, a, b)`. Ideal for sorting large virtualized tables without
/// copying row payloads or overflowing stacks.
pub fn sortOrderIndices(
    order: []u32,
    ctx: anytype,
    comptime lessThan: fn (@TypeOf(ctx), u32, u32) bool,
) void {
    const n = order.len;
    if (n < 2) return;

    // Build max-heap bottom-up.
    var start: usize = n / 2;
    while (start > 0) {
        start -= 1;
        siftDown(order, start, n, ctx, lessThan);
    }

    // Extract max elements in descending order.
    var end: usize = n;
    while (end > 1) {
        end -= 1;
        std.mem.swap(u32, &order[0], &order[end]);
        siftDown(order, 0, end, ctx, lessThan);
    }
}

fn siftDown(
    order: []u32,
    root_in: usize,
    len: usize,
    ctx: anytype,
    comptime lessThan: fn (@TypeOf(ctx), u32, u32) bool,
) void {
    var root = root_in;
    while (true) {
        const left = root * 2 + 1;
        if (left >= len) break;
        var largest = root;
        if (lessThan(ctx, order[largest], order[left])) {
            largest = left;
        }
        const right = left + 1;
        if (right < len and lessThan(ctx, order[largest], order[right])) {
            largest = right;
        }
        if (largest == root) break;
        std.mem.swap(u32, &order[root], &order[largest]);
        root = largest;
    }
}

/// Unified windowed / virtualized data grid backed by `virtual_list.UniformVirtualViewport`.
/// Supports arbitrary `u32` row counts and unbounded UTF-8 cell slices (`RowView` / `CellView`)
/// with zero per-row storage overhead and full `GridStyle` customization.
pub const VirtualDataGrid = struct {
    columns: [MAX_COLUMNS]ColumnSpec = @splat(.{}),
    col_count: u32 = 0,
    viewport: virtual_list.UniformVirtualViewport = .{
        .row_height = 32.0,
        .row_gap = 4.0,
        .overscan_items = 1,
    },
    sort_col: u32 = 0,
    sort_asc: bool = true,
    selected_row_id: u32 = 0,
    style: GridStyle = .{},

    pub fn reset(self: *VirtualDataGrid) void {
        self.style = .{};
        self.col_count = 0;
        self.viewport = .{
            .item_count = 0,
            .row_height = self.style.safeRowHeight(),
            .row_gap = self.style.safeRowGap(),
            .scroll_y = 0.0,
            .overscan_items = 1,
        };
        self.sort_col = 0;
        self.sort_asc = true;
        self.selected_row_id = 0;
    }

    pub fn setColumns(self: *VirtualDataGrid, specs: []const ColumnSpec) error{ EmptyColumns, TooManyColumns }!void {
        if (specs.len == 0) return error.EmptyColumns;
        if (specs.len > MAX_COLUMNS) return error.TooManyColumns;
        self.col_count = @intCast(specs.len);
        @memcpy(self.columns[0..specs.len], specs);
    }

    pub fn setTotalRows(self: *VirtualDataGrid, count: u32) void {
        self.viewport.item_count = count;
    }

    pub fn setStyle(self: *VirtualDataGrid, style: GridStyle) void {
        self.style = style;
        self.syncViewportMetrics();
    }

    fn syncViewportMetrics(self: *VirtualDataGrid) void {
        self.viewport.row_height = self.style.safeRowHeight();
        self.viewport.row_gap = self.style.safeRowGap();
    }

    fn syncedViewport(self: *const VirtualDataGrid) virtual_list.UniformVirtualViewport {
        var vp = self.viewport;
        vp.row_height = self.style.safeRowHeight();
        vp.row_gap = self.style.safeRowGap();
        return vp;
    }

    pub fn bodyHeight(self: *const VirtualDataGrid, grid_h: f32) f32 {
        return computeGridLayout(0.0, 0.0, 100.0, grid_h, &self.style).body_rect[3];
    }

    pub fn visibleRange(self: *const VirtualDataGrid, grid_h: f32) virtual_list.VisibleRange {
        const vp = self.syncedViewport();
        return vp.visibleRange(self.bodyHeight(grid_h));
    }

    pub fn maxScrollY(self: *const VirtualDataGrid, grid_h: f32) f64 {
        const vp = self.syncedViewport();
        return vp.maxScrollY(self.bodyHeight(grid_h));
    }

    pub fn scrollTo(self: *VirtualDataGrid, target_y: f64, grid_h: f32) void {
        self.syncViewportMetrics();
        self.viewport.scrollTo(target_y, self.bodyHeight(grid_h));
    }

    pub fn scrollBy(self: *VirtualDataGrid, delta_y: f64, grid_h: f32) void {
        self.syncViewportMetrics();
        self.viewport.scrollBy(delta_y, self.bodyHeight(grid_h));
    }

    pub fn ensureRowVisible(self: *VirtualDataGrid, row_index: u32, grid_h: f32) void {
        self.syncViewportMetrics();
        self.viewport.ensureIndexVisible(row_index, self.bodyHeight(grid_h));
    }

    pub fn hitTestHeader(self: *const VirtualDataGrid, px: f32, py: f32, x: f32, y: f32, w: f32, h: f32) ?u32 {
        return hitTestHeaderCommon(self.columns[0..self.col_count], &self.style, px, py, x, y, w, h);
    }

    pub fn hitTestRow(self: *const VirtualDataGrid, px: f32, py: f32, x: f32, y: f32, w: f32, h: f32) ?u32 {
        if (!std.math.isFinite(px) or !std.math.isFinite(py)) return null;
        const layout = computeGridLayout(x, y, w, h, &self.style);
        const body = layout.body_rect;
        const vp = self.syncedViewport();
        const has_sb = self.style.show_scrollbar and vp.totalHeight() > @as(f64, @floatCast(body[3])) and body[2] > 16.0;
        const row_w = if (has_sb) @max(0.0, body[2] - std.math.clamp(self.style.scrollbar_width, 3.0, 12.0) - 4.0) else body[2];
        if (px < body[0] or px >= body[0] + row_w or py < body[1] or py >= body[1] + body[3]) return null;
        const clamped_scroll = vp.clampedScrollY(body[3]);
        const content_y: f64 = @as(f64, @floatCast(py - body[1])) + clamped_scroll;
        return vp.indexAtY(content_y);
    }

    /// Emits chrome, column headers, scrollbar (when overflowing), and only the rows inside the
    /// visible viewport window by invoking `fetchRow(ctx, row_index)`.
    pub fn emit(
        self: *const VirtualDataGrid,
        ui: *kit.DrawBuilder,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        ctx: anytype,
        comptime fetchRow: fn (@TypeOf(ctx), u32) RowView,
    ) !virtual_list.VisibleRange {
        if (ui.clip_depth >= kit.MAX_CLIP_DEPTH) return error.ClipStackFull;
        const cols = self.columns[0..self.col_count];
        const layout = try emitChromeAndHeader(ui, cols, self.sort_col, self.sort_asc, x, y, w, h, &self.style);
        const body = layout.body_rect;
        const vp = self.syncedViewport();
        const range = vp.visibleRange(body[3]);
        if (body[2] <= 0.0 or body[3] <= 0.0) return range;

        const clamped_scroll = vp.clampedScrollY(body[3]);
        const total_h64 = vp.totalHeight();
        const has_scrollbar = self.style.show_scrollbar and total_h64 > @as(f64, @floatCast(body[3])) and body[2] > 16.0;
        const row_w = if (has_scrollbar)
            @max(0.0, body[2] - std.math.clamp(self.style.scrollbar_width, 3.0, 12.0) - 4.0)
        else
            body[2];

        ui.pushClip(body);
        defer ui.popClip();

        var row_idx: u32 = range.first_index;
        while (row_idx < range.last_index) : (row_idx += 1) {
            const rel_y: f32 = @floatCast(vp.offsetOf(row_idx) - clamped_scroll);
            const ry = body[1] + rel_y;
            const row = fetchRow(ctx, row_idx);
            const is_sel = (row.id != 0 and row.id == self.selected_row_id);
            try emitRowView(ui, cols, row, row_idx, is_sel, body, ry, row_w, &self.style);
        }

        if (has_scrollbar) {
            try emitScrollbar(ui, body, clamped_scroll, total_h64, &self.style);
        }
        return range;
    }
};

/// Parameterized static-capacity sortable multi-column data table with configurable row count,
/// cell byte capacity, deterministic O(N log N) sorting, integrated viewport virtualization,
/// and full `GridStyle` customization.
pub fn DataGridType(comptime config: GridConfig) type {
    comptime {
        assert(config.max_columns >= 1 and config.max_columns <= MAX_COLUMNS);
        assert(config.max_rows >= 1);
        assert(config.max_cell_bytes >= 1 and config.max_cell_bytes <= std.math.maxInt(u16));
    }
    const OrderIdx = if (config.max_rows <= std.math.maxInt(u16)) u16 else u32;

    return struct {
        const Self = @This();
        pub const MAX_GRID_COLUMNS: u32 = config.max_columns;
        pub const MAX_GRID_ROWS: u32 = config.max_rows;
        pub const MAX_GRID_CELL_BYTES: u32 = config.max_cell_bytes;
        pub const Cell = CellValueType(config.max_cell_bytes);
        pub const Row = GridRowType(config.max_columns, config.max_cell_bytes);

        columns: [config.max_columns]ColumnSpec = @splat(.{}),
        col_count: u32 = 0,
        rows: [config.max_rows]Row = @splat(.{}),
        order: [config.max_rows]OrderIdx = @splat(0),
        rank: [config.max_rows]OrderIdx = @splat(0),
        row_count: u32 = 0,
        sort_col: u32 = 0,
        sort_asc: bool = true,
        selected_row_id: u32 = 0,
        style: GridStyle = .{},
        scroll_y: f64 = 0.0,
        overscan_rows: u32 = 1,

        /// Stack-safe in-place initialization for large heap-allocated grid configurations.
        pub fn initInPlace(self: *Self) void {
            self.col_count = 0;
            self.row_count = 0;
            self.sort_col = 0;
            self.sort_asc = true;
            self.selected_row_id = 0;
            self.style = .{};
            self.scroll_y = 0.0;
            self.overscan_rows = 1;
        }

        pub fn reset(self: *Self) void {
            self.initInPlace();
        }

        pub fn setColumns(self: *Self, specs: []const ColumnSpec) error{ EmptyColumns, TooManyColumns }!void {
            if (specs.len == 0) return error.EmptyColumns;
            if (specs.len > config.max_columns) return error.TooManyColumns;
            self.col_count = @intCast(specs.len);
            @memcpy(self.columns[0..specs.len], specs);
        }

        pub fn addRow(self: *Self, id: u32, status_color: theme.Color, cells: []const Cell) error{ RowsFull, TooManyCells }!void {
            if (cells.len > self.col_count or cells.len > config.max_columns) return error.TooManyCells;
            if (self.row_count >= config.max_rows) return error.RowsFull;
            const idx = self.row_count;
            self.rows[idx] = .{ .id = id, .status_color = status_color };
            @memcpy(self.rows[idx].cells[0..cells.len], cells);
            self.order[idx] = @intCast(idx);
            self.row_count += 1;
        }

        /// Deterministic sort on `order[0..row_count]` by `col_idx`. Zero recursion, zero allocation.
        /// Uses insertion sort for small tables (`<= 32`) and O(N log N) heapsort with stable
        /// index tie-breaking for larger tables.
        pub fn sortByColumn(self: *Self, col_idx: u32, ascending: bool) void {
            assert(col_idx < self.col_count);
            self.sort_col = col_idx;
            self.sort_asc = ascending;
            const is_num = self.columns[col_idx].numeric;

            if (self.row_count <= 32) {
                var a: u32 = 1;
                while (a < self.row_count) : (a += 1) {
                    const key_idx = self.order[a];
                    var b: u32 = a;
                    while (b > 0) : (b -= 1) {
                        const prev_idx = self.order[b - 1];
                        const cmp = compareCellsGeneric(
                            Cell,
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
                return;
            }

            // O(N log N) iterative heapsort with pre-sort visible rank tie-breaking for stability.
            const n: usize = self.row_count;
            for (0..n) |pos| {
                self.rank[self.order[pos]] = @intCast(pos);
            }
            var start: usize = n / 2;
            while (start > 0) {
                start -= 1;
                self.siftDownOrder(start, n, col_idx, ascending, is_num);
            }
            var end: usize = n;
            while (end > 1) {
                end -= 1;
                std.mem.swap(OrderIdx, &self.order[0], &self.order[end]);
                self.siftDownOrder(0, end, col_idx, ascending, is_num);
            }
        }

        fn orderLess(self: *const Self, a_idx: OrderIdx, b_idx: OrderIdx, col_idx: u32, ascending: bool, is_num: bool) bool {
            const cmp = compareCellsGeneric(
                Cell,
                &self.rows[a_idx].cells[col_idx],
                &self.rows[b_idx].cells[col_idx],
                is_num,
            );
            return switch (cmp) {
                .lt => ascending,
                .gt => !ascending,
                .eq => self.rank[a_idx] < self.rank[b_idx],
            };
        }

        fn siftDownOrder(self: *Self, root_in: usize, len: usize, col_idx: u32, ascending: bool, is_num: bool) void {
            var root = root_in;
            while (true) {
                const left = root * 2 + 1;
                if (left >= len) break;
                var largest = root;
                if (self.orderLess(self.order[largest], self.order[left], col_idx, ascending, is_num)) {
                    largest = left;
                }
                const right = left + 1;
                if (right < len and self.orderLess(self.order[largest], self.order[right], col_idx, ascending, is_num)) {
                    largest = right;
                }
                if (largest == root) break;
                std.mem.swap(OrderIdx, &self.order[root], &self.order[largest]);
                root = largest;
            }
        }

        pub fn sortedRow(self: *const Self, visible_index: u32) *const Row {
            assert(visible_index < self.row_count);
            return &self.rows[self.order[visible_index]];
        }

        pub fn viewport(self: *const Self) virtual_list.UniformVirtualViewport {
            return .{
                .item_count = self.row_count,
                .row_height = self.style.safeRowHeight(),
                .row_gap = self.style.safeRowGap(),
                .scroll_y = self.scroll_y,
                .overscan_items = self.overscan_rows,
            };
        }

        pub fn visibleRange(self: *const Self, grid_h: f32) virtual_list.VisibleRange {
            const body_h = computeGridLayout(0.0, 0.0, 100.0, grid_h, &self.style).body_rect[3];
            return self.viewport().visibleRange(body_h);
        }

        pub fn scrollTo(self: *Self, target_y: f64, grid_h: f32) void {
            const body_h = computeGridLayout(0.0, 0.0, 100.0, grid_h, &self.style).body_rect[3];
            var vp = self.viewport();
            vp.scrollTo(target_y, body_h);
            self.scroll_y = vp.scroll_y;
        }

        pub fn scrollBy(self: *Self, delta_y: f64, grid_h: f32) void {
            const body_h = computeGridLayout(0.0, 0.0, 100.0, grid_h, &self.style).body_rect[3];
            var vp = self.viewport();
            vp.scrollBy(delta_y, body_h);
            self.scroll_y = vp.scroll_y;
        }

        pub fn ensureRowVisible(self: *Self, visible_index: u32, grid_h: f32) void {
            const body_h = computeGridLayout(0.0, 0.0, 100.0, grid_h, &self.style).body_rect[3];
            var vp = self.viewport();
            vp.ensureIndexVisible(visible_index, body_h);
            self.scroll_y = vp.scroll_y;
        }

        pub fn hitTestHeader(self: *const Self, px: f32, py: f32, x: f32, y: f32, w: f32, h: f32) ?u32 {
            return hitTestHeaderCommon(self.columns[0..self.col_count], &self.style, px, py, x, y, w, h);
        }

        pub fn hitTestRow(self: *const Self, px: f32, py: f32, x: f32, y: f32, w: f32, h: f32) ?u32 {
            if (!std.math.isFinite(px) or !std.math.isFinite(py)) return null;
            const layout = computeGridLayout(x, y, w, h, &self.style);
            const body = layout.body_rect;
            const vp = self.viewport();
            const has_sb = self.style.show_scrollbar and vp.totalHeight() > @as(f64, @floatCast(body[3])) and body[2] > 16.0;
            const row_w = if (has_sb) @max(0.0, body[2] - std.math.clamp(self.style.scrollbar_width, 3.0, 12.0) - 4.0) else body[2];
            if (px < body[0] or px >= body[0] + row_w or py < body[1] or py >= body[1] + body[3]) return null;
            const clamped_scroll = vp.clampedScrollY(body[3]);
            const content_y: f64 = @as(f64, @floatCast(py - body[1])) + clamped_scroll;
            return vp.indexAtY(content_y);
        }

        /// Emits the grid using `self.scroll_y` and `virtual_list.UniformVirtualViewport`
        /// with body viewport clipping and automatic scrollbar rendering.
        pub fn emitVirtualized(
            self: *const Self,
            ui: *kit.DrawBuilder,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
        ) !virtual_list.VisibleRange {
            if (ui.clip_depth >= kit.MAX_CLIP_DEPTH) return error.ClipStackFull;
            const cols = self.columns[0..self.col_count];
            const layout = try emitChromeAndHeader(ui, cols, self.sort_col, self.sort_asc, x, y, w, h, &self.style);
            const body = layout.body_rect;
            const vp = self.viewport();
            const range = vp.visibleRange(body[3]);
            if (body[2] <= 0.0 or body[3] <= 0.0) return range;

            const clamped_scroll = vp.clampedScrollY(body[3]);
            const total_h64 = vp.totalHeight();
            const has_scrollbar = self.style.show_scrollbar and total_h64 > @as(f64, @floatCast(body[3])) and body[2] > 16.0;
            const row_w = if (has_scrollbar)
                @max(0.0, body[2] - std.math.clamp(self.style.scrollbar_width, 3.0, 12.0) - 4.0)
            else
                body[2];

            ui.pushClip(body);
            defer ui.popClip();

            var cell_views: [config.max_columns]CellView = undefined;
            var row_idx: u32 = range.first_index;
            while (row_idx < range.last_index) : (row_idx += 1) {
                const row = self.sortedRow(row_idx);
                for (0..self.col_count) |ci| {
                    cell_views[ci] = .{
                        .text = row.cells[ci].textSlice(),
                        .accent = row.cells[ci].accent,
                    };
                }
                const rel_y: f32 = @floatCast(vp.offsetOf(row_idx) - clamped_scroll);
                const ry = body[1] + rel_y;
                const is_sel = (row.id != 0 and row.id == self.selected_row_id);
                try emitRowView(ui, cols, .{
                    .id = row.id,
                    .status_color = row.status_color,
                    .cells = cell_views[0..self.col_count],
                }, row_idx, is_sel, body, ry, row_w, &self.style);
            }

            if (has_scrollbar) {
                try emitScrollbar(ui, body, clamped_scroll, total_h64, &self.style);
            }
            return range;
        }

        /// Backward-compatible row-window emitter respecting `self.style`.
        pub fn emit(
            self: *const Self,
            ui: *kit.DrawBuilder,
            ga: *atlas_mod.GlyphAtlas,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
            first_row: u32,
            max_visible_rows: u32,
        ) !void {
            _ = ga;
            const cols = self.columns[0..self.col_count];
            const layout = try emitChromeAndHeader(ui, cols, self.sort_col, self.sort_asc, x, y, w, h, &self.style);
            const body = layout.body_rect;
            if (body[2] <= 0.0 or body[3] <= 0.0) return;

            const row_h = self.style.safeRowHeight();
            const row_gap = self.style.safeRowGap();
            var cell_views: [config.max_columns]CellView = undefined;

            var vi: u32 = 0;
            while (vi < max_visible_rows and first_row + vi < self.row_count) : (vi += 1) {
                const ry = body[1] + @as(f32, @floatFromInt(vi)) * (row_h + row_gap);
                if (ry + row_h > body[1] + body[3]) break;

                const row = self.sortedRow(first_row + vi);
                for (0..self.col_count) |ci| {
                    cell_views[ci] = .{
                        .text = row.cells[ci].textSlice(),
                        .accent = row.cells[ci].accent,
                    };
                }
                const is_sel = (row.id == self.selected_row_id);
                try emitRowView(ui, cols, .{
                    .id = row.id,
                    .status_color = row.status_color,
                    .cells = cell_views[0..self.col_count],
                }, first_row + vi, is_sel, body, ry, body[2], &self.style);
            }
        }
    };
}

/// Default 256-row, 24-byte-cell static-capacity `DataGrid`.
pub const DataGrid = DataGridType(.{});

fn compareCellsGeneric(comptime CellT: type, a: *const CellT, b: *const CellT, numeric: bool) std.math.Order {
    if (numeric) {
        return std.math.order(a.num, b.num);
    }
    return std.mem.order(u8, a.textSlice(), b.textSlice());
}

test "data grid sorts numeric and lexicographic columns deterministically" {
    var dg: DataGrid = .{};
    dg.reset();
    try dg.setColumns(&.{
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

test "DataGridType lifts 256-row and 24-byte cell caps with UTF-8 safe truncation and O(N log N) sort" {
    const WideGrid = DataGridType(.{
        .max_columns = 4,
        .max_rows = 400,
        .max_cell_bytes = 96,
    });

    const gpa = std.testing.allocator;
    const dg = try gpa.create(WideGrid);
    defer gpa.destroy(dg);
    dg.initInPlace();

    try dg.setColumns(&.{
        ColumnSpec.init("TASK TITLE", 260.0, .left, false),
        ColumnSpec.init("PRIORITY", 80.0, .right, true),
    });

    const long_title = "Implement unified windowed virtualization with configurable UTF-8 cell capacity (>24B)";
    try std.testing.expect(long_title.len > 64);

    // Populate 320 rows (>256 default cap) in reverse numeric order.
    var i: u32 = 0;
    while (i < 320) : (i += 1) {
        const prio: f64 = @floatFromInt(320 - i);
        try dg.addRow(i + 1, .{ 0.2, 0.8, 0.6, 1.0 }, &.{
            WideGrid.Cell.fromText(long_title),
            WideGrid.Cell.fromNumber(prio, "P2", null),
        });
    }
    try std.testing.expectEqual(@as(u32, 320), dg.row_count);
    try std.testing.expectEqualStrings(long_title, dg.sortedRow(0).cells[0].textSlice());

    // Heapsort path (>32 rows): ascending puts row id 320 (prio 1) first and id 1 (prio 320) last.
    dg.sortByColumn(1, true);
    try std.testing.expectEqual(@as(u32, 320), dg.sortedRow(0).id);
    try std.testing.expectEqual(@as(u32, 1), dg.sortedRow(319).id);

    // UTF-8 safe truncation on a 24-byte CellValue must not split the 3-byte arrow "→" (E2 86 92).
    const utf8_str = "1234567890123456789012→tail"; // 22 ASCII bytes + 3-byte arrow = 25 bytes
    const truncated = CellValue.fromText(utf8_str);
    try std.testing.expectEqual(@as(u8, 22), truncated.text_len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(truncated.textSlice()));
}

test "VirtualDataGrid renders only visible window of 10k rows with custom style and hit-testing" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.initInPlace();

    var vdg: VirtualDataGrid = .{};
    vdg.reset();
    try vdg.setColumns(&.{
        ColumnSpec.init("IDENTIFIER", 180.0, .left, false),
        ColumnSpec.init("DESCRIPTION", 320.0, .left, false),
    });

    var custom_style = GridStyle.fromTheme(theme.resolve(false));
    custom_style.row_height = 24.0;
    custom_style.row_gap = 2.0;
    custom_style.cell_px = 12;
    custom_style.header_px = 12;
    vdg.setStyle(custom_style);
    vdg.setTotalRows(10_000);
    vdg.viewport.overscan_items = 0;

    // Scroll to row 5,000 and verify only visible rows are fetched.
    vdg.ensureRowVisible(5_000, 300.0);
    vdg.selected_row_id = 5_001;

    const Provider = struct {
        calls: u32 = 0,
        seen: [32]u32 = @splat(0),
        cells_buf: [2]CellView = undefined,

        fn fetch(self: *@This(), idx: u32) RowView {
            if (self.calls < self.seen.len) self.seen[self.calls] = idx;
            self.calls += 1;
            self.cells_buf = .{
                .{ .text = "TASK-5000", .accent = null },
                .{ .text = "Long descriptive cell text well beyond 24 bytes rendered zero-copy", .accent = .{ 0.1, 0.5, 0.9, 1.0 } },
            };
            return .{
                .id = idx + 1,
                .status_color = .{ 0.2, 0.8, 0.6, 1.0 },
                .cells = &self.cells_buf,
            };
        }
    };

    var provider: Provider = .{};
    var inst_buf: [4096]instance.Instance = undefined;
    var ui = kit.DrawBuilder.init(&inst_buf, theme.resolve(false), ga);
    const range = try vdg.emit(&ui, 10.0, 20.0, 560.0, 300.0, &provider, Provider.fetch);

    try std.testing.expect(range.first_index <= 5_000 and 5_000 < range.last_index);
    const visible_count = range.last_index - range.first_index;
    try std.testing.expect(visible_count > 0 and visible_count <= 12);
    try std.testing.expectEqual(visible_count, provider.calls);
    for (0..visible_count) |k| {
        try std.testing.expectEqual(range.first_index + @as(u32, @intCast(k)), provider.seen[k]);
    }
    try std.testing.expectEqual(@as(u32, 0), ui.clip_depth);

    // Header hit-testing resolves columns 0 and 1.
    try std.testing.expectEqual(@as(?u32, 0), vdg.hitTestHeader(50.0, 40.0, 10.0, 20.0, 560.0, 300.0));
    try std.testing.expectEqual(@as(?u32, 1), vdg.hitTestHeader(250.0, 40.0, 10.0, 20.0, 560.0, 300.0));

    // Row hit-testing resolves a visible row inside the scrolled window.
    const hit = vdg.hitTestRow(100.0, 80.0, 10.0, 20.0, 560.0, 300.0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(hit >= range.first_index and hit < range.last_index);
}

test "sortOrderIndices sorts large virtual table index slices deterministically" {
    const keys = [_]u32{ 40, 10, 30, 20, 10, 50, 5, 100 };
    var order = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7 };

    const Ctx = struct {
        vals: []const u32,
        fn less(ctx: @This(), a: u32, b: u32) bool {
            if (ctx.vals[a] != ctx.vals[b]) return ctx.vals[a] < ctx.vals[b];
            return a < b;
        }
    };

    sortOrderIndices(&order, Ctx{ .vals = &keys }, Ctx.less);
    try std.testing.expectEqualSlices(u32, &.{ 6, 1, 4, 3, 2, 0, 5, 7 }, &order);
}

test "DataGrid and VirtualDataGrid safety regressions: reset from undefined, bounds errors, clip guard, stability, large scroll, and short scrollbar" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.initInPlace();

    // 1. Default CellValue keeps u8 text_len; >255B cell uses u16.
    try std.testing.expect(@TypeOf((CellValue{}).text_len) == u8);
    try std.testing.expect(@TypeOf((CellValueType(300){}).text_len) == u16);

    // 2. Undefined + reset() initializes style and overscan_rows safely.
    var dg_undef: DataGrid = undefined;
    dg_undef.reset();
    try dg_undef.setColumns(&.{ColumnSpec.init("COL", 100.0, .left, false)});
    try dg_undef.addRow(1, .{ 0.2, 0.8, 0.6, 1.0 }, &.{CellValue.fromText("OK")});

    var vdg_undef: VirtualDataGrid = undefined;
    vdg_undef.reset();
    try vdg_undef.setColumns(&.{ColumnSpec.init("COL", 100.0, .left, false)});
    vdg_undef.setTotalRows(1);

    // 3. Oversized/empty setColumns and oversized addRow fail cleanly with errors.
    try std.testing.expectError(error.EmptyColumns, dg_undef.setColumns(&.{}));
    var too_many_cols: [MAX_COLUMNS + 1]ColumnSpec = undefined;
    for (&too_many_cols) |*c| c.* = ColumnSpec.init("C", 40.0, .left, false);
    try std.testing.expectError(error.TooManyColumns, dg_undef.setColumns(&too_many_cols));
    try std.testing.expectError(error.TooManyColumns, vdg_undef.setColumns(&too_many_cols));
    try std.testing.expectError(error.TooManyCells, dg_undef.addRow(2, .{ 1, 1, 1, 1 }, &.{
        CellValue.fromText("A"),
        CellValue.fromText("B"),
    }));

    // 4. Full clip stack returns error.ClipStackFull instead of corrupting memory.
    var inst_buf: [2048]instance.Instance = undefined;
    var ui = kit.DrawBuilder.init(&inst_buf, theme.resolve(true), ga);
    for (0..kit.MAX_CLIP_DEPTH) |_| ui.pushClip(.{ 0, 0, 640, 480 });
    try std.testing.expectError(error.ClipStackFull, dg_undef.emitVirtualized(&ui, 0, 0, 300, 200));
    const EmptyProv = struct {
        fn fetch(_: @This(), idx: u32) RowView {
            return .{ .id = idx + 1, .cells = &.{} };
        }
    };
    try std.testing.expectError(error.ClipStackFull, vdg_undef.emit(&ui, 0, 0, 300, 200, EmptyProv{}, EmptyProv.fetch));
    for (0..kit.MAX_CLIP_DEPTH) |_| ui.popClip();

    // 5. Sorting >32 rows preserves prior visible order on equal keys (multi-column stability).
    var dg_stable: DataGrid = .{};
    dg_stable.reset();
    try dg_stable.setColumns(&.{
        ColumnSpec.init("ID", 80.0, .right, true),
        ColumnSpec.init("STATUS", 80.0, .left, false),
    });
    for (0..40) |i| {
        const id_f: f64 = @floatFromInt(i + 1);
        try dg_stable.addRow(@intCast(i + 1), .{ 0.2, 0.8, 0.6, 1.0 }, &.{
            CellValue.fromNumber(id_f, "N", null),
            CellValue.fromText("SAME"),
        });
    }
    dg_stable.sortByColumn(0, false); // Descending: 40, 39, ..., 1
    dg_stable.sortByColumn(1, true); // Equal keys must preserve 40, 39, ..., 1
    try std.testing.expectEqual(@as(u32, 40), dg_stable.sortedRow(0).id);
    try std.testing.expectEqual(@as(u32, 1), dg_stable.sortedRow(39).id);

    // 6. Large scroll offset (268,435,456): rendered row rect Y matches hitTestRow boundary.
    var vdg_big: VirtualDataGrid = .{};
    vdg_big.reset();
    try vdg_big.setColumns(&.{ColumnSpec.init("ITEM", 200.0, .left, false)});
    var flat_style: GridStyle = .{};
    flat_style.draw_card = false;
    flat_style.padding_y = 0.0;
    flat_style.header_height = 50.0;
    flat_style.header_gap = 0.0;
    flat_style.row_height = 32.0;
    flat_style.row_gap = 0.0;
    flat_style.show_status_dot = false;
    flat_style.show_scrollbar = false;
    vdg_big.setStyle(flat_style);
    vdg_big.setTotalRows(20_000_000);
    vdg_big.viewport.overscan_items = 0;
    vdg_big.scrollTo(268_435_456.0, 200.0);

    var ui_big = kit.DrawBuilder.init(&inst_buf, theme.resolve(true), ga);
    _ = try vdg_big.emit(&ui_big, 0.0, 0.0, 300.0, 200.0, EmptyProv{}, EmptyProv.fetch);
    // Row 0 in the window (index 8,388,608) starts at exact body Y = 50.0, so Y = 90.0 is row 8,388,609.
    try std.testing.expectEqual(@as(?u32, 8_388_609), vdg_big.hitTestRow(50.0, 90.0, 0.0, 0.0, 300.0, 200.0));
    // Verify emitted row rects at indices 0 and 1 start at Y = 50.0 and Y = 82.0 (matching hitTestRow).
    var found_50 = false;
    var found_82 = false;
    for (ui_big.slice()) |inst| {
        if (inst.rect[3] == 32.0) {
            if (@abs(inst.rect[1] - 50.0) < 0.01) found_50 = true;
            if (@abs(inst.rect[1] - 82.0) < 0.01) found_82 = true;
        }
    }
    try std.testing.expect(found_50 and found_82);

    // 7. Short grid body (12px tall) clamps scrollbar thumb height within track bounds.
    var ui_short = kit.DrawBuilder.init(&inst_buf, theme.resolve(true), ga);
    var short_style = flat_style;
    short_style.show_scrollbar = true;
    vdg_big.setStyle(short_style);
    vdg_big.scrollTo(vdg_big.maxScrollY(62.0), 62.0); // body_h = 62 - 50 = 12px
    _ = try vdg_big.emit(&ui_short, 0.0, 0.0, 300.0, 62.0, EmptyProv{}, EmptyProv.fetch);
    const last_inst = ui_short.slice()[ui_short.len - 1];
    try std.testing.expect(last_inst.rect[1] >= 50.0);
    try std.testing.expect(last_inst.rect[1] + last_inst.rect[3] <= 62.001);
}
