import AppKit
import ModelMonitorCore
import SwiftUI

/// The palette of monitor/tray.css, in its light and dark variants.
enum Palette {
    static let blue = dynamic(light: 0x0a7fe0, dark: 0x36a7ff)
    static let amber = dynamic(light: 0xc27c0e, dark: 0xf5bd65)
    static let red = dynamic(light: 0xd63b2f, dark: 0xff6b5e)
    /// The water of a pinned limit that is ahead of its pace, and the letter printed on it.
    /// It is a block of colour as solid as the system's own, and needs a stronger amber than
    /// a thin bar does.
    static let pinAmber = dynamic(light: 0xc27c0e, dark: 0xff9f0a)
    static let pinAmberText = dynamic(light: 0xffffff, dark: 0x1d1d1f)
    /// The ground of a pinned limit that is nearly used up, under a white letter.
    static let pinRed = dynamic(light: 0xd63b2f, dark: 0xd92d20)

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
/// to three, have no number: each is a solid shape filled like a vessel with what is left
/// (or used, when that is chosen), side by side in the order the menu lists them. In the
/// compact style it is a small tile with a letter in it that fills from below, in the full
/// style a pill with the name that fills from the left. While usage is within its pace the
/// image is a template, tinted by the menu bar like every system item; colour appears only
/// for a limit that is ahead of its pace (amber) or nearly used up (red).
enum StatusGlyph {
    /// The number over its bar, and the brand mark: as tall as an ordinary icon.
    static let height: CGFloat = 18
    /// Pinned limits take the height the menu bar gives an item
    /// (NSStatusBar.system.thickness), with their shapes in the middle.
    private static let pinnedHeight: CGFloat = 22

    /// One limit as it is drawn, and no more than that: two readings with the same picture
    /// are equal, and the item is not drawn again for the second.
    struct Meter: Equatable {
        /// The letter ("C", "7") or the name ("Claude", "7D") of a pinned limit. Empty for
        /// the limit the menu bar chose by itself, which is a number.
        let caption: String
        /// The number. A pinned limit has none.
        let text: String
        /// The level. As a part of a Content, that of a pinned limit is a whole number of
        /// points, as a share of the length of its shape.
        fileprivate(set) var fraction: CGFloat
        /// Where the pace mark stands under a number. A pinned limit has no mark, so it has
        /// no place for one: a pace that moves unseen is no new picture.
        let pace: CGFloat?
        /// Of a pinned limit: used faster than an even pace, by as much as it says in colour.
        let isAhead: Bool
        /// Of a pinned limit, only whether it is nearly used up.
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
            self.fraction = fraction
            // The pace moves with the clock (ten seconds of a week is a sixty-thousandth of
            // it) but is drawn to the nearest half point of a bar. Kept as it is drawn, a
            // reading that does not move it is the same picture.
            if caption.isEmpty {
                self.text = text
                self.tone = tone
                self.pace = pace.map { ($0 * StatusGlyph.paceSteps).rounded() / StatusGlyph.paceSteps }
                isAhead = false
            } else {
                self.text = ""
                self.tone = tone == .critical ? .critical : .calm
                self.pace = nil
                // Compared as they are read: two levels a hair apart can round to different
                // points, and two that are not can round to one.
                isAhead = tone != .critical && pace.map { (remaining ? $0 - fraction : fraction - $0) >= StatusGlyph.paceTolerance } ?? false
            }
        }

        /// Whether a pinned limit has a colour of its own.
        fileprivate var isColoured: Bool { tone == .critical || isAhead }
    }

    /// The picture: its meters from left to right. None is the brand mark.
    struct Content: Equatable {
        let meters: [Meter]
        /// How the pinned limits among them are drawn.
        let style: MenuBarView.Style

        init(_ status: MenuBarView.Status) {
            self.init(status.meters.map { Meter($0) }, style: status.style)
        }

        init(_ meters: [Meter], style: MenuBarView.Style = .compact) {
            self.style = style
            let length = style == .compact ? StatusGlyph.tileHeight : StatusGlyph.pillWidth(of: meters)
            self.meters = meters.map { meter in
                var meter = meter
                if !meter.caption.isEmpty { meter.fraction = StatusGlyph.filled(meter.fraction, of: length) / length }
                return meter
            }
        }

        /// Whether the meters are drawn as pinned limits: several always are, and so is one
        /// that has a caption. One without is the number over its bar.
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

    // Pinned limits, in both styles 18 pt tall, 2 pt clear of the image above and below, with
    // the text at one height and water of one colour to a whole point.
    private static let pinY: CGFloat = 2
    /// The least that is drawn of a level above nothing. Less of it would be lost in the
    /// round corners.
    private static let minimumWater: CGFloat = 2
    /// How far ahead of an even pace a limit may be, as a share of the window, before it
    /// turns amber. A week makes up for this much in seven hours.
    private static let paceTolerance: CGFloat = 0.04

    // Full: pills with their names (NamePill), clear inside an outline where they are empty.
    // Two levels are compared by eye, so every pill is as wide as the longest name needs.
    private static let pillGap: CGFloat = 6

    // Compact (design 8b, "Menu Bar Glyphs" on claude.ai, with water of one colour): tiles on
    // a ground that shows where they end on any wallpaper. They fill from below, so tiles of
    // one height compare by eye whatever their width.
    private static let tileHeight: CGFloat = 18
    private static let tileWidth: CGFloat = 14
    /// What a tile adds to a caption that is wider than one letter, half on each side.
    private static let tilePadding: CGFloat = 6
    /// With the continuous curve of the system's icons, not an arc.
    private static let tileRadius: CGFloat = 4.5
    private static let tileGap: CGFloat = 4
    /// The ground of a tile and the rim inside its edge, as shares of the menu bar's ink. A
    /// template carries them as its alpha, so one image does for a light and a dark menu bar.
    private static let groundStrength: CGFloat = 0.25
    private static let rimStrength: CGFloat = 0.3
    /// The same when the system increases contrast.
    private static let strongGround: CGFloat = 0.4
    private static let strongRim: CGFloat = 0.6
    private static let strongOutline: CGFloat = 0.8
    /// One pixel of a Retina display. On another it would be a blurred point, and is left out.
    private static let rimWidth: CGFloat = 0.5
    private static let letterFont = NSFont.systemFont(ofSize: 12, weight: .bold)

    /// How far the water in a shape of this length comes, in points.
    private static func filled(_ fraction: CGFloat, of length: CGFloat) -> CGFloat {
        fraction > 0 ? max(minimumWater, (min(1, fraction) * length).rounded()) : 0
    }

    private static func pillWidth(of meters: [Meter]) -> CGFloat {
        NamePill.width(for: meters.map { NamePill.name($0.caption, in: .black).size().width }.max() ?? 0)
    }

    /// contrast: the system is set to increase it. water: the pinned limits while their levels are
    /// moving (PinFlow), one for each meter. nil: at rest, as they are for all but a second
    /// after a reading that changed one.
    static func image(for content: Content, appearance: NSAppearance, contrast: Bool = false, water: [PinFlow.Water?]? = nil) -> NSImage {
        guard let first = content.meters.first else { return brand() }
        return content.isCaptioned ? pinned(content, appearance: appearance, contrast: contrast, water: water) : number(first, appearance: appearance)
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

    private static func pinned(_ content: Content, appearance: NSAppearance, contrast: Bool, water: [PinFlow.Water?]?) -> NSImage {
        let coloured = content.meters.contains(where: \.isColoured)
        let ink = Palette.color(coloured && Palette.isDark(appearance) ? 0xffffff : 0x000000)
        let look = Look(ink: ink, contrast: contrast, appearance: appearance)
        let pins: [Pin], gap: CGFloat
        switch content.style {
        case .compact:
            pins = content.meters.map { Pin(tile: $0, look) }
            gap = tileGap
        case .full:
            let width = pillWidth(of: content.meters)
            pins = content.meters.map { Pin(pill: $0, width: width, look) }
            gap = pillGap
        }
        let width = pins.reduce(-gap) { $0 + $1.width + gap }
        let image = NSImage(size: NSSize(width: width, height: pinnedHeight), flipped: false) { _ in
            var x: CGFloat = 0
            for (index, pin) in pins.enumerated() {
                let moving = water.flatMap { index < $0.count ? $0[index] : nil }
                draw(faded: pin.isStale) { pin.draw(at: x, water: moving) }
                x += pin.width + gap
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

    /// What all pinned limits of one image are drawn with.
    private struct Look {
        /// The menu bar's own ink.
        let ink: NSColor
        let contrast: Bool
        let appearance: NSAppearance

        func resolve(_ color: NSColor) -> NSColor { Palette.resolve(color, for: appearance) }
    }

    /// A pinned limit, measured and inked: a tile or a pill filled to its level. The water and
    /// what is empty beyond it each have their share of the text.
    private struct Pin {
        /// What one of the two is made of.
        private struct Paint {
            /// nil: nothing is laid here, and the ground shows, or the menu bar.
            var fill: NSColor?
            /// The edge of a pill where it is empty.
            var outline: NSColor?
            /// The text on this part. nil: cut out of the fill, so that what is under it shows
            /// through.
            var text: NSAttributedString?
        }

        let isStale: Bool
        let width: CGFloat
        private let style: MenuBarView.Style
        private let level: CGFloat
        /// Under all of a tile, and the rim inside its edge. nil: none.
        private let ground: NSColor?
        private let rim: NSColor?
        private let text: NSAttributedString
        /// Where the text starts, from the left edge.
        private let textX: CGFloat
        private let water: Paint
        private let empty: Paint

        init(tile meter: Meter, _ look: Look) {
            func letter(in color: NSColor) -> NSAttributedString {
                NSAttributedString(string: meter.caption, attributes: [.font: StatusGlyph.letterFont, .foregroundColor: color])
            }
            style = .compact
            isStale = meter.stale
            level = meter.fraction
            text = letter(in: look.ink)
            // Centred by the letter as it is seen, with its left edge on a half point: the
            // stem of an F is then sharp.
            let seen = CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(text), .useGlyphPathBounds)
            let seenWidth = meter.caption.isEmpty ? 0 : seen.width
            width = seenWidth + StatusGlyph.tilePadding / 2 <= StatusGlyph.tileWidth ? StatusGlyph.tileWidth : (seenWidth + StatusGlyph.tilePadding).rounded(.up)
            textX = meter.caption.isEmpty ? 0 : ((width - seenWidth) / 2 * 2).rounded() / 2 - seen.minX

            if meter.tone == .critical {
                var (used, left) = Self.critical(look, letter)
                // Red is the ground, and not laid over it once more: twice, the round corners
                // came out heavier than those of the tile beside it.
                ground = used.fill
                used.fill = nil
                rim = nil
                water = meter.remaining ? left : used
                empty = meter.remaining ? used : left
            } else {
                ground = look.ink.withAlphaComponent(look.contrast ? StatusGlyph.strongGround : StatusGlyph.groundStrength)
                rim = look.ink.withAlphaComponent(look.contrast ? StatusGlyph.strongRim : StatusGlyph.rimStrength)
                water = Self.water(meter, look, letter)
                empty = Paint(text: text)
            }
        }

        init(pill meter: Meter, width: CGFloat, _ look: Look) {
            func name(in color: NSColor) -> NSAttributedString { NamePill.name(meter.caption, in: color) }
            style = .full
            isStale = meter.stale
            level = meter.fraction
            self.width = width
            text = name(in: look.ink)
            textX = NamePill.nameX(for: text.size().width, in: width)
            ground = nil
            rim = nil
            let clear = Paint(outline: look.ink.withAlphaComponent(look.contrast ? StatusGlyph.strongOutline : NamePill.outlineStrength), text: text)
            if meter.tone == .critical {
                let (used, left) = Self.critical(look, name)
                water = meter.remaining ? left : used
                empty = meter.remaining ? used : clear
            } else {
                water = Self.water(meter, look, name)
                empty = clear
            }
        }

        /// Red is the part that is used and white what is left, whichever way the level
        /// counts. The text is mostly out of reach of so little white; where it is not, it is
        /// red.
        private static func critical(_ look: Look, _ text: (NSColor) -> NSAttributedString) -> (used: Paint, left: Paint) {
            let red = look.resolve(Palette.pinRed), white = Palette.color(0xffffff)
            return (Paint(fill: red, text: text(white)), Paint(fill: white, text: text(red)))
        }

        private static func water(_ meter: Meter, _ look: Look, _ text: (NSColor) -> NSAttributedString) -> Paint {
            meter.isAhead ? Paint(fill: look.resolve(Palette.pinAmber), text: text(look.resolve(Palette.pinAmberText))) : Paint(fill: look.ink)
        }

        /// water: where the level is while it moves. nil: at rest.
        func draw(at x: CGFloat, water moving: PinFlow.Water?) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            let level = moving?.level ?? self.level, ripple = moving?.ripple ?? 0, phase = moving?.phase ?? 0
            context.saveGState()
            defer { context.restoreGState() }
            let pin: NSRect, wet: NSBezierPath
            switch style {
            case .compact:
                pin = NSRect(x: x, y: StatusGlyph.pinY, width: width, height: StatusGlyph.tileHeight)
                wet = Wave.fill(of: pin, upTo: pin.minY + level * pin.height, height: ripple, phase: phase)
                let shape = Path(roundedRect: pin, cornerRadius: StatusGlyph.tileRadius, style: .continuous).cgPath
                context.addPath(shape)
                context.clip()
                if let ground {
                    ground.setFill()
                    pin.fill(using: .sourceOver)
                }
                if let rim, abs(context.userSpaceToDeviceSpaceTransform.a) >= 2 {
                    // Twice as wide, because the outer half of the line is clipped away.
                    context.addPath(shape)
                    context.setLineWidth(2 * StatusGlyph.rimWidth)
                    context.setStrokeColor(rim.cgColor)
                    context.strokePath()
                }
            case .full:
                pin = NSRect(x: x, y: StatusGlyph.pinY, width: width, height: NamePill.height)
                wet = Wave.fill(of: pin, to: pin.minX + level * pin.width, height: ripple, phase: phase)
                NamePill.shape(in: pin).addClip()
            }
            let dry = NSBezierPath(rect: pin.insetBy(dx: -4, dy: -4))
            dry.append(wet)
            dry.windingRule = .evenOdd
            lay(water, on: pin, within: wet)
            lay(empty, on: pin, within: dry)
        }

        /// Draws the part of the pin that lies in the shape.
        private func lay(_ paint: Paint, on pin: NSRect, within shape: NSBezierPath) {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            shape.addClip()
            // Without a line fragment the origin is the baseline itself. draw(at:) starts
            // from the corner of the line, which it rounds, and set the text half a point high.
            let origin = NSRect(x: pin.minX + textX, y: pin.minY + NamePill.nameRise, width: 0, height: 0)
            func fill() {
                if let colour = paint.fill {
                    colour.setFill()
                    pin.fill(using: .sourceOver)
                }
                if let colour = paint.outline { NamePill.drawOutline(of: pin, color: colour) }
            }
            if let text = paint.text {
                fill()
                text.draw(with: origin, options: [])
            } else {
                // In a layer of its own, so that the text is erased from the fill and never
                // from the ground, or from what is behind the image: NSImage sees to that when
                // it draws itself, but its representation does not, and the system draws the
                // menu bar.
                StatusGlyph.layer(alpha: 1) { context in
                    fill()
                    context.setBlendMode(.destinationOut)
                    text.draw(with: origin, options: [])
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
