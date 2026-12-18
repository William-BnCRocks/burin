// Embeddable native Win32 desktop host implementation for Burin (no WinMain entry point).
// Link this file directly into Zig or C/C++ executables that define their own `main()`,
// or compile `hosts/windows/burin_win32.c` for a standalone `WinMain` binary.
//
// Features:
// - Embeddable `burin_win32_run(config, callbacks)` loop + multi-window surface pool (up to 8 HWNDs)
// - Light-dismiss secondary windows (auto-hide on WA_INACTIVE or Esc) & global hotkeys (RegisterHotKey)
// - Windows 11 DWM Mica / Mica Alt / Background Acrylic (`DWMWA_SYSTEMBACKDROP_TYPE` = 38) +
//   immersive dark titlebar (`DWMWA_USE_IMMERSIVE_DARK_MODE` = 20) + Win10 `WCA_ACCENT_POLICY` fallback
// - Automatic focus-loss (`WM_ACTIVATE`) and Windows Battery Saver (`WM_POWERBROADCAST`) solid-tint fallback
// - System tray icon (`Shell_NotifyIconW`), native right-click context menu (`TrackPopupMenuEx`),
//   and `TaskbarCreated` explorer-restart re-registration
// - Premultiplied BGRA8 top-down DIB rendering, DPI scaling (`WM_DPICHANGED`), UTF-16 `WM_CHAR`,
//   IMM32 IME composition (`WM_IME_COMPOSITION`), and `CF_UNICODETEXT` UTF-8 clipboard.


#ifndef BURIN_WIN32_SEPARATE_TUS
#define BURIN_WIN32_HOST_UNITY 1
#endif
#include "burin_win32_internal.h"

BURIN_WIN32_INTERNAL BurinWin32SurfaceSlot g_surfaces[BURIN_WIN32_MAX_SURFACES];
BURIN_WIN32_INTERNAL BurinWin32Callbacks   g_callbacks;
BURIN_WIN32_INTERNAL void                 *g_user_data = NULL;
BURIN_WIN32_INTERNAL int                   g_has_custom_callbacks = 0;
static int                                 g_battery_saver_active = 0;
static int                                 g_run_active = 0;
static int                                 g_shutting_down = 0;
static ATOM                                g_wndclass_atom = 0;

/* Default standalone kernel/etch handles when running without custom callbacks */
static BurinHandle                        *g_kernel = NULL;
static EtchHandle                         *g_etch   = NULL;
BURIN_WIN32_INTERNAL BurinAtlasHandle     *g_atlas  = NULL;
static float                               g_clear_alpha = 0.86f;
static uint32_t                            g_seq    = 1;
static uint16_t                            g_hi_surrogate = 0;
static HCURSOR                             g_active_cursor = NULL;
static LARGE_INTEGER                       g_qpc_freq = {0};
static LARGE_INTEGER                       g_qpc_last = {0};

/* Host clipboard and IME composition buffers */
static uint8_t g_clipboard_utf8[BURIN_CLIPBOARD_MAX_UTF8];
static size_t  g_clipboard_utf8_len = 0;
static uint8_t g_ime_comp_utf8[BURIN_IME_MAX_UTF8];
static size_t  g_ime_comp_utf8_len = 0;
static LONG    g_ime_caret_x = 24;
static LONG    g_ime_caret_y = 24;

/* System tray state */
BURIN_WIN32_INTERNAL int                    g_tray_active = 0;
BURIN_WIN32_INTERNAL NOTIFYICONDATAW        g_tray_nid;
BURIN_WIN32_INTERNAL UINT                   g_msg_taskbar_created = 0;
BURIN_WIN32_INTERNAL BurinWin32TrayMenuSlot g_tray_menu[BURIN_WIN32_MAX_TRAY_ITEMS];
BURIN_WIN32_INTERNAL size_t                 g_tray_menu_count = 0;

/* Dynamically resolved IMM32 and Shell32 entry points */
static HMODULE                      g_imm32_mod = NULL;
static BOOL                         g_imm32_probed = FALSE;
static PFN_ImmGetContext            g_pfn_ImmGetContext = NULL;
static PFN_ImmReleaseContext        g_pfn_ImmReleaseContext = NULL;
static PFN_ImmGetCompositionStringW g_pfn_ImmGetCompositionStringW = NULL;
static PFN_ImmSetCompositionWindow  g_pfn_ImmSetCompositionWindow = NULL;

BURIN_WIN32_INTERNAL HMODULE                g_shell32_mod = NULL;
BURIN_WIN32_INTERNAL BOOL                   g_shell32_probed = FALSE;
BURIN_WIN32_INTERNAL PFN_Shell_NotifyIconW  g_pfn_Shell_NotifyIconW = NULL;

BURIN_WIN32_INTERNAL HMODULE                g_shcore_mod = NULL;
BURIN_WIN32_INTERNAL BOOL                   g_shcore_probed = FALSE;
BURIN_WIN32_INTERNAL PFN_GetDpiForMonitor   g_pfn_GetDpiForMonitor = NULL;


BURIN_WIN32_INTERNAL SRWLOCK                            g_uia_lock = SRWLOCK_INIT;
BURIN_WIN32_INTERNAL uint64_t                           g_next_surface_epoch = 1ULL;
BURIN_WIN32_INTERNAL volatile LONG                      g_uia_live_refs = 0L;

BURIN_WIN32_INTERNAL HMODULE                            g_uia_mod = NULL;
BURIN_WIN32_INTERNAL BOOL                               g_uia_probed = FALSE;
BURIN_WIN32_INTERNAL PFN_UiaReturnRawElementProvider    g_pfn_UiaReturnRawElementProvider = NULL;
BURIN_WIN32_INTERNAL PFN_UiaHostProviderFromHwnd        g_pfn_UiaHostProviderFromHwnd = NULL;
BURIN_WIN32_INTERNAL PFN_UiaRaiseAutomationEvent        g_pfn_UiaRaiseAutomationEvent = NULL;
BURIN_WIN32_INTERNAL PFN_UiaRaiseStructureChangedEvent  g_pfn_UiaRaiseStructureChangedEvent = NULL;
BURIN_WIN32_INTERNAL PFN_UiaClientsAreListening         g_pfn_UiaClientsAreListening = NULL;
BURIN_WIN32_INTERNAL PFN_UiaDisconnectAllProviders      g_pfn_UiaDisconnectAllProviders = NULL;

BURIN_WIN32_INTERNAL HMODULE                            g_oleaut32_mod = NULL;
BURIN_WIN32_INTERNAL BOOL                               g_oleaut32_probed = FALSE;
BURIN_WIN32_INTERNAL PFN_SysAllocString                 g_pfn_SysAllocString = NULL;
BURIN_WIN32_INTERNAL PFN_SafeArrayCreateVector          g_pfn_SafeArrayCreateVector = NULL;
BURIN_WIN32_INTERNAL PFN_SafeArrayPutElement            g_pfn_SafeArrayPutElement = NULL;


static void burin_enable_per_monitor_dpi_v2(void) {
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (!user32) return;
    PFN_SetProcessDpiAwarenessContext pfn =
        (PFN_SetProcessDpiAwarenessContext)(void *)GetProcAddress(user32, "SetProcessDpiAwarenessContext");
    if (pfn) {
        /* DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = (HANDLE)-4 */
        (void)pfn((HANDLE)(intptr_t)-4);
    }
}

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


static BurinWin32SurfaceSlot *burin_find_surface_by_hwnd(HWND hwnd) {
    for (size_t i = 0; i < BURIN_WIN32_MAX_SURFACES; ++i) {
        if (g_surfaces[i].active && g_surfaces[i].hwnd == hwnd) {
            return &g_surfaces[i];
        }
    }
    return NULL;
}

BURIN_WIN32_INTERNAL BurinWin32SurfaceSlot *burin_find_surface_by_id(uint32_t surface_id) {
    for (size_t i = 0; i < BURIN_WIN32_MAX_SURFACES; ++i) {
        if (g_surfaces[i].active && g_surfaces[i].surface_id == surface_id) {
            return &g_surfaces[i];
        }
    }
    return NULL;
}

static size_t burin_active_surface_count(void) {
    size_t count = 0;
    for (size_t i = 0; i < BURIN_WIN32_MAX_SURFACES; ++i) {
        if (g_surfaces[i].active) ++count;
    }
    return count;
}

/* Built-in kernel frames sample the surface's bound image atlas, else use the legacy image-free call.
 * on_frame surfaces own their raw pixels and are never rasterized over. */
static void burin_win32_rasterize_kernel_frame(
    BurinWin32SurfaceSlot *slot,
    const BurinInstance   *instances,
    uint32_t               instance_count
) {
    uint64_t hash = burin_desktop_image_rasterize_bgra_premul(
        &slot->image_atlas,
        &slot->scene,
        instances,
        instance_count,
        g_atlas,
        slot->bgra,
        slot->width,
        slot->height,
        slot->scale,
        BURIN_DESKTOP_KERNEL_CLEAR_R,
        BURIN_DESKTOP_KERNEL_CLEAR_G,
        BURIN_DESKTOP_KERNEL_CLEAR_B,
        g_clear_alpha
    );
    if (slot->scene.count || hash != 0U) return;
    (void)burin_kernel_rasterize_bgra_premul_with_atlas(
        g_kernel,
        g_atlas,
        slot->bgra,
        slot->width,
        slot->height,
        slot->scale,
        g_clear_alpha
    );
}

static int burin_win32_image_atlas_needs_redraw(const BurinWin32SurfaceSlot *slot) {
    if (!slot || (!g_kernel && !slot->scene.count) || (g_has_custom_callbacks && g_callbacks.on_frame)) return 0;
    return burin_desktop_image_stale(&slot->image_atlas);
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

static uint32_t burin_phys_to_logical_dim(uint32_t phys, float scale) {
    if (scale <= 0.01f) return phys > 0 ? phys : 1U;
    uint32_t log_d = (uint32_t)((float)phys / scale + 0.5f);
    return log_d > 0 ? log_d : 1U;
}

static float burin_phys_to_logical_coord(float phys, float scale) {
    return (burin_win32_is_finite_f32(scale) && scale > 0.01f) ? (phys / scale) : phys;
}

BURIN_WIN32_INTERNAL void burin_send_viewport(uint32_t phys_w, uint32_t phys_h, float scale) {
    if (!g_kernel || phys_w == 0 || phys_h == 0) return;
    uint32_t log_w = burin_phys_to_logical_dim(phys_w, scale);
    uint32_t log_h = burin_phys_to_logical_dim(phys_h, scale);
    BurinFrame f;
    memset(&f, 0, sizeof(f));
    memcpy(&f.payload[0], &log_w, 4);
    memcpy(&f.payload[4], &log_h, 4);
    memcpy(&f.payload[8], &scale, 4);
    burin_finalize_frame(&f, BURIN_OP_SET_VIEWPORT);
    burin_kernel_ingest(g_kernel, (const uint8_t *)&f);
}

BURIN_WIN32_INTERNAL void burin_send_etch_create_surface(uint32_t surface_id, uint32_t phys_w, uint32_t phys_h, float scale) {
    if (!g_etch || surface_id == 0) return;
    BurinFrame f;
    memset(&f, 0, sizeof(f));
    uint32_t root_id = surface_id * 100U;
    int32_t z_layer = (int32_t)surface_id;
    uint32_t flags = 1U; /* visible */
    float bounds[4] = {
        0.0f,
        0.0f,
        (float)burin_phys_to_logical_dim(phys_w, scale),
        (float)burin_phys_to_logical_dim(phys_h, scale)
    };
    memcpy(&f.payload[0],  &surface_id, 4);
    memcpy(&f.payload[4],  &root_id, 4);
    memcpy(&f.payload[8],  &z_layer, 4);
    memcpy(&f.payload[12], &flags, 4);
    memcpy(&f.payload[16], bounds, 16);
    f.payload[32] = 5;
    memcpy(&f.payload[33], "win32", 5);
    burin_finalize_frame(&f, BURIN_OP_CREATE_SURFACE);
    burin_etch_dispatch(g_etch, (const uint8_t *)&f);
    uint8_t resp[128];
    while (burin_etch_pop_response(g_etch, resp) > 0) {}
}

static void burin_send_etch_focus_surface(uint32_t surface_id) {
    if (!g_etch || surface_id == 0) return;
    BurinFrame f;
    memset(&f, 0, sizeof(f));
    memcpy(&f.payload[0], &surface_id, 4);
    burin_finalize_frame(&f, BURIN_OP_FOCUS_SURFACE);
    burin_etch_dispatch(g_etch, (const uint8_t *)&f);
    uint8_t resp[128];
    while (burin_etch_pop_response(g_etch, resp) > 0) {}
}

BURIN_WIN32_INTERNAL void burin_send_pointer(uint8_t kind, uint8_t button, float x, float y) {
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

BURIN_WIN32_INTERNAL void burin_forward_etch_input(
    uint32_t surface_id,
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
    if (g_has_custom_callbacks && g_callbacks.on_input) {
        g_callbacks.on_input(
            g_user_data,
            surface_id,
            input_kind,
            button_or_mods,
            x,
            y,
            dx,
            dy,
            key_code,
            utf8,
            utf8_len
        );
    }
    if (!g_etch) return;
    BurinFrame f;
    memset(&f, 0, sizeof(f));
    uint32_t target_surf = surface_id;
    memcpy(&f.payload[0], &target_surf, 4);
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
static void burin_forward_etch_utf8_stream(uint32_t surface_id, uint8_t mods, const uint8_t *utf8, size_t utf8_len) {
    if (!utf8 || utf8_len == 0) return;
    size_t offset = 0;
    while (offset < utf8_len) {
        size_t chunk = burin_utf8_chunk_boundary(utf8 + offset, utf8_len - offset, 51U);
        if (chunk == 0) break;
        burin_forward_etch_input(
            surface_id,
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

int burin_win32_is_battery_saver_active(void) {
    SYSTEM_POWER_STATUS sps;
    memset(&sps, 0, sizeof(sps));
    if (GetSystemPowerStatus(&sps)) {
        /* SystemStatusFlag == 1 when Windows Battery Saver / Energy Saver is active */
        return sps.SystemStatusFlag != 0 ? 1 : 0;
    }
    return 0;
}

void burin_win32_set_dark_mode(HWND hwnd, int dark_mode) {
    if (!hwnd) return;
    BOOL use_dark = dark_mode ? TRUE : FALSE;
    DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &use_dark, sizeof(use_dark));
}

static void burin_apply_wca_accent(HWND hwnd, uint32_t accent_state, uint32_t tint_abgr) {
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (!user32) return;
    PFN_SetWindowCompositionAttribute set_wca =
        (PFN_SetWindowCompositionAttribute)(void *)GetProcAddress(user32, "SetWindowCompositionAttribute");
    if (!set_wca) return;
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

void burin_win32_apply_backdrop(
    HWND                   hwnd,
    BurinWin32BackdropMode mode,
    int                    dark_mode,
    uint32_t               solid_tint_abgr,
    uint32_t               acrylic_tint_abgr,
    int                    force_solid_fallback
) {
    if (!hwnd) return;
    burin_win32_set_dark_mode(hwnd, dark_mode);

    MARGINS margins = { -1, -1, -1, -1 };
    DwmExtendFrameIntoClientArea(hwnd, &margins);

    if (force_solid_fallback || mode == BURIN_BACKDROP_NONE) {
        int sbt_disable = BURIN_DWMSBT_DISABLE;
        DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &sbt_disable, sizeof(sbt_disable));
        uint32_t solid = solid_tint_abgr != 0 ? solid_tint_abgr : 0xFF141210U;
        burin_apply_wca_accent(hwnd, BURIN_ACCENT_ENABLE_GRADIENT, solid);
        return;
    }

    int sbt = BURIN_DWMSBT_MAINWINDOW;
    if (mode == BURIN_BACKDROP_MICA_ALT) {
        sbt = BURIN_DWMSBT_TABBEDWINDOW;
    } else if (mode == BURIN_BACKDROP_ACRYLIC) {
        sbt = BURIN_DWMSBT_TRANSIENTWINDOW;
    }

    HRESULT hr = DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &sbt, sizeof(sbt));
    if (FAILED(hr) || mode == BURIN_BACKDROP_ACRYLIC) {
        uint32_t tint = acrylic_tint_abgr != 0 ? acrylic_tint_abgr : 0xCC16120EU;
        burin_apply_wca_accent(hwnd, BURIN_ACCENT_ENABLE_ACRYLICBLURBEHIND, tint);
    }
}

static void burin_refresh_surface_backdrop(BurinWin32SurfaceSlot *slot) {
    if (!slot || !slot->active || !slot->hwnd) return;
    int use_solid = (!slot->is_focused || g_battery_saver_active || slot->backdrop_mode == BURIN_BACKDROP_NONE) ? 1 : 0;
    slot->using_solid_fallback = use_solid;
    burin_win32_apply_backdrop(
        slot->hwnd,
        slot->backdrop_mode,
        slot->dark_mode,
        slot->solid_tint_abgr,
        slot->acrylic_tint_abgr,
        use_solid
    );
    if (g_has_custom_callbacks && g_callbacks.on_backdrop_state) {
        g_callbacks.on_backdrop_state(
            g_user_data,
            slot->surface_id,
            slot->is_focused,
            g_battery_saver_active,
            use_solid
        );
    }
}

static size_t burin_utf16_to_utf8(uint16_t unit, uint8_t out[4]) {
    return burin_utf16_unit_to_utf8(unit, &g_hi_surrogate, out);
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


/* Global Hotkey Helpers */
int burin_win32_register_hotkey(HWND hwnd, int32_t id, uint32_t modifiers, uint32_t vk) {
    return RegisterHotKey(hwnd, (int)id, (UINT)modifiers, (UINT)vk) ? 1 : 0;
}

int burin_win32_unregister_hotkey(HWND hwnd, int32_t id) {
    return UnregisterHotKey(hwnd, (int)id) ? 1 : 0;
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
int burin_win32_load_system_fonts(BurinAtlasHandle *atlas) {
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
    if (g_msg_taskbar_created != 0 && msg == g_msg_taskbar_created) {
        if (g_tray_active && g_pfn_Shell_NotifyIconW) {
            g_tray_nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
            g_pfn_Shell_NotifyIconW(NIM_ADD, &g_tray_nid);
        }
        return 0;
    }

    BurinWin32SurfaceSlot *slot = burin_find_surface_by_hwnd(hwnd);
    uint32_t surf_id = slot ? slot->surface_id : 1U;

    switch (msg) {
        case WM_ERASEBKGND:
            return 1;

        case WM_ACTIVATE: {
            int active = (LOWORD(wp) != WA_INACTIVE) ? 1 : 0;
            if (slot) {
                int focus_turned_on = 0;
                AcquireSRWLockExclusive(&g_uia_lock);
                int prev_focused = slot->is_focused;
                slot->is_focused = active;
                if (active && !prev_focused &&
                    (slot->keyboard_actions_enabled || slot->action_focus_explicit) &&
                    slot->action_surface.focused_action_id != 0U)
                {
                    focus_turned_on = 1;
                }
                ReleaseSRWLockExclusive(&g_uia_lock);
                if (active) {
                    burin_send_etch_focus_surface(slot->surface_id);
                }
                if (focus_turned_on) {
                    burin_raise_uia_focus_if_listening(slot->surface_id);
                }
                burin_refresh_surface_backdrop(slot);
                if (!active && slot->light_dismiss) {
                    ShowWindow(hwnd, SW_HIDE);
                    return 0;
                }
            }
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        }

        case WM_SETFOCUS: {
            if (slot) {
                int focus_turned_on = 0;
                AcquireSRWLockExclusive(&g_uia_lock);
                int prev_focused = slot->is_focused;
                slot->is_focused = 1;
                if (!prev_focused &&
                    (slot->keyboard_actions_enabled || slot->action_focus_explicit) &&
                    slot->action_surface.focused_action_id != 0U)
                {
                    focus_turned_on = 1;
                }
                ReleaseSRWLockExclusive(&g_uia_lock);
                if (focus_turned_on) {
                    burin_raise_uia_focus_if_listening(slot->surface_id);
                }
            }
            return 0;
        }

        case WM_KILLFOCUS: {
            if (slot) {
                AcquireSRWLockExclusive(&g_uia_lock);
                slot->is_focused = 0;
                slot->consumed_keydown_vk = 0U;
                slot->suppress_next_char = 0;
                ReleaseSRWLockExclusive(&g_uia_lock);
            }
            return 0;
        }

        case WM_POWERBROADCAST: {
            int prev_saver = g_battery_saver_active;
            g_battery_saver_active = burin_win32_is_battery_saver_active();
            if (g_battery_saver_active != prev_saver) {
                for (size_t i = 0; i < BURIN_WIN32_MAX_SURFACES; ++i) {
                    if (g_surfaces[i].active) {
                        burin_refresh_surface_backdrop(&g_surfaces[i]);
                        InvalidateRect(g_surfaces[i].hwnd, NULL, FALSE);
                    }
                }
            }
            return TRUE;
        }

        case WM_HOTKEY: {
            if (g_has_custom_callbacks && g_callbacks.on_hotkey) {
                g_callbacks.on_hotkey(g_user_data, (int32_t)wp);
            }
            return 0;
        }

        case BURIN_WM_ACTION_WAKE: {
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        }

        case BURIN_WM_UIA_SET_FOCUS: {
            if (slot) {
                (void)burin_consume_uia_focus_message(slot, wp, lp, 1);
            }
            return 0;
        }

        case BURIN_WM_UIA_INVOKE: {
            if (slot) {
                int valid = 0;
                AcquireSRWLockExclusive(&g_uia_lock);
                if (slot->active && !slot->pending_destroy &&
                    (WPARAM)slot->surface_epoch == wp &&
                    (LPARAM)slot->action_surface.generation == lp)
                {
                    valid = 1;
                }
                ReleaseSRWLockExclusive(&g_uia_lock);
                if (valid && hwnd) {
                    InvalidateRect(hwnd, NULL, FALSE);
                }
            }
            return 0;
        }

        case WM_GETOBJECT: {
            if (slot && slot->active && (LONG)lp == (LONG)BURIN_UIA_ROOT_OBJECT_ID) {
                burin_ensure_uia();
                void *root_prov = burin_win32_get_surface_uia_root_provider(slot->surface_id);
                if (root_prov) {
                    LRESULT res = 0;
                    if (g_pfn_UiaReturnRawElementProvider) {
                        res = g_pfn_UiaReturnRawElementProvider(hwnd, wp, lp, root_prov);
                    }
                    ((const BurinUiaSimpleVtbl *)((BurinUiaRootSubIface *)root_prov)->lpVtbl)->Release(root_prov);
                    if (g_pfn_UiaReturnRawElementProvider) return res;
                }
            }
            return DefWindowProcW(hwnd, msg, wp, lp);
        }

        case BURIN_WM_TRAYICON: {
            UINT ev = (UINT)LOWORD(lp);
            if (ev == WM_RBUTTONUP || ev == WM_CONTEXTMENU) {
                burin_show_tray_context_menu(hwnd);
            } else if (ev == WM_LBUTTONUP || ev == WM_LBUTTONDBLCLK) {
                if (g_has_custom_callbacks && g_callbacks.on_tray_command) {
                    g_callbacks.on_tray_command(g_user_data, 0U);
                }
            }
            return 0;
        }

        case WM_SIZE: {
            uint32_t nw = (uint32_t)LOWORD(lp);
            uint32_t nh = (uint32_t)HIWORD(lp);
            if (slot && slot->in_reposition) {
                return 0;
            }
            if (slot && nw > 0 && nh > 0 && nw <= 8192U && nh <= 8192U &&
                (nw != slot->width || nh != slot->height))
            {
                if (slot->in_frame_callback) {
                    AcquireSRWLockExclusive(&g_uia_lock);
                    slot->pending_width = nw;
                    slot->pending_height = nh;
                    ReleaseSRWLockExclusive(&g_uia_lock);
                } else {
                    uint8_t *nbuf = (uint8_t *)realloc(slot->bgra, (size_t)nw * (size_t)nh * 4);
                    if (nbuf) {
                        float sc = 1.0f;
                        AcquireSRWLockExclusive(&g_uia_lock);
                        slot->bgra = nbuf;
                        slot->width = nw;
                        slot->height = nh;
                        sc = slot->scale;
                        ReleaseSRWLockExclusive(&g_uia_lock);
                        if (slot->surface_id == 1U) {
                            burin_send_viewport(nw, nh, sc);
                        }
                        burin_send_etch_create_surface(slot->surface_id, nw, nh, sc);
                        InvalidateRect(hwnd, NULL, FALSE);
                    }
                }
            }
            return 0;
        }

        case WM_DISPLAYCHANGE:
        case WM_SETTINGCHANGE: {
            if ((msg == WM_DISPLAYCHANGE || wp == SPI_SETWORKAREA) &&
                slot && slot->active && slot->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR)
            {
                (void)burin_win32_reposition_anchored_surface(slot->surface_id);
            }
            return DefWindowProcW(hwnd, msg, wp, lp);
        }

        case WM_DPICHANGED: {
            if (slot && slot->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) {
                (void)burin_win32_reposition_anchored_surface(slot->surface_id);
                return 0;
            }
            UINT dpi_x = LOWORD(wp);
            float nscale = burin_win32_sanitize_scale((float)dpi_x / 96.0f);
            if (slot) {
                AcquireSRWLockExclusive(&g_uia_lock);
                slot->scale = nscale;
                ReleaseSRWLockExclusive(&g_uia_lock);
            }
            const RECT *suggested = (const RECT *)lp;
            if (suggested) {
                UINT dpi_swp_flags = SWP_NOACTIVATE;
                int want_topmost = 0;
                int include_zorder = 0;
                if (slot) {
                    int is_tray_popup = (slot->light_dismiss || slot->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) ? 1 : 0;
                    if (is_tray_popup || slot->topmost) {
                        burin_win32_surface_resolve_zband_inline(
                            is_tray_popup,
                            slot->topmost,
                            IsWindowVisible(hwnd) ? 1 : 0,
                            &want_topmost,
                            &include_zorder
                        );
                    }
                }
                if (!include_zorder) {
                    dpi_swp_flags |= SWP_NOZORDER;
                }
                SetWindowPos(
                    hwnd,
                    include_zorder ? (want_topmost ? HWND_TOPMOST : HWND_NOTOPMOST) : NULL,
                    suggested->left,
                    suggested->top,
                    suggested->right - suggested->left,
                    suggested->bottom - suggested->top,
                    dpi_swp_flags
                );
                if (slot) {
                    slot->is_dirty = 1;
                    burin_win32_sync_surface_timer(slot);
                }
            }
            if (g_atlas && (!slot || slot->surface_id == 1U)) {
                burin_atlas_set_scale_factor(g_atlas, nscale);
            }
            if (slot) {
                uint32_t sw = 0U, sh = 0U;
                float sc = nscale;
                AcquireSRWLockExclusive(&g_uia_lock);
                sw = slot->width;
                sh = slot->height;
                sc = slot->scale;
                ReleaseSRWLockExclusive(&g_uia_lock);
                if (slot->surface_id == 1U) {
                    burin_send_viewport(sw, sh, sc);
                }
                burin_send_etch_create_surface(slot->surface_id, sw, sh, sc);
            }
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
            float sc = slot ? slot->scale : 1.0f;
            float x = burin_phys_to_logical_coord((float)GET_X_LPARAM(lp), sc);
            float y = burin_phys_to_logical_coord((float)GET_Y_LPARAM(lp), sc);
            burin_send_pointer(BURIN_POINTER_MOVE, 0, x, y);
            burin_forward_etch_input(surf_id, BURIN_INPUT_POINTER_MOVE, 0, x, y, 0.0f, 0.0f, 0, NULL, 0);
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
            float sc = slot ? slot->scale : 1.0f;
            float x = burin_phys_to_logical_coord((float)ix, sc);
            float y = burin_phys_to_logical_coord((float)iy, sc);
            if (msg == WM_LBUTTONDOWN && slot && slot->action_surface.count > 0U) {
                size_t ai = slot->action_surface.count;
                while (ai > 0U) {
                    --ai;
                    const BurinWin32ActionItemSlot *ait = &slot->action_surface.items[ai];
                    if (ait->width > 0.0f && ait->height > 0.0f &&
                        x >= ait->x && x < (ait->x + ait->width) &&
                        y >= ait->y && y < (ait->y + ait->height))
                    {
                        if (ait->enabled) {
                            (void)burin_win32_focus_surface_action(slot->surface_id, ait->action_id);
                        }
                        break;
                    }
                }
            }
            burin_send_pointer(BURIN_POINTER_DOWN, btn, x, y);
            burin_forward_etch_input(surf_id, BURIN_INPUT_POINTER_DOWN, btn, x, y, 0.0f, 0.0f, 0, NULL, 0);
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
            float sc = slot ? slot->scale : 1.0f;
            float x = burin_phys_to_logical_coord((float)GET_X_LPARAM(lp), sc);
            float y = burin_phys_to_logical_coord((float)GET_Y_LPARAM(lp), sc);
            burin_send_pointer(BURIN_POINTER_UP, btn, x, y);
            burin_forward_etch_input(surf_id, BURIN_INPUT_POINTER_UP, btn, x, y, 0.0f, 0.0f, 0, NULL, 0);
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        }

        case WM_MOUSEWHEEL: {
            float dy = (float)GET_WHEEL_DELTA_WPARAM(wp) / (float)WHEEL_DELTA;
            POINT pt = { GET_X_LPARAM(lp), GET_Y_LPARAM(lp) };
            ScreenToClient(hwnd, &pt);
            float sc = slot ? slot->scale : 1.0f;
            float x = burin_phys_to_logical_coord((float)pt.x, sc);
            float y = burin_phys_to_logical_coord((float)pt.y, sc);
            burin_forward_etch_input(surf_id, BURIN_INPUT_SCROLL, 0, x, y, 0.0f, dy, 0, NULL, 0);
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;
        }

        case WM_KEYDOWN:
        case WM_SYSKEYDOWN: {
            if (wp == VK_ESCAPE && slot && slot->light_dismiss) {
                ShowWindow(hwnd, SW_HIDE);
                return 0;
            }
            uint8_t mods = burin_win32_key_mods();
            if (msg == WM_KEYDOWN && (mods & BURIN_MOD_CTRL) != 0 && (mods & BURIN_MOD_ALT) == 0) {
                if (wp == 'V') {
                    uint8_t clip_buf[BURIN_CLIPBOARD_MAX_UTF8];
                    size_t n = burin_win32_get_clipboard_utf8(hwnd, clip_buf, sizeof(clip_buf));
                    if (n > 0) {
                        memcpy(g_clipboard_utf8, clip_buf, n);
                        g_clipboard_utf8_len = n;
                        burin_forward_etch_utf8_stream(surf_id, mods, clip_buf, n);
                    }
                    burin_forward_etch_input(surf_id, BURIN_INPUT_KEY_DOWN, mods, 0.0f, 0.0f, 0.0f, 0.0f, (uint32_t)wp, NULL, 0);
                    InvalidateRect(hwnd, NULL, FALSE);
                    return 0;
                } else if (wp == 'C' || wp == 'X') {
                    burin_forward_etch_input(surf_id, BURIN_INPUT_KEY_DOWN, mods, 0.0f, 0.0f, 0.0f, 0.0f, (uint32_t)wp, NULL, 0);
                    InvalidateRect(hwnd, NULL, FALSE);
                    return 0;
                }
            }
            if (msg == WM_KEYDOWN && slot && slot->keyboard_actions_enabled &&
                slot->action_surface.count > 0U &&
                (mods & (BURIN_MOD_CTRL | BURIN_MOD_ALT | BURIN_MOD_SUPER)) == 0)
            {
                int consumed_action_key = 0;
                if (wp == VK_TAB) {
                    int delta = ((mods & BURIN_MOD_SHIFT) != 0) ? -1 : 1;
                    (void)burin_win32_navigate_surface_action(slot->surface_id, delta);
                    slot->suppress_next_char = 1;
                    consumed_action_key = 1;
                } else if (wp == VK_DOWN || wp == VK_RIGHT) {
                    (void)burin_win32_navigate_surface_action(slot->surface_id, 1);
                    consumed_action_key = 1;
                } else if (wp == VK_UP || wp == VK_LEFT) {
                    (void)burin_win32_navigate_surface_action(slot->surface_id, -1);
                    consumed_action_key = 1;
                } else if (wp == VK_RETURN || wp == VK_SPACE) {
                    (void)burin_win32_invoke_focused_surface_action(
                        slot->surface_id,
                        (uint8_t)BURIN_ACTION_SOURCE_KEYBOARD
                    );
                    slot->suppress_next_char = 1;
                    consumed_action_key = 1;
                }
                if (consumed_action_key) {
                    slot->consumed_keydown_vk = (uint32_t)wp;
                    InvalidateRect(hwnd, NULL, FALSE);
                    return 0;
                }
            }
            burin_forward_etch_input(surf_id, BURIN_INPUT_KEY_DOWN, mods, 0.0f, 0.0f, 0.0f, 0.0f, (uint32_t)wp, NULL, 0);
            InvalidateRect(hwnd, NULL, FALSE);
            if (msg == WM_SYSKEYDOWN) return DefWindowProcW(hwnd, msg, wp, lp);
            return 0;
        }

        case WM_KEYUP:
        case WM_SYSKEYUP: {
            if (msg == WM_KEYUP && slot && slot->consumed_keydown_vk != 0U &&
                slot->consumed_keydown_vk == (uint32_t)wp)
            {
                slot->consumed_keydown_vk = 0U;
                return 0;
            }
            uint8_t mods = burin_win32_key_mods();
            burin_forward_etch_input(surf_id, BURIN_INPUT_KEY_UP, mods, 0.0f, 0.0f, 0.0f, 0.0f, (uint32_t)wp, NULL, 0);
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
                    int handled_result = 0;
                    if ((lp & GCS_RESULTSTR) != 0) {
                        LONG res_bytes = g_pfn_ImmGetCompositionStringW(himc, GCS_RESULTSTR, NULL, 0);
                        if (res_bytes > 0) {
                            WCHAR stack_wres[BURIN_IME_MAX_WCHARS];
                            WCHAR *heap_wres = NULL;
                            WCHAR *wres = stack_wres;
                            DWORD fetch_b = (DWORD)res_bytes;
                            if (fetch_b > (DWORD)(BURIN_IME_MAX_WCHARS * sizeof(WCHAR))) {
                                heap_wres = (WCHAR *)malloc((size_t)fetch_b);
                                if (heap_wres) {
                                    wres = heap_wres;
                                } else {
                                    fetch_b = 0;
                                }
                            }
                            LONG got_b = fetch_b > 0
                                ? g_pfn_ImmGetCompositionStringW(himc, GCS_RESULTSTR, wres, fetch_b)
                                : 0;
                            if (got_b > 0) {
                                size_t wlen = (size_t)got_b / sizeof(WCHAR);
                                size_t u8_cap = wlen * 4U + 1U;
                                uint8_t stack_u8[BURIN_IME_MAX_UTF8];
                                uint8_t *heap_u8 = NULL;
                                uint8_t *res_utf8 = stack_u8;
                                if (u8_cap > sizeof(stack_u8)) {
                                    heap_u8 = (uint8_t *)malloc(u8_cap);
                                    if (heap_u8) {
                                        res_utf8 = heap_u8;
                                    } else {
                                        u8_cap = 0;
                                    }
                                }
                                if (u8_cap > 0) {
                                    size_t u8_len = burin_utf16_slice_to_utf8(wres, wlen, res_utf8, u8_cap);
                                    if (u8_len > 0) {
                                        burin_forward_etch_utf8_stream(surf_id, 0, res_utf8, u8_len);
                                        handled_result = 1;
                                    }
                                }
                                free(heap_u8);
                            }
                            free(heap_wres);
                        }
                        g_ime_comp_utf8_len = 0;
                        InvalidateRect(hwnd, NULL, FALSE);
                    }
                    g_pfn_ImmReleaseContext(hwnd, himc);
                    if (handled_result) {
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
            if (slot && slot->suppress_next_char) {
                slot->suppress_next_char = 0;
                return 0;
            }
            uint16_t unit = (uint16_t)wp;
            /* Filter ASCII control characters (Ctrl+C/V/X, Backspace, Escape) while keeping BMP + surrogates */
            if ((unit < 0x20U && unit != (uint16_t)'\t' && unit != (uint16_t)'\n') || unit == 0x7FU) {
                g_hi_surrogate = 0;
                return 0;
            }
            uint8_t utf8[4];
            size_t n = burin_utf16_to_utf8(unit, utf8);
            if (n > 0) {
                burin_forward_etch_input(surf_id, BURIN_INPUT_TEXT, 0, 0.0f, 0.0f, 0.0f, 0.0f, 0, utf8, (uint8_t)n);
                burin_append_local_clipboard_cache(utf8, n);
                InvalidateRect(hwnd, NULL, FALSE);
            }
            return 0;
        }

        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC hdc = BeginPaint(hwnd, &ps);
            if (slot && slot->bgra && slot->width > 0 && slot->height > 0) {
                slot->in_frame_callback = 1;
                if (g_has_custom_callbacks && g_callbacks.on_frame) {
                    g_callbacks.on_frame(
                        g_user_data,
                        slot->surface_id,
                        slot->bgra,
                        slot->width,
                        slot->height,
                        slot->scale,
                        slot->is_focused,
                        g_battery_saver_active
                    );
                } else if (slot->scene.count) {
                    burin_win32_rasterize_kernel_frame(slot, NULL, 0);
                } else if (g_kernel) {
                    uint64_t dt_ns = 16666666ULL;
                    LARGE_INTEGER now_qpc;
                    if (g_qpc_freq.QuadPart == 0) {
                        QueryPerformanceFrequency(&g_qpc_freq);
                    }
                    if (g_qpc_freq.QuadPart > 0 && QueryPerformanceCounter(&now_qpc)) {
                        if (g_qpc_last.QuadPart > 0 && now_qpc.QuadPart > g_qpc_last.QuadPart) {
                            uint64_t ticks = (uint64_t)(now_qpc.QuadPart - g_qpc_last.QuadPart);
                            uint64_t freq = (uint64_t)g_qpc_freq.QuadPart;
                            dt_ns = (ticks * 1000000000ULL) / freq;
                            if (dt_ns < 100000ULL) dt_ns = 100000ULL;
                            if (dt_ns > 100000000ULL) dt_ns = 100000000ULL;
                        }
                        g_qpc_last = now_qpc;
                    }
                    uint32_t kcount = burin_kernel_step(g_kernel, dt_ns);
                    burin_win32_rasterize_kernel_frame(slot, burin_kernel_draw_list_ptr(g_kernel), kcount);
                }
                slot->in_frame_callback = 0;
                if (slot->pending_destroy) {
                    size_t sidx = (size_t)(slot - &g_surfaces[0]);
                    AcquireSRWLockExclusive(&g_uia_lock);
                    slot->surface_epoch = g_next_surface_epoch++;
                    burin_retire_slot_uia_providers_locked(sidx);
                    burin_win32_release_layered_dib(slot);
                    burin_win32_action_surface_deinit(&slot->action_surface);
                    uint8_t *bgra_to_free = slot->bgra;
                    free(slot->scene.items);
                    memset(slot, 0, sizeof(*slot));
                    ReleaseSRWLockExclusive(&g_uia_lock);
                    free(bgra_to_free);
                } else {
                    if (slot->bgra && slot->width > 0 && slot->height > 0) {
                        int presented = 1;
                        if (burin_win32_surface_present_mode_inline(slot->layered_alpha) == BURIN_PRESENT_LAYERED_ALPHA) {
                            presented = burin_win32_present_layered_surface(slot);
                        } else {
                            BITMAPINFO bmi;
                            memset(&bmi, 0, sizeof(bmi));
                            bmi.bmiHeader.biSize        = sizeof(BITMAPINFOHEADER);
                            bmi.bmiHeader.biWidth       = (LONG)slot->width;
                            bmi.bmiHeader.biHeight      = -(LONG)slot->height; /* top-down premultiplied BGRA8 DIB */
                            bmi.bmiHeader.biPlanes      = 1;
                            bmi.bmiHeader.biBitCount    = 32;
                            bmi.bmiHeader.biCompression = BI_RGB;
                            StretchDIBits(
                                hdc,
                                0, 0, (int)slot->width, (int)slot->height,
                                0, 0, (int)slot->width, (int)slot->height,
                                slot->bgra, &bmi, DIB_RGB_COLORS, SRCCOPY
                            );
                        }
                        slot->is_dirty = presented ? 0 : 1;
                        burin_win32_sync_surface_timer(slot);
                    }
                    int reposition_done = 0;
                    if (slot->pending_reposition) {
                        slot->pending_reposition = 0;
                        if (burin_win32_reposition_anchored_surface(slot->surface_id)) {
                            AcquireSRWLockExclusive(&g_uia_lock);
                            slot->pending_width = 0;
                            slot->pending_height = 0;
                            ReleaseSRWLockExclusive(&g_uia_lock);
                            reposition_done = 1;
                        } else if (slot->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) {
                            slot->pending_reposition = 1;
                        }
                    }
                    if (!reposition_done && slot->pending_width > 0 && slot->pending_height > 0) {
                        AcquireSRWLockExclusive(&g_uia_lock);
                        uint32_t pw = slot->pending_width;
                        uint32_t ph = slot->pending_height;
                        slot->pending_width = 0;
                        slot->pending_height = 0;
                        ReleaseSRWLockExclusive(&g_uia_lock);
                        if (pw <= BURIN_MAX_SURFACE_DIM && ph <= BURIN_MAX_SURFACE_DIM) {
                            uint8_t *nbuf = (uint8_t *)realloc(slot->bgra, (size_t)pw * (size_t)ph * 4);
                            if (nbuf) {
                                memset(nbuf, 0, (size_t)pw * (size_t)ph * 4);
                                float sc = 1.0f;
                                AcquireSRWLockExclusive(&g_uia_lock);
                                slot->bgra = nbuf;
                                slot->width = pw;
                                slot->height = ph;
                                sc = slot->scale;
                                ReleaseSRWLockExclusive(&g_uia_lock);
                                if (slot->surface_id == 1U) {
                                    burin_send_viewport(pw, ph, sc);
                                }
                                burin_send_etch_create_surface(slot->surface_id, pw, ph, sc);
                                InvalidateRect(hwnd, NULL, FALSE);
                            }
                        }
                    }
                    uint64_t paint_epoch = 0ULL;
                    int should_auto_drain = 0;
                    AcquireSRWLockExclusive(&g_uia_lock);
                    if (slot->active && !slot->pending_destroy && !slot->client_polls_actions) {
                        paint_epoch = slot->surface_epoch;
                        should_auto_drain = 1;
                    }
                    ReleaseSRWLockExclusive(&g_uia_lock);

                    if (should_auto_drain) {
                        BurinWin32ActionEvent aev;
                        int dispatched_any = 0;
                        int more_remaining = 0;
                        for (size_t step = 0U; step < BURIN_WIN32_ACTION_INBOX_CAP; ++step) {
                            int got = 0;
                            AcquireSRWLockExclusive(&g_uia_lock);
                            if (slot->active && !slot->pending_destroy &&
                                !slot->client_polls_actions &&
                                slot->surface_epoch == paint_epoch)
                            {
                                got = burin_win32_action_surface_poll_validated(&slot->action_surface, &aev);
                            }
                            ReleaseSRWLockExclusive(&g_uia_lock);
                            if (!got) break;
                            burin_raise_uia_invoked_if_listening(aev.surface_id, aev.action_id);
                            if (!burin_win32_forward_action_to_input(&aev)) break;
                            dispatched_any = 1;
                            if (step + 1U == BURIN_WIN32_ACTION_INBOX_CAP) {
                                more_remaining = 1;
                            }
                        }
                        if ((dispatched_any || more_remaining) && IsWindow(hwnd)) {
                            InvalidateRect(hwnd, NULL, FALSE);
                        }
                    }
                }
            }
            EndPaint(hwnd, &ps);
            return 0;
        }

        case WM_WINDOWPOSCHANGED: {
            /* WM_SHOWWINDOW arrives before WS_VISIBLE changes and SetWindowPos(SWP_SHOWWINDOW) never sends it,
             * so resync the demand-driven timer here, after the visibility bit is final. */
            const WINDOWPOS *pos = (const WINDOWPOS *)lp;
            if (slot && pos && (pos->flags & (SWP_SHOWWINDOW | SWP_HIDEWINDOW))) {
                if (pos->flags & SWP_SHOWWINDOW) {
                    slot->is_dirty = 1;
                }
                burin_win32_sync_surface_timer(slot);
            }
            return DefWindowProcW(hwnd, msg, wp, lp);
        }

        case WM_TIMER:
            if (slot && burin_win32_image_atlas_needs_redraw(slot)) {
                slot->is_dirty = 1;
            }
            if (slot && slot->demand_driven_timer) {
                int visible_now = IsWindowVisible(hwnd) ? 1 : 0;
                slot->is_visible = visible_now;
                if (!visible_now || (!slot->is_dirty && !slot->is_animating)) {
                    burin_win32_sync_surface_timer(slot);
                    return 0;
                }
            }
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;

        case WM_CLOSE:
            if (slot && slot->light_dismiss) {
                slot->is_visible = 0;
                ShowWindow(hwnd, SW_HIDE);
                burin_win32_sync_surface_timer(slot);
                return 0;
            }
            DestroyWindow(hwnd);
            return 0;

        case WM_DESTROY:
            if (slot && slot->timer_armed) {
                (void)KillTimer(hwnd, (UINT_PTR)slot->surface_id);
                slot->timer_armed = 0;
            }
            if (g_pfn_UiaReturnRawElementProvider && hwnd) {
                (void)g_pfn_UiaReturnRawElementProvider(hwnd, 0, 0, NULL);
            }
            if (slot) {
                size_t sidx = (size_t)(slot - &g_surfaces[0]);
                AcquireSRWLockExclusive(&g_uia_lock);
                slot->surface_epoch = g_next_surface_epoch++;
                burin_retire_slot_uia_providers_locked(sidx);
                if (slot->in_frame_callback) {
                    slot->pending_destroy = 1;
                    slot->hwnd = NULL;
                    slot->active = 0;
                    ReleaseSRWLockExclusive(&g_uia_lock);
                } else {
                    burin_win32_release_layered_dib(slot);
                    burin_win32_action_surface_deinit(&slot->action_surface);
                    uint8_t *bgra_to_free = slot->bgra;
                    free(slot->scene.items);
                    memset(slot, 0, sizeof(*slot));
                    ReleaseSRWLockExclusive(&g_uia_lock);
                    free(bgra_to_free);
                }
            }
            if (!g_shutting_down && burin_active_surface_count() == 0) {
                burin_win32_tray_destroy();
                PostQuitMessage(0);
            }
            return 0;

        default:
            return DefWindowProcW(hwnd, msg, wp, lp);
    }
}


static int burin_ensure_window_class(void) {
    if (g_wndclass_atom != 0) return 1;
    if (!g_active_cursor) {
        g_active_cursor = LoadCursorW(NULL, MAKEINTRESOURCEW(32512));
    }
    WNDCLASSW wc;
    memset(&wc, 0, sizeof(wc));
    wc.style         = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc   = burin_wndproc;
    wc.hInstance     = GetModuleHandleW(NULL);
    wc.hCursor       = g_active_cursor;
    wc.lpszClassName = L"BurinWin32Host";
    g_wndclass_atom  = RegisterClassW(&wc);
    return g_wndclass_atom != 0 ? 1 : 0;
}



BURIN_WIN32_INTERNAL void burin_win32_release_layered_dib(BurinWin32SurfaceSlot *slot) {
    if (!slot) return;
    if (slot->layered_dib) {
        DeleteObject(slot->layered_dib);
        slot->layered_dib = NULL;
    }
    slot->layered_dib_bits = NULL;
    slot->layered_dib_w = 0U;
    slot->layered_dib_h = 0U;
}

static int burin_win32_ensure_layered_dib(BurinWin32SurfaceSlot *slot, uint32_t w, uint32_t h) {
    if (!slot || w == 0U || h == 0U || w > BURIN_MAX_SURFACE_DIM || h > BURIN_MAX_SURFACE_DIM) return 0;
    if (slot->layered_dib && slot->layered_dib_bits && slot->layered_dib_w == w && slot->layered_dib_h == h) {
        return 1;
    }
    burin_win32_release_layered_dib(slot);

    BITMAPINFO bmi;
    memset(&bmi, 0, sizeof(bmi));
    bmi.bmiHeader.biSize        = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth       = (LONG)w;
    bmi.bmiHeader.biHeight      = -(LONG)h; /* top-down 32bpp premultiplied BGRA */
    bmi.bmiHeader.biPlanes      = 1;
    bmi.bmiHeader.biBitCount    = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    void *bits = NULL;
    HDC screen_dc = GetDC(NULL);
    HBITMAP dib = CreateDIBSection(screen_dc, &bmi, DIB_RGB_COLORS, &bits, NULL, 0U);
    if (screen_dc) ReleaseDC(NULL, screen_dc);
    if (!dib || !bits) {
        if (dib) DeleteObject(dib);
        return 0;
    }
    slot->layered_dib      = dib;
    slot->layered_dib_bits = bits;
    slot->layered_dib_w    = w;
    slot->layered_dib_h    = h;
    return 1;
}

BURIN_WIN32_INTERNAL int burin_win32_present_layered_surface(BurinWin32SurfaceSlot *slot) {
    if (!slot || !slot->hwnd || !slot->bgra || slot->width == 0U || slot->height == 0U) return 0;
    if (!burin_win32_ensure_layered_dib(slot, slot->width, slot->height)) return 0;

    memcpy(slot->layered_dib_bits, slot->bgra, (size_t)slot->width * (size_t)slot->height * 4U);
    HDC mem_dc = CreateCompatibleDC(NULL);
    if (!mem_dc) return 0;
    HGDIOBJ old_obj = SelectObject(mem_dc, slot->layered_dib);

    SIZE sz;
    sz.cx = (LONG)slot->width;
    sz.cy = (LONG)slot->height;
    POINT pt_src;
    pt_src.x = 0;
    pt_src.y = 0;
    BLENDFUNCTION bf;
    bf.BlendOp             = AC_SRC_OVER;
    bf.BlendFlags          = 0;
    bf.SourceConstantAlpha = 255;
    bf.AlphaFormat         = AC_SRC_ALPHA;

    BOOL ok = UpdateLayeredWindow(slot->hwnd, NULL, NULL, &sz, mem_dc, &pt_src, 0, &bf, ULW_ALPHA);
    SelectObject(mem_dc, old_obj);
    DeleteDC(mem_dc);
    return ok ? 1 : 0;
}

BURIN_WIN32_INTERNAL void burin_win32_sync_surface_timer(BurinWin32SurfaceSlot *slot) {
    if (!slot || !slot->hwnd) return;
    int visible_now = IsWindowVisible(slot->hwnd) ? 1 : 0;
    slot->is_visible = visible_now;
    BurinWin32SurfacePolicyState pol;
    pol.layered_alpha       = slot->layered_alpha;
    pol.demand_driven_timer = slot->demand_driven_timer;
    pol.topmost             = slot->topmost;
    pol.visible             = visible_now;
    pol.dirty               = slot->is_dirty;
    pol.animating           = slot->is_animating;
    pol.timer_armed         = slot->timer_armed;

    int want_timer = burin_win32_surface_should_arm_timer_inline(&pol);
    if (want_timer && !slot->timer_armed) {
        uint32_t interval_ms = (slot->timer_interval_ms > 0U) ? slot->timer_interval_ms : 16U;
        if (SetTimer(slot->hwnd, (UINT_PTR)slot->surface_id, (UINT)interval_ms, NULL) != 0) {
            slot->timer_armed = 1;
        }
    } else if (!want_timer && slot->timer_armed) {
        (void)KillTimer(slot->hwnd, (UINT_PTR)slot->surface_id);
        slot->timer_armed = 0;
    }
}

int burin_win32_invalidate_surface(uint32_t surface_id) {
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (!slot || !slot->hwnd) return 0;
    slot->is_dirty = 1;
    burin_win32_sync_surface_timer(slot);
    if (IsWindowVisible(slot->hwnd)) {
        InvalidateRect(slot->hwnd, NULL, FALSE);
    }
    return 1;
}

int burin_win32_set_surface_instances(uint32_t surface_id, const BurinInstance *instances, uint32_t count) {
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (!slot || slot->pending_destroy || !slot->hwnd ||
        GetWindowThreadProcessId(slot->hwnd, NULL) != GetCurrentThreadId() ||
        (g_has_custom_callbacks && g_callbacks.on_frame) ||
        burin_desktop_scene_set(&slot->scene, instances, count) != 0) return 0;
    return burin_win32_invalidate_surface(surface_id);
}

int burin_win32_set_surface_image_atlas(uint32_t surface_id, const BurinImageAtlasHandle *atlas) {
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (!slot || slot->pending_destroy) return 0;
    if (burin_desktop_image_bind(&slot->image_atlas, atlas) != 0) return 0;
    slot->is_dirty = 1;
    if (slot->hwnd) {
        burin_win32_sync_surface_timer(slot);
        if (IsWindowVisible(slot->hwnd)) {
            InvalidateRect(slot->hwnd, NULL, FALSE);
        }
    }
    return 1;
}

int burin_win32_set_surface_animating(uint32_t surface_id, int animating) {
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (!slot || !slot->hwnd) return 0;
    slot->is_animating = animating ? 1 : 0;
    if (slot->is_animating) {
        slot->is_dirty = 1;
    }
    burin_win32_sync_surface_timer(slot);
    return 1;
}

int burin_win32_create_surface_window(uint32_t surface_id, const BurinWin32Config *cfg) {
    return burin_win32_create_surface_window_ex(surface_id, cfg, NULL);
}

int burin_win32_create_surface_window_ex(
    uint32_t                        surface_id,
    const BurinWin32Config         *cfg,
    const BurinWin32SurfaceOptions *opts
) {
    if (surface_id == 0 || burin_find_surface_by_id(surface_id) != NULL) return 0;
    if (!burin_ensure_window_class()) return 0;

    BurinWin32SurfaceSlot *slot = NULL;
    for (size_t i = 0; i < BURIN_WIN32_MAX_SURFACES; ++i) {
        if (!g_surfaces[i].active && !g_surfaces[i].pending_destroy && !g_surfaces[i].in_frame_callback) {
            slot = &g_surfaces[i];
            break;
        }
    }
    if (!slot) return 0;

    uint32_t log_w = (cfg && cfg->width > 0) ? cfg->width : 960U;
    uint32_t log_h = (cfg && cfg->height > 0) ? cfg->height : 540U;
    if (log_w > BURIN_MAX_SURFACE_DIM || log_h > BURIN_MAX_SURFACE_DIM) return 0;

    int is_light_dismiss = 0;
    int is_borderless = 0;
    int is_layered_alpha = 0;
    int is_demand_driven = 0;
    int is_topmost = 0;
    BurinWin32SurfaceAnchor anchor = BURIN_ANCHOR_DEFAULT;
    uint32_t anchor_inset_px = BURIN_DEFAULT_TRAY_INSET_PX;
    burin_decode_surface_options(
        cfg, opts,
        &is_light_dismiss, &is_borderless, &anchor, &anchor_inset_px,
        &is_layered_alpha, &is_demand_driven, &is_topmost
    );

    int is_tray_popup = (is_light_dismiss || anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) ? 1 : 0;
    int init_x = CW_USEDEFAULT;
    int init_y = CW_USEDEFAULT;
    uint32_t w = log_w;
    uint32_t h = log_h;
    float init_scale = 1.0f;

    if (anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) {
        BurinWin32Rect wa;
        float primary_scale = 1.0f;
        BurinWin32TrayPlacement placement;
        burin_query_primary_monitor_work_area_and_scale(&wa, &primary_scale, NULL);
        if (burin_win32_compute_primary_work_area_placement(&wa, primary_scale, log_w, log_h, anchor_inset_px, &placement)) {
            init_x     = (int)placement.x;
            init_y     = (int)placement.y;
            w          = placement.phys_width;
            h          = placement.phys_height;
            init_scale = placement.scale_factor;
        }
    } else if (is_borderless) {
        /* Win32 ignores CW_USEDEFAULT for WS_POPUP windows; center unanchored popups in the primary work area. */
        BurinWin32Rect wa;
        float primary_scale = 1.0f;
        burin_query_primary_monitor_work_area_and_scale(&wa, &primary_scale, NULL);
        int64_t wa_w64 = (int64_t)wa.right - (int64_t)wa.left;
        int64_t wa_h64 = (int64_t)wa.bottom - (int64_t)wa.top;
        int64_t cx64 = (int64_t)wa.left + ((wa_w64 > (int64_t)w) ? ((wa_w64 - (int64_t)w) / 2) : 0);
        int64_t cy64 = (int64_t)wa.top + ((wa_h64 > (int64_t)h) ? ((wa_h64 - (int64_t)h) / 2) : 0);
        init_x = (int)cx64;
        init_y = (int)cy64;
    }

    if (w > BURIN_MAX_SURFACE_DIM || h > BURIN_MAX_SURFACE_DIM) return 0;
    uint8_t *bgra = (uint8_t *)malloc((size_t)w * (size_t)h * 4);
    if (!bgra) return 0;
    memset(bgra, 0, (size_t)w * (size_t)h * 4);

    WCHAR title_w[128];
    const char *title_u8 = (cfg && cfg->title_utf8) ? cfg->title_utf8 : "Burin Win32 Host";
    burin_utf8_to_utf16_slice(
        (const uint8_t *)title_u8,
        strlen(title_u8),
        title_w,
        sizeof(title_w) / sizeof(WCHAR)
    );

    DWORD ex_style = is_tray_popup ? WS_EX_TOOLWINDOW : WS_EX_APPWINDOW;
    if (is_tray_popup || is_topmost) ex_style |= WS_EX_TOPMOST;
    if (is_layered_alpha) ex_style |= WS_EX_LAYERED;
    DWORD style = is_borderless ? WS_POPUP : WS_OVERLAPPEDWINDOW;

    AcquireSRWLockExclusive(&g_uia_lock);
    slot->active                      = 1;
    slot->surface_id                  = surface_id;
    slot->hwnd                        = NULL;
    slot->bgra                        = bgra;
    slot->width                       = w;
    slot->height                      = h;
    slot->logical_width               = log_w;
    slot->logical_height              = log_h;
    slot->scale                       = init_scale;
    slot->backdrop_mode               = cfg ? cfg->backdrop_mode : BURIN_BACKDROP_ACRYLIC;
    slot->dark_mode                   = cfg ? cfg->dark_mode : 1;
    slot->light_dismiss               = is_light_dismiss;
    slot->borderless                  = is_borderless;
    slot->layered_alpha               = is_layered_alpha;
    slot->demand_driven_timer         = is_demand_driven;
    slot->topmost                     = is_topmost;
    slot->is_visible                  = 0;
    slot->is_dirty                    = 1;
    slot->is_animating                = 0;
    slot->timer_armed                 = 0;
    slot->timer_interval_ms           = (cfg && cfg->timer_interval_ms > 0) ? cfg->timer_interval_ms : 16U;
    slot->layered_dib                 = NULL;
    slot->layered_dib_bits            = NULL;
    slot->layered_dib_w               = 0U;
    slot->layered_dib_h               = 0U;
    slot->anchor                      = anchor;
    slot->anchor_inset_px             = anchor_inset_px;
    slot->solid_tint_abgr             = (cfg && cfg->solid_tint_abgr != 0) ? cfg->solid_tint_abgr : 0xFF141210U;
    slot->acrylic_tint_abgr           = (cfg && cfg->acrylic_tint_abgr != 0) ? cfg->acrylic_tint_abgr : 0xCC16120EU;
    slot->is_focused                  = 0;
    slot->using_solid_fallback        = 0;
    slot->client_polls_actions        = 0;
    slot->keyboard_actions_enabled    = 0;
    slot->action_focus_explicit       = 0;
    slot->suppress_next_char          = 0;
    slot->consumed_keydown_vk         = 0U;
    slot->has_pending_uia_focus       = 0;
    slot->pending_uia_focus_epoch     = 0ULL;
    slot->pending_uia_focus_gen       = 0ULL;
    slot->pending_uia_focus_action_id = 0U;
    slot->surface_epoch               = g_next_surface_epoch++;
    memcpy(slot->title_w, title_w, sizeof(title_w));
    burin_win32_action_surface_init(&slot->action_surface, surface_id);
    ReleaseSRWLockExclusive(&g_uia_lock);

    HWND hwnd = CreateWindowExW(
        ex_style,
        L"BurinWin32Host",
        title_w,
        style,
        init_x, init_y,
        (int)w, (int)h,
        NULL, NULL, GetModuleHandleW(NULL), NULL
    );
    if (!hwnd) {
        AcquireSRWLockExclusive(&g_uia_lock);
        burin_win32_action_surface_deinit(&slot->action_surface);
        free(slot->scene.items);
        memset(slot, 0, sizeof(*slot));
        ReleaseSRWLockExclusive(&g_uia_lock);
        free(bgra);
        return 0;
    }
    AcquireSRWLockExclusive(&g_uia_lock);
    slot->hwnd = hwnd;
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) {
        if (!burin_win32_reposition_anchored_surface(surface_id)) {
            uint32_t sw = 0U, sh = 0U;
            float sc = 1.0f;
            AcquireSRWLockExclusive(&g_uia_lock);
            sw = slot->width;
            sh = slot->height;
            sc = slot->scale;
            ReleaseSRWLockExclusive(&g_uia_lock);
            if (g_atlas && surface_id == 1U) {
                (void)burin_atlas_set_scale_factor(g_atlas, sc);
            }
            if (surface_id == 1U) {
                burin_send_viewport(sw, sh, sc);
            }
            burin_send_etch_create_surface(surface_id, sw, sh, sc);
        }
    } else {
        float queried_scale = burin_query_window_dpi_scale(hwnd);
        uint32_t sw = 0U, sh = 0U;
        AcquireSRWLockExclusive(&g_uia_lock);
        slot->scale = queried_scale;
        sw = slot->width;
        sh = slot->height;
        ReleaseSRWLockExclusive(&g_uia_lock);
        if (g_atlas && surface_id == 1U) {
            (void)burin_atlas_set_scale_factor(g_atlas, queried_scale);
        }
        if (surface_id == 1U) {
            burin_send_viewport(sw, sh, queried_scale);
        }
        burin_send_etch_create_surface(surface_id, sw, sh, queried_scale);
    }

    g_battery_saver_active = burin_win32_is_battery_saver_active();
    burin_refresh_surface_backdrop(slot);

    burin_win32_sync_surface_timer(slot);
    return 1;
}


int burin_win32_show_surface_window(uint32_t surface_id, int show) {
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (!slot || !slot->hwnd) return 0;
    if (show && slot->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) {
        (void)burin_win32_reposition_anchored_surface(surface_id);
    }
    slot->is_visible = show ? 1 : 0;
    if (show) {
        slot->is_dirty = 1;
    } else {
        AcquireSRWLockExclusive(&g_uia_lock);
        slot->is_focused = 0;
        ReleaseSRWLockExclusive(&g_uia_lock);
    }
    ShowWindow(slot->hwnd, show ? SW_SHOW : SW_HIDE);
    burin_win32_sync_surface_timer(slot);
    if (show) {
        InvalidateRect(slot->hwnd, NULL, FALSE);
        SetForegroundWindow(slot->hwnd);
        SetFocus(slot->hwnd);
    }
    return 1;
}

int burin_win32_destroy_surface_window(uint32_t surface_id) {
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (!slot || !slot->hwnd) return 0;
    DestroyWindow(slot->hwnd);
    return 1;
}

HWND burin_win32_get_surface_hwnd(uint32_t surface_id) {
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    return slot ? slot->hwnd : NULL;
}

int burin_win32_run(const BurinWin32Config *cfg, const BurinWin32Callbacks *cb) {
    if (g_run_active) return 1;
    uint32_t init_w = (cfg && cfg->width > 0) ? cfg->width : 960U;
    uint32_t init_h = (cfg && cfg->height > 0) ? cfg->height : 540U;
    if (init_w > BURIN_MAX_SURFACE_DIM || init_h > BURIN_MAX_SURFACE_DIM) return 1;

    g_run_active = 1;
    g_shutting_down = 0;
    burin_enable_per_monitor_dpi_v2();
    memset(&g_callbacks, 0, sizeof(g_callbacks));
    if (cb) {
        g_callbacks = *cb;
        g_has_custom_callbacks = 1;
    } else {
        g_has_custom_callbacks = 0;
    }
    g_user_data = cfg ? cfg->user_data : NULL;

    if (!g_has_custom_callbacks || !g_callbacks.on_frame) {
        g_kernel = burin_kernel_create(init_w, init_h);
        g_etch   = burin_etch_create(init_w, init_h);
        g_atlas  = burin_atlas_create();
        if (!g_kernel || !g_etch || !g_atlas) {
            burin_atlas_destroy(g_atlas);
            burin_etch_destroy(g_etch);
            burin_kernel_destroy(g_kernel);
            g_atlas = NULL;
            g_etch = NULL;
            g_kernel = NULL;
            memset(&g_callbacks, 0, sizeof(g_callbacks));
            g_has_custom_callbacks = 0;
            g_user_data = NULL;
            g_run_active = 0;
            return 1;
        }
        burin_atlas_set_scale_factor(g_atlas, 1.0f);
        (void)burin_win32_load_system_fonts(g_atlas);
    }

    if (burin_find_surface_by_id(1U) == NULL) {
        if (!burin_win32_create_surface_window(1U, cfg)) {
            if (g_atlas) burin_atlas_destroy(g_atlas);
            if (g_etch) burin_etch_destroy(g_etch);
            if (g_kernel) burin_kernel_destroy(g_kernel);
            g_atlas = NULL;
            g_etch = NULL;
            g_kernel = NULL;
            memset(&g_callbacks, 0, sizeof(g_callbacks));
            g_has_custom_callbacks = 0;
            g_user_data = NULL;
            g_run_active = 0;
            return 1;
        }
    }
    burin_win32_show_surface_window(1U, 1);

    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    g_shutting_down = 1;
    burin_win32_tray_destroy();
    for (size_t i = 0; i < BURIN_WIN32_MAX_SURFACES; ++i) {
        HWND hwnd_to_destroy = NULL;
        AcquireSRWLockExclusive(&g_uia_lock);
        hwnd_to_destroy = g_surfaces[i].hwnd;
        ReleaseSRWLockExclusive(&g_uia_lock);
        if (hwnd_to_destroy) {
            DestroyWindow(hwnd_to_destroy);
        }
        AcquireSRWLockExclusive(&g_uia_lock);
        BurinWin32SurfaceSlot *slot = &g_surfaces[i];
        slot->surface_epoch = g_next_surface_epoch++;
        if (slot->surface_id != 0U) {
            burin_uia_retire_surface_providers(slot->surface_id, 1);
        }
        burin_retire_slot_uia_providers_locked(i);
        uint8_t *bgra_to_free = slot->bgra;
        free(slot->scene.items);
        memset(slot, 0, sizeof(*slot));
        ReleaseSRWLockExclusive(&g_uia_lock);
        if (bgra_to_free) {
            free(bgra_to_free);
        }
    }
    if (g_imm32_mod) {
        FreeLibrary(g_imm32_mod);
        g_imm32_mod = NULL;
        g_imm32_probed = FALSE;
        g_pfn_ImmGetContext = NULL;
        g_pfn_ImmReleaseContext = NULL;
        g_pfn_ImmGetCompositionStringW = NULL;
        g_pfn_ImmSetCompositionWindow = NULL;
    }
    if (g_shell32_mod) {
        FreeLibrary(g_shell32_mod);
        g_shell32_mod = NULL;
        g_shell32_probed = FALSE;
        g_pfn_Shell_NotifyIconW = NULL;
    }
    if (g_shcore_mod) {
        FreeLibrary(g_shcore_mod);
        g_shcore_mod = NULL;
        g_shcore_probed = FALSE;
        g_pfn_GetDpiForMonitor = NULL;
    }
    if (g_pfn_UiaDisconnectAllProviders) {
        (void)g_pfn_UiaDisconnectAllProviders();
    }
    if (g_uia_mod && InterlockedCompareExchange(&g_uia_live_refs, 0L, 0L) == 0L) {
        AcquireSRWLockExclusive(&g_uia_lock);
        FreeLibrary(g_uia_mod);
        g_uia_mod = NULL;
        g_uia_probed = FALSE;
        g_pfn_UiaReturnRawElementProvider = NULL;
        g_pfn_UiaHostProviderFromHwnd = NULL;
        g_pfn_UiaRaiseAutomationEvent = NULL;
        g_pfn_UiaRaiseStructureChangedEvent = NULL;
        g_pfn_UiaClientsAreListening = NULL;
        g_pfn_UiaDisconnectAllProviders = NULL;
        ReleaseSRWLockExclusive(&g_uia_lock);
    }
    if (g_oleaut32_mod && InterlockedCompareExchange(&g_uia_live_refs, 0L, 0L) == 0L) {
        AcquireSRWLockExclusive(&g_uia_lock);
        FreeLibrary(g_oleaut32_mod);
        g_oleaut32_mod = NULL;
        g_oleaut32_probed = FALSE;
        g_pfn_SysAllocString = NULL;
        g_pfn_SafeArrayCreateVector = NULL;
        g_pfn_SafeArrayPutElement = NULL;
        ReleaseSRWLockExclusive(&g_uia_lock);
    }
    memset(&g_callbacks, 0, sizeof(g_callbacks));
    g_has_custom_callbacks = 0;
    g_user_data = NULL;
    g_qpc_last.QuadPart = 0;
    g_run_active = 0;
    g_shutting_down = 0;
    if (g_atlas) {
        burin_atlas_destroy(g_atlas);
        g_atlas = NULL;
    }
    if (g_etch) {
        burin_etch_destroy(g_etch);
        g_etch = NULL;
    }
    if (g_kernel) {
        burin_kernel_destroy(g_kernel);
        g_kernel = NULL;
    }
    return 0;
}


#ifndef BURIN_WIN32_SEPARATE_TUS
#include "burin_win32_tray.c"
#include "burin_win32_uia.c"
#endif
