// Link this translation unit with the examples/visibility.zig archive and GTK3.
#include <gtk/gtk.h>
#include "burin_components.h"

static unsigned projections;
static gboolean over_capacity;
static gboolean sibling_fixture;
static BurinLayout fixture_layouts[32];
static const BurinElement *count_projection(uint32_t *count) {
    ++projections;
    const BurinElement *elements = burin_ui_elements(count);
    if (over_capacity) {
        *count = 0;
        return NULL;
    }
    if (sibling_fixture) {
        // Give Draft the same arranged column key as Sidebar and Inspector.
        g_assert_cmpuint(*count, <=, G_N_ELEMENTS(fixture_layouts));
        memcpy(fixture_layouts, burin_ui_layouts(), *count * sizeof(BurinLayout));
        unsigned i = 1;
        while (i < *count && elements[i].id != 2) ++i;
        g_assert_cmpuint(i, <, *count);
        g_assert_cmpuint(elements[i - 1].role, ==, BURIN_COLUMN);
        g_assert_cmpstr(elements[i].value, ==, "draft");
        fixture_layouts[i - 1].arranged = 1;
    }
    return elements;
}
#define burin_ui_layouts() (sibling_fixture ? fixture_layouts : burin_ui_layouts())
#define burin_ui_elements count_projection
#include "../hosts/linux/burin_components_gtk.c"
#undef burin_ui_elements
#undef burin_ui_layouts

static gboolean compact;
static int submitted;
static char *body;
static void effect(int action, const char *path, const char *data) {
    g_assert_cmpint(action, ==, 3);
    g_assert_cmpstr(path, ==, "/");
    submitted++;
    g_free(body);
    body = g_strdup(data);
}

// The hidden workspace entry is metadata only and never becomes a control.
static unsigned controls(GtkWidget *widget) {
    unsigned n = g_object_get_data(G_OBJECT(widget), "burin-id") != NULL;
    if (!GTK_IS_CONTAINER(widget)) return n;
    GList *children = gtk_container_get_children(GTK_CONTAINER(widget));
    for (GList *p = children; p; p = p->next) n += controls(p->data);
    g_list_free(children);
    return n;
}

static void check(GtkWidget *root, int width, unsigned expected) {
    GtkAllocation allocation = {0, 0, width, 420};
    gtk_widget_size_allocate(root, &allocation);
    g_assert_cmpuint(projections, ==, expected);
    g_assert_cmpint(!!control(root, 1), ==, width >= 600);
    g_assert_cmpint(!!control(root, 3), ==, width >= 900);
    GtkWidget *option = control(root, 5);
    g_assert_cmpint(!!option, ==, width >= 600 && width < 900);
    if (option) {
        g_assert_true(GTK_IS_CHECK_BUTTON(option));
        g_assert_cmpstr(gtk_button_get_label(GTK_BUTTON(option)), ==, "Compact");
        g_assert_cmpint(gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(option)), ==, compact);
    }
    // Commands, Draft and Save stay mounted in every band.
    g_assert_cmpuint(controls(root), ==, 3u + 2u * (width >= 600));
    g_assert_true(GTK_IS_BUTTON(control(root, 4)));
    g_assert_true(GTK_IS_BUTTON(control(root, 6)));
    GtkWidget *editor = control(root, 2);
    g_assert_true(GTK_IS_TEXT_VIEW(editor));
    GtkWidget *row = gtk_widget_get_ancestor(editor, burin_group_get_type());
    g_assert_nonnull(row);
    GList *children = gtk_container_get_children(GTK_CONTAINER(row));
    g_assert_cmpuint(g_list_length(children), ==, 1u + (width >= 600) + (width >= 900));
    BurinGroup *group = (BurinGroup *)row;
    int next = group->inset;
    for (GList *p = children; p; p = p->next) {
        GtkAllocation child, parent;
        gtk_widget_get_allocation(row, &parent);
        gtk_widget_get_allocation(p->data, &child);
        g_assert_cmpint(child.x - parent.x, ==, next);
        // Fixed tracks keep their logical widths in every band.
        if (width >= 600 && p == children) g_assert_cmpint(child.width, ==, 140);
        if (width >= 900 && !p->next) g_assert_cmpint(child.width, ==, 190);
        next += child.width + group->gap;
    }
    g_assert_cmpint(next - group->gap + group->inset, ==, gtk_widget_get_allocated_width(row));
    g_assert_cmpint(gtk_widget_get_allocated_width(row), <=, width);
    g_list_free(children);
}

static void expect_text(GtkWidget *editor, const char *text) {
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    char *actual = gtk_text_buffer_get_text(buffer, &start, &end, TRUE);
    g_assert_cmpstr(actual, ==, text);
    g_free(actual);
}

static void key(GtkWindow *window, guint keyval, guint modifiers) {
    GdkEvent *event = gdk_event_new(GDK_KEY_PRESS);
    GtkWidget *grab = gtk_grab_get_current();
    event->key.window = g_object_ref(gtk_widget_get_window(grab ? grab : GTK_WIDGET(window)));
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

static GtkWidget *find(GtkWidget *widget, GType type) {
    if (g_type_is_a(G_OBJECT_TYPE(widget), type)) return widget;
    if (!GTK_IS_CONTAINER(widget)) return NULL;
    GList *children = gtk_container_get_children(GTK_CONTAINER(widget));
    GtkWidget *match = NULL;
    for (GList *p = children; p && !match; p = p->next) match = find(p->data, type);
    g_list_free(children);
    return match;
}

static int band(int width) {
    return (width >= 600) + (width >= 900);
}

static void expect_message(BurinGtkView *view, const char *text) {
    g_assert_true(gtk_widget_get_visible(view->message));
    g_assert_cmpstr(gtk_label_get_text(GTK_LABEL(view->message)), ==, text);
}

static void submit(GtkWidget *root, const char *expected) {
    int before = submitted;
    gtk_button_clicked(GTK_BUTTON(control(root, 4)));
    g_assert_cmpint(submitted, ==, before + 1);
    g_assert_cmpstr(body, ==, expected);
}

// Only an ID unique on both sides can disambiguate a group.
static void check_unique_ids(void) {
    BurinGtkView view = { .ids = {7, 7, 8, 9}, .element_count = 4 };
    const BurinElement items[] = {{.id = 9}, {.id = 7}, {.id = 8}, {.id = 8}};
    BurinProjection projection = { .items = items, .end = items + G_N_ELEMENTS(items) };
    burin_gtk_index_ids(&view, &projection);
    g_assert_cmpuint(projection.positions[0], ==, 0);
    g_assert_cmpuint(projection.positions[1], ==, 0);
    g_assert_cmpuint(projection.positions[2], ==, 0);
    g_assert_cmpuint(projection.positions[3], ==, 1);
}

static void check_siblings(GtkWidget *root, GtkWindow *window) {
    sibling_fixture = TRUE;
    GtkAllocation allocation = {0, 0, 900, 420};
    gtk_widget_size_allocate(root, &allocation);
    GtkWidget *editor = control(root, 2);
    gtk_widget_grab_focus(editor);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
    GtkTextIter start, end;
    gtk_text_buffer_get_iter_at_offset(buffer, &start, 1);
    gtk_text_buffer_get_iter_at_offset(buffer, &end, 4);
    gtk_text_buffer_select_range(buffer, &start, &end);
    int widths[] = {599, 900};
    for (unsigned i = 0; i < G_N_ELEMENTS(widths); ++i) {
        allocation.width = widths[i];
        gtk_widget_size_allocate(root, &allocation);
        g_assert_true(editor == control(root, 2));
        g_assert_true(gtk_text_buffer_get_selection_bounds(buffer, &start, &end));
        g_assert_cmpint(gtk_text_iter_get_offset(&start), ==, 1);
        g_assert_cmpint(gtk_text_iter_get_offset(&end), ==, 4);
    }

    int before = submitted;
    gtk_text_buffer_get_end_iter(buffer, &end);
    gtk_text_buffer_insert(buffer, &end, "\nlocal", -1);
    for (unsigned i = 0; i < G_N_ELEMENTS(widths); ++i) {
        allocation.width = widths[i];
        gtk_widget_size_allocate(root, &allocation);
        g_assert_cmpint(!!control(root, 1), ==, i == 1);
        g_assert_cmpint(!!control(root, 3), ==, i == 1);
        gtk_button_clicked(GTK_BUTTON(control(root, 4)));
        g_assert_cmpint(submitted, ==, before);
        g_assert_true(editor == control(root, 2));
        g_assert_true(editor == gtk_window_get_focus(window));
        expect_text(editor, "draft\nlocal");
    }
    gtk_text_buffer_set_text(buffer, "fixed", -1);
    submit(root, "workspace=main&draft=fixed&note=note&action=save");
}

int main(int argc, char **argv) {
    check_unique_ids();
    gtk_init(&argc, &argv);
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    GtkWidget *root = burin_component_view(effect);
    gtk_container_add(GTK_CONTAINER(window), root);
    gtk_window_set_default_size(GTK_WINDOW(window), 599, 420);
    gtk_widget_show_all(window);
    g_assert_cmpint(gtk_widget_get_allocated_width(root), ==, 599);
    check(root, 599, 1);
    GtkWidget *editor = control(root, 2);
    gtk_text_buffer_set_text(gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor)), "draft", -1);
    gtk_widget_grab_focus(editor);
    check(root, 600, 2);
    check(root, 899, 2);
    check(root, 900, 3);
    GtkWidget *note = control(root, 3);
    gtk_text_buffer_set_text(gtk_text_view_get_buffer(GTK_TEXT_VIEW(note)), "note", -1);
    check(root, 899, 4);
    check(root, 600, 4);
    check(root, 599, 5);
    g_assert_cmpint(burin_ui_activate(1), ==, -1);
    g_assert_false(burin_ui_edit(3, "lost", 4));
    check(root, 900, 6);
    g_assert_true(editor == control(root, 2));
    g_assert_true(editor == gtk_window_get_focus(GTK_WINDOW(window)));
    expect_text(editor, "draft");
    expect_text(control(root, 3), "note");
    BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
    GtkTextBuffer *inspector = gtk_text_view_get_buffer(GTK_TEXT_VIEW(control(root, 3)));
    gtk_text_buffer_insert_at_cursor(inspector, "\nlocal", -1);
    g_assert_cmpuint(view->rejected, ==, 1);
    gtk_widget_grab_focus(control(root, 3));
    check(root, 599, 7);
    g_assert_null(control(root, 3));
    // The hidden refused draft withholds only the form that submits it.
    const char *hidden = "Could not save a hidden field. Show it again and shorten the text.";
    const char *refused = "Could not save the edit. Shorten the text and try again.";
    g_assert_cmpuint(view->rejected, ==, 0);
    g_assert_cmpuint(g_hash_table_size(view->refused), ==, 1);
    expect_message(view, hidden);
    int before = submitted;
    gtk_button_clicked(GTK_BUTTON(control(root, 4)));
    g_assert_cmpint(submitted, ==, before);
    expect_message(view, hidden);
    check(root, 700, 8);
    g_assert_null(control(root, 3));
    // Native toggles commit in place without projecting the tree again.
    GtkWidget *toggle = control(root, 5);
    gtk_button_clicked(GTK_BUTTON(toggle));
    compact = TRUE;
    check(root, 700, 8);
    g_assert_true(toggle == control(root, 5));
    gtk_widget_grab_focus(control(root, 5));
    key(GTK_WINDOW(window), GDK_KEY_j, GDK_CONTROL_MASK);
    compact = FALSE;
    check(root, 700, 8);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == control(root, 5));
    expect_message(view, hidden);
    gtk_button_clicked(GTK_BUTTON(control(root, 4)));
    g_assert_cmpint(submitted, ==, before);
    // Returning restores the draft and its refusal until it is corrected.
    check(root, 900, 9);
    expect_text(control(root, 3), "note\nlocal");
    g_assert_cmpuint(view->rejected, ==, 1);
    g_assert_cmpuint(g_hash_table_size(view->refused), ==, 0);
    expect_message(view, refused);
    gtk_button_clicked(GTK_BUTTON(control(root, 4)));
    g_assert_cmpint(submitted, ==, before);
    gtk_text_buffer_set_text(gtk_text_view_get_buffer(GTK_TEXT_VIEW(control(root, 3))), "note", -1);
    g_assert_cmpuint(view->rejected, ==, 0);
    g_assert_false(gtk_widget_get_visible(view->message));
    submit(root, "workspace=main&draft=draft&note=note&action=save");
    check(root, 599, 10);
    g_assert_false(gtk_widget_get_visible(view->message));
    // A rejected multiline edit must remain editable without entering the model.
    gtk_text_buffer_set_text(gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor)), "a\nb", -1);
    gtk_widget_grab_focus(editor);
    uint32_t seed = 17;
    int previous = 599;
    unsigned expected = 10;
    for (int i = 0; i < 24; ++i) {
        seed = seed * 1664525u + 1013904223u;
        int width = 500 + (int)(seed % 500);
        if ((previous >= 600) != (width >= 600) || (previous >= 900) != (width >= 900))
            ++expected;
        check(root, width, expected);
        previous = width;
        g_assert_true(editor == gtk_window_get_focus(GTK_WINDOW(window)));
        expect_text(editor, "a\nb");
        expect_message(view, refused);
    }
    gtk_text_buffer_set_text(gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor)), "draft", -1);

    // Viewport visibility does not affect which form fields are submitted.
    GtkWidget *launcher = control(root, 6);
    g_assert_cmpstr(gtk_button_get_label(GTK_BUTTON(launcher)), ==, "Commands");
    expected += band(700) != band(previous);
    check(root, 700, expected);
    gtk_widget_grab_focus(editor);
    key(GTK_WINDOW(window), GDK_KEY_j, GDK_CONTROL_MASK);
    check(root, 700, expected);
    g_assert_true(editor == gtk_window_get_focus(GTK_WINDOW(window)));
    // The checkbox must accept the next shortcut without refocusing.
    gtk_widget_grab_focus(control(root, 5));
    for (int i = 0; i < 2; ++i) {
        key(GTK_WINDOW(window), GDK_KEY_j, GDK_CONTROL_MASK);
        compact = !compact;
        check(root, 700, expected);
        g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == control(root, 5));
    }
    submit(root, "workspace=main&draft=draft&note=note&action=save");
    key(GTK_WINDOW(window), GDK_KEY_j, GDK_CONTROL_MASK);
    compact = TRUE;
    check(root, 700, expected);
    submit(root, "workspace=main&compact=yes&draft=draft&note=note&action=save");
    check(root, 900, ++expected);
    gtk_widget_grab_focus(launcher);
    key(GTK_WINDOW(window), GDK_KEY_j, GDK_CONTROL_MASK);
    g_assert_cmpint(burin_ui_activate(5), ==, -1);
    check(root, 950, expected);
    submit(root, "workspace=main&compact=yes&draft=draft&note=note&action=save");
    check(root, 599, ++expected);
    key(GTK_WINDOW(window), GDK_KEY_j, GDK_CONTROL_MASK);
    submit(root, "workspace=main&compact=yes&draft=draft&note=note&action=save");
    check(root, 600, ++expected);
    submit(root, "workspace=main&compact=yes&draft=draft&note=note&action=save");

    // The anchored popover tracks the option's availability across bands.
    gtk_widget_grab_focus(launcher);
    key(GTK_WINDOW(window), GDK_KEY_d, GDK_CONTROL_MASK);
    g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 2);
    GtkWidget *popup = gtk_widget_get_ancestor(gtk_window_get_focus(GTK_WINDOW(window)), GTK_TYPE_POPOVER);
    g_assert_nonnull(popup);
    GtkListBoxRow *item = gtk_list_box_get_row_at_index(GTK_LIST_BOX(find(popup, GTK_TYPE_LIST_BOX)), 0);
    g_assert_nonnull(item);
    int widths[] = {899, 599, 900, 600};
    for (unsigned i = 0; i < G_N_ELEMENTS(widths); ++i) {
        expected += band(widths[i]) != band(i ? widths[i - 1] : 600);
        check(root, widths[i], expected);
        g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 2);
        g_assert_true(gtk_popover_get_relative_to(GTK_POPOVER(popup)) == control(root, 2));
        g_assert_cmpint(gtk_widget_get_sensitive(GTK_WIDGET(item)), ==, band(widths[i]) == 1);
        if (band(widths[i]) != 1) {
            key(GTK_WINDOW(window), GDK_KEY_Return, 0);
            g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 2);
            check(root, widths[i], expected);
        }
    }
    key(GTK_WINDOW(window), GDK_KEY_Return, 0);
    compact = FALSE;
    check(root, 600, expected);
    g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 0);
    g_assert_true(launcher == gtk_window_get_focus(GTK_WINDOW(window)));
    expect_text(editor, "draft");
    expect_text(control(root, 2), "draft");

    // An opener that leaves the projection falls back to the view, and the
    // disabled item cannot activate the hidden option on the way out.
    gtk_widget_grab_focus(control(root, 5));
    key(GTK_WINDOW(window), GDK_KEY_d, GDK_CONTROL_MASK);
    g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 2);
    check(root, 900, ++expected);
    g_assert_null(view->opener);
    key(GTK_WINDOW(window), GDK_KEY_Return, 0);
    g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 2);
    key(GTK_WINDOW(window), GDK_KEY_Escape, 0);
    g_assert_cmpuint(burin_ui_command_get(1, 0), ==, 0);
    g_assert_true(view->scroll == gtk_window_get_focus(GTK_WINDOW(window)));
    check(root, 600, ++expected);
    g_assert_true(view->scroll == gtk_window_get_focus(GTK_WINDOW(window)));
    check_siblings(root, GTK_WINDOW(window));
    gtk_widget_destroy(window);
    // A wide initial projection can exceed capacity before any page mounts.
    sibling_fixture = FALSE;
    over_capacity = TRUE;
    root = g_object_ref_sink(burin_component_view(effect));
    view = g_object_get_data(G_OBJECT(root), "burin-view");
    burin_gtk_update(view, 900, FALSE);
    g_assert_true(gtk_widget_get_visible(view->message));
    g_assert_cmpstr(gtk_label_get_text(GTK_LABEL(view->message)), ==, "Unable to display this page.");
    over_capacity = FALSE;
    burin_gtk_update(view, 599, FALSE);
    g_assert_nonnull(control(root, 2));
    g_assert_false(gtk_widget_get_visible(view->message));
    // A hidden refused draft retires with its page and with its view.
    for (int i = 0; i < 2; ++i) {
        burin_gtk_update(view, 900, FALSE);
        expect_text(control(root, 3), "note");
        GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(control(root, 3)));
        gtk_text_buffer_insert_at_cursor(buffer, "\nmore", -1);
        burin_gtk_update(view, 599, FALSE);
        g_assert_cmpuint(g_hash_table_size(view->refused), ==, 1);
        expect_message(view, hidden);
        if (i) break;
        g_free(view->page);
        view->page = g_strdup("/elsewhere");
        burin_gtk_update(view, 900, FALSE);
        g_assert_cmpuint(view->rejected, ==, 0);
        g_assert_cmpuint(g_hash_table_size(view->refused), ==, 0);
        g_assert_false(gtk_widget_get_visible(view->message));
    }
    gtk_widget_destroy(root);
    g_assert_null(view->refused);
    g_object_unref(root);
    g_free(body);
    g_print("GTK visibility passed (%u projections)\n", projections);
    return 0;
}
