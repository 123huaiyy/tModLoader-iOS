// iOS SDL2 shim for tModLoader / FNA / FNA3D:
// - Enforces landscape autorotation inside UIWindowScene / LiveContainer.
// - Provides crisp multi-tier resolution scaling (Auto Balanced HD / 720p / Retina / 600p).
// - Routes virtual WASD joystick, 360° Terraria aim/mine stick, pinch zoom, wheel, and screen touch into FNA SDL2 events.
// - Synchronizes FNA ClientBounds, Mouse.INTERNAL_WindowWidth, and EAGL drawable pixels 1:1.
// - Drives frame pacing (30/40/60/120 Hz + iOS ThermalState guard) on a dedicated CADisplayLink thread.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <SDL2/SDL.h>
#include <SDL2/SDL_syswm.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "sdl_shim.h"
#include "ui/TMLOverlayBridge.h"

#define tml_log(fmt, ...) do { \
    char _tml_buf[1024]; \
    snprintf(_tml_buf, sizeof(_tml_buf), fmt, ##__VA_ARGS__); \
    tml_bridge_log_line(_tml_buf); \
} while (0)

// ---- Shared Input & Display State -------------------------------------------

static pthread_mutex_t g_input_lock = PTHREAD_MUTEX_INITIALIZER;

static SDL_Window *g_main_window = NULL;
static int g_drawable_w = 1280;
static int g_drawable_h = 720;
static CGFloat g_target_scale = 2.0;

static int g_mouse_x = 640;
static int g_mouse_y = 360;
static uint32_t g_mouse_buttons = 0;

static int g_joy_w = 0, g_joy_a = 0, g_joy_s = 0, g_joy_d = 0;
static _Atomic int g_aim_stick_active = 0;
static int g_aim_stick_button = 0;

static _Atomic int g_control_mode = 0;       // 0 = DirectTouch+Stick, 1 = VirtualPad
static _Atomic int g_smart_cursor = 0;
static _Atomic int g_menu_active = 1;        // Start in main menu
static _Atomic int g_resigning_active = 0;
static _Atomic int g_modal_active = 0;
static _Atomic int g_bounds_dirty = 0;
static _Atomic int g_has_controller = 0;

static _Atomic int g_render_res_mode = 0;    // 0=BalancedHD, 1=720p, 2=Retina, 3=600p
static _Atomic int g_target_fps_mode = 0;    // 0=60, 1=120, 2=40, 3=30
static _Atomic int g_auto_thermal_guard = 1;
static _Atomic int g_thermal_state = 0;
static int g_max_display_fps = 60;

// Telemetry
static _Atomic int g_live_fps = 0;
static _Atomic int g_live_frame_ms = 0;
static uint64_t g_fps_window_start_ns = 0;
static int g_fps_frame_count = 0;

// Synthetic SDL event ring buffer
#define SYNTH_QUEUE_CAP 256
static SDL_Event g_synth_queue[SYNTH_QUEUE_CAP];
static int g_synth_head = 0;
static int g_synth_tail = 0;

static void synth_push_locked(const SDL_Event *ev) {
    int next = (g_synth_tail + 1) % SYNTH_QUEUE_CAP;
    if (next == g_synth_head) {
        g_synth_head = (g_synth_head + 1) % SYNTH_QUEUE_CAP;
    }
    g_synth_queue[g_synth_tail] = *ev;
    g_synth_tail = next;
}

static int synth_pop_locked(SDL_Event *ev) {
    if (g_synth_head == g_synth_tail)
        return 0;
    *ev = g_synth_queue[g_synth_head];
    g_synth_head = (g_synth_head + 1) % SYNTH_QUEUE_CAP;
    return 1;
}

// Finger tracking
#define MAX_FINGERS 10
typedef struct {
    int active;
    SDL_FingerID id;
    float start_x, start_y;
    float cur_x, cur_y;
    uint32_t down_ticks;
    uint32_t last_ticks;
    int moved;
} TMLFinger;

static TMLFinger g_fingers[MAX_FINGERS];
static int g_two_finger_active = 0;
static int g_two_finger_tap_candidate = 0;
static uint32_t g_two_finger_start_ticks = 0;
static float g_two_finger_last_mid_y = 0.0f;
static float g_two_finger_scroll_accum = 0.0f;

static uint32_t main_window_id(void) {
    return g_main_window ? SDL_GetWindowID(g_main_window) : 1;
}

static uint64_t tml_monotonic_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static int count_active_fingers(void) {
    int c = 0;
    for (int i = 0; i < MAX_FINGERS; i++)
        if (g_fingers[i].active) c++;
    return c;
}

static int find_finger(SDL_FingerID id) {
    for (int i = 0; i < MAX_FINGERS; i++)
        if (g_fingers[i].active && g_fingers[i].id == id) return i;
    return -1;
}

static int alloc_finger(SDL_FingerID id) {
    for (int i = 0; i < MAX_FINGERS; i++) {
        if (!g_fingers[i].active) {
            memset(&g_fingers[i], 0, sizeof(TMLFinger));
            g_fingers[i].active = 1;
            g_fingers[i].id = id;
            return i;
        }
    }
    return -1;
}

static void prune_stale_fingers(uint32_t now) {
    for (int i = 0; i < MAX_FINGERS; i++) {
        if (g_fingers[i].active && (now - g_fingers[i].last_ticks) > 8000u) {
            g_fingers[i].active = 0;
        }
    }
}

static float two_finger_mid_y(void) {
    int idx[2] = { -1, -1 };
    int k = 0;
    for (int i = 0; i < MAX_FINGERS && k < 2; i++)
        if (g_fingers[i].active) idx[k++] = i;
    if (k < 2) return 0.0f;
    return 0.5f * (g_fingers[idx[0]].cur_y + g_fingers[idx[1]].cur_y);
}

// ---- DisplayLink Frame Pacer & Thermal Guard --------------------------------

static CFRunLoopRef g_pacer_runloop = NULL;
static pthread_mutex_t g_pace_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_pace_cond  = PTHREAD_COND_INITIALIZER;
static uint64_t        g_vsync_seq = 0;
static _Atomic int     g_pacer_started = 0;
static _Atomic int     g_pacer_ready = 0;
static int             g_pacer_applied_fps = 0;
static uint64_t        g_last_frame_done_ns = 0;
static uint64_t        g_next_frame_deadline_ns = 0;

static void tml_refresh_thermal_state(void) {
    NSProcessInfoThermalState st = [[NSProcessInfo processInfo] thermalState];
    int s = (int)st;
    if (s < 0) s = 0;
    if (s > 3) s = 3;
    atomic_store_explicit(&g_thermal_state, s, memory_order_release);
}

static void tml_wake_pacer_runloop(void) {
    CFRunLoopRef rl = g_pacer_runloop;
    if (rl) CFRunLoopWakeUp(rl);
}

static void tml_wake_pacer_waiters(void) {
    pthread_mutex_lock(&g_pace_mutex);
    pthread_cond_broadcast(&g_pace_cond);
    pthread_mutex_unlock(&g_pace_mutex);
    tml_wake_pacer_runloop();
}

@interface TMLDisplayPacerTarget : NSObject
- (void)threadMain:(id)unused;
- (void)onDisplayLink:(CADisplayLink *)link;
@end

@implementation TMLDisplayPacerTarget

static void tml_apply_link_fps(CADisplayLink *link, int fps) {
    // Run CADisplayLink at max ProMotion cadence when >= 60 Hz so deadline waits never quantize a 17ms frame down to 30 FPS.
    int maxDisp = (g_max_display_fps >= 90) ? g_max_display_fps : fps;
    int linkFps = (fps >= 60 && maxDisp > fps) ? maxDisp : fps;
    if (@available(iOS 15.0, *)) {
        if (linkFps >= 120) {
            link.preferredFrameRateRange = CAFrameRateRangeMake(80.0f, 120.0f, 120.0f);
        } else {
            link.preferredFrameRateRange = CAFrameRateRangeMake((float)linkFps, (float)linkFps, (float)linkFps);
        }
    } else {
        link.preferredFramesPerSecond = linkFps;
    }
}

- (void)threadMain:(id)unused {
    (void)unused;
    @autoreleasepool {
        NSRunLoop *rl = [NSRunLoop currentRunLoop];
        g_pacer_runloop = [rl getCFRunLoop];
        CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(onDisplayLink:)];
        int initFps = tml_sdl_get_effective_target_fps();
        g_pacer_applied_fps = initFps;
        tml_apply_link_fps(link, initFps);
        [link addToRunLoop:rl forMode:NSRunLoopCommonModes];
        atomic_store_explicit(&g_pacer_ready, 1, memory_order_release);

        while (1) {
            @autoreleasepool {
                BOOL paused = (atomic_load_explicit(&g_resigning_active, memory_order_acquire) != 0 ||
                               atomic_load_explicit(&g_modal_active, memory_order_acquire) != 0);
                if (link.paused != paused) {
                    link.paused = paused;
                }
                if (!paused) {
                    int wantedFps = tml_sdl_get_effective_target_fps();
                    if (wantedFps != g_pacer_applied_fps) {
                        g_pacer_applied_fps = wantedFps;
                        tml_apply_link_fps(link, wantedFps);
                    }
                }
                [rl runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:(paused ? 0.4 : 0.2)]];
            }
        }
    }
}

- (void)onDisplayLink:(CADisplayLink *)link {
    int wantedFps = tml_sdl_get_effective_target_fps();
    if (wantedFps != g_pacer_applied_fps) {
        g_pacer_applied_fps = wantedFps;
        tml_apply_link_fps(link, wantedFps);
    }
    pthread_mutex_lock(&g_pace_mutex);
    g_vsync_seq++;
    pthread_cond_broadcast(&g_pace_cond);
    pthread_mutex_unlock(&g_pace_mutex);
}

@end

static void tml_ensure_display_pacer(void) {
    if (atomic_exchange_explicit(&g_pacer_started, 1, memory_order_acq_rel) == 0) {
        tml_refresh_thermal_state();
        TMLDisplayPacerTarget *target = [[TMLDisplayPacerTarget alloc] init];
        NSThread *thread = [[NSThread alloc] initWithTarget:target selector:@selector(threadMain:) object:nil];
        thread.name = @"TMLDisplayLinkPacer";
        thread.threadPriority = 0.85;
        [thread start];
    }
}

void tml_sdl_wait_next_frame(void) {
    tml_ensure_display_pacer();

    uint64_t now = tml_monotonic_ns();
    if (g_last_frame_done_ns != 0) {
        uint64_t dt_ns = now - g_last_frame_done_ns;
        int ms = (int)(dt_ns / 1000000ULL);
        atomic_store_explicit(&g_live_frame_ms, ms, memory_order_release);
    }
    g_last_frame_done_ns = now;

    if (g_fps_window_start_ns == 0) {
        g_fps_window_start_ns = now;
        g_fps_frame_count = 0;
    }
    g_fps_frame_count++;
    uint64_t win_ns = now - g_fps_window_start_ns;
    if (win_ns >= 1000000000ULL) {
        int fps = (int)((uint64_t)g_fps_frame_count * 1000000000ULL / win_ns);
        atomic_store_explicit(&g_live_fps, fps, memory_order_release);
        g_fps_window_start_ns = now;
        g_fps_frame_count = 0;
        tml_refresh_thermal_state();
    }

    if (atomic_load_explicit(&g_resigning_active, memory_order_acquire) != 0) {
        tml_sdl_wait_until_active();
    }

    if (atomic_load_explicit(&g_modal_active, memory_order_acquire) != 0) {
        if (pthread_main_np()) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.016, true);
        } else {
            usleep(16000);
        }
        return;
    }

    if (atomic_load_explicit(&g_pacer_ready, memory_order_acquire) != 0) {
        int target_fps = tml_sdl_get_effective_target_fps();
        if (target_fps < 15) target_fps = 60;
        uint64_t period_ns = 1000000000ULL / (uint64_t)target_fps;
        uint64_t cur_ns = tml_monotonic_ns();

        if (g_next_frame_deadline_ns == 0) {
            g_next_frame_deadline_ns = cur_ns + period_ns;
        }

        // Only wait if the frame completed ahead of its target frame interval; never double-wait on overruns.
        if (cur_ns + 400000ULL < g_next_frame_deadline_ns) {
            uint64_t wait_ns = g_next_frame_deadline_ns - cur_ns;
            if (wait_ns > period_ns) wait_ns = period_ns;

            pthread_mutex_lock(&g_pace_mutex);
            struct timespec abs_dl;
            clock_gettime(CLOCK_REALTIME, &abs_dl);
            uint64_t total_nsec = (uint64_t)abs_dl.tv_nsec + wait_ns;
            abs_dl.tv_sec += (time_t)(total_nsec / 1000000000ULL);
            abs_dl.tv_nsec = (long)(total_nsec % 1000000000ULL);

            uint64_t start_seq = g_vsync_seq;
            while (g_vsync_seq == start_seq &&
                   !atomic_load_explicit(&g_resigning_active, memory_order_acquire) &&
                   !atomic_load_explicit(&g_modal_active, memory_order_acquire)) {
                uint64_t check_ns = tml_monotonic_ns();
                if (check_ns + 250000ULL >= g_next_frame_deadline_ns) break;
                if (pthread_cond_timedwait(&g_pace_cond, &g_pace_mutex, &abs_dl) != 0) {
                    break;
                }
            }
            pthread_mutex_unlock(&g_pace_mutex);
        }

        uint64_t after_wait_ns = tml_monotonic_ns();
        uint64_t next_dl = g_next_frame_deadline_ns + period_ns;
        if (next_dl <= after_wait_ns) {
            next_dl = after_wait_ns + period_ns;
        } else if (next_dl - after_wait_ns > period_ns * 2ULL) {
            next_dl = after_wait_ns + period_ns;
        }
        g_next_frame_deadline_ns = next_dl;
    }

    if (pthread_main_np()) {
        // Non-blocking RunLoop pass to deliver UIKit/SwiftUI touches without burning 0.5ms per frame.
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, true);
    }
}

// ---- Landscape Enforcement & Drawable Sync ----------------------------------

static Class g_hooked_delegate_cls = Nil;
static Class g_hooked_vc_cls = Nil;
static int g_orientation_observers_installed = 0;

static UIInterfaceOrientationMask tml_supported_orientations_imp(id self, SEL _cmd, UIApplication *app, UIWindow *win) {
    (void)self; (void)_cmd; (void)app; (void)win;
    return UIInterfaceOrientationMaskLandscape;
}

static UIInterfaceOrientationMask tml_vc_supported_imp(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return UIInterfaceOrientationMaskLandscape;
}

static void tml_install_orientation_hooks(UIWindow *uiWin) {
    id<UIApplicationDelegate> del = [UIApplication sharedApplication].delegate;
    if (del) {
        Class cls = object_getClass(del);
        if (cls && cls != g_hooked_delegate_cls) {
            SEL sel = @selector(application:supportedInterfaceOrientationsForWindow:);
            char types[32];
            snprintf(types, sizeof(types), "%s@:@@", @encode(UIInterfaceOrientationMask));
            class_replaceMethod(cls, sel, (IMP)tml_supported_orientations_imp, types);
            g_hooked_delegate_cls = cls;
        }
    }
    if (uiWin && uiWin.rootViewController) {
        Class vcls = object_getClass(uiWin.rootViewController);
        if (vcls && vcls != g_hooked_vc_cls) {
            SEL sel = @selector(supportedInterfaceOrientations);
            char types[32];
            snprintf(types, sizeof(types), "%s@:", @encode(UIInterfaceOrientationMask));
            class_replaceMethod(vcls, sel, (IMP)tml_vc_supported_imp, types);
            g_hooked_vc_cls = vcls;
        }
    }
    if (!g_orientation_observers_installed && pthread_main_np()) {
        g_orientation_observers_installed = 1;
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIDeviceOrientationDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            (void)n;
            atomic_store_explicit(&g_bounds_dirty, 1, memory_order_release);
        }];
        [nc addObserverForName:UISceneDidActivateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            (void)n;
            atomic_store_explicit(&g_bounds_dirty, 1, memory_order_release);
        }];
    }
}

static UIWindow *tml_get_uikit_window(SDL_Window *win) {
    if (!win) return nil;
    SDL_SysWMinfo wm;
    SDL_VERSION(&wm.version);
    if (SDL_GetWindowWMInfo(win, &wm) && wm.subsystem == SDL_SYSWM_UIKIT) {
        return wm.info.uikit.window;
    }
    return nil;
}

static UIView *tml_find_eagl_view(UIView *root) {
    if (!root) return nil;
    if ([root.layer isKindOfClass:[CAEAGLLayer class]])
        return root;
    for (UIView *sub in root.subviews) {
        UIView *found = tml_find_eagl_view(sub);
        if (found) return found;
    }
    return nil;
}

static CGFloat tml_compute_scale_for_mode(int mode, UIScreen *screen) {
    UIScreen *sc = screen ?: [UIScreen mainScreen];
    CGFloat native = sc.nativeScale > 0.0 ? sc.nativeScale : 2.0;
    CGRect bounds = sc.bounds;
    CGFloat hPts = fmin(bounds.size.width, bounds.size.height);
    if (hPts < 200.0) hPts = 390.0;

    switch (mode) {
        case 1: // ~720p Power-Save
            return fmax(1.0, fmin(native, 720.0 / hPts));
        case 2: // Native Full Retina
            return native;
        case 3: // ~600p Ultra-Cool
            return fmax(1.0, fmin(native, 600.0 / hPts));
        case 0: // Balanced HD (cap at 1080p / 2x)
        default:
            return fmax(1.0, fmin(native, fmax(2.0, 1080.0 / hPts)));
    }
}

static void tml_push_synthetic_resize(SDL_Window *win, int w, int h) {
    if (!win || w <= 0 || h <= 0) return;
    SDL_Event ev1, ev2;
    memset(&ev1, 0, sizeof(ev1));
    ev1.type = SDL_WINDOWEVENT;
    ev1.window.timestamp = SDL_GetTicks();
    ev1.window.windowID = SDL_GetWindowID(win);
    ev1.window.event = SDL_WINDOWEVENT_SIZE_CHANGED;
    ev1.window.data1 = w;
    ev1.window.data2 = h;
    ev2 = ev1;
    ev2.window.event = SDL_WINDOWEVENT_RESIZED;

    pthread_mutex_lock(&g_input_lock);
    synth_push_locked(&ev1);
    synth_push_locked(&ev2);
    pthread_mutex_unlock(&g_input_lock);
}

static void tml_request_landscape(UIWindow *uiWin, int wait_ms) {
    if (!pthread_main_np()) return;
    tml_install_orientation_hooks(uiWin);
    UIWindowScene *scene = uiWin ? uiWin.windowScene : nil;
    if (!scene) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                scene = (UIWindowScene *)s;
                break;
            }
        }
        if (uiWin && scene) uiWin.windowScene = scene;
    }
    if (uiWin && uiWin.rootViewController) {
        if (@available(iOS 16.0, *)) {
            [uiWin.rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
        }
    }
    if (@available(iOS 16.0, *)) {
        if (scene && !UIInterfaceOrientationIsLandscape(scene.interfaceOrientation)) {
            UIWindowSceneGeometryPreferencesIOS *prefs =
                [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscapeRight];
            [scene requestGeometryUpdateWithPreferences:prefs errorHandler:^(NSError * _Nonnull error) {
                if (error) {
                    tml_log("orientation note: %s", error.localizedDescription.UTF8String);
                }
            }];
        }
    }
    if (wait_ms > 0) {
        int elapsed = 0;
        while (elapsed < wait_ms) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
            elapsed += 10;
            if (uiWin && uiWin.bounds.size.width > uiWin.bounds.size.height)
                break;
        }
    }
}

static __weak UIView *g_main_gl_view = nil;
static void (*g_orig_glview_set_scale)(id, SEL, CGFloat) = NULL;
static void (*g_orig_glview_layout)(id, SEL) = NULL;
static int g_glview_hooks_installed = 0;
static int g_last_fna_w = 0;
static int g_last_fna_h = 0;

static void tml_sync_window_and_drawable(SDL_Window *window, int emit_resize);
static void tml_ensure_display_pacer(void);

static CGFloat tml_effective_gl_scale(UIView *view) {
    UIScreen *sc = (view && view.window && view.window.screen) ? view.window.screen : [UIScreen mainScreen];
    int mode = atomic_load_explicit(&g_render_res_mode, memory_order_acquire);
    CGFloat s = tml_compute_scale_for_mode(mode, sc);
    return (s > 0.5) ? s : 2.0;
}

static void tml_glview_set_scale_imp(id self, SEL _cmd, CGFloat scale) {
    (void)scale;
    CGFloat enforced = tml_effective_gl_scale((UIView *)self);
    g_target_scale = enforced;
    if (g_orig_glview_set_scale) {
        g_orig_glview_set_scale(self, _cmd, enforced);
    }
    UIView *v = (UIView *)self;
    if (fabs(v.layer.contentsScale - enforced) > 0.001) {
        v.layer.contentsScale = enforced;
    }
    v.layer.magnificationFilter = kCAFilterLinear;
}

static void tml_glview_layout_imp(id self, SEL _cmd) {
    UIView *v = (UIView *)self;
    g_main_gl_view = v;
    CGFloat enforced = tml_effective_gl_scale(v);
    g_target_scale = enforced;
    if (g_orig_glview_set_scale && fabs(v.contentScaleFactor - enforced) > 0.001) {
        g_orig_glview_set_scale(self, @selector(setContentScaleFactor:), enforced);
    }
    if (fabs(v.layer.contentsScale - enforced) > 0.001) {
        v.layer.contentsScale = enforced;
    }
    v.layer.magnificationFilter = kCAFilterLinear;
    if (g_orig_glview_layout) {
        g_orig_glview_layout(self, _cmd);
    }
    if (g_main_window && !atomic_load_explicit(&g_resigning_active, memory_order_acquire) &&
        SDL_GL_GetCurrentContext() != NULL) {
        int dw = 0, dh = 0;
        SDL_GL_GetDrawableSize(g_main_window, &dw, &dh);
        // Match SDL_uikitopenglview / CAEAGLLayer integer truncation (with tiny epsilon for exact integers).
        int expW = (int)(v.bounds.size.width * enforced + 1e-4);
        int expH = (int)(v.bounds.size.height * enforced + 1e-4);
        if (abs(dw - expW) > 1 || abs(dh - expH) > 1) {
            SEL updSel = NSSelectorFromString(@"updateFrame");
            if ([v respondsToSelector:updSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                [v performSelector:updSel];
#pragma clang diagnostic pop
                SDL_GL_GetDrawableSize(g_main_window, &dw, &dh);
            }
        }
        if (dw >= 320 && dh >= 200 && (dw != g_drawable_w || dh != g_drawable_h)) {
            g_drawable_w = dw;
            g_drawable_h = dh;
            atomic_store_explicit(&g_bounds_dirty, 1, memory_order_release);
        }
    }
}

static void tml_install_eagl_view_hooks(void) {
    if (g_glview_hooks_installed) return;
    Class glCls = NSClassFromString(@"SDL_uikitopenglview");
    if (!glCls) return;
    g_glview_hooks_installed = 1;

    SEL scaleSel = @selector(setContentScaleFactor:);
    Method mScale = class_getInstanceMethod(glCls, scaleSel);
    if (mScale) {
        IMP orig = method_getImplementation(mScale);
        const char *enc = method_getTypeEncoding(mScale);
        g_orig_glview_set_scale = (void (*)(id, SEL, CGFloat))orig;
        if (!class_addMethod(glCls, scaleSel, (IMP)tml_glview_set_scale_imp, enc)) {
            g_orig_glview_set_scale = (void (*)(id, SEL, CGFloat))class_replaceMethod(glCls, scaleSel, (IMP)tml_glview_set_scale_imp, enc);
        }
    }

    SEL layoutSel = @selector(layoutSubviews);
    Method mLayout = class_getInstanceMethod(glCls, layoutSel);
    if (mLayout) {
        IMP orig = method_getImplementation(mLayout);
        const char *enc = method_getTypeEncoding(mLayout);
        g_orig_glview_layout = (void (*)(id, SEL))orig;
        if (!class_addMethod(glCls, layoutSel, (IMP)tml_glview_layout_imp, enc)) {
            g_orig_glview_layout = (void (*)(id, SEL))class_replaceMethod(glCls, layoutSel, (IMP)tml_glview_layout_imp, enc);
        }
    }
}

static void tml_sync_window_and_drawable(SDL_Window *window, int emit_resize) {
    SDL_Window *win = window ? window : g_main_window;
    if (!win || atomic_load_explicit(&g_modal_active, memory_order_acquire))
        return;
    atomic_store_explicit(&g_bounds_dirty, 0, memory_order_release);
    tml_install_eagl_view_hooks();

    @autoreleasepool {
        UIWindow *uiWin = tml_get_uikit_window(win);
        if (uiWin && uiWin.windowScene) {
            CGRect sb = uiWin.windowScene.coordinateSpace.bounds;
            if (sb.size.width > 0 && sb.size.height > 0 && !CGRectEqualToRect(uiWin.frame, sb)) {
                uiWin.frame = sb;
                [uiWin layoutIfNeeded];
            }
        }
        int mode = atomic_load_explicit(&g_render_res_mode, memory_order_acquire);
        g_target_scale = tml_compute_scale_for_mode(mode, uiWin ? uiWin.screen : [UIScreen mainScreen]);

        UIView *glView = uiWin ? (tml_find_eagl_view(uiWin.rootViewController.view) ?: tml_find_eagl_view(uiWin)) : nil;
        int dw = 0, dh = 0;
        if (glView && glView.window != nil && uiWin) {
            g_main_gl_view = glView;
            CGRect tf = glView.superview ? glView.superview.bounds : uiWin.bounds;
            BOOL changed = NO;
            if (tf.size.width > 0 && tf.size.height > 0 && !CGRectEqualToRect(glView.frame, tf)) {
                glView.frame = tf;
                [glView setNeedsLayout];
                [glView layoutIfNeeded];
                changed = YES;
            }
            if (fabs(glView.contentScaleFactor - g_target_scale) > 0.001 ||
                fabs(glView.layer.contentsScale - g_target_scale) > 0.001) {
                glView.contentScaleFactor = g_target_scale;
                glView.layer.contentsScale = g_target_scale;
                glView.layer.magnificationFilter = kCAFilterLinear;
                changed = YES;
            }
            SDL_GL_GetDrawableSize(win, &dw, &dh);
            int expW = (int)(glView.bounds.size.width * glView.contentScaleFactor + 1e-4);
            int expH = (int)(glView.bounds.size.height * glView.contentScaleFactor + 1e-4);
            if (!atomic_load_explicit(&g_resigning_active, memory_order_acquire) &&
                SDL_GL_GetCurrentContext() != NULL &&
                (changed || abs(dw - expW) > 1 || abs(dh - expH) > 1)) {
                SEL updSel = NSSelectorFromString(@"updateFrame");
                if ([glView respondsToSelector:updSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                    [glView performSelector:updSel];
#pragma clang diagnostic pop
                }
                SDL_GL_GetDrawableSize(win, &dw, &dh);
            }
            tml_ensure_display_pacer();
        } else {
            CGRect pts = (uiWin && uiWin.bounds.size.width > 0) ? uiWin.bounds : [UIScreen mainScreen].bounds;
            dw = (int)(fmax(pts.size.width, pts.size.height) * g_target_scale + 1e-4);
            dh = (int)(fmin(pts.size.width, pts.size.height) * g_target_scale + 1e-4);
        }

        if (dw >= 320 && dh >= 200) {
            int sizeChanged = (dw != g_drawable_w || dh != g_drawable_h);
            int fnaNeedsSync = (emit_resize && (dw != g_last_fna_w || dh != g_last_fna_h));
            g_drawable_w = dw;
            g_drawable_h = dh;
            if (g_mouse_x >= dw) g_mouse_x = dw - 1;
            if (g_mouse_y >= dh) g_mouse_y = dh - 1;
            if (sizeChanged || fnaNeedsSync) {
                int pxW = 0, pxH = 0;
                SDL_GetWindowSizeInPixels(win, &pxW, &pxH);
                tml_log("drawable synced -> %dx%d (winPx=%dx%d, scale=%.2fx)", dw, dh, pxW, pxH, (double)g_target_scale);
                if (uiWin) tml_overlay_bring_to_front((__bridge void *)uiWin);
                if (emit_resize) {
                    g_last_fna_w = dw;
                    g_last_fna_h = dh;
                    tml_push_synthetic_resize(win, dw, dh);
                }
            }
        }
    }
}

void tml_FNA3D_GetDrawableSize(void *window, int *w, int *h) {
    SDL_Window *win = window ? (SDL_Window *)window : g_main_window;
    if (win && (atomic_load_explicit(&g_bounds_dirty, memory_order_acquire) ||
                (!g_main_gl_view && SDL_GL_GetCurrentContext() != NULL))) {
        tml_sync_window_and_drawable(win, 0);
    }
    if (w) *w = g_drawable_w;
    if (h) *h = g_drawable_h;
}

// ---- Public Input API (called from SwiftUI) ---------------------------------

static void push_mouse_event_locked(Uint32 type, int button, int x, int y) {
    SDL_Event ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = type;
    ev.button.timestamp = SDL_GetTicks();
    ev.button.windowID = main_window_id();
    ev.button.which = 0;
    ev.button.button = (Uint8)button;
    ev.button.state = (type == SDL_MOUSEBUTTONDOWN) ? SDL_PRESSED : SDL_RELEASED;
    ev.button.clicks = 1;
    ev.button.x = x;
    ev.button.y = y;
    synth_push_locked(&ev);
}

static void update_mouse_pos_locked(float norm_x, float norm_y) {
    if (norm_x < 0.0f) norm_x = 0.0f;
    if (norm_x > 1.0f) norm_x = 1.0f;
    if (norm_y < 0.0f) norm_y = 0.0f;
    if (norm_y > 1.0f) norm_y = 1.0f;
    int px = (int)lroundf(norm_x * (float)(g_drawable_w - 1));
    int py = (int)lroundf(norm_y * (float)(g_drawable_h - 1));
    g_mouse_x = px;
    g_mouse_y = py;
}

void tml_input_push_key(int sdl_scancode, int sdl_keycode, int pressed) {
    SDL_Event ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = pressed ? SDL_KEYDOWN : SDL_KEYUP;
    ev.key.timestamp = SDL_GetTicks();
    ev.key.windowID = main_window_id();
    ev.key.state = pressed ? SDL_PRESSED : SDL_RELEASED;
    ev.key.repeat = 0;
    ev.key.keysym.scancode = (SDL_Scancode)sdl_scancode;
    ev.key.keysym.sym = (SDL_Keycode)sdl_keycode;
    ev.key.keysym.mod = KMOD_NONE;

    pthread_mutex_lock(&g_input_lock);
    synth_push_locked(&ev);
    pthread_mutex_unlock(&g_input_lock);
}

void tml_input_push_mouse_button(int button, int pressed, int use_current_pos, float norm_x, float norm_y) {
    uint32_t mask = SDL_BUTTON(button);
    pthread_mutex_lock(&g_input_lock);
    if (!use_current_pos) {
        update_mouse_pos_locked(norm_x, norm_y);
    }
    if (pressed) {
        g_mouse_buttons |= mask;
        push_mouse_event_locked(SDL_MOUSEBUTTONDOWN, button, g_mouse_x, g_mouse_y);
    } else {
        g_mouse_buttons &= ~mask;
        push_mouse_event_locked(SDL_MOUSEBUTTONUP, button, g_mouse_x, g_mouse_y);
    }
    pthread_mutex_unlock(&g_input_lock);
}

void tml_input_push_mouse_move(float norm_x, float norm_y) {
    pthread_mutex_lock(&g_input_lock);
    update_mouse_pos_locked(norm_x, norm_y);
    pthread_mutex_unlock(&g_input_lock);
}

void tml_input_push_mouse_wheel(int wheel_y) {
    SDL_Event ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = SDL_MOUSEWHEEL;
    ev.wheel.timestamp = SDL_GetTicks();
    ev.wheel.windowID = main_window_id();
    ev.wheel.which = 0;
    ev.wheel.x = 0;
    ev.wheel.y = wheel_y;
    ev.wheel.direction = SDL_MOUSEWHEEL_NORMAL;
    pthread_mutex_lock(&g_input_lock);
    synth_push_locked(&ev);
    pthread_mutex_unlock(&g_input_lock);
}

void tml_input_push_text(const char *utf8_text) {
    if (!utf8_text || !utf8_text[0]) return;
    size_t len = strlen(utf8_text);
    size_t off = 0;
    while (off < len) {
        SDL_Event ev;
        memset(&ev, 0, sizeof(ev));
        ev.type = SDL_TEXTINPUT;
        ev.text.timestamp = SDL_GetTicks();
        ev.text.windowID = main_window_id();
        size_t chunk = len - off;
        if (chunk > sizeof(ev.text.text) - 1) chunk = sizeof(ev.text.text) - 1;
        while (chunk > 1 && off + chunk < len && (((unsigned char)utf8_text[off + chunk]) & 0xC0) == 0x80)
            chunk--;
        memcpy(ev.text.text, utf8_text + off, chunk);
        ev.text.text[chunk] = '\0';
        pthread_mutex_lock(&g_input_lock);
        synth_push_locked(&ev);
        pthread_mutex_unlock(&g_input_lock);
        off += chunk;
    }
}

void tml_input_set_joystick(float dx, float dy) {
    const float dead = 0.25f;
    int nw = (dy < -dead) ? 1 : 0;
    int ns = (dy > dead) ? 1 : 0;
    int na = (dx < -dead) ? 1 : 0;
    int nd = (dx > dead) ? 1 : 0;
    if (nw != g_joy_w) { g_joy_w = nw; tml_input_push_key(SDL_SCANCODE_W, SDLK_w, nw); }
    if (ns != g_joy_s) { g_joy_s = ns; tml_input_push_key(SDL_SCANCODE_S, SDLK_s, ns); }
    if (na != g_joy_a) { g_joy_a = na; tml_input_push_key(SDL_SCANCODE_A, SDLK_a, na); }
    if (nd != g_joy_d) { g_joy_d = nd; tml_input_push_key(SDL_SCANCODE_D, SDLK_d, nd); }
}

void tml_input_set_aim_stick(float dx, float dy, int active, int use_button) {
    pthread_mutex_lock(&g_input_lock);
    if (active) {
        atomic_store_explicit(&g_aim_stick_active, 1, memory_order_release);
        // Position cursor on a ring around player screen center (0.5, 0.48)
        float radiusX = 0.22f;
        float radiusY = 0.28f;
        float nx = 0.50f + dx * radiusX;
        float ny = 0.48f + dy * radiusY;
        update_mouse_pos_locked(nx, ny);

        if (use_button != g_aim_stick_button) {
            if (g_aim_stick_button != 0) {
                uint32_t oldMask = SDL_BUTTON(g_aim_stick_button);
                g_mouse_buttons &= ~oldMask;
                push_mouse_event_locked(SDL_MOUSEBUTTONUP, g_aim_stick_button, g_mouse_x, g_mouse_y);
            }
            g_aim_stick_button = use_button;
            if (use_button != 0) {
                uint32_t mask = SDL_BUTTON(use_button);
                g_mouse_buttons |= mask;
                push_mouse_event_locked(SDL_MOUSEBUTTONDOWN, use_button, g_mouse_x, g_mouse_y);
            }
        }
    } else {
        atomic_store_explicit(&g_aim_stick_active, 0, memory_order_release);
        if (g_aim_stick_button != 0) {
            uint32_t mask = SDL_BUTTON(g_aim_stick_button);
            g_mouse_buttons &= ~mask;
            push_mouse_event_locked(SDL_MOUSEBUTTONUP, g_aim_stick_button, g_mouse_x, g_mouse_y);
            g_aim_stick_button = 0;
        }
    }
    pthread_mutex_unlock(&g_input_lock);
}

// ---- Configuration & Telemetry Getters/Setters ------------------------------

void tml_sdl_notify_menu_active(int active) {
    int norm = active ? 1 : 0;
    int prev = atomic_exchange_explicit(&g_menu_active, norm, memory_order_acq_rel);
    if (prev != norm) {
        tml_overlay_notify_menu_active(norm);
    }
}

int tml_touch_get_menu_active(void) { return atomic_load_explicit(&g_menu_active, memory_order_acquire); }
void tml_touch_set_control_mode(int mode) { atomic_store_explicit(&g_control_mode, mode, memory_order_release); }
int tml_touch_get_control_mode(void) { return atomic_load_explicit(&g_control_mode, memory_order_acquire); }
void tml_touch_set_smart_cursor(int enabled) { atomic_store_explicit(&g_smart_cursor, enabled ? 1 : 0, memory_order_release); }
int tml_touch_get_smart_cursor(void) { return atomic_load_explicit(&g_smart_cursor, memory_order_acquire); }

void tml_touch_set_target_fps_mode(int mode) {
    if (mode < 0 || mode > 3) mode = 0;
    atomic_store_explicit(&g_target_fps_mode, mode, memory_order_release);
    tml_wake_pacer_runloop();
}
int tml_touch_get_target_fps_mode(void) { return atomic_load_explicit(&g_target_fps_mode, memory_order_acquire); }
int tml_sdl_get_max_display_fps(void) { return g_max_display_fps > 0 ? g_max_display_fps : 60; }

void tml_touch_set_auto_thermal_guard(int enabled) {
    atomic_store_explicit(&g_auto_thermal_guard, enabled ? 1 : 0, memory_order_release);
    tml_wake_pacer_runloop();
}
int tml_touch_get_auto_thermal_guard(void) { return atomic_load_explicit(&g_auto_thermal_guard, memory_order_acquire); }
int tml_sdl_get_thermal_state(void) { return atomic_load_explicit(&g_thermal_state, memory_order_acquire); }

int tml_sdl_get_effective_target_fps(void) {
    int mode = atomic_load_explicit(&g_target_fps_mode, memory_order_acquire);
    int fps = 60;
    if (mode == 1) fps = 120;
    else if (mode == 2) fps = 40;
    else if (mode == 3) fps = 30;
    int max_disp = g_max_display_fps > 0 ? g_max_display_fps : 60;
    if (fps > max_disp) fps = max_disp;
    if (atomic_load_explicit(&g_auto_thermal_guard, memory_order_acquire)) {
        int th = atomic_load_explicit(&g_thermal_state, memory_order_acquire);
        if (th >= 3 && fps > 30) fps = 30;
        else if (th == 2 && fps > 40) fps = 40;
    }
    return fps;
}

void tml_touch_set_render_resolution_mode(int mode) {
    if (mode < 0 || mode > 3) mode = 0;
    atomic_store_explicit(&g_render_res_mode, mode, memory_order_release);
    atomic_store_explicit(&g_bounds_dirty, 1, memory_order_release);
}
int tml_touch_get_render_resolution_mode(void) { return atomic_load_explicit(&g_render_res_mode, memory_order_acquire); }

void tml_sdl_get_drawable_size(int *out_w, int *out_h) {
    if (out_w) *out_w = g_drawable_w;
    if (out_h) *out_h = g_drawable_h;
}

void tml_sdl_get_resolution_preview(int mode, int *out_w, int *out_h, float *out_scale) {
    UIWindow *uiWin = tml_get_uikit_window(g_main_window);
    UIScreen *sc = uiWin ? uiWin.screen : [UIScreen mainScreen];
    CGFloat s = tml_compute_scale_for_mode(mode, sc);
    CGRect pts = (uiWin && uiWin.bounds.size.width > 0) ? uiWin.bounds : sc.bounds;
    if (out_w) *out_w = (int)llround(fmax(pts.size.width, pts.size.height) * s);
    if (out_h) *out_h = (int)llround(fmin(pts.size.width, pts.size.height) * s);
    if (out_scale) *out_scale = (float)s;
}

void tml_sdl_notify_app_resign_active(int resigning) {
    int prev = atomic_exchange_explicit(&g_resigning_active, resigning ? 1 : 0, memory_order_acq_rel);
    if (resigning && !prev) {
        tml_sdl_reset_touches();
        tml_wake_pacer_waiters();
    } else if (!resigning && prev) {
        atomic_store_explicit(&g_bounds_dirty, 1, memory_order_release);
        tml_wake_pacer_waiters();
    }
}

void tml_sdl_notify_window_bounds_changed(void) {
    atomic_store_explicit(&g_bounds_dirty, 1, memory_order_release);
}

void tml_sdl_reset_touches(void) {
    pthread_mutex_lock(&g_input_lock);
    memset(g_fingers, 0, sizeof(g_fingers));
    g_two_finger_active = 0;
    g_two_finger_tap_candidate = 0;
    if (g_mouse_buttons & SDL_BUTTON_LMASK) {
        g_mouse_buttons &= ~SDL_BUTTON_LMASK;
        push_mouse_event_locked(SDL_MOUSEBUTTONUP, SDL_BUTTON_LEFT, g_mouse_x, g_mouse_y);
    }
    if (g_mouse_buttons & SDL_BUTTON_RMASK) {
        g_mouse_buttons &= ~SDL_BUTTON_RMASK;
        push_mouse_event_locked(SDL_MOUSEBUTTONUP, SDL_BUTTON_RIGHT, g_mouse_x, g_mouse_y);
    }
    g_aim_stick_button = 0;
    atomic_store_explicit(&g_aim_stick_active, 0, memory_order_release);
    pthread_mutex_unlock(&g_input_lock);

    if (g_joy_w) { g_joy_w = 0; tml_input_push_key(SDL_SCANCODE_W, SDLK_w, 0); }
    if (g_joy_a) { g_joy_a = 0; tml_input_push_key(SDL_SCANCODE_A, SDLK_a, 0); }
    if (g_joy_s) { g_joy_s = 0; tml_input_push_key(SDL_SCANCODE_S, SDLK_s, 0); }
    if (g_joy_d) { g_joy_d = 0; tml_input_push_key(SDL_SCANCODE_D, SDLK_d, 0); }
}

void tml_sdl_set_modal_active(int active) {
    atomic_store_explicit(&g_modal_active, active ? 1 : 0, memory_order_release);
    if (active) tml_sdl_reset_touches();
    tml_wake_pacer_waiters();
}

void tml_sdl_wait_until_active(void) {
    while (atomic_load_explicit(&g_resigning_active, memory_order_acquire) != 0) {
        if (pthread_main_np()) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
            if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
                atomic_store_explicit(&g_resigning_active, 0, memory_order_release);
                break;
            }
        } else {
            usleep(50000);
        }
    }
}

void tml_sdl_get_fps_snapshot(int *out_fps, int *out_frame_ms) {
    if (out_fps) *out_fps = atomic_load_explicit(&g_live_fps, memory_order_acquire);
    if (out_frame_ms) *out_frame_ms = atomic_load_explicit(&g_live_frame_ms, memory_order_acquire);
}

// ---- Finger Gesture Handling (Direct Screen Touch -> FNA Mouse/Wheel) -------

static void handle_finger_event(const SDL_Event *ev) {
    // When right aim stick is actively aiming, still track finger down outside HUD without overriding aim cursor.
    int aim_held = atomic_load_explicit(&g_aim_stick_active, memory_order_acquire);
    uint32_t now = SDL_GetTicks();

    if (ev->type == SDL_FINGERDOWN) {
        prune_stale_fingers(now);
        int slot = find_finger(ev->tfinger.fingerId);
        if (slot < 0) slot = alloc_finger(ev->tfinger.fingerId);
        if (slot < 0) return;

        g_fingers[slot].start_x = ev->tfinger.x;
        g_fingers[slot].start_y = ev->tfinger.y;
        g_fingers[slot].cur_x = ev->tfinger.x;
        g_fingers[slot].cur_y = ev->tfinger.y;
        g_fingers[slot].down_ticks = now;
        g_fingers[slot].last_ticks = now;
        g_fingers[slot].moved = 0;

        int active = count_active_fingers();
        if (active == 1 && !aim_held) {
            g_two_finger_active = 0;
            g_two_finger_tap_candidate = 0;
            tml_input_push_mouse_button(SDL_BUTTON_LEFT, 1, 0, ev->tfinger.x, ev->tfinger.y);
        } else if (active == 2) {
            if ((g_mouse_buttons & SDL_BUTTON_LMASK) && !aim_held) {
                tml_input_push_mouse_button(SDL_BUTTON_LEFT, 0, 1, 0, 0);
            }
            g_two_finger_active = 1;
            g_two_finger_tap_candidate = 1;
            g_two_finger_start_ticks = now;
            g_two_finger_last_mid_y = two_finger_mid_y();
            g_two_finger_scroll_accum = 0.0f;
        }
    } else if (ev->type == SDL_FINGERMOTION) {
        int slot = find_finger(ev->tfinger.fingerId);
        if (slot < 0) return;
        g_fingers[slot].cur_x = ev->tfinger.x;
        g_fingers[slot].cur_y = ev->tfinger.y;
        g_fingers[slot].last_ticks = now;

        int active = count_active_fingers();
        if (active == 1 && !g_two_finger_active && !aim_held) {
            if (!g_fingers[slot].moved) {
                if (hypotf(ev->tfinger.x - g_fingers[slot].start_x, ev->tfinger.y - g_fingers[slot].start_y) >= 0.01f) {
                    g_fingers[slot].moved = 1;
                }
            }
            if (g_fingers[slot].moved) {
                tml_input_push_mouse_move(ev->tfinger.x, ev->tfinger.y);
            }
        } else if (active >= 2 && g_two_finger_active) {
            float mid_y = two_finger_mid_y();
            float dy = mid_y - g_two_finger_last_mid_y;
            if (fabsf(dy) > 0.005f) {
                g_two_finger_scroll_accum += dy;
                g_two_finger_last_mid_y = mid_y;
                const float step = 0.045f;
                while (fabsf(g_two_finger_scroll_accum) >= step) {
                    g_two_finger_tap_candidate = 0;
                    int dir = (g_two_finger_scroll_accum > 0.0f) ? 1 : -1;
                    tml_input_push_mouse_wheel(dir);
                    g_two_finger_scroll_accum -= (float)dir * step;
                }
            }
        }
    } else if (ev->type == SDL_FINGERUP) {
        int slot = find_finger(ev->tfinger.fingerId);
        if (slot < 0) return;
        float cx = ev->tfinger.x;
        float cy = ev->tfinger.y;
        g_fingers[slot].active = 0;
        int remaining = count_active_fingers();

        if (g_two_finger_tap_candidate && remaining == 1 && (now - g_two_finger_start_ticks) < 280u) {
            int other = -1;
            for (int i = 0; i < MAX_FINGERS; i++)
                if (g_fingers[i].active) { other = i; break; }
            float mx = other >= 0 ? 0.5f * (cx + g_fingers[other].cur_x) : cx;
            float my = other >= 0 ? 0.5f * (cy + g_fingers[other].cur_y) : cy;
            tml_input_push_mouse_button(SDL_BUTTON_RIGHT, 1, 0, mx, my);
            tml_input_push_mouse_button(SDL_BUTTON_RIGHT, 0, 1, 0, 0);
            g_two_finger_tap_candidate = 0;
        } else if (!g_two_finger_active && remaining == 0 && !aim_held) {
            if (g_mouse_buttons & SDL_BUTTON_LMASK) {
                tml_input_push_mouse_button(SDL_BUTTON_LEFT, 0, 1, 0, 0);
            }
        }
        if (remaining == 0) {
            g_two_finger_active = 0;
            g_two_finger_tap_candidate = 0;
            g_two_finger_scroll_accum = 0.0f;
        }
    }
}

// ---- Wrapped SDL2 Entry Points ----------------------------------------------

static int tml_SDL_Init(Uint32 flags) {
    @autoreleasepool {
        [UIApplication sharedApplication].idleTimerDisabled = YES;
        NSInteger maxFps = [UIScreen mainScreen].maximumFramesPerSecond;
        g_max_display_fps = (maxFps >= 90) ? (int)maxFps : 60;
        g_target_scale = tml_compute_scale_for_mode(
            atomic_load_explicit(&g_render_res_mode, memory_order_acquire),
            [UIScreen mainScreen]);
        CGRect pts = [UIScreen mainScreen].bounds;
        g_drawable_w = (int)(fmax(pts.size.width, pts.size.height) * g_target_scale + 1e-4);
        g_drawable_h = (int)(fmin(pts.size.width, pts.size.height) * g_target_scale + 1e-4);
        g_mouse_x = g_drawable_w / 2;
        g_mouse_y = g_drawable_h / 2;
    }
    SDL_SetHint(SDL_HINT_ORIENTATIONS, "LandscapeLeft LandscapeRight");
    SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "2");
    SDL_SetHint(SDL_HINT_TOUCH_MOUSE_EVENTS, "0");
    SDL_SetHint(SDL_HINT_MOUSE_TOUCH_EVENTS, "0");
    SDL_SetHint(SDL_HINT_ACCELEROMETER_AS_JOYSTICK, "0");
    SDL_SetHint(SDL_HINT_GAMECONTROLLER_USE_BUTTON_LABELS, "1");
    int rc = SDL_Init(flags & ~SDL_INIT_HAPTIC);
    tml_log("SDL_Init => %d (screen=%dx%d, scale=%.2fx, maxFps=%d)", rc, g_drawable_w, g_drawable_h, (double)g_target_scale, g_max_display_fps);
    return rc;
}

static int tml_SDL_GL_SetAttribute(SDL_GLattr attr, int value) {
    switch (attr) {
        case SDL_GL_CONTEXT_PROFILE_MASK: return SDL_GL_SetAttribute(attr, SDL_GL_CONTEXT_PROFILE_ES);
        case SDL_GL_CONTEXT_MAJOR_VERSION: return SDL_GL_SetAttribute(attr, 3);
        case SDL_GL_CONTEXT_MINOR_VERSION: return SDL_GL_SetAttribute(attr, 0);
        case SDL_GL_CONTEXT_FLAGS: return 0;
        case SDL_GL_DEPTH_SIZE: return SDL_GL_SetAttribute(attr, value > 0 ? 24 : 0);
        case SDL_GL_STENCIL_SIZE: return SDL_GL_SetAttribute(attr, value > 0 ? 8 : 0);
        default: return SDL_GL_SetAttribute(attr, value);
    }
}

extern void tml_bridge_dismiss_boot_window(void);

static SDL_Window *tml_SDL_CreateWindow(const char *title, int x, int y, int w, int h, Uint32 flags) {
    (void)x; (void)y; (void)w; (void)h; (void)flags;
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_PROFILE_MASK, SDL_GL_CONTEXT_PROFILE_ES);
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, 3);
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, 0);
    SDL_GL_SetAttribute(SDL_GL_DOUBLEBUFFER, 1);
    SDL_GL_SetAttribute(SDL_GL_DEPTH_SIZE, 24);
    SDL_GL_SetAttribute(SDL_GL_STENCIL_SIZE, 8);

    tml_install_eagl_view_hooks();
    Uint32 ios_flags = SDL_WINDOW_OPENGL | SDL_WINDOW_FULLSCREEN | SDL_WINDOW_SHOWN | SDL_WINDOW_ALLOW_HIGHDPI | SDL_WINDOW_RESIZABLE;
    SDL_Window *win = SDL_CreateWindow(title ? title : "tModLoader", 0, 0, 0, 0, ios_flags);
    g_main_window = win;
    g_last_fna_w = g_drawable_w;
    g_last_fna_h = g_drawable_h;
    if (win) {
        UIWindow *uiWin = tml_get_uikit_window(win);
        if (uiWin) {
            uiWin.backgroundColor = [UIColor colorWithRed:0.05 green:0.08 blue:0.14 alpha:1.0];
            [uiWin makeKeyAndVisible];
            tml_request_landscape(uiWin, 250);
            tml_overlay_attach_to_window((__bridge void *)uiWin);
            tml_overlay_pump_startup();
            tml_bridge_dismiss_boot_window();
            tml_overlay_pump_startup();
        }
        tml_sync_window_and_drawable(win, 0);
        tml_log("SDL_CreateWindow -> %p (%dx%d)", (void *)win, g_drawable_w, g_drawable_h);
    }
    return win;
}

static SDL_GLContext tml_SDL_GL_CreateContext(SDL_Window *window) {
    SDL_GLContext ctx = SDL_GL_CreateContext(window);
    if (ctx && window) {
        tml_sync_window_and_drawable(window, 0);
        UIWindow *uiWin = tml_get_uikit_window(window);
        if (uiWin) {
            UIView *glView = tml_find_eagl_view(uiWin.rootViewController.view) ?: tml_find_eagl_view(uiWin);
            if (glView) {
                glView.multipleTouchEnabled = YES;
                glView.exclusiveTouch = NO;
            }
            tml_overlay_attach_to_window((__bridge void *)uiWin);
            tml_overlay_bring_to_front((__bridge void *)uiWin);
            tml_overlay_pump_startup();
        }
        SDL_GL_SetSwapInterval(0); // Pacing is handled cleanly by TMLDisplayLinkPacer
        tml_ensure_display_pacer();
        tml_log("SDL_GL_CreateContext -> %p (%dx%d)", (void *)ctx, g_drawable_w, g_drawable_h);
    }
    return ctx;
}

static int tml_SDL_GL_SetSwapInterval(int interval) {
    (void)interval;
    return 0;
}
static int tml_SDL_GL_GetSwapInterval(void) { return 1; }

static void tml_SDL_GL_SwapWindow(SDL_Window *window) {
    if (atomic_load_explicit(&g_resigning_active, memory_order_acquire)) {
        tml_sdl_wait_until_active();
    }
    SDL_GL_SwapWindow(window);
    if (atomic_load_explicit(&g_bounds_dirty, memory_order_acquire)) {
        tml_sync_window_and_drawable(window, 1);
    }
}

static void tml_SDL_GetWindowSize(SDL_Window *window, int *w, int *h) {
    (void)window;
    if (w) *w = g_drawable_w;
    if (h) *h = g_drawable_h;
}

static void tml_SDL_GL_GetDrawableSize(SDL_Window *window, int *w, int *h) {
    (void)window;
    if (w) *w = g_drawable_w;
    if (h) *h = g_drawable_h;
}

static void tml_SDL_GetWindowPosition(SDL_Window *window, int *x, int *y) {
    (void)window;
    if (x) *x = 0;
    if (y) *y = 0;
}

static int tml_SDL_GetWindowBordersSize(SDL_Window *window, int *top, int *left, int *bottom, int *right) {
    (void)window;
    if (top) *top = 0;
    if (left) *left = 0;
    if (bottom) *bottom = 0;
    if (right) *right = 0;
    return 0;
}

static Uint32 tml_SDL_GetWindowFlags(SDL_Window *window) {
    Uint32 f = SDL_GetWindowFlags(window);
    return f | SDL_WINDOW_OPENGL | SDL_WINDOW_SHOWN | SDL_WINDOW_RESIZABLE | SDL_WINDOW_INPUT_FOCUS | SDL_WINDOW_MOUSE_FOCUS;
}

static void tml_SDL_SetWindowSize(SDL_Window *window, int w, int h) { (void)window; (void)w; (void)h; }
static int tml_SDL_SetWindowFullscreen(SDL_Window *window, Uint32 flags) { (void)window; (void)flags; return 0; }
static void tml_SDL_SetWindowPosition(SDL_Window *window, int x, int y) { (void)window; (void)x; (void)y; }
static void tml_SDL_SetWindowBordered(SDL_Window *window, SDL_bool bordered) { (void)window; (void)bordered; }
static void tml_SDL_SetWindowResizable(SDL_Window *window, SDL_bool resizable) { (void)window; (void)resizable; }
static void tml_SDL_SetWindowIcon(SDL_Window *window, SDL_Surface *icon) { (void)window; (void)icon; }

static int tml_SDL_GetNumVideoDisplays(void) {
    return 1;
}

static int tml_SDL_GetNumDisplayModes(int displayIndex) {
    return (displayIndex == 0) ? 1 : 0;
}

static int tml_SDL_GetDisplayBounds(int displayIndex, SDL_Rect *rect) {
    if (displayIndex != 0) return -1;
    if (rect) { rect->x = 0; rect->y = 0; rect->w = g_drawable_w; rect->h = g_drawable_h; }
    return 0;
}

static int tml_SDL_GetCurrentDisplayMode(int displayIndex, SDL_DisplayMode *mode) {
    if (displayIndex != 0) return -1;
    if (mode) {
        mode->format = SDL_PIXELFORMAT_RGBA8888;
        mode->w = g_drawable_w;
        mode->h = g_drawable_h;
        mode->refresh_rate = tml_sdl_get_effective_target_fps();
        mode->driverdata = NULL;
    }
    return 0;
}

static int tml_SDL_GetDisplayMode(int displayIndex, int modeIndex, SDL_DisplayMode *mode) {
    // Terraria.Main.LoadSettings iterates SDL_GetDisplayMode(j++, i, out mode) with swapped args.
    // Enforce both indices == 0 so j >= 1 terminates the loop cleanly instead of spinning forever.
    if (displayIndex != 0 || modeIndex != 0) return -1;
    return tml_SDL_GetCurrentDisplayMode(displayIndex, mode);
}

static const char *tml_SDL_GetDisplayName(int displayIndex) {
    return (displayIndex == 0) ? "iOS Display" : NULL;
}

static int tml_SDL_ShowSimpleMessageBox(Uint32 flags, const char *title, const char *message, SDL_Window *window) {
    (void)flags; (void)window;
    // Avoid SDL2's UIKit_ShowMessageBoxImpl which triggers iOS UISheetPresentationController SIGSEGV.
    tml_log("MessageBox [%s]: %s", title ? title : "", message ? message : "");
    return 0;
}

static int tml_SDL_ShowMessageBox(const SDL_MessageBoxData *messageboxdata, int *buttonid) {
    // Log message and select default button cleanly without crashing UIKit presentation transitions.
    if (messageboxdata) {
        tml_log("MessageBox [%s]: %s",
                messageboxdata->title ? messageboxdata->title : "",
                messageboxdata->message ? messageboxdata->message : "");
        if (buttonid) {
            int def = 0;
            for (int i = 0; i < messageboxdata->numbuttons && messageboxdata->buttons; i++) {
                if (messageboxdata->buttons[i].flags & SDL_MESSAGEBOX_BUTTON_RETURNKEY_DEFAULT) {
                    def = messageboxdata->buttons[i].buttonid;
                    break;
                }
                if (i == 0) def = messageboxdata->buttons[i].buttonid;
            }
            *buttonid = def;
        }
    } else if (buttonid) {
        *buttonid = 0;
    }
    return 0;
}

static Uint32 tml_SDL_GetMouseState(int *x, int *y) {
    pthread_mutex_lock(&g_input_lock);
    if (x) *x = g_mouse_x;
    if (y) *y = g_mouse_y;
    Uint32 b = g_mouse_buttons;
    pthread_mutex_unlock(&g_input_lock);
    return b;
}

static Uint32 tml_SDL_GetGlobalMouseState(int *x, int *y) {
    return tml_SDL_GetMouseState(x, y);
}

static int tml_SDL_ShowCursor(int toggle) {
    (void)toggle;
    return 1;
}

static void tml_SDL_WarpMouseInWindow(SDL_Window *window, int x, int y) {
    (void)window;
    pthread_mutex_lock(&g_input_lock);
    if (x >= 0 && x < g_drawable_w) g_mouse_x = x;
    if (y >= 0 && y < g_drawable_h) g_mouse_y = y;
    pthread_mutex_unlock(&g_input_lock);
}

static int tml_SDL_WarpMouseGlobal(int x, int y) {
    tml_SDL_WarpMouseInWindow(NULL, x, y);
    return 0;
}

static void tml_SDL_StartTextInput(void) { SDL_StartTextInput(); }
static void tml_SDL_StopTextInput(void) { SDL_StopTextInput(); }

static int tml_SDL_PollEvent(SDL_Event *event) {
    if (!event) return 0;

    if (!atomic_load_explicit(&g_pacer_started, memory_order_acquire) &&
        g_main_window && SDL_GL_GetCurrentContext() != NULL) {
        tml_ensure_display_pacer();
    }

    if (atomic_load_explicit(&g_bounds_dirty, memory_order_acquire) ||
        (!g_main_gl_view && g_main_window && SDL_GL_GetCurrentContext() != NULL)) {
        tml_sync_window_and_drawable(g_main_window, 1);
    }

    pthread_mutex_lock(&g_input_lock);
    int hasSynth = synth_pop_locked(event);
    pthread_mutex_unlock(&g_input_lock);
    if (hasSynth) return 1;

    while (SDL_PollEvent(event)) {
        switch (event->type) {
            case SDL_WINDOWEVENT:
                if (event->window.event == SDL_WINDOWEVENT_SIZE_CHANGED ||
                    event->window.event == SDL_WINDOWEVENT_RESIZED) {
                    tml_sync_window_and_drawable(g_main_window, 0);
                    if (g_drawable_w == g_last_fna_w && g_drawable_h == g_last_fna_h) {
                        continue;
                    }
                    g_last_fna_w = g_drawable_w;
                    g_last_fna_h = g_drawable_h;
                    event->window.data1 = g_drawable_w;
                    event->window.data2 = g_drawable_h;
                }
                return 1;
            case SDL_APP_WILLENTERBACKGROUND:
            case SDL_APP_DIDENTERBACKGROUND:
                tml_sdl_notify_app_resign_active(1);
                continue;
            case SDL_APP_WILLENTERFOREGROUND:
            case SDL_APP_DIDENTERFOREGROUND:
                tml_sdl_notify_app_resign_active(0);
                continue;
            case SDL_CONTROLLERDEVICEADDED:
                atomic_store_explicit(&g_has_controller, 1, memory_order_release);
                tml_overlay_notify_controller_changed(1);
                return 1;
            case SDL_CONTROLLERDEVICEREMOVED:
                atomic_store_explicit(&g_has_controller, 0, memory_order_release);
                tml_overlay_notify_controller_changed(0);
                return 1;
            case SDL_FINGERDOWN:
            case SDL_FINGERMOTION:
            case SDL_FINGERUP:
                handle_finger_event(event);
                pthread_mutex_lock(&g_input_lock);
                hasSynth = synth_pop_locked(event);
                pthread_mutex_unlock(&g_input_lock);
                if (hasSynth) return 1;
                continue;
            case SDL_MOUSEBUTTONDOWN:
            case SDL_MOUSEBUTTONUP:
            case SDL_MOUSEMOTION:
                // Filter raw UIKit synthetic mouse events; virtual touch & sticks synthesize exact coordinates.
                continue;
            default:
                return 1;
        }
    }
    return 0;
}

typedef struct {
    const char *name;
    void *fn;
} TMLSdlShimEntry;

static const TMLSdlShimEntry k_sdl_shims[] = {
    { "SDL_Init", (void *)tml_SDL_Init },
    { "SDL_GL_SetAttribute", (void *)tml_SDL_GL_SetAttribute },
    { "SDL_CreateWindow", (void *)tml_SDL_CreateWindow },
    { "SDL_GL_CreateContext", (void *)tml_SDL_GL_CreateContext },
    { "SDL_GL_SetSwapInterval", (void *)tml_SDL_GL_SetSwapInterval },
    { "SDL_GL_GetSwapInterval", (void *)tml_SDL_GL_GetSwapInterval },
    { "SDL_GL_SwapWindow", (void *)tml_SDL_GL_SwapWindow },
    { "SDL_GetWindowSize", (void *)tml_SDL_GetWindowSize },
    { "SDL_GetWindowSizeInPixels", (void *)tml_SDL_GL_GetDrawableSize },
    { "SDL_GL_GetDrawableSize", (void *)tml_SDL_GL_GetDrawableSize },
    { "SDL_GetWindowPosition", (void *)tml_SDL_GetWindowPosition },
    { "SDL_GetWindowBordersSize", (void *)tml_SDL_GetWindowBordersSize },
    { "SDL_GetWindowFlags", (void *)tml_SDL_GetWindowFlags },
    { "SDL_SetWindowSize", (void *)tml_SDL_SetWindowSize },
    { "SDL_SetWindowFullscreen", (void *)tml_SDL_SetWindowFullscreen },
    { "SDL_SetWindowPosition", (void *)tml_SDL_SetWindowPosition },
    { "SDL_SetWindowBordered", (void *)tml_SDL_SetWindowBordered },
    { "SDL_SetWindowResizable", (void *)tml_SDL_SetWindowResizable },
    { "SDL_SetWindowIcon", (void *)tml_SDL_SetWindowIcon },
    { "SDL_GetNumVideoDisplays", (void *)tml_SDL_GetNumVideoDisplays },
    { "SDL_GetNumDisplayModes", (void *)tml_SDL_GetNumDisplayModes },
    { "SDL_GetDisplayBounds", (void *)tml_SDL_GetDisplayBounds },
    { "SDL_GetCurrentDisplayMode", (void *)tml_SDL_GetCurrentDisplayMode },
    { "SDL_GetDesktopDisplayMode", (void *)tml_SDL_GetCurrentDisplayMode },
    { "SDL_GetDisplayMode", (void *)tml_SDL_GetDisplayMode },
    { "SDL_GetDisplayName", (void *)tml_SDL_GetDisplayName },
    { "SDL_GetMouseState", (void *)tml_SDL_GetMouseState },
    { "SDL_GetGlobalMouseState", (void *)tml_SDL_GetGlobalMouseState },
    { "SDL_ShowCursor", (void *)tml_SDL_ShowCursor },
    { "SDL_WarpMouseInWindow", (void *)tml_SDL_WarpMouseInWindow },
    { "SDL_WarpMouseGlobal", (void *)tml_SDL_WarpMouseGlobal },
    { "SDL_StartTextInput", (void *)tml_SDL_StartTextInput },
    { "SDL_StopTextInput", (void *)tml_SDL_StopTextInput },
    { "SDL_PollEvent", (void *)tml_SDL_PollEvent },
    { "SDL_ShowSimpleMessageBox", (void *)tml_SDL_ShowSimpleMessageBox },
    { "SDL_ShowMessageBox", (void *)tml_SDL_ShowMessageBox },
};

void *tml_sdl_shim_lookup(const char *symbol) {
    if (!symbol) return NULL;
    size_t count = sizeof(k_sdl_shims) / sizeof(k_sdl_shims[0]);
    for (size_t i = 0; i < count; i++) {
        if (strcmp(k_sdl_shims[i].name, symbol) == 0) {
            return k_sdl_shims[i].fn;
        }
    }
    return NULL;
}
