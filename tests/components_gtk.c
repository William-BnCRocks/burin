#include <gtk/gtk.h>
#include <string.h>
#include "burin_components.h"

GtkWidget *burin_component_view(void (*effect)(int, const char *, const char *));
static int submitted;

static void effect(int kind, const char *path, const char *body) {
    g_assert_cmpint(kind, ==, 3);
    g_assert_cmpstr(path, ==, "/messages");
    g_assert_cmpstr(body, ==, "body=Blue+%26+gold&intent=send");
    submitted++;
}

static GtkWidget *find_widget(GtkWidget *root, const char *label) {
    if (!label && GTK_IS_TEXT_VIEW(root)) return root;
    if (label && GTK_IS_BUTTON(root) && !g_strcmp0(label, gtk_button_get_label(GTK_BUTTON(root)))) return root;
    if (!GTK_IS_CONTAINER(root)) return NULL;
    GList *children = gtk_container_get_children(GTK_CONTAINER(root));
    GtkWidget *found = NULL;
    for (GList *child = children; child && !found; child = child->next)
        found = find_widget(child->data, label);
    g_list_free(children);
    return found;
}

int main(int argc, char **argv) {
    gtk_init(&argc, &argv);
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    GtkWidget *root = burin_component_view(effect);
    gtk_container_add(GTK_CONTAINER(window), root);
    gtk_widget_show_all(window);
    gtk_button_clicked(GTK_BUTTON(find_widget(root, "Send")));
    g_assert_cmpint(submitted, ==, 0);
    GtkWidget *editor = find_widget(root, NULL);
    g_assert_nonnull(editor);
    gtk_text_buffer_set_text(gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor)), "Blue & gold", -1);
    gtk_button_clicked(GTK_BUTTON(find_widget(root, "Sent")));
    gtk_button_clicked(GTK_BUTTON(find_widget(root, "Send")));
    g_assert_cmpint(submitted, ==, 1);
    GtkWidget *send = find_widget(root, "Send");
    cairo_surface_t *surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, 128, 64);
    cairo_t *cr = cairo_create(surface);
    gtk_render_background(gtk_widget_get_style_context(send), cr, 0, 0, 128, 64);
    cairo_surface_flush(surface);
    uint32_t pixel;
    memcpy(&pixel, cairo_image_surface_get_data(surface) +
           32 * cairo_image_surface_get_stride(surface) + 64 * 4, sizeof pixel);
    g_assert_cmphex(pixel, ==, 0xff143f3f);
    cairo_destroy(cr);
    cairo_surface_destroy(surface);
    gtk_widget_destroy(window);
    return 0;
}
