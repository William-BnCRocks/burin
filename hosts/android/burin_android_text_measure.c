/*
 * Burin Android StaticLayout.Builder JNI Text Measurer Bridge
 *
 * Bridges BurinMeasureTextFn to dev.burin.host.BurinTextMeasurer.measureTextStaticLayout
 * on Android JNI, while compiling cleanly as portable C11 for host contract tests.
 */

#include "burin_android_text_measure.h"
#include <math.h>
#include <stddef.h>

#if defined(__ANDROID__) || (defined(__has_include) && __has_include(<jni.h>))
#include <jni.h>
#define BURIN_AND_TM_HAS_JNI 1
#endif

int32_t burin_android_register_text_measurer(
    BurinMobileHandle *mobile,
    BurinMeasureTextFn callback,
    void              *user_data
) {
    if (!mobile) return -1;
    return burin_mobile_set_text_measurer(mobile, callback, user_data);
}

int32_t burin_android_measure_text(
    const BurinMobileHandle *mobile,
    const uint8_t           *text_ptr,
    uint32_t                 text_len,
    float                    max_width_pt,
    float                    font_size_pt,
    uint8_t                  weight,
    float                   *out_width_pt,
    float                   *out_height_pt
) {
    if (!mobile) return -1;
    return burin_mobile_measure_text(
        mobile, text_ptr, text_len, max_width_pt, font_size_pt, weight, out_width_pt, out_height_pt
    );
}

#if defined(BURIN_AND_TM_HAS_JNI)

typedef struct BurinAndroidJniMeasurerCtx {
    JavaVM   *vm;
    jclass    measurer_cls;
    jmethodID measure_mid;
} BurinAndroidJniMeasurerCtx;

static BurinAndroidJniMeasurerCtx g_burin_and_jni_tm = { NULL, NULL, NULL };

static int burin_and_tm_is_finite(float v) {
    return !isnan(v) && !isinf(v);
}

static int32_t burin_android_jni_measure_text(
    void          *user_data,
    const uint8_t *text_ptr,
    uint32_t       text_len,
    float          max_width_pt,
    float          font_size_pt,
    uint8_t        weight,
    float         *out_width_pt,
    float         *out_height_pt
) {
    BurinAndroidJniMeasurerCtx *ctx = (BurinAndroidJniMeasurerCtx *)user_data;
    if (!ctx || !ctx->vm || !ctx->measurer_cls || !ctx->measure_mid) return -1;
    if (!out_width_pt || !out_height_pt) return -1;
    if (text_len == 0U) {
        *out_width_pt  = 0.0f;
        *out_height_pt = 0.0f;
        return 0;
    }
    if (!text_ptr || text_len > (uint32_t)INT32_MAX) return -1;

    JNIEnv *env = NULL;
    if ((*ctx->vm)->GetEnv(ctx->vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK || !env) {
        return -2;
    }

    jbyteArray utf8_arr = (*env)->NewByteArray(env, (jsize)text_len);
    jfloatArray out_arr = (*env)->NewFloatArray(env, 2);
    if (!utf8_arr || !out_arr) {
        if (utf8_arr) (*env)->DeleteLocalRef(env, utf8_arr);
        if (out_arr) (*env)->DeleteLocalRef(env, out_arr);
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        return -2;
    }
    (*env)->SetByteArrayRegion(env, utf8_arr, 0, (jsize)text_len, (const jbyte *)text_ptr);

    jint rc = (*env)->CallStaticIntMethod(
        env,
        ctx->measurer_cls,
        ctx->measure_mid,
        utf8_arr,
        (jfloat)max_width_pt,
        (jfloat)font_size_pt,
        (jint)weight,
        out_arr
    );
    int32_t result = -2;
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
    } else if (rc == 0) {
        jfloat wh[2] = { 0.0f, 0.0f };
        (*env)->GetFloatArrayRegion(env, out_arr, 0, 2, wh);
        if (burin_and_tm_is_finite(wh[0]) && burin_and_tm_is_finite(wh[1]) &&
            wh[0] >= 0.0f && wh[1] >= 0.0f) {
            *out_width_pt  = (float)wh[0];
            *out_height_pt = (float)wh[1];
            result = 0;
        }
    }
    (*env)->DeleteLocalRef(env, utf8_arr);
    (*env)->DeleteLocalRef(env, out_arr);
    return result;
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinTextMeasurer_nativeEnableStaticLayoutMeasurer(
    JNIEnv   *env,
    jclass    cls,
    jlong     mobile_handle,
    jboolean  enabled
) {
    BurinMobileHandle *mobile = (BurinMobileHandle *)(uintptr_t)mobile_handle;
    if (!env || !mobile) return -1;
    if (!enabled) {
        return (jint)burin_android_register_text_measurer(mobile, NULL, NULL);
    }
    if (!g_burin_and_jni_tm.measurer_cls || !g_burin_and_jni_tm.measure_mid) {
        JavaVM *vm = NULL;
        if ((*env)->GetJavaVM(env, &vm) != JNI_OK || !vm) return -2;
        jmethodID mid = (*env)->GetStaticMethodID(
            env,
            cls,
            "measureTextStaticLayout",
            "([BFFI[F)I"
        );
        if (!mid) {
            if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
            return -2;
        }
        jclass global_cls = (jclass)(*env)->NewGlobalRef(env, cls);
        if (!global_cls) return -2;
        g_burin_and_jni_tm.vm           = vm;
        g_burin_and_jni_tm.measurer_cls = global_cls;
        g_burin_and_jni_tm.measure_mid  = mid;
    }
    return (jint)burin_android_register_text_measurer(
        mobile,
        burin_android_jni_measure_text,
        &g_burin_and_jni_tm
    );
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinTextMeasurer_nativeMeasureText(
    JNIEnv     *env,
    jclass      cls,
    jlong       mobile_handle,
    jbyteArray  utf8_bytes,
    jfloat      max_width_pt,
    jfloat      font_size_pt,
    jint        weight,
    jfloatArray out_wh
) {
    (void)cls;
    BurinMobileHandle *mobile = (BurinMobileHandle *)(uintptr_t)mobile_handle;
    if (!env || !mobile || !out_wh || weight < 0 || weight > 3) return -1;
    if ((*env)->GetArrayLength(env, out_wh) < 2) return -1;

    const uint8_t *ptr = NULL;
    uint32_t len = 0U;
    jbyte *bytes = NULL;
    if (utf8_bytes) {
        jsize jlen = (*env)->GetArrayLength(env, utf8_bytes);
        if (jlen > 0) {
            bytes = (*env)->GetByteArrayElements(env, utf8_bytes, NULL);
            if (!bytes) return -1;
            ptr = (const uint8_t *)bytes;
            len = (uint32_t)jlen;
        }
    }
    float w = 0.0f, h = 0.0f;
    int32_t rc = burin_android_measure_text(
        mobile, ptr, len, (float)max_width_pt, (float)font_size_pt, (uint8_t)weight, &w, &h
    );
    if (bytes) {
        (*env)->ReleaseByteArrayElements(env, utf8_bytes, bytes, JNI_ABORT);
    }
    if (rc == 0) {
        jfloat wh[2] = { (jfloat)w, (jfloat)h };
        (*env)->SetFloatArrayRegion(env, out_wh, 0, 2, wh);
    }
    return (jint)rc;
}

#endif /* BURIN_AND_TM_HAS_JNI */
