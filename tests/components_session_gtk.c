#include <gtk/gtk.h>
#include "burin_components.h"

GtkWidget *burin_component_view(void (*effect)(int, const char *, const char *));

static GtkWidget *window;
static GtkWidget *controls[35];
static GtkWidget *message;
static guint rows[3], count;

static void collect(GtkWidget *widget, gpointer data) {
    guint id = GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(widget), "burin-id"));
    if (id) {
        g_assert_cmpuint(id, <, G_N_ELEMENTS(controls));
        g_assert_null(controls[id]);
        controls[id] = widget;
        if (GTK_IS_TEXT_VIEW(widget) && id != 1) {
            g_assert_cmpuint(count, <, G_N_ELEMENTS(rows));
            rows[count++] = id;
        }
    }
    if (GTK_IS_LABEL(widget) && gtk_style_context_has_class(gtk_widget_get_style_context(widget), GTK_STYLE_CLASS_ERROR))
        message = widget;
    if (GTK_IS_CONTAINER(widget)) gtk_container_foreach(GTK_CONTAINER(widget), collect, data);
}

static void scan(void) {
    for (guint i = 0; i < G_N_ELEMENTS(controls); ++i) controls[i] = NULL;
    message = NULL;
    count = 0;
    collect(window, NULL);
    g_assert_nonnull(message);
}

static void click(guint id) {
    g_assert_true(GTK_IS_BUTTON(controls[id]));
    g_assert_true(gtk_widget_is_sensitive(controls[id]));
    gtk_button_clicked(GTK_BUTTON(controls[id]));
    scan();
}

static GtkTextBuffer *editor(guint id) {
    g_assert_true(GTK_IS_TEXT_VIEW(controls[id]));
    return gtk_text_view_get_buffer(GTK_TEXT_VIEW(controls[id]));
}

static void expect_text(guint id, const char *expected) {
    GtkTextBuffer *buffer = editor(id);
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    char *text = gtk_text_buffer_get_text(buffer, &start, &end, FALSE);
    g_assert_cmpstr(text, ==, expected);
    g_free(text);
}

int main(int argc, char **argv) {
    gtk_init(&argc, &argv);
    burin_ui_reset();
    window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_default_size(GTK_WINDOW(window), 720, 800);
    gtk_container_add(GTK_CONTAINER(window), burin_component_view(NULL));
    gtk_widget_show_all(window);
    while (g_main_context_iteration(NULL, FALSE)) {}
    scan();

    gtk_text_buffer_set_text(editor(10), "Unfinished draft", -1);
    expect_text(1, "");
    click(2); // Required title is empty.
    g_assert_true(gtk_widget_get_visible(message));
    g_assert_cmpuint(count, ==, 2);
    expect_text(10, "Unfinished draft");

    gtk_text_buffer_set_text(editor(1), "New task", -1);
    click(2);
    g_assert_false(gtk_widget_get_visible(message));
    expect_text(1, "");
    expect_text(30, "New task");
    g_assert_cmpuint(count, ==, 3);
    g_assert_cmpuint(rows[2], ==, 30);

    gtk_text_buffer_set_text(editor(30), "  Hang the map  ", -1);
    click(31); // Save publishes the trimmed title.
    expect_text(30, "Hang the map");
    click(33); // Up
    g_assert_cmpuint(count, ==, 3);
    g_assert_cmpuint(rows[1], ==, 30);
    g_assert_cmpuint(rows[2], ==, 20);
    expect_text(10, "Unfinished draft");

    click(32); // Finish
    click(4);  // Open
    g_assert_null(controls[30]);
    g_assert_cmpuint(count, ==, 2);
    expect_text(10, "Unfinished draft");
    click(5); // Done
    g_assert_cmpuint(count, ==, 1);
    expect_text(30, "Hang the map");
    click(3); // All
    expect_text(10, "Unfinished draft");

    gtk_text_buffer_set_text(editor(30), "Discard on removal", -1);
    click(34);
    g_assert_null(controls[30]);
    click(6); // Restore the saved task without its discarded draft.
    g_assert_null(controls[6]);
    g_assert_cmpuint(count, ==, 3);
    g_assert_cmpuint(rows[2], ==, 30);
    expect_text(30, "Hang the map");

    click(7); // Help
    g_assert_null(controls[1]);
    g_assert_cmpuint(count, ==, 0);
    click(8);
    g_assert_null(controls[8]);
    expect_text(30, "Hang the map");
    expect_text(10, "Unfinished draft");
    gtk_widget_destroy(window);
}
