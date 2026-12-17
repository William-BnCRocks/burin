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
    int label_height, shift;
    WCHAR *text;
    HWND label, control;
    HFONT font;
    HBRUSH brush;
    COLORREF base, bg, fg, edge;
    WNDPROC edit_proc;
    BOOL composing, dirty;
} Item;

typedef struct {
    HWND window;
    BurinEffect effect;
    void *context;
    Item *items;
    unsigned count;
    int dpi, offset, wheel;
    BOOL building;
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

static LRESULT CALLBACK edit_proc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
    Item *it = (Item *)GetWindowLongPtrW(h, GWLP_USERDATA);
    // Clicking a link focuses its BUTTON before BN_CLICKED reaches the view.
    if (msg == WM_KILLFOCUS) {
        View *v = (View *)GetWindowLongPtrW(GetParent(h), GWLP_USERDATA);
        if (v && !v->building) {
            v->editor = h;
            v->next_focus = (HWND)wp;
        }
    }
    if (msg == WM_IME_STARTCOMPOSITION) it->composing = TRUE;
    LRESULT result = CallWindowProcW(it->edit_proc, h, msg, wp, lp);
    if (msg == WM_IME_ENDCOMPOSITION && (Item *)GetWindowLongPtrW(h, GWLP_USERDATA) == it) {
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
    free(v->items);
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

// Field ids are unique across the application. Only reuse matching fields
// with compatible creation-time alignment. Activation blocks composition.
static BOOL reuse_editor(View *v, View *previous, Item *it, const WCHAR *value) {
    for (unsigned i = 0; i < previous->count; ++i) {
        Item *old = &previous->items[i];
        if (old->s.role != BURIN_TEXTAREA || old->s.id != it->s.id ||
            old->s.align != it->s.align || !old->control) continue;
        HWND h = old->control;
        if ((Item *)GetWindowLongPtrW(h, GWLP_USERDATA) != old || !matches_value(h, value)) return FALSE;
        // The new page may have a different number of preceding siblings.
        if (!SetWindowLongPtrW(h, GWLP_ID, 101 + 2*(it-v->items))) return FALSE;
        if (!SetWindowLongPtrW(h, GWLP_USERDATA, (LONG_PTR)it)) return FALSE;
        it->control = h;
        it->edit_proc = old->edit_proc;
        it->font = old->font;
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
            if (!build(v, previous, tree, child, it->bg, depth+1)) return FALSE;
            it->next = v->items[child].next;
            ++it->children;
        }
        return FALSE;
    }
    if (!s.role || s.role > BURIN_SUBMIT || !(it->text = wide(s.text, FALSE))) return FALSE;
    if (s.role == BURIN_LINK || s.role == BURIN_SUBMIT) {
        it->control = widget(v, it, L"BUTTON", it->text, WS_TABSTOP | BS_OWNERDRAW | BS_NOTIFY);
        return it->control != NULL;
    }
    it->brush = CreateSolidBrush(it->bg);
    DWORD align = s.align == 1 ? SS_CENTER : s.align == 2 ? SS_RIGHT : SS_LEFT;
    it->label = widget(v, it, L"STATIC", it->text, SS_NOPREFIX | align);
    if (!it->label || !it->brush) return FALSE;
    if (s.role == BURIN_TEXTAREA) {
        WCHAR *value = wide(s.value, TRUE);
        if (!value) return FALSE;
        if (reuse_editor(v, previous, it, value)) {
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
        it->edit_proc = (WNDPROC)SetWindowLongPtrW(it->control, GWLP_WNDPROC, (LONG_PTR)edit_proc);
        if (!it->edit_proc) return FALSE;
    }
    return TRUE;
}

static void fonts(View *v) {
    v->dpi = GetDpiForWindow(v->window);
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

static int layout(View *v, HDC dc, unsigned index, int x, int y, int width) {
    Item *it = &v->items[index];
    BurinElement s = it->s;
    int pad = px(v, s.padding + s.border_width), gap = px(v, s.gap);
    int left = x + pad, top = y + pad, inner = max(1, width - 2*pad);
    int height = max(0, px(v, s.min_height) - 2*pad);
    if (it->text) {
        RECT r = {0, 0, inner, 0};
        HGDIOBJ old = SelectObject(dc, it->font);
        DrawTextW(dc, it->text, -1, &r, TEXT_FLAGS | DT_CALCRECT);
        TEXTMETRICW tm;
        GetTextMetricsW(dc, &tm);
        SelectObject(dc, old);
        int label = max(tm.tmHeight, r.bottom);
        height = max(height, label);
        it->label_height = label;
        if (s.role == BURIN_TEXTAREA)
            height = max(height, label + gap + 3*tm.tmHeight);
    } else if (it->children) {
        int count = (int)it->children;
        int cell = (inner + gap)/count - gap;
        BOOL row = (s.role == BURIN_ROW || s.role == BURIN_NAV) && cell >= px(v, 80);
        int used = 0;
        for (unsigned j = index+1; j < it->next-1; j = v->items[j].next) {
            int h = layout(v, dc, j, left, top, row ? cell : inner);
            if (row) {
                left += cell + gap;
                used = max(used, h);
            } else {
                top += h + gap;
                used = top - y - pad - gap;
            }
        }
        height = max(height, used);
        for (unsigned j = index+1; j < it->next-1; j = v->items[j].next) {
            Item *child = &v->items[j];
            int slack = height - (row ? child->box.bottom-child->box.top : used);
            child->shift = s.align == 1 ? slack/2 : s.align == 2 ? slack : 0;
        }
    }
    height += 2*pad;
    it->box = (RECT){x, y, x+width, y+height};
    return height;
}

static void place(View *v, unsigned index, int shift) {
    Item *it = &v->items[index];
    shift += it->shift;
    OffsetRect(&it->box, 0, shift);
    if (!it->text) {
        for (unsigned j = index+1; j < it->next-1; j = v->items[j].next)
            place(v, j, shift);
        return;
    }
    RECT r = it->box;
    if (it->label) {
        int pad = px(v, it->s.padding + it->s.border_width);
        InflateRect(&r, -pad, -pad);
        int y = it->control ? r.top : (r.top+r.bottom-it->label_height)/2;
        MoveWindow(it->label, r.left, y, max(1, r.right-r.left), it->label_height, TRUE);
        r.top += it->label_height + px(v, it->s.gap);
    }
    if (it->control)
        MoveWindow(it->control, r.left, r.top, max(1, r.right-r.left), r.bottom-r.top, TRUE);
}

static void arrange(View *v, int offset) {
    if (!v->count || v->building) return;
    RECT r;
    GetClientRect(v->window, &r);
    HDC dc = GetDC(v->window);
    if (!dc) return;
    int total = layout(v, dc, 0, 0, 0, r.right);
    SCROLLINFO si = {sizeof si, SIF_RANGE | SIF_PAGE | SIF_POS | SIF_DISABLENOSCROLL,
                     0, total-1, (UINT)r.bottom, offset, 0};
    v->offset = SetScrollInfo(v->window, SB_VERT, &si, TRUE);
    place(v, 0, -v->offset);
    ReleaseDC(v->window, dc);
    InvalidateRect(v->window, NULL, FALSE);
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
    v->count = 0;
    uint32_t count = 0;
    const BurinElement *tree = burin_ui_elements(&count);
    if (tree && count && tree->role == BURIN_APP && (v->items = calloc(count, sizeof(Item)))) {
        v->count = count;
        if (!build(v, &previous, tree, 0, GetSysColor(COLOR_WINDOW), 0) || v->items->next != count)
            clear(v);
    }
    clear(&previous);
    fonts(v);
    v->building = FALSE;
    if (!v->count) {
        InvalidateRect(v->window, NULL, TRUE);
        error(v, L"Could not display the component tree.");
        return FALSE;
    }
    arrange(v, 0);
    Item *editor = current_item(v, restore);
    if (editor && editor->s.role == BURIN_TEXTAREA) SetFocus(restore);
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
    case WM_MOUSEWHEEL:
        v->wheel += GET_WHEEL_DELTA_WPARAM(wp);
        arrange(v, v->offset - v->wheel/WHEEL_DELTA * px(v, 48));
        v->wheel %= WHEEL_DELTA;
        return 0;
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
        arrange(v, pos);
        return 0;
    }
    case WM_PAINT: {
        PAINTSTRUCT ps;
        HDC dc = BeginPaint(h, &ps);
        FillRect(dc, &ps.rcPaint, v->count ? v->items->brush : GetSysColorBrush(COLOR_WINDOW));
        for (unsigned i = 0; i < v->count; ++i) {
            Item *it = &v->items[i];
            if (it->s.role && (!it->control || it->label) && RectVisible(dc, &it->box))
                box(v, dc, it, it->box, FALSE);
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
            RECT r;
            GetClientRect(h, &r);
            int delta = min(it->box.top, max(0, it->box.bottom-r.bottom));
            if (delta) arrange(v, v->offset+delta);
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
