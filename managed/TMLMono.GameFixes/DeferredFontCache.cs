using System.Buffers;
using System.Collections;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace TMLMono.GameFixes;

/// <summary>
/// Defers GPU Texture2D materialization of ReLogic DynamicSpriteFont pages until glyphs on a page
/// are actually drawn, keeping compressed DXT3 blocks (~35-45 MB) instead of expanding all 797
/// font pages (~822 MB) into iOS OpenGL ES RGBA8 textures at startup.
/// </summary>
public static class DeferredFontCache
{
    private const int SurfaceFormatColor = 0;
    private const int SurfaceFormatDxt3 = 5;
    // Simplified Chinese glyphs span 150-250 256x256 pages (~0.25 MB each = ~38-63 MB total),
    // while Death_Text 512x512 pages are 1 MB each (467 MB total). Bounding by VRAM bytes prevents
    // CJK UI page thrashing while keeping large Death_Text cold-evicted first.
    private const long MaxActiveFontVramBytes = 144L * 1024L * 1024L;
    internal const long SoftTrimFontVramBytes = 112L * 1024L * 1024L;
    private const int LargeFontPageThresholdBytes = 512 * 1024;

    [DllImport("__Internal", EntryPoint = "tml_bridge_decode_dxt3_to_rgba8")]
    private static unsafe extern int NativeDecodeDxt3ToRgba8(
        byte* src, int srcLen, int width, int height, byte* dst, int dstLen);

    private sealed class DeferredPage
    {
        public int PageIndex;
        public int Format;
        public int Width;
        public int Height;
        public int RawLength;
        public bool IsLz4;
        public byte[] CompressedData = Array.Empty<byte>();
        public object? MaterializedTex;
        public long LastUsedFrame;
        public LinkedListNode<(FontEntry Entry, DeferredPage Page)>? LruNode;
        public int VramBytes => (Width > 0 && Height > 0) ? checked(Width * Height * 4) : 0;
    }

    private sealed class FontEntry
    {
        public object FontObj = null!;
        public readonly List<DeferredPage?> Pages = new();
        public readonly Dictionary<char, int> CharToPage = new();
        public char[][] PageChars = Array.Empty<char[]>();
        public IDictionary? SpriteCharsDict;
        public char DefaultChar;
        public int DefaultCharPage = -1;
    }

    private static readonly object s_sync = new();
    private static readonly ConditionalWeakTable<object, FontEntry> s_fonts = new();
    private static readonly LinkedList<(FontEntry Entry, DeferredPage Page)> s_lru = new();
    private static readonly Queue<(object Tex, long EvictFrame)> s_pendingDispose = new();

    private static long s_frameIndex;
    private static long s_activeVramBytes;
    private static long s_materializeCount;
    private static long s_evictCount;
    private static byte[]? s_rawScratch;
    private static byte[]? s_rgbaScratch;

    // Cached reflection members (resolved lazily at runtime with zero compile-time FNA/ReLogic deps)
    private static FieldInfo? s_readerVersionField;
    private static FieldInfo? s_readerPlatformField;
    private static FieldInfo? s_typeReadersField;
    private static bool s_readerFieldsResolved;

    private static FieldInfo? s_fontPageCharsField;
    private static FieldInfo? s_defaultCharField;
    private static FieldInfo? s_defaultCharDataField;
    private static FieldInfo? s_scdTextureField;
    private static PropertyInfo? s_sbGraphicsDeviceProp;
    private static ConstructorInfo? s_tex2dCtor;
    private static MethodInfo? s_tex2dSetDataPtr;
    private static PropertyInfo? s_tex2dDisposedProp;

    /// <summary>
    /// Optional test hook allowing desktop unit tests to materialize textures without a real GraphicsDevice.
    /// Args: (graphicsDevice, width, height, rgbaBytes) -> texture object.
    /// </summary>
    public static Func<object?, int, int, byte[], object>? DesktopTextureFactoryHook { get; set; }

    public static void ReleaseScratchBuffers()
    {
        lock (s_sync)
        {
            s_rawScratch = null;
            s_rgbaScratch = null;
        }
    }

    /// <summary>
    /// Intercepts DynamicSpriteFontReader.Read page Texture2D reads. Returns true (with null left for FontPage.Texture)
    /// when the page is compressed & deferred cleanly; returns false with stream rewound on unsupported formats.
    /// </summary>
    public static bool TryDeferFontPage(BinaryReader reader, object? font, int pageIndex)
    {
        if (reader == null || font == null || !reader.BaseStream.CanSeek)
            return false;

        long startPos = reader.BaseStream.Position;
        try
        {
            ResolveContentReaderFields(reader.GetType());
            int version = s_readerVersionField?.GetValue(reader) is int v ? v : 0;
            char platform = s_readerPlatformField?.GetValue(reader) is char p ? p : '\0';
            if (version < 5 || platform == 'x')
                return false;

            int typeId = reader.Read7BitEncodedInt();
            if (typeId == 0)
            {
                // Null Texture2D entry in XNB
                FontEntry emptyEntry = s_fonts.GetOrCreateValue(font);
                EnsurePageSlot(emptyEntry, pageIndex, null);
                return true;
            }

            if (s_typeReadersField?.GetValue(reader) is Array typeReaders)
            {
                if (typeId < 1 || typeId > typeReaders.Length)
                {
                    reader.BaseStream.Position = startPos;
                    return false;
                }
                string? readerName = typeReaders.GetValue(typeId - 1)?.GetType().Name;
                if (readerName == null || !readerName.Contains("Texture2DReader", StringComparison.Ordinal))
                {
                    reader.BaseStream.Position = startPos;
                    return false;
                }
            }
            else
            {
                reader.BaseStream.Position = startPos;
                return false;
            }

            int fmt = reader.ReadInt32();
            int width = reader.ReadInt32();
            int height = reader.ReadInt32();
            int mipCount = reader.ReadInt32();
            if (mipCount < 1 || width <= 0 || height <= 0 || (fmt != SurfaceFormatDxt3 && fmt != SurfaceFormatColor))
            {
                reader.BaseStream.Position = startPos;
                return false;
            }

            int sz = reader.ReadInt32();
            if (mipCount != 1 || sz <= 0 || sz > 16 * 1024 * 1024)
            {
                reader.BaseStream.Position = startPos;
                return false;
            }

            byte[] payload;
            bool isLz4;
            lock (s_sync)
            {
                if (s_rawScratch == null || s_rawScratch.Length < sz)
                    s_rawScratch = new byte[Math.Max(sz, 256 * 1024)];

                int totalRead = 0;
                while (totalRead < sz)
                {
                    int n = reader.BaseStream.Read(s_rawScratch, totalRead, sz - totalRead);
                    if (n <= 0)
                        throw new EndOfStreamException($"Truncated Texture2D font page ({totalRead}/{sz} bytes)");
                    totalRead += n;
                }

                CompatStartupHelpers.CompressLz4Raw(s_rawScratch, sz, out payload, out isLz4);
            }

            var page = new DeferredPage
            {
                PageIndex = pageIndex,
                Format = fmt,
                Width = width,
                Height = height,
                RawLength = sz,
                IsLz4 = isLz4,
                CompressedData = payload,
            };

            FontEntry entry = s_fonts.GetOrCreateValue(font);
            entry.FontObj = font;
            EnsurePageSlot(entry, pageIndex, page);
            return true;
        }
        catch
        {
            if (reader.BaseStream.CanSeek)
                reader.BaseStream.Position = startPos;
            return false;
        }
    }

    /// <summary>
    /// Called at the end of DynamicSpriteFont.SetPages to bind char -> pageIndex mappings.
    /// </summary>
    public static void BindDeferredFontPages(object? font, Array? pages, object? spriteCharsObj)
    {
        if (font == null || pages == null || spriteCharsObj is not IDictionary spriteCharsDict)
            return;
        if (!s_fonts.TryGetValue(font, out FontEntry? entry))
            return;

        lock (s_sync)
        {
            entry.FontObj = font;
            entry.SpriteCharsDict = spriteCharsDict;
            entry.PageChars = new char[pages.Length][];
            entry.CharToPage.Clear();

            Type fontType = font.GetType();
            s_defaultCharField ??= fontType.GetField("DefaultCharacter", BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic);
            s_defaultCharDataField ??= fontType.GetField("_defaultCharacterData", BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic);
            if (s_defaultCharField?.GetValue(font) is char dc)
                entry.DefaultChar = dc;

            for (int i = 0; i < pages.Length; i++)
            {
                object? pageObj = pages.GetValue(i);
                if (pageObj == null)
                    continue;
                if (i >= entry.Pages.Count || entry.Pages[i] == null)
                    continue;

                s_fontPageCharsField ??= pageObj.GetType().GetField("Characters", BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic);
                if (s_fontPageCharsField?.GetValue(pageObj) is IList<char> chars)
                {
                    char[] arr = new char[chars.Count];
                    for (int c = 0; c < chars.Count; c++)
                    {
                        char ch = chars[c];
                        arr[c] = ch;
                        entry.CharToPage[ch] = i;
                        if (ch == entry.DefaultChar)
                            entry.DefaultCharPage = i;
                    }
                    entry.PageChars[i] = arr;
                }
            }

            if (s_scdTextureField == null && spriteCharsDict.Count > 0)
            {
                IDictionaryEnumerator e = spriteCharsDict.GetEnumerator();
                if (e.MoveNext() && e.Value != null)
                    s_scdTextureField = e.Value.GetType().GetField("Texture", BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic);
            }

            s_rawScratch = null;
        }
    }

    /// <summary>
    /// Fast fallback called from DynamicSpriteFont.InternalDraw ONLY when SpriteCharacterData.Texture is null.
    /// Materializes the backing Texture2D for the glyph's page on demand and caches it across all glyphs on that page.
    /// </summary>
    public static object? MaterializeGlyphTexture(object? font, char ch, object? spriteBatch)
    {
        if (font == null || !s_fonts.TryGetValue(font, out FontEntry? entry))
            return null;

        lock (s_sync)
        {
            if (!entry.CharToPage.TryGetValue(ch, out int pageIdx))
            {
                if (!entry.CharToPage.TryGetValue(entry.DefaultChar, out pageIdx))
                    return null;
            }

            if (pageIdx < 0 || pageIdx >= entry.Pages.Count)
                return null;
            DeferredPage? page = entry.Pages[pageIdx];
            if (page == null)
                return null;

            if (page.MaterializedTex != null && !IsTextureDisposed(page.MaterializedTex))
            {
                TouchPageLru(entry, page);
                ApplyPageTextureToDictionary(entry, pageIdx, page.MaterializedTex);
                return page.MaterializedTex;
            }

            object? gd = GetGraphicsDevice(spriteBatch);
            object tex = BuildTexture2DFromPage(page, gd);
            if (page.MaterializedTex != null)
                s_activeVramBytes = Math.Max(0, s_activeVramBytes - page.VramBytes);
            page.MaterializedTex = tex;
            s_activeVramBytes += page.VramBytes;
            s_materializeCount++;
            TouchPageLru(entry, page);
            ApplyPageTextureToDictionary(entry, pageIdx, tex);

            EvictColdPagesByBytesLocked(MaxActiveFontVramBytes);
            return tex;
        }
    }

    public static void PumpEndOfFrame()
    {
        lock (s_sync)
        {
            s_frameIndex++;
            FlushPendingDisposalsLocked(forceAll: false);
        }
    }

    public static void EvictColdPages(int maxToKeep)
    {
        lock (s_sync)
        {
            EvictColdPagesLocked(maxToKeep);
            FlushPendingDisposalsLocked(forceAll: false);
        }
    }

    public static void EvictColdPagesByBytes(long maxVramBytes)
    {
        lock (s_sync)
        {
            EvictColdPagesByBytesLocked(maxVramBytes);
            FlushPendingDisposalsLocked(forceAll: false);
        }
    }

    public static void GetStats(out int activePages, out long activeVramBytes, out long materializeCount, out long evictCount)
    {
        lock (s_sync)
        {
            activePages = s_lru.Count;
            activeVramBytes = s_activeVramBytes;
            materializeCount = s_materializeCount;
            evictCount = s_evictCount;
        }
    }

    public static void DecodeDxt3ToRgba8(ReadOnlySpan<byte> src, int width, int height, Span<byte> dst)
    {
        int bw = (width + 3) >> 2;
        int bh = (height + 3) >> 2;
        int offset = 0;

        for (int by = 0; by < bh; by++)
        {
            for (int bx = 0; bx < bw; bx++)
            {
                ulong alpha64 = BitConverter.ToUInt64(src.Slice(offset, 8));
                ushort c0 = BitConverter.ToUInt16(src.Slice(offset + 8, 2));
                ushort c1 = BitConverter.ToUInt16(src.Slice(offset + 10, 2));
                uint indices = BitConverter.ToUInt32(src.Slice(offset + 12, 4));
                offset += 16;

                ConvertRgb565ToRgb888(c0, out byte r0, out byte g0, out byte b0);
                ConvertRgb565ToRgb888(c1, out byte r1, out byte g1, out byte b1);

                for (int y = 0; y < 4; y++)
                {
                    int py = (by << 2) + y;
                    for (int x = 0; x < 4; x++)
                    {
                        int px = (bx << 2) + x;
                        int p = (y << 2) + x;
                        uint nib = (uint)((alpha64 >> (p << 2)) & 0xF);
                        byte a = (byte)(nib | (nib << 4));

                        uint ci = (indices >> (p << 1)) & 0x3;
                        byte r, g, b;
                        switch (ci)
                        {
                            case 0: r = r0; g = g0; b = b0; break;
                            case 1: r = r1; g = g1; b = b1; break;
                            case 2: r = (byte)((2 * r0 + r1) / 3); g = (byte)((2 * g0 + g1) / 3); b = (byte)((2 * b0 + b1) / 3); break;
                            default: r = (byte)((r0 + 2 * r1) / 3); g = (byte)((g0 + 2 * g1) / 3); b = (byte)((b0 + 2 * b1) / 3); break;
                        }

                        if (px < width && py < height)
                        {
                            int dstOff = ((py * width) + px) << 2;
                            dst[dstOff] = r;
                            dst[dstOff + 1] = g;
                            dst[dstOff + 2] = b;
                            dst[dstOff + 3] = a;
                        }
                    }
                }
            }
        }
    }

    private static void ConvertRgb565ToRgb888(ushort color, out byte r, out byte g, out byte b)
    {
        int temp = (color >> 11) * 255 + 16;
        r = (byte)((temp / 32 + temp) / 32);
        temp = ((color & 0x07E0) >> 5) * 255 + 32;
        g = (byte)((temp / 64 + temp) / 64);
        temp = (color & 0x001F) * 255 + 16;
        b = (byte)((temp / 32 + temp) / 32);
    }

    private static unsafe object BuildTexture2DFromPage(DeferredPage page, object? graphicsDevice)
    {
        if (s_rawScratch == null || s_rawScratch.Length < page.RawLength)
            s_rawScratch = new byte[Math.Max(page.RawLength, 256 * 1024)];

        if (page.IsLz4)
        {
            int decoded = CompatStartupHelpers.DecompressLz4Raw(
                page.CompressedData,
                page.CompressedData.Length,
                s_rawScratch,
                page.RawLength);
            if (decoded != page.RawLength)
                throw new InvalidDataException($"Deferred font LZ4 decode mismatch: got {decoded}, expected {page.RawLength}");
        }
        else
        {
            Buffer.BlockCopy(page.CompressedData, 0, s_rawScratch, 0, page.RawLength);
        }

        int rgbaLen = checked(page.Width * page.Height * 4);
        byte[] pixelBuf;
        if (page.Format == SurfaceFormatDxt3)
        {
            if (s_rgbaScratch == null || s_rgbaScratch.Length < rgbaLen)
                s_rgbaScratch = new byte[Math.Max(rgbaLen, 1024 * 1024)];

            bool decodedNative = false;
            if (OperatingSystem.IsIOS() && DesktopTextureFactoryHook == null)
            {
                fixed (byte* srcPtr = s_rawScratch)
                fixed (byte* dstPtr = s_rgbaScratch)
                {
                    decodedNative = NativeDecodeDxt3ToRgba8(srcPtr, page.RawLength, page.Width, page.Height, dstPtr, rgbaLen) == 0;
                }
            }
            if (!decodedNative)
                DecodeDxt3ToRgba8(s_rawScratch.AsSpan(0, page.RawLength), page.Width, page.Height, s_rgbaScratch.AsSpan(0, rgbaLen));
            pixelBuf = s_rgbaScratch;
        }
        else
        {
            pixelBuf = s_rawScratch;
        }

        if (DesktopTextureFactoryHook != null)
        {
            byte[] copy = new byte[rgbaLen];
            Buffer.BlockCopy(pixelBuf, 0, copy, 0, rgbaLen);
            return DesktopTextureFactoryHook(graphicsDevice, page.Width, page.Height, copy);
        }

        if (graphicsDevice == null)
            throw new InvalidOperationException("GraphicsDevice is null while materializing deferred font page");

        ResolveTextureMembers(graphicsDevice);
        object tex = s_tex2dCtor!.Invoke(new object?[] { graphicsDevice, page.Width, page.Height, false, SurfaceFormatColor });
        fixed (byte* ptr = pixelBuf)
        {
            s_tex2dSetDataPtr!.Invoke(tex, new object?[] { 0, null, (IntPtr)ptr, rgbaLen });
        }
        return tex;
    }

    private static void ApplyPageTextureToDictionary(FontEntry entry, int pageIdx, object? tex)
    {
        IDictionary? dict = entry.SpriteCharsDict;
        if (dict == null || s_scdTextureField == null)
            return;

        if (pageIdx < entry.PageChars.Length && entry.PageChars[pageIdx] is { } chars)
        {
            foreach (char ch in chars)
            {
                if (dict.Contains(ch))
                {
                    object? boxed = dict[ch];
                    if (boxed != null)
                    {
                        s_scdTextureField.SetValue(boxed, tex);
                        dict[ch] = boxed;
                    }
                }
            }
        }

        if (pageIdx == entry.DefaultCharPage && s_defaultCharDataField != null)
        {
            object? defBoxed = s_defaultCharDataField.GetValue(entry.FontObj);
            if (defBoxed != null)
            {
                s_scdTextureField.SetValue(defBoxed, tex);
                s_defaultCharDataField.SetValue(entry.FontObj, defBoxed);
            }
        }
    }

    private static void TouchPageLru(FontEntry entry, DeferredPage page)
    {
        page.LastUsedFrame = s_frameIndex;
        if (page.LruNode != null)
            s_lru.Remove(page.LruNode);
        page.LruNode = s_lru.AddLast((entry, page));
    }

    private static void EvictSinglePageLocked(LinkedListNode<(FontEntry Entry, DeferredPage Page)> node, FontEntry entry, DeferredPage page)
    {
        s_lru.Remove(node);
        page.LruNode = null;
        if (page.MaterializedTex != null)
        {
            s_activeVramBytes = Math.Max(0, s_activeVramBytes - page.VramBytes);
            s_evictCount++;
            ApplyPageTextureToDictionary(entry, page.PageIndex, null);
            s_pendingDispose.Enqueue((page.MaterializedTex, s_frameIndex));
            page.MaterializedTex = null;
        }
    }

    private static void EvictColdPagesLocked(int maxToKeep)
    {
        if (s_lru.Count <= maxToKeep)
            return;

        var node = s_lru.First;
        while (node != null && s_lru.Count > maxToKeep)
        {
            var next = node.Next;
            (FontEntry entry, DeferredPage page) = node.Value;
            // Never evict page 0 or a page drawn in the current or previous frame (SpriteBatch may still queue it).
            if (page.PageIndex > 0 && page.LastUsedFrame + 2 <= s_frameIndex)
                EvictSinglePageLocked(node, entry, page);
            node = next;
        }
    }

    private static void EvictColdPagesByBytesLocked(long maxVramBytes)
    {
        if (s_activeVramBytes <= maxVramBytes)
            return;

        // Pass 1: Evict oversized pages (e.g., Death_Text 512x512 = 1 MB each) oldest-first before 256x256 UI pages.
        var node = s_lru.First;
        while (node != null && s_activeVramBytes > maxVramBytes)
        {
            var next = node.Next;
            (FontEntry entry, DeferredPage page) = node.Value;
            if (page.PageIndex > 0 && page.VramBytes >= LargeFontPageThresholdBytes && page.LastUsedFrame + 2 <= s_frameIndex)
                EvictSinglePageLocked(node, entry, page);
            node = next;
        }

        // Pass 2: If still above budget, evict remaining cold LRU pages.
        node = s_lru.First;
        while (node != null && s_activeVramBytes > maxVramBytes)
        {
            var next = node.Next;
            (FontEntry entry, DeferredPage page) = node.Value;
            if (page.PageIndex > 0 && page.LastUsedFrame + 2 <= s_frameIndex)
                EvictSinglePageLocked(node, entry, page);
            node = next;
        }
    }

    private static void FlushPendingDisposalsLocked(bool forceAll)
    {
        while (s_pendingDispose.Count > 0)
        {
            var head = s_pendingDispose.Peek();
            if (!forceAll && head.EvictFrame + 2 > s_frameIndex)
                break;
            s_pendingDispose.Dequeue();
            try
            {
                (head.Tex as IDisposable)?.Dispose();
            }
            catch
            {
            }
        }
    }

    private static void EnsurePageSlot(FontEntry entry, int pageIndex, DeferredPage? page)
    {
        while (entry.Pages.Count <= pageIndex)
            entry.Pages.Add(null);
        entry.Pages[pageIndex] = page;
    }

    private static void ResolveContentReaderFields(Type readerType)
    {
        if (s_readerFieldsResolved)
            return;
        s_readerFieldsResolved = true;
        const BindingFlags Flags = BindingFlags.Instance | BindingFlags.NonPublic | BindingFlags.Public;
        s_readerVersionField = readerType.GetField("version", Flags);
        s_readerPlatformField = readerType.GetField("platform", Flags);
        s_typeReadersField = readerType.GetField("typeReaders", Flags);
    }

    private static object? GetGraphicsDevice(object? spriteBatch)
    {
        if (spriteBatch == null)
            return null;
        s_sbGraphicsDeviceProp ??= spriteBatch.GetType().GetProperty("GraphicsDevice", BindingFlags.Instance | BindingFlags.Public);
        return s_sbGraphicsDeviceProp?.GetValue(spriteBatch);
    }

    private static void ResolveTextureMembers(object graphicsDevice)
    {
        if (s_tex2dCtor != null && s_tex2dSetDataPtr != null)
            return;
        Assembly fnaAsm = graphicsDevice.GetType().Assembly;
        Type tex2dType = fnaAsm.GetType("Microsoft.Xna.Framework.Graphics.Texture2D")
            ?? throw new InvalidOperationException("Texture2D type not found");
        Type fmtType = fnaAsm.GetType("Microsoft.Xna.Framework.Graphics.SurfaceFormat")
            ?? throw new InvalidOperationException("SurfaceFormat type not found");
        s_tex2dCtor = tex2dType.GetConstructor(new[] { graphicsDevice.GetType(), typeof(int), typeof(int), typeof(bool), fmtType })
            ?? throw new InvalidOperationException("Texture2D(gd,w,h,mip,fmt) ctor not found");
        s_tex2dSetDataPtr = tex2dType.GetMethods(BindingFlags.Instance | BindingFlags.Public)
            .FirstOrDefault(m => m.Name == "SetDataPointerEXT" && m.GetParameters().Length == 4)
            ?? throw new InvalidOperationException("Texture2D.SetDataPointerEXT(4) not found");
        s_tex2dDisposedProp = tex2dType.GetProperty("IsDisposed", BindingFlags.Instance | BindingFlags.Public);
    }

    private static bool IsTextureDisposed(object tex)
        => s_tex2dDisposedProp?.GetValue(tex) is true;
}
