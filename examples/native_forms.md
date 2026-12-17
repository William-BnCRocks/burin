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

## Offer choices in a discussion

The [trip planner](response_blocks.zig) renders a complete page from Zig.
To try it, run the following commands from the repository root with
Playwright and Chromium available. Set CHROME to the browser executable
when using an installed copy of Chrome.

```sh
mkdir -p zig-out
zig run --dep html -Mroot=examples/response_blocks.zig -Mhtml=src/html.zig > zig-out/choices.html
python tests/fragments.py zig-out/choices.html
```

A consumer importing Burin can use `const html = @import("burin").html;`.
Map each choice to an `html.OptionCard` with a stable key, label, optional
summary and recommendation flag. Write an `html.ResponseBlock` to the
page's existing writer. The default mode uses native submit buttons. A
click on **By bike** submits `option=bike` with the note and hidden
`id=42`. The `.radio` mode requires a choice and a separate confirmation.
Arrow keys move selection without posting. A recommendation is only a badge.

The application owns the meaning of a choice. Validate the thread, current
options and user on POST. Include the application's normal CSRF field in
`.hidden` when needed. Neither the note nor the label determines the action.
Style the generated controls with `[data-burin-option]`,
`[data-burin-summary]` and `[data-burin-recommended]` in your own stylesheet.

### Update a region without reloading the page

1. Give an `html.Fragment` a stable, unique ID. Wrap the replaceable
   content in its `begin` and `end` calls. Use `fragment.link` for links
   or set `.fragment = fragment.id` on a form or option block.
2. Set `html.Document.fragments` to true and serve the GET asset returned
   by `html.navigationAsset`, including its content type. No application
   JavaScript is required. A page using Burin's local Wasm view router
   keeps that router in charge.
3. Return a full, trusted, same-origin HTML document with the same marked
   region. Keep scripts outside the region. A direct successful POST
   updates the region at the current URL. Use a 303 redirect after POST
   when the result has its own GET URL. A failed POST shows an alert
   instead of resubmitting. Unmarked links and forms keep native behavior.

With scripting disabled, the browser navigates normally and displays the
complete response. Keep editable drafts outside the replaced region if they
should survive enhanced navigation. Full-page fallback still needs ordinary
application persistence for unsaved drafts.
