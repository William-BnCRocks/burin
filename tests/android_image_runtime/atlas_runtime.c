/* JNI fixture: one embedder-owned Android session lent to BurinHostView plus test-owned image atlases. */
#include <jni.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "burin_android_host.h"

#define FIXTURE(name) JNICALL Java_dev_burin_imageatlasruntime_AtlasNative_##name

#define SIDE 16U
#define MAX_ATLASES 4U
#define QUAD_TOP 200.0f
#define QUAD_HEIGHT 160.0f
#define FOOTER_FROM_BOTTOM 140.0f
#define FOOTER_HEIGHT 40.0f

enum { PALETTE_INITIAL, PALETTE_REGEN, PALETTE_REBIND, PALETTE_RECOVER, PALETTE_POISON, PALETTE_COUNT };

/* Straight RGBA8 texels for {normal quad, multiply quad}. Every palette composites to distinct
 * pixels so a stale texture is identifiable. Poison halves differ so neither upload deduplicates. */
static const uint8_t kPalettes[PALETTE_COUNT][2][4] = {
    {{230, 30, 40, 255}, {240, 60, 50, 128}},
    {{30, 60, 220, 255}, {40, 210, 70, 192}},
    {{235, 190, 30, 255}, {150, 60, 210, 160}},
    {{30, 200, 200, 255}, {250, 140, 30, 224}},
    {{255, 0, 255, 255}, {254, 0, 254, 255}},
};
static const char *const kPaletteNames[PALETTE_COUNT] = {"initial", "regen", "rebind", "recover", "poison"};
static const uint8_t kBackground[4] = {200, 180, 150, 255};
static const uint8_t kFooter[4] = {60, 90, 120, 255};
static const float kTint[4] = {1.0f, 1.0f, 1.0f, 1.0f};
/* {x, width} of each quad as fractions of the logical viewport width. Heights are fixed logical
 * units, and the footer is anchored to the bottom, so a stretched or cropped pre-resize buffer
 * cannot pass for a post-resize frame. */
static const float kQuadX[2][2] = {{0.08f, 0.38f}, {0.54f, 0.38f}};

typedef struct Fixture {
    BurinAndroidSession   *session;
    BurinImageAtlasHandle *atlases[MAX_ATLASES];
    uint32_t               created, destroyed;
    BurinImageRegion       regions[2];
    int                    has_regions;
    BurinInstance          draw[4];
    uint64_t               frames;
    const char            *last_error;
} Fixture;

typedef struct Json {
    char   buf[4096];
    size_t len;
    int    overflow;
} Json;

__attribute__((format(printf, 2, 3)))
static void put(Json *j, const char *fmt, ...) {
    if (j->overflow) return;
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(j->buf + j->len, sizeof j->buf - j->len, fmt, ap);
    va_end(ap);
    if (n < 0 || (size_t)n >= sizeof j->buf - j->len) j->overflow = 1;
    else j->len += (size_t)n;
}

static jstring json_string(JNIEnv *env, const Json *j) {
    return (*env)->NewStringUTF(env, j->overflow ? "{\"error\":\"fixture json overflow\"}" : j->buf);
}

static Fixture *fixture(jlong handle) {
    return (Fixture *)(intptr_t)handle;
}

static void rect(BurinInstance *q, float x, float y, float w, float h, const uint8_t rgba[4], uint32_t id) {
    q->rect[0] = x;
    q->rect[1] = y;
    q->rect[2] = w;
    q->rect[3] = h;
    for (int i = 0; i < 4; ++i) q->fill_rgba[i] = (float)rgba[i] / 255.0f;
    q->kind = BURIN_INSTANCE_KIND_RECT;
    q->node_id = id;
    q->z_order = id;
}

static void image(BurinInstance *q, int which, float w, BurinImageRegion r, uint32_t flags, uint32_t id) {
    q->rect[0] = kQuadX[which][0] * w;
    q->rect[1] = QUAD_TOP;
    q->rect[2] = kQuadX[which][1] * w;
    q->rect[3] = QUAD_HEIGHT;
    q->radii[0] = (float)r.x;
    q->radii[1] = (float)r.y;
    q->radii[2] = (float)r.x + (float)r.w;
    q->radii[3] = (float)r.y + (float)r.h;
    memcpy(q->fill_rgba, kTint, sizeof kTint);
    q->kind = BURIN_INSTANCE_KIND_IMAGE;
    q->flags = flags;
    q->node_id = id;
    q->z_order = id;
}

/* Rebuilt from scratch each frame so an unchanged viewport yields byte-identical instances. */
static void on_frame(void *user, uint32_t surface_id, uint32_t width, uint32_t height, float scale,
                     uint64_t dt_ns, uint8_t *pixels, const BurinInstance **out, uint32_t *count) {
    (void)surface_id;
    (void)scale;
    (void)dt_ns;
    (void)pixels;
    Fixture *f = user;
    const float w = (float)width, h = (float)height;
    uint32_t n = 0;
    f->frames++;
    memset(f->draw, 0, sizeof f->draw);
    rect(&f->draw[n++], 0.0f, 0.0f, w, h, kBackground, 1);
    rect(&f->draw[n++], 0.0f, h - FOOTER_FROM_BOTTOM, w, FOOTER_HEIGHT, kFooter, 2);
    if (f->has_regions) {
        image(&f->draw[n++], 0, w, f->regions[0], 0, 3);
        image(&f->draw[n++], 1, w, f->regions[1], BURIN_INSTANCE_FLAG_BLEND_MULTIPLY, 4);
    }
    *out = f->draw;
    *count = n;
}

static int slot_of(const Fixture *f, const BurinImageAtlasHandle *atlas) {
    for (uint32_t i = 0; atlas && i < MAX_ATLASES; ++i)
        if (f->atlases[i] == atlas) return (int)i;
    return -1;
}

static BurinImageAtlasHandle *adopt(Fixture *f) {
    int slot = -1;
    for (uint32_t i = 0; slot < 0 && i < MAX_ATLASES; ++i)
        if (!f->atlases[i]) slot = (int)i;
    if (slot < 0) {
        f->last_error = "no free atlas slot";
        return NULL;
    }
    BurinImageAtlasHandle *atlas = burin_image_atlas_create();
    if (!atlas) {
        f->last_error = "burin_image_atlas_create failed";
        return NULL;
    }
    f->atlases[slot] = atlas;
    f->created++;
    return atlas;
}

static void drop(Fixture *f, int slot) {
    burin_image_atlas_destroy(f->atlases[slot]);
    f->atlases[slot] = NULL;
    f->destroyed++;
}

static int upload_pair(BurinImageAtlasHandle *atlas, int palette, BurinImageRegion out[2]) {
    uint8_t pixels[SIDE * SIDE * 4];
    for (int half = 0; half < 2; ++half) {
        for (uint32_t p = 0; p < SIDE * SIDE; ++p) memcpy(pixels + p * 4, kPalettes[palette][half], 4);
        if (burin_image_atlas_upload_rgba(atlas, SIDE, SIDE, pixels, sizeof pixels, &out[half]) != 0) return -1;
    }
    return 0;
}

static int same_regions(const Fixture *f, const BurinImageRegion r[2]) {
    return memcmp(f->regions, r, sizeof f->regions) == 0;
}

JNIEXPORT jlong FIXTURE(create)(JNIEnv *env, jobject self, jboolean gpu, jint width, jint height, jfloat density) {
    (void)env;
    (void)self;
    Fixture *f = calloc(1, sizeof *f);
    if (!f || width <= 0 || height <= 0) {
        free(f);
        return 0;
    }
    BurinMobileConfig cfg;
    BurinMobileCallbacks cb;
    memset(&cfg, 0, sizeof cfg);
    memset(&cb, 0, sizeof cb);
    cfg.width = (uint32_t)width;
    cfg.height = (uint32_t)height;
    cfg.scale_factor = density;
    cfg.render_mode = gpu ? BURIN_MOBILE_RENDER_GPU_INSTANCED : BURIN_MOBILE_RENDER_CPU_FB;
    cfg.user_data = f;
    cb.on_frame = on_frame;
    f->session = burin_android_session_create(&cfg, &cb);
    if (!f->session) {
        free(f);
        return 0;
    }
    return (jlong)(intptr_t)f;
}

JNIEXPORT jlong FIXTURE(session)(JNIEnv *env, jobject self, jlong handle) {
    (void)env;
    (void)self;
    Fixture *f = fixture(handle);
    return f ? (jlong)(intptr_t)f->session : 0;
}

JNIEXPORT jlong FIXTURE(initialAtlas)(JNIEnv *env, jobject self, jlong handle) {
    (void)env;
    (void)self;
    Fixture *f = fixture(handle);
    BurinImageAtlasHandle *atlas = f ? adopt(f) : NULL;
    if (!atlas) return 0;
    if (upload_pair(atlas, PALETTE_INITIAL, f->regions) != 0) {
        f->last_error = "initial upload failed";
        drop(f, slot_of(f, atlas));
        return 0;
    }
    f->has_regions = 1;
    return (jlong)(intptr_t)atlas;
}

/* Rewrites the bound atlas in place. Regions must not move, so the instance stream stays
 * byte-identical and only the atlas generation can tell the host that pixels changed. */
JNIEXPORT jint FIXTURE(regenerate)(JNIEnv *env, jobject self, jlong handle, jlong atlas_handle) {
    (void)env;
    (void)self;
    Fixture *f = fixture(handle);
    BurinImageAtlasHandle *atlas = (BurinImageAtlasHandle *)(intptr_t)atlas_handle;
    if (!f || slot_of(f, atlas) < 0) return -1;
    BurinImageRegion r[2];
    burin_image_atlas_reset(atlas);
    if (upload_pair(atlas, PALETTE_REGEN, r) != 0) {
        f->last_error = "regenerate upload failed";
        return -2;
    }
    if (!same_regions(f, r)) {
        memcpy(f->regions, r, sizeof r);
        f->last_error = "regenerated regions moved";
        return -3;
    }
    return 0;
}

/* A fresh atlas with the same operation history as the first one: same regions and, when
 * generations are per atlas, the same generation. Only handle identity distinguishes it. */
JNIEXPORT jlong FIXTURE(replacementAtlas)(JNIEnv *env, jobject self, jlong handle, jint palette) {
    (void)env;
    (void)self;
    Fixture *f = fixture(handle);
    if (!f || (palette != PALETTE_REBIND && palette != PALETTE_RECOVER)) return 0;
    BurinImageAtlasHandle *atlas = adopt(f);
    if (!atlas) return 0;
    BurinImageRegion r[2];
    int rc = upload_pair(atlas, PALETTE_INITIAL, r);
    burin_image_atlas_reset(atlas);
    if (rc == 0) rc = upload_pair(atlas, palette, r);
    if (rc != 0 || !same_regions(f, r)) {
        f->last_error = rc != 0 ? "replacement upload failed" : "replacement regions differ";
        drop(f, slot_of(f, atlas));
        return 0;
    }
    return (jlong)(intptr_t)atlas;
}

/* Overwrites the atlas with poison at the bound regions, then frees it. A host that still
 * samples it shows poison or garbage instead of the expected palette. */
JNIEXPORT jint FIXTURE(retire)(JNIEnv *env, jobject self, jlong handle, jlong atlas_handle) {
    (void)env;
    (void)self;
    Fixture *f = fixture(handle);
    BurinImageAtlasHandle *atlas = (BurinImageAtlasHandle *)(intptr_t)atlas_handle;
    int slot = f ? slot_of(f, atlas) : -1;
    if (slot < 0) return -1;
    BurinImageRegion r[2];
    burin_image_atlas_reset(atlas);
    int rc = upload_pair(atlas, PALETTE_POISON, r) != 0 ? -2 : !same_regions(f, r) ? -3 : 0;
    if (rc != 0) f->last_error = "poison did not cover the bound regions";
    drop(f, slot);
    return rc;
}

static void put_rgba(Json *j, const char *key, const uint8_t c[4]) {
    put(j, "\"%s\":[%u,%u,%u,%u],", key, (unsigned)c[0], (unsigned)c[1], (unsigned)c[2], (unsigned)c[3]);
}

static void put_region(Json *j, const char *sep, BurinImageRegion r) {
    put(j, "%s[%u,%u,%u,%u]", sep, (unsigned)r.x, (unsigned)r.y, (unsigned)r.w, (unsigned)r.h);
}

JNIEXPORT jstring FIXTURE(info)(JNIEnv *env, jobject self, jlong handle) {
    (void)self;
    Fixture *f = fixture(handle);
    Json j;
    memset(&j, 0, sizeof j);
    if (!f) return (*env)->NewStringUTF(env, "{\"error\":\"no fixture\"}");
    const BurinMobileRuntime *rt = burin_android_session_runtime_state(f->session);
    put(&j, "{\"frames\":%llu,\"width\":%u,\"height\":%u,\"scale\":%.4f,\"gpu\":%u,",
        (unsigned long long)f->frames, rt ? rt->width : 0U, rt ? rt->height : 0U,
        rt ? (double)rt->scale_factor : 0.0, (unsigned)burin_android_session_is_gpu_mode(f->session));
    if (f->last_error) put(&j, "\"lastError\":\"%s\",", f->last_error);
    else put(&j, "\"lastError\":null,");
    put(&j, "\"created\":%u,\"destroyed\":%u,\"generations\":[", f->created, f->destroyed);
    const char *sep = "";
    for (uint32_t i = 0; i < MAX_ATLASES; ++i) {
        if (!f->atlases[i]) continue;
        uint32_t generation = 0;
        (void)burin_image_atlas_pixels_rgba(f->atlases[i], NULL, NULL, &generation);
        put(&j, "%s%u", sep, generation);
        sep = ",";
    }
    put(&j, "],\"regions\":[");
    put_region(&j, "", f->regions[0]);
    put_region(&j, ",", f->regions[1]);
    put(&j, "],");
    put_rgba(&j, "background", kBackground);
    put_rgba(&j, "footer", kFooter);
    put(&j, "\"tint\":[%.4f,%.4f,%.4f,%.4f],", (double)kTint[0], (double)kTint[1], (double)kTint[2],
        (double)kTint[3]);
    put(&j, "\"layout\":{\"normal\":[%.4f,%.4f],\"multiply\":[%.4f,%.4f],\"quadTop\":%.1f,"
            "\"quadHeight\":%.1f,\"footerFromBottom\":%.1f,\"footerHeight\":%.1f},",
        (double)kQuadX[0][0], (double)kQuadX[0][1], (double)kQuadX[1][0], (double)kQuadX[1][1],
        (double)QUAD_TOP, (double)QUAD_HEIGHT, (double)FOOTER_FROM_BOTTOM, (double)FOOTER_HEIGHT);
    put(&j, "\"palettes\":{");
    for (int p = 0; p < PALETTE_COUNT; ++p) {
        put(&j, "%s\"%s\":[", p ? "," : "", kPaletteNames[p]);
        for (int half = 0; half < 2; ++half) {
            const uint8_t *c = kPalettes[p][half];
            put(&j, "%s[%u,%u,%u,%u]", half ? "," : "", (unsigned)c[0], (unsigned)c[1], (unsigned)c[2],
                (unsigned)c[3]);
        }
        put(&j, "]");
    }
    put(&j, "}}");
    return json_string(env, &j);
}

/* Call only after BurinHostView.destroy(): the view has retired its presenter and dropped the
 * borrowed session, so nothing else can read the session or its atlases. */
JNIEXPORT jstring FIXTURE(cleanup)(JNIEnv *env, jobject self, jlong handle) {
    (void)self;
    Fixture *f = fixture(handle);
    Json j;
    memset(&j, 0, sizeof j);
    if (!f) return (*env)->NewStringUTF(env, "{\"error\":\"no fixture\"}");
    uint32_t live = 0;
    for (uint32_t i = 0; i < MAX_ATLASES; ++i) live += f->atlases[i] != NULL;
    (void)burin_android_session_set_image_atlas(f->session, NULL);
    burin_android_session_destroy(f->session);
    f->session = NULL;
    for (uint32_t i = 0; i < MAX_ATLASES; ++i)
        if (f->atlases[i]) drop(f, (int)i);
    put(&j, "{\"created\":%u,\"destroyed\":%u,\"liveAtCleanup\":%u,\"leaked\":%u,\"frames\":%llu}",
        f->created, f->destroyed, live, f->created - f->destroyed, (unsigned long long)f->frames);
    free(f);
    return json_string(env, &j);
}
