#ifndef BURIN_WINDOWS_FONTS_H
#define BURIN_WINDOWS_FONTS_H

#include <windows.h>
#include <stddef.h>
#include <stdint.h>

// Optional Win32 GDI private font helpers. Register trusted local font files
// or in-memory font buffers on the UI thread before creating views, linking
// gdi32. The embedded native GDI family name must match the Zig family. The
// caller owns the registered path or HANDLE and must release it after
// destroying all views using the font. No web path is fetched or interpreted
// as a local filesystem path.
static inline BOOL burin_windows_add_font_file(LPCWSTR path) {
    if (!path || !*path) return FALSE;
    return AddFontResourceExW(path, FR_PRIVATE, NULL) > 0;
}

static inline BOOL burin_windows_remove_font_file(LPCWSTR path) {
    if (!path || !*path) return FALSE;
    return RemoveFontResourceExW(path, FR_PRIVATE, NULL);
}

static inline HANDLE burin_windows_add_font_memory(const void *data, size_t size) {
    if (!data || !size || (size_t)(DWORD)size != size) return NULL;
    DWORD installed = 0;
    HANDLE handle = AddFontMemResourceEx((PVOID)(uintptr_t)data, (DWORD)size, NULL, &installed);
    if (handle && !installed) {
        RemoveFontMemResourceEx(handle);
        return NULL;
    }
    return handle;
}

static inline BOOL burin_windows_remove_font_memory(HANDLE handle) {
    if (!handle) return FALSE;
    return RemoveFontMemResourceEx(handle);
}

#endif
