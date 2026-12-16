import AppKit
import ModelMonitorCore

/// The Dynamic Island of a screen, found by what AppKit reports of its top edge.
struct IslandPlace: Equatable {
    let shape: IslandShape
    /// The middle of the island and its lower edge, in screen coordinates.
    let centre: CGFloat
    let bottom: CGFloat
    let display: CGDirectDisplayID

    /// An island leaves a gap of 59 pt between the two free areas beside it. The notch of
    /// earlier models, which grows out of the edge of the screen, leaves about 185 pt and
    /// is not drawn on.
    private static let gaps: ClosedRange<CGFloat> = 30...110

    init?(frame: NSRect, safeTop: CGFloat, left: NSRect?, right: NSRect?, display: CGDirectDisplayID = kCGNullDirectDisplay) {
        guard safeTop > 0, let left, let right, Self.gaps.contains(right.minX - left.maxX) else { return nil }
        shape = IslandShape(gap: right.minX - left.maxX)
        centre = (left.maxX + right.minX) / 2
        // The safe area ends half a point below the island.
        bottom = frame.maxY - safeTop + 0.5
        self.display = display
    }

    /// nil when no connected screen has an island, as with the lid closed.
    static func current() -> IslandPlace? {
        NSScreen.screens.lazy.compactMap { screen in
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return IslandPlace(
                frame: screen.frame, safeTop: screen.safeAreaInsets.top, left: screen.auxiliaryTopLeftArea, right: screen.auxiliaryTopRightArea,
                display: number?.uint32Value ?? kCGNullDirectDisplay
            )
        }.first
    }

    /// Where the open island goes.
    func frame(for size: NSSize) -> NSRect {
        NSRect(x: centre - size.width / 2, y: bottom, width: size.width, height: size.height)
    }

    /// Whether anybody could see it: the screen is on and not locked.
    var isVisible: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool != true && CGDisplayIsAsleep(display) == 0
    }
}

/// Plays a refill on the Dynamic Island, in a window of the app's own that lies over the
/// island for those seconds and lets every click through.
///
/// It is not a Live Activity. macOS takes all of those off the menu bar while a menu bar
/// manager hides items with a visibility restriction, and an animation in one is limited
/// to what the system plays between two updates.
final class IslandPanel {
    private var panel: NSPanel?

    var isPlaying: Bool { panel != nil }

    /// Whether a refill would be seen if it started now: there is an island, somebody can
    /// see it, and nothing is playing on it.
    var isReady: Bool { !isPlaying && IslandPlace.current()?.isVisible == true }

    /// Starts from the beginning. False when there is no island to play on.
    @discardableResult
    func play(_ refill: Refill, announces: Bool) -> Bool {
        stop()
        guard let place = IslandPlace.current(), place.isVisible else { return false }
        let timeline = RefillTimeline(level: CGFloat(refill.level), announces: announces, isStill: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let drawing = IslandRefill(name: refill.name, timeline: timeline, shape: place.shape)
        let panel = Panel(contentRect: place.frame(for: drawing.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        // Just above the menu bar, whose window the system's own island is drawn in, and
        // below open menus.
        panel.level = NSWindow.Level(rawValue: 27)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // The notification says the same in words.
        panel.setAccessibilityElement(false)
        let view = IslandView(drawing) { [weak self] in self?.stop() }
        panel.contentView = view
        self.panel = panel
        panel.orderFrontRegardless()
        view.start()
        return true
    }

    func stop() {
        (panel?.contentView as? IslandView)?.stop()
        panel?.orderOut(nil)
        panel = nil
    }

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        // A window is otherwise moved down until it is clear of the menu bar.
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }
}

/// Draws the refill as of now, once for every frame the screen shows.
private final class IslandView: NSView {
    private let drawing: IslandRefill
    private let finished: () -> Void
    private var started: CFTimeInterval = 0
    private var clock: AnyObject?

    init(_ drawing: IslandRefill, finished: @escaping () -> Void) {
        self.drawing = drawing
        self.finished = finished
        super.init(frame: NSRect(origin: .zero, size: drawing.size))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func start() {
        started = CACurrentMediaTime()
        if #available(macOS 14.0, *) {
            let link = displayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            clock = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
            RunLoop.main.add(timer, forMode: .common)
            clock = timer
        }
    }

    /// Either clock holds on to the view until it is told to stop.
    func stop() {
        if #available(macOS 14.0, *) { (clock as? CADisplayLink)?.invalidate() }
        (clock as? Timer)?.invalidate()
        clock = nil
    }

    private var elapsed: TimeInterval { CACurrentMediaTime() - started }

    @objc private func tick() {
        if elapsed < drawing.timeline.end { needsDisplay = true } else { finished() }
    }

    override func draw(_ dirtyRect: NSRect) {
        drawing.draw(at: elapsed)
    }
}
