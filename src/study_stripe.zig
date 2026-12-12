const std = @import("std");
const grid = @import("grid.zig");
const Writer = std.Io.Writer;

// The silk is drawn beyond the viewport so the moving edges stay cropped.
// Paint the back of the fold, the broad sail and finally the turned gold rim.
const silk =
    \\<svg class="silk" aria-hidden="true" viewBox="0 0 1440 802" preserveAspectRatio="none">
    \\<defs>
    \\<path id="sail" d="M475 -60 C567 142 743 319 955 433 C1085 503 1195 546 1313 627 L1350 597 L1120 -60Z"/>
    \\<path id="fold" d="M1000 -60 H1267 Q1342 79 1368 285 L1402 389 Q1456 488 1500 631 V870 H1347 Q1360 472 1000 -60Z"/>
    \\<path id="hem" d="M1034 -60 C1205 154 1319 418 1325 863 H1358 C1431 292 1310 86 1174 -60Z"/>
    \\<clipPath id="cloth"><use href="#sail"/><use href="#fold"/><use href="#hem"/></clipPath>
    \\<clipPath id="weave"><use href="#sail"/></clipPath>
    \\<linearGradient id="sky" gradientUnits="userSpaceOnUse" x1="557" y1="20" x2="1175" y2="198">
    \\<stop stop-color="#cae3ff"/><stop offset=".16" stop-color="#bdd8ff"/><stop offset=".39" stop-color="#b5bcff"/>
    \\<stop offset=".54" stop-color="#c0acff"/><stop offset=".75" stop-color="#e79af9"/><stop offset=".92" stop-color="#ff97f8"/><stop offset="1" stop-color="#ff89ef"/>
    \\</linearGradient>
    \\<radialGradient id="fire" gradientUnits="userSpaceOnUse" cx="1510" cy="-177" r="781">
    \\<stop offset=".51" stop-color="#ff5814"/><stop offset=".66" stop-color="#ff9210"/>
    \\<stop offset=".756" stop-color="#ff9914"/><stop offset=".80" stop-color="#ffa517"/>
    \\<stop offset=".826" stop-color="#ffa220"/><stop offset=".88" stop-color="#ff8f91" stop-opacity=".8"/>
    \\<stop offset=".94" stop-color="#ef9ccb" stop-opacity=".22"/><stop offset="1" stop-color="#fa89dd" stop-opacity="0"/>
    \\</radialGradient>
    \\<linearGradient id="rose" gradientUnits="userSpaceOnUse" x1="1080" y1="42" x2="1200" y2="482">
    \\<stop stop-color="#ff8712" stop-opacity="0"/><stop offset=".24" stop-color="#ff8941" stop-opacity=".14"/>
    \\<stop offset=".51" stop-color="#ff6516" stop-opacity=".68"/><stop offset=".79" stop-color="#ff535e" stop-opacity=".93"/>
    \\<stop offset="1" stop-color="#ff4f94"/>
    \\</linearGradient>
    \\<radialGradient id="blush" gradientUnits="userSpaceOnUse" cx="1510" cy="-180" r="784">
    \\<stop offset=".78" stop-color="white"/><stop offset=".84" stop-color="white" stop-opacity=".89"/>
    \\<stop offset=".91" stop-color="white" stop-opacity=".29"/><stop offset=".965" stop-color="white" stop-opacity="0"/>
    \\</radialGradient>
    \\<mask id="dye"><use href="#sail" fill="url(#blush)"/></mask>
    \\<radialGradient id="ice" gradientUnits="userSpaceOnUse" cx="679" cy="13" r="228">
    \\<stop stop-color="#bbdfff" stop-opacity=".56"/><stop offset=".6" stop-color="#b9d4ff" stop-opacity=".26"/>
    \\<stop offset="1" stop-color="#ffcff5" stop-opacity="0"/>
    \\</radialGradient>
    \\<linearGradient id="back" gradientUnits="userSpaceOnUse" x1="1332" y1="0" x2="1432" y2="841">
    \\<stop stop-color="#f680bc"/><stop offset=".29" stop-color="#ff9cbd"/><stop offset=".47" stop-color="#ff77d5"/>
    \\<stop offset=".57" stop-color="#df6dea"/><stop offset=".73" stop-color="#9e60ee"/><stop offset="1" stop-color="#7557ff"/>
    \\</linearGradient>
    \\<radialGradient id="copper" gradientUnits="userSpaceOnUse" cx="1320" cy="846" r="163">
    \\<stop stop-color="#ffa765"/><stop offset="1" stop-color="#ff966c" stop-opacity="0"/>
    \\</radialGradient>
    \\<linearGradient id="gold" gradientUnits="userSpaceOnUse" x1="1210" y1="0" x2="1343" y2="802">
    \\<stop stop-color="#ff7043"/><stop offset=".19" stop-color="#ff9154"/><stop offset=".39" stop-color="#ffb45f"/>
    \\<stop offset=".55" stop-color="#ffc365"/><stop offset=".78" stop-color="#ffaf68"/><stop offset="1" stop-color="#ffbd70"/>
    \\</linearGradient>
    \\<linearGradient id="peach" x1="0" x2="0" y1="0" y2="1">
    \\<stop stop-color="#ff93c1" stop-opacity=".55"/><stop offset=".48" stop-color="#ff87ac" stop-opacity=".78"/>
    \\<stop offset=".72" stop-color="#ff9b85"/><stop offset="1" stop-color="#ffdf85"/>
    \\</linearGradient>
    \\<radialGradient id="tip" gradientUnits="userSpaceOnUse" cx="1304" cy="514" r="127"><stop stop-color="#ff4f8d"/><stop offset="1" stop-color="#ff448f" stop-opacity="0"/></radialGradient>
    \\<radialGradient id="shine"><stop stop-color="white" stop-opacity=".93"/><stop offset=".17" stop-color="#ffe8ff" stop-opacity=".41"/><stop offset="1" stop-color="#ffe1fa" stop-opacity="0"/></radialGradient>
    \\<filter id="fiber"><feGaussianBlur stdDeviation=".6"/></filter>
    \\<filter id="soft"><feGaussianBlur stdDeviation="4"/></filter>
    \\<filter id="mist"><feGaussianBlur stdDeviation="1.45"/></filter>
    \\<filter id="grain"><feTurbulence type="fractalNoise" baseFrequency=".53" numOctaves="3" stitchTiles="stitch"/></filter>
    \\<pattern id="flecks" width="172" height="172" patternUnits="userSpaceOnUse"><rect width="172" height="172" filter="url(#grain)"/></pattern>
    \\</defs>
    \\<g>
    \\<use href="#fold" fill="url(#back)" filter="url(#mist)"/>
    \\<use href="#fold" fill="url(#back)"/>
    \\<path d="M1401 386 Q1452 535 1450 855 L1500 855 V622 Q1455 484 1401 386" fill="#ff7183" filter="url(#soft)"/>
    \\<use href="#fold" fill="url(#copper)"/>
    \\<path d="M1200 -50 C1377 185 1392 424 1355 840" stroke="#ffb7c5" stroke-width="20" fill="none" opacity=".4" filter="url(#soft)"/>
    \\<use href="#sail" fill="url(#sky)" filter="url(#soft)" opacity=".64"/>
    \\<use href="#sail" fill="url(#sky)"/>
    \\<use href="#sail" fill="url(#fire)"/>
    \\<use href="#sail" fill="url(#rose)" mask="url(#dye)"/>
    \\<use href="#sail" fill="url(#ice)"/>
    \\<use href="#sail" fill="url(#tip)"/>
    \\<g clip-path="url(#weave)">
    \\<g class="gleam" transform="translate(1124 463) rotate(34)">
    \\<ellipse rx="230" ry="19" fill="url(#shine)" opacity=".72"/>
    \\<ellipse rx="168" ry="3" fill="url(#shine)"/>
    \\</g>
;
const rim =
    \\</g>
    \\<use href="#hem" fill="url(#gold)" filter="url(#soft)"/>
    \\<use href="#hem" fill="url(#gold)"/>
    \\<path d="M1174 -60 C1302 131 1376 423 1325 863 H1358 C1431 292 1310 86 1174 -60Z" fill="url(#peach)" filter="url(#mist)"/>
    \\<path d="M1209 -35 C1377 323 1373 525 1348 842" stroke="#fff4da" stroke-width="10" fill="none" opacity=".19" filter="url(#soft)"/>
    \\<path d="M1093 19 C1226 226 1306 450 1324 755" fill="none" stroke="#fff4cc" stroke-width="2" opacity=".2" filter="url(#mist)"/>
    \\<path d="M1275 -31 Q1346 109 1360 290" stroke="#fff1fb" stroke-width="13" fill="none" opacity=".28" filter="url(#soft)"/>
    \\<path d="M1266 353 Q1315 594 1326 850" stroke="#ffeac0" stroke-width="6" fill="none" opacity=".32" filter="url(#soft)"/>
    \\<path fill="url(#flecks)" clip-path="url(#cloth)" opacity=".145" d="M440 -50 H1500 V880 H440Z"/>
    \\</g></svg>
;

// A bundle of cubic threads follows the same sweep as the highlight. Stagger
// their widths and spacing to avoid regular stripes as the silk moves.
fn threads(writer: *Writer) !void {
    try writer.writeAll("<g fill=\"none\" opacity=\".44\" filter=\"url(#fiber)\">");
    const yarn = [_][]const u8{
        "stroke=\"#fff6c9\" stroke-opacity=\".074\" stroke-width=\"1.8\"",
        "stroke=\"#a83149\" stroke-opacity=\".052\" stroke-width=\"2.8\"",
        "stroke=\"#fff\" stroke-opacity=\".11\" stroke-width=\".85\"",
        "stroke=\"#fff\" stroke-opacity=\".046\" stroke-width=\"4.4\"",
    };
    for (yarn, 0..) |style, layer| {
        try writer.print("<path {s} d=\"", .{style});
        for (0..70) |i| {
            const n = 4 * i + layer;
            const t = n * 23 / 10 + (n * n * 13 % 37);
            try writer.print("M{d} -42 C{d} {d} {d} {d} 1380 {d}", .{
                473 + t,      696 + t * 9 / 10, 365 - t * 2 / 5,
                1040 + t / 3, 432 - t / 5,      673 - t * t / 1500,
            });
        }
        try writer.writeAll("\"/>");
    }
    try writer.writeAll("</g>");
}

// Solve the reference artboard once. Export the horizontal spans as percentages
// so the copy, rules and artwork share a coordinate system as the page narrows.
const frame_width = 1264;
const art_height = 802;
const Region = enum(u16) { nav, statistic, headline, actions, clients };

fn artboard() ![5][4]f32 {
    var layout = grid.GridSolver{};
    layout.setColumns(&.{ .px(17), .fr(1), .fr(10), .fr(1), .px(17) });
    layout.setRows(&.{
        .px(76), .fr(1),  .px(22), .px(40), .px(220),
        .px(38), .px(48), .fr(1),  .px(72),
    });
    for ([_]Region{ .nav, .statistic, .headline, .actions, .clients }, 0..) |region, index| {
        const inset: u16 = switch (region) {
            .nav => 1,
            .clients => 0,
            else => 2,
        };
        try layout.place(.{
            .id = @backingInt(region),
            .row = @intCast(index * 2),
            .col = inset,
            .col_span = 5 - 2 * inset,
        });
    }
    const cells = layout.solve(0, 0, frame_width, art_height - 1, 0, 0, 0);
    var rects: [5][4]f32 = undefined;
    for (cells) |cell| rects[cell.id] = cell.rect;
    return rects;
}

fn styles(writer: *Writer) !void {
    const nav, const stat, const title, const actions, const clients = try artboard();
    try writer.print(
        \\<style>
        \\.stripe{{--frame:{d}px;--inset:{d}px;--nav:{d}px;--gut:{d:.4}%;--space:{d}px;--stat:{d}px;--before:{d}px;--after:{d}px;--cta:{d}px;--rail:{d}px}}
    , .{
        clients[2],                   nav[0],                           nav[3],     title[0] * 100 / clients[2], stat[1] - nav[3], stat[3],
        title[1] - stat[1] - stat[3], actions[1] - title[1] - title[3], actions[3], clients[3],
    });
    try writer.writeAll(css);
}

const css =
    \\body{margin:0}
    \\.stripe{--ink:#061c35;--muted:#536b89;--rule:#e2edfc;--violet:#533aff;--edge:max(16px,calc((100% - var(--frame))/2));color:var(--ink);background:white;font:400 16px/1.5 Arial,"Helvetica Neue",sans-serif;letter-spacing:-.025em;isolation:isolate;overflow:clip;-webkit-font-smoothing:antialiased}
    \\.stripe *,.stripe *::before,.stripe *::after{box-sizing:border-box}
    \\.stripe :is(h1,h2,h3,p,ul,ol,dl,dd){margin:0}
    \\.stripe a{color:inherit;text-decoration:none}
    \\.stripe :focus-visible{outline:3px solid #1b71da;outline-offset:4px}
    \\.stripe :is(summary,a){-webkit-tap-highlight-color:transparent}
    \\.stripe summary{cursor:pointer;list-style:none}
    \\.stripe summary::-webkit-details-marker{display:none}
    \\.stripe :is(section,article,footer,[id]){scroll-margin-block-start:24px}
    \\.stripe .frame{max-width:var(--frame);margin-inline:var(--edge)}
    \\.stripe .mast{position:relative;isolation:isolate}
    \\.stripe .silk{display:block;position:absolute;inset:0;width:100%;height:100%;z-index:-2;pointer-events:none;transform-origin:93% 95%}
    \\.stripe .mast::before,.stripe .below::before{content:"";position:absolute;inset:var(--nav) calc(var(--edge) - 1px) 0;border-inline:1px solid var(--rule);mix-blend-mode:multiply;pointer-events:none;z-index:-1}
    \\.stripe .bar{position:relative;z-index:3}
    \\.stripe .bar::after{content:"";position:absolute;inset:auto 0 0;height:1px;background:#285fb020}
    \\.stripe .bar-inner,.stripe .navlinks,.stripe .actions,.stripe .pill,.stripe .trigger,.stripe .user-links{display:flex;align-items:center}
    \\.stripe .bar-inner{height:var(--nav);padding-inline:var(--inset);font-size:14px;font-weight:500;letter-spacing:-.02em;-webkit-text-stroke:.22px;gap:28px}
    \\.stripe .wordmark{display:block;width:60px;height:32px;flex:none}
    \\.stripe .wordmark svg{width:100%;height:100%;fill:currentColor}
    \\.stripe .navlinks{gap:clamp(18px,1.94vw,28px)}
    \\.stripe .navlinks details{position:relative}
    \\.stripe .trigger{gap:10px;min-height:44px}
    \\.stripe .trigger::after,.stripe .next::after,.stripe .faq summary::after{content:"";width:6.5px;height:6.5px;border:solid currentColor;border-width:0 1.75px 1.75px 0;transform:rotate(45deg) translateY(-1px);flex:none}
    \\.stripe details[open]>.trigger::after,.stripe .faq details[open] summary::after{transform:rotate(225deg)}
    \\.stripe .trigger:hover,.stripe .navlinks>a:hover,.stripe .navlinks details[open]>.trigger,.stripe .menu a:hover,.stripe .foot a:hover{color:var(--violet)}
    \\.stripe .menu{background:#fff;position:absolute;top:100%;left:-20px;padding:10px;border:1px solid var(--rule);border-radius:12px;box-shadow:0 16px 44px #10275520,0 4px 8px #1027550a;width:282px}
    \\.stripe .menu a{display:block;padding:12px;border-radius:6px;font-size:15px;line-height:1.35}
    \\.stripe .menu a:hover{background:#f5f8ff}
    \\.stripe .menu small{display:block;color:var(--muted);font-size:13px;-webkit-text-stroke:0;margin-top:3px}
    \\.stripe .user-links{margin-left:auto;gap:8px}
    \\.stripe .actions{gap:8px;flex-wrap:wrap;margin-top:var(--after);font-weight:500;-webkit-text-stroke:.28px}
    \\.stripe .pill{justify-content:center;gap:9px;min-height:var(--cta);background:var(--violet);padding:0 23px;border:1px solid transparent;color:white;border-radius:4px;transition:background-color .18s,color .18s}
    \\.stripe .next::after{transform:rotate(-45deg);margin-right:2px}
    \\.stripe .outline{background:white;color:var(--violet);border-color:#bdbaff}
    \\.stripe .bar .pill{min-height:40px;padding-inline:18px}
    \\.stripe .bar .next{min-width:137px}
    \\.stripe .bar .plain{background:#fff;color:#df4e0d;min-width:84px}
    \\.stripe .pill:hover{background:#0d2440;color:#fff}
    \\.stripe .outline:hover,.stripe .plain:hover{background:#f1efff;color:#3421c3}
    \\.stripe .compact,.stripe .prose{display:none}
    \\.stripe .pitch{padding-block:var(--space);margin-inline:var(--gut)}
    \\.stripe .stat{font-size:14px;line-height:var(--stat);font-weight:500;-webkit-text-stroke:.28px}
    \\.stripe .stat span{color:#617797;-webkit-text-stroke:0;letter-spacing:-.015em;font-variant-numeric:tabular-nums}
    \\.stripe h1{margin-top:var(--before);font-weight:400}
    \\.stripe .display{display:block;width:100%;height:auto;overflow:visible;letter-spacing:-1.7px;font-size:48px;stroke-width:.75px}
    \\.stripe .pitch .next{min-width:141px}
    \\.stripe .pitch .outline{min-width:212px}
    \\.stripe .rail{height:var(--rail);border-top:1px solid var(--rule);overflow:hidden;mask-image:linear-gradient(90deg,#000 96%,transparent 99%)}
    \\.stripe .track{display:flex;width:max-content;height:100%;position:relative;left:-82px}
    \\.stripe .logos{display:flex;align-items:center;list-style:none;padding:0}
    \\.stripe .logos li{display:flex;align-items:center;justify-content:center;flex:none;width:172px;white-space:nowrap;color:#101821;font-size:20px;line-height:1;letter-spacing:-.055em;font-weight:700}
    \\.stripe .logos svg{flex:none;margin-right:4px}
    \\.stripe .logos .amazon{position:relative;letter-spacing:-.07em}
    \\.stripe .amazon::after{content:"";position:absolute;left:calc(50% - 22px);top:62%;width:38px;height:13px;border:solid #ff8701;border-width:0 0 3px;border-radius:50%;transform:rotate(-7deg)}
    \\.stripe .logos .nvidia{font-size:16px;font-weight:900;letter-spacing:-.045em;color:#000}
    \\.stripe .ford span{background:#003677;color:white;font:italic bold 16px Georgia,serif;letter-spacing:-.06em;border-radius:50%;box-shadow:0 0 0 1px #003677;border:1px solid white;padding:0 11px;transform:skewX(-14deg)}
    \\.stripe .logos .coinbase{color:#1555ff;font-weight:600;font-size:19px}
    \\.stripe .logos .google{font-weight:500;font-size:22px;letter-spacing:-.07em;-webkit-text-stroke:.7px;color:#4285f4}
    \\.stripe .google span:nth-child(2),.stripe .google span:last-child{color:#ea4335}
    \\.stripe .google span:nth-child(3){color:#fbbc04}.stripe .google span:nth-child(5){color:#28a65b}
    \\.stripe .logos .shopify{font-style:italic;color:#050505;font-size:19px}
    \\.stripe .logos .mindbody{font-weight:500;-webkit-text-stroke:.65px;color:#2a2a2a}
    \\.stripe .logos .metlife{font-size:18px;color:black;letter-spacing:-.035em}
    \\.stripe .below{position:relative;border-top:1px solid var(--rule);isolation:isolate}
    \\.stripe .below::before{top:0}
    \\.stripe .chapter{padding:96px var(--inset);border-bottom:1px solid var(--rule)}
    \\.stripe h2{font-size:clamp(28px,2.25vw,32px);max-width:760px;line-height:1.13;font-weight:400;letter-spacing:-.043em;-webkit-text-stroke:.45px;text-wrap:pretty}
    \\.stripe h2 span{color:#647694}
    \\.stripe .offers{margin-top:56px;display:grid;grid-template-columns:repeat(3,1fr);gap:32px}
    \\.stripe h3{font-size:23px;letter-spacing:-.04em;font-weight:500;line-height:1.18;-webkit-text-stroke:.3px}
    \\.stripe .offers p,.stripe .notes p,.stripe .faq p{margin-top:14px;color:var(--muted);line-height:1.6;max-width:42ch}
    \\.stripe .offers a,.stripe .notes a{display:inline-flex;align-items:center;color:var(--violet);gap:6px;margin-top:20px;font-weight:500;-webkit-text-stroke:.22px}
    \\.stripe .offers a:hover,.stripe .notes a:hover{text-decoration:underline}
    \\.stripe .symbol{width:38px;height:38px;display:block;margin-bottom:24px}
    \\.stripe .split{display:grid;grid-template-columns:1fr 1fr;gap:56px;align-items:center}
    \\.stripe .example{background:linear-gradient(125deg,#e0f2ff 3%,#c2c0ff 42%,#ffa6c5 74%,#ffc783);padding:56px 24px;border-radius:8px}
    \\.stripe .receipt{max-width:340px;margin:auto;padding:28px;border-radius:12px;background:#fff;box-shadow:0 18px 44px #35194c24}
    \\.stripe .receipt>div,.stripe .foot,.stripe .faq summary{display:flex;align-items:center;justify-content:space-between;gap:12px}
    \\.stripe .receipt>div{padding:10px 0;border-bottom:1px solid var(--rule);font-size:15px;color:var(--muted)}
    \\.stripe .receipt>div:first-child{color:var(--ink);font-size:19px;padding:0 0 18px}
    \\.stripe .receipt>div:last-child{border:none;padding:18px 0 0;color:var(--ink);font-weight:bold}
    \\.stripe .receipt dd{display:flex;align-items:center;gap:6px;white-space:nowrap}
    \\.stripe .faq details{border-bottom:1px solid var(--rule);padding-block:20px}
    \\.stripe .faq summary{font-size:19px;letter-spacing:-.035em}
    \\.stripe .faq p{max-width:56ch}
    \\.stripe .foot{padding:36px var(--inset);font-size:14px;color:var(--muted);flex-wrap:wrap}
    \\.stripe .foot a{color:var(--ink)}
    \\@media(prefers-reduced-motion:no-preference){
    \\  .stripe .silk{animation:fold-light 14s ease-in-out infinite alternate}
    \\  .stripe .gleam{animation:glint 7s ease-in-out infinite alternate}
    \\  .stripe .track{animation:clients 84s 1.6s linear infinite}
    \\  .stripe .rail:is(:hover,:focus-within) .track{animation-play-state:paused}
    \\  @keyframes fold-light{to{transform:scaleX(1.045) skewX(-1.25deg)}}
    \\  @keyframes glint{to{opacity:.38}}
    \\  @keyframes clients{to{transform:translateX(-50%)}}
    \\}
    \\@media(max-width:1120px){
    \\  .stripe .pitch{--space:116px;--gut:6.2%}
    \\  .stripe .bar-inner{gap:22px}
    \\  .stripe .navlinks{gap:18px}
    \\  .stripe .bar .pill{min-width:auto;padding-inline:14px}
    \\}
    \\@media(max-width:970px){
    \\  .stripe .navlinks,.stripe .user-links .plain,.stripe .display{display:none}
    \\  .stripe .compact{display:block}
    \\  .stripe .compact>summary{display:grid;place-content:center;gap:5px;width:42px;height:42px;border:1px solid var(--rule);border-radius:4px;background:#fff}
    \\  .stripe .compact>summary::after,.stripe .compact>summary::before{content:"";width:18px;height:2px;background:var(--ink)}
    \\  .stripe .compact[open]>summary::before{transform:translateY(3.5px) rotate(45deg)}
    \\  .stripe .compact[open]>summary::after{transform:translateY(-3.5px) rotate(-45deg)}
    \\  .stripe .mobile-nav{position:absolute;inset:calc(100% - 1px) var(--edge) auto;background:white;border:1px solid var(--rule);border-radius:0 0 10px 10px;box-shadow:0 16px 28px #13285320;max-height:calc(100dvh - var(--nav));overflow:auto;padding:10px 20px 22px}
    \\  .stripe .mobile-nav .trigger,.stripe .mobile-nav>a{display:flex;align-items:center;justify-content:space-between;min-height:52px;border-top:1px solid var(--rule);font-size:17px}
    \\  .stripe .mobile-nav .menu{position:static;box-shadow:none;width:auto;padding:0 0 10px;border:none}
    \\  .stripe .prose{display:block;font-size:clamp(36px,5vw,46px);line-height:1.12;letter-spacing:-.045em;color:#00072b;-webkit-text-stroke:.48px}
    \\  .stripe .prose span{color:#375d81}
    \\  .stripe .pitch{--space:96px;--before:32px;--after:32px}
    \\  .stripe .silk{width:110%;left:2%;height:86%;mask-image:linear-gradient(165deg,#000 24%,#0008 51%,transparent 76%)}
    \\  .stripe .chapter{padding-block:72px}
    \\  .stripe .offers,.stripe .split{gap:24px}
    \\}
    \\@media(max-width:740px){
    \\  .stripe{--edge:12px;--nav:68px;--rail:64px;--inset:16px}
    \\  .stripe .bar-inner{gap:9px}
    \\  .stripe .pitch{--gut:var(--inset);--space:76px;--before:26px;--after:30px;--cta:46px}
    \\  .stripe .stat{font-size:13px}
    \\  .stripe .prose{font-size:clamp(30px,7.65vw,38px);line-height:1.14;letter-spacing:-.044em}
    \\  .stripe .silk{width:140%;height:65%;left:-12%;mask-image:linear-gradient(160deg,#000 24%,#0005 53%,transparent 76%)}
    \\  .stripe .offers,.stripe .split{grid-template-columns:1fr;gap:44px}
    \\  .stripe .offers{margin-top:42px}
    \\  .stripe .symbol{margin-bottom:16px}
    \\  .stripe .chapter{padding-block:60px}
    \\  .stripe .example{padding:32px 14px}
    \\  .stripe .receipt{padding:20px}
    \\  .stripe .logos li{width:144px}
    \\  .stripe .track{left:0}
    \\  .stripe .actions{font-size:14px}
    \\  .stripe .pitch .pill{min-width:0;padding-inline:14px;gap:6px}
    \\}
    \\@media(max-width:385px){
    \\  .stripe .bar .next{font-size:13px;padding-inline:9px}
    \\  .stripe .actions .pill{width:100%}
    \\}
    \\@media(prefers-reduced-motion:reduce){
    \\  .stripe .rail{overflow:auto}
    \\  .stripe .track{left:0}
    \\  .stripe .logos[aria-hidden]{display:none}
    \\}
    \\</style>
;

const Link = struct { []const u8, []const u8, []const u8 };
const Menu = struct { label: []const u8, links: []const Link };
const menus = [_]Menu{
    .{ .label = "Products", .links = &.{
        .{ "payments", "Payments", "Accept cards and digital wallets" },
        .{ "billing", "Billing", "Manage recurring revenue" },
        .{ "connect", "Connect", "Send payouts to sellers" },
    } },
    .{ .label = "Solutions", .links = &.{
        .{ "demo", "Online retail", "Explore a sample Google Pay order" },
        .{ "billing", "Subscriptions", "Bill customers for a service" },
        .{ "connect", "Marketplaces", "Split earnings between sellers" },
    } },
    .{ .label = "Developers", .links = &.{
        .{ "integration", "Payment flow", "Follow an order through checkout" },
        .{ "events", "Events", "See when to fulfill an order" },
    } },
    .{ .label = "Resources", .links = &.{
        .{ "guide", "Sales guide", "Prepare for a pricing conversation" },
        .{ "banking", "Banking partners", "Learn how accounts are provided" },
    } },
};

fn navigation(writer: *Writer, comptime mobile: bool) !void {
    const kind = if (mobile) "mobile-nav" else "navlinks";
    try writer.print("<nav class=\"{s}\" aria-label=\"Main\">", .{kind});
    for (menus) |menu| {
        try writer.print(
            \\<details name="{s}"><summary class="trigger">{s}</summary><div class="menu">
        , .{ kind, menu.label });
        for (menu.links) |link| {
            try writer.print(
                \\<a href="#{s}">{s}<small>{s}</small></a>
            , link);
        }
        try writer.writeAll("</div></details>");
    }
    try writer.writeAll("<a href=\"#pricing\">Pricing</a>");
    if (mobile) try writer.writeAll("<a href=\"#demo\">View demo</a>");
    try writer.writeAll("</nav>");
}

const google_g =
    \\<svg aria-hidden="true" width="14" height="14" viewBox="0 0 16 16" fill="none" stroke-width="2.7">
    \\<path stroke="#ea4335" d="M12.3 3.6A6.1 6.1 0 0 0 2.5 5.3"/>
    \\<path stroke="#fbbc04" d="M2.5 5.2Q1.2 8 2.5 10.8"/>
    \\<path stroke="#34a853" d="M2.5 10.7A6.1 6.1 0 0 0 12.1 12.5"/>
    \\<path stroke="#4285f4" d="M12 12.6Q14.1 10.9 14 8H8"/>
    \\</svg>
;

fn header(writer: *Writer) !void {
    try writer.writeAll(
        \\<header class="bar"><div class="frame bar-inner">
        \\<a class="wordmark" aria-label="Stripe study home" href="#top">
        \\<svg viewBox="0 0 60 32" aria-hidden="true"><text x="0" y="24" textLength="59" lengthAdjust="spacingAndGlyphs" font-size="26" font-weight="900" letter-spacing="-1.5" stroke="currentColor" stroke-width="1.1">stripe</text></svg>
        \\</a>
    );
    try navigation(writer, false);
    try writer.writeAll(
        \\<div class="user-links"><a class="pill plain" href="#demo">Demo</a><a class="pill next" href="#guide">Sales guide</a></div>
        \\<details class="compact"><summary aria-label="Menu"></summary>
    );
    try navigation(writer, true);
    try writer.writeAll("</details></div></header>");
}

// On the wide canvas each line meets the cloth at a different point.
// Size the lines independently of the installed sans-serif's advance widths.
const copy = [_][]const u8{
    "Financial infrastructure for growing businesses.",
    "Take payments, manage business banking,¹ and",
    "build flexible revenue models—from your very",
    "first payment to your billionth.",
};

fn pitch(writer: *Writer) !void {
    try writer.writeAll(
        \\<div class="frame"><div class="pitch">
        \\<p class="stat">Share of global GDP on Stripe: <span>1.76496113%</span></p>
        \\<h1><svg class="display" viewBox="0 0 1025 220" role="img" aria-labelledby="lead">
        \\<title id="lead">
    );
    try writer.writeAll(copy[0] ++ " " ++ copy[1] ++ " " ++ copy[2] ++ " " ++ copy[3]);
    try writer.writeAll(
        \\</title><defs>
        \\<linearGradient id="ink0"><stop offset=".60" stop-color="#01062f"/><stop offset=".63" stop-color="#3e35cb"/><stop offset=".77" stop-color="#452ac6"/><stop offset=".87" stop-color="#84167f"/><stop offset="1" stop-color="#59243b"/></linearGradient>
        \\<linearGradient id="ink1"><stop offset=".632" stop-color="#3f6a8b"/><stop offset=".656" stop-color="#6560ff"/><stop offset=".78" stop-color="#9152ff"/><stop offset="1" stop-color="#7544ad"/></linearGradient>
        \\<linearGradient id="ink2"><stop offset=".742" stop-color="#3f6a8b"/><stop offset=".76" stop-color="#775bff"/><stop offset=".92" stop-color="#9250fc"/><stop offset="1" stop-color="#a139b8"/></linearGradient>
        \\</defs>
    );
    const paints = [_][]const u8{ "url(#ink0)", "url(#ink1)", "url(#ink2)", "#3f6a8b" };
    for (copy, paints, [_]u16{ 916, 996, 966, 653 }, 0..) |line, paint, width, i| {
        try writer.print(
            \\<text x="0" y="{d}" fill="{s}" stroke="{s}" textLength="{d}" lengthAdjust="spacingAndGlyphs">{s}</text>
        , .{ 45 + 55 * i, paint, paint, width, line });
    }
    try writer.writeAll(
        \\</svg><span class="prose">
    ++ copy[0] ++ " <span>" ++ copy[1] ++ " " ++ copy[2] ++ " " ++ copy[3] ++
        \\</span></span></h1>
        \\<div class="actions"><a class="pill next" href="#solutions">Get started</a>
        \\<a class="pill outline" href="#demo">
    ++ google_g ++ "Google Pay demo</a></div></div>");
}

const brands =
    \\<li class="amazon">amazon</li>
    \\<li class="nvidia"><svg aria-hidden="true" viewBox="0 0 26 18" width="25" height="18"><path fill="#77b900" d="M8 1H26V17H8V15Q3 13 0 8Q4 5 8 4Z"/><path fill="none" stroke="white" stroke-width="1.6" d="M9 4Q16 2 23 9Q14 18 6 9Q11 4 16 9Q12 13 10 9"/></svg>NVIDIA</li>
    \\<li class="ford"><span>Ford</span></li>
    \\<li class="coinbase">coinbase</li>
    \\<li class="google"><span>G</span><span>o</span><span>o</span><span>g</span><span>l</span><span>e</span></li>
    \\<li class="shopify"><svg aria-hidden="true" viewBox="0 0 22 24" width="20" height="24"><path stroke="#92ba40" stroke-width="1.6" fill="none" d="M4 8Q7 -4 13 6M7 7Q11 -3 16 5"/><path fill="#94bf46" d="M2 7L15 3L20 6L22 23L15 24L0 21Z"/><path fill="#649436" d="M15 3L20 6L22 23L15 24Z"/><text fill="white" x="4" y="19" font-size="14">S</text></svg>shopify</li>
    \\<li class="mindbody">mindbody</li>
    \\<li class="metlife"><svg aria-hidden="true" viewBox="0 0 20 20" width="20" height="20"><path fill="#a1cd42" d="M20 0Q7 3 7 19H20Z"/><path fill="#0597e4" d="M0 0Q13 3 13 19H0Z"/><path fill="#0066aa" d="M10 7Q7 12 7 19H13Q13 12 10 7"/></svg>MetLife</li>
;

fn ticker(writer: *Writer) !void {
    try writer.writeAll(
        \\<div class="rail" role="region" aria-label="Customers" tabindex="0"><div class="track">
        \\<ul class="logos">
    ++ brands ++ "</ul><ul class=\"logos\" aria-hidden=\"true\">" ++ brands ++ "</ul></div></div></div></div>");
}

const sections =
    \\<div class="below"><div class="frame">
    \\<section class="chapter" id="solutions">
    \\<h2>Flexible solutions for any business model. <span>Grow your business with a connected set of payments and financial tools.</span></h2>
    \\<div class="offers">
    \\<article id="payments">
    \\<svg class="symbol" viewBox="0 0 38 38" aria-hidden="true"><rect x="2" y="3" width="28" height="23" rx="4" fill="#00d4ff"/><path d="M7 14L36 7V29L7 36Z" fill="#613bff"/><path d="M7 14L30 8V22Q30 26 26 26H7Z" fill="#1727b4"/></svg>
    \\<h3>Payments</h3><p>Let shoppers use their preferred card or digital wallet, whether they buy online or at the counter.</p>
    \\<a class="next" href="#demo">See a sample order</a></article>
    \\<article id="billing">
    \\<svg class="symbol" viewBox="0 0 38 38" aria-hidden="true"><circle cx="15" cy="15" r="14" fill="#ff69b4"/><circle cx="23" cy="23" r="14" fill="#643bff"/><path d="M9 23A14 14 0 0 1 29 10A14 14 0 0 1 10 29Z" fill="#b026cd"/></svg>
    \\<h3>Billing</h3><p>Combine a monthly subscription with usage charges. A design studio could bill per seat and add a fee for extra storage.</p>
    \\<a class="next" href="#pricing">Explore pricing</a></article>
    \\<article id="connect">
    \\<svg class="symbol" viewBox="0 0 38 38" aria-hidden="true"><path d="M0 11L19 1L38 11L19 23Z" fill="#00c5a2"/><path d="M0 26L19 15L38 26L19 37Z" fill="#6273ff"/><path d="M12 19L19 15L26 19L19 23Z" fill="#123aaa"/></svg>
    \\<h3>Connect</h3><p>Route funds to sellers on your marketplace. For a $50 booking, you might keep $5 and send the host $45.</p>
    \\<a class="next" href="#guide">Plan your platform</a></article>
    \\</div></section>
    \\<section class="chapter split" id="demo">
    \\<div class="notes"><h2>Google Pay demo. <span>Follow a sample order.</span></h2>
    \\<p>A shopper chooses a linen tote and selects Google Pay. Their wallet confirms the total before the shop receives an order confirmation.</p>
    \\<p>This example is for illustration only. No information is collected or money moved.</p>
    \\<a class="next" href="#integration">See the payment flow</a></div>
    \\<div class="example"><dl class="receipt"><div><dt>Sample order</dt><dd>#1042</dd></div>
    \\<div><dt>Linen tote</dt><dd>$42.00</dd></div><div><dt>Delivery</dt><dd>$8.00</dd></div>
    \\<div><dt>Wallet</dt><dd>
++ google_g ++
    \\Google Pay</dd></div><div><dt>Total</dt><dd>$50.00</dd></div></dl></div></section>
    \\<section class="chapter split" id="integration">
    \\<div class="notes"><h2>Payment flow. <span>From checkout to delivery.</span></h2>
    \\<p>For the tote order, the store calculates the total in cents and associates a payment of 5,000 cents with order #1042.</p></div>
    \\<div class="faq">
    \\<details open><summary>What does the wallet do?</summary><p>It shows the shopper the amount and asks them to approve the purchase. The payment processor then requests authorization.</p></details>
    \\<details id="events"><summary>Which event triggers shipping?</summary><p>The store waits for a confirmed payment success event for order #1042. It marks that order as paid once, even if the same event arrives twice.</p></details>
    \\<details><summary>What happens if payment fails?</summary><p>The order stays unpaid. The shopper can return to checkout and choose a different payment method.</p></details>
    \\</div></section>
    \\<section class="chapter split" id="pricing">
    \\<div class="notes"><h2>Pricing. <span>Estimate the cost of a sale.</span></h2>
    \\<p>Suppose a shop pays 3% plus 30¢ per transaction. On a $50 order, the fee would be $1.80, leaving $48.20. These figures are fictional.</p></div>
    \\<div class="notes" id="guide"><h3>Sales guide</h3>
    \\<p>Bring your monthly sales volume, typical order size and the countries you serve to a pricing discussion. Ask how refunds, currency conversion and seller payouts affect your costs.</p></div>
    \\</section>
    \\<footer class="foot"><p id="banking">¹ Banking services are provided by partner banks. Stripe is a technology company.</p>
    \\<p>Independent design demo. Not affiliated with Stripe.</p><a href="#top">Back to top ↑</a></footer>
    \\</div></div></div>
;

/// Writes a complete, offline body fragment into the host's main landmark.
pub fn render(writer: *std.Io.Writer) !void {
    try styles(writer);
    try writer.writeAll("<div id=\"top\" class=\"stripe\"><div class=\"mast\">");
    try writer.writeAll(silk);
    try threads(writer);
    try writer.writeAll(rim);
    try header(writer);
    try pitch(writer);
    try ticker(writer);
    try writer.writeAll(sections);
}

test "reference grid aligns headline and rail on the design canvas" {
    const nav, _, const title, const action, const clients = try artboard();
    try std.testing.expectEqual(76, nav[3]);
    try std.testing.expectEqual(1025, title[2]);
    try std.testing.expectEqual(119.5, title[0]);
    try std.testing.expectEqual(38, action[1] - title[1] - title[3]);
    try std.testing.expectEqual(art_height - 1, clients[1] + clients[3]);
}

test "bounded self-contained fragment with unique local destinations" {
    var storage: [64 * 1024]u8 = undefined;
    var writer = Writer.fixed(&storage);
    try render(&writer);
    const html = writer.buffered();
    for ([_][]const u8{ "<html", "<body", "<main", "<script", "<form", "http:", "https:" }) |forbidden| {
        try std.testing.expect(std.mem.find(u8, html, forbidden) == null);
    }
    var refs = std.mem.splitSequence(u8, html, "href=\"");
    _ = refs.next();
    while (refs.next()) |rest| {
        try std.testing.expect(rest[0] == '#');
        const end = std.mem.findScalar(u8, rest, '"') orelse return error.InvalidHref;
        var id_storage: [64]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_storage, " id=\"{s}\"", .{rest[1..end]});
        try std.testing.expectEqual(1, std.mem.count(u8, html, id));
    }
    try std.testing.expectEqual(std.mem.count(u8, html, "<div"), std.mem.count(u8, html, "</div>"));
    try std.testing.expect(std.mem.find(u8, html, "prefers-reduced-motion") != null);
}

test "render propagates failure to the host writer" {
    var storage: [128]u8 = undefined;
    var writer = Writer.fixed(&storage);
    try std.testing.expectError(error.WriteFailed, render(&writer));
}
