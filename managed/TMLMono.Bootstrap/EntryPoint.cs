using System.Globalization;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using MonoMod.Core;
using TMLMono.GameFixes;

namespace TMLMono.Bootstrap;

/// <summary>
/// Managed entry point invoked by native/bridge.m via monovm_create_delegate.
/// Boots TMLMono.GameFixes (MonoMod InterpDetourFactory, Crash Sentinel, AutoCompat),
/// wires native resolvers for FNA/FNA3D/FAudio/SDL2/theorafile, and launches tModLoader.dll.
/// </summary>
public static class EntryPoint
{
    private static readonly Dictionary<string, string> AssemblyIndex = new(StringComparer.OrdinalIgnoreCase);

    [UnmanagedCallersOnly]
    public static int Run()
    {
        try
        {
            Thread.CurrentThread.CurrentCulture = CultureInfo.InvariantCulture;
            Console.WriteLine("[TMLMono.Bootstrap] Starting tModLoader iOS (Mono 9 Dual-Mode)");
            Console.Out.Flush();

            IndexDotnetAssemblies();
            AppDomain.CurrentDomain.AssemblyResolve += ResolveAssembly;
            AssemblyLoadContext.Default.Resolving += (_, name) => ResolveAssembly(null, new ResolveEventArgs(name.FullName));
            AssemblyLoadContext.Default.ResolvingUnmanagedDll += (_, name) => TmlRuntimeHooks.ResolveNativeLibrary(typeof(EntryPoint).Assembly, name);

            AppDomain.CurrentDomain.UnhandledException += (_, e) =>
            {
                Console.WriteLine($"[TMLMono.Bootstrap] Unhandled exception (terminating={e.IsTerminating}): {e.ExceptionObject}");
                ModControlStore.FlushReport();
            };

            RegisterNativeResolvers();

            try
            {
                DetourFactory.SetCurrentFactory(_ => new InterpDetourFactory());
                Console.WriteLine("[TMLMono.Bootstrap] MonoMod.Core DetourFactory -> InterpDetourFactory");
            }
            catch (Exception ex)
            {
                Console.WriteLine($"[TMLMono.Bootstrap] DetourFactory setup warning: {ex.Message}");
            }

            TmlRuntimeHooks.InitializeSession();

            string bundleDir = ModControlStore.BundleDir;
            if (!string.IsNullOrEmpty(bundleDir) && Directory.Exists(bundleDir))
                Environment.CurrentDirectory = bundleDir;

            // Ensure FNA picks iOS ES3 & resizable/borderless window cleanly
            Environment.SetEnvironmentVariable("FNA3D_OPENGL_FORCE_ES3", "1");
            Environment.SetEnvironmentVariable("SDL_OPENGL_ES_DRIVER", "1");
            Environment.SetEnvironmentVariable("FNA_WORKAROUND_WINDOW_RESIZABLE", "1");

            string tmlPath = Path.Combine(ModControlStore.DotnetDir, "tModLoader.dll");
            if (!File.Exists(tmlPath))
                tmlPath = Path.Combine(bundleDir, "dotnet", "tModLoader.dll");
            if (!File.Exists(tmlPath))
                throw new FileNotFoundException("tModLoader.dll not found in Documents/dotnet or bundle/dotnet", tmlPath);

            TmlRuntimeHooks.ReportLoadingProgress(0.10f, "正在加载 tModLoader 核心引擎...");
            Assembly tmlAsm = AssemblyLoadContext.Default.LoadFromAssemblyPath(tmlPath);
            TmlRuntimeHooks.SetEntryAssembly(tmlAsm);
            RegisterResolverForAssembly(tmlAsm);

            Type? entryType = tmlAsm.GetType("Terraria.MonoLaunch") ?? tmlAsm.GetType("Terraria.Program");
            MethodInfo? main = entryType?.GetMethod("Main", BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static)
                ?? entryType?.GetMethod("LaunchGame", BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static);
            if (main == null)
                throw new InvalidOperationException("Terraria.MonoLaunch.Main not found in tModLoader.dll");

            string[] launchArgs = new[] { "-noupdate" };
            object?[] invokeArgs = main.GetParameters().Length == 2
                ? new object?[] { launchArgs, false }
                : new object?[] { launchArgs };

            TmlRuntimeHooks.ReportLoadingProgress(0.15f, "正在启动游戏主程序...");
            main.Invoke(null, invokeArgs);
            return 0;
        }
        catch (TargetInvocationException tie)
        {
            Exception root = tie.InnerException ?? tie;
            TmlRuntimeHooks.ReportLoadingStatus("启动异常，请点击右侧齿轮查看日志");
            Console.WriteLine($"[TMLMono.Bootstrap] FATAL inner exception: {root}");
            Console.Out.Flush();
            ModControlStore.FlushReport();
            TmlRuntimeHooks.ReportFatalError(root.ToString());
            return 1;
        }
        catch (Exception ex)
        {
            TmlRuntimeHooks.ReportLoadingStatus("启动异常，请点击右侧齿轮查看日志");
            Console.WriteLine($"[TMLMono.Bootstrap] FATAL exception: {ex}");
            Console.Out.Flush();
            ModControlStore.FlushReport();
            TmlRuntimeHooks.ReportFatalError(ex.ToString());
            return 1;
        }
    }

    private static void RegisterNativeResolvers()
    {
        RegisterResolverForAssembly(typeof(InterpDetourFactory).Assembly);
        foreach (string name in new[] { "FNA", "ReLogic", "Steamworks.NET", "MonoMod.Core", "MonoMod.Utils", "StS2Mono.Harmony", "tModLoader" })
        {
            if (AssemblyIndex.TryGetValue(name, out string? path) && File.Exists(path))
            {
                try
                {
                    Assembly loaded = AssemblyLoadContext.Default.LoadFromAssemblyPath(path);
                    RegisterResolverForAssembly(loaded);
                }
                catch (Exception ex)
                {
                    Console.WriteLine($"[TMLMono.Bootstrap] Preload/Resolver for {name} skipped: {ex.Message}");
                }
            }
        }
    }

    private static void RegisterResolverForAssembly(Assembly asm)
    {
        try
        {
            NativeLibrary.SetDllImportResolver(asm, (libName, reqAsm, _) =>
                TmlRuntimeHooks.ResolveNativeLibrary(reqAsm, libName));
        }
        catch
        {
            // Already registered or CoreLib-bound; AppDomain/ALC ResolvingUnmanagedDll covers fallback.
        }
    }

    private static void IndexDotnetAssemblies()
    {
        string[] dirs = new[]
        {
            ModControlStore.DotnetDir,
            Path.Combine(ModControlStore.BundleDir, "dotnet"),
            AppContext.BaseDirectory,
        };

        foreach (string dir in dirs)
        {
            if (string.IsNullOrWhiteSpace(dir) || !Directory.Exists(dir))
                continue;
            foreach (string dll in Directory.EnumerateFiles(dir, "*.dll", SearchOption.AllDirectories))
            {
                string simpleName = Path.GetFileNameWithoutExtension(dll);
                if (!AssemblyIndex.ContainsKey(simpleName))
                    AssemblyIndex[simpleName] = dll;
            }
        }
        Console.WriteLine($"[TMLMono.Bootstrap] Indexed {AssemblyIndex.Count} assemblies");
    }

    private static Assembly? ResolveAssembly(object? sender, ResolveEventArgs args)
    {
        try
        {
            string? name = new AssemblyName(args.Name).Name;
            if (string.IsNullOrWhiteSpace(name))
                return null;

            if (string.Equals(name, "Ionic.Zip.Reduced", StringComparison.OrdinalIgnoreCase))
                name = "DotNetZip";

            foreach (Assembly loaded in AppDomain.CurrentDomain.GetAssemblies())
            {
                if (string.Equals(loaded.GetName().Name, name, StringComparison.OrdinalIgnoreCase))
                    return loaded;
            }

            if (AssemblyIndex.TryGetValue(name, out string? path) && File.Exists(path))
                return AssemblyLoadContext.Default.LoadFromAssemblyPath(path);
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[TMLMono.Bootstrap] AssemblyResolve error for '{args.Name}': {ex.Message}");
        }
        return null;
    }
}
