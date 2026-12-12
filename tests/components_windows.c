#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <string.h>
#include <stdio.h>
typedef void (*Effect)(void *, int, const char *, const char *);
HWND burin_components_create(HWND, Effect, void *);
static int success;
static void effect(void *context, int kind, const char *path, const char *body) {
    (void)context;
    success = kind == 3 && !strcmp(path, "/messages") && !strcmp(body, "body=Blue+%26+gold&intent=send");
}
int main(void) {
    HWND parent = CreateWindowW(L"STATIC", L"", WS_OVERLAPPEDWINDOW, 0, 0, 640, 800, NULL, NULL, GetModuleHandleW(NULL), NULL);
    if (!parent) return 1;
    HWND view = burin_components_create(parent, effect, NULL);
    if (!view) return 2;
    MoveWindow(view, 0, 0, 480, 760, TRUE);
    HWND edit = FindWindowExW(view, NULL, L"EDIT", NULL);
    HWND sent = FindWindowExW(view, NULL, L"BUTTON", L"Sent");
    if (!edit || !sent) return 3;
    SendMessageW(edit, EM_REPLACESEL, TRUE, (LPARAM)L"Blue & gold");
    SendMessageW(sent, BM_CLICK, 0, 0);
    edit = FindWindowExW(view, NULL, L"EDIT", NULL);
    WCHAR draft[32];
    if (!edit || !GetWindowTextW(edit, draft, 32) || lstrcmpW(draft, L"Blue & gold")) return 7;
    HWND send = FindWindowExW(view, NULL, L"BUTTON", L"Send");
    if (!send) return 4;
    // Sample actual owner-drawn pixels away from text and the rounded edge.
    HDC screen = GetDC(view);
    HDC dc = CreateCompatibleDC(screen);
    HBITMAP bitmap = CreateCompatibleBitmap(screen, 240, 80);
    HGDIOBJ old = SelectObject(dc, bitmap);
    DRAWITEMSTRUCT draw = {0};
    draw.hwndItem = send;
    draw.hDC = dc;
    SetRect(&draw.rcItem, 0, 0, 240, 80);
    SendMessageW(view, WM_DRAWITEM, 0, (LPARAM)&draw);
    COLORREF stamp = GetPixel(dc, 20, 40);
    SelectObject(dc, old);
    DeleteObject(bitmap);
    DeleteDC(dc);
    ReleaseDC(view, screen);
    if (stamp != RGB(20, 63, 63)) return 6;
    SendMessageW(send, BM_CLICK, 0, 0);
    DestroyWindow(parent);
    if (!success) return 5;
    puts("Win32 component edit, navigation and submission passed");
    return 0;
}
