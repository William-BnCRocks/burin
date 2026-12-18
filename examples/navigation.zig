const ui = @import("burin").ui;

// Client vocabulary and palette selection live here, outside the framework.
const stationery = .{
    .parchment = 0xf5f1e8ff,
    .mint = 0xe0ebe6ff,
    .stamp = 0x143f3fff,
    .date = 0x73522eff,
};

fn letter(comptime from: []const u8, comptime subject: []const u8, comptime body: []const u8) ui.Node {
    return ui.styled(.{ .background = 0xffffffff, .padding = 20, .radius = 18, .gap = 8 }, .{ .card = &.{
        ui.styled(.{ .foreground = stationery.date, .weight = 700 }, .{ .caption = from }),
        .{ .title = subject },
        .{ .text = body },
    } });
}

pub const app: ui.App = .{
    .name = "Postmark",
    .max_width = 1120,
    .panel_width = 400,
    .panel_collapse_below = 768,
    .tokens = .{ .paper = stationery.parchment, .panel = stationery.mint, .accent = stationery.stamp },
    .styles = &.{
        .{ .role = .link, .style = .{ .underline = false, .hover = .{ .underline = true } } },
        .{ .role = .submit, .style = .{ .radius = 14 } },
        .{ .role = .app, .style = .{ .padding = 20, .gap = 16 } },
        .{ .role = .heading, .style = .{ .letter_spacing = -0.045 } },
        .{ .role = .title, .style = .{ .letter_spacing = -0.035 } },
        .{ .role = .caption, .style = .{ .letter_spacing = 0.085 } },
        .{ .role = .panel, .style = .{ .radius = 18 } },
    },
    .navigation = &.{
        .{ .id = 1, .label = "Inbox", .path = "/" },
        .{ .id = 2, .label = "Sent", .path = "/sent.html" },
        .{ .id = 3, .label = "Account", .path = "/account.html", .external = true },
    },
    .pages = &.{
        .{ .path = "/", .title = "Inbox", .children = &.{
            .{ .heading = "Inbox" },
            letter("STUDIO   /   09:24", "First light, final proofs", "The new cover is ready for review. Can you check the blue on the ridge before we send it to print?"),
            letter("FIELD NOTES   /   YESTERDAY", "December dispatch", "Three more field recordings arrived from the coast."),
        } },
        .{ .path = "/sent.html", .title = "Sent", .children = &.{
            .{ .heading = "Sent" }, letter("TO STUDIO   /   MONDAY", "Re: Winter issue", "Let's use the wide crop and leave some room for the title."),
        } },
        .{ .path = "/account.html", .title = "Account", .children = &.{.{ .heading = "Account" }} },
    },
    .panel = &.{
        ui.styled(.{ .font_family = "Georgia", .letter_spacing = 0 }, .{ .title = "Compose" }),
        .{ .text = "Demo only. Delivery requires a POST endpoint." },
        .{ .form = .{ .action = "/messages", .children = &.{
            .{ .textarea = .{ .id = 4, .name = "body", .label = "Message", .required = true } },
            .{ .row = &.{
                ui.styled(.{ .foreground = stationery.stamp, .background = 0xffffffff, .border = stationery.stamp, .border_width = 1 }, .{ .submit = .{ .id = 5, .label = "Draft", .name = "intent", .value = "draft", .validate = false } }),
                .{ .submit = .{ .id = 6, .label = "Send", .name = "intent", .value = "send" } },
            } },
        } } },
    },
};
