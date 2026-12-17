using System.Diagnostics;
using System.Runtime.InteropServices;

namespace TMLMono.GameFixes;

/// <summary>
/// Safe iOS replacement methods injected by TMLMono.Patcher and ModCompatRewriter
/// when game or mod IL invokes Windows/macOS/Linux desktop P/Invokes or Console APIs.
/// </summary>
public static class CompatDesktopStubs
{
    [DllImport("__Internal", EntryPoint = "tmlmono_open_url")]
    private static extern void NativeOpenUrl([MarshalAs(UnmanagedType.LPUTF8Str)] string url);

    [DllImport("__Internal", EntryPoint = "tmlmono_get_clipboard")]
    private static extern IntPtr NativeGetClipboard();

    [DllImport("__Internal", EntryPoint = "tmlmono_set_clipboard")]
    private static extern void NativeSetClipboard([MarshalAs(UnmanagedType.LPUTF8Str)] string text);

    [DllImport("__Internal", EntryPoint = "tmlmono_haptic_tap")]
    private static extern void NativeHapticTap(int style);

    [DllImport("__Internal", EntryPoint = "tml_bridge_get_process_memory_bytes")]
    private static extern ulong NativeGetProcessMemoryBytes();

    public static void OpenUrl(string? url)
    {
        if (string.IsNullOrWhiteSpace(url))
            return;
        Console.WriteLine($"[TMLMono] OpenUrl: {url}");
        if (OperatingSystem.IsIOS())
        {
            try { NativeOpenUrl(url); } catch { }
        }
    }

    public static string GetClipboardText()
    {
        if (!OperatingSystem.IsIOS())
            return "";
        try
        {
            IntPtr p = NativeGetClipboard();
            return Marshal.PtrToStringUTF8(p) ?? "";
        }
        catch
        {
            return "";
        }
    }

    public static void SetClipboardText(string? text)
    {
        if (!OperatingSystem.IsIOS() || text == null)
            return;
        try { NativeSetClipboard(text); } catch { }
    }

    public static void HapticTap(int style = 0)
    {
        if (!OperatingSystem.IsIOS())
            return;
        try { NativeHapticTap(style); } catch { }
    }

    public static Process? SafeProcessStart(ProcessStartInfo? info)
    {
        string target = info?.FileName ?? "";
        string args = info?.Arguments ?? "";
        Console.WriteLine($"[TMLMono] Intercepted Process.Start('{target}', '{args}')");
        if (Uri.TryCreate(target, UriKind.Absolute, out Uri? uri)
            && (uri.Scheme == "http" || uri.Scheme == "https"))
        {
            OpenUrl(target);
        }
        else if (Uri.TryCreate(args, UriKind.Absolute, out Uri? argUri)
            && (argUri.Scheme == "http" || argUri.Scheme == "https"))
        {
            OpenUrl(args);
        }
        return null;
    }

    public static Process? SafeProcessStartFileName(string? fileName)
        => SafeProcessStart(fileName == null ? null : new ProcessStartInfo(fileName));

    public static Process? SafeProcessStartFileNameArgs(string? fileName, string? arguments)
        => SafeProcessStart(fileName == null ? null : new ProcessStartInfo(fileName, arguments ?? ""));

    // Process memory/admin guards (System.Diagnostics.Process.GetProcesses / WorkingSet64 / PrivateMemorySize64 throw PlatformNotSupportedException on iOS)
    public static Process[] SafeGetProcesses() => Array.Empty<Process>();
    public static void NoOpProcessRefresh(Process? _) { }
    public static void NoOpSetProcessPriority(Process? _, ProcessPriorityClass __) { }

    public static long SafeGetProcessMemoryBytes(Process? _)
    {
        if (OperatingSystem.IsIOS())
        {
            try
            {
                ulong bytes = NativeGetProcessMemoryBytes();
                if (bytes > 0)
                    return bytes <= long.MaxValue ? (long)bytes : long.MaxValue;
            }
            catch { }
        }
        return GC.GetTotalMemory(false);
    }

    // Console safety stubs (Console.ReadKey/ReadLine/Title/WindowWidth throw PlatformNotSupportedException on iOS)
    public static void NoOpSetConsoleTitle(string? _) { }
    public static int SafeGetConsoleWindowWidth() => 100;
    public static int SafeGetConsoleWindowHeight() => 30;
    public static string? SafeReadLine() => null;
    public static ConsoleKeyInfo SafeReadKey0() => new('\0', ConsoleKey.Enter, false, false, false);
    public static ConsoleKeyInfo SafeReadKey(bool _) => SafeReadKey0();
    public static ConsoleColor SafeGetConsoleColor() => ConsoleColor.Gray;
    public static void NoOpSetConsoleColor(ConsoleColor _) { }
    public static void NoOpResetConsoleColor() { }
    public static void NoOpBool(bool _) { }

    // Generic return-default / no-op P/Invoke replacements used by ModCompatRewriter
    public static void NoOpVoid() { }
    public static int ReturnZeroInt() => 0;
    public static int ReturnOneInt() => 1;
    public static long ReturnZeroLong() => 0L;
    public static float ReturnZeroFloat() => 0f;
    public static double ReturnZeroDouble() => 0.0;
    public static bool ReturnFalseBool() => false;
    public static bool ReturnTrueBool() => true;
    public static IntPtr ReturnZeroPtr() => IntPtr.Zero;
    public static string ReturnEmptyString() => "";
}
