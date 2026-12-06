const burin = @import("burin");

var g_track: burin.spring.SpringTrack = .{};

pub export fn burin_consumer_smoke_step(target: f32) f32 {
    g_track.retarget(target, .SNAPPY);
    _ = g_track.step(16_666_667);
    return g_track.value;
}
