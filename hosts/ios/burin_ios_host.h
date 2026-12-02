#ifndef BURIN_IOS_HOST_H
#define BURIN_IOS_HOST_H

#include "../../include/burin_mobile.h"

#ifdef __cplusplus
extern "C" {
#endif

int      burin_ios_host_init(const BurinMobileConfig *cfg, const BurinMobileCallbacks *cb);
void     burin_ios_host_shutdown(void);
int      burin_ios_host_resize(uint32_t width, uint32_t height, float scale_factor, uint8_t orientation);
int      burin_ios_host_step_frame(uint64_t dt_ns);
int      burin_ios_host_inject_touch(const BurinTouchPoint *touch);
int      burin_ios_host_inject_pinch(const BurinPinchGesture *pinch);
int      burin_ios_host_inject_pan(const BurinPanGesture *pan);
void     burin_ios_host_set_safe_area_insets(float top, float right, float bottom, float left, uint8_t orientation, float scale_factor);
void     burin_ios_host_set_keyboard_inset(float bottom_inset_pt, uint8_t visible);
void     burin_ios_host_set_ime_preedit(const uint8_t *utf8, uint32_t len, uint32_t cursor_offset);
void     burin_ios_host_set_ime_commit(const uint8_t *utf8, uint32_t len);
void     burin_ios_host_delete_committed_ime(uint32_t before_count, uint8_t is_code_points);
void     burin_ios_host_set_lifecycle(uint8_t lifecycle_state);
void     burin_ios_host_set_ime_caret(float x, float y, float w, float h);
int      burin_ios_host_set_clipboard_utf8(const uint8_t *utf8, uint32_t len);
uint32_t burin_ios_host_get_clipboard_utf8(uint8_t *out_buf, uint32_t cap);
void     burin_ios_host_get_usable_viewport(float *out_x, float *out_y, float *out_w, float *out_h);
const BurinMobileRuntime *burin_ios_host_runtime_state(void);

#ifdef __cplusplus
}
#endif

#endif /* BURIN_IOS_HOST_H */
