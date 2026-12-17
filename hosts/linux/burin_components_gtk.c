// Optional GTK3 adapter. All model calls and widget updates run on the UI thread.
#include <gtk/gtk.h>
#include <string.h>
#include "burin_components.h"

typedef struct {
    GtkWidget *message;
    GtkWidget *scroll;
    GtkWidget *viewport;
    void (*effect)(int, const char *, const char *);
    guint rejected;
} BurinGtkView;

static void burin_gtk_render(BurinGtkView *view);

static void burin_gtk_message(BurinGtkView *view, const char *message) {
    gtk_label_set_text(GTK_LABEL(view->message), message ? message : "");
    gtk_widget_set_visible(view->message, message != NULL);
}

static void burin_gtk_color(GString *css, uint32_t rgba) {
    char alpha[G_ASCII_DTOSTR_BUF_SIZE];
    g_ascii_dtostr(alpha, sizeof alpha, (rgba & 255) / 255.0);
    g_string_append_printf(css, "rgba(%u,%u,%u,%s);", rgba >> 24,
                           (rgba >> 16) & 255, (rgba >> 8) & 255, alpha);
}

// Scope styles to this widget so two instances never share theme overrides.
static void burin_gtk_style(GtkWidget *widget, const BurinElement *e) {
    GString *css = g_string_new("* { background-image: none; color: ");
    burin_gtk_color(css, e->foreground);
    g_string_append(css, "background-color: ");
    burin_gtk_color(css, e->background);
    g_string_append_printf(css, "padding: %upx; border-radius: %upx; border: %upx solid ",
                           e->padding, e->radius, e->border_width);
    burin_gtk_color(css, e->border);
    if (e->font_size)
        g_string_append_printf(css, "font-size: %upx;", e->font_size);
    // GTK3 CSS accepts numeric weights in steps of 100.
    if (e->weight)
        g_string_append_printf(css, "font-weight: %d;", CLAMP((e->weight + 50) / 100, 1, 9) * 100);
    g_string_append(css, "}");
    GtkCssProvider *provider = gtk_css_provider_new();
    gtk_css_provider_load_from_data(provider, css->str, -1, NULL);
    gtk_style_context_add_provider(gtk_widget_get_style_context(widget),
                                   GTK_STYLE_PROVIDER(provider),
                                   GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    g_object_unref(provider);
    g_string_free(css, TRUE);
    if (e->min_height)
        gtk_widget_set_size_request(widget, -1, e->min_height);
}

static void burin_gtk_record(GObject *buffer, GtkWidget *root, const char *text) {
    BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
    guint id = GPOINTER_TO_UINT(g_object_get_data(buffer, "burin-id"));
    gsize len = strlen(text);
    gboolean rejected = len > G_MAXUINT32 || !burin_ui_edit(id, text, (uint32_t)len);
    // Keep rejected text editable, but never submit an older accepted value.
    gboolean previous = g_object_get_data(buffer, "burin-rejected") != NULL;
    if (previous != rejected) {
        if (rejected)
            view->rejected++;
        else
            view->rejected--;
        g_object_set_data(buffer, "burin-rejected", GINT_TO_POINTER(rejected));
    }
    burin_gtk_message(view, view->rejected ? "Could not save the edit. Shorten the text and try again." : NULL);
}

static void burin_gtk_changed(GtkTextBuffer *buffer, GtkWidget *root) {
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    char *text = gtk_text_buffer_get_text(buffer, &start, &end, TRUE);
    burin_gtk_record(G_OBJECT(buffer), root, text);
    g_free(text);
}

static void burin_gtk_password_changed(GtkEntry *entry, GtkWidget *root) {
    if (gtk_widget_is_ancestor(GTK_WIDGET(entry), root))
        burin_gtk_record(G_OBJECT(entry), root, gtk_entry_get_text(entry));
}

static void burin_gtk_clicked(GtkButton *button, GtkWidget *root) {
    BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
    if (view->rejected || !gtk_widget_is_ancestor(GTK_WIDGET(button), root))
        return;
    guint id = GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(button), "burin-id"));
    int action = burin_ui_activate(id);
    burin_gtk_message(view, NULL);
    switch (action) {
    case 0:
        break;
    case 1:
        burin_gtk_render(view);
        break;
    case 2:
    case 3:
        if (view->effect)
            view->effect(action, burin_ui_path(), action == 3 ? burin_ui_body() : NULL);
        break;
    case -2:
        burin_gtk_message(view, "Complete the required fields.");
        break;
    case -3:
        burin_gtk_message(view, "The content is too large.");
        break;
    default:
        burin_gtk_message(view, "This action is unavailable.");
    }
}

static GtkJustification burin_gtk_justification(guint align) {
    return align == 2 ? GTK_JUSTIFY_RIGHT :
           align == 1 ? GTK_JUSTIFY_CENTER : GTK_JUSTIFY_LEFT;
}

static GtkWidget *burin_gtk_label(const char *text, guint align) {
    GtkWidget *label = gtk_label_new(text);
    gtk_label_set_line_wrap(GTK_LABEL(label), TRUE);
    gtk_label_set_line_wrap_mode(GTK_LABEL(label), PANGO_WRAP_WORD_CHAR);
    gtk_label_set_xalign(GTK_LABEL(label), align == 2 ? 1 : align == 1 ? 0.5 : 0);
    gtk_label_set_justify(GTK_LABEL(label), burin_gtk_justification(align));
    return label;
}

// A retained text buffer can outlive its editor. Retire its edit connection
// on destruction, even if a queued input event still holds the buffer.
static void burin_gtk_retire(GtkWidget *editor, GtkWidget *root) {
    GObject *record;
    if (GTK_IS_ENTRY(editor)) {
        record = G_OBJECT(editor);
        g_signal_handlers_disconnect_by_func(editor, burin_gtk_password_changed, root);
    } else {
        GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
        record = G_OBJECT(buffer);
        g_signal_handlers_disconnect_by_func(buffer, burin_gtk_changed, root);
    }
    if (g_object_get_data(record, "burin-rejected")) {
        BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
        g_object_set_data(record, "burin-rejected", NULL);
        if (view && view->rejected) view->rejected--;
    }
}

static GtkWidget *burin_gtk_field(GtkWidget *root, const BurinElement *e) {
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, e->gap);
    GtkWidget *label = burin_gtk_label(e->text, e->align);
    if (burin_ui_password(e->id)) {
        GtkWidget *entry = gtk_entry_new();
        gtk_entry_set_visibility(GTK_ENTRY(entry), FALSE);
        gtk_entry_set_input_purpose(GTK_ENTRY(entry), GTK_INPUT_PURPOSE_PASSWORD);
        gtk_entry_set_alignment(GTK_ENTRY(entry), e->align == 1 ? 0.5f : e->align == 2 ? 1.f : 0.f);
        gtk_entry_set_text(GTK_ENTRY(entry), e->value ? e->value : "");
        gtk_label_set_mnemonic_widget(GTK_LABEL(label), entry);
        gtk_box_pack_start(GTK_BOX(box), label, FALSE, TRUE, 0);
        gtk_box_pack_start(GTK_BOX(box), entry, TRUE, TRUE, 0);
        burin_gtk_style(entry, e);
        g_object_set_data(G_OBJECT(entry), "burin-id", GUINT_TO_POINTER(e->id));
        g_signal_connect_object(entry, "changed", G_CALLBACK(burin_gtk_password_changed), root, 0);
        g_signal_connect_object(entry, "destroy", G_CALLBACK(burin_gtk_retire), root, 0);
        g_object_set_data(G_OBJECT(box), "burin-password", entry);
        return box;
    }
    GtkWidget *scroll = gtk_scrolled_window_new(NULL, NULL);
    GtkWidget *editor = gtk_text_view_new();
    gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(editor), GTK_WRAP_WORD_CHAR);
    gtk_text_view_set_justification(GTK_TEXT_VIEW(editor), burin_gtk_justification(e->align));
    gtk_text_view_set_accepts_tab(GTK_TEXT_VIEW(editor), FALSE);
    gtk_label_set_mnemonic_widget(GTK_LABEL(label), editor);
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_container_add(GTK_CONTAINER(scroll), editor);
    gtk_box_pack_start(GTK_BOX(box), label, FALSE, TRUE, 0);
    gtk_box_pack_start(GTK_BOX(box), scroll, TRUE, TRUE, 0);
    burin_gtk_style(editor, e);
    gtk_scrolled_window_set_min_content_height(GTK_SCROLLED_WINDOW(scroll), e->min_height);

    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
    gtk_text_buffer_set_text(buffer, e->value ? e->value : "", -1);
    g_object_set_data(G_OBJECT(buffer), "burin-id", GUINT_TO_POINTER(e->id));
    g_signal_connect_object(buffer, "changed", G_CALLBACK(burin_gtk_changed), root, 0);
    g_signal_connect_object(editor, "destroy", G_CALLBACK(burin_gtk_retire), root, 0);
    g_object_set_data(G_OBJECT(box), "burin-buffer", buffer);
    return box;
}

// ABI strings expire on the next projection. Own the comparison keys and
// compare editable values against the live buffer, never the initial draft.
typedef struct {
    BurinElement element;
    BurinLayout layout;
} BurinKey;

static void burin_gtk_free_key(gpointer data) {
    BurinKey *key = data;
    g_free((gpointer)key->element.text);
    g_free((gpointer)key->element.value);
    g_free(key);
}

static void burin_gtk_remember(GtkWidget *widget, const BurinElement *e, BurinLayout layout) {
    BurinKey *record = g_new(BurinKey, 1);
    record->layout = layout;
    BurinElement *key = &record->element;
    *key = *e;
    key->text = g_strdup(e->text);
    key->value = e->role == BURIN_TEXTAREA ? NULL : g_strdup(e->value);
    g_object_set_data_full(G_OBJECT(widget), "burin-key", record, burin_gtk_free_key);
}

static gboolean burin_gtk_matches(GtkWidget *widget, const BurinElement *e) {
    if (!widget) return FALSE;
    const BurinKey *record = g_object_get_data(G_OBJECT(widget), "burin-key");
    const BurinElement *key = &record->element;
    if (key->role != e->role || key->id != e->id ||
        g_strcmp0(key->text, e->text) || key->foreground != e->foreground ||
        key->background != e->background || key->border != e->border ||
        key->font_size != e->font_size || key->weight != e->weight ||
        key->padding != e->padding || key->gap != e->gap || key->radius != e->radius ||
        key->border_width != e->border_width || key->min_height != e->min_height ||
        key->align != e->align) return FALSE;
    if (e->role != BURIN_TEXTAREA)
        return !g_strcmp0(key->value, e->value);
    GtkEntry *entry = g_object_get_data(G_OBJECT(widget), "burin-password");
    if (entry)
        return burin_ui_password(e->id) && !g_strcmp0(gtk_entry_get_text(entry), e->value ? e->value : "");
    if (burin_ui_password(e->id)) return FALSE;
    GtkTextBuffer *buffer = g_object_get_data(G_OBJECT(widget), "burin-buffer");
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    char *text = gtk_text_buffer_get_text(buffer, &start, &end, TRUE);
    gboolean same = !g_strcmp0(text, e->value ? e->value : "");
    g_free(text);
    return same;
}

// GtkBox owns the ordered children. Arranged groups replace its requisition,
// allocation and painting so GTK's equal expansion never redistributes tracks.
typedef struct {
    GtkBox parent;
    BurinLayout layout;
    int inset, gap, viewport_width, viewport_height;
    gboolean row;
} BurinGroup;
typedef GtkBoxClass BurinGroupClass;
G_DEFINE_TYPE(BurinGroup, burin_group, GTK_TYPE_BOX)

static BurinLayout *burin_gtk_layout(GtkWidget *widget) {
    BurinKey *key = g_object_get_data(G_OBJECT(widget), "burin-key");
    return &key->layout;
}

// GTK ignores resize requests made during the parent's allocation.
static gboolean burin_remeasure(GtkWidget *widget, GdkFrameClock *clock, gpointer data) {
    (void)clock;
    (void)data;
    gtk_widget_queue_resize(widget);
    return G_SOURCE_REMOVE;
}

static void burin_gtk_resize(GtkWidget *viewport, GtkAllocation *a, BurinGroup *group) {
    (void)viewport;
    if (group->viewport_width == a->width && group->viewport_height == a->height) return;
    group->viewport_width = a->width;
    group->viewport_height = a->height;
    gtk_widget_add_tick_callback(GTK_WIDGET(group), burin_remeasure, NULL, NULL);
}

static gboolean burin_collapsed(BurinGroup *group) {
    return group->viewport_width < group->layout.collapse_below;
}

static int burin_height(BurinGroup *group) {
    if (burin_collapsed(group)) return 0;
    return group->layout.viewport ? group->viewport_height : group->layout.height;
}

static GtkSizeRequestMode burin_request_mode(GtkWidget *widget) {
    (void)widget;
    return GTK_SIZE_REQUEST_HEIGHT_FOR_WIDTH;
}

// GtkViewport also queries width-for-height, even in height-for-width mode.
static void burin_width_for_height(GtkWidget *widget, int height, int *minimum, int *natural) {
    (void)height;
    GTK_WIDGET_GET_CLASS(widget)->get_preferred_width(widget, minimum, natural);
}

// width < 0 measures preferred width. With a width, measure wrapped heights
// at the solved widths. Allocation uses exactly the same track calculation.
static int burin_tracks(BurinGroup *group, int width, GtkAllocation *allocation, gboolean minimum) {
    GList *children = gtk_container_get_children(GTK_CONTAINER(group));
    guint n = g_list_length(children);
    int border = 2 * group->inset;
    if (!n) return border;
    gboolean collapsed = burin_collapsed(group);
    gboolean row = group->row && !collapsed;
    int overhead = border + (n - 1) * group->gap;
    int inner = MAX(1, width - border);
    BurinLayout *tracks = g_new(BurinLayout, n);
    float *sizes = g_new(float, n);
    gboolean tracked = FALSE;
    guint i = 0;
    for (GList *it = children; it; it = it->next, i++) {
        GtkWidget *child = it->data;
        tracks[i] = *burin_gtk_layout(child);
        tracked |= tracks[i].tracked;
        int natural;
        if (row || width < 0)
            gtk_widget_get_preferred_width(child, NULL, &natural);
        else
            gtk_widget_get_preferred_height_for_width(child, inner, NULL, &natural);
        sizes[i] = natural;
    }
    gboolean main_axis = row || width >= 0;
    if (tracked && !collapsed && main_axis) {
        int extent = row ? width : allocation ? allocation->height : -1;
        float available = extent < 0 ? -1 : MAX(0, extent - overhead);
        if (minimum) available = 0;
        if (!burin_ui_distribute(tracks, sizes, n, available))
            g_warning("Unable to distribute Burin layout tracks");
    }
    float offset = 0;
    int cross = 0;
    i = 0;
    for (GList *it = children; it; it = it->next, i++) {
        GtkWidget *child = it->data;
        // Round boundaries, so fractional shares add up to the full extent.
        int start = (int)(offset + .5f);
        offset += sizes[i];
        int size = MAX(1, (int)(offset + .5f) - start);
        if (allocation) {
            GtkAllocation a = { allocation->x + group->inset, allocation->y + group->inset,
                                inner, MAX(1, allocation->height - border) };
            if (row) {
                a.x += start;
                a.width = size;
                int height = tracks[i].viewport ? group->viewport_height : tracks[i].height;
                if (height && group->viewport_width >= tracks[i].collapse_below)
                    a.height = height;
            } else {
                a.y += start;
                a.height = size;
            }
            gtk_widget_size_allocate(child, &a);
        } else if (row && width >= 0) {
            int height;
            gtk_widget_get_preferred_height_for_width(child, size, NULL, &height);
            cross = MAX(cross, height);
        } else if (!row && width < 0) {
            cross = MAX(cross, size);
        }
        offset += group->gap;
    }
    g_free(sizes);
    g_free(tracks);
    g_list_free(children);
    gboolean measuring_main = row ? width < 0 : width >= 0;
    return border + (measuring_main ? (int)(offset + .5f) - group->gap : cross);
}

static void burin_group_width(GtkWidget *widget, int *minimum, int *natural) {
    BurinGroup *group = (BurinGroup *)widget;
    *minimum = 1;
    // Preserve overflow from fixed and minimum tracks inside a row scroller.
    if (group->layout.scroll && group->row && !burin_collapsed(group))
        *minimum = burin_tracks(group, -1, NULL, TRUE);
    *natural = burin_tracks(group, -1, NULL, FALSE);
    *natural = MAX(*minimum, *natural);
}

static void burin_group_height_for_width(GtkWidget *widget, int width, int *minimum, int *natural) {
    BurinGroup *group = (BurinGroup *)widget;
    // The viewport needs the entire document height, even for a bounded pane.
    int height = group->layout.scroll ? 0 : burin_height(group);
    *minimum = *natural = height ? height : burin_tracks(group, width, NULL, FALSE);
    if (group->layout.scroll && !group->row && !burin_collapsed(group)) {
        *minimum = burin_tracks(group, width, NULL, TRUE);
        *natural = MAX(*minimum, *natural);
    }
}

static void burin_group_height(GtkWidget *widget, int *minimum, int *natural) {
    int width;
    burin_group_width(widget, minimum, &width);
    burin_group_height_for_width(widget, width, minimum, natural);
}

static void burin_group_allocate(GtkWidget *widget, GtkAllocation *allocation) {
    gtk_widget_set_allocation(widget, allocation);
    burin_tracks((BurinGroup *)widget, allocation->width, allocation, FALSE);
    gtk_widget_set_clip(widget, allocation);
}

static gboolean burin_group_draw(GtkWidget *widget, cairo_t *cr) {
    GtkStyleContext *style = gtk_widget_get_style_context(widget);
    int width = gtk_widget_get_allocated_width(widget);
    int height = gtk_widget_get_allocated_height(widget);
    gtk_render_background(style, cr, 0, 0, width, height);
    gtk_render_frame(style, cr, 0, 0, width, height);
    GList *children = gtk_container_get_children(GTK_CONTAINER(widget));
    for (GList *it = children; it; it = it->next)
        gtk_container_propagate_draw(GTK_CONTAINER(widget), it->data, cr);
    g_list_free(children);
    return FALSE;
}

static void burin_group_init(BurinGroup *group) {
    group->viewport_width = group->viewport_height = 1;
}

static void burin_group_class_init(BurinGroupClass *klass) {
    GtkWidgetClass *widget = GTK_WIDGET_CLASS(klass);
    widget->get_request_mode = burin_request_mode;
    widget->get_preferred_width_for_height = burin_width_for_height;
    widget->get_preferred_width = burin_group_width;
    widget->get_preferred_height = burin_group_height;
    widget->get_preferred_height_for_width = burin_group_height_for_width;
    widget->get_preferred_height_and_baseline_for_width = NULL;
    widget->size_allocate = burin_group_allocate;
    widget->draw = burin_group_draw;
}

// A pane's outer request is independent of its scrolling content. Without
// a constraint (including after collapse), let it grow to its natural height.
typedef GtkScrolledWindow BurinPane;
typedef GtkScrolledWindowClass BurinPaneClass;
G_DEFINE_TYPE(BurinPane, burin_pane, GTK_TYPE_SCROLLED_WINDOW)

static GtkWidget *burin_pane_content(GtkWidget *pane) {
    return gtk_bin_get_child(GTK_BIN(gtk_bin_get_child(GTK_BIN(pane))));
}

static void burin_pane_width(GtkWidget *pane, int *minimum, int *natural) {
    gtk_widget_get_preferred_width(burin_pane_content(pane), NULL, natural);
    *minimum = 1;
    *natural = MAX(1, *natural);
}

static void burin_pane_measure(GtkWidget *pane, int width, int *minimum, int *natural) {
    GtkWidget *content = burin_pane_content(pane);
    int height = burin_height((BurinGroup *)content);
    if (height)
        *minimum = *natural = height;
    else if (width < 0)
        gtk_widget_get_preferred_height(content, minimum, natural);
    else
        gtk_widget_get_preferred_height_for_width(content, width, minimum, natural);
}

static void burin_pane_height(GtkWidget *pane, int *minimum, int *natural) {
    burin_pane_measure(pane, -1, minimum, natural);
}

// A track (including the initial allocation before the window is mapped)
// can be smaller than a native scrollbar's minimum. Keep the adjustments
// scrollable without allocating a trough that cannot fit. Re-enable the
// native bars as soon as the theme's requisitions fit again.
static void burin_pane_allocate(GtkWidget *widget, GtkAllocation *allocation) {
    GtkScrolledWindow *pane = GTK_SCROLLED_WINDOW(widget);
    GtkRequisition h, v;
    gtk_widget_get_preferred_size(gtk_scrolled_window_get_hscrollbar(pane), &h, NULL);
    gtk_widget_get_preferred_size(gtk_scrolled_window_get_vscrollbar(pane), &v, NULL);
    int spacing = 0;
    gtk_widget_style_get(widget, "scrollbar-spacing", &spacing, NULL);
    gboolean horizontal = allocation->width >= h.width + v.width + spacing &&
                          allocation->height > h.height + spacing;
    gboolean vertical = allocation->height >= v.height + h.height + spacing &&
                        allocation->width > v.width + spacing;
    gtk_scrolled_window_set_policy(pane, horizontal ? GTK_POLICY_AUTOMATIC : GTK_POLICY_EXTERNAL,
                                  vertical ? GTK_POLICY_AUTOMATIC : GTK_POLICY_EXTERNAL);
    GTK_WIDGET_CLASS(burin_pane_parent_class)->size_allocate(widget, allocation);
}

static void burin_pane_init(BurinPane *pane) {
    gtk_scrolled_window_set_policy(pane, GTK_POLICY_AUTOMATIC, GTK_POLICY_AUTOMATIC);
}

static void burin_pane_class_init(BurinPaneClass *klass) {
    GtkWidgetClass *widget = GTK_WIDGET_CLASS(klass);
    widget->size_allocate = burin_pane_allocate;
    widget->get_request_mode = burin_request_mode;
    widget->get_preferred_width_for_height = burin_width_for_height;
    widget->get_preferred_width = burin_pane_width;
    widget->get_preferred_height = burin_pane_height;
    widget->get_preferred_height_for_width = burin_pane_measure;
    widget->get_preferred_height_and_baseline_for_width = NULL;
}

static GtkWidget *burin_gtk_element(GtkWidget *root, GtkWidget *old, const BurinElement **cursor,
                                    const BurinElement *end, const BurinLayout **layouts) {
    const BurinElement *e = (*cursor)++;
    BurinLayout layout = *layouts ? *(*layouts)++ : (BurinLayout){0};
    BurinLayout *previous = old ? burin_gtk_layout(old) : NULL;
    gboolean reuse = burin_gtk_matches(old, e) &&
        previous->arranged == layout.arranged && previous->scroll == layout.scroll &&
        previous->scroll_id == layout.scroll_id;
    if (reuse && memcmp(previous, &layout, sizeof layout)) {
        *previous = layout;
        gtk_widget_queue_resize(layout.scroll ? burin_pane_content(old) : old);
    }
    GtkWidget *widget;
    GtkAlign align = e->align == 2 ? GTK_ALIGN_END :
                     e->align == 1 ? GTK_ALIGN_CENTER : GTK_ALIGN_START;
    switch (e->role) {
    case BURIN_APP:
    case BURIN_NAV:
    case BURIN_PAGE:
    case BURIN_PANEL:
    case BURIN_COLUMN:
    case BURIN_ROW:
    case BURIN_CARD:
    case BURIN_FORM: {
        gboolean row = e->role == BURIN_ROW || e->role == BURIN_NAV;
        if (layout.arranged) {
            BurinGroup *group;
            if (reuse) {
                group = (BurinGroup *)(layout.scroll ? burin_pane_content(old) : old);
            } else {
                BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
                group = g_object_new(burin_group_get_type(), NULL);
                group->row = row;
                group->inset = e->padding + e->border_width;
                group->gap = e->gap;
                GtkAllocation allocation;
                gtk_widget_get_allocation(view->scroll, &allocation);
                // Use the outer allocation so a classic scrollbar appearing
                // after collapse cannot hold the layout below its breakpoint.
                group->viewport_width = allocation.width;
                group->viewport_height = allocation.height;
                g_signal_connect_object(view->scroll, "size-allocate",
                                        G_CALLBACK(burin_gtk_resize), group, 0);
            }
            group->layout = layout;
            widget = GTK_WIDGET(group);
        } else {
            widget = reuse ? old : gtk_box_new(row ? GTK_ORIENTATION_HORIZONTAL : GTK_ORIENTATION_VERTICAL, e->gap);
        }
        GList *children = reuse ? gtk_container_get_children(GTK_CONTAINER(widget)) : NULL;
        GList *slot = children;
        int index = 0;
        while (*cursor < end && (*cursor)->role != BURIN_END) {
            // Match keyed panes before replacing a positional sibling. Moving
            // the widget keeps its native adjustments and focused descendants.
            guint id = *layouts ? (*layouts)->scroll_id : 0;
            GList *match = slot;
            while (match && burin_gtk_layout(match->data)->scroll_id != id)
                match = match->next;
            GtkWidget *prior = match ? match->data : NULL;
            GtkWidget *child = burin_gtk_element(root, prior, cursor, end, layouts);
            if (!child) {
                g_list_free(children);
                if (!reuse) g_object_unref(g_object_ref_sink(widget));
                return NULL;
            }
            if (child != prior) {
                if (prior) gtk_widget_destroy(prior);
                if (row && !layout.arranged)
                    gtk_widget_set_valign(child, align);
                else if (e->align && !layout.arranged)
                    gtk_widget_set_halign(child, align);
                gtk_box_pack_start(GTK_BOX(widget), child, FALSE, TRUE, 0);
            }
            if (slot && (child != prior || match != slot))
                gtk_box_reorder_child(GTK_BOX(widget), child, index);
            if (match == slot && slot)
                slot = slot->next;
            else if (match)
                children = g_list_delete_link(children, match);
            index++;
        }
        for (; slot; slot = slot->next) gtk_widget_destroy(slot->data);
        g_list_free(children);
        if (*cursor == end || (*cursor)->role != BURIN_END) {
            if (!reuse) g_object_unref(g_object_ref_sink(widget));
            return NULL;
        }
        (*cursor)++;
        if (*layouts) (*layouts)++;
        break;
    }
    case BURIN_TEXTAREA:
        if (reuse) return old;
        widget = burin_gtk_field(root, e);
        break;
    case BURIN_LINK:
    case BURIN_SUBMIT:
        if (reuse) return old;
        widget = gtk_button_new_with_label(e->text);
        gtk_widget_set_halign(widget, align);
        g_object_set_data(G_OBJECT(widget), "burin-id", GUINT_TO_POINTER(e->id));
        g_signal_connect_object(widget, "clicked", G_CALLBACK(burin_gtk_clicked), root, 0);
        break;
    case BURIN_HEADING:
    case BURIN_TITLE:
    case BURIN_TEXT:
    case BURIN_CAPTION:
        if (reuse) return old;
        widget = burin_gtk_label(e->text, e->align);
        break;
    default:
        return NULL;
    }
    if (reuse) return old;
    if (e->role != BURIN_TEXTAREA) burin_gtk_style(widget, e);
    if (layout.scroll) {
        GtkWidget *pane = g_object_new(burin_pane_get_type(), NULL);
        gtk_container_add(GTK_CONTAINER(pane), widget);
        widget = pane;
    }
    burin_gtk_remember(widget, e, layout);
    return widget;
}

static void burin_gtk_render(BurinGtkView *view) {
    GtkWidget *old = gtk_bin_get_child(GTK_BIN(view->viewport));
    uint32_t count = 0;
    const BurinElement *cursor = burin_ui_elements(&count);
    GtkWidget *root = gtk_widget_get_parent(view->scroll);
    if (cursor && count && cursor->role == BURIN_APP) {
        const BurinElement *end = cursor + count;
        const BurinElement *page = cursor;
        while (page != end && page->role != BURIN_PAGE) page++;
        const char *path = page != end ? page->value : NULL;
        const BurinLayout *layouts = burin_ui_layouts();
        GtkWidget *app = burin_gtk_element(root, old, &cursor, end, &layouts);
        if (app && cursor == end) {
            if (app != old) {
                if (old) gtk_widget_destroy(old);
                gtk_container_add(GTK_CONTAINER(view->viewport), app);
            }
            // APP survives route changes. Keep a copy beyond the ABI snapshot.
            if (app != old || g_strcmp0(path, g_object_get_data(G_OBJECT(app), "burin-page-path"))) {
                g_object_set_data_full(G_OBJECT(app), "burin-page-path", g_strdup(path), g_free);
                gtk_adjustment_set_value(gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(view->scroll)), 0);
            }
            gtk_widget_show_all(view->scroll);
            return;
        }
        if (app && app != old)
            g_object_unref(g_object_ref_sink(app));
    }
    if (old) gtk_widget_destroy(old);
    burin_gtk_message(view, "Unable to display this page.");
}

GtkWidget *burin_component_view(void (*effect)(int, const char *, const char *)) {
    GtkWidget *root = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    BurinGtkView *view = g_new0(BurinGtkView, 1);
    g_object_set_data_full(G_OBJECT(root), "burin-view", view, g_free);
    view->effect = effect;
    view->message = burin_gtk_label(NULL, 0);
    gtk_widget_set_no_show_all(view->message, TRUE);
    gtk_style_context_add_class(gtk_widget_get_style_context(view->message), GTK_STYLE_CLASS_ERROR);
    view->scroll = gtk_scrolled_window_new(NULL, NULL);
    view->viewport = gtk_viewport_new(NULL, NULL);
    gtk_container_add(GTK_CONTAINER(view->scroll), view->viewport);
    gtk_box_pack_start(GTK_BOX(root), view->message, FALSE, TRUE, 0);
    gtk_box_pack_start(GTK_BOX(root), view->scroll, TRUE, TRUE, 0);
    burin_gtk_render(view);
    return root;
}
