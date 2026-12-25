#ifndef BURIN_COMPONENTS_H
#define BURIN_COMPONENTS_H
#include <stdint.h>
#include <stddef.h>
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
// LINK values include any query. An embedded page projects as a LINK to it,
// and activating that reports result 2. Browser-only actions are omitted.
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
// Interactive disclosure in the current projection: 0 collapsed, 1 expanded.
// Returns -1 for hidden, missing, anonymous or other controls.
int burin_ui_disclosure_state(uint32_t id);
// Choices still project as SUBMIT with legacy display text and empty value.
// Query current projected IDs after burin_ui_elements. Reproject after a
// visibility change or navigation. Labels borrow UTF-8 bytes from the app
// (no terminating NUL guaranteed). Copy choice and option labels before
// a local update or reset replaces the app view. All indices are zero based.
enum BurinChoiceKind { BURIN_CHECKBOX = 1, BURIN_SELECT = 2 };
typedef struct BurinChoice {
    uint32_t kind, checked, selected, count; // UINT32_MAX selected when none
    const char *label;
    size_t label_len;
} BurinChoice;
// Returns 1 on success. Invalid calls return 0/NULL and clear supplied
// outputs. Both out and length are required by their respective queries.
int burin_ui_choice(uint32_t id, BurinChoice *out);
const char *burin_ui_option_label(uint32_t id, uint32_t index, size_t *length);
// Returns 1 for an accepted selection, 0 without mutation on failure.
// Toggle checkboxes with burin_ui_activate. Query again for current state.
int burin_ui_select(uint32_t id, uint32_t index);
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
// The current record generation for an ID, including a hidden editor.
// Zero for static apps and apps with unique IDs. Keep the value from mount
// alongside the ID when retaining controls, focus, or unsaved drafts.
uint64_t burin_ui_owner(uint32_t id);
// Nonzero for secure text fields. Query before creating an editor.
int burin_ui_password(uint32_t id);
// Nonzero on success. Pass byte count, no NUL required.
int burin_ui_edit(uint32_t id, const char *utf8, uint32_t length);
// Nonzero if this active submit includes the editor, even when the viewport
// hides the editor. Does not activate the control or change path or body.
int burin_ui_submits_editor(uint32_t submit_id, uint32_t editor_id);
// 0 none, 1 rerender after navigation, choice change or local update, 2 open external path, 3 submit,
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
// 0 enabled, 1 mode (0 closed, 1 palette, 2 popover), 2 count, 3 selected (count if none while open),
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
