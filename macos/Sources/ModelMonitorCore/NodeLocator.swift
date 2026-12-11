import Foundation

/// The Node.js that runs the bridge, and the PATH the bridge gets, so that it can
/// find the codex CLI the same way a terminal does.
public struct NodeRuntime: Equatable {
    public let executable: String
    public let version: [Int]
    public let searchPath: String
}

public enum NodeSearch: Equatable {
    case found(NodeRuntime)
    /// Node.js exists, but none is new enough; the newest version found.
    case outdated(String)
    case missing
}

/// An app started from Finder or at login gets a bare PATH (/usr/bin:/bin:...),
/// which holds neither Node.js nor the codex CLI. This looks where they are
/// installed: the PATH of the user's login shell, then the usual install folders.
public enum NodeLocator {
    public static let minimum = [22, 12, 0]
    static let marker = "__MODEL_MONITOR_PATH__"

    public static func parseVersion(_ text: String) -> [Int]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("v") else { return nil }
        let core = trimmed.dropFirst().prefix { $0.isNumber || $0 == "." }
        let parts = core.split(separator: ".").compactMap { Int($0) }
        return parts.count == 3 ? parts : nil
    }

    public static func meetsMinimum(_ version: [Int]) -> Bool {
        !version.lexicographicallyPrecedes(minimum)
    }

    /// The PATH printed between two markers, which keeps it apart from anything a
    /// shell profile prints on the way.
    public static func parseShellPath(_ output: String) -> String? {
        let parts = output.components(separatedBy: marker)
        guard parts.count >= 3 else { return nil }
        let path = parts[parts.count - 2].trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    /// Folders to search, most specific first, without repeats: the login shell's
    /// PATH, the PATH this process has, then where version managers and installers
    /// put Node.js. versions lists the entries of a folder (the nvm versions).
    public static func searchDirectories(
        home: String,
        shellPath: String?,
        processPath: String?,
        versions: (String) -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }
    ) -> [String] {
        var directories: [String] = []
        for path in [shellPath, processPath] {
            directories += (path ?? "").split(separator: ":").map(String.init)
        }
        let nvm = "\(home)/.nvm/versions/node"
        let newestFirst = versions(nvm)
            .compactMap { name in parseVersion(name).map { (name, $0) } }
            .sorted { $1.1.lexicographicallyPrecedes($0.1) }
        directories += newestFirst.map { "\(nvm)/\($0.0)/bin" }
        directories += [
            "\(home)/.local/bin",
            "\(home)/.volta/bin",
            "\(home)/.local/share/fnm/aliases/default/bin",
            "\(home)/.local/share/mise/shims",
            "\(home)/.asdf/shims",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
        var seen = Set<String>()
        return directories.filter { $0.hasPrefix("/") && seen.insert($0).inserted }
    }

    /// The first Node.js on the search path that is new enough.
    public static func search(
        directories: [String],
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        versionOf: (String) -> String? = { run($0, ["--version"], timeout: 5) }
    ) -> NodeSearch {
        var newestOutdated: [Int]?
        for directory in directories {
            let candidate = "\(directory)/node"
            guard isExecutable(candidate), let version = versionOf(candidate).flatMap(parseVersion) else { continue }
            if meetsMinimum(version) {
                return .found(NodeRuntime(executable: candidate, version: version, searchPath: directories.joined(separator: ":")))
            }
            if newestOutdated.map({ $0.lexicographicallyPrecedes(version) }) ?? true { newestOutdated = version }
        }
        return newestOutdated.map { .outdated($0.map(String.init).joined(separator: ".")) } ?? .missing
    }

    /// Asks the login shell for its PATH. Only shells with POSIX syntax are asked;
    /// for any other the install folders have to do. This can take as long as the
    /// shell profile does, so keep it off the main thread.
    public static func loginShellPath(shell: String?, timeout: TimeInterval = 5) -> String? {
        guard let shell, ["zsh", "bash", "sh", "dash", "ksh"].contains((shell as NSString).lastPathComponent) else { return nil }
        guard let output = run(shell, ["-ilc", "printf '%s%s%s' '\(marker)' \"$PATH\" '\(marker)'"], timeout: timeout) else { return nil }
        return parseShellPath(output)
    }

    public static func locate(environment: [String: String] = ProcessInfo.processInfo.environment) -> NodeSearch {
        let home = environment["HOME"] ?? NSHomeDirectory()
        let shellPath = loginShellPath(shell: environment["SHELL"])
        return search(directories: searchDirectories(home: home, shellPath: shellPath, processPath: environment["PATH"]))
    }

    /// Runs a program and returns what it printed, or nil when it failed, could not
    /// start, or outlived the timeout. Its stdin is empty and its stderr dropped.
    public static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return nil }
        // Read while it runs: a program that fills the pipe would otherwise never exit.
        var output = Data()
        let reader = DispatchQueue(label: "model-monitor.run")
        let done = DispatchSemaphore(value: 0)
        reader.async {
            output = pipe.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = finished.wait(timeout: .now() + 2)
            return nil
        }
        guard done.wait(timeout: .now() + 2) == .success, process.terminationStatus == 0 else { return nil }
        return String(data: output, encoding: .utf8)
    }
}
