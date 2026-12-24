import AppKit
import ModelMonitorCore
import SwiftUI

/// The palette of monitor/tray.css, in its light and dark variants.
enum Palette {
    static let blue = dynamic(light: 0x0a7fe0, dark: 0x36a7ff)
    static let amber = dynamic(light: 0xc27c0e, dark: 0xf5bd65)
    static let red = dynamic(light: 0xd63b2f, dark: 0xff6b5e)
    /// What a pinned limit is short of its pace, and the letter printed on it. It is a
    /// block of colour as solid as the system's own, and needs a stronger amber than a thin
    /// bar does.
    static let tileAmber = dynamic(light: 0xc27c0e, dark: 0xff9f0a)
    static let tileAmberLetter = dynamic(light: 0xffffff, dark: 0x1d1d1f)
    /// The ground of a pinned limit that is nearly used up, under a white letter.
    static let tileRed = dynamic(light: 0xd63b2f, dark: 0xd92d20)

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
/// to three, have no number: each is a small tile with a letter in it, filled from below
/// like a vessel with what is left (or used, when that is chosen), side by side in the order
/// the menu lists them. The part of the water that is more than an even pace would have left
/// is lighter, and what is missing to it is amber. While usage is within its pace the image
/// is a template, tinted by the menu bar like every system item; colour appears only for a
/// limit that is ahead of its pace (amber) or nearly used up (red).
enum StatusGlyph {
    /// The number over its bar, and the brand mark: as tall as an ordinary icon.
    static let height: CGFloat = 18
    /// Pinned limits take the height the menu bar gives an item
    /// (NSStatusBar.system.thickness), with the tile in the middle.
    private static let tileImageHeight: CGFloat = 22

    /// One limit as it is drawn, and no more than that: two readings with the same picture
    /// are equal, and the item is not drawn again for the second.
    struct Meter: Equatable {
        /// The letter in the tile of a pinned limit ("C", "7"). Empty for the limit the menu
        /// bar chose by itself, which is a number.
        let caption: String
        /// The number. A tile has none.
        let text: String
        /// The level. That of a tile is a whole number of points, as a share of its height.
        let fraction: CGFloat
        /// Where an even pace would have the level. A tile has none while it is about there,
        /// or while the limit is nearly used up.
        let pace: CGFloat?
        /// Of a tile, only whether the limit is nearly used up.
        let tone: MenuBarView.Tone
        /// Out of date: the picture is faded.
        let stale: Bool
        /// The level is what is left. False: what is used.
        let remaining: Bool

        init(_ meter: MenuBarView.Meter) {
            self.init(
                caption: meter.caption, text: meter.text, fraction: CGFloat(meter.fraction), pace: meter.pace.map { CGFloat($0) },
                tone: meter.tone, stale: meter.stale, remaining: meter.remaining
            )
        }

        init(caption: String = "", text: String, fraction: CGFloat, pace: CGFloat?, tone: MenuBarView.Tone, stale: Bool = false, remaining: Bool = true) {
            self.caption = caption
            self.stale = stale
            self.remaining = remaining
            // The pace moves with the clock (ten seconds of a week is a sixty-thousandth of
            // it) but is drawn to the nearest half point of a bar, or point of a tile. Kept as
            // it is drawn, a reading whose pace has not moved is the same picture.
            if caption.isEmpty {
                self.text = text
                self.tone = tone
                self.fraction = fraction
                self.pace = pace.map { ($0 * StatusGlyph.paceSteps).rounded() / StatusGlyph.paceSteps }
            } else {
                self.text = ""
                self.tone = tone == .critical ? .critical : .calm
                let level = StatusGlyph.tileLevel(fraction)
                self.fraction = level / StatusGlyph.tileHeight
                self.pace = tone == .critical ? nil : StatusGlyph.tilePace(pace, for: fraction, at: level).map { $0 / StatusGlyph.tileHeight }
            }
        }

        /// Used faster than an even pace, by as much as a tile shows.
        fileprivate var isAhead: Bool {
            pace.map { remaining ? $0 > fraction : $0 < fraction } ?? false
        }

        /// Whether the tile has a colour of its own.
        fileprivate var isColoured: Bool { tone == .critical || isAhead }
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

        /// Whether the meters are drawn as tiles: several always are, and so is one that has
        /// a caption. One without is the number over its bar.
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

    // Pinned limits (design 8b, "Menu Bar Glyphs" on claude.ai). Each is a tile as tall as
    // the image leaves room for, 2 pt clear of it above and below, on a ground that shows
    // where the tile ends on any wallpaper. It fills from below, so tiles of one height
    // compare by eye whatever their width. All but the corners and the rim is on whole points.
    private static let tileY: CGFloat = 2
    private static let tileHeight: CGFloat = 18
    private static let tileWidth: CGFloat = 14
    /// What a tile adds to a caption that is wider than one letter, half on each side.
    private static let tilePadding: CGFloat = 6
    /// With the continuous curve of the system's icons, not an arc.
    private static let tileRadius: CGFloat = 4.5
    private static let tileGap: CGFloat = 4
    /// The ground of a tile, the rim inside its edge, and water beyond the pace, as shares of
    /// the menu bar's ink. A template carries them as its alpha, so one image does for a
    /// light and a dark menu bar.
    private static let groundStrength: CGFloat = 0.25
    private static let rimStrength: CGFloat = 0.3
    private static let spareStrength: CGFloat = 0.55
    /// The first two when the system increases contrast.
    private static let strongGround: CGFloat = 0.4
    private static let strongRim: CGFloat = 0.6
    /// One pixel of a Retina display. On another it would be a blurred point, and is left out.
    private static let rimWidth: CGFloat = 0.5
    private static let letterFont = NSFont.systemFont(ofSize: 12, weight: .bold)
    /// Puts capitals 8.5 pt tall in the middle of the tile.
    private static let letterBaseline: CGFloat = 7
    /// The least that is drawn of a level above nothing. Less of it would be lost in the
    /// round corners.
    private static let minimumWater: CGFloat = 2
    /// How far a limit may be from an even pace, as a share of the window, before its tile
    /// shows it. Two levels a hair apart can round to different points, and the amber would
    /// come and go with the clock. A week makes up for this much in seven hours.
    private static let paceTolerance: CGFloat = 0.04

    /// How high the water in a tile stands, in points.
    private static func tileLevel(_ fraction: CGFloat) -> CGFloat {
        fraction > 0 ? max(minimumWater, (min(1, fraction) * tileHeight).rounded()) : 0
    }

    /// How high an even pace is in a tile, in points. nil: the level is about there. Further
    /// from it than the tolerance it is always a point away or more, so that whether a tile
    /// is amber never depends on the rounding.
    private static func tilePace(_ pace: CGFloat?, for fraction: CGFloat, at level: CGFloat) -> CGFloat? {
        guard let pace, abs(pace - fraction) >= paceTolerance else { return nil }
        let height = (min(1, max(0, pace)) * tileHeight).rounded()
        return pace > fraction ? max(height, level + 1) : min(max(minimumWater, height), level - 1)
    }

    /// contrast: the system is set to increase it. water: the tiles while their levels are
    /// moving (TileFlow), one for each meter. nil: at rest, as they are for all but a second
    /// after a reading that changed one.
    static func image(for content: Content, appearance: NSAppearance, contrast: Bool = false, water: [TileFlow.Water?]? = nil) -> NSImage {
        guard let first = content.meters.first else { return brand() }
        return content.isCaptioned ? tiles(content.meters, appearance: appearance, contrast: contrast, water: water) : number(first, appearance: appearance)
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

    private static func tiles(_ meters: [Meter], appearance: NSAppearance, contrast: Bool, water: [TileFlow.Water?]?) -> NSImage {
        let coloured = meters.contains(where: \.isColoured)
        let ink = Palette.color(coloured && Palette.isDark(appearance) ? 0xffffff : 0x000000)
        let tiles = meters.map { Tile($0, ink: ink, contrast: contrast, appearance: appearance) }
        let width = tiles.reduce(-tileGap) { $0 + $1.width + tileGap }
        let image = NSImage(size: NSSize(width: width, height: tileImageHeight), flipped: false) { _ in
            var x: CGFloat = 0
            for (index, tile) in tiles.enumerated() {
                let moving = water.flatMap { index < $0.count ? $0[index] : nil }
                draw(faded: tile.isStale) { tile.draw(at: x, water: moving) }
                x += tile.width + tileGap
            }
            return true
        }
        image.isTemplate = !coloured
        return image
    }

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

    /// A pinned limit, measured and inked. Its water and its pace part it into up to four:
    /// in the water or above it, and below the pace or beyond it. Each has its share of the
    /// letter.
    private struct Tile {
        /// What one part is made of.
        private struct Paint {
            /// Laid over the ground. nil: nothing is, and the ground shows.
            var fill: NSColor?
            /// The letter on this part. nil: cut out of the fill, so that the ground shows
            /// through.
            var letter: NSAttributedString?
        }

        let isStale: Bool
        let width: CGFloat
        private let level: CGFloat
        private let pace: CGFloat?
        private let ground: NSColor
        /// nil: none.
        private let rim: NSColor?
        private let letter: NSAttributedString
        /// Where the letter starts, from the left edge of the tile.
        private let letterX: CGFloat
        private let water: Paint
        /// Water beyond the pace, and the way from the water up to the pace.
        private let beyond: Paint
        private let short: Paint
        private let empty: Paint

        init(_ meter: Meter, ink: NSColor, contrast: Bool, appearance: NSAppearance) {
            func letter(in color: NSColor) -> NSAttributedString {
                NSAttributedString(string: meter.caption, attributes: [.font: StatusGlyph.letterFont, .foregroundColor: color])
            }
            func resolve(_ color: NSColor) -> NSColor { Palette.resolve(color, for: appearance) }
            isStale = meter.stale
            level = meter.fraction
            pace = meter.pace
            self.letter = letter(in: ink)
            // Centred by the letter as it is seen, with its left edge on a half point: the
            // stem of an F is then sharp.
            let seen = CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(self.letter), .useGlyphPathBounds)
            let seenWidth = meter.caption.isEmpty ? 0 : seen.width
            width = seenWidth + StatusGlyph.tilePadding / 2 <= StatusGlyph.tileWidth ? StatusGlyph.tileWidth : (seenWidth + StatusGlyph.tilePadding).rounded(.up)
            letterX = meter.caption.isEmpty ? 0 : ((width - seenWidth) / 2 * 2).rounded() / 2 - seen.minX

            if meter.tone == .critical {
                // Red is the part that is used and white what is left, whichever way the
                // level counts. The letter is out of reach of so little white, except while
                // the water is on its way: there it is red.
                let red = resolve(Palette.tileRed), white = Palette.color(0xffffff)
                let used = Paint(letter: letter(in: white)), left = Paint(fill: white, letter: letter(in: red))
                ground = red
                rim = nil
                water = meter.remaining ? left : used
                beyond = water
                empty = meter.remaining ? used : left
                short = empty
            } else {
                ground = ink.withAlphaComponent(contrast ? StatusGlyph.strongGround : StatusGlyph.groundStrength)
                rim = ink.withAlphaComponent(contrast ? StatusGlyph.strongRim : StatusGlyph.rimStrength)
                water = Paint(fill: ink)
                empty = Paint(letter: self.letter)
                let spare = Paint(fill: ink.withAlphaComponent(StatusGlyph.spareStrength))
                let amber = Paint(fill: resolve(Palette.tileAmber), letter: letter(in: resolve(Palette.tileAmberLetter)))
                // Used too fast, what is left falls short of the pace, and what is used goes
                // beyond it. While the water is on its way it can be on the other side of the
                // pace from where it will rest, and the amber waits until it is not: the image
                // may be a template.
                switch (meter.pace == nil, meter.remaining) {
                case (true, _): (beyond, short) = (water, empty)
                case (false, true): (beyond, short) = (spare, meter.isAhead ? amber : empty)
                case (false, false): (beyond, short) = (meter.isAhead ? amber : water, spare)
                }
            }
        }

        /// water: where the level is while it moves. nil: at rest.
        func draw(at x: CGFloat, water moving: TileFlow.Water?) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            let tile = NSRect(x: x, y: StatusGlyph.tileY, width: width, height: StatusGlyph.tileHeight)
            let shape = Path(roundedRect: tile, cornerRadius: StatusGlyph.tileRadius, style: .continuous).cgPath
            context.saveGState()
            defer { context.restoreGState() }
            context.addPath(shape)
            context.clip()
            ground.setFill()
            tile.fill(using: .sourceOver)
            if let rim, abs(context.userSpaceToDeviceSpaceTransform.a) >= 2 {
                // Twice as wide, because the outer half of the line is clipped away.
                context.addPath(shape)
                context.setLineWidth(2 * StatusGlyph.rimWidth)
                context.setStrokeColor(rim.cgColor)
                context.strokePath()
            }

            let surface = tile.minY + (moving?.level ?? level) * tile.height
            let wet = Wave.fill(of: tile, upTo: surface, height: moving?.ripple ?? 0, phase: moving?.phase ?? 0)
            let dry = NSBezierPath(rect: tile.insetBy(dx: -4, dy: -4))
            dry.append(wet)
            dry.windingRule = .evenOdd
            // Without a pace all of the tile counts as below it, and nothing falls short.
            let (below, above) = tile.divided(atDistance: (pace ?? 1) * tile.height, from: .minYEdge)
            // Water on its way up has not reached its level yet, which is not a shortfall: up
            // to there the tile is empty. Drawn as one, every start of the app began with a
            // block of amber.
            let reached = level * tile.height - (moving?.ripple ?? 0)
            let (coming, missing) = below.divided(atDistance: min(below.height, max(0, reached)), from: .minYEdge)
            lay(water, on: tile, within: wet, below)
            lay(beyond, on: tile, within: wet, above)
            lay(empty, on: tile, within: dry, coming)
            lay(short, on: tile, within: dry, missing)
            lay(empty, on: tile, within: dry, above)
        }

        /// Draws what lies both in the shape and in the band.
        private func lay(_ paint: Paint, on tile: NSRect, within shape: NSBezierPath, _ band: NSRect) {
            guard band.height > 0 else { return }
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            shape.addClip()
            band.clip()
            // Without a line fragment the origin is the baseline itself. draw(at:) starts
            // from the corner of the line, which it rounds, and set the letter half a point high.
            let origin = NSRect(x: tile.minX + letterX, y: StatusGlyph.letterBaseline, width: 0, height: 0)
            func fill() {
                guard let colour = paint.fill else { return }
                colour.setFill()
                tile.fill(using: .sourceOver)
            }
            if let letter = paint.letter {
                fill()
                letter.draw(with: origin, options: [])
            } else {
                // In a layer of its own, so that the letter is erased from the fill and never
                // from the ground, or from what is behind the image: NSImage sees to that when
                // it draws itself, but its representation does not, and the system draws the
                // menu bar.
                StatusGlyph.layer(alpha: 1) { context in
                    fill()
                    context.setBlendMode(.destinationOut)
                    letter.draw(with: origin, options: [])
                }
            }
        }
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
