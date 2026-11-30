// Thin native Win32 desktop host shell for Burin linking `zig-out/lib/libburin.a`.
// Supports per-pixel alpha / DWM blur-behind (DwmExtendFrameIntoClientArea + WCA_ACCENT_POLICY),
// premultiplied BGRA8 top-down DIB rendering, mouse move/buttons/wheel, keyboard + UTF-16 WM_CHAR,
// DPI scaling (WM_DPICHANGED), cursor shapes (WM_SETCURSOR), and Etch v1 wire input forwarding.
//
// Build on Windows (MSVC or zig cc):
//   zig cc -O2 -Iinclude hosts/windows/burin_win32.c zig-out/lib/libburin.a -lgdi32 -luser32 -ldwmapi -o burin-win32.exe

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <windowsx.h>
#include <dwmapi.h>
#include <stdlib.h>
#include <string.h>
#include "burin.h"

#ifndef WM_DPICHANGED
#define WM_DPICHANGED 0x02E0
#endif

typedef enum BurinWin32AccentState {
    BURIN_ACCENT_DISABLED                   = 0,
    BURIN_ACCENT_ENABLE_GRADIENT            = 1,
    BURIN_ACCENT_ENABLE_TRANSPARENTGRADIENT = 2,
    BURIN_ACCENT_ENABLE_BLURBEHIND          = 3,
    BURIN_ACCENT_ENABLE_ACRYLICBLURBEHIND   = 4,
    BURIN_ACCENT_ENABLE_HOSTBACKDROP        = 5
} BurinWin32AccentState;

typedef struct BurinAccentPolicy {
    uint32_t AccentState;
    uint32_t AccentFlags;
    uint32_t GradientColor; /* AABBGGRR */
    uint32_t AnimationId;
} BurinAccentPolicy;

typedef struct BurinWinCompAttrData {
    uint32_t Attribute; /* WCA_ACCENT_POLICY = 19 */
    void    *Data;
    size_t   SizeOfData;
} BurinWinCompAttrData;

typedef BOOL (WINAPI *PFN_SetWindowCompositionAttribute)(HWND, BurinWinCompAttrData *);

static BurinHandle *g_kernel = NULL;
static EtchHandle  *g_etch   = NULL;
static uint8_t     *g_bgra   = NULL;
static uint32_t     g_w      = 960;
static uint32_t     g_h      = 540;
static float        g_scale  = 1.0f;
static float        g_clear_alpha = 0.86f;
static uint32_t     g_seq    = 1;
static uint16_t     g_hi_surrogate = 0;
static HCURSOR      g_active_cursor = NULL;

static uint32_t burin_fnv1a32(const uint8_t *bytes) {
    uint32_t h = 2166136261U;
    for (size_t i = 0; i < 12; ++i) {
        h ^= bytes[i];
        h *= 16777619U;
    }
    for (size_t i = 16; i < 128; ++i) {
        h ^= bytes[i];
        h *= 16777619U;
    }
    return h;
}

static void burin_finalize_frame(BurinFrame *f, uint16_t opcode) {
    f->header.magic    = BURIN_ETCH_MAGIC;
    f->header.version  = BURIN_ETCH_VERSION;
    f->header.opcode   = opcode;
    f->header.seq      = g_seq++;
    f->header.checksum = 0;
    f->header.checksum = burin_fnv1a32((const uint8_t *)f);
}

static void burin_send_viewport(uint32_t w, uint32_t h, float scale) {
    if (!g_kernel || w == 0 || h == 0) return;
    BurinFrame f;
    memset(&f, 0, sizeof(f));
    memcpy(&f.payload[0], &w, 4);
    memcpy(&f.payload[4], &h, 4);
    memcpy(&f.payload[8], &scale, 4);
    burin_finalize_frame(&f, BURIN_OP_SET_VIEWPORT);
    burin_kernel_ingest(g_kernel, (const uint8_t *)&f);
}

static void burin_send_pointer(uint8_t kind, uint8_t button, float x, float y) {
    if (!g_kernel) return;
    BurinFrame f;
    memset(&f, 0, sizeof(f));
    f.payload[0] = kind;
    f.payload[1] = button;
    memcpy(&f.payload[4], &x, 4);
    memcpy(&f.payload[8], &y, 4);
    burin_finalize_frame(&f, BURIN_OP_POINTER_EVENT);
    burin_kernel_ingest(g_kernel, (const uint8_t *)&f);
}

static void burin_forward_etch_input(
    uint8_t input_kind,
    uint8_t button_or_mods,
    float x,
    float y,
    float dx,
    float dy,
    uint32_t key_code,
    const uint8_t *utf8,
    uint8_t utf8_len
) {
    if (!g_etch) return;
    BurinFrame f;
    memset(&f, 0, sizeof(f));
    uint32_t surface_id = 0; /* 0 = currently focused surface */
    memcpy(&f.payload[0], &surface_id, 4);
    f.payload[4] = input_kind;
    f.payload[5] = button_or_mods;
    memcpy(&f.payload[8],  &x, 4);
    memcpy(&f.payload[12], &y, 4);
    memcpy(&f.payload[16], &dx, 4);
    memcpy(&f.payload[20], &dy, 4);
    memcpy(&f.payload[24], &key_code, 4);
    uint8_t tlen = utf8_len > 51 ? 51 : utf8_len;
    f.payload[28] = tlen;
    if (tlen > 0 && utf8) memcpy(&f.payload[29], utf8, tlen);
    burin_finalize_frame(&f, BURIN_OP_FORWARD_INPUT);
    burin_etch_dispatch(g_etch, (const uint8_t *)&f);
    uint8_t resp[128];
    while (burin_etch_pop_response(g_etch, resp) > 0) {}
}

/* Enables DWM glass frame extension and Windows 10/11 acrylic/blur-behind composition. */
static void burin_enable_win32_transparency(HWND hwnd, uint32_t accent_state, uint32_t tint_abgr) {
    MARGINS margins = { -1, -1, -1, -1 };
    DwmExtendFrameIntoClientArea(hwnd, &margins);

    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (user32) {
        PFN_SetWindowCompositionAttribute set_wca =
            (PFN_SetWindowCompositionAttribute)(void *)GetProcAddress(user32, "SetWindowCompositionAttribute");
        if (set_wca) {
            BurinAccentPolicy policy = {
                accent_state,
                2U,
                tint_abgr,
                0U
            };
            BurinWinCompAttrData data = {
                19U, /* WCA_ACCENT_POLICY */
                &policy,
                sizeof(policy)
            };
            set_wca(hwnd, &data);
        }
    }
}

static size_t burin_utf16_to_utf8(uint16_t unit, uint8_t out[4]) {
    if (unit >= 0xD800 && unit <= 0xDBFF) {
        g_hi_surrogate = unit;
        return 0;
    }
    uint32_t cp = unit;
    if (unit >= 0xDC00 && unit <= 0xDFFF) {
        if (g_hi_surrogate < 0xD800 || g_hi_surrogate > 0xDBFF) {
            g_hi_surrogate = 0;
            return 0;
        }
        cp = 0x10000U + (((uint32_t)(g_hi_surrogate - 0xD800U) << 10) | (uint32_t)(unit - 0xDC00U));
        g_hi_surrogate = 0;
    } else {
        g_hi_surrogate = 0;
    }
    if (cp < 0x80U) {
        out[0] = (uint8_t)cp;
        return 1;
    } else if (cp < 0x800U) {
        out[0] = (uint8_t)(0xC0U | (cp >> 6));
        out[1] = (uint8_t)(0x80U | (cp & 0x3FU));
        return 2;
    } else if (cp < 0x10000U) {
        out[0] = (uint8_t)(0xE0U | (cp >> 12));
        out[1] = (uint8_t)(0x80U | ((cp >> 6) & 0x3FU));
        out[2] = (uint8_t)(0x80U | (cp & 0x3FU));
        return 3;
    } else {
        out[0] = (uint8_t)(0xF0U | (cp >> 18));
        out[1] = (uint8_t)(0x80U | ((cp >> 12) & 0x3FU));
        out[2] = (uint8_t)(0x80U | ((cp >> 6) & 0x3FU));
        out[3] = (uint8_t)(0x80U | (cp & 0x3FU));
        return 4;
    }
}

static LRESULT CALLBACK burin_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_ERASEBKGND:
            return 1;

        case WM_SIZE: {
            uint32_t nw = (uint32_t)LOWORD(lp);
            uint32_t nh = (uint32_t)HIWORD(lp);
            if (nw > 0 && nh > 0 && nw <= 8192U && nh <= 8192U && (nw != g_w || nh != g_h)) {
                uint8_t *nbuf = (uint8_t *)realloc(g_bgra, (size_t)nw * (size_t)nh * 4);
                if (nbuf) {
                    g_bgra = nbuf;
                    g_w = nw;
                    g_h = nh;
                    burin_send_viewport(g_w, g_h, g_scale);
                    InvalidateRect(hwnd, NULL, FALSE);
                }
            }
            return 0;
        }

        case WM_DPICHANGED: {
            UINT dpi_x = LOWORD(wp);
            g_scale = (float)dpi_x / 96.0f;
            const RECT *suggested = (const RECT *)lp;
            if (suggested) {
                SetWindowPos(
                    hwnd,
                    NULL,
                    suggested->left,
                    suggested->top,
                    suggested->right - suggested->left,
                    suggested->bottom - suggested->top,
                    SWP_NOZORDER | SWP_NOACTIVATE
                );
            }
            burin_send_viewport(g_w, g_h, g_scale);
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        }

        case WM_SETCURSOR: {
            if (LOWORD(lp) == HTCLIENT && g_active_cursor) {
                SetCursor(g_active_cursor);
                return TRUE;
            }
            return DefWindowProcW(hwnd, msg, wp, lp);
        }

        case WM_MOUSEMOVE: {
            float x = (float)GET_X_LPARAM(lp);
            float y = (float)GET_Y_LPARAM(lp);
            burin_send_pointer(BURIN_POINTER_MOVE, 0, x, y);
            burin_forward_etch_input(BURIN_INPUT_POINTER_MOVE, 0, x, y, 0.0f, 0.0f, 0, NULL, 0);
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        }

        case WM_LBUTTONDOWN:
        case WM_RBUTTONDOWN:
        case WM_MBUTTONDOWN: {
            SetCapture(hwnd);
            uint8_t btn = (msg == WM_LBUTTONDOWN) ? 1 : (msg == WM_RBUTTONDOWN ? 2 : 3);
            float x = (float)GET_X_LPARAM(lp);
            float y = (float)GET_Y_LPARAM(lp);
            burin_send_pointer(BURIN_POINTER_DOWN, btn, x, y);
            burin_forward_etch_input(BURIN_INPUT_POINTER_DOWN, btn, x, y, 0.0f, 0.0f, 0, NULL, 0);
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        }

        case WM_LBUTTONUP:
        case WM_RBUTTONUP:
        case WM_MBUTTONUP: {
            if ((wp & (MK_LBUTTON | MK_RBUTTON | MK_MBUTTON)) == 0 && GetCapture() == hwnd) {
                ReleaseCapture();
            }
            uint8_t btn = (msg == WM_LBUTTONUP) ? 1 : (msg == WM_RBUTTONUP ? 2 : 3);
            float x = (float)GET_X_LPARAM(lp);
            float y = (float)GET_Y_LPARAM(lp);
            burin_send_pointer(BURIN_POINTER_UP, btn, x, y);
            burin_forward_etch_input(BURIN_INPUT_POINTER_UP, btn, x, y, 0.0f, 0.0f, 0, NULL, 0);
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        }

        case WM_MOUSEWHEEL: {
            float dy = (float)GET_WHEEL_DELTA_WPARAM(wp) / (float)WHEEL_DELTA;
            POINT pt = { GET_X_LPARAM(lp), GET_Y_LPARAM(lp) };
            ScreenToClient(hwnd, &pt);
            burin_forward_etch_input(BURIN_INPUT_SCROLL, 0, (float)pt.x, (float)pt.y, 0.0f, dy, 0, NULL, 0);
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        }

        case WM_KEYDOWN:
        case WM_SYSKEYDOWN: {
            burin_forward_etch_input(BURIN_INPUT_KEY_DOWN, 0, 0.0f, 0.0f, 0.0f, 0.0f, (uint32_t)wp, NULL, 0);
            InvalidateRect(hwnd, NULL, FALSE);
            if (msg == WM_SYSKEYDOWN) return DefWindowProcW(hwnd, msg, wp, lp);
            return 0;
        }

        case WM_KEYUP:
        case WM_SYSKEYUP: {
            burin_forward_etch_input(BURIN_INPUT_KEY_UP, 0, 0.0f, 0.0f, 0.0f, 0.0f, (uint32_t)wp, NULL, 0);
            InvalidateRect(hwnd, NULL, FALSE);
            if (msg == WM_SYSKEYUP) return DefWindowProcW(hwnd, msg, wp, lp);
            return 0;
        }

        case WM_CHAR: {
            uint8_t utf8[4];
            size_t n = burin_utf16_to_utf8((uint16_t)wp, utf8);
            if (n > 0) {
                burin_forward_etch_input(BURIN_INPUT_TEXT, 0, 0.0f, 0.0f, 0.0f, 0.0f, 0, utf8, (uint8_t)n);
                InvalidateRect(hwnd, NULL, FALSE);
            }
            return 0;
        }

        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC hdc = BeginPaint(hwnd, &ps);
            if (g_kernel && g_bgra) {
                burin_kernel_step(g_kernel, 16666666ULL);
                burin_kernel_rasterize_bgra_premul(g_kernel, g_bgra, g_w, g_h, g_clear_alpha);
                BITMAPINFO bmi;
                memset(&bmi, 0, sizeof(bmi));
                bmi.bmiHeader.biSize        = sizeof(BITMAPINFOHEADER);
                bmi.bmiHeader.biWidth       = (LONG)g_w;
                bmi.bmiHeader.biHeight      = -(LONG)g_h; /* top-down premultiplied BGRA8 DIB */
                bmi.bmiHeader.biPlanes      = 1;
                bmi.bmiHeader.biBitCount    = 32;
                bmi.bmiHeader.biCompression = BI_RGB;
                StretchDIBits(
                    hdc,
                    0, 0, (int)g_w, (int)g_h,
                    0, 0, (int)g_w, (int)g_h,
                    g_bgra, &bmi, DIB_RGB_COLORS, SRCCOPY
                );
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
    g_etch   = burin_etch_create(g_w, g_h);
    g_bgra   = (uint8_t *)malloc((size_t)g_w * (size_t)g_h * 4);
    if (!g_kernel || !g_etch || !g_bgra) {
        burin_etch_destroy(g_etch);
        burin_kernel_destroy(g_kernel);
        free(g_bgra);
        return 1;
    }

    g_active_cursor = LoadCursorW(NULL, MAKEINTRESOURCEW(32512));

    WNDCLASSW wc;
    memset(&wc, 0, sizeof(wc));
    wc.style         = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc   = burin_wndproc;
    wc.hInstance     = hInst;
    wc.hCursor       = g_active_cursor;
    wc.lpszClassName = L"BurinWin32Host";
    RegisterClassW(&wc);

    HWND hwnd = CreateWindowExW(
        WS_EX_APPWINDOW,
        wc.lpszClassName,
        L"Burin Win32 Host",
        WS_OVERLAPPEDWINDOW,
        CW_USEDEFAULT, CW_USEDEFAULT,
        (int)g_w, (int)g_h,
        NULL, NULL, hInst, NULL
    );
    if (!hwnd) {
        burin_etch_destroy(g_etch);
        burin_kernel_destroy(g_kernel);
        free(g_bgra);
        return 1;
    }

    burin_enable_win32_transparency(hwnd, BURIN_ACCENT_ENABLE_ACRYLICBLURBEHIND, 0xCC16120EU);
    ShowWindow(hwnd, nShow);
    SetForegroundWindow(hwnd);
    SetFocus(hwnd);
    SetTimer(hwnd, 1, 16, NULL);

    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    burin_etch_destroy(g_etch);
    burin_kernel_destroy(g_kernel);
    free(g_bgra);
    return 0;
}
