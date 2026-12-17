#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <string.h>
#include <stdio.h>
#include "burin_components.h"
typedef void (*Effect)(void *, int, const char *, const char *);
HWND burin_components_create(HWND, Effect, void *);
static int success, submissions;
static void effect(void *context, int kind, const char *path, const char *body) {
    (void)context;
    ++submissions;
    success = kind == 3 && !strcmp(path, "/messages") && !strcmp(body, "body=Green+%26+gold&intent=send");
}
int main(void) {
    HWND parent = CreateWindowW(L"STATIC", L"", WS_OVERLAPPEDWINDOW, 0, 0, 640, 800, NULL, NULL, GetModuleHandleW(NULL), NULL);
    if (!parent) return 1;
    HWND view = burin_components_create(parent, effect, NULL);
    if (!view) return 2;
    MoveWindow(view, 0, 0, 480, 760, TRUE);
    HWND edit = FindWindowExW(view, NULL, L"EDIT", NULL);
    if (!edit || !SetPropW(edit, L"OriginalEditor", (HANDLE)1)) return 3;
    SendMessageW(edit, EM_REPLACESEL, TRUE, (LPARAM)L"Blue & gold");
    SetFocus(edit);
    if (GetFocus() != edit) return 8;
    SendMessageW(edit, EM_SETSEL, 2, 8);
    for (int i = 0; i < 3; ++i) {
        HWND nav = FindWindowExW(view, NULL, L"BUTTON", i % 2 ? L"Inbox" : L"Sent");
        HWND retired = FindWindowExW(view, NULL, L"BUTTON", L"Send");
        if (!nav || !retired) return 9;
        int retired_id = GetDlgCtrlID(retired);
        SendMessageW(nav, BM_CLICK, 0, 0);
        // Check a page-specific label so a no-op navigation cannot pass.
        if (!FindWindowExW(view, NULL, L"STATIC", i % 2 ? L"Inbox" : L"Sent")) return 10;
        if (FindWindowExW(view, NULL, L"EDIT", NULL) != edit ||
            !GetPropW(edit, L"OriginalEditor") || GetFocus() != edit) return 11;
        DWORD start, end;
        SendMessageW(edit, EM_GETSEL, (WPARAM)&start, (LPARAM)&end);
        if (start != 2 || end != 8) return 12;
        WCHAR draft[32];
        if (!GetWindowTextW(edit, draft, 32) || lstrcmpW(draft, L"Blue & gold")) return 7;
        SendMessageW(view, WM_COMMAND, MAKEWPARAM(retired_id, BN_CLICKED), (LPARAM)retired);
        HWND current = FindWindowExW(view, NULL, L"BUTTON", L"Send");
        if (!current || GetDlgCtrlID(current) == retired_id) return 13;
        SendMessageW(view, WM_COMMAND, MAKEWPARAM(retired_id, BN_CLICKED), (LPARAM)current);
        if (submissions) return 14;
    }
    RemovePropW(edit, L"OriginalEditor");
    // A further edit must reach the new model through the retained control.
    SendMessageW(edit, EM_SETSEL, 0, 4);
    SendMessageW(edit, EM_REPLACESEL, TRUE, (LPARAM)L"Green");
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
    // A clean editor must yield to an externally committed model change.
    const char replacement[] = "New\nmessage";
    if (!burin_ui_edit(4, replacement, sizeof replacement - 1)) return 15;
    HWND inbox = FindWindowExW(view, NULL, L"BUTTON", L"Inbox");
    if (!inbox) return 16;
    SendMessageW(inbox, BM_CLICK, 0, 0);
    HWND updated = FindWindowExW(view, NULL, L"EDIT", NULL);
    WCHAR value[32];
    if (!updated || !GetWindowTextW(updated, value, 32) || lstrcmpW(value, L"New\r\nmessage")) return 17;
    // The projected CRLF value still matches Zig's LF on the next navigation.
    HWND sent = FindWindowExW(view, NULL, L"BUTTON", L"Sent");
    if (!sent) return 18;
    SendMessageW(updated, EM_SETSEL, 5, 12);
    SendMessageW(sent, BM_CLICK, 0, 0);
    DWORD start, end;
    if (FindWindowExW(view, NULL, L"EDIT", NULL) != updated) return 19;
    SendMessageW(updated, EM_GETSEL, (WPARAM)&start, (LPARAM)&end);
    if (start != 5 || end != 12) return 20;
    DestroyWindow(parent);
    if (!success || submissions != 1) return 5;
    puts("Win32 component edit, navigation and submission passed");
    return 0;
}
