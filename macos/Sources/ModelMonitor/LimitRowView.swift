import AppKit
import ModelMonitorCore

/// One usage limit in the menu: provider, period, level bar with its pace mark and
/// the value, over the reset countdown and the forecast. Clicking it pins the limit
/// to the menu bar.
final class LimitRowView: NSView {
    static let width: CGFloat = 320
    static let height: CGFloat = 40

    struct Content: Equatable {
        var item: MenuBarView.Item
        /// The provider's name. Every row carries it: each row is a choice by itself,
        /// and a provider's second limit without a name reads as belonging to nothing.
        var provider: String
        var staleAge: String
        /// The values count down ("left"), so a bar is all one colour.
        var remaining: Bool

        /// One row per limit, in the order the menu lists them.
        static func rows(of view: MenuBarView) -> [Content] {
            view.groups.flatMap { group in
                group.items.map { Content(item: $0, provider: group.name, staleAge: group.staleAge, remaining: view.remaining) }
            }
        }
    }

    var content: Content {
        didSet {
            guard content != oldValue else { return }
            needsDisplay = true
            describe()
        }
    }
    /// Draws the hover highlight without a menu, for rendered previews.
    var previewHighlighted = false

    init(content: Content) {
        self.content = content
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: Self.height))
        // A menu made wider by a long title stretches the row with it.
        autoresizingMask = [.width]
        describe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // A view-based menu item gets no click handling from the menu: end tracking and
    // send the item's own action, as a click on a standard item would.
    override func mouseUp(with event: NSEvent) {
        guard let item = enclosingMenuItem, let menu = item.menu, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        menu.cancelTracking()
        menu.performActionForItem(at: menu.index(of: item))
    }

    private func describe() {
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        let state = content.item.pinned ? ", pinned to the menu bar" : content.item.shown ? ", shown in the menu bar" : ""
        setAccessibilityLabel(content.item.spoken + state)
    }

    // Column edges, in points from the left.
    private enum Column {
        static let mark: CGFloat = 10
        static let provider: CGFloat = 26
        static let period: CGFloat = 78
        static let bar: CGFloat = 102
        static let valueWidth: CGFloat = 40
        static let trailing: CGFloat = 14
    }

    override func draw(_ dirtyRect: NSRect) {
        let item = content.item
        if previewHighlighted || enclosingMenuItem?.isHighlighted == true {
            // A neutral highlight: the accent colour would fight the bar's own colours.
            NSColor.labelColor.withAlphaComponent(0.09).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 7, yRadius: 7).fill()
        }
        drawMark(item)

        // A stale row keeps its last reading, faded; only the note that says so stays crisp.
        let fade: CGFloat = item.stale ? 0.5 : 1
        let primary = Self.faded(.labelColor, fade)
        let secondary = Self.faded(.secondaryLabelColor, fade)
        let right = bounds.width - Column.trailing

        draw(content.provider, at: NSPoint(x: Column.provider, y: 5), font: .systemFont(ofSize: 13, weight: .medium), color: primary)
        draw(item.period, at: NSPoint(x: Column.period, y: 7), font: .systemFont(ofSize: 11, weight: .semibold), color: secondary)
        let valueColor = item.tone == .critical ? Self.faded(Palette.red, fade) : primary
        draw(item.value, rightEdge: right, y: 5, font: .monospacedDigitSystemFont(ofSize: 13, weight: .semibold), color: valueColor)
        drawBar(item, in: NSRect(x: Column.bar, y: 11, width: right - Column.valueWidth - 6 - Column.bar, height: 5), fade: fade)

        let small = NSFont.systemFont(ofSize: 11)
        let note = trailingNote(item)
        let noteWidth = draw(note.text, rightEdge: right, y: 22, font: small, color: note.color)
        draw(item.reset, at: NSPoint(x: Column.bar, y: 22), font: small, color: secondary,
             maxWidth: right - Column.bar - noteWidth - (noteWidth > 0 ? 10 : 0))
    }

    /// A colour at a share of its own opacity. The system's label colours carry their
    /// dimness in their alpha, which withAlphaComponent alone would overwrite. Called
    /// while drawing, so a dynamic colour resolves for the appearance being drawn.
    private static func faded(_ color: NSColor, _ fade: CGFloat) -> NSColor {
        guard fade < 1, let resolved = color.usingColorSpace(.sRGB) else { return color }
        return resolved.withAlphaComponent(resolved.alphaComponent * fade)
    }

    /// The right-hand note under the bar: how old a stale reading is, else the forecast.
    private func trailingNote(_ item: MenuBarView.Item) -> (text: String, color: NSColor) {
        if item.stale {
            return (content.staleAge.isEmpty ? "stale" : "stale · \(content.staleAge)", Palette.amber)
        }
        switch item.forecastTone {
        case .critical: return (item.forecast, Palette.red)
        case .warn: return (item.forecast, Palette.amber)
        default: return (item.forecast, .secondaryLabelColor)
        }
    }

    /// A check for the pinned limit; a dot for the one the menu bar chose by itself.
    private func drawMark(_ item: MenuBarView.Item) {
        if item.pinned {
            let check = NSBezierPath()
            check.move(to: NSPoint(x: Column.mark, y: 13.5))
            check.line(to: NSPoint(x: Column.mark + 3.2, y: 16.8))
            check.line(to: NSPoint(x: Column.mark + 9, y: 9.6))
            check.lineWidth = 1.7
            check.lineCapStyle = .round
            check.lineJoinStyle = .round
            NSColor.labelColor.setStroke()
            check.stroke()
        } else if item.shown {
            NSColor.secondaryLabelColor.setFill()
            NSBezierPath(ovalIn: NSRect(x: Column.mark + 2.5, y: 11, width: 5, height: 5)).fill()
        }
    }

    private func drawBar(_ item: MenuBarView.Item, in rect: NSRect, fade: CGFloat) {
        let fraction = CGFloat(item.fraction)
        // To the whole point, which keeps the 2 pt mark sharp on a display of one pixel
        // a point.
        let paceX = item.pace.map { StatusGlyph.markX(in: rect, pace: CGFloat($0), gap: 1.5, step: 1) }
        let track = NSColor.labelColor.withAlphaComponent(0.13)
        let tone: NSColor = item.tone == .critical ? Palette.red : item.tone == .warn ? Palette.amber : Palette.blue
        let fillEnd = rect.minX + rect.width * fraction

        if !content.remaining, item.tone != .critical, let paceX, fillEnd > paceX {
            // Counting up, the part past the pace mark is usage the window has not yet
            // earned: blue up to the mark, amber beyond it.
            StatusGlyph.level(in: rect, fraction: fraction, paceX: paceX, track: track, fill: Self.faded(Palette.amber, fade), gap: 1.5)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: NSRect(x: rect.minX - 1, y: rect.minY - 1, width: paceX - 2 - rect.minX + 1, height: rect.height + 2)).addClip()
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).addClip()
            Self.faded(Palette.blue, fade).setFill()
            NSBezierPath(rect: rect).fill()
            NSGraphicsContext.restoreGraphicsState()
        } else {
            StatusGlyph.level(in: rect, fraction: fraction, paceX: paceX, track: track, fill: Self.faded(tone, fade), gap: 1.5)
        }
        if let paceX {
            primaryInk(fade).setFill()
            NSBezierPath(roundedRect: NSRect(x: paceX - 1, y: rect.minY - 2.5, width: 2, height: rect.height + 5), xRadius: 1, yRadius: 1).fill()
        }
    }

    private func primaryInk(_ fade: CGFloat) -> NSColor { Self.faded(.labelColor, fade) }

    private func draw(_ text: String, at point: NSPoint, font: NSFont, color: NSColor, maxWidth: CGFloat = .greatestFiniteMagnitude) {
        guard !text.isEmpty, maxWidth > 12 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        let size = string.size()
        string.draw(with: NSRect(x: point.x, y: point.y, width: min(ceil(size.width), maxWidth), height: ceil(size.height)), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    @discardableResult
    private func draw(_ text: String, rightEdge: CGFloat, y: CGFloat, font: NSFont, color: NSColor) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let width = ceil(string.size().width)
        string.draw(at: NSPoint(x: rightEdge - width, y: y))
        return width
    }
}
