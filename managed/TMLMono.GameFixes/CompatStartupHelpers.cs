using System.Buffers;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;

namespace TMLMono.GameFixes;

/// <summary>
/// Runtime helpers injected into FNA, ReLogic, and tModLoader to normalize iOS invariant culture names,
/// accelerate splash/asset startup under Mono Interpreter, decode LZ4/DXT3 & lighting via C/AOT,
/// and keep iOS physical memory footprint controlled without GC stalls.
/// </summary>
public static class CompatStartupHelpers
{
    [DllImport("__Internal", EntryPoint = "tml_bridge_lz4_decompress")]
    private static unsafe extern int NativeLz4Decompress(byte* src, int srcLen, byte* dst, int dstCap);

    [DllImport("__Internal", EntryPoint = "tml_bridge_lz4_compress")]
    private static unsafe extern int NativeLz4Compress(byte* src, int srcLen, byte* dst, int dstCap);

    [DllImport("__Internal", EntryPoint = "tml_bridge_lz4_compress_bound")]
    private static extern int NativeLz4CompressBound(int srcLen);

    [DllImport("__Internal", EntryPoint = "tml_bridge_get_process_memory_bytes")]
    private static extern ulong NativeGetProcessMemoryBytes();

    [DllImport("__Internal", EntryPoint = "tml_bridge_trim_memory")]
    private static extern void NativeTrimMemory();

    [DllImport("__Internal", EntryPoint = "tml_bridge_lightmap_blur")]
    private static unsafe extern ulong NativeLightMapBlur(
        float* colors, byte* mask,
        int width, int height, int nonVisiblePadding,
        float decayAir, float decaySolid,
        float waterR, float waterG, float waterB,
        float honeyR, float honeyG, float honeyB,
        ulong seed);

    [DllImport("__Internal", EntryPoint = "tml_sdl_get_fps_snapshot")]
    private static extern void NativeGetFpsSnapshot(out int fps, out int frameMs);

    /// <summary>
    /// Test-only hooks used on desktop unit test runs where native __Internal symbols are absent.
    /// </summary>
    public static Func<byte[], int, byte[], int, int>? DesktopLz4Hook { get; set; }
    public static Func<byte[], int, byte[], int, int>? DesktopLz4CompressHook { get; set; }

    private static long s_lastAutoTrimMs;
    private static long s_lastGcCollectMs;
    private static long s_lastPerfLogMs;
    private static long s_updateStartTs;
    private static long s_drawStartTs;
    private static long s_accUpdateTicks;
    private static long s_accDrawTicks;
    private static int s_perfFrames;

    /// <summary>
    /// Normalizes Mono invariant-mode culture casing mismatches back to tModLoader's canonical names.
    /// Under DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1, new CultureInfo("zh-Hans").Name becomes "zh-HANS",
    /// breaking embedded JSON resource prefixes and .tmod localization file lookups.
    /// </summary>
    public static string SafeGetCultureName(CultureInfo? culture)
    {
        string? name = culture?.Name;
        if (string.IsNullOrEmpty(name))
            return string.Empty;
        if (string.Equals(name, "zh-Hans", StringComparison.OrdinalIgnoreCase))
            return "zh-Hans";
        return name;
    }

    public static bool SafeStringEqualsIgnoreCase(string? a, string? b)
        => string.Equals(a, b, StringComparison.OrdinalIgnoreCase);

    /// <summary>
    /// Skips artificial splash logo hold frames once async assets and startup loading are complete.
    /// </summary>
    public static void AccelerateSplash(ref bool quickSplash, ref int splashCounter, bool asyncLoadComplete)
    {
        if (!asyncLoadComplete)
            return;
        quickSplash = true;
        if (splashCounter < 201)
            splashCounter = 201;
    }

    internal static unsafe int DecompressLz4Raw(byte[] src, int srcLen, byte[] dst, int dstCap)
    {
        Func<byte[], int, byte[], int, int>? hook = DesktopLz4Hook;
        if (hook != null)
            return hook(src, srcLen, dst, dstCap);

        fixed (byte* srcPtr = src)
        fixed (byte* dstPtr = dst)
        {
            return NativeLz4Decompress(srcPtr, srcLen, dstPtr, dstCap);
        }
    }

    internal static unsafe int CompressLz4Raw(byte[] src, int srcLen, out byte[] payload, out bool isLz4)
    {
        Func<byte[], int, byte[], int, int>? hook = DesktopLz4CompressHook;
        int maxDst = hook != null
            ? (srcLen + (srcLen / 255) + 16)
            : NativeLz4CompressBound(srcLen);
        if (maxDst > 0)
        {
            byte[] dst = ArrayPool<byte>.Shared.Rent(maxDst);
            try
            {
                int compressedLen;
                if (hook != null)
                {
                    compressedLen = hook(src, srcLen, dst, maxDst);
                }
                else
                {
                    fixed (byte* srcPtr = src)
                    fixed (byte* dstPtr = dst)
                    {
                        compressedLen = NativeLz4Compress(srcPtr, srcLen, dstPtr, maxDst);
                    }
                }

                if (compressedLen > 0 && compressedLen < srcLen)
                {
                    payload = new byte[compressedLen];
                    Buffer.BlockCopy(dst, 0, payload, 0, compressedLen);
                    isLz4 = true;
                    return compressedLen;
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(dst);
            }
        }

        payload = new byte[srcLen];
        Buffer.BlockCopy(src, 0, payload, 0, srcLen);
        isLz4 = false;
        return srcLen;
    }

    public static MemoryStream DecompressXnbLz4Stream(Stream stream, int compressedLength, int uncompressedLength)
    {
        if (stream == null)
            throw new ArgumentNullException(nameof(stream));
        if (compressedLength < 0 || uncompressedLength < 0)
            throw new InvalidDataException($"Invalid LZ4 XNB sizes: compressed={compressedLength}, uncompressed={uncompressedLength}");
        if (uncompressedLength == 0)
        {
            if (compressedLength > 0)
                throw new InvalidDataException($"Invalid LZ4 XNB with empty output and compressed={compressedLength}");
            return new MemoryStream(Array.Empty<byte>(), 0, 0, writable: false, publiclyVisible: true);
        }
        if (compressedLength == 0)
            throw new InvalidDataException($"Invalid LZ4 XNB with zero compressedLength for uncompressed={uncompressedLength}");

        byte[] compressed = ArrayPool<byte>.Shared.Rent(compressedLength);
        try
        {
            int totalRead = 0;
            while (totalRead < compressedLength)
            {
                int read = stream.Read(compressed, totalRead, compressedLength - totalRead);
                if (read <= 0)
                    throw new EndOfStreamException($"Unexpected EOF reading LZ4 XNB payload ({totalRead}/{compressedLength} bytes)");
                totalRead += read;
            }

            byte[] decompressed = new byte[uncompressedLength];
            int decoded = DecompressLz4Raw(compressed, compressedLength, decompressed, uncompressedLength);
            if (decoded != uncompressedLength)
                throw new InvalidDataException($"LZ4 XNB decompression mismatch: decoded={decoded}, expected={uncompressedLength}, compressed={compressedLength}");

            return new MemoryStream(decompressed, 0, uncompressedLength, writable: false, publiclyVisible: true);
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(compressed);
        }
    }

    /// <summary>
    /// Runs both LightMap blur passes in native ARM64 C when on iOS. Returns false on desktop tests
    /// so vanilla C# BlurPass executes normally when __Internal is absent.
    /// </summary>
    public static unsafe bool TryFastLightMapBlur(
        IntPtr colorsPtr, IntPtr maskPtr,
        int colorsLen, int maskLen,
        int width, int height, int nonVisiblePadding,
        float decayAir, float decaySolid,
        float waterR, float waterG, float waterB,
        float honeyR, float honeyG, float honeyB,
        ref ulong seed)
    {
        if (!OperatingSystem.IsIOS() || colorsPtr == IntPtr.Zero || maskPtr == IntPtr.Zero)
            return false;
        if (width <= 1 || height <= 1 || colorsLen < width * height || maskLen < width * height)
            return false;

        seed = NativeLightMapBlur(
            (float*)colorsPtr, (byte*)maskPtr,
            width, height, nonVisiblePadding,
            decayAir, decaySolid,
            waterR, waterG, waterB,
            honeyR, honeyG, honeyB,
            seed);
        return true;
    }

    private static unsafe uint PackCornerLight(
        float r0, float g0, float b0,
        float r1, float g1, float b1,
        float r2, float g2, float b2,
        float r3, float g3, float b3,
        float factor)
    {
        int ir = (int)((r0 + r1 + r2 + r3) * factor);
        int ig = (int)((g0 + g1 + g2 + g3) * factor);
        int ib = (int)((b0 + b1 + b2 + b3) * factor);
        if (ir > 255) ir = 255; else if (ir < 0) ir = 0;
        if (ig > 255) ig = 255; else if (ig < 0) ig = 0;
        if (ib > 255) ib = 255; else if (ib < 0) ib = 0;
        return (uint)ir | ((uint)ig << 8) | ((uint)ib << 16) | 0xFF000000u;
    }

    private static unsafe void SampleLightMap(
        float* colors, int colorsLen, int mapW, int mapH,
        int areaX, int areaY, int areaW, int areaH,
        int wx, int wy, out float r, out float g, out float b)
    {
        uint lx = (uint)(wx - areaX);
        uint ly = (uint)(wy - areaY);
        if (lx < (uint)areaW && ly < (uint)areaH && lx < (uint)mapW && ly < (uint)mapH)
        {
            uint idx = lx * (uint)mapH + ly;
            if (idx < (uint)colorsLen)
            {
                float* p = colors + (idx * 3u);
                r = p[0]; g = p[1]; b = p[2];
                return;
            }
        }
        r = 0f; g = 0f; b = 0f;
    }

    /// <summary>
    /// Fast AOT-compiled replacement for 9 virtual ILightingEngine::GetColor calls in Lighting.GetCornerColors.
    /// Reads LightingEngine._activeLightMap._colors (Vector3[mapW * mapH]) directly by pointer.
    /// </summary>
    public static unsafe bool TryFastCornerColors(
        IntPtr colorsPtr, int colorsLen,
        int mapW, int mapH,
        int areaX, int areaY, int areaW, int areaH,
        int x, int y, float factor,
        out uint topLeft, out uint topRight, out uint bottomLeft, out uint bottomRight)
    {
        if (colorsPtr == IntPtr.Zero || mapW <= 0 || mapH <= 0 || colorsLen <= 0)
        {
            topLeft = topRight = bottomLeft = bottomRight = 0;
            return false;
        }

        float* colors = (float*)colorsPtr;
        uint lx = (uint)(x - areaX);
        uint ly = (uint)(y - areaY);

        if (lx >= 1u && ly >= 1u &&
            lx + 1u < (uint)areaW && ly + 1u < (uint)areaH &&
            lx + 1u < (uint)mapW && ly + 1u < (uint)mapH)
        {
            uint colStride = (uint)mapH * 3u;
            uint centerOff = (lx * (uint)mapH + ly) * 3u;
            if (centerOff >= colStride + 3u && centerOff + colStride + 6u <= (uint)colorsLen * 3u)
            {
                float* mc = colors + centerOff;
                float* ml = mc - colStride;
                float* mr = mc + colStride;

                float tlr = ml[-3], tlg = ml[-2], tlb = ml[-1];
                float lr  = ml[0],  lg  = ml[1],  lb  = ml[2];
                float blr = ml[3],  blg = ml[4],  blb = ml[5];

                float tr  = mc[-3], tg  = mc[-2], tb  = mc[-1];
                float cr  = mc[0],  cg  = mc[1],  cb  = mc[2];
                float br  = mc[3],  bg  = mc[4],  bb  = mc[5];

                float trr = mr[-3], trg = mr[-2], trb = mr[-1];
                float rr  = mr[0],  rg  = mr[1],  rb  = mr[2];
                float brr = mr[3],  brg = mr[4],  brb = mr[5];

                topLeft     = PackCornerLight(tr, tg, tb, tlr, tlg, tlb, lr, lg, lb, cr, cg, cb, factor);
                topRight    = PackCornerLight(tr, tg, tb, trr, trg, trb, rr, rg, rb, cr, cg, cb, factor);
                bottomLeft  = PackCornerLight(br, bg, bb, blr, blg, blb, lr, lg, lb, cr, cg, cb, factor);
                bottomRight = PackCornerLight(br, bg, bb, brr, brg, brb, rr, rg, rb, cr, cg, cb, factor);
                return true;
            }
        }

        SampleLightMap(colors, colorsLen, mapW, mapH, areaX, areaY, areaW, areaH, x,     y,     out float cr2,  out float cg2,  out float cb2);
        SampleLightMap(colors, colorsLen, mapW, mapH, areaX, areaY, areaW, areaH, x,     y - 1, out float tr2,  out float tg2,  out float tb2);
        SampleLightMap(colors, colorsLen, mapW, mapH, areaX, areaY, areaW, areaH, x,     y + 1, out float br2,  out float bg2,  out float bb2);
        SampleLightMap(colors, colorsLen, mapW, mapH, areaX, areaY, areaW, areaH, x - 1, y,     out float lr2,  out float lg2,  out float lb2);
        SampleLightMap(colors, colorsLen, mapW, mapH, areaX, areaY, areaW, areaH, x + 1, y,     out float rr2,  out float rg2,  out float rb2);
        SampleLightMap(colors, colorsLen, mapW, mapH, areaX, areaY, areaW, areaH, x - 1, y - 1, out float tlr2, out float tlg2, out float tlb2);
        SampleLightMap(colors, colorsLen, mapW, mapH, areaX, areaY, areaW, areaH, x + 1, y - 1, out float trr2, out float trg2, out float trb2);
        SampleLightMap(colors, colorsLen, mapW, mapH, areaX, areaY, areaW, areaH, x - 1, y + 1, out float blr2, out float blg2, out float blb2);
        SampleLightMap(colors, colorsLen, mapW, mapH, areaX, areaY, areaW, areaH, x + 1, y + 1, out float brr2, out float brg2, out float brb2);

        topLeft     = PackCornerLight(tr2, tg2, tb2, tlr2, tlg2, tlb2, lr2, lg2, lb2, cr2, cg2, cb2, factor);
        topRight    = PackCornerLight(tr2, tg2, tb2, trr2, trg2, trb2, rr2, rg2, rb2, cr2, cg2, cb2, factor);
        bottomLeft  = PackCornerLight(br2, bg2, bb2, blr2, blg2, blb2, lr2, lg2, lb2, cr2, cg2, cb2, factor);
        bottomRight = PackCornerLight(br2, bg2, bb2, brr2, brg2, brb2, rr2, rg2, rb2, cr2, cg2, cb2, factor);
        return true;
    }

    /// <summary>
    /// Fast AOT-compiled replacement for Lighting.GetColor(int x, int y).
    /// </summary>
    public static unsafe bool TryFastGetColorPacked(
        IntPtr colorsPtr, int colorsLen,
        int mapW, int mapH,
        int areaX, int areaY, int areaW, int areaH,
        int x, int y, float scale255, out uint packed)
    {
        if (colorsPtr == IntPtr.Zero || mapW <= 0 || mapH <= 0 || colorsLen <= 0)
        {
            packed = 0xFF000000u;
            return false;
        }
        SampleLightMap((float*)colorsPtr, colorsLen, mapW, mapH, areaX, areaY, areaW, areaH, x, y, out float r, out float g, out float b);
        int ir = (int)(r * scale255);
        int ig = (int)(g * scale255);
        int ib = (int)(b * scale255);
        if (ir > 255) ir = 255; else if (ir < 0) ir = 0;
        if (ig > 255) ig = 255; else if (ig < 0) ig = 0;
        if (ib > 255) ib = 255; else if (ib < 0) ib = 0;
        packed = (uint)ir | ((uint)ig << 8) | ((uint)ib << 16) | 0xFF000000u;
        return true;
    }

    public static void BeginUpdateSample() => s_updateStartTs = Stopwatch.GetTimestamp();

    public static void EndUpdateSample()
    {
        if (s_updateStartTs != 0)
            s_accUpdateTicks += Stopwatch.GetTimestamp() - s_updateStartTs;
    }

    public static void BeginDrawSample() => s_drawStartTs = Stopwatch.GetTimestamp();

    /// <summary>
    /// Collects Mono SGen nursery/heap after heavy startup stages (fonts, ContentSamples, mods).
    /// Note: GCSettings.LargeObjectHeapCompactionMode.CompactOnce is avoided because Mono SetLOHCompactionMode
    /// throws PlatformNotSupportedException for non-Default values.
    /// </summary>
    public static void TrimStartupMemory(string? stage = null)
    {
        try
        {
            DeferredFontCache.ReleaseScratchBuffers();
            GC.Collect(2, GCCollectionMode.Aggressive, blocking: true, compacting: false);
            GC.WaitForPendingFinalizers();
            GC.Collect(2, GCCollectionMode.Aggressive, blocking: true, compacting: false);
            if (OperatingSystem.IsIOS())
                NativeTrimMemory();

            if (!string.IsNullOrEmpty(stage))
            {
                ulong rssMb = OperatingSystem.IsIOS() ? NativeGetProcessMemoryBytes() / (1024UL * 1024UL) : (ulong)GC.GetTotalMemory(false) / (1024UL * 1024UL);
                Console.WriteLine($"[TMLMono.Mem] {stage}: phys~{rssMb}MB, managed={GC.GetTotalMemory(false) / (1024 * 1024)}MB");
            }
        }
        catch
        {
        }
    }

    /// <summary>
    /// Called once per frame after Main.Draw completes: disposes frame-safe evicted font pages,
    /// records frame-stage timings every 10s, and trims cold pages / memory when footprint grows high.
    /// </summary>
    public static void OnAfterDrawMemoryCheck()
    {
        if (s_drawStartTs != 0)
        {
            s_accDrawTicks += Stopwatch.GetTimestamp() - s_drawStartTs;
            s_perfFrames++;
        }

        DeferredFontCache.PumpEndOfFrame();
        if (!OperatingSystem.IsIOS())
            return;

        long now = Environment.TickCount64;
        if (now - s_lastPerfLogMs >= 10000 && s_perfFrames > 0)
        {
            s_lastPerfLogMs = now;
            double freq = Stopwatch.Frequency / 1000.0;
            double avgUpd = (s_accUpdateTicks / freq) / s_perfFrames;
            double avgDraw = (s_accDrawTicks / freq) / s_perfFrames;
            s_accUpdateTicks = 0;
            s_accDrawTicks = 0;
            s_perfFrames = 0;
            try
            {
                NativeGetFpsSnapshot(out int liveFps, out int liveFrameMs);
                DeferredFontCache.GetStats(out int pages, out long vramBytes, out long matCnt, out long evCnt);
                ulong physMb = NativeGetProcessMemoryBytes() / (1024UL * 1024UL);
                Console.WriteLine($"[TMLMono.Perf] fps={liveFps} frame={liveFrameMs}ms (upd={avgUpd:F1}ms draw={avgDraw:F1}ms) fontPages={pages} ({vramBytes / (1024 * 1024)}MB mat={matCnt} ev={evCnt}) phys={physMb}MB");
            }
            catch { }
        }

        if (now - s_lastAutoTrimMs < 15000)
            return;
        s_lastAutoTrimMs = now;

        try
        {
            ulong footprint = NativeGetProcessMemoryBytes();
            if (footprint > 1600UL * 1024UL * 1024UL)
            {
                DeferredFontCache.EvictColdPagesByBytes(DeferredFontCache.SoftTrimFontVramBytes);
                if (footprint > 1750UL * 1024UL * 1024UL && (now - s_lastGcCollectMs >= 45000))
                {
                    s_lastGcCollectMs = now;
                    GC.Collect(2, GCCollectionMode.Optimized, blocking: false, compacting: false);
                }
                NativeTrimMemory();
            }
        }
        catch
        {
        }
    }
}
