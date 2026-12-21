// Default: examples/tasks.zig. STATIC_NAVIGATION: examples/navigation.zig.
// SESSION_CAPACITY: tests/components_session_abi.zig.
#include "burin_components.h"
#include <assert.h>
#include <string.h>

static const BurinElement *tree;
static uint32_t count;

static void mount(void) {
    tree = burin_ui_elements(&count);
    assert(tree && count && tree[0].role == BURIN_APP);
}

static void edit(uint32_t id, const char *value) {
    assert(burin_ui_edit(id, value, (uint32_t)strlen(value)) == 1);
}

#ifndef STATIC_NAVIGATION
static const BurinElement *find(uint32_t id) {
    for (uint32_t i = 0; i < count; ++i)
        if (tree[i].id == id) return &tree[i];
    return NULL;
}

static void value(uint32_t id, const char *expected) {
    const BurinElement *field = find(id);
    assert(field && field->role == BURIN_TEXTAREA && !strcmp(field->value, expected));
}

#ifndef SESSION_CAPACITY
static void act(uint32_t id) {
    assert(find(id));
    assert(burin_ui_activate(id) == 1);
    assert(!*burin_ui_path() && !*burin_ui_body());
    mount();
}

static uint32_t add(const char *title) {
    edit(1, title);
    assert(burin_ui_submits_editor(2, 1));
    assert(burin_ui_activate_at_width(2, 640) == 1);
    assert(burin_ui_viewport_width() == 960);
    mount();
    value(1, "");
    for (uint32_t i = 0; i < count; ++i)
        if (tree[i].role == BURIN_TEXTAREA && !strcmp(tree[i].value, title))
            return tree[i].id;
    assert(0);
    return 0;
}
#endif
#endif

int main(void) {
    burin_ui_reset();
    burin_ui_set_viewport_width(960);
    mount();
#ifdef STATIC_NAVIGATION
    assert(burin_ui_owner(4) == 0);
    assert(burin_ui_activate(6) == -2);
    edit(4, "A + B");
    assert(burin_ui_activate_at_width(2, 720) == 1);
    mount();
    assert(burin_ui_activate(6) == 3);
    assert(!strcmp(burin_ui_path(), "/messages"));
    assert(!strcmp(burin_ui_body(), "body=A+%2B+B&intent=send"));
#elif defined(SESSION_CAPACITY)
    BurinChoice choice;
    assert(burin_ui_owner(0) == 0 && burin_ui_owner(1) == UINT64_C(0x100000005));
    edit(1, "draft");
    mount();
    const BurinElement *before = find(1);
    assert(before && burin_ui_choice(5, &choice));
    assert(burin_ui_activate_at_width(2, 720) == -3);
    assert(burin_ui_owner(1) == UINT64_C(0x100000005));
    assert(burin_ui_viewport_width() == 960);
    assert(!strcmp(before->value, "draft") && burin_ui_choice(5, &choice));
    assert(!strcmp(burin_ui_command_text(0, 0), "Before"));
    mount();
    value(1, "draft");
    assert(burin_ui_command_event(1, 1, NULL, 0) == 1);
    assert(burin_ui_command_event(3, 0, NULL, 0) == 2);
    uint32_t target = burin_ui_command_get(10, 0);
    assert(target == 3 && burin_ui_activate(target) == 1);
    assert(burin_ui_owner(1) == UINT64_C(0x200000005));
    assert(!burin_ui_choice(5, &choice));
    assert(!strcmp(burin_ui_command_text(0, 0), "After"));
    mount();
    value(1, "");
    assert(burin_ui_command_get(14, 0) == 4);
    assert(burin_ui_choice(5, &choice));
    assert(burin_ui_activate(4) == 3);
    assert(!strcmp(burin_ui_body(), "title=&do=send"));
#else
    assert(burin_ui_owner(1) == 0);
    uint32_t a = add("First new task");
    uint32_t b = add("Second new task");
    assert(a && b && a != b && find(a) && find(b));
    if (find(a) > find(b)) {
        uint32_t tmp = a;
        a = b;
        b = tmp;
    }
    edit(a, "Keep this draft");
    edit(b, "Updated task");
    assert(burin_ui_activate(UINT32_MAX) == -1);
    assert(!burin_ui_edit(UINT32_MAX, "x", 1));
    mount();
    value(a, "Keep this draft");
    value(b, "Updated task");
    act(b + 1);
    act(b + 3);
    assert(find(a) && find(b) && find(b) < find(a));
    value(a, "Keep this draft");
    value(b, "Updated task");
    act(b + 2);
    act(4);
    assert(!find(b) && burin_ui_activate(b + 2) == -1);
    value(a, "Keep this draft");
    act(5);
    assert(!find(a));
    value(b, "Updated task");
    act(3);
    burin_ui_set_viewport_width(800);
    assert(burin_ui_viewport_width() == 800);
    mount();
    assert(burin_ui_activate_at_width(7, 720) == 1);
    mount();
    assert(burin_ui_viewport_width() == 720);
    act(8);
    value(b, "Updated task");
    act(b + 4);
    assert(!find(b));
    burin_ui_reset();
    mount();
    assert(!find(a) && !find(b));
    value(1, "");
#endif
    return 0;
}
