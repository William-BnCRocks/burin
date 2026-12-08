// Monitor-aware tray placement, work-area anchoring, and Win32 system tray icon/menu helpers.
// Included as a unity TU by `hosts/windows/burin_win32_host.c` unless `BURIN_WIN32_SEPARATE_TUS` is defined.

#include "burin_win32_internal.h"

BURIN_WIN32_INTERNAL void burin_ensure_shcore(void) {
    if (g_shcore_probed) return;
    g_shcore_probed = TRUE;
    g_shcore_mod = LoadLibraryExW(L"shcore.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!g_shcore_mod) return;
    g_pfn_GetDpiForMonitor =
        (PFN_GetDpiForMonitor)(void *)GetProcAddress(g_shcore_mod, "GetDpiForMonitor");
}


BURIN_WIN32_INTERNAL void burin_ensure_shell32(void) {
    if (g_shell32_probed) return;
    g_shell32_probed = TRUE;
    g_shell32_mod = LoadLibraryW(L"shell32.dll");
    if (!g_shell32_mod) return;
    g_pfn_Shell_NotifyIconW =
        (PFN_Shell_NotifyIconW)(void *)GetProcAddress(g_shell32_mod, "Shell_NotifyIconW");
}


BURIN_WIN32_INTERNAL float burin_query_window_dpi_scale(HWND hwnd) {
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (user32) {
        PFN_GetDpiForWindow pfn =
            (PFN_GetDpiForWindow)(void *)GetProcAddress(user32, "GetDpiForWindow");
        if (pfn && hwnd) {
            UINT dpi = pfn(hwnd);
            if (dpi >= 48U) {
                return burin_win32_sanitize_scale((float)dpi / 96.0f);
            }
        }
    }
    return 1.0f;
}

BURIN_WIN32_INTERNAL float burin_query_primary_monitor_dpi_scale(HMONITOR hmon, HWND fallback_hwnd) {
    burin_ensure_shcore();
    if (g_pfn_GetDpiForMonitor && hmon) {
        UINT dpi_x = 96U;
        UINT dpi_y = 96U;
        /* MDT_EFFECTIVE_DPI = 0 */
        if (g_pfn_GetDpiForMonitor(hmon, 0, &dpi_x, &dpi_y) == 0) {
            if (dpi_x >= 48U) {
                return burin_win32_sanitize_scale((float)dpi_x / 96.0f);
            }
        }
    }
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (user32) {
        PFN_GetDpiForSystem pfn_sys =
            (PFN_GetDpiForSystem)(void *)GetProcAddress(user32, "GetDpiForSystem");
        if (pfn_sys) {
            UINT sys_dpi = pfn_sys();
            if (sys_dpi >= 48U) {
                return burin_win32_sanitize_scale((float)sys_dpi / 96.0f);
            }
        }
    }
    return burin_query_window_dpi_scale(fallback_hwnd);
}

BURIN_WIN32_INTERNAL void burin_query_primary_monitor_work_area_and_scale(
    BurinWin32Rect *out_work_area,
    float          *out_scale,
    HWND            fallback_hwnd
) {
    POINT pt_zero;
    pt_zero.x = 0;
    pt_zero.y = 0;
    HMONITOR hmon = MonitorFromPoint(pt_zero, MONITOR_DEFAULTTOPRIMARY);
    MONITORINFO mi;
    memset(&mi, 0, sizeof(mi));
    mi.cbSize = sizeof(mi);
    if (hmon && GetMonitorInfoW(hmon, &mi) &&
        mi.rcWork.right > mi.rcWork.left && mi.rcWork.bottom > mi.rcWork.top)
    {
        out_work_area->left   = (int32_t)mi.rcWork.left;
        out_work_area->top    = (int32_t)mi.rcWork.top;
        out_work_area->right  = (int32_t)mi.rcWork.right;
        out_work_area->bottom = (int32_t)mi.rcWork.bottom;
    } else {
        RECT rc_work;
        memset(&rc_work, 0, sizeof(rc_work));
        if (SystemParametersInfoW(SPI_GETWORKAREA, 0, &rc_work, 0) &&
            rc_work.right > rc_work.left && rc_work.bottom > rc_work.top)
        {
            out_work_area->left   = (int32_t)rc_work.left;
            out_work_area->top    = (int32_t)rc_work.top;
            out_work_area->right  = (int32_t)rc_work.right;
            out_work_area->bottom = (int32_t)rc_work.bottom;
        } else {
            int cx = GetSystemMetrics(SM_CXSCREEN);
            int cy = GetSystemMetrics(SM_CYSCREEN);
            out_work_area->left   = 0;
            out_work_area->top    = 0;
            out_work_area->right  = (cx > 0) ? (int32_t)cx : 1920;
            out_work_area->bottom = (cy > 0) ? (int32_t)cy : 1080;
        }
    }
    *out_scale = burin_query_primary_monitor_dpi_scale(hmon, fallback_hwnd);
}

int burin_win32_compute_primary_work_area_placement(
    const BurinWin32Rect   *primary_work_area,
    float                   primary_scale,
    uint32_t                logical_width,
    uint32_t                logical_height,
    uint32_t                logical_inset_px,
    BurinWin32TrayPlacement *out_placement
) {
    return burin_win32_compute_primary_work_area_placement_inline(
        primary_work_area,
        primary_scale,
        logical_width,
        logical_height,
        logical_inset_px,
        out_placement
    );
}

int burin_win32_resolve_multi_monitor_primary_placement(
    const BurinWin32MonitorDesc *monitors,
    size_t                       monitor_count,
    int32_t                      pointer_x,
    int32_t                      pointer_y,
    uint32_t                     logical_width,
    uint32_t                     logical_height,
    uint32_t                     logical_inset_px,
    BurinWin32TrayPlacement     *out_placement
) {
    return burin_win32_resolve_multi_monitor_primary_placement_inline(
        monitors,
        monitor_count,
        pointer_x,
        pointer_y,
        logical_width,
        logical_height,
        logical_inset_px,
        out_placement
    );
}


/* System Tray Icon & Context Menu Helpers (Shell_NotifyIconW / TrackPopupMenuEx) */
int burin_win32_tray_init(HWND hwnd, uint32_t tray_id, const char *tooltip_utf8) {
    if (!hwnd) return 0;
    burin_ensure_shell32();
    if (!g_pfn_Shell_NotifyIconW) return 0;
    if (g_msg_taskbar_created == 0) {
        g_msg_taskbar_created = RegisterWindowMessageW(L"TaskbarCreated");
    }

    memset(&g_tray_nid, 0, sizeof(g_tray_nid));
    g_tray_nid.cbSize           = sizeof(g_tray_nid);
    g_tray_nid.hWnd             = hwnd;
    g_tray_nid.uID              = (UINT)tray_id;
    g_tray_nid.uFlags           = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    g_tray_nid.uCallbackMessage = BURIN_WM_TRAYICON;
    g_tray_nid.hIcon            = LoadIconW(NULL, MAKEINTRESOURCEW(32512)); /* IDI_APPLICATION */

    if (tooltip_utf8) {
        burin_utf8_to_utf16_slice(
            (const uint8_t *)tooltip_utf8,
            strlen(tooltip_utf8),
            g_tray_nid.szTip,
            sizeof(g_tray_nid.szTip) / sizeof(WCHAR)
        );
    }

    DWORD action = g_tray_active ? NIM_MODIFY : NIM_ADD;
    if (!g_pfn_Shell_NotifyIconW(action, &g_tray_nid)) {
        return 0;
    }
    g_tray_active = 1;
    return 1;
}

int burin_win32_tray_set_tooltip_utf8(const char *tooltip_utf8) {
    if (!g_tray_active || !g_pfn_Shell_NotifyIconW) return 0;
    if (tooltip_utf8) {
        burin_utf8_to_utf16_slice(
            (const uint8_t *)tooltip_utf8,
            strlen(tooltip_utf8),
            g_tray_nid.szTip,
            sizeof(g_tray_nid.szTip) / sizeof(WCHAR)
        );
    } else {
        g_tray_nid.szTip[0] = 0;
    }
    g_tray_nid.uFlags = NIF_TIP;
    return g_pfn_Shell_NotifyIconW(NIM_MODIFY, &g_tray_nid) ? 1 : 0;
}

int burin_win32_tray_set_menu(const BurinWin32TrayMenuItem *items, size_t item_count) {
    if (!items && item_count > 0) return 0;
    size_t count = item_count < BURIN_WIN32_MAX_TRAY_ITEMS ? item_count : BURIN_WIN32_MAX_TRAY_ITEMS;
    for (size_t i = 0; i < count; ++i) {
        g_tray_menu[i].id           = items[i].id;
        g_tray_menu[i].checked      = items[i].checked;
        g_tray_menu[i].enabled      = items[i].enabled;
        g_tray_menu[i].is_separator = items[i].is_separator;
        if (items[i].label_utf8) {
            burin_utf8_to_utf16_slice(
                (const uint8_t *)items[i].label_utf8,
                strlen(items[i].label_utf8),
                g_tray_menu[i].label_w,
                sizeof(g_tray_menu[i].label_w) / sizeof(WCHAR)
            );
        } else {
            g_tray_menu[i].label_w[0] = 0;
        }
    }
    g_tray_menu_count = count;
    return 1;
}

void burin_win32_tray_destroy(void) {
    if (g_tray_active && g_pfn_Shell_NotifyIconW) {
        g_pfn_Shell_NotifyIconW(NIM_DELETE, &g_tray_nid);
    }
    g_tray_active = 0;
}

BURIN_WIN32_INTERNAL void burin_show_tray_context_menu(HWND hwnd) {
    if (g_tray_menu_count == 0) return;
    HMENU hmenu = CreatePopupMenu();
    if (!hmenu) return;

    for (size_t i = 0; i < g_tray_menu_count; ++i) {
        if (g_tray_menu[i].is_separator) {
            AppendMenuW(hmenu, MF_SEPARATOR, 0, NULL);
        } else {
            UINT flags = MF_STRING;
            if (!g_tray_menu[i].enabled) flags |= MF_GRAYED | MF_DISABLED;
            if (g_tray_menu[i].checked) flags |= MF_CHECKED;
            AppendMenuW(hmenu, flags, (UINT_PTR)(BURIN_TRAY_CMD_BASE + i), g_tray_menu[i].label_w);
        }
    }

    POINT pt;
    GetCursorPos(&pt);
    SetForegroundWindow(hwnd);
    BOOL sel = TrackPopupMenuEx(
        hmenu,
        TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY,
        pt.x,
        pt.y,
        hwnd,
        NULL
    );
    PostMessageW(hwnd, WM_NULL, 0, 0);
    DestroyMenu(hmenu);

    if (sel >= (BOOL)BURIN_TRAY_CMD_BASE) {
        size_t idx = (size_t)((UINT)sel - BURIN_TRAY_CMD_BASE);
        if (idx < g_tray_menu_count && g_has_custom_callbacks && g_callbacks.on_tray_command) {
            g_callbacks.on_tray_command(g_user_data, g_tray_menu[idx].id);
        }
    }
}


BURIN_WIN32_INTERNAL void burin_decode_surface_options(
    const BurinWin32Config         *cfg,
    const BurinWin32SurfaceOptions *opts,
    int                            *out_light_dismiss,
    int                            *out_borderless,
    BurinWin32SurfaceAnchor        *out_anchor,
    uint32_t                       *out_inset_px,
    int                            *out_layered_alpha,
    int                            *out_demand_driven_timer,
    int                            *out_topmost
) {
    int raw_flags = cfg ? cfg->light_dismiss : 0;
    int is_light_dismiss = (raw_flags != 0) ? 1 : 0;
    int is_borderless = 0;
    int is_layered_alpha = 0;
    int is_demand_driven = 0;
    int is_topmost = 0;
    BurinWin32SurfaceAnchor anchor = BURIN_ANCHOR_DEFAULT;
    uint32_t inset_px = BURIN_DEFAULT_TRAY_INSET_PX;

    if (opts && opts->struct_size >= offsetof(BurinWin32SurfaceOptions, borderless) + sizeof(opts->borderless)) {
        if (opts->borderless) is_borderless = 1;
    }
    if (opts && opts->struct_size >= offsetof(BurinWin32SurfaceOptions, anchor) + sizeof(opts->anchor)) {
        if (opts->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) {
            anchor = BURIN_ANCHOR_PRIMARY_WORK_AREA_BR;
        } else {
            anchor = BURIN_ANCHOR_DEFAULT;
        }
    }
    if (opts && opts->struct_size >= offsetof(BurinWin32SurfaceOptions, anchor_inset_px) + sizeof(opts->anchor_inset_px)) {
        inset_px = (opts->anchor_inset_px > 0U) ? opts->anchor_inset_px : BURIN_DEFAULT_TRAY_INSET_PX;
    }
    if (opts && opts->struct_size >= offsetof(BurinWin32SurfaceOptions, layered_alpha) + sizeof(opts->layered_alpha)) {
        is_layered_alpha = opts->layered_alpha ? 1 : 0;
    }
    if (opts && opts->struct_size >= offsetof(BurinWin32SurfaceOptions, demand_driven_timer) + sizeof(opts->demand_driven_timer)) {
        is_demand_driven = opts->demand_driven_timer ? 1 : 0;
    }
    if (opts && opts->struct_size >= offsetof(BurinWin32SurfaceOptions, topmost) + sizeof(opts->topmost)) {
        is_topmost = opts->topmost ? 1 : 0;
    }

    if (is_light_dismiss || anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR || is_layered_alpha) {
        is_borderless = 1;
    }
    *out_light_dismiss = is_light_dismiss;
    *out_borderless    = is_borderless;
    *out_anchor        = anchor;
    *out_inset_px      = inset_px;
    if (out_layered_alpha)       *out_layered_alpha       = is_layered_alpha;
    if (out_demand_driven_timer) *out_demand_driven_timer = is_demand_driven;
    if (out_topmost)             *out_topmost             = is_topmost;
}


BURIN_WIN32_INTERNAL void burin_win32_sync_hwnd_styles(BurinWin32SurfaceSlot *slot, UINT *inout_swp_flags) {
    if (!slot || !slot->hwnd) return;
    int is_tray_popup = (slot->light_dismiss || slot->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) ? 1 : 0;
    int want_borderless = (slot->borderless || is_tray_popup || slot->layered_alpha) ? 1 : 0;
    int changed = 0;

    LONG_PTR cur_style = GetWindowLongPtrW(slot->hwnd, GWL_STYLE);
    LONG_PTR new_style = cur_style;
    if (want_borderless) {
        new_style = (cur_style & ~(LONG_PTR)WS_OVERLAPPEDWINDOW) | (LONG_PTR)WS_POPUP;
    } else {
        new_style = (cur_style & ~(LONG_PTR)WS_POPUP) | (LONG_PTR)WS_OVERLAPPEDWINDOW;
    }
    if (new_style != cur_style) {
        SetWindowLongPtrW(slot->hwnd, GWL_STYLE, new_style);
        changed = 1;
    }

    LONG_PTR cur_ex = GetWindowLongPtrW(slot->hwnd, GWL_EXSTYLE);
    LONG_PTR new_ex = cur_ex;
    int want_topmost = (is_tray_popup || slot->topmost) ? 1 : 0;
    if (is_tray_popup) {
        new_ex = (cur_ex & ~(LONG_PTR)WS_EX_APPWINDOW) | (LONG_PTR)WS_EX_TOOLWINDOW;
    } else {
        new_ex = (cur_ex & ~(LONG_PTR)WS_EX_TOOLWINDOW) | (LONG_PTR)WS_EX_APPWINDOW;
    }
    if (want_topmost) {
        new_ex |= (LONG_PTR)WS_EX_TOPMOST;
    } else {
        new_ex &= ~(LONG_PTR)WS_EX_TOPMOST;
    }
    if (slot->layered_alpha) {
        new_ex |= (LONG_PTR)WS_EX_LAYERED;
    } else {
        new_ex &= ~(LONG_PTR)WS_EX_LAYERED;
    }
    if (new_ex != cur_ex) {
        SetWindowLongPtrW(slot->hwnd, GWL_EXSTYLE, new_ex);
        changed = 1;
    }

    if (changed && inout_swp_flags) {
        *inout_swp_flags |= SWP_FRAMECHANGED;
    }
}

int burin_win32_configure_surface_anchor(
    uint32_t                        surface_id,
    const BurinWin32SurfaceOptions *opts
) {
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (!slot || !opts) return 0;
    if (opts->struct_size < offsetof(BurinWin32SurfaceOptions, borderless) + sizeof(opts->borderless)) {
        return 0;
    }

    int new_borderless = opts->borderless ? 1 : slot->light_dismiss;
    BurinWin32SurfaceAnchor new_anchor = slot->anchor;
    if (opts->struct_size >= offsetof(BurinWin32SurfaceOptions, anchor) + sizeof(opts->anchor)) {
        new_anchor = (opts->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR)
            ? BURIN_ANCHOR_PRIMARY_WORK_AREA_BR
            : BURIN_ANCHOR_DEFAULT;
    }
    int prev_layered = slot->layered_alpha;
    if (opts->struct_size >= offsetof(BurinWin32SurfaceOptions, layered_alpha) + sizeof(opts->layered_alpha)) {
        slot->layered_alpha = opts->layered_alpha ? 1 : 0;
    }
    if (opts->struct_size >= offsetof(BurinWin32SurfaceOptions, demand_driven_timer) + sizeof(opts->demand_driven_timer)) {
        slot->demand_driven_timer = opts->demand_driven_timer ? 1 : 0;
    }
    if (opts->struct_size >= offsetof(BurinWin32SurfaceOptions, topmost) + sizeof(opts->topmost)) {
        slot->topmost = opts->topmost ? 1 : 0;
    }
    if (prev_layered && !slot->layered_alpha) {
        burin_win32_release_layered_dib(slot);
    }
    if (new_anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR || slot->light_dismiss || slot->layered_alpha) {
        new_borderless = 1;
    }
    slot->borderless = new_borderless;
    slot->anchor     = new_anchor;

    if (opts->struct_size >= offsetof(BurinWin32SurfaceOptions, anchor_inset_px) + sizeof(opts->anchor_inset_px)) {
        slot->anchor_inset_px = (opts->anchor_inset_px > 0U)
            ? opts->anchor_inset_px
            : BURIN_DEFAULT_TRAY_INSET_PX;
    }
    burin_win32_sync_surface_timer(slot);
    if (slot->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) {
        return burin_win32_reposition_anchored_surface(surface_id);
    }
    if (slot->hwnd) {
        UINT swp_flags = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE;
        burin_win32_sync_hwnd_styles(slot, &swp_flags);
        int is_tray_popup = slot->light_dismiss ? 1 : 0;
        int want_topmost = 0;
        int include_zorder = 0;
        burin_win32_surface_resolve_zband_inline(
            is_tray_popup,
            slot->topmost,
            IsWindowVisible(slot->hwnd) ? 1 : 0,
            &want_topmost,
            &include_zorder
        );
        if (!include_zorder) {
            swp_flags |= SWP_NOZORDER;
        }
        (void)SetWindowPos(
            slot->hwnd,
            include_zorder ? (want_topmost ? HWND_TOPMOST : HWND_NOTOPMOST) : NULL,
            0, 0, 0, 0,
            swp_flags
        );
        RECT rc_client;
        if (GetClientRect(slot->hwnd, &rc_client)) {
            int64_t cw64 = (int64_t)rc_client.right - (int64_t)rc_client.left;
            int64_t ch64 = (int64_t)rc_client.bottom - (int64_t)rc_client.top;
            if (cw64 > 0 && ch64 > 0 &&
                cw64 <= (int64_t)BURIN_MAX_SURFACE_DIM &&
                ch64 <= (int64_t)BURIN_MAX_SURFACE_DIM) {
                uint32_t nw = (uint32_t)cw64;
                uint32_t nh = (uint32_t)ch64;
                if (slot->in_frame_callback) {
                    AcquireSRWLockExclusive(&g_uia_lock);
                    if (nw != slot->width || nh != slot->height) {
                        slot->pending_width = nw;
                        slot->pending_height = nh;
                    }
                    ReleaseSRWLockExclusive(&g_uia_lock);
                } else if (nw != slot->width || nh != slot->height) {
                    uint8_t *nbuf = (uint8_t *)realloc(slot->bgra, (size_t)nw * (size_t)nh * 4);
                    if (nbuf) {
                        memset(nbuf, 0, (size_t)nw * (size_t)nh * 4);
                        float sc = 1.0f;
                        AcquireSRWLockExclusive(&g_uia_lock);
                        slot->bgra = nbuf;
                        slot->width = nw;
                        slot->height = nh;
                        sc = slot->scale;
                        ReleaseSRWLockExclusive(&g_uia_lock);
                        if (slot->surface_id == 1U) {
                            burin_send_viewport(nw, nh, sc);
                        }
                        burin_send_etch_create_surface(slot->surface_id, nw, nh, sc);
                        InvalidateRect(slot->hwnd, NULL, FALSE);
                    }
                }
            }
        }
    }
    return 1;
}

int burin_win32_reposition_anchored_surface(uint32_t surface_id) {
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(surface_id);
    if (!slot || !slot->hwnd || slot->anchor != BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) return 0;
    if (slot->in_reposition) return 1;

    if (slot->in_frame_callback) {
        slot->pending_reposition = 1;
        return 1;
    }

    BurinWin32Rect wa;
    float primary_scale = 1.0f;
    BurinWin32TrayPlacement placement;
    burin_query_primary_monitor_work_area_and_scale(&wa, &primary_scale, slot->hwnd);
    if (!burin_win32_compute_primary_work_area_placement(
            &wa,
            primary_scale,
            slot->logical_width,
            slot->logical_height,
            slot->anchor_inset_px,
            &placement))
    {
        return 0;
    }
    if (placement.phys_width == 0U || placement.phys_width > BURIN_MAX_SURFACE_DIM ||
        placement.phys_height == 0U || placement.phys_height > BURIN_MAX_SURFACE_DIM)
    {
        return 0;
    }

    int dims_changed = (placement.phys_width != slot->width || placement.phys_height != slot->height) ? 1 : 0;
    uint8_t *nbuf = NULL;
    if (dims_changed) {
        nbuf = (uint8_t *)malloc((size_t)placement.phys_width * (size_t)placement.phys_height * 4);
        if (!nbuf) return 0;
        memset(nbuf, 0, (size_t)placement.phys_width * (size_t)placement.phys_height * 4);
    }

    slot->in_reposition = 1;
    UINT swp_flags = SWP_NOACTIVATE;
    burin_win32_sync_hwnd_styles(slot, &swp_flags);
    int is_tray_popup = (slot->light_dismiss || slot->anchor == BURIN_ANCHOR_PRIMARY_WORK_AREA_BR) ? 1 : 0;
    int want_topmost = 0;
    int include_zorder = 0;
    burin_win32_surface_resolve_zband_inline(
        is_tray_popup,
        slot->topmost,
        IsWindowVisible(slot->hwnd) ? 1 : 0,
        &want_topmost,
        &include_zorder
    );
    if (!include_zorder) {
        swp_flags |= SWP_NOZORDER;
    }
    BOOL pos_ok = SetWindowPos(
        slot->hwnd,
        include_zorder ? (want_topmost ? HWND_TOPMOST : HWND_NOTOPMOST) : NULL,
        (int)placement.x,
        (int)placement.y,
        (int)placement.phys_width,
        (int)placement.phys_height,
        swp_flags
    );
    slot->in_reposition = 0;
    if (!pos_ok) {
        if (nbuf) free(nbuf);
        return 0;
    }

    uint8_t *old_bgra = NULL;
    AcquireSRWLockExclusive(&g_uia_lock);
    if (dims_changed && nbuf) {
        old_bgra     = slot->bgra;
        slot->bgra   = nbuf;
        slot->width  = placement.phys_width;
        slot->height = placement.phys_height;
    }
    slot->scale = placement.scale_factor;
    ReleaseSRWLockExclusive(&g_uia_lock);
    if (old_bgra) free(old_bgra);

    if (g_atlas && slot->surface_id == 1U) {
        (void)burin_atlas_set_scale_factor(g_atlas, slot->scale);
    }
    if (slot->surface_id == 1U) {
        burin_send_viewport(slot->width, slot->height, slot->scale);
    }
    burin_send_etch_create_surface(slot->surface_id, slot->width, slot->height, slot->scale);
    slot->is_dirty = 1;
    burin_win32_sync_surface_timer(slot);
    InvalidateRect(slot->hwnd, NULL, FALSE);
    return 1;
}
