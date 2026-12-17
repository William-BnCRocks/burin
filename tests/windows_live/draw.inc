static GpGraphics *graphics;
static GpSolidFill *fill;
static GpPen *stroke;
static GpPath *shape;
static void init_gdi(void) {
    ULONG_PTR token;
    GdiplusStartupInput opts = {.GdiplusVersion = 1};
    GP(GdiplusStartup(&token, &opts, NULL));
    GP(GdipCreateFromHDC(bitmap(WIDTH, HEIGHT), &graphics));
    GP(GdipSetSmoothingMode(graphics, SmoothingModeAntiAlias));
    GP(GdipCreateSolidFill(0, &fill));
    GP(GdipCreatePen1(0, 1, UnitPixel, &stroke));
    GP(GdipSetPenLineCap197819(stroke, LineCapRound, LineCapRound, DashCapRound));
    GP(GdipCreatePath(FillModeWinding, &shape));
}
static void draw_gdi(const Record *r, unsigned n) {
    for (unsigned i = 0; i < n; i++, r++) {
        unsigned color = 0;
        for (int ch = 0; ch < 4; ch++)
            color = (color << 8) | (unsigned)(r->color[(ch + 3) % 4] * 255 + .5f);
        float x = r->rect[0], y = r->rect[1], w = r->rect[2], h = r->rect[3];
        if (r->kind == 4) {
            GP(GdipSetPenColor(stroke, color));
            GP(GdipSetPenWidth(stroke, r->width));
            GP(GdipDrawLine(graphics, stroke, x, y, w, h));
        } else {
            REQUIRE(r->kind == 0);
            GP(GdipSetSolidFillColor(fill, color));
            float d = fminf(2 * r->radii[0], fminf(w, h));
            if (d <= 0) {
                GP(GdipFillRectangle(graphics, (GpBrush *)fill, x, y, w, h));
                continue;
            }
            GP(GdipResetPath(shape));
            GP(GdipAddPathArc(shape, x, y, d, d, 180, 90));
            GP(GdipAddPathArc(shape, x + w - d, y, d, d, 270, 90));
            GP(GdipAddPathArc(shape, x + w - d, y + h - d, d, d, 0, 90));
            GP(GdipAddPathArc(shape, x, y + h - d, d, d, 90, 90));
            GP(GdipClosePathFigure(shape));
            GP(GdipFillPath(graphics, (GpBrush *)fill, shape));
        }
    }
    GP(GdipFlush(graphics, FlushIntentionSync));
}
static ID2D1RenderTarget *target;
static ID2D1SolidColorBrush *brush;
static ID2D1StrokeStyle *round_cap;
static IDWriteTextFormat *format;
static ID3D11DeviceContext *context;
static ID3D11Query *completed;
static void init_d2d(int mode) {
    HR(CoInitializeEx(NULL, COINIT_MULTITHREADED));
    ID3D11Device *device;
    D3D_FEATURE_LEVEL level;
    IDXGIAdapter1 *selected = NULL;
    if (adapter) {
        IDXGIFactory1 *adapters;
        HR(CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&adapters));
        HR(IDXGIFactory1_EnumAdapters1(adapters, adapter - 1, &selected));
        DXGI_ADAPTER_DESC1 details;
        HR(IDXGIAdapter1_GetDesc1(selected, &details));
        REQUIRE(!(details.Flags & DXGI_ADAPTER_FLAG_SOFTWARE));
        fprintf(stderr, "D3D11 adapter %u: %ls\n", adapter, details.Description);
        IDXGIFactory1_Release(adapters);
    }
    HR(D3D11CreateDevice(
        (IDXGIAdapter *)selected, selected ? D3D_DRIVER_TYPE_UNKNOWN : D3D_DRIVER_TYPE_WARP, NULL,
        D3D11_CREATE_DEVICE_BGRA_SUPPORT, NULL, 0, D3D11_SDK_VERSION, &device, &level, &context));
    fprintf(stderr, "D3D11 %s, feature level 0x%x\n", selected ? "hardware" : "WARP (software)", level);
    if (selected)
        IDXGIAdapter1_Release(selected);
    D3D11_TEXTURE2D_DESC desc = {.Width = WIDTH,
                                 .Height = HEIGHT,
                                 .MipLevels = 1,
                                 .ArraySize = 1,
                                 .Format = DXGI_FORMAT_B8G8R8A8_UNORM,
                                 .SampleDesc = {1, 0},
                                 .Usage = D3D11_USAGE_DEFAULT,
                                 .BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE};
    ID3D11Texture2D *texture;
    HR(ID3D11Device_CreateTexture2D(device, &desc, NULL, &texture));
    D3D11_QUERY_DESC query = {D3D11_QUERY_EVENT, 0};
    HR(ID3D11Device_CreateQuery(device, &query, &completed));
    IDXGISurface *surface;
    HR(ID3D11Texture2D_QueryInterface(texture, &IID_IDXGISurface, (void **)&surface));
    ID2D1Factory *factory;
    HR(D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, &IID_ID2D1Factory, NULL,
                         (void **)&factory));
    D2D1_RENDER_TARGET_PROPERTIES props = {
        .type = D2D1_RENDER_TARGET_TYPE_DEFAULT,
        .pixelFormat = {DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED},
        .dpiX = 96,
        .dpiY = 96,
        .usage = D2D1_RENDER_TARGET_USAGE_NONE,
        .minLevel = D2D1_FEATURE_LEVEL_DEFAULT};
    HR(ID2D1Factory_CreateDxgiSurfaceRenderTarget(factory, surface, &props, &target));
    D2D1_COLOR_F color = {1, 1, 1, 1};
    HR(ID2D1RenderTarget_CreateSolidColorBrush(target, &color, NULL, &brush));
    D2D1_STROKE_STYLE_PROPERTIES caps = {.startCap = D2D1_CAP_STYLE_ROUND,
                                         .endCap = D2D1_CAP_STYLE_ROUND,
                                         .lineJoin = D2D1_LINE_JOIN_ROUND,
                                         .miterLimit = 10};
    HR(ID2D1Factory_CreateStrokeStyle(factory, &caps, NULL, 0, &round_cap));
    if (mode == 2) {
        IDWriteFactory *fonts;
        HR(DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, &IID_IDWriteFactory, (IUnknown **)&fonts));
        HR(IDWriteFactory_CreateTextFormat(fonts, L"Segoe UI", NULL, DWRITE_FONT_WEIGHT_NORMAL,
                                           DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, 30,
                                           L"en-us", &format));
    }
}
static void draw_d2d(const Record *r, unsigned n, const WCHAR *text) {
    ID2D1RenderTarget_BeginDraw(target);
    for (unsigned i = 0; i < n; i++, r++) {
        D2D1_COLOR_F color = {r->color[0], r->color[1], r->color[2], r->color[3]};
        ID2D1SolidColorBrush_SetColor(brush, &color);
        float x = r->rect[0], y = r->rect[1], w = r->rect[2], h = r->rect[3];
        if (r->kind == 4) {
            D2D1_POINT_2F a = {x, y}, b = {w, h};
            ID2D1RenderTarget_DrawLine(target, a, b, (ID2D1Brush *)brush, r->width, round_cap);
        } else {
            REQUIRE(r->kind == 0);
            D2D1_ROUNDED_RECT box = {{x, y, x + w, y + h}, r->radii[0], r->radii[0]};
            ID2D1RenderTarget_FillRoundedRectangle(target, &box, (ID2D1Brush *)brush);
        }
    }
    if (text) {
        D2D1_RECT_F box = {12, 8, WIDTH, 60};
        D2D1_COLOR_F color = {1, 1, 1, 1};
        ID2D1SolidColorBrush_SetColor(brush, &color);
        ID2D1RenderTarget_DrawText(target, text, (UINT32)wcslen(text), format, &box,
                                   (ID2D1Brush *)brush, D2D1_DRAW_TEXT_OPTIONS_NONE,
                                   DWRITE_MEASURING_MODE_NATURAL);
    }
    HR(ID2D1RenderTarget_EndDraw(target, NULL, NULL));
    ID3D11DeviceContext_End(context, (ID3D11Asynchronous *)completed);
    ID3D11DeviceContext_Flush(context);
    HRESULT result;
    while ((result = ID3D11DeviceContext_GetData(context, (ID3D11Asynchronous *)completed, NULL, 0,
                                                 D3D11_ASYNC_GETDATA_DONOTFLUSH)) == S_FALSE)
        SwitchToThread();
    HR(result);
}
