// Link this test with the choices archive, user32, gdi32, ole32, oleacc, oleaut32 and uuid.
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

// Simulate a wide projection that fits only the shorter "Last" label.
static int fit_width(float width) {
    BurinChoice choice;
    if (width >= 600 && burin_ui_choice(2, &choice) && choice.selected == 0) return 0;
    return burin_ui_set_viewport_width(width);
}

static unsigned saved_notes;
static BOOL original_label;
// The visible checkbox text changes when the same HWND is reused.
static int window_choice(uint32_t id, BurinChoice *out) {
    int found = burin_ui_choice(id, out);
    if (found && id == 1 && !original_label) {
        out->label = out->checked ? "R&D & tools" : "A&&B &";
        out->label_len = strlen(out->label);
    }
    return found;
}

static int observe_edit(uint32_t id, const char *text, uint32_t length) {
    assert(id == 4 && length == 5 && !memcmp(text, "draft", 5));
    int accepted = burin_ui_edit(id, text, length);
    if (accepted) ++saved_notes;
    return accepted;
}

#define burin_ui_set_viewport_width fit_width
#define burin_ui_edit observe_edit
#define burin_ui_select select_option
#define burin_ui_choice window_choice
#include "../hosts/windows/burin_components.c"
#undef burin_ui_choice
#undef burin_ui_select
#undef burin_ui_edit
#undef burin_ui_set_viewport_width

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

static void accessible_name(HWND h, LPCWSTR expected) {
    IAccessible *control = NULL;
    VARIANT self = {.vt = VT_I4};
    self.lVal = CHILDID_SELF;
    assert(SUCCEEDED(AccessibleObjectFromWindow(h, OBJID_CLIENT, &IID_IAccessible, (void **)&control)) && control);
    BSTR name = NULL;
    assert(SUCCEEDED(control->lpVtbl->get_accName(control, self, &name)));
    assert(name && !wcscmp(name, expected));
    SysFreeString(name);
    control->lpVtbl->Release(control);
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
    // The host must also have worked before the app initialized COM.
    assert(SUCCEEDED(CoInitializeEx(NULL, COINIT_APARTMENTTHREADED)));
    caption(check, L"R&&D && tools");
    accessible_name(check, L"R&D & tools");
    Item *box = current_item(v, check);
    assert(box && !wcscmp(box->text, L"R&D & tools"));
    HDC dc = CreateCompatibleDC(NULL);
    assert(dc);
    SetTextColor(dc, box->fg ^ 0xffffff);
    SetBkColor(dc, box->bg ^ 0xffffff);
    assert((HBRUSH)SendMessageW(h, WM_CTLCOLORBTN, (WPARAM)dc, (LPARAM)check) == box->brush);
    assert(GetTextColor(dc) == box->fg && GetBkColor(dc) == box->bg);
    assert(DeleteDC(dc));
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
    // WM_SETTEXT skips EN_CHANGE for multiline edits. Exercise the native
    // edit notification and check the save before any projection changes.
    SetFocus(note);
    assert(GetFocus() == note);
    SendMessageW(note, EM_REPLACESEL, TRUE, (LPARAM)L"draft");
    caption(note, L"draft");
    assert(saved_notes == 1 && "note edit did not reach the model");
    SendMessageW(note, EM_SETSEL, 1, 4);
    SendMessageW(check, BM_CLICK, 0, 0);
    assert(command_target(v, 1) == check && !SendMessageW(check, BM_GETCHECK, 0, 0));
    caption(check, L"A&&&&B &&");
    accessible_name(check, L"A&&B &");
    assert(!wcscmp(current_item(v, check)->text, L"A&&B &"));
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
    assert(command_target(v, 4) == note);
    caption(note, L"draft");
    assert(MoveWindow(h, 0, 0, px(v, 760), px(v, 600), TRUE));
    assert(v->refused && !v->retry && burin_ui_viewport_width() < 600);
    reject = TRUE;
    SendMessageW(combo, CB_SETCURSEL, 1, 0);
    notify(h, combo, id);
    assert(!v->retry && SendMessageW(combo, CB_GETCURSEL, 0, 0) == 0);
    reject = FALSE;
    SendMessageW(combo, CB_SETCURSEL, 1, 0);
    notify(h, combo, id);
    assert(v->retry && burin_ui_viewport_width() < 600 && IsWindow(empty));
    MSG retry;
    assert(PeekMessageW(&retry, h, RETRY_WIDTH, RETRY_WIDTH, PM_REMOVE));
    original_label = TRUE;
    DispatchMessageW(&retry);
    assert(!v->retry && !v->refused && burin_ui_viewport_width() >= 600);
    assert(command_target(v, 1) == check);
    caption(check, L"\u732b: [ ]");
    accessible_name(check, L"\u732b: [ ]");
    assert(command_target(v, 2) == combo && GetFocus() == combo && edits == 4);
    assert(SendMessageW(combo, CB_GETCURSEL, 0, 0) == 1);
    SendMessageW(combo, CB_SETCURSEL, 0, 0);
    notify(h, combo, id);
    assert(SendMessageW(combo, CB_GETCURSEL, 0, 0) == 0);
    assert(!command_target(v, 3) && !IsWindow(empty));
    // A noninteractive desktop can hide the whole top-level test window.
    // The host and retained editor must remain shown whenever its parent is.
    assert(command_target(v, 4) == note);
    assert(GetWindowLongW(note, GWL_STYLE) & WS_VISIBLE);
    assert(GetWindowLongW(h, GWL_STYLE) & WS_VISIBLE);
    assert(!!IsWindowVisible(note) == !!IsWindowVisible(parent));
    caption(command_target(v, 4), L"draft");
    DWORD start, end;
    SendMessageW(note, EM_GETSEL, (WPARAM)&start, (LPARAM)&end);
    assert(start == 1 && end == 4);
    SendMessageW(command_target(v, 5), BM_CLICK, 0, 0);
    assert(submissions == 1);
    SendMessageW(command_target(v, 6), BM_CLICK, 0, 0);
    assert(!IsWindow(combo));
    notify(h, combo, id);
    assert(edits == 5 && submissions == 1 && saved_notes == 1);
    assert(DestroyWindow(parent));
    CoUninitialize();
    return 0;
}
