import AppKit
import ModelMonitorCore

/// Command-line switches, for development and tests.
struct Options {
    /// Read the snapshot from this bridge and never start one (a preview server, say).
    /// Such a run is a preview: its readings may be made up, so it keeps preferences
    /// and the alert record in memory and logs alerts instead of showing them.
    var bridgeURL: URL?
    /// Run a bridge on this port with its data in this folder, beside an installed copy.
    /// Like bridgeURL this makes the run a preview. Both are needed.
    var bridgePort: Int?
    var dataDirectory: URL?
    /// Quit after this many seconds.
    var exitAfter: TimeInterval?
    /// Log each view the status item draws.
    var verbose = false
    /// Play the refill on the Dynamic Island once the first reading is in.
    var triesIsland = false
    /// Write preview images of the status item and the menu rows to this folder.
    var renderDirectory: String?
    /// Snapshot files for the preview images.
    var renderSnapshots: [String] = []
    /// Write the app icon as an .iconset folder.
    var iconsetDirectory: String?

    init(_ arguments: [String]) {
        var index = 1
        func value() -> String? {
            index += 1
            return index < arguments.count ? arguments[index] : nil
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--url": bridgeURL = value().flatMap(URL.init(string:))
            case "--bridge-port": bridgePort = value().flatMap(Int.init)
            case "--data-dir": dataDirectory = value().map { URL(fileURLWithPath: $0, isDirectory: true) }
            case "--exit-after": exitAfter = value().flatMap(TimeInterval.init)
            case "--verbose": verbose = true
            case "--try-island": triesIsland = true
            case "--render": renderDirectory = value()
            case "--snapshot": if let path = value() { renderSnapshots.append(path) }
            case "--make-icon": iconsetDirectory = value()
            default: break
            }
            index += 1
        }
    }

    var ownBridge: (port: Int, data: URL)? {
        guard let bridgePort, let dataDirectory else { return nil }
        return (bridgePort, dataDirectory)
    }
}

/// The app: a status item that shows one usage limit, or up to three pinned ones side
/// by side, the menu under it, and the bridge that supplies the readings. Like the
/// Windows host it decides nothing about usage; it draws what monitor/model.js chose.
final class AppController: NSObject, NSApplicationDelegate {
    private static let defaultBridge = URL(string: "http://127.0.0.1:17777")!
    /// As often as the bridge takes a new reading. Each poll costs a request and a run
    /// of the usage model, and asking three times per reading tripled the app's idle
    /// processor time for nothing. Opening the menu, waking and a bridge that was just
    /// started all poll at once, without waiting for this.
    private static let pollInterval: TimeInterval = 30

    private var options: Options
    private let store: KeyValueStore
    private let usageMenu = UsageMenu()
    private let notifier: Notifier
    private let island = IslandPanel()
    private let water = PinWater()
    private var statusItem: NSStatusItem!
    private var engine: UsageEngine?
    private var client: SnapshotClient!
    private var supervisor: BridgeSupervisor?
    private var appearanceObservation: NSKeyValueObservation?
    private var timer: Timer?

    private var snapshot: String?
    private var connected = false
    private var drawn: StatusGlyph.Content?
    private var drawnDark: Bool?
    private var drawnContrast: Bool?
    private var drawnValue: String?
    private var appearanceGate = RedrawGate()
    private var setupProblem: String?
    /// Polls left at one-second spacing, while a bridge that was just started comes up.
    private var quickPolls = 0
    /// Asked of the system when the menu opens, not on every redraw. nil: not offered.
    private var loginItem: Bool? = LoginItem.isAvailable ? LoginItem.isEnabled : nil

    init(options: Options) {
        self.options = options
        let preview = options.bridgeURL != nil || options.ownBridge != nil
        store = preview ? MemoryStore() : DefaultsStore()
        notifier = Notifier(delivers: !preview)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let identifier = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: { $0 != .current }) {
            // One status item is enough; the copy already running keeps it.
            NSApp.terminate(nil)
            return
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "ModelMonitor"
        statusItem.menu = usageMenu.menu
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.setAccessibilityLabel(StatusItemAccessibility.label)
        appearanceObservation = statusItem.button?.observe(\.effectiveAppearance) { [weak self] button, _ in
            // Reported far more often than it changes, so only a switch between light
            // and dark counts, and at most twenty times a second.
            guard let self, Palette.isDark(button.effectiveAppearance) != self.drawnDark, self.appearanceGate.request() else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                self.appearanceGate.began()
                self.redraw()
            }
        }

        let resources = Resources.locate()
        if let resources,
           let model = try? String(contentsOf: resources.model, encoding: .utf8),
           let menu = try? String(contentsOf: resources.menu, encoding: .utf8) {
            do { engine = try UsageEngine(modelSource: model, menuSource: menu, store: store) }
            catch { NSLog("Model Monitor: usage model failed to load: %@", String(describing: error)) }
        }
        if engine == nil { setupProblem = "Model Monitor is incomplete. Build it again." }

        let own = options.ownBridge
        client = SnapshotClient(base: options.bridgeURL ?? own.flatMap { URL(string: "http://127.0.0.1:\($0.port)") } ?? Self.defaultBridge)
        if options.bridgeURL == nil, let resources {
            let supervisor = BridgeSupervisor(resources: resources, dataDirectory: own?.data, port: own?.port)
            supervisor.onChange = { [weak self] in self?.redraw() }
            supervisor.onLaunch = { [weak self] in
                // A bridge takes a few seconds to publish its first snapshot.
                self?.quickPolls = 30
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.poll() }
            }
            self.supervisor = supervisor
        }

        usageMenu.actions = UsageMenu.Actions(
            togglePin: { [weak self] id in
                guard let self else { return }
                // Counted from the pins on screen: one whose limit is no longer
                // reported does not hold one of the three places.
                self.engine?.togglePin(id, shown: self.currentView()?.pinned)
                self.redraw()
            },
            automatic: { [weak self] in self?.engine?.unpinAll(); self?.redraw() },
            setRemaining: { [weak self] remaining in self?.engine?.setRemaining(remaining); self?.redraw() },
            setStyle: { [weak self] style in self?.engine?.setStyle(style); self?.redraw() },
            setNotify: { [weak self] notify in
                self?.engine?.setNotify(notify)
                if notify { self?.notifier.requestPermission() }
                self?.redraw()
            },
            setIsland: { [weak self] shown in self?.engine?.setIsland(shown); self?.redraw() },
            tryIsland: { [weak self] in self?.tryIsland() },
            setLoginItem: { [weak self] enabled in
                LoginItem.set(enabled)
                self?.loginItem = LoginItem.isEnabled
                self?.redraw()
            },
            willOpen: { [weak self] in
                guard let self else { return }
                // Both can be changed in System Settings while the app runs.
                if self.loginItem != nil { self.loginItem = LoginItem.isEnabled }
                self.notifier.refreshPermission()
                self.redraw()
                self.poll()
            }
        )
        notifier.onOpen = { [weak self] in self?.statusItem.button?.performClick(nil) }

        // .common keeps the readings moving while the menu is open.
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in self?.poll() }
        // Room for the system to run this together with other timers.
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke), name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(returned), name: NSWorkspace.screensDidWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayOptionsChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(returned), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)

        redraw()
        poll()
        if let exitAfter = options.exitAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + exitAfter) { NSApp.terminate(nil) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        water.stop()
        island.stop()
        supervisor?.stop()
    }

    @objc private func woke() {
        // Readings from before sleep are old, and the network may take a moment.
        quickPolls = 15
        poll()
    }

    /// Somebody is back at the screen. A limit that reset while it was dark or locked is
    /// filled up now and not at the next poll, once the lock screen is out of the way.
    @objc private func returned() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.poll() }
    }

    /// Increase Contrast was switched on or off, or an option that changes nothing here.
    @objc private func displayOptionsChanged() {
        redraw()
    }

    /// Fills up a limit on the Dynamic Island that has reset. While nobody could see it
    /// the model is not asked, and it waits.
    private func showRefill(in text: String) {
        guard island.isReady, let refill = engine?.takeRefill(snapshot: text) else { return }
        island.play(refill, announces: true)
        if options.verbose { NSLog("Model Monitor: refill %@ to %.2f", refill.name, refill.level) }
    }

    /// Fills the first limit in the menu bar up to where it is. One that is playing is
    /// left to finish.
    private func tryIsland() {
        guard !island.isPlaying, let sample = currentView()?.sample else { return }
        island.play(sample, announces: false)
    }

    private func poll() {
        client.fetch { [weak self] text in
            guard let self else { return }
            if let text, self.engine?.accepts(text) == true {
                self.snapshot = text
                self.connected = true
                self.quickPolls = 0
            } else {
                self.connected = false
                self.supervisor?.ensureRunning()
            }
            self.redraw()
            if self.connected, let text {
                self.showRefill(in: text)
                if self.options.triesIsland {
                    self.options.triesIsland = false
                    self.tryIsland()
                }
            }
            if let alert = self.engine?.dueAlert(snapshot: self.snapshot, connected: self.connected) {
                self.notifier.post(alert)
            }
            if self.quickPolls > 0 {
                self.quickPolls -= 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.poll() }
            }
        }
    }

    private func currentView() -> MenuBarView? {
        engine?.view(snapshot: snapshot, connected: connected)
    }

    /// Draws the status item and the menu from the current reading. Countdowns and
    /// staleness move with the clock, so this also runs when nothing new arrived.
    private func redraw() {
        guard let button = statusItem?.button else { return }
        // Everything below writes to the button or the menu only when it differs from
        // what is there: a redraw with nothing new must leave the menu bar alone.
        let dark = Palette.isDark(button.effectiveAppearance)
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        guard let view = currentView() else {
            if drawn != nil || drawnDark == nil {
                water.stop()
                button.image = StatusGlyph.brand()
            }
            // No view to carry the reason, and the button has no tooltip: the menu says it.
            if let setupProblem { usageMenu.apply(problem: setupProblem) }
            drawn = nil
            drawnDark = dark
            return
        }
        let content = StatusGlyph.Content(view.status)
        if content != drawn || dark != drawnDark || contrast != drawnContrast {
            drawn = content
            drawnDark = dark
            drawnContrast = contrast
            // The water in a pinned limit runs to a new level; anything else is there at once.
            water.show(content) { [weak button] water in
                guard let button else { return }
                button.image = StatusGlyph.image(for: content, appearance: button.effectiveAppearance, contrast: contrast, water: water)
            }
        }
        let problem = setupProblem ?? supervisor?.problem
        let value = StatusItemAccessibility.value(view.status)
        if value != drawnValue {
            drawnValue = value
            button.setAccessibilityValue(value)
        }
        usageMenu.apply(view, extras: UsageMenu.Extras(
            problem: problem,
            loginItem: loginItem,
            notificationsBlocked: notifier.isBlocked,
            hasIsland: IslandPlace.current() != nil
        ))
        if options.verbose {
            // A frame without height means the menu bar has not taken the item in.
            let frame = button.window.map { NSStringFromRect($0.frame) } ?? "none"
            let meters = view.status.meters
            NSLog("Model Monitor: %@ text=%@ tone=%@ limits=%d item=%@", view.state.rawValue, meters.map(\.text).joined(separator: "+"), meters.map { $0.stale ? "stale" : $0.tone.rawValue }.joined(separator: "+"), view.groups.reduce(0) { $0 + $1.items.count }, frame)
        }
    }
}
