// zig cc -target x86_64-windows-gnu -std=c11 -Iinclude tests/components_windows_reuse.c -luser32 -lgdi32 -lole32 -loleacc -loleaut32 -luuid -o reuse.exe
// Mounted widget reuse on real Win32 controls. A synthetic keyed form is
// projected again after local submits, filters, moves and incompatible
// changes. Run on a Windows desktop.
//
// Paired measurement of an earlier host: copy its burin_components.c and
// burin_disclosure.h into one directory, then build with -DBURIN_REUSE_BASELINE
// -DBURIN_COMPONENTS_SOURCE='"that/dir/burin_components.c"' to skip the
// identity checks and print only the same per-projection counts.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#undef NDEBUG
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "burin_components.h"

enum { ROWS = 40, REFRESH = 99, SORT = 91, DONE = 92 };
static struct { char value[32], label[16]; BOOL hidden, password, link; } rows[ROWS];
static unsigned sequence[ROWS];
static const char *page = "/people";
static char status[32];
static unsigned sort, checked, option_set, activations, edits, builds;
static float model_width;
static BOOL responsive;
static BurinElement tree[8 + 5*ROWS];
static BurinLayout specs[8 + 5*ROWS];
static unsigned count;

static void add(unsigned role, unsigned id, const char *text, const char *value) {
    tree[count] = (BurinElement){.role=role, .id=id, .text=text, .value=value ? value : "",
        .font_size=14, .weight=400, .gap=4, .min_height=24};
    specs[count++] = (BurinLayout){0};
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
        add(BURIN_ROW, 0, "", NULL);
        add(BURIN_TEXT, 0, rows[k].label, NULL);
        add(BURIN_TEXTAREA, 10 + k, "Name", rows[k].value);
        add(rows[k].link ? BURIN_LINK : BURIN_SUBMIT, 200 + k, "Remove", rows[k].link ? "/gone" : "remove");
        add(BURIN_END, 0, "", NULL);
    }
    add(BURIN_END, 0, "", NULL);
    add(BURIN_SUBMIT, SORT, "Sort", "");
    add(BURIN_SUBMIT, DONE, "Done", "");
    add(BURIN_SUBMIT, REFRESH, "Refresh", "refresh");
    add(BURIN_END, 0, "", NULL);
    add(BURIN_END, 0, "", NULL);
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
    assert(id >= 10 && id < 10 + ROWS && n < sizeof rows[0].value);
    memcpy(rows[id - 10].value, s, n);
    rows[id - 10].value[n] = 0;
    edits++;
    return 1;
}
int burin_ui_submits_editor(uint32_t submit_id, uint32_t editor_id) { (void)submit_id; (void)editor_id; return 0; }
int burin_ui_activate(uint32_t id) {
    activations++;
    if (id == DONE) checked = !checked;
    else if (id >= 200 && id < 200 + ROWS) rows[id - 200].hidden = TRUE;
    else assert(id == REFRESH);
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

// Count the native work each projection does.
static unsigned creates, destroys, fonts_set, resets, warnings;
#define CreateWindowExW(...) (++creates, CreateWindowExW(__VA_ARGS__))
#define DestroyWindow(h) (++destroys, DestroyWindow(h))
#define SendMessageW(h, m, w, l) \
    ((m) == WM_SETFONT ? ++fonts_set : (m) == CB_RESETCONTENT ? ++resets : 0, SendMessageW(h, m, w, l))
#define MessageBoxW(owner, text, title, flags) ((void)(owner), (void)(text), ++warnings)
#ifndef BURIN_COMPONENTS_SOURCE
#define BURIN_COMPONENTS_SOURCE "../hosts/windows/burin_components.c"
#endif
#include BURIN_COMPONENTS_SOURCE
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
    responsive = FALSE;
}

static void click(View *v, uint32_t id) {
    HWND h = command_target(v, id);
    assert(h);
    SendMessageW(h, BM_CLICK, 0, 0);
}

static void counts(unsigned *c, unsigned *d, unsigned *f, unsigned *r) {
    *c = creates; *d = destroys; *f = fonts_set; *r = resets;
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
    for (int filter = 0; filter < 2; ++filter) {
        enum { RUNS = 200 };
        unsigned c, d, f, r;
        counts(&c, &d, &f, &r);
        QueryPerformanceCounter(&start);
        for (int i = 0; i < RUNS; ++i) {
            if (filter) rows[7].hidden = !rows[7].hidden;
            click(v, REFRESH);
        }
        QueryPerformanceCounter(&end);
        double us = (double)(end.QuadPart - start.QuadPart) * 1e6 / (double)hz.QuadPart / RUNS;
        printf("%s, %u rows: %.1f created, %.1f destroyed, %.1f WM_SETFONT, %.1f us per projection\n",
               filter ? "filter one row" : "unchanged submit", ROWS,
               (creates - c) / (double)RUNS, (destroys - d) / (double)RUNS,
               (fonts_set - f) / (double)RUNS, us);
    }
    DestroyWindow(view);
}

#ifndef BURIN_REUSE_BASELINE
static RECT bounds(HWND view, HWND h) {
    RECT r;
    assert(h && GetWindowRect(h, &r));
    MapWindowPoints(NULL, view, (POINT *)&r, 2);
    return r;
}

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
    unsigned c, d, f, r;
    counts(&c, &d, &f, &r);
    unsigned built = builds;
    click(v, REFRESH);
    assert(builds == built + 1);
    assert(creates == c && destroys == d && fonts_set == f && resets == r);
    assert(GetFocus() == field);
    selection(field, 2, 6);
    caption(field, L"Ada Lovelace");

    // Filtering a non-editing sibling row keeps every other window,
    // the focused editor, its selection, Tab order and label order.
    RECT gap = bounds(view, fields[5]);
    int stale_id = GetDlgCtrlID(removers[6]);
    counts(&c, &d, &f, &r);
    SendMessageW(removers[5], BM_CLICK, 0, 0);
    assert(rows[5].hidden && !IsWindow(fields[5]) && !IsWindow(removers[5]));
    assert(!IsWindow(labels[5]) && !IsWindow(texts[5]));
    // Only the status text changed, and only it is replaced.
    assert(creates == c + 1 && destroys == d + 5 && fonts_set == f + 1 && resets == r);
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
    assert(bounds(view, fields[6]).top == gap.top);

    // A notification from a slot the control no longer holds, or from a
    // destroyed control, activates nothing.
    assert(GetDlgCtrlID(removers[6]) != stale_id);
    unsigned acted = activations;
    SendMessageW(view, WM_COMMAND, MAKEWPARAM(stale_id, BN_CLICKED), (LPARAM)removers[6]);
    SendMessageW(view, WM_COMMAND, MAKEWPARAM(stale_id, BN_CLICKED), (LPARAM)removers[5]);
    SendMessageW(view, WM_COMMAND, MAKEWPARAM(GetDlgCtrlID(labels[6]), BN_CLICKED), (LPARAM)labels[6]);
    assert(activations == acted && !rows[6].hidden);

    // Restoring the row creates only its windows, in document order.
    rows[5].hidden = FALSE;
    counts(&c, &d, &f, &r);
    click(v, REFRESH);
    assert(creates == c + 5 && destroys == d + 1);
    HWND back = editor(v, 5);
    assert(back && back != fields[5] && !GetPropW(back, L"BurinReuse"));
    caption(back, L"Name 5");
    assert(GetNextDlgTabItem(view, removers[4], FALSE) == back);
    assert(GetNextDlgTabItem(view, remover(v, 5), FALSE) == fields[6]);
    assert(bounds(view, back).top == gap.top && GetFocus() == field);
    fields[5] = back;
    removers[5] = remover(v, 5);

    // Moving the focused row keeps its windows and reorders traversal.
    sequence[2] = 3;
    sequence[3] = 2;
    RECT above = bounds(view, fields[2]);
    counts(&c, &d, &f, &r);
    click(v, REFRESH);
    assert(creates == c && destroys == d && fonts_set == f);
    assert(same(editor(v, 3), field) && GetFocus() == field);
    selection(field, 2, 6);
    assert(bounds(view, field).top == above.top && bounds(view, fields[2]).top > above.top);
    assert(GetNextDlgTabItem(view, removers[1], FALSE) == field);
    assert(GetNextDlgTabItem(view, removers[3], FALSE) == fields[2]);
    assert(GetWindow(field, GW_HWNDPREV) == labels[3]);

    // A clean editor takes a value the application changed, in place.
    strcpy(rows[7].value, "Grace");
    click(v, REFRESH);
    assert(same(editor(v, 7), fields[7]));
    caption(fields[7], L"Grace");

    // Composition stays with its editor across a forced projection.
    SendMessageW(field, WM_IME_STARTCOMPOSITION, 0, 0);
    assert(current_item(v, field)->composing);
    update_view(v, TRUE);
    Item *it = current_item(v, field);
    assert(same(editor(v, 3), field) && it->composing);
    SendMessageW(field, WM_IME_ENDCOMPOSITION, 0, 0);
    assert(!current_item(v, field)->composing);

    // Choices keep their windows and native list unless the options change.
    SendMessageW(combo, CB_SETCURSEL, 2, 0);
    SendMessageW(view, WM_COMMAND, MAKEWPARAM(GetDlgCtrlID(combo), CBN_SELCHANGE), (LPARAM)combo);
    assert(sort == 2);
    counts(&c, &d, &f, &r);
    click(v, DONE);
    assert(checked && SendMessageW(box, BM_GETCHECK, 0, 0) == BST_CHECKED);
    assert(same(command_target(v, DONE), box) && same(command_target(v, SORT), combo));
    assert(resets == r && SendMessageW(combo, CB_GETCURSEL, 0, 0) == 2);
    option_set = 1;
    sort = 0;
    click(v, REFRESH);
    assert(same(command_target(v, SORT), combo) && resets == r + 1);
    WCHAR first[8];
    assert(SendMessageW(combo, CB_GETLBTEXT, 0, (LPARAM)first) == 4 && !wcscmp(first, L"City"));
    assert(SendMessageW(combo, CB_GETCURSEL, 0, 0) == 0);

    // A responsive projection keeps the same windows at their new bounds.
    responsive = TRUE;
    counts(&c, &d, &f, &r);
    MoveWindow(view, 0, 0, 360, 600, TRUE);
    responsive = FALSE;
    assert(builds > built && creates == c && destroys == d && fonts_set == f);
    assert(same(editor(v, 3), field) && GetFocus() == field);
    assert(bounds(view, field).right <= 360);

    // An incompatible role or password mode rebuilds just that item.
    // Nothing of the previous window, such as its shown text, carries over.
    rows[8].link = TRUE;
    rows[9].password = TRUE;
    SendMessageW(fields[9], WM_SETTEXT, 0, (LPARAM)L"unsaved");
    counts(&c, &d, &f, &r);
    click(v, REFRESH);
    assert(!IsWindow(removers[8]) && remover(v, 8) && !GetPropW(remover(v, 8), L"BurinReuse"));
    assert(current_item(v, remover(v, 8))->s.role == BURIN_LINK);
    HWND secret = editor(v, 9);
    assert(!IsWindow(fields[9]) && secret && (GetWindowLongW(secret, GWL_STYLE) & ES_PASSWORD));
    caption(secret, L"Name 9");
    assert(creates == c + 3 && destroys == d + 3 && same(editor(v, 3), field));
    assert(same(row_text(v, 9), texts[9]) && !IsWindow(labels[9]));
    assert(GetNextDlgTabItem(view, fields[8], FALSE) == remover(v, 8));
    assert(GetNextDlgTabItem(view, remover(v, 8), FALSE) == secret);
    rows[8].link = rows[9].password = FALSE;
    click(v, REFRESH);
    removers[8] = remover(v, 8);
    fields[9] = editor(v, 9);

    // Navigation rebuilds actions and page text but keeps fields.
    page = "/people/all";
    counts(&c, &d, &f, &r);
    click(v, REFRESH);
    assert(!IsWindow(heading) && !IsWindow(removers[4]) && !IsWindow(box));
    assert(same(editor(v, 4), fields[4]) && same(editor(v, 3), field));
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
#endif
    benchmark(parent);
    DestroyWindow(parent);
    return 0;
}
