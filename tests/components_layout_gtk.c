// Standalone GTK3 adapter test. Link with hosts/linux/burin_components_gtk.c
// and pkg-config --cflags --libs gtk+-3.0. The ABI fixture checks solver inputs.
#include <gtk/gtk.h>
#include <string.h>
#include "burin_components.h"

GtkWidget *burin_component_view(void (*effect)(int, const char *, const char *));

static BurinElement elements[] = {
    { .role = BURIN_APP },
    { .role = BURIN_ROW, .padding = 10, .gap = 5 },
    { .role = BURIN_COLUMN },
    { .role = BURIN_TEXTAREA, .text = "Editor", .value = "draft", .id = 1 },
    { .role = BURIN_TEXT, .text = "Left", .min_height = 900 },
    {0},
    { .role = BURIN_COLUMN },
    { .role = BURIN_LINK, .text = "Update", .id = 2 },
    { .role = BURIN_TEXT, .text = "Right", .min_height = 900 },
    {0},
    { .role = BURIN_COLUMN, .gap = 4 },
    { .role = BURIN_TEXT, .text = "Natural" },
    { .role = BURIN_ROW },
    { .role = BURIN_TEXT, .text = "Wide content", .min_height = 600 },
    {0},
    {0}, {0}, {0}
};
static BurinLayout layouts[G_N_ELEMENTS(elements)];
static int fixed = 180;
static gboolean swapped;
const BurinElement *burin_ui_elements(uint32_t *count) {
    *count = G_N_ELEMENTS(elements);
    layouts[1] = (BurinLayout){ .arranged = 1, .viewport = 1, .collapse_below = 600 };
    layouts[2] = (BurinLayout){ .arranged = 1, .scroll = 1, .scroll_id = 1,
                                .tracked = 1, .fixed = fixed };
    layouts[6] = (BurinLayout){ .arranged = 1, .scroll = 1, .scroll_id = 2,
                                .tracked = 1, .weight = 1, .min_size = 100, .max_size = 260 };
    layouts[10] = (BurinLayout){ .arranged = 1, .height = 200, .tracked = 1, .weight = 2 };
    layouts[11] = (BurinLayout){ .tracked = 1 };
    layouts[12] = (BurinLayout){ .arranged = 1, .scroll = 1, .scroll_id = 3,
                                 .tracked = 1, .weight = 1 };
    layouts[13] = (BurinLayout){ .tracked = 1, .fixed = 800 };
    if (swapped) {
        layouts[2].scroll_id = 2;
        layouts[6].scroll_id = 1;
    }
    return elements;
}
const BurinLayout *burin_ui_layouts(void) { return layouts; }
int burin_ui_password(uint32_t id) { return id != 1; }
int burin_ui_edit(uint32_t id, const char *text, uint32_t length) {
    return id == 1 && strlen(text) == length;
}
const char *burin_ui_path(void) { return NULL; }
const char *burin_ui_body(void) { return NULL; }
int burin_ui_activate(uint32_t id) {
    g_assert_cmpuint(id, ==, 2);
    if (swapped) {
        elements[4].text = "Updated again";
        return 1;
    }
    elements[8].text = "Updated";
    for (int i = 2; i < 6; i++) {
        BurinElement temp = elements[i];
        elements[i] = elements[i + 4];
        elements[i + 4] = temp;
    }
    swapped = TRUE;
    fixed = 190;
    return 1;
}

int burin_ui_distribute(const BurinLayout *c, float *s, uint32_t n, float available) {
    if (n == 1) {
        g_assert_cmpuint(c[0].fixed, ==, 800);
        s[0] = c[0].fixed;
    } else if (n == 2) {
        g_assert_true(c[0].tracked && !c[0].weight && c[1].weight == 1);
        g_assert_cmpfloat(s[0], >, 0);
        if (available >= 0) s[1] = MAX(1, available - s[0]);
    } else {
        g_assert_cmpuint(n, ==, 3);
        g_assert_cmpuint(c[0].fixed, ==, fixed);
        g_assert_cmpuint(c[1].min_size, ==, 100);
        g_assert_cmpuint(c[1].max_size, ==, 260);
        g_assert_cmpuint(c[2].weight, ==, 2);
        s[0] = c[0].fixed;
        if (available >= 0) {
            s[1] = CLAMP((available - s[0]) / 3, 100, 260);
            s[2] = MAX(1, available - s[0] - s[1]);
        }
    }
    return 1;
}

static GtkWidget *child(GtkWidget *parent, guint index) {
    GList *list = gtk_container_get_children(GTK_CONTAINER(parent));
    GtkWidget *widget = g_list_nth_data(list, index);
    g_list_free(list);
    g_assert_nonnull(widget);
    return widget;
}

static GtkWidget *content(GtkWidget *pane) {
    return gtk_bin_get_child(GTK_BIN(gtk_bin_get_child(GTK_BIN(pane))));
}

static void resize(GtkWidget *window, int width) {
    gtk_window_resize(GTK_WINDOW(window), width, 400);
    for (int i = 0; i < 100; i++) {
        while (gtk_events_pending()) gtk_main_iteration();
        g_usleep(1000);
    }
}

int main(int argc, char **argv) {
    gtk_init(&argc, &argv);
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    GtkWidget *root = burin_component_view(NULL);
    gtk_container_add(GTK_CONTAINER(window), root);
    gtk_widget_show_all(window);
    memset(layouts, 0, sizeof layouts); // No retained pointers into projection memory.
    resize(window, 900);
    GtkWidget *outer = child(root, 1);
    GtkWidget *row = child(content(outer), 0);
    GtkWidget *left = child(row, 0), *right = child(row, 1), *column = child(row, 2);
    g_assert_cmpint(gtk_widget_get_allocated_width(left), ==, 180);
    g_assert_cmpint(gtk_widget_get_allocated_width(right), ==, 230);
    g_assert_cmpint(gtk_widget_get_allocated_width(column), ==, 460);
    g_assert_cmpint(gtk_widget_get_allocated_height(left), ==, 380);
    g_assert_cmpint(gtk_widget_get_allocated_height(column), ==, 200);
    g_assert_cmpint(gtk_widget_get_allocated_height(child(column, 0)) + 4 +
                    gtk_widget_get_allocated_height(child(column, 1)), ==, 200);
    GtkAdjustment *a = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(left));
    GtkAdjustment *b = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(right));
    GtkScrolledWindow *nested = GTK_SCROLLED_WINDOW(child(column, 1));
    GtkAdjustment *horizontal = gtk_scrolled_window_get_hadjustment(nested);
    GtkAdjustment *vertical = gtk_scrolled_window_get_vadjustment(nested);
    // The initial allocation can be smaller than either scrollbar. Exercise
    // this deterministically, including recovery on the very same native pane.
    GtkAllocation normal;
    gtk_widget_get_allocation(GTK_WIDGET(nested), &normal);
    GtkAllocation tiny = { normal.x, normal.y, 10, 10 };
    gtk_widget_size_allocate(GTK_WIDGET(nested), &tiny);
    GtkPolicyType h, v;
    gtk_scrolled_window_get_policy(nested, &h, &v);
    g_assert_cmpint(h, ==, GTK_POLICY_EXTERNAL);
    g_assert_cmpint(v, ==, GTK_POLICY_EXTERNAL);
    gtk_adjustment_set_value(horizontal, 120);
    gtk_adjustment_set_value(vertical, 150);
    g_assert_cmpfloat(gtk_adjustment_get_value(horizontal), ==, 120);
    g_assert_cmpfloat(gtk_adjustment_get_value(vertical), ==, 150);
    gtk_widget_size_allocate(GTK_WIDGET(nested), &normal);
    gtk_scrolled_window_get_policy(nested, &h, &v);
    g_assert_cmpint(h, ==, GTK_POLICY_AUTOMATIC);
    g_assert_cmpint(v, ==, GTK_POLICY_AUTOMATIC);
    GtkWidget *editor = gtk_bin_get_child(GTK_BIN(child(child(content(left), 0), 1)));
    gtk_widget_grab_focus(editor);
    gtk_adjustment_set_value(a, 100);
    gtk_adjustment_set_value(b, 200);
    gtk_button_clicked(GTK_BUTTON(child(content(right), 0)));
    resize(window, 900);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == editor);
    g_assert_cmpfloat(gtk_adjustment_get_value(a), ==, 100);
    g_assert_cmpfloat(gtk_adjustment_get_value(b), ==, 200);
    g_assert_cmpint(gtk_widget_get_allocated_width(right), ==, 190);
    g_assert_true(child(row, 0) == right && child(row, 1) == left);
    g_assert_cmpfloat(gtk_adjustment_get_value(horizontal), ==, 120);
    g_assert_cmpfloat(gtk_adjustment_get_value(vertical), ==, 150);
    resize(window, 599);
    g_assert_cmpint(gtk_widget_get_allocated_width(left), ==, gtk_widget_get_allocated_width(row) - 20);
    g_assert_cmpint(gtk_widget_get_allocated_height(right), >=, 900);
    g_assert_cmpint(gtk_widget_get_allocated_height(row), >, 1800);
    GtkAdjustment *page = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(outer));
    gtk_adjustment_set_value(page, 300);
    gtk_button_clicked(GTK_BUTTON(child(content(right), 0)));
    resize(window, 599);
    g_assert_cmpfloat(gtk_adjustment_get_value(page), ==, 300);
    resize(window, 600);
    g_assert_cmpint(gtk_widget_get_allocated_width(right), ==, 190);
    g_assert_cmpint(gtk_widget_get_allocated_height(row), ==, 400);
    gtk_widget_destroy(window);
    return 0;
}
