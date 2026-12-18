#include <gtk/gtk.h>
#include "burin_components.h"
#include "../hosts/linux/burin_gtk_fonts.h"

GtkWidget *burin_component_view(void (*effect)(int, const char *, const char *));

static void check_label(GtkWidget *widget, gpointer data) {
    unsigned *matched = data;
    if (GTK_IS_CONTAINER(widget))
        gtk_container_foreach(GTK_CONTAINER(widget), check_label, data);
    if (!GTK_IS_LABEL(widget)) return;
    const char *label = gtk_label_get_text(GTK_LABEL(widget));
    if (g_strcmp0(label, "Body") && g_strcmp0(label, "Override")) return;
    const char *family = g_str_equal(label, "Body") ? "DejaVu Sans Mono" : "DejaVu Serif";
    PangoContext *context = gtk_widget_get_pango_context(widget);
    PangoFontDescription *style = pango_context_get_font_description(context);
    g_assert_cmpstr(pango_font_description_get_family(style), ==, family);
    PangoFont *actual = pango_context_load_font(context, style);
    g_assert_nonnull(actual);
    PangoFontDescription *face = pango_font_describe(actual);
    g_assert_cmpstr(pango_font_description_get_family(face), ==, family);
    pango_font_description_free(face);
    g_object_unref(actual);
    ++*matched;
}

int main(int argc, char **argv) {
    g_assert_cmpint(argc, ==, 3);
    // Start without system font directories. Success must come from the
    // registered files, even if both families are installed on this host.
    FcConfig *config = FcConfigCreate();
    g_assert_nonnull(config);
    g_assert_true(FcConfigSetCurrent(config));
    gtk_init(&argc, &argv);
    g_assert_false(burin_gtk_add_font_file(config, NULL));
    g_assert_true(burin_gtk_add_font_file(config, argv[1]));
    g_assert_true(burin_gtk_add_font_file(config, argv[2]));
    FcConfigDestroy(config);
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_container_add(GTK_CONTAINER(window), burin_component_view(NULL));
    gtk_widget_show_all(window);
    while (g_main_context_iteration(NULL, FALSE)) {}
    unsigned matched = 0;
    check_label(window, &matched);
    g_assert_cmpuint(matched, ==, 2);
    gtk_widget_destroy(window);
    g_print("Native GTK fonts passed\n");
    return 0;
}
