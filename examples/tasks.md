# One task list, local edits

[Open the Zig source](tasks.zig). Add a task, edit a different row without
saving, move the new task up, then switch between Open and Done. The unfinished
edit stays with the same task. Removing a row drops its unfinished edit.
Restore brings back its last saved title.

## Run it

Use Zig 0.17.1 at the repository root.

```sh
zig build navigation verify-wasm components -Dcomponent-app=examples/tasks.zig -Dout-dir=tasks -Dsluice=false -j2
python3 -m http.server 8765 --bind 127.0.0.1 --directory zig-out/tasks
```

Open <http://127.0.0.1:8765/>. Once it has loaded, disconnect and try the
sequence above. Visit Help and use Back and Forward. Edits live in this
instance until reload. The example has no database or background sync.

The same command produces a native library for the selected target. The
[host guide](navigation.md) covers linking and selecting the target. The
task example has one set of controls and styles, including its accent and
width limit. Burin supplies the browser adapter and the native widgets.

## Copy the parts you need

A static module can keep exporting only `pub const app: ui.App`. To add
local behavior, export an `Interaction` namespace next to it. The initial
`app` in this example calls the same `view` function as every later edit.

- **Model** owns saved application data. It starts at `.{}` and must be safe
  to copy by value. Copy text you retain from an editor into owned storage.
- **View** owns the arrays and formatted strings used to describe one view.
  The returned tree may borrow these, the model and constants. Avoid pointers
  into another frame or temporary stack storage.
- **update** receives a candidate model, the activated submit ID, current
  control state and the current app. Returning `null` delegates to normal
  form handling. Return `0` to handle a submit locally, or the ID of the draft
  you just saved to consume that edit. A failed update, invalid view or
  rejected projection leaves the published model in place. Keep external
  effects outside this function.
- **view** builds a `ui.App` from the candidate. Give each control a stable
  nonzero ID. In the example, task 3 owns editor 30 and buttons 31 through
  34 however the rows are sorted. The formula belongs to the example.

Set `.delegate = true` on a `.submit` button to always use ordinary host
form handling and skip `update`. The default is `false`. If another form's
edits exceed the browser session's draft capacity, only a visible, valid
submit with this flag can proceed. The session skips `update` and rejects
all other submits until it can import the complete drafts.

`retainsDraft(model, id)` lets a filtered editor keep its edits while its
record exists. Password inputs are the exception. An accepted update that
removes a password input from the app tree discards its draft even when
`retainsDraft` returns true. Restoring the input leaves it empty. A rejected
update preserves the original draft.

The session keeps exact field names and checkbox values
for hidden drafts in 16 KiB per frame. A filter that exceeds that space
returns `error.Capacity` and preserves the current view and edits.
If you reuse an ID across records, supply `identity(model, id) u64` to
distinguish its owners, including while the control is hidden.
Never use an array position as record identity in a reorderable view.

## Choose what to index

Scanning the array directly was faster for this 24-task example. For a
larger list with repeated searches for rare matches, try the optional
checked `ui.Rows` index. This pattern is tested in
[`tests/filtered_rows.zig`](../tests/filtered_rows.zig).

```zig
const Task = struct { flagged: bool };
const Tasks = ui.Rows(Task, 10_000, struct {
    pub fn flagged(task: *const Task) bool {
        return task.flagged;
    }
});

fn firstFlagged(tasks: *const Tasks) ?usize {
    return tasks.next(.flagged, 0);
}
```

Use `append` and `replace` to keep the index current. Index predicates
read only their own row. Scan matches for changing search text. The
session copies the model on each attempted submit, including any index.

## Rendering and verification

The browser starts with ordinary semantic HTML. With the generated Wasm
loaded, the Zig session handles local changes. Without scripting the Help
and Back links work and the forms submit normally. Changing data through
a plain HTML POST requires an endpoint supplied by the application.
The static file server above only serves files.

The native component library owns the session and exposes the usual
[component ABI](../include/burin_components.h). For custom drawing, keep a
`ui.Session(Application)`, `ui.State` and action surface together. Use
`ui.input.Input.initSession` and draw its current `input.app` again after
an accepted action. When drawing can fail, use `initSessionChecked` with a
checker that draws the candidate into separate storage. A failed draw keeps
the previous actions usable. The [drawing test](../tests/components_session_draw.zig)
shows rejection and retry for both a custom region and a fully drawn surface.

```sh
zig build test-components test-etch -Dsluice=false -j2
zig build navigation verify-wasm -Dcomponent-app=tests/session_disclosures.zig -Dout-dir=disclosures -Doptimize=ReleaseSmall -Dsluice=false -j2
python3 tests/component_session_web.py zig-out/tasks zig-out/disclosures
```

The browser test needs Playwright and Chromium. Set `CHROME` to use an
installed browser. The [three-viewer test](../tests/components_session_etch.zig)
uses one producer and independent Etch viewers. It checks late arrival,
retry, stale input and recovery after a viewer falls behind the bounded
history. It runs in process and measures no network or display latency.

To check Tasks on Android, optionally run `sh tests/android_reuse/run.sh --tasks`
from the repository root. Use the [script’s toolchain](../tests/android_reuse/run.sh)
with Zig on `PATH`. Set `ANDROID_HOME` to the SDK, `ANDROID_SERIAL` to the
selected x86_64 API 30+ emulator and `DEBUG_KEYSTORE` to a temporary Android
debug keystore.
