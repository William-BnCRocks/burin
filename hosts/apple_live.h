// Offscreen Apple renderer for the live market and transit trials.
// One instance on the main thread. Reuse across frames of a single size.
#import <Foundation/Foundation.h>
#import "burin_instance.h"

typedef NS_ENUM(unsigned, AppleLiveTier) {
    AppleLiveNative,
    AppleLiveHybrid,
    AppleLiveMetal,
};

@interface AppleLiveSurface : NSObject
- (instancetype)initWithWidth:(unsigned)width height:(unsigned)height shader:(NSString *)shader;
- (uint64_t)draw:(const BurinInstance *)items count:(unsigned)count tier:(AppleLiveTier)tier
          label:(const char *)label metric:(const char *)metric;
- (uint32_t)sample;
@end
