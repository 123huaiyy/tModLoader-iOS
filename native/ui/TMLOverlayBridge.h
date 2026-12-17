#ifndef TMLMONO_OVERLAY_BRIDGE_H
#define TMLMONO_OVERLAY_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Attach / raise native SwiftUI HUD + Mod Manager + Steam Workshop overlay above SDL's UIWindow.
void tml_overlay_attach_to_window(void *ui_window_ptr);
void tml_overlay_bring_to_front(void *ui_window_ptr);
void tml_overlay_open_mod_manager(void);
void tml_overlay_open_workshop(void);
void tml_overlay_notify_controller_changed(int connected);

// Startup & mod-loading status banner (pass "" to hide).
void tml_overlay_set_loading_status(const char *status_utf8);
void tml_overlay_set_loading_progress_i(int permille, const char *status_utf8);
void tml_overlay_pump_startup(void);
void tml_overlay_notify_game_loop_started(void);
void tml_overlay_show_toast(const char *message_utf8);
void tml_overlay_notify_menu_active(int active);
void tml_overlay_haptic_light(void);

// Bridge -> SwiftUI text input dialog (sends SDL_TEXTINPUT back into SDL queue).
void tml_bridge_prompt_text_input(const char *title_utf8, const char *initial_utf8);

// Native directories, memory telemetry, JIT status & process logs (exported by native/bridge.m).
const char *tml_bridge_get_documents_dir(void);
const char *tml_bridge_get_mods_dir(void);
const char *tml_bridge_get_workshop_dir(void);
const char *tml_bridge_get_dotnet_dir(void);
const char *tml_bridge_get_bundle_dir(void);
void tml_bridge_get_memory_snapshot(int *out_footprint_mb, int *out_total_mb);
int tml_bridge_is_jit_enabled(void);
const char *tml_bridge_get_jit_status_text(void);
void tml_bridge_get_fps_snapshot(int *out_fps, int *out_frame_ms);
int tml_bridge_get_thermal_state(void);
int tml_bridge_get_effective_target_fps(void);
void tml_bridge_request_memory_purge(void);
int tml_bridge_consume_memory_purge_request(void);
void tml_bridge_trim_memory(void);
void tml_bridge_set_steam_identity(uint64_t steam_id, const char *account_name_utf8);
uint64_t tml_bridge_get_steam_id(void);
void tml_bridge_log_line(const char *msg);
const char *tml_bridge_get_log_path(void);
void tml_bridge_report_fatal_error(const char *msg);
void tml_bridge_dismiss_boot_window(void);

// Desktop stub native helpers (exported by native/bridge.m).
void tmlmono_open_url(const char *url_utf8);
const char *tmlmono_get_clipboard(void);
void tmlmono_set_clipboard(const char *text_utf8);
void tmlmono_haptic_tap(int style);
void *tml_dlopen(const char *name, int mode);

// C++/ObjC archive helpers (implemented in SVArchiveExtractor.m / SVZipArchive.c).
int sv_archive_supports_universal_formats(void);
int sv_archive_extract_mod_to_dir(const char *archive_path,
                                  const char *mods_dir,
                                  const char *fallback_folder_name,
                                  char *out_top_folders,
                                  size_t out_top_folders_size,
                                  char *err_buf,
                                  size_t err_buf_size);
int sv_zip_extract_to_dir(const char *zip_path, const char *dest_dir, char *err_buf, size_t err_buf_size);

#ifdef __cplusplus
}
#endif

#endif // TMLMONO_OVERLAY_BRIDGE_H
