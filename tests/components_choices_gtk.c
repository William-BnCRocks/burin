#include <gtk/gtk.h>
#include "burin_components.h"

GtkWidget *burin_component_view(void (*effect)(int, const char *, const char *));

static GtkWidget *controls[7];
static GtkWidget *message;
static void collect(GtkWidget *widget, gpointer data) {
    if (GTK_IS_LABEL(widget) && gtk_style_context_has_class(gtk_widget_get_style_context(widget), GTK_STYLE_CLASS_ERROR))
        message = widget;
    guint id = GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(widget), "burin-id"));
    if (id && id < G_N_ELEMENTS(controls)) controls[id] = widget;
    if (GTK_IS_CONTAINER(widget)) gtk_container_foreach(GTK_CONTAINER(widget), collect, data);
}

static void settle(void) {
    for (int i = 0; i < 150; ++i) {
        while (g_main_context_iteration(NULL, FALSE)) {}
        g_usleep(2000);
    }
}

static int submissions;
static void effect(int action, const char *path, const char *body) {
    g_assert_cmpint(action, ==, 3);
    g_assert_cmpstr(path, ==, "/save");
    g_assert_cmpstr(body, ==, "sort=a%26b&note=draft&action=save");
    submissions++;
}

int main(int argc, char **argv) {
    gtk_init(&argc, &argv);
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_default_size(GTK_WINDOW(window), 450, 500);
    gtk_container_add(GTK_CONTAINER(window), burin_component_view(effect));
    gtk_widget_show_all(window);
    settle();
    collect(window, NULL);
    g_assert_true(GTK_IS_CHECK_BUTTON(controls[1]));
    g_assert_true(gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(controls[1])));
    g_assert_cmpstr(gtk_button_get_label(GTK_BUTTON(controls[1])), ==, "猫: [ ]");
    g_assert_true(GTK_IS_COMBO_BOX_TEXT(controls[2]));
    g_assert_cmpint(gtk_combo_box_get_active(GTK_COMBO_BOX(controls[2])), ==, 1);
    g_assert_false(gtk_widget_is_sensitive(controls[3]));
    GList *labels = gtk_widget_list_mnemonic_labels(controls[2]);
    g_assert_nonnull(labels);
    g_assert_cmpstr(gtk_label_get_text(GTK_LABEL(labels->data)), ==, "Sort: α");
    PangoContext *context = gtk_widget_get_pango_context(labels->data);
    g_assert_cmpstr(pango_font_description_get_family(pango_context_get_font_description(context)), ==, "DejaVu Sans Mono");
    g_list_free(labels);
    // An invalid edit rolls back. A successful shortcut must clear its error.
    g_assert_nonnull(message);
    gtk_combo_box_set_active(GTK_COMBO_BOX(controls[2]), -1);
    g_assert_cmpint(gtk_combo_box_get_active(GTK_COMBO_BOX(controls[2])), ==, 1);
    g_assert_true(gtk_widget_get_visible(message));
    g_assert_cmpstr(gtk_label_get_text(GTK_LABEL(message)), ==, "Could not save the choice.");
    GdkEventKey key = { .type = GDK_KEY_PRESS, .window = gtk_widget_get_window(window),
        .keyval = GDK_KEY_j, .state = GDK_CONTROL_MASK };
    gboolean handled = FALSE;
    g_signal_emit_by_name(window, "key-press-event", &key, &handled);
    g_assert_true(handled);
    g_assert_cmpint(gtk_combo_box_get_active(GTK_COMBO_BOX(controls[2])), ==, 0);
    g_assert_false(gtk_widget_get_visible(message));
    gtk_combo_box_set_active(GTK_COMBO_BOX(controls[2]), 1);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(controls[4]));
    gtk_text_buffer_set_text(buffer, "draft", -1);
    gtk_widget_grab_focus(controls[1]);
    g_assert_true(gtk_bindings_activate(G_OBJECT(window), GDK_KEY_space, 0));
    settle();
    g_assert_false(gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(controls[1])));
    gtk_widget_grab_focus(controls[2]);
    g_assert_true(gtk_bindings_activate(G_OBJECT(controls[2]), GDK_KEY_Up, 0));
    GtkWidget *focus = gtk_window_get_focus(GTK_WINDOW(window));
    g_assert_true(focus == controls[2] || gtk_widget_is_ancestor(focus, controls[2]));
    gtk_window_resize(GTK_WINDOW(window), 800, 500);
    settle();
    BurinChoice choice;
    g_assert_false(burin_ui_choice(3, &choice));
    g_assert_true(burin_ui_choice(2, &choice) && choice.selected == 0);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == focus);
    g_assert_true(gtk_text_view_get_buffer(GTK_TEXT_VIEW(controls[4])) == buffer);
    gtk_button_clicked(GTK_BUTTON(controls[5]));
    g_assert_cmpint(submissions, ==, 1);
    // Model edits must update reused controls without toggling back.
    g_assert_cmpint(burin_ui_activate(1), ==, 1);
    g_assert_true(burin_ui_select(2, 1));
    gtk_window_resize(GTK_WINDOW(window), 450, 500);
    settle();
    g_assert_true(gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(controls[1])));
    g_assert_cmpint(gtk_combo_box_get_active(GTK_COMBO_BOX(controls[2])), ==, 1);
    g_assert_true(burin_ui_choice(1, &choice) && choice.checked);
    g_assert_true(burin_ui_choice(2, &choice) && choice.selected == 1);
    gtk_widget_destroy(window);
}
