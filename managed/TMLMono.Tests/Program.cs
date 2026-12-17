using System.Buffers.Binary;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using K4os.Compression.LZ4;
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
        TestCultureSplashAndLz4Stream();
        TestDeferredFontCacheAndDxt3();
        TestFontCacheVramBudgetAndLargePagePriority();
        TestLightingFastCornerColorsAndGetColor();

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

    private sealed class ChunkedReadStream : MemoryStream
    {
        public ChunkedReadStream(byte[] buffer) : base(buffer, writable: false) { }
        public override int Read(byte[] buffer, int offset, int count)
            => base.Read(buffer, offset, Math.Min(count, 13));
    }

    private sealed class FakeTexture2DReader { }

    private sealed class FakeContentReader : BinaryReader
    {
#pragma warning disable CS0414
        private readonly int version = 5;
        private readonly char platform = 'w';
        private readonly object[] typeReaders = { new FakeTexture2DReader() };
#pragma warning restore CS0414
        public FakeContentReader(Stream input) : base(input) { }
    }

    private sealed class FakeFontPage
    {
        public object? Texture = null;
        public readonly List<char> Characters;
        public FakeFontPage(List<char> chars) => Characters = chars;
    }

    private struct FakeSpriteCharacterData
    {
        public object? Texture;
        public int GlyphId;
    }

    private sealed class FakeDynamicSpriteFont
    {
        public Dictionary<char, FakeSpriteCharacterData> _spriteCharacters = new();
        public char DefaultCharacter = '?';
        public FakeSpriteCharacterData _defaultCharacterData;
    }

    private sealed class FakeSpriteBatch
    {
        public object GraphicsDevice { get; } = new object();
    }

    private sealed class FakeTex : IDisposable
    {
        public int Page { get; }
        public int Width { get; }
        public int Height { get; }
        public bool Disposed { get; private set; }
        public FakeTex(int page, int w, int h) { Page = page; Width = w; Height = h; }
        public void Dispose() => Disposed = true;
    }

    private static void TestCultureSplashAndLz4Stream()
    {
        if (CompatStartupHelpers.SafeGetCultureName(new CultureInfo("zh-Hans")) != "zh-Hans")
            throw new InvalidOperationException("SafeGetCultureName failed for zh-Hans");
        if (CompatStartupHelpers.SafeGetCultureName(new CultureInfo("en-US")) != "en-US")
            throw new InvalidOperationException("SafeGetCultureName modified en-US unexpectedly");
        if (!CompatStartupHelpers.SafeStringEqualsIgnoreCase("zh-HANS", "zh-Hans") ||
            CompatStartupHelpers.SafeStringEqualsIgnoreCase("en-US", "zh-Hans"))
            throw new InvalidOperationException("SafeStringEqualsIgnoreCase failed");

        bool quick = false;
        int counter = 10;
        CompatStartupHelpers.AccelerateSplash(ref quick, ref counter, asyncLoadComplete: false);
        if (quick || counter != 10)
            throw new InvalidOperationException("AccelerateSplash mutated state before async load complete");
        CompatStartupHelpers.AccelerateSplash(ref quick, ref counter, asyncLoadComplete: true);
        if (!quick || counter != 201)
            throw new InvalidOperationException($"AccelerateSplash unexpected result: quick={quick}, counter={counter}");

        byte[] raw = new byte[64 * 1024 + 37];
        for (int i = 0; i < raw.Length; i++)
            raw[i] = (byte)((i * 7 + (i >> 6)) & 0xFF);
        byte[] compressed = new byte[LZ4Codec.MaximumOutputSize(raw.Length)];
        int compLen = LZ4Codec.Encode(raw, compressed, LZ4Level.L09_HC);

        try
        {
            CompatStartupHelpers.DesktopLz4Hook = (src, srcLen, dst, dstCap) =>
                LZ4Codec.Decode(src.AsSpan(0, srcLen), dst.AsSpan(0, dstCap));

            using var chunked = new ChunkedReadStream(compressed.AsSpan(0, compLen).ToArray());
            using var ms = CompatStartupHelpers.DecompressXnbLz4Stream(chunked, compLen, raw.Length);
            if (ms.Position != 0 || ms.Length != raw.Length || !ms.ToArray().AsSpan().SequenceEqual(raw))
                throw new InvalidOperationException("DecompressXnbLz4Stream round-trip mismatch");
        }
        finally
        {
            CompatStartupHelpers.DesktopLz4Hook = null;
        }

        Console.WriteLine("  [PASS] Culture normalization (zh-HANS->zh-Hans) + AccelerateSplash + LZ4 XNB stream");
    }

    private static void TestDeferredFontCacheAndDxt3()
    {
        // Build two 4x4 DXT3 blocks (8x4 image = 32 bytes DXT3): block 0 bright white/alpha 0xF, block 1 mixed
        byte[] dxt = new byte[32];
        // Block 0: all alpha nibbles = 0xF, c0=0xFFFF, c1=0x0000, idx=0 (all c0 white)
        for (int i = 0; i < 8; i++) dxt[i] = 0xFF;
        BinaryPrimitives.WriteUInt16LittleEndian(dxt.AsSpan(8, 2), 0xFFFF);
        BinaryPrimitives.WriteUInt16LittleEndian(dxt.AsSpan(10, 2), 0x0000);
        BinaryPrimitives.WriteUInt32LittleEndian(dxt.AsSpan(12, 4), 0x00000000);
        // Block 1: alpha nibbles alternating 0x0 / 0xA, c0=0xF800 (red), c1=0x001F (blue), idx=0x55555555 (all index 1 -> c1 blue)
        for (int i = 16; i < 24; i++) dxt[i] = 0xA0;
        BinaryPrimitives.WriteUInt16LittleEndian(dxt.AsSpan(24, 2), 0xF800);
        BinaryPrimitives.WriteUInt16LittleEndian(dxt.AsSpan(26, 2), 0x001F);
        BinaryPrimitives.WriteUInt32LittleEndian(dxt.AsSpan(28, 4), 0x55555555);

        byte[] rgba = new byte[8 * 4 * 4];
        DeferredFontCache.DecodeDxt3ToRgba8(dxt, 8, 4, rgba);
        // Pixel (0,0) = white (255,255,255,255); Pixel (4,0) = (0,0,255,0); Pixel (5,0) = (0,0,255,0xAA)
        if (rgba[0] != 255 || rgba[1] != 255 || rgba[2] != 255 || rgba[3] != 255)
            throw new InvalidOperationException($"DXT3 block0 pixel(0,0) mismatch: {rgba[0]},{rgba[1]},{rgba[2]},{rgba[3]}");
        int off4 = 4 * 4;
        int off5 = 5 * 4;
        if (rgba[off4 + 2] != 255 || rgba[off4 + 3] != 0 || rgba[off5 + 2] != 255 || rgba[off5 + 3] != 0xAA)
            throw new InvalidOperationException("DXT3 block1 alpha/color mismatch");

        int createdCount = 0;
        try
        {
            CompatStartupHelpers.DesktopLz4Hook = (src, srcLen, dst, dstCap) =>
                LZ4Codec.Decode(src.AsSpan(0, srcLen), dst.AsSpan(0, dstCap));
            CompatStartupHelpers.DesktopLz4CompressHook = (src, srcLen, dst, dstCap) =>
                LZ4Codec.Encode(src.AsSpan(0, srcLen), dst.AsSpan(0, dstCap), LZ4Level.L00_FAST);
            DeferredFontCache.DesktopTextureFactoryHook = (_, w, h, pixels) =>
            {
                if (pixels.Length != w * h * 4)
                    throw new InvalidOperationException("Unexpected RGBA buffer size");
                return new FakeTex(createdCount++, w, h);
            };

            // Build two serialized XNB Texture2D payloads (typeId=1, SurfaceFormat.Dxt3=5, 8x4, mip=1, sz=32, bytes)
            using var payloadMs = new MemoryStream();
            using (var bw = new BinaryWriter(payloadMs, System.Text.Encoding.UTF8, leaveOpen: true))
            {
                for (int p = 0; p < 2; p++)
                {
                    bw.Write7BitEncodedInt(1); // typeReader 1 (FakeTexture2DReader)
                    bw.Write(5);                // SurfaceFormat.Dxt3
                    bw.Write(8);                // width
                    bw.Write(4);                // height
                    bw.Write(1);                // mipCount
                    bw.Write(dxt.Length);
                    bw.Write(dxt);
                }
            }
            payloadMs.Position = 0;

            var reader = new FakeContentReader(payloadMs);
            var font = new FakeDynamicSpriteFont();
            if (!DeferredFontCache.TryDeferFontPage(reader, font, 0) ||
                !DeferredFontCache.TryDeferFontPage(reader, font, 1))
                throw new InvalidOperationException("TryDeferFontPage returned false on valid v5 DXT3 stream");

            var pages = new[]
            {
                new FakeFontPage(new List<char> { 'A', '?' }),
                new FakeFontPage(new List<char> { '字', '体' }),
            };
            font._spriteCharacters['A'] = new FakeSpriteCharacterData { Texture = null, GlyphId = 1 };
            font._spriteCharacters['?'] = new FakeSpriteCharacterData { Texture = null, GlyphId = 2 };
            font._spriteCharacters['字'] = new FakeSpriteCharacterData { Texture = null, GlyphId = 3 };
            font._spriteCharacters['体'] = new FakeSpriteCharacterData { Texture = null, GlyphId = 4 };
            font._defaultCharacterData = font._spriteCharacters['?'];

            DeferredFontCache.BindDeferredFontPages(font, pages, font._spriteCharacters);

            var sb = new FakeSpriteBatch();
            // Pump 1 frame so evictions can trigger after >=2 frames
            CompatStartupHelpers.OnAfterDrawMemoryCheck();
            object? tex1 = DeferredFontCache.MaterializeGlyphTexture(font, '字', sb);
            if (tex1 is not FakeTex ft1 || ft1.Disposed || font._spriteCharacters['体'].Texture != ft1)
                throw new InvalidOperationException("MaterializeGlyphTexture did not populate sibling char '体' on page 1");

            // Frame-safe eviction check: advance 2 frames, evict down to 0 non-page0 pages, verify delayed disposal
            CompatStartupHelpers.OnAfterDrawMemoryCheck();
            CompatStartupHelpers.OnAfterDrawMemoryCheck();
            DeferredFontCache.EvictColdPages(maxToKeep: 0);
            if (ft1.Disposed || font._spriteCharacters['字'].Texture != null)
                throw new InvalidOperationException("EvictColdPages either disposed too early or did not detach page 1");
            CompatStartupHelpers.OnAfterDrawMemoryCheck();
            CompatStartupHelpers.OnAfterDrawMemoryCheck();
            if (!ft1.Disposed)
                throw new InvalidOperationException("Frame-deferred Dispose did not fire after 2 frames");

            // Re-materializing an evicted char should cleanly rebuild from compressed DXT3 buffer
            object? tex1Rebuilt = DeferredFontCache.MaterializeGlyphTexture(font, '字', sb);
            if (tex1Rebuilt == null || ReferenceEquals(tex1Rebuilt, ft1) || font._spriteCharacters['字'].Texture != tex1Rebuilt)
                throw new InvalidOperationException("Re-materializing evicted glyph page failed");
        }
        finally
        {
            CompatStartupHelpers.DesktopLz4Hook = null;
            CompatStartupHelpers.DesktopLz4CompressHook = null;
            DeferredFontCache.DesktopTextureFactoryHook = null;
        }

        Console.WriteLine("  [PASS] DeferredFontCache + DXT3->RGBA8 + frame-safe LRU eviction/rematerialize");
    }

    private static void TestFontCacheVramBudgetAndLargePagePriority()
    {
        // Regression test for Simplified Chinese font thrashing: >80 active 256x256 UI pages (25 MB)
        // must stay cached, while 512x512 Death_Text pages (1 MB each) pushing over 144 MB must evict first.
        byte[] dxt256 = new byte[64 * 64 * 16]; // 256x256 DXT3 = 64 KB
        byte[] dxt512 = new byte[128 * 128 * 16]; // 512x512 DXT3 = 256 KB
        var hookTextures = new List<FakeTex>();

        try
        {
            CompatStartupHelpers.DesktopLz4Hook = (src, srcLen, dst, dstCap) =>
                LZ4Codec.Decode(src.AsSpan(0, srcLen), dst.AsSpan(0, dstCap));
            CompatStartupHelpers.DesktopLz4CompressHook = (src, srcLen, dst, dstCap) =>
                LZ4Codec.Encode(src.AsSpan(0, srcLen), dst.AsSpan(0, dstCap), LZ4Level.L00_FAST);
            DeferredFontCache.DesktopTextureFactoryHook = (_, w, h, _) =>
            {
                var tex = new FakeTex(hookTextures.Count, w, h);
                hookTextures.Add(tex);
                return tex;
            };

            const int uiPageCount = 100; // 100 * 256 KB = 25 MB (> old 80-page limit!)
            const int bigPageCount = 128; // 128 * 1 MB = 128 MB => total 153 MB (> 144 MB cap)

            byte[] WriteSingleFontPayload(int pageCount, int w, int h, byte[] dxt)
            {
                using var ms = new MemoryStream();
                using var bw = new BinaryWriter(ms);
                for (int p = 0; p < pageCount; p++)
                {
                    bw.Write7BitEncodedInt(1);
                    bw.Write(5); // DXT3
                    bw.Write(w);
                    bw.Write(h);
                    bw.Write(1);
                    bw.Write(dxt.Length);
                    bw.Write(dxt);
                }
                return ms.ToArray();
            }

            var uiFont = new FakeDynamicSpriteFont();
            var uiPages = new FakeFontPage[uiPageCount];
            using (var ms = new MemoryStream(WriteSingleFontPayload(uiPageCount, 256, 256, dxt256)))
            {
                var reader = new FakeContentReader(ms);
                for (int p = 0; p < uiPageCount; p++)
                {
                    if (!DeferredFontCache.TryDeferFontPage(reader, uiFont, p))
                        throw new InvalidOperationException($"UI page {p} defer failed");
                    char ch = (char)(0x4E00 + p);
                    uiPages[p] = new FakeFontPage(new List<char> { ch });
                    uiFont._spriteCharacters[ch] = new FakeSpriteCharacterData { Texture = null, GlyphId = p };
                }
            }
            DeferredFontCache.BindDeferredFontPages(uiFont, uiPages, uiFont._spriteCharacters);

            var bigFont = new FakeDynamicSpriteFont();
            var bigPages = new FakeFontPage[bigPageCount];
            using (var ms = new MemoryStream(WriteSingleFontPayload(bigPageCount, 512, 512, dxt512)))
            {
                var reader = new FakeContentReader(ms);
                for (int p = 0; p < bigPageCount; p++)
                {
                    if (!DeferredFontCache.TryDeferFontPage(reader, bigFont, p))
                        throw new InvalidOperationException($"Big page {p} defer failed");
                    char ch = (char)(0x6000 + p);
                    bigPages[p] = new FakeFontPage(new List<char> { ch });
                    bigFont._spriteCharacters[ch] = new FakeSpriteCharacterData { Texture = null, GlyphId = p };
                }
            }
            DeferredFontCache.BindDeferredFontPages(bigFont, bigPages, bigFont._spriteCharacters);

            var sb = new FakeSpriteBatch();
            DeferredFontCache.GetStats(out _, out _, out _, out long baselineEvicts);

            // Step 1: Materialize all 100 256x256 Chinese UI pages -> zero evictions allowed!
            for (int p = 0; p < uiPageCount; p++)
                DeferredFontCache.MaterializeGlyphTexture(uiFont, (char)(0x4E00 + p), sb);

            DeferredFontCache.GetStats(out int pagesAfterUi, out long vramAfterUi, out _, out long evictsAfterUi);
            if (evictsAfterUi != baselineEvicts || vramAfterUi < 24L * 1024L * 1024L)
                throw new InvalidOperationException($"Expected >=24MB and zero evictions for 100 UI pages, got {vramAfterUi}B evicts={evictsAfterUi - baselineEvicts}");

            // Advance 3 frames so pages become cold-eligible if over budget, then load 128 1MB pages cleanly.
            for (int f = 0; f < 3; f++) DeferredFontCache.PumpEndOfFrame();
            for (int p = 0; p < bigPageCount; p++)
            {
                if (p % 16 == 0) DeferredFontCache.PumpEndOfFrame();
                DeferredFontCache.MaterializeGlyphTexture(bigFont, (char)(0x6000 + p), sb);
            }

            DeferredFontCache.GetStats(out _, out long vramPeak, out _, out long evictsAfterBig);
            if (vramPeak > 144L * 1024L * 1024L)
                throw new InvalidOperationException($"VRAM exceeded 144MB budget: {vramPeak / (1024 * 1024)}MB");
            if (evictsAfterBig <= evictsAfterUi)
                throw new InvalidOperationException("Expected oversized 512x512 pages to trigger byte-budget eviction");

            // Verify EVERY 256x256 CJK UI page remained cached while oversized 512x512 pages were evicted first!
            for (int p = 1; p < uiPageCount; p++)
            {
                char ch = (char)(0x4E00 + p);
                if (uiFont._spriteCharacters[ch].Texture == null)
                    throw new InvalidOperationException($"256x256 UI page {p} was evicted before 512x512 Death_Text pages!");
            }

            // TrimStartupMemory must never throw PlatformNotSupportedException (LargeObjectHeapCompactionMode avoided on Mono)
            CompatStartupHelpers.TrimStartupMemory(null);
            for (int f = 0; f < 3; f++) DeferredFontCache.PumpEndOfFrame();
            DeferredFontCache.EvictColdPages(0);
            for (int f = 0; f < 3; f++) DeferredFontCache.PumpEndOfFrame();
        }
        finally
        {
            CompatStartupHelpers.DesktopLz4Hook = null;
            CompatStartupHelpers.DesktopLz4CompressHook = null;
            DeferredFontCache.DesktopTextureFactoryHook = null;
        }

        Console.WriteLine("  [PASS] VRAM-budget font cache (>80 CJK 256x256 pages retained, 512x512 evicted first, zero GC crash)");
    }

    private static void TestLightingFastCornerColorsAndGetColor()
    {
        const int mapW = 8, mapH = 8;
        const int areaX = 100, areaY = 200;
        float[] vec3Buf = new float[mapW * mapH * 3];

        for (int lx = 0; lx < mapW; lx++)
        {
            for (int ly = 0; ly < mapH; ly++)
            {
                int idx = (lx * mapH + ly) * 3;
                vec3Buf[idx + 0] = (lx + 1) * 0.17f;
                vec3Buf[idx + 1] = (ly + 1) * 0.13f;
                vec3Buf[idx + 2] = ((lx ^ ly) + 1) * 0.19f;
            }
        }

        uint RefCorner(int wx0, int wy0, int wx1, int wy1, int wx2, int wy2, int wx3, int wy3, float factor)
        {
            void Sample(int wx, int wy, out float r, out float g, out float b)
            {
                int lx = wx - areaX, ly = wy - areaY;
                if ((uint)lx < mapW && (uint)ly < mapH)
                {
                    int o = (lx * mapH + ly) * 3;
                    r = vec3Buf[o]; g = vec3Buf[o + 1]; b = vec3Buf[o + 2];
                }
                else { r = g = b = 0f; }
            }
            Sample(wx0, wy0, out float r0, out float g0, out float b0);
            Sample(wx1, wy1, out float r1, out float g1, out float b1);
            Sample(wx2, wy2, out float r2, out float g2, out float b2);
            Sample(wx3, wy3, out float r3, out float g3, out float b3);
            int ir = Math.Clamp((int)((r0 + r1 + r2 + r3) * factor), 0, 255);
            int ig = Math.Clamp((int)((g0 + g1 + g2 + g3) * factor), 0, 255);
            int ib = Math.Clamp((int)((b0 + b1 + b2 + b3) * factor), 0, 255);
            return (uint)ir | ((uint)ig << 8) | ((uint)ib << 16) | 0xFF000000u;
        }

        GCHandle pin = GCHandle.Alloc(vec3Buf, GCHandleType.Pinned);
        try
        {
            IntPtr ptr = pin.AddrOfPinnedObject();
            const float brightness = 1.2f;
            const float scale = 1.0f;
            float factor = brightness * scale * 63.75f;

            // Check interior (104, 204) and boundary (100, 200) and outside (99, 200)
            foreach (var (tx, ty) in new[] { (104, 204), (100, 200), (107, 207), (99, 200) })
            {
                if (!CompatStartupHelpers.TryFastCornerColors(ptr, mapW * mapH, mapW, mapH, areaX, areaY, mapW, mapH, tx, ty, factor, out uint tl, out uint tr, out uint bl, out uint br))
                    throw new InvalidOperationException("TryFastCornerColors returned false");

                uint expTl = RefCorner(tx, ty - 1, tx - 1, ty - 1, tx - 1, ty, tx, ty, factor);
                uint expTr = RefCorner(tx, ty - 1, tx + 1, ty - 1, tx + 1, ty, tx, ty, factor);
                uint expBl = RefCorner(tx, ty + 1, tx - 1, ty + 1, tx - 1, ty, tx, ty, factor);
                uint expBr = RefCorner(tx, ty + 1, tx + 1, ty + 1, tx + 1, ty, tx, ty, factor);
                if (tl != expTl || tr != expTr || bl != expBl || br != expBr)
                    throw new InvalidOperationException($"Corner color mismatch at ({tx},{ty})");

                if (!CompatStartupHelpers.TryFastGetColorPacked(ptr, mapW * mapH, mapW, mapH, areaX, areaY, mapW, mapH, tx, ty, brightness * 255f, out uint packed))
                    throw new InvalidOperationException("TryFastGetColorPacked returned false");

                int lx = tx - areaX, ly = ty - areaY;
                uint expSingle = 0xFF000000u;
                if ((uint)lx < mapW && (uint)ly < mapH)
                {
                    int o = (lx * mapH + ly) * 3;
                    uint ir = (uint)Math.Clamp((int)(vec3Buf[o] * brightness * 255f), 0, 255);
                    uint ig = (uint)Math.Clamp((int)(vec3Buf[o + 1] * brightness * 255f), 0, 255);
                    uint ib = (uint)Math.Clamp((int)(vec3Buf[o + 2] * brightness * 255f), 0, 255);
                    expSingle |= ir | (ig << 8) | (ib << 16);
                }
                if (packed != expSingle)
                    throw new InvalidOperationException($"GetColor mismatch at ({tx},{ty}): {packed:X8} != {expSingle:X8}");
            }
        }
        finally
        {
            pin.Free();
        }

        Console.WriteLine("  [PASS] FastCornerColors & FastGetColorPacked match Terraria lighting math");
    }
}
