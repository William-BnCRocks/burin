// Common transport for resident and remote benchmark modes.
#include "live.h"
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>
#include <errno.h>
#include <sys/time.h>

int live_connect(unsigned port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
#ifdef SO_NOSIGPIPE
    int one = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one)) {
        close(fd);
        return -1;
    }
#endif
    struct sockaddr_in a = {0};
    a.sin_family = AF_INET;
    a.sin_port = htons(port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    struct timeval timeout = {5, 0};
    if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout) ||
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout) ||
        connect(fd, (struct sockaddr *)&a, sizeof a)) {
        close(fd);
        return -1;
    }
    return fd;
}

static int transfer(int fd, unsigned char *buf, size_t n, int writing) {
    int flags = 0;
#ifdef MSG_NOSIGNAL
    flags = MSG_NOSIGNAL;
#endif
    while (n) {
        ssize_t result = writing ? send(fd, buf, n, flags) : recv(fd, buf, n, 0);
        if (result < 0 && errno == EINTR) continue;
        if (result <= 0) return -1;
        buf += result;
        n -= (size_t)result;
    }
    return 0;
}

#ifndef LIVE_REMOTE
int live_begin(int fd) { (void)fd; return -1; }
int live_end(int fd) { (void)fd; return 0; }
double live_transfer_ms(void) { return 0; }

int live_exchange(int fd) {
    unsigned char packet[96], ack[96], seq = (unsigned char)live_generation();
    if (transfer(fd, &seq, 1, 1) || transfer(fd, packet, sizeof packet, 0)) return -1;
    int status = live_offer(packet, ack);
    if (status) return status;
    return transfer(fd, ack, sizeof ack, 1);
}
#endif
