#ifndef BURIN_WIN32_H
#define BURIN_WIN32_H

#include <stddef.h>
#include <stdint.h>
#include "burin.h"

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
typedef void *HWND;
typedef int32_t LONG;
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* Maximum concurrent top-level Win32 HWND surfaces managed by the host pool. */
#define BURIN_WIN32_MAX_SURFACES   8U
/* Maximum static context-menu items for the system tray icon. */
#define BURIN_WIN32_MAX_TRAY_ITEMS 16U

/* Keyboard modifier bitmask forwarded in BURIN_OP_FORWARD_INPUT button_or_mods */
#define BURIN_MOD_SHIFT (1U << 0)
#define BURIN_MOD_CTRL  (1U << 1)
#define BURIN_MOD_ALT   (1U << 2)
#define BURIN_MOD_SUPER (1U << 3)

typedef enum BurinWin32BackdropMode {
    BURIN_BACKDROP_NONE     = 0, /* Solid tint / opaque surface */
    BURIN_BACKDROP_MICA     = 1, /* Windows 11 DWMSBT_MAINWINDOW (2) */
    BURIN_BACKDROP_MICA_ALT = 2, /* Windows 11 DWMSBT_TABBEDWINDOW (4) */
    BURIN_BACKDROP_ACRYLIC  = 3  /* Windows 11 DWMSBT_TRANSIENTWINDOW (3) / Win10 WCA_ACCENT_POLICY */
} BurinWin32BackdropMode;

typedef enum BurinWin32SurfaceAnchor {
    BURIN_ANCHOR_DEFAULT              = 0, /* Standard CW_USEDEFAULT placement */
    BURIN_ANCHOR_PRIMARY_WORK_AREA_BR = 1  /* Borderless popup anchored to bottom-right of primary monitor's work area */
} BurinWin32SurfaceAnchor;

typedef struct BurinWin32Rect {
    int32_t left;
    int32_t top;
    int32_t right;
    int32_t bottom;
} BurinWin32Rect;

typedef struct BurinWin32MonitorDesc {
    BurinWin32Rect monitor_rect;
    BurinWin32Rect work_area;
    float          scale_factor;
    int            is_primary;
} BurinWin32MonitorDesc;

typedef struct BurinWin32TrayPlacement {
    int32_t  x;
    int32_t  y;
    uint32_t phys_width;
    uint32_t phys_height;
    uint32_t logical_width;
    uint32_t logical_height;
    int32_t  inset_phys_x;
    int32_t  inset_phys_y;
    float    scale_factor;
} BurinWin32TrayPlacement;

typedef struct BurinWin32TrayMenuItem {
    uint32_t    id;
    const char *label_utf8;
    uint8_t     checked;
    uint8_t     enabled;
    uint8_t     is_separator;
} BurinWin32TrayMenuItem;

typedef struct BurinWin32Config {
    const char             *title_utf8;
    uint32_t                width;
    uint32_t                height;
    BurinWin32BackdropMode  backdrop_mode;
    int                     dark_mode;
    int                     light_dismiss;     /* Hide window on WA_INACTIVE or Esc */
    uint32_t                solid_tint_abgr;   /* Fallback solid tint (AABBGGRR) on focus loss / Battery Saver */
    uint32_t                acrylic_tint_abgr; /* Active translucent tint (AABBGGRR) */
    uint32_t                timer_interval_ms; /* Frame tick timer in ms (0 defaults to 16ms / ~60Hz) */
    void                   *user_data;
    int                     borderless;        /* Force borderless WS_POPUP frame (automatic when light_dismiss or anchored) */
    BurinWin32SurfaceAnchor anchor;            /* Work-area placement policy on create/show/reopen/display-change */
    uint32_t                anchor_inset_px;   /* Logical (96-DPI) inset from work-area edges (0 defaults to 12px when anchored) */
} BurinWin32Config;

typedef void (*BurinWin32FrameFn)(
    void     *user_data,
    uint32_t  surface_id,
    uint8_t  *out_bgra,
    uint32_t  width,
    uint32_t  height,
    float     scale_factor,
    int       is_focused,
    int       is_battery_saver
);

typedef void (*BurinWin32InputFn)(
    void          *user_data,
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

typedef void (*BurinWin32TrayCommandFn)(
    void    *user_data,
    uint32_t command_id /* 0 = tray icon left-click / double-click activation */
);

typedef void (*BurinWin32HotkeyFn)(
    void   *user_data,
    int32_t hotkey_id
);

typedef void (*BurinWin32BackdropStateFn)(
    void    *user_data,
    uint32_t surface_id,
    int      is_focused,
    int      is_battery_saver,
    int      using_solid_fallback
);

typedef struct BurinWin32Callbacks {
    BurinWin32FrameFn         on_frame;
    BurinWin32InputFn         on_input;
    BurinWin32TrayCommandFn   on_tray_command;
    BurinWin32HotkeyFn        on_hotkey;
    BurinWin32BackdropStateFn on_backdrop_state;
} BurinWin32Callbacks;

/* Runs the embeddable Win32 desktop host message loop without defining WinMain.
 * If cb or cb->on_frame is NULL, falls back to the built-in Burin kernel + Etch compositor loop. */
int burin_win32_run(const BurinWin32Config *cfg, const BurinWin32Callbacks *cb);

/* Multi-window surface pool (up to BURIN_WIN32_MAX_SURFACES independent top-level HWNDs). */
int  burin_win32_create_surface_window(uint32_t surface_id, const BurinWin32Config *cfg);
int  burin_win32_show_surface_window(uint32_t surface_id, int show);
int  burin_win32_reposition_anchored_surface(uint32_t surface_id);
int  burin_win32_destroy_surface_window(uint32_t surface_id);
HWND burin_win32_get_surface_hwnd(uint32_t surface_id);

/* Deterministic primary-monitor work-area placement & multi-monitor selector helpers.
 * Always anchors to the primary monitor's work area with a DPI-scaled bottom-right inset,
 * clamping to the work area when shifted taskbars or smaller displays are active. */
int burin_win32_compute_primary_work_area_placement(
    const BurinWin32Rect   *primary_work_area,
    float                   primary_scale,
    uint32_t                logical_width,
    uint32_t                logical_height,
    uint32_t                logical_inset_px,
    BurinWin32TrayPlacement *out_placement
);

int burin_win32_resolve_multi_monitor_primary_placement(
    const BurinWin32MonitorDesc *monitors,
    size_t                       monitor_count,
    int32_t                      pointer_x,
    int32_t                      pointer_y,
    uint32_t                     logical_width,
    uint32_t                     logical_height,
    uint32_t                     logical_inset_px,
    BurinWin32TrayPlacement     *out_placement
);

/* Windows 11 DWM Mica / Acrylic / Dark Mode + Focus-Loss & Battery Saver solid-tint fallback. */
void burin_win32_set_dark_mode(HWND hwnd, int dark_mode);
void burin_win32_apply_backdrop(
    HWND                   hwnd,
    BurinWin32BackdropMode mode,
    int                    dark_mode,
    uint32_t               solid_tint_abgr,
    uint32_t               acrylic_tint_abgr,
    int                    force_solid_fallback
);
int  burin_win32_is_battery_saver_active(void);

/* System tray icon & native popup context menu (Shell_NotifyIconW / TrackPopupMenuEx). */
int  burin_win32_tray_init(HWND hwnd, uint32_t tray_id, const char *tooltip_utf8);
int  burin_win32_tray_set_tooltip_utf8(const char *tooltip_utf8);
int  burin_win32_tray_set_menu(const BurinWin32TrayMenuItem *items, size_t item_count);
void burin_win32_tray_destroy(void);

/* Global hotkey registration (RegisterHotKey / UnregisterHotKey -> WM_HOTKEY). */
int  burin_win32_register_hotkey(HWND hwnd, int32_t id, uint32_t modifiers, uint32_t vk);
int  burin_win32_unregister_hotkey(HWND hwnd, int32_t id);

/* UTF-8 <-> CF_UNICODETEXT clipboard, IMM32 IME caret/preedit, and Windows system TTF loader. */
int            burin_win32_set_clipboard_utf8(HWND hwnd, const uint8_t *utf8, size_t utf8_len);
size_t         burin_win32_get_clipboard_utf8(HWND hwnd, uint8_t *out_utf8, size_t out_cap);
void           burin_win32_set_ime_caret(HWND hwnd, LONG x, LONG y);
const uint8_t *burin_win32_get_ime_composition_utf8(size_t *out_len);
int            burin_win32_load_system_fonts(BurinAtlasHandle *atlas);


#define BURIN_WIN32_MAX_SURFACE_DIM       8192U
#define BURIN_WIN32_DEFAULT_TRAY_INSET_PX 12U

static inline void burin_win32_client_phys_to_logical(
    int32_t client_phys_x,
    int32_t client_phys_y,
    float   scale_factor,
    float  *out_logical_x,
    float  *out_logical_y
) {
    float sc = (scale_factor > 0.01f) ? scale_factor : 1.0f;
    if (out_logical_x) *out_logical_x = (float)client_phys_x / sc;
    if (out_logical_y) *out_logical_y = (float)client_phys_y / sc;
}

static inline int burin_win32_compute_primary_work_area_placement_inline(
    const BurinWin32Rect   *primary_work_area,
    float                   primary_scale,
    uint32_t                logical_width,
    uint32_t                logical_height,
    uint32_t                logical_inset_px,
    BurinWin32TrayPlacement *out_placement
) {
    if (!primary_work_area || !out_placement) return 0;
    int32_t wa_w = primary_work_area->right - primary_work_area->left;
    int32_t wa_h = primary_work_area->bottom - primary_work_area->top;
    if (wa_w <= 0 || wa_h <= 0) return 0;

    float sc = (primary_scale >= 0.5f && primary_scale <= 4.0f) ? primary_scale : 1.0f;
    uint32_t log_w = (logical_width > 0U && logical_width <= BURIN_WIN32_MAX_SURFACE_DIM) ? logical_width : 360U;
    uint32_t log_h = (logical_height > 0U && logical_height <= BURIN_WIN32_MAX_SURFACE_DIM) ? logical_height : 480U;
    uint32_t log_inset = (logical_inset_px > 0U) ? logical_inset_px : BURIN_WIN32_DEFAULT_TRAY_INSET_PX;

    uint32_t phys_w = (uint32_t)((float)log_w * sc + 0.5f);
    uint32_t phys_h = (uint32_t)((float)log_h * sc + 0.5f);
    if (phys_w == 0U) phys_w = 1U;
    if (phys_h == 0U) phys_h = 1U;
    if (phys_w > (uint32_t)wa_w) phys_w = (uint32_t)wa_w;
    if (phys_h > (uint32_t)wa_h) phys_h = (uint32_t)wa_h;

    int32_t inset_x = (int32_t)((float)log_inset * sc + 0.5f);
    int32_t inset_y = (int32_t)((float)log_inset * sc + 0.5f);
    int32_t max_inset_x = wa_w - (int32_t)phys_w;
    int32_t max_inset_y = wa_h - (int32_t)phys_h;
    if (inset_x > max_inset_x) inset_x = max_inset_x;
    if (inset_y > max_inset_y) inset_y = max_inset_y;
    if (inset_x < 0) inset_x = 0;
    if (inset_y < 0) inset_y = 0;

    int32_t x = primary_work_area->right - (int32_t)phys_w - inset_x;
    int32_t y = primary_work_area->bottom - (int32_t)phys_h - inset_y;
    if (x < primary_work_area->left) x = primary_work_area->left;
    if (y < primary_work_area->top) y = primary_work_area->top;
    if (x + (int32_t)phys_w > primary_work_area->right) {
        x = primary_work_area->right - (int32_t)phys_w;
    }
    if (y + (int32_t)phys_h > primary_work_area->bottom) {
        y = primary_work_area->bottom - (int32_t)phys_h;
    }

    out_placement->x              = x;
    out_placement->y              = y;
    out_placement->phys_width     = phys_w;
    out_placement->phys_height    = phys_h;
    out_placement->logical_width  = log_w;
    out_placement->logical_height = log_h;
    out_placement->inset_phys_x   = inset_x;
    out_placement->inset_phys_y   = inset_y;
    out_placement->scale_factor   = sc;
    return 1;
}

static inline int burin_win32_resolve_multi_monitor_primary_placement_inline(
    const BurinWin32MonitorDesc *monitors,
    size_t                       monitor_count,
    int32_t                      pointer_x,
    int32_t                      pointer_y,
    uint32_t                     logical_width,
    uint32_t                     logical_height,
    uint32_t                     logical_inset_px,
    BurinWin32TrayPlacement     *out_placement
) {
    (void)pointer_x;
    (void)pointer_y;
    if (!monitors || monitor_count == 0 || !out_placement) return 0;

    const BurinWin32MonitorDesc *primary = NULL;
    for (size_t i = 0; i < monitor_count; ++i) {
        if (monitors[i].is_primary) {
            primary = &monitors[i];
            break;
        }
    }
    if (!primary) {
        for (size_t i = 0; i < monitor_count; ++i) {
            if (0 >= monitors[i].monitor_rect.left && 0 < monitors[i].monitor_rect.right &&
                0 >= monitors[i].monitor_rect.top && 0 < monitors[i].monitor_rect.bottom)
            {
                primary = &monitors[i];
                break;
            }
        }
    }
    if (!primary) {
        primary = &monitors[0];
    }
    return burin_win32_compute_primary_work_area_placement_inline(
        &primary->work_area,
        primary->scale_factor,
        logical_width,
        logical_height,
        logical_inset_px,
        out_placement
    );
}

#ifdef __cplusplus
}
#endif

#endif /* BURIN_WIN32_H */
