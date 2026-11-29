using System.Runtime.InteropServices;

namespace ModelMonitor;

internal sealed class TopmostGuard : IDisposable
{
    private readonly Form window;
    private readonly Func<bool> suspended;
    private readonly System.Windows.Forms.Timer timer = new() { Interval = 200 };
    private readonly WinEventCallback callback;
    private readonly nint foregroundHook;
    private readonly nint reorderHook;
    private bool queued;
    private bool disposed;
    private long lastRestoreAt = -1_000_000;
    private int burst;
    internal int RestoreCount { get; private set; }

    internal TopmostGuard(Form window, Func<bool> suspended)
    {
        this.window = window;
        this.suspended = suspended;
        callback = OnWindowEvent;
        foregroundHook = SetWinEventHook(3, 3, 0, callback, 0, 0, 2);
        reorderHook = SetWinEventHook(0x8004, 0x8004, 0, callback, 0, 0, 2);
        timer.Tick += (_, _) => EnsureVisible();
        timer.Start();
    }

    private void OnWindowEvent(nint hook, uint eventType, nint changedWindow, int objectId, int childId, uint thread, uint time)
    {
        if (disposed || queued || !window.IsHandleCreated || (eventType == 0x8004 && objectId != 0 && objectId != -4)) return;
        queued = true;
        window.BeginInvoke(() => { queued = false; EnsureVisible(); });
    }

    // Another window that also keeps itself on top would trade places with this one on
    // every reorder event, hundreds of times a second. The first restores of a burst
    // are immediate; after that the guard yields and retries on a slowing schedule,
    // until two seconds pass without a restore.
    private bool Yielding()
    {
        var since = Environment.TickCount64 - lastRestoreAt;
        if (since > 2000) burst = 0;
        return since < (burst < 3 ? 0 : burst < 25 ? 200 : 1000);
    }

    internal void EnsureVisible()
    {
        if (disposed || !window.IsHandleCreated || !window.Visible || window.IsDisposed || suspended() || Yielding()) return;
        var self = window.Handle;
        var bounds = window.Bounds;
        var covered = false;
        // Walk the z-order from the top down to this window, so every window above it is
        // inspected however deep it sits. Something can push it to HWND_BOTTOM, below
        // hundreds of hidden WebView2 windows; a bounded walk upward from this window then
        // never reaches the full-screen Nexus Panel and the monitor stays hidden.
        // EnumWindows snapshots the list, so concurrent window churn cannot break the walk.
        EnumWindows((candidate, _) =>
        {
            if (candidate == self) return false;
            if (!IsWindowVisible(candidate) || IsIconic(candidate) || !GetWindowRect(candidate, out var rectangle)) return true;
            GetWindowThreadProcessId(candidate, out var process);
            if (process == Environment.ProcessId) return true;
            if (!bounds.IntersectsWith(Rectangle.FromLTRB(rectangle.Left, rectangle.Top, rectangle.Right, rectangle.Bottom))) return true;
            covered = true;
            return false;
        }, 0);
        // TopMost alone does not preserve order within the topmost group, and a demotion to
        // HWND_BOTTOM clears it. Reassert both without activating, moving, or repainting.
        if (covered && SetWindowPos(self, -1, 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010 | 0x0200 | 0x0008))
        {
            RestoreCount++;
            burst++;
            lastRestoreAt = Environment.TickCount64;
        }
    }

    public void Dispose()
    {
        disposed = true;
        timer.Stop();
        timer.Dispose();
        if (foregroundHook != 0) UnhookWinEvent(foregroundHook);
        if (reorderHook != 0) UnhookWinEvent(reorderHook);
        GC.KeepAlive(callback);
    }

    private delegate void WinEventCallback(nint hook, uint eventType, nint window, int objectId, int childId, uint thread, uint time);
    private delegate bool EnumWindowsCallback(nint window, nint state);
    [StructLayout(LayoutKind.Sequential)] private struct NativeRectangle { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] private static extern nint SetWinEventHook(uint first, uint last, nint module, WinEventCallback callback, uint process, uint thread, uint flags);
    [DllImport("user32.dll")] private static extern bool UnhookWinEvent(nint hook);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsCallback callback, nint state);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(nint window);
    [DllImport("user32.dll")] private static extern bool IsIconic(nint window);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(nint window, out NativeRectangle rectangle);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(nint window, out uint process);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(nint window, nint after, int x, int y, int width, int height, uint flags);
}
