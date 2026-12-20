// Private UI Automation provider for a component BUTTON. Delegate its native
// properties (including the authored window text) to the HWND host provider.
#include <initguid.h>
#include <uiautomation.h>

enum { SET_DISCLOSURE = WM_APP + 1 };

typedef struct {
    IRawElementProviderSimple simple;
    IExpandCollapseProvider pattern;
    LONG refs, expanded;
    HWND button;
    HMODULE core;
} Disclosure;

static ULONG WINAPI disclosure_add(IRawElementProviderSimple *self) {
    return InterlockedIncrement(&((Disclosure *)self)->refs);
}

static ULONG WINAPI disclosure_release(IRawElementProviderSimple *self) {
    Disclosure *d = (Disclosure *)self;
    ULONG refs = InterlockedDecrement(&d->refs);
    if (!refs) {
        FreeLibrary(d->core);
        free(d);
    }
    return refs;
}

static HRESULT WINAPI disclosure_query(IRawElementProviderSimple *self, REFIID iid, void **out) {
    static const IID unknown = {0, 0, 0, {0xc0,0,0,0,0,0,0,0x46}};
    if (IsEqualIID(iid, &unknown) || IsEqualIID(iid, &IID_IRawElementProviderSimple))
        *out = self;
    else if (IsEqualIID(iid, &IID_IExpandCollapseProvider))
        *out = &((Disclosure *)self)->pattern;
    else {
        *out = NULL;
        return E_NOINTERFACE;
    }
    disclosure_add(self);
    return S_OK;
}

static HRESULT WINAPI disclosure_options(IRawElementProviderSimple *self, enum ProviderOptions *out) {
    (void)self;
    *out = ProviderOptions_ServerSideProvider;
    return S_OK;
}

static HRESULT WINAPI disclosure_pattern(IRawElementProviderSimple *self, PATTERNID id, IUnknown **out) {
    *out = NULL;
    if (id == UIA_ExpandCollapsePatternId) {
        disclosure_add(self);
        *out = (IUnknown *)&((Disclosure *)self)->pattern;
    }
    return S_OK;
}

static HRESULT WINAPI disclosure_property(IRawElementProviderSimple *self, PROPERTYID id, VARIANT *out) {
    (void)self;
    ZeroMemory(out, sizeof *out);
    if (id == UIA_ControlTypePropertyId) {
        out->vt = VT_I4;
        out->lVal = UIA_ButtonControlTypeId;
    }
    return S_OK;
}

// Load on demand so standalone adapters need no additional import library.
#define UIA_PROC(d, name) ((__typeof__(&name))GetProcAddress((d)->core, #name))
static HRESULT WINAPI disclosure_host(IRawElementProviderSimple *self, IRawElementProviderSimple **out) {
    Disclosure *d = (Disclosure *)self;
    *out = NULL;
    if (InterlockedCompareExchange(&d->expanded, 0, 0) < 0) return UIA_E_ELEMENTNOTAVAILABLE;
    return UIA_PROC(d, UiaHostProviderFromHwnd)(d->button, out);
}

static Disclosure *disclosure_owner(IExpandCollapseProvider *self) {
    return CONTAINING_RECORD(self, Disclosure, pattern);
}

static HRESULT WINAPI pattern_query(IExpandCollapseProvider *self, REFIID iid, void **out) {
    return disclosure_query(&disclosure_owner(self)->simple, iid, out);
}

static ULONG WINAPI pattern_add(IExpandCollapseProvider *self) {
    return disclosure_add(&disclosure_owner(self)->simple);
}

static ULONG WINAPI pattern_release(IExpandCollapseProvider *self) {
    return disclosure_release(&disclosure_owner(self)->simple);
}

static HRESULT WINAPI pattern_state(IExpandCollapseProvider *self, enum ExpandCollapseState *out) {
    LONG state = InterlockedCompareExchange(&disclosure_owner(self)->expanded, 0, 0);
    if (state < 0) return UIA_E_ELEMENTNOTAVAILABLE;
    *out = state ? ExpandCollapseState_Expanded : ExpandCollapseState_Collapsed;
    return S_OK;
}

static HRESULT set_expanded(IExpandCollapseProvider *self, BOOL expanded) {
    Disclosure *d = disclosure_owner(self);
    if (InterlockedCompareExchange(&d->expanded, 0, 0) < 0) return UIA_E_ELEMENTNOTAVAILABLE;
    // Only the window thread may inspect the current projection and activate.
    SendMessageW(d->button, SET_DISCLOSURE, expanded, (LPARAM)d);
    LONG state = InterlockedCompareExchange(&d->expanded, 0, 0);
    if (state < 0) return UIA_E_ELEMENTNOTAVAILABLE;
    return state == expanded ? S_OK : UIA_E_INVALIDOPERATION;
}

static HRESULT WINAPI pattern_expand(IExpandCollapseProvider *self) { return set_expanded(self, TRUE); }
static HRESULT WINAPI pattern_collapse(IExpandCollapseProvider *self) { return set_expanded(self, FALSE); }

static Disclosure *new_disclosure(HWND button, int expanded) {
    static IRawElementProviderSimpleVtbl simple = {
        disclosure_query, disclosure_add, disclosure_release, disclosure_options,
        disclosure_pattern, disclosure_property, disclosure_host
    };
    static IExpandCollapseProviderVtbl pattern = {
        pattern_query, pattern_add, pattern_release, pattern_expand, pattern_collapse, pattern_state
    };
    Disclosure *d = calloc(1, sizeof *d);
    if (!d) return NULL;
    d->core = LoadLibraryExW(L"uiautomationcore.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    d->simple.lpVtbl = &simple;
    d->pattern.lpVtbl = &pattern;
    d->refs = 1;
    d->button = button;
    d->expanded = expanded;
    if (!d->core || !UIA_PROC(d, UiaHostProviderFromHwnd) || !UIA_PROC(d, UiaReturnRawElementProvider)) {
        disclosure_release(&d->simple);
        return NULL;
    }
    return d;
}

static void update_disclosure(Disclosure *d, int expanded) {
    LONG old = InterlockedExchange(&d->expanded, expanded);
    if (old == expanded) return;
    if (expanded < 0) {
        if (UIA_PROC(d, UiaDisconnectProvider)) UIA_PROC(d, UiaDisconnectProvider)(&d->simple);
        disclosure_release(&d->simple);
    } else if (UIA_PROC(d, UiaRaiseAutomationPropertyChangedEvent)) {
        VARIANT before = {.vt = VT_I4}, after = {.vt = VT_I4};
        before.lVal = old;
        after.lVal = expanded;
        UIA_PROC(d, UiaRaiseAutomationPropertyChangedEvent)(&d->simple,
            UIA_ExpandCollapseExpandCollapseStatePropertyId, before, after);
    }
}
