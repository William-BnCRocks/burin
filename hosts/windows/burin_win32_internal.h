#ifndef BURIN_WIN32_INTERNAL_H
#define BURIN_WIN32_INTERNAL_H

#if defined(BURIN_TRAY_HEADLESS)
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "burin_win32.h"

#ifndef WINAPI
#define WINAPI
#endif
#ifndef STDMETHODCALLTYPE
#define STDMETHODCALLTYPE
#endif
#ifndef CALLBACK
#define CALLBACK
#endif

typedef int                BOOL;
typedef unsigned int       UINT;
typedef unsigned long      ULONG;
typedef unsigned long      DWORD;
typedef uint16_t           WORD;
typedef uint16_t           WCHAR;
typedef WCHAR              OLECHAR;
typedef WCHAR             *BSTR;
typedef uint16_t           VARTYPE;
typedef int32_t            HRESULT;
typedef uintptr_t          WPARAM;
typedef intptr_t           LPARAM;
typedef intptr_t           LRESULT;
typedef void              *HMODULE;
typedef void              *HANDLE;
typedef void              *HMONITOR;
typedef void              *HCURSOR;
typedef void              *HBITMAP;
typedef void              *HMENU;
typedef void              *HIMC;
typedef uint16_t           ATOM;
typedef intptr_t           LONG_PTR;
typedef uintptr_t          UINT_PTR;

#ifndef TRUE
#define TRUE 1
#endif
#ifndef FALSE
#define FALSE 0
#endif

#ifndef S_OK
#define S_OK           ((HRESULT)0x00000000L)
#endif
#ifndef E_INVALIDARG
#define E_INVALIDARG   ((HRESULT)0x80070057L)
#endif
#ifndef E_POINTER
#define E_POINTER      ((HRESULT)0x80004003L)
#endif
#ifndef E_NOINTERFACE
#define E_NOINTERFACE  ((HRESULT)0x80004002L)
#endif
#ifndef E_FAIL
#define E_FAIL         ((HRESULT)0x80000005L)
#endif
#ifndef HRESULT_FROM_WIN32
#define HRESULT_FROM_WIN32(x) ((HRESULT)((x) <= 0 ? (x) : (((x) & 0x0000FFFFU) | (7U << 16) | 0x80000000U)))
#endif

#ifndef WM_USER
#define WM_USER 0x0400U
#endif
#ifndef WM_APP
#define WM_APP  0x8000U
#endif

typedef struct GUID {
    uint32_t Data1;
    uint16_t Data2;
    uint16_t Data3;
    uint8_t  Data4[8];
} GUID;
typedef const GUID *REFIID;

typedef struct POINT {
    LONG x;
    LONG y;
} POINT;

typedef struct RECT {
    LONG left;
    LONG top;
    LONG right;
    LONG bottom;
} RECT;

typedef struct SAFEARRAY {
    VARTYPE vt;
    ULONG   len;
    int     data[8];
} SAFEARRAY;

#define VT_EMPTY (0U)
#define VT_I4    (3U)
#define VT_BSTR  (8U)
#define VT_BOOL  (11U)
#define VARIANT_TRUE  ((int16_t)-1)
#define VARIANT_FALSE ((int16_t)0)

typedef struct VARIANT {
    VARTYPE vt;
    union {
        int32_t lVal;
        BSTR    bstrVal;
        int16_t boolVal;
    };
} VARIANT;

typedef struct SRWLOCK {
    int locked;
} SRWLOCK;
#define SRWLOCK_INIT { 0 }
static inline void AcquireSRWLockExclusive(SRWLOCK *lock) { if (lock) lock->locked = 1; }
static inline void ReleaseSRWLockExclusive(SRWLOCK *lock) { if (lock) lock->locked = 0; }

static inline LONG InterlockedIncrement(volatile LONG *v) { return ++(*v); }
static inline LONG InterlockedDecrement(volatile LONG *v) { return --(*v); }
static inline LONG InterlockedCompareExchange(volatile LONG *dst, LONG exch, LONG comp) {
    LONG prev = *dst;
    if (prev == comp) *dst = exch;
    return prev;
}

static inline void VariantInit(VARIANT *v) {
    if (v) memset(v, 0, sizeof(*v));
}

static inline BOOL GetClientRect(HWND hwnd, RECT *rc) {
    (void)hwnd;
    if (!rc) return FALSE;
    rc->left = 0;
    rc->top = 0;
    rc->right = 320;
    rc->bottom = 240;
    return TRUE;
}

static inline BOOL ClientToScreen(HWND hwnd, POINT *pt) {
    (void)hwnd;
    (void)pt;
    return TRUE;
}

static inline BOOL ScreenToClient(HWND hwnd, POINT *pt) {
    (void)hwnd;
    (void)pt;
    return TRUE;
}

static inline BOOL PostMessageW(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    (void)hwnd;
    (void)msg;
    (void)wp;
    (void)lp;
    return TRUE;
}

static inline DWORD GetLastError(void) { return 0U; }

static inline BOOL InvalidateRect(HWND hwnd, const RECT *rc, BOOL erase) {
    (void)hwnd;
    (void)rc;
    (void)erase;
    return TRUE;
}

#else /* Real Win32 build */

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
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

#endif /* BURIN_TRAY_HEADLESS */

#include "../burin_desktop_image_atlas.h"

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


#if !defined(BURIN_TRAY_HEADLESS)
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

#endif

#ifndef BURIN_MAX_SURFACE_DIM
#define BURIN_MAX_SURFACE_DIM       8192U
#endif
#ifndef BURIN_DEFAULT_TRAY_INSET_PX
#define BURIN_DEFAULT_TRAY_INSET_PX 12U
#endif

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
    int                     layered_alpha;
    int                     demand_driven_timer;
    int                     topmost;
    int                     is_visible;
    int                     is_dirty;
    int                     is_animating;
    int                     timer_armed;
    uint32_t                timer_interval_ms;
    HBITMAP                 layered_dib;
    void                   *layered_dib_bits;
    uint32_t                layered_dib_w;
    uint32_t                layered_dib_h;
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
    uint32_t                     uia_focus_seq;
    uint32_t                     pending_uia_focus_seq;
    uint64_t                     pending_uia_focus_epoch;
    uint64_t                     pending_uia_focus_gen;
    uint32_t                     pending_uia_focus_action_id;
    uint64_t                     surface_epoch;
    BurinWin32ActionSurfaceState action_surface;
    BurinDesktopImageBinding     image_atlas;
    BurinDesktopScene         scene;
} BurinWin32SurfaceSlot;

typedef struct BurinWin32TrayMenuSlot {
    uint32_t id;
    WCHAR    label_w[64];
    uint8_t  checked;
    uint8_t  enabled;
    uint8_t  is_separator;
} BurinWin32TrayMenuSlot;


typedef LRESULT (WINAPI *PFN_UiaReturnRawElementProvider)(HWND, WPARAM, LPARAM, void *);
typedef HRESULT (WINAPI *PFN_UiaHostProviderFromHwnd)(HWND, void **);
typedef HRESULT (WINAPI *PFN_UiaRaiseAutomationEvent)(void *, int);
typedef HRESULT (WINAPI *PFN_UiaRaiseStructureChangedEvent)(void *, int, int *, int);
typedef BOOL    (WINAPI *PFN_UiaClientsAreListening)(void);
typedef HRESULT (WINAPI *PFN_UiaDisconnectAllProviders)(void);
typedef BSTR    (WINAPI *PFN_SysAllocString)(const OLECHAR *);
typedef SAFEARRAY *(WINAPI *PFN_SafeArrayCreateVector)(VARTYPE, LONG, ULONG);
typedef HRESULT (WINAPI *PFN_SafeArrayPutElement)(SAFEARRAY *, LONG *, void *);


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


/* Internal cross-unit linkage macros & declarations (unity TU by default; external linkage under BURIN_WIN32_SEPARATE_TUS). */
#ifdef BURIN_WIN32_SEPARATE_TUS
#define BURIN_WIN32_INTERNAL
#define BURIN_WIN32_INTERNAL_DECL extern
#else
#define BURIN_WIN32_INTERNAL static
#define BURIN_WIN32_INTERNAL_DECL static
#endif

#if !defined(BURIN_TRAY_HEADLESS)
#ifdef BURIN_WIN32_SEPARATE_TUS
extern BurinWin32SurfaceSlot               g_surfaces[BURIN_WIN32_MAX_SURFACES];
extern BurinWin32Callbacks                 g_callbacks;
extern void                               *g_user_data;
extern int                                 g_has_custom_callbacks;
extern BurinAtlasHandle                   *g_atlas;
extern int                                 g_tray_active;
extern NOTIFYICONDATAW                     g_tray_nid;
extern UINT                                g_msg_taskbar_created;
extern BurinWin32TrayMenuSlot              g_tray_menu[BURIN_WIN32_MAX_TRAY_ITEMS];
extern size_t                              g_tray_menu_count;
extern HMODULE                             g_shell32_mod;
extern BOOL                                g_shell32_probed;
extern PFN_Shell_NotifyIconW               g_pfn_Shell_NotifyIconW;
extern HMODULE                             g_shcore_mod;
extern BOOL                                g_shcore_probed;
extern PFN_GetDpiForMonitor                g_pfn_GetDpiForMonitor;
extern SRWLOCK                             g_uia_lock;
extern uint64_t                            g_next_surface_epoch;
extern volatile LONG                       g_uia_live_refs;
extern HMODULE                             g_uia_mod;
extern BOOL                                g_uia_probed;
extern PFN_UiaReturnRawElementProvider     g_pfn_UiaReturnRawElementProvider;
extern PFN_UiaHostProviderFromHwnd         g_pfn_UiaHostProviderFromHwnd;
extern PFN_UiaRaiseAutomationEvent         g_pfn_UiaRaiseAutomationEvent;
extern PFN_UiaRaiseStructureChangedEvent   g_pfn_UiaRaiseStructureChangedEvent;
extern PFN_UiaClientsAreListening          g_pfn_UiaClientsAreListening;
extern PFN_UiaDisconnectAllProviders       g_pfn_UiaDisconnectAllProviders;
extern HMODULE                             g_oleaut32_mod;
extern BOOL                                g_oleaut32_probed;
extern PFN_SysAllocString                  g_pfn_SysAllocString;
extern PFN_SafeArrayCreateVector           g_pfn_SafeArrayCreateVector;
extern PFN_SafeArrayPutElement             g_pfn_SafeArrayPutElement;
#endif

BURIN_WIN32_INTERNAL_DECL BurinWin32SurfaceSlot *burin_find_surface_by_id(uint32_t surface_id);
BURIN_WIN32_INTERNAL_DECL void burin_send_viewport(uint32_t phys_w, uint32_t phys_h, float scale);
BURIN_WIN32_INTERNAL_DECL void burin_send_etch_create_surface(uint32_t surface_id, uint32_t phys_w, uint32_t phys_h, float scale);
BURIN_WIN32_INTERNAL_DECL void burin_send_pointer(uint8_t kind, uint8_t button, float x, float y);
BURIN_WIN32_INTERNAL_DECL void burin_forward_etch_input(
    uint32_t       surface_id,
    uint8_t        input_kind,
    uint8_t        button_or_mods,
    float          x,
    float          y,
    float          dx,
    float          dy,
    uint32_t       key_code,
    const uint8_t *utf8,
    uint8_t        utf8_len
);

BURIN_WIN32_INTERNAL_DECL void burin_ensure_shcore(void);
BURIN_WIN32_INTERNAL_DECL void burin_ensure_shell32(void);
BURIN_WIN32_INTERNAL_DECL float burin_query_window_dpi_scale(HWND hwnd);
BURIN_WIN32_INTERNAL_DECL float burin_query_primary_monitor_dpi_scale(HMONITOR hmon, HWND fallback_hwnd);
BURIN_WIN32_INTERNAL_DECL void burin_query_primary_monitor_work_area_and_scale(
    BurinWin32Rect *out_work_area,
    float          *out_scale,
    HWND            fallback_hwnd
);
BURIN_WIN32_INTERNAL_DECL void burin_decode_surface_options(
    const BurinWin32Config         *cfg,
    const BurinWin32SurfaceOptions *opts,
    int                            *out_light_dismiss,
    int                            *out_borderless,
    BurinWin32SurfaceAnchor        *out_anchor,
    uint32_t                       *out_inset_px,
    int                            *out_layered_alpha,
    int                            *out_demand_driven_timer,
    int                            *out_topmost
);
BURIN_WIN32_INTERNAL_DECL void burin_win32_sync_hwnd_styles(BurinWin32SurfaceSlot *slot, UINT *inout_swp_flags);
BURIN_WIN32_INTERNAL_DECL void burin_win32_sync_surface_timer(BurinWin32SurfaceSlot *slot);
BURIN_WIN32_INTERNAL_DECL void burin_win32_release_layered_dib(BurinWin32SurfaceSlot *slot);
BURIN_WIN32_INTERNAL_DECL int  burin_win32_present_layered_surface(BurinWin32SurfaceSlot *slot);
BURIN_WIN32_INTERNAL_DECL void burin_show_tray_context_menu(HWND hwnd);
#endif

BURIN_WIN32_INTERNAL_DECL void burin_ensure_uia(void);
BURIN_WIN32_INTERNAL_DECL void burin_retire_slot_uia_providers_locked(size_t slot_index);
BURIN_WIN32_INTERNAL_DECL void burin_uia_retire_surface_providers(uint32_t surface_id, int lock_already_held);
BURIN_WIN32_INTERNAL_DECL void burin_raise_uia_focus_if_listening(uint32_t surface_id);
BURIN_WIN32_INTERNAL_DECL void burin_raise_uia_invoked_if_listening(uint32_t surface_id, uint32_t action_id);
BURIN_WIN32_INTERNAL_DECL int  burin_consume_uia_focus_message(
    BurinWin32SurfaceSlot *slot,
    WPARAM                 wp,
    LPARAM                 lp,
    int                    call_win32_set_focus
);


static inline size_t burin_utf16_unit_to_utf8(uint16_t unit, uint16_t *hi_state, uint8_t out[4]) {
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


/* Converts a UTF-16 slice (CF_UNICODETEXT or ImmGetCompositionStringW) into UTF-8 inside out_utf8.
 * Never emits truncated multi-byte UTF-8 sequences at the buffer boundary. */
static inline size_t burin_utf16_slice_to_utf8(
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
static inline size_t burin_utf8_to_utf16_slice(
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


#endif /* BURIN_WIN32_INTERNAL_H */
