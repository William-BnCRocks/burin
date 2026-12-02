// Standalone Win32 entry-point wrapper (`WinMain`) for Burin.
// Applications with their own Zig `pub fn main()` or C `main()` should compile
// `hosts/windows/burin_win32_host.c` (or define `BURIN_WIN32_NO_WINMAIN`) and call
// `burin_win32_run(&config, &callbacks)` declared in `include/burin_win32.h`.
//
// Build standalone on Windows (MSVC or zig cc):
//   zig cc -O2 -Iinclude hosts/windows/burin_win32.c zig-out/lib/libburin.a -lgdi32 -luser32 -ldwmapi -o burin-win32.exe

#ifndef BURIN_WIN32_SEPARATE_HOST_TU
#include "burin_win32_host.c"
#else
#include <windows.h>
#include "burin_win32.h"
#endif

#ifndef BURIN_WIN32_NO_WINMAIN
int WINAPI WinMain(HINSTANCE hInst, HINSTANCE hPrev, LPSTR lpCmd, int nShow) {
    (void)hInst;
    (void)hPrev;
    (void)lpCmd;
    (void)nShow;

    BurinWin32Config cfg = {
        "Burin Win32 Host",
        960U,
        540U,
        BURIN_BACKDROP_ACRYLIC,
        1,
        0,
        0xFF141210U,
        0xCC16120EU,
        16U,
        NULL,
        0,
        BURIN_ANCHOR_DEFAULT,
        0U
    };
    return burin_win32_run(&cfg, NULL);
}
#endif
