// Embeddable macOS AppKit + Metal desktop host runtime for Burin.
// Implements multi-window NSWindow/NSPanel surfaces, NSVisualEffectView vibrancy with
// Low Power Mode & focus-loss solid fallback, NSStatusBar status items, NSPasteboard UTF-8
// clipboard, NSTextInputClient IME composition preedit/caret tracking, NSEvent hotkey monitors,
// and system font loading.
//
// Build standalone demo on macOS:
//   zig build -Doptimize=ReleaseFast
//   clang -fobjc-arc -O2 -Iinclude -Ihosts/macos hosts/macos/burin_macos.m zig-out/lib/libburin.a \
//     -framework Cocoa -framework Metal -framework MetalKit -framework QuartzCore -o burin-macos

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#include <dispatch/dispatch.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "burin_macos_host.h"
#include "../burin_desktop_image_atlas.h"

#define BURIN_MACOS_MAX_FB_DIM 8192U
#define BURIN_MACOS_FRAME_RING 2U

typedef struct {
    float size[2];
    float atlas_size[2];
} ViewportUniform;

@class BurinWindowDelegate;

typedef struct {
    int                       alive;
    uint32_t                  surface_id;
    BurinDesktopSurfaceConfig cfg;
    NSWindow                 *window;
    NSVisualEffectView       *effect_view;
    MTKView                  *metal_view;
    BurinWindowDelegate      *delegate;
    int                       is_focused;
    int                       using_solid_fallback;
    int                       force_solid_fallback;
    float                     ime_caret_rect[3];
    BurinDesktopScene         scene;
} MacSurfaceSlot;

typedef struct {
    int      active;
    int32_t  id;
    uint32_t modifiers;
    uint32_t key_code;
} MacHotkeySlot;

static MacSurfaceSlot            g_surfaces[BURIN_DESKTOP_MAX_SURFACES];
static BurinDesktopHostCallbacks g_callbacks;
static void                     *g_user_data = NULL;
static NSStatusItem             *g_status_item = nil;
static NSMenu                   *g_status_menu = nil;
static id                        g_local_key_monitor = nil;
static id                        g_global_key_monitor = nil;
static id                        g_power_observer = nil;
static MacHotkeySlot             g_hotkeys[16];
static uint8_t                   g_ime_preedit[256];
static size_t                    g_ime_preedit_len = 0;
static int                       g_host_running = 0;

/* Returns the largest prefix of `buf[0..len]` <= `max_bytes` that ends on a UTF-8 codepoint boundary. */
static size_t utf8_safe_prefix_len(const uint8_t *buf, size_t len, size_t max_bytes) {
    size_t limit = len < max_bytes ? len : max_bytes;
    if (limit == len || limit == 0) return limit;
    size_t back = 0;
    while (back < limit && back < 3 && ((buf[limit - back] & 0xC0U) == 0x80U)) {
        back += 1;
    }
    if (back < limit && ((buf[limit - back] & 0xC0U) == 0x80U)) {
        return limit - back;
    }
    size_t lead_pos = limit - back;
    uint8_t lead = buf[lead_pos];
    size_t seq_len = 1;
    if ((lead & 0x80U) == 0x00U) {
        seq_len = 1;
    } else if ((lead & 0xE0U) == 0xC0U) {
        seq_len = 2;
    } else if ((lead & 0xF0U) == 0xE0U) {
        seq_len = 3;
    } else if ((lead & 0xF8U) == 0xF0U) {
        seq_len = 4;
    } else {
        return lead_pos;
    }
    if (lead_pos + seq_len > limit) return lead_pos;
    return limit;
}

static NSString *safe_nsstring_utf8(const char *utf8, NSString *fallback) {
    if (!utf8) return fallback;
    NSString *s = [NSString stringWithUTF8String:utf8];
    return s ? s : fallback;
}

static uint8_t translate_nsevent_mods(NSEventModifierFlags flags) {
    uint8_t mods = 0;
    if (flags & NSEventModifierFlagShift)   mods |= BURIN_MOD_SHIFT;
    if (flags & NSEventModifierFlagControl) mods |= BURIN_MOD_CTRL;
    if (flags & NSEventModifierFlagOption)  mods |= BURIN_MOD_ALT;
    if (flags & NSEventModifierFlagCommand) mods |= BURIN_MOD_SUPER;
    return mods;
}

static MacSurfaceSlot *find_surface_slot(uint32_t surface_id) {
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (g_surfaces[i].alive && g_surfaces[i].surface_id == surface_id) {
            return &g_surfaces[i];
        }
    }
    return NULL;
}

static int any_surface_alive(void) {
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (g_surfaces[i].alive) return 1;
    }
    return 0;
}

static void stop_app_if_no_surfaces_alive(void) {
    if (g_host_running && !any_surface_alive()) {
        [NSApp stop:nil];
        NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                           location:NSMakePoint(0, 0)
                                      modifierFlags:0
                                          timestamp:0
                                       windowNumber:0
                                            context:nil
                                            subtype:0
                                              data1:0
                                              data2:0];
        if (wake) {
            [NSApp postEvent:wake atStart:YES];
        }
    }
}

static void release_view_image_atlas(MTKView *view);

static void clear_surface_slot(MacSurfaceSlot *slot, int close_window) {
    if (!slot) return;
    release_view_image_atlas(slot->metal_view);
    free(slot->scene.items);
    NSWindow *win = slot->window;
    slot->window = nil;
    slot->effect_view = nil;
    slot->metal_view = nil;
    slot->delegate = nil;
    *slot = (MacSurfaceSlot){0};
    if (win) {
        win.delegate = nil;
        if (close_window) {
            [win orderOut:nil];
            [win close];
        }
    }
}

static MacSurfaceSlot *alloc_surface_slot(uint32_t surface_id) {
    MacSurfaceSlot *existing = find_surface_slot(surface_id);
    if (existing) {
        clear_surface_slot(existing, 1);
        existing->alive = 1;
        existing->surface_id = surface_id;
        return existing;
    }
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (!g_surfaces[i].alive) {
            clear_surface_slot(&g_surfaces[i], 0);
            g_surfaces[i].alive = 1;
            g_surfaces[i].surface_id = surface_id;
            return &g_surfaces[i];
        }
    }
    return NULL;
}

int burin_macos_is_low_power_mode_active(void) {
    if (@available(macOS 12.0, *)) {
        return [[NSProcessInfo processInfo] isLowPowerModeEnabled] ? 1 : 0;
    }
    return 0;
}

static void refresh_all_surface_backdrops(void) {
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (g_surfaces[i].alive) {
            burin_macos_apply_vibrancy_backdrop(
                g_surfaces[i].surface_id,
                g_surfaces[i].cfg.backdrop_material,
                g_surfaces[i].cfg.dark_mode,
                g_surfaces[i].cfg.solid_tint_abgr,
                g_surfaces[i].force_solid_fallback
            );
        }
    }
}

static int dispatch_matching_hotkey(NSEvent *event) {
    if (!event) return 0;
    uint32_t mods = (uint32_t)translate_nsevent_mods(event.modifierFlags);
    uint32_t kc = (uint32_t)event.keyCode;
    int fired = 0;
    for (size_t i = 0; i < 16; ++i) {
        if (g_hotkeys[i].active &&
            g_hotkeys[i].modifiers == mods &&
            g_hotkeys[i].key_code == kc)
        {
            if (g_callbacks.on_hotkey) {
                g_callbacks.on_hotkey(g_user_data, g_hotkeys[i].id);
                fired = 1;
            }
        }
    }
    return fired;
}

static void ensure_hotkey_monitors_installed(void) {
    if (![NSThread isMainThread]) return;
    if (!g_local_key_monitor) {
        g_local_key_monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                                    handler:^NSEvent *(NSEvent *event) {
            if (dispatch_matching_hotkey(event)) {
                return nil;
            }
            return event;
        }];
    }
    if (!g_global_key_monitor) {
        g_global_key_monitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                                      handler:^(NSEvent *event) {
            (void)dispatch_matching_hotkey(event);
        }];
    }
}

static uint32_t g_macos_seq = 1U;

static uint32_t burin_macos_fnv1a32(const uint8_t *bytes) {
    uint32_t h = 2166136261U;
    for (size_t i = 0; i < 12; ++i) {
        h ^= bytes[i];
        h *= 16777619U;
    }
    for (size_t i = 16; i < 128; ++i) {
        h ^= bytes[i];
        h *= 16777619U;
    }
    return h;
}

static void send_kernel_viewport(BurinHandle *kernel, uint32_t w, uint32_t h, float scale) {
    if (!kernel || w == 0 || h == 0) return;
    BurinFrame f;
    memset(&f, 0, sizeof(f));
    f.header.magic   = BURIN_ETCH_MAGIC;
    f.header.version = BURIN_ETCH_VERSION;
    f.header.opcode  = BURIN_OP_SET_VIEWPORT;
    f.header.seq     = g_macos_seq++;
    memcpy(&f.payload[0], &w, 4);
    memcpy(&f.payload[4], &h, 4);
    memcpy(&f.payload[8], &scale, 4);
    f.header.checksum = burin_macos_fnv1a32((const uint8_t *)&f);
    (void)burin_kernel_ingest(kernel, (const uint8_t *)&f);
}

@interface BurinStatusTarget : NSObject
+ (instancetype)shared;
- (void)onMenuAction:(NSMenuItem *)sender;
@end

@implementation BurinStatusTarget
+ (instancetype)shared {
    static BurinStatusTarget *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[BurinStatusTarget alloc] init];
    });
    return inst;
}
- (void)onMenuAction:(NSMenuItem *)sender {
    if (g_callbacks.on_status_command) {
        g_callbacks.on_status_command(g_user_data, (uint32_t)sender.tag);
    }
}
@end

@interface BurinWindowDelegate : NSObject <NSWindowDelegate>
@property (nonatomic, assign) uint32_t surfaceId;
- (instancetype)initWithSurfaceId:(uint32_t)sid;
@end

@implementation BurinWindowDelegate
- (instancetype)initWithSurfaceId:(uint32_t)sid {
    self = [super init];
    if (self) {
        _surfaceId = sid;
    }
    return self;
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    MacSurfaceSlot *slot = find_surface_slot(self.surfaceId);
    if (!slot) return;
    slot->is_focused = 1;
    burin_macos_apply_vibrancy_backdrop(
        self.surfaceId,
        slot->cfg.backdrop_material,
        slot->cfg.dark_mode,
        slot->cfg.solid_tint_abgr,
        slot->force_solid_fallback
    );
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    MacSurfaceSlot *slot = find_surface_slot(self.surfaceId);
    if (!slot) return;
    slot->is_focused = 0;
    if (slot->cfg.light_dismiss && slot->window) {
        [slot->window orderOut:nil];
    }
    burin_macos_apply_vibrancy_backdrop(
        self.surfaceId,
        slot->cfg.backdrop_material,
        slot->cfg.dark_mode,
        slot->cfg.solid_tint_abgr,
        slot->force_solid_fallback
    );
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    MacSurfaceSlot *slot = find_surface_slot(self.surfaceId);
    if (slot) {
        clear_surface_slot(slot, 0);
    }
    stop_app_if_no_surfaces_alive();
}
@end

static int image_uses_multiply(const BurinInstance *instance) {
    return instance->kind == BURIN_INSTANCE_KIND_IMAGE &&
           (instance->flags & BURIN_INSTANCE_FLAG_BLEND_MULTIPLY) != 0U;
}

@interface BurinMetalView : MTKView <MTKViewDelegate, NSTextInputClient> {
    id<MTLBuffer>        _instanceBufs[BURIN_MACOS_FRAME_RING];
    id<MTLTexture>       _cpuFrameTexs[BURIN_MACOS_FRAME_RING];
    id<MTLTexture>       _imageTexs[BURIN_MACOS_FRAME_RING];
    uint64_t             _imageTexEpochs[BURIN_MACOS_FRAME_RING];
    uint32_t             _imageTexGens[BURIN_MACOS_FRAME_RING];
    BurinDesktopImageBinding _imageBinding;
    id<MTLBuffer>        _emptyCurveBuf;
    id<MTLBuffer>        _emptyBandBuf;
    dispatch_semaphore_t _frameSema;
    uint32_t             _frameSlot;
    uint64_t             _lastStepNs;
    uint8_t             *_cpuBgra;
    size_t               _cpuBgraCap;
    NSMutableString     *_markedText;
    NSRange              _markedRange;
    NSRange              _selectedRange;
}
@property (nonatomic, assign) uint32_t surfaceId;
@property (nonatomic, assign) BurinHandle *kernel;
@property (nonatomic, strong) id<MTLCommandQueue> queue;
@property (nonatomic, strong) id<MTLRenderPipelineState> pipeline;
@property (nonatomic, strong) id<MTLRenderPipelineState> pipelineMultiplyPass1;
@property (nonatomic, strong) id<MTLRenderPipelineState> pipelineMultiplyPass2;
@property (nonatomic, strong) id<MTLTexture> atlasTex;
@property (nonatomic, strong) id<MTLTexture> emptyImageTex;
@property (nonatomic, strong) id<MTLSamplerState> sampler;
- (BOOL)rendererReady;
- (int)bindImageAtlas:(const BurinImageAtlasHandle *)atlas;
- (id<MTLCommandBuffer>)renderFrame:(MTLRenderPassDescriptor *)pass drawable:(id<CAMetalDrawable>)drawable;
- (void)dropImageTextures;
- (id<MTLTexture>)makeImageAtlasTexture;
- (id<MTLTexture>)imageTexForRing:(uint32_t)ringIdx;
@end

@implementation BurinMetalView

- (BOOL)rendererReady {
    return self.kernel && self.device && self.queue && _frameSema &&
           self.pipeline && self.pipelineMultiplyPass1 && self.pipelineMultiplyPass2 &&
           self.atlasTex && self.emptyImageTex && self.sampler && _emptyCurveBuf && _emptyBandBuf;
}

- (instancetype)initWithFrame:(NSRect)frameRect device:(id<MTLDevice>)device surfaceId:(uint32_t)sid {
    self = [super initWithFrame:frameRect device:device];
    if (!self) return nil;

    self.surfaceId = sid;
    self.preferredFramesPerSecond = 120;
    self.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    self.clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
    self.layer.opaque = NO;
    _frameSema = dispatch_semaphore_create(BURIN_MACOS_FRAME_RING);
    _frameSlot = 0;
    _cpuBgra = NULL;
    _cpuBgraCap = 0;
    _markedText = [[NSMutableString alloc] init];
    _markedRange = NSMakeRange(NSNotFound, 0);
    _selectedRange = NSMakeRange(0, 0);

    uint32_t w = (uint32_t)(frameRect.size.width > 0 ? frameRect.size.width : 960);
    uint32_t h = (uint32_t)(frameRect.size.height > 0 ? frameRect.size.height : 540);
    self.kernel = burin_kernel_create(w, h);

    // Device-free views support binding checks only. A Metal view must be
    // complete before it can receive callbacks or replace a live surface.
    if (device) {
        if (!self.kernel || !_frameSema) return nil;
        self.queue = [device newCommandQueue];
        if (!self.queue) return nil;
        for (uint32_t i = 0; i < BURIN_MACOS_FRAME_RING; ++i) {
            _instanceBufs[i] = [device newBufferWithLength:(BURIN_DESKTOP_INSTANCE_LIMIT * sizeof(BurinInstance))
                                                   options:MTLResourceStorageModeShared];
            if (!_instanceBufs[i].contents) return nil;
        }
        _emptyCurveBuf = [device newBufferWithLength:64
                                             options:MTLResourceStorageModeShared];
        if (!_emptyCurveBuf.contents) return nil;
        memset(_emptyCurveBuf.contents, 0, 64);
        _emptyBandBuf = [device newBufferWithLength:256
                                            options:MTLResourceStorageModeShared];
        if (!_emptyBandBuf.contents) return nil;
        memset(_emptyBandBuf.contents, 0, 256);

        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                      width:512
                                                                                     height:512
                                                                                  mipmapped:NO];
        self.atlasTex = [device newTextureWithDescriptor:td];

        MTLTextureDescriptor *itd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                       width:1
                                                                                      height:1
                                                                                   mipmapped:NO];
        self.emptyImageTex = [device newTextureWithDescriptor:itd];
        if (self.emptyImageTex) {
            const uint8_t transparent[4] = { 0, 0, 0, 0 };
            [self.emptyImageTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                                  mipmapLevel:0
                                    withBytes:transparent
                                  bytesPerRow:4];
        }

        MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
        sd.minFilter = MTLSamplerMinMagFilterLinear;
        sd.magFilter = MTLSamplerMinMagFilterLinear;
        self.sampler = [device newSamplerStateWithDescriptor:sd];

        NSError *err = nil;
        NSString *shaderSrc = [NSString stringWithContentsOfFile:@"shaders/uber.metal"
                                                        encoding:NSUTF8StringEncoding
                                                           error:&err];
        if (shaderSrc) {
            id<MTLLibrary> lib = [device newLibraryWithSource:shaderSrc options:nil error:&err];
            if (lib) {
                MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
                pd.vertexFunction = [lib newFunctionWithName:@"vs_main"];
                pd.fragmentFunction = [lib newFunctionWithName:@"fs_main"];
                if (!pd.vertexFunction || !pd.fragmentFunction) return nil;
                pd.colorAttachments[0].pixelFormat = self.colorPixelFormat;
                pd.colorAttachments[0].blendingEnabled = YES;
                pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
                pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
                pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                self.pipeline = [device newRenderPipelineStateWithDescriptor:pd error:&err];
                if (!self.pipeline) return nil;

                pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorDestinationColor;
                pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
                pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
                self.pipelineMultiplyPass1 = [device newRenderPipelineStateWithDescriptor:pd error:&err];
                if (!self.pipelineMultiplyPass1) return nil;

                pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOneMinusDestinationAlpha;
                pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
                pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
                pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                self.pipelineMultiplyPass2 = [device newRenderPipelineStateWithDescriptor:pd error:&err];
            }
        }
        if (![self rendererReady]) return nil;
        self.delegate = self;
    }
    return self;
}

- (void)dealloc {
    if (_cpuBgra) {
        free(_cpuBgra);
        _cpuBgra = NULL;
    }
    if (self.kernel) {
        burin_kernel_destroy(self.kernel);
        self.kernel = NULL;
    }
}

- (int)bindImageAtlas:(const BurinImageAtlasHandle *)atlas {
    if (burin_desktop_image_bind(&_imageBinding, atlas) != 0) return -1;
    if (!atlas) [self dropImageTextures];
    return 0;
}

// Committed command buffers retain the textures they sample, so dropping ours is safe.
- (void)dropImageTextures {
    for (uint32_t i = 0; i < BURIN_MACOS_FRAME_RING; ++i) {
        _imageTexs[i] = nil;
        _imageTexEpochs[i] = 0U;
        _imageTexGens[i] = 0U;
    }
}

- (id<MTLTexture>)makeImageAtlasTexture {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                 width:BURIN_IMAGE_ATLAS_W
                                                                                height:BURIN_IMAGE_ATLAS_H
                                                                             mipmapped:NO];
    return [self.device newTextureWithDescriptor:d];
}

/* The transparent fallback only when unbound. A bound atlas without a texture for ringIdx returns
 * nil and leaves that slot's upload key pending, so the caller drops the frame and retries. */
- (id<MTLTexture>)imageTexForRing:(uint32_t)ringIdx {
    uint32_t gen = 0U;
    const uint8_t *texels = burin_desktop_image_texels(&_imageBinding, &gen);
    if (!texels) return self.emptyImageTex;
    if (ringIdx >= BURIN_MACOS_FRAME_RING || !self.device) return nil;
    id<MTLTexture> tex = _imageTexs[ringIdx];
    if (tex && _imageTexEpochs[ringIdx] == _imageBinding.epoch && _imageTexGens[ringIdx] == gen) {
        return tex;
    }
    if (!tex) {
        tex = [self makeImageAtlasTexture];
        if (!tex) return nil;
        _imageTexs[ringIdx] = tex;
    }
    // The frame semaphore admitted ringIdx, so its previous command buffer no longer samples tex
    // (the same guarantee _instanceBufs and _cpuFrameTexs rely on).
    [tex replaceRegion:MTLRegionMake2D(0, 0, BURIN_IMAGE_ATLAS_W, BURIN_IMAGE_ATLAS_H)
           mipmapLevel:0
             withBytes:texels
           bytesPerRow:(NSUInteger)BURIN_IMAGE_ATLAS_W * 4U];
    _imageTexEpochs[ringIdx] = _imageBinding.epoch;
    _imageTexGens[ringIdx] = gen;
    return tex;
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    (void)view;
    NSSize logical = self.bounds.size;
    uint32_t lw = (uint32_t)(logical.width > 1.0 ? logical.width : 1.0);
    uint32_t lh = (uint32_t)(logical.height > 1.0 ? logical.height : 1.0);
    float scale = (logical.width > 0.0) ? (float)(size.width / logical.width) : 1.0f;
    if (scale < 0.5f) scale = 1.0f;
    send_kernel_viewport(self.kernel, lw, lh, scale);
}

- (void)drawInMTKView:(MTKView *)view {
    if (![self rendererReady]) return;
    if (_frameSema && dispatch_semaphore_wait(_frameSema, DISPATCH_TIME_NOW) != 0) {
        return;
    }
    MTLRenderPassDescriptor *pass = view.currentRenderPassDescriptor;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (!pass || !drawable) {
        if (_frameSema) dispatch_semaphore_signal(_frameSema);
        return;
    }
    [self renderFrame:pass drawable:drawable];
}

/* The caller holds one frame-ring permit. Offscreen passes have no drawable. */
- (id<MTLCommandBuffer>)renderFrame:(MTLRenderPassDescriptor *)rpd drawable:(id<CAMetalDrawable>)drawable {
    dispatch_semaphore_t sema = _frameSema;
    if (!rpd || ![self rendererReady]) {
        if (sema) dispatch_semaphore_signal(sema);
        return nil;
    }

    NSSize logical = self.bounds.size;
    uint32_t lw = (uint32_t)(logical.width > 1.0 ? logical.width : 960);
    uint32_t lh = (uint32_t)(logical.height > 1.0 ? logical.height : 540);
    if (lw > BURIN_MACOS_MAX_FB_DIM) lw = BURIN_MACOS_MAX_FB_DIM;
    if (lh > BURIN_MACOS_MAX_FB_DIM) lh = BURIN_MACOS_MAX_FB_DIM;
    float scale = (self.window && self.window.backingScaleFactor > 0.0)
                      ? (float)self.window.backingScaleFactor
                      : 1.0f;

    uint32_t ringIdx = _frameSlot % BURIN_MACOS_FRAME_RING;
    id<MTLBuffer> curBuf = _instanceBufs[ringIdx];
    if (!curBuf || !curBuf.contents) {
        if (sema) dispatch_semaphore_signal(sema);
        return nil;
    }

    MacSurfaceSlot *slot = find_surface_slot(self.surfaceId);
    int focused = slot ? slot->is_focused : 1;
    int low_power = burin_macos_is_low_power_mode_active();
    int has_cpu_frame = 0;
    id<MTLTexture> curCpuTex = nil;

    if (g_callbacks.on_frame) {
        size_t needed = (size_t)lw * (size_t)lh * 4U;
        if (needed > _cpuBgraCap) {
            uint8_t *nb = (uint8_t *)calloc((size_t)lw * (size_t)lh, 4U);
            if (nb) {
                free(_cpuBgra);
                _cpuBgra = nb;
                _cpuBgraCap = needed;
            }
        }
        if (_cpuBgra && _cpuBgraCap >= needed) {
            g_callbacks.on_frame(g_user_data, self.surfaceId, _cpuBgra, lw, lh, scale, focused, low_power);
            curCpuTex = _cpuFrameTexs[ringIdx];
            if (!curCpuTex || curCpuTex.width != lw || curCpuTex.height != lh) {
                MTLTextureDescriptor *ftd = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                 width:lw
                                                height:lh
                                             mipmapped:NO];
                curCpuTex = [self.device newTextureWithDescriptor:ftd];
                _cpuFrameTexs[ringIdx] = curCpuTex;
            }
            if (curCpuTex) {
                [curCpuTex replaceRegion:MTLRegionMake2D(0, 0, lw, lh)
                             mipmapLevel:0
                               withBytes:_cpuBgra
                             bytesPerRow:(NSUInteger)lw * 4U];
                has_cpu_frame = 1;
            }
        }
        if (!has_cpu_frame) {
            dispatch_semaphore_signal(sema);
            return nil;
        }
    }

    // Sample only when stepping. A busy ring or unavailable drawable leaves
    // the previous timestamp intact, so the next frame catches up.
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t elapsed = _lastStepNs ? now - _lastStepNs : 8333333ULL;
    _lastStepNs = now;
    uint32_t count;
    const BurinInstance *insts;
    if (slot && slot->metal_view == self && !g_callbacks.on_frame && slot->scene.count) {
        insts = burin_desktop_scene_list(&slot->scene, _imageBinding.atlas != NULL, &count);
    } else {
        count = burin_kernel_step(self.kernel, elapsed);
        insts = burin_kernel_draw_list_ptr(self.kernel);
    }
    uint32_t max_kernel_insts = BURIN_DESKTOP_INSTANCE_LIMIT - (has_cpu_frame ? 1U : 0U);
    if (count > max_kernel_insts) count = max_kernel_insts;

    BurinInstance *dst = (BurinInstance *)curBuf.contents;
    uint32_t total_count = 0;
    if (has_cpu_frame) {
        BurinInstance bg;
        memset(&bg, 0, sizeof(bg));
        bg.rect[0] = 0.0f;
        bg.rect[1] = 0.0f;
        bg.rect[2] = (float)lw;
        bg.rect[3] = (float)lh;
        bg.radii[0] = 0.0f;
        bg.radii[1] = 0.0f;
        bg.radii[2] = (float)lw;
        bg.radii[3] = (float)lh;
        bg.fill_rgba[0] = 1.0f;
        bg.fill_rgba[1] = 1.0f;
        bg.fill_rgba[2] = 1.0f;
        bg.fill_rgba[3] = 1.0f;
        bg.kind = 6U; /* KIND_IMAGE in shaders/uber.metal */
        dst[0] = bg;
        total_count = 1U;
    }
    uint32_t kernel_start = total_count;
    if (count > 0 && !insts) {
        dispatch_semaphore_signal(sema);
        return nil;
    }
    if (count > 0) {
        memcpy(dst + total_count, insts, (size_t)count * sizeof(BurinInstance));
        total_count += count;
    }
    int kernel_has_image = 0;
    for (uint32_t i = kernel_start; i < total_count; ++i) {
        if (dst[i].kind == BURIN_INSTANCE_KIND_IMAGE) {
            kernel_has_image = 1;
            break;
        }
    }
    id<MTLTexture> atlasImageTex = kernel_has_image ? [self imageTexForRing:ringIdx] : self.emptyImageTex;
    if (kernel_has_image && !atlasImageTex) {
        // Presenting images as blank would acknowledge content that never reached the GPU.
        if (sema) dispatch_semaphore_signal(sema);
        return nil;
    }

    id<MTLCommandBuffer> cmd = [self.queue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
    if (!enc) {
        if (sema) dispatch_semaphore_signal(sema);
        return nil;
    }
    if (sema) {
        [cmd addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull cb) {
            (void)cb;
            dispatch_semaphore_signal(sema);
        }];
    }
    if (total_count > 0) {
        ViewportUniform vp = {
            .size = { (float)lw, (float)lh },
            .atlas_size = { 512.0f, 512.0f },
        };
        id<MTLTexture> activeImageTex = (has_cpu_frame && curCpuTex) ? curCpuTex : atlasImageTex;
        [enc setRenderPipelineState:self.pipeline];
        [enc setVertexBytes:&vp length:sizeof(vp) atIndex:0];
        [enc setVertexBuffer:curBuf offset:0 atIndex:1];
        [enc setFragmentBytes:&vp length:sizeof(vp) atIndex:0];
        [enc setFragmentBuffer:curBuf offset:0 atIndex:1];
        [enc setFragmentBuffer:_emptyCurveBuf offset:0 atIndex:2];
        [enc setFragmentBuffer:_emptyBandBuf offset:0 atIndex:3];
        [enc setFragmentTexture:self.atlasTex atIndex:0];
        [enc setFragmentTexture:activeImageTex atIndex:1];
        [enc setFragmentSamplerState:self.sampler atIndex:0];
        uint32_t runStart = 0U;
        if (has_cpu_frame && kernel_has_image) {
            // The CPU frame and atlas images share texture(1); split so each samples its own texture.
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                    vertexStart:0
                    vertexCount:4
                  instanceCount:1
                   baseInstance:0];
            [enc setFragmentTexture:atlasImageTex atIndex:1];
            runStart = 1U;
        }
        while (runStart < total_count) {
            if (image_uses_multiply(&dst[runStart])) {
                [enc setRenderPipelineState:self.pipelineMultiplyPass1];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                        vertexStart:0
                        vertexCount:4
                      instanceCount:1
                       baseInstance:runStart];
                [enc setRenderPipelineState:self.pipelineMultiplyPass2];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                        vertexStart:0
                        vertexCount:4
                      instanceCount:1
                       baseInstance:runStart];
                [enc setRenderPipelineState:self.pipeline];
                runStart += 1U;
            } else {
                uint32_t runEnd = runStart + 1U;
                while (runEnd < total_count && !image_uses_multiply(&dst[runEnd])) {
                    runEnd += 1U;
                }
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                        vertexStart:0
                        vertexCount:4
                      instanceCount:(runEnd - runStart)
                       baseInstance:runStart];
                runStart = runEnd;
            }
        }
    }
    [enc endEncoding];
    if (drawable) [cmd presentDrawable:drawable];
    [cmd commit];
    // A failed allocation must not advance onto a slot still in flight.
    _frameSlot = (_frameSlot + 1U) % BURIN_MACOS_FRAME_RING;
    return cmd;
}

/* --- AppKit Mouse & Keyboard Forwarding --- */

- (NSPoint)localFlippedPoint:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    p.y = self.bounds.size.height - p.y;
    return p;
}

- (void)mouseDown:(NSEvent *)event {
    [self.window makeFirstResponder:self];
    if (!g_callbacks.on_input) return;
    NSPoint p = [self localFlippedPoint:event];
    g_callbacks.on_input(
        g_user_data, self.surfaceId, BURIN_INPUT_POINTER_DOWN, 0U,
        (float)p.x, (float)p.y, 0.0f, 0.0f, 0U, NULL, 0U
    );
}

- (void)mouseUp:(NSEvent *)event {
    if (!g_callbacks.on_input) return;
    NSPoint p = [self localFlippedPoint:event];
    g_callbacks.on_input(
        g_user_data, self.surfaceId, BURIN_INPUT_POINTER_UP, 0U,
        (float)p.x, (float)p.y, 0.0f, 0.0f, 0U, NULL, 0U
    );
}

- (void)rightMouseDown:(NSEvent *)event {
    if (!g_callbacks.on_input) return;
    NSPoint p = [self localFlippedPoint:event];
    g_callbacks.on_input(
        g_user_data, self.surfaceId, BURIN_INPUT_POINTER_DOWN, 1U,
        (float)p.x, (float)p.y, 0.0f, 0.0f, 0U, NULL, 0U
    );
}

- (void)rightMouseUp:(NSEvent *)event {
    if (!g_callbacks.on_input) return;
    NSPoint p = [self localFlippedPoint:event];
    g_callbacks.on_input(
        g_user_data, self.surfaceId, BURIN_INPUT_POINTER_UP, 1U,
        (float)p.x, (float)p.y, 0.0f, 0.0f, 0U, NULL, 0U
    );
}

- (void)mouseMoved:(NSEvent *)event {
    if (!g_callbacks.on_input) return;
    NSPoint p = [self localFlippedPoint:event];
    g_callbacks.on_input(
        g_user_data, self.surfaceId, BURIN_INPUT_POINTER_MOVE,
        translate_nsevent_mods(event.modifierFlags),
        (float)p.x, (float)p.y, 0.0f, 0.0f, 0U, NULL, 0U
    );
}

- (void)mouseDragged:(NSEvent *)event {
    [self mouseMoved:event];
}

- (void)scrollWheel:(NSEvent *)event {
    if (!g_callbacks.on_input) return;
    NSPoint p = [self localFlippedPoint:event];
    g_callbacks.on_input(
        g_user_data, self.surfaceId, BURIN_INPUT_SCROLL,
        translate_nsevent_mods(event.modifierFlags),
        (float)p.x, (float)p.y,
        (float)event.scrollingDeltaX, (float)event.scrollingDeltaY,
        0U, NULL, 0U
    );
}

- (void)keyDown:(NSEvent *)event {
    if (dispatch_matching_hotkey(event)) return;
    uint8_t mods = translate_nsevent_mods(event.modifierFlags);
    if (g_callbacks.on_input) {
        g_callbacks.on_input(
            g_user_data, self.surfaceId, BURIN_INPUT_KEY_DOWN, mods,
            0.0f, 0.0f, 0.0f, 0.0f, (uint32_t)event.keyCode, NULL, 0U
        );
    }
    [self interpretKeyEvents:@[event]];
}

- (void)keyUp:(NSEvent *)event {
    if (!g_callbacks.on_input) return;
    uint8_t mods = translate_nsevent_mods(event.modifierFlags);
    g_callbacks.on_input(
        g_user_data, self.surfaceId, BURIN_INPUT_KEY_UP, mods,
        0.0f, 0.0f, 0.0f, 0.0f, (uint32_t)event.keyCode, NULL, 0U
    );
}

/* --- NSTextInputClient Implementation (IME Preedit, Commit & Candidate Window Caret) --- */

- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
    (void)replacementRange;
    NSString *str = [string isKindOfClass:[NSAttributedString class]]
                        ? [(NSAttributedString *)string string]
                        : (NSString *)string;
    if (_markedText) [_markedText setString:@""];
    g_ime_preedit_len = 0;
    _markedRange = NSMakeRange(NSNotFound, 0);
    if (!str || !g_callbacks.on_input) return;
    NSData *data = [str dataUsingEncoding:NSUTF8StringEncoding];
    if (!data || data.length == 0) return;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    size_t rem = data.length;
    size_t off = 0;
    while (rem > 0) {
        size_t chunk = utf8_safe_prefix_len(bytes + off, rem, 51U);
        if (chunk == 0) break;
        g_callbacks.on_input(
            g_user_data, self.surfaceId, BURIN_INPUT_TEXT, 0U,
            0.0f, 0.0f, 0.0f, 0.0f, 0U, bytes + off, (uint8_t)chunk
        );
        off += chunk;
        rem -= chunk;
    }
}

- (void)setMarkedText:(id)string selectedRange:(NSRange)selectedRange replacementRange:(NSRange)replacementRange {
    NSString *str = [string isKindOfClass:[NSAttributedString class]]
                        ? [(NSAttributedString *)string string]
                        : (NSString *)string;
    if (!str) str = @"";
    if (!_markedText) _markedText = [[NSMutableString alloc] init];
    if (replacementRange.location != NSNotFound &&
        replacementRange.location <= _markedText.length &&
        replacementRange.length <= (_markedText.length - replacementRange.location))
    {
        [_markedText replaceCharactersInRange:replacementRange withString:str];
    } else {
        [_markedText setString:str];
    }
    _selectedRange = selectedRange;
    if (_markedText.length == 0) {
        g_ime_preedit_len = 0;
        _markedRange = NSMakeRange(NSNotFound, 0);
        return;
    }
    NSData *data = [_markedText dataUsingEncoding:NSUTF8StringEncoding];
    if (!data || data.length == 0) {
        g_ime_preedit_len = 0;
        _markedRange = NSMakeRange(NSNotFound, 0);
        return;
    }
    size_t n = utf8_safe_prefix_len((const uint8_t *)data.bytes, data.length, sizeof(g_ime_preedit));
    if (n > 0) memcpy(g_ime_preedit, data.bytes, n);
    g_ime_preedit_len = n;
    _markedRange = NSMakeRange(0, _markedText.length);
}

- (void)unmarkText {
    if (_markedText) [_markedText setString:@""];
    g_ime_preedit_len = 0;
    _markedRange = NSMakeRange(NSNotFound, 0);
}

- (NSRange)selectedRange {
    return _selectedRange;
}

- (NSRange)markedRange {
    return _markedRange;
}

- (BOOL)hasMarkedText {
    return _markedRange.location != NSNotFound && g_ime_preedit_len > 0;
}

- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    (void)range;
    (void)actualRange;
    return nil;
}

- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText {
    return @[];
}

- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    (void)range;
    if (actualRange) *actualRange = _markedRange;
    MacSurfaceSlot *slot = find_surface_slot(self.surfaceId);
    float cx = slot ? slot->ime_caret_rect[0] : 0.0f;
    float cy = slot ? slot->ime_caret_rect[1] : 0.0f;
    float ch = (slot && slot->ime_caret_rect[2] > 0.0f) ? slot->ime_caret_rect[2] : 20.0f;
    NSRect localRect = NSMakeRect(cx, self.bounds.size.height - cy - ch, 2.0, ch);
    NSRect winRect = [self convertRect:localRect toView:nil];
    return self.window ? [self.window convertRectToScreen:winRect] : winRect;
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point {
    (void)point;
    return 0;
}

@end

static void release_view_image_atlas(MTKView *view) {
    if ([view isKindOfClass:[BurinMetalView class]]) {
        (void)[(BurinMetalView *)view bindImageAtlas:NULL];
    }
}

int burin_macos_set_surface_instances(uint32_t surface_id, const BurinInstance *instances, uint32_t count) {
    if (![NSThread isMainThread]) return -4;
    MacSurfaceSlot *slot = find_surface_slot(surface_id);
    if (!slot || ![slot->metal_view isKindOfClass:[BurinMetalView class]] || g_callbacks.on_frame ||
        burin_desktop_scene_set(&slot->scene, instances, count) != 0) return -1;
    [slot->metal_view setNeedsDisplay:YES];
    return 0;
}

int burin_macos_set_surface_image_atlas(uint32_t surface_id, const BurinImageAtlasHandle *atlas) {
    if (![NSThread isMainThread]) return -4;
    MacSurfaceSlot *slot = find_surface_slot(surface_id);
    if (!slot || ![slot->metal_view isKindOfClass:[BurinMetalView class]]) return -1;
    int result = [(BurinMetalView *)slot->metal_view bindImageAtlas:atlas];
    if (!result) [slot->metal_view setNeedsDisplay:YES];
    return result;
}

void burin_macos_set_dark_mode(uint32_t surface_id, int dark_mode) {
    if (![NSThread isMainThread]) return;
    MacSurfaceSlot *slot = find_surface_slot(surface_id);
    if (!slot || !slot->window) return;
    slot->cfg.dark_mode = dark_mode ? 1 : 0;
    NSAppearanceName name = dark_mode ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua;
    slot->window.appearance = [NSAppearance appearanceNamed:name];
}

void burin_macos_apply_vibrancy_backdrop(
    uint32_t              surface_id,
    BurinBackdropMaterial material,
    int                   dark_mode,
    uint32_t              solid_tint_abgr,
    int                   force_solid_fallback
) {
    if (![NSThread isMainThread]) return;
    MacSurfaceSlot *slot = find_surface_slot(surface_id);
    if (!slot || !slot->window) return;
    slot->cfg.backdrop_material = material;
    slot->cfg.dark_mode = dark_mode ? 1 : 0;
    slot->cfg.solid_tint_abgr = solid_tint_abgr;
    slot->force_solid_fallback = force_solid_fallback ? 1 : 0;
    int low_power = burin_macos_is_low_power_mode_active();
    int use_solid = (slot->force_solid_fallback != 0) || low_power || !slot->is_focused ||
                    (material == BURIN_MATERIAL_SOLID_SURFACE);
    slot->using_solid_fallback = use_solid;
    burin_macos_set_dark_mode(surface_id, dark_mode);
    if (use_solid) {
        uint32_t abgr = solid_tint_abgr ? solid_tint_abgr : (dark_mode ? 0xFF14100CU : 0xFFF7F5F2U);
        CGFloat r = (CGFloat)(abgr & 0xFFU) / 255.0;
        CGFloat g = (CGFloat)((abgr >> 8) & 0xFFU) / 255.0;
        CGFloat b = (CGFloat)((abgr >> 16) & 0xFFU) / 255.0;
        CGFloat a = (CGFloat)((abgr >> 24) & 0xFFU) / 255.0;
        if (a <= 0.0) a = 1.0;
        slot->window.opaque = YES;
        slot->window.backgroundColor = [NSColor colorWithSRGBRed:r green:g blue:b alpha:a];
        if (slot->effect_view) {
            slot->effect_view.state = NSVisualEffectStateInactive;
            slot->effect_view.blendingMode = NSVisualEffectBlendingModeWithinWindow;
        }
        if (slot->metal_view) {
            slot->metal_view.clearColor = MTLClearColorMake((double)r, (double)g, (double)b, (double)a);
            slot->metal_view.layer.opaque = YES;
        }
    } else {
        slot->window.opaque = NO;
        slot->window.backgroundColor = [NSColor clearColor];
        if (slot->effect_view) {
            slot->effect_view.blendingMode = NSVisualEffectBlendingModeBehindWindow;
            slot->effect_view.state = NSVisualEffectStateActive;
        }
        if (slot->metal_view) {
            slot->metal_view.clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
            slot->metal_view.layer.opaque = NO;
        }
    }
    if (g_callbacks.on_backdrop_state) {
        g_callbacks.on_backdrop_state(g_user_data, surface_id, slot->is_focused, low_power, use_solid);
    }
}

int burin_macos_create_surface_window(uint32_t surface_id, const BurinDesktopSurfaceConfig *cfg) {
    if (!cfg || surface_id == 0) return -1;
    uint32_t w = cfg->width ? cfg->width : 960U;
    uint32_t h = cfg->height ? cfg->height : 540U;
    if (w > BURIN_MACOS_MAX_FB_DIM || h > BURIN_MACOS_MAX_FB_DIM) return -1;
    if (![NSThread isMainThread]) return -4;
    (void)[NSApplication sharedApplication];

    NSRect frame = NSMakeRect(0, 0, (CGFloat)w, (CGFloat)h);
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return -2;
    BurinMetalView *view = [[BurinMetalView alloc] initWithFrame:frame device:dev surfaceId:surface_id];
    if (!view) return -2;

    MacSurfaceSlot *slot = alloc_surface_slot(surface_id);
    if (!slot) return -2;
    slot->cfg = *cfg;
    slot->is_focused = 1;

    NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable;
    BOOL isPanelRole = (cfg->role == BURIN_SURFACE_ROLE_HUD_PANEL ||
                        cfg->role == BURIN_SURFACE_ROLE_POPOVER_FLYOUT ||
                        cfg->role == BURIN_SURFACE_ROLE_STATUS_MENU_POPUP);
    NSWindow *win = nil;
    if (isPanelRole) {
        NSPanel *panel = [[NSPanel alloc] initWithContentRect:frame
                                                    styleMask:(mask | NSWindowStyleMaskUtilityWindow)
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        panel.floatingPanel = YES;
        panel.becomesKeyOnlyIfNeeded = NO;
        win = panel;
    } else {
        win = [[NSWindow alloc] initWithContentRect:frame
                                          styleMask:mask
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
    }
    win.releasedWhenClosed = NO;
    win.acceptsMouseMovedEvents = YES;
    win.title = safe_nsstring_utf8(cfg->title_utf8, @"Burin Metal Host");

    NSVisualEffectView *fx = [[NSVisualEffectView alloc] initWithFrame:frame];
    fx.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    fx.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    fx.material = isPanelRole ? NSVisualEffectMaterialHUDWindow : NSVisualEffectMaterialUnderWindowBackground;
    fx.state = NSVisualEffectStateActive;

    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [fx addSubview:view];
    win.contentView = fx;

    BurinWindowDelegate *del = [[BurinWindowDelegate alloc] initWithSurfaceId:surface_id];
    win.delegate = del;

    slot->window = win;
    slot->effect_view = fx;
    slot->metal_view = view;
    slot->delegate = del;
    slot->is_focused = [win isKeyWindow] ? 1 : 0;

    burin_macos_apply_vibrancy_backdrop(
        surface_id,
        cfg->backdrop_material,
        cfg->dark_mode,
        cfg->solid_tint_abgr,
        0
    );
    return 0;
}

int burin_macos_show_surface_window(uint32_t surface_id, int show) {
    if (![NSThread isMainThread]) return -4;
    MacSurfaceSlot *slot = find_surface_slot(surface_id);
    if (!slot || !slot->window) return -1;
    if (show) {
        [slot->window makeKeyAndOrderFront:nil];
    } else {
        [slot->window orderOut:nil];
    }
    return 0;
}

int burin_macos_destroy_surface_window(uint32_t surface_id) {
    if (![NSThread isMainThread]) return -4;
    MacSurfaceSlot *slot = find_surface_slot(surface_id);
    if (!slot) return -1;
    clear_surface_slot(slot, 1);
    stop_app_if_no_surfaces_alive();
    return 0;
}

void *burin_macos_get_surface_nswindow(uint32_t surface_id) {
    MacSurfaceSlot *slot = find_surface_slot(surface_id);
    return (slot && slot->window) ? (__bridge void *)slot->window : NULL;
}

int burin_macos_status_item_init(const char *title_or_symbol_utf8, const char *tooltip_utf8) {
    if (![NSThread isMainThread]) return -4;
    if (g_status_item) {
        [[NSStatusBar systemStatusBar] removeStatusItem:g_status_item];
        g_status_item = nil;
        g_status_menu = nil;
    }
    g_status_item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    if (!g_status_item) return -1;
    if (title_or_symbol_utf8 && g_status_item.button) {
        g_status_item.button.title = safe_nsstring_utf8(title_or_symbol_utf8, @"Burin");
    }
    if (tooltip_utf8 && g_status_item.button) {
        g_status_item.button.toolTip = safe_nsstring_utf8(tooltip_utf8, @"");
    }
    return 0;
}

int burin_macos_status_item_set_menu(const BurinStatusMenuItem *items, size_t item_count) {
    if (item_count > 0 && !items) return -2;
    if (![NSThread isMainThread]) return -4;
    if (!g_status_item) return -1;
    if (item_count > BURIN_DESKTOP_MAX_STATUS_ITEMS) item_count = BURIN_DESKTOP_MAX_STATUS_ITEMS;
    g_status_menu = [[NSMenu alloc] initWithTitle:@"Burin"];
    g_status_menu.autoenablesItems = NO;
    for (size_t i = 0; i < item_count; ++i) {
        if (items[i].is_separator) {
            [g_status_menu addItem:[NSMenuItem separatorItem]];
            continue;
        }
        NSString *lbl = safe_nsstring_utf8(items[i].label_utf8, @"Item");
        NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:lbl
                                                    action:@selector(onMenuAction:)
                                             keyEquivalent:@""];
        mi.target = [BurinStatusTarget shared];
        mi.tag = (NSInteger)items[i].id;
        mi.enabled = items[i].enabled ? YES : NO;
        mi.state = items[i].checked ? NSControlStateValueOn : NSControlStateValueOff;
        [g_status_menu addItem:mi];
    }
    g_status_item.menu = g_status_menu;
    return 0;
}

void burin_macos_status_item_destroy(void) {
    if (![NSThread isMainThread]) return;
    if (g_status_item) {
        [[NSStatusBar systemStatusBar] removeStatusItem:g_status_item];
        g_status_item = nil;
        g_status_menu = nil;
    }
}

int burin_macos_register_hotkey(int32_t id, uint32_t modifiers, uint32_t key_code) {
    if (![NSThread isMainThread]) return -4;
    for (size_t i = 0; i < 16; ++i) {
        if (g_hotkeys[i].active && g_hotkeys[i].id == id) {
            g_hotkeys[i].modifiers = modifiers;
            g_hotkeys[i].key_code = key_code;
            ensure_hotkey_monitors_installed();
            return 0;
        }
    }
    for (size_t i = 0; i < 16; ++i) {
        if (!g_hotkeys[i].active) {
            g_hotkeys[i].active = 1;
            g_hotkeys[i].id = id;
            g_hotkeys[i].modifiers = modifiers;
            g_hotkeys[i].key_code = key_code;
            ensure_hotkey_monitors_installed();
            return 0;
        }
    }
    return -1;
}

int burin_macos_unregister_hotkey(int32_t id) {
    if (![NSThread isMainThread]) return -4;
    int found = 0;
    for (size_t i = 0; i < 16; ++i) {
        if (g_hotkeys[i].active && g_hotkeys[i].id == id) {
            g_hotkeys[i].active = 0;
            found = 1;
        }
    }
    return found ? 0 : -1;
}

int burin_macos_set_clipboard_utf8(const uint8_t *utf8, size_t utf8_len) {
    if (!utf8 && utf8_len > 0) return -1;
    NSString *str = @"";
    if (utf8_len > 0) {
        str = [[NSString alloc] initWithBytes:utf8 length:utf8_len encoding:NSUTF8StringEncoding];
        if (!str) return -2;
    }
    if (![NSThread isMainThread]) return -4;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    return [pb setString:str forType:NSPasteboardTypeString] ? 0 : -3;
}

size_t burin_macos_get_clipboard_utf8(uint8_t *out_utf8, size_t out_cap) {
    if (!out_utf8 || out_cap == 0) return 0;
    if (![NSThread isMainThread]) return 0;
    NSString *str = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
    if (!str) return 0;
    NSData *data = [str dataUsingEncoding:NSUTF8StringEncoding];
    if (!data || data.length == 0) return 0;
    size_t len = utf8_safe_prefix_len((const uint8_t *)data.bytes, data.length, out_cap);
    if (len > 0) memcpy(out_utf8, data.bytes, len);
    return len;
}

void burin_macos_set_ime_caret(uint32_t surface_id, float x, float y, float height) {
    MacSurfaceSlot *slot = find_surface_slot(surface_id);
    if (!slot) return;
    slot->ime_caret_rect[0] = x;
    slot->ime_caret_rect[1] = y;
    slot->ime_caret_rect[2] = height;
}

const uint8_t *burin_macos_get_ime_composition_utf8(size_t *out_len) {
    if (out_len) *out_len = g_ime_preedit_len;
    return g_ime_preedit;
}

int burin_macos_load_system_fonts(BurinAtlasHandle *atlas) {
    if (!atlas) return -1;
    NSArray<NSString *> *candidates = @[
        @"/System/Library/Fonts/SFNS.ttf",
        @"/System/Library/Fonts/Supplemental/Arial.ttf",
        @"/System/Library/Fonts/Helvetica.ttc"
    ];
    int loaded = 0;
    for (NSString *path in candidates) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data && data.length > 0 && data.length <= UINT32_MAX) {
            if (burin_atlas_load_ttf_slice(atlas, BURIN_FONT_REGULAR, (const uint8_t *)data.bytes, (uint32_t)data.length) == 0) {
                loaded++;
                break;
            }
        }
    }
    return loaded > 0 ? 0 : -2;
}

int burin_macos_host_run(
    const BurinDesktopSurfaceConfig *cfg,
    const BurinDesktopHostCallbacks *cb
) {
    @autoreleasepool {
        if (![NSThread isMainThread]) return -4;
        if (g_host_running) return -5;
        g_host_running = 1;
        if (cb) {
            g_callbacks = *cb;
        } else {
            memset(&g_callbacks, 0, sizeof(g_callbacks));
        }
        g_user_data = cfg ? cfg->user_data : NULL;

        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        BurinDesktopSurfaceConfig default_cfg;
        memset(&default_cfg, 0, sizeof(default_cfg));
        default_cfg.title_utf8 = "Burin Metal Host";
        default_cfg.width = 960;
        default_cfg.height = 540;
        default_cfg.backdrop_material = BURIN_MATERIAL_MACOS_VIBRANCY_HUD;
        default_cfg.dark_mode = 1;

        const BurinDesktopSurfaceConfig *active_cfg = cfg ? cfg : &default_cfg;
        if (burin_macos_create_surface_window(1, active_cfg) != 0) {
            memset(&g_callbacks, 0, sizeof(g_callbacks));
            g_user_data = NULL;
            g_host_running = 0;
            return -1;
        }
        ensure_hotkey_monitors_installed();

        if (@available(macOS 12.0, *)) {
            if (!g_power_observer) {
                g_power_observer = [[NSNotificationCenter defaultCenter]
                    addObserverForName:NSProcessInfoPowerStateDidChangeNotification
                                object:nil
                                 queue:[NSOperationQueue mainQueue]
                            usingBlock:^(NSNotification *note) {
                                (void)note;
                                refresh_all_surface_backdrops();
                            }];
            }
        }

        MacSurfaceSlot *slot = find_surface_slot(1);
        if (slot && slot->window) {
            [slot->window center];
            [slot->window makeKeyAndOrderFront:nil];
        }
        [app activateIgnoringOtherApps:YES];
        [app run];

        if (g_power_observer) {
            [[NSNotificationCenter defaultCenter] removeObserver:g_power_observer];
            g_power_observer = nil;
        }
        if (g_local_key_monitor) {
            [NSEvent removeMonitor:g_local_key_monitor];
            g_local_key_monitor = nil;
        }
        if (g_global_key_monitor) {
            [NSEvent removeMonitor:g_global_key_monitor];
            g_global_key_monitor = nil;
        }
        memset(&g_callbacks, 0, sizeof(g_callbacks));
        g_user_data = NULL;
        g_host_running = 0;
    }
    return 0;
}

#ifndef BURIN_MACOS_HOST_NO_MAIN
int main(void) {
    return burin_macos_host_run(NULL, NULL);
}
#endif
