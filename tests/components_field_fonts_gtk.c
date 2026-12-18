// Link the GTK host with components built from components_field_fonts_gtk.zig.
#include <gtk/gtk.h>

GtkWidget *burin_component_view(void (*effect)(int, const char *, const char *));

static void check_style(GtkWidget *widget, const char *family, int padding, int border) {
    PangoContext *context = gtk_widget_get_pango_context(widget);
    g_assert_cmpstr(pango_font_description_get_family(pango_context_get_font_description(context)), ==, family);
    GtkStyleContext *style = gtk_widget_get_style_context(widget);
    GtkBorder edges;
    gtk_style_context_get_padding(style, gtk_style_context_get_state(style), &edges);
    g_assert_cmpint(edges.left, ==, padding);
    gtk_style_context_get_border(style, gtk_style_context_get_state(style), &edges);
    g_assert_cmpint(edges.left, ==, border);
}

static void check_fields(GtkWidget *widget, gpointer data) {
    if (GTK_IS_CONTAINER(widget))
        gtk_container_foreach(GTK_CONTAINER(widget), check_fields, data);
    if (!GTK_IS_LABEL(widget)) return;
    GtkLabel *label = GTK_LABEL(widget);
    gboolean password = g_str_equal(gtk_label_get_text(label), "Password");
    if (!password && !g_str_equal(gtk_label_get_text(label), "Note")) return;
    GtkWidget *editor = gtk_label_get_mnemonic_widget(label);
    g_assert_true(password ? GTK_IS_ENTRY(editor) : GTK_IS_TEXT_VIEW(editor));
    const char *family = password ? "DejaVu Sans" : "DejaVu Serif";
    check_style(widget, family, 0, 0);
    check_style(editor, family, password ? 10 : 13, password ? 1 : 3);
    *(unsigned *)data |= password ? 1 : 2;
}

int main(int argc, char **argv) {
    gtk_init(&argc, &argv);
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_container_add(GTK_CONTAINER(window), burin_component_view(NULL));
    gtk_widget_show_all(window);
    while (g_main_context_iteration(NULL, FALSE)) {}
    unsigned matched = 0;
    check_fields(window, &matched);
    g_assert_cmpuint(matched, ==, 3);
    gtk_widget_destroy(window);
    return 0;
}
