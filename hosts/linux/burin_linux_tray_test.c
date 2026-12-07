// Standalone C11 contract test & live D-Bus StatusNotifierWatcher integration demo for
// `hosts/linux/burin_linux_tray.c`.
//
// Exercises:
//   1. Argument validation, capacity limits, and pre-init BURIN_LINUX_ERR_UNSUPPORTED guards.
//   2. Watcher-less session behavior (both without a session bus and on a live session bus
//      with no `org.kde.StatusNotifierWatcher` owner) so callers keep foreground windows usable.
//   3. Live D-Bus session bus + `org.kde.StatusNotifierWatcher` registration, tooltip & menu
//      updates (`com.canonical.dbusmenu.GetLayout`), `StatusNotifierItem.Activate` callback (id=0),
//      disabled-item rejection, `Quit` menu callback (id=99) with reentrant teardown, and clean destroy.
//
// Run under a live session bus:
//   dbus-run-session -- ./zig-out/bin/burin-linux-tray-test --require-dbus

#define _POSIX_C_SOURCE 200809L

#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "burin_linux_host.h"

/* Minimal libdbus-1 bindings for the in-process StatusNotifierWatcher test peer. */
typedef struct TestDBusConn TestDBusConn;
typedef struct TestDBusMsg  TestDBusMsg;
typedef uint32_t            TestDBusBool;

typedef struct {
    const char  *name;
    const char  *message;
    unsigned int d1 : 1, d2 : 1, d3 : 1, d4 : 1, d5 : 1;
    void        *pad1;
} TestDBusErr;

typedef struct {
    void    *d1;
    void    *d2;
    uint32_t d3;
    int      d4, d5, d6, d7, d8, d9, d10, d11, pad1;
    void    *pad2;
    void    *pad3;
} TestDBusIter;

typedef struct {
    void (*unregister_fn)(TestDBusConn *, void *);
    int  (*message_fn)(TestDBusConn *, TestDBusMsg *, void *);
    void (*p1)(void *);
    void (*p2)(void *);
    void (*p3)(void *);
    void (*p4)(void *);
} TestDBusVTable;

typedef void (*tp_err_init)(TestDBusErr *);
typedef void (*tp_err_free)(TestDBusErr *);
typedef TestDBusBool (*tp_err_set)(const TestDBusErr *);
typedef TestDBusConn *(*tp_bus_get_priv)(int, TestDBusErr *);
typedef int (*tp_bus_req_name)(TestDBusConn *, const char *, unsigned int, TestDBusErr *);
typedef void (*tp_set_exit)(TestDBusConn *, TestDBusBool);
typedef void (*tp_conn_close)(TestDBusConn *);
typedef void (*tp_conn_unref)(TestDBusConn *);
typedef TestDBusBool (*tp_reg_path)(TestDBusConn *, const char *, const TestDBusVTable *, void *);
typedef TestDBusMsg *(*tp_send_block)(TestDBusConn *, TestDBusMsg *, int, TestDBusErr *);
typedef TestDBusBool (*tp_send)(TestDBusConn *, TestDBusMsg *, uint32_t *);
typedef void (*tp_flush)(TestDBusConn *);
typedef TestDBusBool (*tp_rw_disp)(TestDBusConn *, int);
typedef TestDBusMsg *(*tp_new_call)(const char *, const char *, const char *, const char *);
typedef TestDBusMsg *(*tp_new_ret)(TestDBusMsg *);
typedef void (*tp_msg_unref)(TestDBusMsg *);
typedef TestDBusBool (*tp_is_call)(TestDBusMsg *, const char *, const char *);
typedef TestDBusBool (*tp_iter_init)(TestDBusMsg *, TestDBusIter *);
typedef void (*tp_iter_init_append)(TestDBusMsg *, TestDBusIter *);
typedef int (*tp_iter_type)(TestDBusIter *);
typedef void (*tp_iter_basic)(TestDBusIter *, void *);
typedef TestDBusBool (*tp_iter_next)(TestDBusIter *);
typedef void (*tp_iter_recurse)(TestDBusIter *, TestDBusIter *);
typedef TestDBusBool (*tp_iter_append)(TestDBusIter *, int, const void *);
typedef TestDBusBool (*tp_iter_open)(TestDBusIter *, int, const char *, TestDBusIter *);
typedef TestDBusBool (*tp_iter_close)(TestDBusIter *, TestDBusIter *);

typedef struct {
    void               *lib;
    tp_err_init         err_init;
    tp_err_free         err_free;
    tp_err_set          err_set;
    tp_bus_get_priv     bus_get_priv;
    tp_bus_req_name     bus_req_name;
    tp_set_exit         set_exit;
    tp_conn_close       conn_close;
    tp_conn_unref       conn_unref;
    tp_reg_path         reg_path;
    tp_send_block       send_block;
    tp_send             send;
    tp_flush            flush;
    tp_rw_disp          rw_disp;
    tp_new_call         new_call;
    tp_new_ret          new_ret;
    tp_msg_unref        msg_unref;
    tp_is_call          is_call;
    tp_iter_init        iter_init;
    tp_iter_init_append iter_init_append;
    tp_iter_type        iter_type;
    tp_iter_basic       iter_basic;
    tp_iter_next        iter_next;
    tp_iter_recurse     iter_recurse;
    tp_iter_append      iter_append;
    tp_iter_open        iter_open;
    tp_iter_close       iter_close;
} TestDBusApi;

static TestDBusApi g_tdbus;

static int load_test_dbus(void) {
    void *lib = dlopen("libdbus-1.so.3", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) lib = dlopen("libdbus-1.so", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) return -1;

    g_tdbus.lib              = lib;
    g_tdbus.err_init         = (tp_err_init)dlsym(lib, "dbus_error_init");
    g_tdbus.err_free         = (tp_err_free)dlsym(lib, "dbus_error_free");
    g_tdbus.err_set          = (tp_err_set)dlsym(lib, "dbus_error_is_set");
    g_tdbus.bus_get_priv     = (tp_bus_get_priv)dlsym(lib, "dbus_bus_get_private");
    g_tdbus.bus_req_name     = (tp_bus_req_name)dlsym(lib, "dbus_bus_request_name");
    g_tdbus.set_exit         = (tp_set_exit)dlsym(lib, "dbus_connection_set_exit_on_disconnect");
    g_tdbus.conn_close       = (tp_conn_close)dlsym(lib, "dbus_connection_close");
    g_tdbus.conn_unref       = (tp_conn_unref)dlsym(lib, "dbus_connection_unref");
    g_tdbus.reg_path         = (tp_reg_path)dlsym(lib, "dbus_connection_register_object_path");
    g_tdbus.send_block       = (tp_send_block)dlsym(lib, "dbus_connection_send_with_reply_and_block");
    g_tdbus.send             = (tp_send)dlsym(lib, "dbus_connection_send");
    g_tdbus.flush            = (tp_flush)dlsym(lib, "dbus_connection_flush");
    g_tdbus.rw_disp          = (tp_rw_disp)dlsym(lib, "dbus_connection_read_write_dispatch");
    g_tdbus.new_call         = (tp_new_call)dlsym(lib, "dbus_message_new_method_call");
    g_tdbus.new_ret          = (tp_new_ret)dlsym(lib, "dbus_message_new_method_return");
    g_tdbus.msg_unref        = (tp_msg_unref)dlsym(lib, "dbus_message_unref");
    g_tdbus.is_call          = (tp_is_call)dlsym(lib, "dbus_message_is_method_call");
    g_tdbus.iter_init        = (tp_iter_init)dlsym(lib, "dbus_message_iter_init");
    g_tdbus.iter_init_append = (tp_iter_init_append)dlsym(lib, "dbus_message_iter_init_append");
    g_tdbus.iter_type        = (tp_iter_type)dlsym(lib, "dbus_message_iter_get_arg_type");
    g_tdbus.iter_basic       = (tp_iter_basic)dlsym(lib, "dbus_message_iter_get_basic");
    g_tdbus.iter_next        = (tp_iter_next)dlsym(lib, "dbus_message_iter_next");
    g_tdbus.iter_recurse     = (tp_iter_recurse)dlsym(lib, "dbus_message_iter_recurse");
    g_tdbus.iter_append      = (tp_iter_append)dlsym(lib, "dbus_message_iter_append_basic");
    g_tdbus.iter_open        = (tp_iter_open)dlsym(lib, "dbus_message_iter_open_container");
    g_tdbus.iter_close       = (tp_iter_close)dlsym(lib, "dbus_message_iter_close_container");

    return (g_tdbus.bus_get_priv && g_tdbus.bus_req_name && g_tdbus.send_block &&
            g_tdbus.reg_path && g_tdbus.rw_disp && g_tdbus.iter_open) ? 0 : -1;
}

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t  cv;
    int             ready;
    int             registered;
    int             run_probes;
    int             probes_done;
    int             probe_ok;
    int             stop;
    char            registered_service[128];
} MockWatcherState;

static int mock_watcher_msg(TestDBusConn *conn, TestDBusMsg *msg, void *ud) {
    MockWatcherState *st = (MockWatcherState *)ud;
    if (g_tdbus.is_call(msg, "org.kde.StatusNotifierWatcher", "RegisterStatusNotifierItem")) {
        TestDBusIter in;
        const char *svc = NULL;
        if (g_tdbus.iter_init(msg, &in) && g_tdbus.iter_type(&in) == (int)'s') {
            g_tdbus.iter_basic(&in, &svc);
        }
        pthread_mutex_lock(&st->mu);
        if (svc) {
            snprintf(st->registered_service, sizeof(st->registered_service), "%s", svc);
            st->registered = 1;
        }
        pthread_cond_broadcast(&st->cv);
        pthread_mutex_unlock(&st->mu);

        TestDBusMsg *reply = g_tdbus.new_ret(msg);
        if (reply) {
            (void)g_tdbus.send(conn, reply, NULL);
            g_tdbus.flush(conn);
            g_tdbus.msg_unref(reply);
        }
        return 0; /* HANDLED */
    }
    return 1; /* NOT_YET_HANDLED */
}

static int probe_string_prop(
    TestDBusConn *conn,
    const char *dest,
    const char *path,
    const char *iface,
    const char *prop,
    const char *expected
) {
    TestDBusMsg *call = g_tdbus.new_call(dest, path, "org.freedesktop.DBus.Properties", "Get");
    if (!call) return 0;
    TestDBusIter it;
    g_tdbus.iter_init_append(call, &it);
    (void)g_tdbus.iter_append(&it, (int)'s', &iface);
    (void)g_tdbus.iter_append(&it, (int)'s', &prop);

    TestDBusErr err;
    g_tdbus.err_init(&err);
    TestDBusMsg *rep = g_tdbus.send_block(conn, call, 2000, &err);
    g_tdbus.msg_unref(call);
    int ok = 0;
    if (rep && !g_tdbus.err_set(&err)) {
        TestDBusIter out, var;
        if (g_tdbus.iter_init(rep, &out) && g_tdbus.iter_type(&out) == (int)'v') {
            g_tdbus.iter_recurse(&out, &var);
            int t = g_tdbus.iter_type(&var);
            if (t == (int)'s' || t == (int)'o') {
                const char *val = NULL;
                g_tdbus.iter_basic(&var, &val);
                if (val && strcmp(val, expected) == 0) ok = 1;
            }
        }
    }
    if (rep) g_tdbus.msg_unref(rep);
    g_tdbus.err_free(&err);
    return ok;
}

static int probe_get_layout(TestDBusConn *conn, const char *dest, uint32_t *out_rev, int *out_child_count) {
    TestDBusMsg *call = g_tdbus.new_call(dest, "/MenuBar", "com.canonical.dbusmenu", "GetLayout");
    if (!call) return 0;
    TestDBusIter it, props;
    int32_t parent_id = 0;
    int32_t depth = -1;
    g_tdbus.iter_init_append(call, &it);
    (void)g_tdbus.iter_append(&it, (int)'i', &parent_id);
    (void)g_tdbus.iter_append(&it, (int)'i', &depth);
    (void)g_tdbus.iter_open(&it, (int)'a', "s", &props);
    (void)g_tdbus.iter_close(&it, &props);

    TestDBusErr err;
    g_tdbus.err_init(&err);
    TestDBusMsg *rep = g_tdbus.send_block(conn, call, 2000, &err);
    g_tdbus.msg_unref(call);
    int ok = 0;
    if (rep && !g_tdbus.err_set(&err)) {
        TestDBusIter out, st, children;
        if (g_tdbus.iter_init(rep, &out) && g_tdbus.iter_type(&out) == (int)'u') {
            g_tdbus.iter_basic(&out, out_rev);
            if (g_tdbus.iter_next(&out) && g_tdbus.iter_type(&out) == (int)'r') {
                g_tdbus.iter_recurse(&out, &st);
                int32_t root_id = -1;
                g_tdbus.iter_basic(&st, &root_id);
                if (root_id == 0 && g_tdbus.iter_next(&st) && g_tdbus.iter_next(&st) &&
                    g_tdbus.iter_type(&st) == (int)'a')
                {
                    g_tdbus.iter_recurse(&st, &children);
                    int count = 0;
                    while (g_tdbus.iter_type(&children) == (int)'v') {
                        count++;
                        (void)g_tdbus.iter_next(&children);
                    }
                    *out_child_count = count;
                    ok = 1;
                }
            }
        }
    }
    if (rep) g_tdbus.msg_unref(rep);
    g_tdbus.err_free(&err);
    return ok;
}

static int probe_activate(TestDBusConn *conn, const char *dest) {
    TestDBusMsg *call = g_tdbus.new_call(dest, "/StatusNotifierItem", "org.kde.StatusNotifierItem", "Activate");
    if (!call) return 0;
    TestDBusIter it;
    int32_t x = 10, y = 20;
    g_tdbus.iter_init_append(call, &it);
    (void)g_tdbus.iter_append(&it, (int)'i', &x);
    (void)g_tdbus.iter_append(&it, (int)'i', &y);

    TestDBusErr err;
    g_tdbus.err_init(&err);
    TestDBusMsg *rep = g_tdbus.send_block(conn, call, 2000, &err);
    g_tdbus.msg_unref(call);
    int ok = (rep != NULL && !g_tdbus.err_set(&err));
    if (rep) g_tdbus.msg_unref(rep);
    g_tdbus.err_free(&err);
    return ok;
}

static int probe_menu_click(TestDBusConn *conn, const char *dest, int32_t item_id) {
    TestDBusMsg *call = g_tdbus.new_call(dest, "/MenuBar", "com.canonical.dbusmenu", "Event");
    if (!call) return 0;
    TestDBusIter it, var;
    const char *ev_id = "clicked";
    const char *empty = "";
    uint32_t ts = 1234U;
    g_tdbus.iter_init_append(call, &it);
    (void)g_tdbus.iter_append(&it, (int)'i', &item_id);
    (void)g_tdbus.iter_append(&it, (int)'s', &ev_id);
    (void)g_tdbus.iter_open(&it, (int)'v', "s", &var);
    (void)g_tdbus.iter_append(&var, (int)'s', &empty);
    (void)g_tdbus.iter_close(&it, &var);
    (void)g_tdbus.iter_append(&it, (int)'u', &ts);

    TestDBusErr err;
    g_tdbus.err_init(&err);
    TestDBusMsg *rep = g_tdbus.send_block(conn, call, 2000, &err);
    g_tdbus.msg_unref(call);
    int ok = (rep != NULL && !g_tdbus.err_set(&err));
    if (rep) g_tdbus.msg_unref(rep);
    g_tdbus.err_free(&err);
    return ok;
}

static void *mock_watcher_thread(void *arg) {
    MockWatcherState *st = (MockWatcherState *)arg;
    TestDBusErr err;
    g_tdbus.err_init(&err);
    TestDBusConn *conn = g_tdbus.bus_get_priv(0, &err);
    if (!conn || g_tdbus.err_set(&err)) {
        g_tdbus.err_free(&err);
        pthread_mutex_lock(&st->mu);
        st->ready = -1;
        pthread_cond_broadcast(&st->cv);
        pthread_mutex_unlock(&st->mu);
        return NULL;
    }
    g_tdbus.set_exit(conn, 0U);

    int rrc = g_tdbus.bus_req_name(conn, "org.kde.StatusNotifierWatcher", 0U, &err);
    if (rrc <= 0 || g_tdbus.err_set(&err)) {
        g_tdbus.err_free(&err);
        g_tdbus.conn_close(conn);
        g_tdbus.conn_unref(conn);
        pthread_mutex_lock(&st->mu);
        st->ready = -1;
        pthread_cond_broadcast(&st->cv);
        pthread_mutex_unlock(&st->mu);
        return NULL;
    }

    static const TestDBusVTable k_vt = { NULL, mock_watcher_msg, NULL, NULL, NULL, NULL };
    (void)g_tdbus.reg_path(conn, "/StatusNotifierWatcher", &k_vt, st);
    g_tdbus.flush(conn);

    pthread_mutex_lock(&st->mu);
    st->ready = 1;
    pthread_cond_broadcast(&st->cv);
    pthread_mutex_unlock(&st->mu);

    while (1) {
        pthread_mutex_lock(&st->mu);
        int should_stop = st->stop;
        int should_probe = (st->run_probes && !st->probes_done);
        char svc[128];
        memcpy(svc, st->registered_service, sizeof(svc));
        pthread_mutex_unlock(&st->mu);

        if (should_stop) break;
        if (should_probe) {
            uint32_t rev = 0;
            int child_count = 0;
            int ok = 1;
            ok &= probe_string_prop(conn, svc, "/StatusNotifierItem", "org.kde.StatusNotifierItem", "Id", "dev.burin.tray.demo");
            ok &= probe_string_prop(conn, svc, "/StatusNotifierItem", "org.kde.StatusNotifierItem", "Title", "Burin Live Tray — Ready");
            ok &= probe_string_prop(conn, svc, "/StatusNotifierItem", "org.kde.StatusNotifierItem", "Menu", "/MenuBar");
            ok &= probe_get_layout(conn, svc, &rev, &child_count);
            ok &= (rev >= 2U && child_count == 4);
            ok &= probe_activate(conn, svc);
            ok &= probe_menu_click(conn, svc, 3);  /* Disabled item: must NOT fire callback */
            ok &= probe_menu_click(conn, svc, 99); /* Quit item: fires callback 99 + reentrant destroy */

            pthread_mutex_lock(&st->mu);
            st->probe_ok = ok;
            st->probes_done = 1;
            pthread_cond_broadcast(&st->cv);
            pthread_mutex_unlock(&st->mu);
        }
        (void)g_tdbus.rw_disp(conn, 20);
    }

    g_tdbus.conn_close(conn);
    g_tdbus.conn_unref(conn);
    return NULL;
}

typedef struct {
    int      activate_count;
    int      quit_count;
    int      disabled_count;
    int      unexpected_count;
} CallbackTrace;

static void on_tray_cmd(void *user_data, uint32_t command_id) {
    CallbackTrace *tr = (CallbackTrace *)user_data;
    if (command_id == 0U) {
        tr->activate_count++;
    } else if (command_id == 99U) {
        tr->quit_count++;
        /* Exercise reentrant destroy from inside a live D-Bus Quit callback. */
        burin_linux_status_item_destroy();
    } else if (command_id == 3U) {
        tr->disabled_count++;
    } else {
        tr->unexpected_count++;
    }
}

static int run_contract_and_watcherless_tests(void) {
    /* 1. Invalid arguments and pre-init guards. */
    if (burin_linux_status_item_init(NULL, "tip") != BURIN_LINUX_ERR_INVALID_ARG) return 1;
    if (burin_linux_status_item_init("", "tip") != BURIN_LINUX_ERR_INVALID_ARG) return 2;
    if (burin_linux_status_item_set_menu(NULL, 1) != BURIN_LINUX_ERR_INVALID_ARG) return 3;

    BurinStatusMenuItem too_many[BURIN_DESKTOP_MAX_STATUS_ITEMS + 1];
    memset(too_many, 0, sizeof(too_many));
    if (burin_linux_status_item_set_menu(too_many, BURIN_DESKTOP_MAX_STATUS_ITEMS + 1) != BURIN_LINUX_ERR_CAPACITY) return 4;
    if (burin_linux_status_item_set_menu(NULL, 0) != BURIN_LINUX_ERR_UNSUPPORTED) return 5;
    if (burin_linux_status_item_set_tooltip_utf8("x") != BURIN_LINUX_ERR_UNSUPPORTED) return 6;
    if (burin_linux_status_item_poll(0) != BURIN_LINUX_ERR_UNSUPPORTED) return 7;
    if (burin_linux_status_item_backend() != BURIN_LINUX_TRAY_NONE) return 8;

    /* 2. Watcher-less session test (keep foreground window usable when no tray exists). */
    const char *saved_display = getenv("DISPLAY");
    char display_buf[128] = {0};
    if (saved_display) snprintf(display_buf, sizeof(display_buf), "%s", saved_display);
    unsetenv("DISPLAY");

    int rc = burin_linux_status_item_init("dev.burin.tray.demo", "No Watcher");
    if (rc != BURIN_LINUX_ERR_UNSUPPORTED) {
        fprintf(stderr, "FAIL: watcher-less init returned %d (expected %d)\n", rc, BURIN_LINUX_ERR_UNSUPPORTED);
        return 9;
    }
    if (burin_linux_status_item_backend() != BURIN_LINUX_TRAY_NONE) return 10;
    burin_linux_status_item_destroy();
    burin_linux_status_item_destroy(); /* idempotent */

    if (display_buf[0] != '\0') setenv("DISPLAY", display_buf, 1);
    return 0;
}

static int run_live_dbus_sni_test(void) {
    if (load_test_dbus() != 0) {
        fprintf(stderr, "FAIL: could not load libdbus-1.so.3\n");
        return 20;
    }

    MockWatcherState st;
    memset(&st, 0, sizeof(st));
    pthread_mutex_init(&st.mu, NULL);
    pthread_cond_init(&st.cv, NULL);

    pthread_t th;
    if (pthread_create(&th, NULL, mock_watcher_thread, &st) != 0) return 21;

    pthread_mutex_lock(&st.mu);
    while (st.ready == 0) pthread_cond_wait(&st.cv, &st.mu);
    int ready = st.ready;
    pthread_mutex_unlock(&st.mu);
    if (ready < 0) {
        pthread_join(th, NULL);
        fprintf(stderr, "FAIL: mock StatusNotifierWatcher failed to claim session bus name\n");
        return 22;
    }

    CallbackTrace trace;
    memset(&trace, 0, sizeof(trace));
    burin_linux_status_item_set_callback(on_tray_cmd, &trace);

    int rc = burin_linux_status_item_init("dev.burin.tray.demo", "Burin Live Tray");
    if (rc != BURIN_LINUX_OK || burin_linux_status_item_backend() != BURIN_LINUX_TRAY_SNI_DBUS) {
        fprintf(stderr, "FAIL: live SNI init failed (rc=%d, backend=%d)\n", rc, (int)burin_linux_status_item_backend());
        pthread_mutex_lock(&st.mu);
        st.stop = 1;
        pthread_mutex_unlock(&st.mu);
        pthread_join(th, NULL);
        return 23;
    }

    if (burin_linux_status_item_set_tooltip_utf8("Burin Live Tray — Ready") != BURIN_LINUX_OK) return 24;

    BurinStatusMenuItem items[4];
    memset(items, 0, sizeof(items));
    items[0].id = 1U;  items[0].label_utf8 = "Show Window"; items[0].enabled = 1; items[0].checked = 1;
    items[1].id = 0U;  items[1].is_separator = 1; /* synthetic positive ID assigned automatically */
    items[2].id = 3U;  items[2].label_utf8 = "Disabled Action"; items[2].enabled = 0;
    items[3].id = 99U; items[3].label_utf8 = "Quit"; items[3].enabled = 1;

    if (burin_linux_status_item_set_menu(items, 4) != BURIN_LINUX_OK) return 25;

    /* Trigger watcher peer to inspect properties, layout, Activate, disabled click, and Quit. */
    pthread_mutex_lock(&st.mu);
    st.run_probes = 1;
    pthread_mutex_unlock(&st.mu);

    for (int i = 0; i < 200; ++i) {
        if (burin_linux_status_item_backend() != BURIN_LINUX_TRAY_NONE) {
            (void)burin_linux_status_item_poll(20);
        } else {
            struct timespec ts = { 0, 10000000L };
            nanosleep(&ts, NULL);
        }
        pthread_mutex_lock(&st.mu);
        int done = st.probes_done;
        pthread_mutex_unlock(&st.mu);
        if (done) break;
    }

    pthread_mutex_lock(&st.mu);
    int probe_ok = st.probe_ok;
    int registered = st.registered;
    st.stop = 1;
    pthread_mutex_unlock(&st.mu);
    pthread_join(th, NULL);

    if (!registered || !probe_ok) {
        fprintf(stderr, "FAIL: live D-Bus probes failed (registered=%d, probe_ok=%d)\n", registered, probe_ok);
        return 26;
    }
    if (trace.activate_count != 1 || trace.quit_count != 1 ||
        trace.disabled_count != 0 || trace.unexpected_count != 0)
    {
        fprintf(stderr, "FAIL: callback trace mismatch (activate=%d quit=%d disabled=%d unexpected=%d)\n",
                trace.activate_count, trace.quit_count, trace.disabled_count, trace.unexpected_count);
        return 27;
    }
    if (burin_linux_status_item_backend() != BURIN_LINUX_TRAY_NONE) {
        fprintf(stderr, "FAIL: expected reentrant destroy on Quit to clear backend\n");
        return 28;
    }
    if (burin_linux_status_item_set_menu(items, 4) != BURIN_LINUX_ERR_UNSUPPORTED) return 29;

    return 0;
}

int main(int argc, char **argv) {
    int require_dbus = 0;
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--require-dbus") == 0) require_dbus = 1;
    }

    int rc = run_contract_and_watcherless_tests();
    if (rc != 0) {
        fprintf(stderr, "burin-linux-tray-test: contract/watcher-less test failed (rc=%d)\n", rc);
        return rc;
    }

    const char *bus = getenv("DBUS_SESSION_BUS_ADDRESS");
    if (bus && bus[0] != '\0') {
        rc = run_live_dbus_sni_test();
        if (rc != 0) {
            fprintf(stderr, "burin-linux-tray-test: live D-Bus SNI test failed (rc=%d)\n", rc);
            return rc;
        }
        printf("burin-linux-tray-test: PASS (contract + watcher-less + live D-Bus StatusNotifierItem/DBusMenu)\n");
        return 0;
    }

    if (require_dbus) {
        fprintf(stderr, "burin-linux-tray-test: FAIL (--require-dbus set but DBUS_SESSION_BUS_ADDRESS is unset)\n");
        return 30;
    }

    printf("burin-linux-tray-test: PASS (contract + watcher-less; live D-Bus skipped without session bus)\n");
    return 0;
}
