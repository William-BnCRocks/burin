// Embeddable Linux Wayland/XDG desktop host runtime for Burin linking `zig-out/lib/libburin.a`.
// Connects to `libwayland-client` (`wl_display_connect`, `wl_compositor`, `wl_shm`, `xdg_wm_base`,
// `xdg_surface`, `xdg_toplevel`, `wl_seat`, `wl_pointer`, `wl_keyboard`, `wl_data_device_manager`),
// and falls back to a deterministic single-frame verification pass when no Wayland compositor is running.
//
// Build on Linux:
//   zig build -Doptimize=ReleaseFast
//   cc -O2 -Iinclude -Ihosts/linux hosts/linux/burin_wayland.c zig-out/lib/libburin.a -ldl -lm -o burin-wayland

#define _POSIX_C_SOURCE 200809L
#include <dlfcn.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include "burin_linux_host.h"

/* =========================================================================
 * Wayland & XDG-Shell Client Protocol ABI (libwayland-client.so.0)
 * ========================================================================= */

struct wl_display;
struct wl_registry;
struct wl_compositor;
struct wl_shm;
struct wl_shm_pool;
struct wl_buffer;
struct wl_surface;
struct wl_seat;
struct wl_pointer;
struct wl_keyboard;
struct wl_data_device_manager;
struct wl_data_device;
struct wl_data_source;
struct wl_data_offer;
struct xdg_wm_base;
struct xdg_surface;
struct xdg_toplevel;
struct wl_proxy;
struct wl_array {
    size_t size;
    size_t alloc;
    void  *data;
};

typedef int32_t wl_fixed_t;
static inline double burin_wl_fixed_to_double(wl_fixed_t f) {
    return (double)f / 256.0;
}

struct wl_message {
    const char                  *name;
    const char                  *signature;
    const struct wl_interface  **types;
};

struct wl_interface {
    const char               *name;
    int                       version;
    int                       method_count;
    const struct wl_message  *methods;
    int                       event_count;
    const struct wl_message  *events;
};

#define WL_MARSHAL_FLAG_DESTROY (1U << 0)
#define WL_SHM_FORMAT_ARGB8888  0U
#define WL_SEAT_CAPABILITY_POINTER  1U
#define WL_SEAT_CAPABILITY_KEYBOARD 2U

/* Minimal XDG-Shell protocol interface tables for xdg_wm_base, xdg_surface, and xdg_toplevel. */
static const struct wl_interface *g_xdg_null_types[8] = { NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL };

static const struct wl_interface g_xdg_surface_interface;
static const struct wl_interface g_xdg_toplevel_interface;

static const struct wl_interface *g_xdg_get_surface_types[2] = { &g_xdg_surface_interface, NULL };
static const struct wl_interface *g_xdg_get_toplevel_types[1] = { &g_xdg_toplevel_interface };

static const struct wl_message g_xdg_wm_base_requests[] = {
    { "destroy", "", g_xdg_null_types },
    { "create_positioner", "n", g_xdg_null_types },
    { "get_xdg_surface", "no", g_xdg_get_surface_types },
    { "pong", "u", g_xdg_null_types },
};
static const struct wl_message g_xdg_wm_base_events[] = {
    { "ping", "u", g_xdg_null_types },
};
static const struct wl_interface g_xdg_wm_base_interface = {
    "xdg_wm_base", 1, 4, g_xdg_wm_base_requests, 1, g_xdg_wm_base_events
};

static const struct wl_message g_xdg_surface_requests[] = {
    { "destroy", "", g_xdg_null_types },
    { "get_toplevel", "n", g_xdg_get_toplevel_types },
    { "get_popup", "n?oo", g_xdg_null_types },
    { "set_window_geometry", "iiii", g_xdg_null_types },
    { "ack_configure", "u", g_xdg_null_types },
};
static const struct wl_message g_xdg_surface_events[] = {
    { "configure", "u", g_xdg_null_types },
};
static const struct wl_interface g_xdg_surface_interface = {
    "xdg_surface", 1, 5, g_xdg_surface_requests, 1, g_xdg_surface_events
};

static const struct wl_message g_xdg_toplevel_requests[] = {
    { "destroy", "", g_xdg_null_types },
    { "set_parent", "?o", g_xdg_null_types },
    { "set_title", "s", g_xdg_null_types },
    { "set_app_id", "s", g_xdg_null_types },
};
static const struct wl_message g_xdg_toplevel_events[] = {
    { "configure", "iia", g_xdg_null_types },
    { "close", "", g_xdg_null_types },
};
static const struct wl_interface g_xdg_toplevel_interface = {
    "xdg_toplevel", 1, 4, g_xdg_toplevel_requests, 2, g_xdg_toplevel_events
};

typedef struct wl_display *(*pfn_wl_display_connect)(const char *);
typedef void (*pfn_wl_display_disconnect)(struct wl_display *);
typedef int (*pfn_wl_display_roundtrip)(struct wl_display *);
typedef int (*pfn_wl_display_dispatch)(struct wl_display *);
typedef int (*pfn_wl_display_flush)(struct wl_display *);
typedef struct wl_proxy *(*pfn_wl_proxy_marshal_flags)(
    struct wl_proxy *,
    uint32_t,
    const struct wl_interface *,
    uint32_t,
    uint32_t,
    ...
);
typedef int (*pfn_wl_proxy_add_listener)(struct wl_proxy *, void (**)(void), void *);
typedef void (*pfn_wl_proxy_destroy)(struct wl_proxy *);
typedef uint32_t (*pfn_wl_proxy_get_version)(struct wl_proxy *);

typedef struct {
    void                          *lib;
    int                            loaded;
    pfn_wl_display_connect         display_connect;
    pfn_wl_display_disconnect      display_disconnect;
    pfn_wl_display_roundtrip       display_roundtrip;
    pfn_wl_display_dispatch        display_dispatch;
    pfn_wl_display_flush           display_flush;
    pfn_wl_proxy_marshal_flags     proxy_marshal_flags;
    pfn_wl_proxy_add_listener      proxy_add_listener;
    pfn_wl_proxy_destroy           proxy_destroy;
    pfn_wl_proxy_get_version       proxy_get_version;
    const struct wl_interface     *registry_iface;
    const struct wl_interface     *compositor_iface;
    const struct wl_interface     *shm_iface;
    const struct wl_interface     *shm_pool_iface;
    const struct wl_interface     *buffer_iface;
    const struct wl_interface     *surface_iface;
    const struct wl_interface     *seat_iface;
    const struct wl_interface     *pointer_iface;
    const struct wl_interface     *keyboard_iface;
    const struct wl_interface     *data_dev_mgr_iface;
    const struct wl_interface     *data_dev_iface;
    const struct wl_interface     *data_src_iface;
} WaylandApi;

static WaylandApi g_wl_api;

static int ensure_wayland_api(void) {
    if (g_wl_api.loaded) return g_wl_api.lib != NULL ? 0 : -1;
    g_wl_api.loaded = 1;
    void *lib = dlopen("libwayland-client.so.0", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) lib = dlopen("libwayland-client.so", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) return -1;

    g_wl_api.display_connect     = (pfn_wl_display_connect)dlsym(lib, "wl_display_connect");
    g_wl_api.display_disconnect  = (pfn_wl_display_disconnect)dlsym(lib, "wl_display_disconnect");
    g_wl_api.display_roundtrip   = (pfn_wl_display_roundtrip)dlsym(lib, "wl_display_roundtrip");
    g_wl_api.display_dispatch    = (pfn_wl_display_dispatch)dlsym(lib, "wl_display_dispatch");
    g_wl_api.display_flush       = (pfn_wl_display_flush)dlsym(lib, "wl_display_flush");
    g_wl_api.proxy_marshal_flags = (pfn_wl_proxy_marshal_flags)dlsym(lib, "wl_proxy_marshal_flags");
    g_wl_api.proxy_add_listener  = (pfn_wl_proxy_add_listener)dlsym(lib, "wl_proxy_add_listener");
    g_wl_api.proxy_destroy       = (pfn_wl_proxy_destroy)dlsym(lib, "wl_proxy_destroy");
    g_wl_api.proxy_get_version   = (pfn_wl_proxy_get_version)dlsym(lib, "wl_proxy_get_version");

    g_wl_api.registry_iface      = (const struct wl_interface *)dlsym(lib, "wl_registry_interface");
    g_wl_api.compositor_iface    = (const struct wl_interface *)dlsym(lib, "wl_compositor_interface");
    g_wl_api.shm_iface           = (const struct wl_interface *)dlsym(lib, "wl_shm_interface");
    g_wl_api.shm_pool_iface      = (const struct wl_interface *)dlsym(lib, "wl_shm_pool_interface");
    g_wl_api.buffer_iface        = (const struct wl_interface *)dlsym(lib, "wl_buffer_interface");
    g_wl_api.surface_iface       = (const struct wl_interface *)dlsym(lib, "wl_surface_interface");
    g_wl_api.seat_iface          = (const struct wl_interface *)dlsym(lib, "wl_seat_interface");
    g_wl_api.pointer_iface       = (const struct wl_interface *)dlsym(lib, "wl_pointer_interface");
    g_wl_api.keyboard_iface      = (const struct wl_interface *)dlsym(lib, "wl_keyboard_interface");
    g_wl_api.data_dev_mgr_iface  = (const struct wl_interface *)dlsym(lib, "wl_data_device_manager_interface");
    g_wl_api.data_dev_iface      = (const struct wl_interface *)dlsym(lib, "wl_data_device_interface");
    g_wl_api.data_src_iface      = (const struct wl_interface *)dlsym(lib, "wl_data_source_interface");

    if (!g_wl_api.display_connect || !g_wl_api.display_disconnect ||
        !g_wl_api.display_roundtrip || !g_wl_api.display_dispatch ||
        !g_wl_api.proxy_marshal_flags || !g_wl_api.proxy_add_listener ||
        !g_wl_api.proxy_destroy || !g_wl_api.proxy_get_version ||
        !g_wl_api.registry_iface || !g_wl_api.compositor_iface ||
        !g_wl_api.shm_iface || !g_wl_api.shm_pool_iface || !g_wl_api.surface_iface)
    {
        dlclose(lib);
        memset(&g_wl_api, 0, sizeof(g_wl_api));
        g_wl_api.loaded = 1;
        return -1;
    }
    g_wl_api.lib = lib;
    return 0;
}

typedef struct {
    int                       alive;
    int                       visible;
    int                       is_focused;
    int                       dark_mode;
    int                       using_solid_fallback;
    int                       configured;
    uint32_t                  surface_id;
    uint32_t                  width;
    uint32_t                  height;
    float                     scale_factor;
    int32_t                   ime_caret[3];
    BurinDesktopSurfaceConfig cfg;
    struct wl_surface        *wl_surf;
    struct xdg_surface       *xdg_surf;
    struct xdg_toplevel      *xdg_top;
    struct wl_shm_pool       *shm_pool;
    struct wl_buffer         *wl_buf;
    uint8_t                  *shm_data;
    size_t                    shm_bytes;
    int                       shm_fd;
} LinuxSurfaceSlot;

typedef struct {
    int      active;
    int32_t  id;
    uint32_t modifiers;
    uint32_t keysym;
} LinuxHotkeySlot;

typedef struct {
    struct wl_display             *display;
    struct wl_registry            *registry;
    struct wl_compositor          *compositor;
    struct wl_shm                 *shm;
    struct xdg_wm_base            *xdg_wm_base;
    struct wl_seat                *seat;
    struct wl_pointer             *pointer;
    struct wl_keyboard            *keyboard;
    struct wl_data_device_manager *data_mgr;
    struct wl_data_device         *data_dev;
    struct wl_data_source         *data_src;
    uint32_t                       pointer_surface_id;
    uint32_t                       keyboard_surface_id;
    uint32_t                       last_serial;
    float                          pointer_x;
    float                          pointer_y;
    uint8_t                        active_mods;
    int                            running;
} WaylandRuntime;

static LinuxSurfaceSlot          g_surfaces[BURIN_DESKTOP_MAX_SURFACES];
static LinuxHotkeySlot           g_hotkeys[16];
static BurinDesktopHostCallbacks g_callbacks;
static void                     *g_user_data = NULL;
static WaylandRuntime            g_wl;

static uint8_t g_clipboard_utf8[4096];
static size_t  g_clipboard_len = 0;
static uint8_t g_ime_preedit_utf8[256];
static size_t  g_ime_preedit_len = 0;

/* Returns the largest prefix of `buf[0..len]` <= `max_bytes` that ends on a UTF-8 codepoint boundary. */
static size_t utf8_safe_prefix_len(const uint8_t *buf, size_t len, size_t max_bytes) {
    size_t limit = len < max_bytes ? len : max_bytes;
    if (limit == len || limit == 0) return limit;
    size_t back = 0;
    while (back < limit && back < 3 && ((buf[limit - back] & 0xC0U) == 0x80U)) {
        back += 1;
    }
    if (back < limit && ((buf[limit - back] & 0xC0U) == 0x80U)) {
        return limit - back;
    }
    size_t lead_pos = limit - back;
    uint8_t lead = buf[lead_pos];
    size_t seq_len = 1;
    if ((lead & 0x80U) == 0x00U) {
        seq_len = 1;
    } else if ((lead & 0xE0U) == 0xC0U) {
        seq_len = 2;
    } else if ((lead & 0xF0U) == 0xE0U) {
        seq_len = 3;
    } else if ((lead & 0xF8U) == 0xF0U) {
        seq_len = 4;
    } else {
        return lead_pos;
    }
    if (lead_pos + seq_len > limit) return lead_pos;
    return limit;
}

static LinuxSurfaceSlot *find_surface(uint32_t surface_id) {
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (g_surfaces[i].alive && g_surfaces[i].surface_id == surface_id) {
            return &g_surfaces[i];
        }
    }
    return NULL;
}

static LinuxSurfaceSlot *find_surface_by_wl(struct wl_surface *ws) {
    if (!ws) return NULL;
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (g_surfaces[i].alive && g_surfaces[i].wl_surf == ws) {
            return &g_surfaces[i];
        }
    }
    return NULL;
}

static int any_surface_alive(void) {
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (g_surfaces[i].alive) return 1;
    }
    return 0;
}

static void release_surface_wayland_resources(LinuxSurfaceSlot *slot) {
    if (!slot) return;
    if (slot->wl_buf && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)slot->wl_buf);
        slot->wl_buf = NULL;
    }
    if (slot->shm_pool && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)slot->shm_pool);
        slot->shm_pool = NULL;
    }
    if (slot->shm_data && slot->shm_bytes > 0) {
        munmap(slot->shm_data, slot->shm_bytes);
        slot->shm_data = NULL;
        slot->shm_bytes = 0;
    }
    if (slot->shm_fd >= 0) {
        close(slot->shm_fd);
        slot->shm_fd = -1;
    }
    if (slot->xdg_top && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)slot->xdg_top);
        slot->xdg_top = NULL;
    }
    if (slot->xdg_surf && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)slot->xdg_surf);
        slot->xdg_surf = NULL;
    }
    if (slot->wl_surf && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)slot->wl_surf);
        slot->wl_surf = NULL;
    }
}

static LinuxSurfaceSlot *alloc_surface(uint32_t surface_id) {
    LinuxSurfaceSlot *existing = find_surface(surface_id);
    if (existing) {
        release_surface_wayland_resources(existing);
        memset(existing, 0, sizeof(*existing));
        existing->alive = 1;
        existing->surface_id = surface_id;
        existing->scale_factor = 1.0f;
        existing->shm_fd = -1;
        return existing;
    }
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (!g_surfaces[i].alive) {
            memset(&g_surfaces[i], 0, sizeof(g_surfaces[i]));
            g_surfaces[i].alive = 1;
            g_surfaces[i].surface_id = surface_id;
            g_surfaces[i].scale_factor = 1.0f;
            g_surfaces[i].shm_fd = -1;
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

/* =========================================================================
 * Wayland Listeners (xdg_wm_base, xdg_surface, xdg_toplevel, wl_seat, wl_data_device)
 * ========================================================================= */

static int render_and_present_wayland_slot(LinuxSurfaceSlot *slot);

static void xdg_wm_base_ping(void *data, struct xdg_wm_base *wm_base, uint32_t serial) {
    (void)data;
    g_wl_api.proxy_marshal_flags(
        (struct wl_proxy *)wm_base,
        3U, /* XDG_WM_BASE_PONG */
        NULL,
        g_wl_api.proxy_get_version((struct wl_proxy *)wm_base),
        0U,
        serial
    );
}

static void (*g_xdg_wm_base_listener[])(void) = {
    (void (*)(void))xdg_wm_base_ping,
};

static void xdg_surface_configure(void *data, struct xdg_surface *xdg_surf, uint32_t serial) {
    LinuxSurfaceSlot *slot = (LinuxSurfaceSlot *)data;
    g_wl_api.proxy_marshal_flags(
        (struct wl_proxy *)xdg_surf,
        4U, /* XDG_SURFACE_ACK_CONFIGURE */
        NULL,
        g_wl_api.proxy_get_version((struct wl_proxy *)xdg_surf),
        0U,
        serial
    );
    if (slot && slot->alive) {
        slot->configured = 1;
        (void)render_and_present_wayland_slot(slot);
    }
}

static void (*g_xdg_surface_listener[])(void) = {
    (void (*)(void))xdg_surface_configure,
};

static void xdg_toplevel_configure(
    void                *data,
    struct xdg_toplevel *top,
    int32_t              width,
    int32_t              height,
    struct wl_array     *states
) {
    (void)top;
    (void)states;
    LinuxSurfaceSlot *slot = (LinuxSurfaceSlot *)data;
    if (!slot || !slot->alive) return;
    if (width > 0 && height > 0 &&
        (uint32_t)width <= BURIN_LINUX_MAX_FB_DIM &&
        (uint32_t)height <= BURIN_LINUX_MAX_FB_DIM)
    {
        slot->width = (uint32_t)width;
        slot->height = (uint32_t)height;
    }
}

static void xdg_toplevel_close(void *data, struct xdg_toplevel *top) {
    (void)top;
    LinuxSurfaceSlot *slot = (LinuxSurfaceSlot *)data;
    if (!slot) return;
    uint32_t sid = slot->surface_id;
    burin_linux_destroy_surface_window(sid);
    if (!any_surface_alive()) {
        g_wl.running = 0;
    }
}

static void (*g_xdg_toplevel_listener[])(void) = {
    (void (*)(void))xdg_toplevel_configure,
    (void (*)(void))xdg_toplevel_close,
};

static void pointer_enter(
    void              *data,
    struct wl_pointer *ptr,
    uint32_t           serial,
    struct wl_surface *surface,
    wl_fixed_t         sx,
    wl_fixed_t         sy
) {
    (void)data;
    (void)ptr;
    g_wl.last_serial = serial;
    LinuxSurfaceSlot *slot = find_surface_by_wl(surface);
    g_wl.pointer_surface_id = slot ? slot->surface_id : 1U;
    g_wl.pointer_x = (float)burin_wl_fixed_to_double(sx);
    g_wl.pointer_y = (float)burin_wl_fixed_to_double(sy);
    if (g_callbacks.on_input) {
        g_callbacks.on_input(
            g_user_data,
            g_wl.pointer_surface_id,
            BURIN_INPUT_POINTER_MOVE,
            g_wl.active_mods,
            g_wl.pointer_x,
            g_wl.pointer_y,
            0.0f,
            0.0f,
            0U,
            NULL,
            0U
        );
    }
}

static void pointer_leave(void *data, struct wl_pointer *ptr, uint32_t serial, struct wl_surface *surface) {
    (void)data;
    (void)ptr;
    (void)surface;
    g_wl.last_serial = serial;
}

static void pointer_motion(void *data, struct wl_pointer *ptr, uint32_t time, wl_fixed_t sx, wl_fixed_t sy) {
    (void)data;
    (void)ptr;
    (void)time;
    g_wl.pointer_x = (float)burin_wl_fixed_to_double(sx);
    g_wl.pointer_y = (float)burin_wl_fixed_to_double(sy);
    if (g_callbacks.on_input) {
        g_callbacks.on_input(
            g_user_data,
            g_wl.pointer_surface_id ? g_wl.pointer_surface_id : 1U,
            BURIN_INPUT_POINTER_MOVE,
            g_wl.active_mods,
            g_wl.pointer_x,
            g_wl.pointer_y,
            0.0f,
            0.0f,
            0U,
            NULL,
            0U
        );
    }
}

static void pointer_button(
    void              *data,
    struct wl_pointer *ptr,
    uint32_t           serial,
    uint32_t           time,
    uint32_t           button,
    uint32_t           state
) {
    (void)data;
    (void)ptr;
    (void)time;
    g_wl.last_serial = serial;
    uint8_t btn = (button == 0x111U) ? 1U : ((button == 0x112U) ? 2U : 0U);
    uint8_t kind = (state == 1U) ? BURIN_INPUT_POINTER_DOWN : BURIN_INPUT_POINTER_UP;
    if (g_callbacks.on_input) {
        g_callbacks.on_input(
            g_user_data,
            g_wl.pointer_surface_id ? g_wl.pointer_surface_id : 1U,
            kind,
            btn,
            g_wl.pointer_x,
            g_wl.pointer_y,
            0.0f,
            0.0f,
            0U,
            NULL,
            0U
        );
    }
}

static void pointer_axis(void *data, struct wl_pointer *ptr, uint32_t time, uint32_t axis, wl_fixed_t value) {
    (void)data;
    (void)ptr;
    (void)time;
    float delta = (float)burin_wl_fixed_to_double(value);
    float dx = (axis == 1U) ? delta : 0.0f;
    float dy = (axis == 0U) ? delta : 0.0f;
    if (g_callbacks.on_input) {
        g_callbacks.on_input(
            g_user_data,
            g_wl.pointer_surface_id ? g_wl.pointer_surface_id : 1U,
            BURIN_INPUT_SCROLL,
            g_wl.active_mods,
            g_wl.pointer_x,
            g_wl.pointer_y,
            dx,
            dy,
            0U,
            NULL,
            0U
        );
    }
}

static void pointer_frame(void *data, struct wl_pointer *ptr) { (void)data; (void)ptr; }
static void pointer_axis_source(void *data, struct wl_pointer *ptr, uint32_t src) { (void)data; (void)ptr; (void)src; }
static void pointer_axis_stop(void *data, struct wl_pointer *ptr, uint32_t t, uint32_t a) { (void)data; (void)ptr; (void)t; (void)a; }
static void pointer_axis_discrete(void *data, struct wl_pointer *ptr, uint32_t a, int32_t d) { (void)data; (void)ptr; (void)a; (void)d; }

static void (*g_pointer_listener[])(void) = {
    (void (*)(void))pointer_enter,
    (void (*)(void))pointer_leave,
    (void (*)(void))pointer_motion,
    (void (*)(void))pointer_button,
    (void (*)(void))pointer_axis,
    (void (*)(void))pointer_frame,
    (void (*)(void))pointer_axis_source,
    (void (*)(void))pointer_axis_stop,
    (void (*)(void))pointer_axis_discrete,
};

static void keyboard_keymap(void *data, struct wl_keyboard *kb, uint32_t fmt, int32_t fd, uint32_t sz) {
    (void)data;
    (void)kb;
    (void)fmt;
    (void)sz;
    if (fd >= 0) close(fd);
}

static void keyboard_enter(
    void               *data,
    struct wl_keyboard *kb,
    uint32_t            serial,
    struct wl_surface  *surface,
    struct wl_array    *keys
) {
    (void)data;
    (void)kb;
    (void)keys;
    g_wl.last_serial = serial;
    LinuxSurfaceSlot *slot = find_surface_by_wl(surface);
    if (slot) {
        g_wl.keyboard_surface_id = slot->surface_id;
        slot->is_focused = 1;
        burin_linux_apply_backdrop(
            slot->surface_id,
            slot->cfg.backdrop_material,
            slot->dark_mode,
            slot->cfg.solid_tint_abgr,
            0
        );
    }
}

static void keyboard_leave(void *data, struct wl_keyboard *kb, uint32_t serial, struct wl_surface *surface) {
    (void)data;
    (void)kb;
    g_wl.last_serial = serial;
    LinuxSurfaceSlot *slot = find_surface_by_wl(surface);
    if (slot) {
        slot->is_focused = 0;
        if (slot->cfg.light_dismiss) {
            burin_linux_show_surface_window(slot->surface_id, 0);
        }
        burin_linux_apply_backdrop(
            slot->surface_id,
            slot->cfg.backdrop_material,
            slot->dark_mode,
            slot->cfg.solid_tint_abgr,
            0
        );
    }
}

static void keyboard_key(
    void               *data,
    struct wl_keyboard *kb,
    uint32_t            serial,
    uint32_t            time,
    uint32_t            key,
    uint32_t            state
) {
    (void)data;
    (void)kb;
    (void)time;
    g_wl.last_serial = serial;
    if (state == 1U) {
        for (size_t i = 0; i < 16; ++i) {
            if (g_hotkeys[i].active &&
                g_hotkeys[i].keysym == key &&
                g_hotkeys[i].modifiers == (uint32_t)g_wl.active_mods)
            {
                if (g_callbacks.on_hotkey) {
                    g_callbacks.on_hotkey(g_user_data, g_hotkeys[i].id);
                }
            }
        }
    }
    if (g_callbacks.on_input) {
        g_callbacks.on_input(
            g_user_data,
            g_wl.keyboard_surface_id ? g_wl.keyboard_surface_id : 1U,
            (state == 1U) ? BURIN_INPUT_KEY_DOWN : BURIN_INPUT_KEY_UP,
            g_wl.active_mods,
            0.0f,
            0.0f,
            0.0f,
            0.0f,
            key,
            NULL,
            0U
        );
    }
}

static void keyboard_modifiers(
    void               *data,
    struct wl_keyboard *kb,
    uint32_t            serial,
    uint32_t            mods_depressed,
    uint32_t            mods_latched,
    uint32_t            mods_locked,
    uint32_t            group
) {
    (void)data;
    (void)kb;
    (void)mods_latched;
    (void)mods_locked;
    (void)group;
    g_wl.last_serial = serial;
    uint8_t m = 0;
    if (mods_depressed & (1U << 0)) m |= BURIN_MOD_SHIFT;
    if (mods_depressed & (1U << 2)) m |= BURIN_MOD_CTRL;
    if (mods_depressed & (1U << 3)) m |= BURIN_MOD_ALT;
    if (mods_depressed & (1U << 6)) m |= BURIN_MOD_SUPER;
    g_wl.active_mods = m;
}

static void keyboard_repeat_info(void *data, struct wl_keyboard *kb, int32_t rate, int32_t delay) {
    (void)data;
    (void)kb;
    (void)rate;
    (void)delay;
}

static void (*g_keyboard_listener[])(void) = {
    (void (*)(void))keyboard_keymap,
    (void (*)(void))keyboard_enter,
    (void (*)(void))keyboard_leave,
    (void (*)(void))keyboard_key,
    (void (*)(void))keyboard_modifiers,
    (void (*)(void))keyboard_repeat_info,
};

static void seat_capabilities(void *data, struct wl_seat *seat, uint32_t caps) {
    (void)data;
    if ((caps & WL_SEAT_CAPABILITY_POINTER) && !g_wl.pointer && g_wl_api.pointer_iface) {
        g_wl.pointer = (struct wl_pointer *)g_wl_api.proxy_marshal_flags(
            (struct wl_proxy *)seat,
            0U, /* WL_SEAT_GET_POINTER */
            g_wl_api.pointer_iface,
            g_wl_api.proxy_get_version((struct wl_proxy *)seat),
            0U,
            NULL
        );
        if (g_wl.pointer) {
            g_wl_api.proxy_add_listener((struct wl_proxy *)g_wl.pointer, g_pointer_listener, NULL);
        }
    }
    if ((caps & WL_SEAT_CAPABILITY_KEYBOARD) && !g_wl.keyboard && g_wl_api.keyboard_iface) {
        g_wl.keyboard = (struct wl_keyboard *)g_wl_api.proxy_marshal_flags(
            (struct wl_proxy *)seat,
            1U, /* WL_SEAT_GET_KEYBOARD */
            g_wl_api.keyboard_iface,
            g_wl_api.proxy_get_version((struct wl_proxy *)seat),
            0U,
            NULL
        );
        if (g_wl.keyboard) {
            g_wl_api.proxy_add_listener((struct wl_proxy *)g_wl.keyboard, g_keyboard_listener, NULL);
        }
    }
}

static void seat_name(void *data, struct wl_seat *seat, const char *name) {
    (void)data;
    (void)seat;
    (void)name;
}

static void (*g_seat_listener[])(void) = {
    (void (*)(void))seat_capabilities,
    (void (*)(void))seat_name,
};

static void data_source_target(void *data, struct wl_data_source *src, const char *mime) {
    (void)data;
    (void)src;
    (void)mime;
}

static void data_source_send(void *data, struct wl_data_source *src, const char *mime, int32_t fd) {
    (void)data;
    (void)src;
    (void)mime;
    if (fd >= 0) {
        if (g_clipboard_len > 0) {
            (void)write(fd, g_clipboard_utf8, g_clipboard_len);
        }
        close(fd);
    }
}

static void data_source_cancelled(void *data, struct wl_data_source *src) {
    (void)data;
    if (src == g_wl.data_src) g_wl.data_src = NULL;
    if (src && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)src);
    }
}

static void (*g_data_source_listener[])(void) = {
    (void (*)(void))data_source_target,
    (void (*)(void))data_source_send,
    (void (*)(void))data_source_cancelled,
};

static void registry_global(
    void               *data,
    struct wl_registry *reg,
    uint32_t            name,
    const char         *iface,
    uint32_t            version
) {
    WaylandRuntime *rt = (WaylandRuntime *)data;
    if (strcmp(iface, g_wl_api.compositor_iface->name) == 0) {
        uint32_t ver = version < 4U ? version : 4U;
        rt->compositor = (struct wl_compositor *)g_wl_api.proxy_marshal_flags(
            (struct wl_proxy *)reg, 0U, g_wl_api.compositor_iface, ver, 0U,
            name, g_wl_api.compositor_iface->name, ver, NULL
        );
    } else if (strcmp(iface, g_wl_api.shm_iface->name) == 0) {
        rt->shm = (struct wl_shm *)g_wl_api.proxy_marshal_flags(
            (struct wl_proxy *)reg, 0U, g_wl_api.shm_iface, 1U, 0U,
            name, g_wl_api.shm_iface->name, 1U, NULL
        );
    } else if (strcmp(iface, "xdg_wm_base") == 0) {
        rt->xdg_wm_base = (struct xdg_wm_base *)g_wl_api.proxy_marshal_flags(
            (struct wl_proxy *)reg, 0U, &g_xdg_wm_base_interface, 1U, 0U,
            name, g_xdg_wm_base_interface.name, 1U, NULL
        );
        if (rt->xdg_wm_base) {
            g_wl_api.proxy_add_listener((struct wl_proxy *)rt->xdg_wm_base, g_xdg_wm_base_listener, rt);
        }
    } else if (g_wl_api.seat_iface && strcmp(iface, g_wl_api.seat_iface->name) == 0) {
        uint32_t ver = version < 5U ? version : 5U;
        rt->seat = (struct wl_seat *)g_wl_api.proxy_marshal_flags(
            (struct wl_proxy *)reg, 0U, g_wl_api.seat_iface, ver, 0U,
            name, g_wl_api.seat_iface->name, ver, NULL
        );
        if (rt->seat) {
            g_wl_api.proxy_add_listener((struct wl_proxy *)rt->seat, g_seat_listener, rt);
        }
    } else if (g_wl_api.data_dev_mgr_iface && strcmp(iface, g_wl_api.data_dev_mgr_iface->name) == 0) {
        uint32_t ver = version < 3U ? version : 3U;
        rt->data_mgr = (struct wl_data_device_manager *)g_wl_api.proxy_marshal_flags(
            (struct wl_proxy *)reg, 0U, g_wl_api.data_dev_mgr_iface, ver, 0U,
            name, g_wl_api.data_dev_mgr_iface->name, ver, NULL
        );
    }
}

static void registry_global_remove(void *data, struct wl_registry *reg, uint32_t name) {
    (void)data;
    (void)reg;
    (void)name;
}

static void (*g_reg_listener[])(void) = {
    (void (*)(void))registry_global,
    (void (*)(void))registry_global_remove,
};

static int bind_slot_to_wayland(LinuxSurfaceSlot *slot) {
    if (!slot || !g_wl.display || !g_wl.compositor) return -1;
    if (slot->wl_surf) return 0;

    slot->wl_surf = (struct wl_surface *)g_wl_api.proxy_marshal_flags(
        (struct wl_proxy *)g_wl.compositor,
        0U, /* WL_COMPOSITOR_CREATE_SURFACE */
        g_wl_api.surface_iface,
        g_wl_api.proxy_get_version((struct wl_proxy *)g_wl.compositor),
        0U,
        NULL
    );
    if (!slot->wl_surf) return -1;

    if (g_wl.xdg_wm_base) {
        slot->xdg_surf = (struct xdg_surface *)g_wl_api.proxy_marshal_flags(
            (struct wl_proxy *)g_wl.xdg_wm_base,
            2U, /* XDG_WM_BASE_GET_XDG_SURFACE */
            &g_xdg_surface_interface,
            g_wl_api.proxy_get_version((struct wl_proxy *)g_wl.xdg_wm_base),
            0U,
            NULL,
            slot->wl_surf
        );
        if (slot->xdg_surf) {
            g_wl_api.proxy_add_listener((struct wl_proxy *)slot->xdg_surf, g_xdg_surface_listener, slot);
            slot->xdg_top = (struct xdg_toplevel *)g_wl_api.proxy_marshal_flags(
                (struct wl_proxy *)slot->xdg_surf,
                1U, /* XDG_SURFACE_GET_TOPLEVEL */
                &g_xdg_toplevel_interface,
                g_wl_api.proxy_get_version((struct wl_proxy *)slot->xdg_surf),
                0U,
                NULL
            );
            if (slot->xdg_top) {
                g_wl_api.proxy_add_listener((struct wl_proxy *)slot->xdg_top, g_xdg_toplevel_listener, slot);
                const char *title = slot->cfg.title_utf8 ? slot->cfg.title_utf8 : "Burin Wayland Host";
                g_wl_api.proxy_marshal_flags(
                    (struct wl_proxy *)slot->xdg_top,
                    2U, /* XDG_TOPLEVEL_SET_TITLE */
                    NULL,
                    g_wl_api.proxy_get_version((struct wl_proxy *)slot->xdg_top),
                    0U,
                    title
                );
            }
        }
    }
    /* Commit initial surface state to trigger xdg_surface.configure. */
    g_wl_api.proxy_marshal_flags(
        (struct wl_proxy *)slot->wl_surf,
        6U, /* WL_SURFACE_COMMIT */
        NULL,
        g_wl_api.proxy_get_version((struct wl_proxy *)slot->wl_surf),
        0U
    );
    return 0;
}

static int ensure_slot_shm_buffer(LinuxSurfaceSlot *slot) {
    if (!slot || !g_wl.shm || !g_wl_api.buffer_iface) return -1;
    uint32_t w = slot->width;
    uint32_t h = slot->height;
    if (w == 0 || h == 0 || w > BURIN_LINUX_MAX_FB_DIM || h > BURIN_LINUX_MAX_FB_DIM) return -1;
    size_t needed = (size_t)w * (size_t)h * 4U;
    if (slot->shm_data && slot->shm_bytes == needed && slot->wl_buf) return 0;

    if (slot->wl_buf) {
        g_wl_api.proxy_destroy((struct wl_proxy *)slot->wl_buf);
        slot->wl_buf = NULL;
    }
    if (slot->shm_pool) {
        g_wl_api.proxy_destroy((struct wl_proxy *)slot->shm_pool);
        slot->shm_pool = NULL;
    }
    if (slot->shm_data && slot->shm_bytes > 0) {
        munmap(slot->shm_data, slot->shm_bytes);
        slot->shm_data = NULL;
        slot->shm_bytes = 0;
    }
    if (slot->shm_fd >= 0) {
        close(slot->shm_fd);
        slot->shm_fd = -1;
    }

    char shm_name[64];
    snprintf(shm_name, sizeof(shm_name), "/burin-wl-%d-%u", (int)getpid(), slot->surface_id);
    int fd = shm_open(shm_name, O_CREAT | O_EXCL | O_RDWR, 0600);
    if (fd < 0) return -1;
    shm_unlink(shm_name);
    if (ftruncate(fd, (off_t)needed) != 0) {
        close(fd);
        return -1;
    }
    uint8_t *map = (uint8_t *)mmap(NULL, needed, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return -1;
    }
    memset(map, 0, needed);

    slot->shm_fd = fd;
    slot->shm_data = map;
    slot->shm_bytes = needed;
    slot->shm_pool = (struct wl_shm_pool *)g_wl_api.proxy_marshal_flags(
        (struct wl_proxy *)g_wl.shm,
        0U, /* WL_SHM_CREATE_POOL */
        g_wl_api.shm_pool_iface,
        g_wl_api.proxy_get_version((struct wl_proxy *)g_wl.shm),
        0U,
        NULL,
        fd,
        (int32_t)needed
    );
    if (!slot->shm_pool) return -1;

    slot->wl_buf = (struct wl_buffer *)g_wl_api.proxy_marshal_flags(
        (struct wl_proxy *)slot->shm_pool,
        0U, /* WL_SHM_POOL_CREATE_BUFFER */
        g_wl_api.buffer_iface,
        g_wl_api.proxy_get_version((struct wl_proxy *)slot->shm_pool),
        0U,
        NULL,
        0,
        (int32_t)w,
        (int32_t)h,
        (int32_t)(w * 4U),
        WL_SHM_FORMAT_ARGB8888
    );
    return slot->wl_buf ? 0 : -1;
}

static int render_slot_pixels(LinuxSurfaceSlot *slot, uint8_t *bgra) {
    uint32_t w = slot->width;
    uint32_t h = slot->height;
    if (w == 0 || h == 0 || w > BURIN_LINUX_MAX_FB_DIM || h > BURIN_LINUX_MAX_FB_DIM) {
        return BURIN_LINUX_ERR_INVALID_ARG;
    }
    if (g_callbacks.on_frame) {
        g_callbacks.on_frame(
            g_user_data,
            slot->surface_id,
            bgra,
            w,
            h,
            slot->scale_factor,
            slot->is_focused,
            burin_linux_is_low_power_mode_active()
        );
        return BURIN_LINUX_OK;
    }
    BurinHandle *kernel = burin_kernel_create(w, h);
    if (!kernel) return BURIN_LINUX_ERR_BACKEND;
    burin_kernel_step(kernel, 16666666ULL);
    uint64_t hash = burin_kernel_rasterize_bgra_premul(kernel, bgra, w, h, slot->scale_factor);
    burin_kernel_destroy(kernel);
    if (hash == 0) return BURIN_LINUX_ERR_BACKEND;
    fprintf(stdout, "burin-linux-host: rendered frame hash=0x%016llx\n", (unsigned long long)hash);
    return BURIN_LINUX_OK;
}

static int render_and_present_wayland_slot(LinuxSurfaceSlot *slot) {
    if (!slot || !slot->alive || !slot->wl_surf) return -1;
    if (!slot->visible) {
        g_wl_api.proxy_marshal_flags(
            (struct wl_proxy *)slot->wl_surf,
            1U, /* WL_SURFACE_ATTACH */
            NULL,
            g_wl_api.proxy_get_version((struct wl_proxy *)slot->wl_surf),
            0U,
            NULL, 0, 0
        );
        g_wl_api.proxy_marshal_flags(
            (struct wl_proxy *)slot->wl_surf,
            6U, /* WL_SURFACE_COMMIT */
            NULL,
            g_wl_api.proxy_get_version((struct wl_proxy *)slot->wl_surf),
            0U
        );
        return 0;
    }
    if (ensure_slot_shm_buffer(slot) != 0) return -1;
    int rc = render_slot_pixels(slot, slot->shm_data);
    if (rc != BURIN_LINUX_OK) return rc;

    g_wl_api.proxy_marshal_flags(
        (struct wl_proxy *)slot->wl_surf,
        1U, /* WL_SURFACE_ATTACH */
        NULL,
        g_wl_api.proxy_get_version((struct wl_proxy *)slot->wl_surf),
        0U,
        slot->wl_buf, 0, 0
    );
    g_wl_api.proxy_marshal_flags(
        (struct wl_proxy *)slot->wl_surf,
        2U, /* WL_SURFACE_DAMAGE */
        NULL,
        g_wl_api.proxy_get_version((struct wl_proxy *)slot->wl_surf),
        0U,
        0, 0, (int32_t)slot->width, (int32_t)slot->height
    );
    g_wl_api.proxy_marshal_flags(
        (struct wl_proxy *)slot->wl_surf,
        6U, /* WL_SURFACE_COMMIT */
        NULL,
        g_wl_api.proxy_get_version((struct wl_proxy *)slot->wl_surf),
        0U
    );
    return 0;
}

int burin_linux_create_surface_window(uint32_t surface_id, const BurinDesktopSurfaceConfig *cfg) {
    if (!cfg || surface_id == 0) return BURIN_LINUX_ERR_INVALID_ARG;
    uint32_t w = cfg->width ? cfg->width : 960U;
    uint32_t h = cfg->height ? cfg->height : 540U;
    if (w > BURIN_LINUX_MAX_FB_DIM || h > BURIN_LINUX_MAX_FB_DIM) {
        return BURIN_LINUX_ERR_INVALID_ARG;
    }
    LinuxSurfaceSlot *slot = alloc_surface(surface_id);
    if (!slot) return BURIN_LINUX_ERR_CAPACITY;
    slot->cfg = *cfg;
    slot->width = w;
    slot->height = h;
    slot->visible = 1;
    slot->is_focused = 1;
    burin_linux_apply_backdrop(
        surface_id,
        cfg->backdrop_material,
        cfg->dark_mode,
        cfg->solid_tint_abgr,
        0
    );
    if (g_wl.display && g_wl.compositor) {
        if (bind_slot_to_wayland(slot) != 0) {
            burin_linux_destroy_surface_window(surface_id);
            return BURIN_LINUX_ERR_BACKEND;
        }
    }
    return BURIN_LINUX_OK;
}

int burin_linux_show_surface_window(uint32_t surface_id, int show) {
    LinuxSurfaceSlot *slot = find_surface(surface_id);
    if (!slot) return BURIN_LINUX_ERR_INVALID_ARG;
    slot->visible = show ? 1 : 0;
    if (slot->wl_surf && slot->configured) {
        (void)render_and_present_wayland_slot(slot);
    }
    return BURIN_LINUX_OK;
}

int burin_linux_destroy_surface_window(uint32_t surface_id) {
    LinuxSurfaceSlot *slot = find_surface(surface_id);
    if (!slot) return BURIN_LINUX_ERR_INVALID_ARG;
    release_surface_wayland_resources(slot);
    memset(slot, 0, sizeof(*slot));
    slot->shm_fd = -1;
    return BURIN_LINUX_OK;
}

/* StatusNotifierItem requires an active D-Bus org.kde.StatusNotifierWatcher bridge;
 * returns BURIN_LINUX_ERR_UNSUPPORTED (-3) when not connected to a StatusNotifier bus. */
int burin_linux_status_item_init(const char *app_id_utf8, const char *tooltip_utf8) {
    (void)tooltip_utf8;
    if (!app_id_utf8 || app_id_utf8[0] == '\0') return BURIN_LINUX_ERR_INVALID_ARG;
    return BURIN_LINUX_ERR_UNSUPPORTED;
}

int burin_linux_status_item_set_menu(const BurinStatusMenuItem *items, size_t item_count) {
    if (item_count > 0 && !items) return -2;
    return BURIN_LINUX_ERR_UNSUPPORTED;
}

void burin_linux_status_item_destroy(void) {}

int burin_linux_register_hotkey(int32_t id, uint32_t modifiers, uint32_t keysym) {
    for (size_t i = 0; i < 16; ++i) {
        if (g_hotkeys[i].active && g_hotkeys[i].id == id) {
            g_hotkeys[i].modifiers = modifiers;
            g_hotkeys[i].keysym = keysym;
            return BURIN_LINUX_OK;
        }
    }
    for (size_t i = 0; i < 16; ++i) {
        if (!g_hotkeys[i].active) {
            g_hotkeys[i].active = 1;
            g_hotkeys[i].id = id;
            g_hotkeys[i].modifiers = modifiers;
            g_hotkeys[i].keysym = keysym;
            return BURIN_LINUX_OK;
        }
    }
    return BURIN_LINUX_ERR_CAPACITY;
}

int burin_linux_unregister_hotkey(int32_t id) {
    int found = 0;
    for (size_t i = 0; i < 16; ++i) {
        if (g_hotkeys[i].active && g_hotkeys[i].id == id) {
            g_hotkeys[i].active = 0;
            found = 1;
        }
    }
    return found ? BURIN_LINUX_OK : BURIN_LINUX_ERR_INVALID_ARG;
}

int burin_linux_set_clipboard_utf8(const uint8_t *utf8, size_t utf8_len) {
    if (!utf8 && utf8_len > 0) return BURIN_LINUX_ERR_INVALID_ARG;
    size_t safe_len = utf8 ? utf8_safe_prefix_len(utf8, utf8_len, sizeof(g_clipboard_utf8)) : 0;
    if (safe_len > 0) memcpy(g_clipboard_utf8, utf8, safe_len);
    g_clipboard_len = safe_len;

    if (g_wl.display && g_wl.data_mgr && g_wl.data_dev && g_wl_api.data_src_iface) {
        if (g_wl.data_src) {
            g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.data_src);
            g_wl.data_src = NULL;
        }
        g_wl.data_src = (struct wl_data_source *)g_wl_api.proxy_marshal_flags(
            (struct wl_proxy *)g_wl.data_mgr,
            0U, /* WL_DATA_DEVICE_MANAGER_CREATE_DATA_SOURCE */
            g_wl_api.data_src_iface,
            g_wl_api.proxy_get_version((struct wl_proxy *)g_wl.data_mgr),
            0U,
            NULL
        );
        if (g_wl.data_src) {
            g_wl_api.proxy_add_listener((struct wl_proxy *)g_wl.data_src, g_data_source_listener, NULL);
            g_wl_api.proxy_marshal_flags(
                (struct wl_proxy *)g_wl.data_src,
                0U, /* WL_DATA_SOURCE_OFFER */
                NULL,
                g_wl_api.proxy_get_version((struct wl_proxy *)g_wl.data_src),
                0U,
                "text/plain;charset=utf-8"
            );
            g_wl_api.proxy_marshal_flags(
                (struct wl_proxy *)g_wl.data_dev,
                1U, /* WL_DATA_DEVICE_SET_SELECTION */
                NULL,
                g_wl_api.proxy_get_version((struct wl_proxy *)g_wl.data_dev),
                0U,
                g_wl.data_src,
                g_wl.last_serial
            );
        }
    }
    return BURIN_LINUX_OK;
}

size_t burin_linux_get_clipboard_utf8(uint8_t *out_utf8, size_t out_cap) {
    if (!out_utf8 || out_cap == 0 || g_clipboard_len == 0) return 0;
    size_t n = utf8_safe_prefix_len(g_clipboard_utf8, g_clipboard_len, out_cap);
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
    if (!atlas) return BURIN_LINUX_ERR_INVALID_ARG;
    static const char *const k_candidates[] = {
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        "/usr/share/fonts/TTF/DejaVuSans.ttf",
        "/usr/share/fonts/liberation-sans/LiberationSans-Regular.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf"
    };
    for (size_t i = 0; i < sizeof(k_candidates) / sizeof(k_candidates[0]); ++i) {
        if (load_ttf_file_slot(atlas, BURIN_FONT_REGULAR, k_candidates[i]) == 0) {
            return BURIN_LINUX_OK;
        }
    }
    return -2;
}

static void teardown_wayland_runtime(void) {
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (g_surfaces[i].alive) {
            release_surface_wayland_resources(&g_surfaces[i]);
        }
    }
    if (g_wl.data_src && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.data_src);
    }
    if (g_wl.data_dev && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.data_dev);
    }
    if (g_wl.data_mgr && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.data_mgr);
    }
    if (g_wl.pointer && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.pointer);
    }
    if (g_wl.keyboard && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.keyboard);
    }
    if (g_wl.seat && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.seat);
    }
    if (g_wl.xdg_wm_base && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.xdg_wm_base);
    }
    if (g_wl.shm && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.shm);
    }
    if (g_wl.compositor && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.compositor);
    }
    if (g_wl.registry && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.registry);
    }
    if (g_wl.display && g_wl_api.display_disconnect) {
        g_wl_api.display_disconnect(g_wl.display);
    }
    memset(&g_wl, 0, sizeof(g_wl));
}

int burin_linux_host_run(
    const BurinDesktopSurfaceConfig *cfg,
    const BurinDesktopHostCallbacks *cb
) {
    if (cb) {
        g_callbacks = *cb;
    } else {
        memset(&g_callbacks, 0, sizeof(g_callbacks));
    }
    g_user_data = cfg ? cfg->user_data : NULL;

    BurinDesktopSurfaceConfig default_cfg;
    memset(&default_cfg, 0, sizeof(default_cfg));
    default_cfg.title_utf8 = "Burin Wayland Host";
    default_cfg.width = 960;
    default_cfg.height = 540;
    default_cfg.backdrop_material = BURIN_MATERIAL_LINUX_XDG_BLUR;
    default_cfg.dark_mode = 1;

    const BurinDesktopSurfaceConfig *active = cfg ? cfg : &default_cfg;
    uint32_t w = active->width ? active->width : 960U;
    uint32_t h = active->height ? active->height : 540U;

    if (w > BURIN_LINUX_MAX_FB_DIM || h > BURIN_LINUX_MAX_FB_DIM) {
        memset(&g_callbacks, 0, sizeof(g_callbacks));
        g_user_data = NULL;
        return BURIN_LINUX_ERR_INVALID_ARG;
    }

    size_t pixel_count = (size_t)w * (size_t)h;
    if (w != 0 && pixel_count / (size_t)w != (size_t)h) {
        memset(&g_callbacks, 0, sizeof(g_callbacks));
        g_user_data = NULL;
        return BURIN_LINUX_ERR_INVALID_ARG;
    }
    if (pixel_count > SIZE_MAX / 4U) {
        memset(&g_callbacks, 0, sizeof(g_callbacks));
        g_user_data = NULL;
        return BURIN_LINUX_ERR_INVALID_ARG;
    }

    int created_primary = 0;
    if (!find_surface(1U)) {
        int crc = burin_linux_create_surface_window(1U, active);
        if (crc != BURIN_LINUX_OK) {
            memset(&g_callbacks, 0, sizeof(g_callbacks));
            g_user_data = NULL;
            return crc;
        }
        created_primary = 1;
    } else {
        LinuxSurfaceSlot *s1 = find_surface(1U);
        s1->cfg = *active;
        s1->width = w;
        s1->height = h;
    }

    /* 1. Try connecting to a live Wayland compositor via libwayland-client.so.0. */
    if (ensure_wayland_api() == 0) {
        g_wl.display = g_wl_api.display_connect(NULL);
    }

    if (g_wl.display) {
        g_wl.running = 1;
        g_wl.registry = (struct wl_registry *)g_wl_api.proxy_marshal_flags(
            (struct wl_proxy *)g_wl.display,
            1U, /* WL_DISPLAY_GET_REGISTRY */
            g_wl_api.registry_iface,
            g_wl_api.proxy_get_version((struct wl_proxy *)g_wl.display),
            0U,
            NULL
        );
        if (g_wl.registry) {
            g_wl_api.proxy_add_listener((struct wl_proxy *)g_wl.registry, g_reg_listener, &g_wl);
            g_wl_api.display_roundtrip(g_wl.display);
        }

        if (g_wl.data_mgr && g_wl.seat && g_wl_api.data_dev_iface) {
            g_wl.data_dev = (struct wl_data_device *)g_wl_api.proxy_marshal_flags(
                (struct wl_proxy *)g_wl.data_mgr,
                1U, /* WL_DATA_DEVICE_MANAGER_GET_DATA_DEVICE */
                g_wl_api.data_dev_iface,
                g_wl_api.proxy_get_version((struct wl_proxy *)g_wl.data_mgr),
                0U,
                NULL,
                g_wl.seat
            );
        }

        if (!g_wl.compositor || !g_wl.shm) {
            teardown_wayland_runtime();
            if (created_primary) burin_linux_destroy_surface_window(1U);
            memset(&g_callbacks, 0, sizeof(g_callbacks));
            g_user_data = NULL;
            return BURIN_LINUX_ERR_BACKEND;
        }

        for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
            if (g_surfaces[i].alive) {
                if (bind_slot_to_wayland(&g_surfaces[i]) != 0) {
                    teardown_wayland_runtime();
                    if (created_primary) burin_linux_destroy_surface_window(1U);
                    memset(&g_callbacks, 0, sizeof(g_callbacks));
                    g_user_data = NULL;
                    return BURIN_LINUX_ERR_BACKEND;
                }
            }
        }
        g_wl_api.display_roundtrip(g_wl.display);

        /* If no xdg_wm_base is advertised by a minimal compositor, present one frame directly. */
        if (!g_wl.xdg_wm_base) {
            LinuxSurfaceSlot *s1 = find_surface(1U);
            int rc = s1 ? render_and_present_wayland_slot(s1) : BURIN_LINUX_ERR_BACKEND;
            g_wl_api.display_roundtrip(g_wl.display);
            teardown_wayland_runtime();
            if (created_primary) burin_linux_destroy_surface_window(1U);
            memset(&g_callbacks, 0, sizeof(g_callbacks));
            g_user_data = NULL;
            return rc;
        }

        while (g_wl.running && any_surface_alive()) {
            if (g_wl_api.display_dispatch(g_wl.display) == -1) break;
        }

        teardown_wayland_runtime();
        if (created_primary) burin_linux_destroy_surface_window(1U);
        memset(&g_callbacks, 0, sizeof(g_callbacks));
        g_user_data = NULL;
        return BURIN_LINUX_OK;
    }

    /* 2. Headless fallback when no Wayland compositor is running. */
    uint8_t *bgra = (uint8_t *)calloc(pixel_count, 4U);
    if (!bgra) {
        if (created_primary) burin_linux_destroy_surface_window(1U);
        memset(&g_callbacks, 0, sizeof(g_callbacks));
        g_user_data = NULL;
        return BURIN_LINUX_ERR_CAPACITY;
    }

    LinuxSurfaceSlot *s1 = find_surface(1U);
    int rc = s1 ? render_slot_pixels(s1, bgra) : BURIN_LINUX_ERR_BACKEND;

    free(bgra);
    if (created_primary) burin_linux_destroy_surface_window(1U);
    memset(&g_callbacks, 0, sizeof(g_callbacks));
    g_user_data = NULL;
    return rc;
}

#ifndef BURIN_LINUX_HOST_NO_MAIN
int main(void) {
    return burin_linux_host_run(NULL, NULL);
}
#endif
