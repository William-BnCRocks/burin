// Link tests/components_fonts.zig and hosts/windows/burin_components.c.
// Supply a private DejaVuSansMono.ttf on a host without that family installed.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#undef NDEBUG
#include <assert.h>
#include <stdio.h>
#include "../hosts/windows/burin_windows_fonts.h"

typedef void (*Effect)(void *, int, const char *, const char *);
HWND burin_components_create(HWND, Effect, void *);

static void effect(void *context, int kind, const char *path, const char *body) {
    (void)context; (void)kind; (void)path; (void)body;
    abort();
}

static void expect_face(const WCHAR *expected) {
    HWND parent = CreateWindowW(L"STATIC", L"", WS_OVERLAPPEDWINDOW, 0, 0,
        640, 480, NULL, NULL, GetModuleHandleW(NULL), NULL);
    assert(parent);
    HWND view = burin_components_create(parent, effect, NULL);
    assert(view);
    MoveWindow(view, 0, 0, 640, 480, TRUE);
    HWND label = FindWindowExW(view, NULL, L"STATIC", L"Body");
    assert(label);
    HFONT font = (HFONT)SendMessageW(label, WM_GETFONT, 0, 0);
    HDC dc = GetDC(label);
    assert(font && dc);
    HGDIOBJ old = SelectObject(dc, font);
    assert(old && old != HGDI_ERROR);
    WCHAR face[LF_FACESIZE + 1] = {0};
    assert(GetTextFaceW(dc, LF_FACESIZE + 1, face));
    wprintf(L"Body uses %ls\n", face);
    fflush(stdout);
    assert(!lstrcmpiW(face, expected));
    SelectObject(dc, old);
    ReleaseDC(label, dc);
    DestroyWindow(parent);
}

int wmain(int argc, wchar_t **argv) {
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
    assert(argc == 2);
    expect_face(L"Segoe UI");
    assert(burin_windows_add_font_file(argv[1]));
    expect_face(L"DejaVu Sans Mono");
    assert(burin_windows_remove_font_file(argv[1]));
    expect_face(L"Segoe UI");

    HANDLE file = CreateFileW(argv[1], GENERIC_READ, FILE_SHARE_READ, NULL,
        OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    assert(file != INVALID_HANDLE_VALUE);
    DWORD size = GetFileSize(file, NULL), n = 0;
    assert(size > 0 && size != INVALID_FILE_SIZE);
    void *bytes = malloc(size);
    assert(bytes && ReadFile(file, bytes, size, &n, NULL) && n == size);
    CloseHandle(file);
    HANDLE handle = burin_windows_add_font_memory(bytes, size);
    free(bytes);
    assert(handle);
    expect_face(L"DejaVu Sans Mono");
    assert(burin_windows_remove_font_memory(handle));
    expect_face(L"Segoe UI");
    return 0;
}
