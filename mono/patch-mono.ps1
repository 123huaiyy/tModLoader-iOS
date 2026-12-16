param(
    [Parameter(Mandatory = $true)][string]$RuntimeRoot   # a dotnet/runtime checkout at tag v9.0.22
)

# Patches Mono for StS2Mono / SVMono (Dual-Mode ARM64 JIT + Interpreter):
#  1. Dual-mode method redirect (mono_interp_redirect_method): uses interpreter
#     redirection when running without JIT, and in-place 16-byte ARM64 native
#     trampolines when running in native ARM64 JIT mode.
#  2. Narrow integer return values extended to 32 bits when the interpreter
#     returns to native code on arm64, as Apple's ABI requires.
#  3. No member access checks in BOTH interpreter (transform.c) AND JIT
#     (method-to-ir.c) so Harmony DMDs & publicized PC mods access private members.
#  4. Reading the parameters of a method whose parameter is marked as having a
#     default value but has none no longer aborts (reflection.c).
#  5. Thread dumps name interpreted frames (threads.c).
#  6. A method reference differing only by custom modifiers still binds (loader.c).
#  7. Mod platform & drift adaptation in interpreter (transform.c).
#  8. Enable full ARM64 JIT backend on iOS (remove `jit` from ENABLE_MINIMAL in
#     src/mono/mono.proj), add MAP_JIT fallback in mono-mmap.c, pad JITted ARM64
#     methods to >= 16 bytes for safe detours, and apply selective inlining guard.
# Every anchor must occur exactly once, so a changed upstream file fails loudly.

$ErrorActionPreference = "Stop"

function Edit-Source([string]$RelativePath, [object[]]$Edits) {
    $path = Join-Path $RuntimeRoot $RelativePath
    $text = [IO.File]::ReadAllText($path)
    $crlf = $text.Contains("`r`n")
    $text = $text.Replace("`r`n", "`n")
    foreach ($edit in $Edits) {
        $find = $edit[0].Replace("`r`n", "`n")
        $replace = $edit[1].Replace("`r`n", "`n")
        $count = ([regex]::Matches($text, [regex]::Escape($find))).Count
        if ($count -ne 1) {
            throw "$RelativePath : expected one match, found $count, for:`n$find"
        }
        $text = $text.Replace($find, $replace)
    }
    if ($crlf) { $text = $text.Replace("`n", "`r`n") }
    [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding $false))
    Write-Host "patched $RelativePath ($($Edits.Count) edits)"
}

$T = "`t"

Edit-Source "src/mono/mono/mini/interp/interp-internals.h" @(
    @(
        "${T}long opcounts;`n#endif`n};`n`n/* Used for localloc memory allocation */",
        "${T}long opcounts;`n#endif`n${T}/* StS2Mono: when set, calls to this method run REDIRECT instead (mono_interp_redirect_method). */`n${T}InterpMethod *redirect;`n};`n`n/* Used for localloc memory allocation */"
    ),
    @(
        "mono_interp_jit_call_supported (MonoMethod *method, MonoMethodSignature *sig);",
        "mono_interp_jit_call_supported (MonoMethod *method, MonoMethodSignature *sig);`n`nMONO_API int`nmono_interp_redirect_method (MonoMethod *from, MonoMethod *to);"
    )
)

Edit-Source "src/mono/mono/mini/interp/interp.c" @(
    @(
        "static MonoException* do_transform_method (InterpMethod *imethod, InterpFrame *method, ThreadContext *context);`n",
        @"
static MonoException* do_transform_method (InterpMethod *imethod, InterpFrame *method, ThreadContext *context);

/* StS2Mono: a method redirected by mono_interp_redirect_method runs its target instead. */
static inline InterpMethod*
interp_follow_redirect (InterpMethod *imethod)
{
${T}InterpMethod *target = imethod->redirect;
${T}return G_LIKELY (!target) ? imethod : target;
}

"@.Replace("`r`n", "`n")
    ),
    # Entry from compiled code: the arguments are laid out for the original method,
    # which has the same layout as the redirect target.
    @(
        "${T}frame.imethod = data->rmethod;`n",
        "${T}frame.imethod = interp_follow_redirect (data->rmethod);`n"
    ),
    @(
        "${T}newsp = (stackval*)ALIGN_TO (newsp, MINT_STACK_ALIGNMENT);`n${T}context->stack_pointer = (guchar*)newsp;`n${T}g_assert (context->stack_pointer < context->stack_end);`n",
        "${T}newsp = (stackval*)ALIGN_TO (newsp, MINT_STACK_ALIGNMENT);`n${T}context->stack_pointer = (guchar*)newsp;`n${T}g_assert (context->stack_pointer < context->stack_end);`n${T}frame.imethod = interp_follow_redirect (frame.imethod);`n"
    ),
    # Virtual, delegate, calli and vararg calls meet here, after their arguments
    # (unboxed this, delegate target) were set up for the original method.
    @(
        "jit_call:`n${T}${T}${T}{`n",
        "jit_call:`n${T}${T}${T}cmethod = interp_follow_redirect (cmethod);`n${T}${T}${T}{`n"
    ),
    @(
        "interp_call:`n",
        "interp_call:`n${T}${T}${T}cmethod = interp_follow_redirect (cmethod);`n"
    ),
    @(
        "`n${T}${T}${T}if (frame->imethod->prof_flags & MONO_PROFILER_CALL_INSTRUMENTATION_TAIL_CALL)",
        "`n${T}${T}${T}new_method = interp_follow_redirect (new_method);`n${T}${T}${T}if (frame->imethod->prof_flags & MONO_PROFILER_CALL_INSTRUMENTATION_TAIL_CALL)"
    ),
    @(
        "static gpointer`ninterp_get_interp_method (MonoMethod *method)`n{",
        @"
/*
 * StS2Mono / SVMono: make calls to FROM run TO instead, or undo that when TO is NULL.
 * Dual-mode:
 *  - In native ARM64 JIT mode (!mono_use_interpreter): compiles FROM & TO with Mono's
 *    ARM64 JIT and writes an in-place 16-byte absolute branch (ldr x16,#8; br x16; .quad TO)
 *    with W^X write-protect handling & icache flush, saving the original 16 bytes for unpatch.
 *  - In no-JIT Interpreter mode (mono_use_interpreter): redirects InterpMethod->redirect.
 */
#if !defined(DISABLE_JIT) && defined(TARGET_ARM64)
#include <mono/utils/mono-codeman.h>

typedef struct {
${T}void *addr;
${T}guint8 orig [16];
} SvJitDetourBackup;

static SvJitDetourBackup *sv_jit_backups = NULL;
static int sv_jit_backup_count = 0;
static int sv_jit_backup_cap = 0;

static int
sv_jit_redirect_method_arm64 (MonoMethod *from, MonoMethod *to)
{
${T}if (!from || (from->flags & METHOD_ATTRIBUTE_ABSTRACT) || (from->iflags & METHOD_IMPL_ATTRIBUTE_INTERNAL_CALL))
${T}${T}return -1;
${T}if (to && ((to->flags & METHOD_ATTRIBUTE_ABSTRACT) || (to->iflags & METHOD_IMPL_ATTRIBUTE_INTERNAL_CALL)))
${T}${T}return -1;

${T}ERROR_DECL (error);
${T}gpointer from_code = mono_jit_compile_method (from, error);
${T}if (!is_ok (error) || !from_code) {
${T}${T}g_warning ("SVMono JIT detour: failed compiling target %s::%s (%s)",
${T}${T}${T}from->klass ? m_class_get_name (from->klass) : "?",
${T}${T}${T}from->name ? from->name : "?",
${T}${T}${T}!is_ok (error) ? mono_error_get_message (error) : "null code");
${T}${T}mono_error_cleanup (error);
${T}${T}return -1;
${T}}
${T}guint8 *from_addr = (guint8 *)MINI_FTNPTR_TO_ADDR (from_code);

${T}guint8 *to_addr = NULL;
${T}if (to && to != from) {
${T}${T}gpointer to_code = mono_jit_compile_method (to, error);
${T}${T}if (!is_ok (error) || !to_code) {
${T}${T}${T}g_warning ("SVMono JIT detour: failed compiling replacement %s::%s for %s::%s (%s)",
${T}${T}${T}${T}to->klass ? m_class_get_name (to->klass) : "?",
${T}${T}${T}${T}to->name ? to->name : "?",
${T}${T}${T}${T}from->klass ? m_class_get_name (from->klass) : "?",
${T}${T}${T}${T}from->name ? from->name : "?",
${T}${T}${T}${T}!is_ok (error) ? mono_error_get_message (error) : "null code");
${T}${T}${T}mono_error_cleanup (error);
${T}${T}${T}return -1;
${T}${T}}
${T}${T}to_addr = (guint8 *)MINI_FTNPTR_TO_ADDR (to_code);
${T}${T}if (to_addr == from_addr)
${T}${T}${T}to_addr = NULL;
${T}}

${T}mono_loader_lock ();

${T}int found = -1;
${T}for (int i = 0; i < sv_jit_backup_count; i++) {
${T}${T}if (sv_jit_backups [i].addr == from_addr) {
${T}${T}${T}found = i;
${T}${T}${T}break;
${T}${T}}
${T}}

${T}if (!to_addr) {
${T}${T}if (found >= 0) {
${T}${T}${T}guint8 *from_rw = (guint8 *)mono_codeman_to_rw (from_addr);
${T}${T}${T}mono_codeman_enable_write ();
${T}${T}${T}memcpy (from_rw, sv_jit_backups [found].orig, 16);
${T}${T}${T}mono_codeman_disable_write ();
${T}${T}${T}mono_arch_flush_icache (from_addr, 16);
${T}${T}}
${T}${T}mono_loader_unlock ();
${T}${T}return 0;
${T}}

${T}if (found < 0) {
${T}${T}if (sv_jit_backup_count >= sv_jit_backup_cap) {
${T}${T}${T}int new_cap = sv_jit_backup_cap ? sv_jit_backup_cap * 2 : 256;
${T}${T}${T}SvJitDetourBackup *nb = (SvJitDetourBackup *)g_realloc (sv_jit_backups, (size_t)new_cap * sizeof (SvJitDetourBackup));
${T}${T}${T}if (nb) {
${T}${T}${T}${T}sv_jit_backups = nb;
${T}${T}${T}${T}sv_jit_backup_cap = new_cap;
${T}${T}${T}}
${T}${T}}
${T}${T}if (sv_jit_backup_count < sv_jit_backup_cap) {
${T}${T}${T}sv_jit_backups [sv_jit_backup_count].addr = from_addr;
${T}${T}${T}memcpy (sv_jit_backups [sv_jit_backup_count].orig, from_addr, 16);
${T}${T}${T}sv_jit_backup_count++;
${T}${T}}
${T}}

${T}/* Emit 16-byte ARM64 absolute jump: ldr x16, #8; br x16; .quad to_addr */
${T}guint32 *ins = (guint32 *)mono_codeman_to_rw (from_addr);
${T}guint64 target64 = (guint64)(uintptr_t)to_addr;
${T}mono_codeman_enable_write ();
${T}memcpy (&ins [2], &target64, sizeof (target64));
${T}mono_memory_barrier ();
${T}ins [0] = 0x58000050u; /* ldr x16, #8 */
${T}ins [1] = 0xD61F0200u; /* br x16 */
${T}mono_codeman_disable_write ();
${T}mono_arch_flush_icache (from_addr, 16);

${T}mono_loader_unlock ();
${T}return 0;
}
#endif

int
mono_interp_redirect_method (MonoMethod *from, MonoMethod *to)
{
${T}int result = -1;
${T}MONO_ENTER_GC_UNSAFE;
#if !defined(DISABLE_JIT) && defined(TARGET_ARM64)
${T}if (!mono_use_interpreter) {
${T}${T}result = sv_jit_redirect_method_arm64 (from, to);
${T}} else
#endif
${T}{
${T}${T}MonoMethodSignature *sig = mono_method_signature_internal (from);
${T}${T}if (sig && !mono_interp_jit_call_supported (from, sig)) {
${T}${T}${T}InterpMethod *source = mono_interp_get_imethod (from);
${T}${T}${T}InterpMethod *target = to ? mono_interp_get_imethod (to) : NULL;
${T}${T}${T}if (target == source)
${T}${T}${T}${T}target = NULL;
${T}${T}${T}mono_memory_barrier ();
${T}${T}${T}source->redirect = target;
${T}${T}${T}if (source->optimized_imethod)
${T}${T}${T}${T}source->optimized_imethod->redirect = target;
${T}${T}${T}result = 0;
${T}${T}}
${T}}
${T}MONO_EXIT_GC_UNSAFE;
${T}return result;
}

static gpointer
interp_get_interp_method (MonoMethod *method)
{
"@.Replace("`r`n", "`n")
    )
)

Edit-Source "src/mono/mono/mini/interp/transform.c" @(
    @(
        "static void`ninterp_generate_mae_throw (TransformData *td, MonoMethod *method, MonoMethod *target_method)`n{",
        @"
/*
 * StS2Mono: the interpreter doesn't enforce member visibility. Mods are usually
 * compiled against a publicized game assembly and declare [IgnoresAccessChecksTo],
 * which CoreCLR honors and Mono doesn't, and the replacements Harmony generates call
 * protected base constructors and private members. A game has nothing to protect
 * with these checks, so they're off: calls, ldftn, and field access.
 */
#define STS2MONO_CHECK_ACCESS 0

static void
interp_generate_mae_throw (TransformData *td, MonoMethod *method, MonoMethod *target_method)
{
"@.Replace("`r`n", "`n")
    ),
    @(
        "${T}if (check_visibility && target_method && !mono_method_can_access_method (method, target_method))",
        "${T}if (STS2MONO_CHECK_ACCESS && check_visibility && target_method && !mono_method_can_access_method (method, target_method))"
    ),
    @(
        "${T}if (!method->skip_visibility && !mono_method_can_access_field (method, field)) {",
        "${T}if (STS2MONO_CHECK_ACCESS && !method->skip_visibility && !mono_method_can_access_field (method, field)) {"
    ),
    @(
        "${T}${T}${T}${T}if (!mono_method_can_access_method (method, m))`n${T}${T}${T}${T}${T}interp_generate_mae_throw (td, method, m);",
        "${T}${T}${T}${T}if (STS2MONO_CHECK_ACCESS && !mono_method_can_access_method (method, m))`n${T}${T}${T}${T}${T}interp_generate_mae_throw (td, method, m);"
    )
)

# The replacements Harmony generates copy the original's parameter attributes,
# so a parameter with a default value (float volume = 1f) is marked HasDefault,
# but the value itself isn't copied. Mono then found no constant, read its type
# as 0, and mono_class_from_mono_type_internal aborted the process. Stack traces
# read every frame's parameters, so a game error or exception logged while such
# a replacement was on the stack crashed the game. A missing value now counts as
# no default value; dynamic methods, which have no MethodDef row to look the
# value up by, are treated the same way instead of failing an assertion.
Edit-Source "src/mono/mono/metadata/reflection.c" @(
    @(
        "${T}if (!(sig_param->attrs & PARAM_ATTRIBUTE_HAS_DEFAULT) ||`n${T}    (method->wrapper_type != MONO_WRAPPER_NONE && method->wrapper_type != MONO_WRAPPER_DYNAMIC_METHOD)) {",
        "${T}/* StS2Mono: !blob_type_enum, a parameter marked HasDefault without a value. */`n${T}if (!(sig_param->attrs & PARAM_ATTRIBUTE_HAS_DEFAULT) || !blob_type_enum ||`n${T}    (method->wrapper_type != MONO_WRAPPER_NONE && method->wrapper_type != MONO_WRAPPER_DYNAMIC_METHOD)) {"
    ),
    @(
        "${T}idx = mono_method_get_index (method);`n${T}g_assert (idx != 0);`n`n${T}param_index = mono_metadata_get_method_params (image, idx, &lastp);",
        "${T}idx = mono_method_get_index (method);`n${T}/* StS2Mono: a dynamic method has no MethodDef row, so no default values to read. */`n${T}if (!idx)`n${T}${T}return;`n`n${T}param_index = mono_metadata_get_method_params (image, idx, &lastp);"
    )
)

# Mods built for newer versions of the game call property setters that became
# `init` there. Such a setter's signature differs from this version's plain one
# only by modreq(IsExternalInit) on its return type, so the call didn't bind and
# threw MissingMethodException (an ancient event mod's dialogue never loaded, and
# the event showed no options). When nothing in the class matches exactly, a
# method that matches but for custom modifiers is used.
Edit-Source "src/mono/mono/metadata/loader.c" @(
    ,@(
        "`n${T}if (matched) {`n${T}${T}if (i < mcount)",
        @"

${T}/* StS2Mono: see patch-mono.ps1, loader.c. */
${T}if (!matched && sig->call_convention != MONO_CALL_VARARG) {
${T}${T}i = -1;
${T}${T}iter = NULL;
${T}${T}while ((m = mono_class_get_methods (klass, &iter))) {
${T}${T}${T}++i;
${T}${T}${T}if (!((fqname && !strcmp (m->name, fqname)) ||
${T}${T}${T}      (qname && !strcmp (m->name, qname)) ||
${T}${T}${T}      (name && !strcmp (m->name, name))))
${T}${T}${T}${T}continue;
${T}${T}${T}MonoMethodSignature *msig = mono_method_signature_checked (m, error);
${T}${T}${T}if (!is_ok (error))
${T}${T}${T}${T}return NULL;
${T}${T}${T}if (msig && mono_metadata_signature_equal_ignore_custom_modifier (sig, msig)) {
${T}${T}${T}${T}matched = TRUE;
${T}${T}${T}${T}break;
${T}${T}${T}}
${T}${T}}
${T}}

${T}if (matched) {
${T}${T}if (i < mcount)
"@.Replace("`r`n", "`n").TrimEnd("`n")
    )
)

# transform.c, mods: mods decide from the platform whether they can patch the game.
# iOS builds of Godot games normally run ahead-of-time compiled code that can't be
# patched, so mods take iOS (or RuntimeFeature.IsDynamicCodeCompiled being false,
# which it is in this interpreter) to mean "no Harmony" and run without their
# patches (P3Makoto: "runtime code patching unavailable (platform iOS) -> effects
# disabled"). StS2Mono patches through the interpreter, as the game's Android port
# does through its JIT, so code loaded from the mods folder is told it runs on
# Android: its calls to Godot.OS.GetName and HasFeature and to
# OperatingSystem.IsIOS and IsAndroid go to the StS2Mono_* methods tools/ilpatch
# adds to GodotSharp's Godot.OS, and IsDynamicCodeCompiled is true for it. The
# substitution is made when a method is compiled to interpreter code, so it costs
# nothing per call. The game itself still sees iOS.
Edit-Source "src/mono/mono/mini/interp/transform.c" @(
    @(
        "/* Return TRUE if call transformation is finished */`nstatic gboolean`ninterp_handle_intrinsics (",
        @"
#include <mono/metadata/image-internals.h>
#include <mono/metadata/loader-internals.h>

/* StS2Mono: see patch-mono.ps1, transform.c, mods. */
static gboolean
sts2mono_is_mod_method (MonoMethod *method)
{
${T}const char *file = method ? mono_image_get_filename (m_class_get_image (method->klass)) : NULL;
${T}return file && (strstr (file, "/Documents/mods/") || strstr (file, ".app/mods/"));
}

static MonoMethod *
sts2mono_mod_substitute (MonoMethod *target)
{
${T}static const char *const subs [][4] = {
${T}${T}/* namespace, class, method, method in Godot.OS that mods call instead */
${T}${T}{ "Godot", "OS", "GetName", "StS2Mono_GetName" },
${T}${T}{ "Godot", "OS", "HasFeature", "StS2Mono_HasFeature" },
${T}${T}{ "System", "OperatingSystem", "IsIOS", "StS2Mono_IsIOS" },
${T}${T}{ "System", "OperatingSystem", "IsAndroid", "StS2Mono_IsAndroid" },
${T}};
${T}MonoClass *klass = target->klass;
${T}for (guint i = 0; i < G_N_ELEMENTS (subs); i++) {
${T}${T}if (strcmp (target->name, subs [i][2]) || strcmp (m_class_get_name (klass), subs [i][1]) || strcmp (m_class_get_name_space (klass), subs [i][0]))
${T}${T}${T}continue;
${T}${T}MonoImage *godot = m_class_get_image (klass);
${T}${T}if (strcmp (subs [i][0], "Godot"))
${T}${T}${T}godot = mono_image_loaded_internal (mono_alc_get_default (), "GodotSharp");
${T}${T}if (!godot)
${T}${T}${T}return NULL;
${T}${T}ERROR_DECL (class_error);
${T}${T}MonoClass *os = mono_class_from_name_checked (godot, "Godot", "OS", class_error);
${T}${T}mono_error_cleanup (class_error);
${T}${T}if (!os)
${T}${T}${T}return NULL;
${T}${T}ERROR_DECL (method_error);
${T}${T}MonoMethod *substitute = mono_class_get_method_from_name_checked (os, subs [i][3], mono_method_signature_internal (target)->param_count, 0, method_error);
${T}${T}mono_error_cleanup (method_error);
${T}${T}/* NULL with a GodotSharp that tools/ilpatch didn't patch: the call stays as it is. */
${T}${T}return substitute;
${T}}
${T}return NULL;
}

/* Return TRUE if call transformation is finished */
static gboolean
interp_handle_intrinsics (
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "${T}${T}if (!strcmp (tm, `"get_IsDynamicCodeCompiled`"))`n${T}${T}${T}*op = MINT_LDC_I4_0;",
        "${T}${T}if (!strcmp (tm, `"get_IsDynamicCodeCompiled`"))`n${T}${T}${T}*op = sts2mono_is_mod_method (td->method) ? MINT_LDC_I4_1 : MINT_LDC_I4_0;"
    ),
    @(
        "${T}} else {`n${T}${T}csignature = mono_method_signature_internal (target_method);`n${T}}`n`n${T}if (calli && csignature->param_count == 0 && csignature->call_convention == MONO_CALL_THISCALL) {",
        @"
${T}} else {
${T}${T}csignature = mono_method_signature_internal (target_method);
${T}}

${T}/* StS2Mono: see patch-mono.ps1, transform.c, mods. */
${T}if (target_method && !calli && sts2mono_is_mod_method (method)) {
${T}${T}MonoMethod *substitute = sts2mono_mod_substitute (target_method);
${T}${T}if (substitute) {
${T}${T}${T}target_method = substitute;
${T}${T}${T}csignature = mono_method_signature_internal (target_method);
${T}${T}}
${T}}

${T}if (calli && csignature->param_count == 0 && csignature->call_convention == MONO_CALL_THISCALL) {
"@.Replace("`r`n", "`n").TrimEnd("`n")
    )
)

# transform.c, drift: mods are built against the game version their authors had, and
# the game changes method signatures between versions: a return value dropped
# (MegaAnimationState.AddEmptyAnimation returned a MegaTrackEntry, now nothing),
# parameters added with default values, a parameter or result type widened or
# narrowed within a class hierarchy, an int parameter turned into an enum. A call
# compiled against the other signature threw MissingMethodException, which took down
# the whole calling method. When a method from the mods folder calls (call, callvirt
# or newobj) a method that can't be found, the interpreter now looks in the target
# class and its bases for a method of that name it can call instead: same instance or
# static kind, each argument the caller passes fits the parameter (same type, or a
# class or interface the parameter accepts, or the same integer type under an enum),
# any further parameters have default values (numbers, booleans, enums, strings,
# null), and the result fits what the caller expects, or there was none before
# (the caller's result is then null or zero), or the caller ignores one now (it's
# dropped). The closest one wins (fewest added parameters, then fewest inexact
# types); if two tie, nothing is bound and the call fails as before. The default
# values are pushed before the call and the result fixed up after it, all while the
# method is compiled, so the adapted call costs what a normal one does. Each adapted
# call site is logged once ("StS2Mono: ... bound to ..."). A type that's missing
# altogether still can't be helped.
Edit-Source "src/mono/mono/mini/interp/transform.c" @(
    @(
        "/* Return FALSE if error, including inline failure */`nstatic gboolean`ninterp_transform_call (TransformData *td, MonoMethod *method, MonoMethod *target_method, MonoGenericContext *generic_context, MonoClass *constrained_class, gboolean readonly, MonoError *error, gboolean check_visibility, gboolean save_last_error, gboolean tailcall)`n{",
        @"
/* StS2Mono: see patch-mono.ps1, transform.c, drift. */
#include <mono/metadata/tokentype.h>

#define STS2MONO_DRIFT_MAX_DEFAULTS 8

typedef enum {
${T}STS2MONO_RET_SAME,
${T}STS2MONO_RET_POP,
${T}STS2MONO_RET_DEFAULT
} Sts2MonoRetFix;

typedef struct {
${T}MonoType *type;
${T}guint8 kind; /* MONO_TYPE_* of the constant, MONO_TYPE_CLASS for null */
${T}gint64 i;
${T}double r;
${T}const char *chars; /* a string's UTF-16 characters, in the metadata */
${T}guint32 chars_len;
} Sts2MonoDefault;

typedef struct {
${T}int extra;
${T}Sts2MonoDefault defaults [STS2MONO_DRIFT_MAX_DEFAULTS];
${T}Sts2MonoRetFix ret;
${T}MonoType *ret_type;
} Sts2MonoDrift;

/* The stack type a value of TYPE is pushed as, or -1 for a struct or a byref. */
static int
sts2mono_simple_stack_type (MonoType *type)
{
${T}if (m_type_is_byref (type))
${T}${T}return -1;
${T}int mt = mono_mint_type (type);
${T}if (mt == MINT_TYPE_VT)
${T}${T}return -1;
${T}return stack_type [mt];
}

/* 0 if REQUESTED and ACTUAL are the same type, 1 if a value fits (an argument the
 * parameter, a result the caller), -1 if not. */
static int
sts2mono_type_compat (MonoType *requested, MonoType *actual, gboolean is_param)
{
${T}if (mono_metadata_type_equal_full (requested, actual, MONO_TYPE_EQ_FLAGS_SIG_ONLY | MONO_TYPE_EQ_FLAG_IGNORE_CMODS))
${T}${T}return 0;
${T}if (m_type_is_byref (requested) || m_type_is_byref (actual))
${T}${T}return -1;
${T}if (MONO_TYPE_IS_REFERENCE (requested) && MONO_TYPE_IS_REFERENCE (actual)) {
${T}${T}MonoClass *req = mono_class_from_mono_type_internal (requested);
${T}${T}MonoClass *act = mono_class_from_mono_type_internal (actual);
${T}${T}gboolean fits = is_param ? mono_class_is_assignable_from_internal (act, req) : mono_class_is_assignable_from_internal (req, act);
${T}${T}return fits ? 1 : -1;
${T}}
${T}/* An enum and its underlying integer type, either way round. */
${T}int rs = sts2mono_simple_stack_type (requested);
${T}if (rs == STACK_TYPE_I4 || rs == STACK_TYPE_I8) {
${T}${T}MonoType *ru = mono_type_get_underlying_type (requested);
${T}${T}MonoType *au = mono_type_get_underlying_type (actual);
${T}${T}if (!m_type_is_byref (au) && ru->type == au->type)
${T}${T}${T}return 1;
${T}}
${T}return -1;
}

/* The default value of parameter INDEX (from 0) of M, when it has one that can be pushed. */
static gboolean
sts2mono_param_default (MonoMethod *m, int index, MonoType *type, Sts2MonoDefault *out)
{
${T}MonoImage *image = m_class_get_image (m->klass);
${T}if (!m->token || mono_metadata_token_table (m->token) != MONO_TABLE_METHOD || image_is_dynamic (image))
${T}${T}return FALSE;
${T}int st = sts2mono_simple_stack_type (type);
${T}if (st < 0)
${T}${T}return FALSE;
${T}guint32 last;
${T}guint32 first = mono_metadata_get_method_params (image, mono_metadata_token_index (m->token), &last);
${T}if (!first)
${T}${T}return FALSE;
${T}for (guint32 row = first; row < last; row++) {
${T}${T}guint32 cols [MONO_PARAM_SIZE];
${T}${T}mono_metadata_decode_row (&image->tables [MONO_TABLE_PARAM], row - 1, cols, MONO_PARAM_SIZE);
${T}${T}if (cols [MONO_PARAM_SEQUENCE] != (guint32)index + 1)
${T}${T}${T}continue;
${T}${T}if (!(cols [MONO_PARAM_FLAGS] & PARAM_ATTRIBUTE_HAS_DEFAULT))
${T}${T}${T}return FALSE;
${T}${T}guint32 constant = mono_metadata_get_constant_index (image, MONO_TOKEN_PARAM_DEF | row, 0);
${T}${T}if (!constant)
${T}${T}${T}return FALSE;
${T}${T}guint32 ccols [MONO_CONSTANT_SIZE];
${T}${T}mono_metadata_decode_row (&image->tables [MONO_TABLE_CONSTANT], constant - 1, ccols, MONO_CONSTANT_SIZE);
${T}${T}const char *value = mono_metadata_blob_heap (image, ccols [MONO_CONSTANT_VALUE]);
${T}${T}guint32 len = mono_metadata_decode_blob_size (value, &value);
${T}${T}const guchar *blob = (const guchar *)value;
${T}${T}out->type = type;
${T}${T}out->kind = (guint8)ccols [MONO_CONSTANT_TYPE];
${T}${T}out->i = 0;
${T}${T}out->r = 0;
${T}${T}out->chars = NULL;
${T}${T}out->chars_len = 0;
${T}${T}switch (out->kind) {
${T}${T}case MONO_TYPE_BOOLEAN:
${T}${T}case MONO_TYPE_U1: out->i = blob [0]; break;
${T}${T}case MONO_TYPE_I1: out->i = (gint8)blob [0]; break;
${T}${T}case MONO_TYPE_CHAR:
${T}${T}case MONO_TYPE_U2: out->i = read16 (blob); break;
${T}${T}case MONO_TYPE_I2: out->i = (gint16)read16 (blob); break;
${T}${T}case MONO_TYPE_I4: out->i = (gint32)read32 (blob); break;
${T}${T}case MONO_TYPE_U4: out->i = (guint32)read32 (blob); break;
${T}${T}case MONO_TYPE_I8:
${T}${T}case MONO_TYPE_U8: out->i = (gint64)read64 (blob); break;
${T}${T}case MONO_TYPE_R4: { float f; readr4 (blob, &f); out->r = f; break; }
${T}${T}case MONO_TYPE_R8: readr8 (blob, &out->r); break;
${T}${T}case MONO_TYPE_CLASS: break; /* null */
${T}${T}case MONO_TYPE_STRING:
${T}${T}${T}out->chars = value;
${T}${T}${T}out->chars_len = len / 2;
${T}${T}${T}break;
${T}${T}default:
${T}${T}${T}return FALSE;
${T}${T}}
${T}${T}/* A null or a string goes to a reference parameter, a number to a number. */
${T}${T}if (out->kind == MONO_TYPE_CLASS || out->kind == MONO_TYPE_STRING)
${T}${T}${T}return st == STACK_TYPE_O;
${T}${T}return st != STACK_TYPE_O;
${T}}
${T}return FALSE;
}

/* How well M can stand in for a method with signature SIG, lower is closer; -1 if it can't. */
static int
sts2mono_drift_score (MonoMethodSignature *sig, MonoMethod *m, Sts2MonoDrift *d)
{
${T}ERROR_DECL (error);
${T}MonoMethodSignature *msig = mono_method_signature_checked (m, error);
${T}if (!msig) {
${T}${T}mono_error_cleanup (error);
${T}${T}return -1;
${T}}
${T}if (msig->hasthis != sig->hasthis || msig->generic_param_count || msig->call_convention == MONO_CALL_VARARG)
${T}${T}return -1;
${T}if (msig->param_count < sig->param_count || msig->param_count - sig->param_count > STS2MONO_DRIFT_MAX_DEFAULTS)
${T}${T}return -1;
${T}int score = 0;
${T}for (int i = 0; i < sig->param_count; i++) {
${T}${T}int c = sts2mono_type_compat (sig->params [i], msig->params [i], TRUE);
${T}${T}if (c < 0)
${T}${T}${T}return -1;
${T}${T}score += c;
${T}}
${T}d->extra = msig->param_count - sig->param_count;
${T}for (int i = 0; i < d->extra; i++) {
${T}${T}int index = sig->param_count + i;
${T}${T}if (!sts2mono_param_default (m, index, msig->params [index], &d->defaults [i]))
${T}${T}${T}return -1;
${T}}
${T}score += 4 * d->extra;
${T}d->ret_type = sig->ret;
${T}gboolean requested_void = sig->ret->type == MONO_TYPE_VOID;
${T}gboolean actual_void = msig->ret->type == MONO_TYPE_VOID;
${T}if (requested_void && actual_void) {
${T}${T}d->ret = STS2MONO_RET_SAME;
${T}} else if (requested_void) {
${T}${T}d->ret = STS2MONO_RET_POP;
${T}${T}score += 2;
${T}} else if (actual_void) {
${T}${T}if (sts2mono_simple_stack_type (sig->ret) < 0)
${T}${T}${T}return -1;
${T}${T}d->ret = STS2MONO_RET_DEFAULT;
${T}${T}score += 2;
${T}} else {
${T}${T}int c = sts2mono_type_compat (sig->ret, msig->ret, FALSE);
${T}${T}if (c < 0)
${T}${T}${T}return -1;
${T}${T}d->ret = STS2MONO_RET_SAME;
${T}${T}score += c;
${T}}
${T}return score;
}

/* The method a call from CALLER to member reference TOKEN can be bound to, or NULL. */
static MonoMethod *
sts2mono_find_drifted (MonoMethod *caller, guint32 token, Sts2MonoDrift *drift)
{
${T}MonoImage *image = m_class_get_image (caller->klass);
${T}/* A dynamic method's (Harmony's replacements') tokens index its wrapper data, not metadata. */
${T}if (caller->wrapper_type != MONO_WRAPPER_NONE || caller->dynamic || image_is_dynamic (image))
${T}${T}return NULL;
${T}if (mono_metadata_token_table (token) != MONO_TABLE_MEMBERREF)
${T}${T}return NULL;
${T}guint32 cols [MONO_MEMBERREF_SIZE];
${T}mono_metadata_decode_row (&image->tables [MONO_TABLE_MEMBERREF], mono_metadata_token_index (token) - 1, cols, MONO_MEMBERREF_SIZE);
${T}if ((cols [MONO_MEMBERREF_CLASS] & MONO_MEMBERREF_PARENT_MASK) != MONO_MEMBERREF_PARENT_TYPEREF)
${T}${T}return NULL;
${T}ERROR_DECL (error);
${T}MonoClass *klass = mono_class_get_checked (image, MONO_TOKEN_TYPE_REF | (cols [MONO_MEMBERREF_CLASS] >> MONO_MEMBERREF_PARENT_BITS), error);
${T}if (!klass || !is_ok (error) || mono_class_is_gtd (klass) || mono_class_is_ginst (klass)) {
${T}${T}mono_error_cleanup (error);
${T}${T}return NULL;
${T}}
${T}const char *name = mono_metadata_string_heap (image, cols [MONO_MEMBERREF_NAME]);
${T}const char *ptr = mono_metadata_blob_heap (image, cols [MONO_MEMBERREF_SIGNATURE]);
${T}mono_metadata_decode_blob_size (ptr, &ptr);
${T}if ((*ptr & 0x0f) == 0x06) /* a field */
${T}${T}return NULL;
${T}MonoMethodSignature *sig = mono_metadata_parse_method_signature_full (image, NULL, 0, ptr, NULL, error);
${T}if (!sig || !is_ok (error) || sig->generic_param_count || sig->call_convention == MONO_CALL_VARARG) {
${T}${T}mono_error_cleanup (error);
${T}${T}return NULL;
${T}}
${T}MonoMethod *best = NULL;
${T}int best_score = G_MAXINT;
${T}gboolean tie = FALSE;
${T}Sts2MonoDrift d;
${T}for (MonoClass *k = klass; k && !best; k = m_class_get_parent (k)) {
${T}${T}gpointer iter = NULL;
${T}${T}MonoMethod *m;
${T}${T}while ((m = mono_class_get_methods (k, &iter))) {
${T}${T}${T}if (strcmp (m->name, name))
${T}${T}${T}${T}continue;
${T}${T}${T}int score = sts2mono_drift_score (sig, m, &d);
${T}${T}${T}if (score < 0)
${T}${T}${T}${T}continue;
${T}${T}${T}if (score < best_score) {
${T}${T}${T}${T}best = m;
${T}${T}${T}${T}best_score = score;
${T}${T}${T}${T}*drift = d;
${T}${T}${T}${T}tie = FALSE;
${T}${T}${T}} else if (score == best_score) {
${T}${T}${T}${T}tie = TRUE;
${T}${T}${T}}
${T}${T}}
${T}}
${T}return tie ? NULL : best;
}

static void
sts2mono_push_const (TransformData *td, MonoType *type, guint8 kind, gint64 i, double r, const char *chars, guint32 chars_len)
{
${T}gboolean real = kind == MONO_TYPE_R4 || kind == MONO_TYPE_R8;
${T}switch (sts2mono_simple_stack_type (type)) {
${T}case STACK_TYPE_O: {
${T}${T}MonoString *s = NULL;
${T}${T}if (chars) {
${T}${T}${T}ERROR_DECL (str_error);
${T}${T}${T}s = mono_string_new_utf16_checked ((const gunichar2 *)chars, chars_len, str_error);
${T}${T}${T}if (!is_ok (str_error)) {
${T}${T}${T}${T}mono_error_cleanup (str_error);
${T}${T}${T}${T}s = NULL;
${T}${T}${T}}
${T}${T}}
${T}${T}if (s) {
${T}${T}${T}/* The compiled code points at the string; a pinned handle keeps it alive and in place. */
${T}${T}${T}mono_gchandle_new_internal ((MonoObject *)s, TRUE);
${T}${T}${T}interp_add_ins (td, MINT_LDSTR);
${T}${T}${T}td->last_ins->data [0] = get_data_item_index (td, s);
${T}${T}${T}push_type (td, STACK_TYPE_O, mono_defaults.string_class);
${T}${T}} else {
${T}${T}${T}interp_add_ins (td, MINT_LDNULL);
${T}${T}${T}push_type (td, STACK_TYPE_O, NULL);
${T}${T}}
${T}${T}break;
${T}}
${T}case STACK_TYPE_I4: {
${T}${T}gint32 v = real ? (gint32)r : (gint32)i;
${T}${T}interp_add_ins (td, MINT_LDC_I4);
${T}${T}WRITE32_INS (td->last_ins, 0, &v);
${T}${T}push_simple_type (td, STACK_TYPE_I4);
${T}${T}break;
${T}}
${T}case STACK_TYPE_I8: {
${T}${T}gint64 v = real ? (gint64)r : i;
${T}${T}interp_add_ins (td, MINT_LDC_I8);
${T}${T}WRITE64_INS (td->last_ins, 0, &v);
${T}${T}push_simple_type (td, STACK_TYPE_I8);
${T}${T}break;
${T}}
${T}case STACK_TYPE_R4: {
${T}${T}float v = real ? (float)r : (float)i;
${T}${T}interp_add_ins (td, MINT_LDC_R4);
${T}${T}WRITE32_INS (td->last_ins, 0, &v);
${T}${T}push_simple_type (td, STACK_TYPE_R4);
${T}${T}break;
${T}}
${T}case STACK_TYPE_R8: {
${T}${T}double v = real ? r : (double)i;
${T}${T}interp_add_ins (td, MINT_LDC_R8);
${T}${T}WRITE64_INS (td->last_ins, 0, &v);
${T}${T}push_simple_type (td, STACK_TYPE_R8);
${T}${T}break;
${T}}
${T}default:
${T}${T}g_assert_not_reached ();
${T}}
${T}interp_ins_set_dreg (td->last_ins, td->sp [-1].var);
}

static void
sts2mono_push_defaults (TransformData *td, MonoMethod *caller, MonoMethod *found, Sts2MonoDrift *d)
{
${T}char *from = mono_method_full_name (caller, TRUE);
${T}char *to = mono_method_full_name (found, TRUE);
${T}g_warning ("StS2Mono: %s calls a method this game version changed, bound to %s (%d default argument(s)%s)", from, to, d->extra,
${T}${T}d->ret == STS2MONO_RET_POP ? ", result dropped" : d->ret == STS2MONO_RET_DEFAULT ? ", result null or zero" : "");
${T}g_free (from);
${T}g_free (to);
${T}for (int i = 0; i < d->extra; i++) {
${T}${T}Sts2MonoDefault *v = &d->defaults [i];
${T}${T}sts2mono_push_const (td, v->type, v->kind, v->i, v->r, v->chars, v->chars_len);
${T}}
}

static gboolean
interp_transform_call_inner (TransformData *td, MonoMethod *method, MonoMethod *target_method, MonoGenericContext *generic_context, MonoClass *constrained_class, gboolean readonly, MonoError *error, gboolean check_visibility, gboolean save_last_error, gboolean tailcall);

/* Return FALSE if error, including inline failure */
static gboolean
interp_transform_call (TransformData *td, MonoMethod *method, MonoMethod *target_method, MonoGenericContext *generic_context, MonoClass *constrained_class, gboolean readonly, MonoError *error, gboolean check_visibility, gboolean save_last_error, gboolean tailcall)
{
${T}/* StS2Mono: see patch-mono.ps1, transform.c, drift. */
${T}Sts2MonoDrift drift;
${T}gboolean drifted = FALSE;
${T}if (!target_method && !constrained_class && (*td->ip == CEE_CALL || *td->ip == CEE_CALLVIRT) && sts2mono_is_mod_method (method)) {
${T}${T}guint32 token = read32 (td->ip + 1);
${T}${T}target_method = interp_get_method (method, token, m_class_get_image (method->klass), generic_context, error);
${T}${T}if (!is_ok (error)) {
${T}${T}${T}MonoMethod *found = sts2mono_find_drifted (method, token, &drift);
${T}${T}${T}if (!found)
${T}${T}${T}${T}return FALSE;
${T}${T}${T}mono_error_cleanup (error);
${T}${T}${T}error_init_reuse (error);
${T}${T}${T}target_method = found;
${T}${T}${T}drifted = TRUE;
${T}${T}${T}tailcall = FALSE;
${T}${T}${T}sts2mono_push_defaults (td, method, found, &drift);
${T}${T}}
${T}}
${T}if (!interp_transform_call_inner (td, method, target_method, generic_context, constrained_class, readonly, error, check_visibility, save_last_error, tailcall))
${T}${T}return FALSE;
${T}if (drifted && drift.ret == STS2MONO_RET_POP) {
${T}${T}interp_add_ins (td, MINT_NOP);
${T}${T}--td->sp;
${T}} else if (drifted && drift.ret == STS2MONO_RET_DEFAULT) {
${T}${T}sts2mono_push_const (td, drift.ret_type, MONO_TYPE_CLASS, 0, 0, NULL, 0);
${T}}
${T}return TRUE;
}

static gboolean
interp_transform_call_inner (TransformData *td, MonoMethod *method, MonoMethod *target_method, MonoGenericContext *generic_context, MonoClass *constrained_class, gboolean readonly, MonoError *error, gboolean check_visibility, gboolean save_last_error, gboolean tailcall)
{
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "${T}${T}${T}m = interp_get_method (method, token, image, generic_context, error);`n${T}${T}${T}goto_if_nok (error, exit);`n`n${T}${T}${T}csignature = mono_method_signature_internal (m);`n${T}${T}${T}klass = m->klass;",
        @"
${T}${T}${T}m = interp_get_method (method, token, image, generic_context, error);
${T}${T}${T}/* StS2Mono: see patch-mono.ps1, transform.c, drift. */
${T}${T}${T}if (!is_ok (error) && sts2mono_is_mod_method (method)) {
${T}${T}${T}${T}Sts2MonoDrift drift;
${T}${T}${T}${T}MonoMethod *found = sts2mono_find_drifted (method, token, &drift);
${T}${T}${T}${T}if (found && drift.ret == STS2MONO_RET_SAME) {
${T}${T}${T}${T}${T}mono_error_cleanup (error);
${T}${T}${T}${T}${T}error_init_reuse (error);
${T}${T}${T}${T}${T}m = found;
${T}${T}${T}${T}${T}sts2mono_push_defaults (td, method, found, &drift);
${T}${T}${T}${T}}
${T}${T}${T}}
${T}${T}${T}goto_if_nok (error, exit);

${T}${T}${T}csignature = mono_method_signature_internal (m);
${T}${T}${T}klass = m->klass;
"@.Replace("`r`n", "`n").TrimEnd("`n")
    )
)

# The bridge asks for a thread dump when the main thread hangs. The dump named
# compiled frames only and printed "<unknown>" for interpreted ones, which on iOS
# are all of the game's and the mods' code.
# (The leading comma keeps a single edit an array of one pair; PowerShell would
# otherwise flatten it into two strings.)
Edit-Source "src/mono/mono/metadata/threads.c" @(
    ,@(
        "${T}${T}if (frame->type == FRAME_TYPE_MANAGED)`n${T}${T}${T}method = mono_jit_info_get_method (frame->ji);",
        "${T}${T}/* StS2Mono: interpreted frames too. */`n${T}${T}if (frame->type == FRAME_TYPE_MANAGED || frame->type == FRAME_TYPE_INTERP)`n${T}${T}${T}method = frame->ji ? mono_jit_info_get_method (frame->ji) : frame->method;"
    )
)

Edit-Source "src/mono/mono/mini/mini-arm64.c" @(
    @(
        "/* Set return value in the ccontext (for n2i return) */`nvoid`nmono_arch_set_native_call_context_ret",
        @"
/*
 * StS2Mono: the interpreter writes only the bytes of a narrow return value into
 * the register slot and leaves the rest of x0 as it was. On Apple platforms the
 * caller relies on the callee extending such values to 32 bits (clang tests w0),
 * so a C++ bool could read a C# false as true. Extend them here.
 */
static void
extend_narrow_int_ret (MonoMethodSignature *sig, host_mgreg_t *reg)
{
${T}switch (mini_get_underlying_type (sig->ret)->type) {
${T}case MONO_TYPE_BOOLEAN:
${T}case MONO_TYPE_U1:
${T}${T}*reg = *(guint8*)reg;
${T}${T}break;
${T}case MONO_TYPE_I1:
${T}${T}*reg = (host_mgreg_t)(gint64)*(gint8*)reg;
${T}${T}break;
${T}case MONO_TYPE_U2:
${T}case MONO_TYPE_CHAR:
${T}${T}*reg = *(guint16*)reg;
${T}${T}break;
${T}case MONO_TYPE_I2:
${T}${T}*reg = (host_mgreg_t)(gint64)*(gint16*)reg;
${T}${T}break;
${T}default:
${T}${T}break;
${T}}
}

/* Set return value in the ccontext (for n2i return) */
void
mono_arch_set_native_call_context_ret
"@.Replace("`r`n", "`n")
    ),
    @(
        "${T}${T}interp_cb->frame_arg_to_data ((MonoInterpFrameHandle)frame, sig, -1, storage);`n${T}${T}if (temp_size)`n${T}${T}${T}arg_set_val (ccontext, ainfo, storage);`n${T}}`n}",
        "${T}${T}interp_cb->frame_arg_to_data ((MonoInterpFrameHandle)frame, sig, -1, storage);`n${T}${T}if (temp_size)`n${T}${T}${T}arg_set_val (ccontext, ainfo, storage);`n${T}${T}else if (ainfo->storage == ArgInIReg)`n${T}${T}${T}extend_narrow_int_ret (sig, (host_mgreg_t*)storage);`n${T}}`n}"
    ),
    @(
        "${T}max_epilog_size = 16 + 20*4;`n${T}code = realloc_code (cfg, max_epilog_size);",
        "${T}max_epilog_size = 32 + 20*4;`n${T}code = realloc_code (cfg, max_epilog_size);"
    ),
    @(
        "${T}if (enable_ptrauth)`n${T}${T}arm_retab (code);`n${T}else`n${T}${T}arm_retx (code, ARMREG_LR);`n`n${T}g_assert (code - (cfg->native_code + cfg->code_len) < max_epilog_size);",
        "${T}if (enable_ptrauth)`n${T}${T}arm_retab (code);`n${T}else`n${T}${T}arm_retx (code, ARMREG_LR);`n`n${T}/* SVMono: guarantee >= 16 bytes per JITted ARM64 method so in-place Harmony detours always fit. */`n${T}if (!cfg->compile_aot) {`n${T}${T}while ((code - cfg->native_code) < 16)`n${T}${T}${T}arm_nop (code);`n${T}}`n`n${T}g_assert (code - (cfg->native_code + cfg->code_len) < max_epilog_size);"
    )
)

# SVMono: Enable full ARM64 JIT backend on iOS alongside the interpreter & AOT runtime.
Edit-Source "src/mono/mono.proj" @(
    ,@(
        '<_MonoCMakeArgs Include="-DENABLE_MINIMAL=jit,logging" />',
        '<_MonoCMakeArgs Include="-DENABLE_MINIMAL=logging" />'
    )
)

# SVMono: On iOS with JIT enabled, support both plain CS_DEBUGGED RWX and MAP_JIT fallback.
Edit-Source "src/mono/mono/utils/mono-mmap.c" @(
    ,@(
        "${T}BEGIN_CRITICAL_SECTION;`n${T}ptr = mmap (addr, length, prot, mflags, -1, 0);",
        @"
${T}BEGIN_CRITICAL_SECTION;
${T}ptr = mmap (addr, length, prot, mflags, -1, 0);
#if defined(__APPLE__) && defined(HOST_IOS) && defined(MAP_JIT)
${T}if (ptr == MAP_FAILED && (prot & PROT_EXEC) && !(mflags & MAP_JIT)) {
${T}${T}ptr = mmap (addr, length, prot, mflags | MAP_JIT, -1, 0);
${T}}
#endif
"@.Replace("`r`n", "`n").TrimEnd("`n")
    )
)

# SVMono: JIT parity with StS2Mono's interpreter — disable member visibility failures so Harmony
# DMDs & publicized PC mods access private/protected members cleanly, and restrict JIT inlining
# strictly to CoreLib/System (excluding System.Private.Xml) & XNA math structs so all 2,630+
# Harmony patches intercept every game/SMAPI/mod callsite.
Edit-Source "src/mono/mono/mini/method-to-ir.c" @(
    @(
        "${T}if (cfg->gsharedvt)`n${T}${T}return FALSE;`n`n${T}if (cfg->inline_depth > 10)",
        @"
${T}if (cfg->gsharedvt)
${T}${T}return FALSE;

${T}/* SVMono: stop inlining once the caller method has already grown large (e.g. giant
${T} * mod map-initializer methods with 3,000-5,000 collection initializers and ~10,000+
${T} * [AggressiveInlining] List<T>.Add calls). Unbounded inlining otherwise explodes CFG
${T} * depth to 30,000-45,000 BBs, stack frames to 500 KB-1 MB (overflowing iOS's 1 MB
${T} * UIKit main-thread stack), and native code to 1.5+ MB per one-shot method, while
${T} * pushing medium methods over Mono's >1000 BB / >2000 var optimization cliff. */
${T}if (!cfg->compile_aot && (cfg->num_bblocks > 768 || cfg->num_varinfo > 1536))
${T}${T}return FALSE;

${T}/* SVMono: allow full ARM64 JIT inlining for CoreLib/System (except Xml.Serialization),
${T} * MonoGame math/render internals, xTile Dimensions/Tiles readers, and Netcode pure getters
${T} * (verified 0 Harmony patches across 1,490+ real mod targets), while keeping SpriteBatch.Draw,
${T} * StardewValley gameplay/UI, xTile Layer/Display, SMAPI, and mod methods non-inlined so
${T} * every Harmony detour always hits. */
${T}if (!cfg->compile_aot && method && method->klass) {
${T}${T}MonoImage *img = m_class_get_image (method->klass);
${T}${T}const char *aname = img ? mono_image_get_name (img) : NULL;
${T}${T}gboolean allow_inline = FALSE;
${T}${T}if (aname) {
${T}${T}${T}if (!strcmp (aname, "System.Private.CoreLib") || !strcmp (aname, "mscorlib") || !strcmp (aname, "netstandard")) {
${T}${T}${T}${T}allow_inline = TRUE;
${T}${T}${T}} else if (!strncmp (aname, "System.", 7) && strcmp (aname, "System.Private.Xml") && strcmp (aname, "System.Xml.XmlSerializer")) {
${T}${T}${T}${T}allow_inline = TRUE;
${T}${T}${T}} else if (!strcmp (aname, "MonoGame.Framework")) {
${T}${T}${T}${T}const char *cname = m_class_get_name (method->klass);
${T}${T}${T}${T}const char *mname = method->name;
${T}${T}${T}${T}if (cname && (!strcmp (cname, "Vector2") || !strcmp (cname, "Vector3") || !strcmp (cname, "Vector4") ||
${T}${T}${T}${T}              !strcmp (cname, "Point") || !strcmp (cname, "Rectangle") || !strcmp (cname, "Color") ||
${T}${T}${T}${T}              !strcmp (cname, "Matrix") || !strcmp (cname, "MathHelper") || !strcmp (cname, "Viewport") ||
${T}${T}${T}${T}              !strcmp (cname, "VertexPositionColorTexture") || !strcmp (cname, "SpriteBatchItem") ||
${T}${T}${T}${T}              !strcmp (cname, "SpriteBatcher") || !strcmp (cname, "GraphicsResource") ||
${T}${T}${T}${T}              !strcmp (cname, "VertexDeclaration") || !strcmp (cname, "TextureCollection") ||
${T}${T}${T}${T}              !strcmp (cname, "SamplerStateCollection") || !strcmp (cname, "ConstantBufferCollection") ||
${T}${T}${T}${T}              !strcmp (cname, "ConstantBuffer") || !strcmp (cname, "EffectParameter"))) {
${T}${T}${T}${T}${T}allow_inline = TRUE;
${T}${T}${T}${T}} else if (cname && mname && !strncmp (mname, "get_", 4) &&
${T}${T}${T}${T}           (!strcmp (cname, "Texture") || !strcmp (cname, "Texture2D") || !strcmp (cname, "GraphicsDevice") ||
${T}${T}${T}${T}            !strcmp (cname, "BlendState") || !strcmp (cname, "SamplerState") ||
${T}${T}${T}${T}            !strcmp (cname, "RasterizerState") || !strcmp (cname, "DepthStencilState") ||
${T}${T}${T}${T}            !strcmp (cname, "PresentationParameters") || !strcmp (cname, "GameTime") ||
${T}${T}${T}${T}            !strcmp (cname, "MouseState") || !strcmp (cname, "KeyboardState") || !strcmp (cname, "GamePadState"))) {
${T}${T}${T}${T}${T}allow_inline = TRUE;
${T}${T}${T}${T}}
${T}${T}${T}} else if (!strcmp (aname, "xTile")) {
${T}${T}${T}${T}const char *nspace = m_class_get_name_space (method->klass);
${T}${T}${T}${T}const char *mname = method->name;
${T}${T}${T}${T}if (nspace && !strcmp (nspace, "xTile.Dimensions")) {
${T}${T}${T}${T}${T}allow_inline = TRUE;
${T}${T}${T}${T}} else if (nspace && !strcmp (nspace, "xTile.Tiles") && mname &&
${T}${T}${T}${T}           (!strncmp (mname, "get_", 4) || !strncmp (mname, "op_", 3))) {
${T}${T}${T}${T}${T}allow_inline = TRUE;
${T}${T}${T}${T}}
${T}${T}${T}} else if (!strcmp (aname, "Stardew Valley")) {
${T}${T}${T}${T}const char *nspace = m_class_get_name_space (method->klass);
${T}${T}${T}${T}const char *mname = method->name;
${T}${T}${T}${T}if (nspace && !strcmp (nspace, "Netcode") && mname &&
${T}${T}${T}${T}    (!strncmp (mname, "get_", 4) || !strncmp (mname, "op_", 3) || !strcmp (mname, "Get"))) {
${T}${T}${T}${T}${T}allow_inline = TRUE;
${T}${T}${T}${T}}
${T}${T}${T}}
${T}${T}}
${T}${T}if (!allow_inline)
${T}${T}${T}return FALSE;
${T}}

${T}if (cfg->inline_depth > 10)
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "${T}${T}${T}${T}if (!mono_method_can_access_method (method_definition, target_method) &&`n${T}${T}${T}${T}${T}!mono_method_can_access_method (method, cil_method))`n${T}${T}${T}${T}${T}emit_method_access_failure (cfg, method, cil_method);`n${T}${T}${T}}`n`n${T}${T}${T}if (cfg->llvm_only && cmethod && method_needs_stack_walk (cfg, cmethod)) {",
        "${T}${T}${T}${T}if (cfg->compile_aot && !mono_method_can_access_method (method_definition, target_method) &&`n${T}${T}${T}${T}${T}!mono_method_can_access_method (method, cil_method))`n${T}${T}${T}${T}${T}emit_method_access_failure (cfg, method, cil_method);`n${T}${T}${T}}`n`n${T}${T}${T}if (cfg->llvm_only && cmethod && method_needs_stack_walk (cfg, cmethod)) {"
    ),
    @(
        "${T}${T}${T}${T}if (!mono_method_can_access_method (method_definition, target_method) &&`n${T}${T}${T}${T}${T}!mono_method_can_access_method (method, cil_method))`n${T}${T}${T}${T}${T}emit_method_access_failure (cfg, method, cil_method);`n${T}${T}${T}}`n`n${T}${T}${T}if (cfg->gshared && cmethod && cmethod->klass != method->klass",
        "${T}${T}${T}${T}if (cfg->compile_aot && !mono_method_can_access_method (method_definition, target_method) &&`n${T}${T}${T}${T}${T}!mono_method_can_access_method (method, cil_method))`n${T}${T}${T}${T}${T}emit_method_access_failure (cfg, method, cil_method);`n${T}${T}${T}}`n`n${T}${T}${T}if (cfg->gshared && cmethod && cmethod->klass != method->klass"
    ),
    @(
        "${T}${T}${T}if (!dont_verify && !cfg->skip_visibility && !mono_method_can_access_field (method, field))`n${T}${T}${T}${T}FIELD_ACCESS_FAILURE (method, field);",
        "${T}${T}${T}if (cfg->compile_aot && !dont_verify && !cfg->skip_visibility && !mono_method_can_access_field (method, field))`n${T}${T}${T}${T}FIELD_ACCESS_FAILURE (method, field);"
    ),
    @(
        "${T}${T}${T}if (!dont_verify && !cfg->skip_visibility && !mono_method_can_access_method (method, cmethod))`n${T}${T}${T}${T}emit_method_access_failure (cfg, method, cil_method);",
        "${T}${T}${T}if (cfg->compile_aot && !dont_verify && !cfg->skip_visibility && !mono_method_can_access_method (method, cmethod))`n${T}${T}${T}${T}emit_method_access_failure (cfg, method, cil_method);"
    ),
    # SVMono: disable optional JIT ldarg+callvirt and box+callvirt devirtualization.
    # Upstream Mono 9.0.22 try_prepare_objaddr_callvirt_optimization hits class-accessors.c:92
    # (g_assert_not_reached in mono_class_get_flags) when compiling Harmony DynamicMethods or
    # non-class arguments (dotnet/runtime#109111), and devirtualizing virtual calls can also
    # bypass Harmony virtual detours.
    @(
        "${T}g_assert(param_type);`n${T}MonoClass *klass = mono_class_from_mono_type_internal (param_type);`n`n${T}// TODO: relax the _is_def requirement?`n${T}if (cfg->compile_aot || cfg->compile_llvm || !klass || !mono_class_is_def (klass))`n${T}${T}return NULL;",
        "${T}g_assert(param_type);`n${T}if (!cfg->compile_aot)`n${T}${T}return NULL;`n${T}MonoClass *klass = mono_class_from_mono_type_internal (param_type);`n`n${T}// TODO: relax the _is_def requirement?`n${T}if (cfg->compile_aot || cfg->compile_llvm || !klass || !mono_class_is_def (klass))`n${T}${T}return NULL;"
    ),
    @(
        "${T}${T}${T}${T}${T}${T}${T}struct_method_sig->has_type_parameters ||`n${T}${T}${T}${T}${T}${T}${T}!mono_method_can_access_method (method, struct_method)) {",
        "${T}${T}${T}${T}${T}${T}${T}struct_method_sig->has_type_parameters ||`n${T}${T}${T}${T}${T}${T}${T}!cfg->compile_aot ||`n${T}${T}${T}${T}${T}${T}${T}!mono_method_can_access_method (method, struct_method)) {"
    ),
    # SVMono: avoid allocating a permanent OP_LOCAL (cfg->varinfo + 8-byte stack slot) for
    # every scalar/object MONO_CEE_DUP in JIT mode. Giant collection initializers emit 10,000+
    # dup instructions, tripping Mono's num_varinfo > 2000 liveness cliff and bloating stack
    # frames by 100-500 KB on iOS's 1 MB main-thread stack. Direct vreg moves are 100% equivalent
    # because both loads execute immediately before any subsequent IL instruction.
    @(
        "${T}${T}case MONO_CEE_DUP: {`n${T}${T}${T}MonoInst *temp, *store;`n${T}${T}${T}sp--;`n${T}${T}${T}ins = *sp;`n${T}${T}${T}klass = ins->klass;`n`n${T}${T}${T}temp = mono_compile_create_var (cfg, type_from_stack_type (ins), OP_LOCAL);",
        @"
${T}${T}case MONO_CEE_DUP: {
${T}${T}${T}MonoInst *temp, *store;
${T}${T}${T}sp--;
${T}${T}${T}ins = *sp;
${T}${T}${T}klass = ins->klass;

#if SIZEOF_REGISTER == 8
${T}${T}${T}if (!cfg->compile_aot && !cfg->gsharedvt && ins->dreg != -1 &&
${T}${T}${T}    (ins->type == STACK_I4 || ins->type == STACK_I8 || ins->type == STACK_R4 ||
${T}${T}${T}     ins->type == STACK_R8 || ins->type == STACK_PTR || ins->type == STACK_OBJ)) {
${T}${T}${T}${T}MonoType *dup_type = type_from_stack_type (ins);
${T}${T}${T}${T}int src_dreg = ins->dreg;
${T}${T}${T}${T}guint16 move_op = GUINT_TO_OPCODE (mono_type_to_regmove (cfg, dup_type));
${T}${T}${T}${T}for (int dup_i = 0; dup_i < 2; ++dup_i) {
${T}${T}${T}${T}${T}MonoInst *copy;
${T}${T}${T}${T}${T}MONO_INST_NEW (cfg, copy, move_op);
${T}${T}${T}${T}${T}mini_type_to_eval_stack_type (cfg, dup_type, copy);
${T}${T}${T}${T}${T}copy->klass = klass;
${T}${T}${T}${T}${T}copy->sreg1 = src_dreg;
${T}${T}${T}${T}${T}copy->dreg = alloc_dreg (cfg, (MonoStackType)copy->type);
${T}${T}${T}${T}${T}MONO_ADD_INS (cfg->cbb, copy);
${T}${T}${T}${T}${T}*sp++ = copy;
${T}${T}${T}${T}}
${T}${T}${T}${T}inline_costs += 2;
${T}${T}${T}${T}break;
${T}${T}${T}}
#endif

${T}${T}${T}temp = mono_compile_create_var (cfg, type_from_stack_type (ins), OP_LOCAL);
"@.Replace("`r`n", "`n").TrimEnd("`n")
    )
)

# SVMono: guard mono_method_can_access_field / mono_method_can_access_method_full against
# ownerless/dynamic Harmony methods (method->dynamic || method->skip_visibility) so no runtime
# caller can ever trigger class-accessors.c:92 in mono_class_get_flags on a DynamicMethod.
Edit-Source "src/mono/mono/metadata/class.c" @(
    @(
        "mono_method_can_access_field (MonoMethod *method, MonoClassField *field)`n{`n${T}/* FIXME: check all overlapping fields */",
        "mono_method_can_access_field (MonoMethod *method, MonoClassField *field)`n{`n${T}if (!method || method->wrapper_type != MONO_WRAPPER_NONE || method->dynamic || method->skip_visibility || !method->klass)`n${T}${T}return TRUE;`n${T}/* FIXME: check all overlapping fields */"
    ),
    @(
        "${T}/* Wrappers are except from access checks */`n${T}if (method->wrapper_type != MONO_WRAPPER_NONE || called->wrapper_type != MONO_WRAPPER_NONE)`n${T}${T}return TRUE;",
        "${T}/* Wrappers and skip-visibility/dynamic Harmony methods are exempt from access checks */`n${T}if (!method || !called || method->wrapper_type != MONO_WRAPPER_NONE || called->wrapper_type != MONO_WRAPPER_NONE || method->dynamic || method->skip_visibility || !method->klass || !called->klass)`n${T}${T}return TRUE;"
    )
)

# SVMono: Dual-Mapped W^X / iOS 26 TXM ARM64 JIT Arena support.
# Keeps executable pages permanently RX and routes all JIT emission, patching,
# jump-tables, thunks, and Harmony detours through a vm_remap RW alias.
# Also supports SVMONO_TEST_DUALMAP_JIT=1 on Apple Silicon macOS for hardware-enforced CI testing.

Edit-Source "src/mono/mono/utils/mono-codeman.h" @(
    ,@(
        "void mono_codeman_enable_write (void);`nvoid mono_codeman_disable_write (void);",
        @"
void mono_codeman_enable_write (void);
void mono_codeman_disable_write (void);

/* SVMono: Dual-mapped RX/RW JIT arena for iOS W^X & iOS 26 TXM. */
MONO_API void mono_sv_set_jit_arena (void *rx_base, void *rw_base, gsize size);
MONO_API void mono_sv_get_jit_arena_stats (gsize *used_bytes, gsize *total_bytes, gsize *chunk_count);
void *mono_codeman_to_rw (void *p);
void *mono_codeman_to_rx (void *p);
gboolean mono_codeman_is_dual_mapped (void);
"@.Replace("`r`n", "`n").TrimEnd("`n")
    )
)

Edit-Source "src/mono/mono/utils/mono-codeman.c" @(
    @(
        "#include <mono/utils/mono-os-mutex.h>`n#include <mono/utils/mono-tls.h>",
        @"
#include <mono/utils/mono-os-mutex.h>
#include <mono/utils/mono-tls.h>
#if defined(__APPLE__)
#include <stdio.h>
#include <mach/mach.h>
#include <sys/mman.h>
#endif

typedef struct _SvArenaFreeBlock {
${T}guint8 *rx_ptr;
${T}guint32 size;
${T}struct _SvArenaFreeBlock *next;
} SvArenaFreeBlock;

static guint8 *sv_jit_rx_base = NULL;
static guint8 *sv_jit_rw_base = NULL;
static gsize sv_jit_arena_size = 0;
static gsize sv_jit_arena_pos = 0;
static gsize sv_jit_arena_hwm = 0;
static gsize sv_jit_arena_chunks = 0;
static mono_mutex_t sv_arena_mutex;
static gboolean sv_arena_mutex_inited = FALSE;
static SvArenaFreeBlock *sv_arena_free_list = NULL;

void
mono_sv_set_jit_arena (void *rx_base, void *rw_base, gsize size)
{
${T}sv_jit_rx_base = (guint8 *)rx_base;
${T}sv_jit_rw_base = (guint8 *)rw_base;
${T}sv_jit_arena_size = size;
${T}sv_jit_arena_pos = 0;
${T}sv_jit_arena_hwm = 0;
${T}sv_jit_arena_chunks = 0;
}

void
mono_sv_get_jit_arena_stats (gsize *used_bytes, gsize *total_bytes, gsize *chunk_count)
{
${T}if (used_bytes) *used_bytes = sv_jit_arena_pos;
${T}if (total_bytes) *total_bytes = sv_jit_arena_size;
${T}if (chunk_count) *chunk_count = sv_jit_arena_chunks;
}

gboolean
mono_codeman_is_dual_mapped (void)
{
${T}return sv_jit_rx_base != NULL && sv_jit_rw_base != NULL && sv_jit_rw_base != sv_jit_rx_base;
}

void *
mono_codeman_to_rw (void *p)
{
${T}if (sv_jit_rx_base && sv_jit_rw_base && sv_jit_rw_base != sv_jit_rx_base && p) {
${T}${T}uintptr_t addr = (uintptr_t)p;
${T}${T}uintptr_t base = (uintptr_t)sv_jit_rx_base;
${T}${T}if (addr >= base && addr < base + sv_jit_arena_size)
${T}${T}${T}return (void *)((uintptr_t)sv_jit_rw_base + (addr - base));
${T}}
${T}return p;
}

void *
mono_codeman_to_rx (void *p)
{
${T}if (sv_jit_rx_base && sv_jit_rw_base && sv_jit_rw_base != sv_jit_rx_base && p) {
${T}${T}uintptr_t addr = (uintptr_t)p;
${T}${T}uintptr_t base = (uintptr_t)sv_jit_rw_base;
${T}${T}if (addr >= base && addr < base + sv_jit_arena_size)
${T}${T}${T}return (void *)((uintptr_t)sv_jit_rx_base + (addr - base));
${T}}
${T}return p;
}

static void *
sv_arena_alloc (guint32 size)
{
${T}if (!sv_arena_mutex_inited) {
${T}${T}mono_os_mutex_init_recursive (&sv_arena_mutex);
${T}${T}sv_arena_mutex_inited = TRUE;
${T}}
${T}guint32 alloc_sz = (size + 15u) & ~15u;
${T}if (alloc_sz < 16u)
${T}${T}alloc_sz = 16u;

${T}mono_os_mutex_lock (&sv_arena_mutex);

${T}/* Reuse exact or splittable free block (important for Harmony DynamicMethod & collectible assembly churn). */
${T}SvArenaFreeBlock **prev = &sv_arena_free_list;
${T}for (SvArenaFreeBlock *blk = sv_arena_free_list; blk; prev = &blk->next, blk = blk->next) {
${T}${T}if (blk->size == alloc_sz || (blk->size >= alloc_sz + 32u && blk->size <= alloc_sz + 8192u)) {
${T}${T}${T}guint8 *rx = blk->rx_ptr;
${T}${T}${T}if (blk->size > alloc_sz) {
${T}${T}${T}${T}blk->rx_ptr += alloc_sz;
${T}${T}${T}${T}blk->size -= alloc_sz;
${T}${T}${T}} else {
${T}${T}${T}${T}*prev = blk->next;
${T}${T}${T}${T}g_free (blk);
${T}${T}${T}}
${T}${T}${T}sv_jit_arena_chunks++;
${T}${T}${T}mono_os_mutex_unlock (&sv_arena_mutex);
${T}${T}${T}memset (mono_codeman_to_rw (rx), 0, alloc_sz);
${T}${T}${T}return rx;
${T}${T}}
${T}}

${T}gsize pos = (sv_jit_arena_pos + 15u) & ~(gsize)15u;
${T}if (pos + alloc_sz > sv_jit_arena_size) {
${T}${T}prev = &sv_arena_free_list;
${T}${T}for (SvArenaFreeBlock *blk = sv_arena_free_list; blk; prev = &blk->next, blk = blk->next) {
${T}${T}${T}if (blk->size >= alloc_sz) {
${T}${T}${T}${T}guint8 *rx = blk->rx_ptr;
${T}${T}${T}${T}if (blk->size > alloc_sz) {
${T}${T}${T}${T}${T}blk->rx_ptr += alloc_sz;
${T}${T}${T}${T}${T}blk->size -= alloc_sz;
${T}${T}${T}${T}} else {
${T}${T}${T}${T}${T}*prev = blk->next;
${T}${T}${T}${T}${T}g_free (blk);
${T}${T}${T}${T}}
${T}${T}${T}${T}sv_jit_arena_chunks++;
${T}${T}${T}${T}mono_os_mutex_unlock (&sv_arena_mutex);
${T}${T}${T}${T}memset (mono_codeman_to_rw (rx), 0, alloc_sz);
${T}${T}${T}${T}return rx;
${T}${T}${T}}
${T}${T}}
${T}${T}mono_os_mutex_unlock (&sv_arena_mutex);
${T}${T}fprintf (stderr, "[SVMono] ERROR: JIT arena exhausted (req=%u, pos=%llu/%llu MB, chunks=%llu)\n",
${T}${T}         alloc_sz, (unsigned long long)(sv_jit_arena_pos >> 20),
${T}${T}         (unsigned long long)(sv_jit_arena_size >> 20), (unsigned long long)sv_jit_arena_chunks);
${T}${T}return NULL;
${T}}
${T}guint8 *rx = sv_jit_rx_base + pos;
${T}gsize need_zero = (pos < sv_jit_arena_hwm) ? MIN ((gsize)alloc_sz, sv_jit_arena_hwm - pos) : 0;
${T}sv_jit_arena_pos = pos + alloc_sz;
${T}if (sv_jit_arena_pos > sv_jit_arena_hwm)
${T}${T}sv_jit_arena_hwm = sv_jit_arena_pos;
${T}sv_jit_arena_chunks++;
${T}mono_os_mutex_unlock (&sv_arena_mutex);
${T}if (need_zero > 0)
${T}${T}memset (mono_codeman_to_rw (rx), 0, need_zero);
${T}return rx;
}

static void
sv_arena_free (void *rx_ptr, guint32 size)
{
${T}if (!rx_ptr || !sv_jit_rx_base)
${T}${T}return;
${T}uintptr_t addr = (uintptr_t)rx_ptr;
${T}uintptr_t base = (uintptr_t)sv_jit_rx_base;
${T}if (addr < base || addr >= base + sv_jit_arena_size)
${T}${T}return;
${T}guint32 alloc_sz = (size + 15u) & ~15u;
${T}if (alloc_sz < 16u)
${T}${T}alloc_sz = 16u;
${T}if (!sv_arena_mutex_inited) {
${T}${T}mono_os_mutex_init_recursive (&sv_arena_mutex);
${T}${T}sv_arena_mutex_inited = TRUE;
${T}}
${T}mono_os_mutex_lock (&sv_arena_mutex);
${T}/* Insert sorted by address and coalesce adjacent blocks so freed Harmony chunks stay contiguous. */
${T}SvArenaFreeBlock **pp = &sv_arena_free_list;
${T}SvArenaFreeBlock *prev_blk = NULL;
${T}while (*pp && (*pp)->rx_ptr < (guint8 *)rx_ptr) {
${T}${T}prev_blk = *pp;
${T}${T}pp = &(*pp)->next;
${T}}
${T}SvArenaFreeBlock *node = NULL;
${T}if (prev_blk && prev_blk->rx_ptr + prev_blk->size == (guint8 *)rx_ptr) {
${T}${T}prev_blk->size += alloc_sz;
${T}${T}node = prev_blk;
${T}} else {
${T}${T}node = (SvArenaFreeBlock *)g_malloc (sizeof (SvArenaFreeBlock));
${T}${T}if (!node) {
${T}${T}${T}mono_os_mutex_unlock (&sv_arena_mutex);
${T}${T}${T}return;
${T}${T}}
${T}${T}node->rx_ptr = (guint8 *)rx_ptr;
${T}${T}node->size = alloc_sz;
${T}${T}node->next = *pp;
${T}${T}*pp = node;
${T}}
${T}if (node->next && node->rx_ptr + node->size == node->next->rx_ptr) {
${T}${T}SvArenaFreeBlock *nxt = node->next;
${T}${T}node->size += nxt->size;
${T}${T}node->next = nxt->next;
${T}${T}g_free (nxt);
${T}}
${T}/* If the coalesced block reaches the bump tail, pull sv_jit_arena_pos back immediately. */
${T}if (!node->next && node->rx_ptr + node->size == sv_jit_rx_base + sv_jit_arena_pos) {
${T}${T}sv_jit_arena_pos = (gsize)(node->rx_ptr - sv_jit_rx_base);
${T}${T}SvArenaFreeBlock **rm = &sv_arena_free_list;
${T}${T}while (*rm && *rm != node)
${T}${T}${T}rm = &(*rm)->next;
${T}${T}if (*rm == node)
${T}${T}${T}*rm = NULL;
${T}${T}g_free (node);
${T}}
${T}if (sv_jit_arena_chunks > 0)
${T}${T}sv_jit_arena_chunks--;
${T}mono_os_mutex_unlock (&sv_arena_mutex);
}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "${T}${T}mono_codeman_enable_write ();`n${T}${T}memset (ptr, 0, size);`n${T}${T}mono_codeman_disable_write ();",
        "${T}${T}mono_codeman_enable_write ();`n${T}${T}memset (mono_codeman_to_rw (ptr), 0, size);`n${T}${T}mono_codeman_disable_write ();"
    ),
    @(
        "${T}mono_codeman_set_code_no_exec (no_exec);`n}",
        @"
${T}mono_codeman_set_code_no_exec (no_exec);
${T}if (!sv_arena_mutex_inited) {
${T}${T}mono_os_mutex_init_recursive (&sv_arena_mutex);
${T}${T}sv_arena_mutex_inited = TRUE;
${T}}
#if defined(__APPLE__) && defined(__aarch64__)
${T}if (!no_exec && !sv_jit_rx_base) {
${T}${T}const char *dm_env = getenv ("SVMONO_TEST_DUALMAP_JIT");
${T}${T}if (dm_env && dm_env [0] == '1') {
${T}${T}${T}gsize arena_sz = 64u * 1024u * 1024u;
${T}${T}${T}vm_address_t rx_a = 0, rw_a = 0;
${T}${T}${T}vm_prot_t cur_p = 0, max_p = 0;
${T}${T}${T}kern_return_t kr = vm_allocate (mach_task_self (), &rx_a, (vm_size_t)arena_sz, VM_FLAGS_ANYWHERE);
${T}${T}${T}if (kr == KERN_SUCCESS)
${T}${T}${T}${T}kr = vm_remap (mach_task_self (), &rw_a, (vm_size_t)arena_sz, 0, VM_FLAGS_ANYWHERE,
${T}${T}${T}${T}               mach_task_self (), rx_a, FALSE, &cur_p, &max_p, VM_INHERIT_NONE);
${T}${T}${T}if (kr == KERN_SUCCESS)
${T}${T}${T}${T}kr = vm_protect (mach_task_self (), rw_a, (vm_size_t)arena_sz, FALSE, VM_PROT_READ | VM_PROT_WRITE);
${T}${T}${T}if (kr == KERN_SUCCESS)
${T}${T}${T}${T}kr = vm_protect (mach_task_self (), rx_a, (vm_size_t)arena_sz, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
${T}${T}${T}if (kr == KERN_SUCCESS)
${T}${T}${T}${T}kr = vm_protect (mach_task_self (), rx_a, (vm_size_t)arena_sz, TRUE, VM_PROT_READ | VM_PROT_EXECUTE);
${T}${T}${T}if (kr == KERN_SUCCESS) {
${T}${T}${T}${T}mono_sv_set_jit_arena ((void *)rx_a, (void *)rw_a, arena_sz);
${T}${T}${T}${T}fprintf (stderr, "[SVMono] Strict Dual-Mapped RX/RW JIT arena active (rx=%p rw=%p size=%llu MB)\n",
${T}${T}${T}${T}         (void *)rx_a, (void *)rw_a, (unsigned long long)(arena_sz >> 20));
${T}${T}${T}} else {
${T}${T}${T}${T}fprintf (stderr, "[SVMono] FATAL: SVMONO_TEST_DUALMAP_JIT setup failed (kr=%d)\n", (int)kr);
${T}${T}${T}${T}abort ();
${T}${T}${T}}
${T}${T}}
${T}}
#endif
}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "#ifdef FORCE_MALLOC`n${T}return CODE_FLAG_MALLOC;`n#else`n${T}return cman->dynamic ? CODE_FLAG_MALLOC : CODE_FLAG_MMAP;`n#endif",
        @"
${T}if (sv_jit_rx_base && !cman->no_exec)
${T}${T}return CODE_FLAG_MMAP;
#ifdef FORCE_MALLOC
${T}return CODE_FLAG_MALLOC;
#else
${T}return cman->dynamic ? CODE_FLAG_MALLOC : CODE_FLAG_MMAP;
#endif
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "${T}${T}if (flags == CODE_FLAG_MMAP) {`n${T}${T}${T}codechunk_vfree (dead->data, dead->size);`n${T}${T}${T}/* valgrind_unregister(dead->data); */`n${T}${T}} else if (flags == CODE_FLAG_MALLOC) {`n${T}${T}${T}mono_codeman_free (dead->data);`n${T}${T}}",
        @"
${T}${T}if (sv_jit_rx_base && !cman->no_exec) {
${T}${T}${T}sv_arena_free (dead->data, dead->size);
${T}${T}} else if (flags == CODE_FLAG_MMAP) {
${T}${T}${T}codechunk_vfree (dead->data, dead->size);
${T}${T}${T}/* valgrind_unregister(dead->data); */
${T}${T}} else if (flags == CODE_FLAG_MALLOC) {
${T}${T}${T}mono_codeman_free (dead->data);
${T}${T}}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "${T}for (chunk = cman->current; chunk; chunk = chunk->next)`n${T}${T}memset (chunk->data, fill_value, chunk->size);`n${T}for (chunk = cman->full; chunk; chunk = chunk->next)`n${T}${T}memset (chunk->data, fill_value, chunk->size);",
        "${T}for (chunk = cman->current; chunk; chunk = chunk->next)`n${T}${T}memset (mono_codeman_to_rw (chunk->data), fill_value, chunk->size);`n${T}for (chunk = cman->full; chunk; chunk = chunk->next)`n${T}${T}memset (mono_codeman_to_rw (chunk->data), fill_value, chunk->size);"
    ),
    @(
        "${T}if (dynamic) {`n${T}${T}chunk_size = size;`n${T}} else {`n${T}${T}const int minsize = MAX (pagesize * MIN_PAGES, valloc_granule);`n${T}${T}if (size < minsize)`n${T}${T}${T}chunk_size = minsize;`n${T}${T}else {`n${T}${T}${T}/* Allocate MIN_ALIGN-1 more than we need so we can still */`n${T}${T}${T}/* guarantee MIN_ALIGN alignment for individual allocs${T}  */`n${T}${T}${T}/* from mono_code_manager_reserve_align.${T}${T}  */`n${T}${T}${T}size += MIN_ALIGN - 1;`n${T}${T}${T}size &= ~(MIN_ALIGN - 1);`n${T}${T}${T}chunk_size = size;`n${T}${T}${T}chunk_size += valloc_granule - 1;`n${T}${T}${T}chunk_size &= ~ (valloc_granule - 1);`n${T}${T}}`n${T}}",
        @"
${T}if (sv_jit_rx_base && !no_exec) {
${T}${T}if (dynamic) {
${T}${T}${T}chunk_size = size;
${T}${T}} else {
${T}${T}${T}/* Progressive sizing inside contiguous dual-mapped arena:
${T}${T}${T} * Harmony DMDs create thousands of collectible AssemblyBuilders (each with its own
${T}${T}${T} * non-dynamic MonoCodeManager holding 1-2 small ~400 B methods). Using 2 KB for the
${T}${T}${T} * first chunk eliminates 256 KB/patch bloat (128x savings), while large assemblies and
${T}${T}${T} * the global code manager ramp smoothly up to 16 KB -> 64 KB. */
${T}${T}${T}const int minsize = cman->full ? 65536 : (cman->current ? 16384 : 2048);
${T}${T}${T}size = (size + MIN_ALIGN - 1) & ~(MIN_ALIGN - 1);
${T}${T}${T}chunk_size = (size < minsize) ? minsize : ((size + 15) & ~15);
${T}${T}}
${T}} else if (dynamic) {
${T}${T}chunk_size = size;
${T}} else {
${T}${T}const int minsize = MAX (pagesize * MIN_PAGES, valloc_granule);
${T}${T}if (size < minsize)
${T}${T}${T}chunk_size = minsize;
${T}${T}else {
${T}${T}${T}/* Allocate MIN_ALIGN-1 more than we need so we can still */
${T}${T}${T}/* guarantee MIN_ALIGN alignment for individual allocs${T}  */
${T}${T}${T}/* from mono_code_manager_reserve_align.${T}${T}  */
${T}${T}${T}size += MIN_ALIGN - 1;
${T}${T}${T}size &= ~(MIN_ALIGN - 1);
${T}${T}${T}chunk_size = size;
${T}${T}${T}chunk_size += valloc_granule - 1;
${T}${T}${T}chunk_size &= ~ (valloc_granule - 1);
${T}${T}}
${T}}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "${T}if (chunk_size - size < bsize) {`n${T}${T}chunk_size = size + bsize;`n${T}${T}if (!dynamic) {`n${T}${T}${T}chunk_size += valloc_granule - 1;`n${T}${T}${T}chunk_size &= ~ (valloc_granule - 1);`n${T}${T}}`n${T}}",
        @"
${T}if (chunk_size - size < bsize) {
${T}${T}chunk_size = size + bsize;
${T}${T}if (sv_jit_rx_base && !no_exec) {
${T}${T}${T}chunk_size = (chunk_size + 15) & ~15;
${T}${T}} else if (!dynamic) {
${T}${T}${T}chunk_size += valloc_granule - 1;
${T}${T}${T}chunk_size &= ~ (valloc_granule - 1);
${T}${T}}
${T}}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "${T}if (flags == CODE_FLAG_MALLOC) {`n${T}${T}ptr = mono_codeman_malloc (chunk_size + MIN_ALIGN - 1);`n${T}${T}if (!ptr)`n${T}${T}${T}return NULL;`n${T}} else {`n${T}${T}/* Try to allocate code chunks next to each other to help the VM */`n${T}${T}ptr = NULL;`n${T}${T}if (last)`n${T}${T}${T}ptr = codechunk_valloc ((guint8*)last->data + last->size, chunk_size, no_exec);`n${T}${T}if (!ptr)`n${T}${T}${T}ptr = codechunk_valloc (NULL, chunk_size, no_exec);`n${T}${T}if (!ptr)`n${T}${T}${T}return NULL;`n${T}}",
        @"
${T}if (sv_jit_rx_base && !no_exec) {
${T}${T}ptr = sv_arena_alloc ((guint32)chunk_size);
${T}${T}if (!ptr)
${T}${T}${T}return NULL;
${T}} else if (flags == CODE_FLAG_MALLOC) {
${T}${T}ptr = mono_codeman_malloc (chunk_size + MIN_ALIGN - 1);
${T}${T}if (!ptr)
${T}${T}${T}return NULL;
${T}} else {
${T}${T}/* Try to allocate code chunks next to each other to help the VM */
${T}${T}ptr = NULL;
${T}${T}if (last)
${T}${T}${T}ptr = codechunk_valloc ((guint8*)last->data + last->size, chunk_size, no_exec);
${T}${T}if (!ptr)
${T}${T}${T}ptr = codechunk_valloc (NULL, chunk_size, no_exec);
${T}${T}if (!ptr)
${T}${T}${T}return NULL;
${T}}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "${T}if (!chunk) {`n${T}${T}if (flags == CODE_FLAG_MALLOC)`n${T}${T}${T}mono_codeman_free (ptr);`n${T}${T}else`n${T}${T}${T}mono_vfree (ptr, chunk_size, MONO_MEM_ACCOUNT_CODE);`n${T}${T}return NULL;`n${T}}",
        @"
${T}if (!chunk) {
${T}${T}if (sv_jit_rx_base && !no_exec)
${T}${T}${T}sv_arena_free (ptr, (guint32)chunk_size);
${T}${T}else if (flags == CODE_FLAG_MALLOC)
${T}${T}${T}mono_codeman_free (ptr);
${T}${T}else
${T}${T}${T}mono_vfree (ptr, chunk_size, MONO_MEM_ACCOUNT_CODE);
${T}${T}return NULL;
${T}}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "void`nmono_codeman_enable_write (void)`n{`n${T}if (codeman_no_exec)`n${T}${T}return;",
        "void`nmono_codeman_enable_write (void)`n{`n${T}if (codeman_no_exec || mono_codeman_is_dual_mapped ())`n${T}${T}return;"
    ),
    @(
        "void`nmono_codeman_disable_write (void)`n{`n${T}if (codeman_no_exec)`n${T}${T}return;",
        "void`nmono_codeman_disable_write (void)`n{`n${T}if (codeman_no_exec || mono_codeman_is_dual_mapped ())`n${T}${T}return;"
    )
)

Edit-Source "src/mono/mono/mini/mini.c" @(
    # SVMono: replace recursive df_visit and compute_reachable with iterative heap-backed DFS.
    # Large mod methods (e.g. StardewDruid OnMapLoad / big switch/state-machine methods) can
    # create 15,000-45,000+ chained basic blocks; recursive df_visit (~48-64 B/frame on ARM64)
    # silently overflows Apple iOS's 1 MB UIKit main-thread stack during JIT compilation.
    @(
        @"
static void
df_visit (MonoBasicBlock *start, int *dfn, MonoBasicBlock **array)
{
${T}int i;

${T}array [*dfn] = start;
${T}/* g_print ("visit %d at %p (BB%ld)\n", *dfn, start->cil_code, start->block_num); */
${T}for (i = 0; i < start->out_count; ++i) {
${T}${T}if (start->out_bb [i]->dfn)
${T}${T}${T}continue;
${T}${T}(*dfn)++;
${T}${T}start->out_bb [i]->dfn = *dfn;
${T}${T}start->out_bb [i]->df_parent = start;
${T}${T}array [*dfn] = start->out_bb [i];
${T}${T}df_visit (start->out_bb [i], dfn, array);
${T}}
}
"@.Replace("`r`n", "`n").TrimEnd("`n"),
        @"
typedef struct {
${T}MonoBasicBlock *bb;
${T}int next_out;
} SvDfFrame;

static void
df_visit (MonoBasicBlock *start, int *dfn, MonoBasicBlock **array)
{
${T}SvDfFrame inline_stack [64];
${T}SvDfFrame *stack = inline_stack;
${T}int cap = 64;
${T}int top = 0;

${T}array [*dfn] = start;
${T}stack [top].bb = start;
${T}stack [top].next_out = 0;
${T}top++;

${T}while (top > 0) {
${T}${T}SvDfFrame *frame = &stack [top - 1];
${T}${T}MonoBasicBlock *cur = frame->bb;
${T}${T}if (frame->next_out >= cur->out_count) {
${T}${T}${T}top--;
${T}${T}${T}continue;
${T}${T}}
${T}${T}MonoBasicBlock *child = cur->out_bb [frame->next_out++];
${T}${T}if (child->dfn)
${T}${T}${T}continue;
${T}${T}(*dfn)++;
${T}${T}child->dfn = *dfn;
${T}${T}child->df_parent = cur;
${T}${T}array [*dfn] = child;
${T}${T}if (top >= cap) {
${T}${T}${T}int new_cap = cap * 2;
${T}${T}${T}if (stack == inline_stack) {
${T}${T}${T}${T}stack = (SvDfFrame *)g_malloc (sizeof (SvDfFrame) * (size_t)new_cap);
${T}${T}${T}${T}for (int k = 0; k < top; ++k)
${T}${T}${T}${T}${T}stack [k] = inline_stack [k];
${T}${T}${T}} else {
${T}${T}${T}${T}stack = (SvDfFrame *)g_realloc (stack, sizeof (SvDfFrame) * (size_t)new_cap);
${T}${T}${T}}
${T}${T}${T}cap = new_cap;
${T}${T}}
${T}${T}stack [top].bb = child;
${T}${T}stack [top].next_out = 0;
${T}${T}top++;
${T}}

${T}if (stack != inline_stack)
${T}${T}g_free (stack);
}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        @"
static void
compute_reachable (MonoBasicBlock *bb)
{
${T}int i;

${T}if (!(bb->flags & BB_VISITED)) {
${T}${T}bb->flags |= BB_VISITED;
${T}${T}for (i = 0; i < bb->out_count; ++i)
${T}${T}${T}compute_reachable (bb->out_bb [i]);
${T}}
}
"@.Replace("`r`n", "`n").TrimEnd("`n"),
        @"
static void
compute_reachable (MonoBasicBlock *bb)
{
${T}if (bb->flags & BB_VISITED)
${T}${T}return;

${T}MonoBasicBlock *inline_stack [64];
${T}MonoBasicBlock **stack = inline_stack;
${T}int cap = 64;
${T}int top = 0;

${T}bb->flags |= BB_VISITED;
${T}stack [top++] = bb;

${T}while (top > 0) {
${T}${T}MonoBasicBlock *cur = stack [--top];
${T}${T}for (int i = 0; i < cur->out_count; ++i) {
${T}${T}${T}MonoBasicBlock *child = cur->out_bb [i];
${T}${T}${T}if (!(child->flags & BB_VISITED)) {
${T}${T}${T}${T}child->flags |= BB_VISITED;
${T}${T}${T}${T}if (top >= cap) {
${T}${T}${T}${T}${T}int new_cap = cap * 2;
${T}${T}${T}${T}${T}if (stack == inline_stack) {
${T}${T}${T}${T}${T}${T}stack = (MonoBasicBlock **)g_malloc (sizeof (MonoBasicBlock *) * (size_t)new_cap);
${T}${T}${T}${T}${T}${T}for (int k = 0; k < top; ++k)
${T}${T}${T}${T}${T}${T}${T}stack [k] = inline_stack [k];
${T}${T}${T}${T}${T}} else {
${T}${T}${T}${T}${T}${T}stack = (MonoBasicBlock **)g_realloc (stack, sizeof (MonoBasicBlock *) * (size_t)new_cap);
${T}${T}${T}${T}${T}}
${T}${T}${T}${T}${T}cap = new_cap;
${T}${T}${T}${T}}
${T}${T}${T}${T}stack [top++] = child;
${T}${T}${T}}
${T}${T}}
${T}}

${T}if (stack != inline_stack)
${T}${T}g_free (stack);
}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "${T}${T}${T}for (i = 0; i < patch_info->data.table->table_size; i++) {`n${T}${T}${T}${T}/* Might be NULL if the switch is eliminated */`n${T}${T}${T}${T}if (patch_info->data.table->table [i]) {`n${T}${T}${T}${T}${T}g_assert (patch_info->data.table->table [i]->native_offset);`n${T}${T}${T}${T}${T}table [i] = GINT_TO_POINTER (patch_info->data.table->table [i]->native_offset);`n${T}${T}${T}${T}} else {`n${T}${T}${T}${T}${T}table [i] = NULL;`n${T}${T}${T}${T}}`n${T}${T}${T}}",
        @"
${T}${T}${T}gpointer *table_rw = (gpointer *)mono_codeman_to_rw (table);
${T}${T}${T}for (i = 0; i < patch_info->data.table->table_size; i++) {
${T}${T}${T}${T}/* Might be NULL if the switch is eliminated */
${T}${T}${T}${T}if (patch_info->data.table->table [i]) {
${T}${T}${T}${T}${T}g_assert (patch_info->data.table->table [i]->native_offset);
${T}${T}${T}${T}${T}table_rw [i] = GINT_TO_POINTER (patch_info->data.table->table [i]->native_offset);
${T}${T}${T}${T}} else {
${T}${T}${T}${T}${T}table_rw [i] = NULL;
${T}${T}${T}${T}}
${T}${T}${T}}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "${T}if (cfg->thunk_area) {`n${T}${T}cfg->thunks_offset = cfg->code_size + unwindlen;`n${T}${T}cfg->thunks = code + cfg->thunks_offset;`n${T}${T}memset (cfg->thunks, 0, cfg->thunk_area);`n${T}}`n`n${T}g_assert (code);`n${T}memcpy (code, cfg->native_code, cfg->code_len);",
        @"
${T}if (cfg->thunk_area) {
${T}${T}cfg->thunks_offset = cfg->code_size + unwindlen;
${T}${T}cfg->thunks = code + cfg->thunks_offset;
${T}${T}memset (mono_codeman_to_rw (cfg->thunks), 0, cfg->thunk_area);
${T}}

${T}g_assert (code);
${T}memcpy (mono_codeman_to_rw (code), cfg->native_code, cfg->code_len);
"@.Replace("`r`n", "`n").TrimEnd("`n")
    )
)

Edit-Source "src/mono/mono/mini/mini-runtime.c" @(
    ,@(
        "${T}${T}mono_codeman_enable_write ();`n${T}${T}for (i = 0; i < patch_info->data.table->table_size; i++) {`n${T}${T}${T}jump_table [i] = code + GPOINTER_TO_INT (patch_info->data.table->table [i]);`n${T}${T}}`n${T}${T}mono_codeman_disable_write ();",
        @"
${T}${T}gpointer *jump_table_rw = (gpointer *)mono_codeman_to_rw (jump_table);
${T}${T}mono_codeman_enable_write ();
${T}${T}for (i = 0; i < patch_info->data.table->table_size; i++) {
${T}${T}${T}jump_table_rw [i] = code + GPOINTER_TO_INT (patch_info->data.table->table [i]);
${T}${T}}
${T}${T}mono_codeman_disable_write ();
"@.Replace("`r`n", "`n").TrimEnd("`n")
    )
)

Edit-Source "src/mono/mono/mini/mini-arm64.c" @(
    @(
        @"
static gpointer
get_delegate_invoke_impl (gboolean has_target, gboolean param_count, guint32 *code_size)
{
${T}guint8 *code, *start;

${T}MINI_BEGIN_CODEGEN ();

${T}if (has_target) {
${T}${T}int size = 16;
${T}${T}start = code = mono_global_codeman_reserve (size);

${T}${T}/* Replace the this argument with the target */
${T}${T}arm_dmb (code, ARM_DMB_ISHLD);
${T}${T}arm_ldrx (code, ARMREG_IP0, ARMREG_R0, MONO_STRUCT_OFFSET (MonoDelegate, method_ptr));
${T}${T}arm_ldrx (code, ARMREG_R0, ARMREG_R0, MONO_STRUCT_OFFSET (MonoDelegate, target));
${T}${T}code = mono_arm_emit_brx (code, ARMREG_IP0);

${T}${T}g_assert ((code - start) <= size);
${T}} else {
${T}${T}int size, i;

${T}${T}size = 8 + param_count * 4;
${T}${T}start = code = mono_global_codeman_reserve (size);

${T}${T}arm_ldrx (code, ARMREG_IP0, ARMREG_R0, MONO_STRUCT_OFFSET (MonoDelegate, method_ptr));
${T}${T}/* slide down the arguments */
${T}${T}for (i = 0; i < param_count; ++i)
${T}${T}${T}arm_movx (code, i, i + 1);
${T}${T}code = mono_arm_emit_brx (code, ARMREG_IP0);

${T}${T}g_assert ((code - start) <= size);
${T}}
${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start), MONO_PROFILER_CODE_BUFFER_DELEGATE_INVOKE, NULL);

${T}if (code_size)
${T}${T}*code_size = GPTRDIFF_TO_UINT32 (code - start);

${T}return MINI_ADDR_TO_FTNPTR (start);
}
"@.Replace("`r`n", "`n").TrimEnd("`n"),
        @"
static gpointer
get_delegate_invoke_impl (gboolean has_target, gboolean param_count, guint32 *code_size)
{
${T}guint8 *code, *start, *start_rw;

${T}MINI_BEGIN_CODEGEN ();

${T}if (has_target) {
${T}${T}int size = 16;
${T}${T}start = mono_global_codeman_reserve (size);
${T}${T}start_rw = code = (guint8 *)mono_codeman_to_rw (start);

${T}${T}/* Replace the this argument with the target */
${T}${T}arm_dmb (code, ARM_DMB_ISHLD);
${T}${T}arm_ldrx (code, ARMREG_IP0, ARMREG_R0, MONO_STRUCT_OFFSET (MonoDelegate, method_ptr));
${T}${T}arm_ldrx (code, ARMREG_R0, ARMREG_R0, MONO_STRUCT_OFFSET (MonoDelegate, target));
${T}${T}code = mono_arm_emit_brx (code, ARMREG_IP0);

${T}${T}g_assert ((code - start_rw) <= size);
${T}} else {
${T}${T}int size, i;

${T}${T}size = 8 + param_count * 4;
${T}${T}start = mono_global_codeman_reserve (size);
${T}${T}start_rw = code = (guint8 *)mono_codeman_to_rw (start);

${T}${T}arm_ldrx (code, ARMREG_IP0, ARMREG_R0, MONO_STRUCT_OFFSET (MonoDelegate, method_ptr));
${T}${T}/* slide down the arguments */
${T}${T}for (i = 0; i < param_count; ++i)
${T}${T}${T}arm_movx (code, i, i + 1);
${T}${T}code = mono_arm_emit_brx (code, ARMREG_IP0);

${T}${T}g_assert ((code - start_rw) <= size);
${T}}
${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start_rw), MONO_PROFILER_CODE_BUFFER_DELEGATE_INVOKE, NULL);

${T}if (code_size)
${T}${T}*code_size = GPTRDIFF_TO_UINT32 (code - start_rw);

${T}return MINI_ADDR_TO_FTNPTR (start);
}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        @"
${T}MINI_BEGIN_CODEGEN ();

${T}start = code = mono_global_codeman_reserve (size);

${T}unwind_ops = mono_arch_get_cie_program ();

${T}/* Replace the this argument with the target */
${T}arm_ldrx (code, ARMREG_R0, ARMREG_R0, MONO_STRUCT_OFFSET (MonoDelegate, target));

${T}if (load_imt_reg)
${T}${T}// FIXME:
${T}${T}g_assert_not_reached ();

${T}/* Load this->vtable [offset] */
${T}arm_ldrx (code, ARMREG_IP0, ARMREG_R0, MONO_STRUCT_OFFSET (MonoObject, vtable));
${T}arm_ldrx (code, ARMREG_IP0, ARMREG_IP0, offset);

${T}code = mono_arm_emit_brx (code, ARMREG_IP0);

${T}g_assert ((code - start) <= size);

${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start), MONO_PROFILER_CODE_BUFFER_DELEGATE_INVOKE, NULL);

${T}tramp_name = mono_get_delegate_virtual_invoke_impl_name (load_imt_reg, offset);
${T}*info = mono_tramp_info_create (tramp_name, start, GPTRDIFF_TO_UINT32 (code - start), NULL, unwind_ops);
"@.Replace("`r`n", "`n").TrimEnd("`n"),
        @"
${T}MINI_BEGIN_CODEGEN ();

${T}start = mono_global_codeman_reserve (size);
${T}guint8 *start_rw = code = (guint8 *)mono_codeman_to_rw (start);

${T}unwind_ops = mono_arch_get_cie_program ();

${T}/* Replace the this argument with the target */
${T}arm_ldrx (code, ARMREG_R0, ARMREG_R0, MONO_STRUCT_OFFSET (MonoDelegate, target));

${T}if (load_imt_reg)
${T}${T}// FIXME:
${T}${T}g_assert_not_reached ();

${T}/* Load this->vtable [offset] */
${T}arm_ldrx (code, ARMREG_IP0, ARMREG_R0, MONO_STRUCT_OFFSET (MonoObject, vtable));
${T}arm_ldrx (code, ARMREG_IP0, ARMREG_IP0, offset);

${T}code = mono_arm_emit_brx (code, ARMREG_IP0);

${T}g_assert ((code - start_rw) <= size);

${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start_rw), MONO_PROFILER_CODE_BUFFER_DELEGATE_INVOKE, NULL);

${T}tramp_name = mono_get_delegate_virtual_invoke_impl_name (load_imt_reg, offset);
${T}*info = mono_tramp_info_create (tramp_name, start, GPTRDIFF_TO_UINT32 (code - start_rw), NULL, unwind_ops);
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        @"
static guint8*
emit_thunk (guint8 *code, gconstpointer target)
{
${T}guint8 *p = code;

${T}arm_ldrx_lit (code, ARMREG_IP0, code + 8);
${T}arm_brx (code, ARMREG_IP0);
${T}*(guint64*)code = (guint64)target;
${T}code += sizeof (guint64);

${T}mono_arch_flush_icache (p, GPTRDIFF_TO_INT (code - p));
${T}return code;
}
"@.Replace("`r`n", "`n").TrimEnd("`n"),
        @"
static guint8*
emit_thunk (guint8 *code, gconstpointer target)
{
${T}guint8 *p = code;
${T}guint8 *w = (guint8 *)mono_codeman_to_rw (code);
${T}guint8 *w_start = w;

${T}arm_ldrx_lit (w, ARMREG_IP0, w + 8);
${T}arm_brx (w, ARMREG_IP0);
${T}*(guint64*)w = (guint64)target;
${T}w += sizeof (guint64);

${T}mono_arch_flush_icache (p, GPTRDIFF_TO_INT (w - w_start));
${T}return p + (w - w_start);
}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        @"
static void
arm_patch_full (MonoCompile *cfg, guint8 *code, guint8 *target, int relocation)
{
${T}switch (relocation) {
${T}case MONO_R_ARM64_B:
${T}${T}target = MINI_FTNPTR_TO_ADDR (target);
${T}${T}if (arm_is_bl_disp (code, target)) {
${T}${T}${T}arm_b (code, target);
${T}${T}} else {
${T}${T}${T}gpointer thunk;

${T}${T}${T}thunk = create_thunk (cfg, code, target, relocation);
${T}${T}${T}g_assert (arm_is_bl_disp (code, thunk));
${T}${T}${T}arm_b (code, thunk);
${T}${T}}
${T}${T}break;
${T}case MONO_R_ARM64_BCC: {
${T}${T}int cond;

${T}${T}cond = arm_get_bcc_cond (code);
${T}${T}arm_bcc (code, cond, target);
${T}${T}break;
${T}}
${T}case MONO_R_ARM64_CBZ:
${T}${T}arm_set_cbz_target (code, target);
${T}${T}break;
${T}case MONO_R_ARM64_IMM: {
${T}${T}guint64 imm = (guint64)target;
${T}${T}int dreg;

${T}${T}/* emit_imm64_template () */
${T}${T}dreg = arm_get_movzx_rd (code);
${T}${T}arm_movzx (code, dreg, imm & 0xffff, 0);
${T}${T}arm_movkx (code, dreg, (imm >> 16) & 0xffff, 16);
${T}${T}arm_movkx (code, dreg, (imm >> 32) & 0xffff, 32);
${T}${T}arm_movkx (code, dreg, (imm >> 48) & 0xffff, 48);
${T}${T}break;
${T}}
${T}case MONO_R_ARM64_BL:
${T}${T}target = MINI_FTNPTR_TO_ADDR (target);
${T}${T}if (arm_is_bl_disp (code, target)) {
${T}${T}${T}arm_bl (code, target);
${T}${T}} else {
${T}${T}${T}gpointer thunk;

${T}${T}${T}thunk = create_thunk (cfg, code, target, relocation);
${T}${T}${T}g_assert (arm_is_bl_disp (code, thunk));
${T}${T}${T}arm_bl (code, thunk);
${T}${T}}
${T}${T}break;
${T}default:
${T}${T}g_assert_not_reached ();
${T}}
}
"@.Replace("`r`n", "`n").TrimEnd("`n"),
        @"
static void
arm_patch_full (MonoCompile *cfg, guint8 *code, guint8 *target, int relocation)
{
${T}guint8 *rx_code = (guint8 *)mono_codeman_to_rx (code);
${T}guint8 *rw_code = (guint8 *)mono_codeman_to_rw (code);
${T}guint8 *w = rw_code;

${T}switch (relocation) {
${T}case MONO_R_ARM64_B: {
${T}${T}guint8 *rx_target = MINI_FTNPTR_TO_ADDR ((guint8 *)mono_codeman_to_rx (target));
${T}${T}if (arm_is_bl_disp (rx_code, rx_target)) {
${T}${T}${T}arm_b (w, rw_code + (rx_target - rx_code));
${T}${T}} else {
${T}${T}${T}guint8 *thunk;

${T}${T}${T}thunk = (guint8 *)create_thunk (cfg, rx_code, rx_target, relocation);
${T}${T}${T}g_assert (arm_is_bl_disp (rx_code, thunk));
${T}${T}${T}arm_b (w, rw_code + (thunk - rx_code));
${T}${T}}
${T}${T}break;
${T}}
${T}case MONO_R_ARM64_BCC: {
${T}${T}guint8 *rx_target = (guint8 *)mono_codeman_to_rx (target);
${T}${T}int cond;

${T}${T}cond = arm_get_bcc_cond (rw_code);
${T}${T}arm_bcc (w, cond, rw_code + (rx_target - rx_code));
${T}${T}break;
${T}}
${T}case MONO_R_ARM64_CBZ: {
${T}${T}guint8 *rx_target = (guint8 *)mono_codeman_to_rx (target);
${T}${T}arm_set_cbz_target (rw_code, rw_code + (rx_target - rx_code));
${T}${T}break;
${T}}
${T}case MONO_R_ARM64_IMM: {
${T}${T}guint64 imm = (guint64)target;
${T}${T}int dreg;

${T}${T}/* emit_imm64_template () */
${T}${T}dreg = arm_get_movzx_rd (w);
${T}${T}arm_movzx (w, dreg, imm & 0xffff, 0);
${T}${T}arm_movkx (w, dreg, (imm >> 16) & 0xffff, 16);
${T}${T}arm_movkx (w, dreg, (imm >> 32) & 0xffff, 32);
${T}${T}arm_movkx (w, dreg, (imm >> 48) & 0xffff, 48);
${T}${T}break;
${T}}
${T}case MONO_R_ARM64_BL: {
${T}${T}guint8 *rx_target = MINI_FTNPTR_TO_ADDR ((guint8 *)mono_codeman_to_rx (target));
${T}${T}if (arm_is_bl_disp (rx_code, rx_target)) {
${T}${T}${T}arm_bl (w, rw_code + (rx_target - rx_code));
${T}${T}} else {
${T}${T}${T}guint8 *thunk;

${T}${T}${T}thunk = (guint8 *)create_thunk (cfg, rx_code, rx_target, relocation);
${T}${T}${T}g_assert (arm_is_bl_disp (rx_code, thunk));
${T}${T}${T}arm_bl (w, rw_code + (thunk - rx_code));
${T}${T}}
${T}${T}break;
${T}}
${T}default:
${T}${T}g_assert_not_reached ();
${T}}
}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "#if __APPLE__`n${T}sys_icache_invalidate (code, size);`n#else",
        @"
#if __APPLE__
${T}guint8 *rx = (guint8 *)mono_codeman_to_rx (code);
${T}guint8 *rw = (guint8 *)mono_codeman_to_rw (rx);
${T}if (rw != rx)
${T}${T}sys_icache_invalidate (rw, size);
${T}sys_icache_invalidate (rx, size);
#else
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        "${T}if (fail_tramp) {`n${T}${T}buf = (guint8 *)mini_alloc_generic_virtual_trampoline (vtable, buf_len);`n${T}} else {`n${T}${T}MonoMemoryManager *mem_manager = m_class_get_mem_manager (vtable->klass);`n${T}${T}buf = mono_mem_manager_code_reserve (mem_manager, buf_len);`n${T}}`n${T}code = buf;",
        "${T}if (fail_tramp) {`n${T}${T}buf = (guint8 *)mini_alloc_generic_virtual_trampoline (vtable, buf_len);`n${T}} else {`n${T}${T}MonoMemoryManager *mem_manager = m_class_get_mem_manager (vtable->klass);`n${T}${T}buf = mono_mem_manager_code_reserve (mem_manager, buf_len);`n${T}}`n${T}guint8 *buf_rw = (guint8 *)mono_codeman_to_rw (buf);`n${T}code = buf_rw;"
    ),
    @(
        "${T}g_assert ((code - buf) <= buf_len);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf), MONO_PROFILER_CODE_BUFFER_IMT_TRAMPOLINE, NULL);",
        "${T}g_assert ((code - buf_rw) <= buf_len);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf_rw), MONO_PROFILER_CODE_BUFFER_IMT_TRAMPOLINE, NULL);"
    ),
    @(
        "${T}${T}/* ip points to an ldrx */`n${T}${T}code += 4;`n${T}${T}mono_codeman_enable_write ();`n${T}${T}code = mono_arm_emit_blrx (code, ARMREG_IP0);`n${T}${T}mono_codeman_disable_write ();`n${T}${T}mono_arch_flush_icache (ip, GPTRDIFF_TO_INT (code - ip));",
        "${T}${T}/* ip points to an ldrx */`n${T}${T}guint8 *code_rw = (guint8 *)mono_codeman_to_rw (code) + 4;`n${T}${T}mono_codeman_enable_write ();`n${T}${T}code_rw = mono_arm_emit_blrx (code_rw, ARMREG_IP0);`n${T}${T}mono_codeman_disable_write ();`n${T}${T}mono_arch_flush_icache (ip, 8);"
    ),
    @(
        "${T}${T}/* ip points to an ldrx */`n${T}${T}code += 4;`n${T}${T}mono_codeman_enable_write ();`n${T}${T}arm_nop (code);`n${T}${T}mono_codeman_disable_write ();`n${T}${T}mono_arch_flush_icache (ip,GPTRDIFF_TO_INT ( code - ip));",
        "${T}${T}/* ip points to an ldrx */`n${T}${T}guint8 *code_rw = (guint8 *)mono_codeman_to_rw (code) + 4;`n${T}${T}mono_codeman_enable_write ();`n${T}${T}arm_nop (code_rw);`n${T}${T}mono_codeman_disable_write ();`n${T}${T}mono_arch_flush_icache (ip, 8);"
    )
)

Edit-Source "src/mono/mono/mini/tramp-arm64.c" @(
    @(
        "${T}MINI_BEGIN_CODEGEN ();`n${T}guint8 *patch_addr = jump_tramp + JUMP_TRAMP_PATCH_OFFSET;`n${T}*(gpointer*)patch_addr = addr;`n${T}MINI_END_CODEGEN (patch_addr, 8, -1, NULL);",
        "${T}MINI_BEGIN_CODEGEN ();`n${T}guint8 *patch_addr = jump_tramp + JUMP_TRAMP_PATCH_OFFSET;`n${T}*(gpointer*)mono_codeman_to_rw (patch_addr) = addr;`n${T}MINI_END_CODEGEN (patch_addr, 8, -1, NULL);"
    ),
    @(
        "${T}buf_len = 768;`n${T}buf = code = mono_global_codeman_reserve (buf_len);",
        "${T}buf_len = 768;`n${T}buf = mono_global_codeman_reserve (buf_len);`n${T}guint8 *buf_rw = code = (guint8 *)mono_codeman_to_rw (buf);"
    ),
    @(
        "${T}/* Setup stack frame */`n${T}imm = frame_size;`n${T}mono_add_unwind_op_def_cfa (unwind_ops, code, buf, ARMREG_SP, 0);`n${T}while (imm > 256) { // TODO: can this be changed to ARM_MAX_ARITH_IMM?`n${T}${T}arm_subx_imm (code, ARMREG_SP, ARMREG_SP, 256);`n${T}${T}imm -= 256;`n${T}${T}mono_add_unwind_op_def_cfa_offset (unwind_ops, code, buf, frame_size - imm);`n${T}}`n${T}arm_subx_imm (code, ARMREG_SP, ARMREG_SP, imm);`n${T}mono_add_unwind_op_def_cfa_offset (unwind_ops, code, buf, frame_size);`n`n${T}arm_stpx (code, ARMREG_FP, ARMREG_LR, ARMREG_SP, 0);`n${T}mono_add_unwind_op_offset (unwind_ops, code, buf, ARMREG_LR, -frame_size + 8);`n${T}mono_add_unwind_op_offset (unwind_ops, code, buf, ARMREG_FP, -frame_size);`n`n${T}arm_movspx (code, ARMREG_FP, ARMREG_SP);`n${T}mono_add_unwind_op_def_cfa_reg (unwind_ops, code, buf, ARMREG_FP);",
        "${T}/* Setup stack frame */`n${T}imm = frame_size;`n${T}mono_add_unwind_op_def_cfa (unwind_ops, code, buf_rw, ARMREG_SP, 0);`n${T}while (imm > 256) { // TODO: can this be changed to ARM_MAX_ARITH_IMM?`n${T}${T}arm_subx_imm (code, ARMREG_SP, ARMREG_SP, 256);`n${T}${T}imm -= 256;`n${T}${T}mono_add_unwind_op_def_cfa_offset (unwind_ops, code, buf_rw, frame_size - imm);`n${T}}`n${T}arm_subx_imm (code, ARMREG_SP, ARMREG_SP, imm);`n${T}mono_add_unwind_op_def_cfa_offset (unwind_ops, code, buf_rw, frame_size);`n`n${T}arm_stpx (code, ARMREG_FP, ARMREG_LR, ARMREG_SP, 0);`n${T}mono_add_unwind_op_offset (unwind_ops, code, buf_rw, ARMREG_LR, -frame_size + 8);`n${T}mono_add_unwind_op_offset (unwind_ops, code, buf_rw, ARMREG_FP, -frame_size);`n`n${T}arm_movspx (code, ARMREG_FP, ARMREG_SP);`n${T}mono_add_unwind_op_def_cfa_reg (unwind_ops, code, buf_rw, ARMREG_FP);"
    ),
    @(
        "${T}if (aot) {`n${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (MONO_JIT_ICALL_mono_get_lmf_addr));",
        "${T}if (aot) {`n${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf_rw, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (MONO_JIT_ICALL_mono_get_lmf_addr));"
    ),
    @(
        "${T}if (aot) {`n${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GINT_TO_POINTER (mono_trampoline_type_to_jit_icall_id (tramp_type)));",
        "${T}if (aot) {`n${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf_rw, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GINT_TO_POINTER (mono_trampoline_type_to_jit_icall_id (tramp_type)));"
    ),
    @(
        "${T}if (aot) {`n${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (MONO_JIT_ICALL_mono_thread_force_interruption_checkpoint_noraise));",
        "${T}if (aot) {`n${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf_rw, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (MONO_JIT_ICALL_mono_thread_force_interruption_checkpoint_noraise));"
    ),
    @(
        "${T}if (aot) {`n${T}${T}/* Not really a jit icall */`n${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (MONO_JIT_ICALL_mono_rethrow_preserve_exception));",
        "${T}if (aot) {`n${T}${T}/* Not really a jit icall */`n${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf_rw, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (MONO_JIT_ICALL_mono_rethrow_preserve_exception));"
    ),
    @(
        "${T}g_assert ((code - buf) < buf_len);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf), MONO_PROFILER_CODE_BUFFER_HELPER, NULL);`n`n${T}if (info) {`n${T}${T}tramp_name = mono_get_generic_trampoline_name (tramp_type);`n${T}${T}*info = mono_tramp_info_create (tramp_name, buf, GPTRDIFF_TO_UINT32 (code - buf), ji, unwind_ops);`n${T}}",
        "${T}g_assert ((code - buf_rw) < buf_len);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf_rw), MONO_PROFILER_CODE_BUFFER_HELPER, NULL);`n`n${T}if (info) {`n${T}${T}tramp_name = mono_get_generic_trampoline_name (tramp_type);`n${T}${T}*info = mono_tramp_info_create (tramp_name, buf, GPTRDIFF_TO_UINT32 (code - buf_rw), ji, unwind_ops);`n${T}}"
    ),
    @(
        "${T}buf = code = mono_mem_manager_code_reserve (mem_manager, buf_len);`n`n${T}MINI_BEGIN_CODEGEN ();`n`n${T}if (tramp_type == MONO_TRAMPOLINE_JUMP) {`n${T}${T}/* Create a patchable trampoline by emitting the address at the end */`n`n${T}${T}guint64 imm = (guint64)arg1;`n${T}${T}arm_movzx (code, ARMREG_IP1, imm & 0xffff, 0);`n${T}${T}arm_movkx (code, ARMREG_IP1, (imm >> 16) & 0xffff, 16);`n${T}${T}arm_movkx (code, ARMREG_IP1, (imm >> 32) & 0xffff, 32);`n${T}${T}arm_movkx (code, ARMREG_IP1, (imm >> 48) & 0xffff, 48);`n`n${T}${T}arm_adrx (code, ARMREG_IP0, code + (3 * 4));`n${T}${T}arm_ldrx (code, ARMREG_IP0, ARMREG_IP0, 0);`n${T}${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n${T}${T}g_assert (code - buf == JUMP_TRAMP_PATCH_OFFSET);`n${T}${T}*(guint64*)code = (guint64)(gsize)tramp;`n${T}} else {`n${T}${T}code = mono_arm_emit_imm64 (code, ARMREG_IP1, (guint64)arg1);`n${T}${T}code = mono_arm_emit_imm64 (code, ARMREG_IP0, (guint64)tramp);`n${T}${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n${T}}`n`n${T}g_assert ((code - buf) < buf_len);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf), MONO_PROFILER_CODE_BUFFER_SPECIFIC_TRAMPOLINE, mono_get_generic_trampoline_simple_name (tramp_type));`n`n${T}if (code_len)`n${T}${T}*code_len = GPTRDIFF_TO_UINT32 (code - buf);",
        "${T}buf = mono_mem_manager_code_reserve (mem_manager, buf_len);`n${T}guint8 *buf_rw = code = (guint8 *)mono_codeman_to_rw (buf);`n`n${T}MINI_BEGIN_CODEGEN ();`n`n${T}if (tramp_type == MONO_TRAMPOLINE_JUMP) {`n${T}${T}/* Create a patchable trampoline by emitting the address at the end */`n`n${T}${T}guint64 imm = (guint64)arg1;`n${T}${T}arm_movzx (code, ARMREG_IP1, imm & 0xffff, 0);`n${T}${T}arm_movkx (code, ARMREG_IP1, (imm >> 16) & 0xffff, 16);`n${T}${T}arm_movkx (code, ARMREG_IP1, (imm >> 32) & 0xffff, 32);`n${T}${T}arm_movkx (code, ARMREG_IP1, (imm >> 48) & 0xffff, 48);`n`n${T}${T}arm_adrx (code, ARMREG_IP0, code + (3 * 4));`n${T}${T}arm_ldrx (code, ARMREG_IP0, ARMREG_IP0, 0);`n${T}${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n${T}${T}g_assert (code - buf_rw == JUMP_TRAMP_PATCH_OFFSET);`n${T}${T}*(guint64*)code = (guint64)(gsize)tramp;`n${T}} else {`n${T}${T}code = mono_arm_emit_imm64 (code, ARMREG_IP1, (guint64)arg1);`n${T}${T}code = mono_arm_emit_imm64 (code, ARMREG_IP0, (guint64)tramp);`n${T}${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n${T}}`n`n${T}g_assert ((code - buf_rw) < buf_len);`n`n${T}MINI_END_CODEGEN (buf, (tramp_type == MONO_TRAMPOLINE_JUMP ? JUMP_TRAMP_PATCH_OFFSET + 8 : GPTRDIFF_TO_INT (code - buf_rw)), MONO_PROFILER_CODE_BUFFER_SPECIFIC_TRAMPOLINE, mono_get_generic_trampoline_simple_name (tramp_type));`n`n${T}if (code_len)`n${T}${T}*code_len = GPTRDIFF_TO_UINT32 (code - buf_rw);"
    ),
    @(
        "${T}start = code = mono_mem_manager_code_reserve (mem_manager, size);`n`n${T}MINI_BEGIN_CODEGEN ();`n`n${T}// FIXME: Maybe make a normal non-ptrauth call ?`n`n${T}code = mono_arm_emit_imm64 (code, ARMREG_IP0, (guint64)addr);`n${T}arm_addx_imm (code, ARMREG_R0, ARMREG_R0, MONO_ABI_SIZEOF (MonoObject));`n${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n`n${T}g_assert ((code - start) <= size);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start), MONO_PROFILER_CODE_BUFFER_UNBOX_TRAMPOLINE, m);",
        "${T}start = mono_mem_manager_code_reserve (mem_manager, size);`n${T}guint8 *start_rw = code = (guint8 *)mono_codeman_to_rw (start);`n`n${T}MINI_BEGIN_CODEGEN ();`n`n${T}// FIXME: Maybe make a normal non-ptrauth call ?`n`n${T}code = mono_arm_emit_imm64 (code, ARMREG_IP0, (guint64)addr);`n${T}arm_addx_imm (code, ARMREG_R0, ARMREG_R0, MONO_ABI_SIZEOF (MonoObject));`n${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n`n${T}g_assert ((code - start_rw) <= size);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start_rw), MONO_PROFILER_CODE_BUFFER_UNBOX_TRAMPOLINE, m);"
    ),
    @(
        "${T}start = code = mono_mem_manager_code_reserve (mem_manager, buf_len);`n`n${T}MINI_BEGIN_CODEGEN ();`n`n${T}code = mono_arm_emit_imm64 (code, MONO_ARCH_RGCTX_REG, (guint64)arg);`n${T}code = mono_arm_emit_imm64 (code, ARMREG_IP0, (guint64)addr);`n${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start), MONO_PROFILER_CODE_BUFFER_GENERICS_TRAMPOLINE, NULL);`n`n${T}g_assert ((code - start) <= buf_len);",
        "${T}start = mono_mem_manager_code_reserve (mem_manager, buf_len);`n${T}guint8 *start_rw = code = (guint8 *)mono_codeman_to_rw (start);`n`n${T}MINI_BEGIN_CODEGEN ();`n`n${T}code = mono_arm_emit_imm64 (code, MONO_ARCH_RGCTX_REG, (guint64)arg);`n${T}code = mono_arm_emit_imm64 (code, ARMREG_IP0, (guint64)addr);`n${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start_rw), MONO_PROFILER_CODE_BUFFER_GENERICS_TRAMPOLINE, NULL);`n`n${T}g_assert ((code - start_rw) <= buf_len);"
    ),
    @(
        "${T}buf_size = 64 + 16 * depth;`n${T}code = buf = mono_global_codeman_reserve (buf_size);",
        "${T}buf_size = 64 + 16 * depth;`n${T}buf = mono_global_codeman_reserve (buf_size);`n${T}guint8 *buf_rw = code = (guint8 *)mono_codeman_to_rw (buf);"
    ),
    @(
        "${T}if (aot) {`n${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf, ARMREG_IP0, MONO_PATCH_INFO_SPECIFIC_TRAMPOLINE_LAZY_FETCH_ADDR, GUINT_TO_POINTER (slot));`n${T}} else {`n${T}${T}MonoMemoryManager *mem_manager = mini_get_default_mem_manager ();`n${T}${T}tramp = (guint8*)mono_arch_create_specific_trampoline (GUINT_TO_POINTER (slot), MONO_TRAMPOLINE_RGCTX_LAZY_FETCH, mem_manager, &code_len);`n${T}${T}code = mono_arm_emit_imm64 (code, ARMREG_IP0, (guint64)tramp);`n${T}}`n${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n`n${T}g_assert (code - buf <= buf_size);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf), MONO_PROFILER_CODE_BUFFER_GENERICS_TRAMPOLINE, NULL);`n`n${T}if (info) {`n${T}${T}char *name = mono_get_rgctx_fetch_trampoline_name (slot);`n${T}${T}*info = mono_tramp_info_create (name, buf, GPTRDIFF_TO_UINT32 (code - buf), ji, unwind_ops);`n${T}${T}g_free (name);`n${T}}",
        "${T}if (aot) {`n${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf_rw, ARMREG_IP0, MONO_PATCH_INFO_SPECIFIC_TRAMPOLINE_LAZY_FETCH_ADDR, GUINT_TO_POINTER (slot));`n${T}} else {`n${T}${T}MonoMemoryManager *mem_manager = mini_get_default_mem_manager ();`n${T}${T}tramp = (guint8*)mono_arch_create_specific_trampoline (GUINT_TO_POINTER (slot), MONO_TRAMPOLINE_RGCTX_LAZY_FETCH, mem_manager, &code_len);`n${T}${T}code = mono_arm_emit_imm64 (code, ARMREG_IP0, (guint64)tramp);`n${T}}`n${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n`n${T}g_assert (code - buf_rw <= buf_size);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf_rw), MONO_PROFILER_CODE_BUFFER_GENERICS_TRAMPOLINE, NULL);`n`n${T}if (info) {`n${T}${T}char *name = mono_get_rgctx_fetch_trampoline_name (slot);`n${T}${T}*info = mono_tramp_info_create (name, buf, GPTRDIFF_TO_UINT32 (code - buf_rw), ji, unwind_ops);`n${T}${T}g_free (name);`n${T}}"
    ),
    @(
        "${T}tramp_size = 32;`n`n${T}code = buf = mono_global_codeman_reserve (tramp_size);`n`n${T}mono_add_unwind_op_def_cfa (unwind_ops, code, buf, ARMREG_SP, 0);`n`n${T}MINI_BEGIN_CODEGEN ();`n`n${T}// FIXME: Currently, we always go to the slow path.`n${T}/* Load trampoline addr */`n${T}arm_ldrx (code, ARMREG_IP0, MONO_ARCH_RGCTX_REG, 8);`n${T}/* The vtable/mrgctx is in R0 */`n${T}g_assert (MONO_ARCH_VTABLE_REG == ARMREG_R0);`n${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n`n${T}g_assert (code - buf <= tramp_size);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf), MONO_PROFILER_CODE_BUFFER_GENERICS_TRAMPOLINE, NULL);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (`"rgctx_fetch_trampoline_general`", buf, GPTRDIFF_TO_UINT32 (code - buf), ji, unwind_ops);",
        "${T}tramp_size = 32;`n`n${T}buf = mono_global_codeman_reserve (tramp_size);`n${T}guint8 *buf_rw = code = (guint8 *)mono_codeman_to_rw (buf);`n`n${T}mono_add_unwind_op_def_cfa (unwind_ops, code, buf_rw, ARMREG_SP, 0);`n`n${T}MINI_BEGIN_CODEGEN ();`n`n${T}// FIXME: Currently, we always go to the slow path.`n${T}/* Load trampoline addr */`n${T}arm_ldrx (code, ARMREG_IP0, MONO_ARCH_RGCTX_REG, 8);`n${T}/* The vtable/mrgctx is in R0 */`n${T}g_assert (MONO_ARCH_VTABLE_REG == ARMREG_R0);`n${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n`n${T}g_assert (code - buf_rw <= tramp_size);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf_rw), MONO_PROFILER_CODE_BUFFER_GENERICS_TRAMPOLINE, NULL);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (`"rgctx_fetch_trampoline_general`", buf, GPTRDIFF_TO_UINT32 (code - buf_rw), ji, unwind_ops);"
    ),
    @(
        "${T}code = buf = mono_global_codeman_reserve (tramp_size);`n`n${T}/* Compute stack frame size and offsets */",
        "${T}buf = mono_global_codeman_reserve (tramp_size);`n${T}guint8 *buf_rw = code = (guint8 *)mono_codeman_to_rw (buf);`n`n${T}/* Compute stack frame size and offsets */"
    ),
    @(
        "${T}if (aot) {`n${T}${T}if (single_step)`n${T}${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (MONO_JIT_ICALL_mono_debugger_agent_single_step_from_context));`n${T}${T}else`n${T}${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (MONO_JIT_ICALL_mono_debugger_agent_breakpoint_from_context));",
        "${T}if (aot) {`n${T}${T}if (single_step)`n${T}${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf_rw, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (MONO_JIT_ICALL_mono_debugger_agent_single_step_from_context));`n${T}${T}else`n${T}${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf_rw, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (MONO_JIT_ICALL_mono_debugger_agent_breakpoint_from_context));"
    ),
    @(
        "${T}g_assert (code - buf <= tramp_size);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf), MONO_PROFILER_CODE_BUFFER_HELPER, NULL);`n`n${T}const char *tramp_name = single_step ? `"sdb_single_step_trampoline`" : `"sdb_breakpoint_trampoline`";`n${T}*info = mono_tramp_info_create (tramp_name, buf, GPTRDIFF_TO_UINT32 (code - buf), ji, unwind_ops);",
        "${T}g_assert (code - buf_rw <= tramp_size);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf_rw), MONO_PROFILER_CODE_BUFFER_HELPER, NULL);`n`n${T}const char *tramp_name = single_step ? `"sdb_single_step_trampoline`" : `"sdb_breakpoint_trampoline`";`n${T}*info = mono_tramp_info_create (tramp_name, buf, GPTRDIFF_TO_UINT32 (code - buf_rw), ji, unwind_ops);"
    ),
    @(
        "${T}buf_len = 512 + 1024;`n${T}start = code = (guint8 *) mono_global_codeman_reserve (buf_len);",
        "${T}buf_len = 512 + 1024;`n${T}start = (guint8 *) mono_global_codeman_reserve (buf_len);`n${T}guint8 *start_rw = code = (guint8 *)mono_codeman_to_rw (start);"
    ),
    @(
        "${T}g_assert (code - start < buf_len);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start), MONO_PROFILER_CODE_BUFFER_HELPER, NULL);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (`"interp_to_native_trampoline`", start, GPTRDIFF_TO_UINT32 (code - start), ji, unwind_ops);",
        "${T}g_assert (code - start_rw < buf_len);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start_rw), MONO_PROFILER_CODE_BUFFER_HELPER, NULL);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (`"interp_to_native_trampoline`", start, GPTRDIFF_TO_UINT32 (code - start_rw), ji, unwind_ops);"
    ),
    @(
        "${T}buf_len = 512;`n${T}start = code = (guint8 *) mono_global_codeman_reserve (buf_len);",
        "${T}buf_len = 512;`n${T}start = (guint8 *) mono_global_codeman_reserve (buf_len);`n${T}guint8 *start_rw = code = (guint8 *)mono_codeman_to_rw (start);"
    ),
    @(
        "${T}mono_add_unwind_op_def_cfa (unwind_ops, code, start, ARMREG_SP, 0);`n`n${T}arm_subx_imm (code, ARMREG_SP, ARMREG_SP, framesize);`n${T}mono_add_unwind_op_def_cfa_offset (unwind_ops, code, start, framesize);`n`n${T}arm_stpx (code, ARMREG_FP, ARMREG_LR, ARMREG_SP, 0);`n${T}mono_add_unwind_op_offset (unwind_ops, code, start, ARMREG_LR, -framesize + 8);`n${T}mono_add_unwind_op_offset (unwind_ops, code, start, ARMREG_FP, -framesize);`n`n${T}arm_movspx (code, ARMREG_FP, ARMREG_SP);`n${T}mono_add_unwind_op_def_cfa_reg (unwind_ops, code, start, ARMREG_FP);",
        "${T}mono_add_unwind_op_def_cfa (unwind_ops, code, start_rw, ARMREG_SP, 0);`n`n${T}arm_subx_imm (code, ARMREG_SP, ARMREG_SP, framesize);`n${T}mono_add_unwind_op_def_cfa_offset (unwind_ops, code, start_rw, framesize);`n`n${T}arm_stpx (code, ARMREG_FP, ARMREG_LR, ARMREG_SP, 0);`n${T}mono_add_unwind_op_offset (unwind_ops, code, start_rw, ARMREG_LR, -framesize + 8);`n${T}mono_add_unwind_op_offset (unwind_ops, code, start_rw, ARMREG_FP, -framesize);`n`n${T}arm_movspx (code, ARMREG_FP, ARMREG_SP);`n${T}mono_add_unwind_op_def_cfa_reg (unwind_ops, code, start_rw, ARMREG_FP);"
    ),
    @(
        "${T}g_assert (code - start < buf_len);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start), MONO_PROFILER_CODE_BUFFER_EXCEPTION_HANDLING, NULL);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (`"native_to_interp_trampoline`", start, GPTRDIFF_TO_UINT32 (code - start), ji, unwind_ops);",
        "${T}g_assert (code - start_rw < buf_len);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start_rw), MONO_PROFILER_CODE_BUFFER_EXCEPTION_HANDLING, NULL);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (`"native_to_interp_trampoline`", start, GPTRDIFF_TO_UINT32 (code - start_rw), ji, unwind_ops);"
    )
)

Edit-Source "src/mono/mono/mini/exceptions-arm64.c" @(
    @(
        "${T}size = 256;`n${T}code = start = mono_global_codeman_reserve (size);",
        "${T}size = 256;`n${T}start = mono_global_codeman_reserve (size);`n${T}guint8 *start_rw = code = (guint8 *)mono_codeman_to_rw (start);"
    ),
    @(
        "${T}g_assert ((code - start) < size);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start), MONO_PROFILER_CODE_BUFFER_EXCEPTION_HANDLING, NULL);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (`"restore_context`", start, GPTRDIFF_TO_UINT32 (code - start), ji, unwind_ops);",
        "${T}g_assert ((code - start_rw) < size);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start_rw), MONO_PROFILER_CODE_BUFFER_EXCEPTION_HANDLING, NULL);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (`"restore_context`", start, GPTRDIFF_TO_UINT32 (code - start_rw), ji, unwind_ops);"
    ),
    @(
        "${T}size = 512;`n${T}start = code = mono_global_codeman_reserve (size);",
        "${T}size = 512;`n${T}start = mono_global_codeman_reserve (size);`n${T}guint8 *start_rw = code = (guint8 *)mono_codeman_to_rw (start);"
    ),
    @(
        "${T}g_assert ((code - start) < size);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start), MONO_PROFILER_CODE_BUFFER_EXCEPTION_HANDLING, NULL);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (`"call_filter`", start, GPTRDIFF_TO_UINT32 (code - start), ji, unwind_ops);",
        "${T}g_assert ((code - start_rw) < size);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start_rw), MONO_PROFILER_CODE_BUFFER_EXCEPTION_HANDLING, NULL);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (`"call_filter`", start, GPTRDIFF_TO_UINT32 (code - start_rw), ji, unwind_ops);"
    ),
    @(
        "${T}code = start = mono_global_codeman_reserve (size);`n`n${T}/* We are being called by JITted code",
        "${T}start = mono_global_codeman_reserve (size);`n${T}guint8 *start_rw = code = (guint8 *)mono_codeman_to_rw (start);`n`n${T}/* We are being called by JITted code"
    ),
    @(
        "${T}${T}code = mono_arm_emit_aotconst (&ji, code, start, ARMREG_LR, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (icall_id));",
        "${T}${T}code = mono_arm_emit_aotconst (&ji, code, start_rw, ARMREG_LR, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (icall_id));"
    ),
    @(
        "${T}g_assert ((code - start) < size);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start), MONO_PROFILER_CODE_BUFFER_EXCEPTION_HANDLING, NULL);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (tramp_name, start, GPTRDIFF_TO_UINT32 (code - start), ji, unwind_ops);",
        "${T}g_assert ((code - start_rw) < size);`n`n${T}MINI_END_CODEGEN (start, GPTRDIFF_TO_INT (code - start_rw), MONO_PROFILER_CODE_BUFFER_EXCEPTION_HANDLING, NULL);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (tramp_name, start, GPTRDIFF_TO_UINT32 (code - start_rw), ji, unwind_ops);"
    )
)

Edit-Source "src/mono/mono/mini/tramp-arm64-gsharedvt.c" @(
    @(
        "${T}buf = code = mono_global_codeman_reserve (buf_len);`n`n${T}MINI_BEGIN_CODEGEN ();`n`n${T}code = mono_arm_emit_imm64 (code, ARMREG_IP1, (guint64)arg);`n${T}code = mono_arm_emit_imm64 (code, ARMREG_IP0, (guint64)addr);`n`n${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n`n${T}g_assert ((code - buf) < buf_len);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf), -1, NULL);",
        "${T}buf = mono_global_codeman_reserve (buf_len);`n${T}guint8 *buf_rw = code = (guint8 *)mono_codeman_to_rw (buf);`n`n${T}MINI_BEGIN_CODEGEN ();`n`n${T}code = mono_arm_emit_imm64 (code, ARMREG_IP1, (guint64)arg);`n${T}code = mono_arm_emit_imm64 (code, ARMREG_IP0, (guint64)addr);`n`n${T}code = mono_arm_emit_brx (code, ARMREG_IP0);`n`n${T}g_assert ((code - buf_rw) < buf_len);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf_rw), -1, NULL);"
    ),
    @(
        "${T}buf_len = 2048;`n${T}buf = code = mono_global_codeman_reserve (buf_len);",
        "${T}buf_len = 2048;`n${T}buf = mono_global_codeman_reserve (buf_len);`n${T}guint8 *buf_rw = code = (guint8 *)mono_codeman_to_rw (buf);"
    ),
    @(
        "${T}/* Setup frame */`n${T}arm_stpx_pre (code, ARMREG_FP, ARMREG_LR, ARMREG_SP, -cfa_offset);`n${T}mono_add_unwind_op_def_cfa (unwind_ops, code, buf, ARMREG_SP, cfa_offset);`n${T}mono_add_unwind_op_offset (unwind_ops, code, buf, ARMREG_FP, -cfa_offset + 0);`n${T}mono_add_unwind_op_offset (unwind_ops, code, buf, ARMREG_LR, -cfa_offset + 8);`n${T}arm_movspx (code, ARMREG_FP, ARMREG_SP);`n${T}mono_add_unwind_op_def_cfa_reg (unwind_ops, code, buf, ARMREG_FP);",
        "${T}/* Setup frame */`n${T}arm_stpx_pre (code, ARMREG_FP, ARMREG_LR, ARMREG_SP, -cfa_offset);`n${T}mono_add_unwind_op_def_cfa (unwind_ops, code, buf_rw, ARMREG_SP, cfa_offset);`n${T}mono_add_unwind_op_offset (unwind_ops, code, buf_rw, ARMREG_FP, -cfa_offset + 0);`n${T}mono_add_unwind_op_offset (unwind_ops, code, buf_rw, ARMREG_LR, -cfa_offset + 8);`n${T}arm_movspx (code, ARMREG_FP, ARMREG_SP);`n${T}mono_add_unwind_op_def_cfa_reg (unwind_ops, code, buf_rw, ARMREG_FP);"
    ),
    @(
        "${T}if (aot)`n${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (MONO_JIT_ICALL_mono_arm_start_gsharedvt_call));",
        "${T}if (aot)`n${T}${T}code = mono_arm_emit_aotconst (&ji, code, buf_rw, ARMREG_IP0, MONO_PATCH_INFO_JIT_ICALL_ADDR, GUINT_TO_POINTER (MONO_JIT_ICALL_mono_arm_start_gsharedvt_call));"
    ),
    @(
        "${T}g_assert ((code - buf) < buf_len);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (`"gsharedvt_trampoline`", buf, GPTRDIFF_TO_UINT32 (code - buf), ji, unwind_ops);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf), -1, NULL);",
        "${T}g_assert ((code - buf_rw) < buf_len);`n`n${T}if (info)`n${T}${T}*info = mono_tramp_info_create (`"gsharedvt_trampoline`", buf, GPTRDIFF_TO_UINT32 (code - buf_rw), ji, unwind_ops);`n`n${T}MINI_END_CODEGEN (buf, GPTRDIFF_TO_INT (code - buf_rw), -1, NULL);"
    )
)

# SVMono: convert recursive visit_bb in liveness.c to iterative heap-backed DFS so methods
# with exception clauses / foreach loops and deep CFGs cannot overflow iOS's 1 MB main stack.
Edit-Source "src/mono/mono/mini/liveness.c" @(
    @(
        @"
static void
visit_bb (MonoCompile *cfg, MonoBasicBlock *bb, MonoPtrSet *visited)
{
${T}int i;
${T}MonoInst *ins;

${T}if (mono_ptrset_contains (visited, bb))
${T}${T}return;
"@.Replace("`r`n", "`n").TrimEnd("`n"),
        @"
static void
visit_bb (MonoCompile *cfg, MonoBasicBlock *start_bb, MonoPtrSet *visited)
{
${T}int i;
${T}MonoInst *ins;

${T}if (mono_ptrset_contains (visited, start_bb))
${T}${T}return;

${T}MonoBasicBlock *inline_stack [64];
${T}MonoBasicBlock **stack = inline_stack;
${T}int cap = 64;
${T}int top = 0;
${T}stack [top++] = start_bb;

${T}while (top > 0) {
${T}${T}MonoBasicBlock *bb = stack [--top];
${T}${T}if (mono_ptrset_contains (visited, bb))
${T}${T}${T}continue;
"@.Replace("`r`n", "`n").TrimEnd("`n")
    ),
    @(
        @"
${T}mono_ptrset_add (visited, bb);

${T}/*
${T} * Need to visit all bblocks reachable from this one since they can be
${T} * reached during exception handling.
${T} */
${T}for (i = 0; i < bb->out_count; ++i) {
${T}${T}visit_bb (cfg, bb->out_bb [i], visited);
${T}}
}
"@.Replace("`r`n", "`n").TrimEnd("`n"),
        @"
${T}mono_ptrset_add (visited, bb);

${T}/*
${T} * Need to visit all bblocks reachable from this one since they can be
${T} * reached during exception handling.
${T} */
${T}for (i = 0; i < bb->out_count; ++i) {
${T}${T}MonoBasicBlock *child = bb->out_bb [i];
${T}${T}if (!mono_ptrset_contains (visited, child)) {
${T}${T}${T}if (top >= cap) {
${T}${T}${T}${T}int new_cap = cap * 2;
${T}${T}${T}${T}if (stack == inline_stack) {
${T}${T}${T}${T}${T}stack = (MonoBasicBlock **)g_malloc (sizeof (MonoBasicBlock *) * (size_t)new_cap);
${T}${T}${T}${T}${T}for (int k = 0; k < top; ++k)
${T}${T}${T}${T}${T}${T}stack [k] = inline_stack [k];
${T}${T}${T}${T}} else {
${T}${T}${T}${T}${T}stack = (MonoBasicBlock **)g_realloc (stack, sizeof (MonoBasicBlock *) * (size_t)new_cap);
${T}${T}${T}${T}}
${T}${T}${T}${T}cap = new_cap;
${T}${T}${T}}
${T}${T}${T}stack [top++] = child;
${T}${T}}
${T}}
${T}}

${T}if (stack != inline_stack)
${T}${T}g_free (stack);
}
"@.Replace("`r`n", "`n").TrimEnd("`n")
    )
)

# SVMono: set SA_ONSTACK for SIGSEGV/SIGBUS on Darwin ARM64 so that when the host installs
# a sigaltstack() (bridge.m), stack overflows deliver a full crash report instead of dying
# silently inside XNU with zero bridge.log / console.log output.
Edit-Source "src/mono/mono/mini/mini-posix.c" @(
    ,@(
        "${T}sa.sa_flags = SA_SIGINFO | flags;`n#ifdef MONO_ARCH_SIGSEGV_ON_ALTSTACK",
        "${T}sa.sa_flags = SA_SIGINFO | flags;`n#if defined(MONO_ARCH_SIGSEGV_ON_ALTSTACK) || ((defined(HOST_DARWIN) || defined(__APPLE__)) && defined(TARGET_ARM64))"
    )
)
