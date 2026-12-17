#include <jni.h>
#include <unistd.h>
#include "live.h"

static int fd = -1;
#define JNI(name) JNICALL Java_org_burin_refresh_Refresh_##name

JNIEXPORT jint JNI(open)(JNIEnv *env, jclass cls, jint scene, jint width, jint height, jboolean paired) {
    int rc = live_init(NULL, scene, width, height);
    if (rc != 0) return rc;
    if (paired && (fd = live_connect(18904)) < 0) {
        live_close();
        return -1;
    }
    return 0;
}

JNIEXPORT jint JNI(exchange)(JNIEnv *env, jclass cls) { return live_exchange(fd); }
JNIEXPORT jint JNI(step)(JNIEnv *env, jclass cls, jint tick) { return live_step(tick); }
JNIEXPORT jint JNI(generation)(JNIEnv *env, jclass cls) { return live_generation(); }
JNIEXPORT jint JNI(calls)(JNIEnv *env, jclass cls) { return live_calls(); }
JNIEXPORT jobject JNI(records)(JNIEnv *env, jclass cls) {
    return (*env)->NewDirectByteBuffer(env, (void *)live_records(), 4096 * 128);
}
JNIEXPORT jstring JNI(label)(JNIEnv *env, jclass cls) {
    return (*env)->NewStringUTF(env, live_label());
}
JNIEXPORT jstring JNI(metric)(JNIEnv *env, jclass cls) {
    return (*env)->NewStringUTF(env, live_metric());
}
JNIEXPORT void JNI(finishRun)(JNIEnv *env, jclass cls) {
    if (fd >= 0) close(fd);
    fd = -1;
    live_close();
}
