import AppKit

/// Draws the application icon: the brand mark of desktop/IconArt.cs (three usage
/// meters crossed by a pace tick, amber past it) on the rounded tile of a macOS
/// icon. macos/build.sh runs the app with --make-icon to write the .iconset that
/// becomes AppIcon.icns, so the icon is generated, never stored.
enum AppIcon {
    /// The pixel sizes an .iconset holds, with their file names.
    private static let files: [(pixels: Int, name: String)] = [
        (16, "icon_16x16"), (32, "icon_16x16@2x"), (32, "icon_32x32"), (64, "icon_32x32@2x"),
        (128, "icon_128x128"), (256, "icon_128x128@2x"), (256, "icon_256x256"), (512, "icon_256x256@2x"),
        (512, "icon_512x512"), (1024, "icon_512x512@2x"),
    ]

    static func writeIconset(to directory: String) -> Bool {
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in files {
                guard let data = Bitmap.png(pixelsWide: file.pixels, pixelsHigh: file.pixels, draw: { draw(size: CGFloat(file.pixels)) }) else { return false }
                try data.write(to: folder.appendingPathComponent("\(file.name).png"))
            }
            return true
        } catch {
            FileHandle.standardError.write(Data("icon not written: \(error.localizedDescription)\n".utf8))
            return false
        }
    }

    /// Draws into the current context, with the origin at the bottom left.
    static func draw(size: CGFloat) {
        // The tile of a macOS icon: 824 of 1024 points, with the system's corner radius.
        let tile = NSRect(x: 0, y: 0, width: size, height: size).insetBy(dx: size * 100 / 1024, dy: size * 100 / 1024)
        let radius = tile.width * 0.225
        let shape = NSBezierPath(roundedRect: tile, xRadius: radius, yRadius: radius)
        NSGradient(starting: Palette.color(0x243144), ending: Palette.color(0x0f151d))?.draw(in: shape, angle: -75)
        if size >= 64 {
            // Hairline rim, as on the monitor's glass panel.
            let line = max(1, size / 256)
            let rim = NSBezierPath(roundedRect: tile.insetBy(dx: line / 2, dy: line / 2), xRadius: radius - line / 2, yRadius: radius - line / 2)
            rim.lineWidth = line
            NSColor.white.withAlphaComponent(0.16).setStroke()
            rim.stroke()
        }

        let fills: [CGFloat] = [0.84, 0.38, 0.56]
        let pace: CGFloat = 0.64
        let side = tile.width
        let pad = (side * 0.17).rounded()
        let width = side - 2 * pad
        let rowHeight = max(1, (side * 0.135).rounded())
        let gap = max(1, (side * 0.09).rounded())
        let top = tile.maxY - ((side - (3 * rowHeight + 2 * gap)) / 2).rounded()
        let left = tile.minX + pad
        let paceX = left + (width * pace).rounded()
        let corner = rowHeight * 0.32
        let blue = Palette.color(0x36a7ff), amber = Palette.color(0xf5bd65)

        for (row, fill) in fills.enumerated() {
            let rect = NSRect(x: left, y: top - rowHeight - CGFloat(row) * (rowHeight + gap), width: width, height: rowHeight)
            let track = NSBezierPath(roundedRect: rect, xRadius: corner, yRadius: corner)
            NSColor.white.withAlphaComponent(0.22).setFill()
            track.fill()
            NSGraphicsContext.saveGraphicsState()
            track.addClip()
            let filled = (width * fill).rounded()
            blue.setFill()
            NSBezierPath(rect: NSRect(x: rect.minX, y: rect.minY, width: filled, height: rect.height)).fill()
            if size >= 32, rect.minX + filled > paceX {
                // Past the pace tick: usage burning faster than the window allows.
                amber.setFill()
                NSBezierPath(rect: NSRect(x: paceX, y: rect.minY, width: rect.minX + filled - paceX, height: rect.height)).fill()
            }
            if size >= 128 {
                // Notches for the ten cells the usage bars are drawn with.
                Palette.color(0x161e2a).setFill()
                let notch = max(1, size / 256)
                for cell in 1..<10 {
                    NSBezierPath(rect: NSRect(x: rect.minX + width * CGFloat(cell) / 10 - notch / 2, y: rect.minY, width: notch, height: rect.height)).fill()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        if size >= 32 {
            let overhang = max(1, (side * 0.06).rounded())
            let tickWidth = max(1, (side * 0.025).rounded())
            let tick = NSRect(x: paceX - tickWidth / 2, y: top - (3 * rowHeight + 2 * gap) - overhang, width: tickWidth, height: 3 * rowHeight + 2 * gap + 2 * overhang)
            Palette.color(0xf5f5f5).setFill()
            NSBezierPath(roundedRect: tick, xRadius: tickWidth / 2, yRadius: tickWidth / 2).fill()
        }
    }
}

enum Bitmap {
    /// Draws into a bitmap of the given pixel size, laid out in points (points times
    /// scale are pixels), and returns it as PNG.
    static func png(pixelsWide: Int, pixelsHigh: Int, scale: CGFloat = 1, appearance: NSAppearance? = nil, draw: () -> Void) -> Data? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        // The size in points has to be set first: a context made from the bitmap then
        // maps points to pixels by itself.
        rep.size = NSSize(width: CGFloat(pixelsWide) / scale, height: CGFloat(pixelsHigh) / scale)
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        if let appearance { appearance.performAsCurrentDrawingAppearance(draw) } else { draw() }
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}
