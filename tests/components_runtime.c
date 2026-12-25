// Drive a live Zig view through the installed C header alone.
#include "burin_components.h"
#include <stdio.h>
#include <string.h>

void test_mount(int live);
void test_stream(unsigned char byte);
void test_notice(int show);

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); return 1; } } while (0)

static void wake(void *context) { ++*(int *)context; }

int main(void) {
    int wakes = 0;
    uint32_t count = 0;
    uint64_t revision = 0;
    const BurinElement *tree = burin_ui_elements(&count);
    CHECK(tree && count == 5 && !strcmp(tree[2].text, "One moment"));

    burin_ui_set_wake(wake, &wakes);
    test_mount(1);
    CHECK(wakes == 1);
    const BurinPatch *patch = burin_ui_patches(revision, &revision, &count);
    CHECK(patch && count == 1 && patch->kind == BURIN_PATCH_INSERT && patch->index == 0);
    CHECK(patch->count == 11 && patch->element[0].role == BURIN_APP && patch->element[10].role == BURIN_END);
    CHECK(patch->element[2].id == 1 && patch->element[3].id == 10 && patch->element[6].id == 20);
    CHECK(burin_ui_edit(20, "draft", 5));
    patch = burin_ui_patches(revision, &revision, &count);
    CHECK(patch && count == 1 && patch->kind == BURIN_PATCH_SET_STATE && patch->id == 20 && !strcmp(patch->element->value, "draft"));

    for (int i = 1; i <= 50; ++i) {
        test_stream((unsigned char)('a' + i % 26));
        CHECK(wakes == 1 + i && burin_ui_revision() != revision);
        patch = burin_ui_patches(revision, &revision, &count);
        CHECK(patch && count == 1 && patch->kind == BURIN_PATCH_SET_TEXT && patch->id == 10);
        CHECK(patch->index == 3 && patch->count == 1 && strlen(patch->element->text) == (size_t)i);
        CHECK(burin_ui_revision() == revision);
    }
    test_notice(1);
    patch = burin_ui_patches(revision, &revision, &count);
    CHECK(patch && count == 1 && patch->kind == BURIN_PATCH_INSERT && patch->id == 11 && patch->index == 3 && patch->layout);
    test_notice(0);
    patch = burin_ui_patches(revision, &revision, &count);
    CHECK(patch && count == 1 && patch->kind == BURIN_PATCH_REMOVE && patch->id == 11 && !patch->element);
    patch = burin_ui_patches(revision, &revision, &count);
    CHECK(patch && count == 0);

    CHECK(burin_ui_activate(21) == 3 && !strcmp(burin_ui_body(), "body=draft&do=send"));
    test_mount(0);
    burin_ui_set_wake(NULL, NULL);
    tree = burin_ui_elements(&count);
    CHECK(tree && count == 5 && !strcmp(tree[2].text, "One moment"));
    return 0;
}
