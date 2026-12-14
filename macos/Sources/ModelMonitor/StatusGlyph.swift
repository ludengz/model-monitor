import AppKit
import ModelMonitorCore

/// The palette of monitor/tray.css, in its light and dark variants.
enum Palette {
    static let blue = dynamic(light: 0x0a7fe0, dark: 0x36a7ff)
    static let amber = dynamic(light: 0xc27c0e, dark: 0xf5bd65)
    static let red = dynamic(light: 0xd63b2f, dark: 0xff6b5e)
    /// The ground of a name set in white. It is its own background, so it is one red
    /// under both appearances.
    static let badge = color(0xd92d20)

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
/// tile (desktop/IconArt.cs), as wide as an ordinary menu bar icon. Pinned limits, one
/// or two, have no number: each is its name over five cells with a pace dot below, side
/// by side in the order the menu lists them. While usage is within its pace the image
/// is a template, tinted by the menu bar like every system item; colour appears only
/// for a limit that is ahead of its pace (amber) or nearly used up (red).
enum StatusGlyph {
    /// The number over its bar, and the brand mark: as tall as an ordinary icon.
    static let height: CGFloat = 18
    /// Pinned limits take all the height the menu bar gives an item
    /// (NSStatusBar.system.thickness): a name, five cells and a dot in 18 pt looked small
    /// beside the items around them.
    static let columnHeight: CGFloat = 22

    /// One limit as it is drawn.
    struct Meter: Equatable {
        /// Names the bar of a pinned limit ("Claude", "7D"). Empty for the limit the
        /// menu bar chose by itself.
        var caption: String
        /// The number, which is drawn for a meter without a caption.
        var text: String
        var fraction: CGFloat
        var pace: CGFloat?
        var tone: MenuBarView.Tone

        /// paceSteps is how many places the pace mark can take on the bar this meter is
        /// drawn with.
        init(_ meter: MenuBarView.Meter, paceSteps: CGFloat = StatusGlyph.paceSteps) {
            caption = meter.caption
            text = meter.text
            fraction = CGFloat(meter.fraction)
            // The pace mark moves with the clock (ten seconds of a week is a
            // sixty-thousandth of the bar) but is drawn to the nearest half point. Kept
            // as it is drawn, a reading whose mark has not moved compares as the same
            // picture, and the item is not drawn again on every poll.
            pace = meter.pace.map { (CGFloat($0) * paceSteps).rounded() / paceSteps }
            tone = meter.tone
        }

        init(caption: String = "", text: String, fraction: CGFloat, pace: CGFloat?, tone: MenuBarView.Tone) {
            self.caption = caption
            self.text = text
            self.fraction = fraction
            self.pace = pace
            self.tone = tone
        }
    }

    /// The picture: its meters from left to right. None is the brand mark.
    struct Content: Equatable {
        var meters: [Meter]

        init(_ status: MenuBarView.Status) {
            // The cells of a pinned limit are longer than the bar under a number, so the
            // pace dot under them has more places to take.
            let captioned = Content(status.meters.map { Meter($0) }).isCaptioned
            let steps = captioned ? StatusGlyph.columnPaceSteps : StatusGlyph.paceSteps
            self.init(status.meters.map { Meter($0, paceSteps: steps) })
        }

        init(_ meters: [Meter]) {
            self.meters = meters
        }

        /// Whether the meters are drawn as named cells: two always are, and so is one
        /// that has a caption. One without is the number over its bar.
        var isCaptioned: Bool {
            meters.count > 1 || meters.first?.caption.isEmpty == false
        }
    }

    /// The colours of one meter: neutral is the menu bar's own ink, accent the colour
    /// of its state, which is the same ink while the limit is within its pace.
    private struct Ink {
        /// The number, or the name of a pinned limit.
        var text: NSColor
        var track: NSColor
        var accent: NSColor
        var neutral: NSColor
        /// What the name of a pinned limit stands on, when it stands on anything.
        var pill: NSColor?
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

    // Pinned limits. Bare numbers side by side cannot be told apart, and with a caption
    // above each and a bar below, the item was three rows of detail in 21 pt. So a
    // pinned limit has no number: a small name over its level. The level is five cells
    // of 20% each, because five can be counted at a glance where the length of a plain
    // bar had to be judged, and with one length for every column two levels compare
    // by eye. The name starts where its cells start, which reads as a label on them,
    // and is fully inked: the menu bar lies over the wallpaper, where a grey name is
    // lost. Its capitals are 7 pt tall in the condensed face, in which "Claude" is
    // 29.3 pt long. From the bottom of the 22 pt image: the dot, a point clear, the
    // cells, and the name on its baseline three and a half points above them.
    private static let captionSize: CGFloat = 10
    private static let captionBaseline: CGFloat = 13.5
    private static let cellCount = 5
    private static let cellWidth: CGFloat = 6
    /// Clear, not painted: the wallpaper shows between two cells.
    private static let cellGap: CGFloat = 1
    private static let cellY: CGFloat = 5
    private static let cellHeight: CGFloat = 5
    /// The pace is a dot under the cells, a point clear of them. A mark across the
    /// cells would have to be cut out of them, and would be lost in a gap.
    private static let dotSize: CGFloat = 2.5
    private static let dotGap: CGFloat = 1
    /// A column: five cells and the four gaps between them, 34 pt.
    private static let column = CGFloat(cellCount) * cellWidth + CGFloat(cellCount - 1) * cellGap
    /// Places the pace dot can take: every half point of a column.
    private static let columnPaceSteps = column * 2
    /// Between two columns.
    static let columnGap: CGFloat = 8
    // The name of a limit that is nearly used up, in white on a red pill 9 pt tall, a
    // point above and below its capitals. The pill starts where the cells start and
    // holds the name 3 pt inside each end, or as far inside as the column allows, and
    // never less than a point and a half.
    private static let pillY: CGFloat = 12.5
    private static let pillHeight: CGFloat = 9
    private static let pillPadding: CGFloat = 3
    private static let pillMinimumPadding: CGFloat = 1.5

    static func image(for content: Content, appearance: NSAppearance) -> NSImage {
        guard !content.meters.isEmpty else { return brand() }
        // A coloured image is not tinted by the menu bar. So once one meter carries a
        // colour, the monochrome parts of every meter take the label colour of the menu
        // bar's current appearance; otherwise the image is a template, drawn in black.
        let coloured = content.meters.contains { $0.tone == .warn || $0.tone == .critical }
        let base = coloured ? Palette.resolve(.labelColor, for: appearance) : .black
        let pieces: [(width: CGFloat, draw: (CGFloat) -> Void)]
        if !content.isCaptioned {
            let gauge = Gauge(content.meters[0], ink: ink(for: content.meters[0].tone, base: base, appearance: appearance))
            pieces = [(gauge.width, gauge.draw)]
        } else {
            let columns = content.meters.map { Column($0, ink: ink(for: $0.tone, base: base, appearance: appearance)) }
            let width = columnWidth(captionWidths: columns.map(\.captionWidth))
            pieces = columns.map { column in (width, { column.draw(at: $0, width: width) }) }
        }
        let width = pieces.reduce(columnGap * CGFloat(pieces.count - 1)) { $0 + $1.width }
        let image = NSImage(size: NSSize(width: width, height: content.isCaptioned ? columnHeight : height), flipped: false) { _ in
            var x: CGFloat = 0
            for (meter, piece) in zip(content.meters, pieces) {
                draw(faded: meter.tone == .stale) { piece.draw(x) }
                x += piece.width + columnGap
            }
            return true
        }
        image.isTemplate = !coloured
        return image
    }

    private static func ink(for tone: MenuBarView.Tone, base: NSColor, appearance: NSAppearance) -> Ink {
        switch tone {
        case .warn, .critical:
            let accent = Palette.resolve(tone == .critical ? Palette.red : Palette.amber, for: appearance)
            return Ink(text: tone == .critical ? accent : base, track: base.withAlphaComponent(0.3), accent: accent, neutral: base, pill: tone == .critical ? Palette.badge : nil)
        case .calm, .stale, .none:
            return Ink(text: base, track: base.withAlphaComponent(0.3), accent: base, neutral: base, pill: nil)
        }
    }

    /// A stale reading is the same drawing, faded as one piece. Drawn part by part in
    /// a fainter ink, the fill lay over its track and came out darker than the rest.
    private static let staleStrength: CGFloat = 0.45

    private static func draw(faded: Bool, _ drawing: () -> Void) {
        guard faded, let context = NSGraphicsContext.current?.cgContext else { return drawing() }
        context.saveGState()
        context.setAlpha(staleStrength)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        drawing()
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

    /// A pinned limit, measured and inked: its name over its five cells, and the pace
    /// dot under them. The state is the colour of the filled cells, amber ahead of pace
    /// and red near the limit. Near the limit little may be left to colour (seven
    /// percent is two points of one cell), and red letters are lost on a warm
    /// wallpaper, so there the name is white on a red pill.
    private struct Column {
        let meter: Meter
        let ink: Ink
        let captionFont: NSFont
        let caption: NSAttributedString
        let captionWidth: CGFloat

        init(_ meter: Meter, ink: Ink) {
            self.meter = meter
            self.ink = ink
            captionFont = .systemFont(ofSize: StatusGlyph.captionSize, weight: .semibold, width: .condensed)
            caption = NSAttributedString(string: meter.caption, attributes: [.font: captionFont, .foregroundColor: ink.pill == nil ? ink.text : .white])
            captionWidth = caption.size().width
        }

        func draw(at x: CGFloat, width: CGFloat) {
            var captionX = x
            if let pill = ink.pill {
                // The pill keeps inside its column: the first column starts at the edge
                // of the image, which would cut off anything drawn before it. So the
                // name moves in instead, to the half point.
                let pillWidth = min(width, ((captionWidth + 2 * StatusGlyph.pillPadding) * 2).rounded(.up) / 2)
                let radius = StatusGlyph.pillHeight / 2
                pill.setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: StatusGlyph.pillY, width: pillWidth, height: StatusGlyph.pillHeight), xRadius: radius, yRadius: radius).fill()
                captionX += ((pillWidth - captionWidth) / 2 * 2).rounded() / 2
            }
            // draw(at:) takes the bottom-left corner of the line, one descent (a
            // negative number) below the baseline.
            caption.draw(at: NSPoint(x: captionX, y: StatusGlyph.captionBaseline + captionFont.descender))
            let cells = NSRect(x: x, y: StatusGlyph.cellY, width: width, height: StatusGlyph.cellHeight)
            StatusGlyph.cells(in: cells, fraction: meter.fraction, track: ink.track, fill: ink.accent)
            if let pace = meter.pace {
                StatusGlyph.paceDot(under: cells, pace: pace, color: ink.neutral)
            }
        }
    }

    /// The width every column takes. Two levels are compared by eye, so they are one
    /// length: 34 pt, and wider only for a name that would not fit with the least room
    /// a pill leaves around it.
    static func columnWidth(captionWidths: [CGFloat]) -> CGFloat {
        max(column, ceil(captionWidths.max() ?? 0) + 2 * pillMinimumPadding)
    }

    /// The level of a pinned limit: one capsule divided into five cells, filled from
    /// the left. The cell the level ends in is filled in proportion, to the whole
    /// point, and the first holds at least a point, so that a little is not mistaken
    /// for nothing.
    private static func cells(in rect: NSRect, fraction: CGFloat, track: NSColor, fill: NSColor) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        // Only the two outer ends are fully round.
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).addClip()
        let count = CGFloat(cellCount)
        let cell = (rect.width - (count - 1) * cellGap) / count
        let level = min(1, max(0, fraction)) * count
        for index in 0..<cellCount {
            // To the half point, which is a whole pixel on a Retina display: a column
            // widened for a long name has cells that are not whole points.
            let start = CGFloat(index) * (cell + cellGap)
            let left = rect.minX + (start * 2).rounded() / 2
            let width = rect.minX + ((start + cell) * 2).rounded() / 2 - left
            var filled = min(width, (min(1, max(0, level - CGFloat(index))) * cell).rounded())
            if index == 0, fraction > 0 { filled = max(1, filled) }
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: NSRect(x: left, y: rect.minY, width: width, height: rect.height), xRadius: 0.5, yRadius: 0.5).addClip()
            // Side by side, not the fill over the track: the track is translucent, and
            // under a fill that is not quite opaque it would show through.
            fill.setFill()
            NSRect(x: left, y: rect.minY, width: filled, height: rect.height).fill()
            track.setFill()
            NSRect(x: left + filled, y: rect.minY, width: width - filled, height: rect.height).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// Where an even pace would put the level: a dot under the cells, centred on that
    /// place with its edge on a half point, which is a whole pixel on a Retina display.
    /// At either end of a window that place hangs over the end of the cells, and the
    /// edge of the image would cut the dot, so it stops with its edge on theirs.
    private static func paceDot(under rect: NSRect, pace: CGFloat, color: NSColor) {
        let left = min(rect.width - dotSize, max(0, ((rect.width * pace - dotSize / 2) * 2).rounded() / 2))
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: rect.minX + left, y: rect.minY - dotGap - dotSize, width: dotSize, height: dotSize)).fill()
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
