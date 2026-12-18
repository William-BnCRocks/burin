// Embeddable Linux Wayland/XDG desktop host runtime for Burin linking `zig-out/lib/libburin.a`.
// Connects to `libwayland-client` (`wl_display_connect`, `wl_compositor`, `wl_shm`, `xdg_wm_base`,
// `xdg_surface`, `xdg_toplevel`, `wl_seat`, `wl_pointer`, `wl_keyboard`, `wl_data_device_manager`),
// and falls back to a deterministic single-frame verification pass when no Wayland compositor is running.
//
// Build on Linux:
//   zig build -Doptimize=ReleaseFast
//   cc -O2 -Iinclude -Ihosts/linux hosts/linux/burin_wayland.c zig-out/lib/libburin.a -ldl -lm -o burin-wayland

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#ifdef __linux__
#include <sys/syscall.h>
#endif
#include <time.h>
#include <unistd.h>
#include "burin_linux_host.h"
#include "../burin_desktop_image_atlas.h"

#ifndef MFD_CLOEXEC
#define MFD_CLOEXEC 0x0001U
#endif
#define BURIN_LINUX_CLIPBOARD_MAX_BYTES        4096U
#define BURIN_LINUX_CLIPBOARD_READ_DEADLINE_MS 250ULL
#define BURIN_LINUX_CLIPBOARD_MAX_READS_PER_STEP 32U
#define BURIN_LINUX_SHM_OPEN_MAX_RETRIES       16U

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
typedef int (*pfn_wl_display_dispatch_pending)(struct wl_display *);
typedef int (*pfn_wl_display_get_fd)(struct wl_display *);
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
    pfn_wl_display_dispatch_pending display_dispatch_pending;
    pfn_wl_display_get_fd          display_get_fd;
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
    const struct wl_interface     *data_offer_iface;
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
    g_wl_api.display_dispatch         = (pfn_wl_display_dispatch)dlsym(lib, "wl_display_dispatch");
    g_wl_api.display_dispatch_pending = (pfn_wl_display_dispatch_pending)dlsym(lib, "wl_display_dispatch_pending");
    g_wl_api.display_get_fd           = (pfn_wl_display_get_fd)dlsym(lib, "wl_display_get_fd");
    g_wl_api.display_flush            = (pfn_wl_display_flush)dlsym(lib, "wl_display_flush");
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
    g_wl_api.data_offer_iface    = (const struct wl_interface *)dlsym(lib, "wl_data_offer_interface");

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

/* Optional libxkbcommon dynamic loader for compositor XKB keymaps. */
struct xkb_context;
struct xkb_keymap;
struct xkb_state;
typedef struct xkb_context *(*pfn_xkb_context_new)(int);
typedef void (*pfn_xkb_context_unref)(struct xkb_context *);
typedef struct xkb_keymap *(*pfn_xkb_keymap_new_from_buffer)(struct xkb_context *, const char *, size_t, int, int);
typedef void (*pfn_xkb_keymap_unref)(struct xkb_keymap *);
typedef struct xkb_state *(*pfn_xkb_state_new)(struct xkb_keymap *);
typedef void (*pfn_xkb_state_unref)(struct xkb_state *);
typedef int (*pfn_xkb_state_update_mask)(struct xkb_state *, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t);
typedef uint32_t (*pfn_xkb_state_key_get_one_sym)(struct xkb_state *, uint32_t);
typedef int (*pfn_xkb_state_key_get_utf8)(struct xkb_state *, uint32_t, char *, size_t);

typedef struct {
    void                          *lib;
    int                            loaded;
    pfn_xkb_context_new            context_new;
    pfn_xkb_context_unref          context_unref;
    pfn_xkb_keymap_new_from_buffer keymap_new_from_buffer;
    pfn_xkb_keymap_unref           keymap_unref;
    pfn_xkb_state_new              state_new;
    pfn_xkb_state_unref            state_unref;
    pfn_xkb_state_update_mask      state_update_mask;
    pfn_xkb_state_key_get_one_sym  state_key_get_one_sym;
    pfn_xkb_state_key_get_utf8     state_key_get_utf8;
} XkbApi;

static XkbApi g_xkb_api;

static int ensure_xkb_api(void) {
    if (g_xkb_api.loaded) return g_xkb_api.lib != NULL ? 0 : -1;
    g_xkb_api.loaded = 1;
    void *lib = dlopen("libxkbcommon.so.0", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) lib = dlopen("libxkbcommon.so", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) return -1;
    g_xkb_api.context_new            = (pfn_xkb_context_new)dlsym(lib, "xkb_context_new");
    g_xkb_api.context_unref          = (pfn_xkb_context_unref)dlsym(lib, "xkb_context_unref");
    g_xkb_api.keymap_new_from_buffer = (pfn_xkb_keymap_new_from_buffer)dlsym(lib, "xkb_keymap_new_from_buffer");
    g_xkb_api.keymap_unref           = (pfn_xkb_keymap_unref)dlsym(lib, "xkb_keymap_unref");
    g_xkb_api.state_new              = (pfn_xkb_state_new)dlsym(lib, "xkb_state_new");
    g_xkb_api.state_unref            = (pfn_xkb_state_unref)dlsym(lib, "xkb_state_unref");
    g_xkb_api.state_update_mask      = (pfn_xkb_state_update_mask)dlsym(lib, "xkb_state_update_mask");
    g_xkb_api.state_key_get_one_sym  = (pfn_xkb_state_key_get_one_sym)dlsym(lib, "xkb_state_key_get_one_sym");
    g_xkb_api.state_key_get_utf8     = (pfn_xkb_state_key_get_utf8)dlsym(lib, "xkb_state_key_get_utf8");
    if (!g_xkb_api.context_new || !g_xkb_api.context_unref ||
        !g_xkb_api.keymap_new_from_buffer || !g_xkb_api.keymap_unref ||
        !g_xkb_api.state_new || !g_xkb_api.state_unref ||
        !g_xkb_api.state_update_mask || !g_xkb_api.state_key_get_one_sym ||
        !g_xkb_api.state_key_get_utf8)
    {
        dlclose(lib);
        memset(&g_xkb_api, 0, sizeof(g_xkb_api));
        g_xkb_api.loaded = 1;
        return -1;
    }
    g_xkb_api.lib = lib;
    return 0;
}

typedef struct {
    int                       alive;
    int                       visible;
    int                       light_dismissed;
    int                       is_focused;
    int                       dark_mode;
    int                       using_solid_fallback;
    int                       force_solid_fallback;
    int                       configured;
    int                       needs_redraw;
    uint32_t                  surface_id;
    uint32_t                  width;
    uint32_t                  height;
    uint32_t                  buf_w;
    uint32_t                  buf_h;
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
    BurinDesktopImageBinding  image_atlas;
    BurinDesktopScene         scene;
    pthread_t                 owner;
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
    struct wl_data_offer          *selection_offer;
    struct wl_data_offer          *pending_offer;
    int                            pending_offer_has_utf8;
    int                            pending_offer_has_text;
    int                            selection_offer_has_utf8;
    int                            selection_offer_has_text;
    struct xkb_context            *xkb_ctx;
    struct xkb_keymap             *xkb_keymap;
    struct xkb_state              *xkb_state;
    uint32_t                       pointer_surface_id;
    uint32_t                       keyboard_surface_id;
    uint32_t                       last_serial;
    float                          pointer_x;
    float                          pointer_y;
    uint8_t                        active_mods;
    int                            running;
    struct {
        int      fd;
        int      active;
        uint64_t deadline_ms;
        size_t   len;
        uint8_t  buf[BURIN_LINUX_CLIPBOARD_MAX_BYTES];
    } clip_read;
} WaylandRuntime;

typedef enum {
    CLIPBOARD_READ_IDLE     = 0,
    CLIPBOARD_READ_PENDING  = 1,
    CLIPBOARD_READ_COMPLETE = 2,
    CLIPBOARD_READ_TIMEOUT  = 3,
    CLIPBOARD_READ_ERROR    = 4
} ClipboardReadStatus;

static LinuxSurfaceSlot          g_surfaces[BURIN_DESKTOP_MAX_SURFACES];
static LinuxHotkeySlot           g_hotkeys[16];
static BurinDesktopHostCallbacks g_callbacks;
static void                     *g_user_data = NULL;
static WaylandRuntime            g_wl;

static uint8_t g_clipboard_utf8[BURIN_LINUX_CLIPBOARD_MAX_BYTES];
static size_t  g_clipboard_len = 0;
static uint8_t g_ime_preedit_utf8[256];
static size_t  g_ime_preedit_len = 0;

/* Returns the largest prefix of `buf[0..len]` <= `max_bytes` that ends on a UTF-8 codepoint boundary. */
static size_t utf8_safe_prefix_len(const uint8_t *buf, size_t len, size_t max_bytes) {
    size_t limit = len < max_bytes ? len : max_bytes;
    if (!buf || limit == 0) return 0;
    size_t pos = limit - 1;
    size_t cont = 0;
    while (pos > 0 && cont < 3 && ((buf[pos] & 0xC0U) == 0x80U)) {
        pos -= 1;
        cont += 1;
    }
    uint8_t lead = buf[pos];
    if ((lead & 0xC0U) == 0x80U) {
        return pos;
    }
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
        return pos;
    }
    if (pos + seq_len > limit) return pos;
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

static void destroy_wayland_proxy_with_request(struct wl_proxy *proxy, uint32_t opcode) {
    if (!proxy) return;
    if (g_wl.display && g_wl_api.proxy_marshal_flags && g_wl_api.proxy_get_version) {
        g_wl_api.proxy_marshal_flags(
            proxy,
            opcode,
            NULL,
            g_wl_api.proxy_get_version(proxy),
            WL_MARSHAL_FLAG_DESTROY
        );
    } else if (g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy(proxy);
    }
}

static void release_wayland_proxy_if_ver(struct wl_proxy *proxy, uint32_t release_opcode, uint32_t min_ver) {
    if (!proxy) return;
    if (g_wl.display && g_wl_api.proxy_marshal_flags && g_wl_api.proxy_get_version &&
        g_wl_api.proxy_get_version(proxy) >= min_ver)
    {
        g_wl_api.proxy_marshal_flags(
            proxy,
            release_opcode,
            NULL,
            g_wl_api.proxy_get_version(proxy),
            WL_MARSHAL_FLAG_DESTROY
        );
    } else if (g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy(proxy);
    }
}

static void mark_surface_dirty_by_id(uint32_t surface_id) {
    LinuxSurfaceSlot *slot = find_surface(surface_id ? surface_id : 1U);
    if (slot && slot->alive) {
        slot->needs_redraw = 1;
    }
}

static void mark_all_surfaces_dirty(void) {
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (g_surfaces[i].alive) {
            g_surfaces[i].needs_redraw = 1;
        }
    }
}

static void release_surface_wayland_resources(LinuxSurfaceSlot *slot) {
    if (!slot) return;
    /* Destroy XDG role and wl_surface in protocol dependency order before freeing buffers/pools. */
    if (slot->xdg_top) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)slot->xdg_top, 0U); /* XDG_TOPLEVEL_DESTROY */
        slot->xdg_top = NULL;
    }
    if (slot->xdg_surf) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)slot->xdg_surf, 0U); /* XDG_SURFACE_DESTROY */
        slot->xdg_surf = NULL;
    }
    if (slot->wl_surf) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)slot->wl_surf, 0U); /* WL_SURFACE_DESTROY */
        slot->wl_surf = NULL;
    }
    if (slot->wl_buf) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)slot->wl_buf, 0U); /* WL_BUFFER_DESTROY */
        slot->wl_buf = NULL;
    }
    if (slot->shm_pool) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)slot->shm_pool, 1U); /* WL_SHM_POOL_DESTROY */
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
    slot->buf_w = 0;
    slot->buf_h = 0;
    slot->configured = 0;
    slot->needs_redraw = 0;
}

static LinuxSurfaceSlot *alloc_surface(uint32_t surface_id) {
    LinuxSurfaceSlot *existing = find_surface(surface_id);
    if (existing) {
        release_surface_wayland_resources(existing);
        free(existing->scene.items);
        memset(existing, 0, sizeof(*existing));
        existing->owner = pthread_self();
        existing->alive = 1;
        existing->surface_id = surface_id;
        existing->scale_factor = 1.0f;
        existing->shm_fd = -1;
        return existing;
    }
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (!g_surfaces[i].alive) {
            memset(&g_surfaces[i], 0, sizeof(g_surfaces[i]));
            g_surfaces[i].owner = pthread_self();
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
    slot->cfg.dark_mode = slot->dark_mode;
    slot->needs_redraw = 1;
}

void burin_linux_apply_backdrop(
    uint32_t              surface_id,
    BurinBackdropMaterial material,
    int                   dark_mode,
    uint32_t              solid_tint_abgr,
    int                   force_solid_fallback
) {
    LinuxSurfaceSlot *slot = find_surface(surface_id);
    if (!slot) return;
    slot->cfg.backdrop_material = material;
    slot->cfg.dark_mode = dark_mode ? 1 : 0;
    slot->cfg.solid_tint_abgr = solid_tint_abgr;
    slot->force_solid_fallback = force_solid_fallback ? 1 : 0;
    int low_power = burin_linux_is_low_power_mode_active();
    int use_solid = (slot->force_solid_fallback != 0) || low_power || !slot->is_focused ||
                    (material == BURIN_MATERIAL_SOLID_SURFACE);
    slot->dark_mode = dark_mode ? 1 : 0;
    slot->using_solid_fallback = use_solid;
    slot->needs_redraw = 1;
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
        slot->needs_redraw = 1;
        if (render_and_present_wayland_slot(slot) == 0) {
            slot->needs_redraw = 0;
        }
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
        slot->needs_redraw = 1;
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
    mark_surface_dirty_by_id(g_wl.pointer_surface_id);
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
    uint32_t sid = g_wl.pointer_surface_id ? g_wl.pointer_surface_id : 1U;
    if (g_callbacks.on_input) {
        g_callbacks.on_input(
            g_user_data,
            sid,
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
    mark_surface_dirty_by_id(sid);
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
    uint32_t sid = g_wl.pointer_surface_id ? g_wl.pointer_surface_id : 1U;
    if (g_callbacks.on_input) {
        g_callbacks.on_input(
            g_user_data,
            sid,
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
    mark_surface_dirty_by_id(sid);
}

static void pointer_axis(void *data, struct wl_pointer *ptr, uint32_t time, uint32_t axis, wl_fixed_t value) {
    (void)data;
    (void)ptr;
    (void)time;
    float delta = (float)burin_wl_fixed_to_double(value);
    float dx = (axis == 1U) ? delta : 0.0f;
    float dy = (axis == 0U) ? delta : 0.0f;
    uint32_t sid = g_wl.pointer_surface_id ? g_wl.pointer_surface_id : 1U;
    if (g_callbacks.on_input) {
        g_callbacks.on_input(
            g_user_data,
            sid,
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
    mark_surface_dirty_by_id(sid);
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

/* Built-in fallback evdev keycode -> XKB keysym & ASCII translation table when libxkbcommon is unavailable. */
static void translate_evdev_fallback(
    uint32_t  evdev_key,
    uint8_t   mods,
    uint32_t *out_keysym,
    uint8_t  *out_utf8,
    uint8_t  *out_utf8_len
) {
    static const char k_unshifted[128] = {
        /*  0.. 7 */ 0,    0,   '1',  '2',  '3',  '4',  '5',  '6',
        /*  8..15 */ '7',  '8', '9',  '0',  '-',  '=',   0,    0,
        /* 16..23 */ 'q',  'w', 'e',  'r',  't',  'y',  'u',  'i',
        /* 24..31 */ 'o',  'p', '[',  ']',   0,    0,   'a',  's',
        /* 32..39 */ 'd',  'f', 'g',  'h',  'j',  'k',  'l',  ';',
        /* 40..47 */ 0x27, '`', 0,  0x5c, 'z',  'x',  'c',  'v',
        /* 48..55 */ 'b',  'n', 'm',  ',',  '.',  '/',   0,   '*',
        /* 56..63 */  0,   ' ',  0,    0,    0,    0,    0,    0
    };
    static const char k_shifted[128] = {
        /*  0.. 7 */ 0,    0,   '!',  '@',  '#',  '$',  '%',  '^',
        /*  8..15 */ '&',  '*', '(',  ')',  '_',  '+',   0,    0,
        /* 16..23 */ 'Q',  'W', 'E',  'R',  'T',  'Y',  'U',  'I',
        /* 24..31 */ 'O',  'P', '{',  '}',   0,    0,   'A',  'S',
        /* 32..39 */ 'D',  'F', 'G',  'H',  'J',  'K',  'L',  ':',
        /* 40..47 */ '"',  '~',  0,   '|',  'Z',  'X',  'C',  'V',
        /* 48..55 */ 'B',  'N', 'M',  '<',  '>',  '?',   0,   '*',
        /* 56..63 */  0,   ' ',  0,    0,    0,    0,    0,    0
    };

    *out_utf8_len = 0;
    *out_keysym = 0U;

    if (evdev_key < 64U) {
        char ch = (mods & BURIN_MOD_SHIFT) ? k_shifted[evdev_key] : k_unshifted[evdev_key];
        if (ch != 0) {
            *out_keysym = (uint32_t)(uint8_t)ch;
            out_utf8[0] = (uint8_t)ch;
            *out_utf8_len = 1U;
            return;
        }
    }

    switch (evdev_key) {
        case 1U:   *out_keysym = 0xff1bU; break; /* XKB_KEY_Escape */
        case 14U:  *out_keysym = 0xff08U; break; /* XKB_KEY_BackSpace */
        case 15U:  *out_keysym = 0xff09U; break; /* XKB_KEY_Tab */
        case 28U:  *out_keysym = 0xff0dU; break; /* XKB_KEY_Return */
        case 59U: case 60U: case 61U: case 62U: case 63U:
        case 64U: case 65U: case 66U: case 67U: case 68U:
            *out_keysym = 0xffbeU + (evdev_key - 59U); /* XKB_KEY_F1..F10 */
            break;
        case 87U:  *out_keysym = 0xffc8U; break; /* XKB_KEY_F11 */
        case 88U:  *out_keysym = 0xffc9U; break; /* XKB_KEY_F12 */
        case 102U: *out_keysym = 0xff50U; break; /* XKB_KEY_Home */
        case 103U: *out_keysym = 0xff52U; break; /* XKB_KEY_Up */
        case 104U: *out_keysym = 0xff55U; break; /* XKB_KEY_Page_Up */
        case 105U: *out_keysym = 0xff51U; break; /* XKB_KEY_Left */
        case 106U: *out_keysym = 0xff53U; break; /* XKB_KEY_Right */
        case 107U: *out_keysym = 0xff57U; break; /* XKB_KEY_End */
        case 108U: *out_keysym = 0xff54U; break; /* XKB_KEY_Down */
        case 109U: *out_keysym = 0xff56U; break; /* XKB_KEY_Page_Down */
        case 110U: *out_keysym = 0xff63U; break; /* XKB_KEY_Insert */
        case 111U: *out_keysym = 0xffffU; break; /* XKB_KEY_Delete */
        default: break;
    }
}

static void translate_evdev_key(
    uint32_t  evdev_key,
    uint8_t   mods,
    uint32_t *out_keysym,
    uint8_t  *out_utf8,
    uint8_t  *out_utf8_len
) {
    *out_utf8_len = 0;
    *out_keysym = 0;

    if (g_wl.xkb_state && g_xkb_api.state_key_get_one_sym && g_xkb_api.state_key_get_utf8) {
        uint32_t xkb_kc = evdev_key + 8U;
        uint32_t sym = g_xkb_api.state_key_get_one_sym(g_wl.xkb_state, xkb_kc);
        char buf[16];
        int n = g_xkb_api.state_key_get_utf8(g_wl.xkb_state, xkb_kc, buf, sizeof(buf));
        if (sym != 0) {
            *out_keysym = sym;
            if (n > 0 && (size_t)n < sizeof(buf)) {
                /* Filter ASCII control chars (< 0x20 or 0x7F) from BURIN_INPUT_TEXT. */
                if ((uint8_t)buf[0] >= 0x20U && (uint8_t)buf[0] != 0x7fU) {
                    memcpy(out_utf8, buf, (size_t)n);
                    *out_utf8_len = (uint8_t)n;
                }
            }
            return;
        }
    }
    translate_evdev_fallback(evdev_key, mods, out_keysym, out_utf8, out_utf8_len);
}

static int hotkey_keysym_matches(uint32_t registered_sym, uint32_t translated_sym, uint32_t raw_evdev_key) {
    (void)raw_evdev_key;
    if (registered_sym == 0U || translated_sym == 0U) return 0;
    if (registered_sym == translated_sym) return 1;
    if (registered_sym >= 'A' && registered_sym <= 'Z' && (registered_sym + 32U) == translated_sym) return 1;
    if (registered_sym >= 'a' && registered_sym <= 'z' && (registered_sym - 32U) == translated_sym) return 1;
    return 0;
}

static void keyboard_keymap(void *data, struct wl_keyboard *kb, uint32_t fmt, int32_t fd, uint32_t sz) {
    (void)data;
    (void)kb;
    if (fd < 0) return;
    if (fmt == 1U && sz > 0 && ensure_xkb_api() == 0) {
        char *map_str = (char *)mmap(NULL, sz, PROT_READ, MAP_PRIVATE, fd, 0);
        if (map_str == MAP_FAILED) {
            map_str = (char *)mmap(NULL, sz, PROT_READ, MAP_SHARED, fd, 0);
        }
        if (map_str != MAP_FAILED) {
            if (!g_wl.xkb_ctx) {
                g_wl.xkb_ctx = g_xkb_api.context_new(0);
            }
            if (g_wl.xkb_ctx) {
                size_t buf_len = sz;
                if (buf_len > 0 && map_str[buf_len - 1] == 0) buf_len -= 1;
                struct xkb_keymap *km = g_xkb_api.keymap_new_from_buffer(g_wl.xkb_ctx, map_str, buf_len, 1, 0);
                if (km) {
                    struct xkb_state *st = g_xkb_api.state_new(km);
                    if (st) {
                        if (g_wl.xkb_state) g_xkb_api.state_unref(g_wl.xkb_state);
                        if (g_wl.xkb_keymap) g_xkb_api.keymap_unref(g_wl.xkb_keymap);
                        g_wl.xkb_keymap = km;
                        g_wl.xkb_state = st;
                    } else {
                        g_xkb_api.keymap_unref(km);
                    }
                }
            }
            munmap(map_str, sz);
        }
    }
    close(fd);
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
            slot->force_solid_fallback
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
            slot->light_dismissed = 1;
        }
        burin_linux_apply_backdrop(
            slot->surface_id,
            slot->cfg.backdrop_material,
            slot->dark_mode,
            slot->cfg.solid_tint_abgr,
            slot->force_solid_fallback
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

    uint32_t keysym = key;
    uint8_t utf8_buf[16];
    uint8_t utf8_len = 0;
    translate_evdev_key(key, g_wl.active_mods, &keysym, utf8_buf, &utf8_len);

    int hotkey_fired = 0;
    if (state == 1U) {
        for (size_t i = 0; i < 16; ++i) {
            if (g_hotkeys[i].active &&
                hotkey_keysym_matches(g_hotkeys[i].keysym, keysym, key) &&
                g_hotkeys[i].modifiers == (uint32_t)g_wl.active_mods)
            {
                if (g_callbacks.on_hotkey) {
                    g_callbacks.on_hotkey(g_user_data, g_hotkeys[i].id);
                    hotkey_fired = 1;
                }
            }
        }
    }

    uint32_t sid = g_wl.keyboard_surface_id ? g_wl.keyboard_surface_id : 1U;
    if (g_callbacks.on_input) {
        g_callbacks.on_input(
            g_user_data,
            sid,
            (state == 1U) ? BURIN_INPUT_KEY_DOWN : BURIN_INPUT_KEY_UP,
            g_wl.active_mods,
            0.0f,
            0.0f,
            0.0f,
            0.0f,
            keysym,
            NULL,
            0U
        );
        if (state == 1U && !hotkey_fired && utf8_len > 0 &&
            (g_wl.active_mods & (BURIN_MOD_CTRL | BURIN_MOD_ALT | BURIN_MOD_SUPER)) == 0U)
        {
            g_callbacks.on_input(
                g_user_data,
                sid,
                BURIN_INPUT_TEXT,
                g_wl.active_mods,
                0.0f,
                0.0f,
                0.0f,
                0.0f,
                keysym,
                utf8_buf,
                utf8_len
            );
        }
    }
    mark_surface_dirty_by_id(sid);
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
    g_wl.last_serial = serial;
    if (g_wl.xkb_state && g_xkb_api.state_update_mask) {
        g_xkb_api.state_update_mask(g_wl.xkb_state, mods_depressed, mods_latched, mods_locked, 0U, 0U, group);
    }
    uint32_t eff = mods_depressed | mods_latched;
    uint8_t m = 0;
    if (eff & (1U << 0)) m |= BURIN_MOD_SHIFT;
    if (eff & (1U << 2)) m |= BURIN_MOD_CTRL;
    if (eff & (1U << 3)) m |= BURIN_MOD_ALT;
    if (eff & (1U << 6)) m |= BURIN_MOD_SUPER;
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
    if (caps & WL_SEAT_CAPABILITY_POINTER) {
        if (!g_wl.pointer && g_wl_api.pointer_iface) {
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
    } else if (g_wl.pointer) {
        release_wayland_proxy_if_ver((struct wl_proxy *)g_wl.pointer, 1U, 3U); /* WL_POINTER_RELEASE */
        g_wl.pointer = NULL;
    }

    if (caps & WL_SEAT_CAPABILITY_KEYBOARD) {
        if (!g_wl.keyboard && g_wl_api.keyboard_iface) {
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
    } else if (g_wl.keyboard) {
        release_wayland_proxy_if_ver((struct wl_proxy *)g_wl.keyboard, 0U, 3U);
        g_wl.keyboard = NULL;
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
            sigset_t pipe_set, old_set, pending_before;
            sigemptyset(&pipe_set);
            sigaddset(&pipe_set, SIGPIPE);
            sigemptyset(&pending_before);
            int had_pending = (sigpending(&pending_before) == 0 && sigismember(&pending_before, SIGPIPE) == 1);
            int blocked = (pthread_sigmask(SIG_BLOCK, &pipe_set, &old_set) == 0);
            if (blocked && !had_pending) {
                sigemptyset(&pending_before);
                had_pending = (sigpending(&pending_before) == 0 && sigismember(&pending_before, SIGPIPE) == 1);
            }
            ssize_t wr = write(fd, g_clipboard_utf8, g_clipboard_len);
            if (wr < 0 && errno == EPIPE && blocked && !had_pending) {
                struct timespec ts = { 0, 0 };
                (void)sigtimedwait(&pipe_set, NULL, &ts);
            }
            if (blocked) {
                (void)pthread_sigmask(SIG_SETMASK, &old_set, NULL);
            }
        }
        close(fd);
    }
}

static void data_source_cancelled(void *data, struct wl_data_source *src) {
    (void)data;
    if (src == g_wl.data_src) g_wl.data_src = NULL;
    if (src) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)src, 1U); /* WL_DATA_SOURCE_DESTROY */
    }
}

static void data_source_dnd_drop_performed(void *data, struct wl_data_source *src) {
    (void)data;
    (void)src;
}

static void data_source_dnd_finished(void *data, struct wl_data_source *src) {
    (void)data;
    (void)src;
}

static void data_source_action(void *data, struct wl_data_source *src, uint32_t dnd_action) {
    (void)data;
    (void)src;
    (void)dnd_action;
}

static void (*g_data_source_listener[])(void) = {
    (void (*)(void))data_source_target,
    (void (*)(void))data_source_send,
    (void (*)(void))data_source_cancelled,
    (void (*)(void))data_source_dnd_drop_performed,
    (void (*)(void))data_source_dnd_finished,
    (void (*)(void))data_source_action,
};

static void data_offer_offer(void *data, struct wl_data_offer *offer, const char *mime_type) {
    (void)data;
    if (!offer || !mime_type) return;
    if (offer == g_wl.pending_offer) {
        if (strcmp(mime_type, "text/plain;charset=utf-8") == 0) {
            g_wl.pending_offer_has_utf8 = 1;
        } else if (strcmp(mime_type, "text/plain") == 0 || strcmp(mime_type, "UTF8_STRING") == 0) {
            g_wl.pending_offer_has_text = 1;
        }
    }
}

static void data_offer_source_actions(void *data, struct wl_data_offer *offer, uint32_t source_actions) {
    (void)data;
    (void)offer;
    (void)source_actions;
}

static void data_offer_action(void *data, struct wl_data_offer *offer, uint32_t dnd_action) {
    (void)data;
    (void)offer;
    (void)dnd_action;
}

static void (*g_data_offer_listener[])(void) = {
    (void (*)(void))data_offer_offer,
    (void (*)(void))data_offer_source_actions,
    (void (*)(void))data_offer_action,
};

static void data_device_data_offer(void *data, struct wl_data_device *dev, struct wl_data_offer *id) {
    (void)data;
    (void)dev;
    if (g_wl.pending_offer && g_wl.pending_offer != g_wl.selection_offer) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)g_wl.pending_offer, 2U); /* WL_DATA_OFFER_DESTROY */
    }
    g_wl.pending_offer = id;
    g_wl.pending_offer_has_utf8 = 0;
    g_wl.pending_offer_has_text = 0;
    if (id && g_wl_api.proxy_add_listener) {
        g_wl_api.proxy_add_listener((struct wl_proxy *)id, g_data_offer_listener, NULL);
    }
}

static void data_device_enter(
    void                 *data,
    struct wl_data_device *dev,
    uint32_t              serial,
    struct wl_surface    *surface,
    wl_fixed_t            x,
    wl_fixed_t            y,
    struct wl_data_offer *id
) {
    (void)data;
    (void)dev;
    (void)serial;
    (void)surface;
    (void)x;
    (void)y;
    if (id && id == g_wl.pending_offer) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)id, 2U); /* WL_DATA_OFFER_DESTROY */
        g_wl.pending_offer = NULL;
    }
}

static void data_device_leave(void *data, struct wl_data_device *dev) { (void)data; (void)dev; }
static void data_device_motion(void *data, struct wl_data_device *dev, uint32_t time, wl_fixed_t x, wl_fixed_t y) {
    (void)data; (void)dev; (void)time; (void)x; (void)y;
}
static void data_device_drop(void *data, struct wl_data_device *dev) { (void)data; (void)dev; }

static uint64_t burin_monotonic_now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static void clipboard_read_cancel(void) {
    if (g_wl.clip_read.active && g_wl.clip_read.fd >= 0) {
        close(g_wl.clip_read.fd);
    }
    g_wl.clip_read.fd = -1;
    g_wl.clip_read.active = 0;
    g_wl.clip_read.deadline_ms = 0;
    g_wl.clip_read.len = 0;
}

static int clipboard_read_start_fd(int fd, uint64_t now_ms, uint64_t deadline_window_ms) {
    clipboard_read_cancel();
    if (fd < 0) return -1;
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) != 0) {
        close(fd);
        return -1;
    }
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
    g_wl.clip_read.fd = fd;
    g_wl.clip_read.active = 1;
    g_wl.clip_read.len = 0;
    g_wl.clip_read.deadline_ms = now_ms + deadline_window_ms;
    return 0;
}

static ClipboardReadStatus clipboard_read_step(uint64_t now_ms) {
    if (!g_wl.clip_read.active || g_wl.clip_read.fd < 0) {
        return CLIPBOARD_READ_IDLE;
    }

    unsigned int reads = 0;
    while (g_wl.clip_read.len < sizeof(g_wl.clip_read.buf) &&
           reads < BURIN_LINUX_CLIPBOARD_MAX_READS_PER_STEP)
    {
        reads += 1U;
        ssize_t rd = read(
            g_wl.clip_read.fd,
            g_wl.clip_read.buf + g_wl.clip_read.len,
            sizeof(g_wl.clip_read.buf) - g_wl.clip_read.len
        );
        if (rd > 0) {
            g_wl.clip_read.len += (size_t)rd;
            if (g_wl.clip_read.len >= sizeof(g_wl.clip_read.buf)) {
                size_t safe = utf8_safe_prefix_len(
                    g_wl.clip_read.buf, g_wl.clip_read.len, sizeof(g_clipboard_utf8)
                );
                if (safe > 0) memcpy(g_clipboard_utf8, g_wl.clip_read.buf, safe);
                g_clipboard_len = safe;
                clipboard_read_cancel();
                return CLIPBOARD_READ_COMPLETE;
            }
        } else if (rd == 0) {
            size_t safe = utf8_safe_prefix_len(
                g_wl.clip_read.buf, g_wl.clip_read.len, sizeof(g_clipboard_utf8)
            );
            if (safe > 0) memcpy(g_clipboard_utf8, g_wl.clip_read.buf, safe);
            g_clipboard_len = safe;
            clipboard_read_cancel();
            return CLIPBOARD_READ_COMPLETE;
        } else if (errno == EINTR) {
            continue;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
            break;
        } else {
            clipboard_read_cancel();
            return CLIPBOARD_READ_ERROR;
        }
    }

    if (now_ms >= g_wl.clip_read.deadline_ms) {
        size_t safe = utf8_safe_prefix_len(
            g_wl.clip_read.buf, g_wl.clip_read.len, sizeof(g_clipboard_utf8)
        );
        if (safe > 0) memcpy(g_clipboard_utf8, g_wl.clip_read.buf, safe);
        g_clipboard_len = safe;
        clipboard_read_cancel();
        return CLIPBOARD_READ_TIMEOUT;
    }

    return CLIPBOARD_READ_PENDING;
}

static void data_device_selection(void *data, struct wl_data_device *dev, struct wl_data_offer *id) {
    (void)data;
    (void)dev;
    clipboard_read_cancel();
    if (g_wl.selection_offer && g_wl.selection_offer != id) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)g_wl.selection_offer, 2U); /* WL_DATA_OFFER_DESTROY */
        g_wl.selection_offer = NULL;
    }
    if (!id) {
        g_wl.selection_offer = NULL;
        g_wl.selection_offer_has_utf8 = 0;
        g_wl.selection_offer_has_text = 0;
        if (!g_wl.data_src) {
            g_clipboard_len = 0;
        }
        return;
    }
    g_wl.selection_offer = id;
    if (id == g_wl.pending_offer) {
        g_wl.selection_offer_has_utf8 = g_wl.pending_offer_has_utf8;
        g_wl.selection_offer_has_text = g_wl.pending_offer_has_text;
        g_wl.pending_offer = NULL;
    } else {
        g_wl.selection_offer_has_utf8 = 1;
        g_wl.selection_offer_has_text = 1;
    }

    /* If another Wayland client owns the selection, start a nonblocking bounded read with an overall deadline. */
    if (!g_wl.data_src) {
        g_clipboard_len = 0;
        g_clipboard_utf8[0] = 0;
        if (g_wl.selection_offer_has_utf8 || g_wl.selection_offer_has_text) {
            int fds[2];
            if (pipe(fds) == 0) {
                (void)fcntl(fds[0], F_SETFD, FD_CLOEXEC);
                (void)fcntl(fds[1], F_SETFD, FD_CLOEXEC);
                if (clipboard_read_start_fd(fds[0], burin_monotonic_now_ms(), BURIN_LINUX_CLIPBOARD_READ_DEADLINE_MS) == 0) {
                    const char *mime = g_wl.selection_offer_has_utf8 ? "text/plain;charset=utf-8" : "text/plain";
                    g_wl_api.proxy_marshal_flags(
                        (struct wl_proxy *)id,
                        1U, /* WL_DATA_OFFER_RECEIVE */
                        NULL,
                        g_wl_api.proxy_get_version((struct wl_proxy *)id),
                        0U,
                        mime,
                        fds[1]
                    );
                    close(fds[1]);
                    if (g_wl_api.display_flush && g_wl.display) {
                        g_wl_api.display_flush(g_wl.display);
                    }
                } else {
                    close(fds[1]);
                }
            }
        }
    }
}

static void (*g_data_device_listener[])(void) = {
    (void (*)(void))data_device_data_offer,
    (void (*)(void))data_device_enter,
    (void (*)(void))data_device_leave,
    (void (*)(void))data_device_motion,
    (void (*)(void))data_device_drop,
    (void (*)(void))data_device_selection,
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

static int fill_csprng_bytes(uint8_t *out, size_t len) {
    if (!out || len == 0) return -1;
    size_t filled = 0;
#if defined(__linux__) && defined(SYS_getrandom)
    while (filled < len) {
        long r = syscall(SYS_getrandom, out + filled, len - filled, 0U);
        if (r > 0) {
            filled += (size_t)r;
            continue;
        }
        if (r < 0 && errno == EINTR) continue;
        if (r < 0 && (errno == ENOSYS || errno == EPERM || errno == EACCES)) break;
        return -1;
    }
    if (filled == len) return 0;
#endif
    int rfd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (rfd < 0) return -1;
    while (filled < len) {
        ssize_t rd = read(rfd, out + filled, len - filled);
        if (rd > 0) {
            filled += (size_t)rd;
            continue;
        }
        if (rd < 0 && errno == EINTR) continue;
        close(rfd);
        return -1;
    }
    close(rfd);
    return 0;
}

static int create_shm_fd_via_shm_open(size_t needed) {
    static const char k_hex[] = "0123456789abcdef";
    for (unsigned int attempt = 0; attempt < BURIN_LINUX_SHM_OPEN_MAX_RETRIES; ++attempt) {
        uint8_t rnd[16];
        if (fill_csprng_bytes(rnd, sizeof(rnd)) != 0) return -1;
        char shm_name[64];
        memcpy(shm_name, "/burin-wl-", 10);
        for (size_t i = 0; i < sizeof(rnd); ++i) {
            shm_name[10 + i * 2]     = k_hex[(rnd[i] >> 4) & 0x0FU];
            shm_name[10 + i * 2 + 1] = k_hex[rnd[i] & 0x0FU];
        }
        shm_name[10 + sizeof(rnd) * 2] = '\0';

        int fd = shm_open(shm_name, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0600);
        if (fd < 0) {
            if (errno == EEXIST) continue;
            return -1;
        }
        (void)shm_unlink(shm_name);
        (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
        int tr;
        do {
            tr = ftruncate(fd, (off_t)needed);
        } while (tr != 0 && errno == EINTR);
        if (tr != 0) {
            close(fd);
            return -1;
        }
        return fd;
    }
    return -1;
}

static int create_wayland_shm_fd(size_t needed) {
    if (needed == 0 || needed > (size_t)INT32_MAX) return -1;
#if defined(__linux__) && defined(SYS_memfd_create)
    int fd = (int)syscall(SYS_memfd_create, "burin-wl-shm", MFD_CLOEXEC);
    if (fd >= 0) {
        int tr;
        do {
            tr = ftruncate(fd, (off_t)needed);
        } while (tr != 0 && errno == EINTR);
        if (tr != 0) {
            close(fd);
            return -1;
        }
        return fd;
    }
    if (errno != ENOSYS && errno != EPERM && errno != EACCES) {
        return -1;
    }
#endif
    return create_shm_fd_via_shm_open(needed);
}

static int ensure_slot_shm_buffer(LinuxSurfaceSlot *slot) {
    if (!slot || !g_wl.shm || !g_wl_api.buffer_iface || !g_wl_api.shm_pool_iface) return -1;
    uint32_t w = slot->width;
    uint32_t h = slot->height;
    if (w == 0 || h == 0 || w > BURIN_LINUX_MAX_FB_DIM || h > BURIN_LINUX_MAX_FB_DIM) return -1;
    size_t stride = (size_t)w * 4U;
    if (stride > (size_t)INT32_MAX) return -1;
    size_t needed = stride * (size_t)h;
    if (needed == 0 || needed / stride != (size_t)h || needed > (size_t)INT32_MAX) return -1;
    if (slot->shm_data && slot->shm_bytes == needed &&
        slot->buf_w == w && slot->buf_h == h && slot->wl_buf)
    {
        return 0;
    }

    /* Allocate the new framebuffer into locals first so any failure cleans up cleanly
     * without leaking resources or destroying an existing valid framebuffer. */
    int new_fd = create_wayland_shm_fd(needed);
    if (new_fd < 0) return -1;
    uint8_t *new_map = (uint8_t *)mmap(NULL, needed, PROT_READ | PROT_WRITE, MAP_SHARED, new_fd, 0);
    if (new_map == MAP_FAILED) {
        close(new_fd);
        return -1;
    }
    memset(new_map, 0, needed);

    struct wl_shm_pool *new_pool = (struct wl_shm_pool *)g_wl_api.proxy_marshal_flags(
        (struct wl_proxy *)g_wl.shm,
        0U, /* WL_SHM_CREATE_POOL */
        g_wl_api.shm_pool_iface,
        g_wl_api.proxy_get_version((struct wl_proxy *)g_wl.shm),
        0U,
        NULL,
        new_fd,
        (int32_t)needed
    );
    if (!new_pool) {
        munmap(new_map, needed);
        close(new_fd);
        return -1;
    }

    struct wl_buffer *new_buf = (struct wl_buffer *)g_wl_api.proxy_marshal_flags(
        (struct wl_proxy *)new_pool,
        0U, /* WL_SHM_POOL_CREATE_BUFFER */
        g_wl_api.buffer_iface,
        g_wl_api.proxy_get_version((struct wl_proxy *)new_pool),
        0U,
        NULL,
        0,
        (int32_t)w,
        (int32_t)h,
        (int32_t)stride,
        WL_SHM_FORMAT_ARGB8888
    );
    if (!new_buf) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)new_pool, 1U); /* WL_SHM_POOL_DESTROY */
        munmap(new_map, needed);
        close(new_fd);
        return -1;
    }

    if (slot->wl_buf) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)slot->wl_buf, 0U); /* WL_BUFFER_DESTROY */
    }
    if (slot->shm_pool) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)slot->shm_pool, 1U); /* WL_SHM_POOL_DESTROY */
    }
    if (slot->shm_data && slot->shm_bytes > 0) {
        munmap(slot->shm_data, slot->shm_bytes);
    }
    if (slot->shm_fd >= 0) {
        close(slot->shm_fd);
    }

    slot->shm_fd = new_fd;
    slot->shm_data = new_map;
    slot->shm_bytes = needed;
    slot->shm_pool = new_pool;
    slot->wl_buf = new_buf;
    slot->buf_w = w;
    slot->buf_h = h;
    return 0;
}

static void fill_solid_backdrop_bgra(const LinuxSurfaceSlot *slot, uint8_t *bgra, size_t pixel_count) {
    uint32_t abgr = slot->cfg.solid_tint_abgr
                        ? slot->cfg.solid_tint_abgr
                        : (slot->dark_mode ? 0xFF14100CU : 0xFFF7F5F2U);
    uint8_t r = (uint8_t)(abgr & 0xFFU);
    uint8_t g = (uint8_t)((abgr >> 8) & 0xFFU);
    uint8_t b = (uint8_t)((abgr >> 16) & 0xFFU);
    uint8_t a = (uint8_t)((abgr >> 24) & 0xFFU);
    if (a == 0) a = 0xFFU;
    uint32_t bgra_px = ((uint32_t)b) | ((uint32_t)g << 8) | ((uint32_t)r << 16) | ((uint32_t)a << 24);
    uint32_t *dst = (uint32_t *)bgra;
    for (size_t i = 0; i < pixel_count; ++i) {
        dst[i] = bgra_px;
    }
}

/* Draws `instances` with the slot's bound image atlas, else the legacy image-free kernel call.
 * The legacy call passes scale_factor as clear_a; the atlas path keeps that clear for parity. */
static uint64_t rasterize_slot_instances(
    LinuxSurfaceSlot    *slot,
    BurinHandle         *kernel,
    const BurinInstance *instances,
    uint32_t             instance_count,
    uint8_t             *bgra
) {
    uint64_t hash = burin_desktop_image_rasterize_bgra_premul(
        &slot->image_atlas,
        &slot->scene,
        instances,
        instance_count,
        NULL,
        bgra,
        slot->width,
        slot->height,
        slot->scene.count ? slot->scale_factor : 1.0f,
        BURIN_DESKTOP_KERNEL_CLEAR_R,
        BURIN_DESKTOP_KERNEL_CLEAR_G,
        BURIN_DESKTOP_KERNEL_CLEAR_B,
        slot->scale_factor
    );
    if (slot->scene.count || hash != 0U) return hash;
    return burin_kernel_rasterize_bgra_premul(kernel, bgra, slot->width, slot->height, slot->scale_factor);
}

static int render_slot_pixels(LinuxSurfaceSlot *slot, uint8_t *bgra) {
    uint32_t w = slot->width;
    uint32_t h = slot->height;
    if (w == 0 || h == 0 || w > BURIN_LINUX_MAX_FB_DIM || h > BURIN_LINUX_MAX_FB_DIM) {
        return BURIN_LINUX_ERR_INVALID_ARG;
    }
    if (slot->using_solid_fallback) {
        fill_solid_backdrop_bgra(slot, bgra, (size_t)w * (size_t)h);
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
    if (slot->scene.count) {
        return rasterize_slot_instances(slot, NULL, NULL, 0, bgra) ? BURIN_LINUX_OK : BURIN_LINUX_ERR_BACKEND;
    }
    BurinHandle *kernel = burin_kernel_create(w, h);
    if (!kernel) return BURIN_LINUX_ERR_BACKEND;
    uint32_t count = burin_kernel_step(kernel, 16666666ULL);
    uint64_t hash = rasterize_slot_instances(slot, kernel, burin_kernel_draw_list_ptr(kernel), count, bgra);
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
        slot->configured = 0;
        slot->needs_redraw = 0;
        return 0;
    }
    int had_valid_buf = (slot->wl_buf != NULL && slot->shm_data != NULL && slot->buf_w > 0U && slot->buf_h > 0U);
    if (ensure_slot_shm_buffer(slot) != 0) {
        if (had_valid_buf) {
            slot->width = slot->buf_w;
            slot->height = slot->buf_h;
            slot->needs_redraw = 0;
            return BURIN_LINUX_OK;
        }
        return BURIN_LINUX_ERR_BACKEND;
    }
    int rc = render_slot_pixels(slot, slot->shm_data);
    if (rc != BURIN_LINUX_OK) return rc;
    /* on_frame may destroy this surface synchronously; verify the slot is still live. */
    if (!slot->alive || !slot->wl_surf || !slot->wl_buf) return BURIN_LINUX_OK;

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
    slot->needs_redraw = 0;
    return BURIN_LINUX_OK;
}

static int redraw_dirty_wayland_surfaces(void) {
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        LinuxSurfaceSlot *slot = &g_surfaces[i];
        if (slot->alive && !g_callbacks.on_frame && burin_desktop_image_stale(&slot->image_atlas)) {
            slot->needs_redraw = 1;
        }
        if (slot->alive && slot->wl_surf && slot->configured && slot->needs_redraw) {
            int rc = render_and_present_wayland_slot(slot);
            if (rc != BURIN_LINUX_OK) return rc;
        }
    }
    return BURIN_LINUX_OK;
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
    slot->needs_redraw = 1;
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
    int next_vis = show ? 1 : 0;
    int prev_vis = slot->visible;
    slot->visible = next_vis;
    slot->light_dismissed = 0;
    if (!slot->wl_surf) return BURIN_LINUX_OK;

    if (!next_vis) {
        if (slot->configured) {
            (void)render_and_present_wayland_slot(slot);
        }
        return BURIN_LINUX_OK;
    }

    if (!slot->configured || !prev_vis) {
        slot->configured = 0;
        slot->needs_redraw = 1;
        if (slot->xdg_top) {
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
        /* Trigger a fresh XDG configure cycle via a bufferless surface commit. */
        g_wl_api.proxy_marshal_flags(
            (struct wl_proxy *)slot->wl_surf,
            6U, /* WL_SURFACE_COMMIT */
            NULL,
            g_wl_api.proxy_get_version((struct wl_proxy *)slot->wl_surf),
            0U
        );
    } else {
        slot->needs_redraw = 1;
        (void)render_and_present_wayland_slot(slot);
    }
    return BURIN_LINUX_OK;
}

int burin_linux_set_surface_instances(uint32_t surface_id, const BurinInstance *instances, uint32_t count) {
    LinuxSurfaceSlot *slot = find_surface(surface_id);
    if (!slot || !pthread_equal(slot->owner, pthread_self()) || g_callbacks.on_frame ||
        burin_desktop_scene_set(&slot->scene, instances, count) != 0) return BURIN_LINUX_ERR_INVALID_ARG;
    slot->needs_redraw = 1;
    return BURIN_LINUX_OK;
}

int burin_linux_set_surface_image_atlas(uint32_t surface_id, const BurinImageAtlasHandle *atlas) {
    LinuxSurfaceSlot *slot = find_surface(surface_id);
    if (!slot) return BURIN_LINUX_ERR_INVALID_ARG;
    if (burin_desktop_image_bind(&slot->image_atlas, atlas) != 0) return BURIN_LINUX_ERR_INVALID_ARG;
    slot->needs_redraw = 1;
    return BURIN_LINUX_OK;
}

int burin_linux_destroy_surface_window(uint32_t surface_id) {
    LinuxSurfaceSlot *slot = find_surface(surface_id);
    if (!slot) return BURIN_LINUX_ERR_INVALID_ARG;
    release_surface_wayland_resources(slot);
    free(slot->scene.items);
    memset(slot, 0, sizeof(*slot));
    slot->shm_fd = -1;
    return BURIN_LINUX_OK;
}

#ifndef BURIN_LINUX_SEPARATE_TUS
#include "burin_linux_tray.c"
#endif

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
    clipboard_read_cancel();
    size_t safe_len = utf8 ? utf8_safe_prefix_len(utf8, utf8_len, sizeof(g_clipboard_utf8)) : 0;
    if (safe_len > 0) memcpy(g_clipboard_utf8, utf8, safe_len);
    g_clipboard_len = safe_len;

    if (g_wl.display && g_wl.data_mgr && g_wl.data_dev && g_wl_api.data_src_iface) {
        if (g_wl.data_src) {
            destroy_wayland_proxy_with_request((struct wl_proxy *)g_wl.data_src, 1U); /* WL_DATA_SOURCE_DESTROY */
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

static void clipboard_read_wait_until_deadline(void) {
    while (g_wl.clip_read.active && g_wl.clip_read.fd >= 0) {
        uint64_t now_ms = burin_monotonic_now_ms();
        ClipboardReadStatus st = clipboard_read_step(now_ms);
        if (st != CLIPBOARD_READ_PENDING) break;
        now_ms = burin_monotonic_now_ms();
        if (now_ms >= g_wl.clip_read.deadline_ms) {
            (void)clipboard_read_step(now_ms);
            break;
        }
        uint64_t rem = g_wl.clip_read.deadline_ms - now_ms;
        int wait_ms = rem > (uint64_t)INT_MAX ? INT_MAX : (int)rem;
        struct pollfd pfd;
        pfd.fd = g_wl.clip_read.fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int prc = poll(&pfd, 1, wait_ms);
        if (prc < 0 && errno != EINTR) {
            clipboard_read_cancel();
            break;
        }
    }
}

size_t burin_linux_get_clipboard_utf8(uint8_t *out_utf8, size_t out_cap) {
    if (g_wl.clip_read.active) {
        clipboard_read_wait_until_deadline();
    }
    if (!out_utf8 || out_cap == 0 || g_clipboard_len == 0) return 0;
    size_t n = utf8_safe_prefix_len(g_clipboard_utf8, g_clipboard_len, out_cap);
    if (n > 0) memcpy(out_utf8, g_clipboard_utf8, n);
    return n;
}

/* Stores IME candidate caret geometry locally; zwp_text_input_v3 protocol integration is not active. */
void burin_linux_set_ime_caret(uint32_t surface_id, int32_t x, int32_t y, int32_t height) {
    LinuxSurfaceSlot *slot = find_surface(surface_id);
    if (!slot) return;
    slot->ime_caret[0] = x;
    slot->ime_caret[1] = y;
    slot->ime_caret[2] = height;
}

/* Returns the active IME composition UTF-8 buffer; reports *out_len = 0 until zwp_text_input_v3 is wired. */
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
    clipboard_read_cancel();
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (g_surfaces[i].alive) {
            release_surface_wayland_resources(&g_surfaces[i]);
        }
    }
    if (g_wl.pending_offer && g_wl.pending_offer != g_wl.selection_offer) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)g_wl.pending_offer, 2U);
        g_wl.pending_offer = NULL;
    }
    if (g_wl.selection_offer) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)g_wl.selection_offer, 2U);
        g_wl.selection_offer = NULL;
    }
    if (g_wl.data_src) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)g_wl.data_src, 1U);
        g_wl.data_src = NULL;
    }
    if (g_wl.data_dev) {
        release_wayland_proxy_if_ver((struct wl_proxy *)g_wl.data_dev, 2U, 2U);
        g_wl.data_dev = NULL;
    }
    if (g_wl.data_mgr && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.data_mgr);
        g_wl.data_mgr = NULL;
    }
    if (g_wl.pointer) {
        release_wayland_proxy_if_ver((struct wl_proxy *)g_wl.pointer, 1U, 3U); /* WL_POINTER_RELEASE */
        g_wl.pointer = NULL;
    }
    if (g_wl.keyboard) {
        release_wayland_proxy_if_ver((struct wl_proxy *)g_wl.keyboard, 0U, 3U);
        g_wl.keyboard = NULL;
    }
    if (g_wl.seat) {
        release_wayland_proxy_if_ver((struct wl_proxy *)g_wl.seat, 3U, 5U);
        g_wl.seat = NULL;
    }
    if (g_wl.xdg_wm_base) {
        destroy_wayland_proxy_with_request((struct wl_proxy *)g_wl.xdg_wm_base, 0U);
        g_wl.xdg_wm_base = NULL;
    }
    if (g_wl.shm && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.shm);
        g_wl.shm = NULL;
    }
    if (g_wl.compositor && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.compositor);
        g_wl.compositor = NULL;
    }
    if (g_wl.registry && g_wl_api.proxy_destroy) {
        g_wl_api.proxy_destroy((struct wl_proxy *)g_wl.registry);
        g_wl.registry = NULL;
    }
    if (g_wl.xkb_state && g_xkb_api.state_unref) {
        g_xkb_api.state_unref(g_wl.xkb_state);
        g_wl.xkb_state = NULL;
    }
    if (g_wl.xkb_keymap && g_xkb_api.keymap_unref) {
        g_xkb_api.keymap_unref(g_wl.xkb_keymap);
        g_wl.xkb_keymap = NULL;
    }
    if (g_wl.xkb_ctx && g_xkb_api.context_unref) {
        g_xkb_api.context_unref(g_wl.xkb_ctx);
        g_wl.xkb_ctx = NULL;
    }
    if (g_wl.display && g_wl_api.display_disconnect) {
        g_wl_api.display_disconnect(g_wl.display);
        g_wl.display = NULL;
    }
    memset(&g_wl, 0, sizeof(g_wl));
}

static void clear_host_run_callbacks(void) {
    burin_linux_status_item_set_callback(NULL, NULL);
    memset(&g_callbacks, 0, sizeof(g_callbacks));
    g_user_data = NULL;
}

static void restore_hidden_surfaces_on_tray_loss(void) {
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (g_surfaces[i].alive && !g_surfaces[i].visible && !g_surfaces[i].light_dismissed) {
            (void)burin_linux_show_surface_window(g_surfaces[i].surface_id, 1);
        }
    }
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
    burin_linux_status_item_set_callback(g_callbacks.on_status_command, g_user_data);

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
        clear_host_run_callbacks();
        return BURIN_LINUX_ERR_INVALID_ARG;
    }

    size_t pixel_count = (size_t)w * (size_t)h;
    if (w != 0 && pixel_count / (size_t)w != (size_t)h) {
        clear_host_run_callbacks();
        return BURIN_LINUX_ERR_INVALID_ARG;
    }
    if (pixel_count > SIZE_MAX / 4U) {
        clear_host_run_callbacks();
        return BURIN_LINUX_ERR_INVALID_ARG;
    }

    int created_primary = 0;
    if (!find_surface(1U)) {
        int crc = burin_linux_create_surface_window(1U, active);
        if (crc != BURIN_LINUX_OK) {
            clear_host_run_callbacks();
            return crc;
        }
        created_primary = 1;
    } else {
        LinuxSurfaceSlot *s1 = find_surface(1U);
        s1->cfg = *active;
        s1->width = w;
        s1->height = h;
        s1->needs_redraw = 1;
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
            if (g_wl_api.display_roundtrip(g_wl.display) < 0) {
                teardown_wayland_runtime();
                if (created_primary) burin_linux_destroy_surface_window(1U);
                clear_host_run_callbacks();
                return BURIN_LINUX_ERR_BACKEND;
            }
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
            if (g_wl.data_dev) {
                g_wl_api.proxy_add_listener((struct wl_proxy *)g_wl.data_dev, g_data_device_listener, &g_wl);
            }
        }

        if (!g_wl.compositor || !g_wl.shm) {
            teardown_wayland_runtime();
            if (created_primary) burin_linux_destroy_surface_window(1U);
            clear_host_run_callbacks();
            return BURIN_LINUX_ERR_BACKEND;
        }

        for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
            if (g_surfaces[i].alive) {
                if (bind_slot_to_wayland(&g_surfaces[i]) != 0) {
                    teardown_wayland_runtime();
                    if (created_primary) burin_linux_destroy_surface_window(1U);
                    clear_host_run_callbacks();
                    return BURIN_LINUX_ERR_BACKEND;
                }
            }
        }
        if (g_wl_api.display_roundtrip(g_wl.display) < 0) {
            teardown_wayland_runtime();
            if (created_primary) burin_linux_destroy_surface_window(1U);
            clear_host_run_callbacks();
            return BURIN_LINUX_ERR_BACKEND;
        }

        /* If no xdg_wm_base is advertised by a minimal compositor, present one frame directly. */
        if (!g_wl.xdg_wm_base) {
            LinuxSurfaceSlot *s1 = find_surface(1U);
            int rc = s1 ? render_and_present_wayland_slot(s1) : BURIN_LINUX_ERR_BACKEND;
            if (rc == BURIN_LINUX_OK && g_wl_api.display_roundtrip(g_wl.display) < 0) {
                rc = BURIN_LINUX_ERR_BACKEND;
            }
            teardown_wayland_runtime();
            if (created_primary) burin_linux_destroy_surface_window(1U);
            clear_host_run_callbacks();
            return rc;
        }

        int loop_rc = redraw_dirty_wayland_surfaces();
        BurinLinuxTrayBackend prev_tray_backend = burin_linux_status_item_backend();
        while (loop_rc == BURIN_LINUX_OK && g_wl.running && any_surface_alive()) {
            int need_tray_poll = burin_linux_status_item_needs_poll();
            int need_clip_poll = g_wl.clip_read.active && g_wl.clip_read.fd >= 0;
            if ((need_tray_poll || need_clip_poll) &&
                g_wl_api.display_get_fd && g_wl_api.display_dispatch_pending)
            {
                if (need_tray_poll) {
                    int pr1 = burin_linux_status_item_poll(0);
                    BurinLinuxTrayBackend cur_tray_backend = burin_linux_status_item_backend();
                    if (pr1 == BURIN_LINUX_ERR_BACKEND ||
                        (prev_tray_backend != BURIN_LINUX_TRAY_NONE && cur_tray_backend == BURIN_LINUX_TRAY_NONE))
                    {
                        restore_hidden_surfaces_on_tray_loss();
                    }
                    prev_tray_backend = cur_tray_backend;
                }
                if (g_wl_api.display_flush) (void)g_wl_api.display_flush(g_wl.display);

                struct pollfd pfds[2];
                nfds_t nfds = 1;
                pfds[0].fd = g_wl_api.display_get_fd(g_wl.display);
                pfds[0].events = POLLIN;
                pfds[0].revents = 0;
                int timeout_ms = 25;
                if (need_clip_poll) {
                    pfds[1].fd = g_wl.clip_read.fd;
                    pfds[1].events = POLLIN;
                    pfds[1].revents = 0;
                    nfds = 2;
                    uint64_t now_ms = burin_monotonic_now_ms();
                    if (now_ms >= g_wl.clip_read.deadline_ms) {
                        timeout_ms = 0;
                    } else {
                        uint64_t rem = g_wl.clip_read.deadline_ms - now_ms;
                        if (rem < (uint64_t)timeout_ms) timeout_ms = (int)rem;
                    }
                }

                int prc = poll(pfds, nfds, timeout_ms);
                int poll_err = (prc < 0) ? errno : 0;
                if (need_clip_poll) {
                    (void)clipboard_read_step(burin_monotonic_now_ms());
                }
                if (prc > 0 && (pfds[0].revents & (POLLIN | POLLERR | POLLHUP))) {
                    if (g_wl_api.display_dispatch(g_wl.display) < 0) {
                        loop_rc = BURIN_LINUX_ERR_BACKEND;
                        break;
                    }
                } else if (prc < 0 && poll_err != EINTR) {
                    loop_rc = BURIN_LINUX_ERR_BACKEND;
                    break;
                } else {
                    if (g_wl_api.display_dispatch_pending(g_wl.display) < 0) {
                        loop_rc = BURIN_LINUX_ERR_BACKEND;
                        break;
                    }
                }
                if (need_tray_poll) {
                    int pr2 = burin_linux_status_item_poll(0);
                    BurinLinuxTrayBackend cur_tray_backend = burin_linux_status_item_backend();
                    if (pr2 == BURIN_LINUX_ERR_BACKEND ||
                        (prev_tray_backend != BURIN_LINUX_TRAY_NONE && cur_tray_backend == BURIN_LINUX_TRAY_NONE))
                    {
                        restore_hidden_surfaces_on_tray_loss();
                    }
                    prev_tray_backend = cur_tray_backend;
                }
            } else {
                if (g_wl_api.display_dispatch(g_wl.display) < 0) {
                    loop_rc = BURIN_LINUX_ERR_BACKEND;
                    break;
                }
                if (g_wl.clip_read.active) {
                    (void)clipboard_read_step(burin_monotonic_now_ms());
                }
            }
            if (g_callbacks.on_frame) {
                mark_all_surfaces_dirty();
            }
            loop_rc = redraw_dirty_wayland_surfaces();
            if (loop_rc == BURIN_LINUX_OK && g_wl_api.display_flush) {
                (void)g_wl_api.display_flush(g_wl.display);
            }
        }

        burin_linux_status_item_destroy();
        teardown_wayland_runtime();
        if (created_primary) burin_linux_destroy_surface_window(1U);
        clear_host_run_callbacks();
        return loop_rc;
    }

    /* 2. Headless fallback when no Wayland compositor is running. */
    uint8_t *bgra = (uint8_t *)calloc(pixel_count, 4U);
    if (!bgra) {
        if (created_primary) burin_linux_destroy_surface_window(1U);
        clear_host_run_callbacks();
        return BURIN_LINUX_ERR_CAPACITY;
    }

    LinuxSurfaceSlot *s1 = find_surface(1U);
    int rc = s1 ? render_slot_pixels(s1, bgra) : BURIN_LINUX_ERR_BACKEND;

    free(bgra);
    if (created_primary) burin_linux_destroy_surface_window(1U);
    clear_host_run_callbacks();
    return rc;
}

#ifndef BURIN_LINUX_HOST_NO_MAIN
int main(void) {
    return burin_linux_host_run(NULL, NULL);
}
#endif
