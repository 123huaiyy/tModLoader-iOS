#ifndef TMLMONO_SDL_SHIM_H
#define TMLMONO_SDL_SHIM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Look up a shimmed SDL2 function by name; returns NULL to fall through to static SDL2.
void *tml_sdl_shim_lookup(const char *symbol);

// Virtual input injection called from the SwiftUI floating HUD & iOS keyboard prompt.
void tml_input_push_key(int sdl_scancode, int sdl_keycode, int pressed);
void tml_input_push_mouse_button(int button, int pressed, int use_current_pos, float norm_x, float norm_y);
void tml_input_push_mouse_move(float norm_x, float norm_y);
void tml_input_push_mouse_wheel(int wheel_y);
void tml_input_push_text(const char *utf8_text);
void tml_input_set_joystick(float dx, float dy);

// Terraria virtual aim-and-use stick (offsets cursor around player center + holds LMB/RMB).
// angle_rad & magnitude (0..1); use_button: 0=none, 1=LMB (mine/swing/shoot), 3=RMB (interact/place)
void tml_input_set_aim_stick(float dx, float dy, int active, int use_button);

// Menu/gameplay state & frame pacing (called from TMLMono.GameFixes.MobileTouchController).
void tml_sdl_wait_next_frame(void);
void tml_sdl_notify_menu_active(int active);
int tml_touch_get_menu_active(void);

// Touch aim sensitivity & virtual mode:
//   0 = Direct Touch + Virtual Stick (tap/drag aims & mines, left stick moves)
//   1 = Full Virtual Gamepad (left stick moves, right aim stick aims & mines)
void tml_touch_set_control_mode(int mode);
int tml_touch_get_control_mode(void);
void tml_touch_set_smart_cursor(int enabled);
int tml_touch_get_smart_cursor(void);

// Live target FPS mode:
//   0 = 60 FPS standard, 1 = 120 FPS ProMotion, 2 = 40 FPS cool, 3 = 30 FPS ultra-save
void tml_touch_set_target_fps_mode(int mode);
int tml_touch_get_target_fps_mode(void);
int tml_sdl_get_max_display_fps(void);
int tml_sdl_get_effective_target_fps(void);

// Auto thermal guard (caps FPS to 40/30 on Serious/Critical thermal state).
void tml_touch_set_auto_thermal_guard(int enabled);
int tml_touch_get_auto_thermal_guard(void);
int tml_sdl_get_thermal_state(void);

// Render resolution tier:
//   0 = Balanced HD (2x / 1080p cap), 1 = 720p Power-Save, 2 = Full Retina Native, 3 = 600p Ultra-Cool
void tml_touch_set_render_resolution_mode(int mode);
int tml_touch_get_render_resolution_mode(void);
void tml_sdl_get_drawable_size(int *out_w, int *out_h);
void tml_FNA3D_GetDrawableSize(void *window, int *w, int *h);
void tml_sdl_get_resolution_preview(int mode, int *out_w, int *out_h, float *out_scale);

// App lifecycle / modal isolation / FPS telemetry.
void tml_sdl_notify_app_resign_active(int resigning);
void tml_sdl_notify_window_bounds_changed(void);
void tml_sdl_reset_touches(void);
void tml_sdl_set_modal_active(int active);
void tml_sdl_wait_until_active(void);
void tml_sdl_get_fps_snapshot(int *out_fps, int *out_frame_ms);

#ifdef __cplusplus
}
#endif

#endif // TMLMONO_SDL_SHIM_H
