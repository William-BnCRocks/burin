const std = @import("std");
const Writer = std.Io.Writer;

pub const Id = enum { map, satellite, radar, wind, sweep, overlay };
pub const Scene = struct {
    tick: u16 = 0,
    intensity: u8 = 0,
    pan: i16 = 0,
    osaka: bool = false,
};

pub const open =
    \\<svg class="burin-weather" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 576" width="100%" role="img" aria-label="Simulated satellite clouds, radar reflectivity and wind around a cyclone south of Japan" style="display:block;isolation:isolate;overflow:hidden" font-family="system-ui,sans-serif" fill="#e4f4ff">
;

pub fn paint(scene: Scene, id: Id, buf: []u8) error{LayerOverflow}!usize {
    var w = Writer.fixed(buf);
    draw(&w, scene, id) catch return error.LayerOverflow;
    return w.end;
}

fn draw(w: *Writer, s: Scene, id: Id) Writer.Error!void {
    try w.print("<g data-layer=\"{s}\" transform=\"translate({d} 0)\">", .{ @tagName(id), s.pan });
    switch (id) {
        .map => try map(w),
        .satellite => try w.print(
            \\<g transform="translate(665 333) rotate(-{d})"><use class="bwx-clouds" href="#bwx-clouds"/></g>
        , .{s.tick}),
        .radar => try radar(w, s.intensity),
        .wind => try w.print(
            \\<use class="bwx-flow" href="#bwx-wind" stroke-dashoffset="-{d}" stroke-width="{d:.1}"/>
        , .{ s.tick % 36, 1.2 + @as(f32, @floatFromInt(s.intensity)) * 0.25 }),
        .sweep => try w.print(
            \\<g transform="translate(665 333) rotate({d})"><use class="bwx-scan" href="#bwx-sector"/></g>
        , .{@as(u32, s.tick) * 3}),
        .overlay => try overlay(w, s),
    }
    try w.writeAll("</g>\n");
}

// Geography and reusable paths stay fixed as the three animation phases advance.
fn map(w: *Writer) Writer.Error!void {
    try w.writeAll(
        \\<style>
        \\@keyframes bwx-scan{to{transform:rotate(360deg)}}
        \\@keyframes bwx-clouds{to{transform:rotate(-360deg)}}
        \\@keyframes bwx-flow{to{stroke-dashoffset:-36}}
        \\@media(prefers-reduced-motion:no-preference){
        \\.burin-weather use.bwx-scan{animation:bwx-scan 8s linear infinite}
        \\.burin-weather use.bwx-clouds{animation:bwx-clouds 96s linear infinite}
        \\.burin-weather use.bwx-flow{animation:bwx-flow 1.8s linear infinite}}
        \\</style><defs>
        \\<radialGradient id="bwx-sea" cx=".62" cy=".56" r=".7"><stop stop-color="#134964"/><stop offset="1" stop-color="#061525"/></radialGradient>
        \\<radialGradient id="bwx-mist"><stop stop-color="#f1f8ff" stop-opacity=".85"/><stop offset=".55" stop-color="#cce2f7" stop-opacity=".48"/><stop offset="1" stop-color="#9bc1ec" stop-opacity="0"/></radialGradient>
        \\<linearGradient id="bwx-sweep" x2="0" y2="1"><stop stop-color="#67ffdc" stop-opacity="0"/><stop offset="1" stop-color="#67ffdc" stop-opacity=".25"/></linearGradient>
        \\<linearGradient id="bwx-shade" x2="0" y2="1"><stop stop-color="#041223" stop-opacity=".89"/><stop offset=".22" stop-color="#041223" stop-opacity="0"/><stop offset=".76" stop-color="#041223" stop-opacity="0"/><stop offset="1" stop-color="#041223" stop-opacity=".89"/></linearGradient>
        \\<path id="bwx-land" d="M-32 -5H335L304 27 287 36 283 57 297 74 311 98 312 112 338 149 342 183 335 189 343 198 339 218 328 232 307 237 297 233 288 244 281 239 262 255 251 246 244 257 235 245 241 237 233 223 252 217 242 206 253 193 245 179 250 170 230 153 249 151 240 138 249 122 235 126 229 111 205 115 194 108 167 111 184 96 160 80 176 71 164 58 170 48 141 36 147 27 126 16 110 24 100 44 74 64 93 37 77 28 59 49 31 68 13 90 30 116 10 145 22 160 63 158 79 136 100 143 132 135 136 147 114 152 108 170 80 183 50 201 36 224 40 240 60 264 73 299 83 319 110 342 85 342 109 351 112 368 98 375 67 381 106 391 116 410 102 422 106 440 92 448 81 478 62 496 47 529 35 526 15 558 0 551 -20 587H-32Z
        \\M710 -8L713 8 722 22 726 42 719 63 730 77 720 91 724 108 705 124 692 124 698 148 682 170 687 199 696 217 683 225 677 244 661 255 669 232 654 222 650 235 631 239 625 257 619 242 602 248 597 263 582 257 552 262 554 248 542 254 544 270 559 277 535 288 527 301 507 284 509 272 520 255 507 248 484 249 470 246 454 259 446 254 424 265 417 278 403 272 387 278 382 264 403 248 411 232 437 218 459 216 467 206 493 214 512 205 509 219 528 222 538 207 565 190 572 164 591 153 583 171 597 182 608 168 622 162 646 143 654 124 669 117 661 95 675 83 665 71 677 49 675 18 668 13 682 5 690 12 700 7 691 -4Z
        \\M415 286L432 271 447 277 464 263 487 268 498 280 484 301 466 293 450 304 442 319 426 326 413 310 421 298Z
        \\M381 282L394 294 410 292 404 309 414 320 400 332 396 361 379 383 366 366 359 380 350 363 361 351 361 339 373 319 353 323 338 310 332 294 347 304 357 286Z
        \\M228 292l24 -7 7 5 -11 8 -21 1Z M336 251l6 -10 1 19 -8 8Z M631 139l7 -16 6 8 -8 11Z M486 255l6 -9 4 13 -8 7Z M362 397l10 -5 2 9 -10 3Z M354 427l8 -14 -2 17Z M337 460l9 -10 -4 13Z M307 492l15 -9 -9 12Z M286 532l11 -19 6 6Z M267 555l10 -11 -2 11Z"/>
        \\<g id="bwx-sector"><path d="M0 0L164 -128A208 208 0 0 1 208 0Z" fill="url(#bwx-sweep)"/><path d="M0 0H208" stroke="#80ffdc" stroke-width="2"/></g>
    );
    try cloudBank(w);
    try windField(w);
    try w.writeAll(
        \\</defs><rect x="-32" width="1144" height="576" fill="url(#bwx-sea)"/>
        \\<g fill="none" stroke="#3e8fa6" opacity=".14" stroke-linejoin="round">
        \\<use href="#bwx-land" stroke-width="50"/><use href="#bwx-land" stroke-width="22"/><use href="#bwx-land" stroke-width="9"/></g>
        \\<use href="#bwx-land" fill="#1e4350" stroke="#7eb3bb" stroke-linejoin="round"/>
        \\<g fill="none" stroke="#71939e" stroke-width=".9" opacity=".62">
        \\<path d="M2 145L-6 187 36 224M-8 257L60 264M-15 374L67 381M-16 486L81 478M230 153L281 168 311 158 338 149M235 126L271 117 297 74M252 217L281 210 311 218 339 218M403 248L424 265M467 206L470 246M528 222L520 255M565 190L597 222 582 257M622 162L619 201 650 235M682 170L653 165 646 143M661 95L698 148M677 49L719 63"/>
        \\</g><path d="M60 0V576M210 0V576M360 0V576M510 0V576M660 0V576M810 0V576M960 0V576M-32 68H1112M-32 238H1112M-32 408H1112" fill="none" stroke="#90c8dc" opacity=".18"/>
        \\<g font-size="14" fill="#86aebf" letter-spacing="4" text-anchor="middle">
        \\<text x="466" y="96">SEA OF JAPAN</text><text x="193" y="434">EAST CHINA SEA</text><text x="928" y="151">NORTH PACIFIC</text></g>
    );
}

fn cloudBank(w: *Writer) Writer.Error!void {
    try w.writeAll(
        \\<g id="bwx-arm" fill="url(#bwx-mist)">
    );
    for (0..58) |i| {
        const t: f32 = @floatFromInt(i);
        const angle = t * 0.068;
        const radius = 29 + 0.82 * t + 0.061 * t * t + @mod(t * 23, 19);
        const x: i32 = @intFromFloat(radius * @cos(angle));
        const y: i32 = @intFromFloat(radius * @sin(angle));
        try w.print(
            \\<ellipse cx="{d}" cy="{d}" rx="{d}" ry="{d}"/>
        , .{ x, y, 32 + (i * 13) % 43, 19 + (i * 7) % 20 });
    }
    try w.writeAll(
        \\</g><g id="bwx-clouds" opacity=".84">
        \\<use href="#bwx-arm"/>
        \\<use href="#bwx-arm" transform="rotate(126) scale(.88)" opacity=".84"/>
        \\<use href="#bwx-arm" transform="rotate(226) scale(.68)" opacity=".75"/>
        \\<use href="#bwx-arm" transform="rotate(33) scale(1.18)" opacity=".35"/>
        \\<use href="#bwx-arm" transform="rotate(160) scale(1.35)" opacity=".23"/></g>
    );
}

// Short streamlines tangent to a vortex, bending into westerlies at the edge.
fn windField(w: *Writer) Writer.Error!void {
    try w.writeAll(
        \\<g id="bwx-wind" fill="none" stroke="#d7faff" stroke-linecap="round" stroke-dasharray="12 24">
    );
    for (0..3) |band| {
        try w.print("<path opacity=\".{d}\" d=\"", .{3 + band * 2});
        for (0..132) |i| {
            const cell: u32 = @intCast(i * 3 + band);
            const jitter = std.hash.int(cell);
            const x = @as(i32, @intCast(cell % 27 * 42 + jitter % 33)) - 28;
            const y: i32 = @intCast(cell / 27 * 40 + (jitter >> 8) % 32);
            const dx: f32 = @floatFromInt(x - 665);
            const dy: f32 = @floatFromInt(y - 333);
            const r = @sqrt(dx * dx + dy * dy);
            if (r < 36) continue;
            const vx = dy + @max(0, r - 260) * 2.5;
            const vy = -dx + @sin(dx * 0.02) * 46;
            const scale = 45 / @max(1, @sqrt(vx * vx + vy * vy));
            const u = vx * scale;
            const v = vy * scale;
            const bend = @min(0.28, 11 / r);
            try w.print("M{d} {d}q{d} {d} {d} {d}", .{
                x, y, round(u / 2 - bend * v), round(v / 2 + bend * u), round(u), round(v),
            });
        }
        try w.writeAll("\"/>");
    }
    try w.writeAll("</g>");
}

fn round(n: f32) i32 {
    return @intFromFloat(@round(n));
}

const colors = [_][]const u8{ "#307fdf", "#14c7e4", "#27e3a3", "#c9ee56", "#ffcb46", "#ff7845", "#fa3e60" };

fn radar(w: *Writer, intensity: u8) Writer.Error!void {
    try w.print("<g transform=\"translate(665 333) rotate(-{d})\" opacity=\".91\">", .{@as(u16, intensity) * 15});
    // A broken eyewall, rainbands and outlying cells in local storm coordinates.
    try w.writeAll(
        \\<g id="bwx-band">
        \\<path fill="#307fdf" d="M-4 -24Q-30 -22 -31 3T-11 38Q20 61 51 35T76 -24L68 -38Q66 -85 8 -105L-22 -109Q-90 -108 -139 -65L-137 -77 -111 -98 -101 -112 -70 -121 -63 -128 -29 -131Q20 -148 66 -113L88 -101 101 -82Q141 -35 109 13L98 18Q64 87 -7 61L-29 47Q-56 10 -36 -15T-4 -24Z"/>
        \\<path fill="#14c7e4" d="M-32 19Q-4 64 47 43T78 -43L65 -57Q53 -90 13 -103L-22 -115 -63 -110 -75 -119Q-16 -147 46 -113L67 -105 71 -96Q105 -86 111 -37L116 -31Q98 49 47 56L23 64 -9 55 -26 39Z"/>
        \\<path fill="#27e3a3" d="M14 54L47 46Q88 19 84 -19L79 -32 77 -49Q51 -104 -15 -111L-33 -118Q25 -132 66 -94L84 -88 98 -64 95 -53Q122 -18 89 19L76 37 54 44 35 56Z"/>
        \\<path fill="#c9ee56" d="M49 -100L71 -91 81 -77 92 -73 92 -61 99 -55 100 -34 95 -21 91 -36 85 -44 79 -63 68 -70Z"/>
        \\<path fill="#ffcb46" d="M79 -77L89 -72 88 -63 96 -57 95 -42 87 -49 84 -61 75 -67Z"/>
        \\<path fill="#ff7845" d="M85 -68L90 -59 93 -58 92 -51 84 -58Z"/>
        \\</g><use href="#bwx-band" transform="rotate(175) scale(1.28 1.12)" opacity=".86"/>
        \\<use href="#bwx-band" transform="rotate(48) scale(.55)"/>
        \\<use href="#bwx-band" transform="rotate(215) scale(.43)"/>
        \\<g fill="none" stroke-linecap="round" transform="rotate(-33)">
        \\<circle r="34" stroke="#c9ee56" stroke-width="19" stroke-dasharray="96 12 68 38"/>
        \\<circle r="33" stroke="#ffcb46" stroke-width="15" stroke-dasharray="74 36 58 40"/>
        \\<circle r="33" stroke="#ff7845" stroke-width="10" stroke-dasharray="33 7 21 59 36 52"/>
        \\<circle r="32" stroke="#fa3e60" stroke-width="6" stroke-dasharray="12 8 8 99 15 60"/></g>
        \\<circle r="21" fill="#0c344a"/>
    );
    for (0..40) |i| {
        try w.print(
            \\<ellipse transform="rotate({d})" cx="{d}" cy="0" rx="{d}" ry="{d}" fill="{s}" opacity=".73"/>
        , .{ i * 29, 110 + i * 47 % 82, 2 + i % 4, 4 + i * 7 % 13, colors[i % 3] });
    }
    try w.writeAll("</g>");
}

fn overlay(w: *Writer, scene: Scene) Writer.Error!void {
    try w.writeAll(
        \\<g transform="translate(665 333)" fill="none" stroke="#bcf8ef">
        \\<g opacity=".66"><circle r="208"/><circle r="202" stroke-width="6" stroke-dasharray="1.3 9.28"/>
        \\<circle r="156" stroke-dasharray="3 6"/><circle r="104" stroke-dasharray="3 6"/><circle r="52" stroke-dasharray="3 6"/>
        \\<path d="M-217 0h25M217 0h-25M0 217v-25M0 -217v25"/></g>
        \\<circle r="10"/><path d="M0 -15v30M-15 0h30"/></g>
        \\<rect x="-32" width="1144" height="576" fill="url(#bwx-shade)"/>
        \\<g font-size="16" font-weight="550" stroke="#0a2132" stroke-width="4" paint-order="stroke" stroke-linejoin="round">
    );
    const City = struct { x: u16, y: u16, name: []const u8 };
    const cities = [_]City{
        .{ .x = 270, .y = 151, .name = "Seoul" },
        .{ .x = 332, .y = 232, .name = "Busan" },
        .{ .x = 103, .y = 366, .name = "Shanghai" },
        .{ .x = 371, .y = 286, .name = "Fukuoka" },
        .{ .x = 684, .y = 127, .name = "Sendai" },
        .{ .x = 522, .y = 248, .name = "Osaka" },
        .{ .x = 651, .y = 214, .name = "Tokyo" },
    };
    for (cities) |city| {
        try w.print(
            \\<circle cx="{d}" cy="{d}" r="3.5"/><text x="{d}" y="{d}">{s}</text>
        , .{ city.x, city.y, city.x + 10, city.y + 5, city.name });
    }
    try w.writeAll("</g>");
    const selected = if (scene.osaka) cities[5] else cities[6];
    try w.print(
        \\<circle cx="{d}" cy="{d}" r="8" fill="none" stroke="#7affe6" stroke-width="2"/><g transform="translate({d} 0)">
    , .{ selected.x, selected.y, -@as(i32, scene.pan) });
    try w.writeAll(
        \\<text x="32" y="40" font-size="14" font-weight="600" fill="#86e8db" letter-spacing="2.5">SIMULATED WEATHER</text>
        \\<text x="30" y="83" font-size="36" font-weight="600" letter-spacing="-1">Northwest Pacific</text>
        \\<g font-size="15" font-weight="500">
        \\<path d="M790 42h22" stroke="#65f6bc" stroke-width="5"/><text x="821" y="47">Radar</text>
        \\<circle cx="888" cy="42" r="7" fill="#d3e1f3"/><text x="902" y="47">Satellite</text>
        \\<path d="M981 42h18l-6 -5m6 5 -6 5" fill="none" stroke="#d7faff" stroke-width="2"/><text x="1008" y="47">Wind</text>
        \\<text x="32" y="503">Reflectivity · dBZ</text>
    );
    for (colors, 0..) |color, i| {
        try w.print(
            \\<rect x="{d}" y="516" width="41" height="8" rx="2" fill="{s}"/><text x="{d}" y="545">{d}</text>
        , .{ 32 + i * 44, color, 32 + i * 44, i * 10 + 5 });
    }
    try w.writeAll(
        \\<g fill="#aacdda" font-size="13" text-anchor="end"><text x="1064" y="230">35°N</text><text x="1064" y="400">30°N</text></g>
        \\<path fill="none" stroke="#e4f4ff" stroke-width="2" d="M924 532v9h120v-9M984 541v-6"/>
        \\<text x="984" y="523" text-anchor="middle">375 km</text></g></g>
    );
}
