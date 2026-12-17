using System.Buffers;
using System.Globalization;
using System.Runtime;
using System.Runtime.InteropServices;

namespace TMLMono.GameFixes;

/// <summary>
/// Runtime helpers injected into FNA, ReLogic, and tModLoader to normalize iOS invariant culture names,
/// accelerate splash/asset startup under Mono Interpreter, decode LZ4 XNB assets via C,
/// and keep iOS physical memory footprint controlled.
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

    /// <summary>
    /// Test-only hooks used on desktop unit test runs where native __Internal LZ4 symbols are absent.
    /// </summary>
    public static Func<byte[], int, byte[], int, int>? DesktopLz4Hook { get; set; }
    public static Func<byte[], int, byte[], int, int>? DesktopLz4CompressHook { get; set; }

    private static long s_lastAutoTrimMs;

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
    /// Compacts Mono SGen Large Object Space after heavy startup allocations (fonts, XNBs, ContentSamples).
    /// </summary>
    public static void TrimStartupMemory(string? stage = null)
    {
        try
        {
            DeferredFontCache.ReleaseScratchBuffers();
            GCSettings.LargeObjectHeapCompactionMode = GCLargeObjectHeapCompactionMode.CompactOnce;
            GC.Collect(2, GCCollectionMode.Aggressive, blocking: true, compacting: true);
            GC.WaitForPendingFinalizers();
            GCSettings.LargeObjectHeapCompactionMode = GCLargeObjectHeapCompactionMode.CompactOnce;
            GC.Collect(2, GCCollectionMode.Aggressive, blocking: true, compacting: true);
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
    /// Called once per frame after Main.Draw completes: disposes frame-safe evicted font pages
    /// and gently trims LOH/cold font pages if iOS physical footprint grows past 1.15 GB.
    /// </summary>
    public static void OnAfterDrawMemoryCheck()
    {
        DeferredFontCache.PumpEndOfFrame();
        if (!OperatingSystem.IsIOS())
            return;

        long now = Environment.TickCount64;
        if (now - s_lastAutoTrimMs < 15000)
            return;
        s_lastAutoTrimMs = now;

        try
        {
            ulong footprint = NativeGetProcessMemoryBytes();
            if (footprint > 1150UL * 1024UL * 1024UL)
            {
                DeferredFontCache.EvictColdPages(maxToKeep: 28);
                GCSettings.LargeObjectHeapCompactionMode = GCLargeObjectHeapCompactionMode.CompactOnce;
                GC.Collect(2, GCCollectionMode.Optimized, blocking: false, compacting: true);
                NativeTrimMemory();
            }
        }
        catch
        {
        }
    }
}
