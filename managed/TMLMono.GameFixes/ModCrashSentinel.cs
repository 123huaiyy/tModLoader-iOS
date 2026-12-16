using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TMLMono.GameFixes;

public sealed class CrashSentinelRecord
{
    [JsonPropertyName("modId")]
    public string ModId { get; set; } = "";

    [JsonPropertyName("modName")]
    public string ModName { get; set; } = "";

    [JsonPropertyName("phase")]
    public string Phase { get; set; } = "";

    [JsonPropertyName("timestamp")]
    public long Timestamp { get; set; }
}

/// <summary>
/// Writes a flushed WriteThrough sentinel before loading/initializing each .tmod mod.
/// If a mod triggers a native crash or Mono abort, the next launch auto-quarantines
/// and disables it in enabled.json so tModLoader never gets stuck in a boot crash loop.
/// </summary>
public static class ModCrashSentinel
{
    private static readonly object Sync = new();
    private static string? activeModId;
    private static string? activeModName;

    public static string SentinelPath => Path.Combine(ModControlStore.DotnetDir, "mod_loading.sentinel");

    public static CrashSentinelRecord? CheckAndQuarantinePreviousCrash()
    {
        lock (Sync)
        {
            try
            {
                if (!File.Exists(SentinelPath))
                    return null;

                string text = File.ReadAllText(SentinelPath, Encoding.UTF8);
                TryDeleteSentinel();

                CrashSentinelRecord? record = JsonSerializer.Deserialize<CrashSentinelRecord>(text);
                if (record == null || string.IsNullOrWhiteSpace(record.ModId))
                    return null;

                string phaseText = string.IsNullOrWhiteSpace(record.Phase) ? "加载" : record.Phase;
                string reason = $"上次启动在「{phaseText}」阶段加载该模组时触发闪退，已自动禁用并隔离以保护启动。";
                ModControlStore.QuarantineMod(record.ModId, phaseText, reason);

                ModCompatEntry entry = ModControlStore.GetOrCreateReportEntry(record.ModId);
                entry.Name = string.IsNullOrWhiteSpace(record.ModName) ? record.ModId : record.ModName;
                entry.Status = "quarantined";
                entry.Summary = reason;
                if (!entry.Errors.Contains(reason))
                    entry.Errors.Add(reason);
                entry.UpdatedAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
                ModControlStore.FlushReport();

                Console.WriteLine($"[TMLMono] Crash sentinel quarantined '{record.ModId}' (phase: {phaseText})");
                return record;
            }
            catch (Exception ex)
            {
                Console.WriteLine($"[TMLMono] Crash sentinel check error: {ex.Message}");
                TryDeleteSentinel();
                return null;
            }
        }
    }

    public static void Enter(string modId, string? modName, string phase)
    {
        if (string.IsNullOrWhiteSpace(modId))
            return;

        lock (Sync)
        {
            activeModId = modId;
            activeModName = string.IsNullOrWhiteSpace(modName) ? modId : modName;
            WriteSentinel(new CrashSentinelRecord
            {
                ModId = modId,
                ModName = activeModName,
                Phase = phase,
                Timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
            });
        }
    }

    public static void UpdatePhase(string phase)
    {
        lock (Sync)
        {
            if (string.IsNullOrWhiteSpace(activeModId))
                return;

            WriteSentinel(new CrashSentinelRecord
            {
                ModId = activeModId,
                ModName = activeModName ?? activeModId,
                Phase = phase,
                Timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
            });
        }
    }

    public static void Leave()
    {
        lock (Sync)
        {
            activeModId = null;
            activeModName = null;
            TryDeleteSentinel();
        }
    }

    private static void WriteSentinel(CrashSentinelRecord record)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(SentinelPath)!);
            byte[] bytes = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(record));
            using var stream = new FileStream(SentinelPath, FileMode.Create, FileAccess.Write, FileShare.Read, 4096, FileOptions.WriteThrough);
            stream.Write(bytes, 0, bytes.Length);
            stream.Flush(flushToDisk: true);
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[TMLMono] Failed to write crash sentinel: {ex.Message}");
        }
    }

    private static void TryDeleteSentinel()
    {
        try
        {
            if (File.Exists(SentinelPath))
                File.Delete(SentinelPath);
        }
        catch { }
    }
}
