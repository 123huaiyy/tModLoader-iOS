using System.Buffers;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.CompilerServices;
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
    private static bool s_perfDetailPending;

    // 2-slot persistent GCHandle cache for LightingEngine._activeLightMap/_workingLightMap Vector3[] swaps
    private static readonly object s_lightCacheLock = new object();
    private static object? s_cachedLightEngine;
    private static Array? s_pinArr0;
    private static Array? s_pinArr1;
    private static GCHandle s_pinH0;
    private static GCHandle s_pinH1;
    private static IntPtr s_pinPtr0;
    private static IntPtr s_pinPtr1;
    private static bool s_pinUseNextZero;
    private static IntPtr s_activeColorsPtr;
    private static int s_activeColorsLen;
    private static int s_activeMapW;
    private static int s_activeMapH;
    private static int s_activeAreaX;
    private static int s_activeAreaY;
    private static int s_activeAreaW;
    private static int s_activeAreaH;

    private const int MeasureCacheSize = 1024;
    private const int MeasureCacheMaxLen = 160;

    private struct MeasureCacheEntry
    {
        public object? Font;
        public string? Text;
        public int Hash;
        public int LineSpacing;
        public float CharSpacing;
        public float Width;
        public float Height;
    }

    [ThreadStatic]
    private static MeasureCacheEntry[]? t_measureCache;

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

    /// <summary>
    /// Persistently pins and caches the active LightingEngine lightmap (and working swap buffer in a 2-slot ring)
    /// once per LightingEngine.Present() instead of pinning per tile inside Mono Interpreter.
    /// </summary>
    public static void SyncActiveLightMap(
        object? engine, Array? colorsArray,
        int mapW, int mapH,
        int areaX, int areaY, int areaW, int areaH)
    {
        if (engine == null || colorsArray == null || colorsArray.Length <= 0 || mapW <= 0 || mapH <= 0)
        {
            ClearActiveLightMap();
            return;
        }

        lock (s_lightCacheLock)
        {
            IntPtr ptr = IntPtr.Zero;
            if (ReferenceEquals(colorsArray, s_pinArr0) && s_pinH0.IsAllocated)
            {
                ptr = s_pinPtr0;
            }
            else if (ReferenceEquals(colorsArray, s_pinArr1) && s_pinH1.IsAllocated)
            {
                ptr = s_pinPtr1;
            }
            else
            {
                GCHandle newHandle;
                IntPtr newPtr;
                try
                {
                    newHandle = GCHandle.Alloc(colorsArray, GCHandleType.Pinned);
                    newPtr = newHandle.AddrOfPinnedObject();
                }
                catch
                {
                    s_cachedLightEngine = null;
                    s_activeColorsPtr = IntPtr.Zero;
                    s_activeColorsLen = 0;
                    return;
                }

                // Clear active pointer before freeing an evicted pin handle.
                s_activeColorsPtr = IntPtr.Zero;
                s_activeColorsLen = 0;

                if (s_pinUseNextZero)
                {
                    if (s_pinH0.IsAllocated)
                        s_pinH0.Free();
                    s_pinArr0 = colorsArray;
                    s_pinH0 = newHandle;
                    s_pinPtr0 = newPtr;
                }
                else
                {
                    if (s_pinH1.IsAllocated)
                        s_pinH1.Free();
                    s_pinArr1 = colorsArray;
                    s_pinH1 = newHandle;
                    s_pinPtr1 = newPtr;
                }
                s_pinUseNextZero = !s_pinUseNextZero;
                ptr = newPtr;
            }

            s_cachedLightEngine = engine;
            s_activeMapW = mapW;
            s_activeMapH = mapH;
            s_activeAreaX = areaX;
            s_activeAreaY = areaY;
            s_activeAreaW = areaW;
            s_activeAreaH = areaH;
            s_activeColorsLen = colorsArray.Length;
            s_activeColorsPtr = ptr;
        }
    }

    public static void ClearActiveLightMap()
    {
        lock (s_lightCacheLock)
        {
            s_cachedLightEngine = null;
            s_activeColorsPtr = IntPtr.Zero;
            s_activeColorsLen = 0;
            s_activeMapW = 0;
            s_activeMapH = 0;
        }
    }

    /// <summary>
    /// Cached AOT replacement for Lighting.GetCornerColors: reads persistently pinned _activeLightMap._colors
    /// and writes 4 packed Color values directly into VertexColors* (16 bytes).
    /// </summary>
    public static unsafe bool TryFastCornerColorsCached(
        object? activeEngine, int x, int y, float factor, IntPtr outVertexColorsPtr)
    {
        IntPtr colorsPtr = s_activeColorsPtr;
        if (colorsPtr == IntPtr.Zero || !ReferenceEquals(activeEngine, s_cachedLightEngine) || outVertexColorsPtr == IntPtr.Zero)
            return false;

        int mapW = s_activeMapW;
        int mapH = s_activeMapH;
        int colorsLen = s_activeColorsLen;
        int areaX = s_activeAreaX;
        int areaY = s_activeAreaY;
        int areaW = s_activeAreaW;
        int areaH = s_activeAreaH;

        float* colors = (float*)colorsPtr;
        uint* dst = (uint*)outVertexColorsPtr;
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

                dst[0] = PackCornerLight(tr, tg, tb, tlr, tlg, tlb, lr, lg, lb, cr, cg, cb, factor);
                dst[1] = PackCornerLight(tr, tg, tb, trr, trg, trb, rr, rg, rb, cr, cg, cb, factor);
                dst[2] = PackCornerLight(br, bg, bb, blr, blg, blb, lr, lg, lb, cr, cg, cb, factor);
                dst[3] = PackCornerLight(br, bg, bb, brr, brg, brb, rr, rg, rb, cr, cg, cb, factor);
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

        dst[0] = PackCornerLight(tr2, tg2, tb2, tlr2, tlg2, tlb2, lr2, lg2, lb2, cr2, cg2, cb2, factor);
        dst[1] = PackCornerLight(tr2, tg2, tb2, trr2, trg2, trb2, rr2, rg2, rb2, cr2, cg2, cb2, factor);
        dst[2] = PackCornerLight(br2, bg2, bb2, blr2, blg2, blb2, lr2, lg2, lb2, cr2, cg2, cb2, factor);
        dst[3] = PackCornerLight(br2, bg2, bb2, brr2, brg2, brb2, rr2, rg2, rb2, cr2, cg2, cb2, factor);
        return true;
    }

    /// <summary>
    /// Cached AOT replacement for Lighting.GetColor(int, int) and Lighting.GetColor(Point):
    /// writes packed RGBA directly into Color* (4 bytes).
    /// </summary>
    public static unsafe bool TryFastGetColorCached(
        object? activeEngine, int x, int y, float scale255, IntPtr outColorPtr)
    {
        IntPtr colorsPtr = s_activeColorsPtr;
        if (colorsPtr == IntPtr.Zero || !ReferenceEquals(activeEngine, s_cachedLightEngine) || outColorPtr == IntPtr.Zero)
            return false;

        SampleLightMap(
            (float*)colorsPtr, s_activeColorsLen,
            s_activeMapW, s_activeMapH,
            s_activeAreaX, s_activeAreaY, s_activeAreaW, s_activeAreaH,
            x, y, out float r, out float g, out float b);

        int ir = (int)(r * scale255);
        int ig = (int)(g * scale255);
        int ib = (int)(b * scale255);
        if (ir > 255) ir = 255; else if (ir < 0) ir = 0;
        if (ig > 255) ig = 255; else if (ig < 0) ig = 0;
        if (ib > 255) ib = 255; else if (ib < 0) ib = 0;
        *(uint*)outColorPtr = (uint)ir | ((uint)ig << 8) | ((uint)ib << 16) | 0xFF000000u;
        return true;
    }

    /// <summary>
    /// Cached AOT replacement for Lighting.GetColor(int, int, Color) and Lighting.GetColor(Point, Color):
    /// multiplies cached lightmap sample by oldColor RGB (preserving A or forcing 255 according to preserveAlpha).
    /// </summary>
    public static unsafe bool TryFastGetColorTintedCached(
        object? activeEngine, int x, int y, uint oldPacked, float brightnessScale, bool preserveAlpha, IntPtr outColorPtr)
    {
        IntPtr colorsPtr = s_activeColorsPtr;
        if (colorsPtr == IntPtr.Zero || !ReferenceEquals(activeEngine, s_cachedLightEngine) || outColorPtr == IntPtr.Zero)
            return false;

        SampleLightMap(
            (float*)colorsPtr, s_activeColorsLen,
            s_activeMapW, s_activeMapH,
            s_activeAreaX, s_activeAreaY, s_activeAreaW, s_activeAreaH,
            x, y, out float r, out float g, out float b);

        float oldR = (oldPacked & 0xFFu);
        float oldG = ((oldPacked >> 8) & 0xFFu);
        float oldB = ((oldPacked >> 16) & 0xFFu);
        uint outA = preserveAlpha ? (oldPacked & 0xFF000000u) : 0xFF000000u;

        int ir = (int)(r * oldR * brightnessScale);
        int ig = (int)(g * oldG * brightnessScale);
        int ib = (int)(b * oldB * brightnessScale);
        if (ir > 255) ir = 255; else if (ir < 0) ir = 0;
        if (ig > 255) ig = 255; else if (ig < 0) ig = 0;
        if (ib > 255) ib = 255; else if (ib < 0) ib = 0;
        *(uint*)outColorPtr = (uint)ir | ((uint)ig << 8) | ((uint)ib << 16) | outA;
        return true;
    }

    /// <summary>
    /// Native AOT replacement for FNA SpriteBatch.GenerateVertexInfo (eliminates 321-IL-op interpreted vertex packing
    /// on every UI element, glyph, menu widget, sprite, and render target quad).
    /// </summary>
    public static unsafe void FastSbGenerateVertexInfo(
        IntPtr spritePtr,
        float sourceX, float sourceY, float sourceW, float sourceH,
        float destinationX, float destinationY, float destinationW, float destinationH,
        uint packedColor,
        float originX, float originY,
        float rotationSin, float rotationCos,
        float depth,
        byte effects)
    {
        float* f = (float*)spritePtr;
        uint* u = (uint*)spritePtr;

        float cx0 = -originX * destinationW;
        float cx1 = cx0 + destinationW;
        float cy0 = -originY * destinationH;
        float cy1 = cy0 + destinationH;

        byte e = (byte)(effects & 3);
        float uL = (e & 1) != 0 ? (sourceX + sourceW) : sourceX;
        float uR = (e & 1) != 0 ? sourceX : (sourceX + sourceW);
        float vT = (e & 2) != 0 ? (sourceY + sourceH) : sourceY;
        float vB = (e & 2) != 0 ? sourceY : (sourceY + sourceH);

        if (rotationSin == 0f && rotationCos == 1f)
        {
            float px0 = cx0 + destinationX;
            float px1 = cx1 + destinationX;
            float py0 = cy0 + destinationY;
            float py1 = cy1 + destinationY;

            // Corner 0 (TL)
            f[0] = px0; f[1] = py0; f[2] = depth; u[3] = packedColor; f[4] = uL; f[5] = vT;
            // Corner 1 (TR)
            f[6] = px1; f[7] = py0; f[8] = depth; u[9] = packedColor; f[10] = uR; f[11] = vT;
            // Corner 2 (BL)
            f[12] = px0; f[13] = py1; f[14] = depth; u[15] = packedColor; f[16] = uL; f[17] = vB;
            // Corner 3 (BR)
            f[18] = px1; f[19] = py1; f[20] = depth; u[21] = packedColor; f[22] = uR; f[23] = vB;
            return;
        }

        // General rotated quad: (-sin * cy + cos * cx + dx, cos * cy + sin * cx + dy)
        float rx0 = rotationCos * cx0 + destinationX;
        float rx1 = rotationCos * cx1 + destinationX;
        float sx0 = rotationSin * cx0 + destinationY;
        float sx1 = rotationSin * cx1 + destinationY;
        float msy0 = -rotationSin * cy0;
        float msy1 = -rotationSin * cy1;
        float cyr0 = rotationCos * cy0;
        float cyr1 = rotationCos * cy1;

        f[0] = rx0 + msy0; f[1] = cyr0 + sx0; f[2] = depth; u[3] = packedColor; f[4] = uL; f[5] = vT;
        f[6] = rx1 + msy0; f[7] = cyr0 + sx1; f[8] = depth; u[9] = packedColor; f[10] = uR; f[11] = vT;
        f[12] = rx0 + msy1; f[13] = cyr1 + sx0; f[14] = depth; u[15] = packedColor; f[16] = uL; f[17] = vB;
        f[18] = rx1 + msy1; f[19] = cyr1 + sx1; f[20] = depth; u[21] = packedColor; f[22] = uR; f[23] = vB;
    }

    /// <summary>
    /// Native AOT replacement for Terraria.Graphics.TileBatch.QueueSprite vertex calculation &amp; packing.
    /// Reads destinationRect/origin/colors/sourceRect/texCoordTL/texCoordBR from caller stack args by IntPtr
    /// and writes 4 contiguous VertexPositionColorTexture elements (96 bytes).
    /// </summary>
    public static unsafe void FastTileBatchFillVertsPtr(
        IntPtr destRectPtr, IntPtr originPtr, IntPtr colorsPtr,
        IntPtr srcRectPtr, IntPtr texTLPtr, IntPtr texBRPtr,
        float depth, float rotation, IntPtr dstVertsPtr)
    {
        float* d = (float*)destRectPtr;
        float* o = (float*)originPtr;
        uint* c = (uint*)colorsPtr;
        float* s = (float*)srcRectPtr;
        float* tl = (float*)texTLPtr;
        float* br = (float*)texBRPtr;
        float* v = (float*)dstVertsPtr;
        uint* vu = (uint*)dstVertsPtr;

        float dx = d[0], dy = d[1], dw = d[2], dh = d[3];
        float oxS = (o[0] / s[2]) * dw;
        float oyS = (o[1] / s[3]) * dh;

        float uTL = tl[0], vTL = tl[1];
        float uBR = br[0], vBR = br[1];
        uint c0 = c[0], c1 = c[1], c2 = c[2], c3 = c[3];

        if (rotation == 0f)
        {
            float px0 = dx + oxS;
            float px1 = px0 + dw;
            float py0 = dy + oyS;
            float py1 = py0 + dh;

            v[0] = px0;  v[1] = py0;  v[2] = depth;  vu[3] = c0;  v[4] = uTL;  v[5] = vTL;
            v[6] = px1;  v[7] = py0;  v[8] = depth;  vu[9] = c1;  v[10] = uBR; v[11] = vTL;
            v[12] = px0; v[13] = py1; v[14] = depth; vu[15] = c2; v[16] = uTL; v[17] = vBR;
            v[18] = px1; v[19] = py1; v[20] = depth; vu[21] = c3; v[22] = uBR; v[23] = vBR;
            return;
        }

        float cos = MathF.Cos(rotation);
        float sin = MathF.Sin(rotation);
        float ox1 = oxS + dw;
        float oy1 = oyS + dh;

        float rx0 = oxS * cos + dx;
        float rx1 = ox1 * cos + dx;
        float sx0 = oxS * sin + dy;
        float sx1 = ox1 * sin + dy;
        float msy0 = -oyS * sin;
        float msy1 = -oy1 * sin;
        float cy0 = oyS * cos;
        float cy1 = oy1 * cos;

        v[0]  = rx0 + msy0; v[1]  = sx0 + cy0; v[2]  = depth; vu[3]  = c0; v[4]  = uTL; v[5]  = vTL;
        v[6]  = rx1 + msy0; v[7]  = sx1 + cy0; v[8]  = depth; vu[9]  = c1; v[10] = uBR; v[11] = vTL;
        v[12] = rx0 + msy1; v[13] = sx0 + cy1; v[14] = depth; vu[15] = c2; v[16] = uTL; v[17] = vBR;
        v[18] = rx1 + msy1; v[19] = sx1 + cy1; v[20] = depth; vu[21] = c3; v[22] = uBR; v[23] = vBR;
    }

    public static unsafe bool TryGetMeasureStringCache(
        object? font, string? text, int lineSpacing, float charSpacing, IntPtr outVec2Ptr)
    {
        if (font == null || string.IsNullOrEmpty(text) || text.Length > MeasureCacheMaxLen || outVec2Ptr == IntPtr.Zero)
            return false;

        MeasureCacheEntry[]? cache = t_measureCache;
        if (cache == null)
            return false;

        int hash = HashCode.Combine(
            RuntimeHelpers.GetHashCode(font),
            text.GetHashCode(StringComparison.Ordinal),
            lineSpacing,
            BitConverter.SingleToInt32Bits(charSpacing));
        ref MeasureCacheEntry e = ref cache[hash & (MeasureCacheSize - 1)];
        if (e.Hash == hash &&
            ReferenceEquals(e.Font, font) &&
            e.LineSpacing == lineSpacing &&
            e.CharSpacing == charSpacing &&
            string.Equals(e.Text, text, StringComparison.Ordinal))
        {
            float* dst = (float*)outVec2Ptr;
            dst[0] = e.Width;
            dst[1] = e.Height;
            return true;
        }
        return false;
    }

    public static void StoreMeasureStringCache(
        object? font, string? text, int lineSpacing, float charSpacing, float width, float height)
    {
        if (font == null || string.IsNullOrEmpty(text) || text.Length > MeasureCacheMaxLen)
            return;

        MeasureCacheEntry[] cache = t_measureCache ??= new MeasureCacheEntry[MeasureCacheSize];
        int hash = HashCode.Combine(
            RuntimeHelpers.GetHashCode(font),
            text.GetHashCode(StringComparison.Ordinal),
            lineSpacing,
            BitConverter.SingleToInt32Bits(charSpacing));
        ref MeasureCacheEntry e = ref cache[hash & (MeasureCacheSize - 1)];
        e.Font = font;
        e.Text = text;
        e.Hash = hash;
        e.LineSpacing = lineSpacing;
        e.CharSpacing = charSpacing;
        e.Width = width;
        e.Height = height;
    }

    public static bool ConsumePerfDetailRequest()
    {
        if (!s_perfDetailPending)
            return false;
        s_perfDetailPending = false;
        return true;
    }

    public static void ReportPerfDetailTimings(
        float ltMap, float ltScan, float ltBlur,
        float drSolid, float drNonSolid, float drWall, float drBg, float drWater,
        float detSky, float detSurf, float detWf,
        float detNpc, float detProj, float detPlr, float detDust,
        float detUi, float detRPlr, float detRItm, float detRUi)
    {
        Console.WriteLine(
            $"[TMLMono.PerfDetail] lt(map={ltMap:F1} sc={ltScan:F1} bl={ltBlur:F1}) " +
            $"dr(sol={drSolid:F1} nsl={drNonSolid:F1} wl={drWall:F1} bg={drBg:F1} wt={drWater:F1}) " +
            $"det(sky={detSky:F1} srf={detSurf:F1} wf={detWf:F1} npc={detNpc:F1} prj={detProj:F1} " +
            $"plr={detPlr:F1} dst={detDust:F1} ui={detUi:F1} rPl={detRPlr:F1} rIt={detRItm:F1} rUi={detRUi:F1})");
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
                s_perfDetailPending = true;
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
