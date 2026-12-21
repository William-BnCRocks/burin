// zig cc -target x86_64-windows-gnu -std=c11 -Iinclude -c hosts/windows/burin_components.c
// Link with the Zig ABI, user32 and gdi32. On the UI thread call
// HWND burin_components_create(HWND parent, BurinEffect effect, void *context);
// once, then MoveWindow the returned child to the available client area on
// WM_SIZE. Use IsDialogMessageW(parent, &msg) for Tab traversal. DestroyWindow
// releases the view. The synchronous handler must copy UTF-8 strings before
// returning (body is NULL for external paths). One live tree per UI thread.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <commctrl.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <wchar.h>
#include "burin_components.h"
#include "burin_disclosure.h"
#include <oleacc.h>

typedef void (*BurinEffect)(void *context, int action, const char *path, const char *body);

typedef struct {
    BurinElement s;
    uint64_t owner;
    unsigned next, children;
    RECT box;
    BurinLayout spec;
    unsigned parent;
    RECT clip;
    int preferred, width, natural, height, left, top;
    // Only text metrics follow a retained label. Layout adds its own insets and gaps.
    int text_width, wrap_width, label_height, line_height;
    int offset, limit, wheel;
    int x_offset, x_limit, x_wheel;
    BOOL collapsed, row, tracked;
    WCHAR *text;
    WCHAR font_family[LF_FACESIZE];
    HWND label, control;
    HFONT font;
    HBRUSH brush;
    COLORREF base, bg, fg, edge;
    WNDPROC control_proc;
    BOOL composing, dirty;
    // Every native window of the item already uses font, so a projection
    // need not send WM_SETFONT and disturb its caret, scroll or composition.
    BOOL kept;
    uint32_t choice, selected, options;
    int option_width;
    int requested_height, closed_height;
    int disclosure_state;
    Disclosure *disclosure;
} Item;

enum { Title, Query, Body, Results, Close, Notice, Dismiss, CommandCount };
enum { COMMAND_BASE = 0x7000, COMMAND_TIMER = 1, RETRY_WIDTH = WM_USER + 1 };
typedef struct {
    uint32_t id, role;
    uint64_t owner;
} FocusTarget;

typedef struct {
    HWND widget[CommandCount];
    WNDPROC proc[CommandCount];
    unsigned mode, toast, announced, opener, dismiss_target;
    FocusTarget palette_focus, notice_focus;
    ULONGLONG tick;
    BOOL syncing, composing, stale_query;
    WCHAR pending_high;
    BYTE handled[512];
} Commands;

// The text of a refused or composing edit whose editor the viewport hid.
// Every draft belongs to the page in View.draft_page.
typedef struct {
    uint32_t id;
    uint64_t owner;
    WCHAR *text;
} Draft;

typedef struct {
    Commands commands;
    HWND window;
    BurinEffect effect;
    void *context;
    Item *items;
    unsigned count;
    BurinLayout *tracks;
    float *sizes;
    WCHAR *page;
    unsigned active;
    int dpi, offset, wheel, width, height;
    // Stale when the model's width changed but its projection was not built.
    // Refused when the model kept its width, and a retry is posted after an
    // accepted edit that may have freed the capacity it lacked. Deferred when
    // the latest width still waits for a busy editor or a running update.
    BOOL building, restoring, updating, stale, refused, retry, deferred;
    float offered;
    HWND editor, next_focus;
    // The editor whose native message or save is running, and whether it changed.
    // An editor whose composition ended while a projection was being built.
    HWND editing, ended;
    BOOL changed;
    Draft *drafts;
    unsigned draft_count;
    WCHAR *draft_page;
} View;

static BOOL command_press(View *, UINT);
static BOOL command_key(View *, UINT, WPARAM, LPARAM, BOOL);
static void command_layout(View *);
static void command_refresh(View *);

static int px(View *v, int points) {
    return MulDiv(points, v->dpi, 96);
}

static COLORREF blend(uint32_t rgba, COLORREF under) {
    unsigned a = rgba & 255;
    return RGB(((rgba >> 24) * a + GetRValue(under) * (255-a)) / 255,
               (((rgba >> 16) & 255) * a + GetGValue(under) * (255-a)) / 255,
               (((rgba >> 8) & 255) * a + GetBValue(under) * (255-a)) / 255);
}

static WCHAR *wide(const char *str, BOOL multiline) {
    if (!str) str = "";
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, str, -1, NULL, 0);
    if (!n || n > INT_MAX / 2) return NULL;
    WCHAR *w = calloc((size_t)n * (multiline ? 2 : 1), sizeof *w);
    if (!w || !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, str, -1, w, n)) {
        free(w);
        return NULL;
    }
    if (multiline) {
        int end = n;
        for (int i = 0; i < n; ++i)
            if (w[i] == '\n' && (!i || w[i-1] != '\r')) ++end;
        while (n) {
            WCHAR c = w[--n];
            w[--end] = c;
            if (c == '\n' && (!n || w[n-1] != '\r')) w[--end] = '\r';
        }
    }
    return w;
}

static WCHAR *choice_text(const char *bytes, size_t len) {
    if (!len) return calloc(1, sizeof(WCHAR));
    if (!bytes || len > INT_MAX) return NULL;
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, bytes, (int)len, NULL, 0);
    if (!n) return NULL;
    WCHAR *text = calloc((size_t)n + 1, sizeof *text);
    if (text && !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, bytes, (int)len, text, n)) {
        free(text);
        return NULL;
    }
    return text;
}

// Native checkbox captions interpret & as a mnemonic. Keep the original
// string for measurement and only escape the copy handed to BUTTON.
static WCHAR *checkbox_caption(const WCHAR *text) {
    size_t length = wcslen(text);
    if (length > (SIZE_MAX / sizeof(WCHAR) - 1) / 2) return NULL;
    WCHAR *caption = calloc(length * 2 + 1, sizeof *caption);
    if (!caption) return NULL;
    WCHAR *out = caption;
    for (; *text; ++text) {
        if (*text == L'&') *out++ = L'&';
        *out++ = *text;
    }
    return caption;
}

static void copy_font_family(const char *family, WCHAR out[LF_FACESIZE]) {
    out[0] = 0;
    if (!family) return;
    size_t len = 0;
    BOOL has_content = FALSE;
    for (const unsigned char *p = (const unsigned char *)family; *p; ++p) {
        if (*p < 0x20 || *p == 0x7f) return;
        if (*p > 0x20) has_content = TRUE;
        if (++len > (size_t)(LF_FACESIZE - 1) * 3) return;
    }
    if (!has_content) return;
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, family, (int)len, NULL, 0);
    if (n <= 0 || n >= LF_FACESIZE) return;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, family, (int)len, out, n) != n) {
        out[0] = 0;
        return;
    }
    out[n] = 0;
}

static WCHAR *control_text(HWND h) {
    SetLastError(0);
    int len = GetWindowTextLengthW(h);
    if ((!len && GetLastError()) || len == INT_MAX) return NULL;
    WCHAR *w = calloc((size_t)len + 1, sizeof *w);
    if (w && len && GetWindowTextW(h, w, len+1) != len) {
        free(w);
        return NULL;
    }
    return w;
}

// A rebuild could tear down an editor that is composing or still running its
// own message or save, so a new width waits until it is idle.
static BOOL editor_busy(View *v) {
    if (v->editing) return TRUE;
    for (unsigned i = 0; i < v->count; ++i)
        if (v->items[i].composing) return TRUE;
    return FALSE;
}

// Offer the width again once the message loop resumes, at most once queued.
static void request_width(View *v) {
    if (!v->retry && !v->building) v->retry = PostMessageW(v->window, RETRY_WIDTH, 0, 0);
}

static uint64_t owner_of(uint32_t id) {
    return id ? burin_ui_owner(id) : 0;
}

static BOOL save_edit(Item *it) {
    if (!it->dirty || it->owner != owner_of(it->s.id)) return TRUE;
    WCHAR *w = control_text(it->control);
    if (!w) return FALSE;
    int len = (int)wcslen(w), n = 0;
    for (int i = 0; i < len; ++i)
        if (w[i] != '\r' || w[i+1] != '\n') w[n++] = w[i];
    w[n] = 0;
    int bytes = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w, -1, NULL, 0, NULL, NULL);
    char *str = bytes ? malloc(bytes) : NULL;
    // A resize from inside the model call waits, so this item stays alive.
    View *v = (View *)GetWindowLongPtrW(GetParent(it->control), GWLP_USERDATA);
    HWND prior = v ? v->editing : NULL;
    if (v) v->editing = it->control;
    if (str && WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w, -1, str, bytes, NULL, NULL)
            && burin_ui_edit(it->s.id, str, bytes-1)) it->dirty = FALSE;
    if (v) {
        v->editing = prior;
        // An accepted edit may have freed the capacity a refused width lacked.
        if ((v->refused && !it->dirty) || (v->deferred && !editor_busy(v))) request_width(v);
    }
    free(str);
    free(w);
    return !it->dirty;
}

static BOOL route(View *v, unsigned index, UINT msg, WPARAM wp, LPARAM lp);
static Item *current_item(View *, HWND);

static Disclosure *button_disclosure(Item *it) {
    if (it->s.role != BURIN_SUBMIT || it->disclosure_state < 0) return NULL;
    if (!it->disclosure) it->disclosure = new_disclosure(it->control, it->disclosure_state);
    return it->disclosure;
}

// The BUTTON caption needs && for each literal &, but Windows can strip
// just the first prefix from the accessible name. Annotate the original
// text without changing the native checkbox role or requiring COM at startup.
static void checkbox_name(HWND h, const WCHAR *name) {
    HMODULE lib = LoadLibraryExW(L"ole32.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!lib) return;
    __typeof__(&CoInitializeEx) init = (__typeof__(&CoInitializeEx))GetProcAddress(lib, "CoInitializeEx");
    __typeof__(&CoCreateInstance) create = (__typeof__(&CoCreateInstance))GetProcAddress(lib, "CoCreateInstance");
    __typeof__(&CoUninitialize) finish = (__typeof__(&CoUninitialize))GetProcAddress(lib, "CoUninitialize");
    if (init && create && finish) {
        // Respect a caller that has already selected a different apartment.
        HRESULT result = init(NULL, COINIT_APARTMENTTHREADED);
        if (SUCCEEDED(result) || result == RPC_E_CHANGED_MODE) {
            IAccPropServices *props = NULL;
            if (SUCCEEDED(create(&CLSID_AccPropServices, NULL, CLSCTX_INPROC_SERVER,
                                 &IID_IAccPropServices, (void **)&props))) {
                const MSAAPROPID ids[] = {PROPID_ACC_NAME, Name_Property_GUID};
                if (name) {
                    for (unsigned i = 0; i < ARRAYSIZE(ids); ++i)
                        props->lpVtbl->SetHwndPropStr(props, h, OBJID_CLIENT, CHILDID_SELF, ids[i], name);
                } else {
                    props->lpVtbl->ClearHwndProps(props, h, OBJID_CLIENT, CHILDID_SELF, ids, ARRAYSIZE(ids));
                }
                props->lpVtbl->Release(props);
            }
            if (SUCCEEDED(result)) finish();
        }
    }
    FreeLibrary(lib);
}

static LRESULT CALLBACK control_proc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
    Item *it = (Item *)GetWindowLongPtrW(h, GWLP_USERDATA);
    View *view = (View *)GetWindowLongPtrW(GetParent(h), GWLP_USERDATA);
    if (msg == WM_GETOBJECT && (LONG)lp == UiaRootObjectId) {
        Disclosure *d = button_disclosure(it);
        if (d) return UIA_PROC(d, UiaReturnRawElementProvider)(h, wp, lp, &d->simple);
    }
    if (msg == SET_DISCLOSURE) {
        if (view && !view->building && it->disclosure && (LPARAM)it->disclosure == lp &&
            it->disclosure_state != (int)wp && IsWindowEnabled(h))
            SendMessageW(h, BM_CLICK, 0, 0);
        return 0;
    }
    if (msg == WM_NCDESTROY && it->choice == BURIN_CHECKBOX && wcschr(it->text, L'&'))
        checkbox_name(h, NULL);
    if (msg == WM_NCDESTROY && it->disclosure) {
        Disclosure *d = it->disclosure;
        it->disclosure = NULL;
        update_disclosure(d, -1);
    }
    BOOL editor = it->s.role == BURIN_TEXTAREA;
    if (view && !view->building) {
        if (command_press(view, msg)) return 0;
        if (!it->composing && command_key(view, msg, wp, lp, editor)) return 0;
        if (msg == WM_MOUSEWHEEL && !(wp & MK_SHIFT) && editor) {
            POINT screen = {(short)LOWORD(lp), (short)HIWORD(lp)};
            SCROLLINFO si = {.cbSize = sizeof si, .fMask = SIF_ALL};
            if (WindowFromPoint(screen) == h && GetScrollInfo(h, SB_VERT, &si) &&
                si.nMax > si.nMin && (GET_WHEEL_DELTA_WPARAM(wp) > 0 ?
                si.nPos > si.nMin : si.nPos + (int)si.nPage <= si.nMax))
                return CallWindowProcW(it->control_proc, h, msg, wp, lp);
        }
        if (it->choice != BURIN_SELECT &&
            (msg == WM_MOUSEWHEEL || msg == WM_MOUSEHWHEEL || (msg == WM_KEYDOWN && !editor)) &&
            route(view, (unsigned)(it-view->items), msg, wp, lp)) return 0;
        // Clicking a link focuses its BUTTON before BN_CLICKED reaches the view.
        if (msg == WM_KILLFOCUS && editor) {
            view->editor = h;
            view->next_focus = (HWND)wp;
        }
    }
    if (editor && msg == WM_IME_STARTCOMPOSITION) it->composing = TRUE;
    // One native operation can report several changes, such as the empty text
    // between deleting a selection and inserting its replacement. Save only
    // the outcome, once the outermost message to this editor returns.
    HWND parent = GetParent(h), prior = view ? view->editing : NULL;
    BOOL prior_changed = view && view->changed;
    if (view && editor) {
        view->editing = h;
        view->changed = FALSE;
    }
    LRESULT result = CallWindowProcW(it->control_proc, h, msg, wp, lp);
    if (!editor && msg == WM_GETDLGCODE && (wp == VK_UP || wp == VK_DOWN || wp == VK_LEFT || wp == VK_RIGHT))
        return result | DLGC_WANTARROWS;
    // The message may have moved the editor to a new projection or destroyed
    // it or the view. Resolve it again, only through the same live view.
    if (!view || !editor || !IsWindow(parent) || (View *)GetWindowLongPtrW(parent, GWLP_USERDATA) != view)
        return result;
    BOOL changed = view->changed;
    Item *now = current_item(view, h);
    if (now && (now->control != h || now->s.role != BURIN_TEXTAREA)) now = NULL;
    if (now && msg == WM_IME_ENDCOMPOSITION) {
        now->composing = FALSE;
        now->dirty = changed = TRUE;
    } else if (msg == WM_IME_ENDCOMPOSITION && view->building) view->ended = h;
    view->editing = prior;
    view->changed = prior == h ? prior_changed || changed : prior_changed;
    if (now && changed && prior != h && !now->composing) save_edit(now);
    if (view->deferred && !editor_busy(view)) request_width(view);
    return result;
}

// Drafts may come from secure fields. Erase them before release.
static void forget(WCHAR *text) {
    if (text) SecureZeroMemory(text, wcslen(text) * sizeof *text);
    free(text);
}

// The view owns its drafts and their page, never a copy of the View.
static void drop_draft(View *v, unsigned i) {
    forget(v->drafts[i].text);
    v->drafts[i] = v->drafts[--v->draft_count];
    if (!v->draft_count) {
        free(v->draft_page);
        v->draft_page = NULL;
    }
}

static void drop_drafts(View *v) {
    while (v->draft_count) drop_draft(v, 0);
    free(v->drafts);
    free(v->draft_page);
    v->drafts = NULL;
    v->draft_page = NULL;
}

// Filtered editors still have a model owner, even without a native window.
static void retire_drafts(View *v) {
    for (unsigned i = 0; i < v->draft_count;) {
        Draft *d = &v->drafts[i];
        if (d->owner != owner_of(d->id)) drop_draft(v, i);
        else ++i;
    }
}

// Copy every unsaved edit before a projection can retire its editor. If any
// copy fails, the caller keeps the current view so that no draft is lost.
static BOOL hold_drafts(View *v) {
    unsigned n = 0;
    for (unsigned i = 0; i < v->count; ++i)
        n += v->items[i].s.role == BURIN_TEXTAREA && v->items[i].dirty && v->items[i].control;
    if (!n) return TRUE;
    if (!v->page) return FALSE;
    if (v->draft_page && wcscmp(v->draft_page, v->page)) drop_drafts(v);
    unsigned start = v->draft_count;
    Draft *grown = realloc(v->drafts, (start + n) * sizeof *grown);
    if (!grown) return FALSE;
    v->drafts = grown;
    if (!v->draft_page) {
        size_t size = (wcslen(v->page) + 1) * sizeof *v->page;
        if (!(v->draft_page = malloc(size))) return FALSE;
        memcpy(v->draft_page, v->page, size);
    }
    for (unsigned i = 0; i < v->count; ++i) {
        Item *it = &v->items[i];
        if (it->s.role != BURIN_TEXTAREA || !it->dirty || !it->control) continue;
        WCHAR *text = control_text(it->control);
        if (!text) {
            while (v->draft_count > start) drop_draft(v, v->draft_count - 1);
            if (!v->draft_count) drop_drafts(v);
            return FALSE;
        }
        v->drafts[v->draft_count++] = (Draft){it->s.id, it->owner, text};
    }
    return TRUE;
}

// A returning editor on the same page shows its draft again, still unsaved.
// An editor that survived the projection already shows its own draft.
static void restore_drafts(View *v) {
    retire_drafts(v);
    if (!v->page || !v->draft_page || wcscmp(v->page, v->draft_page)) return;
    for (unsigned i = 0; i < v->draft_count;) {
        Item *it = NULL;
        for (unsigned j = 0; !it && j < v->count; ++j) {
            Item *match = &v->items[j];
            if (match->s.id == v->drafts[i].id && match->owner == v->drafts[i].owner &&
                match->s.role == BURIN_TEXTAREA && match->control)
                it = match;
        }
        if (it && !it->dirty) it->dirty = SetWindowTextW(it->control, v->drafts[i].text);
        if (it && it->dirty) drop_draft(v, i);
        else ++i;
    }
}

static void clear(View *v) {
    for (unsigned i = 0; i < v->count; ++i) {
        Item *it = &v->items[i];
        if (it->control) DestroyWindow(it->control);
        if (it->label) DestroyWindow(it->label);
        if (it->font) DeleteObject(it->font);
        if (it->brush) DeleteObject(it->brush);
        free(it->text);
    }
    free(v->tracks);
    free(v->sizes);
    free(v->page);
    free(v->items);
    v->tracks = NULL;
    v->sizes = NULL;
    v->page = NULL;
    v->active = 0;
    v->items = NULL;
    v->count = 0;
}

static HWND widget(View *v, Item *it, LPCWSTR kind, LPCWSTR text, DWORD style) {
    HWND h = CreateWindowExW(0, kind, text, WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS | style,
        0, 0, 0, 0, v->window, (HMENU)(UINT_PTR)(100 + 2*(it-v->items) + !!it->label),
        GetModuleHandleW(NULL), NULL);
    if (h) {
        SetWindowLongPtrW(h, GWLP_USERDATA, (LONG_PTR)it);
        it->kept = FALSE;
    }
    return h;
}

// Compare the full native value, including CRLF. A clean editor may be
// out of date when the application changed the field through burin_ui_edit.
static BOOL matches_value(HWND h, const WCHAR *value) {
    SetLastError(0);
    int len = GetWindowTextLengthW(h);
    if ((!len && GetLastError()) || len == INT_MAX || (size_t)len != wcslen(value)) return FALSE;
    if (!len) return TRUE;
    WCHAR *live = calloc((size_t)len + 1, sizeof *live);
    if (!live) return FALSE;
    BOOL matches = GetWindowTextW(h, live, len + 1) == len && !wcscmp(live, value);
    free(live);
    return matches;
}

static BOOL same_page(View *v, View *previous) {
    return !previous->page || (v->page && !wcscmp(previous->page, v->page));
}

// The previous item whose control may carry this one, without changing either.
// Fields retain their native selection and undo state across navigation.
// Action controls are reused only within the same page.
static Item *reusable(View *v, View *previous, Item *it, const WCHAR *value) {
    if (!value && (!it->s.id || !same_page(v, previous))) return NULL;
    for (unsigned i = 0; i < previous->count; ++i) {
        Item *old = &previous->items[i];
        if (old->s.role != it->s.role || old->s.id != it->s.id ||
            old->owner != it->owner || old->choice != it->choice ||
            old->s.align != it->s.align || !old->control) continue;
        HWND h = old->control;
        if ((Item *)GetWindowLongPtrW(h, GWLP_USERDATA) != old) return NULL;
        // Password mode is part of a field's identity. Navigation clears
        // passwords, so a refused secure draft never follows a page change.
        BOOL secret = value && burin_ui_password(it->s.id);
        if (value && !(GetWindowLongW(h, GWL_STYLE) & ES_PASSWORD) != !secret) return NULL;
        if (secret && old->dirty && !same_page(v, previous)) return NULL;
        return old;
    }
    return NULL;
}

// Text without a control holds no native state. Keep the window of equal
// text on the same page, so its siblings can be filtered or moved around it.
static Item *reusable_text(View *v, View *previous, Item *it) {
    if (!same_page(v, previous)) return NULL;
    for (unsigned i = 0; i < previous->count; ++i) {
        Item *old = &previous->items[i];
        if (old->label && !old->control && old->s.role == it->s.role && old->s.id == it->s.id &&
            old->owner == it->owner && old->s.align == it->s.align && !wcscmp(old->text, it->text)) return old;
    }
    return NULL;
}

// The first window an item takes brings the previous font. It is still
// current only if nothing that shapes the font changed.
static void take_font(Item *it, Item *old) {
    if (it->font || !old->font) return;
    it->kept = !it->label && !it->control && old->s.font_size == it->s.font_size &&
        old->s.weight == it->s.weight && !wcscmp(old->font_family, it->font_family);
    it->font = old->font;
    old->font = NULL;
}

// Each window is renumbered for its new slot and pointed at its new item,
// so a notification from the previous slot no longer resolves. On failure
// the window stays with the previous item, which retires it, and the caller
// creates a fresh one. No other state has moved by then.
static BOOL move_window(View *v, Item *it, HWND h, Item *old, const WCHAR *text) {
    if (text && !SetWindowTextW(h, text)) return FALSE;
    if (!SetWindowLongPtrW(h, GWLP_ID, 100 + 2*(it-v->items) + (h != old->label && it->label)) ||
        !SetWindowLongPtrW(h, GWLP_USERDATA, (LONG_PTR)it)) return FALSE;
    take_font(it, old);
    return TRUE;
}

static BOOL adopt_label(View *v, Item *it, Item *old) {
    HWND h = old->label;
    BOOL changed = wcscmp(old->text, it->text) != 0;
    if (!h || (Item *)GetWindowLongPtrW(h, GWLP_USERDATA) != old ||
        !move_window(v, it, h, old, changed ? it->text : NULL)) return FALSE;
    if (!changed && it->kept && !it->choice) {
        it->text_width = old->text_width;
        it->wrap_width = old->wrap_width;
        it->label_height = old->label_height;
        it->line_height = old->line_height;
    }
    it->label = h;
    old->label = NULL;
    return TRUE;
}

static BOOL adopt_control(View *v, Item *it, Item *old, const WCHAR *value, const WCHAR *caption) {
    HWND h = old->control;
    // A clean editor shows the model's value. A dirty or composing one keeps
    // its draft. A resize can arrive while the editor still owns either.
    const WCHAR *text = value ? (!old->dirty && !old->composing && !matches_value(h, value) ? value : NULL) :
        caption && wcscmp(old->text, it->text) ? caption : NULL;
    if (!move_window(v, it, h, old, text)) return FALSE;
    it->dirty = old->dirty;
    it->composing = old->composing;
    it->control = h;
    it->control_proc = old->control_proc;
    it->disclosure = old->disclosure;
    old->disclosure = NULL;
    old->control = NULL;
    if (it->disclosure) {
        update_disclosure(it->disclosure, it->disclosure_state);
        if (it->disclosure_state < 0) it->disclosure = NULL;
    }
    if (it->choice == BURIN_CHECKBOX && text) {
        if (wcschr(it->text, L'&')) checkbox_name(h, it->text);
        else if (wcschr(old->text, L'&')) checkbox_name(h, NULL);
    }
    return TRUE;
}

// Whether a retained combo already lists exactly the projected options.
static BOOL listed(Item *it, const BurinChoice *choice) {
    if (SendMessageW(it->control, CB_GETCOUNT, 0, 0) != (LRESULT)choice->count) return FALSE;
    BOOL same = TRUE;
    for (uint32_t i = 0; same && i < choice->count; ++i) {
        size_t len = 0;
        const char *bytes = burin_ui_option_label(it->s.id, i, &len);
        WCHAR *text = bytes ? choice_text(bytes, len) : NULL;
        LRESULT n = text ? SendMessageW(it->control, CB_GETLBTEXTLEN, i, 0) : CB_ERR;
        WCHAR *live = n >= 0 && (size_t)n == wcslen(text) ? calloc((size_t)n + 1, sizeof *live) : NULL;
        same = live && SendMessageW(it->control, CB_GETLBTEXT, i, (LPARAM)live) == n && !wcscmp(live, text);
        free(live);
        free(text);
    }
    return same;
}

// A retained list keeps its native state, such as an open dropdown.
static BOOL populate_select(Item *it, const BurinChoice *choice, BOOL keep) {
    if (choice->count > INT_MAX) return FALSE;
    HWND h = it->control;
    it->options = choice->count;
    if (!keep) {
        SendMessageW(h, CB_RESETCONTENT, 0, 0);
        for (uint32_t i = 0; i < it->options; ++i) {
            size_t len = 0;
            const char *bytes = burin_ui_option_label(it->s.id, i, &len);
            WCHAR *text = bytes ? choice_text(bytes, len) : NULL;
            if (!text) return FALSE;
            // CBS_DROPDOWNLIST copies each string and preserves application order.
            LRESULT index = SendMessageW(h, CB_ADDSTRING, 0, (LPARAM)text);
            free(text);
            if (index != i) return FALSE;
        }
    }
    it->selected = choice->selected < it->options ? choice->selected : UINT32_MAX;
    LRESULT want = it->selected == UINT32_MAX ? CB_ERR : (LRESULT)it->selected;
    if (SendMessageW(h, CB_GETCURSEL, 0, 0) != want &&
        SendMessageW(h, CB_SETCURSEL, (WPARAM)want, 0) != want) return FALSE;
    EnableWindow(h, it->options != 0);
    return TRUE;
}

static BOOL build(View *v, View *previous, const BurinElement *tree, unsigned index, COLORREF base, int depth) {
    if (index >= v->count || depth > 128) return FALSE;
    Item *it = &v->items[index];
    BurinElement s = tree[index];
    it->s = s;
    it->owner = owner_of(s.id);
    if (it->spec.scroll && it->spec.scroll_id) {
        for (unsigned i = 0; i < previous->count; ++i) {
            Item *old = &previous->items[i];
            if (old->spec.scroll_id != it->spec.scroll_id) continue;
            it->offset = old->offset;
            it->wheel = old->wheel;
            it->x_offset = old->x_offset;
            it->x_wheel = old->x_wheel;
            if (previous->active == i) v->active = index;
            break;
        }
    }
    it->s.text = it->s.value = NULL;
    it->next = index + 1;
    it->base = base;
    it->bg = blend(s.background, base);
    it->fg = blend(s.foreground, it->bg);
    it->edge = blend(s.border, it->bg);
    if (index == 0 && !(it->brush = CreateSolidBrush(it->bg))) return FALSE;
    if ((s.role >= BURIN_APP && s.role <= BURIN_CARD) || s.role == BURIN_FORM) {
        while (it->next < v->count) {
            unsigned child = it->next;
            if (tree[child].role == BURIN_END) {
                ++it->next;
                return TRUE;
            }
            v->items[child].parent = index;
            if (!build(v, previous, tree, child, it->bg, depth+1)) return FALSE;
            it->next = v->items[child].next;
            ++it->children;
        }
        return FALSE;
    }
    if (!s.role || s.role > BURIN_SUBMIT) return FALSE;
    BurinChoice choice = {0};
    if (s.role == BURIN_SUBMIT && burin_ui_choice(s.id, &choice)) {
        if (choice.kind != BURIN_CHECKBOX && choice.kind != BURIN_SELECT) return FALSE;
        it->choice = choice.kind;
        it->text = choice_text(choice.label, choice.label_len);
    } else it->text = wide(s.text, FALSE);
    if (!it->text) return FALSE;
    copy_font_family(burin_ui_font_family(&tree[index]), it->font_family);
    if (s.role == BURIN_LINK || s.role == BURIN_SUBMIT) {
        it->disclosure_state = s.role == BURIN_SUBMIT && s.id && !it->choice ?
            burin_ui_disclosure_state(s.id) : -1;
        DWORD style = WS_TABSTOP;
        LPCWSTR kind = L"BUTTON";
        if (it->choice) {
            it->brush = CreateSolidBrush(it->bg);
            if (!it->brush) return FALSE;
        }
        Item *old = reusable(v, previous, it, NULL);
        if (it->choice == BURIN_SELECT) {
            DWORD align = s.align == 1 ? SS_CENTER : s.align == 2 ? SS_RIGHT : SS_LEFT;
            if (!old || !adopt_label(v, it, old))
                it->label = widget(v, it, L"STATIC", it->text, SS_NOPREFIX | align);
            if (!it->label) return FALSE;
            kind = L"COMBOBOX";
            style |= CBS_DROPDOWNLIST | WS_VSCROLL;
        } else if (it->choice == BURIN_CHECKBOX) {
            // Only activation changes the model, including when a draft blocks it.
            style |= BS_CHECKBOX | BS_MULTILINE | BS_NOTIFY |
                (s.align == 1 ? BS_CENTER : s.align == 2 ? BS_RIGHT : BS_LEFT);
        } else style |= BS_OWNERDRAW | BS_NOTIFY;
        WCHAR *escaped = NULL;
        if (it->choice == BURIN_CHECKBOX && wcschr(it->text, L'&')) {
            escaped = checkbox_caption(it->text);
            if (!escaped) return FALSE;
        }
        const WCHAR *caption = it->label ? NULL : (escaped ? escaped : it->text);
        BOOL reused = old && adopt_control(v, it, old, NULL, caption);
        if (!reused) it->control = widget(v, it, kind, caption, style);
        free(escaped);
        if (!reused) {
            if (!it->control) return FALSE;
            it->control_proc = (WNDPROC)SetWindowLongPtrW(it->control, GWLP_WNDPROC, (LONG_PTR)control_proc);
            if (!it->control_proc) return FALSE;
            if (it->choice == BURIN_CHECKBOX && wcschr(it->text, L'&')) checkbox_name(it->control, it->text);
        }
        if (it->choice == BURIN_SELECT) {
            BOOL keep = reused && listed(it, &choice);
            if (keep) {
                it->option_width = old->option_width;
                it->requested_height = old->requested_height;
                it->closed_height = old->closed_height;
            } else it->kept = FALSE;
            return populate_select(it, &choice, keep);
        }
        if (it->choice == BURIN_CHECKBOX)
            SendMessageW(it->control, BM_SETCHECK, choice.checked ? BST_CHECKED : BST_UNCHECKED, 0);
        return TRUE;
    }
    WCHAR *value = NULL;
    if (s.role == BURIN_TEXTAREA && !(value = wide(s.value, TRUE))) return FALSE;
    Item *old = value ? reusable(v, previous, it, value) : reusable_text(v, previous, it);
    it->brush = CreateSolidBrush(it->bg);
    DWORD align = s.align == 1 ? SS_CENTER : s.align == 2 ? SS_RIGHT : SS_LEFT;
    if (!old || !adopt_label(v, it, old))
        it->label = widget(v, it, L"STATIC", it->text, SS_NOPREFIX | align);
    if (!it->label || !it->brush || s.role != BURIN_TEXTAREA) {
        free(value);
        return it->label && it->brush;
    }
    if (old && adopt_control(v, it, old, value, NULL)) {
        free(value);
        return TRUE;
    }
    DWORD mode = burin_ui_password(s.id) ? ES_PASSWORD | ES_AUTOHSCROLL :
        WS_VSCROLL | ES_MULTILINE | ES_AUTOVSCROLL | ES_WANTRETURN;
    it->control = widget(v, it, L"EDIT", value, WS_TABSTOP | mode |
        (s.align == 1 ? ES_CENTER : s.align == 2 ? ES_RIGHT : ES_LEFT));
    free(value);
    if (!it->control) return FALSE;
    SendMessageW(it->control, EM_SETLIMITTEXT, 0x7ffffffe, 0);
    it->control_proc = (WNDPROC)SetWindowLongPtrW(it->control, GWLP_WNDPROC, (LONG_PTR)control_proc);
    return it->control_proc != NULL;
}

static HFONT make_font(View *v, const Item *it, LPCWSTR face) {
    return CreateFontW(-px(v, it->s.font_size), 0, 0, 0, it->s.weight,
        FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0, DEFAULT_QUALITY, 0, face);
}

static HFONT resolve_font(View *v, HDC dc, const Item *it) {
    if (dc && it->font_family[0]) {
        // Private memory fonts are not enumerable. Check the realized face
        // on this device rather than trusting CreateFontW's substitution.
        HFONT custom = make_font(v, it, it->font_family);
        if (custom) {
            HGDIOBJ prev = SelectObject(dc, custom);
            WCHAR actual[LF_FACESIZE + 1] = {0};
            if (prev && prev != HGDI_ERROR) {
                int n = GetTextFaceW(dc, LF_FACESIZE + 1, actual);
                SelectObject(dc, prev);
                if (n > 0 && n <= LF_FACESIZE &&
                    CompareStringOrdinal(actual, -1, it->font_family, -1, TRUE) == CSTR_EQUAL)
                    return custom;
            }
            DeleteObject(custom);
        }
    }
    return make_font(v, it, L"Segoe UI");
}

// Measure the combo's own copies only when the font changes. No projection
// pointers survive the build, and ordinary resizing needs no scratch space.
static int option_width(HDC dc, Item *it) {
    int width = 0;
    if (!dc || !it->options) return 0;
    LRESULT longest = 0;
    for (uint32_t i = 0; i < it->options; ++i) {
        LRESULT n = SendMessageW(it->control, CB_GETLBTEXTLEN, i, 0);
        if (n > longest) longest = n;
    }
    if (!longest || longest > INT_MAX) return 0;
    WCHAR *text = calloc((size_t)longest + 1, sizeof *text);
    if (!text) return 0;
    HGDIOBJ old = SelectObject(dc, it->font);
    for (uint32_t i = 0; i < it->options; ++i) {
        LRESULT n = SendMessageW(it->control, CB_GETLBTEXT, i, (LPARAM)text);
        SIZE size;
        if (n > 0 && GetTextExtentPoint32W(dc, text, (int)n, &size)) width = max(width, size.cx);
    }
    SelectObject(dc, old);
    free(text);
    return width;
}

static void fonts(View *v) {
    int old_dpi = v->dpi;
    v->dpi = GetDpiForWindow(v->window);
    BOOL rescaled = old_dpi && old_dpi != v->dpi;
    if (rescaled) {
        v->offset = MulDiv(v->offset, v->dpi, old_dpi);
        for (unsigned i = 0; i < v->count; ++i) {
            v->items[i].offset = MulDiv(v->items[i].offset, v->dpi, old_dpi);
            v->items[i].x_offset = MulDiv(v->items[i].x_offset, v->dpi, old_dpi);
        }
    }
    HDC dc = NULL;
    BOOL tried_dc = FALSE;
    for (unsigned i = 0; i < v->count; ++i) {
        Item *it = &v->items[i];
        BOOL kept = it->kept && !rescaled;
        it->kept = FALSE;
        if (!it->text || kept) continue;
        it->text_width = it->wrap_width = 0;
        if ((it->font_family[0] || it->choice == BURIN_SELECT) && !tried_dc) {
            dc = GetDC(v->window);
            tried_dc = TRUE;
        }
        HFONT old = it->font;
        it->font = resolve_font(v, dc, it);
        if (it->label) SendMessageW(it->label, WM_SETFONT, (WPARAM)it->font, TRUE);
        if (it->control) SendMessageW(it->control, WM_SETFONT, (WPARAM)it->font, TRUE);
        if (it->choice == BURIN_SELECT) {
            it->requested_height = 0;
            it->option_width = option_width(dc, it) + GetSystemMetricsForDpi(SM_CXVSCROLL, v->dpi) + px(v, 12);
            SendMessageW(it->control, CB_SETDROPPEDWIDTH, it->option_width, 0);
        }
        if (old) DeleteObject(old);
    }
    if (dc) ReleaseDC(v->window, dc);
}

#define TEXT_FLAGS (DT_WORDBREAK | DT_EDITCONTROL | DT_NOPREFIX)

// Scratch is shared by all sibling groups. Consume the solution before
// descending. Round cumulative edges so fractional DPI cannot drift per cell.
#define CHILDREN(j) for (unsigned j = index+1; j < it->next-1; j = v->items[j].next)

static int inset(View *v, Item *it) {
    return px(v, it->s.padding + it->s.border_width);
}

static int distribute(View *v, unsigned index, BOOL horizontal, int available) {
    Item *it = &v->items[index];
    int gap = px(v, it->s.gap);
    float scale = v->dpi / 96.0f;
    unsigned n = 0;
    CHILDREN(j) {
        Item *child = &v->items[j];
        v->tracks[n] = child->spec;
        v->sizes[n++] = (horizontal ? child->preferred : child->natural) / scale;
    }
    int gaps = gap * ((int)n-1);
    float room = available < 0 ? -1 : max(0, available-gaps) / scale;
    BOOL solved = burin_ui_distribute(v->tracks, v->sizes, n, room);
    float sum = 0;
    int edge = 0;
    n = 0;
    CHILDREN(j) {
        Item *child = &v->items[j];
        sum += solved ? v->sizes[n] * scale : (horizontal ? child->preferred : child->natural);
        int next = (int)(sum + 0.5f);
        if (horizontal) child->width = next-edge;
        else child->height = next-edge;
        edge = next;
        ++n;
    }
    return edge + gaps;
}

static void preferred(View *v, HDC dc, unsigned index) {
    Item *it = &v->items[index];
    it->collapsed = (int64_t)v->width * 96 < (int64_t)it->spec.collapse_below * v->dpi;
    it->row = !it->collapsed && (it->s.role == BURIN_ROW || it->s.role == BURIN_NAV);
    it->tracked = !it->collapsed && it->children && v->items[index+1].spec.tracked;
    int width = 0;
    if (it->text) {
        width = it->text_width;
        if (!width) {
            RECT r = {0};
            HGDIOBJ old = SelectObject(dc, it->font);
            int drawn = DrawTextW(dc, it->text, -1, &r, DT_CALCRECT | DT_NOPREFIX);
            SelectObject(dc, old);
            width = r.right;
            if (it->label && !it->choice && old && old != HGDI_ERROR && drawn)
                it->text_width = width;
        }
        if (it->choice == BURIN_CHECKBOX) width += GetSystemMetricsForDpi(SM_CXMENUCHECK, v->dpi) + px(v, 6);
        if (it->choice == BURIN_SELECT) width = max(width, it->option_width);
    } else {
        CHILDREN(j) {
            preferred(v, dc, j);
            int w = v->items[j].preferred;
            if (it->row) width += w + (j == index+1 ? 0 : px(v, it->s.gap));
            else width = max(width, w);
        }
        if (it->row && it->tracked) width = distribute(v, index, TRUE, -1);
    }
    it->preferred = width + 2*inset(v, it);
}

static int requested(View *v, Item *it) {
    if (it->collapsed) return -1;
    if (it->spec.viewport) return v->height;
    return it->spec.height ? px(v, it->spec.height) : -1;
}

// Resolve widths first. Wrapped text and nested groups then supply the
// intrinsic heights for vertical tracks, even under an unconstrained parent.
static void measure(View *v, HDC dc, unsigned index) {
    Item *it = &v->items[index];
    int pad = inset(v, it), gap = px(v, it->s.gap);
    int inner = max(0, it->width-2*pad), used = 0;
    if (it->text) {
        if (it->choice == BURIN_CHECKBOX) inner -= GetSystemMetricsForDpi(SM_CXMENUCHECK, v->dpi) + px(v, 6);
        int wrap = max(1, inner);
        if (it->wrap_width != wrap) {
            RECT r = {0, 0, wrap, 0};
            HGDIOBJ old = SelectObject(dc, it->font);
            int drawn = DrawTextW(dc, it->text, -1, &r, TEXT_FLAGS | DT_CALCRECT);
            TEXTMETRICW tm = {0};
            BOOL measured = GetTextMetricsW(dc, &tm);
            SelectObject(dc, old);
            BOOL valid = old && old != HGDI_ERROR && drawn && measured;
            it->wrap_width = it->label && !it->choice && valid ? wrap : 0;
            it->line_height = tm.tmHeight;
            it->label_height = max(tm.tmHeight, r.bottom);
        }
        used = it->label_height;
        if (it->choice == BURIN_CHECKBOX) used = max(used, GetSystemMetricsForDpi(SM_CYMENUCHECK, v->dpi));
        if (it->choice == BURIN_SELECT)
            used += gap + (int)SendMessageW(it->control, CB_GETITEMHEIGHT, (WPARAM)-1, 0) + px(v, 10);
        if (it->s.role == BURIN_TEXTAREA) used += gap + 3*it->line_height;
    } else if (it->children) {
        // The app's optional maximum centres its children in the padded width.
        int x = pad, limit = index ? 0 : px(v, burin_ui_max_width());
        if (limit && limit < inner) {
            x += (inner - limit)/2;
            inner = limit;
        }
        int cell = (inner + gap)/(int)it->children - gap;
        if (!it->spec.arranged && cell < px(v, 80)) it->row = FALSE;
        int extent = it->row && it->tracked ? distribute(v, index, TRUE, inner) : inner;
        it->x_limit = it->spec.scroll ? max(0, extent - inner) : 0;
        if (it->x_limit) it->x_offset = min(it->x_offset, it->x_limit);
        CHILDREN(j) {
            Item *child = &v->items[j];
            if (!it->row) child->width = inner;
            else if (!it->tracked) child->width = max(0, cell);
            child->left = x;
            measure(v, dc, j);
            if (it->row) {
                x += child->width + gap;
                used = max(used, child->natural);
            } else used += child->natural + (j == index+1 ? 0 : gap);
        }
        if (!it->row && it->tracked) used = distribute(v, index, FALSE, -1);
    }
    int h = requested(v, it);
    it->natural = h >= 0 ? h : max(px(v, it->s.min_height), used+2*pad);
}

static void allocate_height(View *v, unsigned index, int height, BOOL constrained) {
    Item *it = &v->items[index];
    it->height = height;
    if (!it->children) return;
    int pad = inset(v, it), gap = px(v, it->s.gap);
    int inner = max(0, height-2*pad), used = 0;
    if (it->tracked && !it->row)
        distribute(v, index, FALSE, constrained ? inner : -1);
    CHILDREN(j) {
        Item *child = &v->items[j];
        BOOL stretch = it->row && it->spec.arranged && requested(v, child) < 0;
        if (it->row || !it->tracked) child->height = child->natural;
        if (stretch && (!it->spec.scroll || child->spec.scroll || child->natural < inner))
            child->height = inner;
        if (it->row) used = max(used, child->height);
        else used += child->height + (j == index+1 ? 0 : gap);
    }
    it->limit = it->spec.scroll && !it->collapsed ? max(0, used-inner) : 0;
    // A collapsed group temporarily has no local range. Keep its saved
    // offset for a later expansion, without translating the document flow.
    if (it->limit) it->offset = min(it->offset, it->limit);
    int y = pad;
    CHILDREN(j) {
        Item *child = &v->items[j];
        int slack = max(0, inner - (it->row ? child->height : used));
        child->top = y + (it->s.align == 1 ? slack/2 : it->s.align == 2 ? slack : 0);
        if (!it->row) y += child->height + gap;
        allocate_height(v, j, child->height, requested(v, child) >= 0 ||
            (it->row ? it->spec.arranged : it->tracked));
    }
}

// Compare in parent coordinates. Windows can reposition a child between layouts.
static BOOL placed(HWND h, RECT r, int width, int height) {
    RECT actual;
    HWND parent = GetParent(h);
    if (!parent || !GetWindowRect(h, &actual)) return FALSE;
    SetLastError(0);
    if (!MapWindowPoints(NULL, parent, (POINT *)&actual, 2) && GetLastError()) return FALSE;
    return actual.left == r.left && actual.top == r.top &&
        actual.right-actual.left == width && actual.bottom-actual.top == height;
}

// Regions are local to the child and govern both painting and hit testing.
// An empty region is different from a window without a region.
static void clip_window(HWND h, RECT r, RECT clip) {
    RECT visible, current;
    BOOL inside = IntersectRect(&visible, &r, &clip);
    if (inside) OffsetRect(&visible, -r.left, -r.top);
    int kind = GetWindowRgnBox(h, &current);
    if (inside ? kind == SIMPLEREGION && EqualRect(&visible, &current) : kind == NULLREGION) return;
    HRGN region = CreateRectRgnIndirect(&visible);
    if (region && !SetWindowRgn(h, region, FALSE)) DeleteObject(region);
}

static void move_clipped(HWND h, RECT r, RECT clip) {
    int width = max(1, r.right-r.left), height = max(1, r.bottom-r.top);
    if (!placed(h, r, width, height)) MoveWindow(h, r.left, r.top, width, height, FALSE);
    clip_window(h, r, clip);
}

// MoveWindow takes the expanded height, but GetWindowRect reports the closed
// combo. Remember that pair only for a successful move of this control.
static void move_combo(Item *it, RECT r) {
    HWND h = it->control;
    r.bottom += (int)min(it->options, 8u) * (int)SendMessageW(h, CB_GETITEMHEIGHT, 0, 0);
    int width = max(1, r.right-r.left), height = max(1, r.bottom-r.top);
    if (height != it->requested_height || !placed(h, r, width, it->closed_height)) {
        RECT actual;
        it->requested_height = 0;
        if (MoveWindow(h, r.left, r.top, width, height, FALSE) && GetWindowRect(h, &actual)) {
            it->requested_height = height;
            it->closed_height = actual.bottom-actual.top;
        }
    }
    clip_window(h, r, it->clip);
}

static void place(View *v, unsigned index, int x, int y, RECT clip) {
    Item *it = &v->items[index];
    x += it->left;
    y += it->top;
    RECT r = it->box = (RECT){x, y, x+it->width, y+it->height};
    IntersectRect(&it->clip, &r, &clip);
    if (!it->text) {
        if (it->x_limit) x -= it->x_offset;
        if (it->limit) y -= it->offset;
        CHILDREN(j) place(v, j, x, y, it->clip);
        return;
    }
    if (it->label) {
        int pad = inset(v, it);
        InflateRect(&r, -pad, -pad);
        int top = it->control ? r.top : (r.top+r.bottom-it->label_height)/2;
        RECT label = {r.left, top, r.right, top+it->label_height};
        move_clipped(it->label, label, it->clip);
        r.top += it->label_height + px(v, it->s.gap);
    }
    if (it->choice == BURIN_SELECT) move_combo(it, r);
    else if (it->control) move_clipped(it->control, r, it->clip);
}
#undef CHILDREN

static void position(View *v, int offset) {
    SCROLLINFO si = {sizeof si, SIF_RANGE | SIF_PAGE | SIF_POS | SIF_DISABLENOSCROLL,
                     0, max(0, v->items->height-1), (UINT)v->height, offset, 0};
    v->offset = SetScrollInfo(v->window, SB_VERT, &si, TRUE);
    place(v, 0, 0, -v->offset, (RECT){0, 0, v->width, v->height});
    command_layout(v);
    RedrawWindow(v->window, NULL, NULL, RDW_INVALIDATE | RDW_ALLCHILDREN);
}

static void arrange(View *v, int offset) {
    if (!v->count || v->building) return;
    RECT r;
    GetClientRect(v->window, &r);
    v->width = v->items->width = r.right;
    v->height = r.bottom;
    HDC dc = GetDC(v->window);
    if (!dc) return;
    preferred(v, dc, 0);
    measure(v, dc, 0);
    allocate_height(v, 0, v->items->natural, FALSE);
    ReleaseDC(v->window, dc);
    position(v, offset);
}

static unsigned pane_at(View *v, POINT pt) {
    for (unsigned i = v->count; i-- > 0;)
        if ((v->items[i].limit || v->items[i].x_limit) && PtInRect(&v->items[i].clip, pt)) return i;
    return 0;
}

static BOOL route(View *v, unsigned index, UINT msg, WPARAM wp, LPARAM lp) {
    if (v->building || !v->count) return FALSE;
    int delta = 0;
    BOOL wheel = msg == WM_MOUSEWHEEL || msg == WM_MOUSEHWHEEL;
    BOOL horizontal = wheel ? msg == WM_MOUSEHWHEEL || (wp & MK_SHIFT) : wp == VK_LEFT || wp == VK_RIGHT;
    if (wheel) {
        POINT pt = {(short)LOWORD(lp), (short)HIWORD(lp)};
        ScreenToClient(v->window, &pt);
        index = pane_at(v, pt);
        // Tilt-wheel positive is right, Shift+wheel-down is also right.
        delta = GET_WHEEL_DELTA_WPARAM(wp) * (msg == WM_MOUSEHWHEEL ? 1 : -1);
    } else {
        switch (wp) {
        case VK_HOME: case VK_PRIOR: case VK_UP: case VK_LEFT: delta = -1; break;
        case VK_END: case VK_NEXT: case VK_DOWN: case VK_RIGHT: delta = 1; break;
        default: return FALSE;
        }
    }
    for (;;) {
        Item *it = &v->items[index];
        int limit = horizontal ? it->x_limit : index ? it->limit : max(0, it->height-v->height);
        int *offset = horizontal ? &it->x_offset : index ? &it->offset : &v->offset;
        if ((delta < 0 && *offset > 0 && limit) || (delta > 0 && *offset < limit)) {
            if (wheel) {
                int *remainder = horizontal ? &it->x_wheel : index ? &it->wheel : &v->wheel;
                *remainder += delta;
                *offset += *remainder / WHEEL_DELTA * px(v, 48);
                *remainder %= WHEEL_DELTA;
            } else if (wp == VK_HOME || wp == VK_END) *offset = delta < 0 ? 0 : limit;
            else if (wp == VK_PRIOR || wp == VK_NEXT) *offset += delta * (index ? it->height : v->height);
            else *offset += delta * px(v, 16);
            *offset = max(0, min(*offset, limit));
            position(v, v->offset);
            return TRUE;
        }
        if (!index) return TRUE;
        index = it->parent;
    }
}

static void reveal(View *v, unsigned index) {
    RECT r = v->items[index].box;
    BOOL moved = FALSE;
    while (index) {
        index = v->items[index].parent;
        Item *it = &v->items[index];
        if (it->x_limit) {
            int delta = min(r.left-it->box.left, max(0, r.right-it->box.right));
            int next = max(0, min(it->x_limit, it->x_offset+delta));
            OffsetRect(&r, it->x_offset-next, 0);
            moved |= next != it->x_offset;
            it->x_offset = next;
        }
        if (index && !it->limit) continue;
        int top = index ? it->box.top : 0;
        int bottom = index ? it->box.bottom : v->height;
        int delta = min(r.top-top, max(0, r.bottom-bottom));
        int *offset = index ? &it->offset : &v->offset;
        int limit = index ? it->limit : max(0, it->height-v->height);
        int next = max(0, min(limit, *offset+delta));
        OffsetRect(&r, 0, *offset-next);
        moved |= next != *offset;
        *offset = next;
    }
    if (moved) position(v, v->offset);
}

static void box(View *v, HDC dc, Item *it, RECT r, BOOL pressed) {
    int radius = px(v, it->s.radius), border = px(v, it->s.border_width);
    HGDIOBJ pen = SelectObject(dc, GetStockObject(NULL_PEN));
    HGDIOBJ brush = SelectObject(dc, GetStockObject(DC_BRUSH));
    if (border) {
        SetDCBrushColor(dc, it->edge);
        RoundRect(dc, r.left, r.top, r.right+1, r.bottom+1, radius*2, radius*2);
        InflateRect(&r, -border, -border);
        radius = max(0, radius-border);
    }
    SetDCBrushColor(dc, pressed ? it->fg : it->bg);
    if (!IsRectEmpty(&r)) RoundRect(dc, r.left, r.top, r.right+1, r.bottom+1, radius*2, radius*2);
    SelectObject(dc, brush);
    SelectObject(dc, pen);
}

// Notifications may outlive a page. Resolve only children of the current
// tree, never an arbitrary or retired window's user data.
static Item *current_item(View *v, HWND child) {
    if (v->building || !child || GetParent(child) != v->window) return NULL;
    unsigned slot = (unsigned)GetDlgCtrlID(child) - 100u;
    if (slot / 2 >= v->count) return NULL;
    Item *it = &v->items[slot / 2];
    return child == it->control || child == it->label ? it : NULL;
}

static void button(View *v, Item *it, DRAWITEMSTRUCT *d) {
    HDC dc = d->hDC;
    int saved = SaveDC(dc);
    RECT r = d->rcItem;
    BOOL pressed = d->itemState & ODS_SELECTED;
    SetDCBrushColor(dc, it->base);
    FillRect(dc, &r, GetStockObject(DC_BRUSH));
    box(v, dc, it, r, pressed);
    if (d->itemState & ODS_FOCUS) {
        InflateRect(&r, -2, -2);
        DrawFocusRect(dc, &r);
    }
    r = d->rcItem;
    int pad = px(v, it->s.padding + it->s.border_width);
    InflateRect(&r, -pad, -pad);
    SelectObject(dc, it->font);
    SetTextColor(dc, pressed ? it->bg : it->fg);
    SetBkMode(dc, TRANSPARENT);
    RECT measured = r;
    int h = DrawTextW(dc, it->text, -1, &measured, TEXT_FLAGS | DT_CALCRECT);
    r.top += (r.bottom-r.top-h)/2;
    DrawTextW(dc, it->text, -1, &r, TEXT_FLAGS |
        (it->s.align == 1 ? DT_CENTER : it->s.align == 2 ? DT_RIGHT : DT_LEFT));
    RestoreDC(dc, saved);
}

static void error(View *v, LPCWSTR message) {
    MessageBoxW(v->window, message, L"Burin", MB_OK | MB_ICONWARNING);
}

// End a composition that ended during the projection, once, and only for the
// same editor if it survived into the new tree.
static void end_composition(View *v) {
    HWND h = v->ended;
    v->ended = NULL;
    Item *it = current_item(v, h);
    if (!it || it->control != h || it->s.role != BURIN_TEXTAREA || !it->composing) return;
    it->composing = FALSE;
    it->dirty = TRUE;
    save_edit(it);
}

// Keep native Tab order, and the label that names each field, in document
// order. Only windows out of place move, so an unchanged order sends nothing.
static void restack(View *v) {
    HWND last = NULL;
    for (unsigned i = 0; i < v->count; ++i) {
        HWND pair[] = {v->items[i].label, v->items[i].control};
        for (unsigned k = 0; k < 2; ++k) {
            if (!pair[k]) continue;
            if (last && GetWindow(pair[k], GW_HWNDPREV) != last)
                SetWindowPos(pair[k], last, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
            last = pair[k];
        }
    }
}

// A view whose projection failed stays stale, reported once, and retries
// on the next layout.
static BOOL project(View *v, BOOL activation) {
    BOOL was_stale = v->stale;
    if (!hold_drafts(v)) {
        if (!was_stale) error(v, L"Could not keep the unsaved text of a field. The layout was not updated.");
        v->stale = TRUE;
        return FALSE;
    }
    v->stale = FALSE;
    v->building = TRUE;
    View previous = *v;
    HWND restore = activation && v->next_focus && v->next_focus == GetFocus() ? v->editor : NULL;
    v->editor = v->next_focus = NULL;
    v->items = NULL;
    v->tracks = NULL;
    v->sizes = NULL;
    v->page = NULL;
    v->active = 0;
    v->count = 0;
    uint32_t count = 0;
    const BurinElement *tree = burin_ui_elements(&count);
    if (tree && count && tree->role == BURIN_APP && (v->items = calloc(count, sizeof(Item)))) {
        const BurinLayout *specs = burin_ui_layouts();
        v->count = count;
        for (unsigned i = 0; i < count; ++i) {
            if (specs) v->items[i].spec = specs[i];
            if (tree[i].role == BURIN_PAGE && !v->page) v->page = wide(tree[i].value, FALSE);
        }
        // Drafts belong to their page. Retire them before any editor can return.
        if (v->page && v->draft_page && wcscmp(v->page, v->draft_page)) drop_drafts(v);
        v->tracks = calloc(count, sizeof *v->tracks);
        v->sizes = calloc(count, sizeof *v->sizes);
        if (!v->page || !v->tracks || !v->sizes || !build(v, &previous, tree, 0, GetSysColor(COLOR_WINDOW), 0) || v->items->next != count)
            clear(v);
    }
    BOOL navigation = v->count && previous.page && (!v->page || wcscmp(v->page, previous.page));
    if (navigation) {
        v->offset = v->wheel = 0;
        v->commands.palette_focus = v->commands.notice_focus = (FocusTarget){0};
    }
    clear(&previous);
    restack(v);
    restore_drafts(v);
    fonts(v);
    v->building = FALSE;
    end_composition(v);
    if (!v->count) {
        command_refresh(v);
        InvalidateRect(v->window, NULL, TRUE);
        if (!was_stale) error(v, L"Could not display the component tree.");
        v->stale = TRUE;
        return FALSE;
    }
    arrange(v, v->offset);
    command_refresh(v);
    Item *editor = current_item(v, restore);
    if (editor && editor->s.role == BURIN_TEXTAREA) {
        v->restoring = !navigation;
        SetFocus(restore);
        v->restoring = FALSE;
    }
    return TRUE;
}

// The usable logical width. The child client excludes the native scrollbar.
// WM_SIZE's packed dimensions are truncated and unavailable during creation
// or DPI changes.
static BOOL usable_width(View *v, float *width) {
    RECT client;
    UINT dpi = GetDpiForWindow(v->window);
    if (!dpi || !GetClientRect(v->window, &client) || client.right <= 0) return FALSE;
    *width = client.right * 96.0f / dpi;
    return TRUE;
}

static BOOL update_view(View *v, BOOL force) {
    UINT dpi = GetDpiForWindow(v->window);
    float width = 0;
    BOOL measured = usable_width(v, &width);
    if (v->building || v->updating) {
        if (measured && width != v->offered) v->deferred = TRUE;
        return TRUE;
    }
    // Keep a busy editor mounted. Only the latest width is offered later.
    if (!force && editor_busy(v)) {
        v->deferred = TRUE;
        if (dpi && dpi != (UINT)v->dpi) fonts(v);
        arrange(v, v->offset);
        return TRUE;
    }
    v->updating = TRUE;
    v->deferred = FALSE;
    BOOL changed = FALSE;
    if (measured) {
        v->offered = width;
        changed = burin_ui_set_viewport_width(width);
        v->refused = !changed && burin_ui_viewport_width() != width;
    }
    BOOL ok = TRUE;
    // A stale view retries once per layout.
    if (force || changed || v->stale) {
        ok = project(v, force);
    } else {
        if (dpi && dpi != (UINT)v->dpi) fonts(v);
        arrange(v, v->offset);
    }
    v->updating = FALSE;
    if (v->deferred && !editor_busy(v)) request_width(v);
    return ok;
}

// A projected palette trigger only opens commands, like the palette key, so a
// rejected draft stays dirty in its editor without blocking it. Every other
// action, including a command's target, still requires every visible draft to
// save. A hidden draft blocks only a submission that includes its editor, so
// the last saved value is never sent in its place.
static void activate(View *v, uint32_t id) {
    BOOL palette = burin_ui_is_palette_button(id);
    for (unsigned i = 0; i < v->count; ++i) {
        Item *it = &v->items[i];
        if (it->composing) {
            SetFocus(it->control);
            return;
        }
        if (!palette && !save_edit(it)) {
            SetFocus(it->control);
            error(v, L"Could not save the field. Check the text and its length.");
            return;
        }
    }
    retire_drafts(v);
    for (unsigned i = 0; !palette && i < v->draft_count; ++i) {
        if (burin_ui_submits_editor(id, v->drafts[i].id)) {
            error(v, L"A hidden field has text that could not be saved. "
                     L"Resize the window to show the field, then correct it.");
            return;
        }
    }
    // Navigation measures its destination at the view's current width and
    // commits both together. Other actions ignore the width.
    float width;
    int action = usable_width(v, &width) ? burin_ui_activate_at_width(id, width) : burin_ui_activate(id);
    switch (action) {
    case 0: break;
    case 1: update_view(v, TRUE); break;
    case 4: command_refresh(v); break;
    case 2: case 3:
        v->effect(v->context, action, burin_ui_path(), action == 3 ? burin_ui_body() : NULL);
        break;
    case -2: error(v, L"Complete all required fields."); break;
    case -3: error(v, L"The content is too large."); break;
    default: error(v, L"Invalid action."); break;
    }
}

// Commands use the same model as the other hosts. Only the edit control owns
// a draft while IME composition is active. All result identity stays in Zig.
// Triggers are ordinary app controls, so any opener may be absent.
static HWND command_target(View *v, uint32_t id) {
    if (id) for (unsigned i = 0; i < v->count; ++i)
        if (v->items[i].s.id == id && v->items[i].control) return v->items[i].control;
    return NULL;
}

static FocusTarget focus_target(View *v, uint32_t id) {
    Item *it = current_item(v, command_target(v, id));
    return it ? (FocusTarget){id, it->s.role, it->owner} : (FocusTarget){0};
}

static void command_focus(View *v, FocusTarget target) {
    HWND h = command_target(v, target.id);
    Item *it = current_item(v, h);
    SetFocus(it && it->s.role == target.role && it->owner == target.owner &&
        target.owner == owner_of(target.id) && IsWindowEnabled(h) ? h : v->window);
}

// The control's rectangle in view coordinates. Nonzero when some of it lies
// inside both the view client and its layout clip, regardless of whether the
// window station currently shows the view.
static BOOL anchor_area(View *v, const Item *it, RECT *r) {
    RECT client = {0, 0, v->width, v->height}, seen;
    if (!it || !it->control || !GetWindowRect(it->control, r)) return FALSE;
    MapWindowPoints(NULL, v->window, (POINT *)r, 2);
    return IntersectRect(&seen, r, &client) && IntersectRect(&seen, &seen, &it->clip);
}

// Anchor to the opener, else the focused control, else the view itself.
static BOOL command_anchor(View *v, uint32_t id, RECT *r) {
    Item *candidates[] = {current_item(v, command_target(v, id)), current_item(v, GetFocus())};
    for (int i = 0; i < 2; ++i) {
        Item *it = candidates[i];
        if (it && it->control && IsWindowVisible(it->control) && anchor_area(v, it, r)) return TRUE;
    }
    return FALSE;
}

static void command_place(HWND h, int x, int y, int w, int height) {
    SetWindowPos(h, HWND_TOP, x, y, max(1, w), max(1, height), SWP_NOACTIVATE | SWP_SHOWWINDOW);
}

static int command_lines(View *v, HWND h, int width) {
    int n = GetWindowTextLengthW(h);
    if (!n) return 0;
    WCHAR *s = calloc((size_t)n + 1, sizeof *s);
    if (!s) return px(v, 32);
    GetWindowTextW(h, s, n+1);
    HDC dc = GetDC(h);
    HGDIOBJ old = SelectObject(dc, (HFONT)SendMessageW(h, WM_GETFONT, 0, 0));
    RECT r = {0, 0, max(1, width), 0};
    DrawTextW(dc, s, n, &r, DT_WORDBREAK | DT_CALCRECT | DT_NOPREFIX);
    SelectObject(dc, old);
    ReleaseDC(h, dc);
    free(s);
    return r.bottom + px(v, 8);
}

static void command_layout(View *v) {
    Commands *c = &v->commands;
    HWND *w = c->widget;
    if (!w[Title]) return;
    int width = v->width, line = min(px(v, 32), v->height), close = min(px(v, 76), width/3);
    if (c->toast) {
        int lines = command_lines(v, w[Notice], width-close);
        int height = max(line, min(v->height/2, lines));
        int y = max(0, v->height-height);
        command_place(w[Notice], 0, y, width-close, height);
        command_place(w[Dismiss], width-close, y, close, height);
    }
    if (!c->mode) return;
    int panel = min(width, px(v, c->mode == 1 ? 520 : 380));
    int x = (width-panel)/2, y = 0;
    int body = line;
    if (c->mode != 1) {
        HWND description = w[Body];
        int cap = v->height/3;
        body = 0;
        if (cap && GetWindowTextLengthW(description)) {
            // Measure the edit's actual wrapping at the available width.
            SetWindowPos(description, NULL, 0, 0, panel, cap,
                         SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
            HDC dc = GetDC(description);
            HGDIOBJ old = SelectObject(dc, (HFONT)SendMessageW(description, WM_GETFONT, 0, 0));
            TEXTMETRICW metrics;
            body = cap;
            if (GetTextMetricsW(dc, &metrics)) {
                int lines = (int)SendMessageW(description, EM_GETLINECOUNT, 0, 0);
                body = min(cap, lines * metrics.tmHeight + px(v, 8));
            }
            SelectObject(dc, old);
            ReleaseDC(description, dc);
        } else ShowWindow(description, SW_HIDE);
    }
    int rows = min(9, max(1, (int)burin_ui_command_get(2, 0)));
    int list = min(max(1, v->height-line-body), rows*(int)SendMessageW(w[Results], LB_GETITEMHEIGHT, 0, 0)+4);
    RECT r;
    if (command_anchor(v, burin_ui_command_get(c->mode == 2 ? 7 : 9, 0), &r)) {
        x = max(0, min(width-panel, r.left));
        int height = line + body + list;
        y = max(0, min(v->height-height, r.bottom+height <= v->height ? r.bottom : r.top-height));
    }
    close = min(close, panel/3);
    // Insert in reverse traversal order. Win32 associates an edit control
    // with the static label immediately preceding it in the child order.
    command_place(w[Close], x+panel-close, y, close, line);
    command_place(w[Results], x, y+line+body, panel, list);
    if (body) command_place(w[c->mode == 1 ? Query : Body], x, y+line, panel, body);
    command_place(w[Title], x, y, panel-close, line);
}

static BOOL command_label(HWND h, unsigned kind) {
    WCHAR *label = wide(burin_ui_command_text(kind, 0), kind == 5);
    BOOL ok = SetWindowTextW(h, label ? label : L"") && label;
    free(label);
    return ok;
}

// The model ages the whole queue together. Settle elapsed time before
// changing membership, even when the visible sequence will stay the same.
static void command_advance(Commands *c) {
    if (!c->toast) return;
    ULONGLONG now = GetTickCount64(), elapsed = now - c->tick;
    if (!elapsed) return;
    c->tick = now;
    burin_ui_command_event(6, (unsigned)min(elapsed, UINT_MAX), NULL, 0);
}

static void command_notice(View *v) {
    Commands *c = &v->commands;
    unsigned seq = burin_ui_command_get(5, 0);
    unsigned push = burin_ui_command_get(11, 0);
    if (!push) c->announced = 0; // Navigation restarts notice IDs at one.
    if (seq == c->toast) return;
    KillTimer(v->window, COMMAND_TIMER);
    if (!c->toast && seq) c->tick = GetTickCount64();
    // A failed timer must not strand this notice or any queued behind it.
    while (seq) {
        c->toast = seq;
        if (!burin_ui_command_get(8, 0) || SetTimer(v->window, COMMAND_TIMER, 100, NULL)) break;
        command_advance(c);
        if (seq == burin_ui_command_get(5, 0) && !burin_ui_command_event(7, 0, NULL, 0)) {
            seq = 0;
            break;
        }
        seq = burin_ui_command_get(5, 0);
    }
    c->toast = seq;
    if (!seq) {
        if (GetFocus() == c->widget[Dismiss]) command_focus(v, c->notice_focus);
        ShowWindow(c->widget[Dismiss], SW_HIDE);
        ShowWindow(c->widget[Notice], SW_HIDE);
    } else {
        c->notice_focus = focus_target(v, burin_ui_command_get(9, 0));
        // Revealing a queued notice changes its label without a new announcement.
        BOOL announce = push == seq && push != c->announced;
        BOOL labeled = command_label(c->widget[Notice], announce ? 7 : 4);
        command_layout(v);
        if (announce && labeled) {
            c->announced = push;
            NotifyWinEvent(burin_ui_command_get(12, 0) ? EVENT_SYSTEM_ALERT : EVENT_OBJECT_NAMECHANGE,
                           c->widget[Notice], OBJID_CLIENT, CHILDID_SELF);
        }
    }
}

static void command_refresh(View *v) {
    Commands *c = &v->commands;
    HWND *w = c->widget;
    if (!w[Title]) return;
    unsigned old = c->mode;
    c->mode = burin_ui_command_get(1, 0);
    if (old != c->mode) c->pending_high = 0;
    c->syncing = TRUE;
    if (c->mode && !old)
        c->palette_focus = focus_target(v, c->opener ? c->opener : burin_ui_command_get(9, 0));
    // Never expose a command under a missing title or stale confirmation.
    // Dismiss in the shared model too, so Enter cannot invoke a hidden row.
    if (c->mode && (!command_label(w[Title], 1) ||
                    (c->mode == 2 && !command_label(w[Body], 5)))) {
        burin_ui_command_event(4, 0, NULL, 0);
        SendMessageW(w[Results], LB_RESETCONTENT, 0, 0);
        old = c->mode;
        c->mode = 0;
    }
    if (c->mode) {
        if (c->mode == 1) {
            if (old != c->mode) {
                WCHAR *cue = wide(burin_ui_command_text(1, 0), FALSE);
                if (cue) SendMessageW(w[Query], EM_SETCUEBANNER, TRUE, (LPARAM)cue);
                free(cue);
                c->stale_query = !command_label(w[Query], 6);
                SendMessageW(w[Query], EM_SETSEL, 0, -1);
            }
            ShowWindow(w[Body], SW_HIDE);
        } else {
            ShowWindow(w[Query], SW_HIDE);
        }
        HWND list = w[Results];
        SendMessageW(list, LB_RESETCONTENT, 0, 0);
        unsigned count = burin_ui_command_get(2, 0);
        for (unsigned i = 0; i < count; ++i) {
            WCHAR *title = wide(burin_ui_command_text(2, i), FALSE);
            WCHAR *hint = wide(burin_ui_command_text(3, i), FALSE);
            BOOL enabled = burin_ui_command_get(4, i);
            BOOL added = FALSE;
            if (title && hint) {
                size_t cap = wcslen(title)+wcslen(hint)+32;
                WCHAR *s = calloc(cap, sizeof *s);
                if (s) {
                    swprintf(s, cap, L"%ls%ls%ls%ls", title, *hint ? L"    " : L"", hint,
                             enabled ? L"" : L" (unavailable)");
                    added = SendMessageW(list, LB_ADDSTRING, 0, (LPARAM)s) == i;
                    free(s);
                }
            }
            free(title);
            free(hint);
            if (!added) break; // Never shift model indexes after an allocation failure.
        }
        SendMessageW(list, LB_SETCURSEL, burin_ui_command_get(3, 0), 0);
    } else if (old) {
        c->composing = FALSE;
        for (int i = Title; i <= Close; ++i) ShowWindow(w[i], SW_HIDE);
        command_focus(v, c->palette_focus);
    }
    if (!c->mode) c->opener = 0;
    command_notice(v);
    command_layout(v);
    if (old != c->mode && c->mode) SetFocus(w[c->mode == 1 ? Query : Results]);
    c->syncing = FALSE;
}

static BOOL command_event(View *v, unsigned kind, unsigned arg, const char *text, unsigned len) {
    Commands *c = &v->commands;
    if (c->mode == 1 && c->stale_query && (kind == 3 || (kind == 5 && (arg & 255) == VK_RETURN)))
        return TRUE;
    if (c->mode && kind == 5 && (arg & 255) == VK_RETURN) {
        LRESULT row = SendMessageW(c->widget[Results], LB_GETCURSEL, 0, 0);
        if (row == LB_ERR || row != burin_ui_command_get(3, 0)) return TRUE;
    }
    if (kind == 3 || kind == 5 || kind == 7) {
        unsigned before = c->toast;
        command_advance(c);
        command_notice(v);
        if (kind == 7 && (!before || before != c->toast)) return TRUE;
    }
    int result = burin_ui_command_event(kind, arg, text, len);
    if (!result) return FALSE;
    uint32_t action = result == 2 ? burin_ui_command_get(10, 0) : 0;
    if (kind == 7) command_notice(v);
    else command_refresh(v);
    // Effects may destroy the entire view synchronously.
    if (action) {
        Item *target = current_item(v, command_target(v, action));
        if (target && target->owner == owner_of(action) &&
            (target->s.role == BURIN_LINK || target->s.role == BURIN_SUBMIT))
            activate(v, action);
    }
    return TRUE;
}

// Translated characters retain the scan code even when modifiers change
// the character. Synthetic messages may only supply the key value.
static unsigned command_scan(WPARAM key, LPARAM flags) {
    unsigned scan = HIWORD(flags) & 0x1ff;
    return scan ? scan : (key & 255);
}

static BOOL command_key(View *v, UINT msg, WPARAM key, LPARAM flags, BOOL editor) {
    Commands *c = &v->commands;
    if (!c->widget[Title] || c->syncing) return FALSE;
    BYTE *held = &c->handled[command_scan(key, flags)];
    if (msg == WM_CHAR || msg == WM_SYSCHAR) return *held;
    if (msg == WM_KEYUP || msg == WM_SYSKEYUP) *held = FALSE;
    if (msg != WM_KEYDOWN && msg != WM_SYSKEYDOWN) return FALSE;
    if (flags & (1L << 30)) return *held;
    *held = FALSE; // A release may have gone to another window.
    if (c->composing) return FALSE;
    unsigned code;
    if (key >= 'A' && key <= 'Z') code = (unsigned)key + ('a'-'A');
    else if ((key >= '0' && key <= '9') || key == VK_RETURN || key == VK_ESCAPE ||
             key == VK_UP || key == VK_DOWN) code = (unsigned)key;
    else return FALSE;
    if (GetKeyState(VK_SHIFT) < 0) code |= 256;
    if (GetKeyState(VK_CONTROL) < 0) code |= 512;
    if (GetKeyState(VK_MENU) < 0) code |= 1024;
    if (GetKeyState(VK_LWIN) < 0 || GetKeyState(VK_RWIN) < 0) code |= 2048;
    if (editor) code |= 4096;
    if (!c->mode) {
        Item *focus = current_item(v, GetFocus());
        c->opener = focus ? focus->s.id : 0;
        // Tab focus can move without any edit or activation reaching Zig.
        burin_ui_command_event(9, c->opener, NULL, 0);
    }
    // A handled event can destroy the view before it returns.
    *held = TRUE;
    if (command_event(v, 5, code, NULL, 0)) return TRUE;
    *held = FALSE;
    if (!c->mode) c->opener = 0;
    return FALSE;
}

static BOOL command_press(View *v, UINT msg) {
    if (!v->commands.mode || v->commands.syncing) return FALSE;
    switch (msg) {
    case WM_LBUTTONDOWN: case WM_RBUTTONDOWN: case WM_MBUTTONDOWN: case WM_XBUTTONDOWN:
    case WM_NCLBUTTONDOWN: case WM_NCRBUTTONDOWN: case WM_NCMBUTTONDOWN: case WM_NCXBUTTONDOWN:
        // Consume the dismissing press before a child can capture or activate.
        command_event(v, 4, 0, NULL, 0);
        return TRUE;
    default: return FALSE;
    }
}

static void command_query(View *v) {
    Commands *c = &v->commands;
    HWND h = c->widget[Query];
    // The command ABI accepts at most 256 UTF-8 bytes. Read one extra
    // UTF-16 unit to detect truncation without allocating a draft buffer.
    WCHAR draft[258];
    char utf8[256];
    SetLastError(0);
    int len = GetWindowTextLengthW(h);
    if ((len || !GetLastError()) && len <= 256) {
        SetLastError(0);
        int n = GetWindowTextW(h, draft, 258);
        if (n == len && (n || !GetLastError())) {
            int size = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, draft, n,
                                           utf8, sizeof utf8, NULL, NULL);
            if ((!n || size) && command_event(v, 2, 0, utf8, size)) {
                c->stale_query = FALSE;
                return;
            }
        }
    }
    c->syncing = TRUE;
    c->stale_query = !command_label(h, 6);
    SendMessageW(h, EM_SETSEL, -1, -1);
    c->syncing = FALSE;
}

static LRESULT CALLBACK command_proc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
    View *v = (View *)GetWindowLongPtrW(GetParent(h), GWLP_USERDATA);
    if (!v) return DefWindowProcW(h, msg, wp, lp);
    Commands *c = &v->commands;
    int i = GetDlgCtrlID(h)-COMMAND_BASE;
    WNDPROC original = c->proc[i];
    if (i == Query && (msg == WM_KILLFOCUS || msg == WM_IME_STARTCOMPOSITION ||
        msg == WM_SETTEXT || msg == EM_SETSEL || msg == EM_REPLACESEL ||
        (msg == WM_KEYDOWN && wp != VK_PACKET) || msg == WM_LBUTTONDOWN || msg == WM_PASTE ||
        msg == WM_CUT || msg == WM_CLEAR || msg == WM_UNDO))
        c->pending_high = 0;
    if (!v->building && !c->syncing) {
        if (i == Dismiss) {
            if (msg == WM_LBUTTONDOWN || (msg == WM_KEYDOWN && wp == VK_SPACE && !(lp & (1L << 30))))
                c->dismiss_target = c->toast;
            if (msg == WM_LBUTTONUP || (msg == WM_KEYUP && wp == VK_SPACE)) {
                LRESULT result = CallWindowProcW(original, h, msg, wp, lp);
                c->dismiss_target = 0;
                return result;
            }
        }
        if (i == Query && msg == WM_IME_STARTCOMPOSITION) c->composing = TRUE;
        if (i == Query && msg == WM_IME_ENDCOMPOSITION) {
            LRESULT result = CallWindowProcW(original, h, msg, wp, lp);
            c->composing = FALSE;
            command_query(v);
            return result;
        }
        if (c->mode && !c->composing) {
            if (msg == WM_GETDLGCODE && (wp == VK_RETURN || wp == VK_ESCAPE || wp == VK_TAB ||
                                          wp == VK_UP || wp == VK_DOWN))
                return DLGC_WANTMESSAGE | CallWindowProcW(original, h, msg, wp, lp);
            if (msg == WM_KEYDOWN && wp == VK_TAB) {
                int order[] = { c->mode == 1 ? Query : Body, Results, Close };
                int k = i == order[0] ? 0 : i == Results ? 1 : 2;
                do k = (k + (GetKeyState(VK_SHIFT) < 0 ? 2 : 1)) % 3;
                while (k == 0 && !(GetWindowLongW(c->widget[order[0]], GWL_STYLE) & WS_VISIBLE));
                SetFocus(c->widget[order[k]]);
                return 0;
            }
            if (msg == WM_CHAR && (wp == VK_RETURN || wp == VK_ESCAPE || wp == VK_TAB)) return 0;
        }
        if (!c->composing && msg == WM_KEYDOWN && wp == VK_RETURN && (i == Close || i == Dismiss)) {
            if (!(lp & (1L << 30))) {
                c->handled[command_scan(wp, lp)] = TRUE;
                SendMessageW(h, BM_CLICK, 0, 0);
            }
            return 0;
        }
        if (command_key(v, msg, wp, lp, i == Query)) return 0;
        if (i == Query && msg == WM_CHAR && c->mode == 1 && !c->composing) {
            // The edit sends EN_CHANGE per UTF-16 unit. Keep a high surrogate
            // out of the draft until the entire scalar can be inserted at once.
            WCHAR high = c->pending_high;
            c->pending_high = 0;
            if (IS_HIGH_SURROGATE(wp)) {
                c->pending_high = (WCHAR)wp;
                return 0;
            }
            if (IS_LOW_SURROGATE(wp)) {
                if (high) {
                    WCHAR pair[] = {high, (WCHAR)wp, 0};
                    SendMessageW(h, EM_REPLACESEL, TRUE, (LPARAM)pair);
                }
                return 0;
            }
        }
        if (i == Results && msg == WM_LBUTTONUP && GetCapture() == h) {
            DWORD hit = (DWORD)SendMessageW(h, LB_ITEMFROMPOINT, 0, lp);
            RECT row;
            POINT pt = {(short)LOWORD(lp), (short)HIWORD(lp)};
            BOOL choose = !HIWORD(hit) && SendMessageW(h, LB_GETITEMRECT, LOWORD(hit), (LPARAM)&row) != LB_ERR &&
                          PtInRect(&row, pt);
            LRESULT result = CallWindowProcW(original, h, msg, wp, lp);
            if (choose && burin_ui_command_get(4, LOWORD(hit)))
                command_event(v, 3, LOWORD(hit), NULL, 0);
            return result;
        }
    }
    return CallWindowProcW(original, h, msg, wp, lp);
}

static BOOL command_create(View *v) {
    if (!burin_ui_command_get(0, 0)) return TRUE;
    Commands *c = &v->commands;
    static const struct { LPCWSTR type, caption; DWORD style; } controls[] = {
        {L"STATIC", L"", SS_NOTIFY | SS_NOPREFIX | SS_CENTERIMAGE},
        {L"EDIT", L"", WS_TABSTOP | WS_BORDER | ES_AUTOHSCROLL},
        {L"EDIT", L"", WS_TABSTOP | ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL | WS_VSCROLL},
        {L"LISTBOX", L"", WS_TABSTOP | WS_BORDER | WS_VSCROLL | LBS_NOTIFY | LBS_NOINTEGRALHEIGHT},
        {L"BUTTON", L"Close", WS_TABSTOP},
        {L"STATIC", L"", SS_NOTIFY | SS_NOPREFIX},
        {L"BUTTON", L"Dismiss", WS_TABSTOP},
    };
    for (int i = 0; i < CommandCount; ++i) {
        HWND h = CreateWindowExW(0, controls[i].type, controls[i].caption,
            WS_CHILD | WS_CLIPSIBLINGS | controls[i].style, 0, 0, 0, 0, v->window,
            (HMENU)(UINT_PTR)(COMMAND_BASE+i), GetModuleHandleW(NULL), NULL);
        if (!h) return FALSE;
        c->widget[i] = h;
        SendMessageW(h, WM_SETFONT, (WPARAM)GetStockObject(DEFAULT_GUI_FONT), FALSE);
        c->proc[i] = (WNDPROC)SetWindowLongPtrW(h, GWLP_WNDPROC, (LONG_PTR)command_proc);
        if (!c->proc[i]) return FALSE;
    }
    return TRUE;
}

static void command_notify(View *v, HWND h, int event) {
    Commands *c = &v->commands;
    if (c->syncing || v->building) return;
    if (h == c->widget[Query] && event == EN_CHANGE && !c->composing && c->mode == 1) {
        command_query(v);
    } else if (h == c->widget[Results] && event == LBN_SELCHANGE && c->mode) {
        LRESULT selection = SendMessageW(h, LB_GETCURSEL, 0, 0);
        if (selection != LB_ERR && burin_ui_command_get(4, (unsigned)selection))
            burin_ui_command_event(8, (unsigned)selection, NULL, 0);
        SendMessageW(h, LB_SETCURSEL, burin_ui_command_get(3, 0), 0);
    } else if (event == BN_CLICKED) {
        if (h == c->widget[Close]) command_event(v, 4, 0, NULL, 0);
        else if (h == c->widget[Dismiss] && (!c->dismiss_target || c->dismiss_target == c->toast))
            command_event(v, 7, 0, NULL, 0);
    }
}

static LRESULT CALLBACK view_proc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
    View *v = (View *)GetWindowLongPtrW(h, GWLP_USERDATA);
    if (msg == WM_NCCREATE) {
        v = calloc(1, sizeof *v);
        if (!v) return FALSE;
        *v = *(View *)((CREATESTRUCTW *)lp)->lpCreateParams;
        v->window = h;
        SetWindowLongPtrW(h, GWLP_USERDATA, (LONG_PTR)v);
    }
    if (!v) return DefWindowProcW(h, msg, wp, lp);
    if (!v->building) {
        if (command_press(v, msg)) return 0;
        if (command_key(v, msg, wp, lp, FALSE)) return 0;
    }
    switch (msg) {
    case WM_CREATE: return command_create(v) && update_view(v, TRUE) ? 0 : -1;
    case WM_TIMER:
        if (wp == COMMAND_TIMER && v->commands.toast) {
            command_advance(&v->commands);
            command_notice(v);
            return 0;
        }
        break;
    case RETRY_WIDTH:
        // A busy editor defers the offer again and requests it once idle.
        v->retry = FALSE;
        if (v->refused || v->deferred) update_view(v, FALSE);
        return 0;
    case WM_DESTROY: {
        MSG pending;
        PeekMessageW(&pending, h, RETRY_WIDTH, RETRY_WIDTH, PM_REMOVE);
        v->retry = FALSE;
        KillTimer(h, COMMAND_TIMER);
        v->building = TRUE;
        clear(v);
        drop_drafts(v);
        return 0;
    }
    case WM_NCDESTROY:
        SetWindowLongPtrW(h, GWLP_USERDATA, 0);
        free(v);
        break;
    case WM_DPICHANGED_AFTERPARENT:
    case WM_SIZE:
        update_view(v, FALSE);
        return 0;
    case WM_GETDLGCODE: return DLGC_WANTARROWS;
    case WM_LBUTTONDOWN:
        if (v->count) {
            POINT pt = {(short)LOWORD(lp), (short)HIWORD(lp)};
            v->active = pane_at(v, pt);
            SetFocus(h);
        }
        return 0;
    case WM_KEYDOWN: case WM_MOUSEWHEEL: case WM_MOUSEHWHEEL: {
        Item *focus = msg == WM_KEYDOWN ? current_item(v, GetFocus()) : NULL;
        unsigned index = focus ? (unsigned)(focus-v->items) : v->active;
        if (route(v, index, msg, wp, lp)) return 0;
        break;
    }
    case WM_VSCROLL: {
        SCROLLINFO si = {.cbSize = sizeof si, .fMask = SIF_ALL};
        GetScrollInfo(h, SB_VERT, &si);
        int pos = v->offset;
        switch (LOWORD(wp)) {
        case SB_TOP: pos = 0; break;
        case SB_BOTTOM: pos = si.nMax; break;
        case SB_LINEUP: pos -= px(v, 16); break;
        case SB_LINEDOWN: pos += px(v, 16); break;
        case SB_PAGEUP: pos -= si.nPage; break;
        case SB_PAGEDOWN: pos += si.nPage; break;
        case SB_THUMBPOSITION: case SB_THUMBTRACK: pos = si.nTrackPos; break;
        default: return 0;
        }
        if (v->count && !v->building) position(v, pos);
        return 0;
    }
    case WM_PAINT: {
        PAINTSTRUCT ps;
        HDC dc = BeginPaint(h, &ps);
        FillRect(dc, &ps.rcPaint, v->count ? v->items->brush : GetSysColorBrush(COLOR_WINDOW));
        for (unsigned i = 0; i < v->count; ++i) {
            Item *it = &v->items[i];
            if (it->s.role && (!it->control || it->label) && RectVisible(dc, &it->clip)) {
                int saved = SaveDC(dc);
                IntersectClipRect(dc, it->clip.left, it->clip.top, it->clip.right, it->clip.bottom);
                box(v, dc, it, it->box, FALSE);
                RestoreDC(dc, saved);
            }
        }
        EndPaint(h, &ps);
        return 0;
    }
    case WM_DRAWITEM: {
        DRAWITEMSTRUCT *draw = (DRAWITEMSTRUCT *)lp;
        Item *it = draw ? current_item(v, draw->hwndItem) : NULL;
        if (!it || (it->s.role != BURIN_LINK && it->s.role != BURIN_SUBMIT)) return FALSE;
        button(v, it, draw);
        return TRUE;
    }
    case WM_CTLCOLORBTN: case WM_CTLCOLORSTATIC: case WM_CTLCOLOREDIT: {
        Item *it = current_item(v, (HWND)lp);
        if (!it || (msg == WM_CTLCOLORBTN && it->choice != BURIN_CHECKBOX)) break;
        SetTextColor((HDC)wp, it->fg);
        SetBkColor((HDC)wp, it->bg);
        return (LRESULT)it->brush;
    }
    case WM_COMMAND: {
        unsigned slot = LOWORD(wp) - COMMAND_BASE;
        if (slot < CommandCount && lp && v->commands.widget[slot] == (HWND)lp) {
            command_notify(v, (HWND)lp, HIWORD(wp));
            return 0;
        }
        Item *it = current_item(v, (HWND)lp);
        if (!it || it->control != (HWND)lp || it->owner != owner_of(it->s.id) ||
            LOWORD(wp) != GetDlgCtrlID(it->control)) return 0;
        int event = HIWORD(wp);
        if (it->choice == BURIN_SELECT) {
            // Combo and button notification codes overlap.
            if (event == CBN_SETFOCUS) {
                v->editor = v->next_focus = NULL;
                if (!v->restoring) reveal(v, (unsigned)(it-v->items));
            } else if (event == CBN_SELCHANGE) {
                LRESULT index = SendMessageW(it->control, CB_GETCURSEL, 0, 0);
                if (index >= 0 && index < it->options && (uint32_t)index == it->selected) return 0;
                if (index >= 0 && index < it->options && burin_ui_select(it->s.id, (uint32_t)index)) {
                    it->selected = (uint32_t)index;
                    if (v->refused) request_width(v);
                } else SendMessageW(it->control, CB_SETCURSEL,
                    it->selected == UINT32_MAX ? (WPARAM)-1 : it->selected, 0);
            }
            return 0;
        }
        if (event == BN_KILLFOCUS && it->control == v->next_focus) {
            v->editor = v->next_focus = NULL;
        } else if (event == EN_CHANGE && it->s.role == BURIN_TEXTAREA) {
            it->dirty = TRUE;
            if (v->editing == it->control) v->changed = TRUE;
            else if (!it->composing) save_edit(it);
        } else if (event == BN_CLICKED && (it->s.role == BURIN_LINK || it->s.role == BURIN_SUBMIT)) {
            if (v->next_focus != it->control) v->editor = v->next_focus = NULL;
            activate(v, it->s.id);
        } else if (event == EN_SETFOCUS || event == BN_SETFOCUS) {
            if (!v->restoring) reveal(v, (unsigned)(it-v->items));
        }
        return 0;
    }
    }
    return DefWindowProcW(h, msg, wp, lp);
}

__declspec(dllexport) HWND burin_components_create(HWND parent, BurinEffect effect, void *context) {
    if (!parent || !effect) return NULL;
    WNDCLASSW wc = {0};
    wc.lpfnWndProc = view_proc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.hCursor = LoadCursorW(NULL, MAKEINTRESOURCEW(32512));
    wc.lpszClassName = L"BurinComponents";
    if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return NULL;
    RECT r;
    if (!GetClientRect(parent, &r)) return NULL;
    View init = {.effect = effect, .context = context};
    return CreateWindowExW(WS_EX_CONTROLPARENT, wc.lpszClassName, NULL,
        WS_CHILD | WS_VISIBLE | WS_CLIPCHILDREN | WS_VSCROLL,
        0, 0, r.right, r.bottom, parent, NULL, wc.hInstance, &init);
}
