using System.Drawing;

namespace ModelMonitor;

internal static class Placement
{
    internal static Rectangle Default(Rectangle screen)
    {
        var margin = Math.Min(24, screen.Width / 20);
        var width = Math.Max(1, Math.Min(1100, screen.Width - 2 * margin));
        var height = Math.Max(1, Math.Min(screen.Height - 2 * margin, CompactHeight(width)));
        return new Rectangle(screen.Left + (screen.Width - width) / 2, screen.Bottom - height - margin, width, height);
    }

    internal static int CompactHeight(int width) => (int)Math.Clamp(Math.Round(width * 0.47), 280, 520);

    internal static Rectangle Compact(Rectangle saved, Rectangle screen)
    {
        var width = Math.Clamp(saved.Width, 1, screen.Width);
        var height = Math.Min(CompactHeight(width), screen.Height);
        return Clamp(new Rectangle(saved.X, saved.Bottom - height, width, height), screen);
    }

    internal static Rectangle Clamp(Rectangle desired, Rectangle screen)
    {
        var width = Math.Clamp(desired.Width, 1, screen.Width);
        var height = Math.Clamp(desired.Height, 1, screen.Height);
        return new Rectangle(Math.Clamp(desired.X, screen.Left, screen.Right - width),
            Math.Clamp(desired.Y, screen.Top, screen.Bottom - height), width, height);
    }
}
