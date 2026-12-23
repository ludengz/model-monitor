using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;
using Microsoft.Win32;

namespace ModelMonitor;

internal static class Program
{
    internal static readonly JsonSerializerOptions JsonOptions = new() { WriteIndented = true };
    internal static string DataDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ModelMonitor");
    internal static string Url = "http://127.0.0.1:17777/monitor";
    internal static string TrayUrl => Url + "/tray";
    internal static string? DiagnosticDir;
    internal static string? RequestedMonitor;
    internal static int ExitAfter;
    // Set by the scheduled task (logon trigger and one-minute watchdog). Automatic
    // launches honor a tray Exit for the rest of the logon; manual launches clear it.
    internal static bool AutoStart;

    [STAThread]
    private static int Main(string[] args)
    {
        try
        {
            for (var i = 0; i < args.Length; i++)
            {
                switch (args[i])
                {
                    case "--data-dir": DataDir = Path.GetFullPath(args[++i]); break;
                    case "--url": Url = args[++i]; break;
                    case "--diagnostics": DiagnosticDir = Path.GetFullPath(args[++i]); break;
                    case "--monitor": RequestedMonitor = args[++i]; break;
                    case "--exit-after": ExitAfter = int.Parse(args[++i]); break;
                    case "--auto": AutoStart = true; break;
                    case "--quit": case "--list-monitors": break;
                    default: throw new ArgumentException("Unknown argument: " + args[i]);
                }
            }
            Directory.CreateDirectory(DataDir);
            var uri = new Uri(Url);
            if (uri.Scheme != "http" || uri.Host != "127.0.0.1" || uri.AbsolutePath != "/monitor" || uri.Query != "" || uri.UserInfo != "")
                throw new ArgumentException("Monitor URL must be http://127.0.0.1:<port>/monitor");
            ApplicationConfiguration.Initialize();
            if (args.Contains("--list-monitors"))
            {
                File.WriteAllText(Path.Combine(DataDir, "monitors.json"), JsonSerializer.Serialize(Displays.All(), JsonOptions));
                return 0;
            }
            var suffix = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(DataDir.ToLowerInvariant())))[..16];
            var eventName = @"Local\ModelMonitorQuit-" + suffix;
            if (args.Contains("--quit"))
            {
                if (EventWaitHandle.TryOpenExisting(eventName, out var existing)) { using (existing) existing.Set(); }
                return 0;
            }
            if (AutoStart && ExitMarker.ActiveForThisLogon()) return 0;
            if (!AutoStart) ExitMarker.Clear();
            var showName = @"Local\ModelMonitorShow-" + suffix;
            using var mutex = new Mutex(true, @"Local\ModelMonitor-" + suffix, out var created);
            if (!created)
            {
                // Launching the app again by hand (Start menu) opens the usage panel of
                // the running instance. Watchdog launches (--auto) stay silent.
                if (!AutoStart && EventWaitHandle.TryOpenExisting(showName, out var show))
                {
                    // This launch came from the user, so it may hand foreground rights on,
                    // but only to running Model Monitor processes, not to any process.
                    using var self = Process.GetCurrentProcess();
                    foreach (var running in Process.GetProcessesByName(self.ProcessName))
                        using (running) if (running.Id != self.Id) AllowSetForegroundWindow(running.Id);
                    using (show) show.Set();
                }
                return 0;
            }
            using var quit = new EventWaitHandle(false, EventResetMode.AutoReset, eventName);
            using var showPanel = new EventWaitHandle(false, EventResetMode.AutoReset, showName);
            using var window = new MonitorWindow();
            var waiter = ThreadPool.RegisterWaitForSingleObject(quit, (_, _) =>
            {
                if (window.IsHandleCreated && !window.IsDisposed) window.BeginInvoke(() => window.Close());
            }, null, Timeout.Infinite, true);
            var showWaiter = ThreadPool.RegisterWaitForSingleObject(showPanel, (_, _) =>
            {
                if (window.IsHandleCreated && !window.IsDisposed) window.BeginInvoke(() => window.ShowUsagePanel(null));
            }, null, Timeout.Infinite, false);
            try { Application.Run(window); }
            finally { waiter.Unregister(null); showWaiter.Unregister(null); }
            return Environment.ExitCode;
        }
        catch (Exception error)
        {
            Log(error.GetType().Name + ": " + error.Message);
            return 1;
        }
    }

    [DllImport("user32.dll")] private static extern bool AllowSetForegroundWindow(int processId);

    internal static void Log(string message)
    {
        Directory.CreateDirectory(DataDir);
        var file = Path.Combine(DataDir, "monitor.log");
        if (File.Exists(file) && new FileInfo(file).Length > 128 * 1024) File.Move(file, file + ".previous", true);
        File.AppendAllText(file, DateTimeOffset.UtcNow.ToString("O") + " " + message + Environment.NewLine);
    }
}

// Remembers a deliberate tray Exit so the scheduled-task watchdog does not undo it.
// The marker is scoped to the Windows logon session (token AuthenticationId), so it
// lapses at the next sign-in, including after a Fast Startup "shutdown".
internal static class ExitMarker
{
    private static string MarkerPath => Path.Combine(Program.DataDir, "exited-session.txt");

    internal static bool ActiveForThisLogon()
    {
        var session = LogonSessionId();
        try { return session != "" && File.Exists(MarkerPath) && File.ReadAllText(MarkerPath).Trim() == session; }
        catch { return false; }
    }

    internal static void Set()
    {
        var session = LogonSessionId();
        if (session == "") return;
        try { File.WriteAllText(MarkerPath, session); }
        catch (Exception e) { Program.Log("Exit marker unwritable: " + e.GetType().Name); }
    }

    internal static void Clear()
    {
        try { File.Delete(MarkerPath); } catch { }
    }

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool GetTokenInformation(nint token, int informationClass, byte[] information, int length, out int returned);

    // TOKEN_STATISTICS (class 10): TokenId LUID at 0, AuthenticationId LUID at 8.
    private static string LogonSessionId()
    {
        try
        {
            using var identity = System.Security.Principal.WindowsIdentity.GetCurrent();
            var buffer = new byte[64];
            return GetTokenInformation(identity.Token, 10, buffer, buffer.Length, out _) ? BitConverter.ToUInt64(buffer, 8).ToString("x16") : "";
        }
        catch { return ""; }
    }
}

internal sealed record DisplayInfo(string DeviceName, string Id, string Name, Rectangle Bounds, bool Primary);

internal static class Displays
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DisplayDevice
    {
        public int Size;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString;
        public int StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceId;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey;
    }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern bool EnumDisplayDevices(string device, uint number, ref DisplayDevice display, uint flags);

    internal static DisplayInfo[] All() => Screen.AllScreens.Select(screen =>
    {
        var device = new DisplayDevice { Size = Marshal.SizeOf<DisplayDevice>() };
        var found = EnumDisplayDevices(screen.DeviceName, 0, ref device, 1);
        return new DisplayInfo(screen.DeviceName, found ? device.DeviceId : screen.DeviceName,
            found ? device.DeviceString : screen.DeviceName, screen.Bounds, screen.Primary);
    }).ToArray();

    internal static DisplayInfo? Select(DisplayInfo[] displays, string? id)
    {
        if (id is not null) return displays.FirstOrDefault(d => d.Id == id || d.DeviceName == id);
        return displays.FirstOrDefault(d => d.Name.Contains("Y70", StringComparison.OrdinalIgnoreCase) || d.Id.Contains("HYT", StringComparison.OrdinalIgnoreCase))
            ?? displays.Where(d => !d.Primary && d.Bounds.Height > d.Bounds.Width * 2).OrderByDescending(d => d.Bounds.Height).FirstOrDefault();
    }
}

internal sealed class WindowSettings
{
    public string? MonitorId { get; set; }
    public int X { get; set; }
    public int Y { get; set; }
    public int Width { get; set; }
    public int Height { get; set; }
    public bool Locked { get; set; } = true;
    // The card is optional: off, the tray icon and the usage panel work on their own.
    public bool ShowCard { get; set; } = true;
    // The release whose tray-icon visibility choice the next release inherits.
    public string? TrayExecutable { get; set; }
}

internal sealed class MonitorWindow : Form
{
    private readonly WebView2 web = new() { Dock = DockStyle.Fill, DefaultBackgroundColor = Color.Transparent };
    private readonly NotifyIcon tray;
    private readonly ContextMenuStrip menu = new();
    private readonly System.Windows.Forms.Timer timer = new() { Interval = 10000 };
    private readonly string settingsFile = Path.Combine(Program.DataDir, "window.json");
    private WindowSettings settings = new();
    private DisplayInfo? target;
    private bool loaded;
    private bool ready;
    private bool closing;
    private bool diagnosticWritten;
    private int glassResult;
    private TopmostGuard? topmostGuard;
    private bool started;
    private readonly TrayFlyout flyout;
    private string trayKey = "";
    private string trayText = "Model Monitor";
    private long lastAlertAt = -60_000;
    private readonly List<(string Title, string Text, bool Info)> pendingAlerts = new();
    private readonly System.Windows.Forms.Timer alertTimer = new();
    private bool trayPromoted;

    protected override bool ShowWithoutActivation => true;
    protected override CreateParams CreateParams
    {
        get { var cp = base.CreateParams; cp.ExStyle |= 0x08000000 | 0x00000080; return cp; }
    }

    internal MonitorWindow()
    {
        Text = "Model Monitor";
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        AutoScaleMode = AutoScaleMode.None;
        TopMost = true;
        BackColor = Color.Black;
        Controls.Add(web);
        // Place() sizes the window for its display. Left to itself, WinForms answers a
        // move to a display with another DPI by restoring the size it remembers: started
        // while the Y70 was away, the card came back at the default 300 x 300.
        DpiChanged += (_, e) => e.Cancel = true;
        try { if (File.Exists(settingsFile)) settings = JsonSerializer.Deserialize<WindowSettings>(File.ReadAllText(settingsFile)) ?? new(); }
        catch (Exception e) { Program.Log("Settings unreadable: " + e.GetType().Name); }
        // --monitor off starts without the card; any other value picks its display.
        if (Program.RequestedMonitor == "off") settings.ShowCard = false;
        else if (Program.RequestedMonitor is not null) { settings.MonitorId = Program.RequestedMonitor; settings.ShowCard = true; }
        flyout = new TrayFlyout(ShowMenu, OnPanelState);
        using (var brand = IconArt.Brand(SystemInformation.SmallIconSize.Width))
            tray = new NotifyIcon { Icon = IconArt.ToIcon(brand), Text = trayText, Visible = true, ContextMenuStrip = menu };
        // Left click opens the usage panel; right click keeps the settings menu.
        tray.MouseClick += (_, e) => { if (e.Button == MouseButtons.Left) flyout.Toggle(Cursor.Position); };
        // Clicking a usage alert opens the panel, where the limit and its forecast are.
        tray.BalloonTipClicked += (_, _) => ShowUsagePanel(null);
        alertTimer.Tick += (_, _) => FlushAlerts();
        menu.Opening += (_, _) => BuildMenu();
        SystemEvents.DisplaySettingsChanged += DisplayChanged;
        SystemEvents.PowerModeChanged += PowerChanged;
        timer.Tick += async (_, _) =>
        {
            if (target is null) Place();
            if (ready && !loaded) web.CoreWebView2.Navigate(Program.Url);
            if (ready) flyout.EnsureLoaded();
            if (!trayPromoted && Program.DiagnosticDir is null && TrayPromotion.Apply(settings) is bool changed)
            {
                trayPromoted = true;
                Save();
                // Re-adding the icon makes Explorer read the new visibility immediately.
                if (changed) { tray.Visible = false; tray.Visible = true; }
            }
            if (ready && Program.DiagnosticDir is not null && !diagnosticWritten) await Diagnostics();
        };
        timer.Start();
        Place();
        if (Program.ExitAfter > 0)
        {
            var exitTimer = new System.Windows.Forms.Timer { Interval = Program.ExitAfter * 1000 };
            exitTimer.Tick += (_, _) => { exitTimer.Stop(); exitTimer.Dispose(); Close(); };
            exitTimer.Start();
        }
    }

    // Application.Run shows the main window. Without a target display (no Y70, or the
    // card turned off) it stays hidden instead of flashing up until the page loads:
    // only its handle is created, which is all WebView2 needs.
    protected override void SetVisibleCore(bool value)
    {
        if (value && target is null)
        {
            if (!IsHandleCreated) CreateHandle();
            value = false;
        }
        base.SetVisibleCore(value);
        if (started || !IsHandleCreated) return;
        started = true;
        topmostGuard = new TopmostGuard(this, () => menu.Visible);
        BeginInvoke(async () =>
        {
            topmostGuard.EnsureVisible();
            await InitializeWeb();
        });
    }

    private async Task InitializeWeb()
    {
        try
        {
            // The usage panel is hidden most of the time, yet its page feeds the tray icon
            // and raises the alerts. WebView2 keeps a hidden page's timers running: with
            // Runtime 158 it refreshed every 10 s throughout ten minutes hidden, with or
            // without --disable-background-timer-throttling, so no switch is passed (one
            // would also have to match any browser process still running on this folder).
            var environment = await CoreWebView2Environment.CreateAsync(null, Path.Combine(Program.DataDir, "WebView2"));
            // A hidden form does not create its controls' windows; WebView2 needs one.
            _ = web.Handle;
            await web.EnsureCoreWebView2Async(environment);
            var core = web.CoreWebView2;
            WebViewPolicy.Apply(core, environment, Program.Url);
            core.WebMessageReceived += (_, e) => OnPageMessage(e);
            core.NavigationCompleted += (_, e) => { loaded = e.IsSuccess; if (!loaded) Program.Log("Navigation failed: " + e.WebErrorStatus); };
            core.ProcessFailed += (_, e) => { Program.Log("WebView process failed: " + e.ProcessFailedKind); Environment.ExitCode = 1; Close(); };
            ready = true;
            core.Navigate(Program.Url);
            if (target is null) Hide();
            // The usage panel shares the browser process; it loads hidden so it opens instantly.
            await flyout.InitializeAsync(environment);
        }
        catch (Exception e) { Program.Log("WebView startup failed: " + e.Message); Environment.ExitCode = 1; Close(); }
    }

    internal void ShowUsagePanel(Point? at)
    {
        if (closing) return;
        flyout.ShowAt(at ?? Taskbar.TrayAnchor());
    }

    private void OnPageMessage(CoreWebView2WebMessageReceivedEventArgs e)
    {
        if (e.Source != Program.Url) return;
        string? command = null;
        try { command = e.TryGetWebMessageAsString(); } catch { }
        if (command == "menu") ShowMenu();
        if (command == "drag" && !settings.Locked) { ReleaseCapture(); SendMessage(Handle, 0x00A1, 2, 0); }
    }

    // WinForms closes a context menu at once when its app is not in the foreground,
    // which is the case for a menu opened from a page: the card never activates, and
    // the usage panel hides as its settings button opens the menu. The tray icon's
    // right click works because NotifyIcon first makes its hidden window foreground;
    // this does the same with a hidden window of its own.
    private readonly NativeWindow menuOwner = new();
    internal void ShowMenu()
    {
        if (closing) return;
        if (menuOwner.Handle == 0) menuOwner.CreateHandle(new CreateParams());
        SetForegroundWindow(menuOwner.Handle);
        menu.Show(Cursor.Position);
    }

    // The tray state and alerts come from the usage panel page, which always runs;
    // the card only draws.
    private void OnPanelState(JsonElement root)
    {
        if (closing) return;
        var type = ReadString(root, "type", 16);
        if (type == "tray") UpdateTray(root);
        else if (type == "alert") ShowAlert(ReadString(root, "title", 63), ReadString(root, "text", 255), ReadString(root, "level", 8) == "info");
    }

    private static string ReadString(JsonElement root, string name, int limit)
    {
        if (!root.TryGetProperty(name, out var value) || value.ValueKind != JsonValueKind.String) return "";
        var text = value.GetString() ?? "";
        return text.Length <= limit ? text : text[..limit];
    }

    // Draws the number the usage panel page chose (monitor/model.js trayState).
    private void UpdateTray(JsonElement root)
    {
        var text = ReadString(root, "text", 3);
        if (text.Any(c => c is < '0' or > '9')) return;
        var fraction = root.TryGetProperty("fraction", out var f) && f.ValueKind == JsonValueKind.Number ? Math.Clamp(f.GetSingle(), 0f, 1f) : 0f;
        var tone = ReadString(root, "tone", 12) switch
        {
            "warn" => IconArt.Tone.Warn,
            "critical" => IconArt.Tone.Critical,
            "stale" => IconArt.Tone.Stale,
            _ => IconArt.Tone.Calm,
        };
        var size = SystemInformation.SmallIconSize.Width;
        var key = $"{size}|{text}|{MathF.Round(fraction * 100)}|{tone}";
        if (key != trayKey)
        {
            using var image = text == "" ? IconArt.Brand(size) : IconArt.Value(size, text, fraction, tone);
            var previous = tray.Icon;
            tray.Icon = IconArt.ToIcon(image);
            previous?.Dispose();
            trayKey = key;
        }
        var tooltip = ReadString(root, "tooltip", 127);
        trayText = tooltip == "" ? "Model Monitor" : tooltip;
        if (tray.Text != trayText) tray.Text = trayText;
    }

    // The page marks an alert as shown when it posts it, so a cooldown must defer,
    // never drop: alerts arriving within a minute of the last one are merged into
    // one notification shown when the minute is up.
    private void ShowAlert(string title, string text, bool info)
    {
        if (title == "") return;
        pendingAlerts.Add((title, text, info));
        var wait = 60_000 - (Environment.TickCount64 - lastAlertAt);
        if (wait <= 0) { FlushAlerts(); return; }
        alertTimer.Interval = (int)Math.Max(1, wait);
        alertTimer.Start();
    }

    private void FlushAlerts()
    {
        alertTimer.Stop();
        if (pendingAlerts.Count == 0 || closing) return;
        // Good news (a limit has reset) gets the information icon; anything else warns.
        var info = pendingAlerts.All(alert => alert.Info);
        var (title, text) = pendingAlerts.Count == 1
            ? (pendingAlerts[0].Title, pendingAlerts[0].Text)
            : ($"{pendingAlerts.Count} usage limits {(info ? "have reset" : "need attention")}", string.Join(" · ", pendingAlerts.Select(alert => alert.Title)));
        pendingAlerts.Clear();
        lastAlertAt = Environment.TickCount64;
        tray.ShowBalloonTip(10_000, title.Length <= 63 ? title : title[..63], text == "" ? " " : text.Length <= 255 ? text : text[..255], info ? ToolTipIcon.Info : ToolTipIcon.Warning);
    }

    private void BuildMenu()
    {
        menu.Items.Clear();
        menu.Items.Add("Model Monitor", null).Enabled = false;
        menu.Items.Add("Usage panel", null, (_, _) => ShowUsagePanel(null));
        // Windows can silence an app's notifications; this shows whether alerts get through.
        menu.Items.Add("Test notification", null, (_, _) => tray.ShowBalloonTip(10_000, "Model Monitor test notification",
            "Usage alerts look like this. Each limit notifies once: on pace to run out early, at 90%, at the limit, and when it resets.", ToolTipIcon.Info));
        menu.Items.Add(new ToolStripSeparator());
        var locked = new ToolStripMenuItem("Lock position") { Checked = settings.Locked, Enabled = target is not null };
        locked.Click += (_, _) => { settings.Locked = !settings.Locked; Save(); };
        menu.Items.Add(locked);
        // Where the card goes, or Off: the tray icon and the usage panel do not need it.
        var monitors = new ToolStripMenuItem("Card display");
        var off = new ToolStripMenuItem("Off") { Checked = !settings.ShowCard };
        off.Click += (_, _) => { settings.ShowCard = false; Place(); Save(); };
        monitors.DropDownItems.Add(off);
        monitors.DropDownItems.Add(new ToolStripSeparator());
        foreach (var display in Displays.All())
        {
            var item = new ToolStripMenuItem($"{display.Name} ({display.Bounds.Width} × {display.Bounds.Height})") { Checked = settings.ShowCard && display.Id == target?.Id };
            item.Click += (_, _) => { settings.ShowCard = true; settings.MonitorId = display.Id; settings.Width = 0; Place(); Save(); Show(); };
            monitors.DropDownItems.Add(item);
        }
        menu.Items.Add(monitors);
        menu.Items.Add("Reset position", null, (_, _) => { settings.Width = 0; Place(); Save(); }).Enabled = target is not null;
        menu.Items.Add("Reload", null, (_, _) => { if (ready) web.CoreWebView2.Navigate(Program.Url); });
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("Exit", null, (_, _) => { ExitMarker.Set(); Close(); });
    }

    private void Place()
    {
        target = settings.ShowCard ? Displays.Select(Displays.All(), settings.MonitorId) : null;
        if (target is null) { if (IsHandleCreated) Hide(); return; }
        var bounds = target.Bounds;
        Bounds = settings.Width > 0
            ? Placement.Compact(new Rectangle(bounds.Left + settings.X, bounds.Top + settings.Y, settings.Width, settings.Height), bounds)
            : Placement.Default(bounds);
        var newPlacement = settings.MonitorId != target.Id || settings.Width != Width || settings.Height != Height || settings.X != Left - bounds.Left || settings.Y != Top - bounds.Top;
        settings.MonitorId = target.Id;
        if (newPlacement) Save();
        if (ready && !Visible) Show();
    }

    private void Save()
    {
        // Without a target display the placement is kept as loaded; other settings
        // (such as the tray visibility record) are still written.
        if (target is not null)
        {
            settings.X = Left - target.Bounds.Left;
            settings.Y = Top - target.Bounds.Top;
            settings.Width = Width;
            settings.Height = Height;
        }
        var temporary = settingsFile + ".tmp";
        File.WriteAllText(temporary, JsonSerializer.Serialize(settings, Program.JsonOptions));
        File.Move(temporary, settingsFile, true);
    }

    private void DisplayChanged(object? sender, EventArgs e)
    {
        if (IsHandleCreated && !closing) BeginInvoke(() => Place());
    }

    private void PowerChanged(object sender, PowerModeChangedEventArgs e)
    {
        if (e.Mode == PowerModes.Resume && IsHandleCreated && !closing)
            BeginInvoke(() => { Place(); if (ready) web.CoreWebView2.Navigate(Program.Url); });
    }

    private async Task Diagnostics()
    {
        try
        {
            var directory = Program.DiagnosticDir!;
            Directory.CreateDirectory(directory);
            var page = await web.CoreWebView2.ExecuteScriptAsync("JSON.stringify({ready:document.body.dataset.ready,rows:document.querySelectorAll('.usage-row').length,providers:Array.from(document.querySelectorAll('.usage-row'),e=>e.dataset.provider),batteryCells:Array.from(document.querySelectorAll('.battery-cells'),e=>e.children.length),filledCells:Array.from(document.querySelectorAll('.battery-cells'),e=>e.querySelectorAll('.filled').length),overflow:document.documentElement.scrollWidth>innerWidth||document.documentElement.scrollHeight>innerHeight||Array.from(document.querySelectorAll('.usage-row,.reset,.bar')).some(e=>{const r=e.getBoundingClientRect();return r.bottom>innerHeight||r.right>innerWidth||e.scrollWidth>e.clientWidth}),fontLoaded:document.fonts.check('700 24px Lexend'),percentageSize:getComputedStyle(document.querySelector('.percent')).fontSize,percentageWeight:getComputedStyle(document.querySelector('.percent')).fontWeight,connection:document.getElementById('connection')?.textContent,hidden:document.hidden,width:innerWidth,height:innerHeight})");
            // A hidden card (turned off, or no target display) cannot be captured.
            if (Visible)
            {
                using var image = File.Create(Path.Combine(directory, "monitor.png"));
                await web.CoreWebView2.CapturePreviewAsync(CoreWebView2CapturePreviewImageFormat.Png, image);
            }
            var hit = WindowFromPoint(new Point(Left + Width / 2, Top + Height / 2));
            var receivesInput = GetAncestor(hit, 2) == Handle;
            if (Visible && receivesInput)
            {
                using var composed = new Bitmap(Width, Height);
                using (var graphics = Graphics.FromImage(composed)) graphics.CopyFromScreen(Location, Point.Empty, Size);
                composed.Save(Path.Combine(directory, "composed.png"), System.Drawing.Imaging.ImageFormat.Png);
            }
            using (var trayImage = tray.Icon?.ToBitmap()) trayImage?.Save(Path.Combine(directory, "tray.png"), System.Drawing.Imaging.ImageFormat.Png);
            // Open the usage panel briefly to record it as rendered and as composed on screen.
            object? panel = null;
            var panelPage = await flyout.PageState();
            if (flyout.Ready)
            {
                ShowUsagePanel(null);
                await Task.Delay(1500);
                await flyout.CaptureTo(Path.Combine(directory, "panel.png"));
                using (var composedPanel = new Bitmap(flyout.Width, flyout.Height))
                {
                    using (var graphics = Graphics.FromImage(composedPanel)) graphics.CopyFromScreen(flyout.Location, Point.Empty, flyout.Size);
                    composedPanel.Save(Path.Combine(directory, "panel-composed.png"), System.Drawing.Imaging.ImageFormat.Png);
                }
                panel = new { bounds = flyout.Bounds, visible = flyout.Visible, taskbar = Taskbar.Position().Bounds, edge = Taskbar.Position().Edge, scale = Taskbar.ScaleAt(flyout.Location) };
                flyout.HidePanel();
            }
            var state = new { card = settings.ShowCard, target, bounds = Bounds, onTarget = target?.Bounds.Contains(Bounds) ?? false, visible = Visible, topmost = TopMost, receivesInput, glassResult, zOrderRestores = topmostGuard?.RestoreCount ?? 0, page = JsonSerializer.Deserialize<string>(page), panelPage, tray = new { key = trayKey, text = trayText, iconSize = SystemInformation.SmallIconSize.Width }, panel, displays = Displays.All() };
            File.WriteAllText(Path.Combine(directory, "window-state.json"), JsonSerializer.Serialize(state, Program.JsonOptions));
            diagnosticWritten = true;
        }
        catch (Exception e) { Program.Log("Diagnostics failed: " + e.GetType().Name); }
    }

    protected override void WndProc(ref Message message)
    {
        if (message.Msg == 0x0021) { message.Result = 3; return; }
        base.WndProc(ref message);
        if (message.Msg == 0x031E) glassResult = GlassBackdrop.Apply(Handle);
        if (message.Msg == 0x0232) { if (target is not null) Bounds = Placement.Clamp(Bounds, target.Bounds); Save(); }
    }

    protected override void OnFormClosed(FormClosedEventArgs e)
    {
        closing = true;
        topmostGuard?.Dispose();
        SystemEvents.DisplaySettingsChanged -= DisplayChanged;
        SystemEvents.PowerModeChanged -= PowerChanged;
        menuOwner.DestroyHandle();
        timer.Stop(); timer.Dispose(); alertTimer.Stop(); alertTimer.Dispose(); flyout.Dispose(); tray.Visible = false; tray.Icon?.Dispose(); tray.Dispose(); menu.Dispose();
        base.OnFormClosed(e);
    }

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        glassResult = GlassBackdrop.Apply(Handle);
        if (glassResult != 0) Program.Log("Glass backdrop unavailable: " + glassResult);
    }

    // A GDI background fill would cover the transparent WebView2 swapchain.
    protected override void OnPaintBackground(PaintEventArgs e)
    {
        if (glassResult != 0) base.OnPaintBackground(e);
    }

    [DllImport("user32.dll")] private static extern bool ReleaseCapture();
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(nint window);
    [DllImport("user32.dll")] private static extern nint WindowFromPoint(Point point);
    [DllImport("user32.dll")] private static extern nint GetAncestor(nint window, uint flags);
    [DllImport("user32.dll")] private static extern nint SendMessage(nint window, uint message, nint wParam, nint lParam);
}
