const ui = @import("../event.zig");

test "choose a responsive poster" {
    var poster = ui.sample;
    poster.family = .instrument;
    poster.policy = .prefer_inline;
    try ui.verify(poster);
}
