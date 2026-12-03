// Pure WM_GETOBJECT Windows UI Automation (UIA) COM provider pool & canvas action surface APIs.
// Included as a unity TU by `hosts/windows/burin_win32_host.c` unless `BURIN_WIN32_SEPARATE_TUS` is defined.
// Compiles natively on Linux with `-DBURIN_TRAY_HEADLESS` for C11 self-test execution.

#include "burin_win32_internal.h"

#if defined(BURIN_TRAY_HEADLESS) && !defined(BURIN_WIN32_HOST_UNITY)
static BurinWin32SurfaceSlot g_surfaces[BURIN_WIN32_MAX_SURFACES];

static SRWLOCK                            g_uia_lock = SRWLOCK_INIT;
static uint64_t                           g_next_surface_epoch = 1ULL;
static volatile LONG                      g_uia_live_refs = 0L;

static HMODULE                            g_uia_mod = NULL;
static BOOL                               g_uia_probed = FALSE;
static PFN_UiaReturnRawElementProvider    g_pfn_UiaReturnRawElementProvider = NULL;
static PFN_UiaHostProviderFromHwnd        g_pfn_UiaHostProviderFromHwnd = NULL;
static PFN_UiaRaiseAutomationEvent        g_pfn_UiaRaiseAutomationEvent = NULL;
static PFN_UiaRaiseStructureChangedEvent  g_pfn_UiaRaiseStructureChangedEvent = NULL;
static PFN_UiaClientsAreListening         g_pfn_UiaClientsAreListening = NULL;
static PFN_UiaDisconnectAllProviders      g_pfn_UiaDisconnectAllProviders = NULL;

static HMODULE                            g_oleaut32_mod = NULL;
static BOOL                               g_oleaut32_probed = FALSE;
static PFN_SysAllocString                 g_pfn_SysAllocString = NULL;
static PFN_SafeArrayCreateVector          g_pfn_SafeArrayCreateVector = NULL;
static PFN_SafeArrayPutElement            g_pfn_SafeArrayPutElement = NULL;

static BurinWin32SurfaceSlot *burin_find_surface_by_id(uint32_t surface_id) {
    for (size_t i = 0; i < BURIN_WIN32_MAX_SURFACES; ++i) {
        if (g_surfaces[i].active && g_surfaces[i].surface_id == surface_id) {
            return &g_surfaces[i];
        }
    }
    return NULL;
}

static void burin_forward_etch_input(
    uint32_t       surface_id,
    uint8_t        input_kind,
    uint8_t        button_or_mods,
    float          x,
    float          y,
    float          dx,
    float          dy,
    uint32_t       key_code,
    const uint8_t *utf8,
    uint8_t        utf8_len
) {
    (void)surface_id;
    (void)input_kind;
    (void)button_or_mods;
    (void)x;
    (void)y;
    (void)dx;
    (void)dy;
    (void)key_code;
    (void)utf8;
    (void)utf8_len;
}
static void burin_send_pointer(uint8_t kind, uint8_t button, float x, float y) {
    (void)kind;
    (void)button;
    (void)x;
    (void)y;
}

#endif /* BURIN_TRAY_HEADLESS && !BURIN_WIN32_HOST_UNITY */

#if defined(BURIN_TRAY_HEADLESS)
BURIN_WIN32_INTERNAL void burin_ensure_uia(void) {
    g_uia_probed = TRUE;
    g_oleaut32_probed = TRUE;
    (void)g_uia_mod;
    (void)g_oleaut32_mod;
    (void)g_pfn_UiaReturnRawElementProvider;
    (void)g_pfn_UiaDisconnectAllProviders;
}
#else
BURIN_WIN32_INTERNAL void burin_ensure_uia(void) {
    AcquireSRWLockExclusive(&g_uia_lock);
    if (!g_uia_probed) {
        HMODULE mod = LoadLibraryExW(L"uiautomationcore.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
        g_uia_mod = mod;
        if (mod) {
            g_pfn_UiaReturnRawElementProvider =
                (PFN_UiaReturnRawElementProvider)(void *)GetProcAddress(mod, "UiaReturnRawElementProvider");
            g_pfn_UiaHostProviderFromHwnd =
                (PFN_UiaHostProviderFromHwnd)(void *)GetProcAddress(mod, "UiaHostProviderFromHwnd");
            g_pfn_UiaRaiseAutomationEvent =
                (PFN_UiaRaiseAutomationEvent)(void *)GetProcAddress(mod, "UiaRaiseAutomationEvent");
            g_pfn_UiaRaiseStructureChangedEvent =
                (PFN_UiaRaiseStructureChangedEvent)(void *)GetProcAddress(mod, "UiaRaiseStructureChangedEvent");
            g_pfn_UiaClientsAreListening =
                (PFN_UiaClientsAreListening)(void *)GetProcAddress(mod, "UiaClientsAreListening");
            g_pfn_UiaDisconnectAllProviders =
                (PFN_UiaDisconnectAllProviders)(void *)GetProcAddress(mod, "UiaDisconnectAllProviders");
        }
        g_uia_probed = TRUE;
    }
    if (!g_oleaut32_probed) {
        HMODULE mod = LoadLibraryExW(L"oleaut32.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
        g_oleaut32_mod = mod;
        if (mod) {
            g_pfn_SysAllocString =
                (PFN_SysAllocString)(void *)GetProcAddress(mod, "SysAllocString");
            g_pfn_SafeArrayCreateVector =
                (PFN_SafeArrayCreateVector)(void *)GetProcAddress(mod, "SafeArrayCreateVector");
            g_pfn_SafeArrayPutElement =
                (PFN_SafeArrayPutElement)(void *)GetProcAddress(mod, "SafeArrayPutElement");
        }
        g_oleaut32_probed = TRUE;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
}
#endif

static const GUID BURIN_IID_IUnknown = {
    0x00000000U, 0x0000U, 0x0000U, { 0xC0U, 0x00U, 0x00U, 0x00U, 0x00U, 0x00U, 0x00U, 0x46U }
};
static const GUID BURIN_IID_IRawElementProviderSimple = {
    0xD6DD68D1U, 0x86FDU, 0x4332U, { 0x86U, 0x66U, 0x9AU, 0xBEU, 0xDEU, 0xA2U, 0xD2U, 0x4CU }
};
static const GUID BURIN_IID_IRawElementProviderFragment = {
    0xF7063DA8U, 0x8359U, 0x439CU, { 0x92U, 0x97U, 0xBBU, 0xC5U, 0x29U, 0x9AU, 0x7DU, 0x87U }
};
static const GUID BURIN_IID_IRawElementProviderFragmentRoot = {
    0x620CE2A5U, 0xAB8FU, 0x40A9U, { 0x86U, 0xCBU, 0xDEU, 0x3CU, 0x75U, 0x59U, 0x9BU, 0x58U }
};
static const GUID BURIN_IID_IInvokeProvider = {
    0x54FCB24BU, 0xE18EU, 0x47A2U, { 0xB4U, 0xD3U, 0xECU, 0xCBU, 0xE7U, 0x75U, 0x99U, 0xA2U }
};

static int burin_guid_eq(const GUID *a, const GUID *b) {
    if (!a || !b) return 0;
    return memcmp(a, b, sizeof(GUID)) == 0;
}


static BurinUiaSlotProviders g_uia_providers[BURIN_WIN32_MAX_SURFACES];

/* =========================================================================
 * UIA COM Vtable Implementations & Surface Action Publication APIs
 * ========================================================================= */

static void burin_ensure_slot_uia_providers_locked(size_t slot_index);

static BSTR burin_alloc_bstr(const WCHAR *wstr) {
    if (!wstr) return NULL;
    burin_ensure_uia();
    PFN_SysAllocString pfn = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    pfn = g_pfn_SysAllocString;
    ReleaseSRWLockExclusive(&g_uia_lock);
    if (!pfn) return NULL;
    return pfn(wstr);
}

static BurinWin32SurfaceSlot *burin_active_slot_locked(size_t slot_index) {
    if (slot_index >= BURIN_WIN32_MAX_SURFACES) return NULL;
    BurinWin32SurfaceSlot *slot = &g_surfaces[slot_index];
    if (!slot->active || slot->pending_destroy) return NULL;
    return slot;
}

static int burin_slot_reports_uia_focus_locked(const BurinWin32SurfaceSlot *slot) {
    if (!slot || !slot->is_focused) return 0;
    if (!slot->keyboard_actions_enabled && !slot->action_focus_explicit) return 0;
    return slot->action_surface.focused_action_id != 0U ? 1 : 0;
}

static BurinWin32SurfaceSlot *burin_live_slot_for_root_locked(const BurinUiaRootNode *root) {
    if (!root || root->retired) return NULL;
    BurinWin32SurfaceSlot *slot = burin_active_slot_locked(root->slot_index);
    if (!slot || slot->surface_id != root->surface_id || slot->surface_epoch != root->surface_epoch) {
        return NULL;
    }
    return slot;
}

static const BurinWin32ActionItemSlot *burin_live_item_for_node_locked(
    const BurinUiaItemNode *node,
    BurinWin32SurfaceSlot **out_slot,
    size_t                 *out_live_index
) {
    if (!node || node->retired || node->action_id == 0U) return NULL;
    BurinWin32SurfaceSlot *slot = burin_active_slot_locked(node->slot_index);
    if (!slot || slot->surface_id != node->surface_id || slot->surface_epoch != node->surface_epoch) {
        return NULL;
    }
    for (size_t i = 0; i < slot->action_surface.count; ++i) {
        if (slot->action_surface.items[i].action_id == node->action_id) {
            if (out_slot) *out_slot = slot;
            if (out_live_index) *out_live_index = i;
            return &slot->action_surface.items[i];
        }
    }
    return NULL;
}

static ULONG STDMETHODCALLTYPE burin_uia_root_addref(void *This) {
    if (!This) return 0U;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;
    if (!root) return 0U;
    (void)InterlockedIncrement(&g_uia_live_refs);
    return (ULONG)InterlockedIncrement(&root->ref_count);
}

static ULONG STDMETHODCALLTYPE burin_uia_root_release(void *This) {
    if (!This) return 0U;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;
    if (!root) return 0U;
    (void)InterlockedDecrement(&g_uia_live_refs);
    LONG rem = InterlockedDecrement(&root->ref_count);
    if (rem <= 0L) {
        free(root);
        return 0U;
    }
    return (ULONG)rem;
}

static ULONG STDMETHODCALLTYPE burin_uia_item_addref(void *This) {
    if (!This) return 0U;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;
    if (!node) return 0U;
    (void)InterlockedIncrement(&g_uia_live_refs);
    return (ULONG)InterlockedIncrement(&node->ref_count);
}

static ULONG STDMETHODCALLTYPE burin_uia_item_release(void *This) {
    if (!This) return 0U;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;
    if (!node) return 0U;
    (void)InterlockedDecrement(&g_uia_live_refs);
    LONG rem = InterlockedDecrement(&node->ref_count);
    if (rem <= 0L) {
        free(node);
        return 0U;
    }
    return (ULONG)rem;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_qi(void *This, REFIID riid, void **ppvObject) {
    if (!ppvObject) return E_POINTER;
    *ppvObject = NULL;
    if (!This || !riid) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;
    if (!root) return E_NOINTERFACE;
    void *iface = NULL;
    if (burin_guid_eq(riid, &BURIN_IID_IUnknown) ||
        burin_guid_eq(riid, &BURIN_IID_IRawElementProviderSimple))
    {
        iface = &root->simple_iface;
    } else if (burin_guid_eq(riid, &BURIN_IID_IRawElementProviderFragment)) {
        iface = &root->frag_iface;
    } else if (burin_guid_eq(riid, &BURIN_IID_IRawElementProviderFragmentRoot)) {
        iface = &root->root_iface;
    }
    if (!iface) return E_NOINTERFACE;
    burin_uia_root_addref(iface);
    *ppvObject = iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_options(void *This, int *pRetVal) {
    (void)This;
    if (!pRetVal) return E_POINTER;
    *pRetVal = BURIN_UIA_PROVIDER_OPTIONS_SERVER_SIDE;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_pattern(void *This, int patternId, void **pRetVal) {
    (void)This;
    (void)patternId;
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_prop(void *This, int propertyId, VARIANT *pRetVal) {
    if (!pRetVal) return E_POINTER;
    memset(pRetVal, 0, sizeof(*pRetVal));
    pRetVal->vt = VT_EMPTY;
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    WCHAR title_copy[128];
    uint32_t sid = 0U;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (!slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    memcpy(title_copy, slot->title_w, sizeof(title_copy));
    sid = slot->surface_id;
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (propertyId == BURIN_UIA_CONTROL_TYPE_PROP_ID) {
        pRetVal->vt   = VT_I4;
        pRetVal->lVal = BURIN_UIA_PANE_CONTROL_TYPE_ID;
    } else if (propertyId == BURIN_UIA_NAME_PROP_ID) {
        static const WCHAR k_default_title[] = {'B','u','r','i','n',' ','S','u','r','f','a','c','e',0};
        BSTR b = burin_alloc_bstr(title_copy[0] ? title_copy : k_default_title);
        if (b) {
            pRetVal->vt      = VT_BSTR;
            pRetVal->bstrVal = b;
        }
    } else if (propertyId == BURIN_UIA_AUTOMATION_ID_PROP_ID) {
        WCHAR id_w[32];
        char id_u8[32];
        int n = snprintf(id_u8, sizeof(id_u8), "burin.surface.%u", (unsigned)sid);
        if (n < 0) n = 0;
        burin_utf8_to_utf16_slice((const uint8_t *)id_u8, (size_t)n, id_w, sizeof(id_w) / sizeof(WCHAR));
        BSTR b = burin_alloc_bstr(id_w);
        if (b) {
            pRetVal->vt      = VT_BSTR;
            pRetVal->bstrVal = b;
        }
    } else if (propertyId == BURIN_UIA_IS_ENABLED_PROP_ID ||
               propertyId == BURIN_UIA_IS_CONTROL_ELEMENT_PROP_ID ||
               propertyId == BURIN_UIA_IS_CONTENT_ELEMENT_PROP_ID)
    {
        pRetVal->vt      = VT_BOOL;
        pRetVal->boolVal = VARIANT_TRUE;
    }
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_host(void *This, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    HWND hwnd = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (slot) hwnd = slot->hwnd;
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (!hwnd) return S_OK;
    burin_ensure_uia();
    if (g_pfn_UiaHostProviderFromHwnd) {
        return g_pfn_UiaHostProviderFromHwnd(hwnd, pRetVal);
    }
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_navigate(void *This, int direction, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    BurinUiaItemNode *target = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (slot && slot->action_surface.count > 0U) {
        if (direction == BURIN_UIA_NAV_FIRST_CHILD) {
            target = g_uia_providers[root->slot_index].active_items[0];
        } else if (direction == BURIN_UIA_NAV_LAST_CHILD) {
            size_t last = slot->action_surface.count - 1U;
            target = g_uia_providers[root->slot_index].active_items[last];
        }
        if (target) {
            burin_uia_item_addref(&target->frag_iface);
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (target) *pRetVal = &target->frag_iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_runtime_id(void *This, SAFEARRAY **pRetVal) {
    (void)This;
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_bounds(void *This, BurinUiaRect *pRetVal) {
    if (!pRetVal) return E_POINTER;
    memset(pRetVal, 0, sizeof(*pRetVal));
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    HWND hwnd = NULL;
    uint32_t w = 0U;
    uint32_t h = 0U;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (!slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    hwnd = slot->hwnd;
    w = slot->width;
    h = slot->height;
    ReleaseSRWLockExclusive(&g_uia_lock);

    POINT origin = { 0, 0 };
    if (hwnd) {
        ClientToScreen(hwnd, &origin);
    }
    pRetVal->left   = (double)origin.x;
    pRetVal->top    = (double)origin.y;
    pRetVal->width  = (double)w;
    pRetVal->height = (double)h;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_embedded_roots(void *This, SAFEARRAY **pRetVal) {
    (void)This;
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_set_focus(void *This) {
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (!slot || !slot->hwnd) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    uint32_t prev_counter_seq = slot->uia_focus_seq;
    uint32_t next_seq = prev_counter_seq + 1U;
    if (next_seq == 0U) next_seq = 1U;
    int      prev_has   = slot->has_pending_uia_focus;
    uint32_t prev_seq   = slot->pending_uia_focus_seq;
    uint64_t prev_epoch = slot->pending_uia_focus_epoch;
    uint64_t prev_gen   = slot->pending_uia_focus_gen;
    uint32_t prev_aid   = slot->pending_uia_focus_action_id;

    slot->uia_focus_seq               = next_seq;
    slot->has_pending_uia_focus       = 1;
    slot->pending_uia_focus_seq       = next_seq;
    slot->pending_uia_focus_epoch     = slot->surface_epoch;
    slot->pending_uia_focus_gen       = slot->action_surface.generation;
    slot->pending_uia_focus_action_id = 0U;
    BOOL posted = PostMessageW(
        slot->hwnd,
        BURIN_WM_UIA_SET_FOCUS,
        (WPARAM)next_seq,
        (LPARAM)slot->action_surface.generation
    );
    if (!posted) {
        slot->uia_focus_seq               = prev_counter_seq;
        slot->has_pending_uia_focus       = prev_has;
        slot->pending_uia_focus_seq       = prev_seq;
        slot->pending_uia_focus_epoch     = prev_epoch;
        slot->pending_uia_focus_gen       = prev_gen;
        slot->pending_uia_focus_action_id = prev_aid;
        DWORD err = GetLastError();
        ReleaseSRWLockExclusive(&g_uia_lock);
        return err ? HRESULT_FROM_WIN32(err) : E_FAIL;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_frag_root(void *This, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;
    if (!root) return E_INVALIDARG;
    burin_uia_root_addref(&root->root_iface);
    *pRetVal = &root->root_iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_from_point(void *This, double x, double y, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    if (!(x == x && y == y && x >= -16777216.0 && x <= 16777216.0 && y >= -16777216.0 && y <= 16777216.0)) {
        return E_INVALIDARG;
    }
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    HWND hwnd = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (!slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    hwnd = slot->hwnd;
    ReleaseSRWLockExclusive(&g_uia_lock);

    POINT origin = { 0, 0 };
    if (hwnd) {
        ClientToScreen(hwnd, &origin);
    }

    BurinUiaItemNode *target = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    slot = burin_live_slot_for_root_locked(root);
    if (slot) {
        double scale = (double)burin_win32_sanitize_scale(slot->scale);
        double log_x = (x - (double)origin.x) / scale;
        double log_y = (y - (double)origin.y) / scale;
        size_t i = slot->action_surface.count;
        while (i > 0U) {
            --i;
            const BurinWin32ActionItemSlot *item = &slot->action_surface.items[i];
            if (item->width > 0.0f && item->height > 0.0f &&
                log_x >= (double)item->x && log_x <= ((double)item->x + (double)item->width) &&
                log_y >= (double)item->y && log_y <= ((double)item->y + (double)item->height))
            {
                target = g_uia_providers[root->slot_index].active_items[i];
                if (target) {
                    burin_uia_item_addref(&target->frag_iface);
                }
                break;
            }
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (target) *pRetVal = &target->frag_iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_root_get_focus(void *This, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaRootNode *root = ((BurinUiaRootSubIface *)This)->owner;

    BurinUiaItemNode *target = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_live_slot_for_root_locked(root);
    if (burin_slot_reports_uia_focus_locked(slot)) {
        for (size_t i = 0; i < slot->action_surface.count; ++i) {
            if (slot->action_surface.items[i].action_id == slot->action_surface.focused_action_id &&
                slot->action_surface.items[i].enabled)
            {
                target = g_uia_providers[root->slot_index].active_items[i];
                if (target) {
                    burin_uia_item_addref(&target->frag_iface);
                }
                break;
            }
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (target) *pRetVal = &target->frag_iface;
    return S_OK;
}

/* Item provider COM callbacks */
static HRESULT STDMETHODCALLTYPE burin_uia_item_qi(void *This, REFIID riid, void **ppvObject) {
    if (!ppvObject) return E_POINTER;
    *ppvObject = NULL;
    if (!This || !riid) return E_INVALIDARG;
    BurinUiaItemNode *item = ((BurinUiaItemSubIface *)This)->owner;
    if (!item) return E_NOINTERFACE;
    void *iface = NULL;
    if (burin_guid_eq(riid, &BURIN_IID_IUnknown) ||
        burin_guid_eq(riid, &BURIN_IID_IRawElementProviderSimple))
    {
        iface = &item->simple_iface;
    } else if (burin_guid_eq(riid, &BURIN_IID_IRawElementProviderFragment)) {
        iface = &item->frag_iface;
    } else if (burin_guid_eq(riid, &BURIN_IID_IInvokeProvider)) {
        iface = &item->invoke_iface;
    }
    if (!iface) return E_NOINTERFACE;
    burin_uia_item_addref(iface);
    *ppvObject = iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_options(void *This, int *pRetVal) {
    (void)This;
    if (!pRetVal) return E_POINTER;
    *pRetVal = BURIN_UIA_PROVIDER_OPTIONS_SERVER_SIDE;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_pattern(void *This, int patternId, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    AcquireSRWLockExclusive(&g_uia_lock);
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, NULL, NULL);
    if (!item) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    if (patternId == BURIN_UIA_INVOKE_PATTERN_ID) {
        burin_uia_item_addref(&node->invoke_iface);
        *pRetVal = &node->invoke_iface;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_prop(void *This, int propertyId, VARIANT *pRetVal) {
    if (!pRetVal) return E_POINTER;
    memset(pRetVal, 0, sizeof(*pRetVal));
    pRetVal->vt = VT_EMPTY;
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    BurinWin32ActionItemSlot item_copy;
    int reports_focus = 0;
    uint32_t focused_id = 0U;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, &slot, NULL);
    if (!item || !slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    item_copy = *item;
    reports_focus = burin_slot_reports_uia_focus_locked(slot);
    focused_id = slot->action_surface.focused_action_id;
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (propertyId == BURIN_UIA_CONTROL_TYPE_PROP_ID) {
        pRetVal->vt   = VT_I4;
        pRetVal->lVal = BURIN_UIA_BUTTON_CONTROL_TYPE_ID;
    } else if (propertyId == BURIN_UIA_NAME_PROP_ID) {
        WCHAR label_w[64];
        burin_utf8_to_utf16_slice(
            (const uint8_t *)item_copy.label_utf8,
            (size_t)item_copy.label_len,
            label_w,
            sizeof(label_w) / sizeof(WCHAR)
        );
        BSTR b = burin_alloc_bstr(label_w);
        if (b) {
            pRetVal->vt      = VT_BSTR;
            pRetVal->bstrVal = b;
        }
    } else if (propertyId == BURIN_UIA_AUTOMATION_ID_PROP_ID) {
        char id_u8[32];
        WCHAR id_w[32];
        int n = snprintf(id_u8, sizeof(id_u8), "%u", (unsigned)item_copy.action_id);
        if (n < 0) n = 0;
        burin_utf8_to_utf16_slice((const uint8_t *)id_u8, (size_t)n, id_w, sizeof(id_w) / sizeof(WCHAR));
        BSTR b = burin_alloc_bstr(id_w);
        if (b) {
            pRetVal->vt      = VT_BSTR;
            pRetVal->bstrVal = b;
        }
    } else if (propertyId == BURIN_UIA_IS_ENABLED_PROP_ID ||
               propertyId == BURIN_UIA_IS_KEYBOARD_FOCUSABLE_PROP_ID)
    {
        pRetVal->vt      = VT_BOOL;
        pRetVal->boolVal = item_copy.enabled ? VARIANT_TRUE : VARIANT_FALSE;
    } else if (propertyId == BURIN_UIA_HAS_KEYBOARD_FOCUS_PROP_ID) {
        int focused = (reports_focus && item_copy.enabled && focused_id == item_copy.action_id) ? 1 : 0;
        pRetVal->vt      = VT_BOOL;
        pRetVal->boolVal = focused ? VARIANT_TRUE : VARIANT_FALSE;
    } else if (propertyId == BURIN_UIA_IS_CONTROL_ELEMENT_PROP_ID ||
               propertyId == BURIN_UIA_IS_CONTENT_ELEMENT_PROP_ID)
    {
        pRetVal->vt      = VT_BOOL;
        pRetVal->boolVal = VARIANT_TRUE;
    }
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_host(void *This, void **pRetVal) {
    (void)This;
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_navigate(void *This, int direction, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    void *result_iface = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    size_t live_idx = 0U;
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, &slot, &live_idx);
    if (!item || !slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    BurinUiaSlotProviders *sp = &g_uia_providers[node->slot_index];
    if (direction == BURIN_UIA_NAV_PARENT) {
        BurinUiaRootNode *r = sp->root;
        if (r && !r->retired) {
            burin_uia_root_addref(&r->frag_iface);
            result_iface = &r->frag_iface;
        }
    } else if (direction == BURIN_UIA_NAV_NEXT_SIBLING) {
        if (live_idx + 1U < slot->action_surface.count) {
            BurinUiaItemNode *sib = sp->active_items[live_idx + 1U];
            if (sib && !sib->retired) {
                burin_uia_item_addref(&sib->frag_iface);
                result_iface = &sib->frag_iface;
            }
        }
    } else if (direction == BURIN_UIA_NAV_PREVIOUS_SIBLING) {
        if (live_idx > 0U) {
            BurinUiaItemNode *sib = sp->active_items[live_idx - 1U];
            if (sib && !sib->retired) {
                burin_uia_item_addref(&sib->frag_iface);
                result_iface = &sib->frag_iface;
            }
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    *pRetVal = result_iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_runtime_id(void *This, SAFEARRAY **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    burin_ensure_uia();
    uint32_t sid = 0U;
    uint32_t aid = 0U;
    PFN_SafeArrayCreateVector pfn_create = NULL;
    PFN_SafeArrayPutElement pfn_put = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, &slot, NULL);
    if (!item || !slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    sid = slot->surface_id;
    aid = item->action_id;
    pfn_create = g_pfn_SafeArrayCreateVector;
    pfn_put = g_pfn_SafeArrayPutElement;
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (!pfn_create || !pfn_put) return S_OK;
    SAFEARRAY *psa = pfn_create(VT_I4, 0, 3);
    if (!psa) return S_OK;
    int ids[3] = {
        BURIN_UIA_APPEND_RUNTIME_ID,
        (int)sid,
        (int)aid
    };
    for (LONG i = 0; i < 3; ++i) {
        (void)pfn_put(psa, &i, &ids[i]);
    }
    *pRetVal = psa;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_bounds(void *This, BurinUiaRect *pRetVal) {
    if (!pRetVal) return E_POINTER;
    memset(pRetVal, 0, sizeof(*pRetVal));
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    HWND hwnd = NULL;
    double sc = 1.0;
    float ix = 0.0f, iy = 0.0f, iw = 0.0f, ih = 0.0f;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, &slot, NULL);
    if (!item || !slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    hwnd = slot->hwnd;
    sc = (double)burin_win32_sanitize_scale(slot->scale);
    ix = item->x; iy = item->y; iw = item->width; ih = item->height;
    ReleaseSRWLockExclusive(&g_uia_lock);

    POINT origin = { 0, 0 };
    if (hwnd) {
        ClientToScreen(hwnd, &origin);
    }
    pRetVal->left   = (double)origin.x + (double)ix * sc;
    pRetVal->top    = (double)origin.y + (double)iy * sc;
    pRetVal->width  = (double)iw * sc;
    pRetVal->height = (double)ih * sc;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_set_focus(void *This) {
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, &slot, NULL);
    if (!item || !slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    if (!item->enabled) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTENABLED;
    }
    if (!slot->hwnd) {
        slot->action_focus_explicit = 1;
        (void)burin_win32_action_surface_focus_by_id(&slot->action_surface, item->action_id);
        ReleaseSRWLockExclusive(&g_uia_lock);
        return S_OK;
    }
    uint32_t prev_counter_seq = slot->uia_focus_seq;
    uint32_t next_seq = prev_counter_seq + 1U;
    if (next_seq == 0U) next_seq = 1U;
    int      prev_has   = slot->has_pending_uia_focus;
    uint32_t prev_seq   = slot->pending_uia_focus_seq;
    uint64_t prev_epoch = slot->pending_uia_focus_epoch;
    uint64_t prev_gen   = slot->pending_uia_focus_gen;
    uint32_t prev_aid   = slot->pending_uia_focus_action_id;

    slot->uia_focus_seq               = next_seq;
    slot->has_pending_uia_focus       = 1;
    slot->pending_uia_focus_seq       = next_seq;
    slot->pending_uia_focus_epoch     = slot->surface_epoch;
    slot->pending_uia_focus_gen       = slot->action_surface.generation;
    slot->pending_uia_focus_action_id = item->action_id;
    BOOL posted = PostMessageW(
        slot->hwnd,
        BURIN_WM_UIA_SET_FOCUS,
        (WPARAM)next_seq,
        (LPARAM)slot->action_surface.generation
    );
    if (!posted) {
        slot->uia_focus_seq               = prev_counter_seq;
        slot->has_pending_uia_focus       = prev_has;
        slot->pending_uia_focus_seq       = prev_seq;
        slot->pending_uia_focus_epoch     = prev_epoch;
        slot->pending_uia_focus_gen       = prev_gen;
        slot->pending_uia_focus_action_id = prev_aid;
        DWORD err = GetLastError();
        ReleaseSRWLockExclusive(&g_uia_lock);
        return err ? HRESULT_FROM_WIN32(err) : E_FAIL;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_get_frag_root(void *This, void **pRetVal) {
    if (!pRetVal) return E_POINTER;
    *pRetVal = NULL;
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    BurinUiaRootNode *r = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    if (burin_live_item_for_node_locked(node, &slot, NULL) && slot) {
        r = g_uia_providers[node->slot_index].root;
        if (r && !r->retired) {
            burin_uia_root_addref(&r->root_iface);
        } else {
            r = NULL;
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (!r) return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    *pRetVal = &r->root_iface;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE burin_uia_item_invoke(void *This) {
    if (!This) return E_INVALIDARG;
    BurinUiaItemNode *node = ((BurinUiaItemSubIface *)This)->owner;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = NULL;
    const BurinWin32ActionItemSlot *item = burin_live_item_for_node_locked(node, &slot, NULL);
    if (!item || !slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTAVAILABLE;
    }
    if (!item->enabled) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return BURIN_UIA_E_ELEMENTNOTENABLED;
    }
    if ((slot->action_surface.inbox_head - slot->action_surface.inbox_tail) >= BURIN_WIN32_ACTION_INBOX_CAP) {
        (void)burin_win32_action_surface_invoke_by_id(
            &slot->action_surface,
            item->action_id,
            (uint8_t)BURIN_ACTION_SOURCE_UIA
        );
        ReleaseSRWLockExclusive(&g_uia_lock);
        return E_FAIL;
    }
    if (slot->hwnd) {
        BOOL posted = PostMessageW(
            slot->hwnd,
            BURIN_WM_UIA_INVOKE,
            (WPARAM)slot->surface_epoch,
            (LPARAM)slot->action_surface.generation
        );
        if (!posted) {
            DWORD err = GetLastError();
            ReleaseSRWLockExclusive(&g_uia_lock);
            return err ? HRESULT_FROM_WIN32(err) : E_FAIL;
        }
    }
    if (!burin_win32_action_surface_invoke_by_id(
            &slot->action_surface,
            item->action_id,
            (uint8_t)BURIN_ACTION_SOURCE_UIA))
    {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return E_FAIL;
    }
    slot->action_focus_explicit = 1;
    ReleaseSRWLockExclusive(&g_uia_lock);
    return S_OK;
}

static const BurinUiaSimpleVtbl g_uia_root_simple_vtbl = {
    burin_uia_root_qi,
    burin_uia_root_addref,
    burin_uia_root_release,
    burin_uia_root_get_options,
    burin_uia_root_get_pattern,
    burin_uia_root_get_prop,
    burin_uia_root_get_host
};

static const BurinUiaFragmentVtbl g_uia_root_frag_vtbl = {
    burin_uia_root_qi,
    burin_uia_root_addref,
    burin_uia_root_release,
    burin_uia_root_navigate,
    burin_uia_root_get_runtime_id,
    burin_uia_root_get_bounds,
    burin_uia_root_get_embedded_roots,
    burin_uia_root_set_focus,
    burin_uia_root_get_frag_root
};

static const BurinUiaFragmentRootVtbl g_uia_root_frag_root_vtbl = {
    burin_uia_root_qi,
    burin_uia_root_addref,
    burin_uia_root_release,
    burin_uia_root_from_point,
    burin_uia_root_get_focus
};

static const BurinUiaSimpleVtbl g_uia_item_simple_vtbl = {
    burin_uia_item_qi,
    burin_uia_item_addref,
    burin_uia_item_release,
    burin_uia_item_get_options,
    burin_uia_item_get_pattern,
    burin_uia_item_get_prop,
    burin_uia_item_get_host
};

static const BurinUiaFragmentVtbl g_uia_item_frag_vtbl = {
    burin_uia_item_qi,
    burin_uia_item_addref,
    burin_uia_item_release,
    burin_uia_item_navigate,
    burin_uia_item_get_runtime_id,
    burin_uia_item_get_bounds,
    burin_uia_root_get_embedded_roots,
    burin_uia_item_set_focus,
    burin_uia_item_get_frag_root
};

static const BurinUiaInvokeVtbl g_uia_item_invoke_vtbl = {
    burin_uia_item_qi,
    burin_uia_item_addref,
    burin_uia_item_release,
    burin_uia_item_invoke
};

BURIN_WIN32_INTERNAL void burin_retire_slot_uia_providers_locked(size_t slot_index) {
    if (slot_index >= BURIN_WIN32_MAX_SURFACES) return;
    BurinUiaSlotProviders *sp = &g_uia_providers[slot_index];
    if (sp->root) {
        BurinUiaRootNode *r = sp->root;
        sp->root = NULL;
        r->retired = 1;
        burin_uia_root_release(&r->simple_iface);
    }
    for (size_t i = 0; i < BURIN_WIN32_MAX_SURFACE_ACTIONS; ++i) {
        BurinUiaItemNode *n = sp->active_items[i];
        if (n) {
            sp->active_items[i] = NULL;
            n->retired = 1;
            burin_uia_item_release(&n->simple_iface);
        }
    }
}

BURIN_WIN32_INTERNAL void burin_uia_retire_surface_providers(uint32_t surface_id, int lock_already_held) {
    if (!lock_already_held) {
        AcquireSRWLockExclusive(&g_uia_lock);
    }
    for (size_t i = 0U; i < BURIN_WIN32_MAX_SURFACES; ++i) {
        if (surface_id == 0U || g_surfaces[i].surface_id == surface_id) {
            burin_retire_slot_uia_providers_locked(i);
        }
    }
    if (!lock_already_held) {
        ReleaseSRWLockExclusive(&g_uia_lock);
    }
}

static void burin_ensure_slot_uia_providers_locked(size_t slot_index) {
    if (slot_index >= BURIN_WIN32_MAX_SURFACES) return;
    BurinUiaSlotProviders *sp = &g_uia_providers[slot_index];
    BurinWin32SurfaceSlot *slot = &g_surfaces[slot_index];

    if (!slot->active || slot->pending_destroy) {
        burin_retire_slot_uia_providers_locked(slot_index);
        return;
    }

    if (!sp->root || sp->root->surface_epoch != slot->surface_epoch || sp->root->surface_id != slot->surface_id) {
        burin_retire_slot_uia_providers_locked(slot_index);
        BurinUiaRootNode *r = (BurinUiaRootNode *)calloc(1U, sizeof(BurinUiaRootNode));
        if (r) {
            r->simple_iface.lpVtbl = &g_uia_root_simple_vtbl;
            r->simple_iface.owner  = r;
            r->frag_iface.lpVtbl   = &g_uia_root_frag_vtbl;
            r->frag_iface.owner    = r;
            r->root_iface.lpVtbl   = &g_uia_root_frag_root_vtbl;
            r->root_iface.owner    = r;
            r->ref_count           = 1L;
            r->slot_index          = slot_index;
            r->surface_id          = slot->surface_id;
            r->surface_epoch       = slot->surface_epoch;
            r->retired             = 0;
            (void)InterlockedIncrement(&g_uia_live_refs);
            sp->root = r;
        }
    }

    BurinUiaItemNode *prev_items[BURIN_WIN32_MAX_SURFACE_ACTIONS];
    int reused[BURIN_WIN32_MAX_SURFACE_ACTIONS];
    for (size_t i = 0; i < BURIN_WIN32_MAX_SURFACE_ACTIONS; ++i) {
        prev_items[i] = sp->active_items[i];
        reused[i] = 0;
        sp->active_items[i] = NULL;
    }

    for (size_t i = 0; i < slot->action_surface.count; ++i) {
        uint32_t aid = slot->action_surface.items[i].action_id;
        BurinUiaItemNode *bound = NULL;
        for (size_t j = 0; j < BURIN_WIN32_MAX_SURFACE_ACTIONS; ++j) {
            if (prev_items[j] && !reused[j] &&
                prev_items[j]->action_id == aid &&
                prev_items[j]->surface_epoch == slot->surface_epoch)
            {
                bound = prev_items[j];
                reused[j] = 1;
                break;
            }
        }
        if (!bound) {
            BurinUiaItemNode *n = (BurinUiaItemNode *)calloc(1U, sizeof(BurinUiaItemNode));
            if (n) {
                n->simple_iface.lpVtbl = &g_uia_item_simple_vtbl;
                n->simple_iface.owner  = n;
                n->frag_iface.lpVtbl   = &g_uia_item_frag_vtbl;
                n->frag_iface.owner    = n;
                n->invoke_iface.lpVtbl = &g_uia_item_invoke_vtbl;
                n->invoke_iface.owner  = n;
                n->ref_count           = 1L;
                n->slot_index          = slot_index;
                n->surface_id          = slot->surface_id;
                n->surface_epoch       = slot->surface_epoch;
                n->action_id           = aid;
                n->retired             = 0;
                (void)InterlockedIncrement(&g_uia_live_refs);
                bound = n;
            }
        }
        sp->active_items[i] = bound;
    }

    for (size_t j = 0; j < BURIN_WIN32_MAX_SURFACE_ACTIONS; ++j) {
        if (prev_items[j] && !reused[j]) {
            prev_items[j]->retired = 1;
            burin_uia_item_release(&prev_items[j]->simple_iface);
        }
    }
}

static size_t burin_slot_index_of(const BurinWin32SurfaceSlot *slot) {
    return (size_t)(slot - &g_surfaces[0]);
}

BURIN_WIN32_INTERNAL void burin_raise_uia_focus_if_listening(uint32_t surface_id) {
    BurinUiaItemNode *focus_node = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (burin_slot_reports_uia_focus_locked(slot)) {
        size_t sidx = burin_slot_index_of(slot);
        burin_ensure_slot_uia_providers_locked(sidx);
        for (size_t i = 0; i < slot->action_surface.count; ++i) {
            if (slot->action_surface.items[i].action_id == slot->action_surface.focused_action_id &&
                slot->action_surface.items[i].enabled)
            {
                focus_node = g_uia_providers[sidx].active_items[i];
                if (focus_node) burin_uia_item_addref(&focus_node->simple_iface);
                break;
            }
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (focus_node) {
        if (g_pfn_UiaClientsAreListening && g_pfn_UiaClientsAreListening() && g_pfn_UiaRaiseAutomationEvent) {
            (void)g_pfn_UiaRaiseAutomationEvent(&focus_node->simple_iface, BURIN_UIA_FOCUS_CHANGED_EVENT_ID);
        }
        burin_uia_item_release(&focus_node->simple_iface);
    }
}

BURIN_WIN32_INTERNAL void burin_raise_uia_invoked_if_listening(uint32_t surface_id, uint32_t action_id) {
    BurinUiaItemNode *inv_node = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        size_t sidx = burin_slot_index_of(slot);
        burin_ensure_slot_uia_providers_locked(sidx);
        for (size_t i = 0; i < slot->action_surface.count; ++i) {
            if (slot->action_surface.items[i].action_id == action_id) {
                inv_node = g_uia_providers[sidx].active_items[i];
                if (inv_node) burin_uia_item_addref(&inv_node->simple_iface);
                break;
            }
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (inv_node) {
        if (g_pfn_UiaClientsAreListening && g_pfn_UiaClientsAreListening() && g_pfn_UiaRaiseAutomationEvent) {
            (void)g_pfn_UiaRaiseAutomationEvent(&inv_node->simple_iface, BURIN_UIA_INVOKE_INVOKED_EVENT_ID);
        }
        burin_uia_item_release(&inv_node->simple_iface);
    }
}

int burin_win32_publish_surface_actions(
    uint32_t                    surface_id,
    const BurinWin32ActionDesc *actions,
    size_t                      action_count
) {
    int structure_changed = 0;
    int focus_changed = 0;
    BurinUiaRootNode *root_ref = NULL;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (!slot) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return 0;
    }
    uint32_t prev_focus = slot->action_surface.focused_action_id;
    slot->action_surface.surface_id = surface_id;
    if (!burin_win32_action_surface_publish(&slot->action_surface, actions, action_count)) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return 0;
    }
    if (!slot->keyboard_actions_enabled && !slot->action_focus_explicit) {
        slot->action_surface.focused_action_id = 0U;
        burin_win32_action_surface_sync_focus_flags(&slot->action_surface);
    } else if (slot->action_surface.focused_action_id == 0U) {
        slot->action_focus_explicit = 0;
    }
    size_t sidx = burin_slot_index_of(slot);
    burin_ensure_slot_uia_providers_locked(sidx);
    structure_changed = slot->action_surface.structure_changed;
    focus_changed = (burin_slot_reports_uia_focus_locked(slot) &&
                     slot->action_surface.focused_action_id != prev_focus) ? 1 : 0;
    if (structure_changed && g_uia_providers[sidx].root) {
        root_ref = g_uia_providers[sidx].root;
        burin_uia_root_addref(&root_ref->simple_iface);
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (root_ref) {
        if (g_pfn_UiaClientsAreListening && g_pfn_UiaClientsAreListening() &&
            g_pfn_UiaRaiseStructureChangedEvent)
        {
            int rt[2] = { BURIN_UIA_APPEND_RUNTIME_ID, (int)surface_id };
            (void)g_pfn_UiaRaiseStructureChangedEvent(
                &root_ref->simple_iface,
                BURIN_UIA_STRUCTURE_CHILDREN_INVALIDATED,
                rt,
                2
            );
        }
        burin_uia_root_release(&root_ref->simple_iface);
    }
    if (focus_changed) {
        burin_raise_uia_focus_if_listening(surface_id);
    }
    return 1;
}

uint32_t burin_win32_get_focused_surface_action(uint32_t surface_id) {
    uint32_t focused = 0U;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) focused = slot->action_surface.focused_action_id;
    ReleaseSRWLockExclusive(&g_uia_lock);
    return focused;
}

uint64_t burin_win32_get_surface_action_generation(uint32_t surface_id) {
    uint64_t gen = 0ULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) gen = slot->action_surface.generation;
    ReleaseSRWLockExclusive(&g_uia_lock);
    return gen;
}

uint32_t burin_win32_navigate_surface_action(uint32_t surface_id, int delta) {
    uint32_t next_id = 0U;
    int changed = 0;
    HWND hwnd = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        uint32_t prev = slot->action_surface.focused_action_id;
        next_id = burin_win32_action_surface_navigate(&slot->action_surface, delta);
        if (next_id != 0U) {
            slot->action_focus_explicit = 1;
        }
        changed = (next_id != prev) ? 1 : 0;
        hwnd = slot->hwnd;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (changed) {
        burin_raise_uia_focus_if_listening(surface_id);
        if (hwnd) InvalidateRect(hwnd, NULL, FALSE);
    }
    return next_id;
}

int burin_win32_focus_surface_action(uint32_t surface_id, uint32_t action_id) {
    int ok = 0;
    int changed = 0;
    HWND hwnd = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        uint32_t prev = slot->action_surface.focused_action_id;
        ok = burin_win32_action_surface_focus_by_id(&slot->action_surface, action_id);
        if (ok) {
            slot->action_focus_explicit = 1;
        }
        changed = (ok && action_id != prev) ? 1 : 0;
        hwnd = slot->hwnd;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (changed) {
        burin_raise_uia_focus_if_listening(surface_id);
        if (hwnd) InvalidateRect(hwnd, NULL, FALSE);
    }
    return ok;
}

int burin_win32_invoke_surface_action(uint32_t surface_id, uint32_t action_id, uint8_t source) {
    int ok = 0;
    HWND hwnd = NULL;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot && burin_win32_action_surface_invoke_by_id(&slot->action_surface, action_id, source)) {
        ok = 1;
        slot->action_focus_explicit = 1;
        hwnd = slot->hwnd;
        size_t sidx = burin_slot_index_of(slot);
        burin_ensure_slot_uia_providers_locked(sidx);
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (!ok) return 0;
    if (hwnd) {
        (void)PostMessageW(hwnd, BURIN_WM_ACTION_WAKE, (WPARAM)surface_id, (LPARAM)action_id);
        InvalidateRect(hwnd, NULL, FALSE);
    }
    return 1;
}

int burin_win32_invoke_focused_surface_action(uint32_t surface_id, uint8_t source) {
    uint32_t focused = burin_win32_get_focused_surface_action(surface_id);
    if (focused == 0U) return 0;
    return burin_win32_invoke_surface_action(surface_id, focused, source);
}

int burin_win32_invoke_surface_action_at_point(uint32_t surface_id, float logical_x, float logical_y) {
    int ok = 0;
    HWND hwnd = NULL;
    uint32_t aid = 0U;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot && burin_win32_action_surface_invoke_at_point(&slot->action_surface, logical_x, logical_y)) {
        ok = 1;
        slot->action_focus_explicit = 1;
        hwnd = slot->hwnd;
        aid = slot->action_surface.focused_action_id;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (!ok) return 0;
    if (hwnd) {
        (void)PostMessageW(hwnd, BURIN_WM_ACTION_WAKE, (WPARAM)surface_id, (LPARAM)aid);
        InvalidateRect(hwnd, NULL, FALSE);
    }
    return 1;
}

void burin_win32_set_surface_keyboard_actions_enabled(uint32_t surface_id, int enabled) {
    int focus_changed = 0;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        slot->keyboard_actions_enabled = enabled ? 1 : 0;
        slot->suppress_next_char = 0;
        slot->consumed_keydown_vk = 0U;
        if (slot->keyboard_actions_enabled) {
            if (slot->action_surface.focused_action_id == 0U) {
                for (size_t i = 0; i < slot->action_surface.count; ++i) {
                    if (slot->action_surface.items[i].enabled) {
                        slot->action_surface.focused_action_id = slot->action_surface.items[i].action_id;
                        burin_win32_action_surface_sync_focus_flags(&slot->action_surface);
                        focus_changed = slot->is_focused ? 1 : 0;
                        break;
                    }
                }
            }
        } else {
            slot->action_focus_explicit = 0;
            slot->action_surface.focused_action_id = 0U;
            burin_win32_action_surface_sync_focus_flags(&slot->action_surface);
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    if (focus_changed) {
        burin_raise_uia_focus_if_listening(surface_id);
    }
}

int burin_win32_poll_surface_action(uint32_t surface_id, BurinWin32ActionEvent *out_event) {
    if (!out_event) return 0;
    int got = 0;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        slot->client_polls_actions = 1;
        got = burin_win32_action_surface_poll_validated(&slot->action_surface, out_event);
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    if (got) {
        burin_raise_uia_invoked_if_listening(out_event->surface_id, out_event->action_id);
    }
    return got;
}

static int burin_surface_action_target_still_valid(
    uint32_t surface_id,
    uint64_t expected_epoch,
    uint32_t action_id,
    float    *inout_x,
    float    *inout_y
) {
    int ok = 0;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot && slot->active && !slot->pending_destroy && slot->surface_epoch == expected_epoch) {
        float rx = 0.0f;
        float ry = 0.0f;
        if (burin_win32_action_surface_resolve_unhidden_point(
                &slot->action_surface,
                action_id,
                *inout_x,
                *inout_y,
                1,
                &rx,
                &ry))
        {
            *inout_x = rx;
            *inout_y = ry;
            ok = 1;
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    return ok;
}

int burin_win32_forward_action_to_input(const BurinWin32ActionEvent *ev) {
    if (!ev || ev->surface_id == 0U || ev->action_id == 0U) return 0;

    uint64_t start_epoch = 0ULL;
    float lx = ev->logical_x;
    float ly = ev->logical_y;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(ev->surface_id);
    if (slot && slot->active && !slot->pending_destroy) {
        start_epoch = slot->surface_epoch;
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (start_epoch == 0ULL) return 0;
    if (!burin_surface_action_target_still_valid(ev->surface_id, start_epoch, ev->action_id, &lx, &ly)) {
        return 0;
    }

    if (ev->surface_id == 1U) {
        burin_send_pointer(BURIN_POINTER_MOVE, 0U, lx, ly);
    }
    burin_forward_etch_input(ev->surface_id, BURIN_INPUT_POINTER_MOVE, 0U, lx, ly, 0.0f, 0.0f, 0U, NULL, 0U);

    if (!burin_surface_action_target_still_valid(ev->surface_id, start_epoch, ev->action_id, &lx, &ly)) {
        return 0;
    }
    if (ev->surface_id == 1U) {
        burin_send_pointer(BURIN_POINTER_DOWN, 1U, lx, ly);
    }
    burin_forward_etch_input(ev->surface_id, BURIN_INPUT_POINTER_DOWN, 1U, lx, ly, 0.0f, 0.0f, 0U, NULL, 0U);

    if (!burin_surface_action_target_still_valid(ev->surface_id, start_epoch, ev->action_id, &lx, &ly)) {
        return 0;
    }
    if (ev->surface_id == 1U) {
        burin_send_pointer(BURIN_POINTER_UP, 1U, lx, ly);
    }
    burin_forward_etch_input(ev->surface_id, BURIN_INPUT_POINTER_UP, 1U, lx, ly, 0.0f, 0.0f, 0U, NULL, 0U);
    return 1;
}

void *burin_win32_get_surface_uia_root_provider(uint32_t surface_id) {
    void *prov = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        size_t sidx = burin_slot_index_of(slot);
        burin_ensure_slot_uia_providers_locked(sidx);
        if (g_uia_providers[sidx].root) {
            burin_uia_root_addref(&g_uia_providers[sidx].root->simple_iface);
            prov = &g_uia_providers[sidx].root->simple_iface;
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    return prov;
}

void *burin_win32_get_surface_uia_action_provider(uint32_t surface_id, uint32_t action_id) {
    if (action_id == 0U) return NULL;
    void *prov = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (slot) {
        size_t sidx = burin_slot_index_of(slot);
        burin_ensure_slot_uia_providers_locked(sidx);
        for (size_t i = 0; i < slot->action_surface.count; ++i) {
            if (slot->action_surface.items[i].action_id == action_id &&
                g_uia_providers[sidx].active_items[i] != NULL)
            {
                burin_uia_item_addref(&g_uia_providers[sidx].active_items[i]->simple_iface);
                prov = &g_uia_providers[sidx].active_items[i]->simple_iface;
                break;
            }
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);
    return prov;
}

/* Stubbed C11 self-test exercising the header state machine and UIA COM provider vtables
 * (NavigateDirection traversal, refcounting, retirement across action removal & surface epoch
 * rotation, default-mode focus reporting, and hit-testing). Returns 1 on pass, 0 on failure. */
int burin_win32_uia_provider_run_self_test(void) {
    if (!burin_win32_action_surface_run_self_test()) return 0;

    const size_t sidx = BURIN_WIN32_MAX_SURFACES - 1U;
    const uint32_t test_sid = 777U;

    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = &g_surfaces[sidx];
    if (slot->active) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return 0;
    }
    memset(slot, 0, sizeof(*slot));
    slot->active = 1;
    slot->surface_id = test_sid;
    slot->width = 320U;
    slot->height = 240U;
    slot->logical_width = 320U;
    slot->logical_height = 240U;
    slot->scale = 1.0f;
    slot->is_focused = 0;
    slot->keyboard_actions_enabled = 0;
    slot->action_focus_explicit = 0;
    slot->surface_epoch = g_next_surface_epoch++;
    burin_win32_action_surface_init(&slot->action_surface, test_sid);
    ReleaseSRWLockExclusive(&g_uia_lock);

    BurinWin32ActionDesc acts[2] = {
        { .action_id = 101U, .label_utf8 = "Alpha", .enabled = 1U, .x = 10.0f, .y = 20.0f, .width = 100.0f, .height = 30.0f },
        { .action_id = 102U, .label_utf8 = "Beta", .enabled = 0U, .x = 10.0f, .y = 60.0f, .width = 100.0f, .height = 30.0f },
    };
    if (!burin_win32_publish_surface_actions(test_sid, acts, 2U)) return 0;
    /* In default mode (keyboard_actions_enabled == 0), publish must not auto-focus. */
    if (burin_win32_get_focused_surface_action(test_sid) != 0U) return 0;

    BurinUiaRootSubIface *root_simple =
        (BurinUiaRootSubIface *)burin_win32_get_surface_uia_root_provider(test_sid);
    if (!root_simple) return 0;
    const BurinUiaSimpleVtbl *root_svtbl = (const BurinUiaSimpleVtbl *)root_simple->lpVtbl;

    BurinUiaRootSubIface *root_frag = NULL;
    if (root_svtbl->QueryInterface(root_simple, &BURIN_IID_IRawElementProviderFragment, (void **)&root_frag) != S_OK || !root_frag) {
        root_svtbl->Release(root_simple);
        return 0;
    }
    const BurinUiaFragmentVtbl *root_fvtbl = (const BurinUiaFragmentVtbl *)root_frag->lpVtbl;

    /* Navigate FirstChild (3) -> item 101, then NextSibling (1) -> item 102. */
    BurinUiaItemSubIface *child1 = NULL;
    if (root_fvtbl->Navigate(root_frag, BURIN_UIA_NAV_FIRST_CHILD, (void **)&child1) != S_OK || !child1) return 0;
    const BurinUiaFragmentVtbl *item_fvtbl = (const BurinUiaFragmentVtbl *)child1->lpVtbl;

    BurinUiaItemSubIface *child2 = NULL;
    if (item_fvtbl->Navigate(child1, BURIN_UIA_NAV_NEXT_SIBLING, (void **)&child2) != S_OK || !child2) return 0;

    /* Disabled item 102 must return BURIN_UIA_E_ELEMENTNOTENABLED on Invoke. */
    BurinUiaItemSubIface *inv2 = NULL;
    if (item_fvtbl->QueryInterface(child2, &BURIN_IID_IInvokeProvider, (void **)&inv2) != S_OK || !inv2) return 0;
    const BurinUiaInvokeVtbl *inv_vtbl = (const BurinUiaInvokeVtbl *)inv2->lpVtbl;
    if (inv_vtbl->Invoke(inv2) != BURIN_UIA_E_ELEMENTNOTENABLED) return 0;

    /* Enabled item 101 Invoke queues an event and polls cleanly. */
    BurinUiaItemSubIface *inv1 = NULL;
    if (item_fvtbl->QueryInterface(child1, &BURIN_IID_IInvokeProvider, (void **)&inv1) != S_OK || !inv1) return 0;
    if (inv_vtbl->Invoke(inv1) != S_OK) return 0;
    BurinWin32ActionEvent polled;
    if (!burin_win32_poll_surface_action(test_sid, &polled) || polled.action_id != 101U) return 0;

    /* Remove item 101 and verify retained inv1 returns BURIN_UIA_E_ELEMENTNOTAVAILABLE. */
    BurinWin32ActionDesc acts_only2[1] = {
        { .action_id = 102U, .label_utf8 = "Beta", .enabled = 1U, .x = 10.0f, .y = 60.0f, .width = 100.0f, .height = 30.0f },
    };
    if (!burin_win32_publish_surface_actions(test_sid, acts_only2, 1U)) return 0;
    if (inv_vtbl->Invoke(inv1) != BURIN_UIA_E_ELEMENTNOTAVAILABLE) return 0;

    inv_vtbl->Release(inv1);
    inv_vtbl->Release(inv2);
    item_fvtbl->Release(child1);
    item_fvtbl->Release(child2);
    root_fvtbl->Release(root_frag);
    root_svtbl->Release(root_simple);

    AcquireSRWLockExclusive(&g_uia_lock);
    slot->surface_epoch = g_next_surface_epoch++;
    burin_retire_slot_uia_providers_locked(sidx);
    burin_win32_action_surface_deinit(&slot->action_surface);
    memset(slot, 0, sizeof(*slot));
    ReleaseSRWLockExclusive(&g_uia_lock);
    return 1;
}

/* Consumes a posted `BURIN_WM_UIA_SET_FOCUS` message (`wp` = sequence, `lp` = generation).
 * Rejects stale sequences without clearing a newer pending request, and revalidates after
 * `SetFocus(hwnd)` returns so a nested message dispatch during `SetFocus` cannot be overwritten
 * by an older request resuming afterward. Returns 1 if focus was applied, 0 if rejected/stale. */
BURIN_WIN32_INTERNAL int burin_consume_uia_focus_message(
    BurinWin32SurfaceSlot *slot,
    WPARAM                 wp,
    LPARAM                 lp,
    int                    call_win32_set_focus
) {
    if (!slot) return 0;
    int valid = 0;
    uint32_t req_seq = (uint32_t)wp;
    uint64_t req_epoch = 0ULL;
    uint64_t req_gen = 0ULL;
    uint32_t aid = 0U;
    uint32_t sid = 0U;
    HWND hwnd = NULL;

    AcquireSRWLockExclusive(&g_uia_lock);
    if (slot->active && !slot->pending_destroy && slot->has_pending_uia_focus &&
        slot->pending_uia_focus_seq == req_seq)
    {
        req_epoch = slot->pending_uia_focus_epoch;
        req_gen   = slot->pending_uia_focus_gen;
        aid       = slot->pending_uia_focus_action_id;
        sid       = slot->surface_id;
        hwnd      = slot->hwnd;
        if (slot->surface_epoch == req_epoch &&
            slot->action_surface.generation == req_gen &&
            (LPARAM)req_gen == lp)
        {
            if (aid == 0U) {
                valid = 1;
            } else {
                const BurinWin32ActionItemSlot *item =
                    burin_win32_action_surface_find(&slot->action_surface, aid);
                if (item && item->enabled) {
                    valid = 1;
                }
            }
        }
        if (!valid) {
            slot->has_pending_uia_focus = 0;
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (!valid) return 0;

#if !defined(BURIN_TRAY_HEADLESS)
    if (call_win32_set_focus && hwnd) {
        SetFocus(hwnd);
    }
#else
    (void)call_win32_set_focus;
    (void)hwnd;
#endif

    int still_current = 0;
    AcquireSRWLockExclusive(&g_uia_lock);
    if (slot->active && !slot->pending_destroy &&
        slot->has_pending_uia_focus &&
        slot->pending_uia_focus_seq == req_seq &&
        slot->uia_focus_seq == req_seq &&
        slot->surface_epoch == req_epoch &&
        slot->action_surface.generation == req_gen)
    {
        slot->has_pending_uia_focus = 0;
        if (aid == 0U) {
            still_current = 1;
        } else {
            const BurinWin32ActionItemSlot *item =
                burin_win32_action_surface_find(&slot->action_surface, aid);
            if (item && item->enabled) {
                still_current = 1;
            }
        }
    }
    ReleaseSRWLockExclusive(&g_uia_lock);

    if (!still_current) return 0;
    if (aid != 0U) {
        (void)burin_win32_focus_surface_action(sid, aid);
    }
    return 1;
}

/* Alias / extended entry point for C11 test runners (also exercises stale UIA focus sequence check). */
int burin_win32_uia_run_self_test(void) {
    if (!burin_win32_uia_provider_run_self_test()) return 0;

    /* Verify monotonic UIA focus sequence check prevents stale posted messages from dropping newer requests. */
    const size_t sidx = BURIN_WIN32_MAX_SURFACES - 1U;
    const uint32_t test_sid = 778U;
    AcquireSRWLockExclusive(&g_uia_lock);
    BurinWin32SurfaceSlot *slot = &g_surfaces[sidx];
    if (slot->active) {
        ReleaseSRWLockExclusive(&g_uia_lock);
        return 0;
    }
    memset(slot, 0, sizeof(*slot));
    slot->active = 1;
    slot->surface_id = test_sid;
    slot->hwnd = (HWND)(uintptr_t)0x1234U;
    slot->width = 320U;
    slot->height = 240U;
    slot->logical_width = 320U;
    slot->logical_height = 240U;
    slot->scale = 1.0f;
    slot->surface_epoch = g_next_surface_epoch++;
    burin_win32_action_surface_init(&slot->action_surface, test_sid);
    ReleaseSRWLockExclusive(&g_uia_lock);

    BurinWin32ActionDesc acts[2] = {
        { .action_id = 201U, .label_utf8 = "One", .enabled = 1U, .x = 10.0f, .y = 10.0f, .width = 80.0f, .height = 24.0f },
        { .action_id = 202U, .label_utf8 = "Two", .enabled = 1U, .x = 10.0f, .y = 44.0f, .width = 80.0f, .height = 24.0f },
    };
    if (!burin_win32_publish_surface_actions(test_sid, acts, 2U)) return 0;
    uint64_t gen1 = burin_win32_get_surface_action_generation(test_sid);

    BurinUiaItemSubIface *item1_simple =
        (BurinUiaItemSubIface *)burin_win32_get_surface_uia_action_provider(test_sid, 201U);
    BurinUiaItemSubIface *item2_simple =
        (BurinUiaItemSubIface *)burin_win32_get_surface_uia_action_provider(test_sid, 202U);
    if (!item1_simple || !item2_simple) return 0;
    const BurinUiaSimpleVtbl *sv1 = (const BurinUiaSimpleVtbl *)item1_simple->lpVtbl;
    const BurinUiaSimpleVtbl *sv2 = (const BurinUiaSimpleVtbl *)item2_simple->lpVtbl;

    BurinUiaItemSubIface *frag1 = NULL;
    BurinUiaItemSubIface *frag2 = NULL;
    if (sv1->QueryInterface(item1_simple, &BURIN_IID_IRawElementProviderFragment, (void **)&frag1) != S_OK || !frag1) return 0;
    if (sv2->QueryInterface(item2_simple, &BURIN_IID_IRawElementProviderFragment, (void **)&frag2) != S_OK || !frag2) return 0;
    const BurinUiaFragmentVtbl *fv1 = (const BurinUiaFragmentVtbl *)frag1->lpVtbl;
    const BurinUiaFragmentVtbl *fv2 = (const BurinUiaFragmentVtbl *)frag2->lpVtbl;

    if (fv1->SetFocus(frag1) != S_OK) return 0;
    uint32_t seq1 = slot->pending_uia_focus_seq;
    if (fv2->SetFocus(frag2) != S_OK) return 0;
    uint32_t seq2 = slot->pending_uia_focus_seq;
    if (seq1 == 0U || seq2 == seq1 || slot->pending_uia_focus_action_id != 202U || !slot->has_pending_uia_focus) {
        return 0;
    }

    /* Deliver stale message seq1 while seq2 is pending: must be discarded without clearing seq2 or focusing 201. */
    if (burin_consume_uia_focus_message(slot, (WPARAM)seq1, (LPARAM)gen1, 0) != 0) return 0;
    if (!slot->has_pending_uia_focus || slot->pending_uia_focus_seq != seq2 || slot->pending_uia_focus_action_id != 202U) {
        return 0;
    }
    if (burin_win32_get_focused_surface_action(test_sid) != 0U) return 0;

    /* Deliver current message seq2: must consume pending request and focus action 202. */
    if (burin_consume_uia_focus_message(slot, (WPARAM)seq2, (LPARAM)gen1, 0) != 1) return 0;
    if (slot->has_pending_uia_focus || burin_win32_get_focused_surface_action(test_sid) != 202U) {
        return 0;
    }

    fv2->Release(frag2);
    fv1->Release(frag1);
    sv2->Release(item2_simple);
    sv1->Release(item1_simple);

    AcquireSRWLockExclusive(&g_uia_lock);
    slot->surface_epoch = g_next_surface_epoch++;
    burin_uia_retire_surface_providers(slot->surface_id, 1);
    burin_win32_action_surface_deinit(&slot->action_surface);
    memset(slot, 0, sizeof(*slot));
    ReleaseSRWLockExclusive(&g_uia_lock);
    return 1;
}
