import Foundation

/// Spaces notifications at least a minute apart. The engine records an alert as
/// shown when it hands it over, so a cooldown must defer and never drop: alerts
/// that arrive within a minute of the last notification are merged into one,
/// shown when the minute is up. The Windows host does the same.
public struct AlertQueue {
    public static let cooldown: TimeInterval = 60

    private var pending: [UsageAlert] = []
    private var lastShown: Date?

    public init() {}

    public mutating func add(_ alert: UsageAlert) {
        guard !alert.title.isEmpty else { return }
        pending.append(alert)
    }

    /// Seconds until the pending alerts may be shown: zero when they may be shown
    /// now, nil when nothing is pending.
    public func wait(now: Date) -> TimeInterval? {
        guard !pending.isEmpty else { return nil }
        guard let lastShown else { return 0 }
        return max(0, Self.cooldown - now.timeIntervalSince(lastShown))
    }

    /// Everything pending as one notification, once the cooldown has passed.
    public mutating func take(now: Date) -> UsageAlert? {
        guard wait(now: now) == 0 else { return nil }
        let alerts = pending
        pending = []
        lastShown = now
        if alerts.count == 1 { return alerts[0] }
        let info = alerts.allSatisfy(\.isInfo)
        return UsageAlert(
            title: "\(alerts.count) usage limits \(info ? "have reset" : "need attention")",
            text: alerts.map(\.title).joined(separator: " · "),
            level: info ? "info" : "warning"
        )
    }
}
