using System.Runtime.InteropServices;

namespace ModelMonitor;

internal static class GlassBackdrop
{
    [StructLayout(LayoutKind.Sequential)]
    private struct Margins
    {
        internal int Left, Right, Top, Bottom;
    }

    internal static int Apply(nint window)
    {
        var dark = 1;
        DwmSetWindowAttribute(window, 20, ref dark, sizeof(int));
        var corners = 2;
        DwmSetWindowAttribute(window, 33, ref corners, sizeof(int));
        // System acrylic becomes opaque when this no-activate window is unfocused.
        // Let WebView2 alpha blend its own tint over the live desktop instead.
        var backdrop = 1;
        var result = DwmSetWindowAttribute(window, 38, ref backdrop, sizeof(int));
        if (result != 0) return result;
        var margins = new Margins { Left = -1, Right = -1, Top = -1, Bottom = -1 };
        return DwmExtendFrameIntoClientArea(window, ref margins);
    }

    // The usage panel is activated while it is open, so system acrylic stays live.
    internal static int ApplyFlyout(nint window, bool dark)
    {
        var darkMode = dark ? 1 : 0;
        DwmSetWindowAttribute(window, 20, ref darkMode, sizeof(int));
        var corners = 2;
        DwmSetWindowAttribute(window, 33, ref corners, sizeof(int));
        var acrylic = 3;
        var result = DwmSetWindowAttribute(window, 38, ref acrylic, sizeof(int));
        if (result != 0) return result;
        var margins = new Margins { Left = -1, Right = -1, Top = -1, Bottom = -1 };
        return DwmExtendFrameIntoClientArea(window, ref margins);
    }

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(nint window, int attribute, ref int value, int size);
    [DllImport("dwmapi.dll")]
    private static extern int DwmExtendFrameIntoClientArea(nint window, ref Margins margins);
}
