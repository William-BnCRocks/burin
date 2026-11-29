// Thin native Win32 host shell for Burin linking `zig-out/lib/libburin.a`.
// Build on Windows (MSVC or zig cc):
//   zig cc -O2 -Iinclude hosts/windows/burin_win32.c zig-out/lib/libburin.a -lgdi32 -luser32 -o burin-win32.exe

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdlib.h>
#include "burin.h"

static BurinHandle *g_kernel = NULL;
static uint8_t *g_rgba = NULL;
static uint32_t g_w = 960;
static uint32_t g_h = 540;

static LRESULT CALLBACK burin_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC hdc = BeginPaint(hwnd, &ps);
            if (g_kernel && g_rgba) {
                burin_kernel_step(g_kernel, 16666666ULL);
                burin_kernel_rasterize_rgba(g_kernel, g_rgba, g_w, g_h);
                BITMAPINFO bmi = {0};
                bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
                bmi.bmiHeader.biWidth = (LONG)g_w;
                bmi.bmiHeader.biHeight = -(LONG)g_h; // top-down DIB
                bmi.bmiHeader.biPlanes = 1;
                bmi.bmiHeader.biBitCount = 32;
                bmi.bmiHeader.biCompression = BI_RGB;
                StretchDIBits(hdc, 0, 0, (int)g_w, (int)g_h, 0, 0, (int)g_w, (int)g_h,
                              g_rgba, &bmi, DIB_RGB_COLORS, SRCCOPY);
            }
            EndPaint(hwnd, &ps);
            return 0;
        }
        case WM_TIMER:
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        case WM_DESTROY:
            PostQuitMessage(0);
            return 0;
        default:
            return DefWindowProcW(hwnd, msg, wp, lp);
    }
}

int WINAPI WinMain(HINSTANCE hInst, HINSTANCE hPrev, LPSTR lpCmd, int nShow) {
    (void)hPrev;
    (void)lpCmd;

    g_kernel = burin_kernel_create(g_w, g_h);
    g_rgba = (uint8_t *)malloc((size_t)g_w * (size_t)g_h * 4);
    if (!g_kernel || !g_rgba) return 1;

    WNDCLASSW wc = {0};
    wc.lpfnWndProc = burin_wndproc;
    wc.hInstance = hInst;
    wc.lpszClassName = L"BurinWin32Host";
    RegisterClassW(&wc);

    HWND hwnd = CreateWindowExW(0, wc.lpszClassName, L"Burin Win32 Host",
                                WS_OVERLAPPEDWINDOW, CW_USEDEFAULT, CW_USEDEFAULT,
                                (int)g_w, (int)g_h, NULL, NULL, hInst, NULL);
    ShowWindow(hwnd, nShow);
    SetTimer(hwnd, 1, 16, NULL);

    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    burin_kernel_destroy(g_kernel);
    free(g_rgba);
    return 0;
}
