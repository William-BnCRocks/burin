#include <gtk/gtk.h>
#include <string.h>
#include "burin_components.h"

GtkWidget *burin_component_view(void (*effect)(int, const char *, const char *));
static int submitted;
static const char *expected = "body=Blue+%26+gold&intent=send";

static void effect(int kind, const char *path, const char *body) {
    g_assert_cmpint(kind, ==, 3);
    g_assert_cmpstr(path, ==, "/messages");
    g_assert_cmpstr(body, ==, expected);
    submitted++;
}

static GtkWidget *find_widget(GtkWidget *root, const char *label) {
    if (label && GTK_IS_LABEL(root) && !g_strcmp0(label, gtk_label_get_text(GTK_LABEL(root)))) return root;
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
    gtk_window_set_default_size(GTK_WINDOW(window), 640, 240);
    gtk_widget_show_all(window);
    GtkWidget *outer = gtk_widget_get_ancestor(find_widget(root, "Sent"), GTK_TYPE_SCROLLED_WINDOW);
    GtkAdjustment *scroll = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(outer));
    for (int i = 0; i < 3; i++) {
        gtk_adjustment_set_value(scroll, 80);
        g_assert_cmpfloat(gtk_adjustment_get_value(scroll), ==, 80);
        gtk_button_clicked(GTK_BUTTON(find_widget(root, i == 2 ? "Inbox" : "Sent")));
        g_assert_nonnull(find_widget(root, i == 2 ? "First light, final proofs" : "Re: Winter issue"));
        // Only the middle click refreshes the current route.
        g_assert_cmpfloat(gtk_adjustment_get_value(scroll), ==, (i == 1 ? 80 : 0));
    }
    gtk_button_clicked(GTK_BUTTON(find_widget(root, "Send")));
    g_assert_cmpint(submitted, ==, 0);
    GtkWidget *editor = find_widget(root, NULL);
    g_assert_nonnull(editor);
    GtkTextBuffer *buffer = g_object_ref(gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor)));
    gtk_text_buffer_set_text(buffer, "Blue & gold", -1);
    gtk_widget_grab_focus(editor);
    GtkTextIter start, end;
    gtk_text_buffer_get_iter_at_offset(buffer, &start, 2);
    gtk_text_buffer_get_iter_at_offset(buffer, &end, 8);
    gtk_text_buffer_select_range(buffer, &start, &end);
    for (int i = 0; i < 3; i++) {
        gtk_button_clicked(GTK_BUTTON(find_widget(root, i == 1 ? "Inbox" : "Sent")));
        g_assert_nonnull(find_widget(root, i == 1 ? "First light, final proofs" : "Re: Winter issue"));
        g_assert_true(find_widget(root, NULL) == editor);
        g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == editor);
        g_assert_true(gtk_text_buffer_get_selection_bounds(buffer, &start, &end));
        g_assert_cmpint(gtk_text_iter_get_offset(&start), ==, 2);
        g_assert_cmpint(gtk_text_iter_get_offset(&end), ==, 8);
    }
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
    // A model replacement must win over edits arriving from the retired buffer.
    g_assert_true(burin_ui_edit(4, "New", 3));
    gtk_button_clicked(GTK_BUTTON(find_widget(root, "Inbox")));
    GtkWidget *next = find_widget(root, NULL);
    g_assert_nonnull(next);
    GtkTextBuffer *current = gtk_text_view_get_buffer(GTK_TEXT_VIEW(next));
    g_assert_true(current != buffer);
    gtk_text_buffer_set_text(buffer, "late", -1);
    g_object_unref(buffer);
    gtk_text_buffer_get_bounds(current, &start, &end);
    char *value = gtk_text_buffer_get_text(current, &start, &end, TRUE);
    g_assert_cmpstr(value, ==, "New");
    g_free(value);
    expected = "body=New&intent=send";
    gtk_button_clicked(GTK_BUTTON(find_widget(root, "Send")));
    g_assert_cmpint(submitted, ==, 2);
    // The editor's authored border frames its whole box, not a shifted copy.
    while (gtk_events_pending()) gtk_main_iteration();
    GtkStyleContext *style = gtk_widget_get_style_context(next);
    GtkBorder border;
    gtk_style_context_get_border(style, gtk_style_context_get_state(style), &border);
    g_assert_cmpint(border.left, >, 0);
    GdkRGBA *color;
    gtk_style_context_get(style, gtk_style_context_get_state(style), "border-left-color", &color, NULL);
    g_assert_cmpfloat(color->alpha, ==, 1);
    uint32_t frame = 0xff000000u | (uint32_t)(color->red * 255 + .5) << 16 |
                     (uint32_t)(color->green * 255 + .5) << 8 | (uint32_t)(color->blue * 255 + .5);
    gdk_rgba_free(color);
    int width = gtk_widget_get_allocated_width(next), height = gtk_widget_get_allocated_height(next);
    surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, width, height);
    cr = cairo_create(surface);
    gtk_widget_draw(next, cr);
    cairo_surface_flush(surface);
    const unsigned char *row = cairo_image_surface_get_data(surface) + height / 2 * cairo_image_surface_get_stride(surface);
    memcpy(&pixel, row, sizeof pixel);
    g_assert_cmphex(pixel, ==, frame);
    memcpy(&pixel, row + (width - 1) * 4, sizeof pixel);
    g_assert_cmphex(pixel, ==, frame);
    memcpy(&pixel, row + border.left * 4, sizeof pixel);
    g_assert_cmphex(pixel, !=, frame);
    cairo_destroy(cr);
    cairo_surface_destroy(surface);
    gtk_widget_destroy(window);
    return 0;
}
