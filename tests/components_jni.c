// Exercise the actual JNI loop with failures at each local-frame operation.
#include "burin_components.h"
#include <assert.h>
#include <jni.h>
#include <stdio.h>
#include <string.h>

JNIEXPORT jboolean JNICALL Java_com_burin_ui_BurinComponents_render(JNIEnv *, jobject);
static unsigned step, fail_at, pushed, popped, appended;
static jboolean pending;
static unsigned with_family;
static char token;

static int failed(void) {
    assert(!pending);
    if (++step == fail_at) pending = JNI_TRUE;
    return pending;
}

static jclass get_class(JNIEnv *env, jobject obj) {
    (void)env; (void)obj;
    return (jclass)&token;
}

static jmethodID method(JNIEnv *env, jclass cls, const char *name, const char *sig) {
    (void)env; (void)cls;
    assert(strcmp(name, "append") == 0 && strcmp(sig, "(II[B[B[I[B)V") == 0);
    return (jmethodID)&token;
}

static jint push(JNIEnv *env, jint capacity) {
    (void)env;
    assert(capacity == 3 || capacity == 4);
    if (capacity == 4) ++with_family;
    if (failed()) return JNI_ERR;
    pushed++;
    return JNI_OK;
}

static jobject pop(JNIEnv *env, jobject result) {
    (void)env;
    assert(popped < pushed);
    popped++;
    return result;
}

static jbyteArray byte_array(JNIEnv *env, jsize n) {
    (void)env; (void)n;
    return failed() ? NULL : (jbyteArray)&token;
}

static jintArray int_array(JNIEnv *env, jsize n) {
    (void)env;
    assert(n == 25);
    return failed() ? NULL : (jintArray)&token;
}

static void put_bytes(JNIEnv *env, jbyteArray a, jsize start, jsize n, const jbyte *data) {
    (void)env; (void)a; (void)start; (void)n; (void)data;
    failed();
}

static void put_ints(JNIEnv *env, jintArray a, jsize start, jsize n, const jint *data) {
    (void)env; (void)a; (void)data;
    assert(start == 0 && n == 25);
    failed();
}

static void append(JNIEnv *env, jobject view, jmethodID id, ...) {
    (void)env; (void)view; (void)id;
    if (!failed()) appended++;
}

static jboolean exception(JNIEnv *env) {
    (void)env;
    return pending;
}

int main(void) {
    static const struct JNINativeInterface_ methods = {
        .GetObjectClass = get_class, .GetMethodID = method,
        .PushLocalFrame = push, .PopLocalFrame = pop, .ExceptionCheck = exception,
        .NewByteArray = byte_array, .NewIntArray = int_array,
        .SetByteArrayRegion = put_bytes, .SetIntArrayRegion = put_ints,
        .CallVoidMethod = append,
    };
    JNIEnv env = &methods;
    uint32_t count = 0;
    const BurinElement *tree = burin_ui_elements(&count);
    assert(tree && count);
    unsigned families = 0;
    for (unsigned i = 0; i < count; ++i)
        if (burin_ui_font_family(tree + i)) ++families;
    assert(Java_com_burin_ui_BurinComponents_render(&env, NULL));
    assert(with_family == families);
    assert(pushed == count && popped == count && appended == count);
    const unsigned operations = step;
    for (fail_at = 1; fail_at <= operations; fail_at++) {
        step = pushed = popped = appended = 0;
        pending = JNI_FALSE;
        assert(!Java_com_burin_ui_BurinComponents_render(&env, NULL));
        assert(pending && step == fail_at && pushed == popped && appended < count);
    }
    printf("JNI frame balance passed at %u failure points\n", operations);
    return 0;
}
