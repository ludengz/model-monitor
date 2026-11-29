using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

internal static class Program
{
    private static nint target;

    [STAThread]
    private static int Main(string[] args)
    {
        if (args.Length != 1 || !uint.TryParse(args[0], out var processId))
            throw new ArgumentException("Pass the PID of the monitor instance under test.");
        ApplicationConfiguration.Initialize();
        EnumWindows((window, _) =>
        {
            GetWindowThreadProcessId(window, out var pid);
            var title = new StringBuilder(128);
            GetWindowText(window, title, title.Capacity);
            if (pid == processId && title.ToString() == "Model Monitor" && IsWindowVisible(window)) target = window;
            return true;
        }, 0);
        if (target == 0) throw new InvalidOperationException("Visible Model Monitor window not found.");
        GetWindowRect(target, out var bounds);
        using var competitor = new Form
        {
            Text = "Monitor foreground regression fixture",
            FormBorderStyle = FormBorderStyle.None,
            StartPosition = FormStartPosition.Manual,
            Bounds = new Rectangle(bounds.Left, bounds.Top, bounds.Right - bounds.Left, bounds.Bottom - bounds.Top),
            BackColor = Color.FromArgb(45, 35, 50),
            TopMost = true,
            ShowInTaskbar = false,
        };
        // Hidden top-level windows guarantee that a monitor pushed to HWND_BOTTOM sits below
        // hundreds of windows, as it does next to WebView2 hosts such as the Nexus Panel.
        var padding = new List<NativeWindow>();
        for (var i = 0; i < 300; i++)
        {
            var hidden = new NativeWindow();
            hidden.CreateHandle(new CreateParams { Caption = "Monitor z-order padding" });
            padding.Add(hidden);
        }
        var iterations = 0;
        var failures = 0;
        var displaced = 0;
        var promotions = 0;
        var demotionChecked = false;
        var phase = 0;
        var elapsed = Stopwatch.StartNew();
        using var timer = new System.Windows.Forms.Timer { Interval = 50 };
        competitor.Shown += (_, _) => timer.Start();
        timer.Tick += (_, _) =>
        {
            if (phase == 2)
            {
                // Demote the monitor to the bottom of the z-order while the competitor covers it.
                SetWindowPos(target, 1, 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010);
                elapsed.Restart();
                phase = 3;
                return;
            }
            if (phase == 3)
            {
                var recovered = RootAtCenter(bounds) == target;
                if (!recovered && elapsed.ElapsedMilliseconds < 750) return;
                Console.WriteLine($"Demotion to bottom: monitorVisible={recovered}, recoveryMs={elapsed.ElapsedMilliseconds}");
                if (!recovered) failures++;
                demotionChecked = true;
                timer.Stop();
                competitor.Close();
                return;
            }
            if (phase == 0)
            {
                if (SetWindowPos(competitor.Handle, -1, 0, 0, 0, 0, 0x0001 | 0x0002)) promotions++;
                competitor.Activate();
                displaced += RootAtCenter(bounds) == competitor.Handle ? 1 : 0;
                elapsed.Restart();
                phase = 1;
                return;
            }
            var visible = RootAtCenter(bounds) == target;
            if (!visible && elapsed.ElapsedMilliseconds < 750) return;
            var foreground = GetForegroundWindow();
            GetWindowThreadProcessId(foreground, out var foregroundProcess);
            var focusPreserved = foreground != target && foregroundProcess != processId;
            var topmostFlag = (GetWindowLongPtr(target, -20).ToInt64() & 8) != 0;
            Console.WriteLine($"Activation {++iterations}: monitorVisible={visible}, focusPreserved={focusPreserved}, topmostFlag={topmostFlag}, recoveryMs={elapsed.ElapsedMilliseconds}");
            if (!visible || !focusPreserved) failures++;
            phase = iterations >= 5 ? 2 : 0;
        };
        Application.Run(competitor);
        foreach (var hidden in padding) hidden.DestroyHandle();
        Console.WriteLine($"Displaced={displaced}; failures={failures}");
        return failures == 0 && promotions == 5 && demotionChecked ? 0 : 1;
    }

    private static nint RootAtCenter(RectangleNative r) => GetAncestor(WindowFromPoint(new Point((r.Left + r.Right) / 2, (r.Top + r.Bottom) / 2)), 2);
    private delegate bool EnumWindowsCallback(nint window, nint state);
    [StructLayout(LayoutKind.Sequential)] private struct RectangleNative { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsCallback callback, nint state);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(nint window, StringBuilder text, int length);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(nint window, out uint processId);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(nint window);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(nint window, out RectangleNative rectangle);
    [DllImport("user32.dll")] private static extern nint WindowFromPoint(Point point);
    [DllImport("user32.dll")] private static extern nint GetAncestor(nint window, uint flags);
    [DllImport("user32.dll")] private static extern nint GetForegroundWindow();
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static extern nint GetWindowLongPtr(nint window, int index);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(nint window, nint insertAfter, int x, int y, int width, int height, uint flags);
}
