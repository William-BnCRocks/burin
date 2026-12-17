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
// Count includes all END records. NULL indicates invalid or oversized tree.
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
// Pass contiguous direct children and their measured sizes in logical units.
// Available excludes gaps and padding. A negative value means unconstrained.
// Returns nonzero on success. No implicit shrinking below declared minima.
int burin_ui_distribute(const BurinLayout *children, float *sizes, uint32_t count, float available);
// Nonzero for secure text fields. Query before creating an editor.
int burin_ui_password(uint32_t id);
// Nonzero on success. Pass byte count, no NUL required.
int burin_ui_edit(uint32_t id, const char *utf8, uint32_t length);
// 0 none, 1 rerender after navigation or choice change, 2 open external path, 3 submit,
// -1 invalid action, -2 required field missing, -3 capacity exceeded.
int burin_ui_activate(uint32_t id);
// On 2 or 3 path is valid until next activation. Body is URL encoded for 3.
const char *burin_ui_path(void);
const char *burin_ui_body(void);
void burin_ui_reset(void);
#ifdef __cplusplus
}
#endif
#endif
