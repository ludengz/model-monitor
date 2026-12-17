import AppKit
import ModelMonitorCore

/// The palette of monitor/tray.css, in its light and dark variants.
enum Palette {
    static let blue = dynamic(light: 0x0a7fe0, dark: 0x36a7ff)
    static let amber = dynamic(light: 0xc27c0e, dark: 0xf5bd65)
    static let red = dynamic(light: 0xd63b2f, dark: 0xff6b5e)
    /// The fill of a pinned limit that is ahead of its pace, and the name printed on it.
    /// It is a block of colour as solid as the system's own, and needs a stronger amber
    /// than a thin bar does.
    static let pillAmber = dynamic(light: 0xc27c0e, dark: 0xff9f0a)
    static let pillAmberName = dynamic(light: 0xffffff, dark: 0x1d1d1f)
    /// The ground of a pinned limit that is nearly used up, under a white name.
    static let pillRed = dynamic(light: 0xd63b2f, dark: 0xd92d20)

    static func color(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }

    static func isDark(_ appearance: NSAppearance) -> Bool {
        let match = appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark])
        return match == .darkAqua || match == .vibrantDark
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { isDark($0) ? color(dark) : color(light) }
    }

    /// A dynamic colour as it looks under the given appearance.
    static func resolve(_ color: NSColor, for appearance: NSAppearance) -> NSColor {
        var resolved = color
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB) ?? color
        }
        return resolved
    }
}

/// Draws the status item. The limit the menu bar chose by itself is a number over a
/// hairline level bar with its pace mark, the menu bar counterpart of the Windows tray
/// tile (desktop/IconArt.cs), as wide as an ordinary menu bar icon. Pinned limits, up
/// to three, have no number: each is a pill with its name in it, filled like a vessel with
/// what is left (or used, when that is chosen), side by side in the order the menu lists
/// them. While usage is within its pace the image is a template, tinted by the menu bar
/// like every system item; colour appears only for a limit that is ahead of its pace
/// (amber) or nearly used up (red).
enum StatusGlyph {
    /// The number over its bar, and the brand mark: as tall as an ordinary icon.
    static let height: CGFloat = 18
    /// Pinned limits take the height the menu bar gives an item
    /// (NSStatusBar.system.thickness), with the pill in the middle.
    static let pillImageHeight: CGFloat = 22

    /// One limit as it is drawn.
    struct Meter: Equatable {
        /// The name in the pill of a pinned limit ("Claude", "7D"). Empty for the limit
        /// the menu bar chose by itself.
        var caption: String
        /// The number, which is drawn for a meter without a caption.
        var text: String
        var fraction: CGFloat
        /// Where the pace mark stands under a number. A pill has no mark, so it has no
        /// pace here: kept, it would be a new picture each time it moved unseen.
        var pace: CGFloat?
        /// Ahead of its pace by as much as a pill says in colour.
        var isAhead: Bool
        var tone: MenuBarView.Tone
        /// Out of date: the picture is faded.
        var stale: Bool
        /// The level is what is left. False: what is used.
        var remaining: Bool

        init(_ meter: MenuBarView.Meter) {
            self.init(
                caption: meter.caption, text: meter.text, fraction: CGFloat(meter.fraction), pace: meter.pace.map { CGFloat($0) },
                tone: meter.tone, stale: meter.stale, remaining: meter.remaining
            )
        }

        init(caption: String = "", text: String, fraction: CGFloat, pace: CGFloat?, tone: MenuBarView.Tone, stale: Bool = false, remaining: Bool = true) {
            self.caption = caption
            self.text = text
            self.fraction = fraction
            // The pace mark moves with the clock (ten seconds of a week is a
            // sixty-thousandth of the bar) but is drawn to the nearest half point. Kept
            // as it is drawn, a reading whose mark has not moved compares as the same
            // picture, and the item is not drawn again on every poll.
            self.pace = caption.isEmpty ? pace.map { ($0 * StatusGlyph.paceSteps).rounded() / StatusGlyph.paceSteps } : nil
            isAhead = pace.map { (remaining ? $0 - fraction : fraction - $0) >= StatusGlyph.paceTolerance } ?? false
            self.tone = tone
            self.stale = stale
            self.remaining = remaining
        }

        fileprivate var carriesColour: Bool { tone == .critical || isAhead }
    }

    /// The picture: its meters from left to right. None is the brand mark.
    struct Content: Equatable {
        var meters: [Meter]

        init(_ status: MenuBarView.Status) {
            self.init(status.meters.map { Meter($0) })
        }

        init(_ meters: [Meter]) {
            self.meters = meters
        }

        /// Whether the meters are drawn as named pills: several always are, and so is
        /// one that has a caption. One without is the number over its bar.
        var isCaptioned: Bool {
            meters.count > 1 || meters.first?.caption.isEmpty == false
        }
    }

    /// The colours of a number over its bar: neutral is the menu bar's own ink, accent
    /// the colour of its state, which is the same ink while the limit is within its pace.
    private struct Ink {
        var text: NSColor
        var track: NSColor
        var accent: NSColor
        var neutral: NSColor
    }

    // The number over its bar, from the bottom of an 18 pt image: the tick overhangs
    // the bar by a point on each side, and the digits sit on a baseline above it.
    private static let barY: CGFloat = 2
    private static let barHeight: CGFloat = 3
    private static let baseline: CGFloat = 7.5
    private static let minimumWidth: CGFloat = 17
    /// Places the pace mark can take: every half point of the usual, narrowest meter.
    private static let paceSteps = minimumWidth * 2
    private static let fontSize: CGFloat = 12

    // Pinned limits. A small name over a thin level made two rows in 22 pt, neither with
    // any weight beside the items around it. So a pinned limit is one shape, drawn as the
    // system draws its battery: a solid block that is as full as its level, with the name
    // cut out of it, 2 pt clear of the image above and below. The Dynamic Island
    // (IslandRefill) draws the same pill, and takes its measures from here.
    private static let pillY: CGFloat = 2
    static let pillHeight: CGFloat = 18
    /// A rounded rectangle, not a capsule.
    static let pillRadius: CGFloat = 6
    static let outlineWidth: CGFloat = 1
    static let outlineStrength: CGFloat = 0.5
    /// Between two pills.
    private static let pillGap: CGFloat = 6
    /// What a pill adds to its name, half at each end, and the least it may be, which is
    /// what "5H" and "7D" take.
    private static let pillPadding: CGFloat = 10
    private static let minimumPillWidth: CGFloat = 32
    /// The least that is drawn of a level above nothing, so that a little is not mistaken
    /// for it.
    private static let minimumFill: CGFloat = 2
    /// How far ahead of an even pace a limit may be, as a share of the window, before its
    /// pill turns amber. A week makes up for this much in seven hours.
    private static let paceTolerance: CGFloat = 0.04
    private static let nameFont = NSFont.systemFont(ofSize: 12, weight: .bold)
    /// The system font is spaced wider the smaller it is set. The design set the name at
    /// 24 px for a Retina display, with the spacing of that size, and its 50 pt pill is
    /// "Claude" as wide as that. This is the difference between the two sizes.
    private static let nameKern: CGFloat = -0.42
    /// Puts capitals 8.5 pt tall in the middle of the pill.
    private static let nameBaseline: CGFloat = 7

    /// water: the pills while their levels are moving (PillFlow), one for each meter. nil:
    /// at rest, as they are for all but a second after a reading that changed one.
    static func image(for content: Content, appearance: NSAppearance, water: [PillFlow.Water?]? = nil) -> NSImage {
        guard let first = content.meters.first else { return brand() }
        return content.isCaptioned ? pills(content.meters, appearance: appearance, water: water) : number(first, appearance: appearance)
    }

    // Both kinds of image are templates, drawn in black and tinted by the menu bar, until
    // a limit carries a colour. A coloured image is not tinted, so there the monochrome
    // parts take the ink of the menu bar's current appearance.

    private static func number(_ meter: Meter, appearance: NSAppearance) -> NSImage {
        // Out of date, it is drawn in plain ink whatever its state was.
        let tone = meter.stale ? .calm : meter.tone
        let coloured = carriesColour(tone)
        let base = coloured ? Palette.resolve(.labelColor, for: appearance) : .black
        let gauge = Gauge(meter, ink: ink(for: tone, base: base, appearance: appearance))
        let image = NSImage(size: NSSize(width: gauge.width, height: height), flipped: false) { _ in
            draw(faded: meter.stale) { gauge.draw(at: 0) }
            return true
        }
        image.isTemplate = !coloured
        return image
    }

    private static func pills(_ meters: [Meter], appearance: NSAppearance, water: [PillFlow.Water?]?) -> NSImage {
        let width = pillWidth(of: meters)
        let coloured = meters.contains(where: \.carriesColour)
        let ink = Palette.color(coloured && Palette.isDark(appearance) ? 0xffffff : 0x000000)
        let pills = meters.map { Pill($0, width: width, ink: ink, appearance: appearance) }
        let size = NSSize(width: CGFloat(pills.count) * (width + pillGap) - pillGap, height: pillImageHeight)
        let image = NSImage(size: size, flipped: false) { _ in
            for (index, pill) in pills.enumerated() {
                let moving = water.flatMap { index < $0.count ? $0[index] : nil }
                draw(faded: pill.isStale) { pill.draw(at: CGFloat(index) * (width + pillGap), water: moving) }
            }
            return true
        }
        image.isTemplate = !coloured
        return image
    }

    /// How full each pill is drawn, as a share of its width: to the whole point.
    static func levels(of content: Content) -> [CGFloat] {
        let width = pillWidth(of: content.meters)
        return content.meters.map { filled($0, of: width) / width }
    }

    private static func filled(_ meter: Meter, of width: CGFloat) -> CGFloat {
        meter.fraction > 0 ? max(minimumFill, (min(1, meter.fraction) * width).rounded()) : 0
    }

    /// A name as it is set in a pill.
    static func name(_ text: String, in color: NSColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: nameFont, .kern: nameKern, .foregroundColor: color])
    }

    /// How wide a pill is for a name of this width.
    static func pillWidth(for nameWidth: CGFloat) -> CGFloat {
        max(minimumPillWidth, (nameWidth + pillPadding).rounded())
    }

    /// Two levels are compared by eye, so every pill is as wide as the longest name needs.
    private static func pillWidth(of meters: [Meter]) -> CGFloat {
        pillWidth(for: meters.map { name($0.caption, in: .black).size().width }.max() ?? 0)
    }

    /// The baseline of the name above the lower edge of its pill.
    static var nameRise: CGFloat { nameBaseline - pillY }

    private static func carriesColour(_ tone: MenuBarView.Tone) -> Bool {
        tone == .warn || tone == .critical
    }

    private static func ink(for tone: MenuBarView.Tone, base: NSColor, appearance: NSAppearance) -> Ink {
        switch tone {
        case .warn, .critical:
            let accent = Palette.resolve(tone == .critical ? Palette.red : Palette.amber, for: appearance)
            return Ink(text: tone == .critical ? accent : base, track: base.withAlphaComponent(0.3), accent: accent, neutral: base)
        case .calm, .none:
            return Ink(text: base, track: base.withAlphaComponent(0.3), accent: base, neutral: base)
        }
    }

    /// A stale reading is the same drawing, faded as one piece. Drawn part by part in
    /// a fainter ink, the fill lay over its track and came out darker than the rest.
    private static let staleStrength: CGFloat = 0.45

    private static func draw(faded: Bool, _ drawing: () -> Void) {
        guard faded else { return drawing() }
        layer(alpha: staleStrength) { _ in drawing() }
    }

    /// Draws by itself first, and then as one piece over what is there.
    private static func layer(alpha: CGFloat, _ drawing: (CGContext) -> Void) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.setAlpha(alpha)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        drawing(context)
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// The mark shown before any reading: three usage meters crossed by a pace tick.
    static func brand() -> NSImage {
        let size = NSSize(width: 16, height: height)
        let image = NSImage(size: size, flipped: false) { _ in
            let fills: [CGFloat] = [0.56, 0.38, 0.84]
            let rowHeight: CGFloat = 2.5, gap: CGFloat = 2
            let bottom = (size.height - (3 * rowHeight + 2 * gap)) / 2
            let paceX = (size.width * 0.64).rounded()
            for (row, fill) in fills.enumerated() {
                let rect = NSRect(x: 0, y: bottom + CGFloat(row) * (rowHeight + gap), width: size.width, height: rowHeight)
                level(in: rect, fraction: fill, paceX: paceX, track: NSColor.black.withAlphaComponent(0.3), fill: .black)
            }
            NSColor.black.setFill()
            NSBezierPath(roundedRect: NSRect(x: paceX - 0.5, y: bottom - 1.5, width: 1, height: 3 * rowHeight + 2 * gap + 3), xRadius: 0.5, yRadius: 0.5).fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    /// The meter without a caption, measured and inked: its number over the level bar.
    private struct Gauge {
        let meter: Meter
        let ink: Ink
        let font: NSFont
        let digits: NSAttributedString
        let textWidth: CGFloat
        let width: CGFloat

        init(_ meter: Meter, ink: Ink) {
            self.meter = meter
            self.ink = ink
            font = StatusGlyph.digitFont(for: meter.text, size: StatusGlyph.fontSize)
            digits = NSAttributedString(string: meter.text, attributes: [.font: font, .foregroundColor: ink.text])
            textWidth = digits.size().width
            width = max(StatusGlyph.minimumWidth, ceil(textWidth))
        }

        func draw(at x: CGFloat) {
            digits.draw(at: StatusGlyph.origin(of: font, centred: textWidth, in: width, at: x, baseline: StatusGlyph.baseline))
            StatusGlyph.bar(in: NSRect(x: x, y: StatusGlyph.barY, width: width, height: StatusGlyph.barHeight), meter: meter, ink: ink)
        }
    }

    /// A pinned limit, measured and inked: a pill filled from the left to its level, with
    /// the name across it. It is drawn in two parts that meet on a whole point, the fill and
    /// the rest, each with its share of the name.
    private struct Pill {
        /// What one part is made of.
        private struct Paint {
            /// nil: clear, inside an outline.
            var fill: NSColor?
            /// The name on this part. nil: cut out of the fill, so that the menu bar shows
            /// through.
            var name: NSAttributedString?
        }

        let isStale: Bool
        private let filled: CGFloat
        private let width: CGFloat
        private let ink: NSColor
        private let name: NSAttributedString
        private let nameWidth: CGFloat
        private let full: Paint
        private let rest: Paint

        init(_ meter: Meter, width: CGFloat, ink: NSColor, appearance: NSAppearance) {
            func name(in color: NSColor) -> NSAttributedString { StatusGlyph.name(meter.caption, in: color) }
            isStale = meter.stale
            filled = StatusGlyph.filled(meter, of: width)
            self.width = width
            self.ink = ink
            self.name = name(in: ink)
            nameWidth = self.name.size().width
            let empty = Paint(name: name(in: ink))
            if meter.tone == .critical {
                // Red is the part that is used, whichever way the level counts. A tenth of
                // a pill seldom reaches its name; where it does, red on white.
                let red = Palette.resolve(Palette.pillRed, for: appearance), white = Palette.color(0xffffff)
                let used = Paint(fill: red, name: name(in: white)), left = Paint(fill: white, name: name(in: red))
                full = meter.remaining ? left : used
                rest = meter.remaining ? used : empty
            } else {
                full = meter.isAhead
                    ? Paint(fill: Palette.resolve(Palette.pillAmber, for: appearance), name: name(in: Palette.resolve(Palette.pillAmberName, for: appearance)))
                    : Paint(fill: ink)
                rest = empty
            }
        }

        /// water: where the level is while it moves. nil: at rest.
        func draw(at x: CGFloat, water moving: PillFlow.Water?) {
            let pill = NSRect(x: x, y: StatusGlyph.pillY, width: width, height: StatusGlyph.pillHeight)
            let shape = NSBezierPath(roundedRect: pill, xRadius: StatusGlyph.pillRadius, yRadius: StatusGlyph.pillRadius)
            let water: NSBezierPath
            if let moving {
                water = Wave.fill(of: pill, to: x + moving.level * width, height: moving.ripple, phase: moving.phase)
            } else {
                water = NSBezierPath(rect: NSRect(x: x, y: pill.minY, width: filled, height: pill.height))
            }
            paint(full, pill, within: [water, shape])
            paint(rest, pill, within: [Self.outside(of: water, in: pill), shape])
        }

        /// Draws what lies within all of the shapes.
        private func paint(_ paint: Paint, _ pill: NSRect, within shapes: [NSBezierPath]) {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            shapes.forEach { $0.addClip() }
            // Without a line fragment the origin is the baseline itself. draw(at:) starts
            // from the corner of the line, which it rounds, and set the name half a point high.
            let baseline = NSRect(x: pill.minX + ((width - nameWidth) / 2).rounded(), y: StatusGlyph.nameBaseline, width: 0, height: 0)
            func fill() {
                if let colour = paint.fill {
                    colour.setFill()
                    pill.fill(using: .sourceOver)
                } else {
                    StatusGlyph.outline(of: pill, color: ink.withAlphaComponent(StatusGlyph.outlineStrength))
                }
            }
            if let name = paint.name {
                fill()
                name.draw(with: baseline, options: [])
            } else {
                // In a layer of its own, so that the name is erased from the fill and never
                // from what is behind it. NSImage sees to that when it draws itself, but its
                // representation does not, and the system draws the menu bar.
                StatusGlyph.layer(alpha: 1) { context in
                    fill()
                    context.setBlendMode(.destinationOut)
                    name.draw(with: baseline, options: [])
                }
            }
        }

        private static func outside(of shape: NSBezierPath, in pill: NSRect) -> NSBezierPath {
            let path = NSBezierPath(rect: pill.insetBy(dx: -4, dy: -4))
            path.append(shape)
            path.windingRule = .evenOdd
            return path
        }
    }

    /// The edge of a pill where it is empty, all of it inside the pill.
    static func outline(of rect: NSRect, color: NSColor) {
        let inset = outlineWidth / 2
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: inset, dy: inset), xRadius: pillRadius - inset, yRadius: pillRadius - inset)
        path.lineWidth = outlineWidth
        color.setStroke()
        path.stroke()
    }

    /// Where the pace mark stands on a bar, to the nearest step. The mark and the gap
    /// on each side of it are cut out of the bar, so at the very end of a window they
    /// cut its round end off and left a flat stump before the mark. The mark therefore
    /// keeps to the straight part: what stays beyond its gap is enough of the end to
    /// read as round, and the bar is one shape and one length wherever the mark is.
    /// gap is what level(in:) clears beside a mark one point wide.
    static func markX(in rect: NSRect, pace: CGFloat, gap: CGFloat = 1, step: CGFloat = 0.5) -> CGFloat {
        // 0.28 of the bar's height in from its tip, a round end is nine tenths as tall
        // as the bar.
        let end = rect.height * 0.28
        let inset = ((end + 0.5 + gap) / step).rounded(.up) * step
        let x = (rect.width * pace / step).rounded() * step
        return rect.minX + min(rect.width - inset, max(inset, x))
    }

    /// The level bar under a number with its pace mark, which stands a point above and
    /// below it.
    private static func bar(in rect: NSRect, meter: Meter, ink: Ink) {
        let paceX = meter.pace.map { markX(in: rect, pace: $0) }
        level(in: rect, fraction: meter.fraction, paceX: paceX, track: ink.track, fill: ink.accent)
        guard let paceX else { return }
        ink.neutral.setFill()
        NSBezierPath(roundedRect: NSRect(x: paceX - 0.5, y: rect.minY - 1, width: 1, height: rect.height + 2), xRadius: 0.5, yRadius: 0.5).fill()
    }

    /// Where draw(at:) puts a line of text so that it is centred in a column, to the
    /// half point, and stands on the baseline. draw(at:) takes the bottom-left corner
    /// of the line, which lies one descent (a negative number) below the baseline.
    private static func origin(of font: NSFont, centred textWidth: CGFloat, in width: CGFloat, at x: CGFloat, baseline: CGFloat) -> NSPoint {
        NSPoint(x: x + ((width - textWidth) / 2 * 2).rounded() / 2, y: baseline + font.descender)
    }

    /// A track with its filled part. Around the pace mark both leave a small gap, so
    /// the mark reads whether it crosses the fill or the empty track. The gap is clear,
    /// not painted in a background colour: the menu bar shows the wallpaper through it.
    static func level(in rect: NSRect, fraction: CGFloat, paceX: CGFloat?, track: NSColor, fill: NSColor, gap: CGFloat = 1) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        if let paceX {
            // Clip to everything except a slot around the mark (even-odd: outer minus slot).
            let clip = NSBezierPath(rect: rect.insetBy(dx: -1, dy: -1))
            clip.append(NSBezierPath(rect: NSRect(x: paceX - 0.5 - gap, y: rect.minY - 1, width: 1 + 2 * gap, height: rect.height + 2)))
            clip.windingRule = .evenOdd
            clip.addClip()
        }
        let radius = rect.height / 2
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        track.setFill()
        shape.fill()
        guard fraction > 0 else { return }
        // At least a visible sliver, so a small value is not mistaken for none.
        let filled = max(rect.height * 0.6, rect.width * min(1, fraction))
        shape.addClip()
        fill.setFill()
        NSBezierPath(rect: NSRect(x: rect.minX, y: rect.minY, width: filled, height: rect.height)).fill()
    }

    private static func digitFont(for text: String, size: CGFloat) -> NSFont {
        // Three digits ("100") take the condensed width, to stay close to two.
        text.count >= 3
            ? .systemFont(ofSize: size, weight: .semibold, width: .condensed)
            : .monospacedDigitSystemFont(ofSize: size, weight: .semibold)
    }
}

/// How the item is named to assistive software, and to anything else that reads the
/// menu bar.
enum StatusItemAccessibility {
    /// The name never changes. A menu bar manager identifies an item by its app and this
    /// name: while the name carried the reading, every new percentage was a new item to
    /// arrange again, and the item was left in the manager's hidden section.
    static let label = "Model Monitor"

    /// The reading, which is what changes.
    static func value(_ status: MenuBarView.Status) -> String {
        status.spoken
    }
}
