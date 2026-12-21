/*
 * Compile this C11 source with the NDK and -Iinclude, linking the Zig UI exports
 * into the host .so. Load it before calling setContentView(new BurinComponents(
 * this, effects)) on the Activity thread. Keep com.burin.ui.BurinComponents
 * and its members when shrinking (JNI calls append by name).
 */
#include "burin_components.h"
#include <jni.h>
#include <string.h>
#include <stdlib.h>

// Transport ordinary UTF-8 as bytes, including supplementary characters.
static jbyteArray slice(JNIEnv *env, const char *s, size_t length) {
    if (length > INT32_MAX || (!s && length)) return NULL;
    jsize n = (jsize)length;
    jbyteArray result = (*env)->NewByteArray(env, n);
    if (result && n)
        (*env)->SetByteArrayRegion(env, result, 0, n, (const jbyte *)s);
    return result;
}

static jbyteArray bytes(JNIEnv *env, const char *s) {
    return slice(env, s, s ? strlen(s) : 0);
}

JNIEXPORT jlong JNICALL
Java_com_burin_ui_BurinComponents_recordOwner(JNIEnv *env, jclass cls, jint id) {
    (void)env;
    (void)cls;
    return (jlong)burin_ui_owner((uint32_t)id);
}

JNIEXPORT jbyteArray JNICALL
Java_com_burin_ui_BurinComponents_optionLabel(JNIEnv *env, jclass cls, jint id, jint index) {
    (void)cls;
    size_t length = 0;
    const char *label = burin_ui_option_label((uint32_t)id, (uint32_t)index, &length);
    return label ? slice(env, label, length) : NULL;
}

JNIEXPORT jboolean JNICALL
Java_com_burin_ui_BurinComponents_selectOption(JNIEnv *env, jclass cls, jint id, jint index) {
    (void)env;
    (void)cls;
    return burin_ui_select((uint32_t)id, (uint32_t)index) != 0;
}

// The caller owns the frame, including all early returns and pending exceptions.
static jboolean append_element(JNIEnv *env, jobject view, jmethodID append, const BurinElement *e,
                               const BurinLayout *l, const char *family) {
    BurinChoice choice = {0};
    int typed = e->role == BURIN_SUBMIT && burin_ui_choice(e->id, &choice);
    if (choice.count > INT32_MAX) return JNI_FALSE;
    const jint style[] = {
        (jint)e->foreground, (jint)e->background, (jint)e->border,
        e->font_size, e->weight, e->padding, e->gap, e->radius,
        e->border_width, e->min_height, e->align,
        (jint)l->scroll_id, l->arranged, l->scroll, l->collapse_below, l->viewport,
        l->height, l->tracked, l->fixed, l->weight, l->min_size, l->max_size,
        (jint)choice.kind,
        // STATE on an untyped submit distinguishes disclosures from ordinary intents.
        !typed ? (e->role == BURIN_SUBMIT ? burin_ui_disclosure_state(e->id) : -1) :
        choice.kind == BURIN_CHECKBOX ? (jint)choice.checked :
            (choice.selected == UINT32_MAX ? -1 : (jint)choice.selected),
        (jint)choice.count
    };
    jbyteArray text = typed ? slice(env, choice.label, choice.label_len) : bytes(env, e->text);
    if (!text || (*env)->ExceptionCheck(env)) return JNI_FALSE;
    jbyteArray value = bytes(env, e->value);
    if (!value || (*env)->ExceptionCheck(env)) return JNI_FALSE;
    jsize n = sizeof(style) / sizeof(style[0]);
    jintArray fields = (*env)->NewIntArray(env, n);
    if (!fields || (*env)->ExceptionCheck(env)) return JNI_FALSE;
    (*env)->SetIntArrayRegion(env, fields, 0, n, style);
    if ((*env)->ExceptionCheck(env)) return JNI_FALSE;
    jbyteArray font = NULL;
    if (family && *family) {
        font = bytes(env, family);
        if (!font || (*env)->ExceptionCheck(env)) return JNI_FALSE;
    }
    (*env)->CallVoidMethod(env, view, append, (jint)e->role, (jint)e->id,
                           text, value, fields, font);
    return JNI_TRUE;
}

JNIEXPORT jboolean JNICALL
Java_com_burin_ui_BurinComponents_render(JNIEnv *env, jobject view) {
    jclass cls = (*env)->GetObjectClass(env, view);
    if (!cls) return JNI_FALSE;
    jmethodID append = (*env)->GetMethodID(env, cls, "append", "(II[B[B[I[B)V");
    if (!append) return JNI_FALSE;

    uint32_t count = 0;
    const BurinElement *tree = burin_ui_elements(&count);
    if (!tree || !count) return JNI_FALSE;
    const BurinLayout *layouts = burin_ui_layouts();
    if (!layouts) return JNI_FALSE;
    for (uint32_t i = 0; i < count; ++i) {
        const BurinElement *e = &tree[i];
        const char *family = burin_ui_font_family(e);
        if ((*env)->PushLocalFrame(env, family && *family ? 4 : 3) < 0) return JNI_FALSE;
        jboolean ok = append_element(env, view, append, e, &layouts[i], family);
        (*env)->PopLocalFrame(env, NULL);
        if (!ok || (*env)->ExceptionCheck(env)) return JNI_FALSE;
    }
    return JNI_TRUE;
}

// Logical width in dp. Nonzero when the visible tree changed.
JNIEXPORT jint JNICALL
Java_com_burin_ui_BurinComponents_viewport(JNIEnv *env, jclass cls, jfloat width) {
    (void)env;
    (void)cls;
    return burin_ui_set_viewport_width(width);
}

// The width the model kept, or zero before any accepted width.
JNIEXPORT jfloat JNICALL
Java_com_burin_ui_BurinComponents_acceptedViewport(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    return burin_ui_viewport_width();
}

// The authored app content limit in dp, or zero for the full width.
JNIEXPORT jint JNICALL
Java_com_burin_ui_BurinComponents_maxWidth(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    return (jint)burin_ui_max_width();
}

JNIEXPORT jboolean JNICALL
Java_com_burin_ui_BurinComponents_password(JNIEnv *env, jclass cls, jint id) {
    (void)env;
    (void)cls;
    return burin_ui_password((uint32_t)id) != 0;
}

JNIEXPORT jboolean JNICALL
Java_com_burin_ui_BurinComponents_edit(JNIEnv *env, jclass cls, jint id, jbyteArray data) {
    (void)cls;
    jsize n = (*env)->GetArrayLength(env, data);
    if (!n) return burin_ui_edit((uint32_t)id, "", 0) != 0;
    jbyte *p = (*env)->GetByteArrayElements(env, data, NULL);
    if (!p) return JNI_FALSE;
    int ok = burin_ui_edit((uint32_t)id, (const char *)p, (uint32_t)n);
    (*env)->ReleaseByteArrayElements(env, data, p, JNI_ABORT);
    return ok != 0;
}

JNIEXPORT jboolean JNICALL
Java_com_burin_ui_BurinComponents_submitsEditor(JNIEnv *env, jclass cls, jint submit_id, jint editor_id) {
    (void)env;
    (void)cls;
    return burin_ui_submits_editor((uint32_t)submit_id, (uint32_t)editor_id) != 0;
}

JNIEXPORT jint JNICALL
Java_com_burin_ui_BurinComponents_activate(JNIEnv *env, jclass cls, jint id) {
    (void)env;
    (void)cls;
    return burin_ui_activate((uint32_t)id);
}

JNIEXPORT jint JNICALL
Java_com_burin_ui_BurinComponents_activateAtWidth(JNIEnv *env, jclass cls, jint id, jfloat width) {
    (void)env;
    (void)cls;
    return burin_ui_activate_at_width((uint32_t)id, width);
}

JNIEXPORT jbyteArray JNICALL
Java_com_burin_ui_BurinComponents_payload(JNIEnv *env, jclass cls, jboolean body) {
    (void)cls;
    return bytes(env, body ? burin_ui_body() : burin_ui_path());
}

// One packed layout per direct child, in projection order. No pointers into
// the render tree survive until Android measures the mounted views.
JNIEXPORT jboolean JNICALL
Java_com_burin_ui_BurinComponents_distribute(JNIEnv *env, jclass cls, jintArray packed,
                                             jfloatArray sizes, jfloat available) {
    (void)cls;
    enum { fields = 11 };
    jsize count = (*env)->GetArrayLength(env, sizes);
    if (count <= 0 || count > INT32_MAX / fields ||
        (*env)->GetArrayLength(env, packed) != count * fields) return JNI_FALSE;
    BurinLayout *children = calloc((size_t)count, sizeof(*children));
    if (!children) return JNI_FALSE;
    jboolean ok = JNI_FALSE;
    jint *data = (*env)->GetIntArrayElements(env, packed, NULL);
    if (!data) goto done;
    for (jsize i = 0; i < count; ++i) {
        const jint *p = data + i * fields;
        children[i] = (BurinLayout){
            .scroll_id = (uint32_t)p[0], .arranged = p[1], .scroll = p[2],
            .collapse_below = p[3], .viewport = p[4], .height = p[5],
            .tracked = p[6], .fixed = p[7], .weight = p[8],
            .min_size = p[9], .max_size = p[10]
        };
    }
    (*env)->ReleaseIntArrayElements(env, packed, data, JNI_ABORT);
    jfloat *values = (*env)->GetFloatArrayElements(env, sizes, NULL);
    if (values) {
        ok = burin_ui_distribute(children, values, (uint32_t)count, available) != 0;
        (*env)->ReleaseFloatArrayElements(env, sizes, values, ok ? 0 : JNI_ABORT);
    }
done:
    free(children);
    return ok;
}

// Commands use the same UI-thread model as the component tree. Copy the
// borrowed text before returning to Java or making another model call.
JNIEXPORT jint JNICALL
Java_com_burin_ui_BurinComponents_commandGet(JNIEnv *env, jclass cls, jint kind, jint index) {
    (void)env;
    (void)cls;
    return (jint)burin_ui_command_get((uint32_t)kind, (uint32_t)index);
}

JNIEXPORT jbyteArray JNICALL
Java_com_burin_ui_BurinComponents_commandText(JNIEnv *env, jclass cls, jint kind, jint index) {
    (void)cls;
    return bytes(env, burin_ui_command_text((uint32_t)kind, (uint32_t)index));
}

JNIEXPORT jint JNICALL
Java_com_burin_ui_BurinComponents_commandEvent(JNIEnv *env, jclass cls, jint kind, jint arg,
                                              jbyteArray text) {
    (void)cls;
    jsize n = text ? (*env)->GetArrayLength(env, text) : 0;
    if (!n) return burin_ui_command_event((uint32_t)kind, (uint32_t)arg, text ? "" : NULL, 0);
    jbyte *data = (*env)->GetByteArrayElements(env, text, NULL);
    if (!data) return 0;
    int result = burin_ui_command_event((uint32_t)kind, (uint32_t)arg,
                                        (const char *)data, (uint32_t)n);
    (*env)->ReleaseByteArrayElements(env, text, data, JNI_ABORT);
    return result;
}
