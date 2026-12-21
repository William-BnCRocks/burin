// zig cc -target x86_64-windows-gnu -std=c11 -Iinclude tests/components_windows_layout.c hosts/windows/burin_components.c -lgdi32 -luser32 -o layout.exe
// Standalone projection fixture. The solver spy checks the host's logical
// inputs and returns deterministic track sizes. Run on a Windows desktop.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#undef NDEBUG
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include "burin_components.h"
#include "../hosts/windows/burin_windows_fonts.h"

#ifndef BURIN_TEST_OOM
typedef void (*Effect)(void *, int, const char *, const char *);
HWND burin_components_create(HWND, Effect, void *);
#endif
static int changed, horizontal, vertical, wide_row, builds;
static uint16_t app_max_width, app_padding;
uint64_t burin_ui_owner(uint32_t id) { assert(id); return 0; }
uint16_t burin_ui_max_width(void) { return app_max_width; }
static unsigned commands_enabled, palettes, hidden_palette;
// The field model holds at most 15 UTF-8 bytes and keeps its value on rejection.
static char field[16];
static unsigned rejected_edits;
static BurinElement tree[32];
static BurinLayout specs[32];
static unsigned count;
const char *burin_ui_font_family(const BurinElement *element) {
    for (unsigned i = 0; i < count; ++i)
        if (element == &tree[i] && element->role == BURIN_LINK && element->id == 1)
            return "Courier New";
    return NULL;
}

// Moves the view once from inside the next model call of the chosen kind:
// a projection, or an edit made during an editor's own message.
static HWND resize_view;
static int resize_cx, resize_cy, resize_in_build;
static void resize_hook(int in_build) {
    if (!resize_view || resize_in_build != in_build) return;
    HWND h = resize_view;
    resize_view = NULL;
    MoveWindow(h, 0, 0, resize_cx, resize_cy, TRUE);
}

static BurinLayout *add(unsigned role, unsigned id, const char *text, unsigned height) {
    tree[count] = (BurinElement){.role=role, .id=id, .text=text, .value="",
        .font_size=14, .weight=400, .min_height=height};
    specs[count] = (BurinLayout){0};
    return &specs[count++];
}

// Widths below 600 fit only while the field holds at most narrow_room bytes.
// By default every width fits and the visible tree never changes.
static unsigned narrow_room = sizeof field, width_requests;
static float model_width;
int burin_ui_set_viewport_width(float width) {
    width_requests++;
    if (width == model_width) return 0;
    BOOL narrow = width < 600;
    if (narrow && strlen(field) > narrow_room) return 0;
    BOOL dirty = narrow_room < sizeof field && narrow != (model_width < 600);
    model_width = width;
    return dirty;
}
float burin_ui_viewport_width(void) { return model_width; }

const BurinElement *burin_ui_elements(uint32_t *n) {
    resize_hook(1);
    count = 0;
    builds++;
    add(BURIN_APP, 0, "", 0);
    tree[0].padding = app_padding;
    add(BURIN_PAGE, 0, "", 0);
    // Command triggers are ordinary app controls with app-chosen IDs.
    if (commands_enabled && palettes) add(BURIN_SUBMIT, 7, "Commands", 32);
    if (wide_row) {
        *add(BURIN_ROW, 0, "", 0) = (BurinLayout){.arranged=1, .scroll=1, .scroll_id=13, .height=80};
        *add(BURIN_LINK, 5, "First", 120) = (BurinLayout){.tracked=1, .fixed=300};
        *add(BURIN_LINK, 6, "Second", 120) = (BurinLayout){.tracked=1, .fixed=300};
        add(BURIN_END, 0, "", 0);
        add(BURIN_END, 0, "", 0);
        add(BURIN_END, 0, "", 0);
        *n = count;
        return tree;
    }
    if (changed) {
        add(BURIN_COLUMN, 0, "", 0);
        add(BURIN_END, 0, "", 0);
    }
    *add(BURIN_ROW, 0, "", 0) = (BurinLayout){.arranged=1, .viewport=1, .collapse_below=500};
    tree[count-1].gap = 8;
    *add(BURIN_COLUMN, 0, "", 0) = (BurinLayout){.arranged=1, .scroll=1, .scroll_id=10,
        .tracked=1, .fixed=200};
    *add(BURIN_ROW, 0, "", 0) = (BurinLayout){.arranged=1, .scroll=1, .scroll_id=11, .height=100};
    add(BURIN_LINK, 1, "Inner", 300);
    add(BURIN_END, 0, "", 0);
    add(BURIN_SUBMIT, 2, changed ? "Updated" : "Change", 60);
    add(BURIN_TEXT, 0, "Overflow", 450);
    add(BURIN_LINK, 3, "Last", 48);
    if (commands_enabled && palettes > 1) add(BURIN_SUBMIT, 8, "Commands", 32);
    add(BURIN_END, 0, "", 0);
    *add(BURIN_COLUMN, 0, "", 0) = (BurinLayout){.arranged=1, .tracked=1, .weight=2, .min_size=150};
    add(BURIN_TITLE, 0, "Natural", 40)->tracked = 1;
    *add(BURIN_COLUMN, 0, "", 0) = (BurinLayout){.arranged=1, .scroll=1, .scroll_id=12,
        .tracked=1, .weight=1, .max_size=500};
    add(BURIN_TEXTAREA, 4, "Edit", 120);
    tree[count-1].value = field;
    add(BURIN_TEXT, 0, "Tail", 600);
    add(BURIN_END, 0, "", 0);
    add(BURIN_END, 0, "", 0);
    add(BURIN_END, 0, "", 0);
    add(BURIN_END, 0, "", 0);
    add(BURIN_END, 0, "", 0);
    *n = count;
    return tree;
}
const BurinLayout *burin_ui_layouts(void) { return specs; }
int burin_ui_distribute(const BurinLayout *t, float *s, uint32_t n, float room) {
    assert(n == 2 && t[0].tracked && t[1].tracked);
    if (wide_row) {
        assert(t[0].fixed == 300 && t[1].fixed == 300);
        s[0] = s[1] = 300;
    } else if (t[0].fixed) {
        assert(t[0].fixed == 200 && t[1].weight == 2 && t[1].min_size == 150);
        s[0] = 200;
        if (room >= 0) {
            horizontal++;
            s[1] = max(150, room-200);
        }
    } else {
        assert(t[1].weight == 1 && t[1].max_size == 500);
        assert(s[0] > 39 && s[0] < 41 && s[1] > 710);
        if (room >= 0) {
            vertical++;
            s[1] = min(500, max(0, room-s[0]));
        }
    }
    return 1;
}
// This layout fixture has no choices.
int burin_ui_disclosure_state(uint32_t id) {
    return id == 2 && !commands_enabled ? changed % 2 : -1;
}

int burin_ui_choice(uint32_t id, BurinChoice *out) {
    (void)id;
    if (out) *out = (BurinChoice){0};
    return 0;
}
const char *burin_ui_option_label(uint32_t id, uint32_t index, size_t *length) {
    (void)id;
    (void)index;
    if (length) *length = 0;
    return NULL;
}
int burin_ui_select(uint32_t id, uint32_t index) {
    (void)id;
    (void)index;
    return 0;
}
int burin_ui_password(uint32_t id) { (void)id; return 0; }
int burin_ui_edit(uint32_t id, const char *s, uint32_t n) {
    assert(id == 4);
    resize_hook(0);
    if (n >= sizeof field) {
        rejected_edits++;
        return 0;
    }
    memcpy(field, s, n);
    field[n] = 0;
    return 1;
}
int burin_ui_command_event(uint32_t, uint32_t, const char *, uint32_t);
// Mirrors command_get(16, id): only a palette button in the current visible tree.
static int palette_button(uint32_t id) {
    if (!id || id == hidden_palette) return 0;
    for (unsigned i = 0; i < count; ++i)
        if (tree[i].role == BURIN_SUBMIT && tree[i].id == id) return id == 7 || id == 8;
    return 0;
}
int burin_ui_submits_editor(uint32_t submit_id, uint32_t editor_id) {
    (void)submit_id;
    (void)editor_id;
    return 0;
}
int burin_ui_activate(uint32_t id) {
    if (id == 7 || id == 8) {
        assert(palette_button(id));
        // Zig opens commands itself and tells the host to refresh only.
        assert(commands_enabled && burin_ui_command_event(1, id, "", 0) == 1);
        return 4;
    }
    assert(id == 2);
    changed++;
    return 1;
}
// Link 3 opens a page that fits at any width and link 1 one that never fits.
// The destination is measured at the supplied width, then page and width
// commit together. Anything else keeps the ordinary activation.
static unsigned navigations;
static float navigated_at;
int burin_ui_activate_at_width(uint32_t id, float width) {
    if ((id != 1 && id != 3) || !(width > 0) || !isfinite(width)) return burin_ui_activate(id);
    navigated_at = width;
    if (id == 1) return -3;
    navigations++;
    model_width = width;
    return 1;
}
const char *burin_ui_path(void) { return ""; }
const char *burin_ui_body(void) { return ""; }
static void effect(void *p, int k, const char *s, const char *b) {
    (void)p; (void)k; (void)s; (void)b;
    assert(0);
}
static RECT bounds(HWND view, HWND h) {
    RECT r;
    assert(h && GetWindowRect(h, &r));
    MapWindowPoints(NULL, view, (POINT *)&r, 2);
    return r;
}
static void wheel(HWND view, HWND recipient, int x, int y) {
    POINT pt = {x, y};
    ClientToScreen(view, &pt);
    SendMessageW(recipient, WM_MOUSEWHEEL, MAKEWPARAM(0, -WHEEL_DELTA), MAKELPARAM(pt.x, pt.y));
}
static int dpi;
#define DP(x) MulDiv((x), dpi, 96)
// Optional deterministic allocation-failure run: compile this fixture alone
// with -DBURIN_TEST_OOM. Keep fault injection out of the production host.
#ifdef BURIN_TEST_OOM
#include <stdlib.h>
static unsigned announcements;
#define NotifyWinEvent(event, hwnd, obj, id) ((void)(event), (void)(hwnd), ++announcements)
static HWND fail_label;
static int fail_body_alloc;
#define SetWindowTextW(h,s) ((h) == fail_label ? FALSE : SetWindowTextW(h,s))
static int fail_add;
#define SendMessageW(h,m,w,l) (fail_add && (m) == LB_ADDSTRING ? LB_ERRSPACE : SendMessageW(h,m,w,l))
static int fail_sizes, failed_sizes, reported, fail_timer, fail_restore, fail_read;
static ULONGLONG clock_ms;
#define GetWindowTextW(h,s,n) (fail_read ? 0 : GetWindowTextW(h,s,n))
#define GetTickCount64() clock_ms
#define SetTimer(h,id,ms,proc) (fail_timer ? 0 : SetTimer(h,id,ms,proc))
static void *test_calloc(size_t n, size_t size) {
    // The multiline UTF-16 buffer for "Apply changes?" has 30 code units.
    if (fail_body_alloc && n == 30 && size == sizeof(WCHAR)) return NULL;
    if (fail_restore && size == sizeof(WCHAR)) return NULL;
    if (fail_sizes && n == count && size == sizeof(float)) {
        failed_sizes++;
        return NULL;
    }
    return calloc(n, size);
}
#define calloc test_calloc
#define MessageBoxW(owner, text, title, flags) ((void)(owner), (void)(text), ++reported)
#include "../hosts/windows/burin_components.c"
#undef SetWindowTextW
#undef NotifyWinEvent
#undef SendMessageW
#undef GetWindowTextW
#undef GetTickCount64
#undef SetTimer
#undef MessageBoxW
#undef calloc
#endif


// The same host must leave ordinary apps untouched, then mount commands for
// a second app without application-defined windows or a special message loop.
static unsigned native_focus = 1; // Zig last edited the field before native Tab to Change.
static unsigned mode, selected, notice, opener, action, ticks;
static char query[257];
static const char *description = "Apply changes?";
static unsigned sequence, remaining, previous_notice, previous_ms, duration = 100, dismissals;

static void pop_notice(void) {
    notice = previous_notice;
    remaining = previous_ms;
    previous_notice = previous_ms = 0;
}

uint32_t burin_ui_command_get(uint32_t kind, uint32_t index) {
    switch (kind) {
    case 0: return commands_enabled;
    case 1: return mode;
    case 2: return mode == 1 && strcmp(query, "more") ? 3 : 1;
    case 3: return selected;
    case 4: return index != 1;
    case 5: return notice;
    case 6: return 1;
    case 7: return 2;
    case 8: return remaining;
    case 9: return opener;
    case 10: return action;
    case 11: return sequence;
    case 12: return 1;
    case 16: return palette_button(index);
    default: assert(0); return 0;
    }
}

const char *burin_ui_command_text(uint32_t kind, uint32_t index) {
    switch (kind) {
    case 0: return "Commands";
    case 1: return mode == 1 ? "Search" : "Confirm";
    case 2: return index ? "Update" : mode == 1 ? "More" : "Continue";
    case 3: return index == 2 ? "Ctrl+U" : "";
    case 4: return "Done";
    case 5: return description;
    case 6: return query;
    case 7: return "Done";
    default: assert(0); return "";
    }
}

int burin_ui_command_event(uint32_t kind, uint32_t arg, const char *s, uint32_t len) {
    assert(commands_enabled);
    if (kind == 5) {
        if (!mode && (arg & 4096)) return 0;
        if (arg == ('k' | 512)) { mode = 1; selected = 0; opener = native_focus; return 1; }
        if (!mode) return 0;
        if ((arg & 255) == VK_DOWN) { selected = 2; return 1; }
        if ((arg & 255) == VK_UP) { selected = 0; return 1; }
        if ((arg & 255) == VK_ESCAPE) kind = 4;
        else if ((arg & 255) == VK_RETURN) { kind = 3; arg = selected; }
        else return 0;
    }
    switch (kind) {
    case 1: opener = arg; mode = 1; selected = 0; return 1;
    case 2:
        if (len == 1 && *s == '!') return 0;
        assert(len < sizeof query);
        memcpy(query, s, len);
        query[len] = 0;
        return 1;
    case 3:
        assert(arg != 1);
        if (mode == 1 && !arg) { mode = 2; return 1; }
        action = 2;
        mode = 0;
        previous_notice = notice;
        previous_ms = remaining;
        notice = ++sequence;
        remaining = duration;
        return 2;
    case 4: mode = 0; return 1;
    case 6:
        ticks += arg;
        if (previous_ms <= arg) previous_notice = previous_ms = 0;
        else previous_ms -= arg;
        if (remaining <= arg) pop_notice();
        else remaining -= arg;
        return 1;
    case 7: dismissals++; pop_notice(); return 1;
    case 8: selected = arg; return 1;
    case 9: native_focus = arg; return 1;
    default: assert(0); return 0;
    }
}

// A runner can hide the top-level test window in its desktop session.
static BOOL shown(HWND h) {
    return h && (GetWindowLongPtrW(h, GWL_STYLE) & WS_VISIBLE);
}

static unsigned buttons(HWND view, LPCWSTR text) {
    unsigned n = 0;
    for (HWND h = FindWindowExW(view, NULL, L"BUTTON", text); h; h = FindWindowExW(view, h, L"BUTTON", text)) ++n;
    return n;
}

static void test_commands(HWND parent) {
    commands_enabled = 1;
    palettes = 2;
    wide_row = changed = 0;
    HWND view = burin_components_create(parent, effect, NULL);
    assert(view);
    MoveWindow(view, 0, 0, DP(800), DP(400), TRUE);
    HWND editor = FindWindowExW(view, NULL, L"EDIT", NULL);
    while (editor && !shown(editor)) editor = FindWindowExW(view, editor, L"EDIT", NULL);
    HWND change_button = FindWindowExW(view, NULL, L"BUTTON", L"Change");
    HWND launcher = FindWindowExW(view, NULL, L"BUTTON", L"Commands");
    HWND other = FindWindowExW(view, launcher, L"BUTTON", L"Commands");
    assert(editor && change_button && launcher && shown(launcher) && other);
#ifdef BURIN_TEST_OOM
    assert(!button_disclosure((Item *)GetWindowLongPtrW(change_button, GWLP_USERDATA)));
#endif
    // No host launcher or reserved bar. The app's first control starts at the top.
    assert(buttons(view, L"Commands") == 2 && bounds(view, launcher).top == 0);
    SetFocus(editor);
    BYTE keys[256], ctrl[256] = {0};
    GetKeyboardState(keys);
    ctrl[VK_CONTROL] = 0x80;
    SetKeyboardState(ctrl);
    SetFocus(change_button);
    SendMessageW(change_button, WM_KEYDOWN, 'K', 1L << 30);
    assert(!mode);
    SetFocus(editor);
    SendMessageW(editor, WM_IME_STARTCOMPOSITION, 0, 0);
    SendMessageW(editor, WM_KEYDOWN, 'K', 0);
    assert(!mode);
    SendMessageW(editor, WM_IME_ENDCOMPOSITION, 0, 0);
    SendMessageW(editor, WM_KEYDOWN, 'K', 0);
    assert(!mode);
    SetFocus(change_button);
    SendMessageW(change_button, WM_KEYDOWN, 'K', 0);
    SetKeyboardState(keys);
    HWND input = GetFocus();
    HWND list = FindWindowExW(view, NULL, L"LISTBOX", NULL);
    assert(opener == 2);
    assert(mode == 1 && input && input != editor && list && shown(list));
    assert(SendMessageW(list, LB_GETCOUNT, 0, 0) == 3);
    SetWindowTextW(input, L"caf\u00e9");
    assert(!strcmp(query, "caf\xc3\xa9"));
    WCHAR restored[32];
    SetWindowTextW(input, L"!");
    assert(GetWindowTextW(input, restored, 32) == 4 && !wcscmp(restored, L"caf\u00e9"));
    // The system delivers a supplementary scalar as two WM_CHAR messages.
    SendMessageW(input, EM_SETSEL, 1, 1);
    SendMessageW(input, WM_CHAR, 0xd83d, 1);
    assert(!strcmp(burin_ui_command_text(6, 0), "caf\xc3\xa9"));
    SendMessageW(input, WM_CHAR, 0xde00, 1);
    assert(GetWindowTextW(input, restored, 32) == 6 && !wcscmp(restored, L"c\xd83d\xde00" L"af\u00e9"));
    assert(!strcmp(burin_ui_command_text(6, 0), "c\xf0\x9f\x98\x80" "af\xc3\xa9"));

    // Unicode input injection can interleave VK_PACKET with the two units.
    SendMessageW(input, EM_SETSEL, 1, 3);
    SendMessageW(input, WM_CHAR, 0xd83d, 1);
    SendMessageW(input, WM_KEYDOWN, VK_PACKET, 1);
    SendMessageW(input, WM_CHAR, 0xde01, 1);
    assert(GetWindowTextW(input, restored, 32) == 6 && !wcscmp(restored, L"c\xd83d\xde01" L"af\u00e9"));
    assert(!strcmp(burin_ui_command_text(6, 0), "c\xf0\x9f\x98\x81" "af\xc3\xa9"));

    WCHAR limit[254];
    for (int n = 0; n < 253; ++n) limit[n] = L'a';
    limit[253] = 0;
    SetWindowTextW(input, limit);
    SendMessageW(input, EM_SETSEL, 253, 253);
    SendMessageW(input, WM_CHAR, 0xd83d, 1);
    SendMessageW(input, WM_CHAR, 0xde00, 1);
    assert(GetWindowTextLengthW(input) == 253 && strlen(burin_ui_command_text(6, 0)) == 253);
    SendMessageW(input, WM_CHAR, 0xd83d, 1);
    SetWindowTextW(input, L"caf\u00e9");
    SendMessageW(input, WM_CHAR, 0xde00, 1);
    assert(!strcmp(burin_ui_command_text(6, 0), "caf\xc3\xa9"));
    WCHAR invalid[] = {0xd800, 0};
    SetWindowTextW(input, invalid);
    assert(GetWindowTextW(input, restored, 32) == 4 && !wcscmp(restored, L"caf\u00e9"));
#ifdef BURIN_TEST_OOM
    fail_read = 1;
    SetWindowTextW(input, L"unread");
    fail_read = 0;
    assert(GetWindowTextW(input, restored, 32) == 4 && !wcscmp(restored, L"caf\u00e9"));
    fail_restore = 1;
    SetWindowTextW(input, L"!");
    fail_restore = 0;
    SendMessageW(input, WM_KEYDOWN, VK_RETURN, 0);
    SendMessageW(list, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(4, 4));
    SendMessageW(list, WM_LBUTTONUP, 0, MAKELPARAM(4, 4));
    assert(mode == 1 && !changed);
    SetWindowTextW(input, L"ok");
    assert(!strcmp(query, "ok"));
#endif
    SendMessageW(input, WM_KEYDOWN, VK_DOWN, 0);
    assert(SendMessageW(list, LB_GETCURSEL, 0, 0) == 2);
    SendMessageW(input, WM_KEYDOWN, VK_UP, 0);
    assert(SendMessageW(list, LB_GETCURSEL, 0, 0) == 0);
    SendMessageW(input, WM_KEYDOWN, VK_ESCAPE, 0);
    assert(!mode && GetFocus() == change_button && !shown(input));
    int built = builds;
    SetFocus(other);
    SendMessageW(other, BM_CLICK, 0, 0);
    assert(mode == 1 && opener == 8 && builds == built && GetFocus() == input && shown(list));
    SendMessageW(input, WM_KEYDOWN, VK_ESCAPE, 0);
    assert(!mode && GetFocus() == other && !changed);
    // Typing in the editor must not leave an opener for a later button.
    SetFocus(editor);
    SendMessageW(editor, WM_KEYDOWN, 'A', 0);
    SendMessageW(editor, WM_KEYUP, 'A', 0);
    SetFocus(other);
    SendMessageW(other, BM_CLICK, 0, 0);
    assert(mode == 1 && opener == 8 && builds == built && GetFocus() == input);
    SendMessageW(input, WM_KEYDOWN, VK_ESCAPE, 0);
    assert(!mode && GetFocus() == other && !changed);
    SendMessageW(launcher, BM_CLICK, 0, 0);
    assert(mode == 1 && opener == 7 && builds == built && GetFocus() == input);
    // Dismissal must not arm or activate the button behind the overlay.
    SendMessageW(change_button, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(4, 4));
    SendMessageW(change_button, WM_LBUTTONUP, 0, MAKELPARAM(4, 4));
    assert(!mode && !changed && !shown(list));
    SendMessageW(launcher, BM_CLICK, 0, 0);
    SendMessageW(view, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(1, DP(350)));
    assert(!mode && GetFocus() == launcher && !shown(list));
    SendMessageW(launcher, BM_CLICK, 0, 0);
    SendMessageW(editor, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(4, 4));
    SendMessageW(editor, WM_LBUTTONUP, 0, MAKELPARAM(4, 4));
    assert(!mode && GetFocus() == launcher && !shown(list));
    // A fresh press after dismissal still reaches the editor.
    SendMessageW(editor, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(4, 4));
    SendMessageW(editor, WM_LBUTTONUP, 0, MAKELPARAM(4, 4));
    assert(GetFocus() == editor);
    selected = 0;
    SendMessageW(editor, WM_KEYDOWN, VK_DOWN, 0);
    assert(!selected);
    SendMessageW(launcher, BM_CLICK, 0, 0);
    assert(mode == 1 && GetFocus() == input);
#ifdef BURIN_TEST_OOM
    fail_add = 1;
    SetWindowTextW(input, L"more");
    fail_add = 0;
    assert(!strcmp(query, "more") && selected == 0 && !SendMessageW(list, LB_GETCOUNT, 0, 0));
    SendMessageW(input, WM_KEYDOWN, VK_RETURN, 0);
    assert(mode == 1 && !changed);
    SetWindowTextW(input, L"");
    assert(SendMessageW(list, LB_GETCURSEL, 0, 0) == 0);
#endif
    SendMessageW(input, WM_KEYDOWN, VK_RETURN, 0);
    assert(mode == 2 && GetFocus() == list && !shown(input));
    HWND body = FindWindowExW(view, NULL, L"EDIT", NULL);
    while (body && !(GetWindowLongW(body, GWL_STYLE) & ES_READONLY))
        body = FindWindowExW(view, body, L"EDIT", NULL);
    WCHAR content[32];
    assert(body && GetWindowTextW(body, content, 32) == 14 && !wcscmp(content, L"Apply changes?"));
    assert(shown(body));
    RECT short_body = bounds(view, body);
    SendMessageW(list, WM_KEYDOWN, VK_ESCAPE, 0);
#ifdef BURIN_TEST_OOM
    // Neither stale text nor an empty label may expose a confirmation action.
    View *native = (View *)GetWindowLongPtrW(view, GWLP_USERDATA);
    for (int fault = 0; fault < 3; ++fault) {
        SetFocus(launcher);
        SendMessageW(launcher, BM_CLICK, 0, 0);
        assert(mode == 1 && shown(list));
        fail_label = fault == 0 ? native->commands.widget[Title] : fault == 1 ? body : NULL;
        fail_body_alloc = fault == 2;
        SendMessageW(input, WM_KEYDOWN, VK_RETURN, 0);
        fail_label = NULL;
        fail_body_alloc = 0;
        assert(!mode && !shown(list) && !shown(body) && !changed);
        assert(GetFocus() == command_target(native, opener) && !SendMessageW(list, LB_GETCOUNT, 0, 0));
    }
#endif
    description = "";
    SendMessageW(launcher, BM_CLICK, 0, 0);
    SendMessageW(input, WM_KEYDOWN, VK_RETURN, 0);
    HWND close_button = FindWindowExW(view, NULL, L"BUTTON", L"Close");
    assert(mode == 2 && !shown(body) && close_button);
    SendMessageW(list, WM_KEYDOWN, VK_TAB, 0);
    assert(GetFocus() == close_button);
    SendMessageW(close_button, WM_KEYDOWN, VK_TAB, 0);
    assert(GetFocus() == list);
    SendMessageW(list, WM_KEYDOWN, VK_ESCAPE, 0);
    description = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20";
    SetFocus(editor);
    SendMessageW(launcher, BM_CLICK, 0, 0);
    SendMessageW(input, WM_KEYDOWN, VK_RETURN, 0);
    RECT long_body = bounds(view, body);
    assert(long_body.bottom-long_body.top == DP(400)/3);
    assert(short_body.bottom-short_body.top < long_body.bottom-long_body.top);
    BYTE shift[256] = {0};
    shift[VK_SHIFT] = 0x80;
    SetKeyboardState(shift);
    SendMessageW(list, WM_KEYDOWN, VK_TAB, 0);
    SetKeyboardState(keys);
    assert(GetFocus() == body);
    SendMessageW(GetFocus(), WM_KEYDOWN, VK_NEXT, 1);
    assert(SendMessageW(body, EM_GETFIRSTVISIBLELINE, 0, 0) > 0 && mode == 2);
    SendMessageW(body, WM_KEYDOWN, VK_TAB, 0);
    assert(GetFocus() == list);
    LPARAM enter = MAKELPARAM(1, 0x1c), repeat = enter | (1L << 30);
    SendMessageW(list, WM_KEYDOWN, VK_RETURN, enter);
    assert(!mode && changed == 1 && GetFocus() == launcher && notice);
    SetFocus(editor);
    int length = GetWindowTextLengthW(editor);
    SendMessageW(editor, WM_KEYDOWN, VK_RETURN, repeat);
    SendMessageW(editor, WM_CHAR, VK_RETURN, repeat);
    assert(GetWindowTextLengthW(editor) == length && changed == 1);
    SendMessageW(editor, WM_KEYUP, VK_RETURN, repeat | (1UL << 31));
    SendMessageW(editor, WM_KEYDOWN, VK_RETURN, enter);
    SendMessageW(editor, WM_CHAR, VK_RETURN, enter);
    assert(GetWindowTextLengthW(editor) > length);
    HWND toast = FindWindowExW(view, NULL, L"STATIC", L"Done");
    assert(toast && shown(toast));
    SendMessageW(FindWindowExW(view, NULL, L"BUTTON", L"Dismiss"), BM_CLICK, 0, 0);
    assert(!notice && !shown(toast));
#ifdef BURIN_TEST_OOM
    // Navigation clears the model even if the last notice was already dismissed.
    assert(sequence == 1 && announcements == 1);
    sequence = 0;
#endif
    SendMessageW(launcher, BM_CLICK, 0, 0);
    RECT row;
    assert(SendMessageW(list, LB_GETITEMRECT, 1, (LPARAM)&row) != LB_ERR);
    SendMessageW(list, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(4, row.top+2));
    SendMessageW(list, WM_LBUTTONUP, 0, MAKELPARAM(4, row.top+2));
    assert(mode == 1 && changed == 1 && selected == 0);
    assert(SendMessageW(list, LB_GETITEMRECT, 2, (LPARAM)&row) != LB_ERR);
    SendMessageW(list, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(4, row.top+2));
    SendMessageW(list, WM_LBUTTONUP, 0, MAKELPARAM(4, row.top+2));
    assert(!mode && notice && changed == 2);
#ifdef BURIN_TEST_OOM
    assert(sequence == 1 && announcements == 2);
#endif
#ifdef BURIN_TEST_OOM
    clock_ms += 110;
#else
    Sleep(130);
#endif
    SendMessageW(view, WM_TIMER, 1, 0);
    assert(!notice && ticks >= 100 && !shown(toast));
#ifdef BURIN_TEST_OOM
    HWND dismiss = FindWindowExW(view, NULL, L"BUTTON", L"Dismiss");
    unsigned before = announcements;
    duration = 500;
    SendMessageW(launcher, BM_CLICK, 0, 0);
    SendMessageW(input, WM_KEYDOWN, VK_DOWN, 0);
    SendMessageW(input, WM_KEYDOWN, VK_RETURN, 0);
    unsigned first = notice, prior = dismissals;
    assert(first && shown(toast));
    duration = 50;
    SendMessageW(launcher, BM_CLICK, 0, 0);
    SendMessageW(input, WM_KEYDOWN, VK_DOWN, 0);
    clock_ms += 80;
    SendMessageW(input, WM_KEYDOWN, VK_RETURN, 0);
    assert(previous_notice == first && previous_ms == 420 && remaining == 50);
    clock_ms += 60;
    SendMessageW(dismiss, BM_CLICK, 0, 0);
    assert(dismissals == prior && notice == first && remaining == 360 && shown(toast));
    assert(announcements == before + 2); // Revealing the first notice is not a third push.
    // A timer can also fire between mouse down and the button notification.
    SendMessageW(launcher, BM_CLICK, 0, 0);
    SendMessageW(input, WM_KEYDOWN, VK_DOWN, 0);
    SendMessageW(input, WM_KEYDOWN, VK_RETURN, 0);
    SendMessageW(dismiss, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(4, 4));
    clock_ms += 70;
    SendMessageW(view, WM_TIMER, 1, 0);
    SendMessageW(dismiss, WM_LBUTTONUP, 0, MAKELPARAM(4, 4));
    assert(dismissals == prior && notice == first && remaining == 290);
    SendMessageW(dismiss, BM_CLICK, 0, 0);
    assert(!notice && !shown(toast));
    fail_timer = 1;
    SendMessageW(launcher, BM_CLICK, 0, 0);
    SendMessageW(input, WM_KEYDOWN, VK_DOWN, 0);
    SendMessageW(input, WM_KEYDOWN, VK_RETURN, 0);
    assert(!notice && !shown(toast));
    fail_timer = 0;
    SendMessageW(launcher, BM_CLICK, 0, 0);
    SendMessageW(input, WM_KEYDOWN, VK_DOWN, 0);
    SendMessageW(input, WM_KEYDOWN, VK_RETURN, 0);
    assert(notice && shown(toast));
    notice = remaining = 0;
    fail_sizes = 1;
    int sized = failed_sizes;
    SendMessageW(FindWindowExW(view, NULL, L"BUTTON", L"Updated"), BM_CLICK, 0, 0);
    assert(reported == 2 && failed_sizes == sized + 1 && !shown(toast) && !shown(dismiss));
    fail_sizes = 0;
#endif
    DestroyWindow(view);

    // Commands stay keyboard-reachable with no trigger placed anywhere.
    palettes = 0;
    mode = notice = remaining = 0;
    view = burin_components_create(parent, effect, NULL);
    assert(view);
    MoveWindow(view, 0, 0, DP(800), DP(400), TRUE);
    assert(!buttons(view, L"Commands"));
    change_button = FindWindowExW(view, NULL, L"BUTTON", L"Updated");
    assert(change_button);
    SetKeyboardState(ctrl);
    SetFocus(change_button);
    SendMessageW(change_button, WM_KEYDOWN, 'K', 0);
    SetKeyboardState(keys);
    input = GetFocus();
    list = FindWindowExW(view, NULL, L"LISTBOX", NULL);
    assert(mode == 1 && opener == 2 && shown(list) && input != change_button);
    SendMessageW(input, WM_KEYDOWN, VK_ESCAPE, 0);
    assert(!mode && GetFocus() == change_button);
    // Without any opener the view anchors the popup and takes focus back.
    SetFocus(view);
    SetKeyboardState(ctrl);
    SendMessageW(view, WM_KEYDOWN, 'K', 0);
    SetKeyboardState(keys);
    RECT client, popup = bounds(view, list);
    GetClientRect(view, &client);
    assert(mode == 1 && !opener && shown(list) && popup.top >= 0 && popup.bottom <= client.bottom);
    SendMessageW(GetFocus(), WM_KEYDOWN, VK_ESCAPE, 0);
    assert(!mode && GetFocus() == view);
    DestroyWindow(view);
    puts("Win32 commands, search, IME, keyboard, popover, click, focus and toast passed");
}

static void pump(void) {
    MSG msg;
    while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
}

static void replace_text(HWND editor, int start, int end, LPCWSTR text) {
    SendMessageW(editor, EM_SETSEL, start, end);
    SendMessageW(editor, EM_REPLACESEL, TRUE, (LPARAM)text);
}

// A width the model refused for capacity is retried once, after the message
// loop resumes, when an accepted edit may have freed the space it lacked.
static void test_capacity_retry(HWND parent) {
    commands_enabled = palettes = 0;
    wide_row = 0;
    strcpy(field, "long value");
    narrow_room = 5;
    model_width = 0;
    HWND view = burin_components_create(parent, effect, NULL);
    assert(view);
    MoveWindow(view, 0, 0, DP(800), DP(400), TRUE);
    pump();
    HWND editor = FindWindowExW(view, NULL, L"EDIT", NULL);
    assert(editor && model_width >= 600);
    int built = builds;
    unsigned requests = width_requests;
    // A narrower width that cannot fit stays refused without retrying by itself.
    MoveWindow(view, 0, 0, DP(500), DP(400), TRUE);
    pump();
    assert(width_requests == requests + 1 && builds == built && model_width >= 600);
    // A longer accepted edit retries once, and the stable refusal is not retried again.
    SetFocus(editor);
    replace_text(editor, 10, 10, L"!");
    assert(!strcmp(field, "long value!") && width_requests == requests + 1);
    pump();
    assert(width_requests == requests + 2 && builds == built && model_width >= 600);
    pump();
    assert(width_requests == requests + 2 && builds == built);
    // Interim composition text measures nothing until its outcome is saved.
    SendMessageW(editor, WM_IME_STARTCOMPOSITION, 0, 0);
    replace_text(editor, 0, -1, L"tiny");
    pump();
    assert(!strcmp(field, "long value!") && width_requests == requests + 2 && builds == built);
    SendMessageW(editor, WM_IME_ENDCOMPOSITION, 0, 0);
    assert(!strcmp(field, "tiny") && width_requests == requests + 2 && builds == built);
    SendMessageW(editor, EM_SETSEL, 1, 3);
    pump();
    // The freed space admits the width without another resize, keeping the
    // editor, its text, selection and focus.
    assert(width_requests == requests + 3 && builds == built + 1 && model_width < 600);
    DWORD start = 0, end = 0;
    SendMessageW(editor, EM_GETSEL, (WPARAM)&start, (LPARAM)&end);
    WCHAR text[16];
    assert(FindWindowExW(view, NULL, L"EDIT", NULL) == editor && GetFocus() == editor);
    assert(start == 1 && end == 3 && GetWindowTextW(editor, text, 16) == 4 && !wcscmp(text, L"tiny"));
    // Ordinary typing at an accepted width measures nothing.
    replace_text(editor, 4, 4, L"s");
    pump();
    assert(!strcmp(field, "tinys") && width_requests == requests + 3 && builds == built + 1);
    // A resize from inside a model edit waits until the editor is idle, then
    // offers the latest width once.
    RECT outer;
    assert(GetWindowRect(view, &outer));
    resize_view = view;
    resize_cx = DP(800);
    resize_cy = outer.bottom - outer.top;
    resize_in_build = 0;
    replace_text(editor, 0, -1, L"tiny");
    assert(!resize_view && !strcmp(field, "tiny") && IsWindow(editor));
    assert(width_requests == requests + 3 && builds == built + 1 && model_width < 600);
    pump();
    assert(width_requests == requests + 4 && builds == built + 2 && model_width >= 600);
    assert(FindWindowExW(view, NULL, L"EDIT", NULL) == editor);
    // A resize during a projection is offered after it, once.
    resize_view = view;
    resize_cx = DP(500);
    resize_in_build = 1;
    SendMessageW(FindWindowExW(view, NULL, L"BUTTON", changed ? L"Updated" : L"Change"), BM_CLICK, 0, 0);
    assert(!resize_view && width_requests == requests + 5 && builds == built + 3 && model_width >= 600);
    pump();
    assert(width_requests == requests + 6 && builds == built + 4 && model_width < 600);
    pump();
    assert(width_requests == requests + 6 && builds == built + 4);
    // While a width is refused, a refused ordinary save asks for nothing. A
    // retry consumed during composition is still owed after a refused final save.
    SetFocus(editor);
    MoveWindow(view, 0, 0, DP(800), DP(400), TRUE);
    replace_text(editor, 0, -1, L"long value");
    MoveWindow(view, 0, 0, DP(500), DP(400), TRUE);
    assert(width_requests == requests + 8 && builds == built + 5 && model_width >= 600);
    unsigned rejected = rejected_edits;
    replace_text(editor, 0, -1, L"far too long for it");
    pump();
    assert(rejected_edits == rejected + 1 && width_requests == requests + 8);
    replace_text(editor, 0, -1, L"tiny");
    assert(!strcmp(field, "tiny"));
    SendMessageW(editor, WM_IME_STARTCOMPOSITION, 0, 0);
    pump();
    assert(width_requests == requests + 8 && builds == built + 5);
    replace_text(editor, 0, -1, L"far too long again");
    SendMessageW(editor, WM_IME_ENDCOMPOSITION, 0, 0);
    assert(rejected_edits == rejected + 2 && !strcmp(field, "tiny") && width_requests == requests + 8);
    pump();
    assert(width_requests == requests + 9 && builds == built + 6 && model_width < 600);
    assert(FindWindowExW(view, NULL, L"EDIT", NULL) == editor && GetFocus() == editor);
    WCHAR draft[32];
    assert(GetWindowTextW(editor, draft, 32) == 18 && !wcscmp(draft, L"far too long again"));
    pump();
    assert(width_requests == requests + 9 && builds == built + 6);
    // Destruction cancels a pending retry.
    requests = width_requests;
    MoveWindow(view, 0, 0, DP(800), DP(400), TRUE);
    replace_text(editor, 0, -1, L"long value");
    MoveWindow(view, 0, 0, DP(500), DP(400), TRUE);
    assert(width_requests == requests + 2 && model_width >= 600);
    replace_text(editor, 0, -1, L"tiny");
    assert(!strcmp(field, "tiny"));
    DestroyWindow(view);
    pump();
    assert(width_requests == requests + 2);
    narrow_room = sizeof field;
    puts("Win32 refused width converged after an edit freed capacity");
}

// A link activates at the view's usable width even when the model refused it
// for the source page, so a destination that fits there can mount.
static void test_navigation_width(HWND parent) {
    commands_enabled = palettes = 0;
    wide_row = 0;
    strcpy(field, "long value");
    narrow_room = 5;
    model_width = 0;
    HWND view = burin_components_create(parent, effect, NULL);
    assert(view);
    MoveWindow(view, 0, 0, DP(800), DP(400), TRUE);
    MoveWindow(view, 0, 0, DP(500), DP(400), TRUE);
    pump();
    RECT client;
    assert(GetClientRect(view, &client));
    float usable = client.right * 96.0f / GetDpiForWindow(view);
    HWND editor = FindWindowExW(view, NULL, L"EDIT", NULL);
    HWND last = FindWindowExW(view, NULL, L"BUTTON", L"Last");
    assert(editor && last && model_width >= 600 && usable < 600);
    int built = builds;
    unsigned before = navigations;
#ifdef BURIN_TEST_OOM
    // A destination that does not fit there keeps the mounted tree and width.
    int warned = reported;
    SendMessageW(FindWindowExW(view, NULL, L"BUTTON", L"Inner"), BM_CLICK, 0, 0);
    assert(navigated_at == usable && reported == warned + 1 && navigations == before);
    assert(builds == built && model_width >= 600 && FindWindowExW(view, NULL, L"EDIT", NULL) == editor);
#endif
    SendMessageW(last, BM_CLICK, 0, 0);
    assert(navigations == before + 1 && navigated_at == usable && model_width == usable);
    assert(builds == built + 1 && FindWindowExW(view, NULL, L"EDIT", NULL) == editor);
    assert(!strcmp(field, "long value"));
    DestroyWindow(view);
    narrow_room = sizeof field;
    puts("Win32 navigation activated at the usable width the source page refused");
}

// Resize the view so that its client is exactly width logical units wide,
// whatever the classic scrollbar and border occupy.
static RECT client_of(HWND view, int width) {
    RECT outer, client;
    MoveWindow(view, 0, 0, DP(width), DP(400), TRUE);
    assert(GetWindowRect(view, &outer) && GetClientRect(view, &client));
    MoveWindow(view, 0, 0, DP(width) + (outer.right-outer.left) - client.right, DP(400), TRUE);
    assert(GetClientRect(view, &client) && client.right == DP(width));
    return client;
}

// The app's maximum centres its content inside the padded client width.
// Narrow views and an absent maximum keep the full padded width, while the
// model, the root background and the pointer still see the whole client.
static void test_max_width(HWND parent) {
    commands_enabled = palettes = 0;
    wide_row = 1;
    app_padding = 16;
    app_max_width = 1080;
    model_width = 0;
    HWND view = burin_components_create(parent, effect, NULL);
    assert(view);
    RECT client = client_of(view, 1440);
    assert(fabsf(model_width - 1440) < 1);
    HWND first = FindWindowExW(view, NULL, L"BUTTON", L"First");
    HWND second = FindWindowExW(view, NULL, L"BUTTON", L"Second");
    int left = DP(16) + (client.right - 2*DP(16) - DP(1080))/2;
    assert(dpi != 96 || left == 180);
    assert(bounds(view, first).left == left && bounds(view, first).top == DP(16));
    assert(bounds(view, second).right == left + DP(600));
    HRGN region = CreateRectRgn(0,0,0,0);
    RECT clip;
    assert(GetWindowRgn(second, region) == SIMPLEREGION);
    GetRgnBox(region, &clip);
    assert(clip.left == 0 && clip.right == DP(300));
    DeleteObject(region);
    POINT inside = {left + DP(1), DP(20)}, margin = {left - DP(1), DP(20)};
    assert(ChildWindowFromPointEx(view, inside, CWP_SKIPINVISIBLE) == first);
    assert(ChildWindowFromPointEx(view, margin, CWP_SKIPINVISIBLE) == view);
    SetFocus(second);
    assert(GetFocus() == second && bounds(view, first).left == left);

    // Narrower than the maximum: the full padded width and its own scrolling.
    client = client_of(view, 400);
    assert(fabsf(model_width - 400) < 1);
    assert(bounds(view, first).left == DP(16));
    SetFocus(first);
    SetFocus(second);
    assert(GetFocus() == second && bounds(view, second).right == client.right - DP(16));
    DestroyWindow(view);

    app_max_width = 0;
    view = burin_components_create(parent, effect, NULL);
    assert(view);
    client = client_of(view, 1440);
    assert(bounds(view, FindWindowExW(view, NULL, L"BUTTON", L"First")).left == DP(16));
    DestroyWindow(view);
    app_padding = 0;
    puts("Win32 app maximum width centred wide content and kept narrow layout");
}

#ifdef BURIN_TEST_OOM
// Use the fixture's message-box recorder so that rejection stays observable
// on unattended desktops and the test can check the real focus owner.
static BOOL draft_is(HWND editor, LPCWSTR expected) {
    WCHAR text[64];
    int n = GetWindowTextW(editor, text, 64);
    return n == (int)wcslen(expected) && !wcscmp(text, expected);
}

// An overlong draft must not block the app's own palette button, and must
// still block every ordinary action until the person corrects it.
static void test_rejected_draft(HWND parent) {
    commands_enabled = 1;
    palettes = 2;
    wide_row = 0;
    mode = notice = remaining = opener = action = hidden_palette = 0;
    previous_notice = previous_ms = 0;
    field[0] = 0;
    HWND view = burin_components_create(parent, effect, NULL);
    assert(view);
    MoveWindow(view, 0, 0, DP(800), DP(400), TRUE);
    HWND editor = FindWindowExW(view, NULL, L"EDIT", NULL);
    while (editor && !shown(editor)) editor = FindWindowExW(view, editor, L"EDIT", NULL);
    HWND launcher = FindWindowExW(view, NULL, L"BUTTON", L"Commands");
    HWND other = FindWindowExW(view, launcher, L"BUTTON", L"Commands");
    HWND ordinary = FindWindowExW(view, NULL, L"BUTTON", changed ? L"Updated" : L"Change");
    HWND list = FindWindowExW(view, NULL, L"LISTBOX", NULL);
    assert(editor && launcher && other && ordinary && list);
    LPCWSTR overlong = L"far too long for the field";
    SetFocus(editor);
    // Type through the edit control so multiline widgets notify the host.
    SendMessageW(editor, EM_SETSEL, 0, -1);
    SendMessageW(editor, EM_REPLACESEL, FALSE, (LPARAM)overlong);
    unsigned rejected = rejected_edits;
    int warned = reported;
    int built = builds, done = changed;
    assert(rejected && !*field && draft_is(editor, overlong));

    // An ordinary submit reports the draft and returns focus to it.
    SendMessageW(ordinary, BM_CLICK, 0, 0);
    assert(reported == warned+1 && changed == done && builds == built && !mode);
    assert(GetFocus() == editor && draft_is(editor, overlong) && !*field);

    // The app's palette button opens commands and leaves the draft as typed.
    SendMessageW(launcher, BM_CLICK, 0, 0);
    HWND input = GetFocus();
    assert(mode == 1 && opener == 7 && reported == warned+1 && builds == built);
    assert(input && input != editor && shown(list) && draft_is(editor, overlong) && !*field);
    SendMessageW(input, WM_KEYDOWN, VK_ESCAPE, 0);
    assert(!mode && GetFocus() == launcher && draft_is(editor, overlong));

    // A command still runs its target through the ordinary rejected-edit check.
    SendMessageW(launcher, BM_CLICK, 0, 0);
    SendMessageW(input, WM_KEYDOWN, VK_DOWN, 0);
    SendMessageW(input, WM_KEYDOWN, VK_RETURN, 0);
    assert(!mode && reported == warned+2 && changed == done && builds == built);
    assert(GetFocus() == editor && draft_is(editor, overlong) && !*field);
    notice = remaining = previous_notice = previous_ms = 0;
    SendMessageW(view, WM_TIMER, 1, 0);

    // A trigger the current tree no longer shows is not a palette button.
    hidden_palette = 8;
    SendMessageW(other, BM_CLICK, 0, 0);
    assert(!mode && reported == warned+3 && GetFocus() == editor && draft_is(editor, overlong));
    hidden_palette = 0;

    // Live composition still defers every activation, palette included.
    SendMessageW(editor, WM_IME_STARTCOMPOSITION, 0, 0);
    SendMessageW(launcher, BM_CLICK, 0, 0);
    assert(!mode && reported == warned+3 && GetFocus() == editor && draft_is(editor, overlong));
    SendMessageW(editor, WM_IME_ENDCOMPOSITION, 0, 0);
    assert(rejected_edits > rejected && !*field && draft_is(editor, overlong));

    // Once corrected, the same ordinary action proceeds and keeps the text.
    SendMessageW(editor, EM_SETSEL, 0, -1);
    SendMessageW(editor, EM_REPLACESEL, FALSE, (LPARAM)L"short");
    assert(!strcmp(field, "short"));
    SendMessageW(ordinary, BM_CLICK, 0, 0);
    assert(changed == done+1 && builds == built+1 && reported == warned+3 && !mode);
    assert(IsWindow(editor) && shown(editor) && draft_is(editor, L"short"));
    DestroyWindow(view);
    puts("Win32 rejected draft kept its text, opened the palette and blocked ordinary actions");
}
#endif

int main(void) {
    HWND parent = CreateWindowW(L"STATIC", L"", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
        0, 0, 960, 720, NULL, NULL, GetModuleHandleW(NULL), NULL);
    assert(parent);
    HWND view = burin_components_create(parent, effect, NULL);
    assert(view);
    dpi = GetDpiForWindow(view);
    ZeroMemory(specs, sizeof specs); // projection storage is borrowed
    MoveWindow(view, 0, 0, DP(800), DP(400), TRUE);
    HWND inner = FindWindowExW(view, NULL, L"BUTTON", L"Inner");
    LOGFONTW actual = {0};
    HFONT font = (HFONT)SendMessageW(inner, WM_GETFONT, 0, 0);
    assert(font && GetObjectW(font, sizeof actual, &actual));
    assert(lstrcmpiW(actual.lfFaceName, L"Courier New") == 0);
    HWND change = FindWindowExW(view, NULL, L"BUTTON", L"Change");
    HWND edit = FindWindowExW(view, NULL, L"EDIT", NULL);
    RECT client;
    GetClientRect(view, &client);
    RECT a = bounds(view, inner), b = bounds(view, change), c = bounds(view, edit);
    assert(horizontal && vertical && a.right == DP(200) && b.top == DP(100));
    assert(c.left == DP(200)+DP(8) && c.right == client.right);
    HRGN region = CreateRectRgn(0,0,0,0);
    RECT clip;
    assert(GetWindowRgn(inner, region) == SIMPLEREGION);
    GetRgnBox(region, &clip);
    assert(clip.bottom == DP(100) && a.bottom == DP(300));
    DeleteObject(region);
    SetFocus(edit);
    wheel(view, edit, DP(20), DP(20));
    assert(bounds(view, inner).top == -DP(48) && bounds(view, change).top == b.top);
    wheel(view, view, DP(300), DP(200));
    assert(bounds(view, edit).top == c.top-DP(48));
#ifdef BURIN_TEST_OOM
    // The standalone fixture includes the adapter, so we can query its UIA
    // pattern directly without running a UIA client on the window thread.
    Disclosure *provider = button_disclosure((Item *)GetWindowLongPtrW(change, GWLP_USERDATA));
    IUnknown *pattern = NULL;
    assert(provider && SUCCEEDED(provider->simple.lpVtbl->GetPatternProvider(
        &provider->simple, UIA_ExpandCollapsePatternId, &pattern)) && pattern);
    IExpandCollapseProvider *toggle = (IExpandCollapseProvider *)pattern;
    enum ExpandCollapseState state;
    assert(SUCCEEDED(toggle->lpVtbl->get_ExpandCollapseState(toggle, &state)));
    assert(state == ExpandCollapseState_Collapsed);
#endif
    SendMessageW(change, BM_CLICK, 0, 0);
#ifdef BURIN_TEST_OOM
    assert(SUCCEEDED(toggle->lpVtbl->get_ExpandCollapseState(toggle, &state)));
    assert(state == ExpandCollapseState_Expanded);
    assert(SUCCEEDED(toggle->lpVtbl->Expand(toggle))); // Already expanded.
#endif
    assert(changed == 1 && FindWindowExW(view, NULL, L"BUTTON", L"Updated") == change);
    assert(GetFocus() == edit && FindWindowExW(view, NULL, L"EDIT", NULL) == edit);
    assert(bounds(view, inner).top == -DP(48) && bounds(view, edit).top == c.top-DP(48));
    // A click on a pane background gives keyboard access without a button.
    SendMessageW(view, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(DP(300), DP(200)));
    assert(GetFocus() == view);
    SendMessageW(view, WM_KEYDOWN, VK_DOWN, 0);
    assert(bounds(view, edit).top == c.top-DP(48)-DP(16));
    SendMessageW(view, WM_KEYDOWN, VK_UP, 0);
    SetFocus(inner);
    assert(GetFocus() == inner);
    SendMessageW(inner, WM_KEYDOWN, VK_END, 0);
    assert(bounds(view, inner).bottom == DP(100));
    wheel(view, inner, DP(20), DP(20)); // at end, chain to enclosing column
    assert(bounds(view, change).top == b.top-DP(48));
    HWND last = FindWindowExW(view, NULL, L"BUTTON", L"Last");
    SetFocus(last);
    assert(GetFocus() == last && bounds(view, last).bottom == DP(400));
    assert(bounds(view, edit).top == c.top-DP(48));
    MoveWindow(view, 0, 0, DP(450), DP(400), TRUE);
    assert(bounds(view, edit).left == 0 && bounds(view, edit).top > bounds(view, last).bottom);
    assert(bounds(view, inner).right > DP(200));
    MoveWindow(view, 0, 0, DP(800), DP(400), TRUE);
    assert(bounds(view, last).bottom == DP(400));
    assert(bounds(view, edit).top == c.top-DP(48));
#ifdef BURIN_TEST_OOM
    fail_sizes = 1;
    SendMessageW(change, BM_CLICK, 0, 0);
    assert(toggle->lpVtbl->get_ExpandCollapseState(toggle, &state) == (HRESULT)UIA_E_ELEMENTNOTAVAILABLE);
    toggle->lpVtbl->Release(toggle);
    assert(failed_sizes == 1 && reported == 1);
    View *failed = (View *)GetWindowLongPtrW(view, GWLP_USERDATA);
    assert(failed && !failed->items && !failed->tracks && !failed->sizes && !failed->page && !failed->count);
    // An ordinary resize in the same band retries the failed build once,
    // reporting nothing new, and recovers once memory is available.
    int retried = builds;
    MoveWindow(view, 0, 0, DP(790), DP(400), TRUE);
    assert(failed->stale && !failed->count && failed_sizes == 2 && reported == 1 && builds == retried + 1);
    fail_sizes = 0;
    MoveWindow(view, 0, 0, DP(780), DP(400), TRUE);
    assert(!failed->stale && failed->count && failed_sizes == 2 && reported == 1 && builds == retried + 2);
    inner = FindWindowExW(view, NULL, L"BUTTON", L"Inner");
    assert(inner && shown(inner) && shown(FindWindowExW(view, NULL, L"EDIT", NULL)));
    puts("Win32 failed sizes allocation cleared all projection storage and recovered");
#endif
    DestroyWindow(view);

    // Two fixed tracks exceed the viewport. Wheel axes have independent
    // remainders. Focus must reveal the entire trailing edge in either direction.
    wide_row = 1;
    view = burin_components_create(parent, effect, NULL);
    assert(view);
    MoveWindow(view, 0, 0, DP(400), DP(400), TRUE);
    GetClientRect(view, &client);
    HWND first = FindWindowExW(view, NULL, L"BUTTON", L"First");
    HWND second = FindWindowExW(view, NULL, L"BUTTON", L"Second");
    assert(bounds(view, second).right == DP(600));
    POINT pt = {DP(10), DP(10)};
    ClientToScreen(view, &pt);
    LPARAM where = MAKELPARAM(pt.x, pt.y);
    SendMessageW(first, WM_MOUSEHWHEEL, MAKEWPARAM(0, WHEEL_DELTA/2), where);
    wheel(view, first, DP(10), DP(10));
    assert(bounds(view, first).top == -DP(40) && bounds(view, first).left == 0);
    SendMessageW(view, WM_MOUSEWHEEL, MAKEWPARAM(MK_SHIFT, -WHEEL_DELTA/2), where);
    assert(bounds(view, first).left == -DP(48));
    SendMessageW(first, WM_KEYDOWN, VK_RIGHT, 0);
    assert(bounds(view, first).left == -DP(48)-DP(16));
    SendMessageW(first, WM_KEYDOWN, VK_LEFT, 0);
    assert(bounds(view, first).left == -DP(48));
    SetFocus(second);
    assert(GetFocus() == second && bounds(view, second).right == client.right);
    SetFocus(first);
    assert(GetFocus() == first && bounds(view, first).left == 0);
    DestroyWindow(view);
    test_commands(parent);
    test_capacity_retry(parent);
    test_navigation_width(parent);
    test_max_width(parent);
#ifdef BURIN_TEST_OOM
    test_rejected_draft(parent);
#endif
    DestroyWindow(parent);
    puts("Win32 layout, scrolling, clipping and partial projection passed");
    return 0;
}
