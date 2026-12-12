const std = @import("std");
const burin = @import("burin");

test "scroll to a row without allocating the list" {
    var view: burin.virtual_list.UniformVirtualViewport = .{
        .item_count = 100_000,
        .row_height = 24,
        .overscan_items = 2,
    };
    view.ensureIndexVisible(5000, 240);
    const rows = view.visibleRange(240);
    try std.testing.expect(rows.first_index <= 5000 and 5000 < rows.last_index);
    try std.testing.expect(rows.last_index - rows.first_index <= 14);
}
