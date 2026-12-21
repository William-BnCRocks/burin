// Link the Android bridge with tests/components_choices.zig and JDK headers.
#include "burin_components.h"
#include <assert.h>
#include <jni.h>
#include <stdarg.h>
#include <string.h>

JNIEXPORT jboolean JNICALL Java_com_burin_ui_BurinComponents_render(JNIEnv *, jobject);
JNIEXPORT jbyteArray JNICALL Java_com_burin_ui_BurinComponents_optionLabel(JNIEnv *, jclass, jint, jint);
JNIEXPORT jboolean JNICALL Java_com_burin_ui_BurinComponents_selectOption(JNIEnv *, jclass, jint, jint);
JNIEXPORT jint JNICALL Java_com_burin_ui_BurinComponents_activate(JNIEnv *, jclass, jint);

static struct Buffer { jsize n; char data[256]; } buffers[3];
enum { expected = (1 << 1) | (1 << 2) | (1 << 3) | (1 << 5) };
static int used, seen, checked = 1, selected = 1;
static jint fields[25];
static char token;

static jclass type(JNIEnv *env, jobject view) {
    (void)env; (void)view;
    return (jclass)&token;
}

static jmethodID method(JNIEnv *env, jclass cls, const char *name, const char *sig) {
    (void)env; (void)cls;
    assert(!strcmp(name, "append") && !strcmp(sig, "(II[B[B[I[B)V"));
    return (jmethodID)&token;
}

static jint push(JNIEnv *env, jint capacity) {
    (void)env;
    assert(capacity == 3 || capacity == 4);
    used = 0;
    return JNI_OK;
}

static jobject pop(JNIEnv *env, jobject result) {
    (void)env;
    used = 0;
    return result;
}

static jboolean exception(JNIEnv *env) { (void)env; return JNI_FALSE; }

static jbyteArray bytes(JNIEnv *env, jsize n) {
    (void)env;
    assert(used < 3 && n >= 0 && n <= 256);
    buffers[used].n = n;
    return (jbyteArray)&buffers[used++];
}

static void copy(JNIEnv *env, jbyteArray array, jsize start, jsize n, const jbyte *data) {
    (void)env;
    struct Buffer *b = (void *)array;
    assert(!start && n == b->n);
    memcpy(b->data, data, n);
}

static jintArray ints(JNIEnv *env, jsize n) {
    (void)env;
    assert(n == 25);
    return (jintArray)fields;
}

static void put(JNIEnv *env, jintArray array, jsize start, jsize n, const jint *data) {
    (void)env;
    assert(array == (jintArray)fields && !start && n == 25);
    memcpy(fields, data, sizeof fields);
}

static void expect(jbyteArray array, const char *s) {
    struct Buffer *b = (void *)array;
    assert(b && (size_t)b->n == strlen(s) && !memcmp(b->data, s, b->n));
}

static void append(JNIEnv *env, jobject view, jmethodID method_id, ...) {
    (void)env; (void)view;
    va_list args;
    va_start(args, method_id);
    jint role = va_arg(args, jint);
    jint id = va_arg(args, jint);
    jbyteArray label = va_arg(args, jbyteArray);
    va_end(args);
    if (role != BURIN_SUBMIT) return;
    switch (id) {
    case 1:
        expect(label, "猫: [ ]");
        assert(fields[22] == BURIN_CHECKBOX && fields[23] == checked);
        break;
    case 2:
        expect(label, "Sort: α");
        assert(fields[22] == BURIN_SELECT && fields[23] == selected && fields[24] == 2);
        break;
    case 3:
        expect(label, "Empty");
        assert(fields[22] == BURIN_SELECT && fields[23] == -1 && fields[24] == 0);
        break;
    case 5:
        expect(label, "Save");
        assert(!fields[22] && fields[23] == -1);
        break;
    default: assert(0);
    }
    seen |= 1 << id;
}

int main(void) {
    static const struct JNINativeInterface_ methods = {
        .GetObjectClass = type, .GetMethodID = method, .ExceptionCheck = exception,
        .PushLocalFrame = push, .PopLocalFrame = pop, .CallVoidMethod = append,
        .NewByteArray = bytes, .SetByteArrayRegion = copy,
        .NewIntArray = ints, .SetIntArrayRegion = put,
    };
    JNIEnv env = &methods;
    uint32_t count = 0;
    burin_ui_set_viewport_width(400);
    assert(burin_ui_viewport_width() == 400);
    assert(burin_ui_elements(&count) && count && "choice fixture must project before JNI");
    assert(Java_com_burin_ui_BurinComponents_render(&env, NULL) && seen == expected);
    expect(Java_com_burin_ui_BurinComponents_optionLabel(&env, NULL, 2, 0), "A: 猫");
    expect(Java_com_burin_ui_BurinComponents_optionLabel(&env, NULL, 2, 1), "Last");
    assert(!Java_com_burin_ui_BurinComponents_optionLabel(&env, NULL, 3, 0));
    assert(Java_com_burin_ui_BurinComponents_selectOption(&env, NULL, 2, 0));
    assert(!Java_com_burin_ui_BurinComponents_selectOption(&env, NULL, 2, 2));
    assert(Java_com_burin_ui_BurinComponents_activate(&env, NULL, 1) == 1);
    seen = checked = selected = 0;
    assert(Java_com_burin_ui_BurinComponents_render(&env, NULL) && seen == expected);
    assert(Java_com_burin_ui_BurinComponents_activate(&env, NULL, 5) == 3);
    assert(!strcmp(burin_ui_body(), "sort=a%26b&note=&action=save"));
    assert(Java_com_burin_ui_BurinComponents_activate(&env, NULL, 6) == 1);
    assert(Java_com_burin_ui_BurinComponents_render(&env, NULL));
    assert(!Java_com_burin_ui_BurinComponents_selectOption(&env, NULL, 2, 1));
}
