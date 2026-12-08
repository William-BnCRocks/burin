/* Native C11 self-test runner for Win32 header action surface, UIA COM providers
 * (compiled with BURIN_TRAY_HEADLESS), and libburin Zig C-ABI tray placement & ActionSurface exports. */

#include <stdio.h>
#include <string.h>
#include "burin_win32.h"

static int verify_tray_placement_c_api(void) {
    BurinWin32Rect wa = { 0, 0, 1920, 1040 };
    BurinWin32TrayPlacement placed;
    if (!burin_win32_compute_primary_work_area_placement_inline(&wa, 1.5f, 360U, 480U, 12U, &placed)) {
        fprintf(stderr, "burin_win32_compute_primary_work_area_placement_inline failed\n");
        return 0;
    }
    if (placed.phys_width != 540U || placed.phys_height != 720U ||
        placed.x != (1920 - 540 - 18) || placed.y != (1040 - 720 - 18))
    {
        fprintf(stderr, "unexpected tray placement: x=%d y=%d w=%u h=%u\n",
                placed.x, placed.y, placed.phys_width, placed.phys_height);
        return 0;
    }

    BurinWin32MonitorDesc monitors[2] = {
        {
            .monitor_rect = { -1920, 0, 0, 1080 },
            .work_area    = { -1920, 0, 0, 1040 },
            .scale_factor = 1.0f,
            .is_primary   = 0,
        },
        {
            .monitor_rect = { 0, 0, 1920, 1080 },
            .work_area    = wa,
            .scale_factor = 1.5f,
            .is_primary   = 1,
        },
    };
    BurinWin32TrayPlacement resolved;
    if (!burin_win32_resolve_multi_monitor_primary_placement_inline(
            monitors, 2U, -640, 300, 360U, 480U, 12U, &resolved))
    {
        fprintf(stderr, "burin_win32_resolve_multi_monitor_primary_placement_inline failed\n");
        return 0;
    }
    if (resolved.x != placed.x || resolved.y != placed.y ||
        resolved.phys_width != placed.phys_width || resolved.phys_height != placed.phys_height)
    {
        fprintf(stderr, "multi-monitor tray placement mismatch\n");
        return 0;
    }

    /* Verify primary monitor selection beyond index 31 (33 monitors, primary at index 32). */
    BurinWin32MonitorDesc many_monitors[33];
    for (size_t i = 0U; i < 32U; ++i) {
        int32_t left = -(int32_t)((i + 1U) * 1920U);
        many_monitors[i].monitor_rect.left   = left;
        many_monitors[i].monitor_rect.top    = 0;
        many_monitors[i].monitor_rect.right  = left + 1920;
        many_monitors[i].monitor_rect.bottom = 1080;
        many_monitors[i].work_area.left      = left;
        many_monitors[i].work_area.top       = 0;
        many_monitors[i].work_area.right     = left + 1920;
        many_monitors[i].work_area.bottom    = 1040;
        many_monitors[i].scale_factor        = 1.0f;
        many_monitors[i].is_primary          = 0;
    }
    many_monitors[32].monitor_rect.left   = 0;
    many_monitors[32].monitor_rect.top    = 0;
    many_monitors[32].monitor_rect.right  = 1920;
    many_monitors[32].monitor_rect.bottom = 1080;
    many_monitors[32].work_area           = wa;
    many_monitors[32].scale_factor        = 1.5f;
    many_monitors[32].is_primary          = 1;

    BurinWin32TrayPlacement resolved33;
    if (!burin_win32_resolve_multi_monitor_primary_placement_inline(
            many_monitors, 33U, -640, 300, 360U, 480U, 12U, &resolved33) ||
        resolved33.x != placed.x || resolved33.y != placed.y)
    {
        fprintf(stderr, "33-monitor primary tray placement mismatch\n");
        return 0;
    }
    return 1;
}


static int verify_layered_demand_driven_policy(void) {
    /* 1. Present mode selection */
    if (burin_win32_surface_present_mode_inline(0) != BURIN_PRESENT_GDI_STRETCHDIB ||
        burin_win32_surface_present_mode_inline(1) != BURIN_PRESENT_LAYERED_ALPHA)
    {
        fprintf(stderr, "layered present mode selection mismatch\n");
        return 0;
    }

    /* 2. Legacy always-on timer vs demand-driven timer gating */
    BurinWin32SurfacePolicyState st;
    memset(&st, 0, sizeof(st));
    if (!burin_win32_surface_should_arm_timer_inline(&st)) {
        fprintf(stderr, "legacy non-demand-driven surface must arm timer\n");
        return 0;
    }

    st.demand_driven_timer = 1;
    st.layered_alpha = 1;
    if (burin_win32_surface_should_arm_timer_inline(&st) != 0) {
        fprintf(stderr, "hidden clean demand-driven surface must not arm timer\n");
        return 0;
    }
    st.dirty = 1;
    if (burin_win32_surface_should_arm_timer_inline(&st) != 0) {
        fprintf(stderr, "hidden dirty demand-driven surface must not arm timer\n");
        return 0;
    }
    st.visible = 1;
    if (burin_win32_surface_should_arm_timer_inline(&st) != 1) {
        fprintf(stderr, "visible dirty demand-driven surface must arm timer\n");
        return 0;
    }
    st.dirty = 0;
    if (burin_win32_surface_should_arm_timer_inline(&st) != 0) {
        fprintf(stderr, "visible clean non-animating demand-driven surface must disarm timer\n");
        return 0;
    }
    st.animating = 1;
    if (burin_win32_surface_should_arm_timer_inline(&st) != 1) {
        fprintf(stderr, "visible animating demand-driven surface must arm timer\n");
        return 0;
    }
    st.visible = 0;
    if (burin_win32_surface_should_arm_timer_inline(&st) != 0) {
        fprintf(stderr, "hidden animating demand-driven surface must disarm timer\n");
        return 0;
    }

    /* 3. Z-band resolution with visibility gating (hidden windows skip z-order changes) */
    int want_topmost = 0;
    int include_zorder = 0;
    burin_win32_surface_resolve_zband_inline(1, 0, 0, &want_topmost, &include_zorder);
    if (want_topmost != 1 || include_zorder != 0) {
        fprintf(stderr, "hidden tray popup must not include z-order change\n");
        return 0;
    }
    burin_win32_surface_resolve_zband_inline(0, 1, 1, &want_topmost, &include_zorder);
    if (want_topmost != 1 || include_zorder != 1) {
        fprintf(stderr, "visible explicit topmost surface must resolve HWND_TOPMOST\n");
        return 0;
    }
    burin_win32_surface_resolve_zband_inline(0, 0, 1, &want_topmost, &include_zorder);
    if (want_topmost != 0 || include_zorder != 1) {
        fprintf(stderr, "visible non-topmost surface must resolve HWND_NOTOPMOST\n");
        return 0;
    }

    /* 4. Size-versioned BurinWin32SurfaceOptions layout monotonicity */
    if (sizeof(size_t) == 8 && offsetof(BurinWin32SurfaceOptions, layered_alpha) < 24U) {
        fprintf(stderr, "BurinWin32SurfaceOptions layered_alpha overlaps legacy 24-byte v1 tail padding\n");
        return 0;
    }
    if (sizeof(BurinWin32SurfaceOptions) < offsetof(BurinWin32SurfaceOptions, topmost) + sizeof(int)) {
        fprintf(stderr, "BurinWin32SurfaceOptions size regression\n");
        return 0;
    }

    /* 5. Seeded adversarial state-transition loop asserting timer-armed invariant */
    uint32_t rng = 0x5EED1234U;
    memset(&st, 0, sizeof(st));
    st.demand_driven_timer = 1;
    for (int step = 0; step < 200; ++step) {
        rng = rng * 1664525U + 1013904223U;
        switch ((rng >> 24) % 6U) {
            case 0: st.visible = 1; st.dirty = 1; break;
            case 1: st.visible = 0; break;
            case 2: st.dirty = 1; break;
            case 3: st.dirty = 0; break;
            case 4: st.animating = 1; break;
            case 5: st.animating = 0; break;
            default: break;
        }
        int want = burin_win32_surface_should_arm_timer_inline(&st);
        st.timer_armed = want;
        int expected = (st.visible && (st.dirty || st.animating)) ? 1 : 0;
        if (st.timer_armed != expected) {
            fprintf(stderr, "demand-driven timer invariant violated at step %d\n", step);
            return 0;
        }
    }
    return 1;
}

int main(void) {
    if (!burin_win32_action_surface_run_self_test()) {
        fprintf(stderr, "FAIL: burin_win32_action_surface_run_self_test()\n");
        return 1;
    }
    if (!burin_win32_uia_run_self_test()) {
        fprintf(stderr, "FAIL: burin_win32_uia_run_self_test()\n");
        return 2;
    }
    if (!verify_tray_placement_c_api()) {
        fprintf(stderr, "FAIL: verify_tray_placement_c_api()\n");
        return 3;
    }
    if (!verify_layered_demand_driven_policy()) {
        fprintf(stderr, "FAIL: verify_layered_demand_driven_policy()\n");
        return 4;
    }
    return 0;
}
