# Native HTML forms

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
