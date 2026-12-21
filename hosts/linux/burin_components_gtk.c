// Optional GTK3 adapter. All model calls and widget updates run on the UI thread.
#include <gtk/gtk.h>
#include <gtk/gtk-a11y.h>
#include <string.h>
#include "burin_components.h"

// Mirrors the element capacity of the component ABI.
enum { BURIN_GTK_ELEMENTS = 2048 };

typedef struct {
    const BurinElement *items, *end;
    // Old element index to one-based new index, or zero for no stable ID.
    guint16 positions[BURIN_GTK_ELEMENTS];
} BurinProjection;

typedef struct {
    uint64_t owner;
    guint id, role;
} BurinIdentity;

typedef struct {
    guint ids[BURIN_GTK_ELEMENTS], element_count;
    GtkWidget *message;
    GtkWidget *scroll;
    GtkWidget *viewport;
    void (*effect)(int, const char *, const char *);
    guint rejected;
    // Refused drafts whose editors left the page's projection, by editor ID.
    GHashTable *refused;
    char *page;
    GtkWidget *root, *window, *popup, *opener;
    GtkWidget *title, *query, *body, *description, *results, *list, *toast, *notice, *announcer;
    BurinIdentity restore;
    guint mode, sequence, timer, key_snooper, announced;
    gint64 last_tick;
    // Refit: a shorter edit or selection may let the model accept the width it refused.
    gboolean syncing, projecting, refit, invalid, restore_sensitive;
    BurinIdentity lost_focus;
    GType lost_focus_type;
    // A width deferred while an editor composes, and its one-shot retry.
    int width, pending;
    guint retry;
    guint8 pressed[256];
} BurinGtkView;

static void burin_gtk_update(BurinGtkView *view, int width, gboolean force);
static GtkWidget *control(GtkWidget *widget, guint id);
static GtkWidget *burin_pane_content(GtkWidget *pane);

static void refresh_commands(BurinGtkView *v);
static void refresh_toast(BurinGtkView *v);
static void preedit(GtkWidget *, const char *, gpointer);
static void burin_gtk_settle(GtkWidget *root);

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

static void burin_gtk_font_family(GString *css, const char *family) {
    if (!family) return;
    gboolean has_content = FALSE;
    for (const unsigned char *p = (const unsigned char *)family; *p; p++) {
        if (*p > 0x20 && *p != 0x7f) {
            has_content = TRUE;
            break;
        }
    }
    if (!has_content) return;
    g_string_append(css, "font-family: \"");
    for (const unsigned char *p = (const unsigned char *)family; *p; p++) {
        if (*p < 0x20 || *p == 0x7f) continue;
        if (*p == '\\' || *p == '"') g_string_append_c(css, '\\');
        g_string_append_c(css, (char)*p);
    }
    g_string_append(css, "\";");
}

// Scope styles to this widget so two instances never share theme overrides.
static void burin_gtk_apply_css(GtkWidget *widget, GString *css) {
    g_string_append(css, "}");
    GtkCssProvider *provider = gtk_css_provider_new();
    gtk_css_provider_load_from_data(provider, css->str, -1, NULL);
    gtk_style_context_add_provider(gtk_widget_get_style_context(widget),
                                   GTK_STYLE_PROVIDER(provider),
                                   GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    g_object_unref(provider);
    g_string_free(css, TRUE);
}

static void burin_gtk_declare(GString *css, const BurinElement *e, const char *font_family) {
    g_string_append(css, "background-image: none; color: ");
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
    burin_gtk_font_family(css, font_family);
}

static void burin_gtk_style(GtkWidget *widget, const BurinElement *e, const char *font_family) {
    GString *css = g_string_new("* {");
    burin_gtk_declare(css, e, font_family);
    burin_gtk_apply_css(widget, css);
    if (e->min_height)
        gtk_widget_set_size_request(widget, -1, e->min_height);
}

static const char *burin_gtk_refusal(const BurinGtkView *view) {
    if (view->rejected) return "Could not save the edit. Shorten the text and try again.";
    if (view->refused && g_hash_table_size(view->refused))
        return "Could not save a hidden field. Show it again and shorten the text.";
    return NULL;
}

typedef struct {
    uint64_t owner;
    gboolean secure;
    char *text;
} BurinDraft;

// Clear secure text before releasing it.
static void burin_gtk_forget(gpointer data) {
    BurinDraft *draft = data;
    char *text = draft->text;
    for (volatile char *p = text; *p; ++p) *p = 0;
    g_free(text);
    g_free(draft);
}

static void burin_gtk_refit(BurinGtkView *view) {
    if (!view->width || burin_ui_viewport_width() == view->width) return;
    view->refit = TRUE;
    if (!view->pending) view->pending = view->width;
    burin_gtk_settle(view->root);
}

// The sender can outlive its enclosing element and the model it rendered.
static void burin_gtk_bind(GtkWidget *widget, const BurinElement *e) {
    g_object_set_data(G_OBJECT(widget), "burin-id", GUINT_TO_POINTER(e->id));
    g_object_set_data(G_OBJECT(widget), "burin-role", GUINT_TO_POINTER(e->role));
    uint64_t owner = e->id ? burin_ui_owner(e->id) : 0;
    if (owner) {
        uint64_t *saved = g_new(uint64_t, 1);
        *saved = owner;
        g_object_set_data_full(G_OBJECT(widget), "burin-owner", saved, g_free);
    }
}

static BurinIdentity burin_gtk_identity(GtkWidget *widget) {
    if (!widget) return (BurinIdentity){0};
    const uint64_t *owner = g_object_get_data(G_OBJECT(widget), "burin-owner");
    return (BurinIdentity){ owner ? *owner : 0,
        GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(widget), "burin-id")),
        GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(widget), "burin-role")) };
}

static gboolean burin_gtk_same(GtkWidget *widget, BurinIdentity prior) {
    BurinIdentity current = burin_gtk_identity(widget);
    return current.id == prior.id && current.owner == prior.owner && current.role == prior.role;
}

static gboolean burin_gtk_current(GtkWidget *widget, guint id) {
    BurinIdentity identity = burin_gtk_identity(widget);
    return id && identity.id == id && identity.owner == burin_ui_owner(id);
}

static void burin_gtk_record(GObject *buffer, GtkWidget *root, const char *text) {
    BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
    guint id = GPOINTER_TO_UINT(g_object_get_data(buffer, "burin-id"));
    GtkWidget *editor = GTK_IS_ENTRY(buffer) ? GTK_WIDGET(buffer) : g_object_get_data(buffer, "burin-editor");
    if (!burin_gtk_current(editor, id)) return;
    gsize len = strlen(text);
    gboolean rejected = len > G_MAXUINT32 || !burin_ui_edit(id, text, (uint32_t)len);
    // Only a shorter accepted edit can free space for a refused width.
    gsize before = GPOINTER_TO_SIZE(g_object_get_data(buffer, "burin-length"));
    if (!rejected) g_object_set_data(buffer, "burin-length", GSIZE_TO_POINTER(len));
    if (!rejected && len < before) burin_gtk_refit(view);
    // Keep rejected text editable, but never submit an older accepted value.
    gboolean previous = g_object_get_data(buffer, "burin-rejected") != NULL;
    if (previous != rejected) {
        // GtkEntry detaches its buffer before the destroy signal.
        if (GTK_IS_ENTRY(editor))
            g_object_set_data_full(buffer, "burin-refused-buffer",
                rejected ? g_object_ref(gtk_entry_get_buffer(GTK_ENTRY(editor))) : NULL, g_object_unref);
        if (rejected)
            view->rejected++;
        else
            view->rejected--;
        g_object_set_data(buffer, "burin-rejected", GINT_TO_POINTER(rejected));
    }
    burin_gtk_message(view, burin_gtk_refusal(view));
}

static void burin_gtk_changed(GtkTextBuffer *buffer, GtkWidget *root) {
    BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
    GtkWidget *editor = g_object_get_data(G_OBJECT(buffer), "burin-editor");
    if (view->projecting || view->invalid || !editor || !gtk_widget_is_ancestor(editor, view->scroll)) return;
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    char *text = gtk_text_buffer_get_text(buffer, &start, &end, TRUE);
    burin_gtk_record(G_OBJECT(buffer), root, text);
    g_free(text);
}

static void burin_gtk_password_changed(GtkEntry *entry, GtkWidget *root) {
    BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
    if (!view->projecting && !view->invalid && gtk_widget_is_ancestor(GTK_WIDGET(entry), view->scroll))
        burin_gtk_record(G_OBJECT(entry), root, gtk_entry_get_text(entry));
}

// A hidden refused draft blocks only submissions that include its editor.
static gboolean burin_gtk_withheld(BurinGtkView *view, guint id) {
    if (!view->refused) return FALSE;
    GHashTableIter it;
    gpointer editor, data;
    g_hash_table_iter_init(&it, view->refused);
    while (g_hash_table_iter_next(&it, &editor, &data)) {
        guint field = GPOINTER_TO_UINT(editor);
        BurinDraft *draft = data;
        if (field && draft->owner == burin_ui_owner(field) && burin_ui_submits_editor(id, field)) return TRUE;
    }
    return FALSE;
}

// Keep GtkButton's name, role and action. ATK clients query the state set
// independently of change notifications, including on first focus.
typedef struct {
    GtkButton parent;
    gboolean expanded;
} BurinDisclosure;
typedef GtkButtonClass BurinDisclosureClass;

typedef GtkButtonAccessible BurinDisclosureAccessible;
typedef GtkButtonAccessibleClass BurinDisclosureAccessibleClass;
G_DEFINE_TYPE(BurinDisclosureAccessible, burin_disclosure_accessible, GTK_TYPE_BUTTON_ACCESSIBLE)

static AtkStateSet *disclosure_states(AtkObject *object) {
    AtkStateSet *states = ATK_OBJECT_CLASS(burin_disclosure_accessible_parent_class)->ref_state_set(object);
    GtkWidget *button = gtk_accessible_get_widget(GTK_ACCESSIBLE(object));
    if (button) {
        atk_state_set_add_state(states, ATK_STATE_EXPANDABLE);
        if (((BurinDisclosure *)button)->expanded)
            atk_state_set_add_state(states, ATK_STATE_EXPANDED);
    }
    return states;
}

static void burin_disclosure_accessible_init(BurinDisclosureAccessible *self) { (void)self; }
static void burin_disclosure_accessible_class_init(BurinDisclosureAccessibleClass *klass) {
    ATK_OBJECT_CLASS(klass)->ref_state_set = disclosure_states;
}

G_DEFINE_TYPE(BurinDisclosure, burin_disclosure, GTK_TYPE_BUTTON)

static void burin_disclosure_init(BurinDisclosure *self) { (void)self; }
static void burin_disclosure_class_init(BurinDisclosureClass *klass) {
    gtk_widget_class_set_accessible_type(GTK_WIDGET_CLASS(klass), burin_disclosure_accessible_get_type());
}

static void burin_gtk_clicked(GtkButton *button, GtkWidget *root) {
    BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
    if (view->invalid || view->projecting || !gtk_widget_is_ancestor(GTK_WIDGET(button), view->scroll) ||
        !gtk_widget_is_visible(GTK_WIDGET(button)) || !gtk_widget_is_sensitive(GTK_WIDGET(button)))
        return;
    guint id = GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(button), "burin-id"));
    if (!burin_gtk_current(GTK_WIDGET(button), id)) return;
    // A refused draft blocks every activation except opening the palette,
    // which never submits or navigates. Only Zig knows which IDs those are.
    if (view->rejected && !burin_ui_is_palette_button(id)) return;
    if (burin_gtk_withheld(view, id)) {
        burin_gtk_message(view, burin_gtk_refusal(view));
        refresh_commands(view);
        return;
    }
    // Navigation measures its destination at the root's current allocation
    // and commits both together. Other actions ignore the width.
    int width = gtk_widget_get_allocated_width(root);
    int action = width > 0 ? burin_ui_activate_at_width(id, (float)width) : burin_ui_activate(id);
    if (view->rejected) {
        // The draft and its error outlive the palette. Never apply another result.
        if (action == 4) refresh_commands(view);
        return;
    }
    burin_gtk_message(view, burin_gtk_refusal(view));
    if (action == 1) burin_gtk_update(view, width > 0 ? width : view->width, TRUE);
    refresh_commands(view);
    switch (action) {
    case 0:
    case 1:
    case 4: // Zig already opened the palette for this control.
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

static GtkWidget *burin_gtk_field_label(const char *text, guint align, const char *font_family) {
    GtkWidget *label = burin_gtk_label(text, align);
    if (font_family) {
        GString *css = g_string_new("* {");
        burin_gtk_font_family(css, font_family);
        burin_gtk_apply_css(label, css);
    }
    return label;
}

static void burin_gtk_choice_changed(GtkWidget *widget, GtkWidget *root);

static void burin_gtk_sync_choice(GtkWidget *widget, GtkWidget *root, const BurinChoice *choice) {
    g_signal_handlers_block_by_func(widget, burin_gtk_choice_changed, root);
    if (choice->kind == BURIN_CHECKBOX)
        gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(widget), choice->checked);
    else
        gtk_combo_box_set_active(GTK_COMBO_BOX(widget), choice->count ? (int)choice->selected : -1);
    g_signal_handlers_unblock_by_func(widget, burin_gtk_choice_changed, root);
}

static void burin_gtk_choice_changed(GtkWidget *widget, GtkWidget *root) {
    BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
    if (view->invalid || view->projecting || !gtk_widget_is_ancestor(widget, view->scroll) ||
        !gtk_widget_is_visible(widget) || !gtk_widget_is_sensitive(widget)) return;
    guint id = GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(widget), "burin-id"));
    BurinChoice choice;
    if (!burin_gtk_current(widget, id) || !burin_ui_choice(id, &choice)) return;
    gboolean saved = FALSE;
    if (choice.kind == BURIN_CHECKBOX) {
        if (gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(widget)) == (int)choice.checked) return;
        if (!view->rejected) saved = burin_ui_activate(id) == 1;
    } else {
        int index = gtk_combo_box_get_active(GTK_COMBO_BOX(widget));
        if ((guint)index == choice.selected) return;
        if (!view->rejected && index >= 0) saved = burin_ui_select(id, index);
        if (saved) burin_gtk_refit(view);
    }
    // A choice only edits its own value. Keep the other widgets and drafts mounted.
    if (!saved) burin_gtk_sync_choice(widget, root, &choice);
    burin_gtk_message(view, saved || view->rejected ? burin_gtk_refusal(view) : "Could not save the choice.");
    refresh_commands(view);
}

static GtkWidget *burin_gtk_choice(GtkWidget *root, const BurinElement *e, const BurinChoice *choice,
                                   const char *font_family) {
    char *text = choice->label_len ? g_strndup(choice->label, choice->label_len) : g_strdup("");
    GtkWidget *outer, *widget;
    if (choice->kind == BURIN_CHECKBOX) {
        outer = widget = gtk_check_button_new_with_label(text);
        GtkLabel *label = GTK_LABEL(gtk_bin_get_child(GTK_BIN(widget)));
        gtk_label_set_line_wrap(label, TRUE);
        gtk_label_set_line_wrap_mode(label, PANGO_WRAP_WORD_CHAR);
    } else {
        outer = gtk_box_new(GTK_ORIENTATION_VERTICAL, e->gap);
        GtkWidget *label = burin_gtk_field_label(text, e->align, font_family);
        widget = gtk_combo_box_text_new();
        gtk_label_set_mnemonic_widget(GTK_LABEL(label), widget);
        gtk_box_pack_start(GTK_BOX(outer), label, FALSE, TRUE, 0);
        gtk_box_pack_start(GTK_BOX(outer), widget, FALSE, TRUE, 0);
        for (guint i = 0; i < choice->count; ++i) {
            size_t length;
            const char *bytes = burin_ui_option_label(e->id, i, &length);
            char *option = g_strndup(bytes, length);
            gtk_combo_box_text_append_text(GTK_COMBO_BOX_TEXT(widget), option);
            g_free(option);
        }
        gtk_widget_set_sensitive(widget, choice->count != 0);
    }
    g_object_set_data_full(G_OBJECT(widget), "burin-choice-label", text, g_free);
    burin_gtk_style(widget, e, font_family);
    burin_gtk_bind(widget, e);
    burin_gtk_sync_choice(widget, root, choice);
    g_signal_connect_object(widget, choice->kind == BURIN_CHECKBOX ? "toggled" : "changed",
                            G_CALLBACK(burin_gtk_choice_changed), root, 0);
    return outer;
}

// A retained text buffer can outlive its editor. Retire its edit connection
// on destruction, even if a queued input event still holds the buffer. Keep
// a refused draft, never its editor, until the page changes.
static void burin_gtk_retire(GtkWidget *editor, GtkWidget *root) {
    GObject *record;
    GtkTextBuffer *buffer = NULL;
    if (GTK_IS_ENTRY(editor)) {
        record = G_OBJECT(editor);
        g_signal_handlers_disconnect_by_func(editor, burin_gtk_password_changed, root);
    } else {
        buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
        record = G_OBJECT(buffer);
        g_object_set_data(record, "burin-editor", NULL);
        g_signal_handlers_disconnect_by_func(buffer, burin_gtk_changed, root);
    }
    if (g_object_get_data(record, "burin-rejected")) {
        BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
        g_object_set_data(record, "burin-rejected", NULL);
        if (view && view->rejected) view->rejected--;
        if (!view || !view->refused) return;
        char *text;
        if (buffer) {
            GtkTextIter start, end;
            gtk_text_buffer_get_bounds(buffer, &start, &end);
            text = gtk_text_buffer_get_text(buffer, &start, &end, TRUE);
        } else {
            GtkEntryBuffer *saved = g_object_steal_data(record, "burin-refused-buffer");
            text = g_strdup(gtk_entry_buffer_get_text(saved));
            g_object_unref(saved);
        }
        BurinDraft *draft = g_new(BurinDraft, 1);
        *draft = (BurinDraft){ burin_gtk_identity(editor).owner, GTK_IS_ENTRY(editor), text };
        g_hash_table_replace(view->refused, g_object_get_data(record, "burin-id"), draft);
    }
    burin_gtk_settle(root);
}

static void burin_gtk_preedit(GtkWidget *editor, const char *text, GtkWidget *root) {
    preedit(editor, text, NULL);
    if (!*text) burin_gtk_settle(root);
}

static void burin_gtk_unfocused(GtkWidget *editor, GParamSpec *pspec, GtkWidget *root) {
    (void)pspec;
    if (!gtk_widget_is_focus(editor)) burin_gtk_settle(root);
}

static void burin_gtk_watch(GtkWidget *editor, GtkWidget *root) {
    g_signal_connect_object(editor, "preedit-changed", G_CALLBACK(burin_gtk_preedit), root, 0);
    g_signal_connect_object(editor, "notify::is-focus", G_CALLBACK(burin_gtk_unfocused), root, 0);
    g_signal_connect_object(editor, "destroy", G_CALLBACK(burin_gtk_retire), root, 0);
}

// Return refused drafts to editors mounted again on the same page.
static void burin_gtk_restore(BurinGtkView *view, const char *path) {
    GtkWidget *root = gtk_widget_get_parent(view->scroll);
    if (!view->refused) return;
    if (g_strcmp0(path, view->page)) {
        g_hash_table_remove_all(view->refused);
        g_free(view->page);
        view->page = g_strdup(path);
    }
    GHashTableIter it;
    gpointer id, data;
    g_hash_table_iter_init(&it, view->refused);
    while (g_hash_table_iter_next(&it, &id, &data)) {
        BurinDraft *draft = data;
        if (!id || draft->owner != burin_ui_owner(GPOINTER_TO_UINT(id))) {
            g_hash_table_iter_remove(&it);
            continue;
        }
        const char *text = draft->text;
        GtkWidget *editor = control(view->scroll, GPOINTER_TO_UINT(id));
        if (!editor) continue;
        g_hash_table_iter_steal(&it);
        // Secure text only returns to a secure field.
        if (draft->secure && GTK_IS_ENTRY(editor) && burin_ui_password(GPOINTER_TO_UINT(id))) {
            g_signal_handlers_block_by_func(editor, burin_gtk_password_changed, root);
            gtk_entry_set_text(GTK_ENTRY(editor), text);
            g_signal_handlers_unblock_by_func(editor, burin_gtk_password_changed, root);
            burin_gtk_record(G_OBJECT(editor), root, text);
        } else if (!draft->secure && GTK_IS_TEXT_VIEW(editor) && !burin_ui_password(GPOINTER_TO_UINT(id))) {
            GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
            g_signal_handlers_block_by_func(buffer, burin_gtk_changed, root);
            gtk_text_buffer_set_text(buffer, text, -1);
            g_signal_handlers_unblock_by_func(buffer, burin_gtk_changed, root);
            burin_gtk_record(G_OBJECT(buffer), root, text);
        }
        burin_gtk_forget(draft);
    }
}

// CSS margin, border and padding around a widget's content.
static void burin_gtk_edges(GtkWidget *widget, GtkBorder *edges) {
    GtkStyleContext *style = gtk_widget_get_style_context(widget);
    GtkStateFlags state = gtk_style_context_get_state(style);
    GtkBorder margin, border;
    gtk_style_context_get_margin(style, state, &margin);
    gtk_style_context_get_border(style, state, &border);
    gtk_style_context_get_padding(style, state, edges);
    edges->left += margin.left + border.left;
    edges->right += margin.right + border.right;
    edges->top += margin.top + border.top;
    edges->bottom += margin.bottom + border.bottom;
}

// An editor requests its own width whatever it is given: an entry its
// default characters, a text view its last layout even when it wraps. In a
// capped app it needs only one pixel within its edges and margins, so its
// container measures heights at the width it really lays out. GTK3 would
// measure them at that minimum instead, and lays out a text view with no
// pixel unwrapped.
static void burin_editor_minimum(GtkWidget *widget, int margins, int *minimum) {
    if (!burin_ui_max_width()) return;
    GtkBorder edges;
    burin_gtk_edges(widget, &edges);
    *minimum = MIN(*minimum, edges.left + edges.right + margins + 1);
}

typedef GtkEntry BurinEntry;
typedef GtkEntryClass BurinEntryClass;
G_DEFINE_TYPE(BurinEntry, burin_entry, GTK_TYPE_ENTRY)

static void burin_entry_width(GtkWidget *widget, int *minimum, int *natural) {
    GTK_WIDGET_CLASS(burin_entry_parent_class)->get_preferred_width(widget, minimum, natural);
    burin_editor_minimum(widget, 0, minimum);
}

static void burin_entry_init(BurinEntry *entry) {
    (void)entry;
}

static void burin_entry_class_init(BurinEntryClass *klass) {
    GTK_WIDGET_CLASS(klass)->get_preferred_width = burin_entry_width;
}

typedef GtkTextView BurinEditor;
typedef GtkTextViewClass BurinEditorClass;
G_DEFINE_TYPE(BurinEditor, burin_editor, GTK_TYPE_TEXT_VIEW)

static void burin_editor_width(GtkWidget *widget, int *minimum, int *natural) {
    GTK_WIDGET_CLASS(burin_editor_parent_class)->get_preferred_width(widget, minimum, natural);
    GtkTextView *view = GTK_TEXT_VIEW(widget);
    burin_editor_minimum(widget, gtk_text_view_get_left_margin(view) + gtk_text_view_get_right_margin(view), minimum);
}

static void burin_editor_init(BurinEditor *editor) {
    (void)editor;
}

// GTK3 draws no frame for a text view node, and draws the box of its text
// node offset by the view's padding and border, clipped at the far edges. The
// view keeps the authored box, so frame it over the visible text.
static gboolean burin_editor_draw(GtkWidget *widget, cairo_t *cr) {
    gboolean done = GTK_WIDGET_CLASS(burin_editor_parent_class)->draw(widget, cr);
    if (gtk_cairo_should_draw_window(cr, gtk_text_view_get_window(GTK_TEXT_VIEW(widget), GTK_TEXT_WINDOW_TEXT)))
        gtk_render_frame(gtk_widget_get_style_context(widget), cr, 0, 0, gtk_widget_get_allocated_width(widget),
                         gtk_widget_get_allocated_height(widget));
    return done;
}

static void burin_editor_class_init(BurinEditorClass *klass) {
    GTK_WIDGET_CLASS(klass)->get_preferred_width = burin_editor_width;
    GTK_WIDGET_CLASS(klass)->draw = burin_editor_draw;
}

// When the vertical scrollbar keeps toggling, GTK shows both bars whatever
// the policy, which a narrow editor cannot fit. There keep the vertical bar,
// or only its adjustment where the bar would leave the editor no room.
typedef GtkScrolledWindow BurinEditorScroll;
typedef GtkScrolledWindowClass BurinEditorScrollClass;
G_DEFINE_TYPE(BurinEditorScroll, burin_editor_scroll, GTK_TYPE_SCROLLED_WINDOW)

static void burin_editor_scroll_allocate(GtkWidget *widget, GtkAllocation *allocation) {
    GtkScrolledWindow *scroll = GTK_SCROLLED_WINDOW(widget);
    GtkPolicyType vertical = GTK_POLICY_AUTOMATIC;
    if (burin_ui_max_width()) {
        GtkRequisition h, v;
        gtk_widget_get_preferred_size(gtk_scrolled_window_get_hscrollbar(scroll), &h, NULL);
        gtk_widget_get_preferred_size(gtk_scrolled_window_get_vscrollbar(scroll), &v, NULL);
        int spacing = 0;
        gtk_widget_style_get(widget, "scrollbar-spacing", &spacing, NULL);
        int least;
        gtk_widget_get_preferred_width(gtk_bin_get_child(GTK_BIN(widget)), &least, NULL);
        if (allocation->width < h.width + v.width + spacing)
            vertical = allocation->width >= least + v.width + spacing && allocation->height >= v.height ?
                GTK_POLICY_ALWAYS : GTK_POLICY_EXTERNAL;
    }
    gtk_scrolled_window_set_policy(scroll, GTK_POLICY_NEVER, vertical);
    GTK_WIDGET_CLASS(burin_editor_scroll_parent_class)->size_allocate(widget, allocation);
}

// Measure as if the vertical bar could show, whichever policy is current.
static void burin_editor_scroll_bar(GtkWidget *widget, int *minimum, int *natural) {
    int bar;
    gtk_widget_get_preferred_height(gtk_scrolled_window_get_vscrollbar(GTK_SCROLLED_WINDOW(widget)), &bar, NULL);
    *minimum = MAX(*minimum, bar);
    *natural = MAX(*natural, bar);
}

static void burin_editor_scroll_height(GtkWidget *widget, int *minimum, int *natural) {
    GTK_WIDGET_CLASS(burin_editor_scroll_parent_class)->get_preferred_height(widget, minimum, natural);
    burin_editor_scroll_bar(widget, minimum, natural);
}

static void burin_editor_scroll_height_for_width(GtkWidget *widget, int width, int *minimum, int *natural) {
    GTK_WIDGET_CLASS(burin_editor_scroll_parent_class)->get_preferred_height_for_width(widget, width, minimum, natural);
    burin_editor_scroll_bar(widget, minimum, natural);
}

static void burin_editor_scroll_init(BurinEditorScroll *scroll) {
    gtk_scrolled_window_set_policy(scroll, GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
}

static void burin_editor_scroll_class_init(BurinEditorScrollClass *klass) {
    GtkWidgetClass *widget = GTK_WIDGET_CLASS(klass);
    widget->size_allocate = burin_editor_scroll_allocate;
    widget->get_preferred_height = burin_editor_scroll_height;
    widget->get_preferred_height_for_width = burin_editor_scroll_height_for_width;
}

static GtkWidget *burin_gtk_field(GtkWidget *root, const BurinElement *e, const char *font_family) {
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, e->gap);
    GtkWidget *label = burin_gtk_field_label(e->text, e->align, font_family);
    g_object_set_data(G_OBJECT(box), "burin-field-label", label);
    if (burin_ui_password(e->id)) {
        GtkWidget *entry = g_object_new(burin_entry_get_type(), NULL);
        gtk_entry_set_visibility(GTK_ENTRY(entry), FALSE);
        gtk_entry_set_input_purpose(GTK_ENTRY(entry), GTK_INPUT_PURPOSE_PASSWORD);
        gtk_entry_set_alignment(GTK_ENTRY(entry), e->align == 1 ? 0.5f : e->align == 2 ? 1.f : 0.f);
        gtk_entry_set_text(GTK_ENTRY(entry), e->value ? e->value : "");
        g_object_set_data(G_OBJECT(entry), "burin-length",
                          GSIZE_TO_POINTER(strlen(gtk_entry_get_text(GTK_ENTRY(entry)))));
        gtk_label_set_mnemonic_widget(GTK_LABEL(label), entry);
        gtk_box_pack_start(GTK_BOX(box), label, FALSE, TRUE, 0);
        gtk_box_pack_start(GTK_BOX(box), entry, TRUE, TRUE, 0);
        burin_gtk_style(entry, e, font_family);
        burin_gtk_bind(entry, e);
        g_signal_connect_object(entry, "changed", G_CALLBACK(burin_gtk_password_changed), root, 0);
        burin_gtk_watch(entry, root);
        g_object_set_data(G_OBJECT(box), "burin-password", entry);
        return box;
    }
    GtkWidget *scroll = g_object_new(burin_editor_scroll_get_type(), NULL);
    GtkWidget *editor = g_object_new(burin_editor_get_type(), NULL);
    gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(editor), GTK_WRAP_WORD_CHAR);
    gtk_text_view_set_justification(GTK_TEXT_VIEW(editor), burin_gtk_justification(e->align));
    gtk_text_view_set_accepts_tab(GTK_TEXT_VIEW(editor), FALSE);
    gtk_label_set_mnemonic_widget(GTK_LABEL(label), editor);
    gtk_container_add(GTK_CONTAINER(scroll), editor);
    gtk_box_pack_start(GTK_BOX(box), label, FALSE, TRUE, 0);
    gtk_box_pack_start(GTK_BOX(box), scroll, TRUE, TRUE, 0);
    // Style the text node apart from the view, which owns the box.
    GString *css = g_string_new("textview text { background-image: none; background-color: transparent; color: ");
    burin_gtk_color(css, e->foreground);
    g_string_append(css, "} textview {");
    burin_gtk_declare(css, e, font_family);
    burin_gtk_apply_css(editor, css);
    if (e->min_height)
        gtk_widget_set_size_request(editor, -1, e->min_height);
    gtk_scrolled_window_set_min_content_height(GTK_SCROLLED_WINDOW(scroll), e->min_height);

    burin_gtk_bind(editor, e);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor));
    gtk_text_buffer_set_text(buffer, e->value ? e->value : "", -1);
    g_object_set_data(G_OBJECT(buffer), "burin-id", GUINT_TO_POINTER(e->id));
    g_object_set_data(G_OBJECT(buffer), "burin-length", GSIZE_TO_POINTER(e->value ? strlen(e->value) : 0));
    g_object_set_data(G_OBJECT(buffer), "burin-editor", editor);
    g_signal_connect_object(buffer, "changed", G_CALLBACK(burin_gtk_changed), root, 0);
    burin_gtk_watch(editor, root);
    g_object_set_data(G_OBJECT(box), "burin-buffer", buffer);
    return box;
}

// ABI strings expire on the next projection. Own the comparison keys and
// compare editable values against the live buffer, never the initial draft.
typedef struct {
    guint first, after; // Half-open subtree range in the mounted projection.
    uint64_t owner;
    BurinElement element;
    BurinLayout layout;
    char *font_family;
    gboolean palette;
} BurinKey;

static void burin_gtk_free_key(gpointer data) {
    BurinKey *key = data;
    g_free((gpointer)key->element.text);
    g_free((gpointer)key->element.value);
    g_free(key->font_family);
    g_free(key);
}

static void burin_gtk_remember(GtkWidget *widget, const BurinElement *e, BurinLayout layout, const char *font_family) {
    BurinKey *record = g_new(BurinKey, 1);
    record->owner = e->id ? burin_ui_owner(e->id) : 0;
    record->layout = layout;
    record->palette = e->role == BURIN_SUBMIT && burin_ui_is_palette_button(e->id);
    record->font_family = g_strdup(font_family);
    BurinElement *key = &record->element;
    *key = *e;
    key->text = g_strdup(e->text);
    key->value = e->role == BURIN_TEXTAREA ? NULL : g_strdup(e->value);
    g_object_set_data_full(G_OBJECT(widget), "burin-key", record, burin_gtk_free_key);
}

static gboolean burin_gtk_matches(GtkWidget *widget, const BurinElement *e, const char *font_family,
                                  int disclosure) {
    if (!widget) return FALSE;
    const BurinKey *record = g_object_get_data(G_OBJECT(widget), "burin-key");
    if (!record) return FALSE;
    const BurinElement *key = &record->element;
    if (key->role != e->role || key->id != e->id ||
        (e->id && record->owner != burin_ui_owner(e->id)) ||
        (e->role == BURIN_SUBMIT && record->palette != burin_ui_is_palette_button(e->id)) ||
        (!(e->id && (e->role == BURIN_SUBMIT || e->role == BURIN_LINK || e->role == BURIN_TEXTAREA)) &&
            g_strcmp0(key->text, e->text)) ||
        g_strcmp0(record->font_family, font_family) ||
        key->foreground != e->foreground ||
        key->background != e->background || key->border != e->border ||
        key->font_size != e->font_size || key->weight != e->weight ||
        key->padding != e->padding || key->gap != e->gap || key->radius != e->radius ||
        key->border_width != e->border_width || key->min_height != e->min_height ||
        key->align != e->align) return FALSE;
    // Toggling changes the projected value. Keep the focused button and
    // notify its existing accessible object instead of replacing it.
    if (disclosure >= 0) return TRUE;
    if (e->role != BURIN_TEXTAREA)
        return !g_strcmp0(key->value, e->value);
    if (record->layout.scroll) widget = burin_pane_content(widget);
    GtkEntry *entry = g_object_get_data(G_OBJECT(widget), "burin-password");
    if (entry)
        return burin_ui_password(e->id) && (g_object_get_data(G_OBJECT(entry), "burin-rejected") ||
            !g_strcmp0(gtk_entry_get_text(entry), e->value ? e->value : ""));
    if (burin_ui_password(e->id)) return FALSE;
    GtkTextBuffer *buffer = g_object_get_data(G_OBJECT(widget), "burin-buffer");
    if (g_object_get_data(G_OBJECT(buffer), "burin-rejected")) return TRUE;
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

// The app keeps the whole viewport and paints all of it. Its content is
// limited to the authored maximum width, centered within the padding.
typedef struct {
    GtkBox parent;
    gboolean capped;
} BurinApp;
typedef GtkBoxClass BurinAppClass;
G_DEFINE_TYPE(BurinApp, burin_app, GTK_TYPE_BOX)

// The outer width that lays out the content, independent of the children.
static int burin_app_width(GtkWidget *widget, int width) {
    int limit = burin_ui_max_width();
    if (!limit) return width;
    GtkBorder edges;
    burin_gtk_edges(widget, &edges);
    return MIN(width, limit + edges.left + edges.right);
}

// Capped content lays out at any width, so it needs only the edges. A child
// minimum would otherwise widen the viewport beyond the visible width.
static void burin_app_edges(GtkWidget *widget, int *minimum) {
    if (!burin_ui_max_width()) return;
    GtkBorder edges;
    burin_gtk_edges(widget, &edges);
    *minimum = edges.left + edges.right;
}

static void burin_app_preferred_width(GtkWidget *widget, int *minimum, int *natural) {
    GTK_WIDGET_CLASS(burin_app_parent_class)->get_preferred_width(widget, minimum, natural);
    burin_app_edges(widget, minimum);
}

static void burin_app_width_for_height(GtkWidget *widget, int height, int *minimum, int *natural) {
    GTK_WIDGET_CLASS(burin_app_parent_class)->get_preferred_width_for_height(widget, height, minimum, natural);
    burin_app_edges(widget, minimum);
}

static void burin_app_height_for_width(GtkWidget *widget, int width, int *minimum, int *natural,
                                       int *minimum_baseline, int *natural_baseline) {
    GTK_WIDGET_CLASS(burin_app_parent_class)->get_preferred_height_and_baseline_for_width(
        widget, burin_app_width(widget, width), minimum, natural, minimum_baseline, natural_baseline);
}

static void burin_app_allocate(GtkWidget *widget, GtkAllocation *allocation) {
    BurinApp *app = (BurinApp *)widget;
    GtkAllocation content = *allocation;
    content.width = burin_app_width(widget, allocation->width);
    content.x += (allocation->width - content.width) / 2;
    app->capped = content.width != allocation->width;
    GTK_WIDGET_CLASS(burin_app_parent_class)->size_allocate(widget, &content);
    if (!app->capped) return;
    GtkAllocation clip;
    gtk_widget_get_clip(widget, &clip);
    gdk_rectangle_union(&clip, allocation, &clip);
    gtk_widget_set_allocation(widget, allocation);
    gtk_widget_set_clip(widget, &clip);
}

static gboolean burin_app_draw(GtkWidget *widget, cairo_t *cr) {
    if (((BurinApp *)widget)->capped) return burin_group_draw(widget, cr);
    return GTK_WIDGET_CLASS(burin_app_parent_class)->draw(widget, cr);
}

static void burin_app_init(BurinApp *app) {
    (void)app;
}

static void burin_app_class_init(BurinAppClass *klass) {
    GtkWidgetClass *widget = GTK_WIDGET_CLASS(klass);
    widget->get_preferred_width_for_height = burin_app_width_for_height;
    widget->get_preferred_width = burin_app_preferred_width;
    widget->get_preferred_height_and_baseline_for_width = burin_app_height_for_width;
    widget->size_allocate = burin_app_allocate;
    widget->draw = burin_app_draw;
}

// In a capped app, children that cannot share a row wrap onto further lines,
// as on the web, instead of widening the content. A row that fits keeps the
// box layout.
typedef GtkBox BurinRow;
typedef GtkBoxClass BurinRowClass;
G_DEFINE_TYPE(BurinRow, burin_row, GTK_TYPE_BOX)

// A field expands into the width its line leaves. An editor's natural width
// follows its last allocation, so a field starts from its own basis instead.
static gboolean burin_row_grows(GtkWidget *widget, GtkWidget *child) {
    gboolean expand;
    gtk_box_query_child_packing(GTK_BOX(widget), child, &expand, NULL, NULL, NULL);
    return expand && gtk_widget_get_visible(child);
}

// Like a wrapping flex row, wrap whenever the natural widths do not fit. A
// row with a field always flows, so each line shares its leftover width.
static gboolean burin_row_fits(GtkWidget *widget, int width) {
    GList *children = gtk_container_get_children(GTK_CONTAINER(widget));
    gboolean grows = FALSE;
    for (GList *it = children; it && !grows; it = it->next) grows = burin_row_grows(widget, it->data);
    g_list_free(children);
    if (grows) return FALSE;
    int minimum, natural;
    GTK_WIDGET_CLASS(burin_row_parent_class)->get_preferred_width(widget, &minimum, &natural);
    return width >= natural;
}

// A field's basis is the intrinsic width of an unsized web textarea or input:
// twenty average characters of its font, with its edges, text margins and any
// scrollbar beside the text. It follows neither the value nor an allocation.
static int burin_row_basis(GtkWidget *field) {
    if (!g_object_get_data(G_OBJECT(field), "burin-buffer") && !g_object_get_data(G_OBJECT(field), "burin-password"))
        return 0;
    GList *children = gtk_container_get_children(GTK_CONTAINER(field));
    GtkWidget *editable = g_list_last(children)->data;
    g_list_free(children);
    GtkBorder edges;
    burin_gtk_edges(field, &edges);
    int basis = edges.left + edges.right;
    if (GTK_IS_SCROLLED_WINDOW(editable)) {
        int outer, inner;
        gtk_widget_get_preferred_width(editable, &outer, NULL);
        editable = gtk_bin_get_child(GTK_BIN(editable));
        gtk_widget_get_preferred_width(editable, &inner, NULL);
        GtkTextView *view = GTK_TEXT_VIEW(editable);
        basis += outer - inner + gtk_text_view_get_left_margin(view) + gtk_text_view_get_right_margin(view);
    }
    burin_gtk_edges(editable, &edges);
    PangoFontMetrics *metrics = pango_context_get_metrics(gtk_widget_get_pango_context(editable), NULL, NULL);
    int column = MAX(pango_font_metrics_get_approximate_char_width(metrics),
                     pango_font_metrics_get_approximate_digit_width(metrics));
    pango_font_metrics_unref(metrics);
    return basis + edges.left + edges.right + PANGO_PIXELS_CEIL(20 * column);
}

// A visible child's basis, never wider than the line, or zero.
static int burin_row_size(GtkWidget *widget, GtkWidget *child, int line) {
    if (!gtk_widget_get_visible(child)) return 0;
    int minimum, natural;
    gtk_widget_get_preferred_width(child, &minimum, &natural);
    if (burin_row_grows(widget, child)) natural = MAX(minimum, burin_row_basis(child));
    return CLAMP(natural, 1, line);
}

// A child's width on its line. Fields split the leftover width in order.
static int burin_row_share(GtkWidget *widget, GtkWidget *child, int line, int leftover, int growers, int *nth) {
    int size = burin_row_size(widget, child, line);
    if (!size || !burin_row_grows(widget, child)) return size;
    return size + leftover / growers + ((*nth)++ < leftover % growers);
}

// Fill each line in order, then start another. Returns the height.
static int burin_row_flow(GtkWidget *widget, int width, const GtkAllocation *allocation) {
    GtkBorder edges;
    burin_gtk_edges(widget, &edges);
    int line = MAX(1, width - edges.left - edges.right);
    int spacing = gtk_box_get_spacing(GTK_BOX(widget));
    gboolean rtl = gtk_widget_get_direction(widget) == GTK_TEXT_DIR_RTL;
    GList *children = gtk_container_get_children(GTK_CONTAINER(widget));
    int y = 0;
    for (GList *start = children, *end; start; start = end) {
        int x = 0, height = 0, growers = 0, nth = 0;
        for (end = start; end; end = end->next) {
            int size = burin_row_size(widget, end->data, line);
            if (!size) continue;
            if (x && x + size > line) break;
            growers += burin_row_grows(widget, end->data);
            x += size + spacing;
        }
        if (!x) break;
        int leftover = MAX(0, line - x + spacing);
        for (GList *it = start; it != end; it = it->next) {
            int size = burin_row_share(widget, it->data, line, leftover, growers, &nth);
            if (!size) continue;
            int natural;
            gtk_widget_get_preferred_height_for_width(it->data, size, NULL, &natural);
            height = MAX(height, natural);
        }
        x = nth = 0;
        for (GList *it = start; allocation && it != end; it = it->next) {
            int size = burin_row_share(widget, it->data, line, leftover, growers, &nth);
            if (!size) continue;
            GtkAllocation a = { allocation->x + edges.left + x, allocation->y + edges.top + y, size, height };
            if (rtl) a.x = allocation->x + allocation->width - edges.right - x - size;
            gtk_widget_size_allocate(it->data, &a);
            x += size + spacing;
        }
        y += height + spacing;
    }
    g_list_free(children);
    return edges.top + edges.bottom + MAX(0, y - spacing);
}

// Wrapping needs only the widest child.
static void burin_row_width(GtkWidget *widget, int *minimum, int *natural) {
    GTK_WIDGET_CLASS(burin_row_parent_class)->get_preferred_width(widget, minimum, natural);
    GtkBorder edges;
    burin_gtk_edges(widget, &edges);
    *minimum = edges.left + edges.right;
    int basis = 0, growers = 0;
    GList *children = gtk_container_get_children(GTK_CONTAINER(widget));
    for (GList *it = children; it; it = it->next) {
        int least = 0, size = burin_row_size(widget, it->data, G_MAXINT);
        if (gtk_widget_get_visible(it->data)) gtk_widget_get_preferred_width(it->data, &least, NULL);
        *minimum = MAX(*minimum, edges.left + edges.right + least);
        if (size) basis += size + (basis ? gtk_box_get_spacing(GTK_BOX(widget)) : 0);
        growers += burin_row_grows(widget, it->data);
    }
    g_list_free(children);
    // Fields add only their basis, never the width they last laid out.
    if (growers) *natural = MAX(*minimum, edges.left + edges.right + basis);
}

static void burin_row_height_for_width(GtkWidget *widget, int width, int *minimum, int *natural,
                                       int *minimum_baseline, int *natural_baseline) {
    if (burin_row_fits(widget, width)) {
        GTK_WIDGET_CLASS(burin_row_parent_class)->get_preferred_height_and_baseline_for_width(
            widget, width, minimum, natural, minimum_baseline, natural_baseline);
        return;
    }
    *minimum = *natural = burin_row_flow(widget, width, NULL);
    if (minimum_baseline) *minimum_baseline = -1;
    if (natural_baseline) *natural_baseline = -1;
}

// A wrapped row allocates each child once, like an arranged group. A
// transient box layout would give them other widths first.
static void burin_row_allocate(GtkWidget *widget, GtkAllocation *allocation) {
    if (burin_row_fits(widget, allocation->width)) {
        GTK_WIDGET_CLASS(burin_row_parent_class)->size_allocate(widget, allocation);
        return;
    }
    gtk_widget_set_allocation(widget, allocation);
    burin_row_flow(widget, allocation->width, allocation);
    gtk_widget_set_clip(widget, allocation);
}

static gboolean burin_row_draw(GtkWidget *widget, cairo_t *cr) {
    if (!burin_row_fits(widget, gtk_widget_get_allocated_width(widget))) return burin_group_draw(widget, cr);
    return GTK_WIDGET_CLASS(burin_row_parent_class)->draw(widget, cr);
}

static void burin_row_init(BurinRow *row) {
    (void)row;
}

static void burin_row_class_init(BurinRowClass *klass) {
    GtkWidgetClass *widget = GTK_WIDGET_CLASS(klass);
    widget->get_request_mode = burin_request_mode;
    widget->get_preferred_width_for_height = burin_width_for_height;
    widget->get_preferred_width = burin_row_width;
    widget->get_preferred_height_and_baseline_for_width = burin_row_height_for_width;
    widget->size_allocate = burin_row_allocate;
    widget->draw = burin_row_draw;
}

static gboolean burin_gtk_group_role(guint role) {
    return (role >= BURIN_APP && role <= BURIN_CARD) || role == BURIN_FORM;
}

// One-based indices leave zero as the empty slot, including for full-width IDs.
// Only an ID unique in both trees can identify a surviving group.
static gboolean burin_gtk_index_ids(const BurinGtkView *view, BurinProjection *projection) {
    enum { slots = 2 * BURIN_GTK_ELEMENTS };
    typedef struct { guint16 next, prior; } Location;
    Location index[slots] = {0};
    gboolean unique = TRUE;
    for (const BurinElement *e = projection->items; e < projection->end; ++e) {
        if (!e->id) continue;
        guint slot = e->id % slots;
        while (index[slot].next && projection->items[index[slot].next - 1].id != e->id)
            slot = (slot + 1) % slots;
        if (index[slot].next) {
            index[slot].prior = G_MAXUINT16;
            unique = FALSE;
        } else {
            index[slot].next = e - projection->items + 1;
        }
    }
    for (guint i = 0; i < view->element_count; ++i) {
        guint id = view->ids[i];
        if (!id) continue;
        guint slot = id % slots;
        while (index[slot].next && projection->items[index[slot].next - 1].id != id)
            slot = (slot + 1) % slots;
        Location *location = &index[slot];
        if (!location->next || location->prior == G_MAXUINT16) continue;
        if (location->prior) {
            projection->positions[location->prior - 1] = 0;
        } else {
            location->prior = i + 1;
            projection->positions[i] = location->next;
        }
    }
    return unique;
}

// Validate the complete stream before moving or retiring any mounted child.
static gboolean burin_gtk_preflight(const BurinGtkView *view, BurinProjection *projection) {
    guint depth = 0;
    for (const BurinElement *e = projection->items; e < projection->end; ++e) {
        if (e->role > BURIN_SUBMIT || (e != projection->items && (!depth || e->role == BURIN_APP)))
            return FALSE;
        if (burin_gtk_group_role(e->role)) ++depth;
        if (e->role == BURIN_END) --depth;
    }
    return !depth && burin_gtk_index_ids(view, projection);
}

static GList *burin_gtk_sibling(GList *slot, const BurinElement *child,
                                const BurinLayout *layout, const BurinProjection *projection) {
    // Explicit pane identity takes precedence, including when controls move.
    guint id = layout ? layout->scroll_id : 0;
    gboolean group = !id && burin_gtk_group_role(child->role);
    const BurinElement *after = child + 1;
    if (group && slot) {
        guint depth = 1;
        while (after < projection->end && depth) {
            if (burin_gtk_group_role(after->role)) ++depth;
            if (after->role == BURIN_END) --depth;
            ++after;
        }
    }

    GList *fallback = NULL;
    for (GList *p = slot; p; p = p->next) {
        BurinKey *key = g_object_get_data(G_OBJECT(p->data), "burin-key");
        if (key->layout.scroll_id != id) continue;
        if (id) return p;
        if (key->element.role != child->role || key->element.id != child->id ||
            key->layout.arranged != (layout ? layout->arranged : 0)) continue;
        if (!group) return p;

        // Sibling spans are disjoint. Scan at most one old projection per
        // child, reserving groups whose controls survive in a later sibling.
        gboolean reserved = FALSE;
        for (guint i = key->first; i < key->after; ++i) {
            guint pos = projection->positions[i];
            if (!pos) continue;
            const BurinElement *target = projection->items + pos - 1;
            if (target >= child && target < after) return p;
            reserved = TRUE;
        }
        if (!reserved && !fallback) fallback = p;
    }
    return fallback;
}

static gboolean burin_gtk_same_choice(GtkWidget *widget, guint id, const BurinChoice *choice) {
    if (!widget) return FALSE;
    const char *label = g_object_get_data(G_OBJECT(widget), "burin-choice-label");
    if (!label || strlen(label) != choice->label_len ||
        (choice->label_len && memcmp(label, choice->label, choice->label_len)))
        return FALSE;
    if (choice->kind == BURIN_CHECKBOX) return GTK_IS_CHECK_BUTTON(widget);
    if (!GTK_IS_COMBO_BOX(widget)) return FALSE;
    GtkTreeModel *model = gtk_combo_box_get_model(GTK_COMBO_BOX(widget));
    if ((guint)gtk_tree_model_iter_n_children(model, NULL) != choice->count) return FALSE;
    GtkTreeIter iter;
    gboolean valid = gtk_tree_model_get_iter_first(model, &iter);
    for (guint i = 0; i < choice->count; ++i) {
        if (!valid) return FALSE;
        size_t length;
        const char *bytes = burin_ui_option_label(id, i, &length);
        char *option;
        gtk_tree_model_get(model, &iter, 0, &option, -1);
        gboolean same = bytes && strlen(option) == length && !memcmp(bytes, option, length);
        g_free(option);
        if (!same) return FALSE;
        valid = gtk_tree_model_iter_next(model, &iter);
    }
    return TRUE;
}

static void burin_gtk_wrap_button(GtkWidget *button) {
    if (!burin_ui_max_width()) return;
    GtkLabel *label = GTK_LABEL(gtk_bin_get_child(GTK_BIN(button)));
    gtk_label_set_line_wrap(label, TRUE);
    gtk_label_set_line_wrap_mode(label, PANGO_WRAP_WORD_CHAR);
}

static void burin_gtk_relabel(GtkWidget *old, GtkWidget *target, const char *text) {
    BurinKey *key = g_object_get_data(G_OBJECT(old), "burin-key");
    if (!g_strcmp0(key->element.text, text)) return;
    g_free((gpointer)key->element.text);
    key->element.text = g_strdup(text);
    if (GTK_IS_BUTTON(target)) {
        gtk_button_set_label(GTK_BUTTON(target), text);
        burin_gtk_wrap_button(target);
    } else
        gtk_label_set_text(GTK_LABEL(target), text);
}

static GtkWidget *burin_gtk_element(GtkWidget *root, GtkWidget *old, const BurinElement **cursor,
                                    const BurinProjection *projection, const BurinLayout **layouts) {
    const BurinElement *end = projection->end;
    const BurinElement *e = (*cursor)++;
    const char *font_family = burin_ui_font_family(e);
    BurinLayout layout = *layouts ? *(*layouts)++ : (BurinLayout){0};
    BurinLayout *previous = old ? burin_gtk_layout(old) : NULL;
    int state = e->role == BURIN_SUBMIT && e->id ? burin_ui_disclosure_state(e->id) : -1;
    gboolean reuse = burin_gtk_matches(old, e, font_family, state) &&
        previous->arranged == layout.arranged && previous->scroll == layout.scroll &&
        previous->scroll_id == layout.scroll_id;
    if (reuse && memcmp(previous, &layout, sizeof layout)) {
        *previous = layout;
        gtk_widget_queue_resize(layout.scroll ? burin_pane_content(old) : old);
    }
    GtkWidget *widget;
    GtkAlign align = e->align == 2 ? GTK_ALIGN_END :
                     e->align == 1 ? GTK_ALIGN_CENTER : GTK_ALIGN_START;
    GtkWidget *choice_widget = NULL;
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
        } else if (reuse) {
            widget = old;
        } else if (e->role == BURIN_APP) {
            widget = g_object_new(burin_app_get_type(), "orientation", GTK_ORIENTATION_VERTICAL,
                                  "spacing", e->gap, NULL);
        } else if (row && burin_ui_max_width()) {
            widget = g_object_new(burin_row_get_type(), "spacing", e->gap, NULL);
        } else {
            widget = gtk_box_new(row ? GTK_ORIENTATION_HORIZONTAL : GTK_ORIENTATION_VERTICAL, e->gap);
        }
        GList *children = reuse ? gtk_container_get_children(GTK_CONTAINER(widget)) : NULL;
        GList *slot = children;
        gboolean reordered = FALSE;
        int index = 0;
        while (*cursor < end && (*cursor)->role != BURIN_END) {
            const BurinElement *first = *cursor;
            GList *match = burin_gtk_sibling(slot, first, *layouts, projection);
            GtkWidget *prior = match ? match->data : NULL;
            GtkWidget *child = burin_gtk_element(root, prior, cursor, projection, layouts);
            if (!child) {
                g_list_free(children);
                if (!reuse) g_object_unref(g_object_ref_sink(widget));
                return NULL;
            }
            BurinKey *key = g_object_get_data(G_OBJECT(child), "burin-key");
            key->first = first - projection->items;
            key->after = *cursor - projection->items;
            if (child != prior) {
                if (prior) gtk_widget_destroy(prior);
                if (row && !layout.arranged)
                    gtk_widget_set_valign(child, align);
                else if (e->align && !layout.arranged)
                    gtk_widget_set_halign(child, align);
                // A capped plain row gives its fields the remaining width.
                gboolean grows = first->role == BURIN_TEXTAREA &&
                    G_TYPE_CHECK_INSTANCE_TYPE(widget, burin_row_get_type());
                gtk_box_pack_start(GTK_BOX(widget), child, grows, TRUE, 0);
            }
            if (child != prior || match != slot) {
                reordered = TRUE;
                if (slot) gtk_box_reorder_child(GTK_BOX(widget), child, index);
            }
            if (match == slot && slot)
                slot = slot->next;
            else if (match)
                children = g_list_delete_link(children, match);
            index++;
        }
        if (slot) reordered = TRUE;
        for (; slot; slot = slot->next) gtk_widget_destroy(slot->data);
        if (row && reordered) {
            // GTK's geometric tab sort puts a short button before a taller
            // labelled field. Follow the projected order even across wraps.
            GList *order = gtk_container_get_children(GTK_CONTAINER(widget));
            G_GNUC_BEGIN_IGNORE_DEPRECATIONS
            gtk_container_set_focus_chain(GTK_CONTAINER(widget), order);
            G_GNUC_END_IGNORE_DEPRECATIONS
            g_list_free(order);
        }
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
        if (reuse) {
            GtkWidget *box = layout.scroll ? burin_pane_content(old) : old;
            burin_gtk_relabel(old, g_object_get_data(G_OBJECT(box), "burin-field-label"), e->text);
            return old;
        }
        widget = burin_gtk_field(root, e, font_family);
        break;
    case BURIN_LINK:
    case BURIN_SUBMIT: {
        GtkWidget *prior_choice = reuse ? g_object_get_data(G_OBJECT(old), "burin-choice") : NULL;
        BurinChoice choice;
        if (e->role == BURIN_SUBMIT && burin_ui_choice(e->id, &choice)) {
            reuse = burin_gtk_same_choice(prior_choice, e->id, &choice);
            if (reuse) {
                burin_gtk_sync_choice(prior_choice, root, &choice);
                return old;
            }
            widget = burin_gtk_choice(root, e, &choice, font_family);
            choice_widget = control(widget, e->id);
            break;
        }
        if (prior_choice) reuse = FALSE;
        if (reuse) {
            widget = layout.scroll ? burin_pane_content(old) : old;
            if (G_TYPE_CHECK_INSTANCE_TYPE(widget, burin_disclosure_get_type()) == (state >= 0)) {
                burin_gtk_relabel(old, widget, e->text);
                if (state >= 0 && ((BurinDisclosure *)widget)->expanded != state) {
                    ((BurinDisclosure *)widget)->expanded = state;
                    atk_object_notify_state_change(gtk_widget_get_accessible(widget), ATK_STATE_EXPANDED, state);
                }
                return old;
            }
            reuse = FALSE;
        }
        if (state >= 0) {
            widget = g_object_new(burin_disclosure_get_type(), "label", e->text, NULL);
            ((BurinDisclosure *)widget)->expanded = state;
        } else widget = gtk_button_new_with_label(e->text);
        burin_gtk_wrap_button(widget);
        gtk_widget_set_halign(widget, align);
        burin_gtk_bind(widget, e);
        g_signal_connect_object(widget, "clicked", G_CALLBACK(burin_gtk_clicked), root, 0);
        break;
    }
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
    if (!choice_widget && e->role != BURIN_TEXTAREA) burin_gtk_style(widget, e, font_family);
    if (layout.scroll) {
        GtkWidget *pane = g_object_new(burin_pane_get_type(), NULL);
        gtk_container_add(GTK_CONTAINER(pane), widget);
        widget = pane;
    }
    if (choice_widget) g_object_set_data(G_OBJECT(widget), "burin-choice", choice_widget);
    burin_gtk_remember(widget, e, layout, font_family);
    return widget;
}

static gboolean burin_gtk_project(BurinGtkView *view) {
    gboolean clear_message = view->invalid || !view->element_count || burin_gtk_refusal(view);
    GtkWidget *old = gtk_bin_get_child(GTK_BIN(view->viewport));
    uint32_t count = 0;
    const BurinElement *cursor = burin_ui_elements(&count);
    GtkWidget *root = gtk_widget_get_parent(view->scroll);
    if (cursor && count && count <= BURIN_GTK_ELEMENTS && cursor->role == BURIN_APP) {
        const BurinElement *end = cursor + count;
        const BurinElement *page = cursor;
        while (page != end && page->role != BURIN_PAGE) page++;
        const char *path = page != end ? page->value : NULL;
        gboolean same_page = old && !g_strcmp0(path, g_object_get_data(G_OBJECT(old), "burin-page-path"));
        const BurinLayout *layouts = burin_ui_layouts();
        BurinProjection projection = { .items = cursor, .end = end };
        if (!burin_gtk_preflight(view, &projection)) goto invalid;
        GtkWidget *app = burin_gtk_element(root, old, &cursor, &projection, &layouts);
        if (app && cursor == end) {
            view->element_count = count;
            for (guint i = 0; i < count; ++i) view->ids[i] = projection.items[i].id;
            if (app != old) {
                if (old) gtk_widget_destroy(old);
                gtk_container_add(GTK_CONTAINER(view->viewport), app);
                // Capped content reflows taller, so keep a focused control in view.
                if (burin_ui_max_width())
                    gtk_container_set_focus_vadjustment(
                        GTK_CONTAINER(app), gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(view->scroll)));
            }
            // APP survives route changes. Keep a copy beyond the ABI snapshot.
            if (app != old || !same_page) {
                g_object_set_data_full(G_OBJECT(app), "burin-page-path", g_strdup(path), g_free);
                gtk_adjustment_set_value(gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(view->scroll)), 0);
            }
            burin_gtk_restore(view, path);
            if (view->invalid && view->restore_sensitive)
                gtk_widget_set_sensitive(view->viewport, TRUE);
            view->invalid = FALSE;
            // Only a successful projection retires a display error or the last refused edit.
            const char *refusal = burin_gtk_refusal(view);
            if (clear_message || refusal) burin_gtk_message(view, refusal);
            gtk_widget_show_all(view->scroll);
            return same_page;
        }
        if (app && app != old)
            g_object_unref(g_object_ref_sink(app));
    }
invalid:
    // The model may already have advanced. Keep the last complete tree inert
    // until it can be reconciled against a successful projection.
    // Rewriting the error on every allocation would queue another resize.
    if (view->invalid) return FALSE;
    view->invalid = TRUE;
    view->restore_sensitive = gtk_widget_get_sensitive(view->viewport);
    gtk_widget_set_sensitive(view->viewport, FALSE);
    burin_gtk_message(view, "Unable to display this page.");
    return FALSE;
}

// GTK has no usable width until the first allocation. Project before GtkBox
// measures its children, outside the scroller's own allocation traversal.
typedef GtkBox BurinRoot;
typedef GtkBoxClass BurinRootClass;
G_DEFINE_TYPE(BurinRoot, burin_root, GTK_TYPE_BOX)

// A focused page editor with unconfirmed input method text.
static gboolean burin_gtk_composing(BurinGtkView *view) {
    GtkWidget *top = gtk_widget_get_toplevel(view->scroll);
    GtkWidget *focus = GTK_IS_WINDOW(top) ? gtk_window_get_focus(GTK_WINDOW(top)) : NULL;
    return focus && gtk_widget_is_ancestor(focus, view->scroll) &&
           g_object_get_data(G_OBJECT(focus), "burin-composing");
}

static gboolean burin_gtk_retry(gpointer data) {
    BurinGtkView *view = data;
    view->retry = 0;
    // Another composition keeps the width until it settles in turn.
    if (!burin_gtk_composing(view)) burin_gtk_update(view, view->pending, FALSE);
    return G_SOURCE_REMOVE;
}

// Reproject after the input method's final commit, which can follow the end
// of the preedit in the same dispatch.
static void burin_gtk_settle(GtkWidget *root) {
    BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
    if (view && view->pending && !view->retry)
        view->retry = g_idle_add(burin_gtk_retry, view);
}

static void burin_gtk_update(BurinGtkView *view, int width, gboolean force) {
    if (view->projecting || width <= 0) return;
    if (!force) {
        // A breakpoint can remount the editor and discard its preedit. Keep
        // the projection and the model at the last applied width until then.
        gboolean composing = view->width && burin_gtk_composing(view);
        gboolean retry = width != view->width || view->refit || view->invalid;
        view->pending = composing && retry ? width : 0;
        if (composing || !retry) return;
    }
    view->refit = FALSE;
    view->projecting = TRUE;
    gboolean mount = !view->width;
    view->width = width;
    gboolean changed = burin_ui_set_viewport_width(width);
    if (force || mount || changed || view->invalid) {
        GtkWidget *top = gtk_widget_get_toplevel(view->scroll);
        GtkWidget *focus = GTK_IS_WINDOW(top) ? gtk_window_get_focus(GTK_WINDOW(top)) : NULL;
        // A command can remount a control even when the width is unchanged.
        BurinIdentity identity = focus && gtk_widget_is_ancestor(focus, view->scroll) ?
            burin_gtk_identity(focus) : (BurinIdentity){0};
        GType type = identity.id ? G_OBJECT_TYPE(focus) : G_TYPE_INVALID;
        if (view->invalid && !focus && GTK_IS_WINDOW(top)) {
            identity = view->lost_focus;
            type = view->lost_focus_type;
        }
        // A projection change can replace the anchor and focus target.
        if (!view->invalid && view->popup && view->mode) {
            view->syncing = TRUE;
            gtk_popover_set_relative_to(GTK_POPOVER(view->popup), view->scroll);
            view->syncing = FALSE;
        }
        gboolean same_page = burin_gtk_project(view);
        if (view->invalid) {
            // Disabling the viewport can clear the window's focus.
            view->lost_focus = identity;
            view->lost_focus_type = type;
            view->projecting = FALSE;
            return;
        }
        if (!same_page) view->restore = (BurinIdentity){0};
        GtkWidget *target = same_page && identity.id ? control(view->scroll, identity.id) : NULL;
        if (target && G_OBJECT_TYPE(target) == type && burin_gtk_same(target, identity) &&
            gtk_widget_is_sensitive(target) &&
            target != gtk_window_get_focus(GTK_WINDOW(top)))
            gtk_widget_grab_focus(target);
        if (!force) refresh_commands(view);
    }
    view->projecting = FALSE;
}

static void burin_root_allocate(GtkWidget *root, GtkAllocation *allocation) {
    BurinGtkView *view = g_object_get_data(G_OBJECT(root), "burin-view");
    burin_gtk_update(view, allocation->width, FALSE);
    GTK_WIDGET_CLASS(burin_root_parent_class)->size_allocate(root, allocation);
}

static void burin_root_init(BurinRoot *root) {
    gtk_orientable_set_orientation(GTK_ORIENTABLE(root), GTK_ORIENTATION_VERTICAL);
}

static void burin_root_class_init(BurinRootClass *klass) {
    GTK_WIDGET_CLASS(klass)->size_allocate = burin_root_allocate;
}

// Numeric selectors for command_get, command_text and command_event respectively.
enum {
    GTK_CMD_PRESENT = 0, GTK_CMD_MODE = 1, GTK_CMD_COUNT = 2,
    GTK_CMD_SELECTED = 3, GTK_CMD_ENABLED = 4, GTK_CMD_SEQUENCE = 5,
    GTK_CMD_URGENT = 6, GTK_CMD_ANCHOR = 7, GTK_CMD_REMAINING = 8,
    GTK_CMD_RESTORE = 9, GTK_CMD_TARGET = 10,
    GTK_CMD_ANNOUNCEMENT = 11, GTK_CMD_ANNOUNCEMENT_URGENT = 12
};
enum {
    GTK_CMD_TITLE = 1, GTK_CMD_ITEM = 2,
    GTK_CMD_SHORTCUT = 3, GTK_CMD_NOTICE = 4, GTK_CMD_BODY = 5,
    GTK_CMD_QUERY = 6, GTK_CMD_ANNOUNCEMENT_TEXT = 7
};
enum {
    GTK_CMD_CHANGE = 2, GTK_CMD_CHOOSE = 3,
    GTK_CMD_DISMISS = 4, GTK_CMD_KEY = 5, GTK_CMD_TICK = 6,
    GTK_CMD_CLEAR = 7, GTK_CMD_SELECT = 8, GTK_CMD_FOCUS = 9
};

static GtkWidget *control(GtkWidget *widget, guint id) {
    if (!id) return NULL;
    if (GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(widget), "burin-id")) == id)
        return widget;
    if (!GTK_IS_CONTAINER(widget)) return NULL;
    GList *children = gtk_container_get_children(GTK_CONTAINER(widget));
    GtkWidget *found = NULL;
    for (GList *p = children; p && !found; p = p->next)
        found = control(p->data, id);
    g_list_free(children);
    return found;
}

#ifdef BURIN_GTK_TEST_CLOCK
extern gint64 burin_gtk_test_now_ms(void);
#define command_now_ms burin_gtk_test_now_ms
#else
static gint64 command_now_ms(void) { return g_get_monotonic_time() / 1000; }
#endif

static gboolean anchor_visible(BurinGtkView *v, GtkWidget *anchor) {
    gint x, y;
    if (!anchor || !gtk_widget_get_mapped(anchor) ||
        !gtk_widget_translate_coordinates(anchor, v->root, 0, 0, &x, &y)) return FALSE;
    gint left = x, top = y;
    gint right = x + gtk_widget_get_allocated_width(anchor);
    gint bottom = y + gtk_widget_get_allocated_height(anchor);
    for (GtkWidget *clip = gtk_widget_get_parent(anchor); clip && clip != v->root;
         clip = gtk_widget_get_parent(clip)) {
        if (!GTK_IS_VIEWPORT(clip) && !GTK_IS_SCROLLED_WINDOW(clip)) continue;
        if (!gtk_widget_translate_coordinates(clip, v->root, 0, 0, &x, &y)) return FALSE;
        left = MAX(left, x);
        top = MAX(top, y);
        right = MIN(right, x + gtk_widget_get_allocated_width(clip));
        bottom = MIN(bottom, y + gtk_widget_get_allocated_height(clip));
        if (right <= left || bottom <= top) return FALSE;
    }
    return right > left && bottom > top;
}

// The whole stack ages together, including notices behind the visible one.
static void advance_notices(BurinGtkView *v) {
    gint64 now = command_now_ms();
    guint elapsed = MIN(now - v->last_tick, G_MAXUINT32);
    v->last_tick = now;
    if (burin_ui_command_get(GTK_CMD_SEQUENCE, 0))
        burin_ui_command_event(GTK_CMD_TICK, elapsed, NULL, 0);
}

#ifdef BURIN_GTK_TEST_CLOCK
void burin_gtk_test_refresh_commands(GtkWidget *root) {
    refresh_commands(g_object_get_data(G_OBJECT(root), "burin-view"));
}
gboolean burin_gtk_test_anchor_visible(GtkWidget *root, GtkWidget *anchor) {
    return anchor_visible(g_object_get_data(G_OBJECT(root), "burin-view"), anchor);
}
#endif

static gboolean command(BurinGtkView *v, guint kind, guint arg, const char *text) {
    gsize len = text ? strlen(text) : 0;
    if (v->invalid || v->projecting || v->syncing || len > G_MAXUINT32) return FALSE;
    if (kind == GTK_CMD_CHOOSE || kind == GTK_CMD_KEY || kind == GTK_CMD_CLEAR) {
        guint clicked = v->sequence;
        advance_notices(v);
        if (clicked != burin_ui_command_get(GTK_CMD_SEQUENCE, 0)) {
            refresh_toast(v);
            if (kind == GTK_CMD_CLEAR) return TRUE;
        }
    }
    if (!burin_ui_command_get(GTK_CMD_ANNOUNCEMENT, 0)) v->announced = 0;
    int result = burin_ui_command_event(kind, arg, text, (uint32_t)len);
    if (!result) return FALSE;
    if (result == 2 && !v->rejected) {
        GtkWidget *target = control(v->scroll, burin_ui_command_get(GTK_CMD_TARGET, 0));
        if (GTK_IS_COMBO_BOX(target) && gtk_widget_is_sensitive(target)) {
            guint id = burin_ui_command_get(GTK_CMD_TARGET, 0);
            BurinChoice choice;
            if (burin_gtk_current(target, id) && burin_ui_activate(id) == 1 && burin_ui_choice(id, &choice)) {
                burin_gtk_sync_choice(target, v->root, &choice);
                burin_gtk_refit(v);
                burin_gtk_message(v, burin_gtk_refusal(v));
            } else
                burin_gtk_message(v, "Could not save the choice.");
            refresh_commands(v);
            return TRUE;
        }
        if (GTK_IS_BUTTON(target) && gtk_widget_is_sensitive(target)) {
            gtk_button_clicked(GTK_BUTTON(target));
            return TRUE;
        }
    }
    refresh_commands(v);
    return TRUE;
}

static void dismiss_notice(GtkButton *button, BurinGtkView *v) {
    (void)button;
    command(v, GTK_CMD_CLEAR, 0, NULL);
}

static void query_changed(GtkEntry *entry, BurinGtkView *v) {
    // Rejecting an over-limit paste must also restore the visible filter,
    // otherwise Enter could run an action from the previous query.
    if (!v->syncing && !command(v, GTK_CMD_CHANGE, 0, gtk_entry_get_text(entry)))
        refresh_commands(v);
}

static void preedit(GtkWidget *widget, const char *text, gpointer data) {
    (void)data;
    g_object_set_data(G_OBJECT(widget), "burin-composing", GINT_TO_POINTER(*text != 0));
}

static void closed(GtkPopover *popup, BurinGtkView *v) {
    (void)popup;
    if (v->mode) command(v, GTK_CMD_DISMISS, 0, NULL);
}

static void choose(GtkListBox *box, GtkListBoxRow *row, BurinGtkView *v) {
    (void)box;
    if (gtk_widget_is_sensitive(GTK_WIDGET(row)))
        command(v, GTK_CMD_CHOOSE, gtk_list_box_row_get_index(row), NULL);
}

static void select_row(GtkListBox *box, GtkListBoxRow *row, BurinGtkView *v) {
    (void)box;
    if (row && !v->syncing && gtk_widget_is_sensitive(GTK_WIDGET(row))) {
        guint index = gtk_list_box_row_get_index(row);
        if (index != burin_ui_command_get(GTK_CMD_SELECTED, 0))
            command(v, GTK_CMD_SELECT, index, NULL);
    }
}

static gboolean tick(gpointer data) {
    BurinGtkView *v = data;
    v->timer = 0;
    advance_notices(v);
    refresh_toast(v);
    return G_SOURCE_REMOVE;
}

static void refresh_toast(BurinGtkView *v) {
    guint sequence = burin_ui_command_get(GTK_CMD_SEQUENCE, 0);
    if (sequence != v->sequence) {
        if (v->timer) g_source_remove(v->timer);
        v->timer = 0;
        v->sequence = sequence;
        gtk_widget_hide(v->toast);
        if (sequence) {
            gtk_label_set_text(GTK_LABEL(v->notice), burin_ui_command_text(GTK_CMD_NOTICE, 0));
            gtk_widget_show(v->toast);
        }
    }
    guint announcement = burin_ui_command_get(GTK_CMD_ANNOUNCEMENT, 0);
    if (!announcement) v->announced = 0;
    if (announcement && announcement != v->announced) {
        v->announced = announcement;
        AtkObject *accessible = gtk_widget_get_accessible(v->announcer);
        atk_object_set_role(accessible, burin_ui_command_get(GTK_CMD_ANNOUNCEMENT_URGENT, 0) ?
                            ATK_ROLE_ALERT : ATK_ROLE_STATUSBAR);
        atk_object_set_name(accessible, burin_ui_command_text(GTK_CMD_ANNOUNCEMENT_TEXT, 0));
        g_signal_emit_by_name(accessible, "visible-data-changed");
    }
    if (sequence && !v->timer) {
        guint remaining = burin_ui_command_get(GTK_CMD_REMAINING, 0);
        if (remaining) v->timer = g_timeout_add(remaining, tick, v);
    }
}

static void refresh_commands(BurinGtkView *v) {
    if (!burin_ui_command_get(GTK_CMD_ANNOUNCEMENT, 0)) v->announced = 0;
    if (!v->popup || v->syncing) return;
    v->syncing = TRUE;
    refresh_toast(v);
    guint previous = v->mode;
    v->mode = burin_ui_command_get(GTK_CMD_MODE, 0);
    if (!v->mode) {
        if (previous) {
            gtk_widget_hide(v->popup);
            gtk_popover_set_relative_to(GTK_POPOVER(v->popup), v->scroll);
            GtkWidget *focus = control(v->scroll, burin_ui_command_get(GTK_CMD_RESTORE, 0));
            if (!anchor_visible(v, focus) || !burin_gtk_same(focus, v->restore)) focus = v->opener;
            gtk_widget_grab_focus(anchor_visible(v, focus) ? focus : v->scroll);
            if (v->opener)
                g_object_remove_weak_pointer(G_OBJECT(v->opener), (gpointer *)&v->opener);
            v->opener = NULL;
        }
        v->syncing = FALSE;
        return;
    }
    if (!previous) {
        v->opener = control(v->scroll, burin_ui_command_get(GTK_CMD_RESTORE, 0));
        v->restore = burin_gtk_identity(v->opener);
        if (!anchor_visible(v, v->opener) && v->window) {
            GtkWidget *focus = gtk_window_get_focus(GTK_WINDOW(v->window));
            v->opener = focus && gtk_widget_is_ancestor(focus, v->scroll) ? focus : NULL;
        }
        if (v->opener)
            g_object_add_weak_pointer(G_OBJECT(v->opener), (gpointer *)&v->opener);
    }
    GtkWidget *anchor = control(v->scroll, burin_ui_command_get(GTK_CMD_ANCHOR, 0));
    if (!anchor_visible(v, anchor)) anchor = v->opener;
    gtk_popover_set_relative_to(GTK_POPOVER(v->popup), anchor_visible(v, anchor) ? anchor : v->scroll);
    const char *heading = burin_ui_command_text(GTK_CMD_TITLE, 0);
    gboolean new_content = previous != v->mode || g_strcmp0(heading, gtk_label_get_text(GTK_LABEL(v->title)));
    gtk_label_set_text(GTK_LABEL(v->title), heading);
    const char *title = gtk_label_get_text(GTK_LABEL(v->title));
    atk_object_set_name(gtk_widget_get_accessible(v->popup), title);
    atk_object_set_name(gtk_widget_get_accessible(v->query), title);
    gtk_widget_set_visible(v->query, v->mode == 1);
    if (v->mode == 1) {
        const char *query = burin_ui_command_text(GTK_CMD_QUERY, 0);
        if (g_strcmp0(query, gtk_entry_get_text(GTK_ENTRY(v->query))))
            gtk_entry_set_text(GTK_ENTRY(v->query), query ? query : "");
    }
    if (v->mode == 2) {
        // Nested popovers reuse mode 2. A selection refresh on the same
        // content must leave a partially read description in place.
        const char *body = burin_ui_command_text(GTK_CMD_BODY, 0);
        if (g_strcmp0(body, gtk_label_get_text(GTK_LABEL(v->body)))) {
            new_content = TRUE;
            gtk_label_set_text(GTK_LABEL(v->body), body);
        }
    }
    gboolean described = v->mode == 2 && *gtk_label_get_text(GTK_LABEL(v->body));
    gtk_widget_set_visible(v->description, described);
    if (new_content && described)
        gtk_adjustment_set_value(gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(v->description)), 0);
    guint count = burin_ui_command_get(GTK_CMD_COUNT, 0);
    GtkListBox *list = GTK_LIST_BOX(v->list);
    // Reuse rows to preserve GTK focus and pointer grabs during selection.
    for (guint i = 0; i < count; i++) {
        GtkListBoxRow *row = gtk_list_box_get_row_at_index(list, i);
        if (!row) {
            gtk_list_box_insert(list, gtk_label_new(NULL), -1);
            row = gtk_list_box_get_row_at_index(list, i);
            GtkLabel *label = GTK_LABEL(gtk_bin_get_child(GTK_BIN(row)));
            gtk_label_set_xalign(label, 0);
            gtk_label_set_ellipsize(label, PANGO_ELLIPSIZE_END);
            gtk_widget_show_all(GTK_WIDGET(row));
        }
        gboolean enabled = burin_ui_command_get(GTK_CMD_ENABLED, i);
        gtk_widget_set_sensitive(GTK_WIDGET(row), enabled);
        char *name = g_strdup(burin_ui_command_text(GTK_CMD_ITEM, i));
        const char *key = enabled ? burin_ui_command_text(GTK_CMD_SHORTCUT, i) : NULL;
        char *label = g_strconcat(name ? name : "", key && *key ? "    " : "", key, NULL);
        gtk_label_set_text(GTK_LABEL(gtk_bin_get_child(GTK_BIN(row))), label);
        g_free(label);
        g_free(name);
    }
    GtkListBoxRow *extra;
    while ((extra = gtk_list_box_get_row_at_index(list, count)))
        gtk_widget_destroy(GTK_WIDGET(extra));
    // Share the popup height budget without scrolling actions out of reach.
    gtk_scrolled_window_set_max_content_height(GTK_SCROLLED_WINDOW(v->description), count ? 150 : 300);
    gtk_scrolled_window_set_max_content_height(GTK_SCROLLED_WINDOW(v->results), described ? 150 : 300);
    gtk_widget_set_visible(v->results, count != 0);
    GtkListBoxRow *selected = gtk_list_box_get_row_at_index(list, burin_ui_command_get(GTK_CMD_SELECTED, 0));
    gtk_list_box_select_row(list, selected);
    if (!previous) gtk_popover_popup(GTK_POPOVER(v->popup));
    GtkWidget *focused = v->window ? gtk_window_get_focus(GTK_WINDOW(v->window)) : NULL;
    if (previous == v->mode && selected && gtk_widget_is_sensitive(GTK_WIDGET(selected)) &&
        GTK_IS_LIST_BOX_ROW(focused) && gtk_widget_get_parent(focused) == v->list) {
        gtk_widget_grab_focus(GTK_WIDGET(selected));
    } else if (previous != v->mode) {
        if (v->mode == 1) gtk_widget_grab_focus(v->query);
        else if (selected) gtk_widget_grab_focus(GTK_WIDGET(selected));
        else gtk_widget_grab_focus(v->body);
    }
    if (selected) {
        GtkAllocation a;
        gtk_widget_get_allocation(GTK_WIDGET(selected), &a);
        gtk_adjustment_clamp_page(gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(v->results)),
                                  a.y, a.y + a.height);
        g_signal_emit_by_name(gtk_widget_get_accessible(v->list), "active-descendant-changed",
                              gtk_widget_get_accessible(GTK_WIDGET(selected)));
    }
    v->syncing = FALSE;
}

static guint shortcut_key(GdkKeymap *map, const GdkEventKey *event) {
    guint key = gdk_keyval_to_lower(event->keyval);
    // Shift may turn a digit into punctuation. Recover the base digit from
    // this keyboard group, keeping Shift in the model's modifier mask.
    if ((event->state & GDK_SHIFT_MASK) && event->hardware_keycode &&
        !(key <= 127 && g_ascii_isalnum(key))) {
        guint base;
        if (gdk_keymap_translate_keyboard_state(map, event->hardware_keycode,
                event->state & ~GDK_SHIFT_MASK, event->group, &base, NULL, NULL, NULL) &&
            base >= GDK_KEY_0 && base <= GDK_KEY_9)
            return base;
    }
    return key;
}

#ifdef BURIN_GTK_TEST_CLOCK
guint burin_gtk_test_shortcut_key(GdkKeymap *map, const GdkEventKey *event) {
    return shortcut_key(map, event);
}
#endif

static gboolean dispatch_key(GtkWindow *window, GdkEventKey *event, BurinGtkView *v) {
    guint code = event->hardware_keycode;
    if (code >= G_N_ELEMENTS(v->pressed)) code = 0;
    if (event->type == GDK_KEY_RELEASE) {
        v->pressed[code] = FALSE;
        return FALSE;
    }
    GtkWidget *focus = gtk_window_get_focus(window);
    if (!focus && !gtk_widget_get_mapped(v->root)) return FALSE;
    if (focus && focus != v->popup && !gtk_widget_is_ancestor(focus, v->root) &&
        !gtk_widget_is_ancestor(focus, v->popup)) return FALSE;
    if (focus && g_object_get_data(G_OBJECT(focus), "burin-composing")) {
        if (event->keyval == GDK_KEY_Escape) {
            if (GTK_IS_ENTRY(focus)) gtk_entry_reset_im_context(GTK_ENTRY(focus));
            else if (GTK_IS_TEXT_VIEW(focus)) gtk_text_view_reset_im_context(GTK_TEXT_VIEW(focus));
            return TRUE;
        }
        return FALSE;
    }
    guint key = shortcut_key(gdk_keymap_get_for_display(gtk_widget_get_display(GTK_WIDGET(window))), event);
    guint state = event->state;
    guint mods = (state & GDK_SHIFT_MASK ? 256 : 0) |
                 (state & GDK_CONTROL_MASK ? 512 : 0) |
                 (state & GDK_MOD1_MASK ? 1024 : 0) |
                 (state & (GDK_META_MASK | GDK_SUPER_MASK | GDK_MOD4_MASK) ? 2048 : 0);
    switch (key) {
    case GDK_KEY_Return: case GDK_KEY_KP_Enter: key = 13; break;
    case GDK_KEY_Escape: key = 27; break;
    case GDK_KEY_Up: case GDK_KEY_KP_Up: key = 38; break;
    case GDK_KEY_Down: case GDK_KEY_KP_Down: key = 40; break;
    default:
        if (!(mods & (512 | 1024 | 2048)) || key > 127 || !g_ascii_isalnum(key))
            return FALSE;
    }
    if (GTK_IS_EDITABLE(focus) || GTK_IS_TEXT_VIEW(focus)) {
        // Leave caret movement, newlines and IME input to the editor.
        if (!v->mode && !mods && key != 27) return FALSE;
        mods |= 4096;
    }
    if (code && v->pressed[code]) return TRUE;
    if (!v->mode) {
        guint id = focus ? GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(focus), "burin-id")) : 0;
        if (id && !burin_gtk_current(focus, id)) return FALSE;
        burin_ui_command_event(GTK_CMD_FOCUS, id, NULL, 0);
    }
    gboolean handled = command(v, GTK_CMD_KEY, key | mods, NULL);
    if (code && handled && !v->syncing && v->window) v->pressed[code] = TRUE;
    return handled;
}

static gboolean key_event(GtkWidget *widget, GdkEventKey *event, BurinGtkView *v) {
    (void)widget;
    if (!v->window || v->syncing) return FALSE;
    // An effect may destroy the root during nested clicked dispatch.
    GtkWidget *root = g_object_ref(v->root);
    gboolean handled = dispatch_key(GTK_WINDOW(v->window), event, v);
    g_object_unref(root);
    return handled;
}

static gint modal_key(GtkWidget *widget, GdkEventKey *event, gpointer data) {
    BurinGtkView *v = data;
    if (!v->window) return FALSE;
    GtkWidget *top = widget ? gtk_widget_get_toplevel(widget) : NULL;
    if (top != v->window && widget != v->popup &&
        (!widget || !gtk_widget_is_ancestor(widget, v->popup))) return FALSE;
    return key_event(widget, event, v);
}

static gboolean clear_keys(GtkWidget *window, GdkEventFocus *event, BurinGtkView *v) {
    (void)window;
    (void)event;
    memset(v->pressed, 0, sizeof v->pressed);
    return FALSE;
}

static void hierarchy(GtkWidget *root, GtkWidget *old, BurinGtkView *v) {
    (void)old;
    if (v->window) g_signal_handlers_disconnect_by_data(v->window, v);
    GtkWidget *top = gtk_widget_get_toplevel(root);
    v->window = GTK_IS_WINDOW(top) ? top : NULL;
    if (v->window) {
        g_signal_connect(top, "key-press-event", G_CALLBACK(key_event), v);
        g_signal_connect(top, "key-release-event", G_CALLBACK(key_event), v);
        g_signal_connect(top, "focus-out-event", G_CALLBACK(clear_keys), v);
    }
}

static void cleanup(GtkWidget *root, BurinGtkView *v) {
    (void)root;
    v->syncing = TRUE;
    G_GNUC_BEGIN_IGNORE_DEPRECATIONS
    if (v->key_snooper) gtk_key_snooper_remove(v->key_snooper);
    G_GNUC_END_IGNORE_DEPRECATIONS
    if (v->window) g_signal_handlers_disconnect_by_data(v->window, v);
    v->window = NULL;
    if (v->timer) g_source_remove(v->timer);
    if (v->opener) g_object_remove_weak_pointer(G_OBJECT(v->opener), (gpointer *)&v->opener);
    gtk_widget_destroy(v->popup);
    g_object_unref(v->popup);
}

static void setup_commands(GtkWidget *root, BurinGtkView *v) {
    v->popup = g_object_ref_sink(gtk_popover_new(v->scroll));
    gtk_popover_set_position(GTK_POPOVER(v->popup), GTK_POS_BOTTOM);
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    gtk_container_set_border_width(GTK_CONTAINER(box), 8);
    gtk_container_add(GTK_CONTAINER(v->popup), box);
    v->title = burin_gtk_label(NULL, 0);
    v->query = gtk_entry_new();
    v->body = burin_gtk_label(NULL, 0);
    gtk_widget_set_can_focus(v->body, TRUE);
    gtk_label_set_max_width_chars(GTK_LABEL(v->body), 42);
    v->results = gtk_scrolled_window_new(NULL, NULL);
    GtkScrolledWindow *scroller = GTK_SCROLLED_WINDOW(v->results);
    gtk_scrolled_window_set_policy(scroller, GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_max_content_height(scroller, 300);
    gtk_scrolled_window_set_propagate_natural_height(scroller, TRUE);
    gtk_scrolled_window_set_min_content_width(scroller, 240);
    v->list = gtk_list_box_new();
    gtk_container_add(GTK_CONTAINER(scroller), v->list);
    gtk_container_add(GTK_CONTAINER(box), v->title);
    gtk_container_add(GTK_CONTAINER(box), v->query);
    v->description = gtk_scrolled_window_new(NULL, NULL);
    GtkScrolledWindow *description = GTK_SCROLLED_WINDOW(v->description);
    gtk_scrolled_window_set_policy(description, GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_propagate_natural_height(description, TRUE);
    gtk_scrolled_window_set_min_content_width(description, 240);
    gtk_container_add(GTK_CONTAINER(description), v->body);
    gtk_container_add(GTK_CONTAINER(box), v->description);
    gtk_container_add(GTK_CONTAINER(box), v->results);
    gtk_widget_show_all(box);
    atk_object_add_relationship(gtk_widget_get_accessible(v->query), ATK_RELATION_CONTROLLER_FOR,
                                gtk_widget_get_accessible(v->list));

    v->toast = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    v->notice = burin_gtk_label(NULL, 0);
    // The visible stack may return to an older notice. Keep its label out of
    // the live region and publish only the model's newly pushed announcement.
    atk_object_set_role(gtk_widget_get_accessible(v->notice), ATK_ROLE_LABEL);
    v->announcer = gtk_label_new(NULL);
    gtk_widget_set_name(v->announcer, "burin-announcements");
    gtk_widget_set_size_request(v->announcer, 1, 1);
    gtk_box_pack_start(GTK_BOX(v->toast), v->announcer, FALSE, FALSE, 0);
    gtk_widget_show(v->announcer);
    GtkWidget *close = gtk_button_new_from_icon_name("window-close-symbolic", GTK_ICON_SIZE_BUTTON);
    atk_object_set_name(gtk_widget_get_accessible(close), "Dismiss notification");
    gtk_box_pack_start(GTK_BOX(v->toast), v->notice, TRUE, TRUE, 0);
    gtk_container_add(GTK_CONTAINER(v->toast), close);
    gtk_widget_show(v->notice);
    gtk_widget_show(close);
    gtk_widget_set_no_show_all(v->toast, TRUE);
    gtk_box_pack_end(GTK_BOX(root), v->toast, FALSE, TRUE, 0);

    g_signal_connect(root, "hierarchy-changed", G_CALLBACK(hierarchy), v);
    g_signal_connect(root, "destroy", G_CALLBACK(cleanup), v);
    g_signal_connect(close, "clicked", G_CALLBACK(dismiss_notice), v);
    G_GNUC_BEGIN_IGNORE_DEPRECATIONS
    v->key_snooper = gtk_key_snooper_install(modal_key, v);
    G_GNUC_END_IGNORE_DEPRECATIONS
    g_signal_connect(v->popup, "closed", G_CALLBACK(closed), v);
    g_signal_connect(v->query, "changed", G_CALLBACK(query_changed), v);
    g_signal_connect(v->query, "preedit-changed", G_CALLBACK(preedit), NULL);
    g_signal_connect(v->list, "row-activated", G_CALLBACK(choose), v);
    g_signal_connect(v->list, "row-selected", G_CALLBACK(select_row), v);
}

static void burin_gtk_destroyed(GtkWidget *root, BurinGtkView *view) {
    (void)root;
    view->pending = 0;
    g_clear_handle_id(&view->retry, g_source_remove);
    g_clear_pointer(&view->refused, g_hash_table_destroy);
    g_clear_pointer(&view->page, g_free);
}

GtkWidget *burin_component_view(void (*effect)(int, const char *, const char *)) {
    GtkWidget *root = g_object_new(burin_root_get_type(), NULL);
    BurinGtkView *view = g_new0(BurinGtkView, 1);
    view->last_tick = command_now_ms();
    g_object_set_data_full(G_OBJECT(root), "burin-view", view, g_free);
    view->effect = effect;
    view->root = root;
    view->refused = g_hash_table_new_full(NULL, NULL, NULL, burin_gtk_forget);
    g_signal_connect(root, "destroy", G_CALLBACK(burin_gtk_destroyed), view);
    view->message = burin_gtk_label(NULL, 0);
    gtk_widget_set_no_show_all(view->message, TRUE);
    gtk_style_context_add_class(gtk_widget_get_style_context(view->message), GTK_STYLE_CLASS_ERROR);
    view->scroll = gtk_scrolled_window_new(NULL, NULL);
    view->viewport = gtk_viewport_new(NULL, NULL);
    gtk_container_add(GTK_CONTAINER(view->scroll), view->viewport);
    gtk_box_pack_start(GTK_BOX(root), view->message, FALSE, TRUE, 0);
    if (burin_ui_command_get(GTK_CMD_PRESENT, 0)) setup_commands(root, view);
    gtk_box_pack_start(GTK_BOX(root), view->scroll, TRUE, TRUE, 0);
    return root;
}
