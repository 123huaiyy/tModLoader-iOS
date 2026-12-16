using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TMLMono.GameFixes;

public sealed class ModCompatEntry
{
    [JsonPropertyName("modId")]
    public string ModId { get; set; } = "";

    [JsonPropertyName("name")]
    public string Name { get; set; } = "";

    [JsonPropertyName("status")]
    public string Status { get; set; } = "native"; // native | adapted | quarantined | failed

    [JsonPropertyName("summary")]
    public string Summary { get; set; } = "";

    [JsonPropertyName("actions")]
    public List<string> Actions { get; set; } = new();

    [JsonPropertyName("warnings")]
    public List<string> Warnings { get; set; } = new();

    [JsonPropertyName("errors")]
    public List<string> Errors { get; set; } = new();

    [JsonPropertyName("dllPath")]
    public string DllPath { get; set; } = "";

    [JsonPropertyName("updatedAt")]
    public long UpdatedAt { get; set; }
}

public sealed class QuarantineRecord
{
    [JsonPropertyName("modId")]
    public string ModId { get; set; } = "";

    [JsonPropertyName("phase")]
    public string Phase { get; set; } = "";

    [JsonPropertyName("reason")]
    public string Reason { get; set; } = "";

    [JsonPropertyName("timestamp")]
    public long Timestamp { get; set; }
}

public sealed class TmlCompatReport
{
    [JsonPropertyName("generatedAt")]
    public long GeneratedAt { get; set; }

    [JsonPropertyName("runtimeMode")]
    public string RuntimeMode { get; set; } = "Mono9-Interpreter";

    [JsonPropertyName("entries")]
    public Dictionary<string, ModCompatEntry> Entries { get; set; } = new(StringComparer.OrdinalIgnoreCase);

    [JsonPropertyName("quarantined")]
    public Dictionary<string, QuarantineRecord> Quarantined { get; set; } = new(StringComparer.OrdinalIgnoreCase);
}

public static class ModControlStore
{
    [DllImport("__Internal", EntryPoint = "tml_bridge_get_documents_dir")]
    private static extern IntPtr NativeGetDocumentsDir();

    [DllImport("__Internal", EntryPoint = "tml_bridge_get_bundle_dir")]
    private static extern IntPtr NativeGetBundleDir();

    private static readonly object Sync = new();
    private static string? cachedDocsDir;
    private static string? cachedBundleDir;
    private static TmlCompatReport? reportCache;

    public static string DocumentsDir
    {
        get
        {
            if (!string.IsNullOrEmpty(cachedDocsDir))
                return cachedDocsDir!;

            if (OperatingSystem.IsIOS())
            {
                try
                {
                    IntPtr ptr = NativeGetDocumentsDir();
                    string? s = Marshal.PtrToStringUTF8(ptr);
                    if (!string.IsNullOrWhiteSpace(s))
                    {
                        cachedDocsDir = s;
                        return cachedDocsDir;
                    }
                }
                catch { }
            }

            string env = Environment.GetEnvironmentVariable("TML_DOCS_DIR") ?? "";
            if (!string.IsNullOrWhiteSpace(env))
            {
                cachedDocsDir = env;
                return cachedDocsDir;
            }

            cachedDocsDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "tModLoader-iOS");
            return cachedDocsDir;
        }
    }

    public static string BundleDir
    {
        get
        {
            if (!string.IsNullOrEmpty(cachedBundleDir))
                return cachedBundleDir!;

            if (OperatingSystem.IsIOS())
            {
                try
                {
                    IntPtr ptr = NativeGetBundleDir();
                    string? s = Marshal.PtrToStringUTF8(ptr);
                    if (!string.IsNullOrWhiteSpace(s))
                    {
                        cachedBundleDir = s;
                        return cachedBundleDir;
                    }
                }
                catch { }
            }

            cachedBundleDir = AppContext.BaseDirectory;
            return cachedBundleDir;
        }
    }

    /// <summary>Root save folder passed to Terraria.Program.SavePath (Documents/Terraria).</summary>
    public static string SaveRootDir => Path.Combine(DocumentsDir, "Terraria");

    /// <summary>tModLoader save folder (Documents/Terraria/tModLoader).</summary>
    public static string TmlSaveDir => Path.Combine(SaveRootDir, "tModLoader");

    /// <summary>Writable tModLoader logs directory (Documents/Terraria/tModLoader/Logs).</summary>
    public static string LogsDir => Path.Combine(TmlSaveDir, "Logs");

    /// <summary>Writable archived logs directory (Documents/Terraria/tModLoader/Logs/Old).</summary>
    public static string LogArchiveDir => Path.Combine(LogsDir, "Old");

    public static string DotnetDir => Path.Combine(DocumentsDir, "dotnet");

    /// <summary>tModLoader Mods directory where .tmod and enabled.json live.</summary>
    public static string ModsDir => Path.Combine(TmlSaveDir, "Mods");

    /// <summary>Steam Workshop AppID 1281930 download root scanned by ModOrganizer.</summary>
    public static string WorkshopRootDir => Path.Combine(TmlSaveDir, "Workshop", "content", "1281930");

    /// <summary>
    /// Must stay under /Documents/mods/ so StS2Mono's Mono 9 patch (sts2mono_is_mod_method)
    /// recognizes cached rewritten mod DLLs and enables IsDynamicCodeCompiled + drift adaptation.
    /// </summary>
    public static string CompatCacheDir => Path.Combine(DocumentsDir, "mods", ".tmlcompat_cache");

    public static string VanillaContentDir => Path.Combine(BundleDir, "Content");
    public static string TmlOverrideContentDir => Path.Combine(BundleDir, "TMLContent");
    public static string ReportPath => Path.Combine(DotnetDir, "tml_compat_report.json");
    public static string AutoCompatFlagPath => Path.Combine(DotnetDir, "DISABLE_AUTOCOMPAT");
    public static string EnabledJsonPath => Path.Combine(ModsDir, "enabled.json");

    public static bool IsAutoCompatEnabled => !File.Exists(AutoCompatFlagPath);

    public static void EnsureDirectories()
    {
        Directory.CreateDirectory(DotnetDir);
        Directory.CreateDirectory(SaveRootDir);
        Directory.CreateDirectory(TmlSaveDir);
        Directory.CreateDirectory(LogsDir);
        Directory.CreateDirectory(LogArchiveDir);
        Directory.CreateDirectory(ModsDir);
        Directory.CreateDirectory(WorkshopRootDir);
        Directory.CreateDirectory(CompatCacheDir);
    }

    public static TmlCompatReport LoadReport()
    {
        lock (Sync)
        {
            if (reportCache != null)
                return reportCache;

            try
            {
                if (File.Exists(ReportPath))
                {
                    string json = File.ReadAllText(ReportPath, Encoding.UTF8);
                    reportCache = JsonSerializer.Deserialize<TmlCompatReport>(json);
                }
            }
            catch
            {
                reportCache = null;
            }

            reportCache ??= new TmlCompatReport();
            return reportCache;
        }
    }

    public static ModCompatEntry GetOrCreateReportEntry(string modId)
    {
        lock (Sync)
        {
            TmlCompatReport r = LoadReport();
            if (!r.Entries.TryGetValue(modId, out ModCompatEntry? entry))
            {
                entry = new ModCompatEntry { ModId = modId, Name = modId };
                r.Entries[modId] = entry;
            }
            return entry;
        }
    }

    public static void QuarantineMod(string modId, string phase, string reason)
    {
        if (string.IsNullOrWhiteSpace(modId))
            return;

        lock (Sync)
        {
            TmlCompatReport r = LoadReport();
            r.Quarantined[modId] = new QuarantineRecord
            {
                ModId = modId,
                Phase = phase,
                Reason = reason,
                Timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
            };
            DisableInEnabledJson(modId);
            FlushReport();
        }
    }

    public static bool IsQuarantined(string modId)
    {
        lock (Sync)
        {
            return LoadReport().Quarantined.ContainsKey(modId);
        }
    }

    public static void DisableInEnabledJson(string modId)
    {
        try
        {
            if (!File.Exists(EnabledJsonPath))
                return;
            string raw = File.ReadAllText(EnabledJsonPath, Encoding.UTF8);
            var list = JsonSerializer.Deserialize<List<string>>(raw);
            if (list == null)
                return;
            int removed = list.RemoveAll(x => string.Equals(x, modId, StringComparison.OrdinalIgnoreCase));
            if (removed > 0)
            {
                string updated = JsonSerializer.Serialize(list, new JsonSerializerOptions { WriteIndented = true });
                File.WriteAllText(EnabledJsonPath, updated, Encoding.UTF8);
                Console.WriteLine($"[TMLMono] Disabled crashed mod '{modId}' in enabled.json");
            }
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[TMLMono] Failed to update enabled.json: {ex.Message}");
        }
    }

    public static void FlushReport()
    {
        lock (Sync)
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(ReportPath)!);
                TmlCompatReport r = LoadReport();
                r.GeneratedAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
                r.RuntimeMode = TmlRuntimeHooks.IsJitEnabled ? "ARM64-JIT" : "Mono9-Interpreter";
                string json = JsonSerializer.Serialize(r, new JsonSerializerOptions { WriteIndented = true });
                File.WriteAllText(ReportPath, json, Encoding.UTF8);
            }
            catch (Exception ex)
            {
                Console.WriteLine($"[TMLMono] FlushReport failed: {ex.Message}");
            }
        }
    }
}
