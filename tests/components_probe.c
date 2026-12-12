// Print the observed application controls for comparison with browser output.
// The reference fixture uses single-line labels. The probe owns no UI content.
#include "burin_components.h"
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    if (argc == 2 && burin_ui_activate((uint32_t)strtoul(argv[1], NULL, 10)) != 1) return 1;
    uint32_t count = 0;
    const BurinElement *tree = burin_ui_elements(&count);
    if (!tree || !count) return 2;
    for (uint32_t i = 0; i < count; i++) {
        const BurinElement *e = tree + i;
        if (e->role == BURIN_PAGE) printf("page\t%s\t%s\n", e->text, e->value);
        if (e->role == BURIN_HEADING || e->role == BURIN_TITLE ||
            e->role == BURIN_TEXT || e->role == BURIN_CAPTION)
            printf("text\t%s\n", e->text);
        if (e->id)
            printf("control\t%u\t%s\t%08x\t%08x\t%u\t%u\t%u\t%u\n",
                   e->id, e->text, e->foreground, e->background,
                   e->font_size, e->weight, e->radius, e->border_width);
    }
    return 0;
}
