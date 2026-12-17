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
static void burin_gtk_free_key(gpointer data) {
    BurinElement *key = data;
    g_free((gpointer)key->text);
    g_free((gpointer)key->value);
    g_free(key);
}

static void burin_gtk_remember(GtkWidget *widget, const BurinElement *e) {
    BurinElement *key = g_new(BurinElement, 1);
    *key = *e;
    key->text = g_strdup(e->text);
    key->value = e->role == BURIN_TEXTAREA ? NULL : g_strdup(e->value);
    g_object_set_data_full(G_OBJECT(widget), "burin-key", key, burin_gtk_free_key);
}

static gboolean burin_gtk_matches(GtkWidget *widget, const BurinElement *e) {
    if (!widget) return FALSE;
    const BurinElement *key = g_object_get_data(G_OBJECT(widget), "burin-key");
    if (!key || key->role != e->role || key->id != e->id ||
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

static GtkWidget *burin_gtk_element(GtkWidget *root, GtkWidget *old, const BurinElement **cursor,
                                    const BurinElement *end) {
    const BurinElement *e = (*cursor)++;
    gboolean reuse = burin_gtk_matches(old, e);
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
        widget = reuse ? old : gtk_box_new(row ? GTK_ORIENTATION_HORIZONTAL : GTK_ORIENTATION_VERTICAL, e->gap);
        GList *children = reuse ? gtk_container_get_children(GTK_CONTAINER(widget)) : NULL;
        GList *slot = children;
        int index = 0;
        while (*cursor < end && (*cursor)->role != BURIN_END) {
            GtkWidget *prior = slot ? slot->data : NULL;
            GtkWidget *child = burin_gtk_element(root, prior, cursor, end);
            if (!child) {
                g_list_free(children);
                if (!reuse) g_object_unref(g_object_ref_sink(widget));
                return NULL;
            }
            if (child != prior) {
                if (prior) gtk_widget_destroy(prior);
                if (row)
                    gtk_widget_set_valign(child, align);
                else if (e->align)
                    gtk_widget_set_halign(child, align);
                gtk_box_pack_start(GTK_BOX(widget), child, FALSE, TRUE, 0);
                if (slot) gtk_box_reorder_child(GTK_BOX(widget), child, index);
            }
            if (slot) slot = slot->next;
            index++;
        }
        for (; slot; slot = slot->next) gtk_widget_destroy(slot->data);
        g_list_free(children);
        if (*cursor == end || (*cursor)->role != BURIN_END) {
            if (!reuse) g_object_unref(g_object_ref_sink(widget));
            return NULL;
        }
        (*cursor)++;
        break;
    }
    case BURIN_TEXTAREA:
        if (reuse) return old;
        widget = burin_gtk_field(root, e);
        burin_gtk_remember(widget, e);
        return widget;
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
    burin_gtk_remember(widget, e);
    burin_gtk_style(widget, e);
    return widget;
}

static void burin_gtk_render(BurinGtkView *view) {
    GtkWidget *old = gtk_bin_get_child(GTK_BIN(view->viewport));
    uint32_t count = 0;
    const BurinElement *cursor = burin_ui_elements(&count);
    GtkWidget *root = gtk_widget_get_parent(view->scroll);
    if (cursor && count && cursor->role == BURIN_APP) {
        const BurinElement *end = cursor + count;
        GtkWidget *app = burin_gtk_element(root, old, &cursor, end);
        if (app && cursor == end) {
            if (app != old) {
                if (old) gtk_widget_destroy(old);
                gtk_container_add(GTK_CONTAINER(view->viewport), app);
            }
            gtk_widget_show_all(view->scroll);
            gtk_adjustment_set_value(gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(view->scroll)), 0);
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
