// Build with the simulator libburin.a and run with simctl spawn.
// MetalKit may call the delegate before publishing the new drawable size.
#import <MetalKit/MetalKit.h>
#include "burin_ios_host.h"

@interface BurinIOSMetalView : MTKView <MTKViewDelegate>
- (BurinIOSSession *)session;
- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size;
@end

@interface ResizeProbe : BurinIOSMetalView
@property(nonatomic) unsigned depth;
@property(nonatomic) unsigned calls;
@end

@implementation ResizeProbe
- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    if (++_depth > 2) {
        fprintf(stderr, "recursive drawable resize\n");
        exit(2);
    }
    ++_calls;
    [super mtkView:view drawableSizeWillChange:size];
    --_depth;
}
@end

int main(void) {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) return 1;
        ResizeProbe *view = [[ResizeProbe alloc] initWithFrame:CGRectMake(0, 0, 160, 96) device:device];
        view.paused = YES;
        view.autoResizeDrawable = NO;
        for (unsigned i = 0; i < 8; ++i) {
            unsigned scale = 1 + (i % 2);
            view.contentScaleFactor = scale;
            CGSize size = CGSizeMake(160 * scale, 96 * scale);
            view.drawableSize = size;
            const BurinMobileRuntime *rt = burin_ios_session_runtime_state(view.session);
            if (!rt || rt->width != 160 || rt->height != 96 || rt->scale_factor != scale ||
                !CGSizeEqualToSize(view.drawableSize, size)) return 3;
        }
        if (view.calls < 7) return 4;
        puts("MetalKit repeated scale changes passed");
        return 0;
    }
}
