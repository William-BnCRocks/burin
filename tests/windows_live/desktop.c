#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#define INITGUID
#include "live.h"
#include <d2d1.h>
#include <d3d11.h>
#include <dwrite.h>
#include <gdiplus.h>
#include <math.h>
#include <objbase.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <windows.h>
#include <winsock2.h>

#define REQUIRE(x)                                                                                     \
    do {                                                                                               \
        if (!(x)) {                                                                                    \
            fprintf(stderr, "failure line %d: %s (%lu)\n", __LINE__, #x, GetLastError());              \
            exit(1);                                                                                   \
        }                                                                                              \
    } while (0)
#define HR(expr)                                                                                       \
    do {                                                                                               \
        HRESULT err = (expr);                                                                          \
        if (FAILED(err)) {                                                                             \
            fprintf(stderr, "HRESULT %lx line %d\n", err, __LINE__);                                   \
            exit(1);                                                                                   \
        }                                                                                              \
    } while (0)
#define GP(expr) REQUIRE((expr) == Ok)
#define LOAD(f)                                                                                        \
    __typeof__(&f) f##_ptr = (__typeof__(&f))GetProcAddress(library, #f);                              \
    REQUIRE(f##_ptr)
static unsigned WIDTH = 1920, HEIGHT = 1080, adapter = 0;

typedef struct {
    float rect[4], radii[4], color[4], border[4], shadow[4], clip[4];
    float width, blur, dx, dy;
    uint32_t kind, flags, node, z;
} Record;
_Static_assert(sizeof(Record) == 128, "record size");
static LARGE_INTEGER frequency;
static int64_t micros(void) {
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    return now.QuadPart / frequency.QuadPart * 1000000 +
           (now.QuadPart % frequency.QuadPart) * 1000000 / frequency.QuadPart;
}
static void transfer(SOCKET s, unsigned char *data, int size, int writing) {
    while (size) {
        int n = writing ? send(s, (char *)data, size, 0) : recv(s, (char *)data, size, 0);
        REQUIRE(n > 0);
        size -= n;
        data += n;
    }
}

static SOCKET connect_peer(unsigned short port) {
    WSADATA data;
    REQUIRE(!WSAStartup(MAKEWORD(2, 2), &data));
    SOCKET fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    REQUIRE(fd != INVALID_SOCKET);
    DWORD ms = 5000;
    REQUIRE(!setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, (char *)&ms, sizeof ms));
    REQUIRE(!setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, (char *)&ms, sizeof ms));
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    REQUIRE(!connect(fd, (struct sockaddr *)&addr, sizeof addr));
    return fd;
}

// Only this worker reads from the socket. All VM actions stay on the owner thread.
typedef struct {
    SOCKET fd;
    unsigned char seq;
    unsigned char packet[96 + 65536];
    unsigned size;
    int64_t network_us;
} Delivery;
static DWORD WINAPI fetch(void *arg) {
    Delivery *job = arg;
    int64_t started = micros();
    transfer(job->fd, &job->seq, 1, 1);
    transfer(job->fd, job->packet, 64, 0);
    uint32_t len;
    memcpy(&len, job->packet + 12, sizeof len);
    REQUIRE(len > 32 && len <= sizeof job->packet - 64);
    transfer(job->fd, job->packet + 64, (int)len, 0);
    job->size = 64 + len;
    job->network_us = micros() - started;
    return 0;
}

static HWND window, title, entry;
static HDC controls;
static HDC bitmap(int width, int height) {
    BITMAPINFO info = {0};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = width;
    info.bmiHeader.biHeight = -height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    void *pixels = NULL;
    HDC dc = CreateCompatibleDC(NULL);
    REQUIRE(dc);
    HBITMAP image = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &pixels, NULL, 0);
    REQUIRE(image && pixels && SelectObject(dc, image));
    return dc;
}
static void create_controls(void) {
    window = CreateWindowW(L"STATIC", L"", WS_POPUP, 0, 0, WIDTH, 44, NULL, NULL, NULL, NULL);
    REQUIRE(window);
    title = CreateWindowW(L"STATIC", L"", WS_CHILD | WS_VISIBLE, 0, 0, WIDTH - 240, 44, window, NULL,
                          NULL, NULL);
    entry = CreateWindowW(L"EDIT", L"Draft held", WS_CHILD | WS_VISIBLE | ES_NOHIDESEL, WIDTH - 240, 0,
                          240, 44, window, NULL, NULL, NULL);
    REQUIRE(title && entry);
    SetFocus(entry);
    SendMessageW(entry, EM_SETSEL, 2, 6);
    controls = bitmap(WIDTH, 44);
}
static void update_controls(const WCHAR *text) {
    REQUIRE(SetWindowTextW(title, text));
    SendMessageW(window, WM_PRINT, (WPARAM)controls, PRF_CHILDREN | PRF_CLIENT | PRF_ERASEBKGND);
    DWORD a = 0, b = 0;
    SendMessageW(entry, EM_GETSEL, (WPARAM)&a, (LPARAM)&b);
    WCHAR value[200];
    REQUIRE(a == 2 && b == 6 && GetFocus() == entry);
    REQUIRE(GetWindowTextW(entry, value, 200) && wcscmp(value, L"Draft held") == 0);
    REQUIRE(GetWindowTextW(title, value, 200) && wcscmp(value, text) == 0);
    REQUIRE(GdiFlush());
}

#include "draw.inc"

int main(int argc, char **argv) {
    REQUIRE(argc == 6 || argc == 10);
    int remote = argc == 10;
    int port = 18906;
    if (remote) {
        WIDTH = (unsigned)atoi(argv[6]);
        HEIGHT = (unsigned)atoi(argv[7]);
        adapter = (unsigned)atoi(argv[8]);
        port = atoi(argv[9]);
        REQUIRE(WIDTH > 0 && WIDTH <= 3840 && HEIGHT > 0 && HEIGHT <= 2160);
        REQUIRE(port > 0 && port <= 65535);
    }
    REQUIRE(QueryPerformanceFrequency(&frequency));
    HMODULE library = LoadLibraryA(argv[1]);
    REQUIRE(library);
    LOAD(live_init);
    LOAD(live_step);
    LOAD(live_records);
    LOAD(live_generation);
    LOAD(live_label);
    LOAD(live_metric);
    LOAD(live_close);
    __typeof__(&live_offer) local_offer =
        (__typeof__(&live_offer))GetProcAddress(library, "live_offer");
    __typeof__(&live_deliver) deliver =
        (__typeof__(&live_deliver))GetProcAddress(library, "live_deliver");
    REQUIRE(remote ? deliver != NULL : local_offer != NULL);
    LOAD(live_calls);
    int scene = atoi(argv[3]), mode = atoi(argv[4]), changing = atoi(argv[5]);
    REQUIRE(scene >= 0 && scene <= 1 && mode >= 0 && mode <= 2);
    REQUIRE(changing >= 0 && changing <= (remote ? 2 : 1));
    REQUIRE(live_init_ptr(argv[2], scene, WIDTH, HEIGHT) == 0);
    if (mode != 2)
        create_controls();
    if (mode)
        init_d2d(mode);
    else
        init_gdi();
    SOCKET fd = changing ? connect_peer((unsigned short)port) : INVALID_SOCKET;
    Delivery job = {.fd = fd};
    HANDLE worker = NULL;
    int staged = remote && changing == 2;
    puts("tick,generation,count,offer,start_us,exchange_us,step_us,paint_us,work_us,interval_us,end_us,"
         "launch_us,network_us");
    int64_t last = 0;
    char old[96] = {0};
    for (unsigned tick = 0; tick < 256; tick++) {
        int64_t start = micros();
        int64_t launch_us = 0, network_us = 0;
        if (staged && tick % 64 == 0) {
            job.seq = (unsigned char)live_generation_ptr();
            worker = CreateThread(NULL, 0, fetch, &job, 0, NULL);
            REQUIRE(worker);
            launch_us = micros() - start;
        }
        int offer = changing && tick % 64 == 32;
        if (offer) {
            unsigned char ack[96];
            if (remote) {
                if (staged) {
                    REQUIRE(WaitForSingleObject(worker, 0) == WAIT_OBJECT_0);
                    CloseHandle(worker);
                    worker = NULL;
                } else {
                    job.seq = (unsigned char)live_generation_ptr();
                    fetch(&job);
                }
                network_us = job.network_us;
                REQUIRE(!deliver(job.packet, job.size, ack));
            } else {
                unsigned char seq = (unsigned char)live_generation_ptr(), request[96];
                transfer(fd, &seq, 1, 1);
                transfer(fd, request, 96, 0);
                REQUIRE(!local_offer(request, ack));
            }
            transfer(fd, ack, 96, 1);
        }
        int64_t ready = micros();
        unsigned n = live_step_ptr(tick);
        REQUIRE(n >= 501 && n <= 4096 && live_calls_ptr() == tick + 1);
        unsigned gen = live_generation_ptr();
        REQUIRE(gen == (changing ? 1 + (tick + 32) / 64 : 1));
        REQUIRE(!offer || strcmp(live_label_ptr(), old));
        snprintf(old, sizeof old, "%s", live_label_ptr());
        char utf8[192];
        WCHAR text[192];
        snprintf(utf8, sizeof utf8, "%s  %s", old, live_metric_ptr());
        REQUIRE(MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, text, 192));
        int64_t step = micros();
        if (mode != 2)
            update_controls(text);
        const Record *records = live_records_ptr();
        if (mode)
            draw_d2d(records, n, mode == 2 ? text : NULL);
        else
            draw_gdi(records, n);
        int64_t end = micros();
        printf("%u,%u,%u,%d,%lld,%lld,%lld,%lld,%lld,%lld,%lld,%lld,%lld\n", tick, gen, n, offer, start,
               ready - start, step - ready, end - step, end - start, last ? end - last : 0, end,
               launch_us, network_us);
        last = end;
    }
    if (changing) {
        closesocket(fd);
        WSACleanup();
    }
    live_close_ptr();
    return 0;
}
