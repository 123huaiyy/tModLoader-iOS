// Mono 9 Dual-Mode (Interpreter + StikJIT) Native Host Bridge for tModLoader-iOS.
// Boots SDL2 UIKit app, initializes Mono 9 with statically linked SDL2 / FNA3D / FAudio / theorafile / BCL,
// wires __Internal P/Invokes and provides memory/JIT/Steam/logging telemetry to SwiftUI & managed C#.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <mach/mach.h>
#import <os/proc.h>

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <SDL2/SDL.h>
#include <SDL2/SDL_main.h>

#include <mono/utils/mono-publib.h>
#include <mono/utils/mono-logger.h>
#include <mono/metadata/assembly.h>
#include <mono/metadata/appdomain.h>
#include <mono/metadata/mono-debug.h>
#include <mono/metadata/mono-gc.h>
#include <mono/metadata/exception.h>
#include <mono/metadata/object.h>
#include <mono/jit/jit.h>
#include <mono/jit/mono-private-unstable.h>
#include <mono/mini/monovm.h>

#include "sdl_shim.h"
#include "ui/TMLOverlayBridge.h"

// Implemented by scripts/build_ios.sh generated native_syms.c
typedef struct {
    const char *name;
    void *addr;
} TMLNativeSym;

extern const TMLNativeSym tml_bcl_syms[];
extern const size_t tml_bcl_syms_count;

extern const TMLNativeSym tml_sdl_syms[];
extern const size_t tml_sdl_syms_count;

extern const TMLNativeSym tml_fna3d_syms[];
extern const size_t tml_fna3d_syms_count;

extern const TMLNativeSym tml_faudio_syms[];
extern const size_t tml_faudio_syms_count;

extern const TMLNativeSym tml_theora_syms[];
extern const size_t tml_theora_syms_count;

// StS2Mono patched Mono interpreter method redirector + System.Private.CoreLib AOT module info
MONO_API int mono_interp_redirect_method(MonoMethod *from, MonoMethod *to);
extern void *mono_aot_module_System_Private_CoreLib_info;

// ---- Apple Code-Signing JIT Detection (csops) -------------------------------

#define TML_CS_OPS_STATUS 0
#define TML_CS_DEBUGGED   0x10000000u
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

static int g_jit_detected = -1;
static char g_jit_status_text[128] = "解释器模式（兼容免越狱/无JIT）";

static int tml_detect_jit(const char *dotnet_dir) {
    if (g_jit_detected >= 0) return g_jit_detected;

    if (dotnet_dir && dotnet_dir[0]) {
        char flag_path[1024];
        snprintf(flag_path, sizeof(flag_path), "%s/DISABLE_JIT", dotnet_dir);
        struct stat st;
        if (stat(flag_path, &st) == 0) {
            g_jit_detected = 0;
            snprintf(g_jit_status_text, sizeof(g_jit_status_text), "解释器模式（用户禁用 JIT）");
            return 0;
        }
    }

    uint32_t flags = 0;
    if (csops(getpid(), TML_CS_OPS_STATUS, &flags, sizeof(flags)) == 0 && (flags & TML_CS_DEBUGGED) != 0) {
        g_jit_detected = 1;
        snprintf(g_jit_status_text, sizeof(g_jit_status_text), "ARM64 JIT 已激活（全速运行）");
    } else {
        g_jit_detected = 0;
        snprintf(g_jit_status_text, sizeof(g_jit_status_text), "解释器模式（稳定免 JIT）");
    }
    return g_jit_detected;
}

// ---- Global Paths, Logging & State ------------------------------------------

static char g_docs_dir[1024] = {0};
static char g_mods_dir[1024] = {0};
static char g_workshop_dir[1024] = {0};
static char g_dotnet_dir[1024] = {0};
static char g_bundle_dir[1024] = {0};
static char g_log_path[1024] = {0};
static char g_clip_buf[65536] = {0};

static FILE *g_log_file = NULL;
static pthread_mutex_t g_log_lock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_memory_purge_requested = 0;
static _Atomic uint64_t g_steam_id = 0;
static char g_steam_account[256] = {0};

static void tml_init_paths(void) {
    if (g_docs_dir[0] && g_bundle_dir[0]) return;
    @autoreleasepool {
        NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *docStr = docs.firstObject ?: NSTemporaryDirectory();
        strlcpy(g_docs_dir, docStr.UTF8String, sizeof(g_docs_dir));

        NSString *bundleStr = [[NSBundle mainBundle] bundlePath] ?: docStr;
        strlcpy(g_bundle_dir, bundleStr.UTF8String, sizeof(g_bundle_dir));

        snprintf(g_mods_dir, sizeof(g_mods_dir), "%s/Terraria/tModLoader/Mods", g_docs_dir);
        snprintf(g_workshop_dir, sizeof(g_workshop_dir), "%s/Terraria/tModLoader/Workshop/content/1281930", g_docs_dir);
        snprintf(g_dotnet_dir, sizeof(g_dotnet_dir), "%s/dotnet", g_docs_dir);
        snprintf(g_log_path, sizeof(g_log_path), "%s/tModLoader-iOS.log", g_docs_dir);

        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString *> *dirs = @[
            [NSString stringWithUTF8String:g_dotnet_dir],
            [NSString stringWithUTF8String:g_mods_dir],
            [NSString stringWithUTF8String:g_workshop_dir],
            [docStr stringByAppendingPathComponent:@"mods/.tmlcompat_cache"],
        ];
        for (NSString *d in dirs) {
            [fm createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
        }
    }
}

void tml_bridge_log_line(const char *msg) {
    if (!msg) return;
    pthread_mutex_lock(&g_log_lock);
    if (!g_log_file && g_log_path[0]) {
        g_log_file = fopen(g_log_path, "a");
    }
    if (g_log_file) {
        fprintf(g_log_file, "[tML-iOS] %s\n", msg);
        fflush(g_log_file);
    }
    fprintf(stderr, "[tML-iOS] %s\n", msg);
    pthread_mutex_unlock(&g_log_lock);
}

const char *tml_bridge_get_documents_dir(void) { tml_init_paths(); return g_docs_dir; }
const char *tml_bridge_get_mods_dir(void)      { tml_init_paths(); return g_mods_dir; }
const char *tml_bridge_get_workshop_dir(void)  { tml_init_paths(); return g_workshop_dir; }
const char *tml_bridge_get_dotnet_dir(void)    { tml_init_paths(); return g_dotnet_dir; }
const char *tml_bridge_get_bundle_dir(void)    { tml_init_paths(); return g_bundle_dir; }
const char *tml_bridge_get_log_path(void)      { tml_init_paths(); return g_log_path; }

int tml_bridge_is_jit_enabled(void) {
    tml_init_paths();
    return tml_detect_jit(g_dotnet_dir);
}

const char *tml_bridge_get_jit_status_text(void) {
    tml_init_paths();
    tml_detect_jit(g_dotnet_dir);
    return g_jit_status_text;
}

void tml_bridge_get_memory_snapshot(int *out_footprint_mb, int *out_total_mb) {
    task_vm_info_data_t vmInfo;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count);
    uint64_t usedBytes = (kr == KERN_SUCCESS) ? vmInfo.phys_footprint : 0;
    uint64_t availBytes = 0;
    if (@available(iOS 13.0, *)) {
        availBytes = (uint64_t)os_proc_available_memory();
    }
    uint64_t totalBytes = (availBytes > 0) ? (usedBytes + availBytes) : [NSProcessInfo processInfo].physicalMemory;
    if (out_footprint_mb) *out_footprint_mb = (int)(usedBytes / (1024ULL * 1024ULL));
    if (out_total_mb) *out_total_mb = (int)(totalBytes / (1024ULL * 1024ULL));
}

void tml_bridge_get_fps_snapshot(int *out_fps, int *out_frame_ms) {
    tml_sdl_get_fps_snapshot(out_fps, out_frame_ms);
}

int tml_bridge_get_thermal_state(void) {
    return tml_sdl_get_thermal_state();
}

int tml_bridge_get_effective_target_fps(void) {
    return tml_sdl_get_effective_target_fps();
}

void tml_bridge_request_memory_purge(void) {
    atomic_store_explicit(&g_memory_purge_requested, 1, memory_order_release);
}

int tml_bridge_consume_memory_purge_request(void) {
    return atomic_exchange_explicit(&g_memory_purge_requested, 0, memory_order_acq_rel);
}

void tml_bridge_trim_memory(void) {
    mono_gc_collect(mono_gc_max_generation());
}

void tml_bridge_set_steam_identity(uint64_t steam_id, const char *account_name_utf8) {
    atomic_store_explicit(&g_steam_id, steam_id, memory_order_release);
    if (account_name_utf8) {
        strlcpy(g_steam_account, account_name_utf8, sizeof(g_steam_account));
    }
}

uint64_t tml_bridge_get_steam_id(void) {
    return atomic_load_explicit(&g_steam_id, memory_order_acquire);
}

void tmlmono_open_url(const char *url_utf8) {
    if (!url_utf8 || !url_utf8[0]) return;
    NSString *str = [NSString stringWithUTF8String:url_utf8];
    NSURL *url = str ? [NSURL URLWithString:str] : nil;
    if (!url) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
    });
}

const char *tmlmono_get_clipboard(void) {
    __block NSString *val = nil;
    if ([NSThread isMainThread]) {
        val = [UIPasteboard generalPasteboard].string;
    } else {
        dispatch_sync(dispatch_get_main_queue(), ^{
            val = [UIPasteboard generalPasteboard].string;
        });
    }
    if (val) {
        strlcpy(g_clip_buf, val.UTF8String ?: "", sizeof(g_clip_buf));
    } else {
        g_clip_buf[0] = '\0';
    }
    return g_clip_buf;
}

void tmlmono_set_clipboard(const char *text_utf8) {
    NSString *s = text_utf8 ? [NSString stringWithUTF8String:text_utf8] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIPasteboard generalPasteboard].string = s ?: @"";
    });
}

void tmlmono_haptic_tap(int style) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIImpactFeedbackStyle st = (style == 2) ? UIImpactFeedbackStyleHeavy
                                 : (style == 1) ? UIImpactFeedbackStyleMedium
                                                : UIImpactFeedbackStyleLight;
        UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:st];
        [gen impactOccurred];
    });
}

void *tml_dlopen(const char *name, int mode) {
    (void)name; (void)mode;
    return dlopen(NULL, RTLD_LAZY);
}

// ---- Sorted Native Symbol Table Binary Search + P/Invoke Override -----------

static int sym_cmp(const void *key, const void *elem) {
    const char *k = (const char *)key;
    const TMLNativeSym *e = (const TMLNativeSym *)elem;
    return strcmp(k, e->name);
}

static void *lookup_sym_table(const TMLNativeSym *table, size_t count, const char *name) {
    if (!table || count == 0 || !name) return NULL;
    const TMLNativeSym *hit = (const TMLNativeSym *)bsearch(name, table, count, sizeof(TMLNativeSym), sym_cmp);
    return hit ? hit->addr : NULL;
}

static const TMLNativeSym k_internal_syms[] = {
    { "mono_interp_redirect_method", (void *)&mono_interp_redirect_method },
    { "tml_bridge_consume_memory_purge_request", (void *)&tml_bridge_consume_memory_purge_request },
    { "tml_bridge_get_bundle_dir", (void *)&tml_bridge_get_bundle_dir },
    { "tml_bridge_get_documents_dir", (void *)&tml_bridge_get_documents_dir },
    { "tml_bridge_get_effective_target_fps", (void *)&tml_bridge_get_effective_target_fps },
    { "tml_bridge_is_jit_enabled", (void *)&tml_bridge_is_jit_enabled },
    { "tml_bridge_prompt_text_input", (void *)&tml_bridge_prompt_text_input },
    { "tml_bridge_trim_memory", (void *)&tml_bridge_trim_memory },
    { "tml_dlopen", (void *)&tml_dlopen },
    { "tml_overlay_notify_game_loop_started", (void *)&tml_overlay_notify_game_loop_started },
    { "tml_overlay_open_workshop", (void *)&tml_overlay_open_workshop },
    { "tml_overlay_set_loading_progress_i", (void *)&tml_overlay_set_loading_progress_i },
    { "tml_overlay_set_loading_status", (void *)&tml_overlay_set_loading_status },
    { "tml_sdl_notify_menu_active", (void *)&tml_sdl_notify_menu_active },
    { "tml_sdl_wait_next_frame", (void *)&tml_sdl_wait_next_frame },
    { "tmlmono_get_clipboard", (void *)&tmlmono_get_clipboard },
    { "tmlmono_haptic_tap", (void *)&tmlmono_haptic_tap },
    { "tmlmono_open_url", (void *)&tmlmono_open_url },
    { "tmlmono_set_clipboard", (void *)&tmlmono_set_clipboard },
};

static const char *leaf_name(const char *lib) {
    if (!lib) return "";
    const char *s = strrchr(lib, '/');
    return s ? (s + 1) : lib;
}

static void *tml_pinvoke_override(const char *library_name, const char *entrypoint_name) {
    if (!entrypoint_name || !entrypoint_name[0]) return NULL;
    const char *lib = leaf_name(library_name);

    if (strcmp(lib, "__Internal") == 0 ||
        strncmp(lib, "libcoreclr", 10) == 0 ||
        strncmp(lib, "libmonosgen", 11) == 0) {
        for (size_t i = 0; i < sizeof(k_internal_syms) / sizeof(k_internal_syms[0]); i++) {
            if (strcmp(k_internal_syms[i].name, entrypoint_name) == 0) {
                return k_internal_syms[i].addr;
            }
        }
        return dlsym(RTLD_DEFAULT, entrypoint_name);
    }

    if (strncmp(lib, "SDL2", 4) == 0 || strncmp(lib, "libSDL2", 7) == 0) {
        void *shimmed = tml_sdl_shim_lookup(entrypoint_name);
        if (shimmed) return shimmed;
        void *sym = lookup_sym_table(tml_sdl_syms, tml_sdl_syms_count, entrypoint_name);
        return sym ?: dlsym(RTLD_DEFAULT, entrypoint_name);
    }

    if (strncmp(lib, "FNA3D", 5) == 0 || strncmp(lib, "libFNA3D", 8) == 0) {
        void *sym = lookup_sym_table(tml_fna3d_syms, tml_fna3d_syms_count, entrypoint_name);
        return sym ?: dlsym(RTLD_DEFAULT, entrypoint_name);
    }

    if (strncmp(lib, "FAudio", 6) == 0 || strncmp(lib, "libFAudio", 9) == 0) {
        void *sym = lookup_sym_table(tml_faudio_syms, tml_faudio_syms_count, entrypoint_name);
        return sym ?: dlsym(RTLD_DEFAULT, entrypoint_name);
    }

    if (strstr(lib, "theorafile") != NULL) {
        void *sym = lookup_sym_table(tml_theora_syms, tml_theora_syms_count, entrypoint_name);
        return sym ?: dlsym(RTLD_DEFAULT, entrypoint_name);
    }

    if (strncmp(lib, "System.", 7) == 0 || strncmp(lib, "libSystem.", 10) == 0) {
        void *sym = lookup_sym_table(tml_bcl_syms, tml_bcl_syms_count, entrypoint_name);
        return sym ?: dlsym(RTLD_DEFAULT, entrypoint_name);
    }

    return NULL;
}

// ---- Mono AOT / Assembly Preload Helpers ------------------------------------

static unsigned char *tml_load_aot_data(MonoAssembly *assembly, int size, void *user_data, void **out_handle) {
    (void)user_data;
    *out_handle = NULL;
    MonoAssemblyName *aname = mono_assembly_get_name(assembly);
    const char *name = mono_assembly_name_get_name(aname);
    if (!name) return NULL;

    char path[1024];
    snprintf(path, sizeof(path), "%s/dotnet/%s.aotdata", g_bundle_dir, name);
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        snprintf(path, sizeof(path), "%s/%s.aotdata", g_bundle_dir, name);
        fd = open(path, O_RDONLY);
    }
    if (fd < 0) return NULL;

    void *ptr = mmap(NULL, (size_t)size, PROT_READ, MAP_FILE | MAP_PRIVATE, fd, 0);
    close(fd);
    if (ptr == MAP_FAILED) return NULL;
    *out_handle = ptr;
    return (unsigned char *)ptr;
}

static void tml_free_aot_data(MonoAssembly *assembly, int size, void *user_data, void *handle) {
    (void)assembly; (void)user_data;
    if (handle) munmap(handle, (size_t)size);
}

static void collect_dlls_recursive(NSString *dir, NSMutableDictionary<NSString *, NSString *> *byName, NSMutableArray<NSString *> *paths) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator *it = [fm enumeratorAtPath:dir];
    NSString *rel = nil;
    while ((rel = [it nextObject]) != nil) {
        if (![rel.lowercaseString hasSuffix:@".dll"]) continue;
        if ([rel.lowercaseString hasSuffix:@".resources.dll"]) continue;
        NSString *full = [dir stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && !isDir) {
            NSString *leaf = rel.lastPathComponent.lowercaseString;
            if (!byName[leaf]) {
                byName[leaf] = full;
                [paths addObject:full];
            }
        }
    }
}

static NSString *build_tpa_string(void) {
    NSMutableDictionary<NSString *, NSString *> *byName = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];

    // 1. User overrides in Documents/dotnet take precedence
    collect_dlls_recursive([NSString stringWithUTF8String:g_dotnet_dir], byName, paths);
    // 2. AppBundle/dotnet holds shipped BCL, TMLMono.*, MonoMod.*, FNA, ReLogic, tModLoader
    NSString *bundleDotnet = [[NSString stringWithUTF8String:g_bundle_dir] stringByAppendingPathComponent:@"dotnet"];
    collect_dlls_recursive(bundleDotnet, byName, paths);

    return [paths componentsJoinedByString:@":"];
}

static void tml_mono_log_cb(const char *log_domain, const char *log_level, const char *message, mono_bool fatal, void *user_data) {
    (void)user_data;
    if (log_level && (strcmp(log_level, "error") == 0 || strcmp(log_level, "critical") == 0 || fatal)) {
        tml_bridge_log_line(message ?: "(mono fatal)");
    } else if (log_domain && strcmp(log_domain, "MonoMod") == 0 && message) {
        tml_bridge_log_line(message);
    }
}

static void tml_unhandled_exc_cb(MonoObject *exc, void *user_data) {
    (void)user_data;
    MonoString *s = mono_object_to_string(exc, NULL);
    char *utf8 = s ? mono_string_to_utf8(s) : NULL;
    tml_bridge_log_line(utf8 ?: "Unhandled managed exception");
    if (utf8) mono_free(utf8);
}

static void show_fatal_alert_and_idle(NSString *message) {
    tml_bridge_log_line(message.UTF8String ?: "Fatal startup error");
    tml_overlay_set_loading_status("启动失败，请检查日志文件 tModLoader-iOS.log");
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = nil;
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                win = ((UIWindowScene *)s).windows.firstObject;
                if (win) break;
            }
        }
        UIViewController *vc = win.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        if (vc) {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"tModLoader iOS 启动错误"
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
            [vc presentViewController:alert animated:YES completion:nil];
        }
    });
    while (1) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.2, false);
    }
}

// ---- SDL_UIKitRunApp Entrypoint ---------------------------------------------

static int tml_sdl_main(int argc, char *argv[]) {
    (void)argc; (void)argv;
    @autoreleasepool {
        tml_init_paths();

        // Redirect C stdout/stderr to Documents/tModLoader-iOS.log for clean in-app log viewer
        freopen(g_log_path, "w", stdout);
        freopen(g_log_path, "a", stderr);
        setvbuf(stdout, NULL, _IOLBF, 0);
        setvbuf(stderr, NULL, _IONBF, 0);

        setenv("TML_DOCS_DIR", g_docs_dir, 1);
        setenv("HOME", g_docs_dir, 1);
        setenv("FNA3D_OPENGL_FORCE_ES3", "1", 1);
        setenv("SDL_OPENGL_ES_DRIVER", "1", 1);
        setenv("FNA_WORKAROUND_WINDOW_RESIZABLE", "1", 1);

        chdir(g_bundle_dir);

        int jitEnabled = tml_detect_jit(g_dotnet_dir);
        {
            char msg[256];
            snprintf(msg, sizeof(msg), "Booting tModLoader-iOS (bundle=%s, docs=%s, jit=%d)", g_bundle_dir, g_docs_dir, jitEnabled);
            tml_bridge_log_line(msg);
        }

        // Verify required Terraria Vanilla Content exists before booting .NET
        NSString *vanillaContent = [[NSString stringWithUTF8String:g_bundle_dir] stringByAppendingPathComponent:@"Vanilla/Content"];
        NSString *tmlContent = [[NSString stringWithUTF8String:g_bundle_dir] stringByAppendingPathComponent:@"Content"];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:vanillaContent] || ![fm fileExistsAtPath:tmlContent]) {
            NSString *missingMsg = [NSString stringWithFormat:
                @"缺少游戏资源目录：\nVanilla/Content=%d\nContent=%d\n请使用 local packager 重新打包 IPA。",
                [fm fileExistsAtPath:vanillaContent], [fm fileExistsAtPath:tmlContent]];
            show_fatal_alert_and_idle(missingMsg);
            return 1;
        }

        NSString *bundleDotnet = [[NSString stringWithUTF8String:g_bundle_dir] stringByAppendingPathComponent:@"dotnet"];
        NSString *tpa = build_tpa_string();
        if (tpa.length == 0) {
            show_fatal_alert_and_idle(@"未找到 dotnet 程序集目录（tModLoader.dll / TMLMono.Bootstrap.dll 缺失）。");
            return 1;
        }

        char appPaths[2048];
        snprintf(appPaths, sizeof(appPaths), "%s:%s", g_dotnet_dir, bundleDotnet.UTF8String);

        char pinvokePtrStr[64];
        snprintf(pinvokePtrStr, sizeof(pinvokePtrStr), "%p", (void *)&tml_pinvoke_override);

        NSString *icuPath = [bundleDotnet stringByAppendingPathComponent:@"icudt.dat"];
        BOOL hasIcu = [fm fileExistsAtPath:icuPath];
        if (!hasIcu) {
            setenv("DOTNET_SYSTEM_GLOBALIZATION_INVARIANT", "1", 1);
        }

        const char *keys[7];
        const char *vals[7];
        int propCount = 0;

        keys[propCount] = "RUNTIME_IDENTIFIER";           vals[propCount++] = "ios-arm64";
        keys[propCount] = "TRUSTED_PLATFORM_ASSEMBLIES";  vals[propCount++] = tpa.UTF8String;
        keys[propCount] = "APP_PATHS";                    vals[propCount++] = appPaths;
        keys[propCount] = "NATIVE_DLL_SEARCH_DIRECTORIES"; vals[propCount++] = g_bundle_dir;
        keys[propCount] = "APP_CONTEXT_BASE_DIRECTORY";   vals[propCount++] = bundleDotnet.UTF8String;
        keys[propCount] = "PINVOKE_OVERRIDE";             vals[propCount++] = pinvokePtrStr;
        if (hasIcu) {
            keys[propCount] = "ICU_DAT_FILE_PATH";        vals[propCount++] = icuPath.UTF8String;
        }

        if (!jitEnabled) {
            setenv("MONO_ENV_OPTIONS", "--interpreter", 1);
        }

        mono_aot_register_module((void **)mono_aot_module_System_Private_CoreLib_info);
        mono_jit_set_aot_mode(jitEnabled ? MONO_AOT_MODE_NORMAL : MONO_AOT_MODE_INTERP);

        int initRc = monovm_initialize(propCount, keys, vals);
        if (initRc != 0) {
            show_fatal_alert_and_idle([NSString stringWithFormat:@"monovm_initialize 失败: 0x%x", initRc]);
            return 1;
        }

        mono_debug_init(MONO_DEBUG_FORMAT_MONO);
        mono_install_load_aot_data_hook(tml_load_aot_data, tml_free_aot_data, NULL);
        mono_install_unhandled_exception_hook(tml_unhandled_exc_cb, NULL);
        mono_trace_set_log_handler(tml_mono_log_cb, NULL);
        mono_set_signal_chaining(TRUE);
        mono_set_crash_chaining(TRUE);

        if (!jitEnabled) {
            const char *jitArgs[] = { "--interpreter" };
            mono_jit_parse_options(1, (char **)jitArgs);
        }

        MonoDomain *domain = mono_jit_init_version("tModLoader.iOS", "mobile");
        if (!domain) {
            show_fatal_alert_and_idle(@"mono_jit_init_version 返回 NULL");
            return 1;
        }
        mono_gc_init_finalizer_thread();

        typedef int (*EntryPointRunFn)(void);
        EntryPointRunFn runFn = NULL;
        int delRc = monovm_create_delegate("TMLMono.Bootstrap", "TMLMono.Bootstrap.EntryPoint", "Run", (void **)&runFn);
        if (delRc != 0 || !runFn) {
            show_fatal_alert_and_idle([NSString stringWithFormat:@"monovm_create_delegate(TMLMono.Bootstrap) 失败: 0x%x", delRc]);
            return 1;
        }

        tml_bridge_log_line("Calling TMLMono.Bootstrap.EntryPoint.Run()...");
        int exitCode = runFn();
        {
            char msg[128];
            snprintf(msg, sizeof(msg), "TMLMono.Bootstrap.EntryPoint.Run() exited with code %d", exitCode);
            tml_bridge_log_line(msg);
        }

        if (exitCode != 0) {
            show_fatal_alert_and_idle([NSString stringWithFormat:@"tModLoader 退出码：%d（查看日志 tModLoader-iOS.log）", exitCode]);
        }

        mono_jit_cleanup(domain);
        return exitCode;
    }
}

int main(int argc, char *argv[]) {
    return SDL_UIKitRunApp(argc, argv, tml_sdl_main);
}
