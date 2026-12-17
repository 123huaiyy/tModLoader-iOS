using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace TMLMono.GameFixes;

/// <summary>
/// Runtime hooks invoked by patched tModLoader.dll, ReLogic.dll, and FNA.dll on iOS.
/// </summary>
public static class TmlRuntimeHooks
{
    [DllImport("__Internal", EntryPoint = "tml_overlay_set_loading_status")]
    private static extern void NativeSetLoadingStatus([MarshalAs(UnmanagedType.LPUTF8Str)] string status);

    [DllImport("__Internal", EntryPoint = "tml_overlay_set_loading_progress_i")]
    private static extern void NativeSetLoadingProgressI(int permille, [MarshalAs(UnmanagedType.LPUTF8Str)] string status);

    [DllImport("__Internal", EntryPoint = "tml_overlay_pump_startup")]
    private static extern void NativePumpStartup();

    [DllImport("__Internal", EntryPoint = "tml_overlay_notify_game_loop_started")]
    private static extern void NativeNotifyGameLoopStarted();

    [DllImport("__Internal", EntryPoint = "tml_overlay_open_workshop")]
    private static extern void NativeOpenWorkshop();

    [DllImport("__Internal", EntryPoint = "tml_bridge_is_jit_enabled")]
    private static extern int NativeIsJitEnabled();

    [DllImport("__Internal", EntryPoint = "tml_bridge_prompt_text_input")]
    private static extern void NativePromptTextInput([MarshalAs(UnmanagedType.LPUTF8Str)] string title, [MarshalAs(UnmanagedType.LPUTF8Str)] string initial);

    [DllImport("__Internal", EntryPoint = "tml_dlopen")]
    private static extern IntPtr NativeTmlDlopen([MarshalAs(UnmanagedType.LPUTF8Str)] string name, int mode);

    [DllImport("__Internal", EntryPoint = "tml_bridge_report_fatal_error")]
    private static extern void NativeReportFatalError([MarshalAs(UnmanagedType.LPUTF8Str)] string message);

    [DllImport("__Internal", EntryPoint = "tml_sdl_get_drawable_size")]
    private static extern void NativeGetDrawableSize(out int width, out int height);

    private static float currentProgress;
    private static Assembly? entryAssembly;
    private static int startupPulseCounter;
    private static long lastStartupPumpMs;
    public static bool StartupCompleted { get; private set; }
    public static bool IsJitEnabled
    {
        get
        {
            if (!OperatingSystem.IsIOS())
                return true;
            try { return NativeIsJitEnabled() != 0; }
            catch { return false; }
        }
    }

    public static bool IsInterpreterMode => OperatingSystem.IsIOS() && !IsJitEnabled;

    public static void InitializeSession()
    {
        ModControlStore.EnsureDirectories();
        ModCrashSentinel.CheckAndQuarantinePreviousCrash();
        ReportLoadingProgress(0.05f, "正在初始化 tModLoader 运行时...");
    }

    public static IntPtr ResolveNativeLibrary(Assembly requestingAssembly, string libraryName)
    {
        if (string.IsNullOrWhiteSpace(libraryName))
            return IntPtr.Zero;

        string leaf = Path.GetFileName(libraryName);
        if (leaf.Equals("SDL2", StringComparison.OrdinalIgnoreCase)
            || leaf.StartsWith("SDL2.", StringComparison.OrdinalIgnoreCase)
            || leaf.StartsWith("libSDL2", StringComparison.OrdinalIgnoreCase)
            || leaf.Equals("FNA3D", StringComparison.OrdinalIgnoreCase)
            || leaf.StartsWith("FNA3D.", StringComparison.OrdinalIgnoreCase)
            || leaf.StartsWith("libFNA3D", StringComparison.OrdinalIgnoreCase)
            || leaf.Equals("FAudio", StringComparison.OrdinalIgnoreCase)
            || leaf.StartsWith("FAudio.", StringComparison.OrdinalIgnoreCase)
            || leaf.StartsWith("libFAudio", StringComparison.OrdinalIgnoreCase)
            || leaf.Contains("theorafile", StringComparison.OrdinalIgnoreCase)
            || leaf.Contains("steam_api", StringComparison.OrdinalIgnoreCase)
            || leaf.Equals("libSystem", StringComparison.OrdinalIgnoreCase)
            || leaf.StartsWith("libSystem.", StringComparison.OrdinalIgnoreCase)
            || leaf.Equals("libc", StringComparison.OrdinalIgnoreCase)
            || leaf.StartsWith("libc.", StringComparison.OrdinalIgnoreCase)
            || leaf.Equals("dl", StringComparison.OrdinalIgnoreCase)
            || leaf.StartsWith("libdl", StringComparison.OrdinalIgnoreCase)
            || leaf.Equals("libcoreclr", StringComparison.OrdinalIgnoreCase)
            || leaf.Equals("__Internal", StringComparison.OrdinalIgnoreCase))
        {
            if (OperatingSystem.IsIOS())
            {
                try
                {
                    IntPtr h = NativeTmlDlopen(leaf, 1);
                    if (h != IntPtr.Zero)
                        return h;
                }
                catch { }
            }
            return NativeLibrary.GetMainProgramHandle();
        }

        if (NativeLibrary.TryLoad(libraryName, requestingAssembly, null, out IntPtr handle))
            return handle;

        return IntPtr.Zero;
    }

    /// <summary>
    /// Called by patched AssemblyManager.ModLoadContext.LoadAssembly(byte[] code, byte[] pdb)
    /// to run AutoCompat IL rewriting, cache under /Documents/mods/.tmlcompat_cache/, and load
    /// from path so Mono 9 enables IsDynamicCodeCompiled=true and C-level drift adaptation.
    /// </summary>
    public static Assembly LoadModAssemblyFromBytes(
        AssemblyLoadContext alc,
        string modName,
        string assemblyNameHint,
        byte[] code,
        byte[]? pdb)
    {
        ArgumentNullException.ThrowIfNull(alc);
        ArgumentNullException.ThrowIfNull(code);

        string safeMod = string.IsNullOrWhiteSpace(modName) ? "Mod" : modName;
        ModCrashSentinel.Enter(safeMod, safeMod, "IL改写与程序集加载");
        ReportLoadingProgress(Math.Max(currentProgress, 0.25f), $"正在加载模组 · {safeMod}");

        try
        {
            CompatRewriteResult res = ModCompatRewriter.PrepareAssemblyFromBytes(safeMod, assemblyNameHint, code);
            ModCompatEntry entry = ModControlStore.GetOrCreateReportEntry(safeMod);
            entry.Name = safeMod;
            entry.Status = res.WasRewritten ? "adapted" : "native";
            entry.DllPath = res.LoadedPath;
            entry.UpdatedAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            if (res.Actions.Count > 0)
            {
                entry.Actions.Clear();
                entry.Actions.AddRange(res.Actions.Distinct());
                entry.Summary = string.Join("；", entry.Actions);
            }
            else if (string.IsNullOrEmpty(entry.Summary))
            {
                entry.Summary = "原生兼容，无需改写";
            }
            if (res.Warnings.Count > 0)
            {
                entry.Warnings.Clear();
                entry.Warnings.AddRange(res.Warnings.Distinct());
            }
            ModControlStore.FlushReport();

            if (!string.IsNullOrEmpty(res.LoadedPath) && File.Exists(res.LoadedPath))
                return alc.LoadFromAssemblyPath(res.LoadedPath);
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[TMLMono] AutoCompat load fallback for {safeMod}: {ex.Message}");
        }

        using var ms = new MemoryStream(code, writable: false);
        using var pdbStream = pdb != null && pdb.Length > 0 ? new MemoryStream(pdb, writable: false) : null;
        return alc.LoadFromStream(ms, pdbStream);
    }

    public static void OnModStageEnter(string modName, string phase)
    {
        if (string.IsNullOrWhiteSpace(modName))
            return;
        ModCrashSentinel.Enter(modName, modName, phase);
    }

    public static void OnModStageExit()
    {
        ModCrashSentinel.Leave();
    }

    public static void ReportLoadingStatus(string status)
    {
        if (StartupCompleted && !string.IsNullOrEmpty(status))
            return;
        if (!OperatingSystem.IsIOS())
            return;
        try { NativeSetLoadingStatus(status ?? ""); } catch { }
    }

    public static void ReportLoadingProgress(float progress, string status)
    {
        if (string.IsNullOrEmpty(status))
        {
            currentProgress = 1.0f;
            StartupCompleted = true;
        }
        else
        {
            if (StartupCompleted)
                return;
            float clamped = Math.Clamp(progress, 0.01f, 0.99f);
            if (clamped > currentProgress)
                currentProgress = clamped;
        }

        if (!OperatingSystem.IsIOS())
            return;
        try
        {
            int permille = string.IsNullOrEmpty(status)
                ? 1000
                : Math.Clamp((int)MathF.Round(currentProgress * 1000f), 10, 990);
            NativeSetLoadingProgressI(permille, status ?? "");
        }
        catch
        {
            try { NativeSetLoadingStatus(status ?? ""); } catch { }
        }
    }

    public static void LogBootStage(float progress, string status)
    {
        int pct = Math.Clamp((int)MathF.Round(progress * 100f), 1, 99);
        Console.WriteLine($"[TMLMono.Boot] {pct}% {status}");
        Console.Out.Flush();
        ReportLoadingProgress(progress, status);
    }

    public static void PulseDuringStartup()
    {
        if (StartupCompleted || !OperatingSystem.IsIOS())
            return;
        if ((++startupPulseCounter & 0x3F) != 0)
            return;
        long now = Environment.TickCount64;
        if (now - lastStartupPumpMs < 80)
            return;
        lastStartupPumpMs = now;
        try { NativePumpStartup(); } catch { }
    }

    public static void NotifyGameLoopStarted()
    {
        if (StartupCompleted)
            return;
        StartupCompleted = true;
        ReportLoadingStatus("");
        ModCrashSentinel.Leave();
        ModControlStore.FlushReport();
        if (!OperatingSystem.IsIOS())
            return;
        try { NativeNotifyGameLoopStarted(); } catch { }
    }

    public static void OpenNativeWorkshop()
    {
        Console.WriteLine("[TMLMono] Opening native SwiftUI Steam Workshop sheet");
        if (!OperatingSystem.IsIOS())
            return;
        try { NativeOpenWorkshop(); } catch { }
    }

    public static void PromptTextInput(string title, string initialText)
    {
        if (!OperatingSystem.IsIOS())
            return;
        try { NativePromptTextInput(title ?? "", initialText ?? ""); } catch { }
    }

    public static string GetSaveRootDir()
    {
        ModControlStore.EnsureDirectories();
        return ModControlStore.SaveRootDir;
    }

    public static string GetLogDir()
    {
        ModControlStore.EnsureDirectories();
        return ModControlStore.LogsDir;
    }

    public static string GetLogArchiveDir()
    {
        ModControlStore.EnsureDirectories();
        return ModControlStore.LogArchiveDir;
    }

    public static void SetEntryAssembly(Assembly? assembly)
    {
        entryAssembly = assembly;
        if (assembly == null)
            return;

        // Also override CoreLib's Assembly.GetEntryAssembly() globally so unpatched libs
        // (e.g. log4net, System.Configuration, third-party .tmod mods) never see null under monovm_create_delegate.
        try
        {
            MethodInfo? setEntry = typeof(Assembly).GetMethod(
                "SetEntryAssembly",
                BindingFlags.Static | BindingFlags.NonPublic,
                null,
                new[] { typeof(Assembly) },
                null);
            if (setEntry != null)
            {
                setEntry.Invoke(null, new object?[] { assembly });
            }
            else
            {
                FieldInfo? field = typeof(Assembly).GetField("s_overriddenEntryAssembly", BindingFlags.Static | BindingFlags.NonPublic);
                field?.SetValue(null, assembly);
            }
        }
        catch
        {
            // Fallback already stored in entryAssembly for TMLMono-redirected call sites.
        }
    }

    public static Assembly GetEntryAssembly()
        => entryAssembly ?? Assembly.GetEntryAssembly() ?? Assembly.GetExecutingAssembly();

    public static void LogFatalException(string? message, Exception? exception)
    {
        string text = exception == null
            ? (string.IsNullOrWhiteSpace(message) ? "Unknown fatal tModLoader error" : message)
            : (string.IsNullOrWhiteSpace(message) ? exception.ToString() : $"{message}\n{exception}");
        Console.Error.WriteLine($"[TMLMono.FatalException] {text}");
        Console.Error.Flush();
        Console.Out.Flush();
        ModControlStore.FlushReport();
    }

    public static void ReportFatalError(string? message)
    {
        string text = string.IsNullOrWhiteSpace(message) ? "Unknown fatal tModLoader error" : message;
        Console.Error.WriteLine($"[TMLMono.FatalExit] {text}");
        Console.Error.Flush();
        Console.Out.Flush();
        ModControlStore.FlushReport();
        if (!OperatingSystem.IsIOS())
            return;
        try { NativeReportFatalError(text); } catch { }
    }

    public static void ApplyInitialIOSDisplayConfig(
        ref int width,
        ref int height,
        ref bool startFullscreen,
        ref int maxScreenW,
        ref int maxScreenH)
    {
        if (!OperatingSystem.IsIOS())
            return;
        try
        {
            NativeGetDrawableSize(out int dw, out int dh);
            if (dw >= 320 && dh >= 200)
            {
                width = dw;
                height = dh;
                startFullscreen = false;
                maxScreenW = Math.Max(maxScreenW, Math.Max(3840, dw));
                maxScreenH = Math.Max(maxScreenH, Math.Max(2400, dh));
            }
        }
        catch { }
    }

    public static string GetVanillaInstallDir() => ModControlStore.BundleDir;

    /// <summary>
    /// Returns all workshop item directories containing .tmod files under
    /// Documents/Terraria/tModLoader/Workshop/content/1281930 and Documents/mods.
    /// </summary>
    public static List<string> GetWorkshopModItemDirs()
    {
        var dirs = new List<string>();
        try
        {
            string wsRoot = ModControlStore.WorkshopRootDir;
            if (Directory.Exists(wsRoot))
            {
                foreach (string sub in Directory.EnumerateDirectories(wsRoot))
                    dirs.Add(sub);
            }

            string sharedMods = Path.Combine(ModControlStore.DocumentsDir, "mods");
            if (Directory.Exists(sharedMods))
            {
                foreach (string sub in Directory.EnumerateDirectories(sharedMods))
                {
                    string name = Path.GetFileName(sub);
                    if (!name.StartsWith(".", StringComparison.Ordinal))
                        dirs.Add(sub);
                }
            }
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[TMLMono] GetWorkshopModItemDirs error: {ex.Message}");
        }
        return dirs;
    }

    public static void AppendWorkshopModPaths(List<string> modPaths)
    {
        if (modPaths == null)
            return;
        try
        {
            foreach (string dir in GetWorkshopModItemDirs())
            {
                if (modPaths.Contains(dir))
                    continue;
                if (Directory.Exists(dir) && Directory.EnumerateFiles(dir, "*.tmod", SearchOption.AllDirectories).Any())
                {
                    modPaths.Add(dir);
                    Console.WriteLine($"[TMLMono] Registered Workshop mod path: {dir}");
                }
            }
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[TMLMono] AppendWorkshopModPaths error: {ex.Message}");
        }
    }
}
