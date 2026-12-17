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

#include <mono/jit/jit.h>
#include <mono/metadata/assembly.h>
#include <mono/metadata/appdomain.h>
#include <mono/metadata/mono-debug.h>
#include <mono/metadata/mono-gc.h>
#include <mono/metadata/object.h>
#include <mono/utils/mono-logger.h>
#include <mono/utils/mono-publib.h>

extern int monovm_initialize(int propertyCount, const char **propertyKeys, const char **propertyValues);
extern int monovm_create_delegate(const char *assemblyName, const char *typeName, const char *methodName, void **delegate);
extern void *mono_aot_module_System_Private_CoreLib_info;
extern void *mono_aot_module_TMLMono_GameFixes_info;
extern void *mono_aot_module_System_Collections_info;
extern void *mono_aot_module_System_Collections_Concurrent_info;
extern void *mono_aot_module_System_Linq_info;
extern void *mono_aot_module_System_Threading_info;
extern int mono_interp_redirect_method(void *from, void *to);

extern int tml_bridge_decode_dxt3_to_rgba8(const uint8_t *src, int32_t src_len, int32_t width, int32_t height, uint8_t *dst, int32_t dst_len);
extern uint64_t tml_bridge_lightmap_blur(
    float *colors, const uint8_t *mask,
    int32_t width, int32_t height, int32_t non_visible_padding,
    float decay_air, float decay_solid,
    float water_r, float water_g, float water_b,
    float honey_r, float honey_g, float honey_b,
    uint64_t seed);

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

// ---- Apple Code-Signing JIT Detection (csops) -------------------------------

#define TML_CS_OPS_STATUS 0
#define TML_CS_DEBUGGED   0x10000000u
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

static int g_jit_detected = -1;
#include <setjmp.h>
#include <signal.h>
#include <execinfo.h>
#include <sys/sysctl.h>
#include <libkern/OSCacheControl.h>

#ifndef P_TRACED
#define P_TRACED 0x00000800
#endif

typedef void (*tml_set_jit_arena_fn)(void *rx_base, void *rw_base, size_t size);
extern void mono_set_signal_chaining(int chain_signals);

static char g_jit_status_text[128] = "解释器模式（兼容免越狱/无JIT）";
static char g_crash_log_path[1024] = {0};
static int g_crash_logger_installed = 0;

static void crash_write_fd(int fd, const char *s) {
    if (fd < 0 || !s) return;
    size_t len = strlen(s);
    while (len > 0) {
        ssize_t w = write(fd, s, len);
        if (w <= 0) break;
        s += w;
        len -= (size_t)w;
    }
}

static void tml_crash_signal_handler(int sig, siginfo_t *info, void *ucontext) {
    (void)ucontext;
    const char *path = g_crash_log_path[0] ? g_crash_log_path : "/tmp/tml-crash.log";
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        char buf[256];
        snprintf(buf, sizeof(buf), "\n[tML-iOS FATAL SIGNAL] sig=%d code=%d addr=%p\n",
                 sig, info ? info->si_code : 0, info ? info->si_addr : NULL);
        crash_write_fd(fd, buf);
        void *frames[48];
        int n = backtrace(frames, 48);
        if (n > 0) backtrace_symbols_fd(frames, n, fd);
        fsync(fd);
        close(fd);
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

static void tml_objc_uncaught_handler(NSException *ex) {
    const char *path = g_crash_log_path[0] ? g_crash_log_path : "/tmp/tml-crash.log";
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        NSString *msg = [NSString stringWithFormat:@"\n[tML-iOS NSException] %@: %@\n%@\n",
                         ex.name, ex.reason, ex.callStackSymbols ?: @[]];
        crash_write_fd(fd, msg.UTF8String);
        fsync(fd);
        close(fd);
    }
}

static void install_crash_logger(const char *log_path) {
    if (log_path && log_path[0]) {
        strlcpy(g_crash_log_path, log_path, sizeof(g_crash_log_path));
    }
    if (g_crash_logger_installed) return;
    g_crash_logger_installed = 1;
    NSSetUncaughtExceptionHandler(&tml_objc_uncaught_handler);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = tml_crash_signal_handler;
    sa.sa_flags = SA_SIGINFO | SA_RESETHAND;
    sigemptyset(&sa.sa_mask);
    int sigs[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE };
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        sigaction(sigs[i], &sa, NULL);
    }
}

static int tml_is_debugger_traced(void) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    struct kinfo_proc info;
    size_t sz = sizeof(info);
    memset(&info, 0, sizeof(info));
    if (sysctl(mib, 4, &info, &sz, NULL, 0) != 0 || sz != sizeof(info)) return 0;
    return (info.kp_proc.p_flag & P_TRACED) != 0;
}

static sigjmp_buf g_jit_probe_jmp;
static void tml_jit_probe_handler(int sig, siginfo_t *info, void *uctx) {
    (void)sig; (void)info; (void)uctx;
    siglongjmp(g_jit_probe_jmp, 1);
}

static int tml_probe_exec_alias(uint8_t *rx_addr, uint8_t *rw_addr) {
    if (!rx_addr || !rw_addr) return 0;
    struct sigaction sa, old_segv, old_bus, old_ill;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = tml_jit_probe_handler;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGSEGV, &sa, &old_segv) != 0) return 0;
    sigaction(SIGBUS, &sa, &old_bus);
    sigaction(SIGILL, &sa, &old_ill);
    int ok = 0;
    if (sigsetjmp(g_jit_probe_jmp, 1) == 0) {
        const uint32_t code[2] = { 0x52800540u, 0xD65F03C0u }; // mov w0, #42; ret
        memcpy(rw_addr, code, sizeof(code));
        sys_icache_invalidate(rw_addr, sizeof(code));
        sys_icache_invalidate(rx_addr, sizeof(code));
        int32_t (*fn)(void) = (int32_t (*)(void))rx_addr;
        ok = (fn() == 42);
    }
    sigaction(SIGSEGV, &old_segv, NULL);
    sigaction(SIGBUS, &old_bus, NULL);
    sigaction(SIGILL, &old_ill, NULL);
    return ok;
}

#if defined(__aarch64__)
__attribute__((noinline, optnone, naked))
static void *tml_txm_prepare_region(void *addr, size_t len) {
    __asm__("mov x16, #1\n"
            "brk #0xf00d\n"
            "ret\n");
}
__attribute__((noinline, optnone, naked))
static void tml_txm_detach(void) {
    __asm__("mov x16, #0\n"
            "brk #0xf00d\n"
            "ret\n");
}
#endif

static int tml_setup_jit_arena(void) {
    static int attempted = 0;
    static int ok = 0;
    if (attempted) return ok;
    attempted = 1;

    tml_set_jit_arena_fn setArenaFn = (tml_set_jit_arena_fn)dlsym(RTLD_DEFAULT, "mono_sv_set_jit_arena");

    if (setArenaFn) {
        const size_t sizes[] = { 96u * 1024u * 1024u, 64u * 1024u * 1024u, 48u * 1024u * 1024u };
        for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
            size_t arena_sz = sizes[i];
            vm_address_t rx_a = 0, rw_a = 0;
            vm_prot_t cur_p = 0, max_p = 0;
            kern_return_t kr = vm_allocate(mach_task_self(), &rx_a, (vm_size_t)arena_sz, VM_FLAGS_ANYWHERE);
            if (kr != KERN_SUCCESS) continue;

            kr = vm_remap(mach_task_self(), &rw_a, (vm_size_t)arena_sz, 0, VM_FLAGS_ANYWHERE,
                          mach_task_self(), rx_a, FALSE, &cur_p, &max_p, VM_INHERIT_NONE);
            if (kr == KERN_SUCCESS) kr = vm_protect(mach_task_self(), rw_a, (vm_size_t)arena_sz, FALSE, VM_PROT_READ | VM_PROT_WRITE);
            if (kr == KERN_SUCCESS) kr = vm_protect(mach_task_self(), rx_a, (vm_size_t)arena_sz, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
            if (kr == KERN_SUCCESS) kr = vm_protect(mach_task_self(), rx_a, (vm_size_t)arena_sz, TRUE, VM_PROT_READ | VM_PROT_EXECUTE);
            if (kr == KERN_SUCCESS) {
                if (tml_is_debugger_traced() || tml_probe_exec_alias((uint8_t *)rx_a, (uint8_t *)rw_a)) {
                    setArenaFn((void *)rx_a, (void *)rw_a, arena_sz);
                    tml_bridge_log_line([[NSString stringWithFormat:@"JIT arena ready (dual-map %zu MB, rx=%p rw=%p)",
                                          arena_sz >> 20, (void *)rx_a, (void *)rw_a] UTF8String]);
                    ok = 1;
                    return 1;
                }
            }
            if (rw_a) vm_deallocate(mach_task_self(), rw_a, (vm_size_t)arena_sz);
            if (rx_a) vm_deallocate(mach_task_self(), rx_a, (vm_size_t)arena_sz);
        }
    }

    // Legacy RWX / MAP_JIT probe (iOS < 26, TrollStore, AltJIT, LiveContainer JIT)
    void *rwx = mmap(NULL, 16384, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (rwx != MAP_FAILED) {
        int probeOk = tml_is_debugger_traced() || tml_probe_exec_alias((uint8_t *)rwx, (uint8_t *)rwx);
        munmap(rwx, 16384);
        if (probeOk) {
            tml_bridge_log_line("JIT ready (legacy RWX mmap)");
            ok = 1;
            return 1;
        }
    }

#if defined(__aarch64__)
    // iOS 18.4+/26+ TXM under active StikDebug debugger (requires runtime with mono_sv_set_jit_arena)
    if (setArenaFn) {
        if (@available(iOS 18.4, *)) {
            if (tml_is_debugger_traced()) {
                size_t txm_sz = 64u * 1024u * 1024u;
                void *txm_rx = tml_txm_prepare_region(NULL, txm_sz);
                if (txm_rx) {
                    vm_address_t rw_a = 0;
                    vm_prot_t cur_p = 0, max_p = 0;
                    kern_return_t kr = vm_remap(mach_task_self(), &rw_a, (vm_size_t)txm_sz, 0, VM_FLAGS_ANYWHERE,
                                                mach_task_self(), (vm_address_t)txm_rx, FALSE, &cur_p, &max_p, VM_INHERIT_NONE);
                    if (kr == KERN_SUCCESS &&
                        (mprotect((void *)rw_a, txm_sz, PROT_READ | PROT_WRITE) == 0 ||
                         vm_protect(mach_task_self(), rw_a, (vm_size_t)txm_sz, FALSE, VM_PROT_READ | VM_PROT_WRITE) == KERN_SUCCESS)) {
                        if (tml_is_debugger_traced()) tml_txm_detach();
                        if (tml_probe_exec_alias((uint8_t *)txm_rx, (uint8_t *)rw_a)) {
                            setArenaFn(txm_rx, (void *)rw_a, txm_sz);
                            tml_bridge_log_line([[NSString stringWithFormat:@"JIT arena ready (TXM 64 MB, rx=%p rw=%p)",
                                                  txm_rx, (void *)rw_a] UTF8String]);
                            ok = 1;
                            return 1;
                        }
                        vm_deallocate(mach_task_self(), rw_a, (vm_size_t)txm_sz);
                    } else if (rw_a) {
                        vm_deallocate(mach_task_self(), rw_a, (vm_size_t)txm_sz);
                    }
                }
            }
        }
    }
#endif

    tml_bridge_log_line("CS_DEBUGGED present but executable JIT allocation unavailable; falling back to Interpreter");
    ok = 0;
    return 0;
}

static int tml_detect_jit(const char *dotnet_dir) {
    if (g_jit_detected >= 0) return g_jit_detected;

    const char *disableEnv = getenv("TML_DISABLE_JIT");
    if ((disableEnv && disableEnv[0] == '1') || (getenv("DISABLE_JIT") && getenv("DISABLE_JIT")[0] == '1')) {
        g_jit_detected = 0;
        snprintf(g_jit_status_text, sizeof(g_jit_status_text), "解释器模式（环境变量禁用 JIT）");
        return 0;
    }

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
        if (tml_setup_jit_arena()) {
            g_jit_detected = 1;
            snprintf(g_jit_status_text, sizeof(g_jit_status_text), "ARM64 JIT 已激活（全速运行）");
            return 1;
        }
    }
    g_jit_detected = 0;
    snprintf(g_jit_status_text, sizeof(g_jit_status_text), "解释器模式（稳定免 JIT）");
    return 0;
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
    } else {
        fprintf(stderr, "[tML-iOS] %s\n", msg);
    }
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

static uint64_t tml_read_phys_footprint_bytes(void) {
    task_vm_info_data_t vmInfo;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count);
    return (kr == KERN_SUCCESS) ? (uint64_t)vmInfo.phys_footprint : 0ULL;
}

uint64_t tml_bridge_get_process_memory_bytes(void) {
    return tml_read_phys_footprint_bytes();
}

void tml_bridge_get_memory_snapshot(int *out_footprint_mb, int *out_total_mb) {
    uint64_t usedBytes = tml_read_phys_footprint_bytes();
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

extern int LZ4_decompress_safe(const char *src, char *dst, int compressedSize, int dstCapacity);
extern int LZ4_compress_default(const char *src, char *dst, int srcSize, int dstCapacity);
extern int LZ4_compressBound(int inputSize);

int tml_bridge_lz4_decompress(const void *src, int src_len, void *dst, int dst_cap) {
    if (!src || !dst || src_len < 0 || dst_cap < 0)
        return -1;
    if (dst_cap == 0)
        return (src_len == 0) ? 0 : -1;
    return LZ4_decompress_safe((const char *)src, (char *)dst, src_len, dst_cap);
}

int tml_bridge_lz4_compress(const void *src, int src_len, void *dst, int dst_cap) {
    if (!src || !dst || src_len <= 0 || dst_cap <= 0)
        return -1;
    return LZ4_compress_default((const char *)src, (char *)dst, src_len, dst_cap);
}

int tml_bridge_lz4_compress_bound(int src_len) {
    if (src_len < 0)
        return 0;
    return LZ4_compressBound(src_len);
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
    { "tml_bridge_decode_dxt3_to_rgba8", (void *)&tml_bridge_decode_dxt3_to_rgba8 },
    { "tml_bridge_get_bundle_dir", (void *)&tml_bridge_get_bundle_dir },
    { "tml_bridge_get_documents_dir", (void *)&tml_bridge_get_documents_dir },
    { "tml_bridge_get_effective_target_fps", (void *)&tml_bridge_get_effective_target_fps },
    { "tml_bridge_get_process_memory_bytes", (void *)&tml_bridge_get_process_memory_bytes },
    { "tml_bridge_is_jit_enabled", (void *)&tml_bridge_is_jit_enabled },
    { "tml_bridge_lightmap_blur", (void *)&tml_bridge_lightmap_blur },
    { "tml_bridge_log_line", (void *)&tml_bridge_log_line },
    { "tml_bridge_lz4_compress", (void *)&tml_bridge_lz4_compress },
    { "tml_bridge_lz4_compress_bound", (void *)&tml_bridge_lz4_compress_bound },
    { "tml_bridge_lz4_decompress", (void *)&tml_bridge_lz4_decompress },
    { "tml_bridge_prompt_text_input", (void *)&tml_bridge_prompt_text_input },
    { "tml_bridge_report_fatal_error", (void *)&tml_bridge_report_fatal_error },
    { "tml_bridge_trim_memory", (void *)&tml_bridge_trim_memory },
    { "tml_dlopen", (void *)&tml_dlopen },
    { "tml_overlay_notify_game_loop_started", (void *)&tml_overlay_notify_game_loop_started },
    { "tml_overlay_open_workshop", (void *)&tml_overlay_open_workshop },
    { "tml_overlay_pump_startup", (void *)&tml_overlay_pump_startup },
    { "tml_overlay_set_loading_progress_i", (void *)&tml_overlay_set_loading_progress_i },
    { "tml_overlay_set_loading_status", (void *)&tml_overlay_set_loading_status },
    { "tml_sdl_get_fps_snapshot", (void *)&tml_sdl_get_fps_snapshot },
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
        if (strcmp(entrypoint_name, "FNA3D_GetDrawableSize") == 0) {
            return (void *)&tml_FNA3D_GetDrawableSize;
        }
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

    if (strncmp(lib, "System.", 7) == 0 ||
        strcmp(lib, "libSystem") == 0 || strncmp(lib, "libSystem.", 10) == 0 ||
        strcmp(lib, "libc") == 0 || strncmp(lib, "libc.", 5) == 0 ||
        strcmp(lib, "dl") == 0 || strcmp(lib, "libdl") == 0 || strncmp(lib, "libdl.", 6) == 0) {
        void *sym = lookup_sym_table(tml_bcl_syms, tml_bcl_syms_count, entrypoint_name);
        return sym ?: dlsym(RTLD_DEFAULT, entrypoint_name);
    }

    return NULL;
}

// ---- Assembly TPA Collection & Logging Helpers ----------------------------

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

@interface TMLBootViewController : UIViewController
@end
@implementation TMLBootViewController
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskLandscape;
}
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation {
    return UIInterfaceOrientationLandscapeRight;
}
- (BOOL)prefersStatusBarHidden {
    return YES;
}
@end

static UIWindow *g_boot_window = nil;

static BOOL is_usable_app_window(UIWindow *w) {
    if (!w || w.hidden) return NO;
    if (w == g_boot_window) return YES;
    UIViewController *rvc = w.rootViewController;
    if (!rvc) return NO;
    if (w.windowLevel < UIWindowLevelNormal - 0.5 || w.windowLevel > UIWindowLevelNormal + 0.5) return NO;
    NSString *wClass = NSStringFromClass([w class]);
    if ([wClass containsString:@"Keyboard"] ||
        [wClass containsString:@"TextEffects"] ||
        [wClass containsString:@"Snapshot"] ||
        [wClass containsString:@"StatusBar"] ||
        [wClass hasPrefix:@"_UI"]) {
        return NO;
    }
    NSString *vcClass = NSStringFromClass([rvc class]);
    if ([vcClass containsString:@"InputWindow"] ||
        [vcClass containsString:@"Keyboard"]) {
        return NO;
    }
    return YES;
}

static UIWindow *find_active_window(void) {
    UIWindow *keyAppWindow = nil;
    UIWindow *anyAppWindow = nil;
    UIWindow *fallback = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        for (UIWindow *w in [ws.windows reverseObjectEnumerator]) {
            if (!is_usable_app_window(w)) continue;
            if (w == g_boot_window) {
                if (!fallback) fallback = w;
                continue;
            }
            if (w.isKeyWindow && !keyAppWindow) {
                keyAppWindow = w;
                break;
            }
            if (!anyAppWindow) anyAppWindow = w;
        }
        if (keyAppWindow) break;
    }
    return keyAppWindow ?: anyAppWindow ?: fallback ?: g_boot_window;
}

static UIWindow *ensure_boot_window(void) {
    UIWindow *existing = find_active_window();
    if (existing) {
        [existing makeKeyAndVisible];
        return existing;
    }

    UIWindowScene *targetScene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            targetScene = (UIWindowScene *)s;
            if (s.activationState == UISceneActivationStateForegroundActive) break;
        }
    }
    UIWindow *win = targetScene
        ? [[UIWindow alloc] initWithWindowScene:targetScene]
        : [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    if (targetScene) {
        win.frame = targetScene.coordinateSpace.bounds;
    }
    TMLBootViewController *vc = [[TMLBootViewController alloc] init];
    vc.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.10 alpha:1.0];
    win.rootViewController = vc;
    win.windowLevel = UIWindowLevelNormal;
    [win makeKeyAndVisible];
    g_boot_window = win;
    tml_overlay_attach_to_window((__bridge void *)win);
    return win;
}

void tml_bridge_dismiss_boot_window(void) {
    void (^cleanup)(void) = ^{
        if (g_boot_window) {
            g_boot_window.hidden = YES;
            g_boot_window.rootViewController = nil;
            g_boot_window = nil;
        }
    };
    if ([NSThread isMainThread]) cleanup();
    else dispatch_async(dispatch_get_main_queue(), cleanup);
}

static void show_fatal_alert_and_idle(NSString *message) {
    NSString *fullMsg = message.length > 0 ? message : @"Unknown fatal startup error";
    tml_bridge_log_line(fullMsg.UTF8String);
    tml_overlay_set_loading_status("启动失败，请查看弹窗或 tModLoader-iOS.log");

    NSString *displayMsg = fullMsg.length > 1400
        ? [[fullMsg substringToIndex:1400] stringByAppendingString:@"\n...\n(完整日志见 Documents/tModLoader-iOS.log)"]
        : fullMsg;

    void (^presentBlock)(void) = ^{
        UIWindow *win = ensure_boot_window();
        if (!win.rootViewController) {
            TMLBootViewController *vc = [[TMLBootViewController alloc] init];
            vc.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.10 alpha:1.0];
            win.rootViewController = vc;
        }
        win.windowLevel = UIWindowLevelAlert + 1;
        win.hidden = NO;
        [win makeKeyAndVisible];
        UIViewController *vc = win.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        if (!vc) return;

        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"tModLoader iOS 启动失败"
                                                                   message:displayMsg
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"复制错误信息" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            (void)action;
            [UIPasteboard generalPasteboard].string = fullMsg;
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"查看日志 / 模组管理" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            (void)action;
            win.windowLevel = UIWindowLevelNormal - 1;
            tml_overlay_open_mod_manager();
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
        [vc presentViewController:alert animated:NO completion:nil];
    };

    if ([NSThread isMainThread]) {
        presentBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), presentBlock);
    }
    while (1) {
        if ([NSThread isMainThread]) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.2, false);
        } else {
            usleep(200000);
        }
    }
}

void tml_bridge_report_fatal_error(const char *msg) {
    NSString *ns = (msg && msg[0]) ? [NSString stringWithUTF8String:msg] : @"Fatal error in tModLoader";
    show_fatal_alert_and_idle(ns ?: @"Fatal error in tModLoader");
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

        install_crash_logger(g_log_path);

        setenv("TML_DOCS_DIR", g_docs_dir, 1);
        setenv("HOME", g_docs_dir, 1);
        setenv("FNA3D_OPENGL_FORCE_ES3", "1", 1);
        setenv("SDL_OPENGL_ES_DRIVER", "1", 1);
        setenv("FNA_WORKAROUND_WINDOW_RESIZABLE", "1", 1);

        // Configure SDL UIKit hints before any early SDL_VideoInit call (e.g. AttemptSupportHighDPI)
        SDL_SetHint(SDL_HINT_ORIENTATIONS, "LandscapeLeft LandscapeRight");
        SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "2");
        SDL_SetHint(SDL_HINT_TOUCH_MOUSE_EVENTS, "0");
        SDL_SetHint(SDL_HINT_MOUSE_TOUCH_EVENTS, "0");
        SDL_SetHint(SDL_HINT_ACCELEROMETER_AS_JOYSTICK, "0");
        SDL_SetHint(SDL_HINT_GAMECONTROLLER_USE_BUTTON_LABELS, "1");

        // Show native boot window + SwiftUI overlay immediately so startup is never a black screen
        ensure_boot_window();
        tml_overlay_set_loading_progress_i(30, "正在初始化 Mono 运行时...");
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);

        chdir(g_bundle_dir);

        int jitEnabled = tml_detect_jit(g_dotnet_dir);
        {
            char msg[2048];
            snprintf(msg, sizeof(msg), "Booting tModLoader-iOS (bundle=%s, docs=%s, jit=%d, status=%s)",
                     g_bundle_dir, g_docs_dir, jitEnabled, g_jit_status_text);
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
            setenv("DOTNET_SYSTEM_GLOBALIZATION_PREDEFINED_CULTURES_ONLY", "0", 1);
        }

        const char *keys[10];
        const char *vals[10];
        int propCount = 0;

        keys[propCount] = "RUNTIME_IDENTIFIER";           vals[propCount++] = "ios-arm64";
        keys[propCount] = "TRUSTED_PLATFORM_ASSEMBLIES";  vals[propCount++] = tpa.UTF8String;
        keys[propCount] = "APP_PATHS";                    vals[propCount++] = appPaths;
        keys[propCount] = "NATIVE_DLL_SEARCH_DIRECTORIES"; vals[propCount++] = g_bundle_dir;
        keys[propCount] = "APP_CONTEXT_BASE_DIRECTORY";   vals[propCount++] = bundleDotnet.UTF8String;
        keys[propCount] = "PINVOKE_OVERRIDE";             vals[propCount++] = pinvokePtrStr;
        if (hasIcu) {
            keys[propCount] = "ICU_DAT_FILE_PATH";        vals[propCount++] = icuPath.UTF8String;
        } else {
            // Allow GameCulture / CultureInfo("en-US", "zh-Hans", ...) construction without ICU data
            keys[propCount] = "System.Globalization.Invariant";             vals[propCount++] = "true";
            keys[propCount] = "System.Globalization.PredefinedCulturesOnly"; vals[propCount++] = "false";
        }

        mono_set_signal_chaining(1);

        if (!jitEnabled) {
            setenv("MONO_ENV_OPTIONS", "--interpreter", 1);
            setenv("MONO_INTERPRETER_OPTIONS", "-inline", 1);
            mono_aot_register_module((void **)mono_aot_module_System_Private_CoreLib_info);
            mono_aot_register_module((void **)mono_aot_module_TMLMono_GameFixes_info);
            mono_aot_register_module((void **)mono_aot_module_System_Collections_info);
            mono_aot_register_module((void **)mono_aot_module_System_Collections_Concurrent_info);
            mono_aot_register_module((void **)mono_aot_module_System_Linq_info);
            mono_aot_register_module((void **)mono_aot_module_System_Threading_info);
            mono_jit_set_aot_mode(MONO_AOT_MODE_INTERP);
        } else {
            mono_jit_set_aot_mode(MONO_AOT_MODE_NONE);
        }

        int initRc = monovm_initialize(propCount, keys, vals);
        if (initRc != 0) {
            show_fatal_alert_and_idle([NSString stringWithFormat:@"monovm_initialize 失败: 0x%x", initRc]);
            return 1;
        }

        mono_debug_init(MONO_DEBUG_FORMAT_MONO);
        mono_trace_set_log_handler(tml_mono_log_cb, NULL);

        typedef int (*EntryPointRunFn)(void);
        EntryPointRunFn runFn = NULL;
        int delRc = monovm_create_delegate("TMLMono.Bootstrap", "TMLMono.Bootstrap.EntryPoint", "Run", (void **)&runFn);
        if (delRc != 0 || !runFn) {
            show_fatal_alert_and_idle([NSString stringWithFormat:@"monovm_create_delegate(TMLMono.Bootstrap) 失败: 0x%x", delRc]);
            return 1;
        }

        // Start the GC finalizer thread only after monovm_create_delegate lazily initialized Mono.
        mono_gc_init_finalizer_thread();

        tml_overlay_set_loading_progress_i(80, "正在加载 TMLMono.Bootstrap 与游戏引擎...");
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);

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

        return exitCode;
    }
}

#ifdef main
#undef main
#endif
int main(int argc, char *argv[]) {
    return SDL_UIKitRunApp(argc, argv, tml_sdl_main);
}
