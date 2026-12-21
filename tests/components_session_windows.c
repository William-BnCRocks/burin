// Link with the components archive built from examples/tasks.zig.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "%s:%d: %s failed\n", __FILE__, __LINE__, #expr); \
    exit(1); \
} } while (0)

static HWND view;
static int warnings;

static int validation(HWND owner, LPCWSTR message, LPCWSTR title, UINT flags) {
    (void)title;
    (void)flags;
    CHECK(owner == view && !wcscmp(message, L"Complete all required fields."));
    CHECK(++warnings == 1);
    return IDOK;
}

#define MessageBoxW validation
#include "../hosts/windows/burin_components.c"
#undef MessageBoxW

static void unexpected_effect(void *context, int action, const char *path, const char *body) {
    (void)context;
    (void)path;
    (void)body;
    fprintf(stderr, "%s:%d: unexpected external action %d\n", __FILE__, __LINE__, action);
    exit(1);
}

// Editors start with the add field. Repeated button captions start at the first task.
static HWND nth(LPCWSTR kind, LPCWSTR caption, unsigned index) {
    HWND h = NULL;
    while ((h = FindWindowExW(view, h, kind, caption))) {
        if (index-- == 0) return h;
    }
    return NULL;
}

#define editor(index) nth(L"EDIT", NULL, index)
#define button(caption, index) nth(L"BUTTON", caption, index)

static int click_button(LPCWSTR caption, unsigned index) {
    HWND h = button(caption, index);
    if (!h || !IsWindowEnabled(h)) return 0;
    SendMessageW(h, BM_CLICK, 0, 0);
    return 1;
}
#define click(caption, index) CHECK(click_button(caption, index))

static void replace(unsigned index, LPCWSTR text) {
    HWND h = editor(index);
    CHECK(h && SetWindowTextW(h, text));
    // Multiline edits skip EN_CHANGE on WM_SETTEXT.
    SendMessageW(view, WM_COMMAND, MAKEWPARAM(GetDlgCtrlID(h), EN_CHANGE), (LPARAM)h);
}

static int matches(unsigned index, LPCWSTR expected) {
    HWND h = editor(index);
    WCHAR text[64] = {0};
    return h && GetWindowTextW(h, text, 64) == (int)wcslen(expected) && !wcscmp(text, expected);
}

int main(void) {
    burin_ui_reset();
    HWND parent = CreateWindowW(L"STATIC", L"", WS_POPUP | WS_VISIBLE, 0, 0,
        720, 1000, NULL, NULL, GetModuleHandleW(NULL), NULL);
    CHECK(parent);
    view = burin_components_create(parent, unexpected_effect, NULL);
    CHECK(view);

    replace(1, L"Unfinished draft");
    click(L"Add", 0);
    CHECK(warnings == 1 && !editor(3));
    CHECK(matches(1, L"Unfinished draft"));

    replace(0, L"New task");
    click(L"Add", 0);
    CHECK(matches(0, L"") && matches(3, L"New task"));
    replace(3, L"  Hang the map  ");
    click(L"Save", 2);
    CHECK(matches(3, L"Hang the map"));
    click(L"Up", 2);
    CHECK(matches(2, L"Hang the map") && matches(3, L"Frame the map"));
    CHECK(matches(1, L"Unfinished draft"));

    click(L"Finish", 1);
    click(L"Open", 0);
    CHECK(matches(1, L"Unfinished draft") && matches(2, L"Frame the map") && !editor(3));
    click(L"Done", 0);
    CHECK(matches(1, L"Hang the map") && !editor(2));
    click(L"All", 0);
    CHECK(matches(1, L"Unfinished draft") && matches(2, L"Hang the map"));

    replace(2, L"Discard on removal");
    click(L"Remove", 1);
    CHECK(matches(2, L"Frame the map") && !editor(3));
    click(L"Restore", 0);
    CHECK(!button(L"Restore", 0) && matches(3, L"Hang the map"));

    click(L"Help", 0);
    CHECK(!editor(0) && FindWindowExW(view, NULL, L"STATIC", L"Task help"));
    click(L"Back to tasks", 0);
    CHECK(!button(L"Back to tasks", 0));
    CHECK(matches(1, L"Unfinished draft") && matches(3, L"Hang the map"));
    CHECK(DestroyWindow(parent));
    return 0;
}
