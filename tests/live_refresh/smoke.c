#include "live.h"
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "line %d: %s\n", __LINE__, #expr); return 1; } } while (0)

int main(int argc, char **argv) {
    CHECK(argc == 3);
    unsigned char bad[96], ack[96];
    FILE *f = fopen("out/offer-1.bin", "rb");
    CHECK(f && fread(bad, 1, sizeof bad, f) == sizeof bad);
    fclose(f);
    bad[95] ^= 1;
    for (unsigned scene = 0; scene < 2; ++scene) {
        for (int live = 0; live <= 1; ++live) {
            CHECK(live_init(argv[1], scene, 1920, 1080) == 0);
            int fd = live ? live_connect(atoi(argv[2])) : -1;
            CHECK(!live || fd >= 0);
            unsigned generation = 1;
            for (unsigned t = 0; t < 256; ++t) {
                if (live && t % 64 == 32) {
                    if (t == 32) {
                        CHECK(live_offer(bad, ack) != 0);
                        CHECK(live_generation() == generation && live_calls() == t);
                    }
                    CHECK(live_exchange(fd) == 0);
                    ++generation;
                }
                CHECK(live_step(t) && live_records() && *live_label() && *live_metric());
                CHECK(live_calls() == t + 1 && live_generation() == generation);
            }
            if (live) close(fd);
            live_close();
        }
    }
    return 0;
}
