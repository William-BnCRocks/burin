const burin = @import("burin");
const app = @import("application").app;
fn render(route: []const u8, out: *@import("std").Io.Writer) ![]const u8 {
    return burin.ui.web.view(app, route, out);
}
comptime {
    burin.html.exportViews(render, 65536);
}
