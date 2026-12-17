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
4. The app can change `command_label` and `palette_key`. Set the key to `null` for launcher-only access. Omit `commands` to leave the feature off.

## Contract

Command IDs are nonzero and unique within the command list. An `.activate` action instead refers to the ID of an existing link, submit control, checkbox or select. Targets on other pages are disabled. A popover lists command IDs and optionally names an anchor control. A toast supplies a title, optional detail, severity and duration in milliseconds. Use `.alert` for urgent announcements.

Bindings take lowercase ASCII letters or digits with modifier bits Shift (1), Control (2), Alt (4) and Super (8). Include Control, Alt or Super. The optional shortcut label is display text. Choose bindings that the destination OS and browser make available.

The palette accepts 128 commands. An empty query lists them all in declaration order. Fuzzy searches return the best 32 matches. Command titles and shortcut labels fit 48 and 16 UTF-8 bytes. Notification titles and details fit 36 and 48 bytes. The popover body fits 4096 bytes. Validation rejects oversize descriptors.

## Custom canvas and GPU surfaces

Keep a `ui.command_draw.Controller.init(surface_id)` beside each mounted `ui.input.Input`. Give its action surface a distinct ID. Draw it after the content with a logical launcher rectangle. Send desktop events through `desktop`, touch releases through `tap`, and committed text through `edit`. Only forward an event to content if the controller returns null. Use `tick` with elapsed milliseconds while `remainingMs` is nonzero. Redraw after handled input. While the palette or popover is open, expose its action surface to accessibility instead of the obscured content.

The canvas [controller test](../src/component_command_draw.zig) demonstrates drawing and activation. Widget hosts and the browser provide their own platform controls around the same Zig interaction state.
