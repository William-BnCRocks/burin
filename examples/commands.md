# Commands from one Zig application

[The working example](commands.zig) defines a palette, a details popover, and a timed notification. The Archive shortcut invokes the same link as a click. Navigation and ordinary form controls keep working in static HTML if WebAssembly or scripts are unavailable. The palette appears after the client runtime starts.

```sh
zig build navigation -Dcomponent-app=examples/commands.zig -Dout-dir=commands -Dbase-path=./ -Dsluice=false
zig build components -Dcomponent-app=examples/commands.zig -Dsluice=false
```

Serve `zig-out/commands` over HTTP to exercise local Wasm navigation. Build the second target with the native host for your platform. The application supplies no JavaScript or platform-specific view tree.

## Try it

1. Type in the note editor. Shortcuts leave the editor and its input method in control.
2. Focus a navigation link and press Ctrl+K or Command+K, or press **Commands**. Type `oar` to find **Open archive**. Use arrows and Enter, or select a result by touch.
3. Choose **Show details**, then **Send notice**. The notice expires after three seconds. Escape or an outside press dismisses the open surface.
4. Visit Archive. The app places its button after the heading there and before the heading on Inbox.

## Choose where commands appear

Declaring commands enables keyboard access. It adds no visible button.
Place a `.palette_button` in any row, column or other container. Use a
unique ID per instance and choose the label yourself.

```zig
const tools = ui.styled(.{ .radius = 6 }, .{
    .palette_button = .{ .id = 4, .label = "Find an action" },
});
```

Use `tools` as a child. This control uses the submit style and opens the
palette even inside a form. It never submits the form. You can put several
buttons on one page or omit them all. `App.command_label` sets the dialog
title. Set `palette_key = null` to leave opening to buttons and other explicit
triggers. In static HTML these controls stay hidden until the matching Wasm
module is ready. Links and forms still work.

### When an edit is too long

The built-in native hosts leave the draft in the editor. The user can
open the palette to look up an action. A link, form submission or command
that would use the previous value stays blocked until the draft is corrected.
The host keeps its normal input-method composition rules.

A custom widget host can call `burin_ui_is_palette_button(id)` before
activating a control. This read-only check uses the current page and width.
Two controls can share a label and a submit style and still have different
actions. On activation, result `4` means the palette opened. Refresh the
command UI and leave the editor in place. See the [C API](../include/burin_components.h).

## Serving command pages yourself

`zig build navigation` pairs each generated command page with the exact Wasm file it serves.
If your server calls `ui.web.document()` directly, switch to `documentWithOptions` for apps with commands.
Compute the digest once per release from the bytes served at `_burin/views.wasm` and reuse it for every page.

```zig
var digest: [32]u8 = undefined;
std.crypto.hash.sha2.Sha256.hash(wasm_bytes, &digest, .{});
try ui.web.documentWithOptions(app, &state, writer, .{
    .navigation = true,
    .wasm_sha256 = digest,
});
```

If the digest is missing or the module differs, ordinary HTML links and forms keep working.
The browser leaves command shortcuts and client navigation off until the page and module match.

## Contract

Command IDs are nonzero and unique within the command list. An `.activate` action instead refers to the ID of an existing link, submit control, checkbox or select. Targets on other pages are disabled. A popover lists command IDs and optionally names an anchor control. A toast supplies a title, optional detail, severity and duration in milliseconds. Use `.alert` for urgent announcements.

Bindings take lowercase ASCII letters or digits with modifier bits Shift (1), Control (2), Alt (4) and Super (8). Include Control, Alt or Super. The optional shortcut label is display text. Choose bindings that the destination OS and browser make available.

The palette accepts 128 commands. An empty query lists them all in declaration order. Fuzzy searches return the best 32 matches. Command titles and shortcut labels fit 48 and 16 UTF-8 bytes. Notification titles and details fit 36 and 48 bytes. The popover body fits 4096 bytes. Validation rejects oversize descriptors.

## Custom canvas and GPU surfaces

Keep a `ui.command_draw.Controller.init(surface_id)` beside each mounted view.
Give its action surface a distinct ID. Bind command state with
`var input = controller.input(app, &state, &surface);`. Keep the controller,
state and content surface at stable addresses. Draw content first, then call
`try controller.drawOverlay(&input, viewport, builder);`. The tree owns
the button geometry. Only use `controller.draw` with a separate rectangle
when the host explicitly reserves another trigger.

Before each input or accessibility action, call `controller.advanceTo(&input, now_ms)` with monotonic milliseconds, even when no notice is visible. This sends elapsed time through event 6 before a command can push or dismiss a notice. Use the same call on timer wakeups while `remainingMs` is nonzero. Avoid double counting by skipping separate `tick` calls. Pass the published action ID to `invoke` after validating the surface generation.

Route events represented by `DesktopEvent` through `controller.desktop`. Its shortcut enum lacks Ctrl+K, Enter and Escape. For those raw keydowns call `controller.key(&input, code, mods, editable)` exactly once per press, ignoring repeats and composition. Use `'k'` with `platform.MOD_CTRL`, `13` for Enter and `27` for Escape. Pass the actual modifiers and whether a base text control owns focus. Do not dispatch the same press through both paths.

Overflowing canvas palettes and popover action lists expose **Previous results** and **Next results** buttons. These also appear in accessibility. Page Up and Page Down browse palette results. In popovers those keys and Left/Right continue paging the description independently.

Send completed touch taps through `tap` and mobile text commits through `edit`. Forward input to content only if the input handler returns null. Redraw if either time advancement or input returns a non-null effect. While the palette or popover is open, expose its action surface to accessibility instead of the obscured content.

The canvas [controller test](../src/component_command_draw.zig) demonstrates drawing and activation. Widget hosts and the browser provide their own platform controls around the same Zig interaction state.
