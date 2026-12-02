// Thin macOS AppKit + Metal host shell for Burin.
// Links against `zig-out/lib/libburin.a` and compiles `shaders/uber.metal`.
// Build on macOS:
//   zig build -Doptimize=ReleaseFast
//   clang -fobjc-arc -O2 -Iinclude hosts/macos/burin_macos.m zig-out/lib/libburin.a \
//     -framework Cocoa -framework Metal -framework MetalKit -framework QuartzCore -o burin-macos

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#include "burin.h"

typedef struct {
    float size[2];
    float atlas_size[2];
} ViewportUniform;

@interface BurinMetalView : MTKView <MTKViewDelegate>
@property (nonatomic, assign) BurinHandle *kernel;
@property (nonatomic, strong) id<MTLCommandQueue> queue;
@property (nonatomic, strong) id<MTLRenderPipelineState> pipeline;
@property (nonatomic, strong) id<MTLBuffer> instanceBuf;
@property (nonatomic, strong) id<MTLBuffer> emptyCurveBuf;
@property (nonatomic, strong) id<MTLBuffer> emptyBandBuf;
@property (nonatomic, strong) id<MTLTexture> emptyGlyphTex;
@property (nonatomic, strong) id<MTLTexture> emptyImageTex;
@property (nonatomic, strong) id<MTLSamplerState> linearSampler;
@property (nonatomic, assign) CFTimeInterval lastTick;
@end

@implementation BurinMetalView

- (instancetype)initWithFrame:(NSRect)frameRect device:(id<MTLDevice>)device {
    self = [super initWithFrame:frameRect device:device];
    if (!self) return nil;

    self.delegate = self;
    self.preferredFramesPerSecond = 120;
    self.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    self.clearColor = MTLClearColorMake(0.067, 0.075, 0.090, 1.0);

    self.kernel = burin_kernel_create((uint32_t)frameRect.size.width, (uint32_t)frameRect.size.height);
    self.queue = [device newCommandQueue];
    self.instanceBuf = [device newBufferWithLength:4096 * sizeof(BurinInstance)
                                           options:MTLResourceStorageModeShared];
    self.emptyCurveBuf = [device newBufferWithLength:64
                                             options:MTLResourceStorageModeShared];
    self.emptyBandBuf = [device newBufferWithLength:256
                                            options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *glyphDesc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                           width:1
                                                          height:1
                                                       mipmapped:NO];
    self.emptyGlyphTex = [device newTextureWithDescriptor:glyphDesc];
    MTLTextureDescriptor *imgDesc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                           width:1
                                                          height:1
                                                       mipmapped:NO];
    self.emptyImageTex = [device newTextureWithDescriptor:imgDesc];
    MTLSamplerDescriptor *sampDesc = [MTLSamplerDescriptor new];
    sampDesc.minFilter = MTLSamplerMinMagFilterLinear;
    sampDesc.magFilter = MTLSamplerMinMagFilterLinear;
    self.linearSampler = [device newSamplerStateWithDescriptor:sampDesc];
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
    [enc setFragmentBuffer:self.emptyCurveBuf offset:0 atIndex:2];
    [enc setFragmentBuffer:self.emptyBandBuf offset:0 atIndex:3];
    [enc setFragmentTexture:self.emptyGlyphTex atIndex:0];
    [enc setFragmentTexture:self.emptyImageTex atIndex:1];
    [enc setFragmentSamplerState:self.linearSampler atIndex:0];
    if (count > 0) {
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:count];
    }
    [enc endEncoding];
    [cb presentDrawable:drawable];
    [cb commit];
}

@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];

        NSRect frame = NSMakeRect(0, 0, 960, 540);
        NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
                                                    styleMask:(NSWindowStyleMaskTitled |
                                                               NSWindowStyleMaskClosable |
                                                               NSWindowStyleMaskResizable)
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        win.title = @"Burin Metal Host";
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        BurinMetalView *view = [[BurinMetalView alloc] initWithFrame:frame device:dev];
        win.contentView = view;
        [win center];
        [win makeKeyAndOrderFront:nil];
        [app activateIgnoringOtherApps:YES];
        [app run];
    }
    return 0;
}
