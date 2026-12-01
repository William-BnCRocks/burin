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

typedef struct BurinWin32TrayMenuItem {
    uint32_t    id;
    const char *label_utf8;
    uint8_t     checked;
    uint8_t     enabled;
    uint8_t     is_separator;
} BurinWin32TrayMenuItem;

typedef struct BurinWin32Config {
    const char            *title_utf8;
    uint32_t               width;
    uint32_t               height;
    BurinWin32BackdropMode backdrop_mode;
    int                    dark_mode;
    int                    light_dismiss;     /* Hide window on WA_INACTIVE or Esc */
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
int  burin_win32_show_surface_window(uint32_t surface_id, int show);
int  burin_win32_destroy_surface_window(uint32_t surface_id);
HWND burin_win32_get_surface_hwnd(uint32_t surface_id);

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

#ifdef __cplusplus
}
#endif

#endif /* BURIN_WIN32_H */
