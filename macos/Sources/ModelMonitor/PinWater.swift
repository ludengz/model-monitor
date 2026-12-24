import AppKit

/// The edge of water, which rolls while the water moves.
enum Wave {
    private static let length: CGFloat = 16

    /// What is filled of a vessel lying on its side, from its left end up to x, the middle of
    /// the waves. They reach height to each side of it and roll up one wavelength for each
    /// whole phase.
    static func fill(of vessel: NSRect, to x: CGFloat, height: CGFloat, phase: Double) -> NSBezierPath {
        let left = vessel.minX - 1
        guard height > 0 else { return NSBezierPath(rect: NSRect(x: left, y: vessel.minY, width: max(0, x - left), height: vessel.height)) }
        let path = NSBezierPath()
        path.move(to: NSPoint(x: left, y: vessel.maxY))
        for step in 0...Int(vessel.height) * 2 {
            let down = CGFloat(step) / 2
            let angle = 2 * CGFloat.pi * (down / length + CGFloat(phase.truncatingRemainder(dividingBy: 1)))
            path.line(to: NSPoint(x: max(left, x + height * sin(angle)), y: vessel.maxY - down))
        }
        path.line(to: NSPoint(x: left, y: vessel.minY))
        path.close()
        return path
    }

    /// The same for a vessel that stands upright, filled from below up to y: the one lying on
    /// its side, mirrored in the diagonal.
    static func fill(of vessel: NSRect, upTo y: CGFloat, height: CGFloat, phase: Double) -> NSBezierPath {
        let lying = NSRect(x: vessel.minY, y: vessel.minX, width: vessel.height, height: vessel.width)
        let path = fill(of: lying, to: y, height: height, phase: phase)
        path.transform(using: AffineTransform(m11: 0, m12: 1, m21: 1, m22: 0, tX: 0, tY: 0))
        return path
    }
}

/// The water in the pinned limits of the menu bar on its way from one reading to the next: it
/// runs to the new level and comes to rest. Like RefillTimeline it holds no state, so any
/// moment can be drawn, tested and saved by itself.
struct PinFlow: Equatable {
    /// One pinned limit in motion.
    struct Water: Equatable {
        /// How full it is, as a share of its length.
        var level: CGFloat
        /// How high its waves are, in points.
        var ripple: CGFloat
        /// How far they have rolled, in wavelengths.
        var phase: Double
    }

    private struct Way: Equatable {
        var from: CGFloat
        var to: CGFloat
    }

    static let duration: TimeInterval = 1.4
    private static let height: CGFloat = 1.5
    /// nil: one whose level stays where it is, and which keeps still.
    private let ways: [Way?]

    /// levels: how full each is now, by its letter or name. One that is new fills up from
    /// empty, and so do all of them when the style changes.
    /// nil when no level moves by as much as shows.
    init?(from levels: [String: CGFloat], to content: StatusGlyph.Content) {
        guard content.isCaptioned else { return nil }
        ways = content.meters.map { meter in
            let way = Way(from: levels[meter.caption] ?? 0, to: meter.fraction)
            return abs(way.to - way.from) < 0.001 ? nil : way
        }
        if ways.allSatisfy({ $0 == nil }) { return nil }
    }

    /// One for each pinned limit. nil: it is at rest.
    func water(at time: TimeInterval) -> [Water?] {
        guard time < Self.duration else { return ways.map { _ in nil } }
        let time = max(0, time)
        // Quick at first and then settling, with the waves going down as it arrives.
        let way = CGFloat(1 - pow(1 - time / Self.duration, 3))
        let calming = CGFloat(min(1, max(0, (time - 0.4) / (Self.duration - 0.4))))
        let ripple = Self.height * CGFloat(min(1, time / 0.15)) * (1 - calming * calming * (3 - 2 * calming))
        return ways.map { $0.map { Water(level: $0.from + ($0.to - $0.from) * way, ripple: ripple, phase: time * 1.2) } }
    }
}

/// Plays a PinFlow whenever a reading moves a level. Between readings nothing runs: an idle
/// menu bar item must not be drawn.
final class PinWater {
    private static let framesPerSecond: Double = 30
    /// How full each pinned limit is on screen, by its letter or name.
    private var levels: [String: CGFloat] = [:]
    private var timer: Timer?

    /// Shows a content that is not on screen yet. draw is called with the water of each
    /// moment, and last, or at once when nothing moves, with nil for the picture at rest.
    func show(_ content: StatusGlyph.Content, moves: Bool = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, draw: @escaping ([PinFlow.Water?]?) -> Void) {
        stop()
        let pins = content.isCaptioned ? content.meters : []
        let captions = pins.map(\.caption)
        let rest = Dictionary(zip(captions, pins.map(\.fraction)), uniquingKeysWith: { first, _ in first })
        let flow = moves ? PinFlow(from: levels, to: content) : nil
        levels = rest
        guard let flow else { return draw(nil) }
        let start = ProcessInfo.processInfo.systemUptime
        func step() {
            let time = ProcessInfo.processInfo.systemUptime - start
            guard time < PinFlow.duration else {
                stop()
                levels = rest
                return draw(nil)
            }
            let water = flow.water(at: time)
            // Where it is now is where the next reading finds it, should one come meanwhile.
            for (caption, water) in zip(captions, water) { levels[caption] = water?.level ?? rest[caption] }
            draw(water)
        }
        let timer = Timer(timeInterval: 1 / Self.framesPerSecond, repeats: true) { _ in step() }
        // .common: the menu is open when the way of counting is changed in it.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        step()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}
