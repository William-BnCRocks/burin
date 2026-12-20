#include "burin_components.h"
#include <assert.h>
#include <string.h>

int main(void) {
    uint32_t count;
    const BurinElement *elements = burin_ui_elements(&count);
    assert(elements);
    unsigned legacy = 0;
    for (uint32_t i = 0; i < count; ++i) {
        const BurinElement *e = elements + i;
        if (e->id == 1 || e->id == 2) {
            assert(e->role == BURIN_SUBMIT && !*e->value);
            assert(!strcmp(e->text, e->id == 1 ? "猫: [ ]: [x]" : "Sort: α: Last"));
            ++legacy;
        }
    }
    assert(legacy == 2);
    BurinChoice c;
    assert(burin_ui_choice(1, &c) && c.kind == BURIN_CHECKBOX && c.checked);
    assert(c.label_len == strlen("猫: [ ]") && !memcmp(c.label, "猫: [ ]", c.label_len));
    assert(burin_ui_activate(1) == 1 && burin_ui_choice(1, &c) && !c.checked);
    assert(burin_ui_choice(2, &c) && c.kind == BURIN_SELECT && c.count == 2 && c.selected == 1);
    assert(c.label_len == strlen("Sort: α") && !memcmp(c.label, "Sort: α", c.label_len));
    size_t n;
    const char *label = burin_ui_option_label(2, 0, &n);
    assert(label && n == strlen("A: 猫") && !memcmp(label, "A: 猫", n));
    assert(!burin_ui_option_label(2, 2, &n) && !n && !burin_ui_option_label(2, 0, NULL));
    assert(!burin_ui_choice(2, NULL) && !burin_ui_choice(5, &c) && !c.kind);
    assert(burin_ui_choice(3, &c) && !c.count && c.selected == UINT32_MAX);
    assert(!burin_ui_select(3, 0) && !burin_ui_select(1, 0) && !burin_ui_select(2, UINT32_MAX));
    assert(burin_ui_select(2, 0) && burin_ui_elements(&count));
    assert(burin_ui_choice(2, &c) && !c.selected);
    assert(burin_ui_activate(5) == 3 && !strcmp(burin_ui_body(), "sort=a%26b&note=&action=save"));
    assert(burin_ui_set_viewport_width(800) && !burin_ui_choice(3, &c));
    assert(burin_ui_elements(&count) && !burin_ui_choice(3, &c) && burin_ui_choice(2, &c));
    assert(burin_ui_activate(6) == 1);
    assert(!burin_ui_choice(2, &c) && !burin_ui_select(2, 1) && !burin_ui_option_label(2, 0, &n));
    assert(burin_ui_elements(&count) && !burin_ui_choice(1, &c));
    burin_ui_reset();
    assert(burin_ui_elements(&count) && burin_ui_choice(1, &c));
    burin_ui_reset();
    assert(!burin_ui_choice(1, &c));
    burin_ui_set_viewport_width(599);
    assert(burin_ui_viewport_width() == 599 && burin_ui_elements(&count));
    assert(burin_ui_choice(3, &c) && c.kind == BURIN_SELECT && !c.count);
    assert(burin_ui_activate(3) == -1);
    assert(burin_ui_activate_at_width(3, 599) == -1);
    assert(burin_ui_choice(3, &c) && c.selected == UINT32_MAX && !burin_ui_select(3, 0));
    assert(burin_ui_activate(2) == 1 && burin_ui_choice(2, &c) && c.selected == 0);
    assert(burin_ui_activate(5) == 3 && !strcmp(burin_ui_body(), "flag=yes&sort=a%26b&note=&action=save"));
    burin_ui_reset();
}
