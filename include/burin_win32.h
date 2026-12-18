#ifndef BURIN_WIN32_H
#define BURIN_WIN32_H

#include <stddef.h>
#include <stdint.h>
#include "burin.h"

#if defined(_WIN32) && !defined(BURIN_TRAY_HEADLESS)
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
#define BURIN_WIN32_MAX_SURFACES         8U
/* Maximum static context-menu items for the system tray icon. */
#define BURIN_WIN32_MAX_TRAY_ITEMS       16U
/* Maximum named canvas actions exposed per surface to keyboard navigation and Windows UI Automation. */
#define BURIN_WIN32_MAX_SURFACE_ACTIONS  128U
/* Bounded ring capacity for queued canvas action invocations per surface.
 * Note: Callers must externally synchronize concurrent access to BurinWin32ActionSurfaceState
 * and its inbox head/tail/slots (hosts/windows/burin_win32_host.c guards all access with g_uia_lock). */
#define BURIN_WIN32_ACTION_INBOX_CAP     64U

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
    BURIN_ANCHOR_DEFAULT              = 0, /* Standard CW_USEDEFAULT or centered placement */
    BURIN_ANCHOR_PRIMARY_WORK_AREA_BR = 1  /* Borderless popup anchored to bottom-right of primary monitor's work area */
} BurinWin32SurfaceAnchor;

/* Surface option bitflag constants retained for source compatibility; configure borderless,
 * anchor, and anchor_inset_px via BurinWin32SurfaceOptions (burin_win32_create_surface_window_ex
 * and burin_win32_configure_surface_anchor). BurinWin32Config.light_dismiss is treated as boolean. */
#define BURIN_SURFACE_FLAGS_MAGIC                (1 << 15)
#define BURIN_SURFACE_LIGHT_DISMISS              (1 << 0)
#define BURIN_SURFACE_BORDERLESS                 (1 << 1)
#define BURIN_SURFACE_ANCHOR_PRIMARY_WORK_AREA   (1 << 2)
#define BURIN_SURFACE_ENCODE_INSET_PX(px)        ((int)(((uint32_t)(px) & 0x3FFFU) << 16))
#define BURIN_SURFACE_DECODE_INSET_PX(flags)     ((uint32_t)(((uint32_t)(flags) >> 16) & 0x3FFFU))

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
    int64_t  inset_phys_x;
    int64_t  inset_phys_y;
    float    scale_factor;
} BurinWin32TrayPlacement;

/* Size-versioned extended surface placement options for burin_win32_create_surface_window_ex
 * and burin_win32_configure_surface_anchor. Set struct_size = sizeof(BurinWin32SurfaceOptions). */
typedef struct BurinWin32SurfaceOptions {
    size_t                  struct_size;
    int                     borderless;          /* 1 = borderless WS_POPUP frame */
    BurinWin32SurfaceAnchor anchor;              /* Work-area placement policy on create/show/reopen/display-change */
    uint32_t                anchor_inset_px;     /* Logical (96-DPI) inset from work-area edges (0 defaults to 12px when anchored) */
    uint32_t                reserved_v1_pad;     /* Explicit tail padding matching legacy 24-byte v1 struct on 64-bit ABI; must be 0 */
    int                     layered_alpha;       /* 1 = WS_EX_LAYERED + UpdateLayeredWindow premultiplied per-pixel alpha */
    int                     demand_driven_timer; /* 1 = arm SetTimer only when visible and dirty/animating; KillTimer when idle/hidden */
    int                     topmost;             /* 1 = explicit HWND_TOPMOST z-band; 0 = default (topmost only for tray/light-dismiss popups) */
} BurinWin32SurfaceOptions;

typedef enum BurinWin32PresentMode {
    BURIN_PRESENT_GDI_STRETCHDIB = 0,
    BURIN_PRESENT_LAYERED_ALPHA  = 1
} BurinWin32PresentMode;

typedef struct BurinWin32SurfacePolicyState {
    int layered_alpha;
    int demand_driven_timer;
    int topmost;
    int visible;
    int dirty;
    int animating;
    int timer_armed;
} BurinWin32SurfacePolicyState;

typedef struct BurinWin32TrayMenuItem {
    uint32_t    id;
    const char *label_utf8;
    uint8_t     checked;
    uint8_t     enabled;
    uint8_t     is_separator;
} BurinWin32TrayMenuItem;

typedef enum BurinWin32ActionSource {
    BURIN_ACTION_SOURCE_POINTER  = 0,
    BURIN_ACTION_SOURCE_KEYBOARD = 1,
    BURIN_ACTION_SOURCE_UIA      = 2
} BurinWin32ActionSource;

typedef struct BurinWin32ActionDesc {
    uint32_t    action_id;   /* Stable non-zero control ID (exposed as UIA AutomationId) */
    const char *label_utf8;  /* Accessible control name (UIA_NamePropertyId) */
    uint8_t     enabled;     /* 1 = enabled & keyboard-focusable, 0 = disabled */
    uint8_t     focused;     /* 1 = initial focus hint when prior focus is unset or invalid */
    uint8_t     checked;     /* 1 = checked/toggled state */
    uint8_t     reserved;
    float       x;           /* Logical 96-DPI client X */
    float       y;           /* Logical 96-DPI client Y */
    float       width;       /* Logical 96-DPI width */
    float       height;      /* Logical 96-DPI height */
} BurinWin32ActionDesc;

typedef struct BurinWin32ActionEvent {
    uint32_t surface_id;
    uint32_t action_id;
    uint64_t generation;
    float    logical_x;
    float    logical_y;
    uint8_t  source; /* BurinWin32ActionSource */
    uint8_t  reserved[3];
} BurinWin32ActionEvent;

/* Preserves the exact 48-byte binary layout on 64-bit Windows for ABI compatibility. */
typedef struct BurinWin32Config {
    const char            *title_utf8;
    uint32_t               width;
    uint32_t               height;
    BurinWin32BackdropMode backdrop_mode;
    int                    dark_mode;
    int                    light_dismiss;     /* Nonzero = hide window on WA_INACTIVE/Esc (borderless popup) */
    uint32_t               solid_tint_abgr;   /* Fallback solid tint (AABBGGRR) on focus loss / Battery Saver */
    uint32_t               acrylic_tint_abgr; /* Active translucent tint (AABBGGRR) */
    uint32_t               timer_interval_ms; /* Frame tick timer in ms (0 defaults to 16ms / ~60Hz) */
    void                  *user_data;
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
int  burin_win32_create_surface_window_ex(
    uint32_t                        surface_id,
    const BurinWin32Config         *cfg,
    const BurinWin32SurfaceOptions *opts
);
int  burin_win32_configure_surface_anchor(
    uint32_t                        surface_id,
    const BurinWin32SurfaceOptions *opts
);
int  burin_win32_show_surface_window(uint32_t surface_id, int show);
int  burin_win32_invalidate_surface(uint32_t surface_id);
/* Binds a caller-owned image atlas sampled by BURIN_INSTANCE_KIND_IMAGE instances in the built-in
 * kernel raster path (on_frame surfaces are left untouched). NULL unbinds. One atlas may be bound to
 * several surfaces. The host only reads the atlas and never frees it: keep it alive until it is
 * unbound or the surface is destroyed, and call this and mutate the atlas on the surface's UI thread.
 * Binding marks the surface dirty and repaints it. The host does not poll the atlas: a later upload
 * or reset is drawn by the next paint, so after mutating outside a host-invalidated input path call
 * burin_win32_invalidate_surface for each surface showing the atlas, or an idle demand-driven surface
 * keeps its previous frame. Returns 1, or 0 for an unknown surface or a rejected atlas, leaving the
 * previous binding in place. */
int  burin_win32_set_surface_image_atlas(uint32_t surface_id, const BurinImageAtlasHandle *atlas);

/* On the surface UI thread, copy 1..4096 logical-space instances for subsequent frames.
 * NULL, 0 restores kernel drawing. Same success convention as the atlas setter.
 * Invalid input and raw on_frame surfaces leave the previous scene unchanged. */
int burin_win32_set_surface_instances(uint32_t surface_id, const BurinInstance *instances, uint32_t count);
int  burin_win32_set_surface_animating(uint32_t surface_id, int animating);
int  burin_win32_reposition_anchored_surface(uint32_t surface_id);
int  burin_win32_destroy_surface_window(uint32_t surface_id);
HWND burin_win32_get_surface_hwnd(uint32_t surface_id);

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

/* Per-surface canvas action publication for Windows UI Automation (WM_GETOBJECT) & keyboard navigation. */
int      burin_win32_publish_surface_actions(
    uint32_t                    surface_id,
    const BurinWin32ActionDesc *actions,
    size_t                      action_count
);
uint32_t burin_win32_get_focused_surface_action(uint32_t surface_id);
uint64_t burin_win32_get_surface_action_generation(uint32_t surface_id);
uint32_t burin_win32_navigate_surface_action(uint32_t surface_id, int delta);
int      burin_win32_focus_surface_action(uint32_t surface_id, uint32_t action_id);
int      burin_win32_invoke_surface_action(uint32_t surface_id, uint32_t action_id, uint8_t source);
int      burin_win32_invoke_focused_surface_action(uint32_t surface_id, uint8_t source);
int      burin_win32_invoke_surface_action_at_point(uint32_t surface_id, float logical_x, float logical_y);
void     burin_win32_set_surface_keyboard_actions_enabled(uint32_t surface_id, int enabled);
int      burin_win32_poll_surface_action(uint32_t surface_id, BurinWin32ActionEvent *out_event);
int      burin_win32_forward_action_to_input(const BurinWin32ActionEvent *ev);
void    *burin_win32_get_surface_uia_root_provider(uint32_t surface_id);
void    *burin_win32_get_surface_uia_action_provider(uint32_t surface_id, uint32_t action_id);
int      burin_win32_uia_provider_run_self_test(void);
int      burin_win32_uia_run_self_test(void);


#define BURIN_WIN32_MAX_SURFACE_DIM       8192U
#define BURIN_WIN32_DEFAULT_TRAY_INSET_PX 12U

static inline int burin_win32_is_finite_f32(float v) {
    return (v == v) && ((v - v) == 0.0f);
}

static inline float burin_win32_sanitize_scale(float raw_scale) {
    if (!burin_win32_is_finite_f32(raw_scale) || raw_scale <= 0.0f) {
        return 1.0f;
    }
    if (raw_scale < 0.5f) return 0.5f;
    if (raw_scale > 5.0f) return 5.0f;
    return raw_scale;
}

static inline void burin_win32_client_phys_to_logical(
    int32_t client_phys_x,
    int32_t client_phys_y,
    float   scale_factor,
    float  *out_logical_x,
    float  *out_logical_y
) {
    float sc = (burin_win32_is_finite_f32(scale_factor) && scale_factor > 0.01f) ? scale_factor : 1.0f;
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
#ifdef BURIN_WIN32_USE_ZIG_C_API
    if (!primary_work_area || !out_placement) return 0;
    BurinRect wa;
    wa.left   = primary_work_area->left;
    wa.top    = primary_work_area->top;
    wa.right  = primary_work_area->right;
    wa.bottom = primary_work_area->bottom;
    BurinTrayPlacement tp;
    if (!burin_win32_compute_tray_placement(&wa, primary_scale, logical_width, logical_height, logical_inset_px, &tp)) {
        return 0;
    }
    out_placement->x              = tp.x;
    out_placement->y              = tp.y;
    out_placement->phys_width     = tp.phys_width;
    out_placement->phys_height    = tp.phys_height;
    out_placement->logical_width  = tp.logical_width;
    out_placement->logical_height = tp.logical_height;
    out_placement->inset_phys_x   = tp.inset_phys_x;
    out_placement->inset_phys_y   = tp.inset_phys_y;
    out_placement->scale_factor   = tp.scale_factor;
    return 1;
#else
    if (!primary_work_area || !out_placement) return 0;
    int64_t wa_w64 = (int64_t)primary_work_area->right - (int64_t)primary_work_area->left;
    int64_t wa_h64 = (int64_t)primary_work_area->bottom - (int64_t)primary_work_area->top;
    if (wa_w64 <= 0 || wa_h64 <= 0) return 0;

    float sc = burin_win32_sanitize_scale(primary_scale);
    uint32_t log_w = (logical_width > 0U && logical_width <= BURIN_WIN32_MAX_SURFACE_DIM) ? logical_width : 360U;
    uint32_t log_h = (logical_height > 0U && logical_height <= BURIN_WIN32_MAX_SURFACE_DIM) ? logical_height : 480U;
    uint32_t log_inset = (logical_inset_px > 0U) ? logical_inset_px : BURIN_WIN32_DEFAULT_TRAY_INSET_PX;

    uint64_t raw_phys_w = (uint64_t)((double)log_w * (double)sc + 0.5);
    uint64_t raw_phys_h = (uint64_t)((double)log_h * (double)sc + 0.5);
    if (raw_phys_w == 0ULL) raw_phys_w = 1ULL;
    if (raw_phys_h == 0ULL) raw_phys_h = 1ULL;
    if (raw_phys_w > (uint64_t)BURIN_WIN32_MAX_SURFACE_DIM) raw_phys_w = (uint64_t)BURIN_WIN32_MAX_SURFACE_DIM;
    if (raw_phys_h > (uint64_t)BURIN_WIN32_MAX_SURFACE_DIM) raw_phys_h = (uint64_t)BURIN_WIN32_MAX_SURFACE_DIM;
    if (raw_phys_w > (uint64_t)wa_w64) raw_phys_w = (uint64_t)wa_w64;
    if (raw_phys_h > (uint64_t)wa_h64) raw_phys_h = (uint64_t)wa_h64;
    uint32_t phys_w = (uint32_t)raw_phys_w;
    uint32_t phys_h = (uint32_t)raw_phys_h;

    int64_t max_inset_x64 = wa_w64 - (int64_t)phys_w;
    int64_t max_inset_y64 = wa_h64 - (int64_t)phys_h;
    if (max_inset_x64 < 0) max_inset_x64 = 0;
    if (max_inset_y64 < 0) max_inset_y64 = 0;

    double scaled_inset_f = (double)log_inset * (double)sc + 0.5;
    int64_t inset_x64 = 0;
    int64_t inset_y64 = 0;
    if (scaled_inset_f >= (double)max_inset_x64) {
        inset_x64 = max_inset_x64;
    } else if (scaled_inset_f > 0.0) {
        inset_x64 = (int64_t)scaled_inset_f;
    }
    if (scaled_inset_f >= (double)max_inset_y64) {
        inset_y64 = max_inset_y64;
    } else if (scaled_inset_f > 0.0) {
        inset_y64 = (int64_t)scaled_inset_f;
    }

    int64_t min_x64 = (int64_t)primary_work_area->left;
    int64_t max_x64 = (int64_t)primary_work_area->right - (int64_t)phys_w;
    int64_t min_y64 = (int64_t)primary_work_area->top;
    int64_t max_y64 = (int64_t)primary_work_area->bottom - (int64_t)phys_h;

    int64_t x64 = max_x64 - inset_x64;
    int64_t y64 = max_y64 - inset_y64;
    if (x64 < min_x64) x64 = min_x64;
    if (x64 > max_x64) x64 = max_x64;
    if (y64 < min_y64) y64 = min_y64;
    if (y64 > max_y64) y64 = max_y64;

    out_placement->x              = (int32_t)x64;
    out_placement->y              = (int32_t)y64;
    out_placement->phys_width     = phys_w;
    out_placement->phys_height    = phys_h;
    out_placement->logical_width  = log_w;
    out_placement->logical_height = log_h;
    out_placement->inset_phys_x   = max_x64 - x64;
    out_placement->inset_phys_y   = max_y64 - y64;
    out_placement->scale_factor   = sc;
    return 1;
#endif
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
    if (!monitors || monitor_count == 0U || !out_placement) return 0;

    const BurinWin32MonitorDesc *primary = NULL;
    for (size_t i = 0U; i < monitor_count; ++i) {
        if (monitors[i].is_primary) {
            primary = &monitors[i];
            break;
        }
    }
    if (!primary) {
        for (size_t i = 0U; i < monitor_count; ++i) {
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


typedef struct BurinWin32ActionItemSlot {
    uint32_t action_id;
    uint8_t  enabled;
    uint8_t  focused;
    uint8_t  checked;
    uint8_t  label_len;
    char     label_utf8[64];
    float    x;
    float    y;
    float    width;
    float    height;
} BurinWin32ActionItemSlot;

typedef struct BurinWin32ActionSurfaceState {
    uint32_t                  surface_id;
    uint64_t                  generation;
    uint32_t                  focused_action_id;
    int                       structure_changed;
    size_t                    count;
    BurinWin32ActionItemSlot  items[BURIN_WIN32_MAX_SURFACE_ACTIONS];
    BurinWin32ActionEvent     inbox[BURIN_WIN32_ACTION_INBOX_CAP];
    size_t                    inbox_head;
    size_t                    inbox_tail;
    uint64_t                  inbox_dropped;
    uint64_t                  inbox_stale_rejected;
    BurinActionSurfaceHandle *zig_handle;
} BurinWin32ActionSurfaceState;

#ifdef BURIN_WIN32_USE_ZIG_C_API
static inline void burin_win32_action_surface_sync_from_zig(BurinWin32ActionSurfaceState *st) {
    if (!st || !st->zig_handle) return;
    st->generation           = burin_action_surface_generation(st->zig_handle);
    st->structure_changed    = (int)burin_action_surface_structure_changed(st->zig_handle);
    st->focused_action_id    = burin_action_surface_focused_id(st->zig_handle);
    st->inbox_dropped        = burin_action_surface_dropped(st->zig_handle);
    st->inbox_stale_rejected = burin_action_surface_stale_rejected(st->zig_handle);
    size_t n = burin_action_surface_count(st->zig_handle);
    if (n > BURIN_WIN32_MAX_SURFACE_ACTIONS) n = BURIN_WIN32_MAX_SURFACE_ACTIONS;
    st->count = n;
    for (size_t i = 0U; i < n; ++i) {
        BurinActionItem zit;
        for (size_t b = 0U; b < sizeof(zit); ++b) ((uint8_t *)&zit)[b] = 0U;
        if (burin_action_surface_get_item(st->zig_handle, i, &zit)) {
            st->items[i].action_id = zit.action_id;
            st->items[i].enabled   = zit.enabled;
            st->items[i].focused   = zit.focused;
            st->items[i].checked   = zit.checked;
            st->items[i].label_len = zit.label_len;
            for (size_t c = 0U; c < sizeof(st->items[i].label_utf8); ++c) {
                st->items[i].label_utf8[c] = zit.label_utf8[c];
            }
            st->items[i].x      = zit.x;
            st->items[i].y      = zit.y;
            st->items[i].width  = zit.width;
            st->items[i].height = zit.height;
        }
    }
}

static inline BurinActionSurfaceHandle *burin_win32_action_surface_ensure_zig(BurinWin32ActionSurfaceState *st) {
    if (!st) return NULL;
    if (!st->zig_handle) {
        st->zig_handle = burin_action_surface_create(st->surface_id != 0U ? st->surface_id : 1U);
    }
    return st->zig_handle;
}
#endif

static inline void burin_win32_action_surface_deinit(BurinWin32ActionSurfaceState *st) {
    if (!st) return;
#ifdef BURIN_WIN32_USE_ZIG_C_API
    if (st->zig_handle) {
        burin_action_surface_destroy(st->zig_handle);
        st->zig_handle = NULL;
    }
#endif
}

static inline void burin_win32_action_surface_init(BurinWin32ActionSurfaceState *st, uint32_t surface_id) {
    if (!st) return;
    for (size_t i = 0; i < sizeof(*st); ++i) {
        ((uint8_t *)st)[i] = 0;
    }
    st->surface_id = (surface_id != 0U) ? surface_id : 1U;
#ifdef BURIN_WIN32_USE_ZIG_C_API
    st->zig_handle = burin_action_surface_create(st->surface_id);
#endif
}

static inline const BurinWin32ActionItemSlot *burin_win32_action_surface_find(
    const BurinWin32ActionSurfaceState *st,
    uint32_t                            action_id
) {
    if (!st || action_id == 0U) return NULL;
    for (size_t i = 0; i < st->count; ++i) {
        if (st->items[i].action_id == action_id) {
            return &st->items[i];
        }
    }
    return NULL;
}

static inline void burin_win32_action_surface_sync_focus_flags(BurinWin32ActionSurfaceState *st) {
    if (!st) return;
#ifdef BURIN_WIN32_USE_ZIG_C_API
    if (st->zig_handle) {
        (void)burin_action_surface_focus_by_id(st->zig_handle, st->focused_action_id);
        burin_win32_action_surface_sync_from_zig(st);
        return;
    }
#endif
    for (size_t i = 0; i < st->count; ++i) {
        st->items[i].focused = (st->items[i].action_id == st->focused_action_id && st->items[i].enabled) ? 1U : 0U;
    }
}

static inline size_t burin_win32_utf8_safe_prefix(const char *s, size_t max_bytes) {
    if (!s || max_bytes == 0U) return 0U;
    size_t len = 0U;
    while (s[len] != '\0' && len < max_bytes) {
        ++len;
    }
    if (s[len] == '\0') return len;
    while (len > 0U && (((uint8_t)s[len] & 0xC0U) == 0x80U)) {
        --len;
    }
    return len;
}

static inline int burin_win32_action_surface_publish(
    BurinWin32ActionSurfaceState *st,
    const BurinWin32ActionDesc   *actions,
    size_t                        action_count
) {
    if (!st) return 0;
    if (action_count > 0U && !actions) return 0;

#ifdef BURIN_WIN32_USE_ZIG_C_API
    BurinActionSurfaceHandle *zh = burin_win32_action_surface_ensure_zig(st);
    if (!zh) return 0;
    if (!burin_action_surface_publish(zh, (const BurinActionDesc *)(const void *)actions, action_count)) {
        return 0;
    }
    burin_win32_action_surface_sync_from_zig(st);
    return 1;
#else
    BurinWin32ActionItemSlot deduped[BURIN_WIN32_MAX_SURFACE_ACTIONS];
    size_t new_count = 0U;
    uint32_t explicit_focus_id = 0U;

    for (size_t i = 0; i < action_count; ++i) {
        uint32_t aid = actions[i].action_id;
        if (aid == 0U) continue;
        int dup = 0;
        for (size_t j = 0; j < new_count; ++j) {
            if (deduped[j].action_id == aid) {
                dup = 1;
                break;
            }
        }
        if (dup) continue;
        if (new_count >= BURIN_WIN32_MAX_SURFACE_ACTIONS) break;

        BurinWin32ActionItemSlot *dst = &deduped[new_count];
        for (size_t b = 0; b < sizeof(*dst); ++b) ((uint8_t *)dst)[b] = 0;
        dst->action_id = aid;
        dst->enabled   = actions[i].enabled ? 1U : 0U;
        dst->focused   = actions[i].focused ? 1U : 0U;
        dst->checked   = actions[i].checked ? 1U : 0U;
        dst->x         = burin_win32_is_finite_f32(actions[i].x) ? actions[i].x : 0.0f;
        dst->y         = burin_win32_is_finite_f32(actions[i].y) ? actions[i].y : 0.0f;
        dst->width     = (burin_win32_is_finite_f32(actions[i].width) && actions[i].width > 0.0f) ? actions[i].width : 0.0f;
        dst->height    = (burin_win32_is_finite_f32(actions[i].height) && actions[i].height > 0.0f) ? actions[i].height : 0.0f;
        size_t lbl_len = burin_win32_utf8_safe_prefix(actions[i].label_utf8, sizeof(dst->label_utf8) - 1U);
        for (size_t c = 0; c < lbl_len; ++c) {
            dst->label_utf8[c] = actions[i].label_utf8[c];
        }
        dst->label_utf8[lbl_len] = '\0';
        dst->label_len = (uint8_t)lbl_len;

        if (dst->focused && dst->enabled && explicit_focus_id == 0U) {
            explicit_focus_id = aid;
        }
        ++new_count;
    }

    int sig_changed = (st->generation == 0ULL) || (new_count != st->count);
    if (!sig_changed) {
        for (size_t i = 0; i < new_count; ++i) {
            if (st->items[i].action_id != deduped[i].action_id ||
                st->items[i].enabled != deduped[i].enabled)
            {
                sig_changed = 1;
                break;
            }
        }
    }

    st->count = new_count;
    for (size_t i = 0; i < new_count; ++i) {
        st->items[i] = deduped[i];
    }

    if (sig_changed) {
        st->generation += 1ULL;
        if (st->generation == 0ULL) st->generation = 1ULL;
        st->structure_changed = 1;
    } else {
        st->structure_changed = 0;
    }

    int keep_focus = 0;
    if (st->focused_action_id != 0U) {
        const BurinWin32ActionItemSlot *existing = burin_win32_action_surface_find(st, st->focused_action_id);
        if (existing && existing->enabled) {
            keep_focus = 1;
        }
    }
    if (!keep_focus) {
        if (explicit_focus_id != 0U) {
            st->focused_action_id = explicit_focus_id;
        } else {
            st->focused_action_id = 0U;
            for (size_t i = 0; i < st->count; ++i) {
                if (st->items[i].enabled) {
                    st->focused_action_id = st->items[i].action_id;
                    break;
                }
            }
        }
    }
    burin_win32_action_surface_sync_focus_flags(st);
    return 1;
#endif
}

static inline int burin_win32_action_surface_focus_by_id(
    BurinWin32ActionSurfaceState *st,
    uint32_t                      action_id
) {
    if (!st || action_id == 0U) return 0;
#ifdef BURIN_WIN32_USE_ZIG_C_API
    BurinActionSurfaceHandle *zh = burin_win32_action_surface_ensure_zig(st);
    if (!zh) return 0;
    if (!burin_action_surface_focus_by_id(zh, action_id)) return 0;
    burin_win32_action_surface_sync_from_zig(st);
    return 1;
#else
    const BurinWin32ActionItemSlot *item = burin_win32_action_surface_find(st, action_id);
    if (!item || !item->enabled) return 0;
    st->focused_action_id = action_id;
    burin_win32_action_surface_sync_focus_flags(st);
    return 1;
#endif
}

static inline uint32_t burin_win32_action_surface_navigate(
    BurinWin32ActionSurfaceState *st,
    int                           delta
) {
    if (!st || st->count == 0U) {
        if (st) st->focused_action_id = 0U;
        return 0U;
    }
#ifdef BURIN_WIN32_USE_ZIG_C_API
    BurinActionSurfaceHandle *zh = burin_win32_action_surface_ensure_zig(st);
    if (!zh) return 0U;
    uint32_t next_id = burin_action_surface_navigate(zh, (int32_t)delta);
    burin_win32_action_surface_sync_from_zig(st);
    return next_id;
#else
    size_t enabled_indices[BURIN_WIN32_MAX_SURFACE_ACTIONS];
    size_t enabled_count = 0U;
    size_t current_pos = 0U;
    int has_current = 0;

    for (size_t i = 0; i < st->count; ++i) {
        if (st->items[i].enabled) {
            if (st->items[i].action_id == st->focused_action_id) {
                current_pos = enabled_count;
                has_current = 1;
            }
            enabled_indices[enabled_count++] = i;
        }
    }
    if (enabled_count == 0U) {
        st->focused_action_id = 0U;
        burin_win32_action_surface_sync_focus_flags(st);
        return 0U;
    }

    size_t target_pos = 0U;
    if (!has_current) {
        target_pos = (delta < 0) ? (enabled_count - 1U) : 0U;
    } else if (delta > 0) {
        target_pos = (current_pos + 1U) % enabled_count;
    } else if (delta < 0) {
        target_pos = (current_pos + enabled_count - 1U) % enabled_count;
    } else {
        target_pos = current_pos;
    }

    st->focused_action_id = st->items[enabled_indices[target_pos]].action_id;
    burin_win32_action_surface_sync_focus_flags(st);
    return st->focused_action_id;
#endif
}

static inline int burin_win32_action_surface_enqueue_event(
    BurinWin32ActionSurfaceState *st,
    uint32_t                      action_id,
    float                         logical_x,
    float                         logical_y,
    uint8_t                       source
) {
    if (!st) return 0;
    size_t used = st->inbox_head - st->inbox_tail;
    if (used >= BURIN_WIN32_ACTION_INBOX_CAP) {
        st->inbox_dropped += 1ULL;
        return 0;
    }
    BurinWin32ActionEvent *ev = &st->inbox[st->inbox_head % BURIN_WIN32_ACTION_INBOX_CAP];
    ev->surface_id  = st->surface_id;
    ev->action_id   = action_id;
    ev->generation  = st->generation;
    ev->logical_x   = logical_x;
    ev->logical_y   = logical_y;
    ev->source      = source;
    ev->reserved[0] = 0U;
    ev->reserved[1] = 0U;
    ev->reserved[2] = 0U;
    st->inbox_head += 1U;
    return 1;
}

static inline int burin_win32_action_item_contains_point(
    const BurinWin32ActionItemSlot *item,
    float                           logical_x,
    float                           logical_y
) {
    if (!item || item->width <= 0.0f || item->height <= 0.0f) return 0;
    return (logical_x >= item->x && logical_x <= (item->x + item->width) &&
            logical_y >= item->y && logical_y <= (item->y + item->height)) ? 1 : 0;
}

static inline int burin_win32_action_surface_is_topmost_at_point(
    const BurinWin32ActionSurfaceState *st,
    size_t                              target_index,
    float                               logical_x,
    float                               logical_y
) {
    if (!st || target_index >= st->count) return 0;
    if (!burin_win32_action_item_contains_point(&st->items[target_index], logical_x, logical_y)) {
        return 0;
    }
    for (size_t j = target_index + 1U; j < st->count; ++j) {
        if (burin_win32_action_item_contains_point(&st->items[j], logical_x, logical_y)) {
            return 0;
        }
    }
    return 1;
}

static inline int burin_win32_action_surface_resolve_unhidden_point(
    const BurinWin32ActionSurfaceState *st,
    uint32_t                            action_id,
    float                               pref_x,
    float                               pref_y,
    int                                 use_pref,
    float                              *out_x,
    float                              *out_y
) {
    if (!st || action_id == 0U || !out_x || !out_y) return 0;
    size_t target_idx = st->count;
    for (size_t i = 0U; i < st->count; ++i) {
        if (st->items[i].action_id == action_id) {
            target_idx = i;
            break;
        }
    }
    if (target_idx >= st->count) return 0;
    const BurinWin32ActionItemSlot *item = &st->items[target_idx];
    if (!item->enabled || item->width <= 0.0f || item->height <= 0.0f) return 0;

    if (use_pref && burin_win32_action_surface_is_topmost_at_point(st, target_idx, pref_x, pref_y)) {
        *out_x = pref_x;
        *out_y = pref_y;
        return 1;
    }
    float cx = item->x + item->width * 0.5f;
    float cy = item->y + item->height * 0.5f;
    if (burin_win32_action_surface_is_topmost_at_point(st, target_idx, cx, cy)) {
        *out_x = cx;
        *out_y = cy;
        return 1;
    }
    static const float ratios[5] = { 0.5f, 0.2f, 0.8f, 0.1f, 0.9f };
    for (size_t ry = 0U; ry < 5U; ++ry) {
        for (size_t rx = 0U; rx < 5U; ++rx) {
            float sx = item->x + item->width * ratios[rx];
            float sy = item->y + item->height * ratios[ry];
            if (burin_win32_action_surface_is_topmost_at_point(st, target_idx, sx, sy)) {
                *out_x = sx;
                *out_y = sy;
                return 1;
            }
        }
    }
    return 0;
}

static inline int burin_win32_action_surface_invoke_by_id(
    BurinWin32ActionSurfaceState *st,
    uint32_t                      action_id,
    uint8_t                       source
) {
    if (!st) return 0;
#ifdef BURIN_WIN32_USE_ZIG_C_API
    BurinActionSurfaceHandle *zh = burin_win32_action_surface_ensure_zig(st);
    if (!zh) return 0;
    int ok = (int)burin_action_surface_invoke_by_id(zh, action_id, source);
    burin_win32_action_surface_sync_from_zig(st);
    if (ok) st->inbox_head += 1U;
    return ok;
#else
    const BurinWin32ActionItemSlot *item = burin_win32_action_surface_find(st, action_id);
    if (!item || !item->enabled) return 0;
    float cx = item->x + item->width * 0.5f;
    float cy = item->y + item->height * 0.5f;
    if (!burin_win32_action_surface_enqueue_event(st, action_id, cx, cy, source)) {
        return 0;
    }
    st->focused_action_id = action_id;
    burin_win32_action_surface_sync_focus_flags(st);
    return 1;
#endif
}

static inline int burin_win32_action_surface_invoke_focused(
    BurinWin32ActionSurfaceState *st,
    uint8_t                       source
) {
    if (!st || st->focused_action_id == 0U) return 0;
#ifdef BURIN_WIN32_USE_ZIG_C_API
    BurinActionSurfaceHandle *zh = burin_win32_action_surface_ensure_zig(st);
    if (!zh) return 0;
    int ok = (int)burin_action_surface_invoke_focused(zh, source);
    burin_win32_action_surface_sync_from_zig(st);
    if (ok) st->inbox_head += 1U;
    return ok;
#else
    return burin_win32_action_surface_invoke_by_id(st, st->focused_action_id, source);
#endif
}

static inline int burin_win32_action_surface_invoke_at_point(
    BurinWin32ActionSurfaceState *st,
    float                         logical_x,
    float                         logical_y
) {
    if (!st) return 0;
#ifdef BURIN_WIN32_USE_ZIG_C_API
    BurinActionSurfaceHandle *zh = burin_win32_action_surface_ensure_zig(st);
    if (!zh) return 0;
    int ok = (int)burin_action_surface_invoke_at_point(zh, logical_x, logical_y);
    burin_win32_action_surface_sync_from_zig(st);
    if (ok) st->inbox_head += 1U;
    return ok;
#else
    size_t i = st->count;
    while (i > 0U) {
        --i;
        const BurinWin32ActionItemSlot *item = &st->items[i];
        if (burin_win32_action_item_contains_point(item, logical_x, logical_y)) {
            if (!item->enabled) return 0;
            if (!burin_win32_action_surface_enqueue_event(
                    st,
                    item->action_id,
                    logical_x,
                    logical_y,
                    (uint8_t)BURIN_ACTION_SOURCE_POINTER))
            {
                return 0;
            }
            st->focused_action_id = item->action_id;
            burin_win32_action_surface_sync_focus_flags(st);
            return 1;
        }
    }
    return 0;
#endif
}

static inline int burin_win32_action_surface_poll_validated(
    BurinWin32ActionSurfaceState *st,
    BurinWin32ActionEvent        *out_event
) {
    if (!st || !out_event) return 0;
#ifdef BURIN_WIN32_USE_ZIG_C_API
    BurinActionSurfaceHandle *zh = burin_win32_action_surface_ensure_zig(st);
    if (!zh) return 0;
    uint64_t prev_stale = st->inbox_stale_rejected;
    BurinActionEvent zev;
    int got = (int)burin_action_surface_poll_validated(zh, &zev);
    burin_win32_action_surface_sync_from_zig(st);
    if (!got) {
        st->inbox_tail = st->inbox_head;
        return 0;
    }
    uint64_t skipped_stale = (st->inbox_stale_rejected >= prev_stale)
        ? (st->inbox_stale_rejected - prev_stale)
        : 0ULL;
    size_t consumed = (size_t)skipped_stale + 1U;
    size_t avail = st->inbox_head - st->inbox_tail;
    st->inbox_tail += (consumed <= avail) ? consumed : avail;
    out_event->surface_id  = zev.surface_id;
    out_event->action_id   = zev.action_id;
    out_event->generation  = zev.generation;
    out_event->logical_x   = zev.logical_x;
    out_event->logical_y   = zev.logical_y;
    out_event->source      = zev.source;
    out_event->reserved[0] = 0U;
    out_event->reserved[1] = 0U;
    out_event->reserved[2] = 0U;
    return 1;
#else
    size_t scanned = 0U;
    while (st->inbox_tail != st->inbox_head && scanned < BURIN_WIN32_ACTION_INBOX_CAP) {
        BurinWin32ActionEvent ev = st->inbox[st->inbox_tail % BURIN_WIN32_ACTION_INBOX_CAP];
        st->inbox_tail += 1U;
        scanned += 1U;
        if (ev.surface_id != st->surface_id || ev.generation != st->generation) {
            st->inbox_stale_rejected += 1ULL;
            continue;
        }
        float rx = 0.0f;
        float ry = 0.0f;
        if (!burin_win32_action_surface_resolve_unhidden_point(
                st,
                ev.action_id,
                ev.logical_x,
                ev.logical_y,
                ev.source == (uint8_t)BURIN_ACTION_SOURCE_POINTER ? 1 : 0,
                &rx,
                &ry))
        {
            st->inbox_stale_rejected += 1ULL;
            continue;
        }
        ev.logical_x = rx;
        ev.logical_y = ry;
        *out_event = ev;
        return 1;
    }
    return 0;
#endif
}

/* Self-contained C11 unit test verifying BurinWin32ActionSurfaceState publish, focus preservation,
 * reflow geometry recomputation, overlapping higher-z occlusion, shared-edge hit-testing,
 * SIZE_MAX wrap-around, and focus preservation on full inbox. Returns 1 on pass, 0 on failure. */
static inline int burin_win32_action_surface_run_self_test(void) {
    BurinWin32ActionSurfaceState st;
    burin_win32_action_surface_init(&st, 7U);

    BurinWin32ActionDesc s1[2] = {
        { .action_id = 10U, .label_utf8 = "First", .enabled = 1U, .x = 10.0f, .y = 20.0f, .width = 100.0f, .height = 30.0f },
        { .action_id = 20U, .label_utf8 = "Second", .enabled = 1U, .x = 110.0f, .y = 20.0f, .width = 100.0f, .height = 30.0f },
    };
    if (!burin_win32_action_surface_publish(&st, s1, 2U)) { burin_win32_action_surface_deinit(&st); return 0; }
    uint64_t gen1 = st.generation;

    /* Shared edge x = 110.0f resolves to higher-z item 20 in reverse painter's order. */
    if (!burin_win32_action_surface_invoke_at_point(&st, 110.0f, 35.0f)) { burin_win32_action_surface_deinit(&st); return 0; }
    BurinWin32ActionEvent ev;
    if (!burin_win32_action_surface_poll_validated(&st, &ev) || ev.action_id != 20U) { burin_win32_action_surface_deinit(&st); return 0; }

    /* Reflow/shift before drain recomputes live geometry and preserves generation. */
    if (!burin_win32_action_surface_invoke_by_id(&st, 10U, (uint8_t)BURIN_ACTION_SOURCE_UIA)) { burin_win32_action_surface_deinit(&st); return 0; }
    BurinWin32ActionDesc s1_shifted[2] = {
        { .action_id = 10U, .label_utf8 = "First", .enabled = 1U, .x = 200.0f, .y = 200.0f, .width = 100.0f, .height = 30.0f },
        { .action_id = 20U, .label_utf8 = "Second", .enabled = 1U, .x = 10.0f, .y = 20.0f, .width = 100.0f, .height = 30.0f },
    };
    if (!burin_win32_action_surface_publish(&st, s1_shifted, 2U) || st.generation != gen1) { burin_win32_action_surface_deinit(&st); return 0; }
    if (!burin_win32_action_surface_poll_validated(&st, &ev)) { burin_win32_action_surface_deinit(&st); return 0; }
    if (ev.action_id != 10U || ev.logical_x != 250.0f || ev.logical_y != 215.0f) { burin_win32_action_surface_deinit(&st); return 0; }

    /* Partial overlap picks an unoccluded sample point; full occlusion rejects safely. */
    if (!burin_win32_action_surface_invoke_by_id(&st, 10U, (uint8_t)BURIN_ACTION_SOURCE_UIA)) { burin_win32_action_surface_deinit(&st); return 0; }
    BurinWin32ActionDesc partial_ov[2] = {
        { .action_id = 10U, .label_utf8 = "First", .enabled = 1U, .x = 10.0f, .y = 20.0f, .width = 100.0f, .height = 40.0f },
        { .action_id = 20U, .label_utf8 = "Second", .enabled = 1U, .x = 50.0f, .y = 20.0f, .width = 100.0f, .height = 40.0f },
    };
    if (!burin_win32_action_surface_publish(&st, partial_ov, 2U)) { burin_win32_action_surface_deinit(&st); return 0; }
    if (!burin_win32_action_surface_poll_validated(&st, &ev) || ev.action_id != 10U) { burin_win32_action_surface_deinit(&st); return 0; }
    if (!burin_win32_action_surface_is_topmost_at_point(&st, 0U, ev.logical_x, ev.logical_y)) { burin_win32_action_surface_deinit(&st); return 0; }

    if (!burin_win32_action_surface_invoke_by_id(&st, 10U, (uint8_t)BURIN_ACTION_SOURCE_UIA)) { burin_win32_action_surface_deinit(&st); return 0; }
    BurinWin32ActionDesc full_ov[2] = {
        { .action_id = 10U, .label_utf8 = "First", .enabled = 1U, .x = 10.0f, .y = 20.0f, .width = 100.0f, .height = 40.0f },
        { .action_id = 20U, .label_utf8 = "Second", .enabled = 1U, .x = 10.0f, .y = 20.0f, .width = 100.0f, .height = 40.0f },
    };
    if (!burin_win32_action_surface_publish(&st, full_ov, 2U)) { burin_win32_action_surface_deinit(&st); return 0; }
    if (burin_win32_action_surface_poll_validated(&st, &ev) != 0 || st.inbox_stale_rejected != 1ULL) { burin_win32_action_surface_deinit(&st); return 0; }

    /* Verify focus preservation when inbox is full across both Zig C-ABI and standalone C paths. */
    if (!burin_win32_action_surface_publish(&st, s1, 2U)) { burin_win32_action_surface_deinit(&st); return 0; }
    for (size_t k = 0U; k < BURIN_WIN32_ACTION_INBOX_CAP; ++k) {
        if (!burin_win32_action_surface_invoke_by_id(&st, 20U, (uint8_t)BURIN_ACTION_SOURCE_UIA)) {
            burin_win32_action_surface_deinit(&st);
            return 0;
        }
    }
    if (burin_win32_action_surface_invoke_by_id(&st, 10U, (uint8_t)BURIN_ACTION_SOURCE_UIA) != 0) {
        burin_win32_action_surface_deinit(&st);
        return 0;
    }
    if (st.focused_action_id != 20U || st.inbox_dropped != 1ULL) {
        burin_win32_action_surface_deinit(&st);
        return 0;
    }
    for (size_t k = 0U; k < BURIN_WIN32_ACTION_INBOX_CAP; ++k) {
        if (!burin_win32_action_surface_poll_validated(&st, &ev) || ev.action_id != 20U) {
            burin_win32_action_surface_deinit(&st);
            return 0;
        }
    }
#ifndef BURIN_WIN32_USE_ZIG_C_API
    st.inbox_head = (size_t)-1;
    st.inbox_tail = (size_t)-1;
    if (!burin_win32_action_surface_invoke_by_id(&st, 10U, (uint8_t)BURIN_ACTION_SOURCE_KEYBOARD)) return 0;
    if (st.inbox_head != 0U) return 0;
    if (!burin_win32_action_surface_poll_validated(&st, &ev) || ev.action_id != 10U) return 0;
#endif
    burin_win32_action_surface_deinit(&st);
    return 1;
}


static inline BurinWin32PresentMode burin_win32_surface_present_mode_inline(int layered_alpha) {
    return layered_alpha ? BURIN_PRESENT_LAYERED_ALPHA : BURIN_PRESENT_GDI_STRETCHDIB;
}

static inline int burin_win32_surface_should_arm_timer_inline(const BurinWin32SurfacePolicyState *s) {
    if (!s) return 0;
    if (!s->demand_driven_timer) return 1;
    return (s->visible && (s->dirty || s->animating)) ? 1 : 0;
}

static inline void burin_win32_surface_resolve_zband_inline(
    int  is_tray_popup,
    int  explicit_topmost,
    int  is_visible,
    int *out_want_topmost,
    int *out_include_zorder
) {
    int want_topmost = (is_tray_popup || explicit_topmost) ? 1 : 0;
    int include_zorder = is_visible ? 1 : 0;
    if (out_want_topmost) *out_want_topmost = want_topmost;
    if (out_include_zorder) *out_include_zorder = include_zorder;
}

#ifdef __cplusplus
}
#endif

#endif /* BURIN_WIN32_H */
