// Contract tests for Linux Wayland nonblocking clipboard reads and hardened shm allocation.
// Runs directly on Linux via `zig build test-linux-wayland` and `zig build audit`.

#define BURIN_LINUX_HOST_NO_MAIN
#define BURIN_LINUX_SEPARATE_TUS
#include "burin_wayland.c"

#include <assert.h>
#include <stdarg.h>

/* Minimal Burin C-API stubs so this Wayland host contract test links standalone without libburin.a. */
BurinHandle *burin_kernel_create(uint32_t width, uint32_t height) {
    (void)width;
    (void)height;
    return NULL;
}
uint32_t burin_kernel_step(BurinHandle *handle, uint64_t dt_ns) {
    (void)handle;
    (void)dt_ns;
    return 0;
}
uint64_t burin_kernel_rasterize_bgra_premul(
    BurinHandle *handle,
    uint8_t     *out_bgra,
    uint32_t     width,
    uint32_t     height,
    float        scale_factor
) {
    (void)handle;
    (void)out_bgra;
    (void)width;
    (void)height;
    (void)scale_factor;
    return 0;
}
void burin_kernel_destroy(BurinHandle *handle) {
    (void)handle;
}
int burin_atlas_load_ttf_slice(
    BurinAtlasHandle *atlas,
    uint8_t           weight,
    const uint8_t    *bytes,
    uint32_t          len
) {
    (void)atlas;
    (void)weight;
    (void)bytes;
    (void)len;
    return -1;
}

static int is_fd_closed(int fd) {
    return fcntl(fd, F_GETFD) == -1 && errno == EBADF;
}

/* Mock Wayland proxy marshal hooks for testing ensure_slot_shm_buffer failure/recovery paths. */
static struct wl_interface g_mock_shm_pool_iface;
static struct wl_interface g_mock_buffer_iface;
static int g_mock_pool_fail = 0;
static int g_mock_buf_fail = 0;
static int g_mock_pool_destroys = 0;
static int g_mock_buf_destroys = 0;
static uintptr_t g_mock_next_ptr = 0x10000U;

static uint32_t mock_proxy_get_version(struct wl_proxy *p) {
    (void)p;
    return 1U;
}

static struct wl_proxy *mock_proxy_marshal_flags(
    struct wl_proxy            *proxy,
    uint32_t                    opcode,
    const struct wl_interface  *interface,
    uint32_t                    version,
    uint32_t                    flags,
    ...
) {
    (void)proxy;
    (void)version;
    (void)flags;
    if (interface == &g_mock_shm_pool_iface) {
        if (g_mock_pool_fail) return NULL;
        g_mock_next_ptr += 16U;
        return (struct wl_proxy *)g_mock_next_ptr;
    }
    if (interface == &g_mock_buffer_iface) {
        if (g_mock_buf_fail) return NULL;
        g_mock_next_ptr += 16U;
        return (struct wl_proxy *)g_mock_next_ptr;
    }
    if (interface == NULL) {
        if (opcode == 1U) g_mock_pool_destroys += 1;
        if (opcode == 0U) g_mock_buf_destroys += 1;
    }
    return NULL;
}

static void mock_proxy_destroy(struct wl_proxy *p) {
    (void)p;
}

static void test_clipboard_nonblocking_fast_and_utf8_cap(void) {
    int fds[2];
    assert(pipe(fds) == 0);
    g_clipboard_len = 0;
    assert(clipboard_read_start_fd(fds[0], 1000ULL, 250ULL) == 0);

    /* Nonblocking step before provider writes must return PENDING immediately without blocking. */
    assert(clipboard_read_step(1010ULL) == CLIPBOARD_READ_PENDING);
    assert(g_wl.clip_read.active == 1);

    const char *msg = "hello burin wayland";
    assert(write(fds[1], msg, strlen(msg)) == (ssize_t)strlen(msg));
    close(fds[1]);

    assert(clipboard_read_step(1020ULL) == CLIPBOARD_READ_COMPLETE);
    assert(g_wl.clip_read.active == 0);
    assert(is_fd_closed(fds[0]));

    uint8_t out[64];
    size_t got = burin_linux_get_clipboard_utf8(out, sizeof(out));
    assert(got == strlen(msg));
    assert(memcmp(out, msg, got) == 0);

    /* Oversized payload with a 3-byte UTF-8 sequence straddling the 4096-byte cap. */
    assert(pipe(fds) == 0);
    g_clipboard_len = 0;
    assert(clipboard_read_start_fd(fds[0], 2000ULL, 250ULL) == 0);
    uint8_t big[BURIN_LINUX_CLIPBOARD_MAX_BYTES + 16];
    memset(big, 'a', sizeof(big));
    big[BURIN_LINUX_CLIPBOARD_MAX_BYTES - 1] = 0xE2U; /* Lead byte of U+2014 em-dash at boundary */
    big[BURIN_LINUX_CLIPBOARD_MAX_BYTES]     = 0x80U;
    big[BURIN_LINUX_CLIPBOARD_MAX_BYTES + 1] = 0x94U;
    assert(write(fds[1], big, sizeof(big)) == (ssize_t)sizeof(big));
    close(fds[1]);

    assert(clipboard_read_step(2005ULL) == CLIPBOARD_READ_COMPLETE);
    assert(g_wl.clip_read.active == 0);
    assert(is_fd_closed(fds[0]));
    assert(g_clipboard_len == BURIN_LINUX_CLIPBOARD_MAX_BYTES - 1);
}

static void test_clipboard_overall_deadline_and_cancel(void) {
    int fds[2];
    assert(pipe(fds) == 0);
    g_clipboard_len = 0;
    assert(clipboard_read_start_fd(fds[0], 5000ULL, 250ULL) == 0);

    /* Slow trickling provider: 1 byte every 100 ms, never closing the pipe.
     * Overall deadline (5250 ms) must fire without being reset by trickled bytes. */
    assert(write(fds[1], "A", 1) == 1);
    assert(clipboard_read_step(5100ULL) == CLIPBOARD_READ_PENDING);
    assert(write(fds[1], "B", 1) == 1);
    assert(clipboard_read_step(5200ULL) == CLIPBOARD_READ_PENDING);
    assert(write(fds[1], "C", 1) == 1);
    assert(clipboard_read_step(5250ULL) == CLIPBOARD_READ_TIMEOUT);
    assert(g_wl.clip_read.active == 0);
    assert(is_fd_closed(fds[0]));
    assert(g_clipboard_len == 3);
    assert(memcmp(g_clipboard_utf8, "ABC", 3) == 0);
    close(fds[1]);

    /* Local burin_linux_set_clipboard_utf8 must cancel any in-flight remote read and close its fd. */
    assert(pipe(fds) == 0);
    assert(clipboard_read_start_fd(fds[0], 6000ULL, 250ULL) == 0);
    assert(burin_linux_set_clipboard_utf8((const uint8_t *)"local", 5) == BURIN_LINUX_OK);
    assert(g_wl.clip_read.active == 0);
    assert(is_fd_closed(fds[0]));
    assert(g_clipboard_len == 5);
    assert(memcmp(g_clipboard_utf8, "local", 5) == 0);
    close(fds[1]);
}

static void test_shm_allocation_hardening_and_recovery(void) {
    /* 1. Direct memfd / shm_open allocation sets FD_CLOEXEC and sizes cleanly. */
    int fd = create_wayland_shm_fd(4096U);
    assert(fd >= 0);
    int fd_flags = fcntl(fd, F_GETFD);
    assert(fd_flags >= 0 && (fd_flags & FD_CLOEXEC) != 0);
    struct stat st;
    assert(fstat(fd, &st) == 0 && (size_t)st.st_size == 4096U);
    close(fd);

    /* 2. Randomized shm_open fallback succeeds and immediately unlinks (no predictable PID file). */
    int sfd = create_shm_fd_via_shm_open(4096U);
    assert(sfd >= 0);
    fd_flags = fcntl(sfd, F_GETFD);
    assert(fd_flags >= 0 && (fd_flags & FD_CLOEXEC) != 0);
    assert(fstat(sfd, &st) == 0 && (size_t)st.st_size == 4096U);
    close(sfd);

    /* 3. Invalid sizes rejected before touching OS resources. */
    assert(create_wayland_shm_fd(0U) == -1);
    assert(create_wayland_shm_fd((size_t)INT32_MAX + 1U) == -1);

    /* 4. ensure_slot_shm_buffer cleans up on wl_shm_create_pool / wl_shm_pool_create_buffer failure
     *    and preserves an existing valid framebuffer when a resize allocation fails. */
    memset(&g_wl, 0, sizeof(g_wl));
    memset(&g_wl_api, 0, sizeof(g_wl_api));
    g_wl.display = (struct wl_display *)0x1200U;
    g_wl.shm = (struct wl_shm *)0x1234U;
    g_wl_api.shm_pool_iface = &g_mock_shm_pool_iface;
    g_wl_api.buffer_iface = &g_mock_buffer_iface;
    g_wl_api.proxy_get_version = mock_proxy_get_version;
    g_wl_api.proxy_marshal_flags = mock_proxy_marshal_flags;
    g_wl_api.proxy_destroy = mock_proxy_destroy;

    LinuxSurfaceSlot slot;
    memset(&slot, 0, sizeof(slot));
    slot.surface_id = 1U;
    slot.shm_fd = -1;
    slot.width = 64U;
    slot.height = 32U;

    /* Initial pool creation failure leaves slot clean with no leaked fd/map. */
    g_mock_pool_fail = 1;
    g_mock_buf_fail = 0;
    assert(ensure_slot_shm_buffer(&slot) == -1);
    assert(slot.shm_fd == -1);
    assert(slot.shm_data == NULL);
    assert(slot.shm_pool == NULL);
    assert(slot.wl_buf == NULL);

    /* Initial buffer creation failure destroys the newly created pool and leaves slot clean. */
    g_mock_pool_fail = 0;
    g_mock_buf_fail = 1;
    int prev_pool_destroys = g_mock_pool_destroys;
    assert(ensure_slot_shm_buffer(&slot) == -1);
    assert(g_mock_pool_destroys == prev_pool_destroys + 1);
    assert(slot.shm_fd == -1);
    assert(slot.shm_data == NULL);
    assert(slot.shm_pool == NULL);
    assert(slot.wl_buf == NULL);

    /* Normal startup succeeds. */
    g_mock_pool_fail = 0;
    g_mock_buf_fail = 0;
    assert(ensure_slot_shm_buffer(&slot) == 0);
    assert(slot.shm_fd >= 0);
    assert(slot.shm_data != NULL);
    assert(slot.shm_bytes == 64U * 32U * 4U);
    assert(slot.buf_w == 64U && slot.buf_h == 32U);
    int orig_fd = slot.shm_fd;
    uint8_t *orig_data = slot.shm_data;
    struct wl_buffer *orig_buf = slot.wl_buf;

    /* Failed resize preserves the previously valid framebuffer intact. */
    slot.width = 128U;
    slot.height = 64U;
    g_mock_buf_fail = 1;
    assert(ensure_slot_shm_buffer(&slot) == -1);
    assert(slot.shm_fd == orig_fd);
    assert(slot.shm_data == orig_data);
    assert(slot.wl_buf == orig_buf);
    assert(slot.buf_w == 64U && slot.buf_h == 32U);

    /* Subsequent recovery succeeds and closes the old fd cleanly. */
    g_mock_buf_fail = 0;
    assert(ensure_slot_shm_buffer(&slot) == 0);
    assert(slot.buf_w == 128U && slot.buf_h == 64U);
    assert(slot.shm_bytes == 128U * 64U * 4U);
    assert(is_fd_closed(orig_fd));

    int final_fd = slot.shm_fd;
    release_surface_wayland_resources(&slot);
    assert(is_fd_closed(final_fd));
    assert(slot.shm_fd == -1 && slot.shm_data == NULL);
}

int main(void) {
    test_clipboard_nonblocking_fast_and_utf8_cap();
    test_clipboard_overall_deadline_and_cancel();
    test_shm_allocation_hardening_and_recovery();
    printf("burin-linux-wayland-test: PASS (nonblocking clipboard + hardened shm allocation)\n");
    return 0;
}
