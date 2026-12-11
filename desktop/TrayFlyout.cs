using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;
using Microsoft.Win32;

namespace ModelMonitor;

// Locks a WebView2 to one loopback page: no navigation away, no popups, downloads,
// permissions, devtools, or requests to any other origin.
internal static class WebViewPolicy
{
    internal static void Apply(CoreWebView2 core, CoreWebView2Environment environment, string url)
    {
        core.Settings.AreDefaultContextMenusEnabled = false;
        core.Settings.AreDevToolsEnabled = false;
        core.Settings.IsStatusBarEnabled = false;
        core.Settings.AreBrowserAcceleratorKeysEnabled = false;
        core.Settings.IsZoomControlEnabled = false;
        core.Settings.AreHostObjectsAllowed = false;
        core.NavigationStarting += (_, e) => e.Cancel = e.Uri != url;
        core.NewWindowRequested += (_, e) => e.Handled = true;
        core.PermissionRequested += (_, e) => e.State = CoreWebView2PermissionState.Deny;
        core.DownloadStarting += (_, e) => e.Cancel = true;
        var authority = new Uri(url).GetLeftPart(UriPartial.Authority);
        core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All);
        core.WebResourceRequested += (_, e) =>
        {
            if (!Uri.TryCreate(e.Request.Uri, UriKind.Absolute, out var uri) || uri.GetLeftPart(UriPartial.Authority) != authority)
                e.Response = environment.CreateWebResourceResponse(Stream.Null, 403, "Blocked", "Content-Type: text/plain");
        };
    }
}

// The usage panel that opens from a left click on the tray icon: a Windows 11 style
// flyout anchored to the taskbar, hosting /monitor/tray. It is created hidden at
// startup so it opens instantly, and hides as soon as it loses focus. Its page keeps
// running while hidden: it sends the tray state and the alerts, passed to onState.
internal sealed class TrayFlyout : Form
{
    private const int CssWidth = 360;
    private readonly WebView2 web = new() { Dock = DockStyle.Fill, DefaultBackgroundColor = Color.Transparent };
    private readonly Action showMenu;
    private readonly Action<JsonElement> onState;
    private bool ready;
    private int cssHeight = 520;
    private Point anchor;
    private long hiddenAt;
    private int glassResult = -1;
    private readonly System.Windows.Forms.Timer outsideClick = new() { Interval = 100 };

    internal bool Ready => ready;

    protected override bool ShowWithoutActivation => false;
    protected override CreateParams CreateParams
    {
        // WS_EX_TOOLWINDOW keeps the panel out of Alt+Tab and the taskbar.
        get { var cp = base.CreateParams; cp.ExStyle |= 0x00000080; return cp; }
    }

    internal TrayFlyout(Action showMenu, Action<JsonElement> onState)
    {
        this.showMenu = showMenu;
        this.onState = onState;
        Text = "Model Monitor usage";
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        AutoScaleMode = AutoScaleMode.None;
        TopMost = true;
        BackColor = Color.Black;
        Bounds = new Rectangle(-32000, -32000, CssWidth, cssHeight);
        Controls.Add(web);
        Deactivate += (_, _) => HidePanel();
        // Windows may refuse to activate the panel (foreground lock), and then it never
        // deactivates. A press anywhere outside it closes it either way.
        outsideClick.Tick += (_, _) =>
        {
            if (!Visible) { outsideClick.Stop(); return; }
            var pressed = (GetAsyncKeyState(0x01) & 0x8000) != 0 || (GetAsyncKeyState(0x02) & 0x8000) != 0;
            if (pressed && !Bounds.Contains(Cursor.Position)) HidePanel();
        };
        // PlaceNear() sizes the window for the target monitor's DPI itself.
        DpiChanged += (_, e) => e.Cancel = true;
    }

    internal async Task InitializeAsync(CoreWebView2Environment environment)
    {
        try
        {
            // WebView2 initializes only once its window exists. CreateControl() skips a
            // hidden form, so force the handles; this does not show the window.
            _ = Handle;
            _ = web.Handle;
            await web.EnsureCoreWebView2Async(environment);
            var core = web.CoreWebView2;
            WebViewPolicy.Apply(core, environment, Program.TrayUrl);
            core.WebMessageReceived += (_, e) => OnMessage(e);
            core.NavigationCompleted += (_, e) => { ready = e.IsSuccess; if (!ready) Program.Log("Usage panel navigation failed: " + e.WebErrorStatus); };
            core.ProcessFailed += (_, e) => { ready = false; Program.Log("Usage panel process failed: " + e.ProcessFailedKind); };
            core.Navigate(Program.TrayUrl);
        }
        catch (Exception e) { Program.Log("Usage panel startup failed: " + e.GetType().Name); }
    }

    // Retries a failed load; the bridge may have started after the monitor.
    internal void EnsureLoaded()
    {
        try { if (!ready && web.CoreWebView2 is not null) web.CoreWebView2.Navigate(Program.TrayUrl); }
        catch (Exception e) { Program.Log("Usage panel reload failed: " + e.GetType().Name); }
    }

    internal void Toggle(Point at)
    {
        if (Visible) { HidePanel(); return; }
        // The click that dismissed the panel (by deactivating it) must not reopen it.
        if (Environment.TickCount64 - hiddenAt < 400) return;
        ShowAt(at);
    }

    internal void ShowAt(Point at)
    {
        anchor = at;
        EnsureLoaded();
        PlaceNear(anchor);
        Show();
        Activate();
        SetForegroundWindow(Handle);
        web.Focus();
        outsideClick.Start();
        if (ready) web.CoreWebView2.PostWebMessageAsString("shown");
    }

    internal void HidePanel()
    {
        if (!Visible) return;
        outsideClick.Stop();
        Hide();
        hiddenAt = Environment.TickCount64;
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) outsideClick.Dispose();
        base.Dispose(disposing);
    }

    // For diagnostics: whether the page sees itself as hidden, and the tray state it posted last.
    internal async Task<string?> PageState()
    {
        if (!ready) return null;
        return JsonSerializer.Deserialize<string>(await web.CoreWebView2.ExecuteScriptAsync("JSON.stringify({hidden:document.hidden,tray:typeof postedTray==='string'?postedTray:null})"));
    }

    internal async Task<bool> CaptureTo(string file)
    {
        if (!ready) return false;
        using var image = File.Create(file);
        await web.CoreWebView2.CapturePreviewAsync(CoreWebView2CapturePreviewImageFormat.Png, image);
        return true;
    }

    private void OnMessage(CoreWebView2WebMessageReceivedEventArgs e)
    {
        if (e.Source != Program.TrayUrl) return;
        string? command = null;
        try { command = e.TryGetWebMessageAsString(); } catch { }
        if (command == "close") { HidePanel(); return; }
        // The menu takes the foreground while this panel still holds it, which hides
        // the panel (Deactivate); hiding it first would hand the foreground elsewhere.
        if (command == "menu") { showMenu(); HidePanel(); return; }
        if (command is not null) return;
        try
        {
            using var document = JsonDocument.Parse(e.WebMessageAsJson);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("type", out var type) || type.ValueKind != JsonValueKind.String) return;
            var kind = type.GetString();
            if (kind is "tray" or "alert") { onState(root); return; }
            if (kind == "size" && root.TryGetProperty("height", out var height) && height.TryGetInt32(out var css))
            {
                cssHeight = Math.Clamp(css, 120, 1200);
                if (Visible) PlaceNear(anchor);
            }
        }
        catch (JsonException) { }
    }

    // Places the panel against the taskbar, next to the click, within the free area
    // of the screen. When the content is taller than that area the page scrolls.
    private void PlaceNear(Point at)
    {
        var screen = Screen.FromPoint(at);
        var scale = Taskbar.ScaleAt(at);
        var margin = (int)Math.Round(12 * scale);
        var (bar, edge) = Taskbar.Position();
        if (bar.Width <= 0 || !screen.Bounds.IntersectsWith(bar)) { bar = Rectangle.Empty; edge = Taskbar.Bottom; }
        // An auto-hide taskbar is not excluded from WorkingArea, so cut it out here.
        var free = screen.WorkingArea;
        if (!bar.IsEmpty)
            free = edge switch
            {
                Taskbar.Top => Rectangle.FromLTRB(free.Left, Math.Max(free.Top, bar.Bottom), free.Right, free.Bottom),
                Taskbar.Left => Rectangle.FromLTRB(Math.Max(free.Left, bar.Right), free.Top, free.Right, free.Bottom),
                Taskbar.Right => Rectangle.FromLTRB(free.Left, free.Top, Math.Min(free.Right, bar.Left), free.Bottom),
                _ => Rectangle.FromLTRB(free.Left, free.Top, free.Right, Math.Min(free.Bottom, bar.Top)),
            };
        free.Inflate(-margin, -margin);
        var width = Math.Max(1, Math.Min((int)Math.Round(CssWidth * scale), free.Width));
        var height = Math.Max(1, Math.Min((int)Math.Round(cssHeight * scale), free.Height));
        var x = edge switch { Taskbar.Left => free.Left, Taskbar.Right => free.Right - width, _ => ClampSafe(at.X - width / 2, free.Left, free.Right - width) };
        var y = edge switch { Taskbar.Top => free.Top, Taskbar.Left or Taskbar.Right => ClampSafe(at.Y - height / 2, free.Top, free.Bottom - height), _ => free.Bottom - height };
        Bounds = new Rectangle(x, y, width, height);
    }

    private static int ClampSafe(int value, int low, int high) => high < low ? low : Math.Clamp(value, low, high);

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        glassResult = GlassBackdrop.ApplyFlyout(Handle, !Taskbar.LightTheme());
    }

    // A GDI background fill would cover the transparent WebView2 swapchain.
    protected override void OnPaintBackground(PaintEventArgs e)
    {
        if (glassResult != 0) base.OnPaintBackground(e);
    }

    protected override void WndProc(ref Message message)
    {
        // WM_SETTINGCHANGE "ImmersiveColorSet": follow a light/dark theme switch.
        if (message.Msg == 0x001A && Marshal.PtrToStringUni(message.LParam) == "ImmersiveColorSet")
            glassResult = GlassBackdrop.ApplyFlyout(Handle, !Taskbar.LightTheme());
        base.WndProc(ref message);
    }

    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(nint window);
    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
}

// Where the taskbar is, and the display scale at a point.
internal static class Taskbar
{
    internal const int Left = 0, Top = 1, Right = 2, Bottom = 3;

    [StructLayout(LayoutKind.Sequential)]
    private struct AppBarData
    {
        public int Size;
        public nint Window;
        public uint CallbackMessage;
        public int Edge;
        public Rect Bounds;
        public nint Param;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Rect { public int Left, Top, Right, Bottom; }

    internal static (Rectangle Bounds, int Edge) Position()
    {
        var data = new AppBarData { Size = Marshal.SizeOf<AppBarData>() };
        if (SHAppBarMessage(5, ref data) == 0) return (Rectangle.Empty, Bottom);
        return (Rectangle.FromLTRB(data.Bounds.Left, data.Bounds.Top, data.Bounds.Right, data.Bounds.Bottom), data.Edge);
    }

    // Where the notification area is: the inner end of the taskbar.
    internal static Point TrayAnchor()
    {
        var (bar, edge) = Position();
        if (bar.Width <= 0) { var screen = Screen.PrimaryScreen!.Bounds; return new Point(screen.Right - 1, screen.Bottom - 1); }
        return edge is Left or Right ? new Point(bar.Left + bar.Width / 2, bar.Bottom - 1) : new Point(bar.Right - 1, bar.Top + bar.Height / 2);
    }

    internal static double ScaleAt(Point point)
    {
        var monitor = MonitorFromPoint(point, 2);
        return GetDpiForMonitor(monitor, 0, out var dpi, out _) == 0 && dpi > 0 ? dpi / 96.0 : 1.0;
    }

    internal static bool LightTheme()
    {
        try { return Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "AppsUseLightTheme", 0) is int value && value != 0; }
        catch { return false; }
    }

    [DllImport("shell32.dll")] private static extern nuint SHAppBarMessage(uint message, ref AppBarData data);
    [DllImport("user32.dll")] private static extern nint MonitorFromPoint(Point point, uint flags);
    [DllImport("shcore.dll")] private static extern int GetDpiForMonitor(nint monitor, int type, out uint dpiX, out uint dpiY);
}

// Windows 11 hides every new tray icon in the overflow and keys the choice to the
// executable path, which changes with each installed release. Carry the user's
// choice forward from the previous release; with no prior choice, show the icon,
// since the live number is the point of it. An explicit choice on this release's
// entry (made in Settings > Taskbar) is never overridden.
internal static class TrayPromotion
{
    // Null while Explorer has not recorded this executable yet (try again later);
    // otherwise whether IsPromoted was written, in which case the caller re-adds
    // the icon so Explorer applies it now rather than at the next sign-in.
    internal static bool? Apply(WindowSettings settings)
    {
        var exe = Environment.ProcessPath;
        if (exe is null) return false;
        try
        {
            using var root = Registry.CurrentUser.OpenSubKey(@"Control Panel\NotifyIconSettings", writable: true);
            if (root is null) return false;
            string? current = null;
            int? previous = null;
            foreach (var name in root.GetSubKeyNames())
            {
                using var entry = root.OpenSubKey(name);
                var path = entry?.GetValue("ExecutablePath") as string;
                if (string.Equals(path, exe, StringComparison.OrdinalIgnoreCase)) current = name;
                else if (settings.TrayExecutable is not null && string.Equals(path, settings.TrayExecutable, StringComparison.OrdinalIgnoreCase))
                    previous = entry?.GetValue("IsPromoted") as int?;
            }
            if (current is null) return null;
            var changed = false;
            using (var entry = root.OpenSubKey(current, writable: true))
                if (entry is not null && entry.GetValue("IsPromoted") is null)
                {
                    entry.SetValue("IsPromoted", previous ?? 1, RegistryValueKind.DWord);
                    changed = true;
                }
            settings.TrayExecutable = exe;
            return changed;
        }
        catch (Exception e) { Program.Log("Tray visibility unavailable: " + e.GetType().Name); return false; }
    }
}
