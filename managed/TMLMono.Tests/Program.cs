using System.Reflection;
using System.Runtime.CompilerServices;
using Mono.Cecil;
using Mono.Cecil.Cil;
using MonoMod.Core;
using MonoMod.RuntimeDetour;
using TMLMono.GameFixes;

namespace TMLMono.Tests;

internal static class TargetSample
{
    [MethodImpl(MethodImplOptions.NoInlining)]
    public static int Add(int a, int b) => a + b;

    [MethodImpl(MethodImplOptions.NoInlining)]
    public static int Multiply(int a, int b) => a * b;
}

internal static class Program
{
    private static int Main(string[] args)
    {
        Console.WriteLine("[TMLMono.Tests] Running TMLMono self-tests...");
        TestCrashSentinel();
        TestModCompatRewriter();
        TestLoggingPathsAndHooks();

        if (args.Contains("--with-mono-detour"))
        {
            TestMonoModInterpDetour();
        }
        else
        {
            Console.WriteLine("  [SKIP] MonoMod InterpDetour test (pass --with-mono-detour under patched Mono 9)");
        }

        Console.WriteLine("[TMLMono.Tests] ALL PASSED");
        return 0;
    }

    private static void TestCrashSentinel()
    {
        string tmp = Path.Combine(Path.GetTempPath(), "tmlmono-test-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(tmp);
        Environment.SetEnvironmentVariable("TML_DOCS_DIR", tmp);
        ModControlStore.EnsureDirectories();

        File.WriteAllText(ModControlStore.EnabledJsonPath, "[\"CalamityMod\",\"MagicStorage\"]");
        ModCrashSentinel.Enter("CalamityMod", "Calamity Mod", "Mod.Load");
        var rec = ModCrashSentinel.CheckAndQuarantinePreviousCrash();
        if (rec == null || rec.ModId != "CalamityMod")
            throw new InvalidOperationException("CrashSentinel did not quarantine CalamityMod");
        if (!ModControlStore.IsQuarantined("CalamityMod"))
            throw new InvalidOperationException("ModControlStore did not mark CalamityMod quarantined");
        string enabled = File.ReadAllText(ModControlStore.EnabledJsonPath);
        if (enabled.Contains("CalamityMod", StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("CalamityMod was not removed from enabled.json");

        Directory.Delete(tmp, true);
        Console.WriteLine("  [PASS] ModCrashSentinel + enabled.json quarantine");
    }

    private static void TestModCompatRewriter()
    {
        string tmp = Path.Combine(Path.GetTempPath(), "tmlmono-rw-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(tmp);
        Environment.SetEnvironmentVariable("TML_DOCS_DIR", tmp);
        ModControlStore.EnsureDirectories();

        // Synthesize a dummy mod DLL calling user32::MessageBoxW and referencing 0Harmony 2.2.2.0
        using var asm = AssemblyDefinition.CreateAssembly(new AssemblyNameDefinition("FakeMod", new Version(1, 0)), "FakeMod.dll", ModuleKind.Dll);
        var mod = asm.MainModule;
        mod.AssemblyReferences.Add(new AssemblyNameReference("0Harmony", new Version(2, 2, 2, 0)));
        mod.AssemblyReferences.Add(new AssemblyNameReference("Ionic.Zip.Reduced", new Version(1, 9, 1, 8)));

        var t = new TypeDefinition("FakeMod", "Entry", Mono.Cecil.TypeAttributes.Public | Mono.Cecil.TypeAttributes.Class, mod.TypeSystem.Object);
        mod.Types.Add(t);
        var modRef = new ModuleReference("user32.dll");
        mod.ModuleReferences.Add(modRef);
        var pinv = new MethodDefinition("MessageBoxW",
            Mono.Cecil.MethodAttributes.Public | Mono.Cecil.MethodAttributes.Static | Mono.Cecil.MethodAttributes.PInvokeImpl,
            mod.TypeSystem.Int32);
        pinv.Parameters.Add(new ParameterDefinition(mod.TypeSystem.IntPtr));
        pinv.Parameters.Add(new ParameterDefinition(mod.TypeSystem.String));
        pinv.Parameters.Add(new ParameterDefinition(mod.TypeSystem.String));
        pinv.Parameters.Add(new ParameterDefinition(mod.TypeSystem.Int32));
        pinv.PInvokeInfo = new PInvokeInfo(PInvokeAttributes.CallConvWinapi, "MessageBoxW", modRef);
        t.Methods.Add(pinv);

        // Also synthesize a method calling Process.GetProcesses() + WorkingSet64()
        var procType = typeof(System.Diagnostics.Process);
        var getProcsRef = mod.ImportReference(procType.GetMethod("GetProcesses", Type.EmptyTypes)!);
        var getCurrRef = mod.ImportReference(procType.GetMethod("GetCurrentProcess", Type.EmptyTypes)!);
        var refreshRef = mod.ImportReference(procType.GetMethod("Refresh", Type.EmptyTypes)!);
        var getWsRef = mod.ImportReference(procType.GetProperty("WorkingSet64")!.GetGetMethod()!);
        var memCheck = new MethodDefinition("CheckMemory",
            Mono.Cecil.MethodAttributes.Public | Mono.Cecil.MethodAttributes.Static,
            mod.TypeSystem.Int64);
        var ilMem = memCheck.Body.GetILProcessor();
        ilMem.Emit(OpCodes.Call, getProcsRef);
        ilMem.Emit(OpCodes.Pop);
        ilMem.Emit(OpCodes.Call, getCurrRef);
        ilMem.Emit(OpCodes.Dup);
        ilMem.Emit(OpCodes.Callvirt, refreshRef);
        ilMem.Emit(OpCodes.Callvirt, getWsRef);
        ilMem.Emit(OpCodes.Ret);
        t.Methods.Add(memCheck);

        using var ms = new MemoryStream();
        asm.Write(ms);
        CompatRewriteResult res = ModCompatRewriter.PrepareAssemblyFromBytes("FakeMod", "FakeMod.dll", ms.ToArray());
        if (!res.WasRewritten || !File.Exists(res.LoadedPath))
            throw new InvalidOperationException("ModCompatRewriter did not rewrite FakeMod");
        if (!res.LoadedPath.Replace('\\', '/').Contains("/mods/.tmlcompat_cache/", StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException($"Rewritten path not under /mods/: {res.LoadedPath}");

        using var rewritten = AssemblyDefinition.ReadAssembly(res.LoadedPath);
        if (rewritten.MainModule.AssemblyReferences.Any(a => a.Name == "Ionic.Zip.Reduced"))
            throw new InvalidOperationException("Ionic.Zip.Reduced reference was not rewritten");
        if (rewritten.MainModule.AssemblyReferences.First(a => a.Name == "0Harmony").Version != new Version(2, 4, 2, 0))
            throw new InvalidOperationException("0Harmony version was not unified to 2.4.2.0");
        MethodDefinition msgBox = rewritten.MainModule.GetType("FakeMod.Entry").Methods.First(m => m.Name == "MessageBoxW");
        if (msgBox.IsPInvokeImpl || msgBox.HasPInvokeInfo || !msgBox.HasBody)
            throw new InvalidOperationException($"MessageBoxW PInvoke was not cleanly stubbed (IsPInvoke={msgBox.IsPInvokeImpl}, HasPInvoke={msgBox.HasPInvokeInfo}, HasBody={msgBox.HasBody})");
        MethodDefinition memCheckRewritten = rewritten.MainModule.GetType("FakeMod.Entry").Methods.First(m => m.Name == "CheckMemory");
        var rewrittenCalls = memCheckRewritten.Body.Instructions
            .Where(i => i.Operand is MethodReference)
            .Select(i => ((MethodReference)i.Operand).FullName)
            .ToList();
        if (!rewrittenCalls.Any(s => s.Contains("SafeGetProcesses")) ||
            !rewrittenCalls.Any(s => s.Contains("NoOpProcessRefresh")) ||
            !rewrittenCalls.Any(s => s.Contains("SafeGetProcessMemoryBytes")))
            throw new InvalidOperationException("Process memory APIs were not rewritten in mod IL: " + string.Join("; ", rewrittenCalls));

        Directory.Delete(tmp, true);
        Console.WriteLine("  [PASS] ModCompatRewriter (P/Invoke + Process memory + 0Harmony + DotNetZip + cache path)");
    }

    private static void TestLoggingPathsAndHooks()
    {
        string tmp = Path.Combine(Path.GetTempPath(), "tmlmono-logs-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(tmp);
        Environment.SetEnvironmentVariable("TML_DOCS_DIR", tmp);

        string saveRoot = TmlRuntimeHooks.GetSaveRootDir();
        string logDir = TmlRuntimeHooks.GetLogDir();
        string archiveDir = TmlRuntimeHooks.GetLogArchiveDir();

        if (!logDir.Replace('\\', '/').EndsWith("/Terraria/tModLoader/Logs", StringComparison.Ordinal))
            throw new InvalidOperationException($"Unexpected logDir: {logDir}");
        if (!archiveDir.Replace('\\', '/').EndsWith("/Terraria/tModLoader/Logs/Old", StringComparison.Ordinal))
            throw new InvalidOperationException($"Unexpected archiveDir: {archiveDir}");
        if (!Directory.Exists(saveRoot) || !Directory.Exists(logDir) || !Directory.Exists(archiveDir))
            throw new InvalidOperationException("Log/Archive directories were not created");

        TmlRuntimeHooks.SetEntryAssembly(typeof(Program).Assembly);
        if (TmlRuntimeHooks.GetEntryAssembly() != typeof(Program).Assembly)
            throw new InvalidOperationException("SetEntryAssembly / GetEntryAssembly mismatch");
        TmlRuntimeHooks.LogFatalException("smoke fatal context", new InvalidOperationException("smoke inner"));
        TmlRuntimeHooks.ReportFatalError("smoke fatal hook check");
        TmlRuntimeHooks.NotifyGameLoopStarted();
        if (!TmlRuntimeHooks.StartupCompleted)
            throw new InvalidOperationException("NotifyGameLoopStarted did not set StartupCompleted");
        TmlRuntimeHooks.ReportLoadingProgress(0.34f, "should be suppressed after loop start");

        int w = 800, h = 720, maxW = 1920, maxH = 1200;
        bool fs = true;
        TmlRuntimeHooks.ApplyInitialIOSDisplayConfig(ref w, ref h, ref fs, ref maxW, ref maxH);
        if (MobileTouchController.ShouldSyncResolution(w, h, out _, out _))
            throw new InvalidOperationException("ShouldSyncResolution should be false on non-iOS host");

        Directory.Delete(tmp, true);
        Console.WriteLine("  [PASS] Logging/Archive paths + EntryAssembly + StartupCompleted + DisplaySync hooks");
    }

    private static void TestMonoModInterpDetour()
    {
        DetourFactory.SetCurrentFactory(_ => new InterpDetourFactory());

        MethodInfo addMethod = typeof(TargetSample).GetMethod(nameof(TargetSample.Add))!;
        using (var hook = new Hook(addMethod, (Func<int, int, int> orig, int a, int b) => orig(a, b) + 100))
        {
            int val = TargetSample.Add(3, 4);
            if (val != 107)
                throw new InvalidOperationException($"Hook expected 107, got {val}");
        }
        if (TargetSample.Add(3, 4) != 7)
            throw new InvalidOperationException("Hook Undo failed");

        MethodInfo mulMethod = typeof(TargetSample).GetMethod(nameof(TargetSample.Multiply))!;
        using (var ilHook = new ILHook(mulMethod, il =>
        {
            var c = new MonoMod.Cil.ILCursor(il);
            c.GotoNext(i => i.OpCode == OpCodes.Mul);
            c.Next!.OpCode = OpCodes.Add;
        }))
        {
            int val = TargetSample.Multiply(5, 6);
            if (val != 11)
                throw new InvalidOperationException($"ILHook expected 11, got {val}");
        }

        Console.WriteLine("  [PASS] InterpDetourFactory (Hook + orig + Undo + ILHook)");
    }
}
