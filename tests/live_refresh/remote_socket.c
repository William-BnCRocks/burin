#define _POSIX_C_SOURCE 200809L
// One session per benchmark process. Only the UI thread touches the VM.
#define LIVE_REMOTE 1
#include "live_socket.c.inc"
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#include <stdint.h>
#include <time.h>

static struct {
    pthread_t thread;
    int fd, started;
    unsigned char seq, packet[96 + 65536], ack[96];
    unsigned len;
    atomic_int state;
    double transfer_ms;
} job;

static double stamp(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000.0 + t.tv_nsec / 1000000.0;
}

static int fetch(void) {
    double start = stamp();
    if (transfer(job.fd, &job.seq, 1, 1) || transfer(job.fd, job.packet, 64, 0)) return -1;
    uint32_t n = 0;
    for (int i = 0; i < 4; ++i) n |= (uint32_t)job.packet[12+i] << (8*i);
    if (n <= 32 || n > sizeof job.packet - 64) return -1;
    job.len = 64 + n;
    if (transfer(job.fd, job.packet + 64, n, 0)) return -1;
    job.transfer_ms = stamp() - start;
    return 0;
}

enum { READING, READY, SEND_ACK, FINISHED, FAILED, CANCEL };
static void *worker(void *unused) {
    (void)unused;
    if (fetch()) {
        atomic_store(&job.state, FAILED);
        return NULL;
    }
    int expected = READING;
    if (!atomic_compare_exchange_strong(&job.state, &expected, READY)) return NULL;
    while (atomic_load(&job.state) == READY) {
        struct timespec pause = {0, 500000};
        nanosleep(&pause, NULL);
    }
    if (atomic_load(&job.state) == SEND_ACK)
        atomic_store(&job.state, transfer(job.fd, job.ack, 96, 1) ? FAILED : FINISHED);
    return NULL;
}

int live_end(int fd) {
    if (!job.started) return 0;
    if (fd != job.fd) return -1;
    int state = atomic_load(&job.state);
    if (state == READY || state == READING) {
        atomic_store(&job.state, CANCEL);
        shutdown(fd, SHUT_RDWR);
    }
    pthread_join(job.thread, NULL);
    job.started = 0;
    return atomic_load(&job.state) == FINISHED ? 0 : -1;
}

int live_begin(int fd) {
    if (job.started && (atomic_load(&job.state) != FINISHED || live_end(fd))) return -1;
    job.fd = fd;
    job.seq = (unsigned char)live_generation();
    atomic_store(&job.state, READING);
    if (pthread_create(&job.thread, NULL, worker, NULL)) return -1;
    job.started = 1;
    return 0;
}

double live_transfer_ms(void) { return job.transfer_ms; }

int live_exchange(int fd) {
    if (job.started) {
        int state = atomic_load(&job.state);
        if (fd != job.fd || state == FAILED) return -1;
        if (state != READY) return -2;
    } else {
        job.fd = fd;
        job.seq = (unsigned char)live_generation();
        if (fetch()) return -1;
    }
    int rc = live_deliver(job.packet, job.len, job.ack);
    if (rc) return rc;
    if (!job.started) return transfer(fd, job.ack, 96, 1);
    atomic_store(&job.state, SEND_ACK);
    return 0;
}
