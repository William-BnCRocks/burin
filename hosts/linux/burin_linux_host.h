#ifndef BURIN_LINUX_HOST_H
#define BURIN_LINUX_HOST_H

#include "burin_desktop_host.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Runs the embeddable Linux Wayland/XDG desktop host runtime.
 * If Wayland compositor connection is unavailable, runs a deterministic single-frame verification pass. */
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

/* StatusNotifierItem / tray menu & global shortcut registration. */
int  burin_linux_status_item_init(const char *app_id_utf8, const char *tooltip_utf8);
int  burin_linux_status_item_set_menu(const BurinStatusMenuItem *items, size_t item_count);
void burin_linux_status_item_destroy(void);
int  burin_linux_register_hotkey(int32_t id, uint32_t modifiers, uint32_t keysym);
int  burin_linux_unregister_hotkey(int32_t id);

/* Wayland UTF-8 clipboard, zwp_text_input_v3 IME preedit/caret, and system TTF font loader. */
int            burin_linux_set_clipboard_utf8(const uint8_t *utf8, size_t utf8_len);
size_t         burin_linux_get_clipboard_utf8(uint8_t *out_utf8, size_t out_cap);
void           burin_linux_set_ime_caret(uint32_t surface_id, int32_t x, int32_t y, int32_t height);
const uint8_t *burin_linux_get_ime_composition_utf8(size_t *out_len);
int            burin_linux_load_system_fonts(BurinAtlasHandle *atlas);

#ifdef __cplusplus
}
#endif

#endif /* BURIN_LINUX_HOST_H */
