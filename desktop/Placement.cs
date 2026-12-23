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

    // Restores a saved placement: its left and bottom edges, at the size this display
    // calls for. The card cannot be resized by hand, so a saved size that differs is
    // left over from another display mode or an older layout, never a choice to keep.
    internal static Rectangle Compact(Rectangle saved, Rectangle screen)
    {
        var size = Default(screen).Size;
        return Clamp(new Rectangle(new Point(saved.X, saved.Bottom - size.Height), size), screen);
    }

    internal static Rectangle Clamp(Rectangle desired, Rectangle screen)
    {
        var width = Math.Clamp(desired.Width, 1, screen.Width);
        var height = Math.Clamp(desired.Height, 1, screen.Height);
        return new Rectangle(Math.Clamp(desired.X, screen.Left, screen.Right - width),
            Math.Clamp(desired.Y, screen.Top, screen.Bottom - height), width, height);
    }
}
