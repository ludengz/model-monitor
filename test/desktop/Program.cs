using System.Drawing;
using ModelMonitor;

var screens = new[] { new Rectangle(-1100, -600, 1100, 3840), new Rectangle(3840, 0, 720, 1280), new Rectangle(0, 0, 2560, 1440) };
foreach (var screen in screens)
{
    var initial = Placement.Default(screen);
    if (!screen.Contains(initial) || initial.Width < 600) throw new Exception("Default placement escapes the target screen");
    foreach (var candidate in new[] { new Rectangle(-9999, -9999, 2000, 5000), new Rectangle(9000, 9000, 640, 320), initial })
        if (!screen.Contains(Placement.Clamp(candidate, screen))) throw new Exception("Saved placement cannot survive topology changes");
}
var oldBounds = new Rectangle(3864, 2143, 634, 393);
var compact = Placement.Compact(oldBounds, new Rectangle(3840, 0, 682, 2560));
if (compact.Height != 298 || compact.Bottom != oldBounds.Bottom || compact.Left != oldBounds.Left)
    throw new Exception("Compact migration must preserve the saved bottom anchor");
// A size saved while the window was wrong (the WinForms default, from a display that
// was away at startup) must not outlive the next placement.
var damaged = new Rectangle(3864, 2258, 300, 280);
var healed = Placement.Compact(damaged, new Rectangle(3840, 0, 682, 2560));
if (healed.Size != new Size(634, 298) || healed.Bottom != damaged.Bottom || healed.Left != damaged.Left)
    throw new Exception("A damaged saved size must be replaced by the size for the display");
Console.WriteLine("Monitor placement tests passed (negative origins, portrait displays, topology changes, damaged sizes).");
