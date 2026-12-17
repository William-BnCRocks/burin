const burin = @import("burin");
const app = @import("application").app;
fn render(route: []const u8, out: *@import("std").Io.Writer) ![]const u8 {
    return burin.ui.web.view(app, route, out);
}
comptime {
    const application = @import("application");
    const capacity = if (@hasDecl(application, "views_capacity")) application.views_capacity else 65536;
    if (capacity == 0) @compileError("views_capacity must be positive");
    burin.html.exportViews(render, capacity);
}
var command_state: burin.ui.State = .{};
comptime {
    @import("component_command_exports.zig").Host(&command_state).expose(true);
}
