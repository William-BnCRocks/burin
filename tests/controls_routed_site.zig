//! The controls fixture with the client router. Its stylesheet lies two directories deep.
const ui = @import("burin").ui;

pub const app = @import("controls_site.zig").app;
pub const document_options: ui.web.DocumentOptions = .{
    .navigation = true,
    .styles = .{ .linked = "/assets/css/site.css" },
};
