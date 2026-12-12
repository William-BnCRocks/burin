const std = @import("std");
const etch = @import("etch.zig");
const layout = @import("layout.zig");
const Writer = std.Io.Writer;

// Visible version ranges transcribed from caniuse.com/css-grid (CC BY 4.0).
// Rows align at the current version, then optionally show a preview release.
const Browser = struct {
    name: []const u8,
    accent: []const u8,
    cells: [6][]const u8,
};
const browsers = [_]Browser{
    .{ .name = "Chrome", .accent = "#3673ad", .cells = .{ "n4-28", "n29-56", "y57", "y58-158", "y159", "y160-162" } },
    .{ .name = "Edge", .accent = "#39577e", .cells = .{ "", "", "a12-15", "y16-158", "y159", "" } },
    .{ .name = "Safari", .accent = "#777", .cells = .{ "", "", "n3.1-10", "y10.1-27.1", "y27.2", "y27.3-TP" } },
    .{ .name = "Firefox", .accent = "#874921", .cells = .{ "n2-39", "n40-51", "y52-53", "y54-161", "y162", "y163-165" } },
    .{ .name = "Opera", .accent = "#982529", .cells = .{ "", "n10-27", "n28-43", "y44-141", "y142", "" } },
    .{ .name = "IE", .accent = "#325279", .cells = .{ "", "", "n6-9", "a10", "a11", "" } },
    .{ .name = "Chrome for Android", .accent = "#3474b9", .cells = .{ "", "", "", "", "y159", "" } },
    .{ .name = "Safari on iOS", .accent = "#555", .cells = .{ "", "", "n3.2-10.2", "y10.3-27.1", "y27.2", "" } },
    .{ .name = "Samsung Internet", .accent = "#9a55ed", .cells = .{ "", "", "n4-5.4", "y6.2-30", "y31", "" } },
    .{ .name = "Opera Mini", .accent = "#a32427", .cells = .{ "", "", "", "", "nall", "" } },
    .{ .name = "Opera Mobile", .accent = "#a32427", .cells = .{ "", "", "", "n12-12.1", "y80", "" } },
    .{ .name = "UC Browser for Android", .accent = "#ede6d8", .cells = .{ "", "", "", "", "y15.5", "" } },
    .{ .name = "Android Browser", .accent = "#7ea539", .cells = .{ "", "", "", "n2.1-4.4.4", "y159", "" } },
    .{ .name = "Firefox for Android", .accent = "#916626", .cells = .{ "", "", "", "", "y162", "" } },
    .{ .name = "QQ Browser", .accent = "#ede6d8", .cells = .{ "", "", "", "", "y14.9", "" } },
    .{ .name = "Baidu Browser", .accent = "#ede6d8", .cells = .{ "", "", "", "", "y13.52", "" } },
};
const panel = 10;
var compositor: etch.EtchCompositor = undefined;

fn status(ch: u8) []const u8 {
    return switch (ch) {
        'a' => "Partial support",
        'n' => "Unsupported",
        'y' => "Supported",
        else => unreachable,
    };
}

fn makeMatrix() !void {
    const title = "CSS Grid by browser and version";
    compositor.initInPlace(1280, 286);
    const s = &compositor.surfaces[0];
    s.* = .{ .alive = true, .surface_id = 1, .root_node_id = panel, .flags = etch.SURFACE_FLAG_VISIBLE, .bounds = .{ 0, 0, 1280, 286 }, .title_len = title.len };
    @memcpy(s.title[0..title.len], title);
    compositor.surface_count = 1;
    const arena = &compositor.kernel.arena;
    _ = try arena.upsertNode(panel, layout.ROOT_PARENT_ID, .{ .role = .panel, .width = 1280, .height = 286 }, "");
    for (&browsers, 0..) |*b, col| {
        const id: u32 = @intCast(100 + 10 * col);
        const x: f32 = @floatFromInt(78 * col + @as(usize, if (col >= 6) 22 else 0));
        _ = try arena.upsertNode(id, panel, .{ .role = .container, .position = .absolute, .pos_x = x, .width = 74, .height = 286 }, "");
        _ = try arena.upsertNode(id + 1, id, .{ .role = .heading, .width = 74, .height = 82 }, b.name);
        for (b.cells, 0..) |cell, row| {
            if (cell.len == 0) continue;
            _ = try arena.upsertNode(id + 2 + @as(u32, @intCast(row)), id, .{
                .role = .button,
                .focusable = true,
                .position = .absolute,
                .width = 74,
                .height = 30,
                .pos_y = @floatFromInt(84 + row * 34),
            }, cell[1..]);
        }
    }
    arena.computeLayout(1280, 286);
}

// Preserve the production Etch tree and labels. Bind each button to its
// native popover at export time, so focus and Escape work without a host.
fn matrix(out: *Writer) !void {
    try makeMatrix();
    var buf: [32768]u8 = undefined;
    var html = Writer.fixed(&buf);
    try compositor.writeSemanticHtml(&html, "CSS Grid");
    const doc = html.buffered();
    const start = std.mem.find(u8, doc, "<section ") orelse return error.NoSection;
    const end = std.mem.find(u8, doc, "</main>") orelse return error.NoMain;
    const arena = &compositor.kernel.arena;
    try out.writeAll("<style>");
    for (&browsers, 0..) |*b, col| {
        const id: u32 = @intCast(100 + 10 * col);
        const rect = arena.nodes[arena.findIndexById(id).?].presentedRect();
        try out.print("[data-node-id='{d}']{{left:{d:.0}px;--accent:{s}}}", .{ id, rect[0], b.accent });
    }
    try out.writeAll("</style><div class=\"scroll\" tabindex=\"0\" role=\"region\" aria-label=\"Version chart\">");
    const marker = "<button data-node-id=\"";
    var parts = std.mem.splitSequence(u8, doc[start..end], marker);
    try out.writeAll(parts.first());
    while (parts.next()) |part| {
        const boundary = std.mem.findScalar(u8, part, '"') orelse return error.MissingId;
        const id = try std.fmt.parseInt(u32, part[0..boundary], 10);
        const row = id % 10 - 2;
        const b = browsers[(id - 100) / 10];
        const cell = b.cells[row];
        const rect = arena.nodes[arena.findIndexById(id).?].presentedRect();
        try out.print("<button class=\"{c} r{d}\" style=\"top:{d:.0}px\" popovertarget=\"p{d}\" aria-label=\"{s} {s}, {s}\" data-node-id=\"{s}", .{ cell[0], row, rect[1], id, b.name, cell[1..], status(cell[0]), part });
    }
    try out.writeAll("</div>");
    for (&browsers, 0..) |*b, col| {
        for (b.cells, 0..) |cell, row| {
            if (cell.len == 0) continue;
            const id = 102 + 10 * col + row;
            try out.print("<aside popover id=\"p{d}\"><b>{s} {s}</b><p>CSS Grid Layout · {s}</p><button popovertarget=\"p{d}\" popovertargetaction=\"hide\">Close</button></aside>", .{ id, b.name, cell[1..], status(cell[0]), id });
        }
    }
}

pub fn render(out: *Writer) !void {
    try out.writeAll(
        \\<style>
        \\*{box-sizing:border-box}body{margin:0;background:repeating-linear-gradient(90deg,#191610,#191610 9px,#1b1812 10px);color:#f3ecdf;font:16px/1.4 system-ui,sans-serif}
        \\main{width:92%;max-width:1740px;margin:auto}button,select,summary,label,a{cursor:pointer;font:inherit;color:inherit}a{color:#86b8ff}
        \\nav,.bar,.modes,.tabs{display:flex;align-items:center;gap:4px}nav{height:52px;margin-bottom:16px;color:#ccc;font-size:19px;font-weight:300}
        \\nav a,.modes label,.tabs label{background:#ffffff0e;color:inherit;text-decoration:none;padding:12px 14px}nav span{flex:1;text-align:center;color:#a59c91}
        \\.bar{font-size:39px;font-weight:300;justify-content:center;background:#803600;min-height:109px;gap:14px;color:white}
        \\select{max-width:42%;width:535px;background:#fff3;border:0;border-bottom:1px solid white;font-size:24px;padding:12px;text-align:center}option{color:black}
        \\details{font-size:22px;position:relative}summary{list-style:none}details div{position:absolute;right:0;width:230px;background:#392a1f;padding:15px;font-size:16px;z-index:3}
        \\article{background:#262118;margin-top:57px;padding:12px 16px 0;position:relative}h1{font-size:28px;font-weight:300;margin:0 0 17px}h1 small,.partial{color:#bec338;font-size:16px}
        \\.stats{float:right;text-align:right;line-height:1.8}.stats small{display:block;color:#bcb2a7}.stats b{color:#4acc53;font-weight:400}
        \\.baseline{border:1px solid #393326;padding:10px;display:inline-block}.baseline strong{color:#42b75c;font-size:20px}article>p{max-width:482px;line-height:1.5}
        \\.modes,.tabs{color:#d1c7b9;gap:2px;flex-wrap:wrap}.modes label{padding:7px 9px;font-size:13px}.modes label:has(:checked){background:#735000;color:white}
        \\input[type=radio]{position:absolute;opacity:0;width:1px;height:1px}label:has(:focus-visible),:focus-visible{outline:3px solid #ffb85e;outline-offset:2px}
        \\.scroll{overflow:auto;padding:5px 2px 10px;margin:2px 0 22px}.scroll section{width:1270px;height:286px;position:relative}
        \\[data-role=container]{position:absolute;width:74px}h2{font-size:14px;line-height:17px;font-weight:500;margin:0;height:82px;display:flex;justify-content:center;align-items:flex-end;text-align:center;padding-bottom:5px;border-bottom:4px solid var(--accent)}
        \\.scroll button{position:absolute;width:74px;height:30px;border:0;color:white;padding:0;font-weight:600;font-size:15px;letter-spacing:-.4px}
        \\.y{background:#096518}.n{background:repeating-linear-gradient(45deg,#781c0f,#781c0f 6px,#932e21 6px,#932e21 12px)}.a{background:repeating-linear-gradient(90deg,#515500,#515500 6px,#656812 6px,#656812 12px)}
        \\.scroll button:hover{filter:brightness(1.45)}.r4{box-shadow:0 0 0 3px #f8e1ba19}
        \\body:has(#current:checked) .scroll button:not(.r4),body:has(#gaps:checked) .y{display:none}
        \\body:has(#current:checked) .r4{top:84px!important}body:has(#current:checked) section{height:120px}
        \\body:has(#contrast:checked) .y{background:#005eb8}body:has(#contrast:checked) .n{background:#963600}
        \\body:has(option[value=mobile]:checked) [data-role=container]:nth-child(-n+6),body:has(option[value=desktop]:checked) [data-role=container]:nth-child(n+7){display:none}
        \\body:has(option[value=mobile]:checked) [data-role=container]{transform:translateX(-490px)}
        \\body:has(option[value=mobile]:checked) section{width:780px}body:has(option[value=desktop]:checked) section{width:468px}
        \\aside{background:#31291f;color:#fff;border:1px solid #786a59;padding:24px;min-width:280px}aside::backdrop{background:#0007}aside button{background:#824000;border:0;padding:8px 16px}
        \\.tabs label{padding:9px 14px}.tabs label:has(:checked),.info{background:#382e22}.info{padding:20px;margin:0 -16px;min-height:130px}.info p{display:none;margin:0}
        \\article:has(#notes:checked) #n,article:has(#issues:checked) #i,article:has(#sources:checked) #s{display:block}
        \\footer{color:#c9bcaa;margin:24px 0}article:before{content:"#";position:absolute;left:-32px;top:18px;font-size:24px;text-align:center;width:32px;background:#803600}
        \\@media(max-width:850px){nav span,article:before{display:none}nav{font-size:16px;height:auto;flex-wrap:wrap}nav a{padding:8px}main{width:96%}.bar{font-size:24px;flex-wrap:wrap;gap:8px;padding:12px 0}select{font-size:16px;padding:8px}details{font-size:16px}details div{right:auto;left:50%;transform:translateX(-50%)}article{margin-top:24px}.stats{float:none;text-align:left;font-size:14px}h1{font-size:23px}.tabs label{padding:8px}}
        \\</style>
        \\<nav><a href="#grid">Home</a><a href="#notes-area">Notes</a><span>Browser support for modern CSS layouts</span><a href="#matrix">Compare browsers</a><a href="#about">About</a></nav>
        \\<div class="bar">Can I use <select aria-label="Browser group"><option value="all">CSS Grid</option><option value="desktop">Desktop browsers</option><option value="mobile">Mobile browsers</option></select> ?
        \\<details><summary>⚙ Settings</summary><div><label><input type="checkbox" id="contrast"> Blue and orange cells</label></div></details></div>
        \\<article id="grid"><div class="stats"><small>Usage &nbsp; · &nbsp; % of all users</small>Global &nbsp; <b>97.36%</b> + <span class="partial">0.17%</span> = 97.53%<br>unprefixed: &nbsp; <b>97.36%</b></div>
        \\<h1>CSS Grid Layout (level 1) <small>▤ · CR</small></h1>
        \\<div class="baseline"><strong>◈</strong> &nbsp; <b>Baseline</b> &nbsp; Widely available across major browsers</div>
        \\<p>CSS Grid places content in rows and columns. Define tracks, size them with fractional units and position items anywhere in the grid, including across multiple tracks.</p>
        \\<div class="modes" id="matrix"><label><input type="radio" name="mode" checked>Current aligned</label><label><input type="radio" name="mode" id="current">Current only</label><label><input type="radio" name="mode" id="gaps">Support gaps</label></div>
    );
    try matrix(out);
    try out.writeAll(
        \\<div class="tabs" id="notes-area"><label><input type="radio" name="tab" id="notes" checked>Notes</label><label><input type="radio" name="tab" id="issues">Known issues</label><label><input type="radio" name="tab" id="sources">Resources</label></div>
        \\<div class="info"><p id="n">Choose a version for its support status. Solid green shows support, diagonal stripes show missing support and vertical stripes mark partial implementations.</p>
        \\<p id="i">Earlier versions of Edge and Internet Explorer implemented a prefixed grid syntax. Check placement and track sizing before relying on it.</p>
        \\<p id="s"><a href="https://caniuse.com/css-grid">Full support data</a> · <a href="https://www.w3.org/TR/css-grid-1/">Grid specification</a></p></div></article>
        \\<footer id="about">Burin layout study · Static excerpt adapted from <a href="https://caniuse.com/css-grid">Can I use</a> by Alexis Deveria and contributors under <a href="https://creativecommons.org/licenses/by/4.0/">CC BY 4.0</a>. Version ranges are grouped as captured.</footer>
    );
}

test "every Etch version button has a unique native detail" {
    var storage: [128 * 1024]u8 = undefined;
    var out = Writer.fixed(&storage);
    try render(&out);
    const doc = out.buffered();
    var key: [64]u8 = undefined;
    for (&browsers, 0..) |*b, col| {
        for (b.cells, 0..) |cell, row| {
            if (cell.len == 0) continue;
            const id = 102 + 10 * col + row;
            try std.testing.expectEqual(1, std.mem.count(u8, doc, try std.fmt.bufPrint(&key, "<aside popover id=\"p{d}\"", .{id})));
            try std.testing.expectEqual(1, std.mem.count(u8, doc, try std.fmt.bufPrint(&key, "popovertarget=\"p{d}\" aria-label", .{id})));
        }
    }
}
