// Link with the tests/components_choices.zig component archive, user32 and gdi32.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#undef NDEBUG
#include <assert.h>
#include <string.h>
#include "burin_components.h"

static unsigned edits, submissions;
static BOOL reject;
static int select_option(uint32_t id, uint32_t index) {
    ++edits;
    return !reject && burin_ui_select(id, index);
}

#define burin_ui_select select_option
#include "../hosts/windows/burin_components.c"
#undef burin_ui_select

static void effect(void *context, int action, const char *path, const char *body) {
    assert(context == &submissions && action == 3 && !strcmp(path, "/save"));
    assert(!strcmp(body, "sort=a%26b&note=draft&action=save"));
    ++submissions;
}

static void notify(HWND view, HWND combo, int id) {
    SendMessageW(view, WM_COMMAND, MAKEWPARAM(id, CBN_SELCHANGE), (LPARAM)combo);
}

static void caption(HWND h, LPCWSTR expected) {
    WCHAR text[32];
    assert(GetWindowTextW(h, text, 32) && !wcscmp(text, expected));
}

int main(void) {
    const char bytes[] = {'a', (char)0xff};
    WCHAR *bounded = choice_text(bytes, 1);
    assert(bounded && !wcscmp(bounded, L"a"));
    free(bounded);
    assert(!choice_text(bytes, sizeof bytes) && !choice_text(NULL, 1));
    HWND parent = CreateWindowW(L"STATIC", L"", WS_POPUP | WS_VISIBLE, 0, 0,
        480, 600, NULL, NULL, GetModuleHandleW(NULL), NULL);
    assert(parent);
    HWND h = burin_components_create(parent, effect, &submissions);
    assert(h);
    View *v = (View *)GetWindowLongPtrW(h, GWLP_USERDATA);
    HWND check = command_target(v, 1), combo = command_target(v, 2);
    HWND empty = command_target(v, 3), note = command_target(v, 4);
    assert(check && combo && empty && note);
    caption(check, L"\u732b: [ ]");
    assert(SendMessageW(check, BM_GETCHECK, 0, 0) == BST_CHECKED);
    assert((GetWindowLongW(combo, GWL_STYLE) & CBS_DROPDOWNLIST) == CBS_DROPDOWNLIST);
    caption(current_item(v, combo)->label, L"Sort: \u03b1");
    assert(SendMessageW(combo, CB_GETCOUNT, 0, 0) == 2);
    assert(SendMessageW(combo, CB_GETCURSEL, 0, 0) == 1);
    WCHAR option[32];
    assert(SendMessageW(combo, CB_GETLBTEXTLEN, 0, 0) == 4);
    assert(SendMessageW(combo, CB_GETLBTEXT, 0, (LPARAM)option) == 4);
    assert(!wcscmp(option, L"A: \u732b"));
    assert(!IsWindowEnabled(empty) && SendMessageW(empty, CB_GETCOUNT, 0, 0) == 0);
    assert(GetNextDlgTabItem(h, check, FALSE) == combo);
    assert(GetNextDlgTabItem(h, combo, FALSE) == note);
    assert(SetWindowTextW(note, L"draft"));
    SendMessageW(check, BM_CLICK, 0, 0);
    assert(command_target(v, 1) == check && !SendMessageW(check, BM_GETCHECK, 0, 0));
    assert(command_target(v, 2) == combo && !edits);
    int id = GetDlgCtrlID(combo);
    notify(h, empty, GetDlgCtrlID(empty));
    SendMessageW(combo, CB_SETCURSEL, (WPARAM)-1, 0);
    notify(h, combo, id);
    assert(!edits && SendMessageW(combo, CB_GETCURSEL, 0, 0) == 1);
    reject = TRUE;
    assert(SendMessageW(combo, CB_SETCURSEL, 0, 0) == 0);
    notify(h, combo, id + 1);
    assert(!edits);
    notify(h, combo, id);
    assert(edits == 1 && SendMessageW(combo, CB_GETCURSEL, 0, 0) == 1);
    reject = FALSE;
    SetFocus(combo);
    SendMessageW(combo, WM_KEYDOWN, VK_UP, 0);
    assert(edits == 2 && SendMessageW(combo, CB_GETCURSEL, 0, 0) == 0);
    assert(MoveWindow(h, 0, 0, px(v, 760), px(v, 600), TRUE));
    assert(command_target(v, 2) == combo && GetFocus() == combo && edits == 2);
    assert(SendMessageW(combo, CB_GETCURSEL, 0, 0) == 0);
    caption(command_target(v, 4), L"draft");
    SendMessageW(command_target(v, 5), BM_CLICK, 0, 0);
    assert(submissions == 1);
    SendMessageW(command_target(v, 6), BM_CLICK, 0, 0);
    assert(!IsWindow(combo));
    notify(h, combo, id);
    assert(edits == 2 && submissions == 1);
    assert(DestroyWindow(parent));
    return 0;
}
