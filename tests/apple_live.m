// This probe measures completed offscreen draws, not display refresh or scanout.
#import "apple_live.h"
#import "live.h"
#import <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#else
#import <AppKit/AppKit.h>
#endif
#include <mach/mach_time.h>
#include <pthread.h>
#include <signal.h>
#include <time.h>
#include <unistd.h>

enum { ticks = 256 };

typedef struct {
    uint64_t due, start, updated, stepped, drawn, gpu;
    unsigned generation, calls, count, sample;
    bool offered;
} Measurement;

static uint64_t now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
}

static int trial(AppleLiveSurface *surface, const char *library, unsigned width, unsigned height,
                 unsigned scene, AppleLiveTier tier, unsigned hz, unsigned port) {
    Measurement rows[ticks] = {0};
    mach_timebase_info_data_t clock;
    mach_timebase_info(&clock);
    int status = live_init(library, scene, width, height);
    if (status) {
        fprintf(stderr, "live_init failed %d\n", status);
        return 1;
    }
    int fd = port ? live_connect(port) : -1;
    if (port && fd < 0) {
        perror("live_connect");
        live_close();
        return 2;
    }
    const uint64_t begin = now();
    for (unsigned i = 0; i < ticks; ++i) {
        @autoreleasepool {
            Measurement *r = &rows[i];
            r->due = hz ? begin + i * 1000000000ULL / hz : now();
            uint64_t t = now();
            if (t < r->due) mach_wait_until(mach_absolute_time() + (r->due - t) * clock.denom / clock.numer);
            r->start = now();
            r->offered = port && i % 64 == 32;
            if (r->offered && (status = live_exchange(fd))) {
                fprintf(stderr, "live_exchange failed %d at %u\n", status, i);
                break;
            }
            r->updated = now();
            r->count = live_step(i);
            if (!r->count) {
                status = 3;
                break;
            }
            r->generation = live_generation();
            r->calls = live_calls();
            unsigned expected = 1 + (port ? (i + 32) / 64 : 0);
            if (r->generation != expected || r->calls != i + 1 || !live_label() || !live_metric()) {
                fprintf(stderr, "bad state at tick %u: generation %u (expected %u), calls %u\n",
                        i, r->generation, expected, r->calls);
                status = 4;
                break;
            }
            r->stepped = now();
            r->gpu = [surface draw:live_records() count:r->count tier:tier label:live_label() metric:live_metric()];
            r->drawn = now();
            // Keep sampling out of the service time. Wall and slot times still
            // include this work between frames. Check both sides of every offer.
            if (i == 0 || i == ticks - 1 || i % 64 == 31 || i % 64 == 32) r->sample = [surface sample];
        }
    }
    uint64_t elapsed = now() - begin;
    if (port) close(fd);
    live_close();
    if (status) return status;
    for (unsigned i = 0; i < ticks; ++i) {
        const Measurement *r = &rows[i];
        printf("%u,%u,%u,%u,%u,%u,%u,%u,%u,%u,%u,%u,%llu,%llu,%llu,%llu,%llu,%llu,%llu\n",
               width, height, scene, tier, hz, port != 0, i, r->offered, r->generation, r->calls, r->count, r->sample,
               r->due - begin, r->start - begin, r->updated - begin, r->stepped - begin, r->drawn - begin, r->gpu, elapsed);
    }
    fflush(stdout);
    fprintf(stderr, "%u x %u scene %u tier %u hz %u live %d generation %u calls %u duration %.3f\n",
            width, height, scene, tier, hz, port != 0, rows[ticks-1].generation, rows[ticks-1].calls, elapsed / 1e9);
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 5) {
            fprintf(stderr, "usage: apple_live shader-path wasm-library port pilot|full\n");
            return 1;
        }
        signal(SIGPIPE, SIG_IGN);
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        unsigned port = (unsigned)strtoul(argv[3], NULL, 10);
        BOOL pilot = !strcmp(argv[4], "pilot");
        if (!port || port > UINT16_MAX || (!pilot && strcmp(argv[4], "full"))) return 1;
#if TARGET_OS_IOS
        const char *library = NULL;
        // A simctl command-line process has no UIWindowScene.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        CGRect display = UIScreen.mainScreen.nativeBounds;
#pragma clang diagnostic pop
        unsigned sizes[][2] = {{ (unsigned)CGRectGetHeight(display), (unsigned)CGRectGetWidth(display) }};
        fprintf(stderr, "UIKit simulator, interpreted Wasm (wasm3)\n");
#else
        [NSApplication sharedApplication];
        const char *library = argv[2];
        unsigned sizes[][2] = {{1920, 1080}, {2560, 1440}, {3840, 2160}};
        fprintf(stderr, "AppKit with desktop Wasm\n");
#endif
        NSString *shader = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:NULL];
        if (!shader.length) return 1;
        const unsigned rates[] = {0, 120, 144};
        puts("width,height,scene,tier,hz,live,tick,offer,generation,calls,count,sample,due,start,updated,stepped,drawn,gpu,wall");
        for (size_t i = 0; i < sizeof sizes / sizeof sizes[0]; ++i) {
            @autoreleasepool {
                unsigned width = sizes[i][0], height = sizes[i][1];
                AppleLiveSurface *surface = [[AppleLiveSurface alloc] initWithWidth:width height:height shader:shader];
                if (!surface) return 1;
                // Prove that both native overlays rasterize changing text before
                // benchmarking. The Metal-only canvas must not depend on text.
                const BurinInstance bg = { .rect = {0, 0, width, height}, .fill_rgba = {.3, .2, .1, 1} };
                for (unsigned tier = 0; tier < 3; ++tier) {
                    [surface draw:&bg count:1 tier:tier label:"Alpha" metric:"27"];
                    uint32_t first = [surface sample];
                    [surface draw:&bg count:1 tier:tier label:"Changed label" metric:"9031"];
                    if (([surface sample] == first) != (tier == AppleLiveMetal)) {
                        fprintf(stderr, "text overlay check failed at tier %u\n", tier);
                        return 1;
                    }
                }
                for (unsigned scene = 0; scene < 2; ++scene) {
                    for (unsigned tier = 0; tier < 3; ++tier) {
                        for (unsigned rate = 0; rate < 3; ++rate) {
                            for (unsigned side = 0; side < 2; ++side) {
                                // Alternate ordering to avoid always giving live a warm surface.
                                BOOL live = (side + tier + rate + scene + i) % 2;
                                int status = trial(surface, library, width, height, scene, tier, rates[rate], live ? port : 0);
                                if (status) return 1;
                            }
                            if (pilot) return 0;
                        }
                    }
                }
            }
        }
    }
    return 0;
}
