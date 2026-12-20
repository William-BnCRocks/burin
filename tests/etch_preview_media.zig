const burin = @import("burin");

pub const app: burin.ui.App = .{
    .name = "Journal",
    .font_faces = &.{.{ .family = "Book", .src = "/fonts/book.woff2" }},
    .pages = &.{.{ .path = "/journal.html", .title = "Journal", .children = &.{
        .{ .image = .{ .src = "/images/cover.png", .alt = "Cover" } },
    } }},
};

// Binary sentinels for checking byte-for-byte delivery without a browser.
pub const preview_assets: []const burin.etch_preview.Media = &.{
    .{ .path = "/fonts/book.woff2", .body = "wOF2\x00book" },
    .{ .path = "/images/cover.png", .body = "\x89PNG\x00cover" },
};
