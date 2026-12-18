#ifndef BURIN_GTK_FONTS_H
#define BURIN_GTK_FONTS_H

#include <pango/pangocairo.h>
#include <fontconfig/fontconfig.h>
#include <pango/pangofc-fontmap.h>

// Optional GTK3/Fontconfig adapter. Call on the UI thread before creating
// views, linking pangofc and fontconfig. Pass a trusted local filename whose
// embedded family matches the Zig family. The app owns the config and file.
// No web path is fetched or interpreted as a native filesystem path.
static inline gboolean burin_gtk_add_font_file(FcConfig *config, const char *path) {
    if (!config || !path || !*path) return FALSE;
    if (!FcConfigAppFontAddFile(config, (const FcChar8 *)path)) return FALSE;
    PangoFontMap *map = pango_cairo_font_map_get_default();
    if (config == FcConfigGetCurrent() && PANGO_IS_FC_FONT_MAP(map))
        pango_fc_font_map_config_changed(PANGO_FC_FONT_MAP(map));
    return TRUE;
}

#endif
