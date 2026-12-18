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

/* Active Linux desktop tray backend reported by burin_linux_status_item_backend(). */
typedef enum BurinLinuxTrayBackend {
    BURIN_LINUX_TRAY_NONE     = 0, /* No tray available; caller must keep foreground window usable. */
    BURIN_LINUX_TRAY_SNI_DBUS = 1, /* D-Bus org.kde.StatusNotifierItem + com.canonical.dbusmenu (activation, menu, tooltip). */
    BURIN_LINUX_TRAY_XEMBED   = 2  /* X11 / XWayland _NET_SYSTEM_TRAY_S<screen> XEmbed fallback (activation only; menu/tooltip unsupported). */
} BurinLinuxTrayBackend;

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

/* Binds a caller-owned image atlas sampled by BURIN_INSTANCE_KIND_IMAGE instances in the built-in
 * kernel raster path (surfaces drawn by on_frame are left untouched). NULL unbinds. One atlas may be
 * bound to several surfaces. The host only reads the atlas and never frees it: keep it alive until it
 * is unbound or the surface is destroyed, and call this, mutate the atlas, and run the host loop on
 * the same thread. Rebinding the same handle forces a redraw; generation changes are detected by the
 * redraw pass that follows every dispatched event, so mutations made from host callbacks are drawn
 * without polling.
 * Returns BURIN_LINUX_OK, or BURIN_LINUX_ERR_INVALID_ARG for an unknown surface or a rejected
 * atlas, leaving the previous binding in place. */
int burin_linux_set_surface_image_atlas(uint32_t surface_id, const BurinImageAtlasHandle *atlas);

/* On the surface UI thread, copy 1..4096 logical-space instances for subsequent frames.
 * NULL, 0 restores kernel drawing. Same success convention as the atlas setter.
 * Invalid input and raw on_frame surfaces leave the previous scene unchanged. */
int burin_linux_set_surface_instances(uint32_t surface_id, const BurinInstance *instances, uint32_t count);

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

/* Live Linux desktop tray / StatusNotifierItem API (zero compile-time link dependencies;
 * dynamically loads `libdbus-1.so.3` and `libX11.so.6` via dlopen).
 *
 * Runtime prerequisites & fallback order:
 *   1. StatusNotifierItem (Wayland & X11): requires an active D-Bus session bus
 *      (`DBUS_SESSION_BUS_ADDRESS`), `libdbus-1.so.3`, a live `org.kde.StatusNotifierWatcher`
 *      owner, and `IsStatusNotifierHostRegistered == true` (KDE Plasma, GNOME AppIndicator
 *      extension, Waybar, XFCE, MATE, Cinnamon, LXQt). Exports `/StatusNotifierItem`
 *      (`org.kde.StatusNotifierItem`) and `/MenuBar` (`com.canonical.dbusmenu`), supporting
 *      primary activation, menus, and tooltips. Tracks `NameOwnerChanged` for watcher restarts.
 *   2. XEmbed fallback (X11 / XWayland): when no SNI watcher/host is present, checks
 *      `DISPLAY`, loads `libX11.so.6`, docks via `_NET_SYSTEM_TRAY_S<screen>`, and waits for
 *      dock confirmation (`ReparentNotify` or `XEMBED_EMBEDDED_NOTIFY`) before returning OK.
 *      XEmbed supports primary click activation (`command_id == 0`) only;
 *      `burin_linux_status_item_set_menu` and `burin_linux_status_item_set_tooltip_utf8`
 *      return `BURIN_LINUX_ERR_UNSUPPORTED` on XEmbed so callers know menus/tooltips are unavailable.
 *   3. No tray available: returns `BURIN_LINUX_ERR_UNSUPPORTED` (`-3`). Callers MUST check this
 *      return code before hiding their foreground window so the app remains reachable.
 *
 * Callback convention:
 *   - `command_id == 0` signals primary tray icon activation (`Activate` / left-click).
 *   - `command_id != 0` signals the clicked enabled menu item's `BurinStatusMenuItem.id` (SNI only). */
int                   burin_linux_status_item_init(const char *app_id_utf8, const char *tooltip_utf8);
int                   burin_linux_status_item_set_tooltip_utf8(const char *tooltip_utf8);
int                   burin_linux_status_item_set_menu(const BurinStatusMenuItem *items, size_t item_count);
void                  burin_linux_status_item_set_callback(BurinDesktopStatusCommandFn cb, void *user_data);
int                   burin_linux_status_item_poll(int timeout_ms);
BurinLinuxTrayBackend burin_linux_status_item_backend(void);
int                   burin_linux_status_item_needs_poll(void);
void                  burin_linux_status_item_destroy(void);

/* Global/window shortcut registration. */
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
