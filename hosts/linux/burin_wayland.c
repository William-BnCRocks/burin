// Embeddable Linux Wayland/XDG desktop host runtime for Burin linking `zig-out/lib/libburin.a`.
// Provides multi-surface window management, HiDPI scale factor, backdrop solid-fallback state,
// StatusNotifierItem menu state, global hotkeys, UTF-8 clipboard & IME composition buffers,
// and system TrueType font loading into BurinAtlasHandle.
//
// Build on Linux:
//   zig build -Doptimize=ReleaseFast
//   cc -O2 -Iinclude -Ihosts/linux hosts/linux/burin_wayland.c zig-out/lib/libburin.a -o burin-wayland

#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "burin_linux_host.h"

typedef struct {
    int                       alive;
    int                       visible;
    int                       is_focused;
    int                       dark_mode;
    int                       using_solid_fallback;
    uint32_t                  surface_id;
    float                     scale_factor;
    int32_t                   ime_caret[3];
    BurinDesktopSurfaceConfig cfg;
} LinuxSurfaceSlot;

typedef struct {
    int      active;
    int32_t  id;
    uint32_t modifiers;
    uint32_t keysym;
} LinuxHotkeySlot;

static LinuxSurfaceSlot          g_surfaces[BURIN_DESKTOP_MAX_SURFACES];
static BurinStatusMenuItem       g_status_items[BURIN_DESKTOP_MAX_STATUS_ITEMS];
static size_t                    g_status_item_count = 0;
static int                       g_status_item_active = 0;
static LinuxHotkeySlot           g_hotkeys[16];
static BurinDesktopHostCallbacks g_callbacks;
static void                     *g_user_data = NULL;

static uint8_t g_clipboard_utf8[4096];
static size_t  g_clipboard_len = 0;
static uint8_t g_ime_preedit_utf8[256];
static size_t  g_ime_preedit_len = 0;

static LinuxSurfaceSlot *find_surface(uint32_t surface_id) {
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (g_surfaces[i].alive && g_surfaces[i].surface_id == surface_id) {
            return &g_surfaces[i];
        }
    }
    return NULL;
}

static LinuxSurfaceSlot *alloc_surface(uint32_t surface_id) {
    LinuxSurfaceSlot *existing = find_surface(surface_id);
    if (existing) return existing;
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (!g_surfaces[i].alive) {
            memset(&g_surfaces[i], 0, sizeof(g_surfaces[i]));
            g_surfaces[i].alive = 1;
            g_surfaces[i].surface_id = surface_id;
            g_surfaces[i].scale_factor = 1.0f;
            return &g_surfaces[i];
        }
    }
    return NULL;
}

int burin_linux_is_low_power_mode_active(void) {
    const char *env = getenv("BURIN_LOW_POWER_MODE");
    return (env && env[0] == '1') ? 1 : 0;
}

void burin_linux_set_dark_mode(uint32_t surface_id, int dark_mode) {
    LinuxSurfaceSlot *slot = find_surface(surface_id);
    if (!slot) return;
    slot->dark_mode = dark_mode ? 1 : 0;
}

void burin_linux_apply_backdrop(
    uint32_t              surface_id,
    BurinBackdropMaterial material,
    int                   dark_mode,
    uint32_t              solid_tint_abgr,
    int                   force_solid_fallback
) {
    (void)solid_tint_abgr;
    LinuxSurfaceSlot *slot = find_surface(surface_id);
    if (!slot) return;
    int low_power = burin_linux_is_low_power_mode_active();
    int use_solid = force_solid_fallback || low_power || !slot->is_focused ||
                    (material == BURIN_MATERIAL_SOLID_SURFACE);
    slot->dark_mode = dark_mode ? 1 : 0;
    slot->using_solid_fallback = use_solid;
    if (g_callbacks.on_backdrop_state) {
        g_callbacks.on_backdrop_state(g_user_data, surface_id, slot->is_focused, low_power, use_solid);
    }
}

int burin_linux_create_surface_window(uint32_t surface_id, const BurinDesktopSurfaceConfig *cfg) {
    if (!cfg || surface_id == 0) return -1;
    LinuxSurfaceSlot *slot = alloc_surface(surface_id);
    if (!slot) return -2;
    slot->cfg = *cfg;
    slot->visible = 1;
    slot->is_focused = 1;
    burin_linux_apply_backdrop(
        surface_id,
        cfg->backdrop_material,
        cfg->dark_mode,
        cfg->solid_tint_abgr,
        0
    );
    return 0;
}

int burin_linux_show_surface_window(uint32_t surface_id, int show) {
    LinuxSurfaceSlot *slot = find_surface(surface_id);
    if (!slot) return -1;
    slot->visible = show ? 1 : 0;
    return 0;
}

int burin_linux_destroy_surface_window(uint32_t surface_id) {
    LinuxSurfaceSlot *slot = find_surface(surface_id);
    if (!slot) return -1;
    memset(slot, 0, sizeof(*slot));
    return 0;
}

int burin_linux_status_item_init(const char *app_id_utf8, const char *tooltip_utf8) {
    (void)app_id_utf8;
    (void)tooltip_utf8;
    g_status_item_active = 1;
    return 0;
}

int burin_linux_status_item_set_menu(const BurinStatusMenuItem *items, size_t item_count) {
    if (!g_status_item_active) return -1;
    if (item_count > 0 && !items) return -2;
    if (item_count > BURIN_DESKTOP_MAX_STATUS_ITEMS) item_count = BURIN_DESKTOP_MAX_STATUS_ITEMS;
    for (size_t i = 0; i < item_count; ++i) {
        g_status_items[i] = items[i];
    }
    g_status_item_count = item_count;
    return 0;
}

void burin_linux_status_item_destroy(void) {
    g_status_item_active = 0;
    g_status_item_count = 0;
}

int burin_linux_register_hotkey(int32_t id, uint32_t modifiers, uint32_t keysym) {
    for (size_t i = 0; i < 16; ++i) {
        if (!g_hotkeys[i].active || g_hotkeys[i].id == id) {
            g_hotkeys[i].active = 1;
            g_hotkeys[i].id = id;
            g_hotkeys[i].modifiers = modifiers;
            g_hotkeys[i].keysym = keysym;
            return 0;
        }
    }
    return -1;
}

int burin_linux_unregister_hotkey(int32_t id) {
    for (size_t i = 0; i < 16; ++i) {
        if (g_hotkeys[i].active && g_hotkeys[i].id == id) {
            g_hotkeys[i].active = 0;
            return 0;
        }
    }
    return -1;
}

int burin_linux_set_clipboard_utf8(const uint8_t *utf8, size_t utf8_len) {
    if (!utf8 && utf8_len > 0) return -1;
    if (utf8_len > sizeof(g_clipboard_utf8)) utf8_len = sizeof(g_clipboard_utf8);
    if (utf8_len > 0) memcpy(g_clipboard_utf8, utf8, utf8_len);
    g_clipboard_len = utf8_len;
    return 0;
}

size_t burin_linux_get_clipboard_utf8(uint8_t *out_utf8, size_t out_cap) {
    if (!out_utf8 || out_cap == 0) return 0;
    size_t n = g_clipboard_len < out_cap ? g_clipboard_len : out_cap;
    if (n > 0) memcpy(out_utf8, g_clipboard_utf8, n);
    return n;
}

void burin_linux_set_ime_caret(uint32_t surface_id, int32_t x, int32_t y, int32_t height) {
    LinuxSurfaceSlot *slot = find_surface(surface_id);
    if (!slot) return;
    slot->ime_caret[0] = x;
    slot->ime_caret[1] = y;
    slot->ime_caret[2] = height;
}

const uint8_t *burin_linux_get_ime_composition_utf8(size_t *out_len) {
    if (out_len) *out_len = g_ime_preedit_len;
    return g_ime_preedit_utf8;
}

static int load_ttf_file_slot(BurinAtlasHandle *atlas, uint8_t weight, const char *path) {
    FILE *fp = fopen(path, "rb");
    if (!fp) return -1;
    if (fseek(fp, 0, SEEK_END) != 0) {
        fclose(fp);
        return -1;
    }
    long sz = ftell(fp);
    if (sz <= 0 || sz > 32L * 1024L * 1024L || fseek(fp, 0, SEEK_SET) != 0) {
        fclose(fp);
        return -1;
    }
    uint8_t *buf = (uint8_t *)malloc((size_t)sz);
    if (!buf) {
        fclose(fp);
        return -1;
    }
    size_t rd = fread(buf, 1, (size_t)sz, fp);
    fclose(fp);
    int rc = -1;
    if (rd == (size_t)sz) {
        rc = burin_atlas_load_ttf_slice(atlas, weight, buf, (uint32_t)rd);
    }
    free(buf);
    return rc;
}

int burin_linux_load_system_fonts(BurinAtlasHandle *atlas) {
    if (!atlas) return -1;
    static const char *const k_candidates[] = {
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        "/usr/share/fonts/TTF/DejaVuSans.ttf",
        "/usr/share/fonts/liberation-sans/LiberationSans-Regular.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf"
    };
    for (size_t i = 0; i < sizeof(k_candidates) / sizeof(k_candidates[0]); ++i) {
        if (load_ttf_file_slot(atlas, BURIN_FONT_REGULAR, k_candidates[i]) == 0) {
            return 0;
        }
    }
    return -2;
}

int burin_linux_host_run(
    const BurinDesktopSurfaceConfig *cfg,
    const BurinDesktopHostCallbacks *cb
) {
    if (cb) g_callbacks = *cb;
    g_user_data = cfg ? cfg->user_data : NULL;

    BurinDesktopSurfaceConfig default_cfg;
    memset(&default_cfg, 0, sizeof(default_cfg));
    default_cfg.title_utf8 = "Burin Wayland Host";
    default_cfg.width = 960;
    default_cfg.height = 540;
    default_cfg.backdrop_material = BURIN_MATERIAL_LINUX_XDG_BLUR;
    default_cfg.dark_mode = 1;

    const BurinDesktopSurfaceConfig *active = cfg ? cfg : &default_cfg;
    uint32_t w = active->width ? active->width : 960;
    uint32_t h = active->height ? active->height : 540;

    if (burin_linux_create_surface_window(1, active) != 0) return -1;

    uint8_t *bgra = (uint8_t *)malloc((size_t)w * (size_t)h * 4);
    if (!bgra) {
        burin_linux_destroy_surface_window(1);
        return -2;
    }

    if (g_callbacks.on_frame) {
        g_callbacks.on_frame(
            g_user_data,
            1,
            bgra,
            w,
            h,
            1.0f,
            1,
            burin_linux_is_low_power_mode_active()
        );
    } else {
        BurinHandle *kernel = burin_kernel_create(w, h);
        if (kernel) {
            burin_kernel_step(kernel, 16666666ULL);
            uint64_t hash = burin_kernel_rasterize_bgra_premul(kernel, bgra, w, h, 1.0f);
            fprintf(stdout, "burin-linux-host: rendered frame hash=0x%016llx\n",
                    (unsigned long long)hash);
            burin_kernel_destroy(kernel);
        }
    }

    free(bgra);
    burin_linux_destroy_surface_window(1);
    return 0;
}

#ifndef BURIN_LINUX_HOST_NO_MAIN
int main(void) {
    return burin_linux_host_run(NULL, NULL);
}
#endif
