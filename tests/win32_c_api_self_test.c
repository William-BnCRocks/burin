/* Native C11 self-test runner for Win32 header action surface, UIA COM providers
 * (compiled with BURIN_TRAY_HEADLESS), and libburin Zig C-ABI tray placement & ActionSurface exports. */

#include <stdio.h>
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
    return 0;
}
