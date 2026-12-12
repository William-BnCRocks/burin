const std = @import("std");
const event = @import("event.zig");
const repair = @import("repair.zig");
const discover = @import("discover.zig");
const layers = @import("layers.zig");
const bench = @import("bench.zig");
const Writer = std.Io.Writer;

const help =
    \\burin-author · Zig 0.17.1
    \\  find QUERY | inspect ID
    \\  diagnose LAYOUT WIDTH HEIGHT KEYBOARD LABEL_PX ACTION_PX [INSET]
    \\  replay KEY | explore | layers
    \\  sheet | preview FAMILY POLICY WIDTH HEIGHT KEYBOARD
    \\  pin FAMILY POLICY
    \\  brief [example] | score TRIALS.jsonl
    \\FAMILY: editorial instrument gallery
    \\LAYOUT: inline_row stacked compact  POLICY: LAYOUT or prefer_inline
    \\HTML commands write to stdout. Redirect sheet or preview to a file.
    \\
;

fn number(s: []const u8) !u16 {
    return std.fmt.parseUnsigned(u16,s,10) catch error.ExpectedPixels;
}

fn parse(comptime E:type,s:[]const u8) !E {
    return std.meta.stringToEnum(E,s) orelse error.UnknownChoice;
}

fn spec(f:[]const u8,p:[]const u8) !event.Event {
    var e = event.sample;
    e.family = try parse(event.Family,f);
    e.policy = try parse(event.Policy,p);
    return e;
}

fn begin(w:*Writer) !void {
    try w.writeAll(
        \\<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        \\<meta http-equiv="Content-Security-Policy" content="default-src 'none';style-src 'unsafe-inline';img-src data:;base-uri 'none';form-action 'none'">
        \\<title>Burin · Signal Bloom</title><style>
        \\*{box-sizing:border-box}body{background:#101214;color:#eef2f5;margin:0;font:16px system-ui,sans-serif}
        \\main{max-width:1500px;margin:auto;padding:3vw}h1{font-size:clamp(36px,6vw,86px);letter-spacing:-.055em;line-height:1;margin:24px 0}
        \\h2{margin:30px 0 10px;text-transform:capitalize}p{color:#c0c9cf;max-width:62ch}
        \\.pair{display:flex;align-items:start;gap:16px;flex-wrap:wrap}.slot{max-width:100%;overflow:auto}section{border-radius:8px}
        \\code{color:#9fedca}summary:focus-visible{outline:3px solid #f63;outline-offset:2px}
        \\</style>
    );
}

fn sheet(w:*Writer) !void {
    try begin(w);
    try w.writeAll("<main><code>BURIN / AUTHORING</code><h1>Signal Bloom</h1><p>One event, three art directions. Each pair shows a 320 px phone with the keyboard open and a 768 px tablet. Select the action for a local preview.</p>");
    for (std.enums.values(event.Family)) |f| {
        var e=event.sample;
        e.family=f;
        try event.verify(e);
        try w.print("<h2>{s}</h2><code>pin {s} prefer_inline</code><div class=\"pair\" style=\"margin-top:14px\">",.{@tagName(f),@tagName(f)});
        for (event.profiles[1..3]) |v| {
            try w.writeAll("<div class=\"slot\">");
            // Cap visible poster space on the tablet, keeping its measured width.
            var card = v;
            if (card.width==768) card.height=576;
            try event.preview(w,e,card);
            try w.writeAll("</div>");
        }
        try w.writeAll("</div>");
    }
    try w.writeAll("<h2>Isolated motion</h2><p>Static geometry and a moving overlay share the same coordinate space.</p>");
    try layers.demo(w);
    try w.writeAll("</main></html>");
}

fn explore(w:*Writer) !void {
    for (std.enums.values(event.Policy)) |p| {
        var failures:usize=0;
        var first:?repair.Input=null;
        var checked:usize=0;
        for (280..901) |width| {
            for ([_]u16{0,300}) |keyboard| {
                const i=try event.input(event.sample,.{.width=@intCast(width),.height=640,.keyboard=keyboard});
                checked+=1;
                if (event.choose(p,i)==null) {
                    failures+=1;
                    if(first==null) first=i;
                }
            }
        }
        try std.json.Stringify.value(.{.policy=p,.checked=checked,.failures=failures,.first=first},.{},w);
        try w.writeByte('\n');
    }
}

fn pin(w:*Writer,e:event.Event) !void {
    try event.verify(e);
    try w.print(
        \\const ui = @import("event.zig");
        \\pub const poster: ui.Event = .{{
        \\    .family = .{s},
        \\    .policy = .{s},
        \\    .title = "Signal Bloom",
        \\    .detail = "Room 02 / 21:00",
        \\    .label = "Two seats left",
        \\    .action = "Reserve seats",
        \\}};
        \\test "pinned event fits reference profiles" {{
        \\    try ui.verify(poster);
        \\}}
        \\
    ,.{@tagName(e.family),@tagName(e.policy)});
}

const Command = enum { find, inspect, diagnose, replay, explore, layers, sheet, preview, pin, brief, score, help };
fn run(w:*Writer,args:[]const []const u8,io:std.Io,alloc:std.mem.Allocator) !void {
    if(args.len==0 or std.mem.eql(u8,args[0],"--help")) return w.writeAll(help);
    const cmd=try parse(Command,args[0]);
    const a=args[1..];
    const ok=switch(cmd){
        .help,.explore,.sheet,.layers=>a.len==0,
        .find,.inspect,.replay,.score=>a.len==1,
        .pin=>a.len==2,
        .preview=>a.len==5,
        .diagnose=>a.len==6 or a.len==7,
        .brief=>a.len==0 or (a.len==1 and std.mem.eql(u8,a[0],"example")),
    };
    if(!ok) return error.InvalidArguments;
    switch(cmd){
        .help=>try w.writeAll(help),
        .find=>try discover.find(w,a[0]),
        .inspect=>try discover.inspect(w,a[0]),
        .replay=>try repair.replay(w,a[0]),
        .diagnose=>try repair.diagnose(w,.{.width=try number(a[1]),.height=try number(a[2]),.keyboard=try number(a[3]),.title_width=try number(a[4]),.action_width=try number(a[5]),.inset=if(a.len==7) try number(a[6]) else 0},try parse(repair.Layout,a[0])),
        .explore=>try explore(w),
        .layers=>try layers.report(w),
        .pin=>try pin(w,try spec(a[0],a[1])),
        .preview=>{
            const e=try spec(a[0],a[1]);
            const view:event.View=.{.width=try number(a[2]),.height=try number(a[3]),.keyboard=try number(a[4])};
            const i=try event.input(e,view);
            if(event.choose(e.policy,i)==null) return error.NoFit;
            try begin(w);
            try event.preview(w,e,view);
            try w.writeAll("</html>");
        },
        .sheet=>try sheet(w),
        .brief=>{
            try bench.brief(w);
            try w.writeAll(
                \\Return ONLY a Zig 0.17.1 Event struct literal, no Markdown, no declarations or semicolon.
                \\Fields in order: family (enum editorial, instrument, gallery), policy (enum inline_row, stacked, compact, prefer_inline), title, detail, label, action (strings).
                \\The harness checks all widths. inline_row requires 346 px. prefer_inline explicitly permits stacking when needed.
                \\
            );
            if (a.len>0) try w.writeAll(
                \\Copy this Zig shape, changing the text and choosing the family and policy for the task:
                \\.{ .family = .gallery, .policy = .prefer_inline, .title = "Night Ride", .detail = "Hall A", .label = "Available", .action = "Book now" }
                \\
            );
        },
        .score=>{
            const data=try std.Io.Dir.cwd().readFileAlloc(io,a[0],alloc,.limited(262656));
            defer alloc.free(data);
            try bench.score(w,data);
        },
    }
}

pub fn main(init:std.process.Init) !void {
    const args=try init.minimal.args.toSlice(init.arena.allocator());
    // Stage output so an invalid choice never leaks a partial HTML or Zig file.
    const buf=try init.gpa.alloc(u8,2*1024*1024);
    defer init.gpa.free(buf);
    var w=Writer.fixed(buf);
    run(&w,args[1..],init.io,init.gpa) catch |err| {
        std.debug.print("{{\"error\":\"{s}\",\"usage\":\"burin-author --help\"}}\n",.{@errorName(err)});
        std.process.exit(1);
    };
    try std.Io.File.stdout().writeStreamingAll(init.io,w.buffered());
}

test {
    _=event;
    _=repair;
    _=discover;
    _=layers;
    _=bench;
}
test "contact sheet includes all choices, no script, and six measured bars" {
    const memory=try std.testing.allocator.alloc(u8,2*1024*1024);
    defer std.testing.allocator.free(memory);
    var w=Writer.fixed(memory);
    try sheet(&w);
    try std.testing.expectEqual(6,std.mem.count(u8,w.buffered(),"data-layout="));
    try std.testing.expect(std.ascii.findIgnoreCase(w.buffered(),"<script")==null);
    try std.testing.expectError(error.NoFit,pin(&w,try spec("gallery","inline_row")));
}
