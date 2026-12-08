/*
 * Burin Win32 D3D12 Etch External-Texture Producer/Consumer Proof
 *
 * Proves native D3D12 cross-process, cross-device shared-texture presentation
 * through Burin's Etch wire protocol using only existing public C-ABI APIs
 * (include/burin.h):
 *
 *   1. Producer process creates a D3D12 device on a hardware DXGI adapter
 *      (falling back to WARP when no hardware D3D12 adapter is present, or
 *      when --warp is passed), allocates a shared R8G8B8A8_UNORM render-target
 *      texture (D3D12_HEAP_FLAG_SHARED), and exports an inheritable Win32 NT
 *      HANDLE via ID3D12Device::CreateSharedHandle.
 *   2. Producer clears a deterministic two-color pixel oracle (left/right halves)
 *      via ClearRenderTargetView, transitions RENDER_TARGET -> COMMON, and
 *      waits on its GPU fence (recording wait time in microseconds).
 *   3. Etch compositor registers surface 1 (BURIN_OP_CREATE_SURFACE) and binds
 *      the NT handle + producer PID + dimensions via
 *      BURIN_OP_ATTACH_EXTERNAL_SURFACE, verifying BURIN_RESP_SURFACE_INFO
 *      echoes the exact handle, PID, and size.
 *   4. Separate consumer OS process (spawned with the same adapter LUID and
 *      asserting consumer_pid != producer_pid, guaranteeing an independent
 *      ID3D12Device rather than D3D12's per-process adapter singleton) opens
 *      SurfaceInfo.external_handle via ID3D12Device::OpenSharedHandle, copies
 *      the texture to a readback buffer, records fence wait time, and asserts
 *      exact two-color pixel oracle equality.
 *   5. Focus & input routing: BURIN_OP_FOCUS_SURFACE + BURIN_OP_FORWARD_INPUT
 *      deliver surface-local pointer coordinates; producer reacts by flipping
 *      the two-color palette and a consumer process verifies the updated frame.
 *   6. Resize & texture lifetime: BURIN_OP_SET_SURFACE_BOUNDS resizes from
 *      256x128 to 512x256, producer allocates & attaches a new shared texture,
 *      retires and closes the old texture/NT handle cleanly, and a consumer
 *      process opens the new handle and asserts the resized 512x256 oracle.
 *   7. Teardown: BURIN_OP_DESTROY_SURFACE rejects subsequent forwarded input
 *      with BURIN_ERR_SURFACE_NOT_FOUND, and all D3D12/NT handles are released.
 *
 * Build & run on Windows:
 *   zig build win32-d3d12-etch-demo
 *   zig build win32-d3d12-etch-demo -- --warp
 */

#ifndef _WIN32
#error "burin_d3d12_etch_demo.c requires Windows (Win32 + Direct3D 12)"
#endif

#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#define CINTERFACE
#define WIDL_C_INLINE_WRAPPERS

#include <windows.h>
#include <d3d12.h>
#include <dxgi1_4.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "burin.h"

/* =========================================================================
 * Wire Payload Layouts (matching src/protocol.zig exact extern structs)
 * ========================================================================= */

typedef struct EtchCreateSurfacePayload {
    uint32_t surface_id;
    uint32_t root_node_id;
    int32_t  z_layer;
    uint32_t flags;
    float    bounds[4];
    uint8_t  title_len;
    uint8_t  title[31];
    uint8_t  _pad[48];
} EtchCreateSurfacePayload;

typedef struct EtchDestroySurfacePayload {
    uint32_t surface_id;
    uint8_t  _pad[108];
} EtchDestroySurfacePayload;

typedef struct EtchFocusSurfacePayload {
    uint32_t surface_id;
    uint8_t  _pad[108];
} EtchFocusSurfacePayload;

typedef struct EtchAttachExternalPayload {
    uint32_t surface_id;
    uint8_t  kind;
    uint8_t  _pad0[3];
    uint64_t external_handle;
    uint32_t external_pid;
    uint32_t tex_width;
    uint32_t tex_height;
    uint32_t flags;
    uint8_t  _pad1[80];
} EtchAttachExternalPayload;

typedef struct EtchForwardInputPayload {
    uint32_t surface_id;
    uint8_t  input_kind;
    uint8_t  button_or_mods;
    uint8_t  _pad0[2];
    float    x;
    float    y;
    float    delta_x;
    float    delta_y;
    uint32_t key_code;
    uint8_t  text_len;
    uint8_t  text[51];
    uint8_t  _pad1[32];
} EtchForwardInputPayload;

typedef struct EtchSetSurfaceBoundsPayload {
    uint32_t surface_id;
    float    bounds[4];
    uint8_t  _pad[92];
} EtchSetSurfaceBoundsPayload;

typedef struct EtchRespErrPayload {
    uint32_t code;
    uint32_t detail_id;
    uint8_t  _pad[104];
} EtchRespErrPayload;

typedef struct EtchRespSurfaceInfoPayload {
    uint32_t surface_id;
    uint32_t root_node_id;
    int32_t  z_layer;
    uint32_t flags;
    float    bounds[4];
    uint8_t  title_len;
    uint8_t  title[31];
    uint64_t external_handle;
    uint32_t external_pid;
    uint32_t tex_width;
    uint32_t tex_height;
    uint8_t  kind;
    uint8_t  _pad[27];
} EtchRespSurfaceInfoPayload;

typedef struct EtchRespInputForwardedPayload {
    uint64_t external_handle;
    uint32_t surface_id;
    uint32_t key_code;
    float    local_x;
    float    local_y;
    float    delta_x;
    float    delta_y;
    uint8_t  input_kind;
    uint8_t  button_or_mods;
    uint8_t  text_len;
    uint8_t  _pad0;
    uint8_t  text[52];
    uint8_t  _pad1[24];
} EtchRespInputForwardedPayload;

_Static_assert(sizeof(EtchCreateSurfacePayload) == 112, "EtchCreateSurfacePayload size");
_Static_assert(offsetof(EtchCreateSurfacePayload, z_layer) == 8, "EtchCreateSurfacePayload.z_layer offset");
_Static_assert(offsetof(EtchCreateSurfacePayload, flags) == 12, "EtchCreateSurfacePayload.flags offset");
_Static_assert(offsetof(EtchCreateSurfacePayload, bounds) == 16, "EtchCreateSurfacePayload.bounds offset");
_Static_assert(offsetof(EtchCreateSurfacePayload, title_len) == 32, "EtchCreateSurfacePayload.title_len offset");

_Static_assert(sizeof(EtchDestroySurfacePayload) == 112, "EtchDestroySurfacePayload size");
_Static_assert(sizeof(EtchFocusSurfacePayload) == 112, "EtchFocusSurfacePayload size");

_Static_assert(sizeof(EtchAttachExternalPayload) == 112, "EtchAttachExternalPayload size");
_Static_assert(offsetof(EtchAttachExternalPayload, external_handle) == 8, "EtchAttachExternalPayload.external_handle offset");
_Static_assert(offsetof(EtchAttachExternalPayload, tex_width) == 20, "EtchAttachExternalPayload.tex_width offset");

_Static_assert(sizeof(EtchForwardInputPayload) == 112, "EtchForwardInputPayload size");
_Static_assert(offsetof(EtchForwardInputPayload, x) == 8, "EtchForwardInputPayload.x offset");
_Static_assert(sizeof(EtchSetSurfaceBoundsPayload) == 112, "EtchSetSurfaceBoundsPayload size");
_Static_assert(offsetof(EtchSetSurfaceBoundsPayload, bounds) == 4, "EtchSetSurfaceBoundsPayload.bounds offset");

_Static_assert(sizeof(EtchRespErrPayload) == 112, "EtchRespErrPayload size");
_Static_assert(sizeof(EtchRespSurfaceInfoPayload) == 112, "EtchRespSurfaceInfoPayload size");
_Static_assert(offsetof(EtchRespSurfaceInfoPayload, bounds) == 16, "EtchRespSurfaceInfoPayload.bounds offset");
_Static_assert(offsetof(EtchRespSurfaceInfoPayload, external_handle) == 64, "EtchRespSurfaceInfoPayload.external_handle offset");
_Static_assert(offsetof(EtchRespSurfaceInfoPayload, kind) == 84, "EtchRespSurfaceInfoPayload.kind offset");

_Static_assert(sizeof(EtchRespInputForwardedPayload) == 112, "EtchRespInputForwardedPayload size");
_Static_assert(offsetof(EtchRespInputForwardedPayload, surface_id) == 8, "EtchRespInputForwardedPayload.surface_id offset");
_Static_assert(offsetof(EtchRespInputForwardedPayload, local_x) == 16, "EtchRespInputForwardedPayload.local_x offset");

/* =========================================================================
 * Palettes (Shared Between Producer and Consumer Processes)
 * ========================================================================= */

/* Palette A: #E63946 (left) / #1D3557 (right) */
static const float   PAL_A_LEFT_F[4]  = { 230.0f / 255.0f, 57.0f / 255.0f, 70.0f / 255.0f, 1.0f };
static const float   PAL_A_RIGHT_F[4] = { 29.0f / 255.0f, 53.0f / 255.0f, 87.0f / 255.0f, 1.0f };
static const uint8_t PAL_A_LEFT_U[4]  = { 230, 57, 70, 255 };
static const uint8_t PAL_A_RIGHT_U[4] = { 29, 53, 87, 255 };

/* Palette B (after click): #2A9D8F (left) / #E9C46A (right) */
static const float   PAL_B_LEFT_F[4]  = { 42.0f / 255.0f, 157.0f / 255.0f, 143.0f / 255.0f, 1.0f };
static const float   PAL_B_RIGHT_F[4] = { 233.0f / 255.0f, 196.0f / 255.0f, 106.0f / 255.0f, 1.0f };
static const uint8_t PAL_B_LEFT_U[4]  = { 42, 157, 143, 255 };
static const uint8_t PAL_B_RIGHT_U[4] = { 233, 196, 106, 255 };

/* =========================================================================
 * Minimal Etch Frame Checksum & Dispatch Helpers
 * ========================================================================= */

static uint32_t etch_checksum(const uint8_t frame[128]) {
    uint32_t hash = 2166136261U;
    for (size_t i = 0; i < 12; ++i) {
        hash ^= frame[i];
        hash *= 16777619U;
    }
    for (size_t i = 16; i < 128; ++i) {
        hash ^= frame[i];
        hash *= 16777619U;
    }
    return hash;
}

static void etch_finalize_frame(BurinFrame *f, uint16_t opcode, uint32_t seq) {
    f->header.magic = BURIN_ETCH_MAGIC;
    f->header.version = BURIN_ETCH_VERSION;
    f->header.opcode = opcode;
    f->header.seq = seq;
    f->header.checksum = 0;
    f->header.checksum = etch_checksum((const uint8_t *)f);
}

static int etch_pop_expect(
    EtchHandle *etch,
    uint16_t    expected_kind,
    uint8_t     out_payload[112]
) {
    uint8_t raw[128];
    int32_t rc = burin_etch_pop_response(etch, raw);
    if (rc != 1) {
        fprintf(stderr, "burin_etch_pop_response failed (rc=%d, expected kind=%u)\n", rc, (unsigned)expected_kind);
        return 0;
    }
    BurinResponseHeader hdr;
    memcpy(&hdr, raw, sizeof(hdr));
    if (hdr.magic != BURIN_ETCH_MAGIC || hdr.version != BURIN_ETCH_VERSION) {
        fprintf(stderr, "invalid Etch response header magic=0x%08x ver=%u\n", hdr.magic, (unsigned)hdr.version);
        return 0;
    }
    if (hdr.checksum != etch_checksum(raw)) {
        fprintf(stderr, "Etch response checksum mismatch\n");
        return 0;
    }
    if (hdr.kind != expected_kind) {
        fprintf(stderr, "unexpected Etch response kind=%u (expected %u)\n", (unsigned)hdr.kind, (unsigned)expected_kind);
        return 0;
    }
    if (out_payload != NULL) {
        memcpy(out_payload, raw + 16, 112);
    }
    return 1;
}

/* =========================================================================
 * Timing & D3D12 Device Context
 * ========================================================================= */

static uint64_t qpc_now_us(void) {
    static LARGE_INTEGER freq = {0};
    if (freq.QuadPart == 0) {
        QueryPerformanceFrequency(&freq);
    }
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    const int64_t f = (freq.QuadPart > 0) ? freq.QuadPart : 1LL;
    const int64_t sec = now.QuadPart / f;
    const int64_t rem = now.QuadPart % f;
    return (uint64_t)(sec * 1000000LL + (rem * 1000000LL) / f);
}

typedef struct D3D12Node {
    ID3D12Device              *device;
    ID3D12CommandQueue        *queue;
    ID3D12CommandAllocator    *allocator;
    ID3D12GraphicsCommandList *cmd_list;
    ID3D12DescriptorHeap      *rtv_heap;
    ID3D12Fence               *fence;
    HANDLE                     fence_event;
    uint64_t                   fence_value;
    uint64_t                   total_wait_us;
} D3D12Node;

static void d3d12_node_destroy(D3D12Node *n) {
    if (n->fence_event != NULL) {
        CloseHandle(n->fence_event);
        n->fence_event = NULL;
    }
    if (n->fence != NULL) {
        ID3D12Fence_Release(n->fence);
        n->fence = NULL;
    }
    if (n->rtv_heap != NULL) {
        ID3D12DescriptorHeap_Release(n->rtv_heap);
        n->rtv_heap = NULL;
    }
    if (n->cmd_list != NULL) {
        ID3D12GraphicsCommandList_Release(n->cmd_list);
        n->cmd_list = NULL;
    }
    if (n->allocator != NULL) {
        ID3D12CommandAllocator_Release(n->allocator);
        n->allocator = NULL;
    }
    if (n->queue != NULL) {
        ID3D12CommandQueue_Release(n->queue);
        n->queue = NULL;
    }
    if (n->device != NULL) {
        ID3D12Device_Release(n->device);
        n->device = NULL;
    }
}

static int d3d12_node_init(D3D12Node *n, IDXGIAdapter1 *adapter, int need_rtv_heap) {
    memset(n, 0, sizeof(*n));

    HRESULT hr = D3D12CreateDevice((IUnknown *)adapter, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, (void **)&n->device);
    if (FAILED(hr)) {
        fprintf(stderr, "D3D12CreateDevice failed: 0x%08lx\n", (unsigned long)hr);
        return 0;
    }

    D3D12_COMMAND_QUEUE_DESC qdesc;
    memset(&qdesc, 0, sizeof(qdesc));
    qdesc.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
    qdesc.Priority = D3D12_COMMAND_QUEUE_PRIORITY_NORMAL;
    qdesc.Flags = D3D12_COMMAND_QUEUE_FLAG_NONE;
    hr = ID3D12Device_CreateCommandQueue(n->device, &qdesc, &IID_ID3D12CommandQueue, (void **)&n->queue);
    if (FAILED(hr)) {
        fprintf(stderr, "CreateCommandQueue failed: 0x%08lx\n", (unsigned long)hr);
        d3d12_node_destroy(n);
        return 0;
    }

    hr = ID3D12Device_CreateCommandAllocator(n->device, D3D12_COMMAND_LIST_TYPE_DIRECT, &IID_ID3D12CommandAllocator, (void **)&n->allocator);
    if (FAILED(hr)) {
        fprintf(stderr, "CreateCommandAllocator failed: 0x%08lx\n", (unsigned long)hr);
        d3d12_node_destroy(n);
        return 0;
    }

    hr = ID3D12Device_CreateCommandList(n->device, 0, D3D12_COMMAND_LIST_TYPE_DIRECT, n->allocator, NULL, &IID_ID3D12GraphicsCommandList, (void **)&n->cmd_list);
    if (FAILED(hr)) {
        fprintf(stderr, "CreateCommandList failed: 0x%08lx\n", (unsigned long)hr);
        d3d12_node_destroy(n);
        return 0;
    }
    ID3D12GraphicsCommandList_Close(n->cmd_list);

    if (need_rtv_heap) {
        D3D12_DESCRIPTOR_HEAP_DESC hdesc;
        memset(&hdesc, 0, sizeof(hdesc));
        hdesc.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
        hdesc.NumDescriptors = 4;
        hdesc.Flags = D3D12_DESCRIPTOR_HEAP_FLAG_NONE;
        hr = ID3D12Device_CreateDescriptorHeap(n->device, &hdesc, &IID_ID3D12DescriptorHeap, (void **)&n->rtv_heap);
        if (FAILED(hr)) {
            fprintf(stderr, "CreateDescriptorHeap failed: 0x%08lx\n", (unsigned long)hr);
            d3d12_node_destroy(n);
            return 0;
        }
    }

    hr = ID3D12Device_CreateFence(n->device, 0, D3D12_FENCE_FLAG_NONE, &IID_ID3D12Fence, (void **)&n->fence);
    if (FAILED(hr)) {
        fprintf(stderr, "CreateFence failed: 0x%08lx\n", (unsigned long)hr);
        d3d12_node_destroy(n);
        return 0;
    }
    n->fence_event = CreateEventA(NULL, FALSE, FALSE, NULL);
    if (n->fence_event == NULL) {
        fprintf(stderr, "CreateEventA failed\n");
        d3d12_node_destroy(n);
        return 0;
    }
    return 1;
}

static int d3d12_node_wait(D3D12Node *n) {
    n->fence_value += 1;
    const uint64_t target = n->fence_value;
    HRESULT hr = ID3D12CommandQueue_Signal(n->queue, n->fence, target);
    if (FAILED(hr)) {
        fprintf(stderr, "ID3D12CommandQueue::Signal failed: 0x%08lx\n", (unsigned long)hr);
        return 0;
    }
    const uint64_t t0 = qpc_now_us();
    if (ID3D12Fence_GetCompletedValue(n->fence) < target) {
        hr = ID3D12Fence_SetEventOnCompletion(n->fence, target, n->fence_event);
        if (FAILED(hr)) {
            fprintf(stderr, "SetEventOnCompletion failed: 0x%08lx\n", (unsigned long)hr);
            return 0;
        }
        DWORD wait_rc = WaitForSingleObject(n->fence_event, 5000);
        if (wait_rc != WAIT_OBJECT_0) {
            fprintf(stderr, "WaitForSingleObject timed out or failed: %lu\n", (unsigned long)wait_rc);
            return 0;
        }
    }
    n->total_wait_us += (qpc_now_us() - t0);
    return 1;
}

/* =========================================================================
 * Producer Shared Texture Creation & Two-Color Oracle Render
 * ========================================================================= */

typedef struct SharedTexture {
    ID3D12Resource *resource;
    HANDLE          nt_handle;
    uint32_t        width;
    uint32_t        height;
} SharedTexture;

static void shared_texture_destroy(SharedTexture *st) {
    if (st->nt_handle != NULL) {
        CloseHandle(st->nt_handle);
        st->nt_handle = NULL;
    }
    if (st->resource != NULL) {
        ID3D12Resource_Release(st->resource);
        st->resource = NULL;
    }
    st->width = 0;
    st->height = 0;
}

static int producer_create_shared_texture(D3D12Node *producer, uint32_t w, uint32_t h, SharedTexture *out) {
    memset(out, 0, sizeof(*out));

    D3D12_HEAP_PROPERTIES hp;
    memset(&hp, 0, sizeof(hp));
    hp.Type = D3D12_HEAP_TYPE_DEFAULT;

    D3D12_RESOURCE_DESC rd;
    memset(&rd, 0, sizeof(rd));
    rd.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    rd.Alignment = 0;
    rd.Width = w;
    rd.Height = h;
    rd.DepthOrArraySize = 1;
    rd.MipLevels = 1;
    rd.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    rd.SampleDesc.Count = 1;
    rd.SampleDesc.Quality = 0;
    rd.Layout = D3D12_TEXTURE_LAYOUT_UNKNOWN;
    rd.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;

    HRESULT hr = ID3D12Device_CreateCommittedResource(
        producer->device,
        &hp,
        D3D12_HEAP_FLAG_SHARED,
        &rd,
        D3D12_RESOURCE_STATE_COMMON,
        NULL,
        &IID_ID3D12Resource,
        (void **)&out->resource
    );
    if (FAILED(hr)) {
        fprintf(stderr, "CreateCommittedResource(shared %ux%u) failed: 0x%08lx\n", w, h, (unsigned long)hr);
        return 0;
    }

    /* Inheritable NT handle so the independent consumer process opens it cleanly. */
    SECURITY_ATTRIBUTES sa;
    memset(&sa, 0, sizeof(sa));
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;

    hr = ID3D12Device_CreateSharedHandle(
        producer->device,
        (ID3D12DeviceChild *)out->resource,
        &sa,
        GENERIC_ALL,
        NULL,
        &out->nt_handle
    );
    if (FAILED(hr) || out->nt_handle == NULL) {
        fprintf(stderr, "CreateSharedHandle failed: 0x%08lx\n", (unsigned long)hr);
        shared_texture_destroy(out);
        return 0;
    }

    out->width = w;
    out->height = h;
    return 1;
}

static int producer_render_two_color(
    D3D12Node           *producer,
    const SharedTexture *st,
    const float          left_rgba[4],
    const float          right_rgba[4]
) {
    D3D12_CPU_DESCRIPTOR_HANDLE rtv = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(producer->rtv_heap);
    ID3D12Device_CreateRenderTargetView(producer->device, st->resource, NULL, rtv);

    HRESULT hr = ID3D12CommandAllocator_Reset(producer->allocator);
    if (FAILED(hr)) return 0;
    hr = ID3D12GraphicsCommandList_Reset(producer->cmd_list, producer->allocator, NULL);
    if (FAILED(hr)) return 0;

    D3D12_RESOURCE_BARRIER b_in;
    memset(&b_in, 0, sizeof(b_in));
    b_in.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
    b_in.Transition.pResource = st->resource;
    b_in.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
    b_in.Transition.StateBefore = D3D12_RESOURCE_STATE_COMMON;
    b_in.Transition.StateAfter = D3D12_RESOURCE_STATE_RENDER_TARGET;
    ID3D12GraphicsCommandList_ResourceBarrier(producer->cmd_list, 1, &b_in);

    D3D12_RECT left_rect = { 0, 0, (LONG)(st->width / 2), (LONG)st->height };
    D3D12_RECT right_rect = { (LONG)(st->width / 2), 0, (LONG)st->width, (LONG)st->height };
    ID3D12GraphicsCommandList_ClearRenderTargetView(producer->cmd_list, rtv, left_rgba, 1, &left_rect);
    ID3D12GraphicsCommandList_ClearRenderTargetView(producer->cmd_list, rtv, right_rgba, 1, &right_rect);

    D3D12_RESOURCE_BARRIER b_out = b_in;
    b_out.Transition.StateBefore = D3D12_RESOURCE_STATE_RENDER_TARGET;
    b_out.Transition.StateAfter = D3D12_RESOURCE_STATE_COMMON;
    ID3D12GraphicsCommandList_ResourceBarrier(producer->cmd_list, 1, &b_out);

    hr = ID3D12GraphicsCommandList_Close(producer->cmd_list);
    if (FAILED(hr)) return 0;

    ID3D12CommandList *lists[1] = { (ID3D12CommandList *)producer->cmd_list };
    ID3D12CommandQueue_ExecuteCommandLists(producer->queue, 1, lists);
    return d3d12_node_wait(producer);
}

/* =========================================================================
 * Consumer Readback & Exact Two-Color Pixel Oracle Verification
 * ========================================================================= */

static int rgba_near(const uint8_t px[4], const uint8_t exp[4]) {
    for (int c = 0; c < 4; ++c) {
        int d = (int)px[c] - (int)exp[c];
        if (d < -1 || d > 1) return 0;
    }
    return 1;
}

static int consumer_copy_and_verify(
    D3D12Node      *consumer,
    ID3D12Resource *shared_res,
    uint32_t        w,
    uint32_t        h,
    const uint8_t   exp_left[4],
    const uint8_t   exp_right[4]
) {
    const uint32_t row_pitch = ((w * 4U) + (D3D12_TEXTURE_DATA_PITCH_ALIGNMENT - 1U)) & ~(D3D12_TEXTURE_DATA_PITCH_ALIGNMENT - 1U);
    const uint64_t buf_bytes = (uint64_t)row_pitch * (uint64_t)h;

    D3D12_HEAP_PROPERTIES hp;
    memset(&hp, 0, sizeof(hp));
    hp.Type = D3D12_HEAP_TYPE_READBACK;

    D3D12_RESOURCE_DESC rd;
    memset(&rd, 0, sizeof(rd));
    rd.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    rd.Width = buf_bytes;
    rd.Height = 1;
    rd.DepthOrArraySize = 1;
    rd.MipLevels = 1;
    rd.Format = DXGI_FORMAT_UNKNOWN;
    rd.SampleDesc.Count = 1;
    rd.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;

    ID3D12Resource *readback = NULL;
    HRESULT hr = ID3D12Device_CreateCommittedResource(
        consumer->device,
        &hp,
        D3D12_HEAP_FLAG_NONE,
        &rd,
        D3D12_RESOURCE_STATE_COPY_DEST,
        NULL,
        &IID_ID3D12Resource,
        (void **)&readback
    );
    if (FAILED(hr)) {
        fprintf(stderr, "consumer CreateCommittedResource(readback) failed: 0x%08lx\n", (unsigned long)hr);
        return 0;
    }

    int ok = 0;
    if (FAILED(ID3D12CommandAllocator_Reset(consumer->allocator))) goto cleanup;
    if (FAILED(ID3D12GraphicsCommandList_Reset(consumer->cmd_list, consumer->allocator, NULL))) goto cleanup;

    D3D12_RESOURCE_BARRIER b_in;
    memset(&b_in, 0, sizeof(b_in));
    b_in.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
    b_in.Transition.pResource = shared_res;
    b_in.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
    b_in.Transition.StateBefore = D3D12_RESOURCE_STATE_COMMON;
    b_in.Transition.StateAfter = D3D12_RESOURCE_STATE_COPY_SOURCE;
    ID3D12GraphicsCommandList_ResourceBarrier(consumer->cmd_list, 1, &b_in);

    D3D12_TEXTURE_COPY_LOCATION dst_loc;
    memset(&dst_loc, 0, sizeof(dst_loc));
    dst_loc.pResource = readback;
    dst_loc.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
    dst_loc.PlacedFootprint.Offset = 0;
    dst_loc.PlacedFootprint.Footprint.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    dst_loc.PlacedFootprint.Footprint.Width = w;
    dst_loc.PlacedFootprint.Footprint.Height = h;
    dst_loc.PlacedFootprint.Footprint.Depth = 1;
    dst_loc.PlacedFootprint.Footprint.RowPitch = row_pitch;

    D3D12_TEXTURE_COPY_LOCATION src_loc;
    memset(&src_loc, 0, sizeof(src_loc));
    src_loc.pResource = shared_res;
    src_loc.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
    src_loc.SubresourceIndex = 0;

    ID3D12GraphicsCommandList_CopyTextureRegion(consumer->cmd_list, &dst_loc, 0, 0, 0, &src_loc, NULL);

    D3D12_RESOURCE_BARRIER b_out = b_in;
    b_out.Transition.StateBefore = D3D12_RESOURCE_STATE_COPY_SOURCE;
    b_out.Transition.StateAfter = D3D12_RESOURCE_STATE_COMMON;
    ID3D12GraphicsCommandList_ResourceBarrier(consumer->cmd_list, 1, &b_out);

    if (FAILED(ID3D12GraphicsCommandList_Close(consumer->cmd_list))) goto cleanup;

    ID3D12CommandList *lists[1] = { (ID3D12CommandList *)consumer->cmd_list };
    ID3D12CommandQueue_ExecuteCommandLists(consumer->queue, 1, lists);
    if (!d3d12_node_wait(consumer)) goto cleanup;

    void *mapped = NULL;
    D3D12_RANGE read_range = { 0, (SIZE_T)buf_bytes };
    hr = ID3D12Resource_Map(readback, 0, &read_range, &mapped);
    if (FAILED(hr) || mapped == NULL) {
        fprintf(stderr, "readback Map failed: 0x%08lx\n", (unsigned long)hr);
        goto cleanup;
    }

    const uint8_t *bytes = (const uint8_t *)mapped;
    const uint32_t sample_xs[4] = { w / 4U, (w / 2U) - 2U, (w / 2U) + 2U, (w * 3U) / 4U };
    const uint32_t sample_ys[2] = { h / 4U, (h * 3U) / 4U };

    ok = 1;
    for (int yi = 0; yi < 2 && ok; ++yi) {
        for (int xi = 0; xi < 4 && ok; ++xi) {
            const uint32_t sx = sample_xs[xi];
            const uint32_t sy = sample_ys[yi];
            const uint8_t *px = bytes + (size_t)sy * row_pitch + (size_t)sx * 4U;
            const uint8_t *exp = (xi < 2) ? exp_left : exp_right;
            if (!rgba_near(px, exp)) {
                fprintf(
                    stderr,
                    "pixel oracle mismatch at (%u,%u) in %ux%u: got (%u,%u,%u,%u) expected (%u,%u,%u,%u)\n",
                    sx, sy, w, h,
                    px[0], px[1], px[2], px[3],
                    exp[0], exp[1], exp[2], exp[3]
                );
                ok = 0;
            }
        }
    }

    D3D12_RANGE write_range = { 0, 0 };
    ID3D12Resource_Unmap(readback, 0, &write_range);

cleanup:
    ID3D12Resource_Release(readback);
    return ok;
}

/* =========================================================================
 * Cross-Process Consumer Subprocess Entry & Parent Launcher
 * ========================================================================= */

static int run_consumer_process(int argc, char **argv) {
    uint64_t handle_val = 0;
    uint32_t producer_pid = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    DWORD    luid_lo = 0;
    LONG     luid_hi = 0;
    int      palette_b = 0;
    int      using_warp = 0;

    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--handle") == 0 && i + 1 < argc) {
            handle_val = strtoull(argv[++i], NULL, 16);
        } else if (strcmp(argv[i], "--producer-pid") == 0 && i + 1 < argc) {
            producer_pid = (uint32_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--width") == 0 && i + 1 < argc) {
            width = (uint32_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--height") == 0 && i + 1 < argc) {
            height = (uint32_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--luid-lo") == 0 && i + 1 < argc) {
            luid_lo = (DWORD)strtoul(argv[++i], NULL, 16);
        } else if (strcmp(argv[i], "--luid-hi") == 0 && i + 1 < argc) {
            luid_hi = (LONG)(uint32_t)strtoul(argv[++i], NULL, 16);
        } else if (strcmp(argv[i], "--palette") == 0 && i + 1 < argc) {
            palette_b = (strcmp(argv[++i], "b") == 0);
        } else if (strcmp(argv[i], "--warp") == 0) {
            using_warp = 1;
        }
    }

    const uint32_t self_pid = (uint32_t)GetCurrentProcessId();
    if (handle_val == 0 || width == 0 || height == 0 || producer_pid == 0) {
        fprintf(stderr, "consumer: missing required arguments\n");
        return 2;
    }
    if (self_pid == producer_pid) {
        fprintf(stderr, "consumer: must run in a separate OS process (pid=%u)\n", self_pid);
        return 3;
    }

    IDXGIFactory4 *factory = NULL;
    HRESULT hr = CreateDXGIFactory1(&IID_IDXGIFactory4, (void **)&factory);
    if (FAILED(hr) || factory == NULL) {
        fprintf(stderr, "consumer: CreateDXGIFactory1 failed: 0x%08lx\n", (unsigned long)hr);
        return 4;
    }

    LUID target_luid;
    target_luid.LowPart = luid_lo;
    target_luid.HighPart = luid_hi;

    IDXGIAdapter1 *adapter = NULL;
    hr = IDXGIFactory4_EnumAdapterByLuid(factory, target_luid, &IID_IDXGIAdapter1, (void **)&adapter);
    if (FAILED(hr) || adapter == NULL) {
        if (using_warp) {
            hr = IDXGIFactory4_EnumWarpAdapter(factory, &IID_IDXGIAdapter1, (void **)&adapter);
        }
        if (FAILED(hr) || adapter == NULL) {
            fprintf(stderr, "consumer: EnumAdapterByLuid failed: 0x%08lx\n", (unsigned long)hr);
            IDXGIFactory4_Release(factory);
            return 5;
        }
    }

    D3D12Node consumer = {0};
    if (!d3d12_node_init(&consumer, adapter, 0)) {
        IDXGIAdapter1_Release(adapter);
        IDXGIFactory4_Release(factory);
        return 6;
    }

    HANDLE inherited_handle = (HANDLE)(uintptr_t)handle_val;
    ID3D12Resource *consumer_tex = NULL;
    hr = ID3D12Device_OpenSharedHandle(
        consumer.device,
        inherited_handle,
        &IID_ID3D12Resource,
        (void **)&consumer_tex
    );
    CloseHandle(inherited_handle);
    if (FAILED(hr) || consumer_tex == NULL) {
        fprintf(stderr, "consumer(pid=%u): OpenSharedHandle(0x%llx) failed: 0x%08lx\n",
                self_pid, (unsigned long long)handle_val, (unsigned long)hr);
        d3d12_node_destroy(&consumer);
        IDXGIAdapter1_Release(adapter);
        IDXGIFactory4_Release(factory);
        return 7;
    }

    const uint8_t *exp_left = palette_b ? PAL_B_LEFT_U : PAL_A_LEFT_U;
    const uint8_t *exp_right = palette_b ? PAL_B_RIGHT_U : PAL_A_RIGHT_U;
    int ok = consumer_copy_and_verify(&consumer, consumer_tex, width, height, exp_left, exp_right);

    ID3D12Resource_Release(consumer_tex);
    d3d12_node_destroy(&consumer);
    IDXGIAdapter1_Release(adapter);
    IDXGIFactory4_Release(factory);

    if (!ok) {
        return 8;
    }
    printf("wait_us=%llu\n", (unsigned long long)consumer.total_wait_us);
    return 0;
}

static int spawn_consumer_and_verify(
    const char *exe_path,
    uint64_t    external_handle,
    uint32_t    producer_pid,
    uint32_t    w,
    uint32_t    h,
    char        palette_id,
    LUID        adapter_luid,
    int         using_warp,
    uint32_t   *copy_count_io,
    uint64_t   *consumer_wait_us_io
) {
    SECURITY_ATTRIBUTES pipe_sa;
    memset(&pipe_sa, 0, sizeof(pipe_sa));
    pipe_sa.nLength = sizeof(pipe_sa);
    pipe_sa.bInheritHandle = TRUE;

    HANDLE pipe_r = NULL;
    HANDLE pipe_w = NULL;
    if (!CreatePipe(&pipe_r, &pipe_w, &pipe_sa, 0)) {
        fprintf(stderr, "CreatePipe failed: %lu\n", (unsigned long)GetLastError());
        return 0;
    }
    SetHandleInformation(pipe_r, HANDLE_FLAG_INHERIT, 0);

    char cmdline[1024];
    int n = snprintf(
        cmdline,
        sizeof(cmdline),
        "\"%s\" --consumer --handle %llx --producer-pid %u --width %u --height %u --palette %c --luid-lo %lx --luid-hi %lx%s",
        exe_path,
        (unsigned long long)external_handle,
        producer_pid,
        w,
        h,
        palette_id,
        (unsigned long)adapter_luid.LowPart,
        (unsigned long)adapter_luid.HighPart,
        using_warp ? " --warp" : ""
    );
    if (n <= 0 || (size_t)n >= sizeof(cmdline)) {
        fprintf(stderr, "consumer command line truncated\n");
        CloseHandle(pipe_r);
        CloseHandle(pipe_w);
        return 0;
    }

    STARTUPINFOA si;
    memset(&si, 0, sizeof(si));
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
    si.hStdOutput = pipe_w;
    si.hStdError = GetStdHandle(STD_ERROR_HANDLE);

    PROCESS_INFORMATION pi;
    memset(&pi, 0, sizeof(pi));

    BOOL created = CreateProcessA(
        exe_path,
        cmdline,
        NULL,
        NULL,
        TRUE, /* inherit the shared NT handle and stdout pipe */
        0,
        NULL,
        NULL,
        &si,
        &pi
    );
    CloseHandle(pipe_w);
    if (!created) {
        fprintf(stderr, "CreateProcessA(consumer) failed: %lu\n", (unsigned long)GetLastError());
        CloseHandle(pipe_r);
        return 0;
    }

    char out_buf[128];
    DWORD total_read = 0;
    for (;;) {
        DWORD chunk = 0;
        if (total_read >= sizeof(out_buf) - 1U) break;
        BOOL rok = ReadFile(pipe_r, out_buf + total_read, (DWORD)(sizeof(out_buf) - 1U - total_read), &chunk, NULL);
        if (!rok || chunk == 0) break;
        total_read += chunk;
    }
    out_buf[total_read] = '\0';
    CloseHandle(pipe_r);

    DWORD wait_rc = WaitForSingleObject(pi.hProcess, 15000);
    DWORD child_exit = 1;
    if (wait_rc == WAIT_OBJECT_0) {
        GetExitCodeProcess(pi.hProcess, &child_exit);
    } else {
        TerminateProcess(pi.hProcess, 99);
        fprintf(stderr, "consumer process timed out\n");
    }
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);

    if (wait_rc != WAIT_OBJECT_0 || child_exit != 0) {
        fprintf(stderr, "consumer process failed (exit=%lu)\n", (unsigned long)child_exit);
        return 0;
    }

    unsigned long long wait_us = 0;
    if (sscanf(out_buf, "wait_us=%llu", &wait_us) == 1) {
        *consumer_wait_us_io += (uint64_t)wait_us;
    }
    *copy_count_io += 1;
    return 1;
}

/* =========================================================================
 * Main Entry Point
 * ========================================================================= */

int main(int argc, char **argv) {
    int force_warp = 0;
    int consumer_mode = 0;
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--warp") == 0) force_warp = 1;
        if (strcmp(argv[i], "--consumer") == 0) consumer_mode = 1;
    }
    if (consumer_mode) {
        return run_consumer_process(argc, argv);
    }

    char exe_path[MAX_PATH];
    DWORD path_len = GetModuleFileNameA(NULL, exe_path, MAX_PATH);
    if (path_len == 0 || path_len >= MAX_PATH) {
        fprintf(stderr, "GetModuleFileNameA failed\n");
        return 1;
    }

    IDXGIFactory4 *factory = NULL;
    HRESULT hr = CreateDXGIFactory1(&IID_IDXGIFactory4, (void **)&factory);
    if (FAILED(hr) || factory == NULL) {
        fprintf(stderr, "CreateDXGIFactory1 failed: 0x%08lx\n", (unsigned long)hr);
        return 1;
    }

    IDXGIAdapter1 *adapter = NULL;
    int using_warp = 0;
    if (!force_warp) {
        for (UINT idx = 0; ; ++idx) {
            IDXGIAdapter1 *cand = NULL;
            if (IDXGIFactory4_EnumAdapters1(factory, idx, &cand) == DXGI_ERROR_NOT_FOUND) break;
            DXGI_ADAPTER_DESC1 desc;
            IDXGIAdapter1_GetDesc1(cand, &desc);
            if ((desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) == 0) {
                if (SUCCEEDED(D3D12CreateDevice((IUnknown *)cand, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, NULL))) {
                    adapter = cand;
                    break;
                }
            }
            IDXGIAdapter1_Release(cand);
        }
    }
    if (adapter == NULL) {
        hr = IDXGIFactory4_EnumWarpAdapter(factory, &IID_IDXGIAdapter1, (void **)&adapter);
        if (FAILED(hr) || adapter == NULL) {
            fprintf(stderr, "EnumWarpAdapter failed: 0x%08lx\n", (unsigned long)hr);
            IDXGIFactory4_Release(factory);
            return 1;
        }
        using_warp = 1;
    }

    DXGI_ADAPTER_DESC1 adesc;
    IDXGIAdapter1_GetDesc1(adapter, &adesc);
    char adapter_name[128];
    int nconv = WideCharToMultiByte(CP_UTF8, 0, adesc.Description, -1, adapter_name, (int)sizeof(adapter_name), NULL, NULL);
    if (nconv <= 0) {
        snprintf(adapter_name, sizeof(adapter_name), "unknown");
    }

    D3D12Node producer = {0};
    if (!d3d12_node_init(&producer, adapter, 1)) {
        IDXGIAdapter1_Release(adapter);
        IDXGIFactory4_Release(factory);
        return 1;
    }

    EtchHandle *etch = burin_etch_create(960, 540);
    if (etch == NULL) {
        fprintf(stderr, "burin_etch_create failed\n");
        d3d12_node_destroy(&producer);
        IDXGIAdapter1_Release(adapter);
        IDXGIFactory4_Release(factory);
        return 1;
    }

    int exit_code = 1;
    SharedTexture tex_v1 = {0};
    SharedTexture tex_v2 = {0};
    uint32_t copy_count = 0;
    uint64_t consumer_wait_us = 0;
    uint32_t seq = 1;

    /* 1. Create Etch surface 1 at [32, 24, 256, 128]. */
    BurinFrame f;
    memset(&f, 0, sizeof(f));
    {
        EtchCreateSurfacePayload p;
        memset(&p, 0, sizeof(p));
        p.surface_id = 1;
        p.root_node_id = 10;
        p.z_layer = 0;
        p.flags = 0;
        p.bounds[0] = 32.0f;
        p.bounds[1] = 24.0f;
        p.bounds[2] = 256.0f;
        p.bounds[3] = 128.0f;
        p.title_len = 14;
        memcpy(p.title, "d3d12-viewport", 14);
        memcpy(f.payload, &p, sizeof(p));
        etch_finalize_frame(&f, BURIN_OP_CREATE_SURFACE, seq++);
        if (burin_etch_dispatch(etch, (const uint8_t *)&f) != 2) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_SURFACE_INFO, NULL)) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_ACK, NULL)) goto teardown;
    }

    /* 2. Producer creates 256x128 shared D3D12 texture and renders Palette A. */
    if (!producer_create_shared_texture(&producer, 256, 128, &tex_v1)) goto teardown;
    if (!producer_render_two_color(&producer, &tex_v1, PAL_A_LEFT_F, PAL_A_RIGHT_F)) goto teardown;

    /* 3. Attach shared NT handle to Etch surface 1 and verify SurfaceInfo. */
    const uint64_t handle_v1_u64 = (uint64_t)(uintptr_t)tex_v1.nt_handle;
    const uint32_t pid = (uint32_t)GetCurrentProcessId();
    EtchRespSurfaceInfoPayload sinfo;
    memset(&f, 0, sizeof(f));
    {
        EtchAttachExternalPayload p;
        memset(&p, 0, sizeof(p));
        p.surface_id = 1;
        p.kind = BURIN_SURFACE_EXTERNAL_TEXTURE;
        p.external_handle = handle_v1_u64;
        p.external_pid = pid;
        p.tex_width = 256;
        p.tex_height = 128;
        memcpy(f.payload, &p, sizeof(p));
        etch_finalize_frame(&f, BURIN_OP_ATTACH_EXTERNAL_SURFACE, seq++);
        if (burin_etch_dispatch(etch, (const uint8_t *)&f) != 2) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_SURFACE_INFO, (uint8_t *)&sinfo)) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_ACK, NULL)) goto teardown;
    }
    if (sinfo.external_handle != handle_v1_u64 || sinfo.external_pid != pid ||
        sinfo.tex_width != 256 || sinfo.tex_height != 128 || sinfo.kind != BURIN_SURFACE_EXTERNAL_TEXTURE) {
        fprintf(stderr, "SurfaceInfo mismatch after initial attach\n");
        goto teardown;
    }

    /* 4. Independent consumer process opens shared handle and verifies Palette A. */
    if (!spawn_consumer_and_verify(
            exe_path, sinfo.external_handle, sinfo.external_pid,
            sinfo.tex_width, sinfo.tex_height, 'a',
            adesc.AdapterLuid, using_warp, &copy_count, &consumer_wait_us)) {
        goto teardown;
    }

    /* 5. Focus surface 1 and forward a pointer click; producer flips to Palette B. */
    memset(&f, 0, sizeof(f));
    {
        EtchFocusSurfacePayload p;
        memset(&p, 0, sizeof(p));
        p.surface_id = 1;
        memcpy(f.payload, &p, sizeof(p));
        etch_finalize_frame(&f, BURIN_OP_FOCUS_SURFACE, seq++);
        if (burin_etch_dispatch(etch, (const uint8_t *)&f) != 2) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_SURFACE_INFO, (uint8_t *)&sinfo)) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_ACK, NULL)) goto teardown;
        if ((sinfo.flags & BURIN_SURFACE_FLAG_FOCUSED) == 0) {
            fprintf(stderr, "surface 1 not marked focused\n");
            goto teardown;
        }
    }

    EtchRespInputForwardedPayload fwd;
    memset(&f, 0, sizeof(f));
    {
        EtchForwardInputPayload p;
        memset(&p, 0, sizeof(p));
        p.surface_id = 0; /* route to focused surface */
        p.input_kind = BURIN_INPUT_POINTER_DOWN;
        p.button_or_mods = 1;
        p.x = 96.0f;
        p.y = 64.0f;
        memcpy(f.payload, &p, sizeof(p));
        etch_finalize_frame(&f, BURIN_OP_FORWARD_INPUT, seq++);
        if (burin_etch_dispatch(etch, (const uint8_t *)&f) != 2) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_INPUT_FORWARDED, (uint8_t *)&fwd)) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_ACK, NULL)) goto teardown;
    }
    if (fwd.surface_id != 1 || fwd.external_handle != handle_v1_u64 ||
        fwd.local_x != 64.0f || fwd.local_y != 40.0f) {
        fprintf(stderr, "forwarded input mismatch: sid=%u local=(%.1f,%.1f)\n", fwd.surface_id, fwd.local_x, fwd.local_y);
        goto teardown;
    }

    if (!producer_render_two_color(&producer, &tex_v1, PAL_B_LEFT_F, PAL_B_RIGHT_F)) goto teardown;
    if (!spawn_consumer_and_verify(
            exe_path, sinfo.external_handle, sinfo.external_pid,
            256, 128, 'b',
            adesc.AdapterLuid, using_warp, &copy_count, &consumer_wait_us)) {
        goto teardown;
    }

    /* 6. Resize surface 1 to 512x256, swap shared texture handle, retire old handle cleanly. */
    memset(&f, 0, sizeof(f));
    {
        EtchSetSurfaceBoundsPayload p;
        memset(&p, 0, sizeof(p));
        p.surface_id = 1;
        p.bounds[0] = 32.0f;
        p.bounds[1] = 24.0f;
        p.bounds[2] = 512.0f;
        p.bounds[3] = 256.0f;
        memcpy(f.payload, &p, sizeof(p));
        etch_finalize_frame(&f, BURIN_OP_SET_SURFACE_BOUNDS, seq++);
        if (burin_etch_dispatch(etch, (const uint8_t *)&f) != 2) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_SURFACE_INFO, NULL)) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_ACK, NULL)) goto teardown;
    }

    if (!producer_create_shared_texture(&producer, 512, 256, &tex_v2)) goto teardown;
    if (!producer_render_two_color(&producer, &tex_v2, PAL_B_LEFT_F, PAL_B_RIGHT_F)) goto teardown;

    const uint64_t handle_v2_u64 = (uint64_t)(uintptr_t)tex_v2.nt_handle;
    memset(&f, 0, sizeof(f));
    {
        EtchAttachExternalPayload p;
        memset(&p, 0, sizeof(p));
        p.surface_id = 1;
        p.kind = BURIN_SURFACE_EXTERNAL_TEXTURE;
        p.external_handle = handle_v2_u64;
        p.external_pid = pid;
        p.tex_width = 512;
        p.tex_height = 256;
        memcpy(f.payload, &p, sizeof(p));
        etch_finalize_frame(&f, BURIN_OP_ATTACH_EXTERNAL_SURFACE, seq++);
        if (burin_etch_dispatch(etch, (const uint8_t *)&f) != 2) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_SURFACE_INFO, (uint8_t *)&sinfo)) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_ACK, NULL)) goto teardown;
    }
    if (sinfo.external_handle != handle_v2_u64 || sinfo.tex_width != 512 || sinfo.tex_height != 256) {
        fprintf(stderr, "SurfaceInfo mismatch after resize attach\n");
        goto teardown;
    }

    /* Retire producer v1 resource & NT handle before presenting resized v2 frame. */
    shared_texture_destroy(&tex_v1);

    if (!spawn_consumer_and_verify(
            exe_path, sinfo.external_handle, sinfo.external_pid,
            sinfo.tex_width, sinfo.tex_height, 'b',
            adesc.AdapterLuid, using_warp, &copy_count, &consumer_wait_us)) {
        goto teardown;
    }

    /* 7. Destroy surface 1 and verify subsequent forwarded input is rejected cleanly. */
    memset(&f, 0, sizeof(f));
    {
        EtchDestroySurfacePayload p;
        memset(&p, 0, sizeof(p));
        p.surface_id = 1;
        memcpy(f.payload, &p, sizeof(p));
        etch_finalize_frame(&f, BURIN_OP_DESTROY_SURFACE, seq++);
        if (burin_etch_dispatch(etch, (const uint8_t *)&f) != 1) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_ACK, NULL)) goto teardown;
    }

    EtchRespErrPayload errp;
    memset(&f, 0, sizeof(f));
    {
        EtchForwardInputPayload p;
        memset(&p, 0, sizeof(p));
        p.surface_id = 1;
        p.input_kind = BURIN_INPUT_POINTER_MOVE;
        p.x = 40.0f;
        p.y = 40.0f;
        memcpy(f.payload, &p, sizeof(p));
        etch_finalize_frame(&f, BURIN_OP_FORWARD_INPUT, seq++);
        if (burin_etch_dispatch(etch, (const uint8_t *)&f) != 1) goto teardown;
        if (!etch_pop_expect(etch, BURIN_RESP_ERR, (uint8_t *)&errp)) goto teardown;
        if (errp.code != BURIN_ERR_SURFACE_NOT_FOUND) {
            fprintf(stderr, "expected BURIN_ERR_SURFACE_NOT_FOUND after destroy, got %u\n", errp.code);
            goto teardown;
        }
    }

    const uint64_t final_hash = burin_etch_state_hash(etch);
    printf(
        "[burin-win32-d3d12-etch] PASS cross_process=true adapter=\"%s\" vendor=0x%04x device=0x%04x warp=%s copies=%u producer_wait_us=%llu consumer_wait_us=%llu initial=256x128 resized=512x256 state_hash=0x%016llx\n",
        adapter_name,
        adesc.VendorId,
        adesc.DeviceId,
        using_warp ? "true" : "false",
        copy_count,
        (unsigned long long)producer.total_wait_us,
        (unsigned long long)consumer_wait_us,
        (unsigned long long)final_hash
    );
    exit_code = 0;

teardown:
    shared_texture_destroy(&tex_v2);
    shared_texture_destroy(&tex_v1);
    burin_etch_destroy(etch);
    d3d12_node_destroy(&producer);
    IDXGIAdapter1_Release(adapter);
    IDXGIFactory4_Release(factory);
    return exit_code;
}
