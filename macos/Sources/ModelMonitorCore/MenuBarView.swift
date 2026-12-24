import Foundation

/// What the status item and its menu draw, as macos/menubar.js describes it.
public struct MenuBarView: Decodable, Equatable {
    public enum State: String, Decodable { case live, partial, offline, connecting, empty }
    public enum Tone: String, Decodable { case calm, warn, critical, none }

    /// How the status item draws pinned limits: as small tiles with a letter that fill from
    /// below, or as pills with the name that fill from the left.
    public enum Style: String, Decodable, CaseIterable { case compact, full }

    /// One limit as the status item draws it. A pinned limit has a caption and is a tile or
    /// a pill with that in it, filled to its level; the limit the menu bar chose by itself
    /// has none and is a number over a level bar.
    public struct Meter: Decodable, Equatable {
        /// What tells a pinned limit from the others shown. Compact: a letter, a digit or
        /// both ("C", "7", "X7"); its name is in spoken and in the menu. Full: the name
        /// ("Claude", "7D", "Codex 7D"). Empty for the limit the menu bar chose by itself.
        public var caption: String
        public var text: String
        public var fraction: Double
        public var pace: Double?
        public var tone: Tone
        /// Out of date. The tone is the one the last reading had.
        public var stale: Bool
        /// The level is what is left. False: what is used.
        public var remaining: Bool

        public init(caption: String = "", text: String, fraction: Double, pace: Double?, tone: Tone, stale: Bool = false, remaining: Bool = true) {
            self.caption = caption
            self.text = text
            self.fraction = fraction
            self.pace = pace
            self.tone = tone
            self.stale = stale
            self.remaining = remaining
        }
    }

    public struct Status: Decodable, Equatable {
        /// Left to right: one meter, or one for each pinned limit; none before the first
        /// reading.
        public var meters: [Meter]
        public var style: Style
        public var spoken: String

        public init(meters: [Meter], style: Style = .compact, spoken: String) {
            self.meters = meters
            self.style = style
            self.spoken = spoken
        }
    }

    public struct Item: Decodable, Equatable {
        public var id: String
        public var period: String
        public var value: String
        public var fraction: Double
        public var pace: Double?
        public var tone: Tone
        public var stale: Bool
        public var reset: String
        public var clock: String
        public var forecast: String
        public var forecastTone: Tone
        public var shown: Bool
        public var pinned: Bool
        public var spoken: String
    }

    public struct Group: Decodable, Equatable {
        public var key: String
        public var name: String
        public var stale: Bool
        public var staleAge: String
        public var items: [Item]
    }

    public var state: State
    public var status: Status
    public var groups: [Group]
    /// Lines under the limits that are not a choice, such as a credit balance.
    public var notes: [String]
    /// The pinned limits that are shown, oldest first. Empty: the model chooses.
    public var pinned: [String]
    public var remaining: Bool
    public var notify: Bool
    /// Whether a refill is shown on the Dynamic Island.
    public var island: Bool
    /// The refill to try the animation with. nil before the first reading.
    public var sample: Refill?

    /// How many meters the status item draws side by side.
    public static let maximumMeters = 3

    /// The longest caption a tile holds, and the longest name in a pill, here or on the
    /// Dynamic Island.
    public static let maximumCaption = 2
    public static let maximumName = 12

    /// How many notes the menu lists, and how long one may be.
    public static let maximumNotes = 3
    public static let maximumNote = 80

    /// The host draws what the model chose, but only within what the status item can
    /// show: three meters, each up to three digits, a level between empty and full, and
    /// a caption of a letter or two, or a short name in the full style. The menu lists a few
    /// short notes.
    public func validated() -> MenuBarView {
        var copy = self
        let longest = status.style == .full ? Self.maximumName : Self.maximumCaption
        copy.status.meters = copy.status.meters
            .filter { (1...3).contains($0.text.count) && $0.text.allSatisfy { $0.isASCII && $0.isNumber } }
            .prefix(Self.maximumMeters)
            .map { Meter(caption: Self.plain($0.caption, upTo: longest), text: $0.text, fraction: Self.unit($0.fraction), pace: $0.pace.map(Self.unit), tone: $0.tone, stale: $0.stale, remaining: $0.remaining) }
        copy.sample = copy.sample?.validated()
        copy.notes = Array(copy.notes.filter { !$0.isEmpty && $0.count <= Self.maximumNote }.prefix(Self.maximumNotes))
        for group in copy.groups.indices {
            for item in copy.groups[group].items.indices {
                copy.groups[group].items[item].fraction = Self.unit(copy.groups[group].items[item].fraction)
                copy.groups[group].items[item].pace = copy.groups[group].items[item].pace.map(Self.unit)
            }
        }
        return copy
    }

    /// A caption or a name is drawn only when it is a few letters and digits; anything else
    /// is left out, and the meter stands without one.
    fileprivate static func plain(_ text: String, upTo length: Int) -> String {
        text.count <= length && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == " ") } ? text : ""
    }

    fileprivate static func unit(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }
}

/// A limit to fill up again on the Dynamic Island.
public struct Refill: Decodable, Equatable {
    /// The name in its pill.
    public var name: String
    /// How far it fills: what the limit has left.
    public var level: Double

    public init(name: String, level: Double) {
        self.name = name
        self.level = level
    }

    /// nil when its name is not one a pill is drawn with.
    func validated() -> Refill? {
        let name = MenuBarView.plain(name, upTo: MenuBarView.maximumName)
        return name.isEmpty ? nil : Refill(name: name, level: MenuBarView.unit(level))
    }
}

public struct UsageAlert: Decodable, Equatable {
    public var title: String
    public var text: String
    public var level: String

    public init(title: String, text: String, level: String) {
        self.title = title
        self.text = text
        self.level = level
    }

    /// Good news, such as a limit that has reset.
    public var isInfo: Bool { level == "info" }
}
