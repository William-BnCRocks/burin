#ifndef BURIN_MACOS_HOST_H
#define BURIN_MACOS_HOST_H

#include "burin_desktop_host.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Runs the embeddable macOS AppKit + Metal desktop host runtime without requiring a custom main()
 * when linked with -DBURIN_MACOS_HOST_NO_MAIN. */
int burin_macos_host_run(
    const BurinDesktopSurfaceConfig *cfg,
    const BurinDesktopHostCallbacks *cb
);

/* Multi-surface NSWindow / NSPanel pool (up to BURIN_DESKTOP_MAX_SURFACES). */
int   burin_macos_create_surface_window(uint32_t surface_id, const BurinDesktopSurfaceConfig *cfg);
int   burin_macos_show_surface_window(uint32_t surface_id, int show);
int   burin_macos_destroy_surface_window(uint32_t surface_id);
void *burin_macos_get_surface_nswindow(uint32_t surface_id);

/* Binds a caller-owned image atlas sampled by BURIN_INSTANCE_KIND_IMAGE kernel instances; NULL
 * unbinds and restores the transparent fallback texture. One atlas may be bound to several surfaces.
 * Each frame-ring slot keeps its own RGBA8 Metal copy, re-uploaded only when the binding or atlas
 * generation changes; the continuously drawing view picks up mutations on its next frame. A frame
 * with image instances whose copy cannot be allocated is dropped unpresented and retried. The host
 * only reads the atlas and never frees it: keep it alive until it is unbound or the surface is
 * destroyed, and call this and mutate the atlas on the main thread. Returns 0, -1 for an unknown
 * surface or a rejected atlas (previous binding kept), or -4 off the main thread. */
int   burin_macos_set_surface_image_atlas(uint32_t surface_id, const BurinImageAtlasHandle *atlas);

/* On the surface UI thread, copy 1..4096 logical-space instances for subsequent frames.
 * NULL, 0 restores kernel drawing. Same success convention as the atlas setter.
 * Invalid input and raw on_frame surfaces leave the previous scene unchanged. */
int burin_macos_set_surface_instances(uint32_t surface_id, const BurinInstance *instances, uint32_t count);

/* NSVisualEffectView HUD vibrancy + NSAppearance dark mode + Low Power Mode / inactive solid fallback. */
void  burin_macos_set_dark_mode(uint32_t surface_id, int dark_mode);
void  burin_macos_apply_vibrancy_backdrop(
    uint32_t              surface_id,
    BurinBackdropMaterial material,
    int                   dark_mode,
    uint32_t              solid_tint_abgr,
    int                   force_solid_fallback
);
int   burin_macos_is_low_power_mode_active(void);

/* NSStatusBar menu-bar status item & native NSMenu context menu. */
int   burin_macos_status_item_init(const char *title_or_symbol_utf8, const char *tooltip_utf8);
int   burin_macos_status_item_set_menu(const BurinStatusMenuItem *items, size_t item_count);
void  burin_macos_status_item_destroy(void);

/* Global shortcut registration (NSEvent global/local key monitor). */
int   burin_macos_register_hotkey(int32_t id, uint32_t modifiers, uint32_t key_code);
int   burin_macos_unregister_hotkey(int32_t id);

/* NSPasteboard UTF-8 clipboard, NSTextInputClient IME preedit/caret, and macOS CoreText TTF loader. */
int            burin_macos_set_clipboard_utf8(const uint8_t *utf8, size_t utf8_len);
size_t         burin_macos_get_clipboard_utf8(uint8_t *out_utf8, size_t out_cap);
void           burin_macos_set_ime_caret(uint32_t surface_id, float x, float y, float height);
const uint8_t *burin_macos_get_ime_composition_utf8(size_t *out_len);
int            burin_macos_load_system_fonts(BurinAtlasHandle *atlas);

#ifdef __cplusplus
}
#endif

#endif /* BURIN_MACOS_HOST_H */
