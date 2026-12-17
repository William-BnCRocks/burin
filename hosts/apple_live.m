#import "apple_live.h"
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
typedef UILabel LiveLabel;
typedef UIView LiveView;
#else
#import <AppKit/AppKit.h>
typedef NSTextField LiveLabel;
typedef NSView LiveView;
#endif

static void require(BOOL ok, NSString *message) {
    if (!ok) {
        fprintf(stderr, "apple live: %s\n", message.UTF8String);
        exit(EXIT_FAILURE);
    }
}

static LiveLabel *makeLabel(CGRect frame) {
#if TARGET_OS_IOS
    UILabel *label = [[UILabel alloc] initWithFrame:frame];
    label.textColor = UIColor.whiteColor;
    label.font = [UIFont monospacedDigitSystemFontOfSize:frame.size.height * .42 weight:UIFontWeightMedium];
#else
    NSTextField *label = [NSTextField labelWithString:@""];
    label.frame = frame;
    label.textColor = NSColor.whiteColor;
    label.font = [NSFont monospacedDigitSystemFontOfSize:frame.size.height * .42 weight:NSFontWeightMedium];
#endif
    return label;
}

// Draw the exact rect/segment vocabulary of web_workloads.zig. Do not silently
// omit unsupported records when the workload evolves.
static void drawCanvas(CGContextRef c, const BurinInstance *items, unsigned count) {
    CGContextSetLineCap(c, kCGLineCapRound);
    for (unsigned i = 0; i < count; ++i) {
        const BurinInstance *item = &items[i];
        const float *r = item->rect, *color = item->fill_rgba;
        if (item->kind == BURIN_INSTANCE_KIND_SEGMENT) {
            CGContextSetRGBStrokeColor(c, color[0], color[1], color[2], color[3]);
            CGContextSetLineWidth(c, item->border_width);
            CGContextMoveToPoint(c, r[0], r[1]);
            CGContextAddLineToPoint(c, r[2], r[3]);
            CGContextStrokePath(c);
        } else {
            require(item->kind == BURIN_INSTANCE_KIND_RECT, @"unexpected drawing primitive");
            CGRect box = CGRectMake(r[0], r[1], r[2], r[3]);
            CGContextSetRGBFillColor(c, color[0], color[1], color[2], color[3]);
            CGFloat radius = MIN(item->radii[0], MIN(r[2], r[3]) * .5);
            if (radius <= 0) {
                CGContextFillRect(c, box);
            } else {
                CGPathRef path = CGPathCreateWithRoundedRect(box, radius, radius, NULL);
                CGContextAddPath(c, path);
                CGContextFillPath(c);
                CGPathRelease(path);
            }
        }
    }
}

@implementation AppleLiveSurface {
    unsigned _width, _height;
    NSUInteger _stride;
    LiveView *_panel;
    LiveLabel *_label, *_metric;
    CGContextRef _bitmap;
    id<MTLCommandQueue> _queue;
    id<MTLRenderPipelineState> _pipeline;
    id<MTLBuffer> _pixels, _instances, _empty;
    id<MTLTexture> _target, _glyph, _image;
    id<MTLSamplerState> _sampler;
}

- (instancetype)initWithWidth:(unsigned)width height:(unsigned)height shader:(NSString *)shader {
    if (!(self = [super init])) return nil;
    _width = width;
    _height = height;
    const CGFloat h = height / 14.0;
    _panel = [[LiveView alloc] initWithFrame:CGRectMake(0, 0, width, h)];
    _label = makeLabel(CGRectMake(h * .25, h * .15, width * .40, h * .70));
    _metric = makeLabel(CGRectMake(width * .43, h * .15, width * .55, h * .70));
    [_panel addSubview:_label];
    [_panel addSubview:_metric];
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    require(device != nil, @"Metal unavailable");
    _queue = [device newCommandQueue];
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:shader options:nil error:&error];
    require(library != nil, error.localizedDescription);
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [library newFunctionWithName:@"vs_main"];
    desc.fragmentFunction = [library newFunctionWithName:@"fs_main"];
    MTLRenderPipelineColorAttachmentDescriptor *color = desc.colorAttachments[0];
    color.pixelFormat = MTLPixelFormatBGRA8Unorm;
    color.blendingEnabled = YES;
    color.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    color.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    color.sourceAlphaBlendFactor = MTLBlendFactorOne;
    color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    _pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    require(_pipeline != nil, error.localizedDescription);

    _instances = [device newBufferWithLength:4096 * sizeof(BurinInstance) options:MTLResourceStorageModeShared];
    _empty = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
    _sampler = [device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    _glyph = [device newTextureWithDescriptor:[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
        MTLPixelFormatR8Unorm width:1 height:1 mipmapped:NO]];
    _image = [device newTextureWithDescriptor:[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
        MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO]];
    // Unified memory lets the native text overlay use the same backing as the GPU.
    NSUInteger alignment = [device minimumLinearTextureAlignmentForPixelFormat:color.pixelFormat];
    _stride = ((width * 4 + alignment - 1) / alignment) * alignment;
    _pixels = [device newBufferWithLength:_stride * height options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *surface = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:color.pixelFormat
        width:width height:height mipmapped:NO];
    surface.storageMode = MTLStorageModeShared;
    surface.usage = MTLTextureUsageRenderTarget;
#if TARGET_OS_SIMULATOR
    // The simulator forbids shared linear textures. Include the readback
    // blit in its timing, including when checking the GPU-only tier.
    surface.storageMode = MTLStorageModePrivate;
    _target = [device newTextureWithDescriptor:surface];
#else
    _target = [_pixels newTextureWithDescriptor:surface offset:0 bytesPerRow:_stride];
#endif
    require(_target && _queue && _instances && _empty && _sampler && _glyph && _image, @"Metal resources");
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    _bitmap = CGBitmapContextCreate(_pixels.contents, width, height, 8, _stride, space,
        kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGColorSpaceRelease(space);
    require(_bitmap != NULL, @"bitmap surface");
    CGContextTranslateCTM(_bitmap, 0, height);
    CGContextScaleCTM(_bitmap, 1, -1);
    fprintf(stderr, "offscreen %s %ux%u\n", device.name.UTF8String, width, height);
    return self;
}

- (void)dealloc {
    if (_bitmap) CGContextRelease(_bitmap);
}

- (uint64_t)metal:(const BurinInstance *)items count:(unsigned)count {
    memcpy(_instances.contents, items, count * sizeof(BurinInstance));
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = _target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> command = [_queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [command renderCommandEncoderWithDescriptor:pass];
    float viewport[4] = { _width, _height, 1, 1 };
    [encoder setRenderPipelineState:_pipeline];
    [encoder setVertexBytes:viewport length:sizeof viewport atIndex:0];
    [encoder setVertexBuffer:_instances offset:0 atIndex:1];
    [encoder setFragmentBytes:viewport length:sizeof viewport atIndex:0];
    [encoder setFragmentBuffer:_instances offset:0 atIndex:1];
    [encoder setFragmentBuffer:_empty offset:0 atIndex:2];
    [encoder setFragmentBuffer:_empty offset:0 atIndex:3];
    [encoder setFragmentTexture:_glyph atIndex:0];
    [encoder setFragmentTexture:_image atIndex:1];
    [encoder setFragmentSamplerState:_sampler atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:count];
    [encoder endEncoding];
#if TARGET_OS_SIMULATOR
    id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
    [blit copyFromTexture:_target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
        sourceSize:MTLSizeMake(_width, _height, 1) toBuffer:_pixels destinationOffset:0
        destinationBytesPerRow:_stride destinationBytesPerImage:_stride * _height];
    [blit endEncoding];
#endif
    [command commit];
    [command waitUntilCompleted];
    require(command.status == MTLCommandBufferStatusCompleted, command.error.localizedDescription ?: @"Metal draw");
    return (uint64_t)((command.GPUEndTime - command.GPUStartTime) * 1e9);
}

- (uint64_t)draw:(const BurinInstance *)items count:(unsigned)count tier:(AppleLiveTier)tier
          label:(const char *)label metric:(const char *)metric {
    require(items && count && count <= 4096, @"invalid instance count");
    uint64_t gpu = 0;
    if (tier == AppleLiveNative) drawCanvas(_bitmap, items, count);
    else gpu = [self metal:items count:count];
    if (tier == AppleLiveMetal) return gpu;

    CGContextSaveGState(_bitmap);
    CGContextSetRGBFillColor(_bitmap, .03, .08, .12, .94);
    CGContextFillRect(_bitmap, _panel.bounds);
#if TARGET_OS_IOS
    _label.text = @(label);
    _metric.text = @(metric);
    [_panel layoutIfNeeded];
    // simctl spawn has no UIApplication display cycle. Explicitly draw
    // the real UILabels into our current bitmap at their layout positions.
    UIGraphicsPushContext(_bitmap);
    [_label drawTextInRect:_label.frame];
    [_metric drawTextInRect:_metric.frame];
    UIGraphicsPopContext();
#else
    _label.stringValue = @(label);
    _metric.stringValue = @(metric);
    [_panel layoutSubtreeIfNeeded];
    NSGraphicsContext *graphics = [NSGraphicsContext graphicsContextWithCGContext:_bitmap flipped:YES];
    [_panel displayRectIgnoringOpacity:_panel.bounds inContext:graphics];
#endif
    CGContextRestoreGState(_bitmap);
    CGContextFlush(_bitmap);
    return gpu;
}

- (uint32_t)sample {
    const uint8_t *bytes = _pixels.contents;
    uint32_t hash = 2166136261U;
    for (unsigned y = 0; y < _height; y += (y < _height / 14 ? 4 : 29))
        for (unsigned x = 0; x < _width; x += (y < _height / 14 ? 5 : 31))
            hash = (hash ^ *(const uint32_t *)(bytes + y * _stride + x * 4)) * 16777619U;
    return hash;
}
@end
