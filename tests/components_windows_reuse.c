// zig cc -target x86_64-windows-gnu -std=c11 -Iinclude tests/components_windows_reuse.c -luser32 -lgdi32 -lole32 -loleacc -loleaut32 -luuid -o reuse.exe
// Mounted widget reuse on real Win32 controls. A synthetic keyed form is
// projected again after local submits, filters, moves and incompatible
// changes. Run on a Windows desktop.
//
// Paired measurement of an earlier host: copy its burin_components.c and
// burin_disclosure.h into one directory, then build with -DBURIN_REUSE_BASELINE
// -DBURIN_COMPONENTS_SOURCE='"that/dir/burin_components.c"' to skip the
// identity checks and print only the same per-projection counts. Each timed
// batch runs 10 projections; set BURIN_REUSE_RUNS (1 to 1000) for more.
// Timing is reported, never asserted.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#undef NDEBUG
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "burin_components.h"

enum { ROWS = 40, REFRESH = 99, SORT = 91, DONE = 92, RECORDS = 11 + 5*ROWS };
static struct { char value[32], label[16]; BOOL hidden, password, link; } rows[ROWS];
static unsigned sequence[ROWS];
static const char *page = "/people";
static char status[32];
static unsigned sort, checked, option_set, activations, edits, builds;
static float model_width;
static BOOL responsive;
static const char *first_label = "Name";
static unsigned first_size = 14, first_padding, first_gap = 4;
static uint64_t first_owner;
uint64_t burin_ui_owner(uint32_t id) {
    assert(id);
    return id == 10 || id == 200 || id == SORT ? first_owner : 0;
}
static BurinElement tree[RECORDS];
static BurinLayout specs[RECORDS];
static unsigned count;

static BurinLayout *add(unsigned role, unsigned id, const char *text, const char *value) {
    assert(count < RECORDS);
    tree[count] = (BurinElement){.role=role, .id=id, .text=text, .value=value ? value : "",
        .font_size=14, .weight=400, .gap=4, .min_height=24};
    specs[count] = (BurinLayout){0};
    return &specs[count++];
}

const BurinElement *burin_ui_elements(uint32_t *n) {
    unsigned shown = 0;
    for (unsigned k = 0; k < ROWS; ++k) shown += !rows[k].hidden;
    snprintf(status, sizeof status, "%u shown", shown);
    builds++;
    count = 0;
    add(BURIN_APP, 0, "People", NULL);
    add(BURIN_PAGE, 0, "People", page);
    add(BURIN_HEADING, 0, "People", NULL);
    add(BURIN_TEXT, 0, status, NULL);
    add(BURIN_FORM, 0, "", NULL);
    for (unsigned i = 0; i < ROWS; ++i) {
        unsigned k = sequence[i];
        if (rows[k].hidden) continue;
        // Narrow views stack each row.
        add(BURIN_ROW, 0, "", NULL)->collapse_below = 400;
        add(BURIN_TEXT, 0, rows[k].label, NULL);
        add(BURIN_TEXTAREA, 10 + k, k ? "Name" : first_label, rows[k].value);
        if (!k) {
            tree[count-1].font_size = first_size;
            tree[count-1].padding = first_padding;
            tree[count-1].gap = first_gap;
        }
        add(rows[k].link ? BURIN_LINK : BURIN_SUBMIT, 200 + k, "Remove", rows[k].link ? "/gone" : "remove");
        add(BURIN_END, 0, "", NULL);
    }
    add(BURIN_END, 0, "", NULL);
    add(BURIN_SUBMIT, SORT, "Sort", "");
    add(BURIN_SUBMIT, DONE, "Done", "");
    add(BURIN_SUBMIT, REFRESH, "Refresh", "refresh");
    add(BURIN_END, 0, "", NULL);
    add(BURIN_END, 0, "", NULL);
    assert(count == RECORDS - 5*(ROWS - shown));
    *n = count;
    return tree;
}
const BurinLayout *burin_ui_layouts(void) { return specs; }
const char *burin_ui_font_family(const BurinElement *element) { (void)element; return NULL; }
int burin_ui_distribute(const BurinLayout *t, float *s, uint32_t n, float room) {
    (void)t; (void)s; (void)n; (void)room;
    return 0;
}
uint16_t burin_ui_max_width(void) { return 0; }
int burin_ui_set_viewport_width(float width) {
    if (width == model_width) return 0;
    model_width = width;
    if (first_owner) rows[0].hidden = width < 300;
    return responsive;
}
float burin_ui_viewport_width(void) { return model_width; }
int burin_ui_disclosure_state(uint32_t id) { (void)id; return -1; }

static const char *options[2][3] = {{"Name", "Age", "City"}, {"City", "Name", "Age"}};
int burin_ui_choice(uint32_t id, BurinChoice *out) {
    *out = (BurinChoice){0};
    if (id == SORT) *out = (BurinChoice){.kind=BURIN_SELECT, .selected=sort, .count=3, .label="Sort", .label_len=4};
    else if (id == DONE) *out = (BurinChoice){.kind=BURIN_CHECKBOX, .checked=checked, .label="Done", .label_len=4};
    return out->kind != 0;
}
const char *burin_ui_option_label(uint32_t id, uint32_t index, size_t *length) {
    if (id != SORT || index >= 3) return NULL;
    *length = strlen(options[option_set][index]);
    return options[option_set][index];
}
int burin_ui_select(uint32_t id, uint32_t index) {
    assert(id == SORT && index < 3);
    sort = index;
    return 1;
}
int burin_ui_password(uint32_t id) { return id >= 10 && id < 10 + ROWS && rows[id - 10].password; }
int burin_ui_edit(uint32_t id, const char *s, uint32_t n) {
    assert(id >= 10 && id < 10 + ROWS);
    if (n >= sizeof rows[0].value) return 0;
    memcpy(rows[id - 10].value, s, n);
    rows[id - 10].value[n] = 0;
    edits++;
    return 1;
}
int burin_ui_submits_editor(uint32_t submit_id, uint32_t editor_id) {
    return submit_id == DONE && editor_id == 10;
}
int burin_ui_activate(uint32_t id) {
    activations++;
    if (id == DONE) checked = !checked;
    else if (id >= 200 && id < 200 + ROWS) rows[id - 200].hidden = TRUE;
    else {
        assert(id == REFRESH);
        if (first_owner) first_owner += UINT64_C(1) << 32;
    }
    return 1;
}
int burin_ui_activate_at_width(uint32_t id, float width) { (void)width; return burin_ui_activate(id); }
const char *burin_ui_path(void) { return ""; }
const char *burin_ui_body(void) { return ""; }
uint32_t burin_ui_command_get(uint32_t kind, uint32_t index) { (void)kind; (void)index; return 0; }
const char *burin_ui_command_text(uint32_t kind, uint32_t index) { (void)kind; (void)index; return ""; }
int burin_ui_command_event(uint32_t kind, uint32_t arg, const char *s, uint32_t len) {
    (void)kind; (void)arg; (void)s; (void)len;
    return 0;
}

// Count the native work each projection does, and keep the latest events
// for a failure report. Reading text this way sends no message to a control.
static unsigned creates, destroys, fonts_set, resets, warnings, events;
static WCHAR event_log[16][48];
static void note(const WCHAR *what, HWND h) {
    WCHAR kind[16] = L"?", text[20] = L"";
    if (h) {
        GetClassNameW(h, kind, 16);
        InternalGetWindowText(h, text, 20);
    }
    swprintf(event_log[events++ % 16], 48, L"%ls %ls \"%ls\"", what, kind, text);
}
static HWND noted_create(HWND h) {
    ++creates;
    note(L"created", h);
    return h;
}
static BOOL noted_destroy(HWND h) {
    ++destroys;
    note(L"destroyed", h);
    return DestroyWindow(h);
}
static unsigned noted_message(HWND h, UINT m) {
    if (m == WM_SETFONT) note(L"font", h);
    if (m == CB_RESETCONTENT) note(L"reset", h);
    return m == WM_SETFONT ? ++fonts_set : m == CB_RESETCONTENT ? ++resets : 0;
}
static unsigned moves, regions;
static HWND fail_move, fail_region;
static BOOL noted_move(HWND h, int x, int y, int w, int height, BOOL repaint) {
    ++moves;
    if (h == fail_move) {
        fail_move = NULL;
        return FALSE;
    }
    return MoveWindow(h, x, y, w, height, repaint);
}
static int noted_region(HWND h, HRGN region, BOOL repaint) {
    ++regions;
    if (h == fail_region) {
        fail_region = NULL;
        return 0;
    }
    return SetWindowRgn(h, region, repaint);
}
static UINT test_dpi;
static unsigned widths, wraps;
static int noted_draw(HDC dc, LPCWSTR text, int length, RECT *r, UINT flags) {
    if (test_dpi && (flags & DT_CALCRECT) &&
        (!wcsncmp(text, L"Row ", 4) || !wcsncmp(text, L"Name", 4))) {
        if (flags & DT_WORDBREAK) ++wraps;
        else ++widths;
    }
    return DrawTextW(dc, text, length, r, flags);
}
#define DrawTextW noted_draw
#define GetDpiForWindow(h) (test_dpi ? test_dpi : GetDpiForWindow(h))
#define MoveWindow noted_move
#define SetWindowRgn noted_region
#define CreateWindowExW(...) noted_create(CreateWindowExW(__VA_ARGS__))
#define DestroyWindow(h) noted_destroy(h)
#define SendMessageW(h, m, w, l) (noted_message(h, m), SendMessageW(h, m, w, l))
#define MessageBoxW(owner, text, title, flags) ((void)(owner), (void)(text), ++warnings)
#ifndef BURIN_COMPONENTS_SOURCE
#define BURIN_COMPONENTS_SOURCE "../hosts/windows/burin_components.c"
#endif
#include BURIN_COMPONENTS_SOURCE
#undef DrawTextW
#undef GetDpiForWindow
#undef MoveWindow
#undef SetWindowRgn
#undef CreateWindowExW
#undef DestroyWindow
#undef SendMessageW
#undef MessageBoxW

static void effect(void *context, int action, const char *path, const char *body) {
    (void)context; (void)action; (void)path; (void)body;
    assert(0);
}

static void reset_model(void) {
    for (unsigned k = 0; k < ROWS; ++k) {
        snprintf(rows[k].label, sizeof rows[k].label, "Row %u", k);
        snprintf(rows[k].value, sizeof rows[k].value, "Name %u", k);
        rows[k].hidden = rows[k].password = rows[k].link = FALSE;
        sequence[k] = k;
    }
    page = "/people";
    sort = checked = option_set = 0;
    first_label = "Name";
    first_size = 14;
    first_padding = 0;
    first_gap = 4;
    first_owner = 0;
    responsive = FALSE;
}

static void click(View *v, uint32_t id) {
    HWND h = command_target(v, id);
    assert(h);
    SendMessageW(h, BM_CLICK, 0, 0);
}

typedef struct { unsigned creates, destroys, fonts, resets, events, builds; } Work;
static Work work(void) { return (Work){creates, destroys, fonts_set, resets, events, builds}; }

// The timed batch size. Routine runs stay short, and timing never fails a run.
static int runs(void) {
    const char *text = getenv("BURIN_REUSE_RUNS");
    long n = text ? strtol(text, NULL, 10) : 10;
    return n < 1 || n > 1000 ? 10 : (int)n;
}

// Projections after a local submit that leaves the tree unchanged, then after
// alternately filtering and restoring one non-editing row.
static void benchmark(HWND parent) {
    reset_model();
    HWND view = burin_components_create(parent, effect, NULL);
    assert(view);
    MoveWindow(view, 0, 0, 480, 600, TRUE);
    View *v = (View *)GetWindowLongPtrW(view, GWLP_USERDATA);
    SetFocus(command_target(v, 10 + 3));
    LARGE_INTEGER hz, start, end;
    QueryPerformanceFrequency(&hz);
    int n = runs();
    for (int filter = 0; filter < 2; ++filter) {
        Work before = work();
        QueryPerformanceCounter(&start);
        for (int i = 0; i < n; ++i) {
            if (filter) rows[7].hidden = !rows[7].hidden;
            click(v, REFRESH);
        }
        QueryPerformanceCounter(&end);
        Work after = work();
        assert(after.builds - before.builds == (unsigned)n);
        double us = (double)(end.QuadPart - start.QuadPart) * 1e6 / (double)hz.QuadPart / n;
        printf("%s, %u rows, %d projections: %.1f created, %.1f destroyed, %.1f WM_SETFONT, %.1f us each\n",
               filter ? "filter one row" : "unchanged submit", ROWS, n,
               (after.creates - before.creates) / (double)n, (after.destroys - before.destroys) / (double)n,
               (after.fonts - before.fonts) / (double)n, us);
        fflush(stdout);
    }
    rows[7].hidden = FALSE;
    DestroyWindow(view);
}

#ifndef BURIN_REUSE_BASELINE
// Exact native work since before, with the events that explain a mismatch.
static void expect_work(const char *step, Work before, unsigned c, unsigned d, unsigned f, unsigned r) {
    Work now = work();
    unsigned got[] = {now.creates - before.creates, now.destroys - before.destroys,
                      now.fonts - before.fonts, now.resets - before.resets};
    unsigned want[] = {c, d, f, r};
    BOOL ok = TRUE;
    for (int i = 0; i < 4; ++i) ok &= got[i] == want[i];
    if (ok) return;
    fprintf(stderr, "%s: %u projections; created %u, destroyed %u, fonts %u, list resets %u; "
                    "expected %u, %u, %u, %u\n", step, now.builds - before.builds,
            got[0], got[1], got[2], got[3], c, d, f, r);
    unsigned first = now.events - before.events > 16 ? now.events - 16 : before.events;
    for (unsigned i = first; i < now.events; ++i) fwprintf(stderr, L"  %ls\n", event_log[i % 16]);
    if (now.events - before.events > 16) fprintf(stderr, "  (%u earlier events)\n", first - before.events);
    fflush(stderr);
    assert(!"unexpected native work");
}

static RECT bounds(HWND view, HWND h) {
    RECT r;
    assert(h && GetWindowRect(h, &r));
    MapWindowPoints(NULL, view, (POINT *)&r, 2);
    return r;
}

static int top(HWND view, HWND h) { return bounds(view, h).top; }

static void caption(HWND h, LPCWSTR expected) {
    WCHAR text[64];
    GetWindowTextW(h, text, 64);
    assert(!wcscmp(text, expected));
}

static void selection(HWND h, DWORD from, DWORD to) {
    DWORD start = 0, end = 0;
    SendMessageW(h, EM_GETSEL, (WPARAM)&start, (LPARAM)&end);
    assert(start == from && end == to);
}

// Marks a window so a recycled handle value cannot pass for the original.
static void mark(HWND h) { assert(h && SetPropW(h, L"BurinReuse", (HANDLE)h)); }
static BOOL same(HWND h, HWND original) {
    return h == original && IsWindow(h) && GetPropW(h, L"BurinReuse") == (HANDLE)original;
}

static HWND editor(View *v, unsigned k) { return command_target(v, 10 + k); }
static HWND remover(View *v, unsigned k) { return command_target(v, 200 + k); }
static HWND label(View *v, unsigned k) {
    Item *it = current_item(v, editor(v, k));
    assert(it && it->label);
    return it->label;
}
// The row caption precedes its field label in the document.
static HWND row_text(View *v, unsigned k) {
    Item *it = current_item(v, editor(v, k));
    assert(it && it > v->items && it[-1].label && !it[-1].control);
    return it[-1].label;
}

// Compare the retained layout with fresh GDI measurements at the current width.
static void check_metrics(View *v, HWND h) {
    Item *it = current_item(v, h);
    assert(it && it->label);
    int pad = inset(v, it);
    RECT full = {0}, wrapped = {0, 0, max(1, it->width-2*pad), 0};
    HDC dc = GetDC(v->window);
    HGDIOBJ old = SelectObject(dc, it->font);
    TEXTMETRICW tm;
    assert(old && GetTextMetricsW(dc, &tm));
    assert(DrawTextW(dc, it->text, -1, &full, DT_CALCRECT | DT_NOPREFIX));
    assert(DrawTextW(dc, it->text, -1, &wrapped, DT_CALCRECT | TEXT_FLAGS));
    SelectObject(dc, old);
    ReleaseDC(v->window, dc);
    int height = max(tm.tmHeight, wrapped.bottom);
    assert(it->preferred == full.right + 2*pad && it->label_height == height);
    if (it->control) height += px(v, it->s.gap) + 3*tm.tmHeight;
    assert(it->natural == max(px(v, it->s.min_height), height + 2*pad));
}

static void test_metrics(HWND parent) {
    reset_model();
    test_dpi = 96;
    HWND view = burin_components_create(parent, effect, NULL);
    assert(view);
    MoveWindow(view, 0, 0, 480, 600, TRUE);
    View *v = (View *)GetWindowLongPtrW(view, GWLP_USERDATA);
    HWND field = editor(v, 0), name = label(v, 0);
    widths = wraps = 0;
    strcpy(rows[0].value, "Updated");
    click(v, REFRESH);
    assert(!widths && !wraps);
    caption(field, L"Updated");

    first_label = "Name as it should be printed on the mailing label";
    strcpy(rows[0].label, "Row zero");
    click(v, REFRESH);
    assert(widths == 2 && wraps == 2 && label(v, 0) == name);
    check_metrics(v, field);
    check_metrics(v, row_text(v, 0));
    int tall = current_item(v, field)->label_height;
    widths = wraps = 0;
    MoveWindow(view, 0, 0, 360, 600, TRUE);
    assert(!widths && wraps == 2*ROWS);
    check_metrics(v, field);
    assert(current_item(v, field)->label_height < tall);

    widths = wraps = 0;
    first_padding = 12;
    click(v, REFRESH);
    assert(!widths && wraps == 1);
    check_metrics(v, field);
    widths = wraps = 0;
    first_gap = 17;
    click(v, REFRESH);
    assert(!widths && !wraps);
    check_metrics(v, field);
    first_size = 21;
    click(v, REFRESH);
    assert(widths == 1 && wraps == 1);
    check_metrics(v, field);

    widths = wraps = 0;
    test_dpi = 144;
    SendMessageW(view, WM_DPICHANGED_AFTERPARENT, 0, 0);
    assert(widths == 2*ROWS && wraps == 2*ROWS);
    check_metrics(v, field);
    check_metrics(v, row_text(v, 0));
    DestroyWindow(view);
    test_dpi = 0;
}

static void test_placement(HWND parent) {
    reset_model();
    HWND view = burin_components_create(parent, effect, NULL);
    assert(view);
    MoveWindow(view, 0, 0, 480, 600, TRUE);
    View *v = (View *)GetWindowLongPtrW(view, GWLP_USERDATA);
    HWND field = editor(v, 0), name = label(v, 0), submit = command_target(v, REFRESH);
    SetFocus(field);
    // Deliver the submit without scrolling its offscreen button into focus.
    WPARAM click_id = MAKEWPARAM(GetDlgCtrlID(submit), BN_CLICKED);
    SendMessageW(view, WM_COMMAND, click_id, (LPARAM)submit);
    unsigned built = builds;
    moves = regions = 0;
    SendMessageW(view, WM_COMMAND, click_id, (LPARAM)submit);
    assert(builds == built + 1 && !moves && !regions && GetFocus() == field);

    SendMessageW(view, WM_VSCROLL, SB_TOP, 0);
    RECT original = bounds(view, field), label_box = bounds(view, name);
    // A native move and a lost region affect only their respective windows.
    assert(MoveWindow(name, label_box.left+1, label_box.top, label_box.right-label_box.left,
                      label_box.bottom-label_box.top, FALSE));
    assert(SetWindowRgn(field, NULL, FALSE));
    fail_move = name;
    fail_region = field;
    position(v, 0);
    assert(!fail_move && !fail_region);
    moves = regions = 0;
    position(v, 0);
    RECT restored = bounds(view, name);
    assert(moves == 1 && regions == 1 && EqualRect(&restored, &label_box));

    // Only the bottom half of the editor can receive pointer input.
    int half = (original.bottom-original.top)/2;
    assert(half > 0);
    moves = regions = 0;
    position(v, original.top + half);
    assert(moves && regions && top(view, field) == -half);
    HRGN hit = CreateRectRgn(0, 0, 0, 0);
    assert(hit && GetWindowRgn(field, hit) == SIMPLEREGION);
    assert(!PtInRegion(hit, 0, half-1) && PtInRegion(hit, 0, half));
    assert(GetWindowRgn(name, hit) == NULLREGION);
    moves = regions = 0;
    SendMessageW(view, WM_VSCROLL, SB_BOTTOM, 0);
    assert(moves && regions && GetWindowRgn(field, hit) == NULLREGION);
    SendMessageW(view, WM_VSCROLL, SB_TOP, 0);
    restored = bounds(view, field);
    assert(EqualRect(&restored, &original));
    assert(GetWindowRgn(field, hit) == SIMPLEREGION && PtInRegion(hit, 0, 0));

    moves = regions = 0;
    MoveWindow(view, 0, 0, 360, 600, TRUE);
    RECT narrow = bounds(view, field);
    assert(moves && regions && !EqualRect(&original, &narrow));
    assert(GetWindowRgn(field, hit) == SIMPLEREGION);
    assert(PtInRegion(hit, narrow.right-narrow.left-1, 0));
    assert(!PtInRegion(hit, narrow.right-narrow.left, 0));
    DeleteObject(hit);
    DestroyWindow(view);
}

static void test_owners(HWND parent) {
    reset_model();
    first_owner = UINT64_C(0x100000007);
    responsive = TRUE;
    HWND view = burin_components_create(parent, effect, NULL);
    assert(view);
    int wide = MulDiv(600, GetDpiForWindow(view), 96);
    MoveWindow(view, 0, 0, wide, 600, TRUE);
    View *v = (View *)GetWindowLongPtrW(view, GWLP_USERDATA);
    HWND field = editor(v, 0), name = label(v, 0), remove = remover(v, 0);
    HWND combo = command_target(v, SORT), title = current_item(v, combo)->label;
    int slot = GetDlgCtrlID(remove);
    FocusTarget original = focus_target(v, 10);
    SetFocus(field);
    SendMessageW(field, EM_SETSEL, 1, 4);
    click(v, DONE);
    assert(editor(v, 0) == field && label(v, 0) == name && GetFocus() == field);
    selection(field, 1, 4);
    command_focus(v, original);
    assert(GetFocus() == field);
    assert(command_target(v, SORT) == combo && current_item(v, combo)->label == title);

    // Refresh replaces the record during dispatch, changing only the high bits.
    click(v, REFRESH);
    assert(!IsWindow(field) && !IsWindow(name) && !IsWindow(remove));
    assert(!IsWindow(combo) && !IsWindow(title) && GetFocus() != editor(v, 0));
    command_focus(v, original);
    assert(GetFocus() == view);
    unsigned acted = activations;
    SendMessageW(view, WM_COMMAND, MAKEWPARAM(slot, BN_CLICKED), (LPARAM)remove);
    assert(activations == acted && !rows[0].hidden);

    static const WCHAR long_text[] = L"012345678901234567890123456789012345";
    field = editor(v, 0);
    SetFocus(field);
    SendMessageW(field, EM_SETSEL, 0, -1);
    SendMessageW(field, EM_REPLACESEL, TRUE, (LPARAM)long_text);
    assert(current_item(v, field)->dirty && !strcmp(rows[0].value, "Name 0"));
    MoveWindow(view, 0, 0, wide/3, 600, TRUE);
    assert(!editor(v, 0) && v->draft_count == 1);
    unsigned warned = warnings;
    click(v, DONE);
    assert(warnings == warned + 1 && activations == acted);
    MoveWindow(view, 0, 0, wide, 600, TRUE);
    caption(editor(v, 0), long_text);
    assert(current_item(v, editor(v, 0))->dirty);

    MoveWindow(view, 0, 0, wide/3, 600, TRUE);
    click(v, REFRESH);
    click(v, DONE);
    assert(activations == acted + 2 && warnings == warned + 1 && !v->draft_count);
    MoveWindow(view, 0, 0, wide, 600, TRUE);
    field = editor(v, 0);
    caption(field, L"Name 0");
    assert(!current_item(v, field)->dirty);

    // A forced projection can also retire a mounted, composing editor.
    SetFocus(field);
    SendMessageW(field, WM_IME_STARTCOMPOSITION, 0, 0);
    SendMessageW(field, EM_SETSEL, 0, -1);
    SendMessageW(field, EM_REPLACESEL, TRUE, (LPARAM)long_text);
    assert(current_item(v, field)->composing && current_item(v, field)->dirty);
    first_owner += UINT64_C(1) << 32;
    combo = command_target(v, SORT);
    SendMessageW(combo, CB_SETCURSEL, 2, 0);
    SendMessageW(view, WM_COMMAND, MAKEWPARAM(GetDlgCtrlID(combo), CBN_SELCHANGE), (LPARAM)combo);
    assert(sort == 0);
    assert(update_view(v, TRUE));
    assert(!IsWindow(field) && !current_item(v, editor(v, 0))->composing);
    caption(editor(v, 0), L"Name 0");
    DestroyWindow(view);
}

static void test_reuse(HWND parent) {
    reset_model();
    HWND view = burin_components_create(parent, effect, NULL);
    assert(view);
    MoveWindow(view, 0, 0, 480, 600, TRUE);
    View *v = (View *)GetWindowLongPtrW(view, GWLP_USERDATA);
    HWND fields[ROWS], labels[ROWS], texts[ROWS], removers[ROWS];
    for (unsigned k = 0; k < ROWS; ++k) {
        mark(fields[k] = editor(v, k));
        mark(labels[k] = label(v, k));
        mark(texts[k] = row_text(v, k));
        mark(removers[k] = remover(v, k));
    }
    HWND heading = v->items[2].label, combo = command_target(v, SORT), box = command_target(v, DONE);
    mark(heading);
    mark(combo);
    mark(box);
    assert(SendMessageW(combo, CB_GETCOUNT, 0, 0) == 3);

    // A native edit reaches the model through the mounted control.
    HWND field = fields[3];
    SetFocus(field);
    assert(GetFocus() == field);
    SendMessageW(field, EM_SETSEL, 0, -1);
    SendMessageW(field, EM_REPLACESEL, TRUE, (LPARAM)L"Ada Lovelace");
    assert(!strcmp(rows[3].value, "Ada Lovelace") && edits == 1);
    SendMessageW(field, EM_SETSEL, 2, 6);

    // An unchanged local submit creates, destroys and refonts nothing.
    // Clicking moves focus to the button, and the projection returns it.
    Work before = work();
    click(v, REFRESH);
    assert(builds == before.builds + 1);
    expect_work("unchanged submit", before, 0, 0, 0, 0);
    assert(GetFocus() == field);
    selection(field, 2, 6);
    caption(field, L"Ada Lovelace");

    // Filtering a non-editing sibling row keeps every other window,
    // the focused editor, its selection, Tab order and label order.
    // Focusing a button can scroll the view, so bounds are compared
    // with a retained neighbor.
    int spacing = top(view, fields[5]) - top(view, fields[4]);
    int stale_id = GetDlgCtrlID(removers[6]);
    before = work();
    SendMessageW(removers[5], BM_CLICK, 0, 0);
    assert(rows[5].hidden && !IsWindow(fields[5]) && !IsWindow(removers[5]));
    assert(!IsWindow(labels[5]) && !IsWindow(texts[5]));
    // Only the status text changed, and only it is replaced.
    expect_work("filter a row", before, 1, 5, 1, 0);
    for (unsigned k = 0; k < ROWS; ++k) {
        if (k == 5) continue;
        assert(same(editor(v, k), fields[k]) && same(label(v, k), labels[k]));
        assert(same(row_text(v, k), texts[k]) && same(remover(v, k), removers[k]));
    }
    assert(same(v->items[2].label, heading) && same(command_target(v, SORT), combo));
    assert(same(command_target(v, DONE), box));
    assert(GetFocus() == field);
    selection(field, 2, 6);
    assert(GetNextDlgTabItem(view, removers[4], FALSE) == fields[6]);
    assert(GetNextDlgTabItem(view, fields[6], FALSE) == removers[6]);
    assert(GetWindow(fields[6], GW_HWNDPREV) == labels[6]);
    assert(GetWindow(labels[6], GW_HWNDPREV) == texts[6]);
    assert(top(view, fields[6]) - top(view, fields[4]) == spacing);

    // A notification from a slot the control no longer holds, or from a
    // destroyed control or a label, activates nothing.
    assert(GetDlgCtrlID(removers[6]) != stale_id);
    unsigned acted = activations;
    SendMessageW(view, WM_COMMAND, MAKEWPARAM(stale_id, BN_CLICKED), (LPARAM)removers[6]);
    SendMessageW(view, WM_COMMAND, MAKEWPARAM(stale_id, BN_CLICKED), (LPARAM)removers[5]);
    SendMessageW(view, WM_COMMAND, MAKEWPARAM(GetDlgCtrlID(labels[6]), BN_CLICKED), (LPARAM)labels[6]);
    assert(activations == acted && !rows[6].hidden);

    // Restoring the row creates only its four windows and the status text.
    rows[5].hidden = FALSE;
    before = work();
    click(v, REFRESH);
    expect_work("restore a row", before, 5, 1, 5, 0);
    HWND back = editor(v, 5);
    assert(back && back != fields[5] && !GetPropW(back, L"BurinReuse"));
    caption(back, L"Name 5");
    assert(GetNextDlgTabItem(view, removers[4], FALSE) == back);
    assert(GetNextDlgTabItem(view, remover(v, 5), FALSE) == fields[6]);
    assert(GetWindow(back, GW_HWNDPREV) == label(v, 5));
    assert(top(view, back) - top(view, fields[4]) == spacing && GetFocus() == field);
    fields[5] = back;
    labels[5] = label(v, 5);
    texts[5] = row_text(v, 5);
    removers[5] = remover(v, 5);

    // Moving the focused row keeps its windows and reorders traversal.
    sequence[2] = 3;
    sequence[3] = 2;
    int offset = top(view, fields[2]) - top(view, fields[1]);
    before = work();
    click(v, REFRESH);
    expect_work("move a row", before, 0, 0, 0, 0);
    assert(same(editor(v, 3), field) && GetFocus() == field);
    selection(field, 2, 6);
    assert(top(view, field) - top(view, fields[1]) == offset && top(view, fields[2]) > top(view, field));
    assert(GetNextDlgTabItem(view, removers[1], FALSE) == field);
    assert(GetNextDlgTabItem(view, removers[3], FALSE) == fields[2]);
    assert(GetWindow(field, GW_HWNDPREV) == labels[3]);

    // A clean editor takes a value the application changed, in place.
    strcpy(rows[7].value, "Grace");
    before = work();
    click(v, REFRESH);
    expect_work("application value", before, 0, 0, 0, 0);
    assert(same(editor(v, 7), fields[7]));
    caption(fields[7], L"Grace");

    // Composition stays with its editor across a forced projection.
    SendMessageW(field, WM_IME_STARTCOMPOSITION, 0, 0);
    assert(current_item(v, field)->composing);
    before = work();
    update_view(v, TRUE);
    expect_work("composing", before, 0, 0, 0, 0);
    assert(same(editor(v, 3), field) && current_item(v, field)->composing);
    SendMessageW(field, WM_IME_ENDCOMPOSITION, 0, 0);
    assert(!current_item(v, field)->composing);

    // Choices keep their windows and native list unless the options change.
    SendMessageW(combo, CB_SETCURSEL, 2, 0);
    SendMessageW(view, WM_COMMAND, MAKEWPARAM(GetDlgCtrlID(combo), CBN_SELCHANGE), (LPARAM)combo);
    assert(sort == 2);
    before = work();
    click(v, DONE);
    expect_work("toggle a checkbox", before, 0, 0, 0, 0);
    assert(checked && SendMessageW(box, BM_GETCHECK, 0, 0) == BST_CHECKED);
    assert(same(command_target(v, DONE), box) && same(command_target(v, SORT), combo));
    assert(SendMessageW(combo, CB_GETCURSEL, 0, 0) == 2);
    option_set = 1;
    sort = 0;
    before = work();
    click(v, REFRESH);
    // New options are listed again and measured with the label's font.
    expect_work("change options", before, 0, 0, 2, 1);
    assert(same(command_target(v, SORT), combo));
    WCHAR first[8];
    assert(SendMessageW(combo, CB_GETLBTEXT, 0, (LPARAM)first) == 4 && !wcscmp(first, L"City"));
    assert(SendMessageW(combo, CB_GETCURSEL, 0, 0) == 0);

    // Crossing the row breakpoint stacks each row with the same windows,
    // and crossing back restores the rows.
    assert(bounds(view, field).left > bounds(view, texts[3]).left);
    responsive = TRUE;
    before = work();
    MoveWindow(view, 0, 0, 360, 600, TRUE);
    assert(builds > before.builds);
    expect_work("narrow breakpoint", before, 0, 0, 0, 0);
    assert(same(editor(v, 3), field) && same(row_text(v, 3), texts[3]) && GetFocus() == field);
    assert(bounds(view, field).right <= 360 && bounds(view, field).left == bounds(view, texts[3]).left);
    assert(top(view, field) > top(view, texts[3]));
    before = work();
    MoveWindow(view, 0, 0, 480, 600, TRUE);
    responsive = FALSE;
    assert(builds > before.builds);
    expect_work("wide breakpoint", before, 0, 0, 0, 0);
    assert(same(editor(v, 3), field) && GetFocus() == field);
    assert(bounds(view, field).left > bounds(view, texts[3]).left);
    selection(field, 2, 6);

    // An incompatible role or password mode rebuilds just that item.
    // Nothing of the previous window, such as its shown text, carries over.
    rows[8].link = TRUE;
    rows[9].password = TRUE;
    SendMessageW(fields[9], WM_SETTEXT, 0, (LPARAM)L"unsaved");
    before = work();
    click(v, REFRESH);
    expect_work("incompatible controls", before, 3, 3, 3, 0);
    assert(!IsWindow(removers[8]) && remover(v, 8) && !GetPropW(remover(v, 8), L"BurinReuse"));
    assert(current_item(v, remover(v, 8))->s.role == BURIN_LINK);
    HWND secret = editor(v, 9);
    assert(!IsWindow(fields[9]) && secret && (GetWindowLongW(secret, GWL_STYLE) & ES_PASSWORD));
    caption(secret, L"Name 9");
    assert(same(editor(v, 3), field));
    assert(same(row_text(v, 9), texts[9]) && !IsWindow(labels[9]));
    assert(GetNextDlgTabItem(view, fields[8], FALSE) == remover(v, 8));
    assert(GetNextDlgTabItem(view, remover(v, 8), FALSE) == secret);
    rows[8].link = rows[9].password = FALSE;
    click(v, REFRESH);
    removers[8] = remover(v, 8);
    fields[9] = editor(v, 9);

    // Navigation rebuilds every action and text window but keeps the fields
    // and their labels: 40 row texts, the heading and status, 40 removers,
    // the select's label and list, the checkbox and the refresh button.
    page = "/people/all";
    before = work();
    click(v, REFRESH);
    expect_work("navigation", before, 86, 86, 86, 1);
    assert(!IsWindow(heading) && !IsWindow(removers[4]) && !IsWindow(box));
    assert(same(editor(v, 4), fields[4]) && same(editor(v, 3), field));
    assert(same(label(v, 3), labels[3]));
    assert(GetNextDlgTabItem(view, field, FALSE) == remover(v, 3));
    assert(!warnings);
    DestroyWindow(view);
    puts("Win32 widget reuse kept identity, focus, selection, composition and order");
}
#endif

int main(void) {
    HWND parent = CreateWindowW(L"STATIC", L"", WS_POPUP | WS_VISIBLE, 0, 0,
        480, 600, NULL, NULL, GetModuleHandleW(NULL), NULL);
    assert(parent);
#ifndef BURIN_REUSE_BASELINE
    test_reuse(parent);
    test_owners(parent);
    test_placement(parent);
    test_metrics(parent);
#endif
    benchmark(parent);
    DestroyWindow(parent);
    return 0;
}
