// A scripted component model for tests/AndroidReuseSmoke.java. Link it with
// hosts/android/burin_components_jni.c as libburinui.so. Each activation
// changes the tree the way an app that handles its submits locally would,
// then returns 1 so the host projects again through the public ABI.
#include "burin_components.h"
#include <jni.h>
#include <stdio.h>
#include <string.h>

enum { ROWS = 64, CAP = 32 + ROWS * 5, IDS = 400, DRAFT = 64 };
enum { ADD = 1, FILTER, RETITLE, RESTYLE, SWAP, SAVE, SORT, CLEAR, MOVE, REPLACE };
// Row controls add the row key, 1 through ROWS.
enum { EDITOR = 100, REMOVE = 200, UP = 300 };

static int order[ROWS], count, next_key, filtered, retitled, restyled, swapped;
static uint32_t sort_index;
static float width;
static uint64_t owner;
static int calls[IDS], edits[IDS];
static char drafts[ROWS + 1][DRAFT];
static char names[ROWS + 1][3][16];
static char body[ROWS * (DRAFT + 16)];
static BurinElement tree[CAP];
static BurinLayout layouts[CAP];
static uint32_t used;

static void reset(int rows) {
    memset(calls, 0, sizeof calls);
    memset(edits, 0, sizeof edits);
    memset(drafts, 0, sizeof drafts);
    filtered = retitled = restyled = swapped = 0;
    sort_index = 0;
    width = 0;
    owner = UINT64_C(0x8000000100000001);
    count = 0;
    next_key = 1;
    for (int key = 1; key <= ROWS; key++) {
        snprintf(names[key][0], sizeof names[key][0], "Item %d", key);
        snprintf(names[key][1], sizeof names[key][1], "Remove %d", key);
        snprintf(names[key][2], sizeof names[key][2], "Up %d", key);
    }
    while (count < rows && count < ROWS) order[count++] = next_key++;
}

static int shown(int key) { return !filtered || key % 2 == 0; }
static int compact(float w) { return w > 0 && w < 300; }
static int wide(float w) { return w == 0 || w >= 360; }

static int find(int key) {
    for (int i = 0; i < count; i++) if (order[i] == key) return i;
    return -1;
}

uint64_t burin_ui_owner(uint32_t id) {
    if (id == EDITOR + 1 || id == REMOVE + 1 || id == UP + 1) return owner;
    return 0;
}

static void push(uint32_t role, uint32_t id, const char *text, const char *value,
                 uint16_t padding, uint16_t arranged) {
    if (used == CAP) return;
    tree[used] = (BurinElement){
        .role = role, .id = id, .text = text, .value = value,
        .foreground = 0x202020ff, .background = 0xffffffff, .border = 0x808080ff,
        .font_size = 16, .weight = 400, .padding = padding, .gap = 4,
    };
    layouts[used++] = (BurinLayout){ .arranged = arranged };
}

static void end(void) { push(BURIN_END, 0, "", "", 0, 0); }

const BurinElement *burin_ui_elements(uint32_t *out) {
    static const char *const tools[][2] = {
        { "Add", "add" }, { "Filter", "filter" }, { "Retitle", "retitle" }, { "Restyle", "restyle" },
        { "Swap", "swap" }, { "Save", "save" }, { "Sort", "" }, { "Clear", "clear" }, { "Move", "move" },
        { "Replace", "replace" },
    };
    used = 0;
    push(BURIN_APP, 0, "Reuse", "", 8, 0);
    push(BURIN_PAGE, 0, "Rows", "/", 0, 0);
    push(BURIN_TITLE, 0, retitled ? "Rows (renamed)" : "Rows", "", 0, 0);
    push(BURIN_ROW, 0, "", "", 0, 0);
    for (uint32_t id = ADD; id <= REPLACE; id++)
        push(BURIN_SUBMIT, id, id == FILTER && filtered ? "Show all" : tools[id - 1][0], tools[id - 1][1], 4, 0);
    end();
    push(BURIN_FORM, 0, "", "/save", restyled ? 12 : 8, 1);
    for (int i = 0; i < count; i++) {
        int key = order[i];
        if (!shown(key) || (key == 1 && compact(width))) continue;
        push(BURIN_ROW, 0, "", "", 0, 0);
        if (swapped && key == 4) push(BURIN_SUBMIT, EDITOR + key, names[key][0], "four", 4, 0);
        else push(BURIN_TEXTAREA, EDITOR + key, names[key][0], drafts[key], restyled ? 6 : 4, 0);
        push(BURIN_SUBMIT, REMOVE + key, names[key][1], "remove", 4, 0);
        if (wide(width)) push(BURIN_SUBMIT, UP + key, names[key][2], "up", 4, 0);
        end();
    }
    end();
    end();
    end();
    *out = used;
    return used < CAP ? tree : NULL;
}

const BurinLayout *burin_ui_layouts(void) { return layouts; }
const char *burin_ui_font_family(const BurinElement *element) { (void)element; return NULL; }
uint16_t burin_ui_max_width(void) { return 0; }
float burin_ui_viewport_width(void) { return width; }
int burin_ui_disclosure_state(uint32_t id) { (void)id; return -1; }
// Compact widths hide the plain editor. Only the visible narrow layout tests masking.
static int masked(float w) { return calls[SAVE] && !compact(w) && !wide(w); }

int burin_ui_password(uint32_t id) {
    return id == EDITOR + 1 && masked(width);
}

int burin_ui_set_viewport_width(float w) {
    if (!(w > 0) || w > 100000) return 0;
    int changed = wide(width) != wide(w) || compact(width) != compact(w);
    if (changed && masked(w)) strcpy(drafts[1], "sample");
    width = w;
    return changed;
}

int burin_ui_choice(uint32_t id, BurinChoice *out) {
    if (!out) return 0;
    if (id != SORT) {
        *out = (BurinChoice){ 0 };
        return 0;
    }
    *out = (BurinChoice){ .kind = BURIN_SELECT, .selected = sort_index, .count = 2,
                          .label = "Sort", .label_len = 4 };
    return 1;
}

const char *burin_ui_option_label(uint32_t id, uint32_t index, size_t *length) {
    static const char *const options[] = { "Name", "Date" };
    if (!length) return NULL;
    *length = 0;
    if (id != SORT || index >= 2) return NULL;
    *length = strlen(options[index]);
    return options[index];
}

int burin_ui_select(uint32_t id, uint32_t index) {
    if (id != SORT || index >= 2) return 0;
    sort_index = index;
    return 1;
}

// Every call counts, so the test can prove a stale editor never reached the model.
int burin_ui_edit(uint32_t id, const char *utf8, uint32_t length) {
    if (id < IDS) edits[id]++;
    int key = (int)id - EDITOR;
    if (key < 1 || key > ROWS || find(key) < 0 || !shown(key) || (swapped && key == 4)) return 0;
    if (length >= DRAFT || memchr(utf8, '!', length)) return 0;
    memcpy(drafts[key], utf8, length);
    drafts[key][length] = 0;
    return 1;
}

int burin_ui_submits_editor(uint32_t submit_id, uint32_t editor_id) {
    int key = (int)editor_id - EDITOR;
    return submit_id == SAVE && key >= 1 && key <= ROWS && find(key) >= 0;
}

static int row(uint32_t id, uint32_t base) {
    int key = (int)id - (int)base;
    if (key < 1 || key > ROWS) return -1;
    int at = find(key);
    return at >= 0 && shown(key) ? at : -1;
}

int burin_ui_activate(uint32_t id) {
    if (id < IDS) calls[id]++;
    int at;
    switch (id) {
    case ADD:
        if (next_key > ROWS) return -3;
        memmove(order + 1, order, (size_t)count * sizeof *order);
        order[0] = next_key++;
        count++;
        return 1;
    case FILTER: filtered = !filtered; return 1;
    case RETITLE: retitled = !retitled; return 1;
    case RESTYLE: restyled = !restyled; return 1;
    case SWAP: swapped = !swapped; return 1;
    case REPLACE:
        // Keep the projected value and low 32 bits identical.
        owner += UINT64_C(1) << 32;
        return 1;
    case CLEAR:
        for (int i = 0; i < count; i++) if (shown(order[i])) {
            drafts[order[i]][0] = 0;
            break;
        }
        return 1;
    case MOVE:
        if (count < 2) return 0;
        at = order[count - 1];
        memmove(order + 1, order, (size_t)(count - 1) * sizeof *order);
        order[0] = at;
        return 1;
    case SAVE: {
        size_t n = 0;
        body[0] = 0;
        for (int i = 0; i < count; i++) {
            if (!shown(order[i])) continue;
            int wrote = snprintf(body + n, sizeof body - n, "%sitem%d=%s", n ? "&" : "",
                                 order[i], drafts[order[i]]);
            if (wrote < 0 || (size_t)wrote >= sizeof body - n) return -3;
            n += (size_t)wrote;
        }
        return 3;
    }
    }
    if ((at = row(id, REMOVE)) >= 0) {
        memmove(order + at, order + at + 1, (size_t)(count - at - 1) * sizeof *order);
        count--;
        return 1;
    }
    if ((at = row(id, UP)) >= 0) {
        if (at == 0) return 0;
        int key = order[at];
        order[at] = order[at - 1];
        order[at - 1] = key;
        return 1;
    }
    return -1;
}

int burin_ui_activate_at_width(uint32_t id, float w) { (void)w; return burin_ui_activate(id); }
const char *burin_ui_path(void) { return "/save"; }
const char *burin_ui_body(void) { return body; }

int burin_ui_distribute(const BurinLayout *children, float *sizes, uint32_t n, float available) {
    (void)children; (void)sizes; (void)n; (void)available;
    return 0;
}

uint32_t burin_ui_command_get(uint32_t kind, uint32_t index) { (void)kind; (void)index; return 0; }
const char *burin_ui_command_text(uint32_t kind, uint32_t index) { (void)kind; (void)index; return ""; }
int burin_ui_command_event(uint32_t kind, uint32_t arg, const char *text, uint32_t len) {
    (void)kind; (void)arg; (void)text; (void)len;
    return 0;
}

#define TEST(name) JNICALL Java_com_burin_ui_AndroidReuseSmoke_##name

JNIEXPORT void TEST(reset)(JNIEnv *env, jclass cls, jint rows) { (void)env; (void)cls; reset(rows); }
JNIEXPORT jint TEST(calls)(JNIEnv *env, jclass cls, jint id) {
    (void)env; (void)cls;
    return id >= 0 && id < IDS ? calls[id] : -1;
}
JNIEXPORT jint TEST(edits)(JNIEnv *env, jclass cls, jint id) {
    (void)env; (void)cls;
    return id >= 0 && id < IDS ? edits[id] : -1;
}

// Row keys in model order, filtered rows omitted.
JNIEXPORT jintArray TEST(visible)(JNIEnv *env, jclass cls) {
    (void)cls;
    jint keys[ROWS];
    jsize n = 0;
    for (int i = 0; i < count; i++)
        if (shown(order[i]) && (order[i] != 1 || !compact(width))) keys[n++] = order[i];
    jintArray result = (*env)->NewIntArray(env, n);
    if (result && n) (*env)->SetIntArrayRegion(env, result, 0, n, keys);
    return result;
}
