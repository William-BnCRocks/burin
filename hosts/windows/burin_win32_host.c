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

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <windowsx.h>
#include <dwmapi.h>
#include <imm.h>
#include <shellapi.h>
#include <oleauto.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "burin_win32.h"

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

/* Windows 11 DWM attributes */
#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif
#ifndef DWMWA_SYSTEMBACKDROP_TYPE
#define DWMWA_SYSTEMBACKDROP_TYPE 38
#endif
#define BURIN_DWMSBT_DISABLE         1
#define BURIN_DWMSBT_MAINWINDOW      2 /* Mica */
#define BURIN_DWMSBT_TRANSIENTWINDOW 3 /* Background Acrylic */
#define BURIN_DWMSBT_TABBEDWINDOW    4 /* Mica Alt */

#define BURIN_WM_TRAYICON       (WM_USER + 0x42U)
#define BURIN_WM_ACTION_WAKE    (WM_APP + 2U)
#define BURIN_WM_UIA_SET_FOCUS  (WM_APP + 3U)
#define BURIN_WM_UIA_INVOKE     (WM_APP + 4U)
#ifndef WM_GETOBJECT
#define WM_GETOBJECT            0x003DU
#endif
#define BURIN_UIA_ROOT_OBJECT_ID (-25L)
#define BURIN_TRAY_CMD_BASE     40000U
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
typedef BOOL (WINAPI *PFN_Shell_NotifyIconW)(DWORD, PNOTIFYICONDATAW);
typedef UINT (WINAPI *PFN_GetDpiForWindow)(HWND);
typedef UINT (WINAPI *PFN_GetDpiForSystem)(void);
typedef BOOL (WINAPI *PFN_SetProcessDpiAwarenessContext)(HANDLE);
typedef HRESULT (WINAPI *PFN_GetDpiForMonitor)(HMONITOR, int, UINT *, UINT *);

#ifndef LOAD_LIBRARY_SEARCH_SYSTEM32
#define LOAD_LIBRARY_SEARCH_SYSTEM32 0x00000800
#endif

#define BURIN_MAX_SURFACE_DIM       8192U
#define BURIN_DEFAULT_TRAY_INSET_PX 12U

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L && (defined(_WIN64) || defined(__x86_64__) || defined(__aarch64__))
_Static_assert(sizeof(BurinWin32Config) == 48, "BurinWin32Config ABI size must remain 48 bytes");
#endif

typedef struct BurinWin32SurfaceSlot {
    int                     active;
    uint32_t                surface_id;
    HWND                    hwnd;
    uint8_t                *bgra;
    uint32_t                width;
    uint32_t                height;
    uint32_t                logical_width;
    uint32_t                logical_height;
    float                   scale;
    BurinWin32BackdropMode  backdrop_mode;
    int                     dark_mode;
    int                     light_dismiss;
    int                     borderless;
    BurinWin32SurfaceAnchor anchor;
    uint32_t                anchor_inset_px;
    uint32_t                solid_tint_abgr;
    uint32_t                acrylic_tint_abgr;
    int                     is_focused;
    int                     using_solid_fallback;
    int                     in_frame_callback;
    int                     pending_destroy;
    int                     pending_reposition;
    int                          in_reposition;
    uint32_t                     pending_width;
    uint32_t                     pending_height;
    WCHAR                        title_w[128];
    int                          client_polls_actions;
    int                          keyboard_actions_enabled;
    int                          action_focus_explicit;
    int                          suppress_next_char;
    uint32_t                     consumed_keydown_vk;
    int                          has_pending_uia_focus;
    uint64_t                     pending_uia_focus_epoch;
    uint64_t                     pending_uia_focus_gen;
    uint32_t                     pending_uia_focus_action_id;
    uint64_t                     surface_epoch;
    BurinWin32ActionSurfaceState action_surface;
} BurinWin32SurfaceSlot;

typedef struct BurinWin32TrayMenuSlot {
    uint32_t id;
    WCHAR    label_w[64];
    uint8_t  checked;
    uint8_t  enabled;
    uint8_t  is_separator;
} BurinWin32TrayMenuSlot;

static BurinWin32SurfaceSlot g_surfaces[BURIN_WIN32_MAX_SURFACES];
static BurinWin32Callbacks   g_callbacks;
static void                 *g_user_data = NULL;
static int                   g_has_custom_callbacks = 0;
static int                   g_battery_saver_active = 0;
static int                   g_run_active = 0;
static int                   g_shutting_down = 0;
static ATOM                  g_wndclass_atom = 0;

/* Default standalone kernel/etch handles when running without custom callbacks */
static BurinHandle      *g_kernel = NULL;
static EtchHandle       *g_etch   = NULL;
static BurinAtlasHandle *g_atlas  = NULL;
static float             g_clear_alpha = 0.86f;
static uint32_t          g_seq    = 1;
static uint16_t          g_hi_surrogate = 0;
static HCURSOR           g_active_cursor = NULL;
static LARGE_INTEGER     g_qpc_freq = {0};
static LARGE_INTEGER     g_qpc_last = {0};

/* Host clipboard and IME composition buffers */
static uint8_t g_clipboard_utf8[BURIN_CLIPBOARD_MAX_UTF8];
static size_t  g_clipboard_utf8_len = 0;
static uint8_t g_ime_comp_utf8[BURIN_IME_MAX_UTF8];
static size_t  g_ime_comp_utf8_len = 0;
static LONG    g_ime_caret_x = 24;
static LONG    g_ime_caret_y = 24;

/* System tray state */
static int                    g_tray_active = 0;
static NOTIFYICONDATAW        g_tray_nid;
static UINT                   g_msg_taskbar_created = 0;
static BurinWin32TrayMenuSlot g_tray_menu[BURIN_WIN32_MAX_TRAY_ITEMS];
static size_t                 g_tray_menu_count = 0;

/* Dynamically resolved IMM32 and Shell32 entry points */
static HMODULE                      g_imm32_mod = NULL;
static BOOL                         g_imm32_probed = FALSE;
static PFN_ImmGetContext            g_pfn_ImmGetContext = NULL;
static PFN_ImmReleaseContext        g_pfn_ImmReleaseContext = NULL;
static PFN_ImmGetCompositionStringW g_pfn_ImmGetCompositionStringW = NULL;
static PFN_ImmSetCompositionWindow  g_pfn_ImmSetCompositionWindow = NULL;

static HMODULE                      g_shell32_mod = NULL;
static BOOL                         g_shell32_probed = FALSE;
static PFN_Shell_NotifyIconW        g_pfn_Shell_NotifyIconW = NULL;

static HMODULE               g_shcore_mod = NULL;
static BOOL                  g_shcore_probed = FALSE;
static PFN_GetDpiForMonitor  g_pfn_GetDpiForMonitor = NULL;

static void burin_ensure_shcore(void) {
    if (g_shcore_probed) return;
    g_shcore_probed = TRUE;
    g_shcore_mod = LoadLibraryExW(L"shcore.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!g_shcore_mod) return;
    g_pfn_GetDpiForMonitor =
        (PFN_GetDpiForMonitor)(void *)GetProcAddress(g_shcore_mod, "GetDpiForMonitor");
}

/* =========================================================================
 * Pure WM_GETOBJECT Windows UI Automation (UIA) Provider
 * (IRawElementProviderSimple + IRawElementProviderFragment +
 *  IRawElementProviderFragmentRoot + IInvokeProvider)
 * ========================================================================= */

typedef LRESULT (WINAPI *PFN_UiaReturnRawElementProvider)(HWND, WPARAM, LPARAM, void *);
typedef HRESULT (WINAPI *PFN_UiaHostProviderFromHwnd)(HWND, void **);
typedef HRESULT (WINAPI *PFN_UiaRaiseAutomationEvent)(void *, int);
typedef HRESULT (WINAPI *PFN_UiaRaiseStructureChangedEvent)(void *, int, int *, int);
typedef BOOL    (WINAPI *PFN_UiaClientsAreListening)(void);
typedef HRESULT (WINAPI *PFN_UiaDisconnectAllProviders)(void);
typedef BSTR    (WINAPI *PFN_SysAllocString)(const OLECHAR *);
typedef SAFEARRAY *(WINAPI *PFN_SafeArrayCreateVector)(VARTYPE, LONG, ULONG);
typedef HRESULT (WINAPI *PFN_SafeArrayPutElement)(SAFEARRAY *, LONG *, void *);

static SRWLOCK                            g_uia_lock = SRWLOCK_INIT;
static uint64_t                           g_next_surface_epoch = 1ULL;
static volatile LONG                      g_uia_live_refs = 0L;

static HMODULE                            g_uia_mod = NULL;
static BOOL                               g_uia_probed = FALSE;
static PFN_UiaReturnRawElementProvider    g_pfn_UiaReturnRawElementProvider = NULL;
static PFN_UiaHostProviderFromHwnd        g_pfn_UiaHostProviderFromHwnd = NULL;
static PFN_UiaRaiseAutomationEvent        g_pfn_UiaRaiseAutomationEvent = NULL;
static PFN_UiaRaiseStructureChangedEvent  g_pfn_UiaRaiseStructureChangedEvent = NULL;
static PFN_UiaClientsAreListening         g_pfn_UiaClientsAreListening = NULL;
static PFN_UiaDisconnectAllProviders      g_pfn_UiaDisconnectAllProviders = NULL;

static HMODULE                            g_oleaut32_mod = NULL;
static BOOL                               g_oleaut32_probed = FALSE;
static PFN_SysAllocString                 g_pfn_SysAllocString = NULL;
static PFN_SafeArrayCreateVector          g_pfn_SafeArrayCreateVector = NULL;
static PFN_SafeArrayPutElement            g_pfn_SafeArrayPutElement = NULL;

static void burin_ensure_uia(void) {
    AcquireSRWLockExclusive(&g_uia_lock);
    if (!g_uia_probed) {
        HMODULE mod = LoadLibraryExW(L"uiautomationcore.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
        g_uia_mod = mod;
        if (mod) {
            g_pfn_UiaReturnRawElementProvider =
                (PFN_UiaReturnRawElementProvider)(void *)GetProcAddress(mod, "UiaReturnRawElementProvider");
            g_pfn_UiaHostProviderFromHwnd =
                (PFN_UiaHostProviderFromHwnd)(void *)GetProcAddress(mod, "UiaHostProviderFromHwnd");
            g_pfn_UiaRaiseAutomationEvent =
                (PFN_UiaRaiseAutomationEvent)(void *)GetProcAddress(mod, "UiaRaiseAutomationEvent");
            g_pfn_UiaRaiseStructureChangedEvent =
                (PFN_UiaRaiseStructureChangedEvent)(void *)GetProcAddress(mod, "UiaRaiseStructureChangedEvent");
            g_pfn_UiaClientsAreListening =
                (PFN_UiaClientsAreListening)(void *)GetProcAddress(mod, "UiaClientsAreListening");
            g_pfn_UiaDisconnectAllProviders =
                (PFN_UiaDisconnectAllProviders)(void *)GetProcAddress(mod, "UiaDisconnectAllProviders");
        }
        g_uia_probed = TRUE;
    }
    if (!g_oleaut32_probed) {
        HMODULE mod = LoadLibraryExW(L"oleaut32.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
        g_oleaut32_mod = mod;
        if (mod) {
            g_pfn_SysAllocString =
                (PFN_SysAllocString)(void *)GetProcAddress(mod, "SysAllocString");
            g_pfn_SafeArrayCreateVector =
                (PFN_SafeArrayCreateVector)(void *)GetProcAddress(mod, "SafeArrayCreateVector");
            g_pfn_SafeArrayPutElement =
                (PFN_SafeArrayPutElement)(void *)GetProcAddress(mod, "SafeArrayPutElement");
        }
        g_oleaut32_probed = TRUE;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
}

#define BURIN_UIA_PROVIDER_OPTIONS_SERVER_SIDE  0x0002 /* ProviderOptions_ServerSideProvider */
#define BURIN_UIA_INVOKE_PATTERN_ID             10000
#define BURIN_UIA_FOCUS_CHANGED_EVENT_ID        20005
#define BURIN_UIA_INVOKE_INVOKED_EVENT_ID       20009
#define BURIN_UIA_RUNTIME_ID_PROP_ID            30000
#define BURIN_UIA_CONTROL_TYPE_PROP_ID          30003
#define BURIN_UIA_NAME_PROP_ID                  30005
#define BURIN_UIA_HAS_KEYBOARD_FOCUS_PROP_ID    30008
#define BURIN_UIA_IS_KEYBOARD_FOCUSABLE_PROP_ID 30009
#define BURIN_UIA_IS_ENABLED_PROP_ID            30010
#define BURIN_UIA_AUTOMATION_ID_PROP_ID         30011
#define BURIN_UIA_IS_CONTROL_ELEMENT_PROP_ID    30016
#define BURIN_UIA_IS_CONTENT_ELEMENT_PROP_ID    30017
#define BURIN_UIA_BUTTON_CONTROL_TYPE_ID        50000
#define BURIN_UIA_PANE_CONTROL_TYPE_ID          50033
#define BURIN_UIA_APPEND_RUNTIME_ID             3
#define BURIN_UIA_STRUCTURE_CHILDREN_INVALIDATED 2
#define BURIN_UIA_E_ELEMENTNOTENABLED           ((HRESULT)0x80040200L)
#define BURIN_UIA_E_ELEMENTNOTAVAILABLE         ((HRESULT)0x80040201L)

typedef enum BurinUiaNavigateDirection {
    BURIN_UIA_NAV_PARENT           = 0,
    BURIN_UIA_NAV_NEXT_SIBLING     = 1,
    BURIN_UIA_NAV_PREVIOUS_SIBLING = 2,
    BURIN_UIA_NAV_FIRST_CHILD      = 3,
    BURIN_UIA_NAV_LAST_CHILD       = 4
} BurinUiaNavigateDirection;

typedef struct BurinUiaRect {
    double left;
    double top;
    double width;
    double height;
} BurinUiaRect;

static const GUID BURIN_IID_IUnknown = {
    0x00000000U, 0x0000U, 0x0000U, { 0xC0U, 0x00U, 0x00U, 0x00U, 0x00U, 0x00U, 0x00U, 0x46U }
};
static const GUID BURIN_IID_IRawElementProviderSimple = {
    0xD6DD68D1U, 0x86FDU, 0x4332U, { 0x86U, 0x66U, 0x9AU, 0xBEU, 0xDEU, 0xA2U, 0xD2U, 0x4CU }
};
static const GUID BURIN_IID_IRawElementProviderFragment = {
    0xF7063DA8U, 0x8359U, 0x439CU, { 0x92U, 0x97U, 0xBBU, 0xC5U, 0x29U, 0x9AU, 0x7DU, 0x87U }
};
static const GUID BURIN_IID_IRawElementProviderFragmentRoot = {
    0x620CE2A5U, 0xAB8FU, 0x40A9U, { 0x86U, 0xCBU, 0xDEU, 0x3CU, 0x75U, 0x59U, 0x9BU, 0x58U }
};
static const GUID BURIN_IID_IInvokeProvider = {
    0x54FCB24BU, 0xE18EU, 0x47A2U, { 0xB4U, 0xD3U, 0xECU, 0xCBU, 0xE7U, 0x75U, 0x99U, 0xA2U }
};

static int burin_guid_eq(const GUID *a, const GUID *b) {
    if (!a || !b) return 0;
    return memcmp(a, b, sizeof(GUID)) == 0;
}

typedef struct BurinUiaSimpleVtbl {
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(void *This, REFIID riid, void **ppvObject);
    ULONG   (STDMETHODCALLTYPE *AddRef)(void *This);
    ULONG   (STDMETHODCALLTYPE *Release)(void *This);
    HRESULT (STDMETHODCALLTYPE *get_ProviderOptions)(void *This, int *pRetVal);
    HRESULT (STDMETHODCALLTYPE *GetPatternProvider)(void *This, int patternId, void **pRetVal);
    HRESULT (STDMETHODCALLTYPE *GetPropertyValue)(void *This, int propertyId, VARIANT *pRetVal);
    HRESULT (STDMETHODCALLTYPE *get_HostRawElementProvider)(void *This, void **pRetVal);
} BurinUiaSimpleVtbl;

typedef struct BurinUiaFragmentVtbl {
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(void *This, REFIID riid, void **ppvObject);
    ULONG   (STDMETHODCALLTYPE *AddRef)(void *This);
    ULONG   (STDMETHODCALLTYPE *Release)(void *This);
    HRESULT (STDMETHODCALLTYPE *Navigate)(void *This, int direction, void **pRetVal);
    HRESULT (STDMETHODCALLTYPE *GetRuntimeId)(void *This, SAFEARRAY **pRetVal);
    HRESULT (STDMETHODCALLTYPE *get_BoundingRectangle)(void *This, BurinUiaRect *pRetVal);
    HRESULT (STDMETHODCALLTYPE *GetEmbeddedFragmentRoots)(void *This, SAFEARRAY **pRetVal);
    HRESULT (STDMETHODCALLTYPE *SetFocus)(void *This);
    HRESULT (STDMETHODCALLTYPE *get_FragmentRoot)(void *This, void **pRetVal);
} BurinUiaFragmentVtbl;

typedef struct BurinUiaFragmentRootVtbl {
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(void *This, REFIID riid, void **ppvObject);
    ULONG   (STDMETHODCALLTYPE *AddRef)(void *This);
    ULONG   (STDMETHODCALLTYPE *Release)(void *This);
    HRESULT (STDMETHODCALLTYPE *ElementProviderFromPoint)(void *This, double x, double y, void **pRetVal);
    HRESULT (STDMETHODCALLTYPE *GetFocus)(void *This, void **pRetVal);
} BurinUiaFragmentRootVtbl;

typedef struct BurinUiaInvokeVtbl {
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(void *This, REFIID riid, void **ppvObject);
    ULONG   (STDMETHODCALLTYPE *AddRef)(void *This);
    ULONG   (STDMETHODCALLTYPE *Release)(void *This);
    HRESULT (STDMETHODCALLTYPE *Invoke)(void *This);
} BurinUiaInvokeVtbl;

struct BurinUiaRootNode;
struct BurinUiaItemNode;

typedef struct BurinUiaRootSubIface {
    const void              *lpVtbl;
    struct BurinUiaRootNode *owner;
} BurinUiaRootSubIface;

typedef struct BurinUiaRootNode {
    BurinUiaRootSubIface simple_iface;
    BurinUiaRootSubIface frag_iface;
    BurinUiaRootSubIface root_iface;
    volatile LONG        ref_count;
    size_t               slot_index;
    uint32_t             surface_id;
    uint64_t             surface_epoch;
    int                  retired;
} BurinUiaRootNode;

typedef struct BurinUiaItemSubIface {
    const void              *lpVtbl;
    struct BurinUiaItemNode *owner;
} BurinUiaItemSubIface;

typedef struct BurinUiaItemNode {
    BurinUiaItemSubIface simple_iface;
    BurinUiaItemSubIface frag_iface;
    BurinUiaItemSubIface invoke_iface;
    volatile LONG        ref_count;
    size_t               slot_index;
    uint32_t             surface_id;
    uint64_t             surface_epoch;
    uint32_t             action_id;
    int                  retired;
} BurinUiaItemNode;

typedef struct BurinUiaSlotProviders {
    BurinUiaRootNode *root;
    BurinUiaItemNode *active_items[BURIN_WIN32_MAX_SURFACE_ACTIONS];
} BurinUiaSlotProviders;

static BurinUiaSlotProviders g_uia_providers[BURIN_WIN32_MAX_SURFACES];

static float burin_query_window_dpi_scale(HWND hwnd) {
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (user32) {
        PFN_GetDpiForWindow pfn =
            (PFN_GetDpiForWindow)(void *)GetProcAddress(user32, "GetDpiForWindow");
        if (pfn && hwnd) {
            UINT dpi = pfn(hwnd);
            if (dpi >= 48U) {
                return burin_win32_sanitize_scale((float)dpi / 96.0f);
            }
        }
    }
    return 1.0f;
}

static float burin_query_primary_monitor_dpi_scale(HMONITOR hmon, HWND fallback_hwnd) {
    burin_ensure_shcore();
    if (g_pfn_GetDpiForMonitor && hmon) {
        UINT dpi_x = 96U;
        UINT dpi_y = 96U;
        /* MDT_EFFECTIVE_DPI = 0 */
        if (g_pfn_GetDpiForMonitor(hmon, 0, &dpi_x, &dpi_y) == 0) {
            if (dpi_x >= 48U) {
                return burin_win32_sanitize_scale((float)dpi_x / 96.0f);
            }
        }
    }
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (user32) {
        PFN_GetDpiForSystem pfn_sys =
            (PFN_GetDpiForSystem)(void *)GetProcAddress(user32, "GetDpiForSystem");
        if (pfn_sys) {
            UINT sys_dpi = pfn_sys();
            if (sys_dpi >= 48U) {
                return burin_win32_sanitize_scale((float)sys_dpi / 96.0f);
            }
        }
    }
    return burin_query_window_dpi_scale(fallback_hwnd);
}

static void burin_query_primary_monitor_work_area_and_scale(
    BurinWin32Rect *out_work_area,
    float          *out_scale,
    HWND            fallback_hwnd
) {
    POINT pt_zero;
    pt_zero.x = 0;
    pt_zero.y = 0;
    HMONITOR hmon = MonitorFromPoint(pt_zero, MONITOR_DEFAULTTOPRIMARY);
    MONITORINFO mi;
    memset(&mi, 0, sizeof(mi));
    mi.cbSize = sizeof(mi);
    if (hmon && GetMonitorInfoW(hmon, &mi) &&
        mi.rcWork.right > mi.rcWork.left && mi.rcWork.bottom > mi.rcWork.top)
    {
        out_work_area->left   = (int32_t)mi.rcWork.left;
        out_work_area->top    = (int32_t)mi.rcWork.top;
        out_work_area->right  = (int32_t)mi.rcWork.right;
        out_work_area->bottom = (int32_t)mi.rcWork.bottom;
    } else {
        RECT rc_work;
        memset(&rc_work, 0, sizeof(rc_work));
        if (SystemParametersInfoW(SPI_GETWORKAREA, 0, &rc_work, 0) &&
            rc_work.right > rc_work.left && rc_work.bottom > rc_work.top)
        {
            out_work_area->left   = (int32_t)rc_work.left;
            out_work_area->top    = (int32_t)rc_work.top;
            out_work_area->right  = (int32_t)rc_work.right;
            out_work_area->bottom = (int32_t)rc_work.bottom;
        } else {
            int cx = GetSystemMetrics(SM_CXSCREEN);
            int cy = GetSystemMetrics(SM_CYSCREEN);
            out_work_area->left   = 0;
            out_work_area->top    = 0;
            out_work_area->right  = (cx > 0) ? (int32_t)cx : 1920;
            out_work_area->bottom = (cy > 0) ? (int32_t)cy : 1080;
        }
    }
    *out_scale = burin_query_primary_monitor_dpi_scale(hmon, fallback_hwnd);
}

int burin_win32_compute_primary_work_area_placement(
    const BurinWin32Rect   *primary_work_area,
    float                   primary_scale,
    uint32_t                logical_width,
    uint32_t                logical_height,
    uint32_t                logical_inset_px,
    BurinWin32TrayPlacement *out_placement
) {
    return burin_win32_compute_primary_work_area_placement_inline(
        primary_work_area,
        primary_scale,
        logical_width,
        logical_height,
        logical_inset_px,
        out_placement
    );
}

int burin_win32_resolve_multi_monitor_primary_placement(
    const BurinWin32MonitorDesc *monitors,
    size_t                       monitor_count,
    int32_t                      pointer_x,
    int32_t                      pointer_y,
    uint32_t                     logical_width,
    uint32_t                     logical_height,
    uint32_t                     logical_inset_px,
    BurinWin32TrayPlacement     *out_placement
) {
    return burin_win32_resolve_multi_monitor_primary_placement_inline(
        monitors,
        monitor_count,
        pointer_x,
        pointer_y,
        logical_width,
        logical_height,
        logical_inset_px,
        out_placement
    );
}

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

static void burin_ensure_shell32(void) {
    if (g_shell32_probed) return;
    g_shell32_probed = TRUE;
    g_shell32_mod = LoadLibraryW(L"shell32.dll");
    if (!g_shell32_mod) return;
    g_pfn_Shell_NotifyIconW =
        (PFN_Shell_NotifyIconW)(void *)GetProcAddress(g_shell32_mod, "Shell_NotifyIconW");
}

static BurinWin32SurfaceSlot *burin_find_surface_by_hwnd(HWND hwnd) {
    for (size_t i = 0; i < BURIN_WIN32_MAX_SURFACES; ++i) {
        if (g_surfaces[i].active && g_surfaces[i].hwnd == hwnd) {
            return &g_surfaces[i];
        }
    }
    return NULL;
}

static BurinWin32SurfaceSlot *burin_find_surface_by_id(uint32_t surface_id) {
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

static void burin_send_viewport(uint32_t phys_w, uint32_t phys_h, float scale) {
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

static void burin_send_etch_create_surface(uint32_t surface_id, uint32_t phys_w, uint32_t phys_h, float scale) {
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

/* Converts a UTF-8 buffer into a NUL-terminated UTF-16LE buffer.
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

/* System Tray Icon & Context Menu Helpers (Shell_NotifyIconW / TrackPopupMenuEx) */
int burin_win32_tray_init(HWND hwnd, uint32_t tray_id, const char *tooltip_utf8) {
    if (!hwnd) return 0;
    burin_ensure_shell32();
    if (!g_pfn_Shell_NotifyIconW) return 0;
    if (g_msg_taskbar_created == 0) {
        g_msg_taskbar_created = RegisterWindowMessageW(L"TaskbarCreated");
    }

    memset(&g_tray_nid, 0, sizeof(g_tray_nid));
    g_tray_nid.cbSize           = sizeof(g_tray_nid);
    g_tray_nid.hWnd             = hwnd;
    g_tray_nid.uID              = (UINT)tray_id;
    g_tray_nid.uFlags           = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    g_tray_nid.uCallbackMessage = BURIN_WM_TRAYICON;
    g_tray_nid.hIcon            = LoadIconW(NULL, MAKEINTRESOURCEW(32512)); /* IDI_APPLICATION */

    if (tooltip_utf8) {
        burin_utf8_to_utf16_slice(
            (const uint8_t *)tooltip_utf8,
            strlen(tooltip_utf8),
            g_tray_nid.szTip,
            sizeof(g_tray_nid.szTip) / sizeof(WCHAR)
        );
    }

    DWORD action = g_tray_active ? NIM_MODIFY : NIM_ADD;
    if (!g_pfn_Shell_NotifyIconW(action, &g_tray_nid)) {
        return 0;
    }
    g_tray_active = 1;
    return 1;
}

int burin_win32_tray_set_tooltip_utf8(const char *tooltip_utf8) {
    if (!g_tray_active || !g_pfn_Shell_NotifyIconW) return 0;
    if (tooltip_utf8) {
        burin_utf8_to_utf16_slice(
            (const uint8_t *)tooltip_utf8,
            strlen(tooltip_utf8),
            g_tray_nid.szTip,
            sizeof(g_tray_nid.szTip) / sizeof(WCHAR)
        );
    } else {
        g_tray_nid.szTip[0] = 0;
    }
    g_tray_nid.uFlags = NIF_TIP;
    return g_pfn_Shell_NotifyIconW(NIM_MODIFY, &g_tray_nid) ? 1 : 0;
}

int burin_win32_tray_set_menu(const BurinWin32TrayMenuItem *items, size_t item_count) {
    if (!items && item_count > 0) return 0;
    size_t count = item_count < BURIN_WIN32_MAX_TRAY_ITEMS ? item_count : BURIN_WIN32_MAX_TRAY_ITEMS;
    for (size_t i = 0; i < count; ++i) {
        g_tray_menu[i].id           = items[i].id;
        g_tray_menu[i].checked      = items[i].checked;
        g_tray_menu[i].enabled      = items[i].enabled;
        g_tray_menu[i].is_separator = items[i].is_separator;
        if (items[i].label_utf8) {
            burin_utf8_to_utf16_slice(
                (const uint8_t *)items[i].label_utf8,
                strlen(items[i].label_utf8),
                g_tray_menu[i].label_w,
                sizeof(g_tray_menu[i].label_w) / sizeof(WCHAR)
            );
        } else {
            g_tray_menu[i].label_w[0] = 0;
        }
    }
    g_tray_menu_count = count;
    return 1;
}

void burin_win32_tray_destroy(void) {
    if (g_tray_active && g_pfn_Shell_NotifyIconW) {
        g_pfn_Shell_NotifyIconW(NIM_DELETE, &g_tray_nid);
    }
    g_tray_active = 0;
}

static void burin_show_tray_context_menu(HWND hwnd) {
    if (g_tray_menu_count == 0) return;
    HMENU hmenu = CreatePopupMenu();
    if (!hmenu) return;

    for (size_t i = 0; i < g_tray_menu_count; ++i) {
        if (g_tray_menu[i].is_separator) {
            AppendMenuW(hmenu, MF_SEPARATOR, 0, NULL);
        } else {
            UINT flags = MF_STRING;
            if (!g_tray_menu[i].enabled) flags |= MF_GRAYED | MF_DISABLED;
            if (g_tray_menu[i].checked) flags |= MF_CHECKED;
            AppendMenuW(hmenu, flags, (UINT_PTR)(BURIN_TRAY_CMD_BASE + i), g_tray_menu[i].label_w);
        }
    }

    POINT pt;
    GetCursorPos(&pt);
    SetForegroundWindow(hwnd);
    BOOL sel = TrackPopupMenuEx(
        hmenu,
        TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY,
        pt.x,
        pt.y,
        hwnd,
        NULL
    );
    PostMessageW(hwnd, WM_NULL, 0, 0);
    DestroyMenu(hmenu);

    if (sel >= (BOOL)BURIN_TRAY_CMD_BASE) {
        size_t idx = (size_t)((UINT)sel - BURIN_TRAY_CMD_BASE);
        if (idx < g_tray_menu_count && g_has_custom_callbacks && g_callbacks.on_tray_command) {
            g_callbacks.on_tray_command(g_user_data, g_tray_menu[idx].id);
        }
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

static void burin_retire_slot_uia_providers_locked(size_t slot_index);
static void burin_raise_uia_focus_if_listening(uint32_t surface_id);
static void burin_raise_uia_invoked_if_listening(uint32_t surface_id, uint32_t action_id);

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
                int valid = 0;
                uint32_t aid = 0U;
                uint32_t sid = 0U;
                AcquireSRWLockExclusive(&g_uia_lock);
                if (slot->active && !slot->pending_destroy && slot->has_pending_uia_focus) {
                    uint64_t req_epoch = slot->pending_uia_focus_epoch;
                    uint64_t req_gen = slot->pending_uia_focus_gen;
                    aid = slot->pending_uia_focus_action_id;
                    slot->has_pending_uia_focus = 0;
                    if (slot->surface_epoch == req_epoch &&
                        slot->action_surface.generation == req_gen &&
                        (WPARAM)slot->surface_epoch == wp &&
                        (LPARAM)slot->action_surface.generation == lp)
                    {
                        if (aid == 0U) {
                            valid = 1;
                            sid = slot->surface_id;
                        } else {
                            const BurinWin32ActionItemSlot *item =
                                burin_win32_action_surface_find(&slot->action_surface, aid);
                            if (item && item->enabled) {
                                valid = 1;
                                sid = slot->surface_id;
                            }
                        }
                    }
                }
                ReleaseSRWLockExclusive(&g_uia_lock);
                if (valid) {
                    if (hwnd) SetFocus(hwnd);
                    if (aid != 0U) {
                        (void)burin_win32_focus_surface_action(sid, aid);
                    }
                }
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
                    burin_kernel_step(g_kernel, dt_ns);
                    burin_kernel_rasterize_bgra_premul_with_atlas(
                        g_kernel,
                        g_atlas,
                        slot->bgra,
                        slot->width,
                        slot->height,
                        slot->scale,
                        g_clear_alpha
                    );
                }
                slot->in_frame_callback = 0;
                if (slot->pending_destroy) {
                    size_t sidx = (size_t)(slot - &g_surfaces[0]);
                    AcquireSRWLockExclusive(&g_uia_lock);
                    slot->surface_epoch = g_next_surface_epoch++;
                    burin_retire_slot_uia_providers_locked(sidx);
                    uint8_t *bgra_to_free = slot->bgra;
                    memset(slot, 0, sizeof(*slot));
                    ReleaseSRWLockExclusive(&g_uia_lock);
                    free(bgra_to_free);
                } else {
                    if (slot->bgra && slot->width > 0 && slot->height > 0) {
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
                                slot->surface_epoch == paint_epoch &&
                                slot->action_surface.inbox_tail != slot->action_surface.inbox_head)
                            {
                                got = burin_win32_action_surface_poll_validated(&slot->action_surface, &aev);
                            }
                            ReleaseSRWLockExclusive(&g_uia_lock);
                            if (!got) break;
                            burin_raise_uia_invoked_if_listening(aev.surface_id, aev.action_id);
                            if (!burin_win32_forward_action_to_input(&aev)) break;
                            dispatched_any = 1;
                        }
                        AcquireSRWLockExclusive(&g_uia_lock);
                        if (slot->active && !slot->pending_destroy &&
                            !slot->client_polls_actions &&
                            slot->surface_epoch == paint_epoch &&
                            slot->action_surface.inbox_tail != slot->action_surface.inbox_head)
                        {
                            more_remaining = 1;
                        }
                        ReleaseSRWLockExclusive(&g_uia_lock);
                        if ((dispatched_any || more_remaining) && IsWindow(hwnd)) {
                            InvalidateRect(hwnd, NULL, FALSE);
                        }
                    }
                }
            }
            EndPaint(hwnd, &ps);
            return 0;
        }

        case WM_TIMER:
            InvalidateRect(hwnd, NULL, FALSE);
            return 0;

        case WM_CLOSE:
            if (slot && slot->light_dismiss) {
                ShowWindow(hwnd, SW_HIDE);
                return 0;
            }
            DestroyWindow(hwnd);
            return 0;

        case WM_DESTROY:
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
                    uint8_t *bgra_to_free = slot->bgra;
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

static void burin_decode_surface_options(
    const BurinWin32Config         *cfg,
    const BurinWin32SurfaceOptions *opts,
    int                            *out_light_dismiss,
    int                            *out_borderless,
    BurinWin32SurfaceAnchor        *out_anchor,
    uint32_t                       *out_inset_px
) {
    int raw_flags = cfg ? cfg->light_dismiss : 0;
    int is_light_dismiss = (raw_flags != 0) ? 1 : 0;
    int is_borderless = 0;
    BurinWin32SurfaceAnchor anchor = BURIN_ANCHOR_DEFAULT;
    uint32_t inset_px = BURIN_DEFAULT_TRAY_INSET_PX;

    if (opts && opts->struct_size >= offsetof(BurinWin32SurfaceOptions, borderless) + sizeof(opts->borderless)) {
        if (opts->borderless) is_borderless = 1;
    }
    if (opts && opts->struct_size >= offsetof(BurinWin32SurfaceOptions, anchor) + sizeof(opts->anchor)) {
        if (opts->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) {
            anchor = BURIN_ANCHOR_PRIMARY_WORK_AREA_BR;
        } else {
            anchor = BURIN_ANCHOR_DEFAULT;
        }
    }
    if (opts && opts->struct_size >= offsetof(BurinWin32SurfaceOptions, anchor_inset_px) + sizeof(opts->anchor_inset_px)) {
        inset_px = (opts->anchor_inset_px > 0U) ? opts->anchor_inset_px : BURIN_DEFAULT_TRAY_INSET_PX;
    }

    if (is_light_dismiss || anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) {
        is_borderless = 1;
    }
    *out_light_dismiss = is_light_dismiss;
    *out_borderless    = is_borderless;
    *out_anchor        = anchor;
    *out_inset_px      = inset_px;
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
    BurinWin32SurfaceAnchor anchor = BURIN_ANCHOR_DEFAULT;
    uint32_t anchor_inset_px = BURIN_DEFAULT_TRAY_INSET_PX;
    burin_decode_surface_options(cfg, opts, &is_light_dismiss, &is_borderless, &anchor, &anchor_inset_px);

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

    DWORD ex_style = is_tray_popup ? (WS_EX_TOOLWINDOW | WS_EX_TOPMOST) : WS_EX_APPWINDOW;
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

    uint32_t timer_ms = (cfg && cfg->timer_interval_ms > 0) ? cfg->timer_interval_ms : 16U;
    SetTimer(hwnd, (UINT_PTR)surface_id, (UINT)timer_ms, NULL);
    return 1;
}

static void burin_win32_sync_hwnd_styles(BurinWin32SurfaceSlot *slot, UINT *inout_swp_flags) {
    if (!slot || !slot->hwnd) return;
    int is_tray_popup = (slot->light_dismiss || slot->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) ? 1 : 0;
    int want_borderless = (slot->borderless || is_tray_popup) ? 1 : 0;
    int changed = 0;

    LONG_PTR cur_style = GetWindowLongPtrW(slot->hwnd, GWL_STYLE);
    LONG_PTR new_style = cur_style;
    if (want_borderless) {
        new_style = (cur_style & ~(LONG_PTR)WS_OVERLAPPEDWINDOW) | (LONG_PTR)WS_POPUP;
    } else {
        new_style = (cur_style & ~(LONG_PTR)WS_POPUP) | (LONG_PTR)WS_OVERLAPPEDWINDOW;
    }
    if (new_style != cur_style) {
        SetWindowLongPtrW(slot->hwnd, GWL_STYLE, new_style);
        changed = 1;
    }

    LONG_PTR cur_ex = GetWindowLongPtrW(slot->hwnd, GWL_EXSTYLE);
    LONG_PTR new_ex = cur_ex;
    if (is_tray_popup) {
        new_ex = (cur_ex & ~(LONG_PTR)WS_EX_APPWINDOW) | (LONG_PTR)(WS_EX_TOOLWINDOW | WS_EX_TOPMOST);
    } else {
        new_ex = (cur_ex & ~(LONG_PTR)(WS_EX_TOOLWINDOW | WS_EX_TOPMOST)) | (LONG_PTR)WS_EX_APPWINDOW;
    }
    if (new_ex != cur_ex) {
        SetWindowLongPtrW(slot->hwnd, GWL_EXSTYLE, new_ex);
        changed = 1;
    }

    if (changed && inout_swp_flags) {
        *inout_swp_flags |= SWP_FRAMECHANGED;
    }
}

int burin_win32_configure_surface_anchor(
    uint32_t                        surface_id,
    const BurinWin32SurfaceOptions *opts
) {
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (!slot || !opts) return 0;
    if (opts->struct_size < offsetof(BurinWin32SurfaceOptions, borderless) + sizeof(opts->borderless)) {
        return 0;
    }

    int new_borderless = opts->borderless ? 1 : slot->light_dismiss;
    BurinWin32SurfaceAnchor new_anchor = slot->anchor;
    if (opts->struct_size >= offsetof(BurinWin32SurfaceOptions, anchor) + sizeof(opts->anchor)) {
        new_anchor = (opts->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR)
            ? BURIN_ANCHOR_PRIMARY_WORK_AREA_BR
            : BURIN_ANCHOR_DEFAULT;
    }
    if (new_anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR || slot->light_dismiss) {
        new_borderless = 1;
    }
    slot->borderless = new_borderless;
    slot->anchor     = new_anchor;

    if (opts->struct_size >= offsetof(BurinWin32SurfaceOptions, anchor_inset_px) + sizeof(opts->anchor_inset_px)) {
        slot->anchor_inset_px = (opts->anchor_inset_px > 0U)
            ? opts->anchor_inset_px
            : BURIN_DEFAULT_TRAY_INSET_PX;
    }
    if (slot->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) {
        return burin_win32_reposition_anchored_surface(surface_id);
    }
    if (slot->hwnd) {
        UINT swp_flags = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE;
        burin_win32_sync_hwnd_styles(slot, &swp_flags);
        int is_tray_popup = slot->light_dismiss ? 1 : 0;
        (void)SetWindowPos(
            slot->hwnd,
            is_tray_popup ? HWND_TOPMOST : HWND_NOTOPMOST,
            0, 0, 0, 0,
            swp_flags
        );
        RECT rc_client;
        if (GetClientRect(slot->hwnd, &rc_client)) {
            int64_t cw64 = (int64_t)rc_client.right - (int64_t)rc_client.left;
            int64_t ch64 = (int64_t)rc_client.bottom - (int64_t)rc_client.top;
            if (cw64 > 0 && ch64 > 0 &&
                cw64 <= (int64_t)BURIN_MAX_SURFACE_DIM &&
                ch64 <= (int64_t)BURIN_MAX_SURFACE_DIM) {
                uint32_t nw = (uint32_t)cw64;
                uint32_t nh = (uint32_t)ch64;
                if (slot->in_frame_callback) {
                    AcquireSRWLockExclusive(&g_uia_lock);
                    if (nw != slot->width || nh != slot->height) {
                        slot->pending_width = nw;
                        slot->pending_height = nh;
                    }
                    ReleaseSRWLockExclusive(&g_uia_lock);
                } else if (nw != slot->width || nh != slot->height) {
                    uint8_t *nbuf = (uint8_t *)realloc(slot->bgra, (size_t)nw * (size_t)nh * 4);
                    if (nbuf) {
                        memset(nbuf, 0, (size_t)nw * (size_t)nh * 4);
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
                        InvalidateRect(slot->hwnd, NULL, FALSE);
                    }
                }
            }
        }
    }
    return 1;
}

int burin_win32_reposition_anchored_surface(uint32_t surface_id) {
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (!slot || !slot->hwnd || slot->anchor != BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) return 0;
    if (slot->in_reposition) return 1;

    if (slot->in_frame_callback) {
        slot->pending_reposition = 1;
        return 1;
    }

    BurinWin32Rect wa;
    float primary_scale = 1.0f;
    BurinWin32TrayPlacement placement;
    burin_query_primary_monitor_work_area_and_scale(&wa, &primary_scale, slot->hwnd);
    if (!burin_win32_compute_primary_work_area_placement(
            &wa,
            primary_scale,
            slot->logical_width,
            slot->logical_height,
            slot->anchor_inset_px,
            &placement))
    {
        return 0;
    }
    if (placement.phys_width == 0U || placement.phys_width > BURIN_MAX_SURFACE_DIM ||
        placement.phys_height == 0U || placement.phys_height > BURIN_MAX_SURFACE_DIM)
    {
        return 0;
    }

    int dims_changed = (placement.phys_width != slot->width || placement.phys_height != slot->height) ? 1 : 0;
    uint8_t *nbuf = NULL;
    if (dims_changed) {
        nbuf = (uint8_t *)malloc((size_t)placement.phys_width * (size_t)placement.phys_height * 4);
        if (!nbuf) return 0;
        memset(nbuf, 0, (size_t)placement.phys_width * (size_t)placement.phys_height * 4);
    }

    slot->in_reposition = 1;
    UINT swp_flags = SWP_NOACTIVATE;
    burin_win32_sync_hwnd_styles(slot, &swp_flags);
    int is_tray_popup = (slot->light_dismiss || slot->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) ? 1 : 0;
    if (!is_tray_popup) {
        swp_flags |= SWP_NOZORDER;
    }
    BOOL pos_ok = SetWindowPos(
        slot->hwnd,
        is_tray_popup ? HWND_TOPMOST : NULL,
        (int)placement.x,
        (int)placement.y,
        (int)placement.phys_width,
        (int)placement.phys_height,
        swp_flags
    );
    slot->in_reposition = 0;
    if (!pos_ok) {
        if (nbuf) free(nbuf);
        return 0;
    }

    uint8_t *old_bgra = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    if (dims_changed && nbuf) {
        old_bgra     = slot->bgra;
        slot->bgra   = nbuf;
        slot->width  = placement.phys_width;
        slot->height = placement.phys_height;
    }
    slot->scale = placement.scale_factor;
    ReleaseSRWLockExclusive(&g_uia_lock);
    if (old_bgra) free(old_bgra);

    if (g_atlas && slot->surface_id == 1U) {
        (void)burin_atlas_set_scale_factor(g_atlas, slot->scale);
    }
    if (slot->surface_id == 1U) {
        burin_send_viewport(slot->width, slot->height, slot->scale);
    }
    burin_send_etch_create_surface(slot->surface_id, slot->width, slot->height, slot->scale);
    InvalidateRect(slot->hwnd, NULL, FALSE);
    return 1;
}

int burin_win32_show_surface_window(uint32_t surface_id, int show) {
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (!slot || !slot->hwnd) return 0;
    if (show && slot->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) {
        (void)burin_win32_reposition_anchored_surface(surface_id);
    }
    if (!show) {
        AcquireSRWLockExclusive(&g_uia_lock);
        slot->is_focused = 0;
        ReleaseSRWLockExclusive(&g_uia_lock);
    }
    ShowWindow(slot->hwnd, show ? SW_SHOW : SW_HIDE);
    if (show) {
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
        if (g_surfaces[i].hwnd) {
            DestroyWindow(g_surfaces[i].hwnd);
        }
        if (g_surfaces[i].bgra) {
            free(g_surfaces[i].bgra);
        }
        memset(&g_surfaces[i], 0, sizeof(g_surfaces[i]));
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

/* =========================================================================
 * UIA COM Vtable Implementations & Surface Action Publication APIs
 * ========================================================================= */

static void burin_ensure_slot_uia_providers_locked(size_t slot_index);

static BSTR burin_alloc_bstr(const WCHAR *wstr) {
    if (!wstr) return NULL;
    burin_ensure_uia();
    PFN_SysAllocString pfn = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    pfn = g_pfn_SysAllocString;
    ReleaseSRWLockExclusive(&g_uia_lock);
    if (!pfn) return NULL;
    return pfn(wstr);
}

static BurinWin32SurfaceSlot *burin_active_slot_locked(size_t slot_index) {
    if (slot_index >= BURIN_WIN32_MAX_SURFACES) return NULL;
    BurinWin32SurfaceSlot *slot = &g_surfaces[slot_index];
    if (!slot->active || slot->pending_destroy) return NULL;
    return slot;
}

static int burin_slot_reports_uia_focus_locked(const BurinWin32SurfaceSlot *slot) {
    if (!slot || !slot->is_focused) return 0;
    if (!slot->keyboard_actions_enabled && !slot->action_focus_explicit) return 0;
    return slot->action_surface.focused_action_id != 0U ? 1 : 0;
}

static BurinWin32SurfaceSlot *burin_live_slot_for_root_locked(const BurinUiaRootNode *root) {
    if (!root || root->retired) return NULL;
    BurinWin32SurfaceSlot *slot = burin_active_slot_locked(root->slot_index);
    if (!slot || slot->surface_id != root->surface_id || slot->surface_epoch != root->surface_epoch) {
        return NULL;
    }
    return slot;
}

static const BurinWin32ActionItemSlot *burin_live_item_for_node_locked(
    const BurinUiaItemNode *node,
    BurinWin32SurfaceSlot **out_slot,
    size_t                 *out_live_index
) {
    if (!node || node->retired || node->action_id == 0U) return NULL;
    BurinWin32SurfaceSlot *slot = burin_active_slot_locked(node->slot_index);
    if (!slot || slot->surface_id != node->surface_id || slot->surface_epoch != node->surface_epoch) {
        return NULL;
    }
    for (size_t i = 0; i < slot->action_surface.count; ++i) {
        if (slot->action_surface.items[i].action_id == node->action_id) {
            if (out_slot) *out_slot = slot;
            if (out_live_index) *out_live_index = i;
            return &slot->action_surface.items[i];
        }
    }
    return NULL;
}

static ULONG STDMETHODCALLTYPE burin_uia_root_addref(void *This) {
    if (!This) return 0U;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;
    if (!root) return 0U;
    (void)InterlockedIncrement(&g_uia_live_refs);
    return (ULONG)InterlockedIncrement(&root->ref_count);
}

static ULONG STDMETHODCALLTYPE burin_uia_root_release(void *This) {
    if (!This) return 0U;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;
    if (!root) return 0U;
    (void)InterlockedDecrement(&g_uia_live_refs);
    LONG rem = InterlockedDecrement(&root->ref_count);
    if (rem <= 0L) {
        free(root);
        return 0U;
    }
    return (ULONG)rem;
}

static ULONG STDMETHODCALLTYPE burin_uia_item_addref(void *This) {
    if (!This) return 0U;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;
    if (!node) return 0U;
    (void)InterlockedIncrement(&g_uia_live_refs);
    return (ULONG)InterlockedIncrement(&node->ref_count);
}

static ULONG STDMETHODCALLTYPE burin_uia_item_release(void *This) {
    if (!This) return 0U;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;
    if (!node) return 0U;
    (void)InterlockedDecrement(&g_uia_live_refs);
    LONG rem = InterlockedDecrement(&node->ref_count);
    if (rem <= 0L) {
        free(node);
        return 0U;
    }
    return (ULONG)rem;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_qi(void *This, REFIID riid, void **ppvObject) {
    if (!ppvObject) return E_POINTER;
    *ppvObject = NULL;
    if (!This || !riid) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;
    if (!root) return E_NOINTERFACE;
    void *iface = NULL;
    if (burin_guid_eq(riid, &BURIN_IID_IUnknown) ||
        burin_guid_eq(riid, &BURIN_IID_IRawElementProviderSimple))
    {
        iface = &root->simple_iface;
    } else if (burin_guid_eq(riid, &BURIN_IID_IRawElementProviderFragment)) {
        iface = &root->frag_iface;
    } else if (burin_guid_eq(riid, &BURIN_IID_IRawElementProviderFragmentRoot)) {
        iface = &root->root_iface;
    }
    if (!iface) return E_NOINTERFACE;
    burin_uia_root_addref(iface);
    *ppvObject = iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_options(void *This, int *pRetVal) {
    (void)This;
    if (!pRetVal) return E_POINTER;
    *pRetVal = BURIN_UIA_PROVIDER_OPTIONS_SERVER_SIDE;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_pattern(void *This, int patternId, void **pRetVal) {
    (void)This;
    (void)patternId;
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_prop(void *This, int propertyId, VARIANT *pRetVal) {
    if (!pRetVal) return E_POINTER;
    memset(pRetVal, 0, sizeof(*pRetVal));
    pRetVal->vt = VT_EMPTY;
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    WCHAR title_copy[128];
    uint32_t sid = 0U;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (!slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    memcpy(title_copy, slot->title_w, sizeof(title_copy));
    sid = slot->surface_id;
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (propertyId == BURIN_UIA_CONTROL_TYPE_PROP_ID) {
        pRetVal->vt   = VT_I4;
        pRetVal->lVal = BURIN_UIA_PANE_CONTROL_TYPE_ID;
    } else if (propertyId == BURIN_UIA_NAME_PROP_ID) {
        BSTR b = burin_alloc_bstr(title_copy[0] ? title_copy : L"Burin Surface");
        if (b) {
            pRetVal->vt      = VT_BSTR;
            pRetVal->bstrVal = b;
        }
    } else if (propertyId == BURIN_UIA_AUTOMATION_ID_PROP_ID) {
        WCHAR id_w[32];
        char id_u8[32];
        int n = snprintf(id_u8, sizeof(id_u8), "burin.surface.%u", (unsigned)sid);
        if (n < 0) n = 0;
        burin_utf8_to_utf16_slice((const uint8_t *)id_u8, (size_t)n, id_w, sizeof(id_w) / sizeof(WCHAR));
        BSTR b = burin_alloc_bstr(id_w);
        if (b) {
            pRetVal->vt      = VT_BSTR;
            pRetVal->bstrVal = b;
        }
    } else if (propertyId == BURIN_UIA_IS_ENABLED_PROP_ID ||
               propertyId == BURIN_UIA_IS_CONTROL_ELEMENT_PROP_ID ||
               propertyId == BURIN_UIA_IS_CONTENT_ELEMENT_PROP_ID)
    {
        pRetVal->vt      = VT_BOOL;
        pRetVal->boolVal = VARIANT_TRUE;
    }
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_host(void *This, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    HWND hwnd = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (slot) hwnd = slot->hwnd;
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (!hwnd) return S_OK;
    burin_ensure_uia();
    if (g_pfn_UiaHostProviderFromHwnd) {
        return g_pfn_UiaHostProviderFromHwnd(hwnd, pRetVal);
    }
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_navigate(void *This, int direction, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    BurinUiaItemNode *target = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (slot && slot->action_surface.count > 0U) {
        if (direction == BURIN_UIA_NAV_FIRST_CHILD) {
            target = g_uia_providers[root->slot_index].active_items[0];
        } else if (direction == BURIN_UIA_NAV_LAST_CHILD) {
            size_t last = slot->action_surface.count - 1U;
            target = g_uia_providers[root->slot_index].active_items[last];
        }
        if (target) {
            burin_uia_item_addref(&target->frag_iface);
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (target) *pRetVal = &target->frag_iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_runtime_id(void *This, SAFEARRAY **pRetVal) {
    (void)This;
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_bounds(void *This, BurinUiaRect *pRetVal) {
    if (!pRetVal) return E_POINTER;
    memset(pRetVal, 0, sizeof(*pRetVal));
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    HWND hwnd = NULL;
    uint32_t w = 0U;
    uint32_t h = 0U;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (!slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    hwnd = slot->hwnd;
    w = slot->width;
    h = slot->height;
    ReleaseSRWLockExclusive(&g_uia_lock);

    POINT origin = { 0, 0 };
    if (hwnd) {
        ClientToScreen(hwnd, &origin);
    }
    pRetVal->left   = (double)origin.x;
    pRetVal->top    = (double)origin.y;
    pRetVal->width  = (double)w;
    pRetVal->height = (double)h;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_embedded_roots(void *This, SAFEARRAY **pRetVal) {
    (void)This;
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_set_focus(void *This) {
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (!slot || !slot->hwnd) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    slot->has_pending_uia_focus       = 1;
    slot->pending_uia_focus_epoch     = slot->surface_epoch;
    slot->pending_uia_focus_gen       = slot->action_surface.generation;
    slot->pending_uia_focus_action_id = 0U;
    BOOL posted = PostMessageW(
        slot->hwnd,
        BURIN_WM_UIA_SET_FOCUS,
        (WPARAM)slot->surface_epoch,
        (LPARAM)slot->action_surface.generation
    );
    if (!posted) {
        slot->has_pending_uia_focus = 0;
        DWORD err = GetLastError();
        ReleaseSRWLockExclusive(&g_uia_lock);
        return err ? HRESULT_FROM_WIN32(err) : E_FAIL;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_frag_root(void *This, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;
    if (!root) return E_INVALIDARG;
    burin_uia_root_addref(&root->root_iface);
    *pRetVal = &root->root_iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_from_point(void *This, double x, double y, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    if (!(x == x && y == y && x >= -16777216.0 && x <= 16777216.0 && y >= -16777216.0 && y <= 16777216.0)) {
        return E_INVALIDARG;
    }
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    HWND hwnd = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (!slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    hwnd = slot->hwnd;
    ReleaseSRWLockExclusive(&g_uia_lock);

    POINT origin = { 0, 0 };
    if (hwnd) {
        ClientToScreen(hwnd, &origin);
    }

    BurinUiaItemNode *target = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    slot = burin_live_slot_for_root_locked(root);
    if (slot) {
        double scale = (double)burin_win32_sanitize_scale(slot->scale);
        double log_x = (x - (double)origin.x) / scale;
        double log_y = (y - (double)origin.y) / scale;
        size_t i = slot->action_surface.count;
        while (i > 0U) {
            --i;
            const BurinWin32ActionItemSlot *item = &slot->action_surface.items[i];
            if (item->width > 0.0f && item->height > 0.0f &&
                log_x >= (double)item->x && log_x <= ((double)item->x + (double)item->width) &&
                log_y >= (double)item->y && log_y <= ((double)item->y + (double)item->height))
            {
                target = g_uia_providers[root->slot_index].active_items[i];
                if (target) {
                    burin_uia_item_addref(&target->frag_iface);
                }
                break;
            }
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (target) *pRetVal = &target->frag_iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_focus(void *This, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    BurinUiaItemNode *target = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (burin_slot_reports_uia_focus_locked(slot)) {
        for (size_t i = 0; i < slot->action_surface.count; ++i) {
            if (slot->action_surface.items[i].action_id == slot->action_surface.focused_action_id &&
                slot->action_surface.items[i].enabled)
            {
                target = g_uia_providers[root->slot_index].active_items[i];
                if (target) {
                    burin_uia_item_addref(&target->frag_iface);
                }
                break;
            }
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (target) *pRetVal = &target->frag_iface;
    return S_OK;
}

/* Item provider COM callbacks */
static HRESULT STDMETHODCALLTYPE burin_uia_item_qi(void *This, REFIID riid, void **ppvObject) {
    if (!ppvObject) return E_POINTER;
    *ppvObject = NULL;
    if (!This || !riid) return E_INVALIDARG;
    BurinUiaItemNode *item = ((BurinUiaItemSubIface *)This)->owner;
    if (!item) return E_NOINTERFACE;
    void *iface = NULL;
    if (burin_guid_eq(riid, &BURIN_IID_IUnknown) ||
        burin_guid_eq(riid, &BURIN_IID_IRawElementProviderSimple))
    {
        iface = &item->simple_iface;
    } else if (burin_guid_eq(riid, &BURIN_IID_IRawElementProviderFragment)) {
        iface = &item->frag_iface;
    } else if (burin_guid_eq(riid, &BURIN_IID_IInvokeProvider)) {
        iface = &item->invoke_iface;
    }
    if (!iface) return E_NOINTERFACE;
    burin_uia_item_addref(iface);
    *ppvObject = iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_options(void *This, int *pRetVal) {
    (void)This;
    if (!pRetVal) return E_POINTER;
    *pRetVal = BURIN_UIA_PROVIDER_OPTIONS_SERVER_SIDE;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_pattern(void *This, int patternId, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    AcquireSRWLockExclusive(&g_uia_lock);
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, NULL, NULL);
    if (!item) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    if (patternId == BURIN_UIA_INVOKE_PATTERN_ID) {
        burin_uia_item_addref(&node->invoke_iface);
        *pRetVal = &node->invoke_iface;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_prop(void *This, int propertyId, VARIANT *pRetVal) {
    if (!pRetVal) return E_POINTER;
    memset(pRetVal, 0, sizeof(*pRetVal));
    pRetVal->vt = VT_EMPTY;
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    BurinWin32ActionItemSlot item_copy;
    int reports_focus = 0;
    uint32_t focused_id = 0U;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, &slot, NULL);
    if (!item || !slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    item_copy = *item;
    reports_focus = burin_slot_reports_uia_focus_locked(slot);
    focused_id = slot->action_surface.focused_action_id;
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (propertyId == BURIN_UIA_CONTROL_TYPE_PROP_ID) {
        pRetVal->vt   = VT_I4;
        pRetVal->lVal = BURIN_UIA_BUTTON_CONTROL_TYPE_ID;
    } else if (propertyId == BURIN_UIA_NAME_PROP_ID) {
        WCHAR label_w[64];
        burin_utf8_to_utf16_slice(
            (const uint8_t *)item_copy.label_utf8,
            (size_t)item_copy.label_len,
            label_w,
            sizeof(label_w) / sizeof(WCHAR)
        );
        BSTR b = burin_alloc_bstr(label_w);
        if (b) {
            pRetVal->vt      = VT_BSTR;
            pRetVal->bstrVal = b;
        }
    } else if (propertyId == BURIN_UIA_AUTOMATION_ID_PROP_ID) {
        char id_u8[32];
        WCHAR id_w[32];
        int n = snprintf(id_u8, sizeof(id_u8), "%u", (unsigned)item_copy.action_id);
        if (n < 0) n = 0;
        burin_utf8_to_utf16_slice((const uint8_t *)id_u8, (size_t)n, id_w, sizeof(id_w) / sizeof(WCHAR));
        BSTR b = burin_alloc_bstr(id_w);
        if (b) {
            pRetVal->vt      = VT_BSTR;
            pRetVal->bstrVal = b;
        }
    } else if (propertyId == BURIN_UIA_IS_ENABLED_PROP_ID ||
               propertyId == BURIN_UIA_IS_KEYBOARD_FOCUSABLE_PROP_ID)
    {
        pRetVal->vt      = VT_BOOL;
        pRetVal->boolVal = item_copy.enabled ? VARIANT_TRUE : VARIANT_FALSE;
    } else if (propertyId == BURIN_UIA_HAS_KEYBOARD_FOCUS_PROP_ID) {
        int focused = (reports_focus && item_copy.enabled && focused_id == item_copy.action_id) ? 1 : 0;
        pRetVal->vt      = VT_BOOL;
        pRetVal->boolVal = focused ? VARIANT_TRUE : VARIANT_FALSE;
    } else if (propertyId == BURIN_UIA_IS_CONTROL_ELEMENT_PROP_ID ||
               propertyId == BURIN_UIA_IS_CONTENT_ELEMENT_PROP_ID)
    {
        pRetVal->vt      = VT_BOOL;
        pRetVal->boolVal = VARIANT_TRUE;
    }
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_host(void *This, void **pRetVal) {
    (void)This;
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_navigate(void *This, int direction, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    void *result_iface = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    size_t live_idx = 0U;
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, &slot, &live_idx);
    if (!item || !slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    BurinUiaSlotProviders *sp = &g_uia_providers[node->slot_index];
    if (direction == BURIN_UIA_NAV_PARENT) {
        BurinUiaRootNode *r = sp->root;
        if (r && !r->retired) {
            burin_uia_root_addref(&r->frag_iface);
            result_iface = &r->frag_iface;
        }
    } else if (direction == BURIN_UIA_NAV_NEXT_SIBLING) {
        if (live_idx + 1U < slot->action_surface.count) {
            BurinUiaItemNode *sib = sp->active_items[live_idx + 1U];
            if (sib && !sib->retired) {
                burin_uia_item_addref(&sib->frag_iface);
                result_iface = &sib->frag_iface;
            }
        }
    } else if (direction == BURIN_UIA_NAV_PREVIOUS_SIBLING) {
        if (live_idx > 0U) {
            BurinUiaItemNode *sib = sp->active_items[live_idx - 1U];
            if (sib && !sib->retired) {
                burin_uia_item_addref(&sib->frag_iface);
                result_iface = &sib->frag_iface;
            }
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    *pRetVal = result_iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_runtime_id(void *This, SAFEARRAY **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    burin_ensure_uia();
    uint32_t sid = 0U;
    uint32_t aid = 0U;
    PFN_SafeArrayCreateVector pfn_create = NULL;
    PFN_SafeArrayPutElement pfn_put = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, &slot, NULL);
    if (!item || !slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    sid = slot->surface_id;
    aid = item->action_id;
    pfn_create = g_pfn_SafeArrayCreateVector;
    pfn_put = g_pfn_SafeArrayPutElement;
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (!pfn_create || !pfn_put) return S_OK;
    SAFEARRAY *psa = pfn_create(VT_I4, 0, 3);
    if (!psa) return S_OK;
    int ids[3] = {
        BURIN_UIA_APPEND_RUNTIME_ID,
        (int)sid,
        (int)aid
    };
    for (LONG i = 0; i < 3; ++i) {
        (void)pfn_put(psa, &i, &ids[i]);
    }
    *pRetVal = psa;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_bounds(void *This, BurinUiaRect *pRetVal) {
    if (!pRetVal) return E_POINTER;
    memset(pRetVal, 0, sizeof(*pRetVal));
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    HWND hwnd = NULL;
    double sc = 1.0;
    float ix = 0.0f, iy = 0.0f, iw = 0.0f, ih = 0.0f;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, &slot, NULL);
    if (!item || !slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    hwnd = slot->hwnd;
    sc = (double)burin_win32_sanitize_scale(slot->scale);
    ix = item->x; iy = item->y; iw = item->width; ih = item->height;
    ReleaseSRWLockExclusive(&g_uia_lock);

    POINT origin = { 0, 0 };
    if (hwnd) {
        ClientToScreen(hwnd, &origin);
    }
    pRetVal->left   = (double)origin.x + (double)ix * sc;
    pRetVal->top    = (double)origin.y + (double)iy * sc;
    pRetVal->width  = (double)iw * sc;
    pRetVal->height = (double)ih * sc;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_set_focus(void *This) {
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, &slot, NULL);
    if (!item || !slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    if (!item->enabled) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTENABLED;
    }
    if (!slot->hwnd) {
        slot->action_focus_explicit = 1;
        (void)burin_win32_action_surface_focus_by_id(&slot->action_surface, item->action_id);
        ReleaseSRWLockExclusive(&g_uia_lock);
        return S_OK;
    }
    slot->has_pending_uia_focus       = 1;
    slot->pending_uia_focus_epoch     = slot->surface_epoch;
    slot->pending_uia_focus_gen       = slot->action_surface.generation;
    slot->pending_uia_focus_action_id = item->action_id;
    BOOL posted = PostMessageW(
        slot->hwnd,
        BURIN_WM_UIA_SET_FOCUS,
        (WPARAM)slot->surface_epoch,
        (LPARAM)slot->action_surface.generation
    );
    if (!posted) {
        slot->has_pending_uia_focus = 0;
        DWORD err = GetLastError();
        ReleaseSRWLockExclusive(&g_uia_lock);
        return err ? HRESULT_FROM_WIN32(err) : E_FAIL;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_frag_root(void *This, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    BurinUiaRootNode *r = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    if (burin_live_item_for_node_locked(node, &slot, NULL) && slot) {
        r = g_uia_providers[node->slot_index].root;
        if (r && !r->retired) {
            burin_uia_root_addref(&r->root_iface);
        } else {
            r = NULL;
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (!r) return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    *pRetVal = &r->root_iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_invoke(void *This) {
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, &slot, NULL);
    if (!item || !slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    if (!item->enabled) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTENABLED;
    }
    uint32_t prev_focus = slot->action_surface.focused_action_id;
    /* Enqueue directly under g_uia_lock so the event carries the exact generation
     * the UIA client acted on and rejects immediately if the inbox is full. */
    if (!burin_win32_action_surface_invoke_by_id(
            &slot->action_surface,
            item->action_id,
            (uint8_t)BURIN_ACTION_SOURCE_UIA))
    {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return E_FAIL;
    }
    slot->action_focus_explicit = 1;
    if (slot->hwnd) {
        BOOL posted = PostMessageW(
            slot->hwnd,
            BURIN_WM_UIA_INVOKE,
            (WPARAM)slot->surface_epoch,
            (LPARAM)slot->action_surface.generation
        );
        if (!posted) {
            slot->action_surface.inbox_head -= 1U;
            slot->action_surface.focused_action_id = prev_focus;
            burin_win32_action_surface_sync_focus_flags(&slot->action_surface);
            DWORD err = GetLastError();
            ReleaseSRWLockExclusive(&g_uia_lock);
            return err ? HRESULT_FROM_WIN32(err) : E_FAIL;
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    return S_OK;
}

static const BurinUiaSimpleVtbl g_uia_root_simple_vtbl = {
    burin_uia_root_qi,
    burin_uia_root_addref,
    burin_uia_root_release,
    burin_uia_root_get_options,
    burin_uia_root_get_pattern,
    burin_uia_root_get_prop,
    burin_uia_root_get_host
};

static const BurinUiaFragmentVtbl g_uia_root_frag_vtbl = {
    burin_uia_root_qi,
    burin_uia_root_addref,
    burin_uia_root_release,
    burin_uia_root_navigate,
    burin_uia_root_get_runtime_id,
    burin_uia_root_get_bounds,
    burin_uia_root_get_embedded_roots,
    burin_uia_root_set_focus,
    burin_uia_root_get_frag_root
};

static const BurinUiaFragmentRootVtbl g_uia_root_frag_root_vtbl = {
    burin_uia_root_qi,
    burin_uia_root_addref,
    burin_uia_root_release,
    burin_uia_root_from_point,
    burin_uia_root_get_focus
};

static const BurinUiaSimpleVtbl g_uia_item_simple_vtbl = {
    burin_uia_item_qi,
    burin_uia_item_addref,
    burin_uia_item_release,
    burin_uia_item_get_options,
    burin_uia_item_get_pattern,
    burin_uia_item_get_prop,
    burin_uia_item_get_host
};

static const BurinUiaFragmentVtbl g_uia_item_frag_vtbl = {
    burin_uia_item_qi,
    burin_uia_item_addref,
    burin_uia_item_release,
    burin_uia_item_navigate,
    burin_uia_item_get_runtime_id,
    burin_uia_item_get_bounds,
    burin_uia_root_get_embedded_roots,
    burin_uia_item_set_focus,
    burin_uia_item_get_frag_root
};

static const BurinUiaInvokeVtbl g_uia_item_invoke_vtbl = {
    burin_uia_item_qi,
    burin_uia_item_addref,
    burin_uia_item_release,
    burin_uia_item_invoke
};

static void burin_retire_slot_uia_providers_locked(size_t slot_index) {
    if (slot_index >= BURIN_WIN32_MAX_SURFACES) return;
    BurinUiaSlotProviders *sp = &g_uia_providers[slot_index];
    if (sp->root) {
        BurinUiaRootNode *r = sp->root;
        sp->root = NULL;
        r->retired = 1;
        burin_uia_root_release(&r->simple_iface);
    }
    for (size_t i = 0; i < BURIN_WIN32_MAX_SURFACE_ACTIONS; ++i) {
        BurinUiaItemNode *n = sp->active_items[i];
        if (n) {
            sp->active_items[i] = NULL;
            n->retired = 1;
            burin_uia_item_release(&n->simple_iface);
        }
    }
}

static void burin_ensure_slot_uia_providers_locked(size_t slot_index) {
    if (slot_index >= BURIN_WIN32_MAX_SURFACES) return;
    BurinUiaSlotProviders *sp = &g_uia_providers[slot_index];
    BurinWin32SurfaceSlot *slot = &g_surfaces[slot_index];

    if (!slot->active || slot->pending_destroy) {
        burin_retire_slot_uia_providers_locked(slot_index);
        return;
    }

    if (!sp->root || sp->root->surface_epoch != slot->surface_epoch || sp->root->surface_id != slot->surface_id) {
        burin_retire_slot_uia_providers_locked(slot_index);
        BurinUiaRootNode *r = (BurinUiaRootNode *)calloc(1U, sizeof(BurinUiaRootNode));
        if (r) {
            r->simple_iface.lpVtbl = &g_uia_root_simple_vtbl;
            r->simple_iface.owner  = r;
            r->frag_iface.lpVtbl   = &g_uia_root_frag_vtbl;
            r->frag_iface.owner    = r;
            r->root_iface.lpVtbl   = &g_uia_root_frag_root_vtbl;
            r->root_iface.owner    = r;
            r->ref_count           = 1L;
            r->slot_index          = slot_index;
            r->surface_id          = slot->surface_id;
            r->surface_epoch       = slot->surface_epoch;
            r->retired             = 0;
            (void)InterlockedIncrement(&g_uia_live_refs);
            sp->root = r;
        }
    }

    BurinUiaItemNode *prev_items[BURIN_WIN32_MAX_SURFACE_ACTIONS];
    int reused[BURIN_WIN32_MAX_SURFACE_ACTIONS];
    for (size_t i = 0; i < BURIN_WIN32_MAX_SURFACE_ACTIONS; ++i) {
        prev_items[i] = sp->active_items[i];
        reused[i] = 0;
        sp->active_items[i] = NULL;
    }

    for (size_t i = 0; i < slot->action_surface.count; ++i) {
        uint32_t aid = slot->action_surface.items[i].action_id;
        BurinUiaItemNode *bound = NULL;
        for (size_t j = 0; j < BURIN_WIN32_MAX_SURFACE_ACTIONS; ++j) {
            if (prev_items[j] && !reused[j] &&
                prev_items[j]->action_id == aid &&
                prev_items[j]->surface_epoch == slot->surface_epoch)
            {
                bound = prev_items[j];
                reused[j] = 1;
                break;
            }
        }
        if (!bound) {
            BurinUiaItemNode *n = (BurinUiaItemNode *)calloc(1U, sizeof(BurinUiaItemNode));
            if (n) {
                n->simple_iface.lpVtbl = &g_uia_item_simple_vtbl;
                n->simple_iface.owner  = n;
                n->frag_iface.lpVtbl   = &g_uia_item_frag_vtbl;
                n->frag_iface.owner    = n;
                n->invoke_iface.lpVtbl = &g_uia_item_invoke_vtbl;
                n->invoke_iface.owner  = n;
                n->ref_count           = 1L;
                n->slot_index          = slot_index;
                n->surface_id          = slot->surface_id;
                n->surface_epoch       = slot->surface_epoch;
                n->action_id           = aid;
                n->retired             = 0;
                (void)InterlockedIncrement(&g_uia_live_refs);
                bound = n;
            }
        }
        sp->active_items[i] = bound;
    }

    for (size_t j = 0; j < BURIN_WIN32_MAX_SURFACE_ACTIONS; ++j) {
        if (prev_items[j] && !reused[j]) {
            prev_items[j]->retired = 1;
            burin_uia_item_release(&prev_items[j]->simple_iface);
        }
    }
}

static size_t burin_slot_index_of(const BurinWin32SurfaceSlot *slot) {
    return (size_t)(slot - &g_surfaces[0]);
}

static void burin_raise_uia_focus_if_listening(uint32_t surface_id) {
    BurinUiaItemNode *focus_node = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (burin_slot_reports_uia_focus_locked(slot)) {
        size_t sidx = burin_slot_index_of(slot);
        burin_ensure_slot_uia_providers_locked(sidx);
        for (size_t i = 0; i < slot->action_surface.count; ++i) {
            if (slot->action_surface.items[i].action_id == slot->action_surface.focused_action_id &&
                slot->action_surface.items[i].enabled)
            {
                focus_node = g_uia_providers[sidx].active_items[i];
                if (focus_node) burin_uia_item_addref(&focus_node->simple_iface);
                break;
            }
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (focus_node) {
        if (g_pfn_UiaClientsAreListening && g_pfn_UiaClientsAreListening() && g_pfn_UiaRaiseAutomationEvent) {
            (void)g_pfn_UiaRaiseAutomationEvent(&focus_node->simple_iface, BURIN_UIA_FOCUS_CHANGED_EVENT_ID);
        }
        burin_uia_item_release(&focus_node->simple_iface);
    }
}

static void burin_raise_uia_invoked_if_listening(uint32_t surface_id, uint32_t action_id) {
    BurinUiaItemNode *inv_node = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        size_t sidx = burin_slot_index_of(slot);
        burin_ensure_slot_uia_providers_locked(sidx);
        for (size_t i = 0; i < slot->action_surface.count; ++i) {
            if (slot->action_surface.items[i].action_id == action_id) {
                inv_node = g_uia_providers[sidx].active_items[i];
                if (inv_node) burin_uia_item_addref(&inv_node->simple_iface);
                break;
            }
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (inv_node) {
        if (g_pfn_UiaClientsAreListening && g_pfn_UiaClientsAreListening() && g_pfn_UiaRaiseAutomationEvent) {
            (void)g_pfn_UiaRaiseAutomationEvent(&inv_node->simple_iface, BURIN_UIA_INVOKE_INVOKED_EVENT_ID);
        }
        burin_uia_item_release(&inv_node->simple_iface);
    }
}

int burin_win32_publish_surface_actions(
    uint32_t                    surface_id,
    const BurinWin32ActionDesc *actions,
    size_t                      action_count
) {
    int structure_changed = 0;
    int focus_changed = 0;
    BurinUiaRootNode *root_ref = NULL;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (!slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return 0;
    }
    uint32_t prev_focus = slot->action_surface.focused_action_id;
    slot->action_surface.surface_id = surface_id;
    if (!burin_win32_action_surface_publish(&slot->action_surface, actions, action_count)) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return 0;
    }
    if (!slot->keyboard_actions_enabled && !slot->action_focus_explicit) {
        slot->action_surface.focused_action_id = 0U;
        burin_win32_action_surface_sync_focus_flags(&slot->action_surface);
    } else if (slot->action_surface.focused_action_id == 0U) {
        slot->action_focus_explicit = 0;
    }
    size_t sidx = burin_slot_index_of(slot);
    burin_ensure_slot_uia_providers_locked(sidx);
    structure_changed = slot->action_surface.structure_changed;
    focus_changed = (burin_slot_reports_uia_focus_locked(slot) &&
                     slot->action_surface.focused_action_id != prev_focus) ? 1 : 0;
    if (structure_changed && g_uia_providers[sidx].root) {
        root_ref = g_uia_providers[sidx].root;
        burin_uia_root_addref(&root_ref->simple_iface);
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (root_ref) {
        if (g_pfn_UiaClientsAreListening && g_pfn_UiaClientsAreListening() &&
            g_pfn_UiaRaiseStructureChangedEvent)
        {
            int rt[2] = { BURIN_UIA_APPEND_RUNTIME_ID, (int)surface_id };
            (void)g_pfn_UiaRaiseStructureChangedEvent(
                &root_ref->simple_iface,
                BURIN_UIA_STRUCTURE_CHILDREN_INVALIDATED,
                rt,
                2
            );
        }
        burin_uia_root_release(&root_ref->simple_iface);
    }
    if (focus_changed) {
        burin_raise_uia_focus_if_listening(surface_id);
    }
    return 1;
}

uint32_t burin_win32_get_focused_surface_action(uint32_t surface_id) {
    uint32_t focused = 0U;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) focused = slot->action_surface.focused_action_id;
    ReleaseSRWLockExclusive(&g_uia_lock);
    return focused;
}

uint64_t burin_win32_get_surface_action_generation(uint32_t surface_id) {
    uint64_t gen = 0ULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) gen = slot->action_surface.generation;
    ReleaseSRWLockExclusive(&g_uia_lock);
    return gen;
}

uint32_t burin_win32_navigate_surface_action(uint32_t surface_id, int delta) {
    uint32_t next_id = 0U;
    int changed = 0;
    HWND hwnd = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        uint32_t prev = slot->action_surface.focused_action_id;
        next_id = burin_win32_action_surface_navigate(&slot->action_surface, delta);
        if (next_id != 0U) {
            slot->action_focus_explicit = 1;
        }
        changed = (next_id != prev) ? 1 : 0;
        hwnd = slot->hwnd;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (changed) {
        burin_raise_uia_focus_if_listening(surface_id);
        if (hwnd) InvalidateRect(hwnd, NULL, FALSE);
    }
    return next_id;
}

int burin_win32_focus_surface_action(uint32_t surface_id, uint32_t action_id) {
    int ok = 0;
    int changed = 0;
    HWND hwnd = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        uint32_t prev = slot->action_surface.focused_action_id;
        ok = burin_win32_action_surface_focus_by_id(&slot->action_surface, action_id);
        if (ok) {
            slot->action_focus_explicit = 1;
        }
        changed = (ok && action_id != prev) ? 1 : 0;
        hwnd = slot->hwnd;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (changed) {
        burin_raise_uia_focus_if_listening(surface_id);
        if (hwnd) InvalidateRect(hwnd, NULL, FALSE);
    }
    return ok;
}

int burin_win32_invoke_surface_action(uint32_t surface_id, uint32_t action_id, uint8_t source) {
    int ok = 0;
    HWND hwnd = NULL;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot && burin_win32_action_surface_invoke_by_id(&slot->action_surface, action_id, source)) {
        ok = 1;
        slot->action_focus_explicit = 1;
        hwnd = slot->hwnd;
        size_t sidx = burin_slot_index_of(slot);
        burin_ensure_slot_uia_providers_locked(sidx);
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (!ok) return 0;
    if (hwnd) {
        (void)PostMessageW(hwnd, BURIN_WM_ACTION_WAKE, (WPARAM)surface_id, (LPARAM)action_id);
        InvalidateRect(hwnd, NULL, FALSE);
    }
    return 1;
}

int burin_win32_invoke_focused_surface_action(uint32_t surface_id, uint8_t source) {
    uint32_t focused = burin_win32_get_focused_surface_action(surface_id);
    if (focused == 0U) return 0;
    return burin_win32_invoke_surface_action(surface_id, focused, source);
}

int burin_win32_invoke_surface_action_at_point(uint32_t surface_id, float logical_x, float logical_y) {
    int ok = 0;
    HWND hwnd = NULL;
    uint32_t aid = 0U;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot && burin_win32_action_surface_invoke_at_point(&slot->action_surface, logical_x, logical_y)) {
        ok = 1;
        slot->action_focus_explicit = 1;
        hwnd = slot->hwnd;
        aid = slot->action_surface.focused_action_id;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (!ok) return 0;
    if (hwnd) {
        (void)PostMessageW(hwnd, BURIN_WM_ACTION_WAKE, (WPARAM)surface_id, (LPARAM)aid);
        InvalidateRect(hwnd, NULL, FALSE);
    }
    return 1;
}

void burin_win32_set_surface_keyboard_actions_enabled(uint32_t surface_id, int enabled) {
    int focus_changed = 0;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        slot->keyboard_actions_enabled = enabled ? 1 : 0;
        slot->suppress_next_char = 0;
        slot->consumed_keydown_vk = 0U;
        if (slot->keyboard_actions_enabled) {
            if (slot->action_surface.focused_action_id == 0U) {
                for (size_t i = 0; i < slot->action_surface.count; ++i) {
                    if (slot->action_surface.items[i].enabled) {
                        slot->action_surface.focused_action_id = slot->action_surface.items[i].action_id;
                        burin_win32_action_surface_sync_focus_flags(&slot->action_surface);
                        focus_changed = slot->is_focused ? 1 : 0;
                        break;
                    }
                }
            }
        } else {
            slot->action_focus_explicit = 0;
            slot->action_surface.focused_action_id = 0U;
            burin_win32_action_surface_sync_focus_flags(&slot->action_surface);
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    if (focus_changed) {
        burin_raise_uia_focus_if_listening(surface_id);
    }
}

int burin_win32_poll_surface_action(uint32_t surface_id, BurinWin32ActionEvent *out_event) {
    if (!out_event) return 0;
    int got = 0;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        slot->client_polls_actions = 1;
        got = burin_win32_action_surface_poll_validated(&slot->action_surface, out_event);
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    if (got) {
        burin_raise_uia_invoked_if_listening(out_event->surface_id, out_event->action_id);
    }
    return got;
}

static int burin_surface_action_target_still_valid(
    uint32_t surface_id,
    uint64_t expected_epoch,
    uint32_t action_id,
    float    *inout_x,
    float    *inout_y
) {
    int ok = 0;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot && slot->active && !slot->pending_destroy && slot->surface_epoch == expected_epoch) {
        float rx = 0.0f;
        float ry = 0.0f;
        if (burin_win32_action_surface_resolve_unhidden_point(
                &slot->action_surface,
                action_id,
                *inout_x,
                *inout_y,
                1,
                &rx,
                &ry))
        {
            *inout_x = rx;
            *inout_y = ry;
            ok = 1;
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    return ok;
}

int burin_win32_forward_action_to_input(const BurinWin32ActionEvent *ev) {
    if (!ev || ev->surface_id == 0U || ev->action_id == 0U) return 0;

    uint64_t start_epoch = 0ULL;
    float lx = ev->logical_x;
    float ly = ev->logical_y;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(ev->surface_id);
    if (slot && slot->active && !slot->pending_destroy) {
        start_epoch = slot->surface_epoch;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (start_epoch == 0ULL) return 0;
    if (!burin_surface_action_target_still_valid(ev->surface_id, start_epoch, ev->action_id, &lx, &ly)) {
        return 0;
    }

    if (ev->surface_id == 1U) {
        burin_send_pointer(BURIN_POINTER_MOVE, 0U, lx, ly);
    }
    burin_forward_etch_input(ev->surface_id, BURIN_INPUT_POINTER_MOVE, 0U, lx, ly, 0.0f, 0.0f, 0U, NULL, 0U);

    if (!burin_surface_action_target_still_valid(ev->surface_id, start_epoch, ev->action_id, &lx, &ly)) {
        return 0;
    }
    if (ev->surface_id == 1U) {
        burin_send_pointer(BURIN_POINTER_DOWN, 1U, lx, ly);
    }
    burin_forward_etch_input(ev->surface_id, BURIN_INPUT_POINTER_DOWN, 1U, lx, ly, 0.0f, 0.0f, 0U, NULL, 0U);

    if (!burin_surface_action_target_still_valid(ev->surface_id, start_epoch, ev->action_id, &lx, &ly)) {
        return 0;
    }
    if (ev->surface_id == 1U) {
        burin_send_pointer(BURIN_POINTER_UP, 1U, lx, ly);
    }
    burin_forward_etch_input(ev->surface_id, BURIN_INPUT_POINTER_UP, 1U, lx, ly, 0.0f, 0.0f, 0U, NULL, 0U);
    return 1;
}

void *burin_win32_get_surface_uia_root_provider(uint32_t surface_id) {
    void *prov = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        size_t sidx = burin_slot_index_of(slot);
        burin_ensure_slot_uia_providers_locked(sidx);
        if (g_uia_providers[sidx].root) {
            burin_uia_root_addref(&g_uia_providers[sidx].root->simple_iface);
            prov = &g_uia_providers[sidx].root->simple_iface;
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    return prov;
}

void *burin_win32_get_surface_uia_action_provider(uint32_t surface_id, uint32_t action_id) {
    if (action_id == 0U) return NULL;
    void *prov = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        size_t sidx = burin_slot_index_of(slot);
        burin_ensure_slot_uia_providers_locked(sidx);
        for (size_t i = 0; i < slot->action_surface.count; ++i) {
            if (slot->action_surface.items[i].action_id == action_id &&
                g_uia_providers[sidx].active_items[i] != NULL)
            {
                burin_uia_item_addref(&g_uia_providers[sidx].active_items[i]->simple_iface);
                prov = &g_uia_providers[sidx].active_items[i]->simple_iface;
                break;
            }
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    return prov;
}

/* Stubbed C11 self-test exercising the header state machine and UIA COM provider vtables
 * (NavigateDirection traversal, refcounting, retirement across action removal & surface epoch
 * rotation, default-mode focus reporting, and hit-testing). Returns 1 on pass, 0 on failure. */
int burin_win32_uia_provider_run_self_test(void) {
    if (!burin_win32_action_surface_run_self_test()) return 0;

    const size_t sidx = BURIN_WIN32_MAX_SURFACES - 1U;
    const uint32_t test_sid = 777U;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = &g_surfaces[sidx];
    if (slot->active) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return 0;
    }
    memset(slot, 0, sizeof(*slot));
    slot->active = 1;
    slot->surface_id = test_sid;
    slot->width = 320U;
    slot->height = 240U;
    slot->logical_width = 320U;
    slot->logical_height = 240U;
    slot->scale = 1.0f;
    slot->is_focused = 0;
    slot->keyboard_actions_enabled = 0;
    slot->action_focus_explicit = 0;
    slot->surface_epoch = g_next_surface_epoch++;
    burin_win32_action_surface_init(&slot->action_surface, test_sid);
    ReleaseSRWLockExclusive(&g_uia_lock);

    BurinWin32ActionDesc acts[2] = {
        { .action_id = 101U, .label_utf8 = "Alpha", .enabled = 1U, .x = 10.0f, .y = 20.0f, .width = 100.0f, .height = 30.0f },
        { .action_id = 102U, .label_utf8 = "Beta", .enabled = 0U, .x = 10.0f, .y = 60.0f, .width = 100.0f, .height = 30.0f },
    };
    if (!burin_win32_publish_surface_actions(test_sid, acts, 2U)) return 0;
    /* In default mode (keyboard_actions_enabled == 0), publish must not auto-focus. */
    if (burin_win32_get_focused_surface_action(test_sid) != 0U) return 0;

    BurinUiaRootSubIface *root_simple =
        (BurinUiaRootSubIface *)burin_win32_get_surface_uia_root_provider(test_sid);
    if (!root_simple) return 0;
    const BurinUiaSimpleVtbl *root_svtbl = (const BurinUiaSimpleVtbl *)root_simple->lpVtbl;

    BurinUiaRootSubIface *root_frag = NULL;
    if (root_svtbl->QueryInterface(root_simple, &BURIN_IID_IRawElementProviderFragment, (void **)&root_frag) != S_OK || !root_frag) {
        root_svtbl->Release(root_simple);
        return 0;
    }
    const BurinUiaFragmentVtbl *root_fvtbl = (const BurinUiaFragmentVtbl *)root_frag->lpVtbl;

    /* Navigate FirstChild (3) -> item 101, then NextSibling (1) -> item 102. */
    BurinUiaItemSubIface *child1 = NULL;
    if (root_fvtbl->Navigate(root_frag, BURIN_UIA_NAV_FIRST_CHILD, (void **)&child1) != S_OK || !child1) return 0;
    const BurinUiaFragmentVtbl *item_fvtbl = (const BurinUiaFragmentVtbl *)child1->lpVtbl;

    BurinUiaItemSubIface *child2 = NULL;
    if (item_fvtbl->Navigate(child1, BURIN_UIA_NAV_NEXT_SIBLING, (void **)&child2) != S_OK || !child2) return 0;

    /* Disabled item 102 must return BURIN_UIA_E_ELEMENTNOTENABLED on Invoke. */
    BurinUiaItemSubIface *inv2 = NULL;
    if (item_fvtbl->QueryInterface(child2, &BURIN_IID_IInvokeProvider, (void **)&inv2) != S_OK || !inv2) return 0;
    const BurinUiaInvokeVtbl *inv_vtbl = (const BurinUiaInvokeVtbl *)inv2->lpVtbl;
    if (inv_vtbl->Invoke(inv2) != BURIN_UIA_E_ELEMENTNOTENABLED) return 0;

    /* Enabled item 101 Invoke queues an event and polls cleanly. */
    BurinUiaItemSubIface *inv1 = NULL;
    if (item_fvtbl->QueryInterface(child1, &BURIN_IID_IInvokeProvider, (void **)&inv1) != S_OK || !inv1) return 0;
    if (inv_vtbl->Invoke(inv1) != S_OK) return 0;
    BurinWin32ActionEvent polled;
    if (!burin_win32_poll_surface_action(test_sid, &polled) || polled.action_id != 101U) return 0;

    /* Remove item 101 and verify retained inv1 returns BURIN_UIA_E_ELEMENTNOTAVAILABLE. */
    BurinWin32ActionDesc acts_only2[1] = {
        { .action_id = 102U, .label_utf8 = "Beta", .enabled = 1U, .x = 10.0f, .y = 60.0f, .width = 100.0f, .height = 30.0f },
    };
    if (!burin_win32_publish_surface_actions(test_sid, acts_only2, 1U)) return 0;
    if (inv_vtbl->Invoke(inv1) != BURIN_UIA_E_ELEMENTNOTAVAILABLE) return 0;

    inv_vtbl->Release(inv1);
    inv_vtbl->Release(inv2);
    item_fvtbl->Release(child1);
    item_fvtbl->Release(child2);
    root_fvtbl->Release(root_frag);
    root_svtbl->Release(root_simple);

    AcquireSRWLockExclusive(&g_uia_lock);
    slot->surface_epoch = g_next_surface_epoch++;
    burin_retire_slot_uia_providers_locked(sidx);
    memset(slot, 0, sizeof(*slot));
    ReleaseSRWLockExclusive(&g_uia_lock);
    return 1;
}
