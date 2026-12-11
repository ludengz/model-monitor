import Foundation
import ModelMonitorCore

/// Where the app finds the files it runs: inside its bundle, or in the repository
/// when started from a build folder.
struct Resources {
    let bridge: URL
    let model: URL
    let menu: URL
    let preload: URL

    static func locate() -> Resources? {
        let files = FileManager.default
        if let bundled = Bundle.main.resourceURL {
            let resources = Resources(
                bridge: bundled.appendingPathComponent("bridge/codex-usage-bridge.js"),
                model: bundled.appendingPathComponent("bridge/monitor/model.js"),
                menu: bundled.appendingPathComponent("menubar.js"),
                preload: bundled.appendingPathComponent("exit-with-parent.js")
            )
            if files.fileExists(atPath: resources.bridge.path) { return resources }
        }
        // A development build lives somewhere under the repository's macos folder.
        var folder = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<8 {
            if files.fileExists(atPath: folder.appendingPathComponent("codex-usage-bridge.js").path) {
                return Resources(
                    bridge: folder.appendingPathComponent("codex-usage-bridge.js"),
                    model: folder.appendingPathComponent("monitor/model.js"),
                    menu: folder.appendingPathComponent("macos/menubar.js"),
                    preload: folder.appendingPathComponent("macos/exit-with-parent.js")
                )
            }
            folder.deleteLastPathComponent()
        }
        return nil
    }
}

/// Runs the usage bridge as a child process for as long as the app runs. The
/// bridge is the only part that touches credentials; the app reads its sanitized
/// snapshot over loopback like any other client.
final class BridgeSupervisor {
    /// Why the bridge is not running, in words for the menu.
    private(set) var problem: String? {
        didSet { if problem != oldValue { onChange() } }
    }
    var onChange: () -> Void = {}
    /// A bridge was started; its first snapshot follows within seconds.
    var onLaunch: () -> Void = {}

    private let resources: Resources
    private let dataDirectory: URL
    private var process: Process?
    private var input: Pipe?
    private var runtime: NodeRuntime?
    private var searching = false
    private var stopping = false
    private var startedAt = Date.distantPast
    private var nextAttempt = Date.distantPast
    private var delay: TimeInterval = 2

    init(resources: Resources) {
        self.resources = resources
        dataDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ModelMonitor", isDirectory: true)
    }

    var isRunning: Bool { process != nil }

    /// Starts the bridge unless it is running, being looked for, or backing off
    /// after a failure. Call it whenever the snapshot cannot be read.
    func ensureRunning() {
        guard process == nil, !searching, !stopping, Date() >= nextAttempt else { return }
        if let runtime {
            launch(runtime)
            return
        }
        // Finding Node.js can run the login shell, which takes as long as its profile.
        searching = true
        DispatchQueue.global(qos: .utility).async {
            let result = NodeLocator.locate()
            DispatchQueue.main.async {
                self.searching = false
                switch result {
                case .found(let runtime):
                    self.runtime = runtime
                    self.launch(runtime)
                case .outdated(let version):
                    self.problem = "Node.js \(version) is too old. Version 22.12 or newer is needed."
                    self.nextAttempt = Date().addingTimeInterval(60)
                case .missing:
                    self.problem = "Node.js 22.12 or newer is needed and was not found."
                    self.nextAttempt = Date().addingTimeInterval(60)
                }
            }
        }
    }

    private func launch(_ runtime: NodeRuntime) {
        guard !stopping else { return }
        do {
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            let child = Process()
            child.executableURL = URL(fileURLWithPath: runtime.executable)
            child.arguments = [
                "--require", resources.preload.path,
                resources.bridge.path,
                "--output", dataDirectory.appendingPathComponent("usage.json").path,
                "--log", dataDirectory.appendingPathComponent("bridge.log").path,
            ]
            child.currentDirectoryURL = dataDirectory
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = runtime.searchPath
            child.environment = environment
            // The bridge stops when this pipe closes (exit-with-parent.js), which is
            // what happens if the app ends without the chance to stop it.
            let pipe = Pipe()
            child.standardInput = pipe
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            child.terminationHandler = { [weak self] finished in
                DispatchQueue.main.async { self?.exited(finished) }
            }
            try child.run()
            process = child
            input = pipe
            startedAt = Date()
            problem = nil
            onLaunch()
        } catch {
            // The Node.js found earlier may be gone; look again next time.
            self.runtime = nil
            problem = "The usage bridge could not be started."
            backOff()
        }
    }

    private func exited(_ finished: Process) {
        guard process === finished else { return }
        process = nil
        input = nil
        // A bridge that ran for a while earned a quick restart. One that ends at once
        // (another bridge holds the port or the lock) is retried ever more slowly.
        if Date().timeIntervalSince(startedAt) > 60 { delay = 2 }
        backOff()
    }

    private func backOff() {
        nextAttempt = Date().addingTimeInterval(delay)
        delay = min(delay * 2, 60)
    }

    /// Stops the bridge and waits briefly for it to release its lock and port.
    func stop() {
        stopping = true
        guard let process else { return }
        process.terminationHandler = nil
        process.terminate()
        let deadline = Date().addingTimeInterval(2)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        self.process = nil
        input = nil
    }
}
