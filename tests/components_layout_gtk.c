// Standalone GTK3 adapter test. Link with hosts/linux/burin_components_gtk.c
// and pkg-config --cflags --libs gtk+-3.0. The ABI fixture checks solver inputs.
#include <gtk/gtk.h>
#include <math.h>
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
    { .role = BURIN_SUBMIT, .text = "Update", .id = 2 },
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
static guint activations;
// A responsive page whose editor changes parent at the 600 pixel breakpoint.
static BurinElement reflow[] = {
    { .role = BURIN_APP },
    { .role = BURIN_ROW },
    { .role = BURIN_TEXTAREA, .text = "Note", .id = 1 },
    { .role = BURIN_LINK, .text = "Other", .id = 2 },
    {0}, {0}
};
static BurinLayout reflow_layouts[8];
// A padded app whose content honours an authored maximum width.
static BurinElement journal[] = {
    { .role = BURIN_APP, .padding = 16, .gap = 8 },
    { .role = BURIN_TEXT },
    { .role = BURIN_COLUMN },
    { .role = BURIN_LINK, .text = "Open", .id = 2 },
    {0}, {0}
};
// Links in the navigation and in a custom row of the page or the panel.
static const char *const titles[] = {
    "Introduction", "Field notes", "Observations", "Specimens", "Weather records",
    "Sketches", "Correspondence", "Bibliography", "Acknowledgements", "Appendix",
    "Maps", "Glossary", "Errata", "List of plates"
};
static guint nav_links, row_links;
static gboolean row_in_panel, keyed, noted;
static const char long_note[] = "A long note that must wrap inside a narrow editor so that every word "
                                "stays reachable from the keyboard without a pointer.";
static BurinElement crowded[40];
static BurinElement *crowd(BurinElement *e, guint role, guint links, guint first) {
    *e++ = (BurinElement){ .role = role, .gap = 4 };
    for (guint i = 0; i < links; i++)
        *e++ = (BurinElement){ .role = BURIN_LINK, .text = titles[i], .id = first + i };
    *e++ = (BurinElement){0};
    return e;
}
static guint build_crowded(void) {
    BurinElement *e = crowded;
    *e++ = (BurinElement){ .role = BURIN_APP, .padding = 16, .gap = 8 };
    // The last navigation link has the ID that activation accepts.
    e = crowd(e, BURIN_NAV, nav_links, 20);
    e[-2].id = 2;
    *e++ = (BurinElement){ .role = BURIN_PAGE, .text = "Journal", .value = "/" };
    if (!row_in_panel) e = crowd(e, BURIN_ROW, row_links, 40);
    *e++ = (BurinElement){ .role = BURIN_TEXT, .text = "Entries" };
    if (keyed) *e++ = (BurinElement){ .role = BURIN_TEXTAREA, .text = "Key", .id = 3 };
    // Text areas that lay out wide first, one beside a link in a custom row.
    if (noted) {
        *e++ = (BurinElement){ .role = BURIN_TEXTAREA, .text = "Account", .value = "someone@example.org",
                               .id = 5, .padding = 10, .border_width = 1 };
        *e++ = (BurinElement){ .role = BURIN_ROW, .gap = 4 };
        *e++ = (BurinElement){ .role = BURIN_TEXTAREA, .text = "Note", .value = long_note,
                               .id = 1, .padding = 10, .border_width = 1 };
        *e++ = (BurinElement){ .role = BURIN_LINK, .text = "Forgotten password", .id = 41 };
        *e++ = (BurinElement){0};
    }
    *e++ = (BurinElement){0};
    *e++ = (BurinElement){ .role = BURIN_PANEL };
    if (row_in_panel) e = crowd(e, BURIN_ROW, row_links, 40);
    *e++ = (BurinElement){ .role = BURIN_TEXT, .text = "Index" };
    *e++ = (BurinElement){0};
    *e++ = (BurinElement){0};
    return e - crowded;
}
static BurinLayout journal_layouts[G_N_ELEMENTS(crowded)];
static gboolean journaling, crowding;
static uint16_t limit;
uint16_t burin_ui_max_width(void) { return limit; }
static gboolean crossing;
static int model_width;
static guint width_calls;
static char *draft;
// With room, a narrow page drops the link and fits only drafts this short.
static gsize room;
static char *secret;
static BurinElement fitted[8];
static gboolean choosing, reject_choice;
static guint option;
static const char *options[] = { "Long label", "x" };
static gsize used(void) {
    return strlen(draft ? draft : "") + strlen(secret ? secret : "");
}
int burin_ui_set_viewport_width(float width) {
    if (!crossing) {
        model_width = width;
        return 0;
    }
    width_calls++;
    if (choosing && width >= 600 && used() + strlen(options[option]) > room) return 0;
    if (!choosing && room && width < 600 && used() > room) return 0;
    gboolean wide = model_width >= 600;
    model_width = width;
    return wide != (width >= 600);
}
float burin_ui_viewport_width(void) { return model_width; }

// A capped form row whose editor shares a line with a link, and a row of
// links only.
static gboolean filling;
static BurinElement filled[] = {
    { .role = BURIN_APP, .padding = 16, .gap = 8 },
    { .role = BURIN_ROW, .gap = 10 },
    { .role = BURIN_TEXTAREA, .text = "Note", .value = "Keep my draft.", .id = 1 },
    { .role = BURIN_LINK, .text = "Forgotten password", .id = 2 },
    {0},
    { .role = BURIN_ROW, .gap = 4 },
    { .role = BURIN_LINK, .text = "Maps", .id = 42 },
    { .role = BURIN_LINK, .text = "Errata", .id = 43 },
    {0}, {0}
};
uint64_t burin_ui_owner(uint32_t id) { g_assert_true(id != 0); return 0; }

const BurinElement *burin_ui_elements(uint32_t *count) {
    if (filling) {
        *count = G_N_ELEMENTS(filled);
        return filled;
    }
    if (room) {
        BurinElement *e = fitted;
        *e++ = (BurinElement){ .role = BURIN_APP };
        *e++ = (BurinElement){ .role = BURIN_ROW };
        *e++ = (BurinElement){ .role = BURIN_TEXTAREA, .text = "Note", .value = draft, .id = 1 };
        *e++ = (BurinElement){ .role = BURIN_TEXTAREA, .text = "Key", .value = secret, .id = 3 };
        if (choosing) *e++ = (BurinElement){ .role = BURIN_SUBMIT, .text = "Sort", .id = 4 };
        if (model_width >= 600) *e++ = (BurinElement){ .role = BURIN_LINK, .text = "Other", .id = 2 };
        *e++ = (BurinElement){0};
        *e++ = (BurinElement){0};
        *count = e - fitted;
        return fitted;
    }
    if (crowding) {
        *count = build_crowded();
        return crowded;
    }
    if (journaling) {
        *count = G_N_ELEMENTS(journal);
        return journal;
    }
    if (crossing) {
        *count = G_N_ELEMENTS(reflow);
        reflow[1].role = model_width >= 600 ? BURIN_ROW : BURIN_COLUMN;
        reflow[2].value = draft;
        return reflow;
    }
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
const BurinLayout *burin_ui_layouts(void) {
    return journaling || crowding ? journal_layouts : crossing ? reflow_layouts : layouts;
}
const char *burin_ui_font_family(const BurinElement *element) { (void)element; return NULL; }
int burin_ui_disclosure_state(uint32_t id) {
    return id == 2 ? (int)(activations % 2) : -1;
}

static void expanded_changed(AtkObject *object, const char *state, gboolean value, int *observed) {
    (void)object;
    g_assert_cmpstr(state, ==, "expanded");
    *observed = value;
}

static void check_disclosure(GtkWidget *button, const char *name, int state) {
    AtkObject *object = gtk_widget_get_accessible(button);
    AtkStateSet *states = atk_object_ref_state_set(object);
    g_assert_cmpstr(atk_object_get_name(object), ==, name);
    g_assert_cmpint(atk_state_set_contains_state(states, ATK_STATE_EXPANDABLE), ==, state >= 0);
    g_assert_cmpint(atk_state_set_contains_state(states, ATK_STATE_EXPANDED), ==, state == 1);
    g_object_unref(states);
}

int burin_ui_choice(uint32_t id, BurinChoice *out) {
    *out = (BurinChoice){0};
    if (!choosing || id != 4) return 0;
    *out = (BurinChoice){ .kind = BURIN_SELECT, .selected = option, .count = 2,
                          .label = "Sort", .label_len = 4 };
    return 1;
}
const char *burin_ui_option_label(uint32_t id, uint32_t index, size_t *length) {
    if (!choosing || id != 4 || index >= 2) return NULL;
    *length = strlen(options[index]);
    return options[index];
}
int burin_ui_select(uint32_t id, uint32_t index) {
    if (!choosing || id != 4 || index >= 2 || reject_choice) return 0;
    option = index;
    return 1;
}
int burin_ui_password(uint32_t id) { return id != 1 && id != 5; }
int burin_ui_edit(uint32_t id, const char *text, uint32_t length) {
    if ((id != 1 && !(room && id == 3)) || strlen(text) != length || length > 4096) return 0;
    if (crossing) {
        char **kept = id == 1 ? &draft : &secret;
        g_free(*kept);
        *kept = g_strdup(text);
    }
    return 1;
}
// In the capacity fixture, link 2 opens a page that fits at any width. The
// destination is measured at the supplied width, then page and width commit
// together. Anything else keeps the ordinary activation.
static guint navigations;
static float navigated_at;
int burin_ui_activate_at_width(uint32_t id, float width) {
    if (!room || id != 2 || !(width > 0) || !isfinite(width)) return burin_ui_activate(id);
    navigations++;
    navigated_at = width;
    model_width = width;
    return 1;
}
const char *burin_ui_path(void) { return NULL; }
const char *burin_ui_body(void) { return NULL; }
int burin_ui_submits_editor(uint32_t submit_id, uint32_t editor_id) {
    (void)submit_id;
    (void)editor_id;
    return 0;
}
int burin_ui_activate(uint32_t id) {
    if (id == 3) return burin_ui_command_event(1, id, NULL, 0) ? 4 : -1;
    g_assert_cmpuint(id, ==, 2);
    activations++;
    if (swapped) {
        elements[3].value = "";
        elements[4].text = "Updated again";
        return 1;
    }
    elements[7].value = "changed";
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

static guint mode, sequence, pushed, remaining, selected, last_key, opener, focused;
static gboolean enabled;
static guint key_events;
static char *query;

uint32_t burin_ui_command_get(uint32_t kind, uint32_t i) {
    switch (kind) {
    case 0: return enabled;
    case 1: return mode;
    case 2: return mode == 1 ? 3 : 0;
    case 3: return selected;
    case 4: return i != 1;
    case 5: return sequence;
    case 6: return 1;
    case 7: return mode == 2 ? 2 : 0;
    case 8: return remaining;
    case 9: return opener;
    case 10: return 2;
    case 11: return pushed;
    case 12: return 1;
    case 16: return enabled && i == 3; // The app-placed palette button.
    default: g_assert_not_reached();
    }
}

const char *burin_ui_command_text(uint32_t kind, uint32_t i) {
    switch (kind) {
    case 0: return "Find";
    case 1: return "Commands";
    case 2: return i == 0 ? "Details" : i == 1 ? "Unavailable" : "Update";
    case 3: g_assert_cmpuint(i, !=, 1); return "Ctrl+U";
    case 4: case 7: return "Updated";
    case 5: return "Details here";
    case 6: return query ? query : "";
    default: g_assert_not_reached();
    }
}

int burin_ui_command_event(uint32_t kind, uint32_t arg, const char *text, uint32_t len) {
    switch (kind) {
    case 1: mode = 1; selected = 0; opener = arg ? arg : focused; break;
    case 2:
        g_assert_cmpuint(strlen(text), ==, len);
        g_free(query);
        query = g_strdup(text);
        break;
    case 3:
        g_assert_cmpuint(arg, !=, 1);
        if (!arg) mode = 2;
        else {
            mode = 0;
            sequence = ++pushed;
            remaining = 150;
            return 2;
        }
        break;
    case 4: mode = 0; break;
    case 5:
        key_events++;
        last_key = arg;
        if (arg == (4096 | 512 | 'k')) return burin_ui_command_event(1, 0, NULL, 0);
        if ((arg & 255) == 40) selected = 2;
        else if ((arg & 255) == 27) mode = 0;
        else if ((arg & 255) == 13) return burin_ui_command_event(3, selected, NULL, 0);
        else return 0;
        break;
    case 6:
        g_assert_cmpuint(sequence, !=, 0);
        remaining -= MIN(remaining, arg);
        if (!remaining) sequence = 0;
        break;
    case 7: sequence = 0; break;
    case 8: selected = arg; break;
    case 9: focused = arg; break;
    default: g_assert_not_reached();
    }
    return 1;
}

static void press(GtkWidget *window, guint key, guint state) {
    GdkEventKey event = { .type = GDK_KEY_PRESS, .keyval = key, .state = state };
    gboolean handled = FALSE;
    g_signal_emit_by_name(window, "key-press-event", &event, &handled);
    g_assert_true(handled);
}

static void test_commands(void) {
    enabled = TRUE;
    // This palette button belongs to the app.
    elements[8] = (BurinElement){ .role = BURIN_SUBMIT, .text = "Commands", .id = 3 };
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    GtkWidget *root = burin_component_view(NULL);
    gtk_container_add(GTK_CONTAINER(window), root);
    gtk_widget_show_all(window);
    resize(window, 900);
    GList *chrome = gtk_container_get_children(GTK_CONTAINER(root));
    g_assert_cmpuint(g_list_length(chrome), ==, 3);
    g_list_free(chrome);
    g_assert_true(GTK_IS_LABEL(child(root, 0)));
    g_assert_false(gtk_widget_get_visible(child(root, 0)));
    GtkWidget *pane = child(root, 1);
    GtkWidget *toast = child(root, 2);
    g_assert_true(GTK_IS_SCROLLED_WINDOW(pane));
    g_assert_false(gtk_widget_get_visible(toast));
    GtkWidget *row = child(content(pane), 0);
    GtkWidget *button = child(content(child(row, 0)), 0);
    GtkWidget *left = content(child(row, 1));
    GtkWidget *editor = gtk_bin_get_child(GTK_BIN(child(child(left, 0), 1)));
    GtkWidget *palette = child(left, 1);
    g_assert_cmpstr(gtk_button_get_label(GTK_BUTTON(palette)), ==, "Commands");
    check_disclosure(palette, "Commands", -1);
    g_assert_cmpuint(GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(palette), "burin-id")), ==, 3);
    gtk_widget_grab_focus(editor);
    GdkEventKey event = { .type = GDK_KEY_PRESS, .keyval = GDK_KEY_k,
                          .hardware_keycode = 45, .state = GDK_CONTROL_MASK };
    gboolean handled = FALSE;
    for (int i = 0; i < 2; i++) {
        g_signal_emit_by_name(window, "key-press-event", &event, &handled);
        g_assert_true(handled);
    }
    g_assert_cmpuint(key_events, ==, 1);
    g_assert_cmpuint(last_key, ==, (4096 | 512 | 'k'));
    g_assert_cmpuint(opener, ==, 1);
    GtkWidget *entry = gtk_window_get_focus(GTK_WINDOW(window));
    g_assert_true(GTK_IS_ENTRY(entry));
    GtkWidget *popup = gtk_widget_get_ancestor(entry, GTK_TYPE_POPOVER);
    // The keyboard opens the palette at the focused control.
    g_assert_true(gtk_popover_get_relative_to(GTK_POPOVER(popup)) == editor);
    gtk_entry_set_text(GTK_ENTRY(entry), "é日");
    g_assert_cmpstr(query, ==, "é日");
    GtkWidget *box = gtk_bin_get_child(GTK_BIN(popup));
    GtkWidget *list = content(child(box, 3));
    g_assert_false(gtk_widget_get_sensitive(child(list, 1)));
    g_signal_emit_by_name(list, "row-activated", child(list, 0));
    g_assert_true(gtk_popover_get_relative_to(GTK_POPOVER(popup)) == button);
    g_assert_true(gtk_widget_get_visible(child(box, 2)));
    gtk_popover_popdown(GTK_POPOVER(popup));
    resize(window, 900);
    g_assert_cmpuint(mode, ==, 0);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == editor);
    gtk_button_clicked(GTK_BUTTON(palette));
    g_assert_cmpuint(mode, ==, 1);
    g_assert_cmpuint(opener, ==, 3);
    g_assert_true(gtk_popover_get_relative_to(GTK_POPOVER(popup)) == palette);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == entry);
    gtk_list_box_select_row(GTK_LIST_BOX(list), GTK_LIST_BOX_ROW(child(list, 2)));
    g_assert_cmpuint(selected, ==, 2);
    gtk_list_box_select_row(GTK_LIST_BOX(list), GTK_LIST_BOX_ROW(child(list, 0)));
    g_assert_cmpuint(selected, ==, 0);
    press(window, GDK_KEY_Down, 0);
    g_assert_cmpuint(selected, ==, 2);
    guint prior = activations;
    press(window, GDK_KEY_Return, 0);
    g_assert_cmpuint(activations, ==, prior + 1);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == palette);
    g_assert_true(gtk_widget_get_visible(toast));
    g_assert_cmpint(atk_object_get_role(gtk_widget_get_accessible(child(toast, 0))), ==, ATK_ROLE_ALERT);
    resize(window, 900);
    resize(window, 900);
    g_assert_false(gtk_widget_get_visible(toast));
    gtk_button_clicked(GTK_BUTTON(palette));
    press(window, GDK_KEY_Down, 0);
    press(window, GDK_KEY_Return, 0);
    gtk_button_clicked(GTK_BUTTON(child(toast, 2)));
    g_assert_false(gtk_widget_get_visible(toast));
    gtk_button_clicked(GTK_BUTTON(palette));
    press(window, GDK_KEY_Escape, 0);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == palette);
    gtk_widget_grab_focus(editor);
    press(window, GDK_KEY_k, GDK_CONTROL_MASK);
    g_assert_cmpuint(opener, ==, 1);
    press(window, GDK_KEY_Escape, 0);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == editor);
    // A refused draft stays put. The palette button still opens, while the
    // link and the command that targets it remain blocked until corrected.
    GtkTextBuffer *draft = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
    char *overlong = g_strnfill(4097, 'x');
    gtk_text_buffer_set_text(draft, overlong, -1);
    GtkWidget *message = child(root, 0);
    g_assert_true(gtk_widget_get_visible(message));
    GtkWidget *link = child(content(child(row, 0)), 0);
    prior = activations;
    gtk_button_clicked(GTK_BUTTON(link));
    g_assert_cmpuint(activations, ==, prior);
    gtk_button_clicked(GTK_BUTTON(palette));
    g_assert_cmpuint(mode, ==, 1);
    g_assert_cmpuint(opener, ==, 3);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == entry);
    g_assert_true(gtk_widget_get_visible(message));
    press(window, GDK_KEY_Down, 0);
    press(window, GDK_KEY_Return, 0);
    g_assert_cmpuint(activations, ==, prior);
    g_assert_cmpuint(mode, ==, 0);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == palette);
    gtk_button_clicked(GTK_BUTTON(palette));
    press(window, GDK_KEY_Escape, 0);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == palette);
    resize(window, 700);
    g_assert_true(gtk_bin_get_child(GTK_BIN(child(child(left, 0), 1))) == editor);
    g_assert_true(gtk_widget_get_visible(message));
    GtkTextIter from, to;
    gtk_text_buffer_get_bounds(draft, &from, &to);
    char *kept = gtk_text_buffer_get_text(draft, &from, &to, TRUE);
    g_assert_cmpstr(kept, ==, overlong);
    g_free(kept);
    g_free(overlong);
    gtk_text_buffer_set_text(draft, "draft", -1);
    g_assert_false(gtk_widget_get_visible(message));
    gtk_button_clicked(GTK_BUTTON(link));
    g_assert_cmpuint(activations, ==, prior + 1);
    gtk_widget_destroy(window);
    g_free(query);
}

static GtkWidget *note(GtkWidget *root) {
    GtkWidget *group = child(content(child(root, 1)), 0);
    return gtk_bin_get_child(GTK_BIN(child(child(group, 0), 1)));
}

static void compose(GtkWidget *editor, const char *preedit) {
    g_signal_emit_by_name(editor, "preedit-changed", preedit);
}

static void assert_note(GtkWidget *window, GtkWidget *editor, const char *text) {
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == editor);
    GtkTextIter start, end;
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    char *kept = gtk_text_buffer_get_text(buffer, &start, &end, TRUE);
    g_assert_cmpstr(kept, ==, text);
    g_assert_cmpstr(draft, ==, text);
    g_free(kept);
}

// An input method may keep text unconfirmed across a breakpoint. Keep that
// editor until the composition settles, then project only the latest width.
static void test_composition(void) {
    crossing = TRUE;
    enabled = FALSE;
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    GtkWidget *root = burin_component_view(NULL);
    gtk_container_add(GTK_CONTAINER(window), root);
    gtk_widget_show_all(window);
    resize(window, 900);
    g_assert_cmpint(model_width, ==, 900);
    guint mounted = width_calls;
    GtkWidget *editor = note(root);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
    gtk_widget_grab_focus(editor);
    gtk_text_buffer_set_text(buffer, "draft", -1);

    // Ordinary composition without a resize never projects again.
    compose(editor, "か");
    gtk_text_buffer_insert_at_cursor(buffer, "か", -1);
    compose(editor, "");
    resize(window, 900);
    g_assert_true(note(root) == editor);
    g_assert_cmpuint(width_calls, ==, mounted);
    assert_note(window, editor, "draftか");

    // Completion: commit arrives before the preedit ends.
    compose(editor, "に");
    resize(window, 700);
    resize(window, 500);
    g_assert_true(note(root) == editor);
    g_assert_cmpuint(width_calls, ==, mounted);
    g_assert_cmpint(model_width, ==, 900);
    assert_note(window, editor, "draftか");
    gtk_text_buffer_insert_at_cursor(buffer, "日", -1);
    compose(editor, "");
    while (gtk_events_pending()) gtk_main_iteration();
    g_assert_cmpuint(width_calls, ==, mounted + 1);
    g_assert_cmpint(model_width, ==, 500);
    g_assert_true(GTK_IS_TEXT_VIEW(note(root)) && note(root) != editor);
    editor = note(root);
    buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
    assert_note(window, editor, "draftか日");

    // Cancel: the preedit ends without a commit, and only the last width applies.
    compose(editor, "ね");
    resize(window, 900);
    resize(window, 650);
    g_assert_true(note(root) == editor);
    g_assert_cmpuint(width_calls, ==, mounted + 1);
    compose(editor, "");
    while (gtk_events_pending()) gtk_main_iteration();
    g_assert_cmpuint(width_calls, ==, mounted + 2);
    g_assert_cmpint(model_width, ==, 650);
    g_assert_true(note(root) != editor);
    editor = note(root);
    buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
    assert_note(window, editor, "draftか日");

    // A width that returns before the preedit ends needs no projection.
    compose(editor, "a");
    resize(window, 500);
    resize(window, 650);
    compose(editor, "");
    resize(window, 650);
    g_assert_true(note(root) == editor);
    g_assert_cmpuint(width_calls, ==, mounted + 2);

    // Moving focus also settles the composition without another resize.
    compose(editor, "b");
    resize(window, 500);
    g_assert_true(note(root) == editor);
    GtkWidget *link = child(child(content(child(root, 1)), 0), 1);
    gtk_widget_grab_focus(link);
    while (gtk_events_pending()) gtk_main_iteration();
    g_assert_cmpuint(width_calls, ==, mounted + 3);
    g_assert_cmpint(model_width, ==, 500);
    g_assert_true(note(root) != editor);
    editor = note(root);
    g_assert_cmpstr(draft, ==, "draftか日");

    // The owner can go away with a retry queued.
    gtk_widget_grab_focus(editor);
    compose(editor, "c");
    resize(window, 900);
    compose(editor, "");
    gtk_widget_destroy(window);
    while (gtk_events_pending()) gtk_main_iteration();
    g_assert_cmpuint(width_calls, ==, mounted + 3);
    crossing = FALSE;
    g_clear_pointer(&draft, g_free);
}

static void pump(void) {
    while (gtk_events_pending()) gtk_main_iteration();
}

static guint links(GtkWidget *root) {
    GList *list = gtk_container_get_children(GTK_CONTAINER(child(content(child(root, 1)), 0)));
    guint n = 0;
    for (GList *p = list; p; p = p->next) n += GTK_IS_BUTTON(p->data);
    g_list_free(list);
    return n;
}

static void type(GtkWidget *editor, guint keyval) {
    GdkEvent *event = gdk_event_new(GDK_KEY_PRESS);
    event->key.window = g_object_ref(gtk_widget_get_window(editor));
    event->key.keyval = keyval;
    gdk_event_set_device(event, gdk_seat_get_keyboard(
        gdk_display_get_default_seat(gtk_widget_get_display(editor))));
    g_assert_true(gtk_widget_event(editor, event));
    gdk_event_free(event);
}

static void assert_range(GtkTextBuffer *buffer, int from, int to) {
    GtkTextIter start, end;
    gtk_text_buffer_get_selection_bounds(buffer, &start, &end);
    g_assert_cmpint(gtk_text_iter_get_offset(&start), ==, from);
    g_assert_cmpint(gtk_text_iter_get_offset(&end), ==, to);
}

static void set_range(GtkTextBuffer *buffer, int from, int to) {
    GtkTextIter start, end;
    gtk_text_buffer_get_iter_at_offset(buffer, &start, from);
    gtk_text_buffer_get_iter_at_offset(buffer, &end, to);
    gtk_text_buffer_select_range(buffer, &start, &end);
}

static void cut(GtkTextBuffer *buffer, int from, int to) {
    set_range(buffer, from, to);
    g_assert_true(gtk_text_buffer_delete_selection(buffer, TRUE, TRUE));
}

static guint signalled;
static void held(GtkTextBuffer *buffer, gpointer data) {
    (void)buffer;
    (void)data;
    // Nothing projects while the edit is still being delivered.
    g_assert_cmpint(model_width, ==, 900);
    signalled++;
}

// The model can refuse a narrower width for capacity and keep the mounted
// tree. A later shorter edit can make room, so the host tries that width
// once more without another resize.
static void test_capacity(void) {
    crossing = TRUE;
    enabled = FALSE;
    room = 12;
    g_free(draft);
    draft = g_strdup("0123456789");
    secret = g_strdup("abcdef");
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    GtkWidget *root = burin_component_view(NULL);
    gtk_container_add(GTK_CONTAINER(window), root);
    gtk_widget_show_all(window);
    resize(window, 900);
    g_assert_cmpint(model_width, ==, 900);
    GtkWidget *editor = note(root);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
    GtkWidget *row = child(content(child(root, 1)), 0);
    GtkWidget *key = child(child(row, 1), 1);
    g_assert_true(GTK_IS_ENTRY(key));
    gtk_widget_grab_focus(editor);
    guint calls = width_calls;

    // A refused width keeps the tree, and growing text never measures again.
    resize(window, 500);
    g_assert_cmpuint(width_calls, ==, calls + 1);
    g_assert_cmpint(model_width, ==, 900);
    g_assert_cmpuint(links(root), ==, 1);
    gtk_text_buffer_insert_at_cursor(buffer, "x", -1);
    resize(window, 500);
    g_assert_cmpuint(width_calls, ==, calls + 1);
    assert_note(window, editor, "0123456789x");
    // Trimming a refused edit only shrinks text the model never accepted.
    char *overlong = g_strnfill(4096, 'y');
    gtk_text_buffer_insert_at_cursor(buffer, overlong, -1);
    g_free(overlong);
    g_assert_true(gtk_widget_get_visible(child(root, 0)));
    cut(buffer, 12, 4107);
    g_assert_false(gtk_widget_get_visible(child(root, 0)));
    resize(window, 500);
    g_assert_cmpuint(width_calls, ==, calls + 1);
    assert_note(window, editor, "0123456789xy");
    cut(buffer, 11, 12);

    // A shorter edit that still does not fit tries the width only once.
    gulong probe = g_signal_connect_after(buffer, "changed", G_CALLBACK(held), NULL);
    cut(buffer, 10, 11);
    pump();
    resize(window, 500);
    g_assert_cmpuint(width_calls, ==, calls + 2);
    g_assert_cmpint(model_width, ==, 900);
    assert_note(window, editor, "0123456789");

    // An edit that makes room converges at the width still allocated.
    cut(buffer, 4, 10);
    set_range(buffer, 1, 3);
    g_assert_cmpuint(signalled, ==, 2);
    g_assert_cmpuint(width_calls, ==, calls + 2);
    pump();
    g_assert_cmpuint(width_calls, ==, calls + 3);
    g_assert_cmpint(model_width, ==, 500);
    g_assert_cmpuint(links(root), ==, 0);
    g_assert_true(note(root) == editor);
    assert_range(buffer, 1, 3);
    assert_note(window, editor, "0123");
    g_signal_handler_disconnect(buffer, probe);

    // Accepted widths never measure on typing, even when the text shrinks.
    resize(window, 900);
    g_assert_cmpuint(width_calls, ==, calls + 4);
    g_assert_cmpuint(links(root), ==, 1);
    resize(window, 700);
    g_assert_cmpuint(width_calls, ==, calls + 5);
    gtk_text_buffer_set_text(buffer, "0123456789", -1);
    cut(buffer, 8, 10);
    resize(window, 700);
    g_assert_cmpuint(width_calls, ==, calls + 5);
    g_assert_true(note(root) == editor);

    // Text can shrink under a real composition, as when an input method
    // deletes surrounding text. The width waits until the commit settles.
    gtk_text_buffer_set_text(buffer, "0123456789", -1);
    resize(window, 500);
    g_assert_cmpuint(width_calls, ==, calls + 6);
    g_assert_cmpint(model_width, ==, 700);
    type(editor, GDK_KEY_dead_acute);
    g_assert_true(g_object_get_data(G_OBJECT(editor), "burin-composing"));
    GtkTextIter start, end;
    gtk_text_buffer_get_iter_at_offset(buffer, &start, 4);
    gtk_text_buffer_get_end_iter(buffer, &end);
    gtk_text_buffer_delete(buffer, &start, &end);
    pump();
    resize(window, 500);
    assert_note(window, editor, "0123");
    g_assert_true(g_object_get_data(G_OBJECT(editor), "burin-composing"));
    g_assert_cmpuint(width_calls, ==, calls + 6);
    g_assert_cmpuint(links(root), ==, 1);
    type(editor, GDK_KEY_e);
    g_assert_false(g_object_get_data(G_OBJECT(editor), "burin-composing"));
    pump();
    g_assert_cmpuint(width_calls, ==, calls + 7);
    g_assert_cmpint(model_width, ==, 500);
    g_assert_cmpuint(links(root), ==, 0);
    g_assert_true(note(root) == editor);
    assert_note(window, editor, "0123é");
    assert_range(buffer, 5, 5);

    // A secure field edit makes room without any reallocation.
    resize(window, 900);
    gtk_text_buffer_set_text(buffer, "0123456789", -1);
    resize(window, 500);
    g_assert_cmpuint(width_calls, ==, calls + 9);
    g_assert_cmpint(model_width, ==, 900);
    gtk_entry_set_text(GTK_ENTRY(key), "ab");
    pump();
    g_assert_cmpuint(width_calls, ==, calls + 10);
    g_assert_cmpint(model_width, ==, 500);
    g_assert_cmpuint(links(root), ==, 0);
    g_assert_true(child(child(row, 1), 1) == key && note(root) == editor);
    g_assert_cmpstr(secret, ==, "ab");
    assert_note(window, editor, "0123456789");

    // Destruction cancels a retry that has not run yet.
    resize(window, 900);
    gtk_text_buffer_set_text(buffer, "0123456789xyz", -1);
    resize(window, 500);
    g_assert_cmpuint(width_calls, ==, calls + 12);
    cut(buffer, 10, 13);
    gtk_widget_destroy(window);
    pump();
    g_assert_cmpuint(width_calls, ==, calls + 12);
    room = 0;
    crossing = FALSE;
    g_clear_pointer(&draft, g_free);
    g_clear_pointer(&secret, g_free);
}

static void test_selection_capacity(void) {
    choosing = crossing = TRUE;
    room = 6;
    draft = g_strdup("draft");
    secret = g_strdup("");
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    GtkWidget *root = burin_component_view(NULL);
    gtk_container_add(GTK_CONTAINER(window), root);
    gtk_widget_show_all(window);
    resize(window, 400);
    GtkWidget *editor = note(root);
    gtk_widget_grab_focus(editor);
    GtkWidget *row = child(content(child(root, 1)), 0);
    GtkComboBox *combo = GTK_COMBO_BOX(child(child(row, 2), 1));
    resize(window, 800);
    g_assert_cmpint(model_width, ==, 400);
    guint calls = width_calls;

    reject_choice = TRUE;
    gtk_combo_box_set_active(combo, 1);
    pump();
    g_assert_cmpint(gtk_combo_box_get_active(combo), ==, 0);
    g_assert_cmpuint(width_calls, ==, calls);

    reject_choice = FALSE;
    gtk_combo_box_set_active(combo, 1);
    g_assert_cmpuint(option, ==, 1);
    g_assert_cmpint(model_width, ==, 400);
    g_assert_cmpuint(width_calls, ==, calls);
    pump();
    g_assert_cmpint(model_width, ==, 800);
    g_assert_cmpuint(width_calls, ==, calls + 1);
    g_assert_cmpuint(links(root), ==, 1);
    g_assert_cmpint(gtk_combo_box_get_active(combo), ==, 1);
    assert_note(window, editor, "draft");

    // Late notifications from detached controls must not overwrite the model.
    g_object_ref(combo);
    gtk_container_remove(GTK_CONTAINER(gtk_widget_get_parent(GTK_WIDGET(combo))), GTK_WIDGET(combo));
    gtk_combo_box_set_active(combo, 0);
    g_assert_cmpuint(option, ==, 1);
    g_object_unref(combo);
    GtkTextBuffer *buffer = g_object_ref(gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor)));
    gtk_widget_destroy(editor);
    gtk_text_buffer_set_text(buffer, "x", -1);
    g_assert_cmpstr(draft, ==, "draft");
    g_object_unref(buffer);
    gtk_widget_destroy(window);
    choosing = crossing = FALSE;
    room = 0;
    g_clear_pointer(&draft, g_free);
    g_clear_pointer(&secret, g_free);
}

// A link activates at the allocated width even when the model refused it for
// the source page, so a destination that fits there can mount.
static void test_navigation_width(void) {
    crossing = TRUE;
    enabled = FALSE;
    room = 12;
    draft = g_strdup("0123456789xyz");
    secret = g_strdup("ab");
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    GtkWidget *root = burin_component_view(NULL);
    gtk_container_add(GTK_CONTAINER(window), root);
    gtk_widget_show_all(window);
    resize(window, 900);
    resize(window, 500);
    g_assert_cmpint(model_width, ==, 900);
    g_assert_cmpint(gtk_widget_get_allocated_width(root), ==, 500);
    GtkWidget *editor = note(root), *link = NULL;
    GList *list = gtk_container_get_children(GTK_CONTAINER(child(content(child(root, 1)), 0)));
    for (GList *p = list; p; p = p->next) if (GTK_IS_BUTTON(p->data)) link = p->data;
    g_list_free(list);
    g_assert_nonnull(link);
    gtk_button_clicked(GTK_BUTTON(link));
    g_assert_cmpuint(navigations, ==, 1);
    g_assert_cmpfloat(navigated_at, ==, 500);
    g_assert_cmpint(model_width, ==, 500);
    g_assert_cmpuint(links(root), ==, 0);
    g_assert_true(note(root) == editor);
    g_assert_cmpstr(draft, ==, "0123456789xyz");
    gtk_widget_destroy(window);
    pump();
    room = 0;
    crossing = FALSE;
    g_clear_pointer(&draft, g_free);
    g_clear_pointer(&secret, g_free);
}

// The app fills and paints the viewport. Only its content, centered within
// the padding, is limited, and it measures at the width it is allocated.
static void assert_journal(int width, int x, int inner) {
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    GtkWidget *root = burin_component_view(NULL);
    gtk_container_add(GTK_CONTAINER(window), root);
    gtk_widget_show_all(window);
    resize(window, width);
    GtkWidget *app = content(child(root, 1));
    GtkWidget *text = child(app, 0), *column = child(app, 1), *link = child(column, 0);
    GtkAllocation a, t, c, l;
    gtk_widget_get_allocation(app, &a);
    gtk_widget_get_allocation(text, &t);
    gtk_widget_get_allocation(column, &c);
    gtk_widget_get_allocation(link, &l);
    g_assert_cmpint(gtk_widget_get_allocated_width(root), ==, width);
    g_assert_cmpint(a.x, ==, 0);
    g_assert_cmpint(a.width, ==, width);
    g_assert_cmpint(t.x, ==, x);
    g_assert_cmpint(t.width, ==, inner);
    g_assert_cmpint(c.x, ==, x);
    g_assert_cmpint(c.width, ==, inner);
    g_assert_cmpint(l.x, ==, x);
    int lines, rest, height;
    gtk_widget_get_preferred_height_for_width(text, inner, NULL, &lines);
    gtk_widget_get_preferred_height_for_width(column, inner, NULL, &rest);
    gtk_widget_get_preferred_height_for_width(app, width, NULL, &height);
    g_assert_cmpint(t.height, ==, lines);
    g_assert_cmpint(t.y - a.y, ==, 16);
    g_assert_cmpint(c.y - a.y, ==, 16 + lines + 8);
    g_assert_cmpint(height, ==, 16 + lines + 8 + rest + 16);
    g_assert_cmpint(a.height, ==, MAX(400, height));
    // Pointer input reaches the link where it is drawn.
    GdkWindow *input = NULL;
    for (GList *p = gdk_window_peek_children(gtk_widget_get_window(link)); p; p = p->next) {
        gpointer owner;
        gdk_window_get_user_data(p->data, &owner);
        if (owner == link) input = p->data;
    }
    g_assert_nonnull(input);
    int ix, iy;
    gdk_window_get_position(input, &ix, &iy);
    g_assert_cmpint(ix, ==, l.x);
    g_assert_cmpint(iy, ==, l.y);
    g_assert_cmpint(gdk_window_get_width(input), ==, l.width);
    gtk_widget_destroy(window);
    pump();
}

static void test_max_width(void) {
    GString *words = g_string_new(NULL);
    for (int i = 0; i < 120; i++) g_string_append(words, "journal ");
    journal[1].text = words->str;
    journaling = TRUE;
    enabled = FALSE;
    limit = 1080;
    assert_journal(1440, 180, 1080);
    assert_journal(1441, 180, 1080); // Odd slack leaves the extra pixel on the right.
    assert_journal(1112, 16, 1080);
    assert_journal(900, 16, 868);
    limit = 0;
    assert_journal(1440, 16, 1408);
    journaling = FALSE;
    g_string_free(words, TRUE);
}

// Links that cannot share a line wrap onto further lines inside their row, as
// on the web. Returns the number of lines.
static guint assert_links(GtkWidget *row) {
    GtkAllocation r, previous = {0};
    gtk_widget_get_allocation(row, &r);
    GList *children = gtk_container_get_children(GTK_CONTAINER(row));
    guint lines = 0;
    int needed = -4;
    for (GList *it = children; it; it = it->next) {
        GtkWidget *link = it->data;
        GtkAllocation l;
        gtk_widget_get_allocation(link, &l);
        int natural;
        gtk_widget_get_preferred_width(link, NULL, &natural);
        needed += natural + 4;
        g_assert_cmpint(l.x, >=, r.x);
        g_assert_cmpint(l.x + l.width, <=, r.x + r.width);
        g_assert_cmpint(l.y, >=, r.y);
        g_assert_cmpint(l.y + l.height, <=, r.y + r.height);
        if (!lines || l.y >= previous.y + previous.height) lines++;
        else g_assert_cmpint(l.x, >=, previous.x + previous.width);
        // Pointer input reaches each link where it is drawn.
        GdkWindow *input = NULL;
        for (GList *w = gdk_window_peek_children(gtk_widget_get_window(link)); w; w = w->next) {
            gpointer owner;
            gdk_window_get_user_data(w->data, &owner);
            if (owner == link) input = w->data;
        }
        g_assert_nonnull(input);
        int ix, iy;
        gdk_window_get_position(input, &ix, &iy);
        g_assert_cmpint(ix, ==, l.x);
        g_assert_cmpint(iy, ==, l.y);
        g_assert_cmpint(gdk_window_get_width(input), ==, l.width);
        previous = l;
    }
    g_list_free(children);
    int height;
    gtk_widget_get_preferred_height_for_width(row, r.width, NULL, &height);
    g_assert_cmpint(r.height, ==, height);
    // Wrapping follows the links' real intrinsic widths.
    if (needed > r.width)
        g_assert_cmpuint(lines, >, 1);
    else
        g_assert_cmpuint(lines, ==, 1);
    return lines;
}

static GtkWidget *mount_crowded(int width) {
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    // Measure the requested client width even when a title bar would impose
    // a larger minimum, as it does on Broadway.
    gtk_window_set_decorated(GTK_WINDOW(window), FALSE);
    GtkWidget *root = burin_component_view(NULL);
    gtk_container_add(GTK_CONTAINER(window), root);
    gtk_widget_show_all(window);
    resize(window, width);
    return window;
}

// The navigation, the page and the panel share the capped width whatever
// their rows need. Nothing reaches beyond the app or into a sibling. Zero
// inner width expects the entire viewport within the padding.
static guint assert_crowded(int width, int x, int inner) {
    GtkWidget *window = mount_crowded(width);
    GtkWidget *outer = child(gtk_bin_get_child(GTK_BIN(window)), 1), *app = content(outer);
    GtkAdjustment *h = gtk_scrolled_window_get_hadjustment(GTK_SCROLLED_WINDOW(outer));
    g_assert_cmpfloat(gtk_adjustment_get_upper(h), ==, gtk_adjustment_get_page_size(h));
    GtkAllocation a, previous = {0};
    gtk_widget_get_allocation(app, &a);
    g_assert_cmpint(a.x, ==, 0);
    g_assert_cmpint(a.width, ==, gtk_widget_get_allocated_width(gtk_bin_get_child(GTK_BIN(outer))));
    if (inner)
        g_assert_cmpint(a.width, ==, width);
    else
        inner = a.width - 32;
    for (guint i = 0; i < 3; i++) {
        GtkAllocation g;
        gtk_widget_get_allocation(child(app, i), &g);
        g_assert_cmpint(g.x, ==, x);
        g_assert_cmpint(g.width, ==, inner);
        if (i) g_assert_cmpint(g.y, ==, previous.y + previous.height + 8);
        previous = g;
    }
    GtkWidget *row = child(child(app, row_in_panel ? 2 : 1), 0);
    g_assert_cmpint(gtk_widget_get_allocated_width(row), ==, inner);
    guint lines = assert_links(child(app, 0)) + assert_links(row);
    // A field whose own minimum exceeds the maximum still keeps to it, and
    // asks for no more so that its height is measured at that width.
    if (keyed) {
        GtkWidget *field = child(child(app, 1), 2);
        int own, least;
        GTK_WIDGET_CLASS(g_type_class_peek(GTK_TYPE_ENTRY))->get_preferred_width(child(field, 1), &own, NULL);
        gtk_widget_get_preferred_width(field, &least, NULL);
        g_assert_cmpint(own, >, inner);
        g_assert_cmpint(least, <=, inner);
        g_assert_cmpint(gtk_widget_get_allocated_width(field), ==, inner);
    }
    gtk_widget_destroy(window);
    pump();
    return lines;
}

static void test_crowded_rows(void) {
    crowding = TRUE;
    enabled = FALSE;
    limit = 1080;
    nav_links = 14;
    row_links = 6;
    g_assert_cmpuint(assert_crowded(1440, 180, 1080), ==, 3);
    // A custom row in the page, then in the panel, needs more than the maximum.
    limit = 560;
    nav_links = 3;
    row_links = 8;
    g_assert_cmpuint(assert_crowded(1440, 440, 560), >, 2);
    g_assert_cmpuint(assert_crowded(1441, 440, 560), >, 2);
    g_assert_cmpuint(assert_crowded(400, 16, 368), >, 2);
    // Labels longer than a line wrap within their links.
    g_assert_cmpuint(assert_crowded(100, 16, 0), >, 2);
    row_in_panel = TRUE;
    g_assert_cmpuint(assert_crowded(1440, 440, 560), >, 2);
    // Links that fit keep one line without reserved space.
    row_links = 3;
    g_assert_cmpuint(assert_crowded(1440, 440, 560), ==, 2);
    row_in_panel = FALSE;
    limit = 120;
    nav_links = row_links = 1;
    keyed = TRUE;
    g_assert_cmpuint(assert_crowded(1440, 660, 120), ==, 2);
    // Narrower, it fits the visible width within the padding instead.
    nav_links = row_links = 2;
    g_assert_cmpuint(assert_crowded(152, 16, 120), >, 2);
    g_assert_cmpuint(assert_crowded(100, 16, 68), >, 2);
    keyed = FALSE;

    // Activation reprojects onto the same navigation, which stays wrapped.
    limit = 1080;
    nav_links = 14;
    GtkWidget *window = mount_crowded(1440);
    GtkWidget *app = content(child(gtk_bin_get_child(GTK_BIN(window)), 1));
    GtkWidget *nav = child(app, 0), *last = child(nav, 13);
    // Links stay direct children of their row, inside the page scroller only.
    g_assert_true(gtk_widget_get_ancestor(last, GTK_TYPE_SCROLLED_WINDOW) ==
                  child(gtk_bin_get_child(GTK_BIN(window)), 1));
    gtk_widget_grab_focus(last);
    guint before = activations;
    gtk_button_clicked(GTK_BUTTON(last));
    pump();
    g_assert_cmpuint(activations, ==, before + 1);
    g_assert_true(child(app, 0) == nav && child(nav, 13) == last);
    g_assert_true(gtk_window_get_focus(GTK_WINDOW(window)) == last);
    g_assert_cmpuint(assert_links(nav), >, 1);
    gtk_widget_destroy(window);
    pump();

    // Without a maximum, the links keep widening the content as before.
    limit = 0;
    window = mount_crowded(1440);
    app = content(child(gtk_bin_get_child(GTK_BIN(window)), 1));
    g_assert_true(G_OBJECT_TYPE(child(app, 0)) == GTK_TYPE_BOX);
    GtkWidget *row = child(child(app, 1), 0);
    g_assert_true(G_OBJECT_TYPE(row) == GTK_TYPE_BOX);
    g_assert_cmpint(gtk_widget_get_allocated_width(row), ==, 1408);
    gtk_widget_destroy(window);
    pump();
    // And a field's minimum still scrolls a narrow viewport.
    keyed = TRUE;
    nav_links = row_links = 1;
    window = mount_crowded(100);
    GtkWidget *outer = child(gtk_bin_get_child(GTK_BIN(window)), 1);
    GtkWidget *field = child(child(content(outer), 1), 2);
    int least;
    gtk_widget_get_preferred_width(field, &least, NULL);
    g_assert_cmpint(gtk_widget_get_allocated_width(content(outer)), ==, least + 32);
    GtkAdjustment *h = gtk_scrolled_window_get_hadjustment(GTK_SCROLLED_WINDOW(outer));
    g_assert_cmpfloat(gtk_adjustment_get_upper(h), ==, least + 32);
    g_assert_cmpfloat(gtk_adjustment_get_page_size(h), ==, 100);
    gtk_widget_destroy(window);
    pump();
    keyed = FALSE;
    crowding = FALSE;
}

static guint allocations;
static void allocated(GtkWidget *widget, GtkAllocation *allocation, gpointer data) {
    (void)widget;
    (void)allocation;
    (void)data;
    allocations++;
}

// Every shown native scrollbar has its minimum, and nothing lays out below
// the bottom of the app.
static void assert_fitted(GtkWidget *widget, gpointer bottom) {
    if (!gtk_widget_get_visible(widget)) return;
    GtkAllocation a;
    gtk_widget_get_allocation(widget, &a);
    if (GTK_IS_SCROLLBAR(widget)) {
        int width, height;
        gtk_widget_get_preferred_width(widget, &width, NULL);
        gtk_widget_get_preferred_height(widget, &height, NULL);
        if (gtk_widget_get_child_visible(widget)) {
            g_assert_cmpint(a.width, >=, width);
            g_assert_cmpint(a.height, >=, height);
        }
        return;
    }
    g_assert_cmpint(a.y + a.height, <=, GPOINTER_TO_INT(bottom));
    if (GTK_IS_SCROLLED_WINDOW(widget)) {
        GtkScrolledWindow *scroll = GTK_SCROLLED_WINDOW(widget);
        assert_fitted(gtk_scrolled_window_get_hscrollbar(scroll), bottom);
        assert_fitted(gtk_scrolled_window_get_vscrollbar(scroll), bottom);
    } else if (GTK_IS_CONTAINER(widget) && !GTK_IS_BUTTON(widget)) {
        gtk_container_forall(GTK_CONTAINER(widget), assert_fitted, bottom);
    }
}

// The narrowest that an editor can wrap its text in its own font, with the
// pixel GtkTextView keeps for its caret and the editor's padding and border.
static int narrowest(GtkWidget *editor) {
    GtkTextIter start, end;
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    char *text = gtk_text_buffer_get_text(buffer, &start, &end, FALSE);
    PangoLayout *layout = gtk_widget_create_pango_layout(editor, text);
    pango_layout_set_wrap(layout, PANGO_WRAP_WORD_CHAR);
    pango_layout_set_width(layout, PANGO_SCALE);
    int width;
    pango_layout_get_pixel_size(layout, &width, NULL);
    g_object_unref(layout);
    g_free(text);
    GtkStyleContext *style = gtk_widget_get_style_context(editor);
    GtkBorder padding, border;
    gtk_style_context_get_padding(style, gtk_style_context_get_state(style), &padding);
    gtk_style_context_get_border(style, gtk_style_context_get_state(style), &border);
    return width + 1 + padding.left + padding.right + border.left + border.right;
}

// A capped page narrower than its editors' last layout, with one beside a
// link in a wrapped row. Each editor wraps within its width and lays out
// only once, its text intact, and the page follows the keyboard to it.
static void assert_editors(GtkWidget *window, int width) {
    resize(window, width);
    resize(window, width);
    GtkWidget *outer = child(gtk_bin_get_child(GTK_BIN(window)), 1), *app = content(outer);
    GtkWidget *page = child(app, 1);
    GtkWidget *editors[] = { gtk_bin_get_child(GTK_BIN(child(child(page, 2), 1))),
                             gtk_bin_get_child(GTK_BIN(child(child(child(page, 3), 0), 1))) };
    GtkAdjustment *h = gtk_scrolled_window_get_hadjustment(GTK_SCROLLED_WINDOW(outer));
    g_assert_cmpfloat(gtk_adjustment_get_upper(h), ==, gtk_adjustment_get_page_size(h));
    gtk_container_forall(GTK_CONTAINER(app), assert_fitted,
                         GINT_TO_POINTER(gtk_widget_get_allocated_height(app)));
    // Each editor wraps within its width, or as narrowly as it can, and the
    // note onto more lines than its pane shows.
    for (guint i = 0; i < 2; i++) {
        GtkAdjustment *wrap = gtk_scrollable_get_hadjustment(GTK_SCROLLABLE(editors[i]));
        g_assert_cmpfloat(gtk_adjustment_get_upper(wrap), <=,
                          MAX(gtk_adjustment_get_page_size(wrap), narrowest(editors[i])));
    }
    GtkAdjustment *lines = gtk_scrollable_get_vadjustment(GTK_SCROLLABLE(editors[1]));
    g_assert_cmpfloat(gtk_adjustment_get_upper(lines), >, gtk_adjustment_get_page_size(lines));
    allocations = 0;
    for (guint i = 0; i < 2; i++)
        g_signal_connect(gtk_widget_get_parent(editors[i]), "size-allocate", G_CALLBACK(allocated), NULL);
    resize(window, width);
    g_assert_cmpuint(allocations, ==, 0);
    GtkTextIter start, end;
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editors[1]));
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    char *text = gtk_text_buffer_get_text(buffer, &start, &end, FALSE);
    g_assert_cmpstr(text, ==, long_note);
    g_free(text);
    gtk_widget_grab_focus(editors[0]);
    gtk_widget_grab_focus(editors[1]);
    GtkAdjustment *v = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(outer));
    GtkWidget *scroll = gtk_widget_get_parent(editors[1]);
    int x, y;
    gtk_widget_translate_coordinates(scroll, app, 0, 0, &x, &y);
    g_assert_cmpfloat(y, >=, gtk_adjustment_get_value(v));
    g_assert_cmpfloat(y + gtk_widget_get_allocated_height(scroll), <=,
                      gtk_adjustment_get_value(v) + gtk_adjustment_get_page_size(v));
    for (guint i = 0; i < 2; i++)
        g_signal_handlers_disconnect_by_func(gtk_widget_get_parent(editors[i]), allocated, NULL);
}

static void test_narrow_editors(void) {
    crowding = noted = TRUE;
    enabled = FALSE;
    limit = 120;
    // A long navigation pushes the editors below the fold when narrow.
    nav_links = 14;
    row_links = 1;
    GtkWidget *window = mount_crowded(720);
    assert_editors(window, 720);
    assert_editors(window, 100);
    assert_editors(window, 60);
    assert_editors(window, 720);
    gtk_widget_destroy(window);
    pump();
    // Without a maximum, focus leaves the page where it is.
    limit = 0;
    window = mount_crowded(720);
    GtkWidget *app = content(child(gtk_bin_get_child(GTK_BIN(window)), 1));
    g_assert_null(gtk_container_get_focus_vadjustment(GTK_CONTAINER(app)));
    gtk_widget_destroy(window);
    pump();
    noted = crowding = FALSE;
}

// Counts the display lines of an editor's text.
static int display_lines(GtkWidget *editor) {
    GtkTextIter it;
    gtk_text_buffer_get_start_iter(gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor)), &it);
    int lines = 1;
    while (gtk_text_view_forward_display_line(GTK_TEXT_VIEW(editor), &it)) lines++;
    return lines;
}

// A field takes the width its line leaves, beside the link or alone on a
// wrapped line, and shares a line only with room for twenty average
// characters. Links only keep their natural widths and gap. Returns the
// field's allocation.
static GtkAllocation assert_filled(GtkWidget *window, int width, gboolean rtl) {
    resize(window, width);
    GtkWidget *app = content(child(gtk_bin_get_child(GTK_BIN(window)), 1));
    GtkWidget *row = child(app, 0), *field = child(row, 0), *link = child(row, 1);
    GtkWidget *editor = gtk_bin_get_child(GTK_BIN(child(field, 1)));
    int inner = MIN(width - 32, 360), basis, natural;
    GtkAllocation r, f, l;
    gtk_widget_get_allocation(row, &r);
    gtk_widget_get_allocation(field, &f);
    gtk_widget_get_allocation(link, &l);
    g_assert_cmpint(r.width, ==, inner);
    gtk_widget_get_preferred_width(row, NULL, &basis);
    gtk_widget_get_preferred_width(link, NULL, &natural);
    GdkRectangle visible;
    gtk_text_view_get_visible_rect(GTK_TEXT_VIEW(editor), &visible);
    if (basis <= inner) {
        PangoFontMetrics *metrics = pango_context_get_metrics(gtk_widget_get_pango_context(editor), NULL, NULL);
        g_assert_cmpint(visible.width, >=, PANGO_PIXELS(20 * pango_font_metrics_get_approximate_char_width(metrics)));
        pango_font_metrics_unref(metrics);
        g_assert_cmpint(l.width, ==, natural);
        g_assert_cmpint(f.width, ==, inner - 10 - natural);
        g_assert_cmpint(f.y, ==, l.y);
        g_assert_cmpint(rtl ? l.x : f.x, ==, r.x);
        g_assert_cmpint(rtl ? f.x + f.width : l.x + l.width, ==, r.x + r.width);
    } else {
        g_assert_cmpint(f.width, ==, inner);
        g_assert_cmpint(f.x, ==, r.x);
        g_assert_cmpint(l.y, ==, f.y + f.height + 10);
    }
    // The text wraps only where the editor is narrower than its value.
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor)), &start, &end);
    char *value = gtk_text_iter_get_text(&start, &end);
    PangoLayout *note = gtk_widget_create_pango_layout(editor, value);
    g_free(value);
    int text;
    pango_layout_get_pixel_size(note, &text, NULL);
    g_object_unref(note);
    if (visible.width >= text) g_assert_cmpint(display_lines(editor), ==, 1);
    else g_assert_cmpint(display_lines(editor), >, 1);
    GtkWidget *links = child(app, 1), *first = child(links, 0), *second = child(links, 1);
    GtkAllocation a, b;
    gtk_widget_get_allocation(links, &r);
    gtk_widget_get_allocation(first, &a);
    gtk_widget_get_allocation(second, &b);
    int left, right;
    gtk_widget_get_preferred_width(first, NULL, &left);
    gtk_widget_get_preferred_width(second, NULL, &right);
    g_assert_cmpint(rtl ? r.x + r.width - a.x - a.width : a.x - r.x, ==, 0);
    if (left + 4 + right <= inner) {
        g_assert_cmpint(a.width, ==, left);
        g_assert_cmpint(b.width, ==, right);
        g_assert_cmpint(rtl ? a.x - b.x - b.width : b.x - a.x - a.width, ==, 4);
    } else {
        g_assert_cmpint(b.y, >, a.y);
    }
    return f;
}

static void test_filled_rows(void) {
    filling = journaling = TRUE; // Plain layouts, as for the journal.
    enabled = FALSE;
    limit = 360;
    for (int rtl = 0; rtl < 2; rtl++) {
        gtk_widget_set_default_direction(rtl ? GTK_TEXT_DIR_RTL : GTK_TEXT_DIR_LTR);
        GtkWidget *window = mount_crowded(720);
        GtkAllocation wide = assert_filled(window, 720, rtl);
        g_assert_cmpint(wide.width, >, 360 / 2);
        // The row needs the field's basis, whatever its value or allocation.
        GtkWidget *row = child(content(child(gtk_bin_get_child(GTK_BIN(window)), 1)), 0);
        GtkWidget *editor = gtk_bin_get_child(GTK_BIN(child(child(row, 0), 1)));
        int basis, now;
        gtk_widget_get_preferred_width(row, NULL, &basis);
        g_assert_cmpint(basis, <=, 360);
        gtk_text_buffer_set_text(gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor)), "Keep my draft. Keep my draft. Keep my draft.", -1);
        // One pixel short of sharing a line, the field has a line to itself.
        g_assert_cmpint(assert_filled(window, 32 + basis - 1, rtl).width, ==, basis - 1);
        gtk_text_buffer_set_text(gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor)), "Keep my draft.", -1);
        assert_filled(window, 32 + basis, rtl);
        assert_filled(window, 100, rtl);
        gtk_widget_get_preferred_width(row, NULL, &now);
        g_assert_cmpint(now, ==, basis);
        // Widening again restores the same line, whatever the editor last laid out.
        GtkAllocation again = assert_filled(window, 720, rtl);
        g_assert_cmpint(again.x, ==, wide.x);
        g_assert_cmpint(again.width, ==, wide.width);
        gtk_widget_destroy(window);
        pump();
    }
    gtk_widget_set_default_direction(GTK_TEXT_DIR_LTR);
    // Without a maximum, a plain box keeps the field at its own width.
    limit = 0;
    GtkWidget *window = mount_crowded(720);
    GtkWidget *row = child(content(child(gtk_bin_get_child(GTK_BIN(window)), 1)), 0);
    g_assert_true(G_OBJECT_TYPE(row) == GTK_TYPE_BOX);
    gboolean expand;
    gtk_box_query_child_packing(GTK_BOX(row), child(row, 0), &expand, NULL, NULL, NULL);
    g_assert_false(expand);
    gtk_widget_destroy(window);
    pump();
    filling = journaling = FALSE;
}

int main(int argc, char **argv) {
    // Compose sequences come from the built-in input method.
    g_setenv("GTK_IM_MODULE", "gtk-im-context-simple", TRUE);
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
    GtkWidget *summary = child(content(right), 0);
    check_disclosure(summary, "Update", 0);
    int observed = -1;
    g_signal_connect(gtk_widget_get_accessible(summary), "state-change::expanded",
                     G_CALLBACK(expanded_changed), &observed);
    gtk_button_clicked(GTK_BUTTON(summary));
    g_assert_cmpint(observed, ==, 1);
    g_assert_true(summary == child(content(right), 0));
    check_disclosure(summary, "Update", 1);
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
    gtk_button_clicked(GTK_BUTTON(summary));
    g_assert_cmpint(observed, ==, 0);
    check_disclosure(summary, "Update", 0);
    resize(window, 599);
    g_assert_cmpfloat(gtk_adjustment_get_value(page), ==, 300);
    resize(window, 600);
    g_assert_cmpint(gtk_widget_get_allocated_width(right), ==, 190);
    g_assert_cmpint(gtk_widget_get_allocated_height(row), ==, 400);
    gtk_widget_destroy(window);
    test_commands();
    test_composition();
    test_capacity();
    test_selection_capacity();
    test_navigation_width();
    test_max_width();
    test_crowded_rows();
    test_narrow_editors();
    test_filled_rows();
    return 0;
}
