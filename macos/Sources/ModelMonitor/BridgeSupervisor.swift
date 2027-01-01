import Foundation
import ModelMonitorCore

/// Where the app finds the files it runs: inside its bundle, or in the repository
/// when started from a build folder.
struct Resources {
    let bridge: URL
    let model: URL
    let menu: URL

    static func locate() -> Resources? {
        let files = FileManager.default
        let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")
        if let bundled = Bundle.main.resourceURL {
            let resources = Resources(
                bridge: helpers.appendingPathComponent("model-monitor-bridge"),
                model: bundled.appendingPathComponent("model.js"),
                menu: bundled.appendingPathComponent("menubar.js")
            )
            if files.fileExists(atPath: resources.bridge.path) { return resources }
        }
        // A development build lives somewhere under the repository's macos folder.
        var folder = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<8 {
            if files.fileExists(atPath: folder.appendingPathComponent("bridge/Cargo.toml").path) {
                return Resources(
                    bridge: folder.appendingPathComponent("bridge/target/release/model-monitor-bridge"),
                    model: folder.appendingPathComponent("monitor/model.js"),
                    menu: folder.appendingPathComponent("macos/menubar.js")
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
    private let port: Int?
    private var process: Process?
    private var input: Pipe?
    private var searchPath: String?
    private var searching = false
    private var stopping = false
    private var startedAt = Date.distantPast
    private var nextAttempt = Date.distantPast
    private var delay: TimeInterval = 2

    /// dataDirectory and port are for a test that runs beside an installed copy.
    init(resources: Resources, dataDirectory: URL? = nil, port: Int? = nil) {
        self.resources = resources
        self.dataDirectory = dataDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ModelMonitor", isDirectory: true)
        self.port = port
    }

    var isRunning: Bool { process != nil }

    /// Starts the bridge unless it is running, being looked for, or backing off
    /// after a failure. Call it whenever the snapshot cannot be read.
    func ensureRunning() {
        guard process == nil, !searching, !stopping, Date() >= nextAttempt else { return }
        if let searchPath {
            launch(searchPath: searchPath)
            return
        }
        // This can run the login shell, which takes as long as its profile.
        searching = true
        DispatchQueue.global(qos: .utility).async {
            let searchPath = CommandSearchPath.locate()
            DispatchQueue.main.async {
                self.searching = false
                self.searchPath = searchPath
                self.launch(searchPath: searchPath)
            }
        }
    }

    private func launch(searchPath: String) {
        guard !stopping else { return }
        do {
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            let child = Process()
            child.executableURL = resources.bridge
            child.arguments = [
                "--output", dataDirectory.appendingPathComponent("usage.json").path,
                "--log", dataDirectory.appendingPathComponent("bridge.log").path,
                "--exit-with-parent",
            ] + (port.map { ["--port", String($0)] } ?? [])
            child.currentDirectoryURL = dataDirectory
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = searchPath
            child.environment = environment
            // The bridge stops when this pipe closes (--exit-with-parent), which is what
            // happens if the app ends without the chance to stop it.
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
