// Link this translation unit with the examples/visibility.zig archive, user32 and gdi32.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#undef NDEBUG
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "burin_components.h"

static unsigned projections;
static HWND mounted;
static const BurinElement *count_projection(uint32_t *count) {
    ++projections;
    if (mounted) SendMessageW(mounted, WM_SIZE, SIZE_RESTORED, 0);
    return burin_ui_elements(count);
}
#define burin_ui_elements count_projection
#include "../hosts/windows/burin_components.c"
#undef burin_ui_elements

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
        assert(GetWindowTextW(option, label, 32) &&
               !wcscmp(label, compact ? L"Compact: [x]" : L"Compact: [ ]"));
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
    RECT r, anchor;
    assert(it && GetWindowRect(button, &r));
    MapWindowPoints(NULL, v->window, (POINT *)&r, 2);
    RECT clip = it->clip;
    SetFocus(button);
    assert(GetFocus() == button);
    // Keep the button inside the client while a pane clips all but one row.
    it->clip.bottom = r.top + 1;
    move_clipped(button, r, it->clip);
    assert(command_anchor(v, 6, &anchor) && EqualRect(&anchor, &r));
    assert(command_anchor(v, 0, &anchor) && EqualRect(&anchor, &r));
    SetRectEmpty(&it->clip);
    move_clipped(button, r, it->clip);
    assert(IsWindowVisible(button) && GetFocus() == button);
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
    assert(!IsWindow(inspector));
    assert(!FindWindowExW(h, NULL, L"EDIT", L"note"));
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
    submit(v, "workspace=main&draft=draft&note=note&action=save");
    HWND option = command_target(v, 5);
    SetFocus(option);
    key('J', TRUE);
    compact = TRUE;
    check(v, 700, ++expected);
    assert(command_target(v, 5) == option && GetFocus() == option);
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
    DestroyWindow(parent);
    assert(SetThreadDpiAwarenessContext(prior));
    printf("Win32 visibility passed (%u projections, %u DPI)\n", projections, dpi);
    return 0;
}
