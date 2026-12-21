#include "../hosts/linux/burin_components_gtk.c"

enum { rows = 24 };
static BurinElement items[rows * 4 + 4];
static guint count, actions, edits, projections;
static float viewport;
static uint64_t owner = UINT64_C(0x100000007);
static gboolean replace_record;

uint64_t burin_ui_owner(uint32_t id) {
    g_assert_true(id != 0);
    return id == 1 || id == rows + 1 ? owner : 0;
}

static char draft[64] = "initial";
static gboolean secure = TRUE, reject;
static guint choice_kind;
static const char *option = "First";

static void project(int first, int second, const char *label) {
    count = 0;
    items[count++] = (BurinElement){ .role = BURIN_APP };
    items[count++] = (BurinElement){ .role = BURIN_PAGE, .value = "/" };
    for (int i = 1; i <= rows; i++) {
        int row = i == 1 ? first : i == 2 ? second : i;
        if (!row) continue;
        items[count++] = (BurinElement){ .role = BURIN_ROW };
        items[count++] = (BurinElement){ .role = BURIN_TEXTAREA, .id = row,
            .text = "Field", .value = row == 1 ? draft : "other" };
        items[count++] = (BurinElement){ .role = BURIN_SUBMIT, .id = rows + row,
            .text = label, .value = "" };
        items[count++] = (BurinElement){ .role = BURIN_END };
    }
    items[count++] = (BurinElement){ .role = BURIN_END };
    items[count++] = (BurinElement){ .role = BURIN_END };
}

const BurinElement *burin_ui_elements(uint32_t *n) { projections++; *n = count; return items; }
int burin_ui_set_viewport_width(float w) {
    gboolean changed = viewport != w;
    viewport = w;
    return changed;
}
float burin_ui_viewport_width(void) { return viewport; }
uint16_t burin_ui_max_width(void) { return 0; }
const BurinLayout *burin_ui_layouts(void) { return NULL; }
const char *burin_ui_font_family(const BurinElement *e) { (void)e; return NULL; }
int burin_ui_password(guint id) { return id != 1 || secure; }
int burin_ui_edit(guint id, const char *s, guint n) {
    edits++;
    if (reject || id != 1 || n >= sizeof draft) return 0;
    g_strlcpy(draft, s, sizeof draft);
    return 1;
}
int burin_ui_activate(guint id) {
    if (replace_record && id == rows + 2) owner += UINT64_C(1) << 32;
    actions++;
    return 1;
}
int burin_ui_activate_at_width(guint id, float w) { (void)w; return burin_ui_activate(id); }
int burin_ui_disclosure_state(guint id) { (void)id; return -1; }
int burin_ui_choice(guint id, BurinChoice *out) {
    if (!choice_kind || id != rows + 1) return 0;
    *out = (BurinChoice){ .kind = choice_kind, .count = 1, .label = "Save", .label_len = 4 };
    if (choice_kind == BURIN_CHECKBOX) {
        out->label = NULL;
        out->label_len = 0;
    }
    return 1;
}
const char *burin_ui_path(void) { return "/"; }
const char *burin_ui_body(void) { return ""; }
int burin_ui_select(guint id, guint i) { (void)id; (void)i; return 0; }
int burin_ui_submits_editor(guint id, guint i) {
    return i == 1 && (id == rows + 1 || id == rows + 3);
}
const char *burin_ui_option_label(guint id, guint i, size_t *n) {
    g_assert_cmpuint(id, ==, rows + 1);
    g_assert_cmpuint(i, ==, 0);
    *n = strlen(option);
    return option;
}
int burin_ui_distribute(const BurinLayout *l, float *s, guint n, float a) {
    (void)l; (void)s; (void)n; (void)a; return 0;
}
guint burin_ui_command_get(guint k, guint i) { (void)k; (void)i; return 0; }
const char *burin_ui_command_text(guint k, guint i) { (void)k; (void)i; return ""; }
int burin_ui_command_event(guint k, guint i, const char *s, guint n) {
    (void)k; (void)i; (void)s; (void)n; return 0;
}

int main(int argc, char **argv) {
    gtk_init(&argc, &argv);
    project(1, 2, "Save");
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    GtkWidget *root = burin_component_view(NULL);
    BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
    gtk_window_set_default_size(GTK_WINDOW(window), 480, 240);
    gtk_container_add(GTK_CONTAINER(window), root);
    gtk_widget_show_all(window);
    gtk_window_present(GTK_WINDOW(window));
    gdk_display_sync(gtk_widget_get_display(window));
    while (gtk_events_pending()) gtk_main_iteration();
    g_assert_true(gtk_widget_get_mapped(control(root, 1)));
    GtkWidget *button = g_object_ref(control(root, rows + 1));
    gint64 start = g_get_monotonic_time();
    for (int i = 0; i < 20; i++) {
        project(1, 2, i % 2 ? "Save" : "Apply");
        burin_gtk_update(view, 480, TRUE);
    }
    g_print("%d rows, 20 mounted refreshes: %" G_GINT64_FORMAT " us, button retained: %d\n",
            rows, g_get_monotonic_time() - start, button == control(root, rows + 1));
    g_assert_true(button == control(root, rows + 1));
    GtkWidget *entry = g_object_ref(control(root, 1));
    GtkWidget *removed = g_object_ref(control(root, 2));
    GtkWidget *stale = g_object_ref(control(root, rows + 2));
    GtkAdjustment *scroll = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(view->scroll));
    gtk_widget_grab_focus(entry);
    gtk_entry_set_text(GTK_ENTRY(entry), "updated");
    g_assert_cmpstr(draft, ==, "updated");
    gtk_editable_select_region(GTK_EDITABLE(entry), 1, 4);
    gtk_adjustment_set_value(scroll, 12);
    g_signal_emit_by_name(entry, "preedit-changed", "あ");
    g_assert_true(burin_gtk_composing(view));
    project(1, 0, "Apply");
    items[3].text = "Updated field";
    gtk_button_clicked(GTK_BUTTON(button));
    g_assert_cmpuint(actions, ==, 1);
    g_assert_null(control(root, 2));
    g_assert_true(control(root, 1) == entry);
    g_assert_true(burin_gtk_composing(view));
    g_assert_cmpstr(gtk_button_get_label(GTK_BUTTON(button)), ==, "Apply");
    project(2, 1, "Save");
    gtk_button_clicked(GTK_BUTTON(button));
    gtk_container_check_resize(GTK_CONTAINER(window));
    GtkWidget *second = control(root, 2);
    g_assert_true(second != removed);
    g_assert_true(button == control(root, rows + 1));
    g_assert_true(control(root, 1) == entry);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == entry);
    g_assert_cmpfloat(gtk_adjustment_get_value(scroll), ==, 12);
    int start_pos, end_pos;
    g_assert_true(gtk_editable_get_selection_bounds(GTK_EDITABLE(entry), &start_pos, &end_pos));
    g_assert_cmpint(start_pos, ==, 1);
    g_assert_cmpint(end_pos, ==, 4);
    g_assert_true(burin_gtk_composing(view));
    g_signal_emit_by_name(entry, "preedit-changed", "");
    guint before = edits;
    gtk_entry_set_text(GTK_ENTRY(removed), "stale");
    gtk_button_clicked(GTK_BUTTON(stale));
    g_assert_cmpuint(actions, ==, 2);
    g_assert_cmpuint(edits, ==, before);

    GtkWidget *row = gtk_widget_get_parent(gtk_widget_get_parent(entry));
    GtkWidget *page = gtk_widget_get_parent(row);
    AtkObject *accessible = atk_object_ref_accessible_child(gtk_widget_get_accessible(page), 1);
    g_assert_true(accessible == gtk_widget_get_accessible(row));
    g_object_unref(accessible);
    int y1, y2;
    g_assert_true(gtk_widget_translate_coordinates(entry, page, 0, 0, NULL, &y1));
    g_assert_true(gtk_widget_translate_coordinates(second, page, 0, 0, NULL, &y2));
    g_assert_cmpint(y1, >, y2);
    gtk_widget_grab_focus(control(root, rows + 2));
    g_assert_true(gtk_widget_child_focus(page, GTK_DIR_TAB_FORWARD));
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == entry);

    reject = TRUE;
    gtk_entry_set_text(GTK_ENTRY(entry), "unsaved");
    before = edits;
    gtk_widget_set_sensitive(second, FALSE);
    project(1, 2, "Wrong");
    count--;
    burin_gtk_update(view, 480, TRUE);
    g_assert_true(view->invalid);
    g_assert_false(gtk_widget_is_sensitive(entry));
    g_assert_false(gtk_widget_is_sensitive(button));
    gtk_window_set_focus(GTK_WINDOW(window), NULL);
    guint failed = projections;
    for (guint i = 1; i <= 4; ++i) {
        burin_gtk_update(view, 480, FALSE);
        g_assert_cmpuint(projections, ==, failed + i);
        g_assert_true(view->invalid);
        g_assert_false(gtk_widget_is_sensitive(entry));
        g_assert_false(gtk_widget_is_sensitive(button));
        g_assert_cmpuint(view->retry, ==, 0);
    }
    g_assert_cmpstr(gtk_button_get_label(GTK_BUTTON(button)), ==, "Save");
    gtk_button_clicked(GTK_BUTTON(button));
    g_assert_cmpuint(actions, ==, 2);
    project(1, 1, "Wrong");
    burin_gtk_update(view, 480, TRUE);
    g_assert_true(view->invalid);
    project(2, 1, "Save");
    burin_gtk_update(view, 480, FALSE);
    g_assert_false(view->invalid);
    g_assert_true(gtk_widget_is_sensitive(entry));
    g_assert_true(gtk_widget_is_sensitive(button));
    g_assert_false(gtk_widget_is_sensitive(second));
    gtk_widget_set_sensitive(second, TRUE);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == entry);
    g_assert_cmpstr(gtk_entry_get_text(GTK_ENTRY(entry)), ==, "unsaved");
    g_assert_cmpuint(view->rejected, ==, 1);
    g_assert_cmpuint(edits, ==, before);
    reject = FALSE;
    gtk_entry_set_text(GTK_ENTRY(entry), "updated");
    g_assert_cmpuint(view->rejected, ==, 0);
    g_assert_true(control(root, 2) == second);
    g_assert_true(control(root, 1) == entry);

    project(1, 2, "Save");
    burin_gtk_update(view, 480, TRUE);
    gtk_widget_hide(button);
    gtk_button_clicked(GTK_BUTTON(button));
    g_assert_cmpuint(actions, ==, 2);
    gtk_widget_show(button);
    reject = TRUE;
    gtk_entry_set_text(GTK_ENTRY(entry), "private draft");
    g_assert_cmpuint(view->rejected, ==, 1);
    before = edits;
    reject = FALSE;
    choice_kind = BURIN_CHECKBOX;
    secure = FALSE;
    burin_gtk_update(view, 480, TRUE);
    GtkWidget *check = g_object_ref(control(root, rows + 1));
    g_assert_true(GTK_IS_CHECK_BUTTON(check));
    g_assert_cmpstr(gtk_button_get_label(GTK_BUTTON(check)), ==, "");
    burin_gtk_update(view, 480, TRUE);
    g_assert_true(check == control(root, rows + 1));
    g_object_unref(check);
    GtkWidget *editor = control(root, 1);
    g_assert_true(GTK_IS_TEXT_VIEW(editor));
    g_assert_cmpuint(view->rejected, ==, 0);
    g_assert_cmpuint(edits, ==, before);
    g_assert_cmpstr(draft, ==, "updated");
    gtk_button_clicked(GTK_BUTTON(button));
    g_assert_cmpuint(actions, ==, 2);
    GtkTextBuffer *buffer = g_object_ref(gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor)));
    gtk_text_buffer_set_text(buffer, "edited", -1);
    g_assert_cmpstr(draft, ==, "edited");
    before = edits;
    project(2, 1, "Change");
    burin_gtk_update(view, 500, FALSE);
    g_assert_true(control(root, 1) == editor);
    g_assert_true(gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor)) == buffer);
    choice_kind = BURIN_SELECT;
    burin_gtk_update(view, 480, TRUE);
    GtkWidget *combo = g_object_ref(control(root, rows + 1));
    g_assert_true(GTK_IS_COMBO_BOX(combo));
    burin_gtk_update(view, 480, TRUE);
    g_assert_true(combo == control(root, rows + 1));
    option = "Replacement";
    burin_gtk_update(view, 480, TRUE);
    g_assert_true(combo != control(root, rows + 1));
    char *selected = gtk_combo_box_text_get_active_text(GTK_COMBO_BOX_TEXT(control(root, rows + 1)));
    g_assert_cmpstr(selected, ==, option);
    g_free(selected);
    g_object_unref(combo);
    choice_kind = 0;
    secure = TRUE;
    burin_gtk_update(view, 480, TRUE);
    g_assert_false(GTK_IS_CHECK_BUTTON(control(root, rows + 1)));
    g_assert_true(control(root, 1) != entry);
    gtk_text_buffer_set_text(buffer, "stale", -1);
    g_assert_cmpuint(edits, ==, before);
    g_object_unref(buffer);
    g_object_unref(stale);
    g_object_unref(removed);
    g_object_unref(entry);
    g_object_unref(button);

    // A compatible refresh preserves composition, but a new record with the
    // same ID, value and low owner bits must receive fresh native controls.
    entry = g_object_ref(control(root, 1));
    button = g_object_ref(control(root, rows + 1));
    gtk_widget_grab_focus(entry);
    gtk_editable_select_region(GTK_EDITABLE(entry), 1, 4);
    g_signal_emit_by_name(entry, "preedit-changed", "あ");
    replace_record = TRUE;
    gtk_button_clicked(GTK_BUTTON(control(root, rows + 2)));
    g_assert_true(control(root, 1) != entry);
    g_assert_true(control(root, rows + 1) != button);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) != control(root, 1));
    g_assert_false(burin_gtk_composing(view));
    g_assert_false(gtk_editable_get_selection_bounds(GTK_EDITABLE(control(root, 1)), &start_pos, &end_pos));
    guint submitted = actions;
    gtk_entry_set_text(GTK_ENTRY(entry), "late");
    gtk_button_clicked(GTK_BUTTON(button));
    g_assert_cmpuint(actions, ==, submitted);
    g_assert_cmpuint(edits, ==, before);
    g_object_unref(entry);
    g_object_unref(button);

    char oversized[sizeof draft + 1];
    memset(oversized, 'x', sizeof draft);
    oversized[sizeof draft] = 0;
    gtk_entry_set_text(GTK_ENTRY(control(root, 1)), oversized);
    g_assert_cmpuint(view->rejected, ==, 1);
    project(0, 2, "Save");
    burin_gtk_update(view, 320, FALSE);
    g_assert_cmpuint(view->rejected, ==, 0);
    gtk_button_clicked(GTK_BUTTON(control(root, rows + 3)));
    g_assert_cmpuint(actions, ==, submitted);
    project(1, 2, "Save");
    burin_gtk_update(view, 480, FALSE);
    g_assert_cmpstr(gtk_entry_get_text(GTK_ENTRY(control(root, 1))), ==, oversized);
    g_assert_cmpuint(view->rejected, ==, 1);

    project(0, 2, "Save");
    burin_gtk_update(view, 320, FALSE);
    before = edits;
    gtk_button_clicked(GTK_BUTTON(control(root, rows + 2)));
    gtk_button_clicked(GTK_BUTTON(control(root, rows + 3)));
    g_assert_cmpuint(actions, ==, submitted + 2);
    project(1, 2, "Save");
    burin_gtk_update(view, 480, TRUE);
    g_assert_cmpstr(gtk_entry_get_text(GTK_ENTRY(control(root, 1))), ==, "edited");
    g_assert_cmpuint(edits, ==, before);
    g_assert_cmpuint(view->rejected, ==, 0);
    g_assert_null(burin_gtk_refusal(view));

    // Retirement runs after the new owner is already in the model.
    gtk_entry_set_text(GTK_ENTRY(control(root, 1)), oversized);
    g_assert_cmpuint(view->rejected, ==, 1);
    before = edits;
    owner += UINT64_C(1) << 32;
    gtk_entry_set_text(GTK_ENTRY(control(root, 1)), "late edit");
    gtk_button_clicked(GTK_BUTTON(control(root, rows + 1)));
    burin_gtk_update(view, 480, TRUE);
    g_assert_cmpuint(edits, ==, before);
    g_assert_cmpuint(actions, ==, submitted + 2);
    g_assert_cmpstr(gtk_entry_get_text(GTK_ENTRY(control(root, 1))), ==, "edited");
    g_assert_null(burin_gtk_refusal(view));

    // Recovery at the same width must not transfer focus or a refused draft.
    entry = g_object_ref(control(root, 1));
    gtk_widget_grab_focus(entry);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == entry);
    gtk_entry_set_text(GTK_ENTRY(entry), oversized);
    g_assert_cmpuint(view->rejected, ==, 1);
    before = edits;
    count--;
    burin_gtk_update(view, 480, TRUE);
    g_assert_true(view->invalid);
    gtk_window_set_focus(GTK_WINDOW(window), NULL);
    owner += UINT64_C(1) << 32;
    project(1, 2, "Save");
    burin_gtk_update(view, 480, FALSE);
    g_assert_false(view->invalid);
    g_assert_true(control(root, 1) != entry);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) != control(root, 1));
    g_assert_cmpstr(gtk_entry_get_text(GTK_ENTRY(control(root, 1))), ==, "edited");
    g_assert_cmpuint(view->rejected, ==, 0);
    g_assert_cmpuint(edits, ==, before);
    g_object_unref(entry);
    gtk_widget_destroy(window);
}
