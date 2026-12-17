// Build-time & local-packaging Mono.Cecil patcher for tModLoader (1.4.4.9 / v2026.10.3.1) on iOS.
// Usage:
//   TMLMono.Patcher patch-all <tmlDir> <TMLMono.GameFixes.dll> <outDotnetDir>

using Mono.Cecil;
using Mono.Cecil.Cil;
using Mono.Cecil.Rocks;
using MethodBody = Mono.Cecil.Cil.MethodBody;

namespace TMLMono.Patcher;

internal static class Program
{
    private static int Main(string[] args)
    {
        if (args.Length == 4 && args[0] == "patch-all")
        {
            return PatchAll(args[1], args[2], args[3]);
        }

        if (args.Length >= 3 && args[0] == "transcode-xnb")
        {
            return RunTranscodeXnb(args);
        }

        Console.Error.WriteLine("Usage: TMLMono.Patcher patch-all <tmlExtractedDir> <TMLMono.GameFixes.dll> <outDotnetDir>");
        Console.Error.WriteLine("       TMLMono.Patcher transcode-xnb <FNA.dll> [--cache <cacheDir>] <contentDir> [<contentDir>...]");
        return 2;
    }

    private static int RunTranscodeXnb(string[] args)
    {
        string fnaDll = args[1];
        string? cacheDir = null;
        List<string> dirs = new();
        for (int i = 2; i < args.Length; i++)
        {
            if (args[i] == "--cache" && i + 1 < args.Length)
            {
                cacheDir = args[++i];
                continue;
            }
            dirs.Add(args[i]);
        }

        if (dirs.Count == 0)
        {
            Console.Error.WriteLine("No content directories supplied to transcode-xnb.");
            return 2;
        }

        XnbTranscodeStats stats = XnbTranscoder.TranscodeDirectories(fnaDll, dirs, cacheDir);
        Console.WriteLine(
            $"[XnbTranscoder] total={stats.TotalFiles} lz4={stats.TranscodedToLz4} uncompressed={stats.StoredUncompressed} skipped={stats.SkippedNonLzx} cacheHits={stats.CacheHits} before={stats.BytesBefore / 1048576.0:F2}MB after={stats.BytesAfter / 1048576.0:F2}MB");
        return 0;
    }

    private static int PatchAll(string tmlDir, string fixesPath, string outDir)
    {
        if (!Directory.Exists(tmlDir))
            throw new DirectoryNotFoundException($"tModLoader dir not found: {tmlDir}");
        if (!File.Exists(fixesPath))
            throw new FileNotFoundException("TMLMono.GameFixes.dll not found", fixesPath);

        Directory.CreateDirectory(outDir);

        using var resolver = new TolerantResolver();
        resolver.AddSearchDirectory(tmlDir);
        resolver.AddSearchDirectory(Path.GetDirectoryName(Path.GetFullPath(fixesPath))!);
        string libsDir = Path.Combine(tmlDir, "Libraries");
        if (Directory.Exists(libsDir))
        {
            foreach (string sub in Directory.EnumerateDirectories(libsDir, "*", SearchOption.AllDirectories))
                resolver.AddSearchDirectory(sub);
        }

        using var fixesAsm = AssemblyDefinition.ReadAssembly(fixesPath, new ReaderParameters { AssemblyResolver = resolver, InMemory = true });
        ModuleDefinition fixesMod = fixesAsm.MainModule;

        string mmCoreSrc = FindLib(tmlDir, "MonoMod.Core.dll");
        string relogicSrc = FindLib(tmlDir, "ReLogic.dll");
        string fnaSrc = FindLib(tmlDir, "FNA.dll");
        string swSrc = FindLib(tmlDir, "Steamworks.NET.dll");
        string tmlSrc = Path.Combine(tmlDir, "tModLoader.dll");

        PatchMonoModCore(mmCoreSrc, fixesMod, Path.Combine(outDir, "MonoMod.Core.dll"), resolver);
        PatchReLogic(relogicSrc, fixesMod, Path.Combine(outDir, "ReLogic.dll"), resolver);
        PatchFna(fnaSrc, fixesMod, Path.Combine(outDir, "FNA.dll"), resolver);
        PatchSteamworks(swSrc, fixesMod, Path.Combine(outDir, "Steamworks.NET.dll"), resolver);
        PatchTModLoader(tmlSrc, fixesMod, Path.Combine(outDir, "tModLoader.dll"), resolver);

        return 0;
    }

    private static string FindLib(string tmlDir, string fileName)
    {
        var candidates = Directory.EnumerateFiles(tmlDir, fileName, SearchOption.AllDirectories)
            .Where(p => !p.Contains($"{Path.DirectorySeparatorChar}Native{Path.DirectorySeparatorChar}", StringComparison.OrdinalIgnoreCase))
            .OrderBy(p => p.Contains($"{Path.DirectorySeparatorChar}runtimes{Path.DirectorySeparatorChar}osx{Path.DirectorySeparatorChar}", StringComparison.OrdinalIgnoreCase) ? 0
                : p.Contains($"{Path.DirectorySeparatorChar}runtimes{Path.DirectorySeparatorChar}linux{Path.DirectorySeparatorChar}", StringComparison.OrdinalIgnoreCase) ? 1
                : p.Contains($"{Path.DirectorySeparatorChar}runtimes{Path.DirectorySeparatorChar}", StringComparison.OrdinalIgnoreCase) ? 2 : 3)
            .ToList();

        foreach (string p in candidates)
        {
            try
            {
                using var m = ModuleDefinition.ReadModule(p);
                bool isRef = m.Assembly.CustomAttributes.Any(a =>
                    a.AttributeType.FullName == "System.Runtime.CompilerServices.ReferenceAssemblyAttribute");
                if (!isRef)
                    return p;
            }
            catch
            {
            }
        }

        string? hit = candidates.FirstOrDefault();
        if (hit == null)
            throw new FileNotFoundException($"Required tModLoader library not found: {fileName}", fileName);
        return hit;
    }

    // ---- 1. MonoMod.Core.dll: use InterpDetourFactory directly without PlatformTriple ----
    private static void PatchMonoModCore(string srcPath, ModuleDefinition fixesMod, string dstPath, TolerantResolver resolver)
    {
        Console.WriteLine($"[Patcher] Patching MonoMod.Core.dll -> {dstPath}");
        using var asm = AssemblyDefinition.ReadAssembly(srcPath, new ReaderParameters { AssemblyResolver = resolver, InMemory = true });
        ModuleDefinition mod = asm.MainModule;

        TypeDefinition factoryCtorTarget = fixesMod.GetType("TMLMono.GameFixes.InterpDetourFactory")
            ?? throw new InvalidOperationException("InterpDetourFactory not found");
        MethodDefinition interpFactoryCtor = factoryCtorTarget.Methods.First(m => m.Name == ".ctor" && m.Parameters.Count == 0);
        MethodReference importedCtor = mod.ImportReference(interpFactoryCtor);

        TypeDefinition dfType = mod.GetType("MonoMod.Core.DetourFactory")
            ?? throw new InvalidOperationException("MonoMod.Core.DetourFactory not found");
        MethodDefinition dfCctor = dfType.Methods.First(m => m.Name == ".cctor");
        FieldDefinition defaultField = dfType.Fields.First(f => f.Name == "<Default>k__BackingField");
        FieldDefinition currentField = dfType.Fields.First(f => f.Name == "<Current>k__BackingField");
        FieldDefinition lockField = dfType.Fields.First(f => f.Name == "currentLock");
        MethodReference objCtor = mod.ImportReference(typeof(object).GetConstructor(Type.EmptyTypes)!);

        dfCctor.Body.Instructions.Clear();
        dfCctor.Body.ExceptionHandlers.Clear();
        dfCctor.Body.Variables.Clear();
        dfCctor.Body.InitLocals = false;
        ILProcessor il = dfCctor.Body.GetILProcessor();
        il.Emit(OpCodes.Newobj, importedCtor);
        il.Emit(OpCodes.Dup);
        il.Emit(OpCodes.Stsfld, defaultField);
        il.Emit(OpCodes.Stsfld, currentField);
        il.Emit(OpCodes.Newobj, objCtor);
        il.Emit(OpCodes.Stsfld, lockField);
        il.Emit(OpCodes.Ret);
        Console.WriteLine("  MonoMod.Core.dll: DetourFactory..cctor -> InterpDetourFactory");

        // Also guard PlatformTriple.CreateCurrentSystem() against NotImplementedException for OSKind.IOS
        TypeDefinition? ptType = mod.GetType("MonoMod.Core.Platforms.PlatformTriple");
        MethodDefinition? createSys = ptType?.Methods.FirstOrDefault(m => m.Name == "CreateCurrentSystem");
        TypeDefinition? macSys = mod.GetType("MonoMod.Core.Platforms.Systems.MacOSSystem");
        MethodDefinition? macCtor = macSys?.Methods.FirstOrDefault(m => m.Name == ".ctor" && m.Parameters.Count == 0);
        if (createSys != null && createSys.HasBody && macCtor != null)
        {
            TypeReference osKindType = mod.ImportReference(
                createSys.Body.Instructions
                    .Select(i => i.Operand as MethodReference)
                    .FirstOrDefault(r => r?.Name == "get_OS")?.ReturnType
                ?? throw new InvalidOperationException("OSKind return type not found"));
            _ = osKindType;
            // Replace `throw NotImplementedException` inside CreateCurrentSystem with `newobj MacOSSystem; ret`
            int patched = 0;
            createSys.Body.SimplifyMacros();
            var instrs = createSys.Body.Instructions.ToList();
            for (int i = 0; i < instrs.Count; i++)
            {
                if (instrs[i].OpCode == OpCodes.Newobj && instrs[i].Operand is MethodReference mr
                    && mr.DeclaringType.FullName == "System.NotImplementedException"
                    && i + 1 < instrs.Count && instrs[i + 1].OpCode == OpCodes.Throw)
                {
                    instrs[i].Operand = macCtor;
                    instrs[i + 1].OpCode = OpCodes.Ret;
                    instrs[i + 1].Operand = null;
                    patched++;
                }
            }
            createSys.Body.OptimizeMacros();
            Console.WriteLine($"  MonoMod.Core.dll: PlatformTriple.CreateCurrentSystem iOS fallback ({patched} site(s))");
        }

        resolver.SynthesizeMissing(mod);
        asm.Write(dstPath);
    }

    // ---- 2. ReLogic.dll: iOS StoragePath, Clipboard, and safe desktop P/Invokes ----
    private static void PatchReLogic(string srcPath, ModuleDefinition fixesMod, string dstPath, TolerantResolver resolver)
    {
        Console.WriteLine($"[Patcher] Patching ReLogic.dll -> {dstPath}");
        using var asm = AssemblyDefinition.ReadAssembly(srcPath, new ReaderParameters { AssemblyResolver = resolver, InMemory = true });
        ModuleDefinition mod = asm.MainModule;

        TypeDefinition hooksType = RequireType(fixesMod, "TMLMono.GameFixes.TmlRuntimeHooks");
        TypeDefinition stubsType = RequireType(fixesMod, "TMLMono.GameFixes.CompatDesktopStubs");
        TypeDefinition storeType = RequireType(fixesMod, "TMLMono.GameFixes.ModControlStore");

        MethodReference getDocs = mod.ImportReference(RequireMethod(storeType, "get_DocumentsDir", 0));
        foreach (string ns in new[] { "ReLogic.OS.Linux.PathService", "ReLogic.OS.OSX.PathService" })
        {
            TypeDefinition? ps = mod.GetType(ns);
            MethodDefinition? getStorage = ps?.Methods.FirstOrDefault(m => m.Name == "GetStoragePath" && m.Parameters.Count == 0);
            if (getStorage != null && getStorage.HasBody)
            {
                ClearAndEmitReturn(getStorage, getDocs);
                Console.WriteLine($"  ReLogic.dll: {ns}.GetStoragePath -> DocumentsDir");
            }
        }

        MethodReference getClip = mod.ImportReference(RequireMethod(stubsType, "GetClipboardText", 0));
        MethodReference setClip = mod.ImportReference(RequireMethod(stubsType, "SetClipboardText", 1));
        foreach (string ns in new[] { "ReLogic.OS.Linux.Clipboard", "ReLogic.OS.OSX.Clipboard" })
        {
            TypeDefinition? cb = mod.GetType(ns);
            MethodDefinition? gc = cb?.Methods.FirstOrDefault(m => m.Name == "GetClipboard" && m.Parameters.Count == 0);
            if (gc != null && gc.HasBody)
            {
                ClearAndEmitReturn(gc, getClip);
                Console.WriteLine($"  ReLogic.dll: {ns}.GetClipboard -> UIPasteboard");
            }
            MethodDefinition? sc = cb?.Methods.FirstOrDefault(m => m.Name == "SetClipboard" && m.Parameters.Count == 1);
            if (sc != null && sc.HasBody)
            {
                var body = sc.Body;
                body.Instructions.Clear();
                body.ExceptionHandlers.Clear();
                body.Variables.Clear();
                body.InitLocals = false;
                ILProcessor il = body.GetILProcessor();
                il.Emit(OpCodes.Ldarg_1);
                il.Emit(OpCodes.Call, setClip);
                il.Emit(OpCodes.Ret);
                Console.WriteLine($"  ReLogic.dll: {ns}.SetClipboard -> UIPasteboard");
            }
        }

        int pInvokes = StubDesktopPInvokes(mod, stubsType, extraModules: new[] { "Foundation" });
        int entryCalls = RedirectEntryAssemblyCalls(mod, hooksType);
        OptimizationPatches.PatchReLogicDeferredFonts(mod, fixesMod);
        Console.WriteLine($"  ReLogic.dll: stubbed {pInvokes} desktop/OSX P/Invokes, EntryAssembly calls={entryCalls}");

        resolver.SynthesizeMissing(mod);
        asm.Write(dstPath);
    }

    // ---- 3. FNA.dll: iOS SDL/GLES3 stability ----
    private static void PatchFna(string srcPath, ModuleDefinition fixesMod, string dstPath, TolerantResolver resolver)
    {
        Console.WriteLine($"[Patcher] Patching FNA.dll -> {dstPath}");
        using var asm = AssemblyDefinition.ReadAssembly(srcPath, new ReaderParameters { AssemblyResolver = resolver, InMemory = true });
        ModuleDefinition mod = asm.MainModule;

        // Guard SDL2_FNAPlatform.ShowRuntimeError so errors always appear in console/bridge.log cleanly
        TypeDefinition? platType = mod.GetType("Microsoft.Xna.Framework.SDL2_FNAPlatform");
        MethodDefinition? showErr = platType?.Methods.FirstOrDefault(m => m.Name == "ShowRuntimeError" && m.Parameters.Count == 2);
        if (showErr != null && showErr.HasBody)
        {
            MethodReference writeLine2 = mod.ImportReference(typeof(Console).GetMethod("WriteLine", new[] { typeof(string), typeof(object), typeof(object) })!);
            showErr.Body.SimplifyMacros();
            ILProcessor il = showErr.Body.GetILProcessor();
            Instruction first = showErr.Body.Instructions[0];
            il.InsertBefore(first, il.Create(OpCodes.Ldstr, "[FNA RuntimeError] {0}: {1}"));
            il.InsertBefore(first, il.Create(OpCodes.Ldarg_0));
            il.InsertBefore(first, il.Create(OpCodes.Ldarg_1));
            il.InsertBefore(first, il.Create(OpCodes.Call, writeLine2));
            showErr.Body.OptimizeMacros();
            Console.WriteLine("  FNA.dll: SDL2_FNAPlatform.ShowRuntimeError logs to stdout");
        }

        // Stub emscripten_* P/Invokes if present so static analysis stays clean
        TypeDefinition stubsType = RequireType(fixesMod, "TMLMono.GameFixes.CompatDesktopStubs");
        TypeDefinition hooksType = RequireType(fixesMod, "TMLMono.GameFixes.TmlRuntimeHooks");
        int pInvokes = StubDesktopPInvokes(mod, stubsType, extraModules: new[] { "__Native" });
        int entryCalls = RedirectEntryAssemblyCalls(mod, hooksType);
        OptimizationPatches.PatchFnaLz4Xnb(mod, fixesMod);
        Console.WriteLine($"  FNA.dll: stubbed {pInvokes} non-iOS P/Invokes, EntryAssembly calls={entryCalls}");

        resolver.SynthesizeMissing(mod);
        asm.Write(dstPath);
    }

    // ---- 3b. Steamworks.NET.dll: stub native steam_api P/Invokes cleanly for iOS ----
    private static void PatchSteamworks(string srcPath, ModuleDefinition fixesMod, string dstPath, TolerantResolver resolver)
    {
        Console.WriteLine($"[Patcher] Patching Steamworks.NET.dll -> {dstPath}");
        using var asm = AssemblyDefinition.ReadAssembly(srcPath, new ReaderParameters { AssemblyResolver = resolver, InMemory = true });
        ModuleDefinition mod = asm.MainModule;
        TypeDefinition stubsType = RequireType(fixesMod, "TMLMono.GameFixes.CompatDesktopStubs");
        int pInvokes = StubDesktopPInvokes(mod, stubsType, extraModules: new[] { "steam_api", "steam_api64", "libsteam_api", "sdkencryptedappticket" });
        Console.WriteLine($"  Steamworks.NET.dll: stubbed {pInvokes} native Steamworks P/Invokes");
        resolver.SynthesizeMissing(mod);
        asm.Write(dstPath);
    }

    // ---- 4. tModLoader.dll: InstallVerifier, SavePath, Vanilla Content, ModLoadContext, Workshop, Touch/FPS ----
    private static void PatchTModLoader(string srcPath, ModuleDefinition fixesMod, string dstPath, TolerantResolver resolver)
    {
        Console.WriteLine($"[Patcher] Patching tModLoader.dll -> {dstPath}");
        using var asm = AssemblyDefinition.ReadAssembly(srcPath, new ReaderParameters { AssemblyResolver = resolver, InMemory = true });
        ModuleDefinition mod = asm.MainModule;

        TypeDefinition hooksType = RequireType(fixesMod, "TMLMono.GameFixes.TmlRuntimeHooks");
        TypeDefinition stubsType = RequireType(fixesMod, "TMLMono.GameFixes.CompatDesktopStubs");
        TypeDefinition touchType = RequireType(fixesMod, "TMLMono.GameFixes.MobileTouchController");

        // 4.1 Terraria.MonoLaunch.get_NativePlatformDir() -> "iOS"
        TypeDefinition monoLaunch = mod.GetType("Terraria.MonoLaunch")
            ?? throw new InvalidOperationException("Terraria.MonoLaunch not found");
        MethodDefinition getPlatDir = monoLaunch.Methods.First(m => m.Name == "get_NativePlatformDir");
        ClearAndEmitReturnString(getPlatDir, "iOS");
        Console.WriteLine("  tModLoader.dll: MonoLaunch.NativePlatformDir -> \"iOS\"");

        // 4.2 Terraria.MonoLaunch.ResolveNativeLibrary -> TmlRuntimeHooks.ResolveNativeLibrary
        MethodDefinition resolveNative = monoLaunch.Methods.First(m => m.Name == "ResolveNativeLibrary" && m.Parameters.Count == 2);
        MethodReference hookResolveNative = mod.ImportReference(RequireMethod(hooksType, "ResolveNativeLibrary", 2));
        {
            var body = resolveNative.Body;
            body.Instructions.Clear();
            body.ExceptionHandlers.Clear();
            body.Variables.Clear();
            body.InitLocals = false;
            ILProcessor il = body.GetILProcessor();
            il.Emit(OpCodes.Ldarg_0);
            il.Emit(OpCodes.Ldarg_1);
            il.Emit(OpCodes.Call, hookResolveNative);
            il.Emit(OpCodes.Ret);
            Console.WriteLine("  tModLoader.dll: MonoLaunch.ResolveNativeLibrary -> TmlRuntimeHooks.ResolveNativeLibrary");
        }

        // 4.3 InstallVerifier.cctor + Startup + DetectPlatform + CheckSteam/CheckGoG -> iOS GoG mode
        //     Without patching .cctor(), CLR triggers UnknownVerificationOS (IsOSPlatform checks Win/OSX/Linux only) before Startup() executes.
        TypeDefinition installVerifier = mod.GetType("Terraria.ModLoader.Engine.InstallVerifier")
            ?? throw new InvalidOperationException("InstallVerifier not found");
        FieldDefinition distPlatField = installVerifier.Fields.First(f => f.Name == "DistributionPlatform");
        FieldDefinition vanillaExeField = installVerifier.Fields.First(f => f.Name == "vanillaExePath");
        MethodReference getVanillaDir = mod.ImportReference(RequireMethod(hooksType, "GetVanillaInstallDir", 0));
        MethodReference pathCombine3 = mod.ImportReference(typeof(Path).GetMethod("Combine", new[] { typeof(string), typeof(string), typeof(string) })!);
        TypeReference byteType = mod.TypeSystem.Byte;

        static ILProcessor ResetBody(MethodDefinition method)
        {
            var body = method.Body;
            body.Instructions.Clear();
            body.ExceptionHandlers.Clear();
            body.Variables.Clear();
            body.InitLocals = false;
            return body.GetILProcessor();
        }

        void EmitGoGBundleConfig(ILProcessor il)
        {
            il.Emit(OpCodes.Ldc_I4_2); // DistributionPlatform.GoG
            il.Emit(OpCodes.Stsfld, distPlatField);
            il.Emit(OpCodes.Call, getVanillaDir);
            il.Emit(OpCodes.Ldstr, "Vanilla");
            il.Emit(OpCodes.Ldstr, "Terraria.exe");
            il.Emit(OpCodes.Call, pathCombine3);
            il.Emit(OpCodes.Stsfld, vanillaExeField);
            il.Emit(OpCodes.Ret);
        }

        MethodDefinition? ivCctor = installVerifier.Methods.FirstOrDefault(m => m.Name == ".cctor");
        if (ivCctor != null)
        {
            ILProcessor il = ResetBody(ivCctor);
            foreach (var (fieldName, value) in new[]
            {
                ("VanillaExe", "Terraria.exe"),
                ("CheckExe", "Terraria_v1.4.5.8.exe"),
                ("steamAPIPath", "libsteam_api.dylib"),
                ("vanillaSteamAPI", "libsteam_api.dylib"),
            })
            {
                il.Emit(OpCodes.Ldstr, value);
                il.Emit(OpCodes.Stsfld, installVerifier.Fields.First(f => f.Name == fieldName));
            }
            il.Emit(OpCodes.Ldc_I4_1);
            il.Emit(OpCodes.Stsfld, installVerifier.Fields.First(f => f.Name == "IsSteamUnsupported"));
            foreach (string hashField in new[] { "steamAPIHash", "gogHash", "steamHash" })
            {
                il.Emit(OpCodes.Ldc_I4_0);
                il.Emit(OpCodes.Newarr, byteType);
                il.Emit(OpCodes.Stsfld, installVerifier.Fields.First(f => f.Name == hashField));
            }
            EmitGoGBundleConfig(il);
            Console.WriteLine("  tModLoader.dll: InstallVerifier..cctor -> iOS GoG defaults (bypass UnknownVerificationOS)");
        }

        MethodDefinition ivStartup = installVerifier.Methods.First(m => m.Name == "Startup" && m.Parameters.Count == 0);
        EmitGoGBundleConfig(ResetBody(ivStartup));
        Console.WriteLine("  tModLoader.dll: InstallVerifier.Startup -> GoG mode pointing to <AppBundle>/Vanilla/Terraria.exe");

        MethodDefinition? detectPlat = installVerifier.Methods.FirstOrDefault(m => m.Name == "DetectPlatform" && m.Parameters.Count == 1);
        if (detectPlat != null)
        {
            ILProcessor il = ResetBody(detectPlat);
            il.Emit(OpCodes.Ldarg_0);
            il.Emit(OpCodes.Ldstr, "iOS GoG Bundle");
            il.Emit(OpCodes.Stind_Ref);
            il.Emit(OpCodes.Ldc_I4_2); // DistributionPlatform.GoG
            il.Emit(OpCodes.Ret);
            Console.WriteLine("  tModLoader.dll: InstallVerifier.DetectPlatform -> GoG");
        }

        foreach (string verifyMethod in new[] { "CheckSteam", "CheckGoG" })
        {
            MethodDefinition? vm = installVerifier.Methods.FirstOrDefault(m => m.Name == verifyMethod && m.Parameters.Count == 0);
            if (vm != null)
            {
                ResetBody(vm).Emit(OpCodes.Ret);
                Console.WriteLine($"  tModLoader.dll: InstallVerifier.{verifyMethod} -> no-op");
            }
        }

        // 4.3b SteamedWraps.Initialize & CoreSocialModule.Initialize -> safe offline iOS stubs (Steam Workshop handled by SwiftSteam)
        TypeDefinition? swrapsType = mod.GetType("Terraria.Social.Steam.SteamedWraps");
        MethodDefinition? swInit = swrapsType?.Methods.FirstOrDefault(m => m.Name == "Initialize" && m.Parameters.Count == 0);
        MethodDefinition? initModTags = swrapsType?.Methods.FirstOrDefault(m => m.Name == "InitializeModTags" && m.Parameters.Count == 0);
        MethodDefinition? setSteamAvail = swrapsType?.Methods.FirstOrDefault(m => m.Name == "set_SteamAvailable" && m.Parameters.Count == 1);
        MethodDefinition? setSteamClient = swrapsType?.Methods.FirstOrDefault(m => m.Name == "set_SteamClient" && m.Parameters.Count == 1);
        if (swInit != null && initModTags != null && setSteamAvail != null && setSteamClient != null)
        {
            var body = swInit.Body;
            body.Instructions.Clear();
            body.ExceptionHandlers.Clear();
            body.Variables.Clear();
            body.InitLocals = false;
            ILProcessor il = body.GetILProcessor();
            il.Emit(OpCodes.Call, initModTags);
            il.Emit(OpCodes.Ldc_I4_0);
            il.Emit(OpCodes.Call, setSteamAvail);
            il.Emit(OpCodes.Ldc_I4_0);
            il.Emit(OpCodes.Call, setSteamClient);
            il.Emit(OpCodes.Ret);
            Console.WriteLine("  tModLoader.dll: SteamedWraps.Initialize -> safe iOS mode (SwiftSteam active)");
        }

        TypeDefinition? coreSocial = mod.GetType("Terraria.Social.Steam.CoreSocialModule");
        MethodDefinition? csInit = coreSocial?.Methods.FirstOrDefault(m => m.Name == "Initialize" && m.Parameters.Count == 0);
        if (csInit != null && csInit.HasBody)
        {
            MakeVoidNoOp(csInit);
            Console.WriteLine("  tModLoader.dll: CoreSocialModule.Initialize -> no-op");
        }

        // 4.4 Steam.GetSteamTerrariaInstallDir -> Path.Combine(TmlRuntimeHooks.GetVanillaInstallDir(), "Vanilla")
        //     so Vanilla/Content holds 1.4.6.2 Content and ./Content holds tModLoader's override Content!
        TypeDefinition steamEngine = mod.GetType("Terraria.ModLoader.Engine.Steam")
            ?? throw new InvalidOperationException("Terraria.ModLoader.Engine.Steam not found");
        MethodDefinition getSteamDir = steamEngine.Methods.First(m => m.Name == "GetSteamTerrariaInstallDir" && m.Parameters.Count == 0);
        MethodReference pathCombine2 = mod.ImportReference(typeof(Path).GetMethod("Combine", new[] { typeof(string), typeof(string) })!);
        {
            var body = getSteamDir.Body;
            body.Instructions.Clear();
            body.ExceptionHandlers.Clear();
            body.Variables.Clear();
            body.InitLocals = false;
            ILProcessor il = body.GetILProcessor();
            il.Emit(OpCodes.Call, getVanillaDir);
            il.Emit(OpCodes.Ldstr, "Vanilla");
            il.Emit(OpCodes.Call, pathCombine2);
            il.Emit(OpCodes.Ret);
            Console.WriteLine("  tModLoader.dll: Steam.GetSteamTerrariaInstallDir -> <AppBundle>/Vanilla");
        }

        // 4.5 Program.SetSavePath -> Documents/Terraria (+ SavePathShared = Documents/Terraria)
        TypeDefinition progType = mod.GetType("Terraria.Program")
            ?? throw new InvalidOperationException("Terraria.Program not found");
        MethodDefinition setSavePath = progType.Methods.First(m => m.Name == "SetSavePath" && m.Parameters.Count == 0);
        FieldDefinition savePathField = progType.Fields.First(f => f.Name == "SavePath");
        MethodDefinition setSaveShared = progType.Methods.First(m => m.Name == "set_SavePathShared" && m.Parameters.Count == 1);
        MethodReference getSaveRoot = mod.ImportReference(RequireMethod(hooksType, "GetSaveRootDir", 0));
        {
            var body = setSavePath.Body;
            body.Instructions.Clear();
            body.ExceptionHandlers.Clear();
            body.Variables.Clear();
            body.InitLocals = false;
            ILProcessor il = body.GetILProcessor();
            il.Emit(OpCodes.Call, getSaveRoot);
            il.Emit(OpCodes.Dup);
            il.Emit(OpCodes.Stsfld, savePathField);
            il.Emit(OpCodes.Call, setSaveShared);
            il.Emit(OpCodes.Ret);
            Console.WriteLine("  tModLoader.dll: Program.SetSavePath -> Documents/Terraria");
        }

        // 4.5b Logging..cctor -> redirect LogDir from relative "tModLoader-Logs" to Documents/Terraria/tModLoader/Logs
        {
            TypeDefinition loggingType = RequireType(mod, "Terraria.ModLoader.Logging");
            MethodDefinition loggingCctor = RequireMethod(loggingType, ".cctor", 0);
            MethodReference getLogDir = mod.ImportReference(RequireMethod(hooksType, "GetLogDir", 0));
            bool patchedLogDir = false;
            var instrs = loggingCctor.Body.Instructions;
            for (int i = 0; i + 1 < instrs.Count; i++)
            {
                if (instrs[i].OpCode == OpCodes.Ldstr &&
                    instrs[i].Operand is string s &&
                    s == "tModLoader-Logs" &&
                    instrs[i + 1].OpCode == OpCodes.Stsfld &&
                    instrs[i + 1].Operand is FieldReference fr &&
                    fr.Name == "LogDir")
                {
                    instrs[i].OpCode = OpCodes.Call;
                    instrs[i].Operand = getLogDir;
                    patchedLogDir = true;
                    break;
                }
            }
            if (!patchedLogDir)
                throw new InvalidOperationException("Failed to locate LogDir = \"tModLoader-Logs\" in Terraria.ModLoader.Logging..cctor");
            Console.WriteLine("  tModLoader.dll: Logging.LogDir -> Documents/Terraria/tModLoader/Logs");
        }

        // 4.5c ErrorReporting.FatalExit(string) & FatalExit(string, Exception) -> log full exception + native iOS alert before exit
        {
            TypeDefinition errType = RequireType(mod, "Terraria.ModLoader.Engine.ErrorReporting");
            MethodDefinition fatalExit = errType.Methods.First(m =>
                m.Name == "FatalExit" && m.Parameters.Count == 1 && m.Parameters[0].ParameterType.FullName == "System.String");
            MethodReference reportFatal = mod.ImportReference(RequireMethod(hooksType, "ReportFatalError", 1));
            fatalExit.Body.SimplifyMacros();
            ILProcessor il = fatalExit.Body.GetILProcessor();
            Instruction? exitCall = fatalExit.Body.Instructions.FirstOrDefault(ins =>
                ins.OpCode == OpCodes.Call && ins.Operand is MethodReference mr &&
                mr.DeclaringType.FullName == "System.Environment" && mr.Name == "Exit");
            Instruction? msgBoxCall = fatalExit.Body.Instructions.FirstOrDefault(ins =>
                ins.OpCode == OpCodes.Call && ins.Operand is MethodReference mr &&
                mr.Name == "MessageBoxShow");
            Instruction anchor = msgBoxCall?.Previous?.Previous ?? exitCall?.Previous ?? fatalExit.Body.Instructions[0];
            il.InsertBefore(anchor, il.Create(OpCodes.Ldarg_0));
            il.InsertBefore(anchor, il.Create(OpCodes.Call, reportFatal));
            fatalExit.Body.OptimizeMacros();

            MethodDefinition? fatalExitEx = errType.Methods.FirstOrDefault(m =>
                m.Name == "FatalExit" && m.Parameters.Count == 2 &&
                m.Parameters[0].ParameterType.FullName == "System.String" &&
                m.Parameters[1].ParameterType.FullName == "System.Exception");
            if (fatalExitEx != null && fatalExitEx.HasBody)
            {
                MethodReference logFatalEx = mod.ImportReference(RequireMethod(hooksType, "LogFatalException", 2));
                fatalExitEx.Body.SimplifyMacros();
                ILProcessor exIl = fatalExitEx.Body.GetILProcessor();
                Instruction first = fatalExitEx.Body.Instructions[0];
                exIl.InsertBefore(first, exIl.Create(OpCodes.Ldarg_0));
                exIl.InsertBefore(first, exIl.Create(OpCodes.Ldarg_1));
                exIl.InsertBefore(first, exIl.Create(OpCodes.Call, logFatalEx));
                fatalExitEx.Body.OptimizeMacros();
            }

            Console.WriteLine("  tModLoader.dll: ErrorReporting.FatalExit -> native iOS alert + exception logger");
        }

        // 4.5d TMLContentManager.TryFixFileCasings -> safe no-op for read-only iOS AppBundle
        {
            TypeDefinition contentMgrType = RequireType(mod, "Terraria.ModLoader.Engine.TMLContentManager");
            MethodDefinition tryFixCasings = RequireMethod(contentMgrType, "TryFixFileCasings", 1);
            MakeVoidNoOp(tryFixCasings);
            Console.WriteLine("  tModLoader.dll: TMLContentManager.TryFixFileCasings -> no-op");
        }

        // 4.5e Steam.SetAppId & Steam.PostInit -> safe no-ops (avoid writing steam_appid.txt to bundle CWD or invoking Steamworks)
        {
            TypeDefinition steamType = RequireType(mod, "Terraria.ModLoader.Engine.Steam");
            MethodDefinition? setAppId = steamType.Methods.FirstOrDefault(m => m.Name == "SetAppId" && m.Parameters.Count == 1);
            if (setAppId != null && setAppId.HasBody)
                MakeVoidNoOp(setAppId);
            MethodDefinition? postInit = steamType.Methods.FirstOrDefault(m => m.Name == "PostInit" && m.Parameters.Count == 0);
            if (postInit != null && postInit.HasBody)
                MakeVoidNoOp(postInit);
            Console.WriteLine("  tModLoader.dll: Steam.SetAppId/PostInit -> no-op");
        }

        // 4.5f Emit native SwiftUI banner progress milestones + RunLoop yield pulses during cold startup
        {
            MethodReference logBootStage = mod.ImportReference(RequireMethod(hooksType, "LogBootStage", 2));
            MethodReference pulseStartup = mod.ImportReference(RequireMethod(hooksType, "PulseDuringStartup", 0));

            MethodDefinition runGame = RequireMethod(progType, "RunGame", 0);
            PrependLoadingProgress(runGame, logBootStage, 0.25f, "正在初始化游戏窗口与图形驱动...");

            TypeDefinition mainTypeForProg = RequireType(mod, "Terraria.Main");
            MethodDefinition initContent = RequireMethod(mainTypeForProg, "InitTMLContentManager", 0);
            PrependLoadingProgress(initContent, logBootStage, 0.30f, "正在索引原版与模组 Content 资源...");

            TypeDefinition? samplesType = mod.GetType("Terraria.ID.ContentSamples");
            MethodDefinition? samplesInit = samplesType?.Methods.FirstOrDefault(m => m.Name == "Initialize" && m.Parameters.Count == 0);
            if (samplesInit != null && samplesInit.HasBody)
                PrependLoadingProgress(samplesInit, logBootStage, 0.34f, "正在构建 NPC / 弹幕 / 物品样本库...");

            MethodDefinition? initAlmost = mainTypeForProg.Methods.FirstOrDefault(m => m.Name == "Initialize_AlmostEverything" && m.Parameters.Count == 0);
            if (initAlmost != null && initAlmost.HasBody)
            {
                PrependLoadingProgress(initAlmost, logBootStage, 0.40f, "正在初始化图鉴、实体与合成配方表...");
                InsertProgressBeforeCall(initAlmost, "Terraria.Recipe", "SetupRecipes", logBootStage, 0.45f, "正在加载原版合成配方表（首次较慢）...");
            }

            MethodDefinition? clientInit = mainTypeForProg.Methods.FirstOrDefault(m => m.Name == "ClientInitialize" && m.Parameters.Count == 0);
            if (clientInit != null && clientInit.HasBody)
            {
                PrependLoadingProgress(clientInit, logBootStage, 0.48f, "正在初始化图形视口与成就配置...");
                InsertProgressBeforeCall(clientInit, "Terraria.Main", "SetDisplayMonitor", logBootStage, 0.50f, "正在同步显示分辨率与渲染目标...");
                InsertProgressBeforeCall(clientInit, "Terraria.Initializers.UILinksInitializer", "Load", logBootStage, 0.53f, "正在构建成就与界面导航系统...");
            }

            MethodDefinition loadContent = RequireMethod(mainTypeForProg, "LoadContent", 0);
            PrependLoadingProgress(loadContent, logBootStage, 0.55f, "正在加载着色器、音频与原版资源...");

            TypeDefinition? soundEngineType = mod.GetType("Terraria.Audio.SoundEngine");
            MethodDefinition? soundInit = soundEngineType?.Methods.FirstOrDefault(m => m.Name == "Initialize" && m.Parameters.Count == 0);
            if (soundInit != null && soundInit.HasBody)
                PrependLoadingProgress(soundInit, logBootStage, 0.57f, "正在检测与初始化音频系统...");

            TypeDefinition? assetInitType = mod.GetType("Terraria.Initializers.AssetInitializer");
            MethodDefinition? loadSplash = assetInitType?.Methods.FirstOrDefault(m => m.Name == "LoadSplashAssets" && m.Parameters.Count == 1);
            if (loadSplash != null && loadSplash.HasBody)
                PrependLoadingProgress(loadSplash, logBootStage, 0.64f, "正在加载启动画面贴图...");

            TypeDefinition? modLoaderType = mod.GetType("Terraria.ModLoader.ModLoader");
            MethodDefinition? prepAssets = modLoaderType?.Methods.FirstOrDefault(m => m.Name == "PrepareAssets" && m.Parameters.Count == 0);
            if (prepAssets != null && prepAssets.HasBody)
                PrependLoadingProgress(prepAssets, logBootStage, 0.72f, "正在准备 tModLoader 模组资源系统...");

            MethodDefinition? modLoad = modLoaderType?.Methods.FirstOrDefault(m => m.Name == "Load" && m.Parameters.Count == 1);
            if (modLoad != null && modLoad.HasBody)
                PrependLoadingProgress(modLoad, logBootStage, 0.78f, "正在扫描与加载已启用模组...");

            MethodDefinition postLoadInit = RequireMethod(mainTypeForProg, "PostContentLoadInitialize", 0);
            PrependLoadingProgress(postLoadInit, logBootStage, 0.88f, "正在完成模组与世界数据初始化...");

            // Lightweight RunLoop heartbeats inside high-iteration cold-init methods (no-op once StartupCompleted == true).
            foreach (var (typeName, methodName, paramCount) in new[]
            {
                ("Terraria.Item", "SetDefaults", 1),
                ("Terraria.Projectile", "SetDefaults", 1),
                ("Terraria.Recipe", "AddRecipe", 0),
            })
            {
                MethodDefinition? pulseTarget = mod.GetType(typeName)?.Methods.FirstOrDefault(m => m.Name == methodName && m.Parameters.Count == paramCount && m.HasBody);
                if (pulseTarget != null)
                    PrependVoidCall(pulseTarget, pulseStartup);
            }

            Console.WriteLine("  tModLoader.dll: Startup progress hooks & RunLoop yield pulses injected");
        }

        // 4.6 Program.ForceJITOnMethod -> skip PrepareMethod in Mono Interpreter mode
        MethodDefinition? forceJit = progType.Methods.FirstOrDefault(m => m.Name == "ForceJITOnMethod" && m.Parameters.Count == 1);
        FieldDefinition? thingsLoadedField = progType.Fields.FirstOrDefault(f => f.Name == "ThingsLoaded");
        if (forceJit != null && forceJit.HasBody && thingsLoadedField != null)
        {
            MethodReference isInterp = mod.ImportReference(RequireMethod(hooksType, "get_IsInterpreterMode", 0));
            MethodReference interlockedInc = mod.ImportReference(typeof(Interlocked).GetMethod("Increment", new[] { typeof(int).MakeByRefType() })!);
            forceJit.Body.SimplifyMacros();
            ILProcessor il = forceJit.Body.GetILProcessor();
            Instruction origFirst = forceJit.Body.Instructions[0];
            il.InsertBefore(origFirst, il.Create(OpCodes.Call, isInterp));
            il.InsertBefore(origFirst, il.Create(OpCodes.Brfalse, origFirst));
            il.InsertBefore(origFirst, il.Create(OpCodes.Ldsflda, thingsLoadedField));
            il.InsertBefore(origFirst, il.Create(OpCodes.Call, interlockedInc));
            il.InsertBefore(origFirst, il.Create(OpCodes.Pop));
            il.InsertBefore(origFirst, il.Create(OpCodes.Ret));
            forceJit.Body.OptimizeMacros();
            Console.WriteLine("  tModLoader.dll: Program.ForceJITOnMethod -> skipped in Interpreter mode");
        }

        // 4.7 Neutralize LoggingHooks.Init (avoids hooking CoreLib AOT methods)
        TypeDefinition? loggingHooks = mod.GetType("Terraria.ModLoader.Engine.LoggingHooks");
        MethodDefinition? loggingInit = loggingHooks?.Methods.FirstOrDefault(m => m.Name == "Init" && m.Parameters.Count == 0);
        if (loggingInit != null && loggingInit.HasBody)
        {
            MakeVoidNoOp(loggingInit);
            Console.WriteLine("  tModLoader.dll: LoggingHooks.Init -> no-op");
        }

        // 4.8 AssemblyRedirects..cctor: remove Hook(AssemblyLoadContext.ValidateAssemblyNameWithSimpleName)
        TypeDefinition? asmRedirects = mod.GetType("Terraria.ModLoader.Core.AssemblyManager/AssemblyRedirects");
        MethodDefinition? arCctor = asmRedirects?.Methods.FirstOrDefault(m => m.Name == ".cctor");
        FieldDefinition? arHookField = asmRedirects?.Fields.FirstOrDefault(f => f.Name == "_hook");
        if (arCctor != null && arCctor.HasBody && arHookField != null)
        {
            var instrs = arCctor.Body.Instructions;
            int stIdx = -1;
            for (int i = 0; i < instrs.Count; i++)
            {
                if (instrs[i].OpCode == OpCodes.Stsfld && instrs[i].Operand is FieldReference fr && fr.Name == "_hook")
                {
                    stIdx = i;
                    break;
                }
            }
            if (stIdx > 0)
            {
                // Find the preceding stsfld _redirects so we keep dictionary init and skip hook construction.
                int dictStoreIdx = -1;
                for (int i = stIdx - 1; i >= 0; i--)
                {
                    if (instrs[i].OpCode == OpCodes.Stsfld && instrs[i].Operand is FieldReference fr && fr.Name == "_redirects")
                    {
                        dictStoreIdx = i;
                        break;
                    }
                }
                if (dictStoreIdx >= 0)
                {
                    while (instrs.Count > dictStoreIdx + 1)
                        instrs.RemoveAt(dictStoreIdx + 1);
                    instrs.Add(Instruction.Create(OpCodes.Ret));
                    Console.WriteLine("  tModLoader.dll: AssemblyRedirects..cctor -> removed CoreLib ALC hook");
                }
            }
        }

        // 4.9 AssemblyManager.ModLoadContext.LoadAssembly(byte[], byte[]) -> TmlRuntimeHooks.LoadModAssemblyFromBytes
        TypeDefinition modLoadCtx = mod.GetType("Terraria.ModLoader.Core.AssemblyManager/ModLoadContext")
            ?? throw new InvalidOperationException("AssemblyManager.ModLoadContext not found");
        MethodDefinition loadModAsm = modLoadCtx.Methods.First(m => m.Name == "LoadAssembly" && m.Parameters.Count == 2);
        MethodReference getAlcName = mod.ImportReference(typeof(System.Runtime.Loader.AssemblyLoadContext).GetProperty("Name")!.GetMethod!);
        MethodReference hookLoadModBytes = mod.ImportReference(RequireMethod(hooksType, "LoadModAssemblyFromBytes", 5));
        {
            loadModAsm.Body.SimplifyMacros();
            ILProcessor il = loadModAsm.Body.GetILProcessor();
            bool replaced = false;
            foreach (Instruction ins in loadModAsm.Body.Instructions.ToList())
            {
                if (ins.OpCode == OpCodes.Call && ins.Operand is MethodReference mr
                    && mr.DeclaringType.FullName == "System.Runtime.Loader.AssemblyLoadContext"
                    && mr.Name == "LoadFromStream" && mr.Parameters.Count == 2)
                {
                    // Stack currently has: this (alc), loc0 (codeStream), loc1 (pdbStream)
                    // Replace with: LoadModAssemblyFromBytes(this, this.Name, this.Name + ".dll", arg1 (code), arg2 (pdb))
                    il.InsertBefore(ins, il.Create(OpCodes.Pop)); // pop pdbStream
                    il.InsertBefore(ins, il.Create(OpCodes.Pop)); // pop codeStream
                    il.InsertBefore(ins, il.Create(OpCodes.Ldarg_0));
                    il.InsertBefore(ins, il.Create(OpCodes.Callvirt, getAlcName));
                    il.InsertBefore(ins, il.Create(OpCodes.Dup));
                    il.InsertBefore(ins, il.Create(OpCodes.Ldarg_1)); // byte[] code
                    il.InsertBefore(ins, il.Create(OpCodes.Ldarg_2)); // byte[] pdb
                    ins.Operand = hookLoadModBytes;
                    replaced = true;
                    break;
                }
            }
            if (!replaced)
                throw new InvalidOperationException("LoadFromStream(2) not found in ModLoadContext.LoadAssembly");
            loadModAsm.Body.OptimizeMacros();
            Console.WriteLine("  tModLoader.dll: ModLoadContext.LoadAssembly -> TmlRuntimeHooks.LoadModAssemblyFromBytes");
        }

        // 4.10 WorkshopHelper.UGCBased.Downloader.GetListOfSubscribedItemsPaths() -> append SwiftSteam Workshop 1281930 dirs
        TypeDefinition? wsDownloader = mod.GetType("Terraria.Social.Steam.WorkshopHelper/UGCBased/Downloader");
        MethodDefinition? getSubscribedPaths = wsDownloader?.Methods.FirstOrDefault(m => m.Name == "GetListOfSubscribedItemsPaths" && m.Parameters.Count == 0);
        MethodDefinition? wsRefresh = wsDownloader?.Methods.FirstOrDefault(m => m.Name == "Refresh" && m.Parameters.Count == 1);
        if (getSubscribedPaths != null && getSubscribedPaths.HasBody)
        {
            MethodReference getExtraDirs = mod.ImportReference(RequireMethod(hooksType, "GetWorkshopModItemDirs", 0));
            MethodReference addRange = mod.ImportReference(typeof(List<string>).GetMethod("AddRange", new[] { typeof(IEnumerable<string>) })!);
            getSubscribedPaths.Body.SimplifyMacros();
            ILProcessor il = getSubscribedPaths.Body.GetILProcessor();
            foreach (Instruction ret in getSubscribedPaths.Body.Instructions.Where(i => i.OpCode == OpCodes.Ret).ToList())
            {
                // Stack top is List<string>; duplicate, AddRange(GetWorkshopModItemDirs()), then return list.
                il.InsertBefore(ret, il.Create(OpCodes.Dup));
                il.InsertBefore(ret, il.Create(OpCodes.Call, getExtraDirs));
                il.InsertBefore(ret, il.Create(OpCodes.Callvirt, addRange));
            }
            getSubscribedPaths.Body.OptimizeMacros();
            Console.WriteLine("  tModLoader.dll: Workshop Downloader.GetListOfSubscribedItemsPaths -> includes SwiftSteam 1281930 dirs");
        }

        // Also ensure Downloader.Refresh adds folders containing *.tmod even if workshop.json is absent!
        // Mutate the ret instruction in-place so all branch targets & EH regions stay valid.
        if (wsRefresh != null && wsRefresh.HasBody)
        {
            MethodReference getModPaths = wsDownloader!.Methods.First(m => m.Name == "get_ModPaths");
            MethodReference appendWs = mod.ImportReference(RequireMethod(hooksType, "AppendWorkshopModPaths", 1));
            wsRefresh.Body.SimplifyMacros();
            ILProcessor il = wsRefresh.Body.GetILProcessor();
            foreach (Instruction ret in wsRefresh.Body.Instructions.Where(i => i.OpCode == OpCodes.Ret).ToList())
            {
                // Keep result bool on stack, push ModPaths, call AppendWorkshopModPaths(ModPaths), then return bool!
                ret.OpCode = OpCodes.Ldarg_0;
                Instruction c1 = il.Create(OpCodes.Call, getModPaths);
                Instruction c2 = il.Create(OpCodes.Call, appendWs);
                Instruction r2 = il.Create(OpCodes.Ret);
                il.InsertAfter(ret, c1);
                il.InsertAfter(c1, c2);
                il.InsertAfter(c2, r2);
            }
            wsRefresh.Body.OptimizeMacros();
            Console.WriteLine("  tModLoader.dll: Workshop Downloader.Refresh -> TmlRuntimeHooks.AppendWorkshopModPaths");
        }

        // 4.11 Main.Update & Main.Draw -> MobileTouchController + NotifyGameLoopStarted + iOS display sync
        TypeDefinition mainType = mod.GetType("Terraria.Main")
            ?? throw new InvalidOperationException("Terraria.Main not found");
        FieldDefinition gameMenuField = mainType.Fields.First(f => f.Name == "gameMenu");
        FieldDefinition showSplashField = mainType.Fields.First(f => f.Name == "showSplash");
        FieldDefinition pendingWField = mainType.Fields.First(f => f.Name == "PendingResolutionWidth");
        FieldDefinition pendingHField = mainType.Fields.First(f => f.Name == "PendingResolutionHeight");
        MethodDefinition setResMethod = RequireMethod(mainType, "SetResolution", 2);
        MethodDefinition mainUpdate = mainType.Methods.First(m => m.Name == "Update" && m.Parameters.Count == 1);
        MethodDefinition mainDraw = mainType.Methods.First(m => m.Name == "Draw" && m.Parameters.Count == 1);
        MethodReference onBeforeUpdate = mod.ImportReference(RequireMethod(touchType, "OnBeforeGameUpdate", 1));
        MethodReference shouldSyncRes = mod.ImportReference(RequireMethod(touchType, "ShouldSyncResolution", 4));
        MethodReference onAfterDraw = mod.ImportReference(RequireMethod(touchType, "OnAfterGameDraw", 0));
        MethodReference notifyStarted = mod.ImportReference(RequireMethod(hooksType, "NotifyGameLoopStarted", 0));

        {
            mainUpdate.Body.SimplifyMacros();
            mainUpdate.Body.InitLocals = true;
            var rwVar = new VariableDefinition(mod.TypeSystem.Int32);
            var rhVar = new VariableDefinition(mod.TypeSystem.Int32);
            mainUpdate.Body.Variables.Add(rwVar);
            mainUpdate.Body.Variables.Add(rhVar);

            ILProcessor il = mainUpdate.Body.GetILProcessor();
            Instruction first = mainUpdate.Body.Instructions[0];
            il.InsertBefore(first, il.Create(OpCodes.Call, notifyStarted));
            il.InsertBefore(first, il.Create(OpCodes.Ldsfld, gameMenuField));
            il.InsertBefore(first, il.Create(OpCodes.Call, onBeforeUpdate));

            // Dynamic iOS resolution sync (keeps Main backbuffer locked 1:1 with CAEAGLLayer drawable)
            il.InsertBefore(first, il.Create(OpCodes.Ldsfld, showSplashField));
            il.InsertBefore(first, il.Create(OpCodes.Brtrue, first));
            il.InsertBefore(first, il.Create(OpCodes.Ldsfld, pendingWField));
            il.InsertBefore(first, il.Create(OpCodes.Ldc_I4_0));
            il.InsertBefore(first, il.Create(OpCodes.Ble, first));
            il.InsertBefore(first, il.Create(OpCodes.Ldsfld, pendingWField));
            il.InsertBefore(first, il.Create(OpCodes.Ldsfld, pendingHField));
            il.InsertBefore(first, il.Create(OpCodes.Ldloca, rwVar));
            il.InsertBefore(first, il.Create(OpCodes.Ldloca, rhVar));
            il.InsertBefore(first, il.Create(OpCodes.Call, shouldSyncRes));
            il.InsertBefore(first, il.Create(OpCodes.Brfalse, first));
            il.InsertBefore(first, il.Create(OpCodes.Ldloc, rwVar));
            il.InsertBefore(first, il.Create(OpCodes.Ldloc, rhVar));
            il.InsertBefore(first, il.Create(OpCodes.Call, setResMethod));
            mainUpdate.Body.OptimizeMacros();

            mainDraw.Body.SimplifyMacros();
            il = mainDraw.Body.GetILProcessor();
            foreach (Instruction ret in mainDraw.Body.Instructions.Where(i => i.OpCode == OpCodes.Ret).ToList())
            {
                // Mutate ret in-place so `leave.s` / branch targets always invoke OnAfterGameDraw.
                ret.OpCode = OpCodes.Call;
                ret.Operand = onAfterDraw;
                il.InsertAfter(ret, il.Create(OpCodes.Ret));
            }
            mainDraw.Body.OptimizeMacros();
            Console.WriteLine("  tModLoader.dll: Main.Update/Draw -> MobileTouchController + NotifyGameLoopStarted + iOS res sync");
        }

        // 4.11b Allow 600p/480p low-power modes without minScreenH=720 clamping & seed Main.LoadSettings to true iOS drawable size
        {
            MethodDefinition? mainCctor = mainType.Methods.FirstOrDefault(m => m.Name == ".cctor");
            if (mainCctor != null && mainCctor.HasBody)
            {
                var insns = mainCctor.Body.Instructions;
                for (int i = 1; i < insns.Count; i++)
                {
                    if (insns[i].OpCode == OpCodes.Stsfld
                        && insns[i].Operand is FieldReference fr
                        && fr.Name == "minScreenH"
                        && insns[i - 1].OpCode == OpCodes.Ldc_I4
                        && insns[i - 1].Operand is int minH && minH > 480)
                    {
                        insns[i - 1].Operand = 480;
                        Console.WriteLine($"  tModLoader.dll: Main..cctor minScreenH {minH} -> 480");
                        break;
                    }
                }
            }

            MethodDefinition loadSettings = RequireMethod(mainType, "LoadSettings", 0);
            MethodReference applyIosDisp = mod.ImportReference(RequireMethod(hooksType, "ApplyInitialIOSDisplayConfig", 5));
            FieldDefinition startFsField = mainType.Fields.First(f => f.Name == "startFullscreen");
            FieldDefinition maxWField = mainType.Fields.First(f => f.Name == "maxScreenW");
            FieldDefinition maxHField = mainType.Fields.First(f => f.Name == "maxScreenH");

            loadSettings.Body.SimplifyMacros();
            var lsInsns = loadSettings.Body.Instructions;
            VariableDefinition? widthVar = null;
            VariableDefinition? heightVar = null;
            for (int i = 0; i + 2 < lsInsns.Count; i++)
            {
                if (lsInsns[i].OpCode == OpCodes.Ldstr && lsInsns[i].Operand is string key)
                {
                    if (key == "DisplayWidth" && lsInsns[i + 1].Operand is VariableDefinition wv)
                        widthVar = wv;
                    else if (key == "DisplayHeight" && lsInsns[i + 1].Operand is VariableDefinition hv)
                        heightVar = hv;
                }
            }

            Instruction? anchorInfoCall = null;
            for (int i = 1; i + 1 < lsInsns.Count; i++)
            {
                if (lsInsns[i].OpCode == OpCodes.Callvirt
                    && lsInsns[i].Operand is MethodReference mr
                    && mr.Name == "Info"
                    && Enumerable.Range(i + 1, Math.Min(12, lsInsns.Count - i - 1)).Any(k =>
                        lsInsns[k].OpCode == OpCodes.Stsfld
                        && lsInsns[k].Operand is FieldReference sf
                        && sf.Name == "_renderTargetMaxSize"))
                {
                    anchorInfoCall = lsInsns[i];
                    break;
                }
            }

            if (widthVar == null || heightVar == null || anchorInfoCall == null)
                throw new InvalidOperationException("Failed to locate Main.LoadSettings display variables or anchor");
            ILProcessor il = loadSettings.Body.GetILProcessor();
            Instruction[] hookSeq =
            {
                il.Create(OpCodes.Ldloca, widthVar),
                il.Create(OpCodes.Ldloca, heightVar),
                il.Create(OpCodes.Ldsflda, startFsField),
                il.Create(OpCodes.Ldsflda, maxWField),
                il.Create(OpCodes.Ldsflda, maxHField),
                il.Create(OpCodes.Call, applyIosDisp),
            };
            Instruction prev = anchorInfoCall;
            foreach (Instruction h in hookSeq)
            {
                il.InsertAfter(prev, h);
                prev = h;
            }
            Console.WriteLine("  tModLoader.dll: Main.LoadSettings -> TmlRuntimeHooks.ApplyInitialIOSDisplayConfig");
            loadSettings.Body.OptimizeMacros();
        }

        // 4.12 UIModBrowser.OnActivate -> open native SwiftUI Steam Workshop sheet
        TypeDefinition? modBrowser = mod.GetType("Terraria.ModLoader.UI.ModBrowser.UIModBrowser");
        MethodDefinition? mbActivate = modBrowser?.Methods.FirstOrDefault(m => m.Name == "OnActivate" && m.Parameters.Count == 0);
        if (mbActivate != null && mbActivate.HasBody)
        {
            MethodReference openWs = mod.ImportReference(RequireMethod(hooksType, "OpenNativeWorkshop", 0));
            mbActivate.Body.SimplifyMacros();
            ILProcessor il = mbActivate.Body.GetILProcessor();
            il.InsertBefore(mbActivate.Body.Instructions[0], il.Create(OpCodes.Call, openWs));
            mbActivate.Body.OptimizeMacros();
            Console.WriteLine("  tModLoader.dll: UIModBrowser.OnActivate -> opens SwiftUI Steam Workshop");
        }

        // 4.13 Guard Console.*, Process (Start/Memory/Priority), EntryAssembly, and desktop P/Invokes across tModLoader.dll
        int consCount = PatchConsoleCalls(mod, stubsType);
        int procCount = PatchProcessStartCalls(mod, stubsType);
        int pinvokeCount = StubDesktopPInvokes(mod, stubsType, extraModules: new[] { "libc" });
        int entryCount = RedirectEntryAssemblyCalls(mod, hooksType);
        Console.WriteLine($"  tModLoader.dll: Console guards={consCount}, Process guards={procCount}, P/Invokes stubbed={pinvokeCount}, EntryAssembly={entryCount}");

        OptimizationPatches.PatchTModLoaderLocalizationAndStartup(mod, fixesMod);

        resolver.SynthesizeMissing(mod);
        asm.Write(dstPath);
        Console.WriteLine($"[Patcher] Successfully wrote patched tModLoader.dll -> {dstPath}");
    }

    private static int PatchConsoleCalls(ModuleDefinition mod, TypeDefinition stubsType)
    {
        var map = new Dictionary<string, MethodReference>
        {
            ["set_Title"] = mod.ImportReference(RequireMethod(stubsType, "NoOpSetConsoleTitle", 1)),
            ["get_WindowWidth"] = mod.ImportReference(RequireMethod(stubsType, "SafeGetConsoleWindowWidth", 0)),
            ["get_BufferWidth"] = mod.ImportReference(RequireMethod(stubsType, "SafeGetConsoleWindowWidth", 0)),
            ["get_WindowHeight"] = mod.ImportReference(RequireMethod(stubsType, "SafeGetConsoleWindowHeight", 0)),
            ["get_BufferHeight"] = mod.ImportReference(RequireMethod(stubsType, "SafeGetConsoleWindowHeight", 0)),
            ["ReadLine"] = mod.ImportReference(RequireMethod(stubsType, "SafeReadLine", 0)),
            ["ReadKey0"] = mod.ImportReference(RequireMethod(stubsType, "SafeReadKey0", 0)),
            ["ReadKey1"] = mod.ImportReference(RequireMethod(stubsType, "SafeReadKey", 1)),
            ["get_ForegroundColor"] = mod.ImportReference(RequireMethod(stubsType, "SafeGetConsoleColor", 0)),
            ["get_BackgroundColor"] = mod.ImportReference(RequireMethod(stubsType, "SafeGetConsoleColor", 0)),
            ["set_ForegroundColor"] = mod.ImportReference(RequireMethod(stubsType, "NoOpSetConsoleColor", 1)),
            ["set_BackgroundColor"] = mod.ImportReference(RequireMethod(stubsType, "NoOpSetConsoleColor", 1)),
            ["ResetColor"] = mod.ImportReference(RequireMethod(stubsType, "NoOpResetConsoleColor", 0)),
            ["Clear"] = mod.ImportReference(RequireMethod(stubsType, "NoOpResetConsoleColor", 0)),
            ["Beep"] = mod.ImportReference(RequireMethod(stubsType, "NoOpResetConsoleColor", 0)),
            ["set_CursorVisible"] = mod.ImportReference(RequireMethod(stubsType, "NoOpBool", 1)),
        };

        int count = 0;
        foreach (TypeDefinition t in AllTypes(mod))
        {
            foreach (MethodDefinition m in t.Methods)
            {
                if (!m.HasBody) continue;
                bool touched = false;
                foreach (Instruction ins in m.Body.Instructions)
                {
                    if ((ins.OpCode != OpCodes.Call && ins.OpCode != OpCodes.Callvirt) || ins.Operand is not MethodReference mr)
                        continue;
                    if (mr.DeclaringType?.FullName != "System.Console")
                        continue;

                    string key = mr.Name == "ReadKey" ? (mr.Parameters.Count == 0 ? "ReadKey0" : "ReadKey1") : mr.Name;
                    if (map.TryGetValue(key, out MethodReference? target))
                    {
                        ins.OpCode = OpCodes.Call;
                        ins.Operand = target;
                        count++;
                        touched = true;
                    }
                }
                if (touched) m.Body.OptimizeMacros();
            }
        }
        return count;
    }

    private static int PatchProcessStartCalls(ModuleDefinition mod, TypeDefinition stubsType)
    {
        MethodReference s1 = mod.ImportReference(RequireMethod(stubsType, "SafeProcessStart", 1));
        MethodReference s2 = mod.ImportReference(RequireMethod(stubsType, "SafeProcessStartFileName", 1));
        MethodReference s3 = mod.ImportReference(RequireMethod(stubsType, "SafeProcessStartFileNameArgs", 2));
        MethodReference getProcs = mod.ImportReference(RequireMethod(stubsType, "SafeGetProcesses", 0));
        MethodReference refresh = mod.ImportReference(RequireMethod(stubsType, "NoOpProcessRefresh", 1));
        MethodReference setPrio = mod.ImportReference(RequireMethod(stubsType, "NoOpSetProcessPriority", 2));
        MethodReference getMem = mod.ImportReference(RequireMethod(stubsType, "SafeGetProcessMemoryBytes", 1));

        int count = 0;
        foreach (TypeDefinition t in AllTypes(mod))
        {
            foreach (MethodDefinition m in t.Methods)
            {
                if (!m.HasBody) continue;
                foreach (Instruction ins in m.Body.Instructions)
                {
                    if ((ins.OpCode != OpCodes.Call && ins.OpCode != OpCodes.Callvirt) || ins.Operand is not MethodReference mr)
                        continue;
                    if (mr.DeclaringType?.FullName != "System.Diagnostics.Process")
                        continue;

                    MethodReference? target = mr.Name switch
                    {
                        "Start" when mr.Parameters.Count == 1 && mr.Parameters[0].ParameterType.FullName == "System.Diagnostics.ProcessStartInfo" => s1,
                        "Start" when mr.Parameters.Count == 1 && mr.Parameters[0].ParameterType.FullName == "System.String" => s2,
                        "Start" when mr.Parameters.Count == 2 && mr.Parameters[0].ParameterType.FullName == "System.String" && mr.Parameters[1].ParameterType.FullName == "System.String" => s3,
                        "GetProcesses" when mr.Parameters.Count == 0 => getProcs,
                        "Refresh" when mr.Parameters.Count == 0 => refresh,
                        "set_PriorityClass" when mr.Parameters.Count == 1 => setPrio,
                        "get_WorkingSet64" or "get_PrivateMemorySize64" or "get_VirtualMemorySize64"
                            or "get_PagedMemorySize64" or "get_PeakWorkingSet64"
                            or "get_PeakPagedMemorySize64" or "get_PeakVirtualMemorySize64"
                            when mr.Parameters.Count == 0 => getMem,
                        _ => null,
                    };
                    if (target != null)
                    {
                        ins.OpCode = OpCodes.Call;
                        ins.Operand = target;
                        count++;
                    }
                }
            }
        }
        return count;
    }

    private static int StubDesktopPInvokes(ModuleDefinition mod, TypeDefinition stubsType, string[]? extraModules = null)
    {
        var blocked = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "user32", "kernel32", "gdi32", "imm32", "shell32", "dbghelp", "nfd", "msvcrt",
            "cuesdk_2015", "cuesdk.x64_2019", "logitechengineswrapper", "logitechledengineswrapper", "rzchromasdk", "rzchromasdk64",
        };
        if (extraModules != null)
            foreach (string e in extraModules)
                blocked.Add(e);

        int count = 0;
        foreach (TypeDefinition t in AllTypes(mod))
        {
            foreach (MethodDefinition m in t.Methods)
            {
                if (!m.HasPInvokeInfo || m.PInvokeInfo == null)
                    continue;
                string modName = Path.GetFileName(m.PInvokeInfo.Module?.Name ?? "");
                if (modName.EndsWith(".dll", StringComparison.OrdinalIgnoreCase))
                    modName = modName[..^4];
                if (!blocked.Contains(modName))
                    continue;

                // Keep libc methods except getxattr if needed; getxattr safe to stub to 0
                if (string.Equals(modName, "libc", StringComparison.OrdinalIgnoreCase) && !m.Name.Contains("getxattr"))
                    continue;

                string? stubName = m.ReturnType.FullName switch
                {
                    "System.Void" => "NoOpVoid",
                    "System.Boolean" => "ReturnFalseBool",
                    "System.Int32" or "System.UInt32" or "System.Int16" or "System.UInt16" or "System.Byte" or "System.SByte" => "ReturnZeroInt",
                    "System.Int64" or "System.UInt64" => "ReturnZeroLong",
                    "System.Single" => "ReturnZeroFloat",
                    "System.Double" => "ReturnZeroDouble",
                    "System.IntPtr" or "System.UIntPtr" => "ReturnZeroPtr",
                    "System.String" => "ReturnEmptyString",
                    _ => m.ReturnType.Resolve() is { IsEnum: true } ? "ReturnZeroInt" : null,
                };
                if (stubName == null)
                {
                    // Value-type struct returns (e.g. CorsairProtocolDetails): zero-init local struct and return.
                    TypeDefinition? tdRet = m.ReturnType.Resolve();
                    if (tdRet != null && tdRet.IsValueType)
                    {
                        var vbody = new MethodBody(m) { InitLocals = true };
                        var loc = new VariableDefinition(m.ReturnType);
                        vbody.Variables.Add(loc);
                        ILProcessor vil = vbody.GetILProcessor();
                        vil.Emit(OpCodes.Ldloca, loc);
                        vil.Emit(OpCodes.Initobj, m.ReturnType);
                        vil.Emit(OpCodes.Ldloc, loc);
                        vil.Emit(OpCodes.Ret);
                        ApplyStubBody(m, vbody);
                        count++;
                    }
                    continue;
                }

                MethodReference stubRef = mod.ImportReference(RequireMethod(stubsType, stubName, 0));
                var body = new MethodBody(m);
                ILProcessor il = body.GetILProcessor();
                il.Emit(OpCodes.Call, stubRef);
                il.Emit(OpCodes.Ret);
                ApplyStubBody(m, body);
                count++;
            }
        }
        return count;
    }

    private static void ApplyStubBody(MethodDefinition m, MethodBody body)
    {
        // Clear PInvokeInfo BEFORE IsPInvokeImpl: Mono.Cecil's PInvokeInfo setter re-enables PInvokeImpl.
        m.PInvokeInfo = null;
        m.IsPInvokeImpl = false;
        m.ImplAttributes = MethodImplAttributes.IL | MethodImplAttributes.Managed;
        m.Body = body;
    }

    private static int RedirectEntryAssemblyCalls(ModuleDefinition mod, TypeDefinition hooksType)
    {
        MethodReference getEntry = mod.ImportReference(RequireMethod(hooksType, "GetEntryAssembly", 0));
        int count = 0;
        foreach (TypeDefinition t in AllTypes(mod))
        {
            foreach (MethodDefinition m in t.Methods)
            {
                if (!m.HasBody) continue;
                foreach (Instruction ins in m.Body.Instructions)
                {
                    if ((ins.OpCode == OpCodes.Call || ins.OpCode == OpCodes.Callvirt)
                        && ins.Operand is MethodReference mr
                        && mr.DeclaringType?.FullName == "System.Reflection.Assembly"
                        && mr.Name == "GetEntryAssembly"
                        && mr.Parameters.Count == 0)
                    {
                        ins.OpCode = OpCodes.Call;
                        ins.Operand = getEntry;
                        count++;
                    }
                }
            }
        }
        return count;
    }

    private static void ClearAndEmitReturn(MethodDefinition m, MethodReference callTarget)
    {
        var body = m.Body;
        body.Instructions.Clear();
        body.ExceptionHandlers.Clear();
        body.Variables.Clear();
        body.InitLocals = false;
        ILProcessor il = body.GetILProcessor();
        il.Emit(OpCodes.Call, callTarget);
        il.Emit(OpCodes.Ret);
    }

    private static void ClearAndEmitReturnString(MethodDefinition m, string value)
    {
        var body = m.Body;
        body.Instructions.Clear();
        body.ExceptionHandlers.Clear();
        body.Variables.Clear();
        body.InitLocals = false;
        ILProcessor il = body.GetILProcessor();
        il.Emit(OpCodes.Ldstr, value);
        il.Emit(OpCodes.Ret);
    }

    private static void MakeVoidNoOp(MethodDefinition m)
    {
        var body = m.Body;
        body.Instructions.Clear();
        body.ExceptionHandlers.Clear();
        body.Variables.Clear();
        body.InitLocals = false;
        body.GetILProcessor().Emit(OpCodes.Ret);
    }

    private static void EmitProgressInstructions(ILProcessor il, Instruction before, MethodReference reportMethod, float progress, string status)
    {
        il.InsertBefore(before, il.Create(OpCodes.Ldc_R4, progress));
        il.InsertBefore(before, il.Create(OpCodes.Ldstr, status));
        il.InsertBefore(before, il.Create(OpCodes.Call, reportMethod));
    }

    private static void PrependLoadingProgress(MethodDefinition method, MethodReference reportMethod, float progress, string status)
    {
        method.Body.SimplifyMacros();
        ILProcessor il = method.Body.GetILProcessor();
        EmitProgressInstructions(il, method.Body.Instructions[0], reportMethod, progress, status);
        method.Body.OptimizeMacros();
    }

    private static void PrependVoidCall(MethodDefinition method, MethodReference target)
    {
        method.Body.SimplifyMacros();
        ILProcessor il = method.Body.GetILProcessor();
        Instruction first = method.Body.Instructions[0];
        il.InsertBefore(first, il.Create(OpCodes.Call, target));
        method.Body.OptimizeMacros();
    }

    private static void InsertProgressBeforeCall(MethodDefinition method, string declaringType, string methodName, MethodReference reportMethod, float progress, string status)
    {
        method.Body.SimplifyMacros();
        ILProcessor il = method.Body.GetILProcessor();
        Instruction? callIns = method.Body.Instructions.FirstOrDefault(i =>
            (i.OpCode == OpCodes.Call || i.OpCode == OpCodes.Callvirt)
            && i.Operand is MethodReference mr
            && mr.DeclaringType?.FullName == declaringType
            && mr.Name == methodName);
        if (callIns != null)
            EmitProgressInstructions(il, callIns, reportMethod, progress, status);
        method.Body.OptimizeMacros();
    }

    private static TypeDefinition RequireType(ModuleDefinition mod, string fullName)
        => mod.GetType(fullName) ?? throw new InvalidOperationException($"Type not found: {fullName}");

    private static MethodDefinition RequireMethod(TypeDefinition type, string name, int paramCount)
        => type.Methods.FirstOrDefault(m => m.Name == name && m.Parameters.Count == paramCount)
           ?? throw new InvalidOperationException($"Method not found: {type.FullName}::{name}({paramCount})");

    private static IEnumerable<TypeDefinition> AllTypes(ModuleDefinition mod)
    {
        foreach (TypeDefinition t in mod.Types)
        {
            yield return t;
            foreach (TypeDefinition nt in NestedTypes(t))
                yield return nt;
        }
    }

    private static IEnumerable<TypeDefinition> NestedTypes(TypeDefinition parent)
    {
        foreach (TypeDefinition nt in parent.NestedTypes)
        {
            yield return nt;
            foreach (TypeDefinition sub in NestedTypes(nt))
                yield return sub;
        }
    }

    private sealed class TolerantResolver : DefaultAssemblyResolver
    {
        private readonly List<AssemblyNameReference> unresolved = new();

        public override AssemblyDefinition? Resolve(AssemblyNameReference name, ReaderParameters parameters)
        {
            try
            {
                return base.Resolve(name, parameters);
            }
            catch
            {
                unresolved.Add(name);
                return null;
            }
        }

        public void SynthesizeMissing(ModuleDefinition _) { }
    }
}
