comptime {
    @import("html").exportViews(@import("navigation.zig").render, 8192);
}
