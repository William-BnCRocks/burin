#ifndef BURIN_DESKTOP_HOST_H
#define BURIN_DESKTOP_HOST_H

#include <stddef.h>
#include <stdint.h>
#include "burin.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Copy 1..4096 logical-space instances on the surface UI thread. NULL, 0 restores kernel
 * drawing. Returns 0 on success, a negative value on rejection (including raw on_frame surfaces). */
#if defined(_WIN32)
int burin_win32_set_surface_instances(uint32_t surface_id, const BurinInstance *instances, uint32_t count);
static inline int burin_desktop_set_surface_instances(uint32_t id, const BurinInstance *items, uint32_t count) {
    return burin_win32_set_surface_instances(id, items, count) ? 0 : -1;
}
#elif defined(__APPLE__)
int burin_macos_set_surface_instances(uint32_t surface_id, const BurinInstance *instances, uint32_t count);
#define burin_desktop_set_surface_instances burin_macos_set_surface_instances
#elif defined(__linux__)
int burin_linux_set_surface_instances(uint32_t surface_id, const BurinInstance *instances, uint32_t count);
#define burin_desktop_set_surface_instances burin_linux_set_surface_instances
#endif

/* Maximum concurrent top-level desktop window/panel surfaces per host runtime. */
#define BURIN_DESKTOP_MAX_SURFACES     8U
/* Maximum static status-bar / system-tray menu items. */
#define BURIN_DESKTOP_MAX_STATUS_ITEMS 16U

/* Keyboard modifier bitmask forwarded in BURIN_OP_FORWARD_INPUT button_or_mods */
#ifndef BURIN_MOD_SHIFT
#define BURIN_MOD_SHIFT (1U << 0)
#define BURIN_MOD_CTRL  (1U << 1)
#define BURIN_MOD_ALT   (1U << 2)
#define BURIN_MOD_SUPER (1U << 3)
#endif

typedef enum BurinBackdropMaterial {
    BURIN_MATERIAL_SOLID_SURFACE          = 0,
    BURIN_MATERIAL_MACOS_VIBRANCY_HUD     = 1,
    BURIN_MATERIAL_WINDOWS_MICA_ACRYLIC   = 2,
    BURIN_MATERIAL_LINUX_XDG_BLUR         = 3,
    BURIN_MATERIAL_WEB_CSS_BACKDROP       = 4
} BurinBackdropMaterial;

typedef struct BurinStatusMenuItem {
    uint32_t    id;
    const char *label_utf8;
    uint8_t     checked;
    uint8_t     enabled;
    uint8_t     is_separator;
} BurinStatusMenuItem;

typedef struct BurinDesktopSurfaceConfig {
    const char             *title_utf8;
    uint32_t                width;
    uint32_t                height;
    BurinDesktopSurfaceRole role;
    BurinBackdropMaterial   backdrop_material;
    int                     dark_mode;
    int                     light_dismiss;
    uint32_t                solid_tint_abgr;
    uint32_t                translucent_tint_abgr;
    uint32_t                timer_interval_ms;
    void                   *user_data;
} BurinDesktopSurfaceConfig;

typedef void (*BurinDesktopFrameFn)(
    void     *user_data,
    uint32_t  surface_id,
    uint8_t  *out_bgra,
    uint32_t  width,
    uint32_t  height,
    float     scale_factor,
    int       is_focused,
    int       is_low_power_mode
);

typedef void (*BurinDesktopInputFn)(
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

typedef void (*BurinDesktopStatusCommandFn)(
    void    *user_data,
    uint32_t command_id
);

typedef void (*BurinDesktopHotkeyFn)(
    void   *user_data,
    int32_t hotkey_id
);

typedef void (*BurinDesktopBackdropStateFn)(
    void    *user_data,
    uint32_t surface_id,
    int      is_focused,
    int      is_low_power_mode,
    int      using_solid_fallback
);

typedef struct BurinDesktopHostCallbacks {
    BurinDesktopFrameFn         on_frame;
    BurinDesktopInputFn         on_input;
    BurinDesktopStatusCommandFn on_status_command;
    BurinDesktopHotkeyFn        on_hotkey;
    BurinDesktopBackdropStateFn on_backdrop_state;
} BurinDesktopHostCallbacks;

#ifdef __cplusplus
}
#endif

#endif /* BURIN_DESKTOP_HOST_H */
