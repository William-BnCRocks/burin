// iOS Simulator app for tests/ios_runtime.sh. Links libburin.a and compiles the real
// UIKit/Metal host into this translation unit, so the checks drive
// BurinIOSMetalView itself rather than a copy of its pipeline code:
//   1. The multiply fixture from `shader-parity --export-multiply`, encoded
//      with the host's own pipeline states, is written for --compare-multiply.
//   2. drawInMTKView presents image multiply/normal quads through both ring
//      slots, then the CPU raster path; pixels are checked against an analytic
//      opaque-destination oracle across atlas mutation, unbind, rebind and release.
//   3. A live view sees real background/foreground transitions driven from the
//      host with simctl, a memory warning, and teardown without further ticks.
// Every line of protocol output starts with "burin-ios: ".
#include "burin_ios.m"
#include <CommonCrypto/CommonDigest.h>
#include <stdarg.h>

int BurinCheckComponentPages(UIView *stage);

enum { FixtureWidth = 160, FixtureHeight = 96, GlyphSize = 1024, ImageSize = 512, FixtureCount = 11 };
enum { ProbeWidth = 160, ProbeHeight = 96 };

static NSMutableArray<NSString *> *g_failures;
static NSMutableString *g_transcript;

static void Log(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void Log(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    printf("burin-ios: %s\n", line.UTF8String);
    fflush(stdout);
    [g_transcript appendFormat:@"%@\n", line];
}

static BOOL Expect(BOOL ok, NSString *name, NSString *detail) {
    Log(@"%@ %@%@%@", ok ? @"PASS" : @"FAIL", name, detail.length ? @" " : @"", detail ?: @"");
    if (!ok) [g_failures addObject:name];
    return ok;
}

static void RunFor(NSTimeInterval seconds) {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static NSString *Documents(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

// Reads a private render target back as tightly packed BGRA8 rows. Commands on
// one queue execute in commit order, so this follows any frame already committed.
static NSData *ReadBack(id<MTLCommandQueue> queue, id<MTLTexture> texture) {
    NSUInteger w = texture.width, h = texture.height, row = w * 4, pitch = (row + 255) & ~(NSUInteger)255;
    id<MTLBuffer> buffer = [queue.device newBufferWithLength:pitch * h options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> command = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
    if (!buffer || !blit) return nil;
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(w, h, 1) toBuffer:buffer destinationOffset:0
   destinationBytesPerRow:pitch destinationBytesPerImage:pitch * h];
    [blit endEncoding];
    [command commit];
    [command waitUntilCompleted];
    if (command.status != MTLCommandBufferStatusCompleted) return nil;
    NSMutableData *pixels = [NSMutableData dataWithCapacity:row * h];
    for (NSUInteger y = 0; y < h; ++y)
        [pixels appendBytes:(const uint8_t *)buffer.contents + y * pitch length:row];
    return pixels;
}

static id<MTLTexture> RenderTarget(id<MTLDevice> device, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                   width:w height:h mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageRenderTarget;
    return [device newTextureWithDescriptor:desc];
}

// While a target is set, the host renders into it instead of the drawable. The
// drawable is still acquired and presented by the host as in a normal frame.
@interface BurinRuntimeProbeView : BurinIOSMetalView
@property(nonatomic, strong) id<MTLTexture> target;
@property(nonatomic, readonly) uint32_t submittedFrames;
@property(nonatomic, readonly) id<MTLRenderPipelineState> normalPipeline;
@property(nonatomic, readonly) id<MTLRenderPipelineState> multiplyPass1;
@property(nonatomic, readonly) id<MTLRenderPipelineState> multiplyPass2;
@property(nonatomic, readonly) id<MTLSamplerState> sampler;
@end

@implementation BurinRuntimeProbeView
- (MTLRenderPassDescriptor *)currentRenderPassDescriptor {
    if (!_target) return [super currentRenderPassDescriptor];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = _target;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    return pass;
}
- (uint32_t)submittedFrames { return _frameRingIdx; }
- (id<MTLRenderPipelineState>)normalPipeline { return _gpuPipeline; }
- (id<MTLRenderPipelineState>)multiplyPass1 { return _gpuPipelineMultiplyPass1; }
- (id<MTLRenderPipelineState>)multiplyPass2 { return _gpuPipelineMultiplyPass2; }
- (id<MTLSamplerState>)sampler { return _sampler; }
@end

// ---------------------------------------------------------------------------
// 1. Exported multiply fixture through the host's pipeline states.

static NSData *ReadExact(NSString *dir, NSString *name, NSUInteger length) {
    NSData *data = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:name]];
    return data.length == length ? data : nil;
}

static void RunFixture(BurinRuntimeProbeView *probe, NSString *dir) {
    NSString *name = @"fixture-multiply-render";
    NSData *params = ReadExact(dir, @"params.bin", 8 * sizeof(float));
    NSData *records = ReadExact(dir, @"instances.bin", FixtureCount * sizeof(BurinInstance));
    NSData *glyph = ReadExact(dir, @"glyph.r8", GlyphSize * GlyphSize);
    NSData *image = ReadExact(dir, @"image.rgba", ImageSize * ImageSize * 4);
    NSData *digest = ReadExact(dir, @"inputs.sha256", CC_SHA256_DIGEST_LENGTH);
    if (!Expect(params && records && glyph && image && digest, name, @"fixture files present with exact sizes")) return;

    // The fixture digest covers shaders/uber.metal. Hash the bytes the host
    // actually compiled so a stale library cannot pass against a newer oracle.
    uint32_t shaderLen = 0;
    const uint8_t *shader = burin_shader_metal_uber(&shaderLen);
    CC_SHA256_CTX hash;
    CC_SHA256_Init(&hash);
    for (NSData *part in @[params, records, glyph, image])
        CC_SHA256_Update(&hash, part.bytes, (CC_LONG)part.length);
    CC_SHA256_Update(&hash, shader, shaderLen);
    unsigned char actual[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(actual, &hash);
    if (!Expect(shader && !memcmp(actual, digest.bytes, sizeof(actual)), @"fixture-shader-identity",
                @"embedded host shader matches the exported fixture digest")) return;

    float p[8];
    [params getBytes:p length:sizeof(p)];
    if (!Expect(p[0] == FixtureWidth && p[1] == FixtureHeight && p[2] == GlyphSize && p[3] == GlyphSize,
                name, @"fixture viewport")) return;
    const BurinInstance *instances = records.bytes;
    BOOL multiplied[FixtureCount];
    NSUInteger multiplyCount = 0;
    for (NSUInteger i = 0; i < FixtureCount; ++i) {
        multiplied[i] = instances[i].kind == BURIN_INSTANCE_KIND_IMAGE &&
                        (instances[i].flags & BURIN_INSTANCE_FLAG_BLEND_MULTIPLY) != 0U;
        multiplyCount += multiplied[i];
    }
    if (!Expect(multiplyCount > 0, name, @"fixture contains multiply images")) return;
    if (!Expect(probe.normalPipeline && probe.multiplyPass1 && probe.multiplyPass2 && probe.sampler, name,
                @"host built normal and two-pass multiply pipelines")) return;

    id<MTLDevice> device = probe.device;
    MTLTextureDescriptor *gd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                 width:GlyphSize height:GlyphSize mipmapped:NO];
    MTLTextureDescriptor *imd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:ImageSize height:ImageSize mipmapped:NO];
    gd.usage = imd.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> glyphs = [device newTextureWithDescriptor:gd];
    id<MTLTexture> images = [device newTextureWithDescriptor:imd];
    [glyphs replaceRegion:MTLRegionMake2D(0, 0, GlyphSize, GlyphSize) mipmapLevel:0 withBytes:glyph.bytes bytesPerRow:GlyphSize];
    [images replaceRegion:MTLRegionMake2D(0, 0, ImageSize, ImageSize) mipmapLevel:0 withBytes:image.bytes bytesPerRow:ImageSize * 4];
    id<MTLBuffer> draws = [device newBufferWithBytes:records.bytes length:records.length options:MTLResourceStorageModeShared];
    id<MTLBuffer> empty = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
    // Same format as the host drawable, so the host's pipeline states are valid here.
    id<MTLTexture> target = RenderTarget(device, FixtureWidth, FixtureHeight);
    if (!Expect(glyphs && images && draws && empty.contents && target && probe.colorPixelFormat == MTLPixelFormatBGRA8Unorm,
                name, @"Metal resources")) return;
    memset(empty.contents, 0, 256);

    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(p[4], p[5], p[6], p[7]);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> command = [probe.commandQueue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [command renderCommandEncoderWithDescriptor:pass];
    [enc setRenderPipelineState:probe.normalPipeline];
    [enc setVertexBytes:p length:4 * sizeof(float) atIndex:0];
    [enc setVertexBuffer:draws offset:0 atIndex:1];
    [enc setFragmentBytes:p length:4 * sizeof(float) atIndex:0];
    [enc setFragmentBuffer:draws offset:0 atIndex:1];
    [enc setFragmentBuffer:empty offset:0 atIndex:2];
    [enc setFragmentBuffer:empty offset:0 atIndex:3];
    [enc setFragmentTexture:glyphs atIndex:0];
    [enc setFragmentTexture:images atIndex:1];
    [enc setFragmentSamplerState:probe.sampler atIndex:0];
    for (NSUInteger start = 0; start < FixtureCount;) {
        if (multiplied[start]) {
            [enc setRenderPipelineState:probe.multiplyPass1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1 baseInstance:start];
            [enc setRenderPipelineState:probe.multiplyPass2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1 baseInstance:start];
            [enc setRenderPipelineState:probe.normalPipeline];
            start += 1;
        } else {
            NSUInteger end = start + 1;
            while (end < FixtureCount && !multiplied[end]) end += 1;
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4
                  instanceCount:end - start baseInstance:start];
            start = end;
        }
    }
    [enc endEncoding];
    [command commit];
    NSData *bgra = ReadBack(probe.commandQueue, target);
    if (!Expect(bgra.length == FixtureWidth * FixtureHeight * 4, name, @"readback")) return;
    NSMutableData *rgba = [bgra mutableCopy];
    uint8_t *px = rgba.mutableBytes;
    for (NSUInteger i = 0; i < rgba.length; i += 4) {
        uint8_t b = px[i];
        px[i] = px[i + 2];
        px[i + 2] = b;
    }
    NSString *path = [Documents() stringByAppendingPathComponent:@"multiply.rgba"];
    [NSFileManager.defaultManager removeItemAtPath:path error:NULL];
    Expect([rgba writeToFile:path atomically:YES], name,
           [NSString stringWithFormat:@"wrote Documents/multiply.rgba on %@ (compared on the Mac)", device.name]);
}

// ---------------------------------------------------------------------------
// 2. Host drawInMTKView and CPU raster path against an analytic oracle.

typedef struct {
    BurinInstance instances[4];
    uint32_t count;
    uint32_t frames;
} Scene;

static void SceneFrame(void *user, uint32_t surface, uint32_t w, uint32_t h, float scale, uint64_t dt,
                       uint8_t *fb, const BurinInstance **out, uint32_t *count) {
    (void)surface; (void)w; (void)h; (void)scale; (void)dt; (void)fb;
    Scene *scene = user;
    scene->frames += 1;
    *out = scene->instances;
    *count = scene->count;
}

typedef struct { uint8_t a[4], n[4], m[4]; } Palette;

static BurinImageRegion Solid(BurinImageAtlasHandle *atlas, const uint8_t rgba[4]) {
    uint8_t px[4 * 4 * 4];
    for (int i = 0; i < 16; ++i) memcpy(px + i * 4, rgba, 4);
    BurinImageRegion region = {0, 0, 0, 0};
    if (burin_image_atlas_upload_rgba(atlas, 4, 4, px, sizeof(px), &region) != 0) region.w = 0;
    return region;
}

static BurinInstance ImageQuad(float y, float h, BurinImageRegion r, BOOL multiply, uint32_t node) {
    BurinInstance inst;
    memset(&inst, 0, sizeof(inst));
    inst.rect[0] = 8; inst.rect[1] = y; inst.rect[2] = 144; inst.rect[3] = h;
    // Sample only interior texels of the 4x4 solid, as the shader-parity fixture does.
    inst.radii[0] = r.x + 1.0f; inst.radii[1] = r.y + 1.0f;
    inst.radii[2] = r.x + 3.0f; inst.radii[3] = r.y + 3.0f;
    for (int i = 0; i < 4; ++i) inst.fill_rgba[i] = 1.0f;
    inst.kind = BURIN_INSTANCE_KIND_IMAGE;
    inst.flags = multiply ? BURIN_INSTANCE_FLAG_BLEND_MULTIPLY : 0U;
    inst.node_id = inst.z_order = node;
    return inst;
}

// Left half: opaque rect backdrop. Right half: the host's opaque clear color.
// Rows: multiply A at y 8..32, normal N at 40..64, multiply M at 72..88.
static BOOL BuildScene(Scene *scene, BurinImageAtlasHandle *atlas, const Palette *p) {
    BurinImageRegion a = Solid(atlas, p->a), n = Solid(atlas, p->n), m = Solid(atlas, p->m);
    if (!a.w || !n.w || !m.w) return NO;
    memset(scene->instances, 0, sizeof(scene->instances));
    BurinInstance *back = &scene->instances[0];
    back->rect[2] = ProbeWidth / 2; back->rect[3] = ProbeHeight;
    back->fill_rgba[0] = 0.8f; back->fill_rgba[1] = 0.6f; back->fill_rgba[2] = 0.4f; back->fill_rgba[3] = 1.0f;
    back->kind = BURIN_INSTANCE_KIND_RECT;
    scene->instances[1] = ImageQuad(8, 24, a, YES, 1);
    scene->instances[2] = ImageQuad(40, 24, n, NO, 2);
    scene->instances[3] = ImageQuad(72, 16, m, YES, 3);
    scene->count = 4;
    return YES;
}

static const double Backdrop[3] = {0.8 * 255, 0.6 * 255, 0.4 * 255};
static const double Clear[3] = {0.067 * 255, 0.075 * 255, 0.090 * 255};

// Opaque destination: multiply is D*(1-a) + D*c*a and normal is c*a + D*(1-a),
// with straight texel color c and alpha a; the result stays opaque.
static double Blend(double d, uint8_t c, uint8_t a, BOOL multiply) {
    double cf = c / 255.0, af = a / 255.0;
    return multiply ? d * (1 - af) + d * cf * af : cf * af * 255 + d * (1 - af);
}

// Returns the largest channel error over the probe points, or -1 for an unreadable frame.
// `bound` is NO after unbind: image quads then sample the transparent fallback.
static int CheckFrame(const uint8_t *bgra, size_t stride, const Palette *p, BOOL bound, NSString **where) {
    if (!bgra) return -1;
    struct { int x, y; const uint8_t *texel; BOOL multiply; } points[] = {
        {40, 4, NULL, NO}, {120, 4, NULL, NO}, {40, 92, NULL, NO}, {120, 92, NULL, NO},
        {40, 20, p->a, YES}, {120, 20, p->a, YES}, {40, 52, p->n, NO}, {120, 52, p->n, NO},
        {40, 80, p->m, YES}, {120, 80, p->m, YES},
    };
    int worst = 0;
    for (size_t i = 0; i < sizeof(points) / sizeof(points[0]); ++i) {
        const double *d = points[i].x < ProbeWidth / 2 ? Backdrop : Clear;
        const uint8_t *px = bgra + (size_t)points[i].y * stride + (size_t)points[i].x * 4;
        double expect[4] = {d[0], d[1], d[2], 255};
        if (points[i].texel && bound)
            for (int c = 0; c < 3; ++c) expect[c] = Blend(d[c], points[i].texel[c], points[i].texel[3], points[i].multiply);
        const uint8_t got[4] = {px[2], px[1], px[0], px[3]};
        for (int c = 0; c < 4; ++c) {
            int delta = (int)ceil(fabs(got[c] - expect[c]) - 1e-6);
            if (delta > worst) {
                worst = delta;
                *where = [NSString stringWithFormat:@"(%d,%d) got %u,%u,%u,%u want %.1f,%.1f,%.1f,%.0f",
                          points[i].x, points[i].y, (unsigned)got[0], (unsigned)got[1], (unsigned)got[2], (unsigned)got[3],
                          expect[0], expect[1], expect[2], expect[3]];
            }
        }
    }
    return worst;
}

static int DrawGpuFrame(BurinRuntimeProbeView *probe, const Palette *p, BOOL bound, NSString **where) {
    uint32_t before = probe.submittedFrames;
    [probe draw];
    if (probe.submittedFrames != before + 1) {
        *where = @"host did not submit a frame";
        return -1;
    }
    if (probe.target.width != ProbeWidth || probe.target.height != ProbeHeight) {
        *where = [NSString stringWithFormat:@"unexpected GPU target %lux%lu",
                  (unsigned long)probe.target.width, (unsigned long)probe.target.height];
        return -1;
    }
    NSData *bgra = ReadBack(probe.commandQueue, probe.target);
    if (bgra.length != ProbeWidth * ProbeHeight * 4) {
        *where = @"GPU readback failed or returned an incomplete frame";
        return -1;
    }
    RunFor(0.02); // Let the host's completion handler run on the main queue.
    return CheckFrame(bgra.bytes, ProbeWidth * 4, p, bound, where);
}

static int DrawCpuFrame(BurinIOSSession *s, const Palette *p, BOOL bound, NSString **where) {
    if (burin_ios_session_step_frame(s, 16000000ULL) < 0) return -1;
    uint32_t w = 0, h = 0;
    size_t cap = 0;
    const uint8_t *bgra = burin_ios_session_framebuffer_bgra(s, &w, &h, &cap);
    if (w != ProbeWidth || h != ProbeHeight || cap < (size_t)w * h * 4) {
        *where = [NSString stringWithFormat:@"framebuffer %ux%u", w, h];
        return -1;
    }
    return CheckFrame(bgra, (size_t)w * 4, p, bound, where);
}

static void ExpectFrames(NSString *name, int tolerance, int (^draw)(NSString **), int frames) {
    int worst = 0;
    NSString *where = @"";
    for (int i = 0; i < frames && worst >= 0; ++i) {
        NSString *at = @"";
        int delta = draw(&at);
        if (delta < 0 || delta > worst) {
            worst = delta;
            where = at;
        }
    }
    Expect(worst >= 0 && worst <= tolerance, name,
           [NSString stringWithFormat:@"frames=%d max_delta=%d tolerance=%d %@", frames, worst, tolerance, where]);
}

// Returns the atlas still bound to the retired view. The caller frees it once
// the view and its session are gone.
static BurinImageAtlasHandle *RunHostMultiply(BurinRuntimeProbeView *probe) {
    BurinIOSSession *s = probe.session;
    static Scene scene;
    const Palette first = {{153, 51, 255, 153}, {255, 0, 51, 102}, {255, 128, 64, 255}};
    const Palette second = {{51, 153, 204, 255}, {0, 255, 0, 204}, {128, 128, 128, 64}};
    const Palette third = {{0, 64, 255, 200}, {10, 20, 30, 255}, {255, 0, 0, 128}};
    if (!Expect(s != NULL, @"host-session", @"view created its session")) return NULL;
    probe.contentScaleFactor = 1.0;
    probe.autoResizeDrawable = NO;
    probe.drawableSize = CGSizeMake(ProbeWidth, ProbeHeight);
    probe.paused = YES;
    probe.enableSetNeedsDisplay = NO;
    int resized = burin_ios_session_resize(s, ProbeWidth, ProbeHeight, 1.0f, BURIN_ORIENTATION_PORTRAIT);
    const BurinMobileRuntime *rt = burin_ios_session_runtime_state(s);
    if (!Expect(resized == 0 && rt && rt->width == ProbeWidth && rt->height == ProbeHeight && rt->scale_factor == 1.0f,
                @"host-session", @"160x96 at scale 1")) return NULL;
    BurinMobileCallbacks cb;
    memset(&cb, 0, sizeof(cb));
    cb.on_frame = SceneFrame;
    burin_ios_session_set_callbacks(s, &cb, &scene);
    probe.target = RenderTarget(probe.device, ProbeWidth, ProbeHeight);
    if (!Expect(probe.target && burin_ios_session_set_gpu_mode(s, 1) == 0 && burin_ios_session_is_gpu_mode(s),
                @"host-gpu-mode", @"")) return NULL;

    BurinImageAtlasHandle *atlas = burin_image_atlas_create();
    if (!Expect(atlas && BuildScene(&scene, atlas, &first), @"atlas-upload", @"")) return NULL;
    Expect(burin_ios_session_set_image_atlas(s, atlas) == 0, @"atlas-bind", @"");
    // Four frames cover both ring slots twice: upload, then reuse without re-upload.
    ExpectFrames(@"gpu-multiply-oracle", 2, ^int(NSString **w) { return DrawGpuFrame(probe, &first, YES, w); }, 4);

    // Same handle, new generation: each ring slot must re-upload, never reuse stale texels.
    burin_image_atlas_reset(atlas);
    Expect(BuildScene(&scene, atlas, &second), @"atlas-mutate", @"reset and re-upload");
    ExpectFrames(@"gpu-multiply-after-mutation", 2, ^int(NSString **w) { return DrawGpuFrame(probe, &second, YES, w); }, 4);

    // Unbind, then release the atlas: images sample the transparent fallback and
    // leave the destination untouched in both blend modes.
    Expect(burin_ios_session_set_image_atlas(s, NULL) == 0, @"atlas-unbind", @"");
    burin_image_atlas_destroy(atlas);
    ExpectFrames(@"gpu-unbound-after-release", 2, ^int(NSString **w) { return DrawGpuFrame(probe, &second, NO, w); }, 4);

    // A fresh handle after release uploads its own texels into every slot.
    BurinImageAtlasHandle *fresh = burin_image_atlas_create();
    if (!Expect(fresh && BuildScene(&scene, fresh, &third), @"atlas-rebind-upload", @"")) return NULL;
    Expect(burin_ios_session_set_image_atlas(s, fresh) == 0, @"atlas-rebind", @"");
    ExpectFrames(@"gpu-multiply-after-rebind", 2, ^int(NSString **w) { return DrawGpuFrame(probe, &third, YES, w); }, 4);

    // The software path of the same session and atlas against the same oracle.
    Expect(burin_ios_session_set_gpu_mode(s, 0) == 0 && !burin_ios_session_is_gpu_mode(s), @"host-cpu-mode", @"");
    ExpectFrames(@"cpu-multiply-oracle", 2, ^int(NSString **w) { return DrawCpuFrame(s, &third, YES, w); }, 2);

    // Retire the view while the atlas is still bound. Its session is destroyed
    // with it; only then may the caller free the atlas.
    probe.target = nil;
    [probe removeFromSuperview];
    return fresh;
}

// ---------------------------------------------------------------------------
// 3. Lifecycle of a live view under real application state changes.

@interface BurinRuntimeLifecycle : NSObject
@property(nonatomic) uint32_t frames;
@property(nonatomic, strong) NSMutableArray<NSNumber *> *states;
@property(nonatomic, weak) BurinIOSMetalView *view;
@property(nonatomic) BOOL backgrounded;
@property(nonatomic) BOOL done;
@end
@implementation BurinRuntimeLifecycle
@end

static BurinRuntimeLifecycle *g_life;

static void LiveFrame(void *user, uint32_t surface, uint32_t w, uint32_t h, float scale, uint64_t dt,
                      uint8_t *fb, const BurinInstance **out, uint32_t *count) {
    (void)user; (void)surface; (void)w; (void)h; (void)scale; (void)dt; (void)fb;
    static BurinInstance rect = {.rect = {0, 0, 64, 64}, .fill_rgba = {0.2f, 0.5f, 0.9f, 1.0f}};
    g_life.frames += 1;
    *out = &rect;
    *count = 1;
}

static void LiveLifecycle(void *user, uint8_t state) {
    (void)user;
    [g_life.states addObject:@(state)];
    BurinIOSSession *s = g_life.view.session;
    Log(@"lifecycle state=%u needs_frame=%d frames=%u app_state=%ld", (unsigned)state, burin_ios_session_needs_frame(s),
        g_life.frames, (long)UIApplication.sharedApplication.applicationState);
    if (state == BURIN_MOBILE_LIFECYCLE_BACKGROUND && !g_life.backgrounded) {
        g_life.backgrounded = YES;
        uint32_t frames = g_life.frames;
        int stepped = burin_ios_session_step_frame(s, 16000000ULL);
        Expect(!burin_ios_session_needs_frame(s) && stepped == 0 && g_life.frames == frames,
               @"lifecycle-background", @"real background notification pauses ticks");
        Log(@"STAGE background");
    }
}

@interface BurinRuntimeAppDelegate : UIResponder <UIApplicationDelegate>
@end

// The harness adopts the scene lifecycle (UIApplicationSceneManifest in
// Info.plist). UIKit still posts the application-level background, foreground
// and memory-warning notifications the host observes.
@interface BurinRuntimeSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

static void Finish(void) {
    BOOL ok = g_failures.count == 0;
    Log(@"RESULT %@ failures=%lu%@%@", ok ? @"PASS" : @"FAIL", (unsigned long)g_failures.count,
        ok ? @"" : @" ", ok ? @"" : [g_failures componentsJoinedByString:@","]);
    [g_transcript writeToFile:[Documents() stringByAppendingPathComponent:@"result.txt"] atomically:YES
                     encoding:NSUTF8StringEncoding error:NULL];
    exit(ok ? 0 : 1);
}

static void AfterForeground(void) {
    BurinIOSMetalView *view = g_life.view;
    BurinIOSSession *s = view.session;
    uint32_t frames = g_life.frames;
    RunFor(1.0);
    Expect(g_life.states.count >= 2 && g_life.states.lastObject.intValue == BURIN_MOBILE_LIFECYCLE_FOREGROUND &&
           burin_ios_session_needs_frame(s) && g_life.frames > frames + 3, @"lifecycle-foreground",
           [NSString stringWithFormat:@"ticks resumed: %u -> %u", frames, g_life.frames]);

    // Synthetic: the simulator offers no command for memory pressure. The host
    // observes the same UIKit notification name a real warning posts.
    [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidReceiveMemoryWarningNotification
                                                      object:UIApplication.sharedApplication];
    frames = g_life.frames;
    RunFor(0.5);
    const BurinMobileRuntime *rt = burin_ios_session_runtime_state(s);
    Expect(g_life.states.lastObject.intValue == BURIN_MOBILE_LIFECYCLE_LOW_MEMORY && rt &&
           rt->lifecycle_state == BURIN_MOBILE_LIFECYCLE_LOW_MEMORY && rt->active_touch_count == 0 &&
           g_life.frames > frames, @"lifecycle-memory-warning", @"low-memory keeps ticking, touches cleared");

    // Teardown: removal from the window releases the view and its session; no tick follows.
    __weak BurinIOSMetalView *weakView = nil;
    @autoreleasepool {
        weakView = view;
        [view removeFromSuperview];
        view = nil;
    }
    RunFor(0.3);
    frames = g_life.frames;
    RunFor(0.5);
    Expect(weakView == nil && g_life.frames == frames, @"lifecycle-teardown",
           @"view deallocated, session destroyed, no ticks after release");
    Finish();
}

@implementation BurinRuntimeAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    (void)application; (void)options;
    g_failures = [NSMutableArray array];
    g_transcript = [NSMutableString string];
    return YES;
}
@end

@implementation BurinRuntimeSceneDelegate {
    BOOL _scheduled;
}
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    (void)session; (void)options;
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [UIViewController new];
    self.window.rootViewController.view.backgroundColor = UIColor.blackColor;
    [self.window makeKeyAndVisible];
}

- (void)sceneDidBecomeActive:(UIScene *)scene {
    (void)scene;
    // Run-loop scheduled, not GCD: the checks spin nested run loops, and the
    // serial main queue would not drain the host's completion blocks inside one.
    // Wait for the actual active transition before starting the probes, once.
    if (!_scheduled) {
        _scheduled = YES;
        [self performSelector:@selector(runAll) withObject:nil afterDelay:0.1];
        return;
    }
    if (g_life.backgrounded && !g_life.done) {
        g_life.done = YES;
        [NSTimer scheduledTimerWithTimeInterval:0.2 repeats:NO block:^(NSTimer *timer) { (void)timer; AfterForeground(); }];
    }
}

- (void)runAll {
    UIView *root = self.window.rootViewController.view;
    @autoreleasepool {
        UIView *stage = [[UIView alloc] initWithFrame:root.safeAreaLayoutGuide.layoutFrame];
        [root addSubview:stage];
        int failed = BurinCheckComponentPages(stage);
        [stage removeFromSuperview];
        Expect(!failed, @"component-pages", failed ? [NSString stringWithFormat:@"case %d failed", failed] :
            @"page replacement, independent scrolling, command controls and rejected drafts");
    }
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!Expect(device != nil, @"metal-device", @"")) Finish();
    Log(@"device=%@ os=%@", device.name, UIDevice.currentDevice.systemVersion);

    BurinImageAtlasHandle *fresh = NULL;
    __weak BurinRuntimeProbeView *released = nil;
    @autoreleasepool {
        BurinRuntimeProbeView *probe = [[BurinRuntimeProbeView alloc] initWithFrame:CGRectMake(0, 0, ProbeWidth, ProbeHeight)
                                                                 device:device];
        [root addSubview:probe];
        RunFixture(probe, [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"multiply"]);
        fresh = RunHostMultiply(probe);
        released = probe;
    }
    RunFor(0.5); // Pending completion handlers run against a released view.
    Expect(released == nil, @"probe-release", @"probe view and its session deallocated");
    if (fresh) burin_image_atlas_destroy(fresh);

    g_life = [BurinRuntimeLifecycle new];
    g_life.states = [NSMutableArray array];
    BurinIOSMetalView *live = [[BurinIOSMetalView alloc] initWithFrame:root.bounds device:device];
    g_life.view = live;
    BurinMobileCallbacks cb;
    memset(&cb, 0, sizeof(cb));
    cb.on_frame = LiveFrame;
    cb.on_lifecycle = LiveLifecycle;
    burin_ios_session_set_callbacks(live.session, &cb, NULL);
    [root addSubview:live];
    RunFor(1.0);
    if (!Expect(g_life.frames > 10 && UIApplication.sharedApplication.applicationState == UIApplicationStateActive,
                @"lifecycle-live", [NSString stringWithFormat:@"frames=%u", g_life.frames])) Finish();
    Log(@"STAGE ready-background");
    // tests/ios_runtime.sh moves another app to the front, then brings this one back without terminating it.
    [NSTimer scheduledTimerWithTimeInterval:180 repeats:NO block:^(NSTimer *timer) {
        (void)timer;
        if (!g_life.done) {
            Expect(NO, @"lifecycle-timeout", @"no background/foreground round trip within 180 s");
            Finish();
        }
    }];
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSString *log = [Documents() stringByAppendingPathComponent:@"runtime.log"];
        if (!freopen(log.fileSystemRepresentation, "w", stdout)) return 2;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(BurinRuntimeAppDelegate.class));
    }
}
