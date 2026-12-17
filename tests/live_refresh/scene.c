#define _POSIX_C_SOURCE 200809L
#include "live.h"
#include <stdio.h>
#include <time.h>
#include <stdlib.h>
#include <unistd.h>

extern int live_snapshot(void);

static long long now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000000000LL + t.tv_nsec;
}
#define CHECK(x) do { if (!(x)) { fprintf(stderr,"line %d tick %u: %s\n",__LINE__,tick,#x); return 1; } } while(0)

int main(int argc, char **argv) {
    unsigned tick = 0;
    CHECK(argc == 7);
    unsigned width = atoi(argv[2]), scene = atoi(argv[3]), rate = atoi(argv[4]), worker = atoi(argv[5]);
    CHECK(rate == 120 || rate == 144);
    CHECK(live_init(argv[1], scene, width, width * 9 / 16) == 0);
    int fd = live_connect(atoi(argv[6]));
    CHECK(fd >= 0);
    unsigned seq = 0, reading = 0;
    long long start = now_ns();
    for (; tick < 256 || seq < 4; ++tick) {
        CHECK(tick < 3000);
        long long due = start + tick * 1000000000LL / rate;
        struct timespec ts = {due / 1000000000, due % 1000000000};
        CHECK(!clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &ts, NULL));
        if (seq < 4 && !reading && tick >= seq * 64) {
            CHECK(!worker || !live_snapshot());
            CHECK(!live_begin(fd));
            reading = 1;
        }
        double swap = 0;
        int late = 0;
        if (reading && tick >= 32 + seq * 64) {
            long long before = now_ns();
            int rc = live_exchange(fd);
            CHECK(rc == 0 || rc == -2);
            if (rc == 0) {
                swap = (now_ns() - before) / 1e6;
                late = tick != 32 + seq * 64;
                ++seq;
                reading = 0;
            }
        }
        CHECK(live_step(tick) && live_generation() == seq + 1 && live_calls() == tick + 1);
        int miss = now_ns() > due + 1000000000LL / rate;
        printf("%u,%u,%u,%u,%u,%u,%.6f,%d,%d\n", width, scene, rate, worker, tick, seq + 1, swap, late, miss);
    }
    CHECK(live_end(fd) == 0);
    close(fd);
    live_close();
    return 0;
}
