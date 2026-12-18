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
    // Inactive command targets resolve to the launcher, never a stale control.
    HWND launcher = v->commands.widget[Launcher];
    assert(launcher);
    assert((command_target(v, 1) != launcher) == (width >= 600));
    assert((command_target(v, 3) != launcher) == (width >= 900));
    assert(command_target(v, 4) != launcher);
    HWND option = command_target(v, 5);
    assert((option != launcher) == (band(width) == 1));
    if (band(width) == 1) {
        WCHAR label[32];
        assert(GetWindowTextW(option, label, 32) &&
               !wcscmp(label, compact ? L"Compact: [x]" : L"Compact: [ ]"));
    }
    // The hidden workspace entry is metadata only and never becomes a control.
    unsigned controls = 0;
    for (unsigned i = 0; i < v->count; ++i) controls += v->items[i].control != NULL;
    assert(controls == 2u + 2u * (width >= 600));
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
    SetFocus(command_target(v, 3));
    check(v, 599, 7);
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
    HWND launcher = v->commands.widget[Launcher];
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
    check(v, 900, ++expected);
    SetFocus(launcher);
    key('J', TRUE);
    assert(burin_ui_activate(5) == -1);
    check(v, 950, expected);
    submit(v, "workspace=main&compact=yes&draft=draft&note=note&action=save");
    check(v, 599, ++expected);
    key('J', TRUE);
    submit(v, "workspace=main&compact=yes&draft=draft&note=note&action=save");
    check(v, 600, ++expected);
    submit(v, "workspace=main&compact=yes&draft=draft&note=note&action=save");

    // The anchored popover tracks the option's availability across bands.
    SetFocus(launcher);
    key('D', TRUE);
    assert(burin_ui_command_get(1, 0) == 2 && burin_ui_command_get(7, 0) == 2);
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
    assert(burin_ui_command_get(1, 0) == 0 && GetFocus() == launcher);
    expect_text(editor, L"draft");
    DestroyWindow(parent);
    assert(SetThreadDpiAwarenessContext(prior));
    printf("Win32 visibility passed (%u projections, %u DPI)\n", projections, dpi);
    return 0;
}
