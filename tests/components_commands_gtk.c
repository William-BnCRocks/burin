// Link the GTK host with a components library built from examples/commands.zig.
// Exercise real command filtering, actions and timing without a second UI model.
#include <gtk/gtk.h>
#include "burin_components.h"

GtkWidget *burin_component_view(void (*effect)(int, const char *, const char *));

static GtkWidget *find(GtkWidget *root, GType type, const char *name) {
    if (g_type_is_a(G_OBJECT_TYPE(root), type)) {
        const char *s = GTK_IS_BUTTON(root) ? gtk_button_get_label(GTK_BUTTON(root)) :
                        GTK_IS_LABEL(root) ? gtk_label_get_text(GTK_LABEL(root)) : NULL;
        if (!name || !g_strcmp0(name, s)) return root;
    }
    if (!GTK_IS_CONTAINER(root)) return NULL;
    GList *children = gtk_container_get_children(GTK_CONTAINER(root));
    GtkWidget *match = NULL;
    for (GList *p = children; p && !match; p = p->next) match = find(p->data, type, name);
    g_list_free(children);
    return match;
}

static void key(GtkWindow *window, guint keyval, guint modifiers) {
    GdkEventKey e = { .type = GDK_KEY_PRESS, .keyval = keyval, .state = modifiers };
    gboolean handled = FALSE;
    g_signal_emit_by_name(window, "key-press-event", &e, &handled);
    g_assert_true(handled);
}

static void settle(void) {
    while (g_main_context_iteration(NULL, FALSE)) {}
}

int main(int argc, char **argv) {
    gtk_init(&argc, &argv);
    GtkWindow *window = GTK_WINDOW(gtk_window_new(GTK_WINDOW_TOPLEVEL));
    gtk_window_set_default_size(window, 800, 500);
    GtkWidget *root = burin_component_view(NULL);
    gtk_container_add(GTK_CONTAINER(window), root);
    gtk_widget_show_all(GTK_WIDGET(window));
    settle();
    GtkWidget *launcher = find(root, GTK_TYPE_BUTTON, "Commands");
    GtkWidget *inbox = find(root, GTK_TYPE_BUTTON, "Inbox");
    g_assert_nonnull(launcher);
    g_assert_nonnull(inbox);
    g_assert_nonnull(find(root, GTK_TYPE_TEXT_VIEW, NULL));
    gtk_widget_grab_focus(inbox);
    key(window, GDK_KEY_k, GDK_CONTROL_MASK);
    GtkWidget *entry = gtk_window_get_focus(window);
    g_assert_true(GTK_IS_ENTRY(entry));
    GtkWidget *popup = gtk_widget_get_ancestor(entry, GTK_TYPE_POPOVER);
    GtkListBox *list = GTK_LIST_BOX(find(popup, GTK_TYPE_LIST_BOX, NULL));
    g_assert_nonnull(list);
    GtkListBoxRow *disabled = gtk_list_box_get_row_at_index(list, 3);
    g_assert_nonnull(disabled);
    g_assert_false(gtk_widget_get_sensitive(GTK_WIDGET(disabled)));
    g_signal_emit_by_name(list, "row-activated", disabled);
    g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 1);
    key(window, GDK_KEY_Escape, 0);
    g_assert_true(gtk_window_get_focus(window) == inbox);
    gtk_button_clicked(GTK_BUTTON(launcher));
    gtk_entry_set_text(GTK_ENTRY(entry), "details");
    g_assert_cmpuint(burin_ui_command_get(2, 0), ==, 1);
    g_assert_null(gtk_list_box_get_row_at_index(list, 1));
    // An oversized paste must not leave the previous actionable results
    // displayed under a different filter.
    char *oversized = g_strnfill(257, 'x');
    gtk_entry_set_text(GTK_ENTRY(entry), oversized);
    g_free(oversized);
    g_assert_cmpstr(gtk_entry_get_text(GTK_ENTRY(entry)), ==, burin_ui_command_text(6, 0));
    key(window, GDK_KEY_Return, 0);
    g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 2);
    g_assert_true(gtk_widget_get_visible(find(popup, GTK_TYPE_LABEL, "Saved locally.")));
    g_signal_emit_by_name(list, "row-activated", gtk_list_box_get_row_at_index(list, 0));
    GtkWidget *notice = find(root, GTK_TYPE_LABEL, "Saved");
    g_assert_nonnull(notice);
    g_assert_cmpint(atk_object_get_role(gtk_widget_get_accessible(notice)), ==, ATK_ROLE_STATUSBAR);
    GtkWidget *toast = gtk_widget_get_parent(notice);
    g_assert_true(gtk_widget_get_visible(toast));
    guint first = burin_ui_command_get(5, 0);
    guint lifetime = burin_ui_command_get(8, 0);
    g_usleep(150000);
    key(window, GDK_KEY_n, GDK_CONTROL_MASK);
    g_assert_cmpuint(burin_ui_command_get(5, 0), !=, first);
    g_assert_cmpuint(burin_ui_command_get(8, 0), ==, lifetime);
    g_usleep(150000);
    gtk_button_clicked(GTK_BUTTON(find(toast, GTK_TYPE_BUTTON, NULL)));
    g_assert_cmpuint(burin_ui_command_get(5, 0), ==, first);
    g_assert_cmpuint(burin_ui_command_get(8, 0), <=, lifetime - 300);
    // Simulate the displayed notice disappearing before its click is delivered.
    key(window, GDK_KEY_n, GDK_CONTROL_MASK);
    g_assert_true(burin_ui_command_event(7, 0, NULL, 0));
    gtk_button_clicked(GTK_BUTTON(find(toast, GTK_TYPE_BUTTON, NULL)));
    g_assert_cmpuint(burin_ui_command_get(5, 0), ==, first);
    gint64 deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
    while (gtk_widget_get_visible(toast) && g_get_monotonic_time() < deadline) {
        settle();
        g_usleep(10000);
    }
    g_assert_false(gtk_widget_get_visible(toast));
    g_assert_cmpuint(burin_ui_command_get(5, 0), ==, 0);
    gtk_button_clicked(GTK_BUTTON(launcher));
    gtk_entry_set_text(GTK_ENTRY(entry), "archive");
    key(window, GDK_KEY_Return, 0);
    settle();
    g_assert_null(find(root, GTK_TYPE_TEXT_VIEW, NULL));
    g_assert_nonnull(find(root, GTK_TYPE_LABEL, "Archive"));
    g_assert_false(gtk_widget_get_visible(popup));
    gtk_widget_destroy(GTK_WIDGET(window));
    settle();
    g_print("GTK commands.zig search, popover, focus, toast and navigation passed\n");
    return 0;
}
