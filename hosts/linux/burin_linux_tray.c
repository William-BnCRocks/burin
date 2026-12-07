// Live Linux desktop tray bridge for Burin (StatusNotifierItem + DBusMenu over libdbus-1,
// with X11/XWayland _NET_SYSTEM_TRAY XEmbed fallback over libX11).
// Included as a unity TU by `hosts/linux/burin_wayland.c` unless `BURIN_LINUX_SEPARATE_TUS` is defined.
//
// Runtime prerequisites:
//   - Primary (Wayland & X11): `libdbus-1.so.3`, an active D-Bus session bus, and a live
//     `org.kde.StatusNotifierWatcher` service.
//   - Fallback (X11 / XWayland): `libX11.so.6`, `DISPLAY`, and a live `_NET_SYSTEM_TRAY_S<screen>`
//     selection owner.
//   - Otherwise `burin_linux_status_item_init` returns `BURIN_LINUX_ERR_UNSUPPORTED` (-3) so
//     the caller keeps its foreground window usable.

#ifndef BURIN_LINUX_TRAY_INCLUDED
#define BURIN_LINUX_TRAY_INCLUDED

#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include <dlfcn.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "burin_linux_host.h"

/* =========================================================================
 * Minimal libdbus-1.so.3 Stable 1.x ABI Definitions (loaded via dlopen)
 * ========================================================================= */

typedef struct BurinDBusConnection BurinDBusConnection;
typedef struct BurinDBusMessage    BurinDBusMessage;
typedef uint32_t                   BurinDBusBool;

#define BURIN_DBUS_BUS_SESSION 0

#define BURIN_DBUS_HANDLER_RESULT_HANDLED         0
#define BURIN_DBUS_HANDLER_RESULT_NOT_YET_HANDLED 1

#define BURIN_DBUS_DISPATCH_DATA_REMAINS 0
#define BURIN_DBUS_DISPATCH_COMPLETE     1

#define BURIN_DBUS_TYPE_INVALID     0
#define BURIN_DBUS_TYPE_BOOLEAN     ((int)'b')
#define BURIN_DBUS_TYPE_INT32       ((int)'i')
#define BURIN_DBUS_TYPE_UINT32      ((int)'u')
#define BURIN_DBUS_TYPE_STRING      ((int)'s')
#define BURIN_DBUS_TYPE_OBJECT_PATH ((int)'o')
#define BURIN_DBUS_TYPE_ARRAY       ((int)'a')
#define BURIN_DBUS_TYPE_VARIANT     ((int)'v')
#define BURIN_DBUS_TYPE_STRUCT      ((int)'r')
#define BURIN_DBUS_TYPE_DICT_ENTRY  ((int)'e')

typedef struct {
    const char  *name;
    const char  *message;
    unsigned int dummy1 : 1;
    unsigned int dummy2 : 1;
    unsigned int dummy3 : 1;
    unsigned int dummy4 : 1;
    unsigned int dummy5 : 1;
    void        *padding1;
} BurinDBusError;

typedef struct {
    void    *dummy1;
    void    *dummy2;
    uint32_t dummy3;
    int      dummy4;
    int      dummy5;
    int      dummy6;
    int      dummy7;
    int      dummy8;
    int      dummy9;
    int      dummy10;
    int      dummy11;
    int      pad1;
    void    *pad2;
    void    *pad3;
} BurinDBusMessageIter;

typedef void (*BurinDBusUnregisterFn)(BurinDBusConnection *conn, void *user_data);
typedef int  (*BurinDBusMessageFn)(BurinDBusConnection *conn, BurinDBusMessage *msg, void *user_data);

typedef struct {
    BurinDBusUnregisterFn unregister_function;
    BurinDBusMessageFn    message_function;
    void (*dbus_internal_pad1)(void *);
    void (*dbus_internal_pad2)(void *);
    void (*dbus_internal_pad3)(void *);
    void (*dbus_internal_pad4)(void *);
} BurinDBusObjectPathVTable;

typedef void (*pfn_dbus_error_init)(BurinDBusError *);
typedef void (*pfn_dbus_error_free)(BurinDBusError *);
typedef BurinDBusBool (*pfn_dbus_error_is_set)(const BurinDBusError *);
typedef BurinDBusConnection *(*pfn_dbus_bus_get_private)(int, BurinDBusError *);
typedef const char *(*pfn_dbus_bus_get_unique_name)(BurinDBusConnection *);
typedef void (*pfn_dbus_connection_set_exit_on_disconnect)(BurinDBusConnection *, BurinDBusBool);
typedef void (*pfn_dbus_connection_close)(BurinDBusConnection *);
typedef void (*pfn_dbus_connection_unref)(BurinDBusConnection *);
typedef BurinDBusBool (*pfn_dbus_connection_get_is_connected)(BurinDBusConnection *);
typedef BurinDBusBool (*pfn_dbus_connection_register_object_path)(
    BurinDBusConnection *, const char *, const BurinDBusObjectPathVTable *, void *
);
typedef BurinDBusBool (*pfn_dbus_connection_unregister_object_path)(BurinDBusConnection *, const char *);
typedef BurinDBusMessage *(*pfn_dbus_connection_send_with_reply_and_block)(
    BurinDBusConnection *, BurinDBusMessage *, int, BurinDBusError *
);
typedef BurinDBusBool (*pfn_dbus_connection_send)(BurinDBusConnection *, BurinDBusMessage *, uint32_t *);
typedef void (*pfn_dbus_connection_flush)(BurinDBusConnection *);
typedef BurinDBusBool (*pfn_dbus_connection_read_write)(BurinDBusConnection *, int);
typedef int (*pfn_dbus_connection_dispatch)(BurinDBusConnection *);
typedef int (*pfn_dbus_connection_get_dispatch_status)(BurinDBusConnection *);
typedef BurinDBusMessage *(*pfn_dbus_message_new_method_call)(
    const char *, const char *, const char *, const char *
);
typedef BurinDBusMessage *(*pfn_dbus_message_new_method_return)(BurinDBusMessage *);
typedef BurinDBusMessage *(*pfn_dbus_message_new_error)(BurinDBusMessage *, const char *, const char *);
typedef BurinDBusMessage *(*pfn_dbus_message_new_signal)(const char *, const char *, const char *);
typedef void (*pfn_dbus_message_unref)(BurinDBusMessage *);
typedef BurinDBusBool (*pfn_dbus_message_is_method_call)(BurinDBusMessage *, const char *, const char *);
typedef BurinDBusBool (*pfn_dbus_message_iter_init)(BurinDBusMessage *, BurinDBusMessageIter *);
typedef void (*pfn_dbus_message_iter_init_append)(BurinDBusMessage *, BurinDBusMessageIter *);
typedef int (*pfn_dbus_message_iter_get_arg_type)(BurinDBusMessageIter *);
typedef void (*pfn_dbus_message_iter_get_basic)(BurinDBusMessageIter *, void *);
typedef BurinDBusBool (*pfn_dbus_message_iter_next)(BurinDBusMessageIter *);
typedef void (*pfn_dbus_message_iter_recurse)(BurinDBusMessageIter *, BurinDBusMessageIter *);
typedef BurinDBusBool (*pfn_dbus_message_iter_append_basic)(BurinDBusMessageIter *, int, const void *);
typedef BurinDBusBool (*pfn_dbus_message_iter_open_container)(
    BurinDBusMessageIter *, int, const char *, BurinDBusMessageIter *
);
typedef BurinDBusBool (*pfn_dbus_message_iter_close_container)(
    BurinDBusMessageIter *, BurinDBusMessageIter *
);

typedef struct {
    void                                         *lib;
    int                                           loaded;
    pfn_dbus_error_init                           error_init;
    pfn_dbus_error_free                           error_free;
    pfn_dbus_error_is_set                         error_is_set;
    pfn_dbus_bus_get_private                      bus_get_private;
    pfn_dbus_bus_get_unique_name                  bus_get_unique_name;
    pfn_dbus_connection_set_exit_on_disconnect    set_exit_on_disconnect;
    pfn_dbus_connection_close                     connection_close;
    pfn_dbus_connection_unref                     connection_unref;
    pfn_dbus_connection_get_is_connected          get_is_connected;
    pfn_dbus_connection_register_object_path      register_object_path;
    pfn_dbus_connection_unregister_object_path    unregister_object_path;
    pfn_dbus_connection_send_with_reply_and_block send_with_reply_and_block;
    pfn_dbus_connection_send                      connection_send;
    pfn_dbus_connection_flush                     connection_flush;
    pfn_dbus_connection_read_write                read_write;
    pfn_dbus_connection_dispatch                  dispatch;
    pfn_dbus_connection_get_dispatch_status       get_dispatch_status;
    pfn_dbus_message_new_method_call              message_new_method_call;
    pfn_dbus_message_new_method_return            message_new_method_return;
    pfn_dbus_message_new_error                    message_new_error;
    pfn_dbus_message_new_signal                   message_new_signal;
    pfn_dbus_message_unref                        message_unref;
    pfn_dbus_message_is_method_call               message_is_method_call;
    pfn_dbus_message_iter_init                    iter_init;
    pfn_dbus_message_iter_init_append             iter_init_append;
    pfn_dbus_message_iter_get_arg_type            iter_get_arg_type;
    pfn_dbus_message_iter_get_basic               iter_get_basic;
    pfn_dbus_message_iter_next                    iter_next;
    pfn_dbus_message_iter_recurse                 iter_recurse;
    pfn_dbus_message_iter_append_basic            iter_append_basic;
    pfn_dbus_message_iter_open_container          iter_open_container;
    pfn_dbus_message_iter_close_container         iter_close_container;
} BurinDBusApi;

static BurinDBusApi g_dbus_api;

static int burin_tray_ensure_dbus_api(void) {
    if (g_dbus_api.loaded) return g_dbus_api.lib != NULL ? 0 : -1;
    g_dbus_api.loaded = 1;

    void *lib = dlopen("libdbus-1.so.3", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) lib = dlopen("libdbus-1.so", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) return -1;

    g_dbus_api.error_init                = (pfn_dbus_error_init)dlsym(lib, "dbus_error_init");
    g_dbus_api.error_free                = (pfn_dbus_error_free)dlsym(lib, "dbus_error_free");
    g_dbus_api.error_is_set              = (pfn_dbus_error_is_set)dlsym(lib, "dbus_error_is_set");
    g_dbus_api.bus_get_private           = (pfn_dbus_bus_get_private)dlsym(lib, "dbus_bus_get_private");
    g_dbus_api.bus_get_unique_name       = (pfn_dbus_bus_get_unique_name)dlsym(lib, "dbus_bus_get_unique_name");
    g_dbus_api.set_exit_on_disconnect    = (pfn_dbus_connection_set_exit_on_disconnect)dlsym(lib, "dbus_connection_set_exit_on_disconnect");
    g_dbus_api.connection_close          = (pfn_dbus_connection_close)dlsym(lib, "dbus_connection_close");
    g_dbus_api.connection_unref          = (pfn_dbus_connection_unref)dlsym(lib, "dbus_connection_unref");
    g_dbus_api.get_is_connected          = (pfn_dbus_connection_get_is_connected)dlsym(lib, "dbus_connection_get_is_connected");
    g_dbus_api.register_object_path      = (pfn_dbus_connection_register_object_path)dlsym(lib, "dbus_connection_register_object_path");
    g_dbus_api.unregister_object_path    = (pfn_dbus_connection_unregister_object_path)dlsym(lib, "dbus_connection_unregister_object_path");
    g_dbus_api.send_with_reply_and_block = (pfn_dbus_connection_send_with_reply_and_block)dlsym(lib, "dbus_connection_send_with_reply_and_block");
    g_dbus_api.connection_send           = (pfn_dbus_connection_send)dlsym(lib, "dbus_connection_send");
    g_dbus_api.connection_flush          = (pfn_dbus_connection_flush)dlsym(lib, "dbus_connection_flush");
    g_dbus_api.read_write                = (pfn_dbus_connection_read_write)dlsym(lib, "dbus_connection_read_write");
    g_dbus_api.dispatch                  = (pfn_dbus_connection_dispatch)dlsym(lib, "dbus_connection_dispatch");
    g_dbus_api.get_dispatch_status       = (pfn_dbus_connection_get_dispatch_status)dlsym(lib, "dbus_connection_get_dispatch_status");
    g_dbus_api.message_new_method_call   = (pfn_dbus_message_new_method_call)dlsym(lib, "dbus_message_new_method_call");
    g_dbus_api.message_new_method_return = (pfn_dbus_message_new_method_return)dlsym(lib, "dbus_message_new_method_return");
    g_dbus_api.message_new_error         = (pfn_dbus_message_new_error)dlsym(lib, "dbus_message_new_error");
    g_dbus_api.message_new_signal        = (pfn_dbus_message_new_signal)dlsym(lib, "dbus_message_new_signal");
    g_dbus_api.message_unref             = (pfn_dbus_message_unref)dlsym(lib, "dbus_message_unref");
    g_dbus_api.message_is_method_call    = (pfn_dbus_message_is_method_call)dlsym(lib, "dbus_message_is_method_call");
    g_dbus_api.iter_init                 = (pfn_dbus_message_iter_init)dlsym(lib, "dbus_message_iter_init");
    g_dbus_api.iter_init_append          = (pfn_dbus_message_iter_init_append)dlsym(lib, "dbus_message_iter_init_append");
    g_dbus_api.iter_get_arg_type         = (pfn_dbus_message_iter_get_arg_type)dlsym(lib, "dbus_message_iter_get_arg_type");
    g_dbus_api.iter_get_basic            = (pfn_dbus_message_iter_get_basic)dlsym(lib, "dbus_message_iter_get_basic");
    g_dbus_api.iter_next                 = (pfn_dbus_message_iter_next)dlsym(lib, "dbus_message_iter_next");
    g_dbus_api.iter_recurse              = (pfn_dbus_message_iter_recurse)dlsym(lib, "dbus_message_iter_recurse");
    g_dbus_api.iter_append_basic         = (pfn_dbus_message_iter_append_basic)dlsym(lib, "dbus_message_iter_append_basic");
    g_dbus_api.iter_open_container       = (pfn_dbus_message_iter_open_container)dlsym(lib, "dbus_message_iter_open_container");
    g_dbus_api.iter_close_container      = (pfn_dbus_message_iter_close_container)dlsym(lib, "dbus_message_iter_close_container");

    if (!g_dbus_api.error_init || !g_dbus_api.error_free || !g_dbus_api.error_is_set ||
        !g_dbus_api.bus_get_private || !g_dbus_api.bus_get_unique_name ||
        !g_dbus_api.set_exit_on_disconnect || !g_dbus_api.connection_close ||
        !g_dbus_api.connection_unref || !g_dbus_api.get_is_connected ||
        !g_dbus_api.register_object_path || !g_dbus_api.unregister_object_path ||
        !g_dbus_api.send_with_reply_and_block || !g_dbus_api.connection_send ||
        !g_dbus_api.connection_flush || !g_dbus_api.read_write || !g_dbus_api.dispatch ||
        !g_dbus_api.get_dispatch_status || !g_dbus_api.message_new_method_call ||
        !g_dbus_api.message_new_method_return || !g_dbus_api.message_new_error ||
        !g_dbus_api.message_new_signal || !g_dbus_api.message_unref ||
        !g_dbus_api.message_is_method_call || !g_dbus_api.iter_init ||
        !g_dbus_api.iter_init_append || !g_dbus_api.iter_get_arg_type ||
        !g_dbus_api.iter_get_basic || !g_dbus_api.iter_next || !g_dbus_api.iter_recurse ||
        !g_dbus_api.iter_append_basic || !g_dbus_api.iter_open_container ||
        !g_dbus_api.iter_close_container)
    {
        dlclose(lib);
        memset(&g_dbus_api, 0, sizeof(g_dbus_api));
        g_dbus_api.loaded = 1;
        return -1;
    }

    g_dbus_api.lib = lib;
    return 0;
}

/* =========================================================================
 * Minimal libX11.so.6 XEmbed System Tray ABI Definitions (loaded via dlopen)
 * ========================================================================= */

typedef struct BurinX11Display BurinX11Display;
typedef unsigned long          BurinX11Window;
typedef unsigned long          BurinX11Atom;

#define BURIN_X11_NONE                   0UL
#define BURIN_X11_BUTTON_PRESS           4
#define BURIN_X11_CLIENT_MESSAGE         33
#define BURIN_X11_BUTTON_PRESS_MASK      (1L << 2)
#define BURIN_X11_EXPOSURE_MASK          (1L << 15)
#define BURIN_X11_PROP_MODE_REPLACE      0
#define BURIN_X11_XA_CARDINAL            ((BurinX11Atom)6UL)
#define BURIN_XEMBED_MAPPED              (1L << 0)
#define BURIN_SYSTEM_TRAY_REQUEST_DOCK   0L

typedef struct {
    int              type;
    unsigned long    serial;
    int              send_event;
    BurinX11Display *display;
    BurinX11Window   window;
    BurinX11Atom     message_type;
    int              format;
    union {
        char  b[20];
        short s[10];
        long  l[5];
    } data;
} BurinX11ClientMessageEvent;

typedef struct {
    int              type;
    unsigned long    serial;
    int              send_event;
    BurinX11Display *display;
    BurinX11Window   window;
    BurinX11Window   root;
    BurinX11Window   subwindow;
    unsigned long    time;
    int              x;
    int              y;
    int              x_root;
    int              y_root;
    unsigned int     state;
    unsigned int     button;
    int              same_screen;
} BurinX11ButtonEvent;

typedef union {
    int                        type;
    BurinX11ClientMessageEvent xclient;
    BurinX11ButtonEvent        xbutton;
    long                       pad[24];
} BurinX11Event;

typedef BurinX11Display *(*pfn_XOpenDisplay)(const char *);
typedef int (*pfn_XCloseDisplay)(BurinX11Display *);
typedef int (*pfn_XDefaultScreen)(BurinX11Display *);
typedef BurinX11Window (*pfn_XRootWindow)(BurinX11Display *, int);
typedef BurinX11Atom (*pfn_XInternAtom)(BurinX11Display *, const char *, int);
typedef BurinX11Window (*pfn_XGetSelectionOwner)(BurinX11Display *, BurinX11Atom);
typedef BurinX11Window (*pfn_XCreateSimpleWindow)(
    BurinX11Display *, BurinX11Window, int, int, unsigned int, unsigned int,
    unsigned int, unsigned long, unsigned long
);
typedef int (*pfn_XDestroyWindow)(BurinX11Display *, BurinX11Window);
typedef int (*pfn_XChangeProperty)(
    BurinX11Display *, BurinX11Window, BurinX11Atom, BurinX11Atom,
    int, int, const unsigned char *, int
);
typedef int (*pfn_XSelectInput)(BurinX11Display *, BurinX11Window, long);
typedef int (*pfn_XSendEvent)(BurinX11Display *, BurinX11Window, int, long, BurinX11Event *);
typedef int (*pfn_XFlush)(BurinX11Display *);
typedef int (*pfn_XPending)(BurinX11Display *);
typedef int (*pfn_XNextEvent)(BurinX11Display *, BurinX11Event *);

typedef struct {
    void                    *lib;
    int                      loaded;
    pfn_XOpenDisplay         open_display;
    pfn_XCloseDisplay        close_display;
    pfn_XDefaultScreen       default_screen;
    pfn_XRootWindow          root_window;
    pfn_XInternAtom          intern_atom;
    pfn_XGetSelectionOwner   get_selection_owner;
    pfn_XCreateSimpleWindow  create_simple_window;
    pfn_XDestroyWindow       destroy_window;
    pfn_XChangeProperty      change_property;
    pfn_XSelectInput         select_input;
    pfn_XSendEvent           send_event;
    pfn_XFlush               flush;
    pfn_XPending             pending;
    pfn_XNextEvent           next_event;
} BurinX11Api;

static BurinX11Api g_x11_api;

static int burin_tray_ensure_x11_api(void) {
    if (g_x11_api.loaded) return g_x11_api.lib != NULL ? 0 : -1;
    g_x11_api.loaded = 1;

    void *lib = dlopen("libX11.so.6", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) lib = dlopen("libX11.so", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) return -1;

    g_x11_api.open_display         = (pfn_XOpenDisplay)dlsym(lib, "XOpenDisplay");
    g_x11_api.close_display        = (pfn_XCloseDisplay)dlsym(lib, "XCloseDisplay");
    g_x11_api.default_screen       = (pfn_XDefaultScreen)dlsym(lib, "XDefaultScreen");
    g_x11_api.root_window          = (pfn_XRootWindow)dlsym(lib, "XRootWindow");
    g_x11_api.intern_atom          = (pfn_XInternAtom)dlsym(lib, "XInternAtom");
    g_x11_api.get_selection_owner  = (pfn_XGetSelectionOwner)dlsym(lib, "XGetSelectionOwner");
    g_x11_api.create_simple_window = (pfn_XCreateSimpleWindow)dlsym(lib, "XCreateSimpleWindow");
    g_x11_api.destroy_window       = (pfn_XDestroyWindow)dlsym(lib, "XDestroyWindow");
    g_x11_api.change_property      = (pfn_XChangeProperty)dlsym(lib, "XChangeProperty");
    g_x11_api.select_input         = (pfn_XSelectInput)dlsym(lib, "XSelectInput");
    g_x11_api.send_event           = (pfn_XSendEvent)dlsym(lib, "XSendEvent");
    g_x11_api.flush                = (pfn_XFlush)dlsym(lib, "XFlush");
    g_x11_api.pending              = (pfn_XPending)dlsym(lib, "XPending");
    g_x11_api.next_event           = (pfn_XNextEvent)dlsym(lib, "XNextEvent");

    if (!g_x11_api.open_display || !g_x11_api.close_display || !g_x11_api.default_screen ||
        !g_x11_api.root_window || !g_x11_api.intern_atom || !g_x11_api.get_selection_owner ||
        !g_x11_api.create_simple_window || !g_x11_api.destroy_window || !g_x11_api.change_property ||
        !g_x11_api.select_input || !g_x11_api.send_event || !g_x11_api.flush ||
        !g_x11_api.pending || !g_x11_api.next_event)
    {
        dlclose(lib);
        memset(&g_x11_api, 0, sizeof(g_x11_api));
        g_x11_api.loaded = 1;
        return -1;
    }

    g_x11_api.lib = lib;
    return 0;
}

/* =========================================================================
 * Bounded Static Tray State
 * ========================================================================= */

#define BURIN_TRAY_APP_ID_CAP  128U
#define BURIN_TRAY_TOOLTIP_CAP 256U
#define BURIN_TRAY_LABEL_CAP   128U

typedef struct {
    uint32_t id;
    char     label[BURIN_TRAY_LABEL_CAP];
    uint8_t  checked;
    uint8_t  enabled;
    uint8_t  is_separator;
} BurinLinuxTrayMenuSlot;

typedef struct {
    BurinLinuxTrayBackend       backend;
    char                        app_id[BURIN_TRAY_APP_ID_CAP];
    char                        tooltip[BURIN_TRAY_TOOLTIP_CAP];
    BurinLinuxTrayMenuSlot      menu[BURIN_DESKTOP_MAX_STATUS_ITEMS];
    size_t                      menu_count;
    uint32_t                    menu_revision;
    BurinDesktopStatusCommandFn callback;
    void                       *user_data;
    int                         events_dispatched_in_poll;
    int                         in_dispatch;
    int                         pending_destroy;
    /* SNI D-Bus handles */
    BurinDBusConnection        *dbus_conn;
    int                         sni_path_registered;
    int                         menu_path_registered;
    /* X11 XEmbed handles */
    BurinX11Display            *x11_display;
    BurinX11Window              x11_window;
} BurinLinuxTrayState;

static BurinLinuxTrayState g_linux_tray;

static void burin_tray_copy_utf8(char *dst, size_t dst_cap, const char *src) {
    if (!dst || dst_cap == 0) return;
    if (!src) {
        dst[0] = '\0';
        return;
    }
    size_t n = strlen(src);
    if (n >= dst_cap) {
        n = dst_cap - 1U;
        while (n > 0 && (((unsigned char)src[n]) & 0xC0U) == 0x80U) {
            n--;
        }
    }
    if (n > 0) memcpy(dst, src, n);
    dst[n] = '\0';
}

static void burin_tray_dispatch_command(uint32_t command_id) {
    g_linux_tray.events_dispatched_in_poll++;
    if (g_linux_tray.callback) {
        g_linux_tray.callback(g_linux_tray.user_data, command_id);
    }
}

/* =========================================================================
 * D-Bus Serialization Helpers (StatusNotifierItem & com.canonical.dbusmenu)
 * ========================================================================= */

static int burin_dbus_append_variant_string(BurinDBusMessageIter *parent, const char *value) {
    BurinDBusMessageIter var;
    const char *s = value ? value : "";
    if (!g_dbus_api.iter_open_container(parent, BURIN_DBUS_TYPE_VARIANT, "s", &var)) return -1;
    if (!g_dbus_api.iter_append_basic(&var, BURIN_DBUS_TYPE_STRING, &s)) return -1;
    if (!g_dbus_api.iter_close_container(parent, &var)) return -1;
    return 0;
}

static int burin_dbus_append_variant_object_path(BurinDBusMessageIter *parent, const char *path) {
    BurinDBusMessageIter var;
    const char *p = path ? path : "/";
    if (!g_dbus_api.iter_open_container(parent, BURIN_DBUS_TYPE_VARIANT, "o", &var)) return -1;
    if (!g_dbus_api.iter_append_basic(&var, BURIN_DBUS_TYPE_OBJECT_PATH, &p)) return -1;
    if (!g_dbus_api.iter_close_container(parent, &var)) return -1;
    return 0;
}

static int burin_dbus_append_variant_bool(BurinDBusMessageIter *parent, int value) {
    BurinDBusMessageIter var;
    BurinDBusBool b = value ? 1U : 0U;
    if (!g_dbus_api.iter_open_container(parent, BURIN_DBUS_TYPE_VARIANT, "b", &var)) return -1;
    if (!g_dbus_api.iter_append_basic(&var, BURIN_DBUS_TYPE_BOOLEAN, &b)) return -1;
    if (!g_dbus_api.iter_close_container(parent, &var)) return -1;
    return 0;
}

static int burin_dbus_append_variant_int32(BurinDBusMessageIter *parent, int32_t value) {
    BurinDBusMessageIter var;
    if (!g_dbus_api.iter_open_container(parent, BURIN_DBUS_TYPE_VARIANT, "i", &var)) return -1;
    if (!g_dbus_api.iter_append_basic(&var, BURIN_DBUS_TYPE_INT32, &value)) return -1;
    if (!g_dbus_api.iter_close_container(parent, &var)) return -1;
    return 0;
}

static int burin_dbus_append_variant_uint32(BurinDBusMessageIter *parent, uint32_t value) {
    BurinDBusMessageIter var;
    if (!g_dbus_api.iter_open_container(parent, BURIN_DBUS_TYPE_VARIANT, "u", &var)) return -1;
    if (!g_dbus_api.iter_append_basic(&var, BURIN_DBUS_TYPE_UINT32, &value)) return -1;
    if (!g_dbus_api.iter_close_container(parent, &var)) return -1;
    return 0;
}

static int burin_dbus_append_dict_string(BurinDBusMessageIter *dict, const char *key, const char *val) {
    BurinDBusMessageIter entry;
    if (!g_dbus_api.iter_open_container(dict, BURIN_DBUS_TYPE_DICT_ENTRY, NULL, &entry)) return -1;
    if (!g_dbus_api.iter_append_basic(&entry, BURIN_DBUS_TYPE_STRING, &key)) return -1;
    if (burin_dbus_append_variant_string(&entry, val) != 0) return -1;
    if (!g_dbus_api.iter_close_container(dict, &entry)) return -1;
    return 0;
}

static int burin_dbus_append_dict_bool(BurinDBusMessageIter *dict, const char *key, int val) {
    BurinDBusMessageIter entry;
    if (!g_dbus_api.iter_open_container(dict, BURIN_DBUS_TYPE_DICT_ENTRY, NULL, &entry)) return -1;
    if (!g_dbus_api.iter_append_basic(&entry, BURIN_DBUS_TYPE_STRING, &key)) return -1;
    if (burin_dbus_append_variant_bool(&entry, val) != 0) return -1;
    if (!g_dbus_api.iter_close_container(dict, &entry)) return -1;
    return 0;
}

static int burin_dbus_append_dict_int32(BurinDBusMessageIter *dict, const char *key, int32_t val) {
    BurinDBusMessageIter entry;
    if (!g_dbus_api.iter_open_container(dict, BURIN_DBUS_TYPE_DICT_ENTRY, NULL, &entry)) return -1;
    if (!g_dbus_api.iter_append_basic(&entry, BURIN_DBUS_TYPE_STRING, &key)) return -1;
    if (burin_dbus_append_variant_int32(&entry, val) != 0) return -1;
    if (!g_dbus_api.iter_close_container(dict, &entry)) return -1;
    return 0;
}

static int burin_dbus_append_dict_uint32(BurinDBusMessageIter *dict, const char *key, uint32_t val) {
    BurinDBusMessageIter entry;
    if (!g_dbus_api.iter_open_container(dict, BURIN_DBUS_TYPE_DICT_ENTRY, NULL, &entry)) return -1;
    if (!g_dbus_api.iter_append_basic(&entry, BURIN_DBUS_TYPE_STRING, &key)) return -1;
    if (burin_dbus_append_variant_uint32(&entry, val) != 0) return -1;
    if (!g_dbus_api.iter_close_container(dict, &entry)) return -1;
    return 0;
}

static int burin_dbus_append_dict_object_path(BurinDBusMessageIter *dict, const char *key, const char *path) {
    BurinDBusMessageIter entry;
    if (!g_dbus_api.iter_open_container(dict, BURIN_DBUS_TYPE_DICT_ENTRY, NULL, &entry)) return -1;
    if (!g_dbus_api.iter_append_basic(&entry, BURIN_DBUS_TYPE_STRING, &key)) return -1;
    if (burin_dbus_append_variant_object_path(&entry, path) != 0) return -1;
    if (!g_dbus_api.iter_close_container(dict, &entry)) return -1;
    return 0;
}

static int burin_dbus_append_sni_tooltip_variant(BurinDBusMessageIter *parent) {
    /* StatusNotifierItem ToolTip signature: (sa(iiay)ss) */
    BurinDBusMessageIter var, st, pixmap_arr;
    const char *icon_name = "";
    const char *title = g_linux_tray.tooltip[0] ? g_linux_tray.tooltip : g_linux_tray.app_id;
    const char *desc = "";
    if (!g_dbus_api.iter_open_container(parent, BURIN_DBUS_TYPE_VARIANT, "(sa(iiay)ss)", &var)) return -1;
    if (!g_dbus_api.iter_open_container(&var, BURIN_DBUS_TYPE_STRUCT, NULL, &st)) return -1;
    if (!g_dbus_api.iter_append_basic(&st, BURIN_DBUS_TYPE_STRING, &icon_name)) return -1;
    if (!g_dbus_api.iter_open_container(&st, BURIN_DBUS_TYPE_ARRAY, "(iiay)", &pixmap_arr)) return -1;
    if (!g_dbus_api.iter_close_container(&st, &pixmap_arr)) return -1;
    if (!g_dbus_api.iter_append_basic(&st, BURIN_DBUS_TYPE_STRING, &title)) return -1;
    if (!g_dbus_api.iter_append_basic(&st, BURIN_DBUS_TYPE_STRING, &desc)) return -1;
    if (!g_dbus_api.iter_close_container(&var, &st)) return -1;
    if (!g_dbus_api.iter_close_container(parent, &var)) return -1;
    return 0;
}

static void burin_dbus_send_and_unref(BurinDBusConnection *conn, BurinDBusMessage *msg) {
    if (!conn || !msg) return;
    (void)g_dbus_api.connection_send(conn, msg, NULL);
    g_dbus_api.connection_flush(conn);
    g_dbus_api.message_unref(msg);
}

static void burin_dbus_emit_sni_signal(const char *member) {
    if (!g_linux_tray.dbus_conn || !member) return;
    BurinDBusMessage *sig = g_dbus_api.message_new_signal(
        "/StatusNotifierItem",
        "org.kde.StatusNotifierItem",
        member
    );
    if (!sig) return;
    burin_dbus_send_and_unref(g_linux_tray.dbus_conn, sig);
}

static void burin_dbus_emit_menu_layout_updated(void) {
    if (!g_linux_tray.dbus_conn) return;
    BurinDBusMessage *sig = g_dbus_api.message_new_signal(
        "/MenuBar",
        "com.canonical.dbusmenu",
        "LayoutUpdated"
    );
    if (!sig) return;
    BurinDBusMessageIter iter;
    g_dbus_api.iter_init_append(sig, &iter);
    uint32_t rev = g_linux_tray.menu_revision;
    int32_t parent_id = 0;
    if (g_dbus_api.iter_append_basic(&iter, BURIN_DBUS_TYPE_UINT32, &rev) &&
        g_dbus_api.iter_append_basic(&iter, BURIN_DBUS_TYPE_INT32, &parent_id))
    {
        burin_dbus_send_and_unref(g_linux_tray.dbus_conn, sig);
    } else {
        g_dbus_api.message_unref(sig);
    }
}

/* =========================================================================
 * /StatusNotifierItem Object Handler
 * ========================================================================= */

static const char *const k_sni_introspect_xml =
    "<!DOCTYPE node PUBLIC \"-//freedesktop//DTD D-BUS Object Introspection 1.0//EN\"\n"
    " \"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd\">\n"
    "<node>\n"
    "  <interface name=\"org.kde.StatusNotifierItem\">\n"
    "    <property name=\"Category\" type=\"s\" access=\"read\"/>\n"
    "    <property name=\"Id\" type=\"s\" access=\"read\"/>\n"
    "    <property name=\"Title\" type=\"s\" access=\"read\"/>\n"
    "    <property name=\"Status\" type=\"s\" access=\"read\"/>\n"
    "    <property name=\"IconName\" type=\"s\" access=\"read\"/>\n"
    "    <property name=\"ItemIsMenu\" type=\"b\" access=\"read\"/>\n"
    "    <property name=\"Menu\" type=\"o\" access=\"read\"/>\n"
    "    <property name=\"ToolTip\" type=\"(sa(iiay)ss)\" access=\"read\"/>\n"
    "    <method name=\"Activate\"><arg name=\"x\" type=\"i\" direction=\"in\"/><arg name=\"y\" type=\"i\" direction=\"in\"/></method>\n"
    "    <method name=\"SecondaryActivate\"><arg name=\"x\" type=\"i\" direction=\"in\"/><arg name=\"y\" type=\"i\" direction=\"in\"/></method>\n"
    "    <method name=\"ContextMenu\"><arg name=\"x\" type=\"i\" direction=\"in\"/><arg name=\"y\" type=\"i\" direction=\"in\"/></method>\n"
    "    <method name=\"Scroll\"><arg name=\"delta\" type=\"i\" direction=\"in\"/><arg name=\"orientation\" type=\"s\" direction=\"in\"/></method>\n"
    "    <signal name=\"NewTitle\"/>\n"
    "    <signal name=\"NewIcon\"/>\n"
    "    <signal name=\"NewToolTip\"/>\n"
    "    <signal name=\"NewStatus\"><arg name=\"status\" type=\"s\"/></signal>\n"
    "  </interface>\n"
    "  <interface name=\"org.freedesktop.DBus.Properties\">\n"
    "    <method name=\"Get\"><arg name=\"interface\" type=\"s\" direction=\"in\"/><arg name=\"property\" type=\"s\" direction=\"in\"/><arg name=\"value\" type=\"v\" direction=\"out\"/></method>\n"
    "    <method name=\"GetAll\"><arg name=\"interface\" type=\"s\" direction=\"in\"/><arg name=\"properties\" type=\"a{sv}\" direction=\"out\"/></method>\n"
    "  </interface>\n"
    "  <interface name=\"org.freedesktop.DBus.Introspectable\">\n"
    "    <method name=\"Introspect\"><arg name=\"xml\" type=\"s\" direction=\"out\"/></method>\n"
    "  </interface>\n"
    "</node>\n";

static int burin_sni_append_property(BurinDBusMessageIter *out, const char *prop) {
    const char *title = g_linux_tray.tooltip[0] ? g_linux_tray.tooltip : g_linux_tray.app_id;
    if (strcmp(prop, "Category") == 0) return burin_dbus_append_variant_string(out, "ApplicationStatus");
    if (strcmp(prop, "Id") == 0) return burin_dbus_append_variant_string(out, g_linux_tray.app_id);
    if (strcmp(prop, "Title") == 0) return burin_dbus_append_variant_string(out, title);
    if (strcmp(prop, "Status") == 0) return burin_dbus_append_variant_string(out, "Active");
    if (strcmp(prop, "IconName") == 0) return burin_dbus_append_variant_string(out, "application-x-executable");
    if (strcmp(prop, "ItemIsMenu") == 0) return burin_dbus_append_variant_bool(out, 0);
    if (strcmp(prop, "Menu") == 0) return burin_dbus_append_variant_object_path(out, "/MenuBar");
    if (strcmp(prop, "ToolTip") == 0) return burin_dbus_append_sni_tooltip_variant(out);
    if (strcmp(prop, "WindowId") == 0) return burin_dbus_append_variant_uint32(out, 0U);
    return -1;
}

static int burin_sni_handle_message(BurinDBusConnection *conn, BurinDBusMessage *msg, void *user_data) {
    (void)user_data;

    if (g_dbus_api.message_is_method_call(msg, "org.freedesktop.DBus.Introspectable", "Introspect")) {
        BurinDBusMessage *reply = g_dbus_api.message_new_method_return(msg);
        if (!reply) return BURIN_DBUS_HANDLER_RESULT_HANDLED;
        BurinDBusMessageIter out;
        g_dbus_api.iter_init_append(reply, &out);
        const char *xml = k_sni_introspect_xml;
        (void)g_dbus_api.iter_append_basic(&out, BURIN_DBUS_TYPE_STRING, &xml);
        burin_dbus_send_and_unref(conn, reply);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    if (g_dbus_api.message_is_method_call(msg, "org.kde.StatusNotifierItem", "Activate") ||
        g_dbus_api.message_is_method_call(msg, "org.kde.StatusNotifierItem", "SecondaryActivate"))
    {
        BurinDBusMessage *reply = g_dbus_api.message_new_method_return(msg);
        if (reply) burin_dbus_send_and_unref(conn, reply);
        burin_tray_dispatch_command(0U);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    if (g_dbus_api.message_is_method_call(msg, "org.kde.StatusNotifierItem", "ContextMenu") ||
        g_dbus_api.message_is_method_call(msg, "org.kde.StatusNotifierItem", "Scroll"))
    {
        BurinDBusMessage *reply = g_dbus_api.message_new_method_return(msg);
        if (reply) burin_dbus_send_and_unref(conn, reply);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    if (g_dbus_api.message_is_method_call(msg, "org.freedesktop.DBus.Properties", "Get")) {
        BurinDBusMessageIter in;
        const char *iface = NULL;
        const char *prop = NULL;
        if (g_dbus_api.iter_init(msg, &in) &&
            g_dbus_api.iter_get_arg_type(&in) == BURIN_DBUS_TYPE_STRING)
        {
            g_dbus_api.iter_get_basic(&in, &iface);
            if (g_dbus_api.iter_next(&in) &&
                g_dbus_api.iter_get_arg_type(&in) == BURIN_DBUS_TYPE_STRING)
            {
                g_dbus_api.iter_get_basic(&in, &prop);
            }
        }
        BurinDBusMessage *reply = NULL;
        if (iface && prop && strcmp(iface, "org.kde.StatusNotifierItem") == 0) {
            reply = g_dbus_api.message_new_method_return(msg);
            if (reply) {
                BurinDBusMessageIter out;
                g_dbus_api.iter_init_append(reply, &out);
                if (burin_sni_append_property(&out, prop) != 0) {
                    g_dbus_api.message_unref(reply);
                    reply = g_dbus_api.message_new_error(
                        msg, "org.freedesktop.DBus.Error.UnknownProperty", "Unknown property"
                    );
                }
            }
        } else {
            reply = g_dbus_api.message_new_error(
                msg, "org.freedesktop.DBus.Error.UnknownProperty", "Unknown interface or property"
            );
        }
        if (reply) burin_dbus_send_and_unref(conn, reply);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    if (g_dbus_api.message_is_method_call(msg, "org.freedesktop.DBus.Properties", "GetAll")) {
        BurinDBusMessage *reply = g_dbus_api.message_new_method_return(msg);
        if (!reply) return BURIN_DBUS_HANDLER_RESULT_HANDLED;
        BurinDBusMessageIter out, dict, entry;
        const char *title = g_linux_tray.tooltip[0] ? g_linux_tray.tooltip : g_linux_tray.app_id;
        g_dbus_api.iter_init_append(reply, &out);
        if (g_dbus_api.iter_open_container(&out, BURIN_DBUS_TYPE_ARRAY, "{sv}", &dict)) {
            (void)burin_dbus_append_dict_string(&dict, "Category", "ApplicationStatus");
            (void)burin_dbus_append_dict_string(&dict, "Id", g_linux_tray.app_id);
            (void)burin_dbus_append_dict_string(&dict, "Title", title);
            (void)burin_dbus_append_dict_string(&dict, "Status", "Active");
            (void)burin_dbus_append_dict_string(&dict, "IconName", "application-x-executable");
            (void)burin_dbus_append_dict_bool(&dict, "ItemIsMenu", 0);
            (void)burin_dbus_append_dict_object_path(&dict, "Menu", "/MenuBar");
            if (g_dbus_api.iter_open_container(&dict, BURIN_DBUS_TYPE_DICT_ENTRY, NULL, &entry)) {
                const char *k = "ToolTip";
                (void)g_dbus_api.iter_append_basic(&entry, BURIN_DBUS_TYPE_STRING, &k);
                (void)burin_dbus_append_sni_tooltip_variant(&entry);
                (void)g_dbus_api.iter_close_container(&dict, &entry);
            }
            (void)g_dbus_api.iter_close_container(&out, &dict);
        }
        burin_dbus_send_and_unref(conn, reply);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    return BURIN_DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
}

/* =========================================================================
 * /MenuBar (com.canonical.dbusmenu) Object Handler
 * ========================================================================= */

static const char *const k_dbusmenu_introspect_xml =
    "<!DOCTYPE node PUBLIC \"-//freedesktop//DTD D-BUS Object Introspection 1.0//EN\"\n"
    " \"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd\">\n"
    "<node>\n"
    "  <interface name=\"com.canonical.dbusmenu\">\n"
    "    <property name=\"Version\" type=\"u\" access=\"read\"/>\n"
    "    <property name=\"TextDirection\" type=\"s\" access=\"read\"/>\n"
    "    <property name=\"Status\" type=\"s\" access=\"read\"/>\n"
    "    <method name=\"GetLayout\">\n"
    "      <arg name=\"parentId\" type=\"i\" direction=\"in\"/>\n"
    "      <arg name=\"recursionDepth\" type=\"i\" direction=\"in\"/>\n"
    "      <arg name=\"propertyNames\" type=\"as\" direction=\"in\"/>\n"
    "      <arg name=\"revision\" type=\"u\" direction=\"out\"/>\n"
    "      <arg name=\"layout\" type=\"(ia{sv}av)\" direction=\"out\"/>\n"
    "    </method>\n"
    "    <method name=\"GetGroupProperties\">\n"
    "      <arg name=\"ids\" type=\"ai\" direction=\"in\"/>\n"
    "      <arg name=\"propertyNames\" type=\"as\" direction=\"in\"/>\n"
    "      <arg name=\"properties\" type=\"a(ia{sv})\" direction=\"out\"/>\n"
    "    </method>\n"
    "    <method name=\"GetProperty\">\n"
    "      <arg name=\"id\" type=\"i\" direction=\"in\"/>\n"
    "      <arg name=\"name\" type=\"s\" direction=\"in\"/>\n"
    "      <arg name=\"value\" type=\"v\" direction=\"out\"/>\n"
    "    </method>\n"
    "    <method name=\"Event\">\n"
    "      <arg name=\"id\" type=\"i\" direction=\"in\"/>\n"
    "      <arg name=\"eventId\" type=\"s\" direction=\"in\"/>\n"
    "      <arg name=\"data\" type=\"v\" direction=\"in\"/>\n"
    "      <arg name=\"timestamp\" type=\"u\" direction=\"in\"/>\n"
    "    </method>\n"
    "    <method name=\"EventGroup\">\n"
    "      <arg name=\"events\" type=\"a(isvu)\" direction=\"in\"/>\n"
    "      <arg name=\"idErrors\" type=\"ai\" direction=\"out\"/>\n"
    "    </method>\n"
    "    <method name=\"AboutToShow\">\n"
    "      <arg name=\"id\" type=\"i\" direction=\"in\"/>\n"
    "      <arg name=\"needUpdate\" type=\"b\" direction=\"out\"/>\n"
    "    </method>\n"
    "    <method name=\"AboutToShowGroup\">\n"
    "      <arg name=\"ids\" type=\"ai\" direction=\"in\"/>\n"
    "      <arg name=\"updatesNeeded\" type=\"ai\" direction=\"out\"/>\n"
    "      <arg name=\"idErrors\" type=\"ai\" direction=\"out\"/>\n"
    "    </method>\n"
    "    <signal name=\"LayoutUpdated\">\n"
    "      <arg name=\"revision\" type=\"u\"/>\n"
    "      <arg name=\"parent\" type=\"i\"/>\n"
    "    </signal>\n"
    "  </interface>\n"
    "  <interface name=\"org.freedesktop.DBus.Properties\">\n"
    "    <method name=\"Get\"><arg name=\"interface\" type=\"s\" direction=\"in\"/><arg name=\"property\" type=\"s\" direction=\"in\"/><arg name=\"value\" type=\"v\" direction=\"out\"/></method>\n"
    "    <method name=\"GetAll\"><arg name=\"interface\" type=\"s\" direction=\"in\"/><arg name=\"properties\" type=\"a{sv}\" direction=\"out\"/></method>\n"
    "  </interface>\n"
    "  <interface name=\"org.freedesktop.DBus.Introspectable\">\n"
    "    <method name=\"Introspect\"><arg name=\"xml\" type=\"s\" direction=\"out\"/></method>\n"
    "  </interface>\n"
    "</node>\n";

static const BurinLinuxTrayMenuSlot *burin_tray_find_menu_slot(int32_t item_id) {
    if (item_id <= 0) return NULL;
    for (size_t i = 0; i < g_linux_tray.menu_count; ++i) {
        if ((int32_t)g_linux_tray.menu[i].id == item_id) {
            return &g_linux_tray.menu[i];
        }
    }
    return NULL;
}

static int burin_dbusmenu_append_item_props(BurinDBusMessageIter *dict, const BurinLinuxTrayMenuSlot *slot) {
    if (slot->is_separator) {
        if (burin_dbus_append_dict_string(dict, "type", "separator") != 0) return -1;
        if (burin_dbus_append_dict_bool(dict, "visible", 1) != 0) return -1;
        return 0;
    }
    if (burin_dbus_append_dict_string(dict, "label", slot->label) != 0) return -1;
    if (burin_dbus_append_dict_bool(dict, "enabled", slot->enabled != 0) != 0) return -1;
    if (burin_dbus_append_dict_bool(dict, "visible", 1) != 0) return -1;
    if (slot->checked) {
        if (burin_dbus_append_dict_string(dict, "toggle-type", "checkmark") != 0) return -1;
        if (burin_dbus_append_dict_int32(dict, "toggle-state", 1) != 0) return -1;
    }
    return 0;
}

static int burin_dbusmenu_append_item_layout(BurinDBusMessageIter *parent_av, const BurinLinuxTrayMenuSlot *slot) {
    BurinDBusMessageIter var, st, dict, children;
    int32_t id = (int32_t)slot->id;
    if (!g_dbus_api.iter_open_container(parent_av, BURIN_DBUS_TYPE_VARIANT, "(ia{sv}av)", &var)) return -1;
    if (!g_dbus_api.iter_open_container(&var, BURIN_DBUS_TYPE_STRUCT, NULL, &st)) return -1;
    if (!g_dbus_api.iter_append_basic(&st, BURIN_DBUS_TYPE_INT32, &id)) return -1;
    if (!g_dbus_api.iter_open_container(&st, BURIN_DBUS_TYPE_ARRAY, "{sv}", &dict)) return -1;
    if (burin_dbusmenu_append_item_props(&dict, slot) != 0) return -1;
    if (!g_dbus_api.iter_close_container(&st, &dict)) return -1;
    if (!g_dbus_api.iter_open_container(&st, BURIN_DBUS_TYPE_ARRAY, "v", &children)) return -1;
    if (!g_dbus_api.iter_close_container(&st, &children)) return -1;
    if (!g_dbus_api.iter_close_container(&var, &st)) return -1;
    if (!g_dbus_api.iter_close_container(parent_av, &var)) return -1;
    return 0;
}

static void burin_dbusmenu_handle_event(int32_t item_id, const char *event_id) {
    if (!event_id || strcmp(event_id, "clicked") != 0) return;
    const BurinLinuxTrayMenuSlot *slot = burin_tray_find_menu_slot(item_id);
    if (!slot || slot->is_separator || !slot->enabled) return;
    burin_tray_dispatch_command(slot->id);
}

static int burin_dbusmenu_handle_message(BurinDBusConnection *conn, BurinDBusMessage *msg, void *user_data) {
    (void)user_data;

    if (g_dbus_api.message_is_method_call(msg, "org.freedesktop.DBus.Introspectable", "Introspect")) {
        BurinDBusMessage *reply = g_dbus_api.message_new_method_return(msg);
        if (!reply) return BURIN_DBUS_HANDLER_RESULT_HANDLED;
        BurinDBusMessageIter out;
        g_dbus_api.iter_init_append(reply, &out);
        const char *xml = k_dbusmenu_introspect_xml;
        (void)g_dbus_api.iter_append_basic(&out, BURIN_DBUS_TYPE_STRING, &xml);
        burin_dbus_send_and_unref(conn, reply);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    if (g_dbus_api.message_is_method_call(msg, "com.canonical.dbusmenu", "GetLayout")) {
        int32_t parent_id = 0;
        int32_t recursion_depth = -1;
        BurinDBusMessageIter in;
        if (g_dbus_api.iter_init(msg, &in) && g_dbus_api.iter_get_arg_type(&in) == BURIN_DBUS_TYPE_INT32) {
            g_dbus_api.iter_get_basic(&in, &parent_id);
            if (g_dbus_api.iter_next(&in) && g_dbus_api.iter_get_arg_type(&in) == BURIN_DBUS_TYPE_INT32) {
                g_dbus_api.iter_get_basic(&in, &recursion_depth);
            }
        }
        BurinDBusMessage *reply = g_dbus_api.message_new_method_return(msg);
        if (!reply) return BURIN_DBUS_HANDLER_RESULT_HANDLED;
        BurinDBusMessageIter out, st, dict, children;
        uint32_t rev = g_linux_tray.menu_revision;
        g_dbus_api.iter_init_append(reply, &out);
        (void)g_dbus_api.iter_append_basic(&out, BURIN_DBUS_TYPE_UINT32, &rev);
        if (g_dbus_api.iter_open_container(&out, BURIN_DBUS_TYPE_STRUCT, NULL, &st)) {
            (void)g_dbus_api.iter_append_basic(&st, BURIN_DBUS_TYPE_INT32, &parent_id);
            if (g_dbus_api.iter_open_container(&st, BURIN_DBUS_TYPE_ARRAY, "{sv}", &dict)) {
                if (parent_id == 0) {
                    (void)burin_dbus_append_dict_string(&dict, "children-display", "submenu");
                } else {
                    const BurinLinuxTrayMenuSlot *slot = burin_tray_find_menu_slot(parent_id);
                    if (slot) (void)burin_dbusmenu_append_item_props(&dict, slot);
                }
                (void)g_dbus_api.iter_close_container(&st, &dict);
            }
            if (g_dbus_api.iter_open_container(&st, BURIN_DBUS_TYPE_ARRAY, "v", &children)) {
                if (parent_id == 0 && recursion_depth != 0) {
                    for (size_t i = 0; i < g_linux_tray.menu_count; ++i) {
                        (void)burin_dbusmenu_append_item_layout(&children, &g_linux_tray.menu[i]);
                    }
                }
                (void)g_dbus_api.iter_close_container(&st, &children);
            }
            (void)g_dbus_api.iter_close_container(&out, &st);
        }
        burin_dbus_send_and_unref(conn, reply);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    if (g_dbus_api.message_is_method_call(msg, "com.canonical.dbusmenu", "GetGroupProperties")) {
        BurinDBusMessage *reply = g_dbus_api.message_new_method_return(msg);
        if (!reply) return BURIN_DBUS_HANDLER_RESULT_HANDLED;
        BurinDBusMessageIter in, ids_arr, out, outer_arr;
        g_dbus_api.iter_init_append(reply, &out);
        if (g_dbus_api.iter_open_container(&out, BURIN_DBUS_TYPE_ARRAY, "(ia{sv})", &outer_arr)) {
            if (g_dbus_api.iter_init(msg, &in) && g_dbus_api.iter_get_arg_type(&in) == BURIN_DBUS_TYPE_ARRAY) {
                g_dbus_api.iter_recurse(&in, &ids_arr);
                while (g_dbus_api.iter_get_arg_type(&ids_arr) == BURIN_DBUS_TYPE_INT32) {
                    int32_t item_id = 0;
                    g_dbus_api.iter_get_basic(&ids_arr, &item_id);
                    const BurinLinuxTrayMenuSlot *slot = burin_tray_find_menu_slot(item_id);
                    if (slot) {
                        BurinDBusMessageIter st, dict;
                        if (g_dbus_api.iter_open_container(&outer_arr, BURIN_DBUS_TYPE_STRUCT, NULL, &st)) {
                            (void)g_dbus_api.iter_append_basic(&st, BURIN_DBUS_TYPE_INT32, &item_id);
                            if (g_dbus_api.iter_open_container(&st, BURIN_DBUS_TYPE_ARRAY, "{sv}", &dict)) {
                                (void)burin_dbusmenu_append_item_props(&dict, slot);
                                (void)g_dbus_api.iter_close_container(&st, &dict);
                            }
                            (void)g_dbus_api.iter_close_container(&outer_arr, &st);
                        }
                    }
                    (void)g_dbus_api.iter_next(&ids_arr);
                }
            }
            (void)g_dbus_api.iter_close_container(&out, &outer_arr);
        }
        burin_dbus_send_and_unref(conn, reply);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    if (g_dbus_api.message_is_method_call(msg, "com.canonical.dbusmenu", "GetProperty")) {
        int32_t item_id = 0;
        const char *prop = NULL;
        BurinDBusMessageIter in;
        if (g_dbus_api.iter_init(msg, &in) && g_dbus_api.iter_get_arg_type(&in) == BURIN_DBUS_TYPE_INT32) {
            g_dbus_api.iter_get_basic(&in, &item_id);
            if (g_dbus_api.iter_next(&in) && g_dbus_api.iter_get_arg_type(&in) == BURIN_DBUS_TYPE_STRING) {
                g_dbus_api.iter_get_basic(&in, &prop);
            }
        }
        const BurinLinuxTrayMenuSlot *slot = burin_tray_find_menu_slot(item_id);
        BurinDBusMessage *reply = g_dbus_api.message_new_method_return(msg);
        if (!reply) return BURIN_DBUS_HANDLER_RESULT_HANDLED;
        BurinDBusMessageIter out;
        g_dbus_api.iter_init_append(reply, &out);
        if (slot && prop && strcmp(prop, "label") == 0) {
            (void)burin_dbus_append_variant_string(&out, slot->label);
        } else if (slot && prop && strcmp(prop, "enabled") == 0) {
            (void)burin_dbus_append_variant_bool(&out, slot->enabled != 0);
        } else if (slot && prop && strcmp(prop, "visible") == 0) {
            (void)burin_dbus_append_variant_bool(&out, 1);
        } else {
            (void)burin_dbus_append_variant_string(&out, "");
        }
        burin_dbus_send_and_unref(conn, reply);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    if (g_dbus_api.message_is_method_call(msg, "com.canonical.dbusmenu", "Event")) {
        int32_t item_id = 0;
        const char *event_id = NULL;
        BurinDBusMessageIter in;
        if (g_dbus_api.iter_init(msg, &in) && g_dbus_api.iter_get_arg_type(&in) == BURIN_DBUS_TYPE_INT32) {
            g_dbus_api.iter_get_basic(&in, &item_id);
            if (g_dbus_api.iter_next(&in) && g_dbus_api.iter_get_arg_type(&in) == BURIN_DBUS_TYPE_STRING) {
                g_dbus_api.iter_get_basic(&in, &event_id);
            }
        }
        BurinDBusMessage *reply = g_dbus_api.message_new_method_return(msg);
        if (reply) burin_dbus_send_and_unref(conn, reply);
        burin_dbusmenu_handle_event(item_id, event_id);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    if (g_dbus_api.message_is_method_call(msg, "com.canonical.dbusmenu", "EventGroup")) {
        BurinDBusMessageIter in, arr;
        if (g_dbus_api.iter_init(msg, &in) && g_dbus_api.iter_get_arg_type(&in) == BURIN_DBUS_TYPE_ARRAY) {
            g_dbus_api.iter_recurse(&in, &arr);
            while (g_dbus_api.iter_get_arg_type(&arr) == BURIN_DBUS_TYPE_STRUCT) {
                BurinDBusMessageIter st;
                int32_t item_id = 0;
                const char *event_id = NULL;
                g_dbus_api.iter_recurse(&arr, &st);
                if (g_dbus_api.iter_get_arg_type(&st) == BURIN_DBUS_TYPE_INT32) {
                    g_dbus_api.iter_get_basic(&st, &item_id);
                    if (g_dbus_api.iter_next(&st) && g_dbus_api.iter_get_arg_type(&st) == BURIN_DBUS_TYPE_STRING) {
                        g_dbus_api.iter_get_basic(&st, &event_id);
                    }
                }
                burin_dbusmenu_handle_event(item_id, event_id);
                (void)g_dbus_api.iter_next(&arr);
            }
        }
        BurinDBusMessage *reply = g_dbus_api.message_new_method_return(msg);
        if (!reply) return BURIN_DBUS_HANDLER_RESULT_HANDLED;
        BurinDBusMessageIter out, errs;
        g_dbus_api.iter_init_append(reply, &out);
        if (g_dbus_api.iter_open_container(&out, BURIN_DBUS_TYPE_ARRAY, "i", &errs)) {
            (void)g_dbus_api.iter_close_container(&out, &errs);
        }
        burin_dbus_send_and_unref(conn, reply);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    if (g_dbus_api.message_is_method_call(msg, "com.canonical.dbusmenu", "AboutToShow")) {
        BurinDBusMessage *reply = g_dbus_api.message_new_method_return(msg);
        if (!reply) return BURIN_DBUS_HANDLER_RESULT_HANDLED;
        BurinDBusMessageIter out;
        BurinDBusBool need_update = 0U;
        g_dbus_api.iter_init_append(reply, &out);
        (void)g_dbus_api.iter_append_basic(&out, BURIN_DBUS_TYPE_BOOLEAN, &need_update);
        burin_dbus_send_and_unref(conn, reply);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    if (g_dbus_api.message_is_method_call(msg, "com.canonical.dbusmenu", "AboutToShowGroup")) {
        BurinDBusMessage *reply = g_dbus_api.message_new_method_return(msg);
        if (!reply) return BURIN_DBUS_HANDLER_RESULT_HANDLED;
        BurinDBusMessageIter out, a1, a2;
        g_dbus_api.iter_init_append(reply, &out);
        if (g_dbus_api.iter_open_container(&out, BURIN_DBUS_TYPE_ARRAY, "i", &a1)) {
            (void)g_dbus_api.iter_close_container(&out, &a1);
        }
        if (g_dbus_api.iter_open_container(&out, BURIN_DBUS_TYPE_ARRAY, "i", &a2)) {
            (void)g_dbus_api.iter_close_container(&out, &a2);
        }
        burin_dbus_send_and_unref(conn, reply);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    if (g_dbus_api.message_is_method_call(msg, "org.freedesktop.DBus.Properties", "Get")) {
        BurinDBusMessageIter in;
        const char *iface = NULL;
        const char *prop = NULL;
        if (g_dbus_api.iter_init(msg, &in) && g_dbus_api.iter_get_arg_type(&in) == BURIN_DBUS_TYPE_STRING) {
            g_dbus_api.iter_get_basic(&in, &iface);
            if (g_dbus_api.iter_next(&in) && g_dbus_api.iter_get_arg_type(&in) == BURIN_DBUS_TYPE_STRING) {
                g_dbus_api.iter_get_basic(&in, &prop);
            }
        }
        BurinDBusMessage *reply = NULL;
        if (iface && prop && strcmp(iface, "com.canonical.dbusmenu") == 0) {
            reply = g_dbus_api.message_new_method_return(msg);
            if (reply) {
                BurinDBusMessageIter out;
                g_dbus_api.iter_init_append(reply, &out);
                int ok = -1;
                if (strcmp(prop, "Version") == 0) ok = burin_dbus_append_variant_uint32(&out, 3U);
                else if (strcmp(prop, "TextDirection") == 0) ok = burin_dbus_append_variant_string(&out, "ltr");
                else if (strcmp(prop, "Status") == 0) ok = burin_dbus_append_variant_string(&out, "normal");
                if (ok != 0) {
                    g_dbus_api.message_unref(reply);
                    reply = g_dbus_api.message_new_error(
                        msg, "org.freedesktop.DBus.Error.UnknownProperty", "Unknown property"
                    );
                }
            }
        } else {
            reply = g_dbus_api.message_new_error(
                msg, "org.freedesktop.DBus.Error.UnknownProperty", "Unknown interface or property"
            );
        }
        if (reply) burin_dbus_send_and_unref(conn, reply);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    if (g_dbus_api.message_is_method_call(msg, "org.freedesktop.DBus.Properties", "GetAll")) {
        BurinDBusMessage *reply = g_dbus_api.message_new_method_return(msg);
        if (!reply) return BURIN_DBUS_HANDLER_RESULT_HANDLED;
        BurinDBusMessageIter out, dict;
        g_dbus_api.iter_init_append(reply, &out);
        if (g_dbus_api.iter_open_container(&out, BURIN_DBUS_TYPE_ARRAY, "{sv}", &dict)) {
            (void)burin_dbus_append_dict_uint32(&dict, "Version", 3U);
            (void)burin_dbus_append_dict_string(&dict, "TextDirection", "ltr");
            (void)burin_dbus_append_dict_string(&dict, "Status", "normal");
            (void)g_dbus_api.iter_close_container(&out, &dict);
        }
        burin_dbus_send_and_unref(conn, reply);
        return BURIN_DBUS_HANDLER_RESULT_HANDLED;
    }

    return BURIN_DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
}

/* =========================================================================
 * Backend Probing & Connection
 * ========================================================================= */

static int burin_tray_try_connect_sni_dbus(void) {
    if (burin_tray_ensure_dbus_api() != 0) return -1;

    BurinDBusError err;
    g_dbus_api.error_init(&err);
    BurinDBusConnection *conn = g_dbus_api.bus_get_private(BURIN_DBUS_BUS_SESSION, &err);
    if (!conn || g_dbus_api.error_is_set(&err)) {
        g_dbus_api.error_free(&err);
        if (conn) {
            g_dbus_api.connection_close(conn);
            g_dbus_api.connection_unref(conn);
        }
        return -1;
    }
    g_dbus_api.set_exit_on_disconnect(conn, 0U);

    /* 1. Verify a live org.kde.StatusNotifierWatcher owns the well-known name. */
    BurinDBusMessage *has_owner_call = g_dbus_api.message_new_method_call(
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "NameHasOwner"
    );
    if (!has_owner_call) {
        g_dbus_api.connection_close(conn);
        g_dbus_api.connection_unref(conn);
        return -1;
    }
    BurinDBusMessageIter args;
    g_dbus_api.iter_init_append(has_owner_call, &args);
    const char *watcher_name = "org.kde.StatusNotifierWatcher";
    (void)g_dbus_api.iter_append_basic(&args, BURIN_DBUS_TYPE_STRING, &watcher_name);

    BurinDBusMessage *has_owner_reply = g_dbus_api.send_with_reply_and_block(conn, has_owner_call, 1500, &err);
    g_dbus_api.message_unref(has_owner_call);
    BurinDBusBool has_owner = 0U;
    if (has_owner_reply && !g_dbus_api.error_is_set(&err)) {
        BurinDBusMessageIter r_iter;
        if (g_dbus_api.iter_init(has_owner_reply, &r_iter) &&
            g_dbus_api.iter_get_arg_type(&r_iter) == BURIN_DBUS_TYPE_BOOLEAN)
        {
            g_dbus_api.iter_get_basic(&r_iter, &has_owner);
        }
    }
    if (has_owner_reply) g_dbus_api.message_unref(has_owner_reply);
    g_dbus_api.error_free(&err);

    if (!has_owner) {
        g_dbus_api.connection_close(conn);
        g_dbus_api.connection_unref(conn);
        return -1;
    }

    /* 2. Register /StatusNotifierItem and /MenuBar object paths before announcing to the watcher. */
    static const BurinDBusObjectPathVTable k_sni_vtable = {
        NULL, burin_sni_handle_message, NULL, NULL, NULL, NULL
    };
    static const BurinDBusObjectPathVTable k_menu_vtable = {
        NULL, burin_dbusmenu_handle_message, NULL, NULL, NULL, NULL
    };

    if (!g_dbus_api.register_object_path(conn, "/StatusNotifierItem", &k_sni_vtable, NULL)) {
        g_dbus_api.connection_close(conn);
        g_dbus_api.connection_unref(conn);
        return -1;
    }
    if (!g_dbus_api.register_object_path(conn, "/MenuBar", &k_menu_vtable, NULL)) {
        (void)g_dbus_api.unregister_object_path(conn, "/StatusNotifierItem");
        g_dbus_api.connection_close(conn);
        g_dbus_api.connection_unref(conn);
        return -1;
    }

    /* 3. Register this item with org.kde.StatusNotifierWatcher. */
    const char *unique_name = g_dbus_api.bus_get_unique_name(conn);
    const char *service_arg = (unique_name && unique_name[0] != '\0') ? unique_name : "/StatusNotifierItem";

    BurinDBusMessage *reg_call = g_dbus_api.message_new_method_call(
        "org.kde.StatusNotifierWatcher",
        "/StatusNotifierWatcher",
        "org.kde.StatusNotifierWatcher",
        "RegisterStatusNotifierItem"
    );
    if (!reg_call) {
        (void)g_dbus_api.unregister_object_path(conn, "/MenuBar");
        (void)g_dbus_api.unregister_object_path(conn, "/StatusNotifierItem");
        g_dbus_api.connection_close(conn);
        g_dbus_api.connection_unref(conn);
        return -1;
    }
    g_dbus_api.iter_init_append(reg_call, &args);
    (void)g_dbus_api.iter_append_basic(&args, BURIN_DBUS_TYPE_STRING, &service_arg);

    g_dbus_api.error_init(&err);
    BurinDBusMessage *reg_reply = g_dbus_api.send_with_reply_and_block(conn, reg_call, 1500, &err);
    g_dbus_api.message_unref(reg_call);
    int reg_ok = (reg_reply != NULL && !g_dbus_api.error_is_set(&err));
    if (reg_reply) g_dbus_api.message_unref(reg_reply);
    g_dbus_api.error_free(&err);

    if (!reg_ok) {
        (void)g_dbus_api.unregister_object_path(conn, "/MenuBar");
        (void)g_dbus_api.unregister_object_path(conn, "/StatusNotifierItem");
        g_dbus_api.connection_close(conn);
        g_dbus_api.connection_unref(conn);
        return -1;
    }

    g_dbus_api.connection_flush(conn);
    g_linux_tray.dbus_conn = conn;
    g_linux_tray.sni_path_registered = 1;
    g_linux_tray.menu_path_registered = 1;
    g_linux_tray.backend = BURIN_LINUX_TRAY_SNI_DBUS;
    return 0;
}

static int burin_tray_try_connect_xembed(void) {
    const char *disp = getenv("DISPLAY");
    if (!disp || disp[0] == '\0') return -1;
    if (burin_tray_ensure_x11_api() != 0) return -1;

    BurinX11Display *dpy = g_x11_api.open_display(NULL);
    if (!dpy) return -1;

    int screen = g_x11_api.default_screen(dpy);
    char tray_atom_name[64];
    snprintf(tray_atom_name, sizeof(tray_atom_name), "_NET_SYSTEM_TRAY_S%d", screen);

    BurinX11Atom tray_atom = g_x11_api.intern_atom(dpy, tray_atom_name, 0);
    BurinX11Window owner = g_x11_api.get_selection_owner(dpy, tray_atom);
    if (owner == BURIN_X11_NONE) {
        g_x11_api.close_display(dpy);
        return -1;
    }

    BurinX11Window root = g_x11_api.root_window(dpy, screen);
    BurinX11Window win = g_x11_api.create_simple_window(dpy, root, 0, 0, 24U, 24U, 0U, 0UL, 0UL);
    if (win == BURIN_X11_NONE) {
        g_x11_api.close_display(dpy);
        return -1;
    }

    BurinX11Atom xembed_info = g_x11_api.intern_atom(dpy, "_XEMBED_INFO", 0);
    long info_data[2] = { 0L, BURIN_XEMBED_MAPPED };
    g_x11_api.change_property(
        dpy, win, xembed_info, xembed_info, 32, BURIN_X11_PROP_MODE_REPLACE,
        (const unsigned char *)info_data, 2
    );
    g_x11_api.select_input(dpy, win, BURIN_X11_BUTTON_PRESS_MASK | BURIN_X11_EXPOSURE_MASK);

    BurinX11Event ev;
    memset(&ev, 0, sizeof(ev));
    ev.xclient.type = BURIN_X11_CLIENT_MESSAGE;
    ev.xclient.window = owner;
    ev.xclient.message_type = g_x11_api.intern_atom(dpy, "_NET_SYSTEM_TRAY_OPCODE", 0);
    ev.xclient.format = 32;
    ev.xclient.data.l[0] = 0L; /* CurrentTime */
    ev.xclient.data.l[1] = BURIN_SYSTEM_TRAY_REQUEST_DOCK;
    ev.xclient.data.l[2] = (long)win;
    g_x11_api.send_event(dpy, owner, 0, 0L, &ev);
    g_x11_api.flush(dpy);

    g_linux_tray.x11_display = dpy;
    g_linux_tray.x11_window = win;
    g_linux_tray.backend = BURIN_LINUX_TRAY_XEMBED;
    return 0;
}

/* =========================================================================
 * Public Linux Status-Item API
 * ========================================================================= */

int burin_linux_status_item_init(const char *app_id_utf8, const char *tooltip_utf8) {
    if (!app_id_utf8 || app_id_utf8[0] == '\0') return BURIN_LINUX_ERR_INVALID_ARG;

    /* Clean up any previously active tray session before re-initializing, preserving callback. */
    BurinDesktopStatusCommandFn saved_cb = g_linux_tray.callback;
    void *saved_ud = g_linux_tray.user_data;
    burin_linux_status_item_destroy();
    g_linux_tray.callback = saved_cb;
    g_linux_tray.user_data = saved_ud;

    burin_tray_copy_utf8(g_linux_tray.app_id, sizeof(g_linux_tray.app_id), app_id_utf8);
    burin_tray_copy_utf8(
        g_linux_tray.tooltip,
        sizeof(g_linux_tray.tooltip),
        (tooltip_utf8 && tooltip_utf8[0] != '\0') ? tooltip_utf8 : app_id_utf8
    );
    g_linux_tray.menu_revision = 1U;

    if (burin_tray_try_connect_sni_dbus() == 0) {
        return BURIN_LINUX_OK;
    }
    if (burin_tray_try_connect_xembed() == 0) {
        return BURIN_LINUX_OK;
    }

    g_linux_tray.app_id[0] = '\0';
    g_linux_tray.tooltip[0] = '\0';
    g_linux_tray.backend = BURIN_LINUX_TRAY_NONE;
    return BURIN_LINUX_ERR_UNSUPPORTED;
}

int burin_linux_status_item_set_tooltip_utf8(const char *tooltip_utf8) {
    if (!tooltip_utf8) return BURIN_LINUX_ERR_INVALID_ARG;
    if (g_linux_tray.backend == BURIN_LINUX_TRAY_NONE) return BURIN_LINUX_ERR_UNSUPPORTED;

    burin_tray_copy_utf8(g_linux_tray.tooltip, sizeof(g_linux_tray.tooltip), tooltip_utf8);
    if (g_linux_tray.backend == BURIN_LINUX_TRAY_SNI_DBUS) {
        burin_dbus_emit_sni_signal("NewTitle");
        burin_dbus_emit_sni_signal("NewToolTip");
    }
    return BURIN_LINUX_OK;
}

int burin_linux_status_item_set_menu(const BurinStatusMenuItem *items, size_t item_count) {
    if (item_count > 0 && !items) return BURIN_LINUX_ERR_INVALID_ARG;
    if (item_count > BURIN_DESKTOP_MAX_STATUS_ITEMS) return BURIN_LINUX_ERR_CAPACITY;
    if (g_linux_tray.backend == BURIN_LINUX_TRAY_NONE) return BURIN_LINUX_ERR_UNSUPPORTED;

    for (size_t i = 0; i < item_count; ++i) {
        if (!items[i].is_separator && (items[i].id == 0U || items[i].id > (uint32_t)INT32_MAX)) {
            return BURIN_LINUX_ERR_INVALID_ARG;
        }
        if (items[i].is_separator && items[i].id > (uint32_t)INT32_MAX) {
            return BURIN_LINUX_ERR_INVALID_ARG;
        }
    }

    memset(g_linux_tray.menu, 0, sizeof(g_linux_tray.menu));
    for (size_t i = 0; i < item_count; ++i) {
        uint32_t effective_id = items[i].id;
        if (items[i].is_separator && effective_id == 0U) {
            effective_id = 0x40000000U + (uint32_t)i;
        }
        g_linux_tray.menu[i].id = effective_id;
        burin_tray_copy_utf8(
            g_linux_tray.menu[i].label,
            sizeof(g_linux_tray.menu[i].label),
            items[i].label_utf8
        );
        g_linux_tray.menu[i].checked = items[i].checked ? 1U : 0U;
        g_linux_tray.menu[i].enabled = items[i].enabled ? 1U : 0U;
        g_linux_tray.menu[i].is_separator = items[i].is_separator ? 1U : 0U;
    }
    g_linux_tray.menu_count = item_count;
    g_linux_tray.menu_revision++;

    if (g_linux_tray.backend == BURIN_LINUX_TRAY_SNI_DBUS) {
        burin_dbus_emit_menu_layout_updated();
    }
    return BURIN_LINUX_OK;
}

void burin_linux_status_item_set_callback(BurinDesktopStatusCommandFn cb, void *user_data) {
    g_linux_tray.callback = cb;
    g_linux_tray.user_data = user_data;
}

int burin_linux_status_item_poll(int timeout_ms) {
    if (g_linux_tray.backend == BURIN_LINUX_TRAY_NONE) return BURIN_LINUX_ERR_UNSUPPORTED;
    if (timeout_ms < 0) timeout_ms = 0;

    g_linux_tray.events_dispatched_in_poll = 0;

    if (g_linux_tray.backend == BURIN_LINUX_TRAY_SNI_DBUS) {
        if (!g_linux_tray.dbus_conn || !g_dbus_api.get_is_connected(g_linux_tray.dbus_conn)) {
            return BURIN_LINUX_ERR_BACKEND;
        }
        if (!g_dbus_api.read_write(g_linux_tray.dbus_conn, timeout_ms)) {
            return BURIN_LINUX_ERR_BACKEND;
        }
        g_linux_tray.in_dispatch++;
        while (g_linux_tray.dbus_conn && !g_linux_tray.pending_destroy &&
               g_dbus_api.get_dispatch_status(g_linux_tray.dbus_conn) == BURIN_DBUS_DISPATCH_DATA_REMAINS)
        {
            (void)g_dbus_api.dispatch(g_linux_tray.dbus_conn);
        }
        g_linux_tray.in_dispatch--;
        if (g_linux_tray.in_dispatch == 0 && g_linux_tray.pending_destroy) {
            g_linux_tray.pending_destroy = 0;
            burin_linux_status_item_destroy();
        }
        return g_linux_tray.events_dispatched_in_poll;
    }

    if (g_linux_tray.backend == BURIN_LINUX_TRAY_XEMBED) {
        if (!g_linux_tray.x11_display) return BURIN_LINUX_ERR_BACKEND;
        while (g_x11_api.pending(g_linux_tray.x11_display) > 0) {
            BurinX11Event ev;
            memset(&ev, 0, sizeof(ev));
            g_x11_api.next_event(g_linux_tray.x11_display, &ev);
            if (ev.type == BURIN_X11_BUTTON_PRESS) {
                burin_tray_dispatch_command(0U);
            }
        }
        return g_linux_tray.events_dispatched_in_poll;
    }

    return BURIN_LINUX_ERR_UNSUPPORTED;
}

BurinLinuxTrayBackend burin_linux_status_item_backend(void) {
    return g_linux_tray.backend;
}

void burin_linux_status_item_destroy(void) {
    if (g_linux_tray.in_dispatch > 0) {
        g_linux_tray.pending_destroy = 1;
        return;
    }
    g_linux_tray.pending_destroy = 0;
    if (g_linux_tray.dbus_conn) {
        if (g_linux_tray.menu_path_registered) {
            (void)g_dbus_api.unregister_object_path(g_linux_tray.dbus_conn, "/MenuBar");
        }
        if (g_linux_tray.sni_path_registered) {
            (void)g_dbus_api.unregister_object_path(g_linux_tray.dbus_conn, "/StatusNotifierItem");
        }
        g_dbus_api.connection_flush(g_linux_tray.dbus_conn);
        g_dbus_api.connection_close(g_linux_tray.dbus_conn);
        g_dbus_api.connection_unref(g_linux_tray.dbus_conn);
        g_linux_tray.dbus_conn = NULL;
    }
    if (g_linux_tray.x11_display) {
        if (g_linux_tray.x11_window != BURIN_X11_NONE) {
            g_x11_api.destroy_window(g_linux_tray.x11_display, g_linux_tray.x11_window);
            g_linux_tray.x11_window = BURIN_X11_NONE;
        }
        g_x11_api.flush(g_linux_tray.x11_display);
        g_x11_api.close_display(g_linux_tray.x11_display);
        g_linux_tray.x11_display = NULL;
    }
    g_linux_tray.sni_path_registered = 0;
    g_linux_tray.menu_path_registered = 0;
    g_linux_tray.backend = BURIN_LINUX_TRAY_NONE;
    g_linux_tray.app_id[0] = '\0';
    g_linux_tray.tooltip[0] = '\0';
    g_linux_tray.menu_count = 0;
    g_linux_tray.menu_revision = 0;
    memset(g_linux_tray.menu, 0, sizeof(g_linux_tray.menu));
}

#endif /* BURIN_LINUX_TRAY_INCLUDED */
