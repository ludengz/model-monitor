import AppKit
import ModelMonitorCore
import ServiceManagement
import UserNotifications

/// Preferences and the record of shown alerts, in the app's defaults.
final class DefaultsStore: KeyValueStore {
    private let defaults = UserDefaults.standard

    func string(forKey key: String) -> String? { defaults.string(forKey: key) }
    func set(_ value: String, forKey key: String) -> Bool {
        defaults.set(value, forKey: key)
        return true
    }
}

/// Reads the bridge's sanitized snapshot over loopback.
final class SnapshotClient {
    private let url: URL
    private let session: URLSession
    private var inFlight = false

    init(base: URL) {
        url = base.appendingPathComponent("usage.json")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // The timeout bounds a hung request so it cannot freeze polling.
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        configuration.connectionProxyDictionary = [:]
        session = URLSession(configuration: configuration)
    }

    /// Calls back on the main queue with the response text, or nil when the bridge
    /// did not answer with a snapshot. A fetch that is still under way is not doubled.
    func fetch(_ completion: @escaping (String?) -> Void) {
        guard !inFlight else { return }
        inFlight = true
        session.dataTask(with: url) { data, response, _ in
            let ok = (response as? HTTPURLResponse)?.statusCode == 200
            let text = ok ? data.flatMap { String(data: $0, encoding: .utf8) } : nil
            DispatchQueue.main.async {
                self.inFlight = false
                completion(text)
            }
        }.resume()
    }
}

/// Launch at login, through the system's own login item list. It needs a real app
/// bundle, so a development build run from a build folder has none.
enum LoginItem {
    static var isAvailable: Bool { Bundle.main.bundleURL.pathExtension == "app" }
    static var isEnabled: Bool { isAvailable && SMAppService.mainApp.status == .enabled }

    static func set(_ enabled: Bool) {
        guard isAvailable else { return }
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Model Monitor: login item not changed: %@", error.localizedDescription)
        }
    }
}

/// Usage alerts as notifications: silent, spaced a minute apart, and asking for
/// permission only when there is a first one to show or the setting is turned on.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    /// A notification was clicked.
    var onOpen: () -> Void = {}
    /// The app is not allowed to notify; the menu says so next to the setting.
    private(set) var isBlocked = false

    private var queue = AlertQueue()
    private var timer: Timer?
    private let delivers: Bool

    // UNUserNotificationCenter exists only for a bundled app.
    private var center: UNUserNotificationCenter? {
        delivers && Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil ? .current() : nil
    }

    /// delivers: false logs alerts instead of showing them, and never asks for permission.
    init(delivers: Bool) {
        self.delivers = delivers
        super.init()
        center?.delegate = self
        refreshPermission()
    }

    func post(_ alert: UsageAlert) {
        queue.add(alert)
        schedule()
    }

    private func schedule() {
        timer?.invalidate()
        guard let wait = queue.wait(now: Date()) else { return }
        if wait <= 0 {
            flush()
            return
        }
        let timer = Timer(timeInterval: wait, repeats: false) { [weak self] _ in self?.flush() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func flush() {
        guard let alert = queue.take(now: Date()) else { return }
        guard let center else {
            NSLog("Model Monitor alert: %@ — %@", alert.title, alert.text)
            return
        }
        center.requestAuthorization(options: [.alert]) { granted, _ in
            DispatchQueue.main.async { self.isBlocked = !granted }
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = alert.text
            // No sound. Good news (a reset) goes to Notification Centre without a banner's urgency.
            content.interruptionLevel = alert.isInfo ? .passive : .active
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    /// Asks for permission, for when the setting is switched on by hand.
    func requestPermission() {
        center?.requestAuthorization(options: [.alert]) { granted, _ in
            DispatchQueue.main.async { self.isBlocked = !granted }
        }
    }

    func refreshPermission() {
        center?.getNotificationSettings { settings in
            DispatchQueue.main.async { self.isBlocked = settings.authorizationStatus == .denied }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async { self.onOpen() }
        completionHandler()
    }
}
