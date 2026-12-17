//! Render a complete page. Serve the asset returned by html.navigationAsset
//! on GET, and map the two POST endpoints to the application's own handlers.
const std = @import("std");
const html = @import("html");

pub fn writePage(out: *std.Io.Writer) !void {
    const doc: html.Document = .{ .title = "Trip planner", .fragments = true };
    const thread: html.Fragment = .{ .id = "thread" };
    const route: html.ResponseBlock = .{ .options = .{
        .action = "/pick",
        .fragment = thread.id,
        .prompt = "Which route should we plan?",
        .hidden = &.{.{ .name = "id", .value = "42" }},
        .note = .{ .name = "note", .label = "Anything to add? (optional)" },
        .options = &.{
            .{ .key = "train", .label = "By train", .summary = "Direct, 35 minutes", .recommended = true },
            .{ .key = "bike", .label = "By bike", .summary = "Riverside trail, 50 minutes" },
        },
    } };
    const time: html.ResponseBlock = .{ .options = .{
        .action = "/save",
        .fragment = thread.id,
        .prompt = "When should we arrive?",
        .mode = .radio,
        .submit_label = "Save",
        .options = &.{
            .{ .key = "morning", .label = "Before noon" },
            .{ .key = "afternoon", .label = "After lunch" },
        },
    } };
    try doc.begin(out);
    try out.writeAll("<main><h1>Trip planner</h1><label>Private draft <input id=\"outside\"></label>");
    try thread.begin(out);
    try route.write(out);
    try time.write(out);
    try thread.link(out, "/next", "Next");
    try thread.end(out);
    try out.writeAll("</main>");
    try doc.end(out);
}

pub fn main(init: std.process.Init) !void {
    var buffer: [8192]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try writePage(&out);
    try std.Io.File.stdout().writeStreamingAll(init.io, out.buffered());
}
