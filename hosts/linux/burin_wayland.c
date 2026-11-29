// Thin Linux Wayland shm host shell for Burin linking `zig-out/lib/libburin.a`.
// Build on Linux with libwayland-client and xdg-shell protocol headers:
//   zig build -Doptimize=ReleaseFast
//   cc -O2 -Iinclude hosts/linux/burin_wayland.c zig-out/lib/libburin.a -lwayland-client -o burin-wayland

#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/mman.h>
#include <wayland-client.h>
#include "burin.h"

typedef struct {
    struct wl_display *display;
    struct wl_registry *registry;
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    struct wl_surface *surface;
    BurinHandle *kernel;
    uint32_t width;
    uint32_t height;
    int running;
} WaylandHost;

static void registry_global(
    void *data,
    struct wl_registry *reg,
    uint32_t name,
    const char *iface,
    uint32_t version
) {
    WaylandHost *h = (WaylandHost *)data;
    (void)version;
    if (strcmp(iface, wl_compositor_interface.name) == 0) {
        h->compositor = wl_registry_bind(reg, name, &wl_compositor_interface, 4);
    } else if (strcmp(iface, wl_shm_interface.name) == 0) {
        h->shm = wl_registry_bind(reg, name, &wl_shm_interface, 1);
    }
}

static void registry_global_remove(void *data, struct wl_registry *reg, uint32_t name) {
    (void)data;
    (void)reg;
    (void)name;
}

static const struct wl_registry_listener g_reg_listener = {
    .global = registry_global,
    .global_remove = registry_global_remove,
};

int main(void) {
    WaylandHost host;
    memset(&host, 0, sizeof(host));
    host.width = 960;
    host.height = 540;
    host.running = 1;

    host.display = wl_display_connect(NULL);
    if (!host.display) {
        fprintf(stderr, "burin-wayland: no Wayland compositor available\n");
        return 1;
    }

    host.registry = wl_display_get_registry(host.display);
    wl_registry_add_listener(host.registry, &g_reg_listener, &host);
    wl_display_roundtrip(host.display);

    host.kernel = burin_kernel_create(host.width, host.height);
    if (!host.kernel) {
        wl_display_disconnect(host.display);
        return 1;
    }

    // Step and rasterize initial frame via C-ABI; bind xdg_toplevel + wl_shm_pool for live presentation.
    uint8_t *rgba = (uint8_t *)malloc((size_t)host.width * (size_t)host.height * 4);
    if (rgba) {
        burin_kernel_step(host.kernel, 16666666ULL);
        uint64_t hash = burin_kernel_rasterize_rgba(host.kernel, rgba, host.width, host.height);
        fprintf(stdout, "burin-wayland: connected and rendered frame hash=0x%016llx\n",
                (unsigned long long)hash);
        free(rgba);
    }

    burin_kernel_destroy(host.kernel);
    wl_display_disconnect(host.display);
    return 0;
}
