// Link this translation unit with the examples/visibility.zig archive, user32 and gdi32.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#undef NDEBUG
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "burin_components.h"

static unsigned projections;
static HWND mounted;
// Simulate a total projection failure, or a custom model that shows the same
// tree on another page, optionally with its own value for field 3, and may
// make field 3 secure. The model's own value for field 3 is recorded.
static BOOL failing, elsewhere, secure, fail_realloc;
static unsigned failed_reallocs;
static const char *other_value;
static char note_value[64];
static BurinElement moved[64];
// An editor whose composition ends while the next projection is measured.
static HWND end_while_measuring;
static const BurinElement *count_projection(uint32_t *count) {
    ++projections;
    HWND end = end_while_measuring;
    end_while_measuring = NULL;
    if (end) SendMessageW(end, WM_IME_ENDCOMPOSITION, 0, 0);
    if (mounted) SendMessageW(mounted, WM_SIZE, SIZE_RESTORED, 0);
    const BurinElement *tree = burin_ui_elements(count);
    for (uint32_t i = 0; tree && i < *count; ++i) {
        if (tree[i].role != BURIN_TEXTAREA || tree[i].id != 3) continue;
        assert(strlen(tree[i].value) < sizeof note_value);
        strcpy(note_value, tree[i].value);
    }
    if (failing) return NULL;
    if (!elsewhere || !tree) return tree;
    assert(*count <= sizeof moved / sizeof *moved);
    memcpy(moved, tree, *count * sizeof *moved);
    for (uint32_t i = 0; i < *count; ++i) {
        if (moved[i].role == BURIN_PAGE) moved[i].value = "/elsewhere";
        if (moved[i].role == BURIN_TEXTAREA && moved[i].id == 3 && other_value) moved[i].value = other_value;
    }
    return moved;
}
static int warnings;
static const WCHAR *warning;
static int warn(LPCWSTR text) {
    warning = text;
    return ++warnings;
}
#define burin_ui_elements count_projection
#define MessageBoxW(owner, text, title, flags) ((void)(owner), warn(text))
#define burin_ui_password(id) (secure && (id) == 3 ? 1 : burin_ui_password(id))
#define realloc(p, size) (fail_realloc ? (++failed_reallocs, (void *)NULL) : realloc(p, size))
#include "../hosts/windows/burin_components.c"
#undef burin_ui_elements
#undef MessageBoxW
#undef burin_ui_password
#undef realloc

static BOOL compact;
static int submitted;
static char body[128];
static void effect(void *context, int action, const char *path, const char *data) {
    (void)context;
    assert(action == 3 && !strcmp(path, "/") && strlen(data) < sizeof body);
    submitted++;
    strcpy(body, data);
}

static int band(int width) {
    return (width >= 600) + (width >= 900);
}

static int pixels(int width, UINT dpi) {
    // First physical pixel at or above the requested logical width.
    return (width * dpi + 95) / 96;
}

static void check(View *v, int width, unsigned expected) {
    HWND h = v->window;
    RECT client, outer;
    assert(GetClientRect(h, &client) && GetWindowRect(h, &outer));
    int frame = outer.right - outer.left - client.right;
    int target = pixels(width, GetDpiForWindow(h));
    if (expected != 1) assert(MoveWindow(h, 0, 0, target + frame, px(v, 420), TRUE));
    assert(GetClientRect(h, &client) && client.right == target);
    assert(projections == expected);
    // The app-placed palette button precedes the workspace in every band.
    Item *launcher = current_item(v, command_target(v, 6));
    assert(launcher && launcher->s.role == BURIN_SUBMIT);
    WCHAR label[32];
    assert(GetWindowTextW(launcher->control, label, 32) && !wcscmp(label, L"Commands"));
    Item *save = current_item(v, command_target(v, 4));
    assert(save && save->s.role == BURIN_SUBMIT && launcher < save);
    // Inactive IDs have no target, never a fallback to another control.
    assert(!!command_target(v, 1) == (width >= 600));
    assert(!!command_target(v, 3) == (width >= 900));
    HWND option = command_target(v, 5);
    assert(!!option == (band(width) == 1));
    if (option) {
        LONG type = GetWindowLongW(option, GWL_STYLE) & BS_TYPEMASK;
        assert(type == BS_CHECKBOX || type == BS_AUTOCHECKBOX);
        assert(IsWindowEnabled(option));
        assert(GetWindowTextW(option, label, 32) && !wcscmp(label, L"Compact"));
        assert(SendMessageW(option, BM_GETCHECK, 0, 0) == (compact ? BST_CHECKED : BST_UNCHECKED));
    }
    // The hidden workspace entry is metadata only and never becomes a control.
    unsigned controls = 0;
    for (unsigned i = 0; i < v->count; ++i) controls += v->items[i].control != NULL;
    assert(controls == 3u + 2u * (width >= 600));
    Item *editor = current_item(v, command_target(v, 2));
    assert(editor && editor->s.role == BURIN_TEXTAREA);
    Item *column = &v->items[editor->parent];
    Item *row = &v->items[column->parent];
    assert(row->row && row->children == 1u + (width >= 600) + (width >= 900));
    int next = inset(v, row);
    for (unsigned i = (unsigned)(row - v->items) + 1; i < row->next - 1; i = v->items[i].next) {
        assert(v->items[i].left == next);
        // Fixed tracks keep their logical widths in every band.
        if (width >= 600 && i == (unsigned)(row - v->items) + 1) assert(v->items[i].width == px(v, 140));
        if (width >= 900 && v->items[i].next == row->next - 1) assert(v->items[i].width == px(v, 190));
        next += v->items[i].width + px(v, row->s.gap);
    }
    assert(next - px(v, row->s.gap) + inset(v, row) == row->width);
    SendMessageW(h, WM_DPICHANGED_AFTERPARENT, 0, 0);
    assert(projections == expected);
}

static void resize(View *v, int width) {
    RECT client, outer;
    assert(GetClientRect(v->window, &client) && GetWindowRect(v->window, &outer));
    int frame = outer.right - outer.left - client.right;
    assert(MoveWindow(v->window, 0, 0, pixels(width, GetDpiForWindow(v->window)) + frame,
                      px(v, 420), TRUE));
}

static void expect_text(HWND h, const WCHAR *expected) {
    WCHAR text[32];
    assert(GetWindowTextW(h, text, 32) && !wcscmp(text, expected));
}

static void edit_text(HWND h, const WCHAR *text) {
    SendMessageW(h, EM_SETSEL, 0, -1);
    SendMessageW(h, EM_REPLACESEL, TRUE, (LPARAM)text);
    expect_text(h, text);
}

static void submit(View *v, const char *expected) {
    int before = submitted;
    SendMessageW(command_target(v, 4), BM_CLICK, 0, 0);
    assert(submitted == before + 1 && !strcmp(body, expected));
}

// Insert at the end, so the only text change is the one appended.
static void append_text(HWND h, const WCHAR *tail, const WCHAR *expected) {
    int end = GetWindowTextLengthW(h);
    SendMessageW(h, EM_SETSEL, end, end);
    SendMessageW(h, EM_REPLACESEL, TRUE, (LPARAM)tail);
    expect_text(h, expected);
}

static void pump(void) {
    MSG msg;
    while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
}

static void key(WPARAM code, BOOL ctrl) {
    BYTE keys[256], held[256] = {0};
    assert(GetKeyboardState(keys));
    held[VK_CONTROL] = ctrl ? 0x80 : 0;
    assert(SetKeyboardState(held));
    SendMessageW(GetFocus(), WM_KEYDOWN, code, 0);
    SendMessageW(GetFocus(), WM_KEYUP, code, 0xC0000000);
    assert(SetKeyboardState(keys));
}

static void check_clipped_anchor(View *v) {
    HWND button = command_target(v, 6);
    Item *it = current_item(v, button);
    RECT r, anchor, region;
    assert(it);
    // Focus reveals the button, which may scroll it. Measure only afterwards.
    SetFocus(button);
    assert(GetFocus() == button && GetWindowRect(button, &r));
    MapWindowPoints(NULL, v->window, (POINT *)&r, 2);
    RECT clip = it->clip, client = {0, 0, v->width, v->height}, inside;
    assert(EqualRect(&r, &it->box) && EqualRect(&clip, &r));
    assert(IntersectRect(&inside, &r, &client) && EqualRect(&inside, &r));
    // A noninteractive window station reports no window visible, even with
    // WS_VISIBLE set. Geometry holds in every session; anchoring also needs
    // the control to be shown.
    BOOL shown = IsWindowVisible(button);
    assert(shown == IsWindowVisible(v->window));
    // Keep the button inside the client while a pane clips all but one row.
    it->clip.bottom = r.top + 1;
    move_clipped(button, r, it->clip);
    assert(GetWindowRgnBox(button, &region) == SIMPLEREGION);
    assert(region.left == 0 && region.top == 0 && region.right == r.right - r.left && region.bottom == 1);
    assert(anchor_area(v, it, &anchor) && EqualRect(&anchor, &r));
    SetRectEmpty(&anchor);
    assert(command_anchor(v, 6, &anchor) == shown && (!shown || EqualRect(&anchor, &r)));
    SetRectEmpty(&anchor);
    assert(command_anchor(v, 0, &anchor) == shown && (!shown || EqualRect(&anchor, &r)));
    // An explicitly hidden control never anchors, even inside its clip.
    SetWindowPos(button, NULL, 0, 0, 0, 0, SWP_HIDEWINDOW | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
    assert(!(GetWindowLongW(button, GWL_STYLE) & WS_VISIBLE) && !IsWindowVisible(button));
    assert(anchor_area(v, it, &anchor) && EqualRect(&anchor, &r));
    assert(!command_anchor(v, 6, &anchor) && !command_anchor(v, 0, &anchor));
    SetWindowPos(button, NULL, 0, 0, 0, 0, SWP_SHOWWINDOW | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
    assert(IsWindowVisible(button) == shown);
    SetFocus(button);
    assert(GetFocus() == button);
    SetRectEmpty(&it->clip);
    move_clipped(button, r, it->clip);
    assert(GetWindowRgnBox(button, &region) == NULLREGION);
    // Clipping never hides the control itself.
    assert((GetWindowLongW(button, GWL_STYLE) & WS_VISIBLE) && IsWindowVisible(button) == shown);
    assert(GetFocus() == button && !anchor_area(v, it, &anchor));
    assert(!command_anchor(v, 6, &anchor));
    assert(!command_anchor(v, 0, &anchor));
    it->clip = clip;
    move_clipped(button, r, clip);
}

int main(void) {
    // The launcher may have already established process-wide DPI awareness.
    DPI_AWARENESS_CONTEXT prior = SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    assert(prior && AreDpiAwarenessContextsEqual(GetThreadDpiAwarenessContext(),
                                                 DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2));
    HWND parent = CreateWindowW(L"STATIC", L"", WS_POPUP | WS_VISIBLE, 0, 0,
        1, 1, NULL, NULL, GetModuleHandleW(NULL), NULL);
    assert(parent);
    UINT dpi = GetDpiForWindow(parent);
    assert(MoveWindow(parent, 0, 0, pixels(599, dpi) + GetSystemMetricsForDpi(SM_CXVSCROLL, dpi),
                      pixels(420, dpi), TRUE));
    HWND h = burin_components_create(parent, effect, NULL);
    assert(h);
    mounted = h;
    View *v = (View *)GetWindowLongPtrW(h, GWLP_USERDATA);
    check(v, 599, 1);
    HWND editor = command_target(v, 2);
    edit_text(editor, L"draft");
    SetFocus(editor);
    check(v, 600, 2);
    check(v, 899, 2);
    check(v, 900, 3);
    edit_text(command_target(v, 3), L"note");
    check(v, 899, 4);
    check(v, 600, 4);
    check(v, 599, 5);
    assert(burin_ui_activate(1) == -1 && !burin_ui_edit(3, "lost", 4));
    check(v, 900, 6);
    assert(GetFocus() == editor && command_target(v, 2) == editor);
    expect_text(editor, L"draft");
    expect_text(command_target(v, 3), L"note");
    HWND inspector = command_target(v, 3);
    SetFocus(inspector);
    edit_text(inspector, L"note\r\nlocal");
    assert(current_item(v, inspector)->dirty);
    check(v, 599, 7);
    // The refused draft outlives its editor as text only, not a native control.
    assert(!IsWindow(inspector) && v->draft_count == 1);
    assert(!FindWindowExW(h, NULL, L"EDIT", L"note"));
    assert(!FindWindowExW(h, NULL, L"EDIT", L"note\r\nlocal"));
    edit_text(editor, L"a\r\nb");
    SetFocus(editor);
    uint32_t seed = 17;
    int previous = 599;
    unsigned expected = 7;
    for (int i = 0; i < 24; ++i) {
        seed = seed * 1664525u + 1013904223u;
        int width = 500 + (int)(seed % 500);
        if ((previous >= 600) != (width >= 600) || (previous >= 900) != (width >= 900))
            ++expected;
        check(v, width, expected);
        previous = width;
        assert(GetFocus() == editor);
        expect_text(editor, L"a\r\nb");
    }
    edit_text(editor, L"draft");

    // Viewport visibility does not affect which form fields are submitted.
    expected += band(700) != band(previous);
    check(v, 700, expected);
    SetFocus(editor);
    key('J', TRUE);
    check(v, 700, expected);
    assert(GetFocus() == editor);
    // The hidden refused draft blocks its form's submission, never sending the
    // last saved note, while the choice outside that submission still works.
    assert(!command_target(v, 3) && v->draft_count == 1);
    int blocked = submitted;
    SendMessageW(command_target(v, 4), BM_CLICK, 0, 0);
    assert(submitted == blocked && warnings == 1 && wcsstr(warning, L"hidden field"));
    assert(projections == expected);
    HWND option = command_target(v, 5);
    SetFocus(option);
    key('J', TRUE);
    compact = TRUE;
    check(v, 700, ++expected);
    assert(command_target(v, 5) == option && GetFocus() == option);
    assert(warnings == 1 && v->draft_count == 1);
    SendMessageW(command_target(v, 6), BM_CLICK, 0, 0);
    assert(burin_ui_command_get(1, 0) == 1 && submitted == blocked && warnings == 1);
    key(VK_ESCAPE, FALSE);
    assert(burin_ui_command_get(1, 0) == 0 && GetFocus() == command_target(v, 6));
    // The returning editor shows the draft again and its visible refusal
    // blocks every action until the text is corrected.
    check(v, 900, ++expected);
    inspector = command_target(v, 3);
    expect_text(inspector, L"note\r\nlocal");
    assert(current_item(v, inspector)->dirty && !v->draft_count && !strcmp(note_value, "note"));
    SendMessageW(command_target(v, 4), BM_CLICK, 0, 0);
    assert(submitted == blocked && warnings == 2 && GetFocus() == inspector);
    assert(wcsstr(warning, L"Could not save the field"));
    edit_text(inspector, L"note");
    assert(!current_item(v, inspector)->dirty);
    check(v, 700, ++expected);
    assert(!v->draft_count && warnings == 2);
    option = command_target(v, 5);
    submit(v, "workspace=main&compact=yes&draft=draft&note=note&action=save");
    HWND stale = option;
    int stale_id = GetDlgCtrlID(stale);
    check(v, 900, ++expected);
    // A retired control's notification never reaches whatever now owns its slot.
    assert(!IsWindow(stale) && !command_target(v, 5));
    int saved = submitted;
    SendMessageW(h, WM_COMMAND, MAKEWPARAM(stale_id, BN_CLICKED), (LPARAM)stale);
    assert(submitted == saved && burin_ui_command_get(1, 0) == 0);
    // A binding to a hidden control dispatches nothing, even from the palette button.
    SetFocus(command_target(v, 6));
    key('J', TRUE);
    assert(burin_ui_activate(5) == -1 && burin_ui_command_get(1, 0) == 0);
    assert(GetFocus() == command_target(v, 6) && submitted == saved);
    check(v, 950, expected);
    submit(v, "workspace=main&compact=yes&draft=draft&note=note&action=save");
    // BM_CLICK presses the native button, which takes focus like a real click.
    assert(GetFocus() == command_target(v, 4));
    // A focused palette button keeps its control and focus across a reflow.
    HWND palette = command_target(v, 6);
    SetFocus(palette);
    check(v, 599, ++expected);
    assert(command_target(v, 6) == palette && GetFocus() == palette);
    key('J', TRUE);
    assert(burin_ui_command_get(1, 0) == 0 && GetFocus() == command_target(v, 6));
    // Paging from the palette button scrolls at most; it never activates.
    for (int i = 0; i < 2; ++i) {
        key(i ? VK_HOME : VK_NEXT, FALSE);
        assert(v->offset >= 0 && v->offset <= max(0, v->items->height - v->height));
        assert(GetFocus() == command_target(v, 6) && burin_ui_command_get(1, 0) == 0);
    }
    assert(v->offset == 0);
    submit(v, "workspace=main&compact=yes&draft=draft&note=note&action=save");
    check(v, 600, ++expected);
    submit(v, "workspace=main&compact=yes&draft=draft&note=note&action=save");

    check_clipped_anchor(v);
    // The palette button opens commands without submitting and is the opener.
    int before = submitted;
    SendMessageW(command_target(v, 6), BM_CLICK, 0, 0);
    assert(submitted == before && burin_ui_command_get(1, 0) == 1);
    assert(burin_ui_command_get(9, 0) == 6 && GetFocus() == v->commands.widget[Query]);
    check(v, 900, ++expected);
    check(v, 600, ++expected);
    key(VK_ESCAPE, FALSE);
    assert(burin_ui_command_get(1, 0) == 0 && GetFocus() == command_target(v, 6));
    assert(submitted == before);

    // A hidden opener restores to its reacquired control, else the view root.
    for (int pass = 0; pass < 2; ++pass) {
        HWND opener = command_target(v, 5);
        assert(opener);
        SetFocus(opener);
        key('D', TRUE);
        assert(burin_ui_command_get(1, 0) == 2 && burin_ui_command_get(9, 0) == 5);
        check(v, 900, ++expected);
        assert(!IsWindow(opener) && !burin_ui_command_get(9, 0));
        if (pass) check(v, 600, ++expected);
        key(VK_ESCAPE, FALSE);
        assert(burin_ui_command_get(1, 0) == 0 && submitted == before);
        assert(GetFocus() == (pass ? command_target(v, 5) : h));
        if (!pass) check(v, 600, ++expected);
    }

    // The anchored popover tracks the option's availability across bands.
    SetFocus(command_target(v, 6));
    key('D', TRUE);
    assert(burin_ui_command_get(1, 0) == 2 && burin_ui_command_get(7, 0) == 2);
    assert(burin_ui_command_get(9, 0) == 6);
    assert(GetFocus() == v->commands.widget[Results]);
    int widths[] = {899, 599, 900, 600};
    for (unsigned i = 0; i < sizeof widths / sizeof *widths; ++i) {
        expected += band(widths[i]) != band(i ? widths[i - 1] : 600);
        check(v, widths[i], expected);
        assert(burin_ui_command_get(1, 0) == 2);
        assert(!!burin_ui_command_get(4, 0) == (band(widths[i]) == 1));
        if (band(widths[i]) != 1) {
            key(VK_RETURN, FALSE);
            assert(burin_ui_command_get(1, 0) == 2);
            check(v, widths[i], expected);
        }
    }
    key(VK_RETURN, FALSE);
    compact = FALSE;
    check(v, 600, ++expected);
    assert(burin_ui_command_get(1, 0) == 0 && GetFocus() == command_target(v, 6));
    expect_text(editor, L"draft");

    // An allocation failure keeps the old view and its unsaved editor rather
    // than lose the draft. The field the model now hides cannot save it.
    check(v, 900, ++expected);
    HWND inspector_draft = command_target(v, 3);
    // Replacing a selection reports an empty text before the replacement.
    // Only the outcome reaches the model: a refused draft keeps the saved
    // note, Undo commits the note again and a real clear still commits.
    edit_text(inspector_draft, L"note\r\nkept");
    assert(current_item(v, inspector_draft)->dirty);
    assert(SendMessageW(inspector_draft, WM_UNDO, 0, 0));
    expect_text(inspector_draft, L"note");
    assert(!current_item(v, inspector_draft)->dirty);
    edit_text(inspector_draft, L"note\r\nkept");
    assert(current_item(v, inspector_draft)->dirty);
    assert(update_view(v, TRUE));
    check(v, 900, ++expected);
    assert(command_target(v, 3) == inspector_draft && !strcmp(note_value, "note"));
    SendMessageW(inspector_draft, EM_SETSEL, 0, -1);
    SendMessageW(inspector_draft, EM_REPLACESEL, TRUE, (LPARAM)L"");
    assert(!GetWindowTextLengthW(inspector_draft) && !current_item(v, inspector_draft)->dirty);
    assert(update_view(v, TRUE));
    check(v, 900, ++expected);
    assert(command_target(v, 3) == inspector_draft && !note_value[0]);
    edit_text(inspector_draft, L"note");
    assert(!current_item(v, inspector_draft)->dirty && !v->editing && !v->changed);
    // Typing over a selection commits only its outcome too.
    SendMessageW(inspector_draft, EM_SETSEL, 0, -1);
    SendMessageW(inspector_draft, WM_CHAR, VK_RETURN, 0x001C0001);
    expect_text(inspector_draft, L"\r\n");
    assert(current_item(v, inspector_draft)->dirty && !v->editing && !v->changed);
    assert(update_view(v, TRUE));
    check(v, 900, ++expected);
    assert(command_target(v, 3) == inspector_draft && !strcmp(note_value, "note"));
    // Composition saves nothing until it ends, then commits its outcome once,
    // keeping the saved note when refused and replacing it when accepted.
    SendMessageW(inspector_draft, WM_IME_STARTCOMPOSITION, 0, 0);
    edit_text(inspector_draft, L"note\r\nime");
    assert(current_item(v, inspector_draft)->composing && current_item(v, inspector_draft)->dirty);
    SendMessageW(inspector_draft, WM_IME_ENDCOMPOSITION, 0, 0);
    assert(!current_item(v, inspector_draft)->composing && current_item(v, inspector_draft)->dirty);
    assert(!v->editing && !v->changed);
    assert(update_view(v, TRUE));
    check(v, 900, ++expected);
    assert(command_target(v, 3) == inspector_draft && !strcmp(note_value, "note"));
    SendMessageW(inspector_draft, WM_IME_STARTCOMPOSITION, 0, 0);
    edit_text(inspector_draft, L"memo");
    assert(current_item(v, inspector_draft)->composing && current_item(v, inspector_draft)->dirty);
    // The composition ends during a projection and commits to the surviving editor.
    end_while_measuring = inspector_draft;
    assert(update_view(v, TRUE));
    check(v, 900, ++expected);
    assert(!end_while_measuring && command_target(v, 3) == inspector_draft && !v->ended);
    assert(!current_item(v, inspector_draft)->composing && !current_item(v, inspector_draft)->dirty);
    assert(update_view(v, TRUE));
    check(v, 900, ++expected);
    assert(command_target(v, 3) == inspector_draft && !strcmp(note_value, "memo"));
    edit_text(inspector_draft, L"note");
    assert(update_view(v, TRUE));
    check(v, 900, ++expected);
    assert(!strcmp(note_value, "note") && !v->editing && !v->changed);
    // A breakpoint never tears down a composing editor. Its caret and draft
    // stay, and only the latest width is offered once composition ends,
    // after a refused final save too. Crossing back rebuilds nothing.
    float offered = burin_ui_viewport_width();
    SetFocus(inspector_draft);
    SendMessageW(inspector_draft, WM_IME_STARTCOMPOSITION, 0, 0);
    edit_text(inspector_draft, L"note\r\nime");
    DWORD start = 0, end = 0;
    SendMessageW(inspector_draft, EM_GETSEL, (WPARAM)&start, (LPARAM)&end);
    resize(v, 600);
    resize(v, 950);
    assert(projections == expected && current_item(v, inspector_draft)->composing && v->deferred);
    assert(burin_ui_viewport_width() == offered && GetFocus() == inspector_draft);
    DWORD after_start = 1, after_end = 1;
    SendMessageW(inspector_draft, EM_GETSEL, (WPARAM)&after_start, (LPARAM)&after_end);
    assert(after_start == start && after_end == end);
    expect_text(inspector_draft, L"note\r\nime");
    SendMessageW(inspector_draft, WM_IME_ENDCOMPOSITION, 0, 0);
    assert(!current_item(v, inspector_draft)->composing && current_item(v, inspector_draft)->dirty);
    assert(v->retry && projections == expected);
    pump();
    assert(!v->retry && !v->deferred && projections == expected);
    assert(burin_ui_viewport_width() != offered && command_target(v, 3) == inspector_draft);
    SendMessageW(inspector_draft, WM_IME_STARTCOMPOSITION, 0, 0);
    resize(v, 600);
    assert(projections == expected && IsWindow(inspector_draft) && v->deferred);
    SendMessageW(inspector_draft, WM_IME_ENDCOMPOSITION, 0, 0);
    pump();
    check(v, 600, ++expected);
    assert(!IsWindow(inspector_draft) && v->draft_count == 1 && !v->deferred && !v->retry);
    check(v, 900, ++expected);
    inspector_draft = command_target(v, 3);
    expect_text(inspector_draft, L"note\r\nime");
    assert(current_item(v, inspector_draft)->dirty && !v->draft_count && !strcmp(note_value, "note"));
    edit_text(inspector_draft, L"note\r\nkept");
    assert(current_item(v, inspector_draft)->dirty);
    fail_realloc = TRUE;
    resize(v, 600);
    assert(projections == expected && warnings == 3 && wcsstr(warning, L"unsaved text"));
    assert(current_item(v, inspector_draft)->dirty && !v->draft_count && v->stale);
    expect_text(inspector_draft, L"note\r\nkept");
    int sent = submitted;
    SendMessageW(command_target(v, 4), BM_CLICK, 0, 0);
    assert(submitted == sent && warnings == 4 && GetFocus() == inspector_draft);
    // The model already has the new width, so an ordinary layout in the same
    // band retries once, without another warning, and keeps the live editor.
    unsigned failures = failed_reallocs;
    resize(v, 650);
    assert(failed_reallocs == failures + 1 && projections == expected && warnings == 4 && v->stale);
    assert(current_item(v, inspector_draft)->dirty);
    expect_text(inspector_draft, L"note\r\nkept");
    // A composing editor is never remounted by a retry.
    SendMessageW(inspector_draft, WM_IME_STARTCOMPOSITION, 0, 0);
    resize(v, 640);
    assert(failed_reallocs == failures + 1 && projections == expected && v->stale);
    SendMessageW(inspector_draft, WM_IME_ENDCOMPOSITION, 0, 0);
    assert(!current_item(v, inspector_draft)->composing && current_item(v, inspector_draft)->dirty);
    assert(warnings == 4 && !v->ended);
    // Once memory is available the next ordinary layout projects and keeps the draft.
    fail_realloc = FALSE;
    resize(v, 620);
    check(v, 620, ++expected);
    assert(!v->stale && failed_reallocs == failures + 1);
    assert(!IsWindow(inspector_draft) && v->draft_count == 1);
    // A link to the same page keeps the dormant refusal.
    SendMessageW(command_target(v, 1), BM_CLICK, 0, 0);
    check(v, 620, ++expected);
    assert(v->draft_count == 1 && warnings == 4 && submitted == sent);

    // A failed projection keeps the draft for a retry on the same page. An
    // ordinary resize in the same band retries without another warning and
    // recovers without a forced rebuild.
    failing = TRUE;
    resize(v, 900);
    assert(projections == ++expected && !v->count && warnings == 5 && v->draft_count == 1 && v->stale);
    resize(v, 920);
    assert(projections == ++expected && !v->count && warnings == 5 && v->stale);
    failing = FALSE;
    resize(v, 940);
    check(v, 940, ++expected);
    assert(!v->stale);
    inspector_draft = command_target(v, 3);
    expect_text(inspector_draft, L"note\r\nkept");
    assert(current_item(v, inspector_draft)->dirty && !v->draft_count);

    // After a failure, another page never receives the draft, even in a
    // secure field with the same ID. That field shows only its own value,
    // while the model keeps the last accepted note.
    check(v, 600, ++expected);
    assert(v->draft_count == 1);
    failing = TRUE;
    resize(v, 900);
    assert(projections == ++expected && !v->count && warnings == 6 && v->draft_count == 1);
    failing = FALSE;
    elsewhere = secure = TRUE;
    other_value = "pin";
    assert(update_view(v, TRUE));
    check(v, 900, ++expected);
    assert(!strcmp(note_value, "note"));
    HWND secret = command_target(v, 3);
    assert(GetWindowLongW(secret, GWL_STYLE) & ES_PASSWORD);
    expect_text(secret, L"pin");
    assert(!current_item(v, secret)->dirty && !v->draft_count && !v->draft_page);
    // The draft does not come back on its own page either.
    elsewhere = secure = FALSE;
    other_value = NULL;
    assert(update_view(v, TRUE));
    check(v, 900, ++expected);
    HWND shared = command_target(v, 3);
    assert(shared != secret && !(GetWindowLongW(shared, GWL_STYLE) & ES_PASSWORD));
    expect_text(shared, L"note");
    assert(!current_item(v, shared)->dirty && !v->draft_count);

    // A plain field shared across pages keeps its control and refused draft.
    append_text(shared, L"\r\nshared", L"note\r\nshared");
    assert(current_item(v, shared)->dirty);
    elsewhere = TRUE;
    assert(update_view(v, TRUE));
    check(v, 900, ++expected);
    assert(command_target(v, 3) == shared && current_item(v, shared)->dirty);
    expect_text(shared, L"note\r\nshared");
    edit_text(shared, L"note");
    assert(!current_item(v, shared)->dirty && !v->draft_count);
    // Password mode never crosses a page boundary, even with an equal value.
    elsewhere = FALSE;
    secure = TRUE;
    assert(update_view(v, TRUE));
    check(v, 900, ++expected);
    secret = command_target(v, 3);
    assert(secret != shared && (GetWindowLongW(secret, GWL_STYLE) & ES_PASSWORD));
    expect_text(secret, L"note");
    // A refused secure draft never follows navigation.
    append_text(secret, L"\xD800", L"note\xD800");
    assert(current_item(v, secret)->dirty);
    elsewhere = TRUE;
    assert(update_view(v, TRUE));
    check(v, 900, ++expected);
    HWND fresh = command_target(v, 3);
    assert(fresh != secret && !IsWindow(secret) && (GetWindowLongW(fresh, GWL_STYLE) & ES_PASSWORD));
    expect_text(fresh, L"note");
    assert(!current_item(v, fresh)->dirty && !v->draft_count && !v->draft_page);
    elsewhere = secure = FALSE;
    assert(update_view(v, TRUE));
    check(v, 900, ++expected);
    assert(command_target(v, 3) != fresh && !(GetWindowLongW(command_target(v, 3), GWL_STYLE) & ES_PASSWORD));
    expect_text(command_target(v, 3), L"note");
    assert(!current_item(v, command_target(v, 3))->dirty && !v->draft_count);
    sent = submitted;
    submit(v, "workspace=main&draft=draft&note=note&action=save");
    assert(submitted == sent + 1 && warnings == 6);
    assert(!v->editing && !v->changed);
    DestroyWindow(parent);
    assert(SetThreadDpiAwarenessContext(prior) && warnings == 6);
    printf("Win32 visibility passed (%u projections, %u DPI)\n", projections, dpi);
    return 0;
}
