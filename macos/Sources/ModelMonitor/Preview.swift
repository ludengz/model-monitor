import AppKit
import ModelMonitorCore

/// Writes pictures of the status item and the menu rows without showing anything
/// on screen: `ModelMonitor --render <folder> [--snapshot <usage.json> ...]`. The
/// drawing code is the app's own, so this is how the design is checked and how
/// the README pictures are made. The menu's standard items are the system's and
/// are not drawn here.
enum Preview {
    private static let appearances: [(name: String, appearance: NSAppearance.Name, bar: UInt32, menu: UInt32)] = [
        ("light", .aqua, 0xe4e6ea, 0xf4f4f6),
        ("dark", .darkAqua, 0x23262b, 0x2b2d32),
    ]

    private static let styles: [(MenuBarView.Style, suffix: String)] = [(.compact, ""), (.full, "-full")]

    static func render(to directory: String, snapshots: [String]) -> Bool {
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return false }
        var ok = true
        for look in appearances {
            guard let appearance = NSAppearance(named: look.appearance) else { continue }
            for (style, suffix) in styles {
                ok = write(gallery(style, appearance: appearance, background: look.bar), to: folder.appendingPathComponent("status\(suffix)-\(look.name).png")) && ok
            }
        }
        for (style, suffix) in styles { ok = write(water(style), to: folder.appendingPathComponent("water\(suffix).png")) && ok }
        ok = write(island(), to: folder.appendingPathComponent("island.png")) && ok
        guard !snapshots.isEmpty else { return ok }
        guard let resources = Resources.locate(),
              let model = try? String(contentsOf: resources.model, encoding: .utf8),
              let menu = try? String(contentsOf: resources.menu, encoding: .utf8) else {
            FileHandle.standardError.write(Data("usage model not found\n".utf8))
            return false
        }
        for path in snapshots {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { ok = false; continue }
            let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            // Drawn as of the moment the snapshot was taken, so a saved one stays fresh.
            let now = takenAt(text) ?? Date()
            // As the menu bar would choose, with the first limit pinned, with the first
            // three side by side in both styles, and with two of them counting what is used.
            for (suffix, remaining, pins, style) in [("", true, 0, .compact), ("-one", true, 1, .compact), ("-three", true, 3, .compact), ("-three-full", true, 3, .full), ("-used", false, 2, .compact)] as [(String, Bool, Int, MenuBarView.Style)] {
                let store = MemoryStore()
                guard let engine = try? UsageEngine(modelSource: model, menuSource: menu, store: store) else { return false }
                engine.setRemaining(remaining)
                engine.setStyle(style)
                guard var view = engine.view(snapshot: text, connected: true, now: now) else { ok = false; continue }
                for id in view.groups.flatMap(\.items).prefix(pins).map(\.id) { engine.togglePin(id) }
                if pins > 0 { view = engine.view(snapshot: text, connected: true, now: now) ?? view }
                for look in appearances {
                    guard let appearance = NSAppearance(named: look.appearance) else { continue }
                    let file = folder.appendingPathComponent("\(name)\(suffix)-\(look.name).png")
                    ok = write(panel(view, appearance: appearance, bar: look.bar, menu: look.menu), to: file) && ok
                }
            }
        }
        return ok
    }

    /// The snapshot's own fetchedAt.
    private static func takenAt(_ snapshot: String) -> Date? {
        guard let root = try? JSONSerialization.jsonObject(with: Data(snapshot.utf8)) as? [String: Any],
              let text = root["fetchedAt"] as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    private static func write(_ data: Data?, to url: URL) -> Bool {
        guard let data, (try? data.write(to: url)) != nil else { return false }
        return true
    }

    /// The status item in each of its states, on a strip the colour of a menu bar.
    private static func gallery(_ style: MenuBarView.Style, appearance: NSAppearance, background: UInt32) -> Data? {
        func number(_ text: String, _ fraction: CGFloat, _ pace: CGFloat?, _ tone: MenuBarView.Tone, stale: Bool = false) -> StatusGlyph.Content {
            .init([.init(text: text, fraction: fraction, pace: pace, tone: tone, stale: stale)])
        }
        func pin(_ letter: String, _ level: CGFloat, _ pace: CGFloat?, _ tone: MenuBarView.Tone, stale: Bool = false, remaining: Bool = true) -> StatusGlyph.Meter {
            .init(caption: caption(letter, style), text: "", fraction: level, pace: pace, tone: tone, stale: stale, remaining: remaining)
        }
        func pinned(_ meters: StatusGlyph.Meter...) -> StatusGlyph.Content { .init(meters, style: style) }
        let states: [StatusGlyph.Content] = [
            .init([]),
            number("7", 0.07, 0.3, .calm),
            number("40", 0.40, 0.71, .calm),
            number("53", 0.53, nil, .calm),
            number("66", 0.66, 0.55, .warn),
            number("91", 0.91, 0.6, .critical),
            number("100", 1, 0.9, .critical),
            number("30", 0.30, 0.2, .calm, stale: true),
            // Pinned limits: one ahead of its pace and one within it, both within it, both on
            // it (the pace shows in none of them), one nearly used up, three, out of date, and
            // one alone that is too young for a pace.
            pinned(pin("C", 0.26, 0.40, .warn), pin("F", 0.70, 0.58, .calm)),
            pinned(pin("C", 0.59, 0.40, .calm), pin("F", 0.70, 0.58, .calm)),
            pinned(pin("C", 0.41, 0.40, .calm), pin("F", 0.57, 0.58, .calm)),
            pinned(pin("5", 0.07, 0.38, .critical), pin("7", 0.60, 0.45, .calm)),
            pinned(pin("C", 0.26, 0.40, .warn), pin("F", 0.70, 0.58, .calm), pin("X", 0.48, 0.50, .warn)),
            pinned(pin("C", 0.26, 0.40, .warn, stale: true), pin("F", 0.70, 0.58, .calm, stale: true)),
            pinned(pin("C", 0.98, nil, .calm)),
            // Two limits of one provider beside another's.
            pinned(pin("C", 0.62, 0.45, .calm), pin("X5", 0.88, 0.5, .calm), pin("X7", 0.70, 0.58, .calm)),
            // The same limits counted as what is used.
            pinned(pin("C", 0.74, 0.60, .warn, remaining: false), pin("F", 0.30, 0.42, .calm, remaining: false)),
            pinned(pin("5", 0.93, 0.62, .critical, remaining: false), pin("7", 0.40, 0.55, .calm, remaining: false)),
        ]
        // The first pair once more, with the system set to increase contrast.
        let images = states.map { StatusGlyph.image(for: $0, appearance: appearance) } + [StatusGlyph.image(for: states[8], appearance: appearance, contrast: true)]
        let spacing: CGFloat = 16
        let width = images.reduce(spacing) { $0 + $1.size.width + spacing }
        let height: CGFloat = 24
        let scale: CGFloat = 6
        return Bitmap.png(pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale), scale: scale, appearance: appearance) {
            Palette.color(background).setFill()
            NSRect(x: 0, y: 0, width: width, height: height).fill()
            var x = spacing
            for image in images {
                drawStatus(image, at: NSPoint(x: x, y: (height - image.size.height) / 2), appearance: appearance, scale: scale)
                x += image.size.width + spacing
            }
        }
    }

    /// What stands in a pinned limit of the style, by its letter.
    private static func caption(_ letter: String, _ style: MenuBarView.Style) -> String {
        let names = ["C": "Claude", "F": "Fable", "X": "Codex", "5": "5H", "7": "7D", "X5": "Codex 5H", "X7": "Codex 7D"]
        return style == .full ? names[letter] ?? letter : letter
    }

    /// The water in two pinned limits on its way to a new level, a column for each change: the first
    /// reading, more used, a reset, and the other way of counting. Time runs down the column.
    private static func water(_ style: MenuBarView.Style) -> Data? {
        guard let appearance = NSAppearance(named: .darkAqua) else { return nil }
        func content(_ claude: CGFloat, _ fable: CGFloat, remaining: Bool = true) -> StatusGlyph.Content {
            let pace: CGFloat = remaining ? 0.40 : 0.60
            return .init([
                .init(caption: caption("C", style), text: "", fraction: claude, pace: pace, tone: .calm, remaining: remaining),
                .init(caption: caption("F", style), text: "", fraction: fable, pace: pace, tone: .calm, remaining: remaining),
            ], style: style)
        }
        let columns: [([String: CGFloat], StatusGlyph.Content)] = [
            ([:], content(0.26, 0.70)), (["C": 0.50, "F": 0.70], content(0.26, 0.70)),
            (["C": 0.08, "F": 0.30], content(1, 1)), (["C": 0.26, "F": 0.70], content(0.74, 0.30, remaining: false)),
        ]
        let moments: [TimeInterval] = [0, 0.07, 0.15, 0.25, 0.4, 0.6, 0.9, 1.2, PinFlow.duration]
        let cell = NSSize(width: style == .full ? 126 : 52, height: 30), scale: CGFloat = style == .full ? 6 : 8
        let size = NSSize(width: cell.width * CGFloat(columns.count), height: cell.height * CGFloat(moments.count))
        return Bitmap.png(pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), scale: scale, appearance: appearance) {
            Palette.color(0x8e5324).setFill()
            NSRect(origin: .zero, size: size).fill()
            for (column, (levels, content)) in columns.enumerated() {
                for (row, moment) in moments.enumerated() {
                    let image = StatusGlyph.image(for: content, appearance: appearance, water: PinFlow(from: Dictionary(uniqueKeysWithValues: levels.map { (caption($0, style), $1) }), to: content)?.water(at: moment))
                    drawStatus(image, at: NSPoint(x: CGFloat(column) * cell.width + 10, y: size.height - CGFloat(row + 1) * cell.height + 4), appearance: appearance, scale: scale)
                }
            }
        }
    }

    /// The refill on the Dynamic Island, a column for each: a limit that has reset, and one
    /// that is tried out with less than a full pill. The moments run down the column.
    private static func island() -> Data? {
        let shape = IslandShape(gap: 59)
        let columns: [(RefillTimeline, String)] = [(.init(level: 1, announces: true), "Claude"), (.init(level: 0.6, announces: false), "Fable")]
        let moments: [(RefillTimeline) -> TimeInterval] = [
            { _ in 0 }, { _ in 0.12 }, { _ in RefillTimeline.opening }, { _ in 1.5 }, { _ in 2.5 }, { $0.filled - 1 }, { $0.filled - 0.05 },
            { $0.filled + 0.25 }, { $0.filled + 0.45 }, { $0.filled + 0.8 }, { $0.closes - 0.5 }, { $0.closes + 0.1 }, { $0.closes + 0.2 },
        ]
        let cell = NSSize(width: 200, height: 45), scale: CGFloat = 4
        let size = NSSize(width: cell.width * CGFloat(columns.count), height: cell.height * CGFloat(moments.count))
        return Bitmap.png(pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), scale: scale) {
            Palette.color(0x62539a).setFill()
            NSRect(origin: .zero, size: size).fill()
            for (column, (timeline, name)) in columns.enumerated() {
                let drawing = IslandRefill(name: name, timeline: timeline, shape: shape, word: "已重置")
                for (row, moment) in moments.enumerated() {
                    NSGraphicsContext.saveGraphicsState()
                    let move = NSAffineTransform()
                    move.translateX(by: CGFloat(column) * cell.width + (cell.width - drawing.size.width) / 2, yBy: size.height - CGFloat(row + 1) * cell.height + 5.5)
                    move.concat()
                    drawing.draw(at: moment(timeline))
                    NSGraphicsContext.restoreGraphicsState()
                }
            }
        }
    }

    /// A template image has no colour of its own; the menu bar gives it one.
    private static func drawStatus(_ image: NSImage, at point: NSPoint, appearance: NSAppearance, scale: CGFloat) {
        let rect = NSRect(origin: point, size: image.size)
        guard image.isTemplate else {
            image.draw(in: rect)
            return
        }
        let ink = Palette.resolve(.labelColor, for: appearance)
        let pixels = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        guard let data = Bitmap.png(pixelsWide: Int(pixels.width), pixelsHigh: Int(pixels.height), scale: scale, draw: {
            let bounds = NSRect(origin: .zero, size: image.size)
            image.draw(in: bounds)
            ink.setFill()
            bounds.fill(using: .sourceAtop)
        }), let tinted = NSImage(data: data) else { return }
        tinted.draw(in: rect)
    }

    /// A strip of menu bar with the status item, over the rows of its menu.
    private static func panel(_ view: MenuBarView, appearance: NSAppearance, bar: UInt32, menu: UInt32) -> Data? {
        let contents = LimitRowView.Content.rows(of: view)
        let barHeight: CGFloat = 24, padding: CGFloat = 6
        let width = LimitRowView.width
        let height = barHeight + padding * 2 + CGFloat(contents.count) * LimitRowView.height
        let container = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        container.appearance = appearance
        container.fill = Palette.color(menu)
        for (index, content) in contents.enumerated() {
            let row = LimitRowView(content: content)
            row.previewHighlighted = index == 1
            row.setFrameOrigin(NSPoint(x: 0, y: barHeight + padding + CGFloat(index) * LimitRowView.height))
            container.addSubview(row)
        }
        let scale: CGFloat = 3
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = container.bounds.size
        container.cacheDisplay(in: container.bounds, to: rep)
        // The strip of menu bar is drawn over the top of the finished rows.
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        // This context already maps points to pixels: the bitmap was given its size in points.
        appearance.performAsCurrentDrawingAppearance {
            Palette.color(bar).setFill()
            NSRect(x: 0, y: height - barHeight, width: width, height: barHeight).fill()
            let image = StatusGlyph.image(for: StatusGlyph.Content(view.status), appearance: appearance)
            drawStatus(image, at: NSPoint(x: width - image.size.width - 16, y: height - barHeight + (barHeight - image.size.height) / 2), appearance: appearance, scale: scale)
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    private final class FlippedView: NSView {
        var fill = NSColor.clear
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            fill.setFill()
            bounds.fill()
        }
    }
}
