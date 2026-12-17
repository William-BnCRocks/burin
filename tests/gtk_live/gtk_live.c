#include "live.h"
#include <epoxy/gl.h>
#include <gtk/gtk.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct {
    float rect[4], radii[4], color[4], border[4], shadow[4], clip[4];
    float width, blur, dx, dy;
    uint32_t kind, flags, node, z;
} Record;
_Static_assert(sizeof(Record) == 128, "Burin record");
static GtkWidget *window, *area, *title, *entry;
static int width, height, mode, fd = -1;
static unsigned tick, count;
static gboolean pending, rendered, offer;
static gint64 started, ready, stepped, painted, previous;
static char text[192];
static void draw_gl(unsigned n);

static gboolean draw_cpu(GtkWidget *widget, cairo_t *c, gpointer ignored) {
    (void)widget;
    (void)ignored;
    if (!pending || rendered)
        return FALSE;
    const Record *r = live_records();
    cairo_set_line_cap(c, CAIRO_LINE_CAP_ROUND);
    for (unsigned i = 0; i < count; i++, r++) {
        double x = r->rect[0], y = r->rect[1], w = r->rect[2], h = r->rect[3];
        cairo_set_source_rgba(c, r->color[0], r->color[1], r->color[2], r->color[3]);
        if (r->kind == 4) {
            cairo_move_to(c, x, y);
            cairo_line_to(c, w, h);
            cairo_set_line_width(c, r->width);
            cairo_stroke(c);
        } else if (r->kind == 0) {
            double k = fmin(r->radii[0], fmin(w, h) / 2);
            if (k > 0) {
                cairo_new_sub_path(c);
                cairo_arc(c, x + w - k, y + k, k, -G_PI_2, 0);
                cairo_arc(c, x + w - k, y + h - k, k, 0, G_PI_2);
                cairo_arc(c, x + k, y + h - k, k, G_PI_2, G_PI);
                cairo_arc(c, x + k, y + k, k, G_PI, 3 * G_PI_2);
                cairo_close_path(c);
            } else
                cairo_rectangle(c, x, y, w, h);
            cairo_fill(c);
        } else
            g_error("Unknown kind");
    }
    if (cairo_status(c) != CAIRO_STATUS_SUCCESS)
        g_error("Cairo");
    painted = g_get_monotonic_time();
    rendered = TRUE;
    return FALSE;
}

static gboolean draw_gpu(GtkGLArea *a, GdkGLContext *context, gpointer data) {
    (void)a;
    (void)context;
    (void)data;
    if (!pending || rendered)
        return TRUE;
    draw_gl(count);
    painted = g_get_monotonic_time();
    rendered = TRUE;
    return TRUE;
}

static gboolean advance(GtkWidget *widget, GdkFrameClock *clock, gpointer data) {
    (void)widget;
    (void)clock;
    (void)data;
    if (pending || tick == 256)
        return G_SOURCE_CONTINUE;
    started = g_get_monotonic_time();
    if (fd >= 0 && tick % 64 == 0 && getenv("LIVE_STAGED") && live_begin(fd)) g_error("Prefetch failed");
    offer = fd >= 0 && tick % 64 == 32;
    if (offer && live_exchange(fd) != 0)
        g_error("Exchange failed at %u", tick);
    ready = g_get_monotonic_time();
    count = live_step(tick);
    unsigned gen = fd < 0 ? 1 : 1 + (tick + 32) / 64;
    if (count < 501 || count > 4096 || live_generation() != gen || live_calls() != tick + 1)
        g_error("Invariant failed at %u", tick);
    static char previous_label[96];
    if (offer && !strcmp(previous_label, live_label()))
        g_error("Label did not update");
    g_strlcpy(previous_label, live_label(), sizeof previous_label);
    g_snprintf(text, sizeof text, "%s  %s", live_label(), live_metric());
    if (mode != 2)
        gtk_label_set_text(GTK_LABEL(title), text);
    if (!tick && mode != 2)
        gtk_editable_select_region(GTK_EDITABLE(entry), 2, 6);
    stepped = g_get_monotonic_time();
    pending = TRUE;
    rendered = FALSE;
    if (mode)
        gtk_gl_area_queue_render(GTK_GL_AREA(area));
    else
        gtk_widget_queue_draw(area);
    return G_SOURCE_CONTINUE;
}

static void finish(GdkFrameClock *clock, gpointer data) {
    (void)clock;
    (void)data;
    if (!rendered || !pending)
        return;
    gint64 now = g_get_monotonic_time();
    if (mode != 2) {
        int a, b;
        if (gtk_window_get_focus(GTK_WINDOW(window)) != entry ||
            !gtk_editable_get_selection_bounds(GTK_EDITABLE(entry), &a, &b) || a != 2 || b != 6 ||
            strcmp(gtk_entry_get_text(GTK_ENTRY(entry)), "Draft held") != 0 ||
            strcmp(gtk_label_get_text(GTK_LABEL(title)), text) != 0)
            g_error("Control continuity");
    }
    printf("%u,%u,%u,%d,%ld,%ld,%ld,%ld,%ld,%ld,%ld\n", tick, live_generation(), count, offer, started,
           ready - started, stepped - ready, painted - stepped, now - started,
           previous ? now - previous : 0, now);
    previous = now;
    pending = FALSE;
    if (++tick == 256)
        gtk_main_quit();
}

int main(int argc, char **argv) {
    if (argc != 7)
        return 2;
    int scene = atoi(argv[2]);
    mode = atoi(argv[3]);
    int changing = atoi(argv[4]);
    width = atoi(argv[5]);
    height = atoi(argv[6]);
    gtk_init(&argc, &argv);
    if (live_init(argv[1], scene, width, height))
        g_error("Could not initialize");
    if (changing && (fd = live_connect(getenv("LIVE_PORT") ? atoi(getenv("LIVE_PORT")) : 18905)) < 0)
        g_error("Peer");
    window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_decorated(GTK_WINDOW(window), FALSE);
    gtk_window_set_resizable(GTK_WINDOW(window), FALSE);
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_container_add(GTK_CONTAINER(window), box);
    if (mode != 2) {
        GtkWidget *bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
        title = gtk_label_new("Starting");
        entry = gtk_entry_new();
        gtk_entry_set_text(GTK_ENTRY(entry), "Draft held");
        gtk_box_pack_start(GTK_BOX(bar), title, TRUE, TRUE, 0);
        gtk_box_pack_start(GTK_BOX(bar), entry, FALSE, FALSE, 0);
        gtk_box_pack_start(GTK_BOX(box), bar, FALSE, FALSE, 0);
    }
    area = mode ? gtk_gl_area_new() : gtk_drawing_area_new();
    gtk_widget_set_size_request(area, width, height);
    gtk_box_pack_start(GTK_BOX(box), area, FALSE, FALSE, 0);
    if (mode) {
        gtk_gl_area_set_required_version(GTK_GL_AREA(area), 3, 3);
        gtk_gl_area_set_auto_render(GTK_GL_AREA(area), FALSE);
        g_signal_connect(area, "render", G_CALLBACK(draw_gpu), NULL);
    } else
        g_signal_connect(area, "draw", G_CALLBACK(draw_cpu), NULL);
    gtk_widget_show_all(window);
    if (mode != 2)
        gtk_widget_grab_focus(entry);
    if (mode) {
        gtk_gl_area_make_current(GTK_GL_AREA(area));
        if (gtk_gl_area_get_error(GTK_GL_AREA(area)))
            g_error("GL context");
        fprintf(stderr, "renderer %s version %s\n", glGetString(GL_RENDERER), glGetString(GL_VERSION));
    }
    GdkFrameClock *clock = gtk_widget_get_frame_clock(area);
    g_signal_connect_after(clock, "after-paint", G_CALLBACK(finish), NULL);
    gtk_widget_add_tick_callback(area, advance, NULL, NULL);
    puts(
        "tick,generation,count,offer,start_us,exchange_us,step_us,paint_us,work_us,interval_us,end_us");
    gtk_main();
    if (fd >= 0 && getenv("LIVE_STAGED") && live_end(fd)) g_error("ACK failed");
    if (fd >= 0)
        close(fd);
    live_close();
    return tick == 256 ? 0 : 1;
}

#include "gl.inc"
