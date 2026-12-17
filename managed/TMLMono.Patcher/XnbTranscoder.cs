using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Reflection;
using System.Runtime.Loader;
using System.Security.Cryptography;
using K4os.Compression.LZ4;

namespace TMLMono.Patcher;

internal sealed record XnbTranscodeStats(
    int TotalFiles,
    int TranscodedToLz4,
    int StoredUncompressed,
    int SkippedNonLzx,
    int CacheHits,
    long BytesBefore,
    long BytesAfter);

internal static class XnbTranscoder
{
    private const byte FlagLzx = 0x80;
    private const byte FlagLz4 = 0x40;

    public static XnbTranscodeStats TranscodeDirectories(
        string fnaDllPath,
        IEnumerable<string> contentDirs,
        string? cacheDir = null)
    {
        string fullFna = Path.GetFullPath(fnaDllPath);
        if (!File.Exists(fullFna))
            throw new FileNotFoundException($"FNA.dll not found for LZX decoding: {fullFna}", fullFna);

        AssemblyLoadContext alc = new("XnbLzxLoader", isCollectible: true);
        try
        {
            Assembly fnaAsm = alc.LoadFromAssemblyPath(fullFna);
            Type lzxType = fnaAsm.GetType("Microsoft.Xna.Framework.Content.LzxDecoder")
                ?? throw new InvalidOperationException("Microsoft.Xna.Framework.Content.LzxDecoder not found in FNA.dll");
            MethodInfo decompressMethod = lzxType.GetMethod(
                    "Decompress",
                    BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance,
                    new[] { typeof(Stream), typeof(int), typeof(Stream), typeof(int) })
                ?? throw new InvalidOperationException("LzxDecoder.Decompress(Stream,int,Stream,int) not found");

            List<string> files = new();
            foreach (string dir in contentDirs)
            {
                if (!Directory.Exists(dir))
                    continue;
                files.AddRange(Directory.EnumerateFiles(dir, "*.xnb", SearchOption.AllDirectories));
            }

            if (!string.IsNullOrWhiteSpace(cacheDir))
                Directory.CreateDirectory(cacheDir);

            int transcodedLz4 = 0;
            int storedUncompressed = 0;
            int skipped = 0;
            int cacheHits = 0;
            long bytesBefore = 0;
            long bytesAfter = 0;

            var threadDecoder = new ThreadLocal<Func<Stream, int, Stream, int, int>>(() =>
            {
                object dec = Activator.CreateInstance(lzxType, 16)
                    ?? throw new InvalidOperationException("Failed to instantiate FNA LzxDecoder(16)");
                return (Func<Stream, int, Stream, int, int>)Delegate.CreateDelegate(
                    typeof(Func<Stream, int, Stream, int, int>),
                    dec,
                    decompressMethod);
            });

            try
            {
                Parallel.ForEach(
                    Partitioner.Create(files, loadBalance: true),
                    file =>
                    {
                        byte[] src = File.ReadAllBytes(file);
                        Interlocked.Add(ref bytesBefore, src.Length);

                        if (!IsLzxXnb(src, out int xnbLength, out int uncompressedSize) || xnbLength != src.Length)
                        {
                            Interlocked.Increment(ref skipped);
                            Interlocked.Add(ref bytesAfter, src.Length);
                            return;
                        }

                        string? cacheFile = null;
                        if (!string.IsNullOrWhiteSpace(cacheDir))
                        {
                            string hash = Convert.ToHexString(SHA256.HashData(src));
                            cacheFile = Path.Combine(cacheDir, hash[..2], hash + ".xnb");
                            if (File.Exists(cacheFile))
                            {
                                byte[] cached = File.ReadAllBytes(cacheFile);
                                if (IsValidTransformedXnb(cached, src[5]))
                                {
                                    File.WriteAllBytes(file, cached);
                                    Interlocked.Increment(ref cacheHits);
                                    if ((cached[5] & FlagLz4) != 0)
                                        Interlocked.Increment(ref transcodedLz4);
                                    else
                                        Interlocked.Increment(ref storedUncompressed);
                                    Interlocked.Add(ref bytesAfter, cached.Length);
                                    return;
                                }
                            }
                        }

                        byte[] raw = DecompressLzxPayload(threadDecoder.Value!, src, xnbLength - 14, uncompressedSize);
                        byte[] dst = EncodeBestXnb(src, raw, out bool usedLz4);

                        if (cacheFile != null)
                        {
                            Directory.CreateDirectory(Path.GetDirectoryName(cacheFile)!);
                            string tmpCache = cacheFile + ".tmp." + Environment.CurrentManagedThreadId;
                            File.WriteAllBytes(tmpCache, dst);
                            File.Move(tmpCache, cacheFile, overwrite: true);
                        }

                        File.WriteAllBytes(file, dst);
                        Interlocked.Add(ref bytesAfter, dst.Length);
                        if (usedLz4)
                            Interlocked.Increment(ref transcodedLz4);
                        else
                            Interlocked.Increment(ref storedUncompressed);
                    });
            }
            finally
            {
                threadDecoder.Dispose();
            }

            return new XnbTranscodeStats(
                files.Count,
                transcodedLz4,
                storedUncompressed,
                skipped,
                cacheHits,
                bytesBefore,
                bytesAfter);
        }
        finally
        {
            alc.Unload();
        }
    }

    private static bool IsLzxXnb(byte[] data, out int xnbLength, out int uncompressedSize)
    {
        xnbLength = 0;
        uncompressedSize = 0;
        if (data.Length < 14)
            return false;
        if (data[0] != (byte)'X' || data[1] != (byte)'N' || data[2] != (byte)'B')
            return false;
        if (data[4] != 4 && data[4] != 5)
            return false;
        if ((data[5] & FlagLzx) == 0)
            return false;

        xnbLength = BinaryPrimitives.ReadInt32LittleEndian(data.AsSpan(6, 4));
        uncompressedSize = BinaryPrimitives.ReadInt32LittleEndian(data.AsSpan(10, 4));
        return xnbLength >= 14 && uncompressedSize >= 0;
    }

    private static bool IsValidTransformedXnb(byte[] data, byte expectedLowerFlags)
    {
        if (data.Length < 10)
            return false;
        if (data[0] != (byte)'X' || data[1] != (byte)'N' || data[2] != (byte)'B')
            return false;
        if ((data[5] & FlagLzx) != 0)
            return false;
        if ((data[5] & 0x3F) != (expectedLowerFlags & 0x3F))
            return false;
        int len = BinaryPrimitives.ReadInt32LittleEndian(data.AsSpan(6, 4));
        return len == data.Length;
    }

    private static byte[] DecompressLzxPayload(
        Func<Stream, int, Stream, int, int> decompressFn,
        byte[] src,
        int compressedTodo,
        int uncompressedSize)
    {
        byte[] outBuf = new byte[uncompressedSize];
        using MemoryStream inStream = new(src, 14, compressedTodo, writable: false);
        using MemoryStream outStream = new(outBuf, 0, uncompressedSize, writable: true, publiclyVisible: true);

        long pos = 0;
        while (pos < compressedTodo)
        {
            int hi = inStream.ReadByte();
            int lo = inStream.ReadByte();
            if (hi < 0 || lo < 0)
                throw new InvalidDataException("Truncated LZX frame header in XNB");

            int blockSize = (hi << 8) | lo;
            int frameSize = 0x8000;
            if (hi == 0xFF)
            {
                int fLo = inStream.ReadByte();
                int bHi = inStream.ReadByte();
                int bLo = inStream.ReadByte();
                if (fLo < 0 || bHi < 0 || bLo < 0)
                    throw new InvalidDataException("Truncated extended LZX frame header in XNB");

                frameSize = (lo << 8) | fLo;
                blockSize = (bHi << 8) | bLo;
                pos += 5;
            }
            else
            {
                pos += 2;
            }

            if (blockSize == 0 || frameSize == 0)
                break;

            decompressFn(inStream, blockSize, outStream, frameSize);
            pos += blockSize;
            inStream.Seek(pos, SeekOrigin.Begin);
        }

        if (outStream.Position != uncompressedSize)
            throw new InvalidDataException($"LZX XNB decode mismatch: got {outStream.Position}, expected {uncompressedSize}");

        return outBuf;
    }

    private static byte[] EncodeBestXnb(byte[] srcHeader, byte[] raw, out bool usedLz4)
    {
        byte baseFlags = (byte)(srcHeader[5] & ~FlagLzx & ~FlagLz4);

        if (raw.Length > 0)
        {
            int maxOut = LZ4Codec.MaximumOutputSize(raw.Length);
            byte[] lz4Buf = new byte[14 + maxOut];
            int lz4Len = LZ4Codec.Encode(raw.AsSpan(), lz4Buf.AsSpan(14), LZ4Level.L09_HC);
            if (lz4Len > 0 && 14 + lz4Len < 10 + raw.Length)
            {
                // Round-trip verify every LZ4 XNB before writing.
                byte[] verify = new byte[raw.Length];
                int decoded = LZ4Codec.Decode(lz4Buf.AsSpan(14, lz4Len), verify);
                if (decoded != raw.Length || !verify.AsSpan().SequenceEqual(raw))
                    throw new InvalidDataException("LZ4 round-trip verification failed while transcoding XNB");

                lz4Buf[0] = (byte)'X';
                lz4Buf[1] = (byte)'N';
                lz4Buf[2] = (byte)'B';
                lz4Buf[3] = srcHeader[3];
                lz4Buf[4] = srcHeader[4];
                lz4Buf[5] = (byte)(baseFlags | FlagLz4);
                int totalLen = 14 + lz4Len;
                BinaryPrimitives.WriteInt32LittleEndian(lz4Buf.AsSpan(6, 4), totalLen);
                BinaryPrimitives.WriteInt32LittleEndian(lz4Buf.AsSpan(10, 4), raw.Length);
                usedLz4 = true;
                return lz4Buf.AsSpan(0, totalLen).ToArray();
            }
        }

        byte[] plain = new byte[10 + raw.Length];
        plain[0] = (byte)'X';
        plain[1] = (byte)'N';
        plain[2] = (byte)'B';
        plain[3] = srcHeader[3];
        plain[4] = srcHeader[4];
        plain[5] = baseFlags;
        BinaryPrimitives.WriteInt32LittleEndian(plain.AsSpan(6, 4), plain.Length);
        raw.CopyTo(plain.AsSpan(10));
        usedLz4 = false;
        return plain;
    }
}
