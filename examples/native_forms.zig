const std = @import("std");
const html = @import("burin").html;

const form: html.Form = .{
    .action = "/",
    .fields = &.{
        .{ .hidden = .{ .name = "source", .value = "demo" } },
        .{ .text = .{ .name = "subject", .label = "Subject (required)", .required = true } },
        .{ .email = .{ .name = "recipient", .label = "Recipient (required)", .required = true } },
        .{ .password = .{ .name = "code", .label = "Demo code (use fake data only)" } },
        .{ .checkbox = .{ .name = "copy", .label = "Copy me", .value = "yes", .checked = true } },
        .{ .select = .{ .name = "priority", .label = "Priority", .value = "normal", .options = &.{
            .{ .value = "low", .label = "Low" },
            .{ .value = "normal", .label = "Normal" },
        } } },
        .{ .textarea = .{ .name = "message", .label = "Message" } },
    },
    .submits = &.{
        .{ .name = "intent", .value = "draft", .label = "Draft", .formnovalidate = true },
        .{ .name = "intent", .value = "send", .label = "Send" },
    },
};

pub fn main(init: std.process.Init) !void {
    var buffer: [8192]u8 = undefined;
    var page = std.Io.Writer.fixed(&buffer);
    try page.writeAll(
        \\<!doctype html><html lang="en"><meta charset="utf-8"><title>Native forms</title>
        \\<meta name="viewport" content="width=device-width,initial-scale=1">
        \\<style>
        \\*{box-sizing:border-box}body{margin:3vh auto;max-width:36rem;padding:0 1rem;font:1rem/1.5 system-ui;color:#182b36;background:#f7f8f5}
        \\h1{letter-spacing:-.04em;margin:0}label{display:block;margin:1rem 0;font-weight:600}
        \\input,select,textarea,button{font:inherit;border:1px solid #6c7980;border-radius:.4rem;padding:.55rem}
        \\input:not([type=checkbox]),select,textarea{display:block;width:100%;font-weight:400;background:white}
        \\input[type=checkbox]{accent-color:#075949;margin-left:.6rem}textarea{min-height:7rem}
        \\button{background:white;cursor:pointer;min-width:6rem}button+button{margin-left:.75rem;background:#075949;color:white}
        \\:focus-visible{outline:3px solid #175eac;outline-offset:2px}</style>
        \\<h1>Compose a message</h1><p>Use fake data only. Nothing is saved or sent.</p>
    );
    try form.write(&page);
    try page.writeAll("</html>");

    const io = init.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(8080) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    std.debug.print("Open http://127.0.0.1:8080/\n", .{});
    while (true) {
        const stream = try listener.accept(io);
        defer stream.close(io);
        serve(io, stream, page.buffered()) catch continue;
    }
}

fn serve(io: std.Io, stream: std.Io.net.Stream, page: []const u8) !void {
    var input: [8192]u8 = undefined;
    var output: [4096]u8 = undefined;
    var reader = stream.reader(io, &input);
    var writer = stream.writer(io, &output);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    if (!std.mem.eql(u8, request.head.target, "/"))
        return reply(&request, .not_found, "Not found");

    switch (request.head.method) {
        .GET => return reply(&request, .ok, page),
        .POST => {},
        else => return reply(&request, .method_not_allowed, "Use GET or POST"),
    }

    const content_type = request.head.content_type orelse "";
    if (!std.ascii.eqlIgnoreCase(content_type, "application/x-www-form-urlencoded"))
        return reply(&request, .unsupported_media_type, "Expected a form");

    if (request.head.content_length == null and request.head.transfer_encoding == .none)
        return reply(&request, .length_required, "Missing body length");
    var buffer: [8193]u8 = undefined;
    const body = try request.readerExpectContinue(&.{});
    const len = try body.readSliceShort(&buffer);
    if (len == buffer.len) return reply(&request, .payload_too_large, "Form too large");

    // Both button pairs are plain ASCII. Compare whole pairs before URL decoding.
    var pairs = std.mem.splitScalar(u8, buffer[0..len], '&');
    while (pairs.next()) |pair| {
        if (std.mem.eql(u8, pair, "intent=draft"))
            return reply(&request, .ok, "Draft requested. Nothing saved. <a href='/'>Back</a>");
        if (std.mem.eql(u8, pair, "intent=send"))
            return reply(&request, .ok, "Send requested. Nothing sent. <a href='/'>Back</a>");
    }
    return reply(&request, .bad_request, "Choose a button");
}

fn reply(request: *std.http.Server.Request, status: std.http.Status, body: []const u8) !void {
    try request.respond(body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/html; charset=utf-8" },
            .{ .name = "content-security-policy", .value = "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; base-uri 'none'" },
        },
    });
}
