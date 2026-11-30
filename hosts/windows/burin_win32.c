// Thin native Win32 desktop host shell for Burin linking `zig-out/lib/libburin.a`.
// Supports per-pixel alpha / DWM blur-behind (DwmExtendFrameIntoClientArea + WCA_ACCENT_POLICY),
// premultiplied BGRA8 top-down DIB rendering, mouse move/buttons/wheel, keyboard + UTF-16 WM_CHAR,
// IME composition (WM_IME_STARTCOMPOSITION / WM_IME_COMPOSITION / WM_IME_ENDCOMPOSITION via IMM32),
// UTF-8 <-> CF_UNICODETEXT clipboard (Ctrl+C / Ctrl+V / Ctrl+X), DPI scaling (WM_DPICHANGED),
// cursor shapes (WM_SETCURSOR), and Etch v1 wire input forwarding.
//
// Build on Windows (MSVC or zig cc):
//   zig cc -O2 -Iinclude hosts/windows/burin_win32.c zig-out/lib/libburin.a -lgdi32 -luser32 -ldwmapi -limm32 -o burin-win32.exe

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <windowsx.h>
#include <dwmapi.h>
#include <imm.h>
#include <stdlib.h>
#include <string.h>
#include "burin.h"

#ifndef WM_DPICHANGED
#define WM_DPICHANGED 0x02E0
#endif

#ifndef WM_IME_STARTCOMPOSITION
#define WM_IME_STARTCOMPOSITION 0x010D
#endif
#ifndef WM_IME_ENDCOMPOSITION
#define WM_IME_ENDCOMPOSITION 0x010E
#endif
#ifndef WM_IME_COMPOSITION
#define WM_IME_COMPOSITION 0x010F
#endif
#ifndef GCS_COMPSTR
#define GCS_COMPSTR 0x0008
#endif
#ifndef GCS_RESULTSTR
#define GCS_RESULTSTR 0x0800
#endif
#ifndef CFS_POINT
#define CFS_POINT 0x0002
#endif

/* Keyboard modifier bitmask forwarded in BURIN_OP_FORWARD_INPUT button_or_mods */
#define BURIN_MOD_SHIFT (1U << 0)
#define BURIN_MOD_CTRL  (1U << 1)
#define BURIN_MOD_ALT   (1U << 2)
#define BURIN_MOD_SUPER (1U << 3)

#define BURIN_CLIPBOARD_MAX_UTF8 4096U
#define BURIN_IME_MAX_WCHARS     256U
#define BURIN_IME_MAX_UTF8       768U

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
typedef HIMC (WINAPI *PFN_ImmGetContext)(HWND);
typedef BOOL (WINAPI *PFN_ImmReleaseContext)(HWND, HIMC);
typedef LONG (WINAPI *PFN_ImmGetCompositionStringW)(HIMC, DWORD, LPVOID, DWORD);
typedef BOOL (WINAPI *PFN_ImmSetCompositionWindow)(HIMC, LPCOMPOSITIONFORM);

static BurinHandle      *g_kernel = NULL;
static EtchHandle       *g_etch   = NULL;
static BurinAtlasHandle *g_atlas  = NULL;
static uint8_t     *g_bgra   = NULL;
static uint32_t     g_w      = 960;
static uint32_t     g_h      = 540;
static float        g_scale  = 1.0f;
static float        g_clear_alpha = 0.86f;
static uint32_t     g_seq    = 1;
static uint16_t     g_hi_surrogate = 0;
static HCURSOR      g_active_cursor = NULL;

/* Host clipboard and IME composition buffers */
static uint8_t      g_clipboard_utf8[BURIN_CLIPBOARD_MAX_UTF8];
static size_t       g_clipboard_utf8_len = 0;
static uint8_t      g_ime_comp_utf8[BURIN_IME_MAX_UTF8];
static size_t       g_ime_comp_utf8_len = 0;
static LONG         g_ime_caret_x = 24;
static LONG         g_ime_caret_y = 24;

/* Dynamically resolved IMM32 entry points (works with or without -limm32) */
static HMODULE                       g_imm32_mod = NULL;
static BOOL                          g_imm32_probed = FALSE;
static PFN_ImmGetContext             g_pfn_ImmGetContext = NULL;
static PFN_ImmReleaseContext         g_pfn_ImmReleaseContext = NULL;
static PFN_ImmGetCompositionStringW  g_pfn_ImmGetCompositionStringW = NULL;
static PFN_ImmSetCompositionWindow   g_pfn_ImmSetCompositionWindow = NULL;

static void burin_ensure_imm32(void) {
    if (g_imm32_probed) return;
    g_imm32_probed = TRUE;
    g_imm32_mod = LoadLibraryW(L"imm32.dll");
    if (!g_imm32_mod) return;
    g_pfn_ImmGetContext =
        (PFN_ImmGetContext)(void *)GetProcAddress(g_imm32_mod, "ImmGetContext");
    g_pfn_ImmReleaseContext =
        (PFN_ImmReleaseContext)(void *)GetProcAddress(g_imm32_mod, "ImmReleaseContext");
    g_pfn_ImmGetCompositionStringW =
        (PFN_ImmGetCompositionStringW)(void *)GetProcAddress(g_imm32_mod, "ImmGetCompositionStringW");
    g_pfn_ImmSetCompositionWindow =
        (PFN_ImmSetCompositionWindow)(void *)GetProcAddress(g_imm32_mod, "ImmSetCompositionWindow");
}

static uint8_t burin_win32_key_mods(void) {
    uint8_t mods = 0;
    if ((GetKeyState(VK_SHIFT) & 0x8000) != 0) mods |= BURIN_MOD_SHIFT;
    if ((GetKeyState(VK_CONTROL) & 0x8000) != 0) mods |= BURIN_MOD_CTRL;
    if ((GetKeyState(VK_MENU) & 0x8000) != 0) mods |= BURIN_MOD_ALT;
    if (((GetKeyState(VK_LWIN) | GetKeyState(VK_RWIN)) & 0x8000) != 0) mods |= BURIN_MOD_SUPER;
    return mods;
}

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

/* Returns the largest prefix <= max_chunk of utf8[0..len] that ends on a UTF-8 codepoint boundary. */
static size_t burin_utf8_chunk_boundary(const uint8_t *utf8, size_t len, size_t max_chunk) {
    if (len <= max_chunk) return len;
    size_t end = max_chunk;
    while (end > 0 && (utf8[end] & 0xC0U) == 0x80U) {
        --end;
    }
    return end == 0 ? max_chunk : end;
}

/* Streams arbitrary-length UTF-8 text (IME composition result or clipboard paste) across
 * 128-byte BURIN_OP_FORWARD_INPUT frames without splitting multi-byte UTF-8 codepoints. */
static void burin_forward_etch_utf8_stream(uint8_t mods, const uint8_t *utf8, size_t utf8_len) {
    if (!utf8 || utf8_len == 0) return;
    size_t offset = 0;
    while (offset < utf8_len) {
        size_t chunk = burin_utf8_chunk_boundary(utf8 + offset, utf8_len - offset, 51U);
        if (chunk == 0) break;
        burin_forward_etch_input(
            BURIN_INPUT_TEXT,
            mods,
            0.0f, 0.0f, 0.0f, 0.0f,
            0U,
            utf8 + offset,
            (uint8_t)chunk
        );
        offset += chunk;
    }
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

static size_t burin_utf16_unit_to_utf8(uint16_t unit, uint16_t *hi_state, uint8_t out[4]) {
    if (unit >= 0xD800U && unit <= 0xDBFFU) {
        *hi_state = unit;
        return 0;
    }
    uint32_t cp = unit;
    if (unit >= 0xDC00U && unit <= 0xDFFFU) {
        if (*hi_state < 0xD800U || *hi_state > 0xDBFFU) {
            *hi_state = 0;
            return 0;
        }
        cp = 0x10000U + (((uint32_t)(*hi_state - 0xD800U) << 10) | (uint32_t)(unit - 0xDC00U));
        *hi_state = 0;
    } else {
        *hi_state = 0;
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

static size_t burin_utf16_to_utf8(uint16_t unit, uint8_t out[4]) {
    return burin_utf16_unit_to_utf8(unit, &g_hi_surrogate, out);
}

/* Converts a UTF-16 slice (CF_UNICODETEXT or ImmGetCompositionStringW) into UTF-8 inside out_utf8.
 * Never emits truncated multi-byte UTF-8 sequences at the buffer boundary. */
static size_t burin_utf16_slice_to_utf8(
    const WCHAR *wstr,
    size_t wlen,
    uint8_t *out_utf8,
    size_t out_cap
) {
    if (!wstr || !out_utf8 || out_cap == 0) return 0;
    uint16_t hi = 0;
    size_t written = 0;
    for (size_t i = 0; i < wlen; ++i) {
        uint16_t unit = (uint16_t)wstr[i];
        if (unit == 0) break;
        if (unit == (uint16_t)'\r') continue;
        uint8_t tmp[4];
        size_t n = burin_utf16_unit_to_utf8(unit, &hi, tmp);
        if (n == 0) continue;
        if (written + n > out_cap) break;
        memcpy(out_utf8 + written, tmp, n);
        written += n;
    }
    return written;
}

/* Converts a UTF-8 buffer into a NUL-terminated UTF-16LE buffer (for SetClipboardData CF_UNICODETEXT).
 * Returns the number of WCHAR code units written (excluding the trailing NUL terminator). */
static size_t burin_utf8_to_utf16_slice(
    const uint8_t *utf8,
    size_t utf8_len,
    WCHAR *out_wstr,
    size_t out_wcap
) {
    if (!out_wstr || out_wcap == 0) return 0;
    size_t cap = out_wcap - 1;
    size_t i = 0;
    size_t w = 0;
    while (i < utf8_len) {
        uint8_t b0 = utf8[i];
        uint32_t cp = 0xFFFDU;
        size_t step = 1;
        if (b0 < 0x80U) {
            cp = b0;
        } else if ((b0 & 0xE0U) == 0xC0U && i + 1 < utf8_len && (utf8[i + 1] & 0xC0U) == 0x80U) {
            uint32_t cand = ((uint32_t)(b0 & 0x1FU) << 6) | (uint32_t)(utf8[i + 1] & 0x3FU);
            if (cand >= 0x80U) {
                cp = cand;
                step = 2;
            }
        } else if ((b0 & 0xF0U) == 0xE0U && i + 2 < utf8_len &&
                   (utf8[i + 1] & 0xC0U) == 0x80U && (utf8[i + 2] & 0xC0U) == 0x80U) {
            uint32_t cand = ((uint32_t)(b0 & 0x0FU) << 12) |
                            ((uint32_t)(utf8[i + 1] & 0x3FU) << 6) |
                            (uint32_t)(utf8[i + 2] & 0x3FU);
            if (cand >= 0x800U && (cand < 0xD800U || cand > 0xDFFFU)) {
                cp = cand;
                step = 3;
            }
        } else if ((b0 & 0xF8U) == 0xF0U && i + 3 < utf8_len &&
                   (utf8[i + 1] & 0xC0U) == 0x80U && (utf8[i + 2] & 0xC0U) == 0x80U &&
                   (utf8[i + 3] & 0xC0U) == 0x80U) {
            uint32_t cand = ((uint32_t)(b0 & 0x07U) << 18) |
                            ((uint32_t)(utf8[i + 1] & 0x3FU) << 12) |
                            ((uint32_t)(utf8[i + 2] & 0x3FU) << 6) |
                            (uint32_t)(utf8[i + 3] & 0x3FU);
            if (cand >= 0x10000U && cand <= 0x10FFFFU) {
                cp = cand;
                step = 4;
            }
        }
        i += step;
        if (cp < 0x10000U) {
            if (w + 1 > cap) break;
            out_wstr[w++] = (WCHAR)cp;
        } else {
            if (w + 2 > cap) break;
            uint32_t v = cp - 0x10000U;
            out_wstr[w++] = (WCHAR)(0xD800U + (v >> 10));
            out_wstr[w++] = (WCHAR)(0xDC00U + (v & 0x3FFU));
        }
    }
    out_wstr[w] = 0;
    return w;
}

/* Copies UTF-8 text into the Win32 system clipboard as CF_UNICODETEXT.
 * Returns 1 on success, 0 on failure. */
int burin_win32_set_clipboard_utf8(HWND hwnd, const uint8_t *utf8, size_t utf8_len) {
    if (!utf8 && utf8_len > 0) return 0;
    size_t max_wchars = utf8_len + 1;
    HGLOBAL hmem = GlobalAlloc(GMEM_MOVEABLE, max_wchars * sizeof(WCHAR));
    if (!hmem) return 0;

    WCHAR *wptr = (WCHAR *)GlobalLock(hmem);
    if (!wptr) {
        GlobalFree(hmem);
        return 0;
    }
    burin_utf8_to_utf16_slice(utf8, utf8_len, wptr, max_wchars);
    GlobalUnlock(hmem);

    if (!OpenClipboard(hwnd)) {
        GlobalFree(hmem);
        return 0;
    }
    EmptyClipboard();
    if (!SetClipboardData(CF_UNICODETEXT, hmem)) {
        GlobalFree(hmem);
        CloseClipboard();
        return 0;
    }
    CloseClipboard();

    size_t cache_len = utf8_len < BURIN_CLIPBOARD_MAX_UTF8 ? utf8_len : BURIN_CLIPBOARD_MAX_UTF8;
    if (cache_len > 0) memcpy(g_clipboard_utf8, utf8, cache_len);
    g_clipboard_utf8_len = cache_len;
    return 1;
}

/* Reads CF_UNICODETEXT from the Win32 system clipboard and converts it to UTF-8 inside out_utf8.
 * Returns the number of UTF-8 bytes written (0 if empty or unavailable). */
size_t burin_win32_get_clipboard_utf8(HWND hwnd, uint8_t *out_utf8, size_t out_cap) {
    if (!out_utf8 || out_cap == 0) return 0;
    if (!IsClipboardFormatAvailable(CF_UNICODETEXT)) return 0;
    if (!OpenClipboard(hwnd)) return 0;

    size_t written = 0;
    HANDLE hdata = GetClipboardData(CF_UNICODETEXT);
    if (hdata) {
        const WCHAR *wstr = (const WCHAR *)GlobalLock(hdata);
        if (wstr) {
            SIZE_T byte_sz = GlobalSize(hdata);
            size_t max_units = (size_t)(byte_sz / sizeof(WCHAR));
            size_t wlen = 0;
            while (wlen < max_units && wstr[wlen] != 0) {
                ++wlen;
            }
            written = burin_utf16_slice_to_utf8(wstr, wlen, out_utf8, out_cap);
            GlobalUnlock(hdata);
        }
    }
    CloseClipboard();
    return written;
}

/* Updates the IME candidate/composition window anchor position in client pixels. */
void burin_win32_set_ime_caret(HWND hwnd, LONG x, LONG y) {
    g_ime_caret_x = x;
    g_ime_caret_y = y;
    burin_ensure_imm32();
    if (!g_pfn_ImmGetContext || !g_pfn_ImmSetCompositionWindow || !g_pfn_ImmReleaseContext) return;
    HIMC himc = g_pfn_ImmGetContext(hwnd);
    if (!himc) return;
    COMPOSITIONFORM cf;
    memset(&cf, 0, sizeof(cf));
    cf.dwStyle = CFS_POINT;
    cf.ptCurrentPos.x = x;
    cf.ptCurrentPos.y = y;
    g_pfn_ImmSetCompositionWindow(himc, &cf);
    g_pfn_ImmReleaseContext(hwnd, himc);
}

/* Returns a read-only pointer to the active UTF-8 IME preedit composition string (GCS_COMPSTR)
 * and writes its byte length to *out_len. */
const uint8_t *burin_win32_get_ime_composition_utf8(size_t *out_len) {
    if (out_len) *out_len = g_ime_comp_utf8_len;
    return g_ime_comp_utf8;
}

static void burin_append_local_clipboard_cache(const uint8_t *utf8, size_t len) {
    if (!utf8 || len == 0) return;
    size_t avail = BURIN_CLIPBOARD_MAX_UTF8 - g_clipboard_utf8_len;
    size_t to_copy = len < avail ? len : avail;
    if (to_copy > 0) {
        memcpy(g_clipboard_utf8 + g_clipboard_utf8_len, utf8, to_copy);
        g_clipboard_utf8_len += to_copy;
    }
}

/* Loads a bounded TrueType (.ttf) file from disk in the Win32 host and hands its bytes
 * to the zero-I/O Burin glyph atlas. Returns 1 on success, 0 on failure. */
static int burin_win32_load_ttf_file(BurinAtlasHandle *atlas, uint8_t weight, const WCHAR *path) {
    if (!atlas || !path) return 0;
    HANDLE fh = CreateFileW(
        path,
        GENERIC_READ,
        FILE_SHARE_READ,
        NULL,
        OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL,
        NULL
    );
    if (fh == INVALID_HANDLE_VALUE) return 0;

    LARGE_INTEGER fsz;
    if (!GetFileSizeEx(fh, &fsz) || fsz.QuadPart <= 12 || fsz.QuadPart > (LONGLONG)(16U * 1024U * 1024U)) {
        CloseHandle(fh);
        return 0;
    }

    uint32_t len = (uint32_t)fsz.QuadPart;
    uint8_t *buf = (uint8_t *)malloc((size_t)len);
    if (!buf) {
        CloseHandle(fh);
        return 0;
    }

    DWORD total = 0;
    while (total < len) {
        DWORD chunk = 0;
        if (!ReadFile(fh, buf + total, (DWORD)(len - total), &chunk, NULL) || chunk == 0) {
            free(buf);
            CloseHandle(fh);
            return 0;
        }
        total += chunk;
    }
    CloseHandle(fh);

    int32_t rc = burin_atlas_load_ttf_slice(atlas, weight, buf, len);
    free(buf);
    return rc == 0 ? 1 : 0;
}

/* Probes %WINDIR%\Fonts for standard Windows UI font weights (Segoe UI family)
 * and loads them into the Burin glyph atlas. Returns number of weight slots loaded. */
static int burin_win32_load_system_fonts(BurinAtlasHandle *atlas) {
    if (!atlas) return 0;
    WCHAR win_dir[MAX_PATH];
    UINT dir_len = GetWindowsDirectoryW(win_dir, MAX_PATH);
    if (dir_len == 0 || dir_len >= MAX_PATH - 32U) return 0;

    static const struct {
        uint8_t      weight;
        const WCHAR *filename;
    } k_fonts[4] = {
        { (uint8_t)BURIN_FONT_REGULAR,  L"\\Fonts\\segoeui.ttf"  },
        { (uint8_t)BURIN_FONT_MEDIUM,   L"\\Fonts\\seguisb.ttf"  },
        { (uint8_t)BURIN_FONT_SEMIBOLD, L"\\Fonts\\seguisb.ttf"  },
        { (uint8_t)BURIN_FONT_BOLD,     L"\\Fonts\\segoeuib.ttf" }
    };

    int loaded = 0;
    for (size_t i = 0; i < 4; ++i) {
        WCHAR full_path[MAX_PATH];
        size_t flen = wcslen(k_fonts[i].filename);
        if ((size_t)dir_len + flen + 1U > MAX_PATH) continue;
        memcpy(full_path, win_dir, (size_t)dir_len * sizeof(WCHAR));
        memcpy(full_path + dir_len, k_fonts[i].filename, (flen + 1U) * sizeof(WCHAR));
        loaded += burin_win32_load_ttf_file(atlas, k_fonts[i].weight, full_path);
    }
    return loaded;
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
            if (g_atlas) {
                burin_atlas_set_scale_factor(g_atlas, g_scale);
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
            LONG ix = GET_X_LPARAM(lp);
            LONG iy = GET_Y_LPARAM(lp);
            g_ime_caret_x = ix;
            g_ime_caret_y = iy;
            float x = (float)ix;
            float y = (float)iy;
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
            uint8_t mods = burin_win32_key_mods();
            if (msg == WM_KEYDOWN && (mods & BURIN_MOD_CTRL) != 0 && (mods & BURIN_MOD_ALT) == 0) {
                if (wp == 'V') {
                    uint8_t clip_buf[BURIN_CLIPBOARD_MAX_UTF8];
                    size_t n = burin_win32_get_clipboard_utf8(hwnd, clip_buf, sizeof(clip_buf));
                    if (n > 0) {
                        memcpy(g_clipboard_utf8, clip_buf, n);
                        g_clipboard_utf8_len = n;
                        burin_forward_etch_utf8_stream(mods, clip_buf, n);
                    }
                    burin_forward_etch_input(BURIN_INPUT_KEY_DOWN, mods, 0.0f, 0.0f, 0.0f, 0.0f, (uint32_t)wp, NULL, 0);
                    InvalidateRect(hwnd, NULL, FALSE);
                    return 0;
                } else if (wp == 'C') {
                    if (g_clipboard_utf8_len > 0) {
                        burin_win32_set_clipboard_utf8(hwnd, g_clipboard_utf8, g_clipboard_utf8_len);
                    }
                    burin_forward_etch_input(BURIN_INPUT_KEY_DOWN, mods, 0.0f, 0.0f, 0.0f, 0.0f, (uint32_t)wp, NULL, 0);
                    InvalidateRect(hwnd, NULL, FALSE);
                    return 0;
                } else if (wp == 'X') {
                    if (g_clipboard_utf8_len > 0) {
                        burin_win32_set_clipboard_utf8(hwnd, g_clipboard_utf8, g_clipboard_utf8_len);
                    }
                    burin_forward_etch_input(BURIN_INPUT_KEY_DOWN, mods, 0.0f, 0.0f, 0.0f, 0.0f, (uint32_t)wp, NULL, 0);
                    InvalidateRect(hwnd, NULL, FALSE);
                    return 0;
                }
            }
            burin_forward_etch_input(BURIN_INPUT_KEY_DOWN, mods, 0.0f, 0.0f, 0.0f, 0.0f, (uint32_t)wp, NULL, 0);
            InvalidateRect(hwnd, NULL, FALSE);
            if (msg == WM_SYSKEYDOWN) return DefWindowProcW(hwnd, msg, wp, lp);
            return 0;
        }

        case WM_KEYUP:
        case WM_SYSKEYUP: {
            uint8_t mods = burin_win32_key_mods();
            burin_forward_etch_input(BURIN_INPUT_KEY_UP, mods, 0.0f, 0.0f, 0.0f, 0.0f, (uint32_t)wp, NULL, 0);
            InvalidateRect(hwnd, NULL, FALSE);
            if (msg == WM_SYSKEYUP) return DefWindowProcW(hwnd, msg, wp, lp);
            return 0;
        }

        case WM_IME_STARTCOMPOSITION: {
            burin_win32_set_ime_caret(hwnd, g_ime_caret_x, g_ime_caret_y);
            return DefWindowProcW(hwnd, msg, wp, lp);
        }

        case WM_IME_COMPOSITION: {
            burin_ensure_imm32();
            if (g_pfn_ImmGetContext && g_pfn_ImmGetCompositionStringW && g_pfn_ImmReleaseContext) {
                HIMC himc = g_pfn_ImmGetContext(hwnd);
                if (himc) {
                    if ((lp & GCS_COMPSTR) != 0) {
                        LONG comp_bytes = g_pfn_ImmGetCompositionStringW(himc, GCS_COMPSTR, NULL, 0);
                        if (comp_bytes > 0) {
                            WCHAR wcomp[BURIN_IME_MAX_WCHARS];
                            DWORD max_b = (DWORD)((BURIN_IME_MAX_WCHARS - 1) * sizeof(WCHAR));
                            DWORD fetch_b = (DWORD)comp_bytes < max_b ? (DWORD)comp_bytes : max_b;
                            LONG got_b = g_pfn_ImmGetCompositionStringW(himc, GCS_COMPSTR, wcomp, fetch_b);
                            if (got_b > 0) {
                                size_t wlen = (size_t)got_b / sizeof(WCHAR);
                                g_ime_comp_utf8_len = burin_utf16_slice_to_utf8(
                                    wcomp,
                                    wlen,
                                    g_ime_comp_utf8,
                                    sizeof(g_ime_comp_utf8)
                                );
                            } else {
                                g_ime_comp_utf8_len = 0;
                            }
                        } else {
                            g_ime_comp_utf8_len = 0;
                        }
                        InvalidateRect(hwnd, NULL, FALSE);
                    }
                    if ((lp & GCS_RESULTSTR) != 0) {
                        LONG res_bytes = g_pfn_ImmGetCompositionStringW(himc, GCS_RESULTSTR, NULL, 0);
                        if (res_bytes > 0) {
                            WCHAR wres[BURIN_IME_MAX_WCHARS];
                            DWORD max_b = (DWORD)((BURIN_IME_MAX_WCHARS - 1) * sizeof(WCHAR));
                            DWORD fetch_b = (DWORD)res_bytes < max_b ? (DWORD)res_bytes : max_b;
                            LONG got_b = g_pfn_ImmGetCompositionStringW(himc, GCS_RESULTSTR, wres, fetch_b);
                            if (got_b > 0) {
                                size_t wlen = (size_t)got_b / sizeof(WCHAR);
                                uint8_t res_utf8[BURIN_IME_MAX_UTF8];
                                size_t u8_len = burin_utf16_slice_to_utf8(
                                    wres,
                                    wlen,
                                    res_utf8,
                                    sizeof(res_utf8)
                                );
                                if (u8_len > 0) {
                                    burin_forward_etch_utf8_stream(0, res_utf8, u8_len);
                                    burin_append_local_clipboard_cache(res_utf8, u8_len);
                                }
                            }
                        }
                        g_ime_comp_utf8_len = 0;
                        InvalidateRect(hwnd, NULL, FALSE);
                    }
                    g_pfn_ImmReleaseContext(hwnd, himc);
                    if ((lp & GCS_RESULTSTR) != 0) {
                        LPARAM filtered_lp = lp & ~(LPARAM)GCS_RESULTSTR;
                        if (filtered_lp == 0) return 0;
                        return DefWindowProcW(hwnd, msg, wp, filtered_lp);
                    }
                }
            }
            return DefWindowProcW(hwnd, msg, wp, lp);
        }

        case WM_IME_ENDCOMPOSITION: {
            g_ime_comp_utf8_len = 0;
            InvalidateRect(hwnd, NULL, FALSE);
            return DefWindowProcW(hwnd, msg, wp, lp);
        }

        case WM_CHAR: {
            uint16_t unit = (uint16_t)wp;
            /* Filter ASCII control characters (Ctrl+C/V/X, Backspace, Escape) while keeping BMP + surrogates */
            if ((unit < 0x20U && unit != (uint16_t)'\t' && unit != (uint16_t)'\n') || unit == 0x7FU) {
                g_hi_surrogate = 0;
                return 0;
            }
            uint8_t utf8[4];
            size_t n = burin_utf16_to_utf8(unit, utf8);
            if (n > 0) {
                burin_forward_etch_input(BURIN_INPUT_TEXT, 0, 0.0f, 0.0f, 0.0f, 0.0f, 0, utf8, (uint8_t)n);
                burin_append_local_clipboard_cache(utf8, n);
                InvalidateRect(hwnd, NULL, FALSE);
            }
            return 0;
        }

        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC hdc = BeginPaint(hwnd, &ps);
            if (g_kernel && g_bgra) {
                burin_kernel_step(g_kernel, 16666666ULL);
                burin_kernel_rasterize_bgra_premul_with_atlas(g_kernel, g_atlas, g_bgra, g_w, g_h, g_scale, g_clear_alpha);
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
    g_atlas  = burin_atlas_create();
    g_bgra   = (uint8_t *)malloc((size_t)g_w * (size_t)g_h * 4);
    if (!g_kernel || !g_etch || !g_atlas || !g_bgra) {
        burin_atlas_destroy(g_atlas);
        burin_etch_destroy(g_etch);
        burin_kernel_destroy(g_kernel);
        free(g_bgra);
        return 1;
    }
    burin_atlas_set_scale_factor(g_atlas, g_scale);
    (void)burin_win32_load_system_fonts(g_atlas);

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
        burin_atlas_destroy(g_atlas);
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

    if (g_imm32_mod) {
        FreeLibrary(g_imm32_mod);
        g_imm32_mod = NULL;
    }
    burin_atlas_destroy(g_atlas);
    burin_etch_destroy(g_etch);
    burin_kernel_destroy(g_kernel);
    free(g_bgra);
    return 0;
}
