// Explicit usings: make-icon.ps1 compiles this file without the project's implicit usings.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;

namespace ModelMonitor;

// Draws the application icon and the live tray icon. desktop/make-icon.ps1 compiles
// this same file to write ModelMonitor.ico, so the static and live icons share one
// implementation. The palette follows monitor/monitor.css.
public static class IconArt
{
    public enum Tone { Calm, Warn, Critical, Stale }

    private static readonly Color TileTop = Color.FromArgb(0x24, 0x31, 0x44);
    private static readonly Color TileBottom = Color.FromArgb(0x0f, 0x15, 0x1d);
    private static readonly Color CriticalTop = Color.FromArgb(0x6b, 0x22, 0x22);
    private static readonly Color CriticalBottom = Color.FromArgb(0x33, 0x0f, 0x10);
    private static readonly Color Blue = Color.FromArgb(0x36, 0xa7, 0xff);
    private static readonly Color Amber = Color.FromArgb(0xf5, 0xbd, 0x65);
    private static readonly Color Red = Color.FromArgb(0xff, 0x6b, 0x5e);
    private static readonly Color Ink = Color.FromArgb(0xf5, 0xf5, 0xf5);
    private static readonly Color StaleInk = Color.FromArgb(0x95, 0xa1, 0xb0);
    private static readonly Color Track = Color.FromArgb(0x38, 0xff, 0xff, 0xff);

    public static readonly int[] IcoSizes = { 16, 20, 24, 32, 40, 48, 64, 256 };

    public static Color ToneColor(Tone tone) => tone switch
    {
        Tone.Warn => Amber,
        Tone.Critical => Red,
        Tone.Stale => StaleInk,
        _ => Blue,
    };

    // The brand mark: three usage meters at different levels crossed by a pace tick,
    // the share of the window that has elapsed. The top meter has run past the tick,
    // so the part beyond it is amber: usage burning faster than the window allows.
    // Large sizes notch the meters into the ten cells the Y70 monitor draws.
    public static Bitmap Brand(int size)
    {
        var bitmap = NewCanvas(size);
        using var g = Prepare(bitmap);
        DrawTile(g, size, false);
        var fills = new[] { 0.84f, 0.38f, 0.56f };
        const float pace = 0.64f;
        var pad = size <= 16 ? 3f : size <= 24 ? 4f : size <= 32 ? 6f : MathF.Round(size * 0.17f);
        var width = size - 2 * pad;
        var rowHeight = size <= 16 ? 2f : size <= 24 ? 3f : size <= 32 ? 4f : MathF.Round(size * 0.135f);
        var gap = size <= 20 ? 2f : size <= 32 ? 3f : MathF.Round(size * 0.09f);
        var top = MathF.Round((size - (3 * rowHeight + 2 * gap)) / 2);
        var paceX = pad + MathF.Round(width * pace);
        var radius = size <= 32 ? rowHeight * 0.3f : rowHeight * 0.32f;
        for (var row = 0; row < 3; row++)
        {
            var rect = new RectangleF(pad, top + row * (rowHeight + gap), width, rowHeight);
            using (var track = new SolidBrush(Track)) FillRounded(g, track, rect, radius);
            var fillWidth = MathF.Round(width * fills[row]);
            using (var blue = new SolidBrush(Blue)) FillRounded(g, blue, new RectangleF(rect.X, rect.Y, fillWidth, rect.Height), radius);
            if (size >= 24 && pad + fillWidth > paceX)
            {
                var state = g.Save();
                g.SetClip(new RectangleF(paceX, rect.Y, pad + fillWidth - paceX, rect.Height));
                using var amber = new SolidBrush(Amber);
                FillRounded(g, amber, new RectangleF(rect.X, rect.Y, fillWidth, rect.Height), radius);
                g.Restore(state);
            }
            if (size >= 64)
            {
                // Cell notches, cut through to the tile so they read on any fill.
                using var notch = new SolidBrush(Color.FromArgb(0x16, 0x1e, 0x2a));
                var notchWidth = MathF.Max(1f, size / 128f);
                for (var cell = 1; cell < 10; cell++)
                    g.FillRectangle(notch, rect.X + width * cell / 10f - notchWidth / 2, rect.Y, notchWidth, rect.Height);
            }
        }
        if (size >= 24)
        {
            var overhang = size <= 32 ? 2f : MathF.Round(size * 0.06f);
            var tickWidth = size <= 32 ? 1f : MathF.Max(2f, MathF.Round(size * 0.025f));
            var tick = new RectangleF(paceX - (size <= 32 ? 0f : tickWidth / 2), top - overhang, tickWidth, 3 * rowHeight + 2 * gap + 2 * overhang);
            using var ink = new SolidBrush(Ink);
            FillRounded(g, ink, tick, tickWidth / 2);
        }
        return bitmap;
    }

    // A tray icon showing a number over a level bar coloured by pace.
    public static Bitmap Value(int size, string text, float fraction, Tone tone)
    {
        var bitmap = NewCanvas(size);
        using var g = Prepare(bitmap);
        DrawTile(g, size, tone == Tone.Critical);
        var barHeight = size <= 16 ? 2f : size <= 24 ? 3f : Snap(size * 0.1f);
        var side = size <= 16 ? 2f : size <= 24 ? 3f : Snap(size * 0.14f);
        var bottom = size <= 16 ? 2f : size <= 24 ? 3f : Snap(size * 0.12f);
        var barTop = size - bottom - barHeight;
        Bar(g, new RectangleF(side, barTop, size - 2 * side, barHeight), Math.Clamp(fraction, 0f, 1f), ToneColor(tone), size);
        var textTop = size <= 16 ? 1f : size <= 24 ? 2f : Snap(size * 0.1f);
        var textBox = new RectangleF(size <= 16 ? 0.5f : 1.5f, textTop, size - (size <= 16 ? 1f : 3f), barTop - textTop - (size <= 16 ? 1f : 2f));
        DrawFittedText(g, text, textBox, tone == Tone.Stale ? StaleInk : Ink);
        return bitmap;
    }

    public static Icon ToIcon(Bitmap bitmap)
    {
        using var stream = new MemoryStream(Ico(new[] { bitmap }));
        return new Icon(stream, bitmap.Width, bitmap.Height);
    }

    public static void WriteIco(string path)
    {
        var images = IcoSizes.Select(Brand).ToArray();
        try { File.WriteAllBytes(path, Ico(images)); }
        finally { foreach (var image in images) image.Dispose(); }
    }

    // ICO container: PNG for 256 px, 32-bit DIB with an AND mask below that, which
    // every shell and LoadImage path accepts.
    public static byte[] Ico(IReadOnlyList<Bitmap> images)
    {
        var payloads = images.Select(image => image.Width >= 256 ? Png(image) : Dib(image)).ToArray();
        using var stream = new MemoryStream();
        using var writer = new BinaryWriter(stream);
        writer.Write((ushort)0); writer.Write((ushort)1); writer.Write((ushort)images.Count);
        var offset = 6 + 16 * images.Count;
        for (var i = 0; i < images.Count; i++)
        {
            writer.Write((byte)(images[i].Width >= 256 ? 0 : images[i].Width));
            writer.Write((byte)(images[i].Height >= 256 ? 0 : images[i].Height));
            writer.Write((byte)0); writer.Write((byte)0);
            writer.Write((ushort)1); writer.Write((ushort)32);
            writer.Write(payloads[i].Length); writer.Write(offset);
            offset += payloads[i].Length;
        }
        foreach (var payload in payloads) writer.Write(payload);
        return stream.ToArray();
    }

    private static byte[] Png(Bitmap image)
    {
        using var stream = new MemoryStream();
        image.Save(stream, ImageFormat.Png);
        return stream.ToArray();
    }

    private static byte[] Dib(Bitmap image)
    {
        int width = image.Width, height = image.Height, maskStride = (width + 31) / 32 * 4;
        var data = image.LockBits(new Rectangle(0, 0, width, height), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        var pixels = new byte[width * height * 4];
        try
        {
            for (var y = 0; y < height; y++)
                System.Runtime.InteropServices.Marshal.Copy(data.Scan0 + y * data.Stride, pixels, y * width * 4, width * 4);
        }
        finally { image.UnlockBits(data); }
        using var stream = new MemoryStream();
        using var writer = new BinaryWriter(stream);
        writer.Write(40); writer.Write(width); writer.Write(height * 2);
        writer.Write((ushort)1); writer.Write((ushort)32);
        writer.Write(0); writer.Write(width * height * 4 + maskStride * height);
        writer.Write(0); writer.Write(0); writer.Write(0); writer.Write(0);
        for (var y = height - 1; y >= 0; y--) writer.Write(pixels, y * width * 4, width * 4);
        for (var y = height - 1; y >= 0; y--)
        {
            var row = new byte[maskStride];
            for (var x = 0; x < width; x++)
                if (pixels[(y * width + x) * 4 + 3] == 0) row[x / 8] |= (byte)(0x80 >> (x % 8));
            writer.Write(row);
        }
        return stream.ToArray();
    }

    private static Bitmap NewCanvas(int size)
    {
        var bitmap = new Bitmap(size, size, PixelFormat.Format32bppArgb);
        bitmap.SetResolution(96, 96);
        return bitmap;
    }

    private static Graphics Prepare(Bitmap bitmap)
    {
        var g = Graphics.FromImage(bitmap);
        g.Clear(Color.Transparent);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.PixelOffsetMode = PixelOffsetMode.HighQuality;
        g.CompositingQuality = CompositingQuality.HighQuality;
        g.InterpolationMode = InterpolationMode.HighQualityBicubic;
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        return g;
    }

    private static void DrawTile(Graphics g, int size, bool critical)
    {
        var rect = new RectangleF(0, 0, size, size);
        var radius = size <= 16 ? 3.5f : size <= 32 ? size * 0.2f : size * 0.22f;
        using var path = Rounded(rect, radius);
        // The gradient rectangle overhangs the tile so its tiling seam never shows.
        using var fill = new LinearGradientBrush(RectangleF.Inflate(rect, 1, 1), critical ? CriticalTop : TileTop, critical ? CriticalBottom : TileBottom, 75f);
        g.FillPath(fill, path);
        if (size < 24) return;
        // Hairline rim and a top highlight, as on the monitor's glass panel.
        var inset = size >= 64 ? size / 128f : 0.5f;
        using var rimPath = Rounded(new RectangleF(inset, inset, size - 2 * inset, size - 2 * inset), radius - inset);
        using var rim = new Pen(Color.FromArgb(size >= 64 ? 46 : 38, 255, 255, 255), Math.Max(1f, size / 128f));
        g.DrawPath(rim, rimPath);
    }

    private static void Bar(Graphics g, RectangleF rect, float fraction, Color color, int size)
    {
        var radius = rect.Height * (size <= 24 ? 0.2f : 0.35f);
        using (var track = new SolidBrush(Track)) FillRounded(g, track, rect, radius);
        if (fraction <= 0) return;
        // At least one pixel shows so a small non-zero value is not mistaken for zero.
        var width = Math.Max(size <= 32 ? 1f : 2f, size <= 32 ? MathF.Round(rect.Width * fraction) : rect.Width * fraction);
        using var fill = new SolidBrush(color);
        FillRounded(g, fill, new RectangleF(rect.X, rect.Y, width, rect.Height), radius);
    }

    private static void DrawFittedText(Graphics g, string text, RectangleF box, Color color)
    {
        using var family = PickFamily(text.Length >= 3);
        using var path = new GraphicsPath();
        path.AddString(text, family, (int)FontStyle.Regular, 100f, PointF.Empty, StringFormat.GenericTypographic);
        var bounds = path.GetBounds();
        if (bounds.Width <= 0 || bounds.Height <= 0) return;
        // Scale by digit metrics, not by this text's own bounds, so a dash or a "1"
        // keeps the size of the digits around it instead of stretching to fill.
        using var reference = new GraphicsPath();
        reference.AddString(new string('0', Math.Max(2, text.Length)), family, (int)FontStyle.Regular, 100f, PointF.Empty, StringFormat.GenericTypographic);
        var digits = reference.GetBounds();
        var scale = Math.Min(box.Width / digits.Width, box.Height / digits.Height);
        // Whole-pixel digit height keeps stems and baselines crisp at tray sizes.
        var digitHeight = MathF.Floor(digits.Height * scale);
        scale = digitHeight / digits.Height;
        var left = MathF.Round(box.X + (box.Width - bounds.Width * scale) / 2);
        var top = MathF.Round(box.Y + (box.Height - digitHeight) / 2);
        using var matrix = new Matrix();
        matrix.Translate(left, top);
        matrix.Scale(scale, scale);
        matrix.Translate(-bounds.X, -digits.Y);
        path.Transform(matrix);
        using var brush = new SolidBrush(color);
        g.FillPath(brush, path);
    }

    private static FontFamily PickFamily(bool condensed)
    {
        foreach (var name in condensed
            ? new[] { "Bahnschrift SemiBold Condensed", "Bahnschrift SemiBold SemiConden", "Bahnschrift Condensed", "Segoe UI Semibold" }
            : new[] { "Bahnschrift SemiBold", "Bahnschrift", "Segoe UI Semibold" })
        {
            try { return new FontFamily(name); } catch (ArgumentException) { }
        }
        return new FontFamily(GenericFontFamilies.SansSerif);
    }

    private static float Snap(float value) => MathF.Round(value);

    private static void FillRounded(Graphics g, Brush brush, RectangleF rect, float radius)
    {
        if (radius < 0.35f) { g.FillRectangle(brush, rect); return; }
        using var path = Rounded(rect, radius);
        g.FillPath(brush, path);
    }

    private static GraphicsPath Rounded(RectangleF rect, float radius)
    {
        var path = new GraphicsPath();
        var d = Math.Min(radius * 2, Math.Min(rect.Width, rect.Height));
        if (d <= 0.01f) { path.AddRectangle(rect); return path; }
        path.AddArc(rect.X, rect.Y, d, d, 180, 90);
        path.AddArc(rect.Right - d, rect.Y, d, d, 270, 90);
        path.AddArc(rect.Right - d, rect.Bottom - d, d, d, 0, 90);
        path.AddArc(rect.X, rect.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }
}
