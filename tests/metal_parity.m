#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <CommonCrypto/CommonDigest.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../include/burin_instance.h"

enum { Width = 160, Height = 96, GlyphSize = 1024, ImageSize = 512, InstanceCount = 9, MultiplyInstanceCount = 11 };

static void fail(NSString *message) {
    fprintf(stderr, "metal-parity: %s\n", message.UTF8String);
    exit(EXIT_FAILURE);
}

static NSData *readExact(NSString *dir, NSString *name, size_t length) {
    NSString *path = [dir stringByAppendingPathComponent:name];
    FILE *file = fopen(path.fileSystemRepresentation, "rb");
    if (!file) fail([@"cannot open " stringByAppendingString:path]);
    NSMutableData *data = [NSMutableData dataWithLength:length];
    if (!data || fread(data.mutableBytes, 1, length, file) != length || fgetc(file) != EOF || ferror(file))
        fail([@"invalid or unreadable " stringByAppendingString:path]);
    fclose(file);
    return data;
}

static id<MTLTexture> atlas(id<MTLDevice> device, NSData *data, MTLPixelFormat format, NSUInteger size) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
        width:size height:size mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
    if (!texture) fail(@"cannot allocate atlas");
    [texture replaceRegion:MTLRegionMake2D(0, 0, size, size) mipmapLevel:0
                 withBytes:data.bytes bytesPerRow:data.length / size];
    return texture;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        const BOOL multiply = argc == 4 && !strcmp(argv[3], "--multiply");
        if (argc != 3 && !multiply) fail(@"usage: metal_parity FIXTURE_DIR OUTPUT.rgba [--multiply]");
        NSString *dir = [NSString stringWithUTF8String:argv[1]];
        NSString *output = [NSString stringWithUTF8String:argv[2]];
        if (!dir.length || !output.length) fail(@"invalid path");
        const NSUInteger count = multiply ? MultiplyInstanceCount : InstanceCount;

        NSData *params = readExact(dir, @"params.bin", 8 * sizeof(float));
        NSData *records = readExact(dir, @"instances.bin", count * sizeof(BurinInstance));
        NSData *glyph = readExact(dir, @"glyph.r8", GlyphSize * GlyphSize);
        NSData *image = readExact(dir, @"image.rgba", ImageSize * ImageSize * 4);
        NSData *expected = readExact(dir, @"inputs.sha256", CC_SHA256_DIGEST_LENGTH);
        FILE *file = fopen("shaders/uber.metal", "rb");
        if (!file) fail(@"cannot open shaders/uber.metal");
        NSMutableData *shader = [NSMutableData dataWithLength:64 * 1024];
        if (!shader) fail(@"cannot allocate shader buffer");
        size_t length = fread(shader.mutableBytes, 1, shader.length, file);
        if (!length || fgetc(file) != EOF || ferror(file)) fail(@"invalid shaders/uber.metal");
        fclose(file);
        shader.length = length;

        CC_SHA256_CTX hash;
        CC_SHA256_Init(&hash);
        for (NSData *part in @[params, records, glyph, image, shader])
            CC_SHA256_Update(&hash, part.bytes, (CC_LONG)part.length);
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(digest, &hash);
        if (memcmp(digest, expected.bytes, sizeof(digest))) fail(@"fixture or shader checksum mismatch");

        float p[8];
        [params getBytes:p length:sizeof(p)];
        if (p[0] != Width || p[1] != Height || p[2] != GlyphSize || p[3] != GlyphSize)
            fail(@"incompatible viewport");
        for (int i = 4; i < 8; ++i)
            if (!isfinite(p[i]) || p[i] < 0 || p[i] > 1) fail(@"invalid clear color");
        // The target stores premultiplied color, so the clear must be a valid premultiplied value.
        if (p[4] > p[7] || p[5] > p[7] || p[6] > p[7]) fail(@"clear color is not premultiplied");
        // This scene has no curve data. Never allow a band lookup against the empty bindings.
        const BurinInstance *instances = records.bytes;
        BOOL multiplied[MultiplyInstanceCount] = {NO};
        NSUInteger multiplyCount = 0;
        for (NSUInteger i = 0; i < count; ++i) {
            uint32_t kind = instances[i].kind;
            if (kind == BURIN_INSTANCE_KIND_BEZIER_GLYPH || kind == BURIN_INSTANCE_KIND_BACKDROP_BLUR ||
                kind > BURIN_INSTANCE_KIND_SHARD) fail(@"unsupported instance kind");
            multiplied[i] = kind == BURIN_INSTANCE_KIND_IMAGE &&
                            (instances[i].flags & BURIN_INSTANCE_FLAG_BLEND_MULTIPLY) != 0U;
            multiplyCount += multiplied[i] ? 1 : 0;
        }
        if (multiply != (multiplyCount > 0)) fail(@"fixture mode does not match multiply images");

        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) {
            fprintf(stderr, "metal-parity: no Metal device\n");
            return 77;
        }
        printf("renderer=%s\nregistry_id=%llu\nos=%s\n", device.name.UTF8String,
               (unsigned long long)device.registryID,
               NSProcessInfo.processInfo.operatingSystemVersionString.UTF8String);
        NSError *error = nil;
        NSString *source = [[NSString alloc] initWithData:shader encoding:NSUTF8StringEncoding];
        if (!source) fail(@"invalid Metal source encoding");
        id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
        if (!library) fail(error.localizedDescription ?: @"cannot compile shaders/uber.metal");
        MTLRenderPipelineDescriptor *pipeline = [MTLRenderPipelineDescriptor new];
        pipeline.vertexFunction = [library newFunctionWithName:@"vs_main"];
        pipeline.fragmentFunction = [library newFunctionWithName:@"fs_main"];
        if (!pipeline.vertexFunction || !pipeline.fragmentFunction) fail(@"missing shader entry point");
        MTLRenderPipelineColorAttachmentDescriptor *color = pipeline.colorAttachments[0];
        color.pixelFormat = MTLPixelFormatRGBA8Unorm;
        color.blendingEnabled = YES;
        color.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        color.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        color.sourceAlphaBlendFactor = MTLBlendFactorOne;
        color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        id<MTLRenderPipelineState> state = [device newRenderPipelineStateWithDescriptor:pipeline error:&error];
        if (!state) fail(error.localizedDescription ?: @"cannot create render pipeline");
        // Same two passes as hosts/macos: pass 1 RGB = src*dst + dst*(1-as), alpha kept;
        // pass 2 RGB += src*(1-ab), alpha = as + ab*(1-as). The shader emits premultiplied RGB.
        color.sourceRGBBlendFactor = MTLBlendFactorDestinationColor;
        color.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        color.sourceAlphaBlendFactor = MTLBlendFactorZero;
        color.destinationAlphaBlendFactor = MTLBlendFactorOne;
        id<MTLRenderPipelineState> multiplyPass1 = [device newRenderPipelineStateWithDescriptor:pipeline error:&error];
        if (!multiplyPass1) fail(error.localizedDescription ?: @"cannot create multiply pass 1");
        color.sourceRGBBlendFactor = MTLBlendFactorOneMinusDestinationAlpha;
        color.destinationRGBBlendFactor = MTLBlendFactorOne;
        color.sourceAlphaBlendFactor = MTLBlendFactorOne;
        color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        id<MTLRenderPipelineState> multiplyPass2 = [device newRenderPipelineStateWithDescriptor:pipeline error:&error];
        if (!multiplyPass2) fail(error.localizedDescription ?: @"cannot create multiply pass 2");

        id<MTLTexture> glyphs = atlas(device, glyph, MTLPixelFormatR8Unorm, GlyphSize);
        id<MTLTexture> images = atlas(device, image, MTLPixelFormatRGBA8Unorm, ImageSize);
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
        id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:sd];
        id<MTLBuffer> draws = [device newBufferWithBytes:records.bytes length:records.length
                                                options:MTLResourceStorageModeShared];
        id<MTLBuffer> empty = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:color.pixelFormat
            width:Width height:Height mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> target = [device newTextureWithDescriptor:td];
        const NSUInteger row = Width * 4, pitch = (row + 255) & ~(NSUInteger)255;
        id<MTLBuffer> readback = [device newBufferWithLength:pitch * Height options:MTLResourceStorageModeShared];
        if (!sampler || !draws || !empty || !target || !readback) fail(@"cannot allocate Metal resources");

        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(p[4], p[5], p[6], p[7]);
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLCommandBuffer> command = [queue commandBuffer];
        id<MTLRenderCommandEncoder> enc = [command renderCommandEncoderWithDescriptor:pass];
        if (!enc) fail(@"cannot create render encoder");
        [enc setRenderPipelineState:state];
        [enc setVertexBytes:p length:4 * sizeof(float) atIndex:0];
        [enc setVertexBuffer:draws offset:0 atIndex:1];
        [enc setFragmentBytes:p length:4 * sizeof(float) atIndex:0];
        [enc setFragmentBuffer:draws offset:0 atIndex:1];
        [enc setFragmentBuffer:empty offset:0 atIndex:2];
        [enc setFragmentBuffer:empty offset:0 atIndex:3];
        [enc setFragmentTexture:glyphs atIndex:0];
        [enc setFragmentTexture:images atIndex:1];
        [enc setFragmentSamplerState:sampler atIndex:0];
        if (!multiplyCount) {
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:count];
        } else {
            for (NSUInteger start = 0; start < count;) {
                if (multiplied[start]) {
                    [enc setRenderPipelineState:multiplyPass1];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4
                          instanceCount:1 baseInstance:start];
                    [enc setRenderPipelineState:multiplyPass2];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4
                          instanceCount:1 baseInstance:start];
                    [enc setRenderPipelineState:state];
                    start += 1;
                } else {
                    NSUInteger end = start + 1;
                    while (end < count && !multiplied[end]) end += 1;
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4
                          instanceCount:end - start baseInstance:start];
                    start = end;
                }
            }
        }
        [enc endEncoding];

        id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
        if (!blit) fail(@"cannot create readback encoder");
        [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(Width, Height, 1) toBuffer:readback destinationOffset:0
        destinationBytesPerRow:pitch destinationBytesPerImage:pitch * Height];
        [blit endEncoding];
        [command commit];
        [command waitUntilCompleted];
        if (command.status != MTLCommandBufferStatusCompleted)
            fail(command.error.localizedDescription ?: @"Metal command failed");

        NSMutableData *pixels = [NSMutableData dataWithCapacity:row * Height];
        for (NSUInteger y = 0; y < Height; ++y)
            [pixels appendBytes:(const uint8_t *)readback.contents + y * pitch length:row];
        if (![pixels writeToFile:output options:NSDataWritingWithoutOverwriting error:&error])
            fail(error.localizedDescription ?: @"cannot write readback");
        fprintf(stderr, "metal-parity: %s wrote %s\n", device.name.UTF8String, output.fileSystemRepresentation);
    }
    return 0;
}
