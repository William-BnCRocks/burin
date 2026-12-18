// Link the GTK host with a components library built from examples/commands.zig.
// Exercise real command filtering, actions and timing without a second UI model.
#include <gtk/gtk.h>
#include "burin_components.h"

GtkWidget *burin_component_view(void (*effect)(int, const char *, const char *));

#ifdef BURIN_GTK_TEST_CLOCK
guint burin_gtk_test_shortcut_key(GdkKeymap *, const GdkEventKey *);
void burin_gtk_test_refresh_commands(GtkWidget *);
gboolean burin_gtk_test_anchor_visible(GtkWidget *, GtkWidget *);
static gint64 fake_ms = 1000000;
static gint64 offset_ms;
static gboolean real_time;
gint64 burin_gtk_test_now_ms(void) {
    return real_time ? g_get_monotonic_time() / 1000 + offset_ms : fake_ms;
}
#endif

static guint announcements;
static char *announced_text;
static AtkRole announced_role;
static void announcement(AtkObject *accessible, gpointer data) {
    (void)data;
    announcements++;
    g_free(announced_text);
    announced_text = g_strdup(atk_object_get_name(accessible));
    announced_role = atk_object_get_role(accessible);
}

static void destroy_after_click(GtkButton *button, GtkWidget *root) {
    (void)button;
    gtk_widget_destroy(root);
}

static GtkWidget *find(GtkWidget *root, GType type, const char *name) {
    if (g_type_is_a(G_OBJECT_TYPE(root), type)) {
        const char *s = GTK_IS_BUTTON(root) ? gtk_button_get_label(GTK_BUTTON(root)) :
                        GTK_IS_LABEL(root) ? gtk_label_get_text(GTK_LABEL(root)) : NULL;
        if (!name || !g_strcmp0(name, s) || !g_strcmp0(name, gtk_widget_get_name(root))) return root;
    }
    if (!GTK_IS_CONTAINER(root)) return NULL;
    GList *children = gtk_container_get_children(GTK_CONTAINER(root));
    GtkWidget *match = NULL;
    for (GList *p = children; p && !match; p = p->next) match = find(p->data, type, name);
    g_list_free(children);
    return match;
}

static void key(GtkWindow *window, guint keyval, guint modifiers) {
    GdkEvent *event = gdk_event_new(GDK_KEY_PRESS);
    GtkWidget *grab = gtk_grab_get_current();
    GtkWidget *target = grab ? grab : GTK_WIDGET(window);
    event->key.window = g_object_ref(gtk_widget_get_window(target));
    event->key.send_event = TRUE;
    event->key.time = GDK_CURRENT_TIME;
    event->key.keyval = keyval;
    event->key.hardware_keycode = 38;
    event->key.state = modifiers;
    GdkSeat *seat = gdk_display_get_default_seat(gdk_display_get_default());
    gdk_event_set_device(event, gdk_seat_get_keyboard(seat));
    gtk_main_do_event(event);
    event->key.type = GDK_KEY_RELEASE;
    g_object_unref(event->key.window);
    event->key.window = g_object_ref(gtk_widget_get_window(GTK_WIDGET(window)));
    gtk_main_do_event(event);
    gdk_event_free(event);
}

static void settle(void) {
    while (g_main_context_iteration(NULL, FALSE)) {}
}

int main(int argc, char **argv) {
    gtk_init(&argc, &argv);
    GtkWindow *window = GTK_WINDOW(gtk_window_new(GTK_WINDOW_TOPLEVEL));
    gtk_window_set_default_size(window, 640, 480);
#ifdef BURIN_GTK_TEST_CLOCK
    GdkKeymap *map = gdk_keymap_get_for_display(gtk_widget_get_display(GTK_WIDGET(window)));
    GdkKeymapKey *keys = NULL;
    gint n = 0;
    if (gdk_keymap_get_entries_for_keyval(map, GDK_KEY_1, &keys, &n)) {
        for (gint i = 0; i < n; i++) {
            if (keys[i].level != 0) continue;
            GdkEventKey shifted = { .keyval = GDK_KEY_exclam, .hardware_keycode = keys[i].keycode,
                                    .group = keys[i].group, .state = GDK_CONTROL_MASK | GDK_SHIFT_MASK };
            g_assert_cmpuint(burin_gtk_test_shortcut_key(map, &shifted), ==, GDK_KEY_1);
            shifted.state = GDK_CONTROL_MASK;
            g_assert_cmpuint(burin_gtk_test_shortcut_key(map, &shifted), ==, GDK_KEY_exclam);
            break;
        }
        g_free(keys);
    }
#endif
    GtkWidget *root = burin_component_view(NULL);
    gtk_container_add(GTK_CONTAINER(window), root);
    gtk_widget_show_all(GTK_WIDGET(window));
    settle();
    GtkWidget *launcher = find(root, GTK_TYPE_BUTTON, "Commands");
    GtkWidget *inbox = find(root, GTK_TYPE_BUTTON, "Inbox");
    g_assert_nonnull(launcher);
    g_assert_cmpuint(GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(launcher), "burin-id")), ==, 4);
    g_assert_nonnull(gtk_widget_get_ancestor(launcher, GTK_TYPE_SCROLLED_WINDOW));
    g_assert_nonnull(inbox);
    g_assert_nonnull(find(root, GTK_TYPE_TEXT_VIEW, NULL));
#ifdef BURIN_GTK_TEST_CLOCK
    g_assert_true(burin_gtk_test_anchor_visible(root, inbox));
    GtkAllocation original, offscreen;
    gtk_widget_get_allocation(inbox, &original);
    offscreen = original;
    offscreen.y += 10000;
    gtk_widget_size_allocate(inbox, &offscreen);
    g_assert_false(burin_gtk_test_anchor_visible(root, inbox));
    gtk_widget_size_allocate(inbox, &original);
    // An anchor can be inside its immediate pane and clipped by an outer pane.
    GtkWidget *outer = gtk_scrolled_window_new(NULL, NULL);
    GtkWidget *content = gtk_fixed_new();
    GtkWidget *inner = gtk_scrolled_window_new(NULL, NULL);
    GtkWidget *anchor = gtk_button_new_with_label("Nested anchor");
    gtk_widget_set_size_request(outer, 200, 40);
    gtk_widget_set_size_request(content, 200, 600);
    gtk_widget_set_size_request(inner, 120, 40);
    gtk_container_add(GTK_CONTAINER(inner), anchor);
    gtk_fixed_put(GTK_FIXED(content), inner, 0, 300);
    gtk_container_add(GTK_CONTAINER(outer), content);
    gtk_box_pack_end(GTK_BOX(root), outer, FALSE, FALSE, 0);
    gtk_widget_show_all(outer);
    settle();
    g_assert_false(burin_gtk_test_anchor_visible(root, anchor));
    gtk_widget_destroy(outer);
#endif
    GtkWidget *announcer = find(root, GTK_TYPE_LABEL, "burin-announcements");
    g_assert_nonnull(announcer);
    g_signal_connect(gtk_widget_get_accessible(announcer), "visible-data-changed",
                     G_CALLBACK(announcement), NULL);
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
    GtkListBoxRow *first_row = gtk_list_box_get_row_at_index(list, 0);
    GtkListBoxRow *second_row = gtk_list_box_get_row_at_index(list, 1);
    gtk_widget_grab_focus(GTK_WIDGET(first_row));
    g_assert_true(gtk_window_get_focus(window) == GTK_WIDGET(first_row));
    key(window, GDK_KEY_Down, 0);
    g_assert_true(gtk_list_box_get_selected_row(list) == second_row);
    g_assert_true(gtk_window_get_focus(window) == GTK_WIDGET(second_row));
    g_assert_true(gtk_widget_activate(gtk_window_get_focus(window)));
    g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 2);
    key(window, GDK_KEY_Escape, 0);
    gtk_widget_grab_focus(inbox);
    key(window, GDK_KEY_k, GDK_CONTROL_MASK);
    g_assert_true(gtk_window_get_focus(window) == entry);
    // Escape during preedit must stay inside the native editor.
    g_signal_emit_by_name(entry, "preedit-changed", "composing");
    key(window, GDK_KEY_Escape, 0);
    g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 1);
    g_assert_true(gtk_widget_get_visible(popup));
    g_signal_emit_by_name(entry, "preedit-changed", "");
    key(window, GDK_KEY_Escape, 0);
    g_assert_true(gtk_window_get_focus(window) == inbox);
    GtkWidget *text_editor = find(root, GTK_TYPE_TEXT_VIEW, NULL);
    gtk_widget_grab_focus(text_editor);
    g_signal_emit_by_name(text_editor, "preedit-changed", "composing");
    key(window, GDK_KEY_Escape, 0);
    g_assert_true(gtk_window_get_focus(window) == text_editor);
    g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 0);
    g_signal_emit_by_name(text_editor, "preedit-changed", "");
    // Native focus can move without activating a Zig control.
    GtkWidget *editor = find(root, GTK_TYPE_BUTTON, "Archive");
    gtk_widget_grab_focus(editor);
    key(window, GDK_KEY_k, GDK_CONTROL_MASK);
    key(window, GDK_KEY_Escape, 0);
    g_assert_true(gtk_window_get_focus(window) == editor);
    gtk_button_clicked(GTK_BUTTON(launcher));
    g_assert_cmpuint(burin_ui_command_get(9, 0), ==, 4);
    g_assert_true(gtk_popover_get_relative_to(GTK_POPOVER(popup)) == launcher);
    g_assert_true(find(root, GTK_TYPE_TEXT_VIEW, NULL) == text_editor);
    g_assert_null(find(root, GTK_TYPE_LABEL, "This action is unavailable."));
    key(window, GDK_KEY_Escape, 0);
    g_assert_true(gtk_window_get_focus(window) == launcher);
    // Zig refuses an overlong draft. Keep it and its error, let only the
    // app's palette button open, and block links, submits and commands.
    g_assert_cmpuint(burin_ui_command_get(16, 4), ==, 1);
    g_assert_cmpuint(burin_ui_command_get(16, 5), ==, 0); // Archive page only.
    g_assert_cmpuint(burin_ui_command_get(16, 3), ==, 0);
    g_assert_cmpuint(burin_ui_command_get(16, 1), ==, 0);
    g_assert_cmpuint(burin_ui_command_get(16, 0), ==, 0);
    GtkTextBuffer *draft = gtk_text_view_get_buffer(GTK_TEXT_VIEW(text_editor));
    char *overlong = g_strnfill(4097, 'x');
    gtk_text_buffer_set_text(draft, overlong, -1);
    GtkWidget *refusal = find(root, GTK_TYPE_LABEL, "Could not save the edit. Shorten the text and try again.");
    g_assert_nonnull(refusal);
    g_assert_true(gtk_widget_get_visible(refusal));
    gtk_button_clicked(GTK_BUTTON(inbox));
    gtk_widget_grab_focus(inbox);
    key(window, GDK_KEY_j, GDK_CONTROL_MASK);
    g_assert_true(find(root, GTK_TYPE_TEXT_VIEW, NULL) == text_editor);
    // Identity comes from the ID Zig projects, never from the label.
    g_object_set_data(G_OBJECT(launcher), "burin-id", GUINT_TO_POINTER(5));
    gtk_button_clicked(GTK_BUTTON(launcher));
    g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 0);
    g_object_set_data(G_OBJECT(launcher), "burin-id", GUINT_TO_POINTER(4));
    gtk_button_clicked(GTK_BUTTON(launcher));
    g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 1);
    g_assert_cmpuint(burin_ui_command_get(9, 0), ==, 4);
    g_assert_true(gtk_popover_get_relative_to(GTK_POPOVER(popup)) == launcher);
    g_assert_true(gtk_window_get_focus(window) == entry);
    g_assert_true(gtk_widget_get_visible(refusal));
    // A chosen command reaches Zig but its activation stays blocked.
    gtk_entry_set_text(GTK_ENTRY(entry), "archive");
    key(window, GDK_KEY_Return, 0);
    settle();
    g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 0);
    g_assert_true(find(root, GTK_TYPE_TEXT_VIEW, NULL) == text_editor);
    g_assert_true(gtk_window_get_focus(window) == launcher);
    gtk_button_clicked(GTK_BUTTON(launcher));
    key(window, GDK_KEY_Escape, 0);
    g_assert_true(gtk_window_get_focus(window) == launcher);
    gtk_widget_grab_focus(inbox);
    key(window, GDK_KEY_k, GDK_CONTROL_MASK);
    g_assert_true(gtk_window_get_focus(window) == entry);
    key(window, GDK_KEY_Escape, 0);
    g_assert_true(gtk_window_get_focus(window) == inbox);
    gtk_widget_grab_focus(text_editor);
    gtk_window_resize(window, 420, 480);
    settle();
    g_assert_true(find(root, GTK_TYPE_TEXT_VIEW, NULL) == text_editor);
    g_assert_true(gtk_widget_get_visible(refusal));
    g_assert_true(gtk_window_get_focus(window) == text_editor);
    GtkTextIter from, to;
    gtk_text_buffer_get_bounds(draft, &from, &to);
    char *kept = gtk_text_buffer_get_text(draft, &from, &to, TRUE);
    g_assert_cmpstr(kept, ==, overlong);
    g_free(kept);
    g_free(overlong);
    gtk_button_clicked(GTK_BUTTON(inbox));
    g_assert_true(find(root, GTK_TYPE_TEXT_VIEW, NULL) == text_editor);
    gtk_text_buffer_set_text(draft, "", -1);
    g_assert_false(gtk_widget_get_visible(refusal));
    gtk_window_resize(window, 640, 480);
    settle();
    gtk_widget_hide(launcher);
    gtk_widget_grab_focus(inbox);
    key(window, GDK_KEY_k, GDK_CONTROL_MASK);
    g_assert_true(gtk_window_get_focus(window) == entry);
    key(window, GDK_KEY_Escape, 0);
    g_assert_true(gtk_window_get_focus(window) == inbox);
    gtk_widget_show(launcher);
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
    GtkWidget *body = find(popup, GTK_TYPE_LABEL, "Saved locally.");
    g_assert_true(gtk_widget_get_visible(body));
    GtkWidget *description = gtk_widget_get_ancestor(body, GTK_TYPE_SCROLLED_WINDOW);
    g_assert_nonnull(description);
    char *long_body = g_strnfill(4096, 'x');
    gtk_label_set_text(GTK_LABEL(body), long_body);
    g_free(long_body);
    settle();
    GtkRequisition natural;
    gtk_widget_get_preferred_size(popup, NULL, &natural);
    g_assert_cmpint(natural.height, <, 480);
    g_assert_cmpint(gtk_widget_get_allocated_height(GTK_WIDGET(list)), >, 0);
    g_assert_false(gtk_widget_is_ancestor(GTK_WIDGET(list), description));
#ifdef BURIN_GTK_TEST_CLOCK
    // Model an already scrolled outer description. Both popovers use mode 2.
    GtkAdjustment *reading = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(description));
    gtk_adjustment_configure(reading, 120, 0, 800, 1, 100, 100);
    burin_gtk_test_refresh_commands(root);
    g_assert_cmpstr(gtk_label_get_text(GTK_LABEL(body)), ==, "Saved locally.");
    g_assert_cmpfloat(gtk_adjustment_get_value(reading), ==, 0);
    gtk_adjustment_configure(reading, 120, 0, 800, 1, 100, 100);
    burin_gtk_test_refresh_commands(root);
    g_assert_cmpfloat(gtk_adjustment_get_value(reading), ==, 120);
#endif
    g_signal_emit_by_name(list, "row-activated", gtk_list_box_get_row_at_index(list, 0));
    GtkWidget *notice = find(root, GTK_TYPE_LABEL, "Saved");
    g_assert_nonnull(notice);
    g_assert_cmpint(atk_object_get_role(gtk_widget_get_accessible(notice)), ==, ATK_ROLE_LABEL);
    g_assert_cmpuint(announcements, ==, 1);
    g_assert_cmpstr(announced_text, ==, burin_ui_command_text(7, 0));
    g_assert_cmpint(announced_role, ==, burin_ui_command_get(12, 0) ? ATK_ROLE_ALERT : ATK_ROLE_STATUSBAR);
    GtkWidget *toast = gtk_widget_get_parent(notice);
    g_assert_true(gtk_widget_get_visible(toast));
    guint first = burin_ui_command_get(5, 0);
    guint lifetime = burin_ui_command_get(8, 0);
#ifdef BURIN_GTK_TEST_CLOCK
    fake_ms += 150;
#else
    g_usleep(150000);
#endif
    key(window, GDK_KEY_n, GDK_CONTROL_MASK);
    g_assert_cmpuint(burin_ui_command_get(5, 0), !=, first);
    g_assert_cmpuint(announcements, ==, 2);
    g_assert_cmpuint(burin_ui_command_get(8, 0), ==, lifetime);
#ifdef BURIN_GTK_TEST_CLOCK
    fake_ms += 150;
#else
    g_usleep(150000);
#endif
    gtk_button_clicked(GTK_BUTTON(find(toast, GTK_TYPE_BUTTON, NULL)));
    g_assert_cmpuint(burin_ui_command_get(5, 0), ==, first);
    g_assert_cmpuint(burin_ui_command_get(8, 0), <=, lifetime - 300);
    g_assert_cmpuint(announcements, ==, 2);
    // Simulate the displayed notice disappearing before its click is delivered.
    key(window, GDK_KEY_n, GDK_CONTROL_MASK);
    g_assert_cmpuint(announcements, ==, 3);
    g_assert_true(burin_ui_command_event(7, 0, NULL, 0));
    gtk_button_clicked(GTK_BUTTON(find(toast, GTK_TYPE_BUTTON, NULL)));
    g_assert_cmpuint(burin_ui_command_get(5, 0), ==, first);
#ifdef BURIN_GTK_TEST_CLOCK
    offset_ms = fake_ms - g_get_monotonic_time() / 1000;
    real_time = TRUE;
#endif
    gint64 deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
    while (gtk_widget_get_visible(toast) && g_get_monotonic_time() < deadline) {
        settle();
        g_usleep(10000);
    }
    g_assert_false(gtk_widget_get_visible(toast));
    g_assert_cmpuint(burin_ui_command_get(5, 0), ==, 0);
    g_assert_cmpuint(announcements, ==, 3);
    // Expiry retains the last announcement id, while a reset permits reuse.
    g_assert_cmpuint(burin_ui_command_get(11, 0), ==, 3);
    burin_ui_reset();
    gtk_widget_grab_focus(find(root, GTK_TYPE_BUTTON, "Inbox"));
    key(window, GDK_KEY_n, GDK_CONTROL_MASK);
    g_assert_cmpuint(burin_ui_command_get(11, 0), ==, 1);
    g_assert_cmpuint(announcements, ==, 4);
    burin_ui_reset();
    // Navigate before the next push to exercise command's early action return.
    key(window, GDK_KEY_j, GDK_CONTROL_MASK);
    gtk_button_clicked(GTK_BUTTON(find(root, GTK_TYPE_BUTTON, "Inbox")));
    gtk_widget_grab_focus(find(root, GTK_TYPE_BUTTON, "Inbox"));
    key(window, GDK_KEY_n, GDK_CONTROL_MASK);
    g_assert_cmpuint(burin_ui_command_get(11, 0), ==, 1);
    g_assert_cmpuint(announcements, ==, 5);
    launcher = find(root, GTK_TYPE_BUTTON, "Commands");
    g_assert_nonnull(launcher);
    gtk_button_clicked(GTK_BUTTON(launcher));
    gtk_entry_set_text(GTK_ENTRY(entry), "archive");
    key(window, GDK_KEY_Return, 0);
    settle();
    g_assert_null(find(root, GTK_TYPE_TEXT_VIEW, NULL));
    g_assert_nonnull(find(root, GTK_TYPE_LABEL, "Archive"));
    g_assert_false(gtk_widget_get_visible(popup));
    launcher = find(root, GTK_TYPE_BUTTON, "Commands");
    g_assert_nonnull(launcher);
    gtk_button_clicked(GTK_BUTTON(launcher));
    g_assert_cmpuint(burin_ui_command_get(9, 0), ==, 5);
    g_assert_true(gtk_window_get_focus(window) == entry);
    key(window, GDK_KEY_Escape, 0);
    // Retain the root through nested button effects and skip post-destroy writes.
    gtk_button_clicked(GTK_BUTTON(find(root, GTK_TYPE_BUTTON, "Inbox")));
    GtkWidget *archive = find(root, GTK_TYPE_BUTTON, "Archive");
    g_assert_nonnull(archive);
    g_signal_connect(archive, "clicked", G_CALLBACK(destroy_after_click), root);
    gtk_widget_grab_focus(find(root, GTK_TYPE_BUTTON, "Inbox"));
    g_object_add_weak_pointer(G_OBJECT(root), (gpointer *)&root);
    key(window, GDK_KEY_j, GDK_CONTROL_MASK);
    g_assert_null(root);
    gtk_widget_destroy(GTK_WIDGET(window));
    settle();
    g_free(announced_text);
    g_print("GTK commands.zig search, popover, focus, toast and navigation passed\n");
    return 0;
}
