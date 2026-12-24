import XCTest
@testable import ModelMonitorCore

/// The JavaScript these tests run is the real monitor/model.js and macos/menubar.js:
/// the point is the boundary, that what JavaScriptCore returns decodes into what
/// the host draws.
final class UsageEngineTests: XCTestCase {
    private static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func makeEngine(_ store: MemoryStore = MemoryStore()) throws -> UsageEngine {
        let model = try String(contentsOf: Self.repository.appendingPathComponent("monitor/model.js"), encoding: .utf8)
        let menu = try String(contentsOf: Self.repository.appendingPathComponent("macos/menubar.js"), encoding: .utf8)
        return try UsageEngine(modelSource: model, menuSource: menu, store: store)
    }

    private let now = Date(timeIntervalSince1970: 1_797_000_000)

    private func window(_ used: Double, elapsed: Double, days: Double) -> [String: Any] {
        let span = days * 86400
        return ["usedPercent": used, "resetsAt": (now.timeIntervalSince1970 + (1 - elapsed) * span).rounded(), "windowDurationMins": span / 60]
    }

    private func snapshot(_ providers: [String: [String: Any]]) throws -> String {
        var root: [String: Any] = ["schemaVersion": 1, "status": "ok"]
        let fetchedAt = ISO8601DateFormatter().string(from: now)
        for (key, windows) in providers {
            root[key] = windows.merging(["status": "ok", "fetchedAt": fetchedAt]) { current, _ in current }
        }
        return String(data: try JSONSerialization.data(withJSONObject: root), encoding: .utf8)!
    }

    func testViewDecodesTheModelsChoice() throws {
        let engine = try makeEngine()
        let text = try snapshot([
            "claude": ["weekly": window(40, elapsed: 0.7, days: 7)],
            "codex": ["fiveHour": window(12, elapsed: 0.5, days: 5.0 / 24), "weekly": window(30, elapsed: 0.2, days: 7)],
        ])
        XCTAssertTrue(engine.accepts(text))
        let view = try XCTUnwrap(engine.view(snapshot: text, connected: true, now: now))
        XCTAssertNil(engine.lastError)
        XCTAssertEqual(view.state, .live)
        // Codex weekly is ahead of its pace, so it is the limit most at risk.
        XCTAssertEqual(view.status.meters.count, 1)
        let meter = try XCTUnwrap(view.status.meters.first)
        XCTAssertEqual(meter.text, "70")
        XCTAssertEqual(meter.tone, .warn)
        XCTAssertEqual(try XCTUnwrap(meter.pace), 0.8, accuracy: 0.001)
        // What is left, until the other is chosen.
        XCTAssertTrue(meter.remaining)
        XCTAssertTrue(view.remaining)
        XCTAssertEqual(view.status.spoken, "Codex 7D 70% left, 10% less than an even pace")
        XCTAssertEqual(view.pinned, [])
        XCTAssertEqual(view.groups.map(\.name), ["Claude", "Codex"])
        XCTAssertEqual(view.groups[1].items.map(\.id), ["codex.fiveHour", "codex.weekly"])
        XCTAssertEqual(view.groups[1].items.map(\.shown), [false, true])
        XCTAssertTrue(view.groups[0].items[0].reset.hasPrefix("resets in "))
    }

    func testPreferencesPersistThroughTheStore() throws {
        let store = MemoryStore()
        let engine = try makeEngine(store)
        let text = try snapshot(["claude": ["weekly": window(40, elapsed: 0.7, days: 7)], "codex": ["weekly": window(30, elapsed: 0.2, days: 7)]])

        engine.togglePin("claude.weekly")
        engine.setRemaining(false)
        var view = try XCTUnwrap(engine.view(snapshot: text, connected: true, now: now))
        XCTAssertEqual(view.pinned, ["claude.weekly"])
        XCTAssertEqual(view.status.meters.map(\.text), ["40"])
        XCTAssertEqual(view.status.meters.map(\.remaining), [false])
        XCTAssertFalse(view.remaining)
        XCTAssertEqual(store.values["modelMonitor.prefs"], #"{"pinned":"claude.weekly","pinnedAlso":[],"remaining":false,"alerts":true,"island":true,"style":"compact"}"#)

        // A second engine on the same store, as after a restart, reads the same choice.
        view = try XCTUnwrap(try makeEngine(store).view(snapshot: text, connected: true, now: now))
        XCTAssertEqual(view.pinned, ["claude.weekly"])

        engine.togglePin("claude.weekly")
        XCTAssertEqual(try XCTUnwrap(engine.view(snapshot: text, connected: true, now: now)).pinned, [])
    }

    func testEachPinnedLimitIsAMeter() throws {
        let store = MemoryStore()
        let engine = try makeEngine(store)
        let text = try snapshot([
            "claude": ["weekly": window(40, elapsed: 0.7, days: 7)],
            "codex": ["fiveHour": window(12, elapsed: 0.5, days: 5.0 / 24), "weekly": window(30, elapsed: 0.2, days: 7)],
        ])
        func view() throws -> MenuBarView { try XCTUnwrap(engine.view(snapshot: text, connected: true, now: now)) }

        engine.togglePin("codex.weekly")
        engine.togglePin("claude.weekly")
        // Pinned in that order, shown in the menu's: Claude is listed first.
        XCTAssertEqual(try view().pinned, ["codex.weekly", "claude.weekly"])
        XCTAssertEqual(try view().status.meters.map(\.text), ["60", "70"])
        XCTAssertEqual(try view().status.meters.map(\.tone), [.calm, .warn])
        XCTAssertEqual(try view().status.meters.map(\.caption), ["C", "X"])
        XCTAssertEqual(try view().status.spoken, "Claude 7D 60% left, 30% more than an even pace; Codex 7D 70% left, 10% less than an even pace")
        XCTAssertEqual(store.values["modelMonitor.prefs"], #"{"pinned":"codex.weekly","pinnedAlso":["claude.weekly"],"remaining":true,"alerts":true,"island":true,"style":"compact"}"#)

        // A third stands beside them.
        engine.togglePin("codex.fiveHour", shown: try view().pinned)
        XCTAssertEqual(try view().pinned, ["codex.weekly", "claude.weekly", "codex.fiveHour"])
        XCTAssertEqual(try view().status.meters.map(\.caption), ["C", "X5", "X7"])
        // The pins on screen cross the boundary as an array. Counted from the one Codex
        // limit, the new pin joins it; counted from the stored three, it would unpin.
        engine.togglePin("codex.weekly", shown: ["codex.fiveHour"])
        XCTAssertNil(engine.lastError)
        XCTAssertEqual(try view().pinned, ["codex.fiveHour", "codex.weekly"])
        XCTAssertEqual(try view().status.meters.map(\.text), ["88", "70"])
        // Two limits of one provider are told apart by their periods.
        XCTAssertEqual(try view().status.meters.map(\.caption), ["5", "7"])

        engine.unpinAll()
        XCTAssertEqual(try view().pinned, [])
        XCTAssertEqual(try view().status.meters.map(\.text), ["70"])
        XCTAssertEqual(try view().status.meters.map(\.caption), [""])

        // One pinned limit keeps its letter, so that it is drawn as the tile it was in a pair.
        engine.togglePin("claude.weekly")
        XCTAssertEqual(try view().status.meters.map(\.caption), ["C"])

        // The other style has the name.
        XCTAssertEqual(try view().status.style, .compact)
        engine.setStyle(.full)
        XCTAssertNil(engine.lastError)
        XCTAssertEqual(try view().status.style, .full)
        XCTAssertEqual(try view().status.meters.map(\.caption), ["Claude"])
    }

    func testAnAlertIsHandedOverOnce() throws {
        let store = MemoryStore()
        let engine = try makeEngine(store)
        let text = try snapshot(["claude": ["weekly": window(93, elapsed: 0.9, days: 7)]])

        let alert = try XCTUnwrap(engine.dueAlert(snapshot: text, connected: true, now: now))
        XCTAssertEqual(alert.title, "Claude 7D at 93%")
        XCTAssertFalse(alert.isInfo)
        XCTAssertNil(engine.dueAlert(snapshot: text, connected: true, now: now.addingTimeInterval(10)))
        XCTAssertNotNil(store.values["modelMonitor.alerts"])

        engine.setNotify(false)
        XCTAssertEqual(try XCTUnwrap(engine.view(snapshot: text, connected: true, now: now)).notify, false)
    }

    func testAnAlertThatCannotBeRecordedIsNotShown() throws {
        let store = MemoryStore()
        store.writable = false
        let engine = try makeEngine(store)
        let text = try snapshot(["claude": ["weekly": window(100, elapsed: 0.9, days: 7)]])
        XCTAssertNil(engine.dueAlert(snapshot: text, connected: true, now: now))
    }

    func testWaitingAndForeignAnswers() throws {
        let engine = try makeEngine()
        let waiting = try XCTUnwrap(engine.view(snapshot: nil, connected: false, now: now))
        XCTAssertEqual(waiting.state, .connecting)
        XCTAssertEqual(waiting.status.meters, [])
        XCTAssertEqual(waiting.status.spoken, "Waiting for usage data")
        XCTAssertTrue(waiting.groups.isEmpty)
        XCTAssertFalse(engine.accepts("<html>"))
        XCTAssertFalse(engine.accepts(#"{"schemaVersion":2}"#))
    }

    func testABrokenScriptIsReported() {
        XCTAssertThrowsError(try UsageEngine(modelSource: "this is not javascript", menuSource: "", store: MemoryStore()))
    }

    func testValidationKeepsTheStatusItemDrawable() throws {
        func view(_ meters: String, style: String = "compact", sample: String = "null") throws -> MenuBarView {
            let json = #"{"state":"live","status":{"meters":[\#(meters)],"style":"\#(style)","spoken":""},"groups":[],"notes":[],"pinned":[],"remaining":false,"notify":true,"island":true,"sample":\#(sample)}"#
            return try JSONDecoder().decode(MenuBarView.self, from: Data(json.utf8)).validated()
        }
        func meter(_ text: String, fraction: Double = 0.5, pace: String = "0.5", caption: String = "") -> String {
            #"{"caption":"\#(caption)","text":"\#(text)","fraction":\#(fraction),"pace":\#(pace),"tone":"calm","stale":false,"remaining":true}"#
        }
        // A level outside the bar is drawn at its end.
        let clamped = try view(meter("40", fraction: 7, pace: "-1")).status.meters
        XCTAssertEqual(clamped, [MenuBarView.Meter(text: "40", fraction: 1, pace: 0, tone: .calm)])
        // Text that is not a percentage is not drawn at all, which leaves the brand mark.
        XCTAssertEqual(try view(meter("12345")).status.meters, [])
        XCTAssertEqual(try view([meter(""), meter("4x"), meter("７")].joined(separator: ",")).status.meters, [])
        XCTAssertEqual(try view([meter("12345"), meter("8", pace: "null")].joined(separator: ",")).status.meters.map(\.text), ["8"])
        // The item has room for three.
        XCTAssertEqual(try view(["1", "2", "3", "4"].map { meter($0) }.joined(separator: ",")).status.meters.map(\.text), ["1", "2", "3"])
        // A caption is a letter or two. Anything else is left out, and the number stays.
        let captioned = try view([meter("40", caption: "C"), meter("53", caption: "X7")].joined(separator: ",")).status.meters
        XCTAssertEqual(captioned.map(\.caption), ["C", "X7"])
        for odd in ["Claude", "\\n7", "<", "à"] {
            let meters = try view(meter("40", caption: odd)).status.meters
            XCTAssertEqual(meters.map(\.caption), [""], odd)
            XCTAssertEqual(meters.map(\.text), ["40"], odd)
        }
        // The full style has room for a name, but not for any.
        XCTAssertEqual(try view(meter("40", caption: "Codex 5H"), style: "full").status.meters.map(\.caption), ["Codex 5H"])
        XCTAssertEqual(try view(meter("40", caption: "A name far too long"), style: "full").status.meters.map(\.caption), [""])
        // The refill on the island has a short plain name, and goes up to a full pill.
        XCTAssertEqual(try view("", sample: #"{"name":"Claude","level":7}"#).sample, Refill(name: "Claude", level: 1))
        for odd in ["<b>", "A name far too long", "Clàude"] {
            XCTAssertNil(try view("", sample: #"{"name":"\#(odd)","level":1}"#).sample, odd)
        }
        XCTAssertNil(try view("").sample)
    }

    func testALimitThatHasResetIsRefilledOnce() throws {
        // The record has to outlive an engine, as it does a start of the app.
        let store = MemoryStore()
        let before = try snapshot(["claude": ["weekly": window(42, elapsed: 1.0001, days: 7)]])
        let after = try snapshot(["claude": ["weekly": window(0, elapsed: 0, days: 7)]])
        XCTAssertNil(try makeEngine(store).takeRefill(snapshot: before, now: now))
        let engine = try makeEngine(store)
        XCTAssertEqual(engine.takeRefill(snapshot: after, now: now), Refill(name: "Claude", level: 1))
        XCTAssertNil(engine.takeRefill(snapshot: after, now: now))
        XCTAssertEqual(engine.view(snapshot: after, connected: true, now: now)?.sample, Refill(name: "Claude", level: 1))

        XCTAssertEqual(engine.view(snapshot: after, connected: true, now: now)?.island, true)
        engine.setIsland(false)
        XCTAssertEqual(engine.view(snapshot: after, connected: true, now: now)?.island, false)
        XCTAssertNil(engine.takeRefill(snapshot: before, now: now))
        XCTAssertNil(engine.lastError)
    }
}

final class AlertQueueTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_797_000_000)

    func testTheFirstAlertIsShownAtOnce() {
        var queue = AlertQueue()
        XCTAssertNil(queue.wait(now: start))
        queue.add(UsageAlert(title: "Claude 7D at 93%", text: "Resets in 1d.", level: "warning"))
        XCTAssertEqual(queue.wait(now: start), 0)
        XCTAssertEqual(queue.take(now: start)?.title, "Claude 7D at 93%")
        XCTAssertNil(queue.take(now: start))
    }

    func testAlertsWithinTheMinuteAreDeferredAndMerged() {
        var queue = AlertQueue()
        queue.add(UsageAlert(title: "Claude 7D at 93%", text: "", level: "warning"))
        _ = queue.take(now: start)

        queue.add(UsageAlert(title: "Codex 5H limit reached", text: "", level: "warning"))
        queue.add(UsageAlert(title: "Fable 7D has reset", text: "", level: "info"))
        XCTAssertEqual(queue.wait(now: start.addingTimeInterval(20)), 40)
        XCTAssertNil(queue.take(now: start.addingTimeInterval(20)))

        let merged = queue.take(now: start.addingTimeInterval(60))
        XCTAssertEqual(merged?.title, "2 usage limits need attention")
        XCTAssertEqual(merged?.text, "Codex 5H limit reached · Fable 7D has reset")
        XCTAssertEqual(merged?.isInfo, false)
    }

    func testResetsAloneAreGoodNews() {
        var queue = AlertQueue()
        queue.add(UsageAlert(title: "Claude 7D has reset", text: "", level: "info"))
        queue.add(UsageAlert(title: "Codex 7D has reset", text: "", level: "info"))
        let merged = queue.take(now: start)
        XCTAssertEqual(merged?.title, "2 usage limits have reset")
        XCTAssertEqual(merged?.isInfo, true)
    }
}

final class NodeLocatorTests: XCTestCase {
    func testVersions() {
        XCTAssertEqual(NodeLocator.parseVersion("v24.22.3\n"), [24, 22, 3])
        XCTAssertEqual(NodeLocator.parseVersion("v22.12.0-nightly"), [22, 12, 0])
        XCTAssertNil(NodeLocator.parseVersion("24.22.3"))
        XCTAssertNil(NodeLocator.parseVersion("command not found"))
        XCTAssertTrue(NodeLocator.meetsMinimum([22, 12, 0]))
        XCTAssertTrue(NodeLocator.meetsMinimum([24, 0, 0]))
        XCTAssertFalse(NodeLocator.meetsMinimum([22, 11, 9]))
        XCTAssertFalse(NodeLocator.meetsMinimum([20, 19, 0]))
    }

    func testTheShellPathIsReadBetweenItsMarkers() {
        let marker = NodeLocator.marker
        XCTAssertEqual(NodeLocator.parseShellPath("motd from a profile\n\(marker)/opt/bin:/usr/bin\(marker)"), "/opt/bin:/usr/bin")
        XCTAssertNil(NodeLocator.parseShellPath("no markers at all"))
        XCTAssertNil(NodeLocator.parseShellPath("\(marker)\(marker)"))
    }

    func testSearchOrderPrefersTheShellThenInstallFolders() {
        let directories = NodeLocator.searchDirectories(
            home: "/Users/example",
            shellPath: "/Users/example/tools/bin:/usr/bin",
            processPath: "/usr/bin:/bin:relative/ignored",
            versions: { $0.hasSuffix(".nvm/versions/node") ? ["v20.1.0", "v24.2.0", "notes.txt", "v22.12.0"] : [] }
        )
        XCTAssertEqual(Array(directories.prefix(3)), ["/Users/example/tools/bin", "/usr/bin", "/bin"])
        let nvm = directories.filter { $0.contains(".nvm") }
        XCTAssertEqual(nvm, [
            "/Users/example/.nvm/versions/node/v24.2.0/bin",
            "/Users/example/.nvm/versions/node/v22.12.0/bin",
            "/Users/example/.nvm/versions/node/v20.1.0/bin",
        ])
        XCTAssertTrue(directories.contains("/opt/homebrew/bin"))
        XCTAssertEqual(directories.count, Set(directories).count)
        XCTAssertFalse(directories.contains("relative/ignored"))
    }

    func testSearchSkipsAnOldNodeForANewerOneFurtherOn() {
        let versions = ["/a/node": "v18.20.0", "/b/node": "v24.1.0"]
        let result = NodeLocator.search(directories: ["/a", "/missing", "/b"], isExecutable: { versions[$0] != nil }, versionOf: { versions[$0] })
        XCTAssertEqual(result, .found(NodeRuntime(executable: "/b/node", version: [24, 1, 0], searchPath: "/a:/missing:/b")))
    }

    func testSearchReportsTheNewestNodeThatIsTooOld() {
        let versions = ["/a/node": "v18.20.0", "/b/node": "v20.5.1"]
        XCTAssertEqual(NodeLocator.search(directories: ["/a", "/b"], isExecutable: { versions[$0] != nil }, versionOf: { versions[$0] }), .outdated("20.5.1"))
        XCTAssertEqual(NodeLocator.search(directories: ["/a"], isExecutable: { _ in false }, versionOf: { _ in nil }), .missing)
    }

    func testRunReturnsOutputAndGivesUpOnTime() {
        XCTAssertEqual(NodeLocator.run("/bin/echo", ["hello"], timeout: 5), "hello\n")
        XCTAssertNil(NodeLocator.run("/usr/bin/false", [], timeout: 5))
        XCTAssertNil(NodeLocator.run("/nonexistent/program", [], timeout: 5))
        let started = Date()
        XCTAssertNil(NodeLocator.run("/bin/sleep", ["30"], timeout: 0.3))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }
}

final class RedrawGateTests: XCTestCase {
    func testAStormOfRequestsSchedulesOneRedraw() {
        // Seen on a Mac with a menu bar manager: about 2,400 appearance reports a second
        // while it moved the new item, each of which used to redraw everything.
        var gate = RedrawGate()
        XCTAssertEqual((0..<10_000).filter { _ in gate.request() }.count, 1)
        gate.began()
        XCTAssertTrue(gate.request())
        XCTAssertFalse(gate.request())
    }
}
