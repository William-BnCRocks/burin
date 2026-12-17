// Reconnect after a cut record, CRC failure and wrong-but-valid module.
// The first good record is deliberately delayed while the old UI continues.
#define _POSIX_C_SOURCE 200809L
#include "live.h"
#include <stdio.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "%d: %s\n", __LINE__, #x); return 1; } } while (0)

// Force the first ACK to remain outstanding through the next live_begin.
// The recovery subprocess timeout also catches a blocking join here.
static atomic_int release_ack;
void wait_for_next_request(void) {
    while (!atomic_load(&release_ack)) {
        struct timespec pause = {0, 500000};
        nanosleep(&pause, NULL);
    }
}

static long long now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (long long)t.tv_sec * 1000000000 + t.tv_nsec;
}

int main(int argc, char **argv) {
    CHECK(argc == 6);
    unsigned port = atoi(argv[2]), rate = atoi(argv[3]), scene = atoi(argv[4]);
    CHECK((rate == 120 || rate == 144) && scene <= 1);
    unsigned width = atoi(argv[5]);
    CHECK(width == 2560 || width == 3840);
    CHECK(live_init(argv[1], scene, width, width * 9 / 16) == 0);
    const int want[] = {-1, 6, 12};
    for (unsigned n = 0; n < 3; ++n) {
        int fd = live_connect(port);
        CHECK(fd >= 0 && live_exchange(fd) == want[n]);
        close(fd);
        CHECK(live_generation() == 1 && live_calls() == 0);
    }
    int fd = live_connect(port);
    CHECK(fd >= 0);
    unsigned seq = 0, deferred = 0, missed = 0;
    long long start = now_ns();
    int reading = 0;
    for (unsigned tick = 0; tick < 256; ++tick) {
        long long target = start + tick * 1000000000LL / rate;
        struct timespec t = {target / 1000000000, target % 1000000000};
        CHECK(!clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &t, NULL));
        if (seq < 4 && !reading && tick >= seq * 64) {
            CHECK(live_begin(fd) == 0);
            if (seq == 1) {
                CHECK(live_begin(fd) == -1);
                CHECK(live_exchange(fd) == -2);
                atomic_store(&release_ack, 1);
            }
            reading = 1;
        }
        if (reading && tick >= seq * 64 + 32) {
            int status = live_exchange(fd);
            if (status == -2) {
                ++deferred;
            } else {
                CHECK(status == 0);
                reading = 0;
                printf("swap %u tick %u transfer_ms %.3f\n", ++seq, tick, live_transfer_ms());
            }
        }
        CHECK(live_step(tick) && live_calls() == tick + 1 && live_generation() == seq + 1);
        missed += now_ns() > target + 1000000000LL / rate;
    }
    CHECK(live_end(fd) == 0 && seq == 4 && deferred > 0);
    char receipt;
    CHECK(read(fd, &receipt, 1) == 1 && receipt == 'V');
    printf("width %u scene %u rate %u ticks 256 deferred %u missed %u\n", width, scene, rate, deferred, missed);
    close(fd);
    live_close();
    return 0;
}
