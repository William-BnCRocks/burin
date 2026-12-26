//! Fixture app for the browser audio deck test suite.
const ui = @import("burin").ui;

const main_page = [_]ui.Node{
    .{ .heading = "Audio Lab" },
    .{ .link = .{ .id = 1, .label = "Plain page", .path = "/plain.html" } },
    .{ .link = .{ .id = 2, .label = "Nested deck", .path = "/nested/deck.html" } },
    .{ .audio_deck = .{
        .group = "ab",
        .label = "A/B <Deck>",
        .target_lufs_tenth = -140,
        .loudness_match = true,
        .hotkeys = true,
    } },
    .{ .audio = .{
        .src = "/media/take-a.wav",
        .label = "Take <A>",
        .group = "ab",
        .hotkey = 'A',
        .lufs_tenth = -140,
        .peak_dbfs_tenth = -10,
        .caption = "Control & \"reference\"",
    } },
    .{ .audio = .{
        .src = "/media/take-b.wav",
        .label = "Take B",
        .group = "ab",
        .hotkey = 'B',
        .lufs_tenth = -200,
        .peak_dbfs_tenth = -10,
    } },
    .{ .audio = .{
        .src = "/media/take-c.wav",
        .label = "Take C",
        .group = "ab",
        .hotkey = 'E',
        .lufs_tenth = -160,
        .peak_dbfs_tenth = -20,
    } },
    .{ .audio_deck = .{
        .group = "alt",
        .label = "Alt Deck",
        .target_lufs_tenth = -160,
        .loudness_match = true,
        .hotkeys = true,
    } },
    .{ .audio = .{
        .src = "/media/alt-1.wav",
        .label = "Alt One",
        .group = "alt",
        .hotkey = 'C',
        .lufs_tenth = -160,
        .peak_dbfs_tenth = -30,
    } },
    .{ .audio = .{
        .src = "/media/alt-2.wav",
        .label = "Alt Two",
        .group = "alt",
        .hotkey = 'D',
        .lufs_tenth = -190,
        .peak_dbfs_tenth = -30,
    } },
};

const plain_page = [_]ui.Node{
    .{ .heading = "Plain" },
    .{ .text = "No audio controls or script here." },
    .{ .link = .{ .id = 3, .label = "Audio Lab", .path = "/" } },
    .{ .link = .{ .id = 4, .label = "Nested deck", .path = "/nested/deck.html" } },
};

const nested_page = [_]ui.Node{
    .{ .heading = "Nested Deck" },
    .{ .audio_deck = .{ .group = "nested", .label = "Nested", .target_lufs_tenth = -140 } },
    .{ .audio = .{ .src = "/media/nested.wav", .label = "Nested Take", .group = "nested", .hotkey = 'N', .lufs_tenth = -140 } },
    .{ .link = .{ .id = 5, .label = "Back to plain", .path = "/plain.html" } },
};

pub const app: ui.App = .{
    .name = "Audio Lab",
    .pages = &.{
        .{ .path = "/", .title = "Audio Lab", .children = &main_page },
        .{ .path = "/plain.html", .title = "Plain", .children = &plain_page },
        .{ .path = "/nested/deck.html", .title = "Nested Deck", .children = &nested_page },
    },
};
