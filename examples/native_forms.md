# Native HTML forms

Use `@import("burin").html` in a Zig handler. Write the form to the same
writer as the rest of the HTML response. This example works with a Sluice
handler that supplies a `*std.Io.Writer` and handles POST at `/messages`.

```zig
const html = @import("burin").html;
const std = @import("std");

pub fn compose(out: *std.Io.Writer, body: []const u8) !void {
    const form: html.Form = .{
        .action = "/messages",
        .fields = &.{
            .{ .email = .{ .name = "to", .label = "To (required)", .required = true } },
            .{ .textarea = .{ .name = "body", .label = "Message", .value = body } },
        },
        .submits = &.{
            .{ .name = "intent", .value = "draft", .label = "Save draft", .formnovalidate = true },
            .{ .name = "intent", .value = "send", .label = "Send" },
        },
    };
    try form.write(out);
}
```

Put the least consequential action first because pressing Enter in a text
field can activate it. The browser posts URL-encoded fields and the chosen
button pair. An unchecked checkbox is omitted. Handle missing or ambiguous
intent explicitly. A password field always renders empty. Use a root-relative
action and serve the page with `base-uri 'none'; form-action 'self'` in its
content security policy. The static site studies disable form submission.

## Try the loopback example

Run `zig build native-forms -j2` and open <http://127.0.0.1:8080/>.
Use made-up values only. The demo uses plain HTTP. Stop it with Ctrl+C.

1. Leave Subject and Recipient blank and click **Send**. Native HTML validation should block submission.
2. Click **Draft**. Its `formnovalidate` attribute lets the form POST even with missing required fields. Expect “Draft requested.”
3. Follow **Back**, enter a subject and `reader@example.com`, then click **Send**. Expect “Send requested.”

Burin renders the form once. The browser submits the clicked button’s
`intent` alongside the controls, including the hidden source and the selected
priority. No JavaScript or embedded browser is needed.

The loopback server handles one request at a time and accepts up to 8 KiB
of URL-encoded form data. It looks for the first recognized button pair,
ignores all other fields, and returns fixed HTML. It never logs or echoes
submitted values, saves drafts, or delivers mail. Browser validation is for
this demonstration only. A real application must validate submissions on
the server.
