import AppKit

/// The pill with a name in it, as the system draws its battery: a solid block that is as
/// full as its level. A pinned limit is one in the full style (StatusGlyph), and so is the
/// refill on the Dynamic Island (IslandRefill). Both take its measures from here.
enum NamePill {
    static let height: CGFloat = 18
    /// A rounded rectangle, not a capsule.
    static let radius: CGFloat = 6
    /// The baseline of the name above the lower edge, which puts capitals 8.5 pt tall in the
    /// middle.
    static let nameRise: CGFloat = 5
    static let outlineStrength: CGFloat = 0.5
    private static let outlineWidth: CGFloat = 1
    /// What a pill adds to its name, half at each end, and the least it may be, which is
    /// what "5H" and "7D" take.
    private static let padding: CGFloat = 10
    private static let minimumWidth: CGFloat = 32
    private static let font = NSFont.systemFont(ofSize: 12, weight: .bold)
    /// The system font is spaced wider the smaller it is set. The design set the name at
    /// 24 px for a Retina display, with the spacing of that size, and its 50 pt pill is
    /// "Claude" as wide as that. This is the difference between the two sizes.
    private static let kern: CGFloat = -0.42

    static func name(_ text: String, in color: NSColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: font, .kern: kern, .foregroundColor: color])
    }

    /// How wide a pill is for a name of this width.
    static func width(for nameWidth: CGFloat) -> CGFloat {
        max(minimumWidth, (nameWidth + padding).rounded())
    }

    /// Where a name starts, from the left edge of its pill.
    static func nameX(for nameWidth: CGFloat, in width: CGFloat) -> CGFloat {
        ((width - nameWidth) / 2).rounded()
    }

    static func shape(in rect: NSRect) -> NSBezierPath {
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    }

    /// The edge of a pill where it is empty, all of it inside the pill.
    static func drawOutline(of rect: NSRect, color: NSColor) {
        let inset = outlineWidth / 2
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: inset, dy: inset), xRadius: radius - inset, yRadius: radius - inset)
        path.lineWidth = outlineWidth
        color.setStroke()
        path.stroke()
    }
}
