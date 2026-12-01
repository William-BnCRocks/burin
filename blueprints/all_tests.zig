//! Test aggregator for all copyable UI blueprints (`zig build test-blueprints`).
//! Kept strictly outside `src/root.zig` so downstream apps never compile or link
//! opinionated widgets unless they copy a blueprint into their own codebase.

test {
    _ = @import("icons_studio.zig");
    _ = @import("buttons_and_pills.zig");
    _ = @import("tabs.zig");
    _ = @import("text_input.zig");
    _ = @import("slider.zig");
    _ = @import("dropdown.zig");
    _ = @import("overlays.zig");
    _ = @import("toggles.zig");
    _ = @import("feedback.zig");
}
