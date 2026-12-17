// zig cc -target x86_64-windows-gnu -std=c11 -Iinclude -c hosts/windows/burin_components.c
// Link with the Zig ABI, user32 and gdi32. On the UI thread call
// HWND burin_components_create(HWND parent, BurinEffect effect, void *context);
// once, then MoveWindow the returned child to the available client area on
// WM_SIZE. Use IsDialogMessageW(parent, &msg) for Tab traversal. DestroyWindow
// releases the view. The synchronous handler must copy UTF-8 strings before
// returning (body is NULL for external paths). One live tree per UI thread.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <wchar.h>
#include "burin_components.h"

typedef void (*BurinEffect)(void *context, int action, const char *path, const char *body);

typedef struct {
    BurinElement s;
    unsigned next, children;
    RECT box;
    BurinLayout spec;
    unsigned parent;
    RECT clip;
    int label_height, preferred, width, natural, height, left, top;
    int offset, limit, wheel;
    int x_offset, x_limit, x_wheel;
    BOOL collapsed, row, tracked;
    WCHAR *text;
    HWND label, control;
    HFONT font;
    HBRUSH brush;
    COLORREF base, bg, fg, edge;
    WNDPROC control_proc;
    BOOL composing, dirty;
} Item;

typedef struct {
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
    BOOL building, restoring;
    HWND editor, next_focus;
} View;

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

static BOOL save_edit(Item *it) {
    if (!it->dirty) return TRUE;
    HWND h = it->control;
    SetLastError(0);
    int len = GetWindowTextLengthW(h);
    if ((!len && GetLastError()) || len == INT_MAX) return FALSE;
    WCHAR *w = calloc((size_t)len + 1, sizeof *w);
    if (!w || (len && GetWindowTextW(h, w, len+1) != len)) {
        free(w);
        return FALSE;
    }
    int n = 0;
    for (int i = 0; i < len; ++i)
        if (w[i] != '\r' || w[i+1] != '\n') w[n++] = w[i];
    w[n] = 0;
    int bytes = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w, -1, NULL, 0, NULL, NULL);
    char *str = bytes ? malloc(bytes) : NULL;
    if (str && WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w, -1, str, bytes, NULL, NULL)
            && burin_ui_edit(it->s.id, str, bytes-1)) it->dirty = FALSE;
    free(str);
    free(w);
    return !it->dirty;
}

static BOOL route(View *v, unsigned index, UINT msg, WPARAM wp, LPARAM lp);

static LRESULT CALLBACK control_proc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
    Item *it = (Item *)GetWindowLongPtrW(h, GWLP_USERDATA);
    View *view = (View *)GetWindowLongPtrW(GetParent(h), GWLP_USERDATA);
    BOOL editor = it->s.role == BURIN_TEXTAREA;
    if (view && !view->building) {
        if (msg == WM_MOUSEWHEEL && !(wp & MK_SHIFT) && editor) {
            POINT screen = {(short)LOWORD(lp), (short)HIWORD(lp)};
            SCROLLINFO si = {.cbSize = sizeof si, .fMask = SIF_ALL};
            if (WindowFromPoint(screen) == h && GetScrollInfo(h, SB_VERT, &si) &&
                si.nMax > si.nMin && (GET_WHEEL_DELTA_WPARAM(wp) > 0 ?
                si.nPos > si.nMin : si.nPos + (int)si.nPage <= si.nMax))
                return CallWindowProcW(it->control_proc, h, msg, wp, lp);
        }
        if ((msg == WM_MOUSEWHEEL || msg == WM_MOUSEHWHEEL || (msg == WM_KEYDOWN && !editor)) &&
            route(view, (unsigned)(it-view->items), msg, wp, lp)) return 0;
        // Clicking a link focuses its BUTTON before BN_CLICKED reaches the view.
        if (msg == WM_KILLFOCUS && editor) {
            view->editor = h;
            view->next_focus = (HWND)wp;
        }
    }
    if (editor && msg == WM_IME_STARTCOMPOSITION) it->composing = TRUE;
    LRESULT result = CallWindowProcW(it->control_proc, h, msg, wp, lp);
    if (!editor && msg == WM_GETDLGCODE && (wp == VK_UP || wp == VK_DOWN || wp == VK_LEFT || wp == VK_RIGHT))
        return result | DLGC_WANTARROWS;
    if (editor && msg == WM_IME_ENDCOMPOSITION && (Item *)GetWindowLongPtrW(h, GWLP_USERDATA) == it) {
        it->composing = FALSE;
        it->dirty = TRUE;
        save_edit(it);
    }
    return result;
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
    HWND h = CreateWindowExW(0, kind, text, WS_CHILD | WS_VISIBLE | style,
        0, 0, 0, 0, v->window, (HMENU)(UINT_PTR)(100 + 2*(it-v->items) + !!it->label),
        GetModuleHandleW(NULL), NULL);
    if (h) SetWindowLongPtrW(h, GWLP_USERDATA, (LONG_PTR)it);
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

// Fields retain their native selection and undo state across navigation.
// Action controls are reused only within the same page.
static BOOL reuse_control(View *v, View *previous, Item *it, const WCHAR *value) {
    if (!value && (!it->s.id || (previous->page && (!v->page || wcscmp(previous->page, v->page)))))
        return FALSE;
    for (unsigned i = 0; i < previous->count; ++i) {
        Item *old = &previous->items[i];
        if (old->s.role != it->s.role || old->s.id != it->s.id ||
            old->s.align != it->s.align || !old->control) continue;
        HWND h = old->control;
        if ((Item *)GetWindowLongPtrW(h, GWLP_USERDATA) != old || (value && !matches_value(h, value))) return FALSE;
        // The new page may have a different number of preceding siblings.
        if (!SetWindowLongPtrW(h, GWLP_ID, 100 + !!it->label + 2*(it-v->items))) return FALSE;
        if (!SetWindowLongPtrW(h, GWLP_USERDATA, (LONG_PTR)it)) return FALSE;
        it->control = h;
        it->control_proc = old->control_proc;
        it->font = old->font;
        // WM_SETTEXT synchronously re-enters control_proc through the new item.
        if (!value && wcscmp(old->text, it->text)) SetWindowTextW(h, it->text);
        old->control = NULL;
        old->font = NULL;
        SetWindowPos(h, HWND_BOTTOM, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        return TRUE;
    }
    return FALSE;
}

static BOOL build(View *v, View *previous, const BurinElement *tree, unsigned index, COLORREF base, int depth) {
    if (index >= v->count || depth > 128) return FALSE;
    Item *it = &v->items[index];
    BurinElement s = tree[index];
    it->s = s;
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
    if (!s.role || s.role > BURIN_SUBMIT || !(it->text = wide(s.text, FALSE))) return FALSE;
    if (s.role == BURIN_LINK || s.role == BURIN_SUBMIT) {
        if (reuse_control(v, previous, it, NULL)) return TRUE;
        it->control = widget(v, it, L"BUTTON", it->text, WS_TABSTOP | BS_OWNERDRAW | BS_NOTIFY);
        if (!it->control) return FALSE;
        it->control_proc = (WNDPROC)SetWindowLongPtrW(it->control, GWLP_WNDPROC, (LONG_PTR)control_proc);
        return it->control_proc != NULL;
    }
    it->brush = CreateSolidBrush(it->bg);
    DWORD align = s.align == 1 ? SS_CENTER : s.align == 2 ? SS_RIGHT : SS_LEFT;
    it->label = widget(v, it, L"STATIC", it->text, SS_NOPREFIX | align);
    if (!it->label || !it->brush) return FALSE;
    if (s.role == BURIN_TEXTAREA) {
        WCHAR *value = wide(s.value, TRUE);
        if (!value) return FALSE;
        if (reuse_control(v, previous, it, value)) {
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
        if (!it->control_proc) return FALSE;
    }
    return TRUE;
}

static void fonts(View *v) {
    int old_dpi = v->dpi;
    v->dpi = GetDpiForWindow(v->window);
    if (old_dpi && old_dpi != v->dpi) {
        v->offset = MulDiv(v->offset, v->dpi, old_dpi);
        for (unsigned i = 0; i < v->count; ++i) {
            v->items[i].offset = MulDiv(v->items[i].offset, v->dpi, old_dpi);
            v->items[i].x_offset = MulDiv(v->items[i].x_offset, v->dpi, old_dpi);
        }
    }
    for (unsigned i = 0; i < v->count; ++i) {
        Item *it = &v->items[i];
        if (!it->text) continue;
        HFONT old = it->font;
        it->font = CreateFontW(-px(v, it->s.font_size), 0, 0, 0, it->s.weight,
            FALSE, FALSE, FALSE, DEFAULT_CHARSET, 0, 0, DEFAULT_QUALITY, 0, L"Segoe UI");
        if (it->label) SendMessageW(it->label, WM_SETFONT, (WPARAM)it->font, TRUE);
        if (it->control) SendMessageW(it->control, WM_SETFONT, (WPARAM)it->font, TRUE);
        if (old) DeleteObject(old);
    }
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
        RECT r = {0};
        HGDIOBJ old = SelectObject(dc, it->font);
        DrawTextW(dc, it->text, -1, &r, DT_CALCRECT | DT_NOPREFIX);
        SelectObject(dc, old);
        width = r.right;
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
        RECT r = {0, 0, max(1, inner), 0};
        HGDIOBJ old = SelectObject(dc, it->font);
        DrawTextW(dc, it->text, -1, &r, TEXT_FLAGS | DT_CALCRECT);
        TEXTMETRICW tm;
        GetTextMetricsW(dc, &tm);
        SelectObject(dc, old);
        used = it->label_height = max(tm.tmHeight, r.bottom);
        if (it->s.role == BURIN_TEXTAREA) used += gap + 3*tm.tmHeight;
    } else if (it->children) {
        int cell = (inner + gap)/(int)it->children - gap;
        if (!it->spec.arranged && cell < px(v, 80)) it->row = FALSE;
        int extent = it->row && it->tracked ? distribute(v, index, TRUE, inner) : inner;
        it->x_limit = it->spec.scroll ? max(0, extent - inner) : 0;
        if (it->x_limit) it->x_offset = min(it->x_offset, it->x_limit);
        int x = pad;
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

// Retain direct HWND children for dialog traversal, notifications and IME.
// Window regions clip both native painting and pointer hit testing.
static void move_clipped(HWND h, RECT r, RECT clip) {
    RECT visible;
    IntersectRect(&visible, &r, &clip);
    OffsetRect(&visible, -r.left, -r.top);
    MoveWindow(h, r.left, r.top, max(1, r.right-r.left), max(1, r.bottom-r.top), FALSE);
    HRGN region = CreateRectRgnIndirect(&visible);
    if (region && !SetWindowRgn(h, region, FALSE)) DeleteObject(region);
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
    if (it->control) move_clipped(it->control, r, it->clip);
}
#undef CHILDREN

static void position(View *v, int offset) {
    SCROLLINFO si = {sizeof si, SIF_RANGE | SIF_PAGE | SIF_POS | SIF_DISABLENOSCROLL,
                     0, max(0, v->items->height-1), (UINT)v->height, offset, 0};
    v->offset = SetScrollInfo(v->window, SB_VERT, &si, TRUE);
    place(v, 0, 0, -v->offset, (RECT){0, 0, v->width, v->height});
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

static BOOL rebuild(View *v) {
    v->building = TRUE;
    View previous = *v;
    HWND restore = v->next_focus && v->next_focus == GetFocus() ? v->editor : NULL;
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
        v->tracks = calloc(count, sizeof *v->tracks);
        v->sizes = calloc(count, sizeof *v->sizes);
        if (!v->tracks || !v->sizes || !build(v, &previous, tree, 0, GetSysColor(COLOR_WINDOW), 0) || v->items->next != count)
            clear(v);
    }
    BOOL navigation = v->count && previous.page && (!v->page || wcscmp(v->page, previous.page));
    if (navigation) v->offset = v->wheel = 0;
    clear(&previous);
    fonts(v);
    v->building = FALSE;
    if (!v->count) {
        InvalidateRect(v->window, NULL, TRUE);
        error(v, L"Could not display the component tree.");
        return FALSE;
    }
    arrange(v, v->offset);
    Item *editor = current_item(v, restore);
    if (editor && editor->s.role == BURIN_TEXTAREA) {
        v->restoring = !navigation;
        SetFocus(restore);
        v->restoring = FALSE;
    }
    return TRUE;
}

static void activate(View *v, uint32_t id) {
    for (unsigned i = 0; i < v->count; ++i) {
        Item *it = &v->items[i];
        if (it->composing) {
            SetFocus(it->control);
            return;
        }
        if (!save_edit(it)) {
            SetFocus(it->control);
            error(v, L"Could not save the field. Check the text and its length.");
            return;
        }
    }
    int action = burin_ui_activate(id);
    switch (action) {
    case 0: break;
    case 1: rebuild(v); break;
    case 2: case 3:
        v->effect(v->context, action, burin_ui_path(), action == 3 ? burin_ui_body() : NULL);
        break;
    case -2: error(v, L"Complete all required fields."); break;
    case -3: error(v, L"The input exceeds the available capacity."); break;
    default: error(v, L"Invalid action."); break;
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
    switch (msg) {
    case WM_CREATE: return rebuild(v) ? 0 : -1;
    case WM_DESTROY:
        v->building = TRUE;
        clear(v);
        return 0;
    case WM_NCDESTROY:
        SetWindowLongPtrW(h, GWLP_USERDATA, 0);
        free(v);
        break;
    case WM_DPICHANGED_AFTERPARENT:
        fonts(v);
        arrange(v, v->offset);
        return 0;
    case WM_SIZE:
        arrange(v, v->offset);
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
    case WM_CTLCOLORSTATIC: case WM_CTLCOLOREDIT: {
        Item *it = current_item(v, (HWND)lp);
        if (!it) break;
        SetTextColor((HDC)wp, it->fg);
        SetBkColor((HDC)wp, it->bg);
        return (LRESULT)it->brush;
    }
    case WM_COMMAND: {
        Item *it = current_item(v, (HWND)lp);
        if (!it || it->control != (HWND)lp || LOWORD(wp) != GetDlgCtrlID(it->control)) return 0;
        int event = HIWORD(wp);
        if (event == BN_KILLFOCUS && it->control == v->next_focus) {
            v->editor = v->next_focus = NULL;
        } else if (event == EN_CHANGE && it->s.role == BURIN_TEXTAREA) {
            it->dirty = TRUE;
            if (!it->composing) save_edit(it);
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
