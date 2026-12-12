//! Steward · static mail studies. Run from the repository root and redirect stdout.
const std = @import("std");
const Writer = std.Io.Writer;

const State = enum { workspace, split, inbox, draft, extended };
const View = struct {
    state: State,
    title: []const u8,
    width: u16,
    height: u16 = 600,
    keyboard: u16 = 0,
};
const views = [_]View{
    .{ .state = .workspace, .title = "Desktop / Workspace", .width = 1240, .height = 684 },
    .{ .state = .split, .title = "Tablet / Conversation", .width = 828 },
    .{ .state = .inbox, .title = "Phone / Inbox", .width = 384 },
    .{ .state = .draft, .title = "Phone / Keyboard open", .width = 320, .height = 640, .keyboard = 300 },
    .{ .state = .extended, .title = "Phone / Long copy", .width = 384, .height = 640 },
};

const split_at = 680;
const rail_at = 1024;
const rail = 196;
const list = 272;
const wide_list = 332;

fn check(v: View) !void {
    if (v.keyboard >= v.height) return error.NoViewport;
    const wide = v.state == .workspace and v.width >= rail_at;
    const paired = wide or ((v.state == .workspace or v.state == .split) and v.width >= split_at);
    const reserved: u16 = if (wide) rail + wide_list else if (paired) list else 0;
    if (v.width < reserved + @as(u16, if (paired) 400 else 280)) return error.TooNarrow;
    // Header, minimum readable scroll area, and optional saved reply.
    const footer: u16 = if (v.state == .draft) 112 else 0;
    if (v.height - v.keyboard < 64 + 144 + footer) return error.TooShort;
}

const Icon = enum { inbox, clock, sent, draft, archive, file, reply, check, mail };
fn icon(w: *Writer, kind: Icon) !void {
    const path: []const u8 = switch (kind) {
        .inbox => "M3 14 6 5h12l3 9v5H3zM3 14h5l2 3h4l2-3h5",
        .clock => "M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0M12 7v5l4 2",
        .sent => "M3 10 21 3l-6 18-4-8zM11 13 21 3",
        .draft => "M5 15 17 3l4 4L9 19l-6 2zM14 6l4 4",
        .archive => "M3 4h18v5H3zM5 9v11h14V9M10 13h4",
        .file => "M6 3h8l5 5v13H6zM14 3v6h5M10 14h5M10 17h3",
        .reply => "M10 5 3 11l7 6v-4q8 0 11 6-1-10-11-10z",
        .check => "M4 12l5 5L20 6",
        .mail => "M3 5h18v14H3zM3 6l9 7 9-7",
    };
    try w.print("<svg aria-hidden=\"true\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.7\" stroke-linejoin=\"round\" stroke-linecap=\"round\"><path d=\"{s}\"/></svg>", .{path});
}

const mark =
    \\<svg aria-hidden="true" viewBox="0 0 36 36" fill="#ff754b"><path d="M1 12 18 2l17 10-17 10zM1 16l15 9v10L1 26zM35 16v10L20 35V25z"/></svg>Steward
;
fn sidebar(w: *Writer) !void {
    try w.writeAll("<aside><div class=brand>" ++ mark ++ "</div><small>Mailbox</small>");
    for ([_]Icon{ .inbox, .clock, .sent, .draft, .archive }, [_][]const u8{ "Inbox <b>3</b>", "Later", "Sent", "Drafts <b>1</b>", "Archive" }) |kind, label| {
        try w.writeAll("<div class=folder>");
        try icon(w, kind);
        try w.print("{s}</div>", .{label});
    }
    try w.writeAll(
        \\<small>Projects</small><div class=folder><i></i>Fieldwork</div><div class=folder><i></i>Studio</div><div class=folder><i></i>Personal</div>
        \\<div class=profile><span class=avatar>JL</span><div>June Lin<br><span>Studio North</span></div></div></aside>
    );
}

const Mail = struct { []const u8, []const u8, []const u8, []const u8, []const u8 };
const messages = [_]Mail{
    .{ "MK", "Mira Kim", "10:42", "The alpine edition", "The printer just sent the final proof." },
    .{ "TO", "Theo Ortiz", "10:18", "A space for the launch", "I put a hold on the courtyard for us." },
    .{ "AB", "Ada Bell", "09:36", "October studio notes", "Two small changes to our schedule…" },
    .{ "RW", "Ravi West", "08:15", "Revised shipping quote", "Here are the rates for the first run." },
    .{ "NS", "Nina Shah", "Tue", "Photo selects · Dolomites", "I left the contact sheets on your desk." },
    .{ "EF", "Eli Ford", "Mon", "Paper samples", "The uncoated stock arrived this morning." },
    .{ "LC", "Lea Cole", "Mon", "Bookshop window", "We have room for six prints upstairs." },
};
fn inbox(w: *Writer) !void {
    try w.writeAll("<section class=list><header><h2>Inbox</h2><span>3 unread</span></header>");
    for (messages, 0..) |m, index| {
        try w.print("<div class=row><span class=avatar>{s}</span><div><div class=line><strong>{s}</strong><time>{s}</time></div><b>{s}</b><div class=snippet>{s}</div></div>", m);
        if (index >= 1 and index <= 3) try w.writeAll("<em aria-label=Unread></em>");
        try w.writeAll("</div>");
    }
    try w.writeAll("</section>");
}

const proof =
    \\<svg class=proof viewBox="0 0 600 156" preserveAspectRatio="xMidYMid slice" role="img" aria-label="Cover proof with an apricot sun setting over jagged indigo peaks">
    \\<path fill="#ffba93" d="M0 0h600v156H0z"/><circle fill="#fff0bf" cx="382" cy="66" r="50"/>
    \\<path fill="#ed815c" d="M0 84 62 42 110 69 193 23 280 80 316 52 416 100 499 34 600 80V156H0"/>
    \\<path fill="#a45461" d="M0 90 84 65 144 100 243 43 346 105 400 88 466 53 546 90 600 62V156H0"/>
    \\<path fill="#57415e" d="M0 60 83 91 152 125 226 94 264 105 324 75 378 114 470 82 533 26 600 71V156H0"/>
    \\<path fill="#ffd5aa" d="m533 26-26 51 6-26-43 31zm0 0 37 25-18-6 4 14zM324 75l-16 23 4-13-48 20z"/>
    \\<path fill="#29273f" d="M0 86q80 4 163 40l65-12 91 26 100-27 63-9 118-37v89H0"/>
    \\<path stroke="#492942" stroke-width="2" fill="none" d="M275 31q5-2 9 3 2-6 9-6m10-10q4 0 7 3 2-4 6-4"/></svg>
;

fn sender(w: *Writer, june: bool) !void {
    try w.writeAll(if (june)
        "<div class=sender><span class='avatar june'>JL</span><strong>June Lin</strong><time>09:12</time></div>"
    else
        "<div class=sender><span class=avatar>MK</span><strong>Mira Kim</strong><span>to me</span><time>10:42</time></div>");
}

fn thread(w: *Writer, state: State) !void {
    try w.writeAll("<section class=thread><header>");
    try icon(w, .mail);
    try w.writeAll("Fieldwork <span class=status>");
    try icon(w, .clock);
    try w.writeAll("Awaiting review</span></header><div class=body><h2>");
    try w.writeAll(if (state == .extended) "The alpine edition — final jacket, foldout map and regional distribution notes" else "The alpine edition");
    try w.writeAll("</h2>");
    if (state != .draft) {
        try sender(w, true);
        try w.writeAll("<p>Could we try the warmer sky on the cover? I’d love to see how it sits against the ridge.</p><hr>");
    }
    try sender(w, false);
    try w.writeAll("<p>The printer just sent the final proof. We kept the apricot sky and deepened the shadows. Can you sign off by noon?</p>");
    if (state == .extended) try w.writeAll("<p>The map now folds along the valley so the trail names stay legible. I’ve included the revised jacket in the same file for the bookshops in Bolzano and Innsbruck.</p>");
    if (state != .draft) {
        try w.writeAll("<div class=attachment>" ++ proof ++ "<div class=file>");
        try icon(w, .file);
        try w.writeAll(if (state == .extended) "<b>Fieldwork_AlpineEdition_InternationalDistribution_PrintProof_Revision08.pdf</b>" else "<b>Alpine cover.pdf</b>");
        try w.writeAll("<span>2.4 MB</span></div></div>");
    }
    try w.writeAll("</div>");
    if (state == .draft) {
        try w.writeAll("<footer><div class=line>");
        try icon(w, .reply);
        try w.writeAll("Mira Kim<span class=status>");
        try icon(w, .check);
        try w.writeAll("Saved</span></div>Love the warmer sky. Let’s go to print.<u></u></footer>");
    }
    try w.writeAll("</section>");
}

const css =
    \\*{box-sizing:border-box}body{margin:0;background:#f4f2ed;color:#262333;font:14px/1.45 "Helvetica Neue",Arial,sans-serif}
    \\main{width:min(1240px,calc(100% - 8vw));margin:36px auto 80px}
    \\h1,h2,p,figure{margin:0}h1,.brand,.line,.sender,header,.folder,.profile,.file,.status,figcaption,.mast{display:flex;align-items:center;gap:10px}
    \\.mast,figcaption{justify-content:space-between}.mast{border-bottom:1px solid #d4d0c8;padding-bottom:24px;flex-wrap:wrap}
    \\h1,.brand{font-size:30px;letter-spacing:-1.4px;font-weight:700}svg{width:18px;height:18px;flex:none}h1 svg{width:34px;height:34px}
    \\.mast p,figcaption span,small,.keys{font:11px/1.4 ui-monospace,"Liberation Mono",monospace;letter-spacing:1px;text-transform:uppercase}
    \\.mast p,figcaption span{color:#686471}figcaption{font-weight:bold;padding:24px 0 12px;flex-wrap:wrap}figcaption b{color:#b74b28;margin-right:10px;font:12px monospace}
    \\.sheet{display:grid;grid-template-columns:minmax(0,828fr) minmax(340px,384fr);gap:12px 28px}
    \\figure{min-width:0;width:min(100%,var(--w));container-type:inline-size}.workspace{grid-column:1/-1}
    \\.frame{background:white;border-radius:16px;box-shadow:0 0 0 1px #24203314,0 12px 28px -14px #29233435;overflow:hidden}
    \\.app{display:grid;height:var(--h);grid-template-columns:minmax(0,1fr)}section,aside{min-width:0;min-height:0}
    \\aside{background:#292638;color:#edeaf6;padding:22px 14px 16px;display:none;flex-direction:column;overflow:auto}
    \\.brand{font-size:21px;letter-spacing:-.8px;margin:0 10px 12px}.brand svg{width:24px;height:24px}
    \\small{margin:28px 12px 10px;color:#bab4cc}.folder{padding:10px 12px;font-size:13px;gap:12px}
    \\small:first-of-type+.folder{background:#464258;border-radius:8px;color:white;font-weight:bold}
    \\.folder b,time,.file span,header span,.status{margin-left:auto}.folder b{font-size:12px;color:#ffd2bc}
    \\i,em{width:8px;height:8px;border-radius:50%;background:#fb8055;margin:0 5px}.folder:nth-last-child(3) i{background:#afa5ff}.folder:nth-last-child(2) i{background:#88d6bd}
    \\.profile{margin-top:auto;border-top:1px solid #ffffff25;padding:18px 8px 0;font-size:13px}.profile div span{font-size:12px;color:#c5bfd4}
    \\.list{overflow:auto;background:#fcfbfa;border-right:1px solid #ece9e6;scrollbar-width:thin}
    \\header{height:64px;flex:none;border-bottom:1px solid #ece9e6;padding:0 20px;font-weight:600}
    \\header span,time,.sender>span:not(.avatar),.file span{font-size:12px;color:#706c79;font-weight:400;white-space:nowrap}
    \\h2{font-size:22px;letter-spacing:-.8px}.row{display:grid;grid-template-columns:auto minmax(0,1fr);gap:12px;padding:16px 20px;border-bottom:1px solid #ece9e6;position:relative}
    \\.avatar{width:34px;height:34px;display:grid;place-items:center;border-radius:50%;font-size:12px;font-weight:bold;background:#ffdbc9;color:#893c24;flex:none}
    \\.row:nth-child(3n) .avatar,.june,.profile .avatar{background:#e3ddfa;color:#54438e}.row:nth-child(3n+1) .avatar{background:#d1eae0;color:#295e53}
    \\.row:nth-child(5) .avatar{background:#ffe7ac;color:#76531f}.row b,.snippet{display:block;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;font-size:13px}
    \\.row b{margin:3px 0 1px}.snippet{color:#716c76}.row em{position:absolute;left:3px;top:29px;width:6px;height:6px;background:#ef6036}
    \\.thread{display:flex;flex-direction:column}.thread header{font-size:13px;padding:0 clamp(16px,3cqw,40px)}
    \\.status{color:#875017;background:#fff1d8;font-size:12px;border-radius:20px;padding:4px 9px;gap:5px}.status svg{width:14px;height:14px}
    \\.body{overflow:auto;overflow-wrap:anywhere;padding:24px clamp(18px,3cqw,40px) 32px;flex:1}
    \\.body h2{font:normal clamp(27px,3.3cqw,40px)/1.12 Georgia,"Liberation Serif",serif;letter-spacing:-.035em;margin-bottom:22px;text-wrap:balance}
    \\.body p,footer{font-size:15px;line-height:1.55;color:#494451}.body p{margin:10px 0;max-width:68ch}
    \\hr{border:none;border-top:1px solid #ece9e6;margin:20px 0}.attachment{border:1px solid #e6e2df;border-radius:10px;overflow:hidden;margin-top:18px}
    \\.proof{display:block;width:100%;height:clamp(90px,12cqw,152px)}.file{padding:12px 14px;font-size:13px}.file svg{color:#bc4925}
    \\footer{padding:12px 18px;border-top:1px solid #ddd9d5;flex:none;background:#fffaf7}footer .line{font-size:13px;margin-bottom:8px;font-weight:bold}footer .status{background:#e2f2e8;color:#24644d}
    \\u{border-right:2px solid #ed6234}.keys{height:var(--keyboard);display:grid;place-items:center;color:#635e6e;background:repeating-linear-gradient(135deg,#e1dfe5 0 1px,#ecebef 1px 8px)}
    \\.draft .body{padding-block:12px}.draft h2{font-size:22px;margin-bottom:8px}.draft p{font-size:14px;margin-bottom:0}
    \\.stress{grid-column:1/-1;display:flex;justify-content:center;gap:32px;align-items:start}
    \\@media(max-width:1120px){.sheet{display:flex;flex-wrap:wrap;justify-content:center}.stress{flex-wrap:wrap;width:100%}}
    \\@media(max-width:440px){main{width:calc(100% - 24px);margin-top:18px}.mast p{font-size:10px}}
;

pub fn sheet(w: *Writer) !void {
    for (views) |v| try check(v);
    try w.writeAll(
        \\<!doctype html><html lang=en><meta charset=utf-8><meta name=viewport content="width=device-width, initial-scale=1"><title>Steward · Inbox studies</title><style>
    ++ css);
    try w.print(
        \\@container (width < {d}px){{.workspace .list,.split .list{{display:none}}}}
        \\@container (width >= {d}px){{.workspace .app,.split .app{{grid-template-columns:{d}px minmax(0,1fr)}}
        \\.workspace .row:first-of-type,.split .row:first-of-type{{background:#ffede4;box-shadow:inset 3px 0 #f56c40}}}}
        \\@container (width >= {d}px){{.workspace .app{{grid-template-columns:{d}px {d}px minmax(0,1fr)}}aside{{display:flex}}}}
        \\@container (width < 320px){{.thread header{{gap:5px;padding:0 10px}}.row{{padding-right:12px}}.line{{gap:4px}}}}
    , .{ split_at, split_at, list, rail_at, rail, wide_list });
    try w.writeAll("</style><main><div class=mast><h1>" ++ mark ++ "</h1><p>Inbox studies &nbsp; / &nbsp; 01 — 05</p></div><div class=sheet>");
    for (views, 1..) |v, n| {
        if (v.state == .draft) try w.writeAll("<div class=stress>");
        try w.print("<figure class={s} style=\"--w:{d}px;--keyboard:{d}px;--h:{d}px\"><figcaption><div><b>0{d}</b>{s}</div><span>≤ {d} × {d}</span></figcaption><div class=frame><div class=app>", .{ @tagName(v.state), v.width, v.keyboard, v.height - v.keyboard, n, v.title, v.width, v.height });
        if (v.state == .workspace) try sidebar(w);
        if (v.state == .workspace or v.state == .split or v.state == .inbox) try inbox(w);
        if (v.state != .inbox) try thread(w, v.state);
        try w.writeAll("</div>");
        if (v.keyboard > 0) try w.print("<div class=keys>Keyboard · {d} px</div>", .{v.keyboard});
        try w.writeAll("</div></figure>");
    }
    try w.writeAll("</div></div></main></html>\n");
}

pub fn main(init: std.process.Init) !void {
    var buffer: [65536]u8 = undefined;
    var w = Writer.fixed(&buffer);
    try sheet(&w);
    try std.Io.File.stdout().writeStreamingAll(init.io, w.buffered());
}

test "all specimen widths including transitions and keyboard boundary" {
    for (views) |view| {
        var v = view;
        v.width = 280;
        while (v.width <= view.width) : (v.width += 1) try check(v);
    }
    var v = views[3];
    v.width = 279;
    try std.testing.expectError(error.TooNarrow, check(v));
    v.width = 320;
    v.keyboard = 320;
    try check(v);
    v.keyboard += 1;
    try std.testing.expectError(error.TooShort, check(v));
    v.keyboard = v.height;
    try std.testing.expectError(error.NoViewport, check(v));
}

test "sheet emits every state deterministically without active controls" {
    var first: [65536]u8 = undefined;
    var second: [65536]u8 = undefined;
    var a = Writer.fixed(&first);
    var b = Writer.fixed(&second);
    try sheet(&a);
    try sheet(&b);
    try std.testing.expectEqualStrings(a.buffered(), b.buffered());
    try std.testing.expectEqual(views.len, std.mem.count(u8, a.buffered(), "<figure "));
    inline for (.{ "<script", "<button", "<input", "http:", "https:", "url(" }) |token| {
        try std.testing.expect(std.mem.indexOf(u8, a.buffered(), token) == null);
    }
}
