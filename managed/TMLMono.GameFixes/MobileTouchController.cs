using System.Runtime.InteropServices;

namespace TMLMono.GameFixes;

/// <summary>
/// Manages iOS frame pacing (30/60/120 Hz + thermal guard), virtual HUD layout hints,
/// and lightweight per-frame synchronization between Terraria/tModLoader and the native SDL/UIKit host.
/// </summary>
public static class MobileTouchController
{
    [DllImport("__Internal", EntryPoint = "tml_sdl_wait_next_frame")]
    private static extern void NativeWaitNextFrame();

    [DllImport("__Internal", EntryPoint = "tml_sdl_notify_menu_active")]
    private static extern void NativeNotifyMenuActive(int active);

    [DllImport("__Internal", EntryPoint = "tml_bridge_get_effective_target_fps")]
    private static extern int NativeGetEffectiveTargetFps();

    [DllImport("__Internal", EntryPoint = "tml_bridge_consume_memory_purge_request")]
    private static extern int NativeConsumeMemoryPurgeRequest();

    [DllImport("__Internal", EntryPoint = "tml_bridge_trim_memory")]
    private static extern void NativeTrimMemory();

    private static int lastMenuState = -1;
    private static long lastGcCheckMs;

    public static void OnBeforeGameUpdate(bool inMenu)
    {
        int menuFlag = inMenu ? 1 : 0;
        if (menuFlag != lastMenuState)
        {
            lastMenuState = menuFlag;
            if (OperatingSystem.IsIOS())
            {
                try { NativeNotifyMenuActive(menuFlag); } catch { }
            }
        }

        if (OperatingSystem.IsIOS())
        {
            try
            {
                if (NativeConsumeMemoryPurgeRequest() != 0)
                {
                    GC.Collect(2, GCCollectionMode.Aggressive, true, true);
                    GC.WaitForPendingFinalizers();
                    NativeTrimMemory();
                }
            }
            catch { }
        }

        long now = Environment.TickCount64;
        if (now - lastGcCheckMs > 15_000)
        {
            lastGcCheckMs = now;
            if (OperatingSystem.IsIOS())
            {
                try
                {
                    if (GC.GetTotalMemory(false) > 900L * 1024L * 1024L)
                        GC.Collect(1, GCCollectionMode.Optimized, false);
                }
                catch { }
            }
        }
    }

    public static void OnAfterGameDraw()
    {
        if (OperatingSystem.IsIOS())
        {
            try { NativeWaitNextFrame(); } catch { }
        }
    }

    public static int GetTargetFps()
    {
        if (OperatingSystem.IsIOS())
        {
            try
            {
                int fps = NativeGetEffectiveTargetFps();
                if (fps > 0) return fps;
            }
            catch { }
        }
        return 60;
    }
}
