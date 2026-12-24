import AppKit
import ModelMonitorCore

/// When everything in the refill happens, in seconds from its start, and how it looks at
/// any moment. It holds no state: the same time is always the same picture, so a frame
/// can be drawn, tested and saved without playing the ones before it.
struct RefillTimeline: Equatable {
    /// How far the pill fills.
    let level: CGFloat
    /// Whether it says at the end that the limit has reset. A refill that is only tried
    /// out has not, and keeps its bolt.
    let announces: Bool
    /// For Reduce Motion: the filled pill and the word, with nothing moving.
    let isStill: Bool

    /// The island opens, and the pill starts to fill.
    static let opening: TimeInterval = 0.5
    /// It stays after filling, and then closes.
    static let holding: TimeInterval = 2
    static let closing: TimeInterval = 0.5
    private static let stillDuration: TimeInterval = 3

    /// A full pill takes five seconds. A lower level takes less, because what is poured
    /// should run as fast, but no less than two, or there is little to see.
    static func pouring(to level: CGFloat) -> TimeInterval {
        max(2, 5 * TimeInterval(level))
    }

    init(level: CGFloat, announces: Bool, isStill: Bool = false) {
        self.level = min(1, max(0, level))
        self.announces = announces
        self.isStill = isStill
    }

    /// The pill is filled.
    var filled: TimeInterval { Self.opening + Self.pouring(to: level) }
    /// The island starts to close.
    var closes: TimeInterval { filled + Self.holding }
    var end: TimeInterval { isStill ? Self.stillDuration : closes + Self.closing }

    /// One of the stars around the filled pill.
    struct Burst: Equatable {
        var scale: CGFloat
        /// In degrees.
        var turn: CGFloat
        var strength: CGFloat
    }

    struct Frame: Equatable {
        /// 0: the island at rest. 1: open.
        var open: CGFloat = 1
        /// How strongly the pill, the bolt and the word are drawn.
        var pill: CGFloat = 1
        var bolt: CGFloat = 0
        var word: CGFloat = 0
        /// How much of the way to its level the potion has come.
        var poured: CGFloat = 1
        /// The seconds its waves and bubbles have been moving. nil: they are still, and
        /// its edge is straight.
        var motion: TimeInterval?
        /// The sparkles ahead of the potion.
        var sparkle: CGFloat = 0
        /// The light around the pill: 1 once it is filled.
        var glow: CGFloat = 1
        /// How far that light is in its flash.
        var flash: CGFloat = 0
        /// How far the band of light has crossed the pill. nil: it is not there.
        var shine: CGFloat?
        var bursts: [Burst] = []
    }

    func frame(at time: TimeInterval) -> Frame {
        guard !isStill else {
            let shown = Self.ramp(time, 0, 0.2) * (1 - Self.ramp(time, end - 0.2, end))
            return Frame(open: shown, pill: shown, bolt: announces ? 0 : shown, word: announces ? shown : 0)
        }
        // Gone by the time the closing island would cut it, which is fast at first.
        let leaving = 1 - Self.ramp(time, closes - 0.2, closes + 0.03)
        let poured = Self.ramp(time, Self.opening, filled)
        var frame = Frame()
        frame.open = time < closes ? Self.spring(time / Self.opening) : 1 - Self.spring((time - closes) / Self.closing)
        frame.pill = Self.ramp(time, 0.1, 0.4) * leaving
        let bolt = Self.ramp(time, 0.2, 0.5)
        frame.bolt = bolt * (announces ? 1 - Self.ramp(time, filled, filled + 0.2) : leaving)
        frame.word = announces ? Self.ramp(time, filled + 0.1, filled + 0.4) * leaving : 0
        frame.poured = poured
        frame.motion = max(0, time)
        frame.sparkle = Self.ramp(time, Self.opening + 0.1, Self.opening + 0.5) * (1 - Self.ramp(time, filled - 0.5, filled - 0.1))
        frame.glow = poured
        frame.flash = Self.smooth(Self.ramp(time, filled, filled + 0.4)) * (1 - Self.smooth(Self.ramp(time, filled + 0.4, filled + 1.2)))
        let crossing = (time - filled) / 0.7
        if (0...1).contains(crossing) { frame.shine = CGFloat(crossing * crossing) }
        frame.bursts = [0, 0.12, 0.22].map { delay in
            let age = time - filled - delay
            let grown = Self.smooth(Self.ramp(age, 0, 0.4)), gone = Self.smooth(Self.ramp(age, 0.4, 1.1))
            return Burst(scale: grown - 0.8 * gone, turn: 20 * grown + 25 * gone, strength: grown * (1 - gone))
        }
        return frame
    }

    /// 0 before start, 1 after end, and evenly between.
    private static func ramp(_ time: TimeInterval, _ start: TimeInterval, _ end: TimeInterval) -> CGFloat {
        CGFloat(min(1, max(0, (time - start) / (end - start))))
    }

    private static func smooth(_ x: CGFloat) -> CGFloat { x * x * (3 - 2 * x) }

    /// cubic-bezier(0.2, 0.8, 0.2, 1): quick at first, then settling.
    static func spring(_ x: Double) -> CGFloat {
        guard x > 0 else { return 0 }
        guard x < 1 else { return 1 }
        func curve(_ t: Double, _ a: Double, _ b: Double) -> Double {
            3 * (1 - t) * (1 - t) * t * a + 3 * (1 - t) * t * t * b + t * t * t
        }
        var low = 0.0, high = 1.0
        for _ in 0..<24 {
            let middle = (low + high) / 2
            if curve(middle, 0.2, 0.2) < x { low = middle } else { high = middle }
        }
        return CGFloat(curve(low, 0.8, 1))
    }
}

/// Where the Dynamic Island is and how it opens, in points. A Mac's is a hole in the
/// screen: nothing can be drawn between the two sides, and black drawn around it makes it
/// look larger.
struct IslandShape: Equatable {
    /// The part of the width that is behind the camera housing, with its margins.
    let gap: CGFloat
    /// The island as the system draws it when nothing uses it.
    var rest: NSSize { NSSize(width: gap - 1, height: (gap - 1) * Self.restHeight / Self.restWidth) }
    /// As tall as the system makes it when something does. The lower edge stays where it
    /// is and the upper one rises, which leaves the same room above and below it in the
    /// menu bar.
    var height: CGFloat { (rest.height * Self.openHeight / Self.restHeight * 2).rounded() / 2 }

    // Measured on a 16-inch MacBook Pro (Mac17,10) at 1736 x 1133: at rest 58 x 31, and
    // 34 tall in use. Other resolutions show the same hole in other numbers of points.
    private static let restWidth: CGFloat = 58
    private static let restHeight: CGFloat = 31
    private static let openHeight: CGFloat = 34
}

/// A limit that fills up again, drawn on the Dynamic Island: a pill with its name in it to
/// the left of the camera, filling with a green potion, and to the right a bolt, then the
/// word that it has reset.
///
/// Design 6a ("Menu Bar Glyphs" on claude.ai). Its numbers are for a picture at twice the
/// size; here they are halved. The pill is the one that pinned limits had in the menu bar
/// before they became tiles. Here there is room for the name, which a tile has not.
struct IslandRefill {
    let timeline: RefillTimeline
    let shape: IslandShape
    /// The open island.
    let size: NSSize
    private let white: NSAttributedString
    private let black: NSAttributedString
    private let word: NSAttributedString
    private let wordBounds: NSRect
    private let pillSize: NSSize
    private let nameX: CGFloat
    /// Each side of the camera, and the middle of it, where its content is centred.
    private let side: CGFloat

    private static let pillHeight: CGFloat = 18
    /// A rounded rectangle, not a capsule.
    private static let pillRadius: CGFloat = 6
    private static let outlineWidth: CGFloat = 1
    private static let outlineStrength: CGFloat = 0.5
    /// What the pill adds to its name, half at each end, and the least it may be.
    private static let pillPadding: CGFloat = 10
    private static let minimumPillWidth: CGFloat = 32
    private static let nameFont = NSFont.systemFont(ofSize: 12, weight: .bold)
    /// The system font is spaced wider the smaller it is set. The design set the name at
    /// 24 px for a Retina display, with the spacing of that size, and its 50 pt pill is
    /// "Claude" as wide as that. This is the difference between the two sizes.
    private static let nameKern: CGFloat = -0.42
    /// The baseline of the name above the lower edge of the pill, which puts capitals
    /// 8.5 pt tall in the middle.
    private static let nameRise: CGFloat = 5

    private static let minimumSide: CGFloat = 62
    private static let sidePadding: CGFloat = 16
    static let green = Palette.color(0x30d158)
    private static let flashGreen = Palette.color(0x78ffa0)
    private static let star = Palette.color(0xeafff0)
    private static let potion = NSGradient(colorsAndLocations: (Palette.color(0xa8ffbf), 0), (Palette.color(0x4fe37a), 0.24), (green, 0.55), (Palette.color(0x1cab44), 1))!

    /// The island speaks the Mac's language as far as it knows it: the app is in English,
    /// and this one word was designed in Chinese.
    static func word(languages: [String] = Locale.preferredLanguages) -> String {
        languages.contains { $0.hasPrefix("zh") } ? "已重置" : "Reset"
    }

    init(name: String, timeline: RefillTimeline, shape: IslandShape, word text: String = IslandRefill.word()) {
        self.timeline = timeline
        self.shape = shape
        func set(in color: NSColor) -> NSAttributedString {
            NSAttributedString(string: name, attributes: [.font: Self.nameFont, .kern: Self.nameKern, .foregroundColor: color])
        }
        white = set(in: .white)
        black = set(in: .black)
        word = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white])
        // The glyphs themselves: the line is taller for a fallback font, and centring the
        // line set Chinese high.
        wordBounds = CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(word), .useGlyphPathBounds)
        let nameWidth = white.size().width
        pillSize = NSSize(width: max(Self.minimumPillWidth, (nameWidth + Self.pillPadding).rounded()), height: Self.pillHeight)
        nameX = ((pillSize.width - nameWidth) / 2).rounded()
        side = max(Self.minimumSide, (max(pillSize.width, wordBounds.width) + Self.sidePadding).rounded(.up))
        size = NSSize(width: shape.gap + 2 * side, height: shape.height)
    }

    /// The pill within the open island.
    var pillRect: NSRect {
        NSRect(x: ((side - pillSize.width) / 2).rounded(), y: (size.height - pillSize.height) / 2, width: pillSize.width, height: pillSize.height)
    }

    /// The black island at a moment, within the open one.
    func outline(_ frame: RefillTimeline.Frame) -> NSRect {
        // Half a point inside the island at rest, so that nothing shows around it when
        // this is put over it.
        let rest = NSSize(width: shape.rest.width - 1, height: shape.rest.height - 1)
        let width = rest.width + (size.width - rest.width) * frame.open
        let height = rest.height + (size.height - rest.height) * frame.open
        return NSRect(x: (size.width - width) / 2, y: 0.5 * (1 - frame.open), width: width, height: height)
    }

    func draw(at time: TimeInterval) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let frame = timeline.frame(at: time)
        let island = outline(frame)
        context.saveGState()
        defer { context.restoreGState() }
        NSBezierPath(roundedRect: island, xRadius: island.height / 2, yRadius: island.height / 2).addClip()
        NSColor.black.setFill()
        island.fill()
        if frame.pill > 0 { layer(context, alpha: frame.pill) { drawPill(frame, in: context) } }
        let centre = NSPoint(x: size.width - side / 2, y: size.height / 2)
        if frame.bolt > 0 { drawBolt(at: centre, alpha: frame.bolt) }
        if frame.word > 0 {
            layer(context, alpha: frame.word) {
                // Without a line fragment the origin is the baseline.
                let origin = NSPoint(x: centre.x - wordBounds.midX, y: centre.y - wordBounds.midY)
                word.draw(with: NSRect(origin: origin, size: .zero), options: [])
            }
        }
    }

    // MARK: The pill

    private func drawPill(_ frame: RefillTimeline.Frame, in context: CGContext) {
        let pill = pillRect
        let radius = Self.pillRadius
        let shape = NSBezierPath(roundedRect: pill, xRadius: radius, yRadius: radius)

        drawGlow(frame, around: shape, in: context)
        drawOutline(of: pill)
        // The name is white, and black where the potion covers it.
        let baseline = NSRect(x: pill.minX + nameX, y: pill.minY + Self.nameRise, width: 0, height: 0)
        white.draw(with: baseline, options: [])

        context.saveGState()
        shape.addClip()
        let level = front(frame, in: pill)
        if let motion = frame.motion {
            // A second wave behind the first, a little ahead of it and rolling the other way.
            Self.green.withAlphaComponent(0.45).setFill()
            potion(in: pill, to: level + 3 * min(1, frame.poured * 6), phase: -motion / 1.4).fill()
        }
        context.saveGState()
        potion(in: pill, to: level, phase: frame.motion).addClip()
        Self.potion.draw(in: pill, angle: -90)
        if let motion = frame.motion { drawBubbles(motion, in: pill) }
        black.draw(with: baseline, options: [])
        context.restoreGState()
        if frame.sparkle > 0, let motion = frame.motion { drawSparkles(motion, at: level, strength: frame.sparkle, in: pill) }
        // Light on the glass, over the potion.
        NSColor.white.withAlphaComponent(0.4).setFill()
        NSBezierPath(roundedRect: NSRect(x: pill.minX + 3.5, y: pill.maxY - 2.5, width: 10, height: 1), xRadius: 0.5, yRadius: 0.5).fill()
        if let shine = frame.shine { drawShine(shine, across: pill, in: context) }
        context.restoreGState()

        // Around the pill: above its left end, where the round end of the island leaves
        // room for it, below its right end, and above.
        let places: [(x: CGFloat, y: CGFloat, size: CGFloat)] = [(0.5, 2.75, 5.5), (pill.width + 2.75, -15.25, 4.5), (pill.width * 0.71, 3.75, 3.5)]
        for (burst, place) in zip(frame.bursts, places) where burst.strength > 0 {
            drawStar(at: NSPoint(x: pill.minX + place.x, y: pill.maxY + place.y), size: place.size * burst.scale, turn: burst.turn, strength: burst.strength)
        }
    }

    /// The edge of the pill where it is empty, all of it inside the pill.
    private func drawOutline(of pill: NSRect) {
        let inset = Self.outlineWidth / 2
        let path = NSBezierPath(roundedRect: pill.insetBy(dx: inset, dy: inset), xRadius: Self.pillRadius - inset, yRadius: Self.pillRadius - inset)
        path.lineWidth = Self.outlineWidth
        NSColor.white.withAlphaComponent(Self.outlineStrength).setStroke()
        path.stroke()
    }

    private static let amplitude: CGFloat = 1.5

    /// Where the edge of the potion is, in the middle of its waves.
    private func front(_ frame: RefillTimeline.Frame, in pill: NSRect) -> CGFloat {
        // It starts with the crests outside the pill, and a full pill has the troughs
        // outside it too.
        let start = -Self.amplitude
        let target = timeline.level >= 1 ? pill.width + Self.amplitude : timeline.level * pill.width
        return pill.minX + start + (target - start) * frame.poured
    }

    /// The potion from the left end of the pill up to x. Its edge is a wave that rolls up
    /// one wavelength for each whole phase. nil: a straight edge.
    private func potion(in pill: NSRect, to x: CGFloat, phase: Double?) -> NSBezierPath {
        Wave.fill(of: pill, to: x, height: phase == nil ? 0 : Self.amplitude, phase: phase ?? 0)
    }

    private func drawGlow(_ frame: RefillTimeline.Frame, around shape: NSBezierPath, in context: CGContext) {
        // As bright as the pill is full: the last of it is as far as its level goes.
        let filled = frame.glow * timeline.level
        let radius = 6 * filled + (11 - 6 * filled) * frame.flash
        guard radius > 0 else { return }
        let colour = Self.green.blended(withFraction: frame.flash, of: Self.flashGreen) ?? Self.green
        context.saveGState()
        context.setShadow(offset: .zero, blur: radius, color: colour.withAlphaComponent(0.6 * filled + (0.95 - 0.6 * filled) * frame.flash).cgColor)
        NSColor.black.setFill()
        shape.fill()
        context.restoreGState()
    }

    /// Rising through the potion: a place along the pill, a size, the seconds one trip
    /// takes and how far into it this one starts.
    private static let bubbles: [(x: CGFloat, size: CGFloat, trip: Double, offset: Double)] = [
        (0.15, 2.5, 1.5, 0.2), (0.28, 1.5, 1.1, 0.7), (0.5, 2.5, 1.7, 1.1), (0.66, 2, 1.3, 0.4), (0.86, 2.5, 1.6, 0.9), (0.94, 1.5, 1.2, 0.1),
    ]

    private func drawBubbles(_ motion: TimeInterval, in pill: NSRect) {
        for bubble in Self.bubbles {
            let way = CGFloat(((motion + bubble.offset) / bubble.trip).truncatingRemainder(dividingBy: 1))
            let strength = min(1, way / 0.12, (1 - way) / 0.14)
            let sway = 1 - abs(way * 2 - 1)
            let rect = NSRect(x: pill.minX + pill.width * bubble.x - bubble.size / 2 + sway, y: pill.minY + 1 - bubble.size + way * (pill.height + 2.5), width: bubble.size, height: bubble.size)
            NSColor.white.withAlphaComponent(0.28 * strength).setFill()
            NSBezierPath(ovalIn: rect).fill()
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.25, dy: 0.25))
            ring.lineWidth = 0.5
            NSColor.white.withAlphaComponent(0.9 * strength).setStroke()
            ring.stroke()
        }
    }

    private func drawSparkles(_ motion: TimeInterval, at front: CGFloat, strength: CGFloat, in pill: NSRect) {
        let sparkles: [(x: CGFloat, down: CGFloat, size: CGFloat, period: Double, offset: Double)] = [(2.5, 3.5, 4, 0.9, 0), (4, 11.5, 3, 1.2, 0.5)]
        for sparkle in sparkles {
            let twinkle = (1 - cos(2 * CGFloat.pi * CGFloat((motion + sparkle.offset) / sparkle.period))) / 2
            drawStar(at: NSPoint(x: front + sparkle.x, y: pill.maxY - sparkle.down), size: sparkle.size * (0.3 + 0.7 * twinkle), strength: strength * (0.15 + 0.85 * twinkle))
        }
    }

    private func drawShine(_ crossed: CGFloat, across pill: NSRect, in context: CGContext) {
        let width: CGFloat = 10
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: pill.minX - 20 + (pill.width + 30) * crossed, y: pill.midY)
        context.concatenate(CGAffineTransform(a: 1, b: 0, c: tan(20 * .pi / 180), d: 1, tx: 0, ty: 0))
        let clear = NSColor.white.withAlphaComponent(0)
        NSGradient(colors: [clear, NSColor.white.withAlphaComponent(0.85), clear])?.draw(in: NSRect(x: 0, y: -pill.height, width: width, height: pill.height * 2), angle: 0)
    }

    private func drawStar(at centre: NSPoint, size: CGFloat, turn: CGFloat = 0, strength: CGFloat) {
        guard size > 0 else { return }
        let path = NSBezierPath()
        for point in 0..<8 {
            let reach = point.isMultiple(of: 2) ? size / 2 : size * 0.156
            let angle = (CGFloat(point) * 45 + 90 - turn) * .pi / 180
            let corner = NSPoint(x: centre.x + reach * cos(angle), y: centre.y + reach * sin(angle))
            if point == 0 { path.move(to: corner) } else { path.line(to: corner) }
        }
        path.close()
        Self.star.withAlphaComponent(strength).setFill()
        path.fill()
    }

    // MARK: The other side

    private static let bolt: NSImage? = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular).applying(.init(paletteColors: [green])))

    private func drawBolt(at centre: NSPoint, alpha: CGFloat) {
        guard let bolt = Self.bolt else { return }
        let rect = NSRect(x: centre.x - bolt.size.width / 2, y: centre.y - bolt.size.height / 2, width: bolt.size.width, height: bolt.size.height)
        bolt.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha)
    }

    /// Draws by itself first, and then as one piece over what is there.
    private func layer(_ context: CGContext, alpha: CGFloat, _ drawing: () -> Void) {
        guard alpha < 1 else { return drawing() }
        context.saveGState()
        context.setAlpha(alpha)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        drawing()
        context.endTransparencyLayer()
        context.restoreGState()
    }
}
