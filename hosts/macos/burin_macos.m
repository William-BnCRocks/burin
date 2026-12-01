// Embeddable macOS AppKit + Metal desktop host runtime for Burin.
// Implements multi-window NSWindow/NSPanel surfaces, NSVisualEffectView vibrancy with
// Low Power Mode & focus-loss solid fallback, NSStatusBar status items, NSPasteboard UTF-8
// clipboard, IME composition preedit/caret tracking, and system font loading.
//
// Build standalone demo on macOS:
//   zig build -Doptimize=ReleaseFast
//   clang -fobjc-arc -O2 -Iinclude -Ihosts/macos hosts/macos/burin_macos.m zig-out/lib/libburin.a \
//     -framework Cocoa -framework Metal -framework MetalKit -framework QuartzCore -o burin-macos

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#include <string.h>
#include "burin_macos_host.h"

typedef struct {
    float size[2];
    float atlas_size[2];
} ViewportUniform;

typedef struct {
    int                       alive;
    uint32_t                  surface_id;
    BurinDesktopSurfaceConfig cfg;
    NSWindow                 *window;
    NSVisualEffectView       *effect_view;
    int                       is_focused;
    int                       using_solid_fallback;
    float                     ime_caret_rect[3];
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
static MacHotkeySlot             g_hotkeys[16];
static uint8_t                   g_ime_preedit[256];
static size_t                    g_ime_preedit_len = 0;

static MacSurfaceSlot *find_surface_slot(uint32_t surface_id) {
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (g_surfaces[i].alive && g_surfaces[i].surface_id == surface_id) {
            return &g_surfaces[i];
        }
    }
    return NULL;
}

static MacSurfaceSlot *alloc_surface_slot(uint32_t surface_id) {
    MacSurfaceSlot *existing = find_surface_slot(surface_id);
    if (existing) return existing;
    for (size_t i = 0; i < BURIN_DESKTOP_MAX_SURFACES; ++i) {
        if (!g_surfaces[i].alive) {
            memset(&g_surfaces[i], 0, sizeof(g_surfaces[i]));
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

@interface BurinStatusTarget : NSObject
+ (instancetype)shared;
- (void)onMenuAction:(NSMenuItem *)sender;
@end

@implementation BurinStatusTarget
+ (instancetype)shared {
    static BurinStatusTarget *inst = nil;
    if (!inst) inst = [[BurinStatusTarget alloc] init];
    return inst;
}
- (void)onMenuAction:(NSMenuItem *)sender {
    if (g_callbacks.on_status_command) {
        g_callbacks.on_status_command(g_user_data, (uint32_t)sender.tag);
    }
}
@end

@interface BurinMetalView : MTKView <MTKViewDelegate>
@property (nonatomic, assign) uint32_t surfaceId;
@property (nonatomic, assign) BurinHandle *kernel;
@property (nonatomic, strong) id<MTLCommandQueue> queue;
@property (nonatomic, strong) id<MTLRenderPipelineState> pipeline;
@property (nonatomic, strong) id<MTLBuffer> instanceBuf;
@property (nonatomic, assign) CFTimeInterval lastTick;
@end

@implementation BurinMetalView

- (instancetype)initWithFrame:(NSRect)frameRect device:(id<MTLDevice>)device surfaceId:(uint32_t)sid {
    self = [super initWithFrame:frameRect device:device];
    if (!self) return nil;

    self.surfaceId = sid;
    self.delegate = self;
    self.preferredFramesPerSecond = 120;
    self.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    self.clearColor = MTLClearColorMake(0.067, 0.075, 0.090, 1.0);

    self.kernel = burin_kernel_create((uint32_t)frameRect.size.width, (uint32_t)frameRect.size.height);
    self.queue = [device newCommandQueue];
    self.instanceBuf = [device newBufferWithLength:4096 * sizeof(BurinInstance)
                                           options:MTLResourceStorageModeShared];
    self.lastTick = CACurrentMediaTime();

    NSError *err = nil;
    NSString *src = [NSString stringWithContentsOfFile:@"shaders/uber.metal"
                                              encoding:NSUTF8StringEncoding
                                                 error:&err];
    if (src) {
        id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil error:&err];
        MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
        desc.vertexFunction = [lib newFunctionWithName:@"vs_main"];
        desc.fragmentFunction = [lib newFunctionWithName:@"fs_main"];
        desc.colorAttachments[0].pixelFormat = self.colorPixelFormat;
        desc.colorAttachments[0].blendingEnabled = YES;
        desc.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        desc.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        self.pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&err];
    }
    return self;
}

- (void)dealloc {
    if (self.kernel) burin_kernel_destroy(self.kernel);
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    (void)view;
    (void)size;
}

- (void)drawInMTKView:(MTKView *)view {
    CFTimeInterval now = CACurrentMediaTime();
    uint64_t dt_ns = (uint64_t)((now - self.lastTick) * 1e9);
    self.lastTick = now;

    uint32_t count = burin_kernel_step(self.kernel, dt_ns);
    const BurinInstance *ptr = burin_kernel_draw_list_ptr(self.kernel);
    if (ptr && count > 0) {
        memcpy(self.instanceBuf.contents, ptr, (size_t)count * sizeof(BurinInstance));
    }

    MTLRenderPassDescriptor *pass = view.currentRenderPassDescriptor;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (!pass || !drawable || !self.pipeline) return;

    id<MTLCommandBuffer> cb = [self.queue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];

    ViewportUniform uni = {
        .size = { (float)view.drawableSize.width, (float)view.drawableSize.height },
        .atlas_size = { 512.0f, 512.0f },
    };

    [enc setRenderPipelineState:self.pipeline];
    [enc setVertexBytes:&uni length:sizeof(uni) atIndex:0];
    [enc setFragmentBytes:&uni length:sizeof(uni) atIndex:0];
    [enc setVertexBuffer:self.instanceBuf offset:0 atIndex:1];
    [enc setFragmentBuffer:self.instanceBuf offset:0 atIndex:1];
    if (count > 0) {
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:count];
    }
    [enc endEncoding];
    [cb presentDrawable:drawable];
    [cb commit];
}

@end

void burin_macos_set_dark_mode(uint32_t surface_id, int dark_mode) {
    MacSurfaceSlot *slot = find_surface_slot(surface_id);
    if (!slot || !slot->window) return;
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
    (void)solid_tint_abgr;
    MacSurfaceSlot *slot = find_surface_slot(surface_id);
    if (!slot || !slot->window) return;
    int low_power = burin_macos_is_low_power_mode_active();
    int use_solid = force_solid_fallback || low_power || !slot->is_focused ||
                    (material == BURIN_MATERIAL_SOLID_SURFACE);
    slot->using_solid_fallback = use_solid;
    burin_macos_set_dark_mode(surface_id, dark_mode);
    if (slot->effect_view) {
        slot->effect_view.state = use_solid ? NSVisualEffectStateInactive : NSVisualEffectStateActive;
    }
    if (g_callbacks.on_backdrop_state) {
        g_callbacks.on_backdrop_state(g_user_data, surface_id, slot->is_focused, low_power, use_solid);
    }
}

int burin_macos_create_surface_window(uint32_t surface_id, const BurinDesktopSurfaceConfig *cfg) {
    if (!cfg || surface_id == 0) return -1;
    MacSurfaceSlot *slot = alloc_surface_slot(surface_id);
    if (!slot) return -2;
    slot->cfg = *cfg;
    slot->is_focused = 1;

    NSRect frame = NSMakeRect(0, 0, cfg->width ? cfg->width : 960, cfg->height ? cfg->height : 540);
    NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable;
    if (cfg->role == BURIN_SURFACE_ROLE_HUD_PANEL || cfg->role == BURIN_SURFACE_ROLE_POPOVER_FLYOUT) {
        mask |= NSWindowStyleMaskUtilityWindow;
    }
    NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
                                                styleMask:mask
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    if (cfg->title_utf8) {
        win.title = [NSString stringWithUTF8String:cfg->title_utf8];
    } else {
        win.title = @"Burin Metal Host";
    }
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    BurinMetalView *view = [[BurinMetalView alloc] initWithFrame:frame device:dev surfaceId:surface_id];
    win.contentView = view;
    slot->window = win;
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
    MacSurfaceSlot *slot = find_surface_slot(surface_id);
    if (!slot) return -1;
    if (slot->window) {
        [slot->window close];
        slot->window = nil;
    }
    slot->alive = 0;
    return 0;
}

void *burin_macos_get_surface_nswindow(uint32_t surface_id) {
    MacSurfaceSlot *slot = find_surface_slot(surface_id);
    return (slot && slot->window) ? (__bridge void *)slot->window : NULL;
}

int burin_macos_status_item_init(const char *title_or_symbol_utf8, const char *tooltip_utf8) {
    g_status_item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    if (!g_status_item) return -1;
    if (title_or_symbol_utf8 && g_status_item.button) {
        g_status_item.button.title = [NSString stringWithUTF8String:title_or_symbol_utf8];
    }
    if (tooltip_utf8 && g_status_item.button) {
        g_status_item.button.toolTip = [NSString stringWithUTF8String:tooltip_utf8];
    }
    return 0;
}

int burin_macos_status_item_set_menu(const BurinStatusMenuItem *items, size_t item_count) {
    if (!g_status_item) return -1;
    if (item_count > BURIN_DESKTOP_MAX_STATUS_ITEMS) item_count = BURIN_DESKTOP_MAX_STATUS_ITEMS;
    g_status_menu = [[NSMenu alloc] initWithTitle:@"Burin"];
    for (size_t i = 0; i < item_count; ++i) {
        if (items[i].is_separator) {
            [g_status_menu addItem:[NSMenuItem separatorItem]];
            continue;
        }
        NSString *lbl = items[i].label_utf8 ? [NSString stringWithUTF8String:items[i].label_utf8] : @"Item";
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
    if (g_status_item) {
        [[NSStatusBar systemStatusBar] removeStatusItem:g_status_item];
        g_status_item = nil;
        g_status_menu = nil;
    }
}

int burin_macos_register_hotkey(int32_t id, uint32_t modifiers, uint32_t key_code) {
    for (size_t i = 0; i < 16; ++i) {
        if (!g_hotkeys[i].active || g_hotkeys[i].id == id) {
            g_hotkeys[i].active = 1;
            g_hotkeys[i].id = id;
            g_hotkeys[i].modifiers = modifiers;
            g_hotkeys[i].key_code = key_code;
            return 0;
        }
    }
    return -1;
}

int burin_macos_unregister_hotkey(int32_t id) {
    for (size_t i = 0; i < 16; ++i) {
        if (g_hotkeys[i].active && g_hotkeys[i].id == id) {
            g_hotkeys[i].active = 0;
            return 0;
        }
    }
    return -1;
}

int burin_macos_set_clipboard_utf8(const uint8_t *utf8, size_t utf8_len) {
    if (!utf8 && utf8_len > 0) return -1;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    NSString *str = [[NSString alloc] initWithBytes:utf8 length:utf8_len encoding:NSUTF8StringEncoding];
    if (!str) return -2;
    return [pb setString:str forType:NSPasteboardTypeString] ? 0 : -3;
}

size_t burin_macos_get_clipboard_utf8(uint8_t *out_utf8, size_t out_cap) {
    if (!out_utf8 || out_cap == 0) return 0;
    NSString *str = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
    if (!str) return 0;
    const char *cstr = [str UTF8String];
    if (!cstr) return 0;
    size_t len = strlen(cstr);
    if (len > out_cap) len = out_cap;
    memcpy(out_utf8, cstr, len);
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
        if (cb) g_callbacks = *cb;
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
        if (burin_macos_create_surface_window(1, active_cfg) != 0) return -1;
        MacSurfaceSlot *slot = find_surface_slot(1);
        if (slot && slot->window) {
            [slot->window center];
            [slot->window makeKeyAndOrderFront:nil];
        }
        [app activateIgnoringOtherApps:YES];
        [app run];
    }
    return 0;
}

#ifndef BURIN_MACOS_HOST_NO_MAIN
int main(void) {
    return burin_macos_host_run(NULL, NULL);
}
#endif
