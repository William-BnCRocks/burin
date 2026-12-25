#ifndef BURIN_COMPONENTS_H
#define BURIN_COMPONENTS_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
enum BurinRole { BURIN_END, BURIN_APP, BURIN_NAV, BURIN_PAGE, BURIN_PANEL, BURIN_COLUMN, BURIN_ROW, BURIN_CARD, BURIN_HEADING, BURIN_TITLE, BURIN_TEXT, BURIN_CAPTION, BURIN_LINK, BURIN_FORM, BURIN_TEXTAREA, BURIN_SUBMIT };
typedef struct BurinElement {
    uint32_t role, id;
    const char *text, *value;
    // Resolved from Zig styles. Packed 0xRRGGBBAA. Units are logical points.
    uint32_t foreground, background, border;
    uint16_t font_size, weight, padding, gap, radius, border_width, min_height;
    uint16_t align; // 0 start, 1 center, 2 end
} BurinElement;
// UI thread only. Valid until next call to burin_ui_elements. Strings are UTF-8.
// Containers (APP, NAV, PAGE, PANEL, COLUMN, ROW, CARD, FORM) terminated by END.
// APP text=name, value is empty. Colors are resolved by Zig. PAGE text=title value=path. LINK text=label value=path.
// TEXTAREA text=label value=current text. SUBMIT text=label value=intent.
// Palette buttons project as SUBMIT with an empty value. Identify them by ID
// with burin_ui_is_palette_button, never by label or value. Activating one
// still opens the palette (result 4) without submitting.
// Count includes all END records. NULL indicates invalid or oversized tree.
// Before mounting or resizing, pass the usable width in logical units.
// Nonzero means the visible tree changed and needs a fresh projection.
// A projection exceeding capacity returns zero and preserves the previous
// width, focus, commands and elements.
int burin_ui_set_viewport_width(float width);
// The width the model currently projects with, or zero before any accepted
// width. Zero from burin_ui_set_viewport_width means unchanged or rejected;
// compare this with the requested width to tell them apart. Navigation keeps
// the comparison valid: a page that cannot project at this width is refused.
float burin_ui_viewport_width(void);
// The app's optional content width limit in logical units, or zero when the
// app omits it or sets zero. Hosts center APP children in the width left after
// APP padding, limited to this value. The root background still fills the view.
uint16_t burin_ui_max_width(void);
const BurinElement *burin_ui_elements(uint32_t *count);
// Parallel to the most recent successful element projection. Copy layout
// records together with the elements before the next call to burin_ui_elements.
// Parent and child properties are independent: a group can occupy a track
// in its parent and arrange its own children. Dimensions are logical units.
typedef struct BurinLayout {
    uint32_t scroll_id; // Zero uses the host's structural identity.
    uint16_t arranged, scroll, collapse_below, viewport, height;
    uint16_t tracked, fixed, weight, min_size, max_size;
} BurinLayout;
const BurinLayout *burin_ui_layouts(void);
// Optional resolved font family for an element from the most recent successful
// projection. Returns NULL when unset or when element is not a live element.
// Valid until the next call to burin_ui_elements or burin_ui_reset.
const char *burin_ui_font_family(const BurinElement *element);
// Pass contiguous direct children and their measured sizes in logical units.
// Available excludes gaps and padding. A negative value means unconstrained.
// Returns nonzero on success. No implicit shrinking below declared minima.
int burin_ui_distribute(const BurinLayout *children, float *sizes, uint32_t count, float available);
// Optional incremental updates, for apps whose content changes while mounted.
// Pass the revision this host holds, or zero to mount. The result lists the
// patches that lead from there to the current tree and stores its revision.
// Hosts that redraw from burin_ui_elements need none of this.
//
// Keep a flat copy of the records, with END, and apply the patches in order.
// An index refers to that copy at the time its patch applies. A run is an
// element with everything inside it, up to and including its END.
//   INSERT     add a run of count records at index. Element and layout point
//              to its first record and continue through the run. Index 0 is
//              the whole tree: discard anything mounted before.
//   REMOVE     drop the run of count records at index. Element is NULL.
//   MOVE       take the run of count records out at from, then put it back at
//              index, counted without the run. Keep its widgets.
//   SET_TEXT   text of the record at index changed.
//   SET_STATE  value changed. For a TEXTAREA this includes edits this host
//              sent, so leave an editor alone when it already shows the value.
//   SET_STYLE  style, font family or layout changed. On APP this includes
//              burin_ui_max_width.
// Element is the complete current record. IDs identify controls and nodes the
// app named with ui.keyed. Other siblings match by role in order and report 0.
// A new page path or a change of burin_ui_password replaces the element.
// Refresh the command UI after applying patches if the app has commands.
//
// UI thread only. Valid until the next call to burin_ui_patches,
// burin_ui_elements or burin_ui_reset. A zero count with a non-NULL result
// means nothing changed. NULL means the tree is invalid or oversized: the
// revision stays as passed, so keep the mounted widgets and try again after
// the next wake. An unknown or superseded revision returns the whole tree.
enum BurinPatchKind { BURIN_PATCH_INSERT = 1, BURIN_PATCH_REMOVE, BURIN_PATCH_MOVE, BURIN_PATCH_SET_TEXT, BURIN_PATCH_SET_STATE, BURIN_PATCH_SET_STYLE };
typedef struct BurinPatch {
    uint32_t kind, id, index, count, from;
    const BurinElement *element;
    const BurinLayout *layout;
} BurinPatch;
const BurinPatch *burin_ui_patches(uint64_t since, uint64_t *revision, uint32_t *count);
// Differs from the held revision once the app reports new content. Edits and
// activations need no poll: their results already say when to refresh.
// Callable from any thread.
uint64_t burin_ui_revision(void);
// Called whenever the app reports new content, on the thread that reports it.
// Only schedule a refresh on the UI thread. Do not wait for that thread, draw
// or call burin_ui_set_wake from the callback. Pass NULL to stop. The previous
// callback is not running and is never called again once this returns.
void burin_ui_set_wake(void (*wake)(void *context), void *context);
// Nonzero for secure text fields. Query before creating an editor.
int burin_ui_password(uint32_t id);
// Nonzero on success. Pass byte count, no NUL required.
int burin_ui_edit(uint32_t id, const char *utf8, uint32_t length);
// Nonzero if this active submit includes the editor, even when the viewport
// hides the editor. Does not activate the control or change path or body.
int burin_ui_submits_editor(uint32_t submit_id, uint32_t editor_id);
// 0 none, 1 rerender after navigation or choice change, 2 open external path, 3 submit,
// 4 command palette opened: refresh command UI only, opener is command_get(9, 0),
// -1 invalid action, -2 required field missing, -3 capacity exceeded. A link
// whose page cannot project at the current width returns -3 and stays put.
int burin_ui_activate(uint32_t id);
// Like burin_ui_activate, with the host's current usable logical width. The
// control is resolved in the mounted projection. An internal link measures
// its page at width and opens it with that width, which the getter then
// reports; -3 changes nothing. A zero, negative or nonfinite width, and every
// other action, behave exactly as burin_ui_activate.
int burin_ui_activate_at_width(uint32_t id, float width);
// On 2 or 3 path is valid until next activation. Body is URL encoded for 3.
const char *burin_ui_path(void);
const char *burin_ui_body(void);
void burin_ui_reset(void);
// Commands share the mounted view lifetime. All calls run on the UI thread.
// Apps may show no palette button; open(0) or the palette key then anchors the
// palette to the mounted view or the focused control and returns focus there.
// Events: 1 open(opener), 2 filter(UTF-8), 3 choose(index), 4 dismiss,
// 5 key, 6 advance(ms), 7 dismiss notice, 8 select(index),
// 9 report focus before a shortcut (ID or zero), 10/11 hide/show target(ID).
// Key: ASCII lowercase/digit or 13/27/38/40, plus Shift/Ctrl/Alt/Meta in
// bits 8..11, editable in bit 12. Hosts suppress repeats and IME composition.
// Returns 0 ignored, 1 refresh command UI, 2 activate get(10,0) normally.
int burin_ui_command_event(uint32_t kind, uint32_t arg, const char *text, uint32_t len);
// 0 enabled, 1 mode (0 closed, 1 palette, 2 popover), 2 count, 3 selected,
// 4 enabled[index], 5 notice ID, 6 urgent, 7 anchor, 8 remaining ms,
// 9 focus return ID, 10 activation target, 11 last announcement ID,
// 12 last announcement urgent, 13 command count, 14 activation ID[index],
// 15 stable command ID for visible result[index] (zero when absent),
// 16 nonzero when index is the full ID of a palette button in the current
// projection (zero for other, hidden, stale or other-page IDs). 16 is a pure
// query and is available in apps without commands. Older libraries return 0.
uint32_t burin_ui_command_get(uint32_t kind, uint32_t index);
// This query never opens, activates or edits anything.
static inline int burin_ui_is_palette_button(uint32_t id) { return burin_ui_command_get(16, id) != 0; }
// Borrow until next text call. 0 palette label, 1 heading, 2 row, 3 binding,
// 4 visible notice, 5 popover body, 6 current query, 7 last announcement.
// Announce 7 only when get(11, 0) changes to a nonzero ID.
const char *burin_ui_command_text(uint32_t kind, uint32_t index);
#ifdef __cplusplus
}
#endif
#endif
