#ifndef BURIN_LINUX_HOST_H
#define BURIN_LINUX_HOST_H

#include "burin_desktop_host.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Maximum supported framebuffer dimension per axis (matches src/c_api.zig MAX_FB_DIM). */
#define BURIN_LINUX_MAX_FB_DIM 8192U

/* Error return codes for Linux Wayland host entry points. */
#define BURIN_LINUX_OK               0
#define BURIN_LINUX_ERR_INVALID_ARG -1
#define BURIN_LINUX_ERR_CAPACITY    -2
#define BURIN_LINUX_ERR_UNSUPPORTED -3
#define BURIN_LINUX_ERR_BACKEND     -4

/* Runs the embeddable Linux Wayland/XDG desktop host runtime.
 * Connects to the active Wayland compositor (`wl_display_connect`), binds `wl_compositor`,
 * `wl_shm`, `xdg_wm_base`, `wl_seat` (`wl_pointer` + `wl_keyboard`), and `wl_data_device_manager`,
 * creates `wl_surface` + `xdg_toplevel` surfaces, and dispatches events.
 * Falls back to a deterministic single-frame verification pass only when no Wayland compositor is available. */
int burin_linux_host_run(
    const BurinDesktopSurfaceConfig *cfg,
    const BurinDesktopHostCallbacks *cb
);

/* Multi-surface xdg_toplevel / xdg_popup surface pool (up to BURIN_DESKTOP_MAX_SURFACES). */
int burin_linux_create_surface_window(uint32_t surface_id, const BurinDesktopSurfaceConfig *cfg);
int burin_linux_show_surface_window(uint32_t surface_id, int show);
int burin_linux_destroy_surface_window(uint32_t surface_id);

/* Backdrop blur / dark-mode / low-power solid-tint fallback state. */
void burin_linux_set_dark_mode(uint32_t surface_id, int dark_mode);
void burin_linux_apply_backdrop(
    uint32_t              surface_id,
    BurinBackdropMaterial material,
    int                   dark_mode,
    uint32_t              solid_tint_abgr,
    int                   force_solid_fallback
);
int  burin_linux_is_low_power_mode_active(void);

/* StatusNotifierItem / tray menu (returns BURIN_LINUX_ERR_UNSUPPORTED when no D-Bus StatusNotifier bridge is active)
 * & global/window shortcut registration. */
int  burin_linux_status_item_init(const char *app_id_utf8, const char *tooltip_utf8);
int  burin_linux_status_item_set_menu(const BurinStatusMenuItem *items, size_t item_count);
void burin_linux_status_item_destroy(void);
int  burin_linux_register_hotkey(int32_t id, uint32_t modifiers, uint32_t keysym);
int  burin_linux_unregister_hotkey(int32_t id);

/* Wayland UTF-8 clipboard, IME preedit/caret geometry, and system TTF font loader.
 * Note: zwp_text_input_v3 compositor IME integration is not wired in the minimal core Wayland host;
 * burin_linux_set_ime_caret stores caret geometry locally on the surface slot and
 * burin_linux_get_ime_composition_utf8 reports an empty composition (*out_len = 0). */
int            burin_linux_set_clipboard_utf8(const uint8_t *utf8, size_t utf8_len);
size_t         burin_linux_get_clipboard_utf8(uint8_t *out_utf8, size_t out_cap);
void           burin_linux_set_ime_caret(uint32_t surface_id, int32_t x, int32_t y, int32_t height);
const uint8_t *burin_linux_get_ime_composition_utf8(size_t *out_len);
int            burin_linux_load_system_fonts(BurinAtlasHandle *atlas);

#ifdef __cplusplus
}
#endif

#endif /* BURIN_LINUX_HOST_H */
