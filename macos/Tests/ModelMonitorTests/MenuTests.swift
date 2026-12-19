import AppKit
import XCTest
@testable import ModelMonitor
@testable import ModelMonitorCore

/// The menu and the status item, built as the app builds them, from views the real
/// usage model produced.
final class MenuTests: XCTestCase {
    private static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let now = Date(timeIntervalSince1970: 1_797_000_000)
    private let store = MemoryStore()
    private lazy var engine: UsageEngine = {
        let model = try! String(contentsOf: Self.repository.appendingPathComponent("monitor/model.js"), encoding: .utf8)
        let menu = try! String(contentsOf: Self.repository.appendingPathComponent("macos/menubar.js"), encoding: .utf8)
        let engine = try! UsageEngine(modelSource: model, menuSource: menu, store: store)
        // Counting up, so that a row reads the number its snapshot holds.
        engine.setRemaining(false)
        return engine
    }()

    override func setUp() {
        super.setUp()
        // A menu sends its actions through the application object, which a test has to create.
        _ = NSApplication.shared
    }

    private func window(_ used: Double, elapsed: Double, days: Double) -> [String: Any] {
        let span = days * 86400
        return ["usedPercent": used, "resetsAt": (now.timeIntervalSince1970 + (1 - elapsed) * span).rounded(), "windowDurationMins": span / 60]
    }

    /// Claude weekly within its pace, Codex with both periods and its weekly ahead of pace.
    private func snapshot(codex: Bool = true) -> String {
        let fetchedAt = ISO8601DateFormatter().string(from: now)
        var root: [String: Any] = [
            "schemaVersion": 1, "status": "ok",
            "claude": ["status": "ok", "fetchedAt": fetchedAt, "weekly": window(40, elapsed: 0.7, days: 7)],
        ]
        if codex {
            root["codex"] = ["status": "ok", "fetchedAt": fetchedAt, "fiveHour": window(12, elapsed: 0.5, days: 5.0 / 24), "weekly": window(30, elapsed: 0.2, days: 7)]
        }
        return String(data: try! JSONSerialization.data(withJSONObject: root), encoding: .utf8)!
    }

    private func view(_ text: String?, connected: Bool = true) -> MenuBarView {
        engine.view(snapshot: text, connected: connected, now: now)!
    }

    private func titles(_ menu: NSMenu) -> [String] {
        menu.items.map { $0.isSeparatorItem ? "---" : $0.title }
    }

    func testTheMenuListsEveryLimitThenTheSettings() {
        let usage = UsageMenu()
        usage.apply(view(snapshot()), extras: .init(problem: nil, loginItem: false))
        XCTAssertEqual(titles(usage.menu), [
            "Show in Menu Bar (Up to Three)", "Claude 7D 40%", "Codex 5H 12%", "Codex 7D 30%", "Automatic",
            "---", "Show Percent Left", "Show Percent Used", "Notify at Limits", "---", "Launch at Login", "Quit Model Monitor",
        ])
        let rows = usage.menu.items.compactMap { $0.view as? LimitRowView }
        XCTAssertEqual(rows.map(\.content.item.id), ["claude.weekly", "codex.fiveHour", "codex.weekly"])
        // Every row names its provider: each is a choice by itself, and a second
        // limit without a name reads as belonging to nothing.
        XCTAssertEqual(rows.map(\.content.provider), ["Claude", "Codex", "Codex"])
        XCTAssertEqual(rows.map(\.frame.size), Array(repeating: NSSize(width: LimitRowView.width, height: LimitRowView.height), count: 3))
        XCTAssertEqual(usage.menu.item(withTitle: "Automatic")?.state, .on)
        XCTAssertEqual(usage.menu.item(withTitle: "Show Percent Left")?.state, .off)
        XCTAssertEqual(usage.menu.item(withTitle: "Show Percent Used")?.state, .on)
        XCTAssertEqual(usage.menu.item(withTitle: "Notify at Limits")?.state, .on)
        XCTAssertEqual(usage.menu.item(withTitle: "Quit Model Monitor")?.keyEquivalent, "q")
        // Automatic marks the limit it chose with a dot, not a check.
        XCTAssertEqual(rows.map(\.content.item.shown), [false, false, true])
        XCTAssertEqual(rows.map(\.content.item.pinned), [false, false, false])
        XCTAssertEqual(rows[2].accessibilityLabel(), "Codex weekly, 30 percent used, \(rows[2].content.item.reset), shown in the menu bar")
    }

    func testItemsSendTheirActions() {
        let usage = UsageMenu()
        var pinned: [String] = [], automatic = 0, remaining: [Bool] = [], notify: [Bool] = [], login: [Bool] = []
        usage.actions = UsageMenu.Actions(
            togglePin: { pinned.append($0) }, automatic: { automatic += 1 },
            setRemaining: { remaining.append($0) }, setNotify: { notify.append($0) }, setLoginItem: { login.append($0) }
        )
        usage.apply(view(snapshot()), extras: .init(problem: nil, loginItem: false))
        let menu = usage.menu
        func perform(_ title: String) { menu.performActionForItem(at: menu.indexOfItem(withTitle: title)) }

        perform("Codex 7D 30%")
        perform("Claude 7D 40%")
        perform("Automatic")
        perform("Show Percent Left")
        perform("Show Percent Used")
        perform("Notify at Limits")
        perform("Launch at Login")
        XCTAssertEqual(pinned, ["codex.weekly", "claude.weekly"])
        XCTAssertEqual(automatic, 1)
        // Left and used are a choice of two, and each asks for itself.
        XCTAssertEqual(remaining, [true, false])
        // Each toggle asks for the opposite of what the menu shows.
        XCTAssertEqual(notify, [false])
        XCTAssertEqual(login, [true])
    }

    func testAPinnedLimitIsCheckedAndAutomaticIsNot() {
        let usage = UsageMenu()
        engine.togglePin("claude.weekly")
        engine.setRemaining(true)
        engine.setNotify(false)
        usage.apply(view(snapshot()), extras: .init(problem: nil, loginItem: true, notificationsBlocked: true))
        let rows = usage.menu.items.compactMap { $0.view as? LimitRowView }
        XCTAssertEqual(rows.map(\.content.item.pinned), [true, false, false])
        XCTAssertEqual(rows[0].content.item.value, "60%")
        XCTAssertTrue(rows.allSatisfy(\.content.remaining))
        XCTAssertEqual(usage.menu.item(withTitle: "Automatic")?.state, .off)
        XCTAssertEqual(usage.menu.item(withTitle: "Show Percent Left")?.state, .on)
        XCTAssertEqual(usage.menu.item(withTitle: "Show Percent Used")?.state, .off)
        XCTAssertEqual(usage.menu.item(withTitle: "Launch at Login")?.state, .on)
        // Off here, so being blocked in System Settings is beside the point.
        XCTAssertEqual(usage.menu.item(withTitle: "Notify at Limits")?.state, .off)

        engine.setNotify(true)
        usage.apply(view(snapshot()), extras: .init(problem: nil, loginItem: true, notificationsBlocked: true))
        XCTAssertEqual(usage.menu.item(withTitle: "Notify at Limits (Off in System Settings)")?.state, .on)
    }

    func testPinnedLimitsAreAllCheckedAndAllInTheMenuBar() {
        let usage = UsageMenu()
        engine.togglePin("codex.weekly")
        engine.togglePin("claude.weekly")
        let pair = view(snapshot())
        usage.apply(pair, extras: .init(problem: nil, loginItem: false))
        let rows = usage.menu.items.compactMap { $0.view as? LimitRowView }
        XCTAssertEqual(rows.map(\.content.item.pinned), [true, false, true])
        XCTAssertEqual(rows.map(\.content.item.shown), [true, false, true])
        XCTAssertEqual(usage.menu.item(withTitle: "Automatic")?.state, .off)
        XCTAssertEqual(rows[0].accessibilityLabel(), "Claude weekly, 40 percent used, \(rows[0].content.item.reset), pinned to the menu bar")

        // The status item draws them in the menu's order, and reads both out.
        let content = StatusGlyph.Content(pair.status)
        XCTAssertEqual(content.meters.map(\.text), ["40", "30"])
        XCTAssertEqual(content.meters.map(\.fraction), [0.4, 0.3])
        XCTAssertEqual(content.meters.map(\.remaining), [false, false])
        XCTAssertEqual(content.meters.map(\.tone), [.calm, .warn])
        // Each pill holds the name that tells it from the other.
        XCTAssertEqual(content.meters.map(\.caption), ["Claude", "Codex"])
        XCTAssertEqual(StatusItemAccessibility.value(pair.status), "Claude 7D 40% used, 30% less than an even pace; Codex 7D 30% used, 10% more than an even pace")
        // The item keeps its name, so a menu bar manager still knows it as the same item.
        XCTAssertEqual(StatusItemAccessibility.label, "Model Monitor")

        // The third pin is the last there is room for.
        engine.togglePin("codex.fiveHour")
        let three = view(snapshot())
        usage.apply(three, extras: .init(problem: nil, loginItem: false))
        XCTAssertEqual(rows.map(\.content.item.pinned), [true, true, true])
        XCTAssertEqual(StatusGlyph.Content(three.status).meters.map(\.caption), ["Claude", "Codex 5H", "Codex 7D"])
    }

    func testNewReadingsUpdateTheRowsInPlace() {
        let usage = UsageMenu()
        usage.apply(view(snapshot()), extras: .init(problem: nil, loginItem: nil))
        XCTAssertNil(usage.menu.item(withTitle: "Launch at Login"))
        let before = usage.menu.items.compactMap { $0.view as? LimitRowView }

        // The same limits with a new choice: an open menu must not be rebuilt under the pointer.
        engine.togglePin("codex.fiveHour")
        usage.apply(view(snapshot()), extras: .init(problem: nil, loginItem: nil))
        let after = usage.menu.items.compactMap { $0.view as? LimitRowView }
        XCTAssertEqual(before.map(ObjectIdentifier.init), after.map(ObjectIdentifier.init))
        XCTAssertEqual(after.map(\.content.item.pinned), [false, true, false])

        // A provider that stops reporting changes the arrangement, which rebuilds it.
        usage.apply(view(snapshot(codex: false)), extras: .init(problem: nil, loginItem: nil))
        let rebuilt = usage.menu.items.compactMap { $0.view as? LimitRowView }
        XCTAssertEqual(rebuilt.map(\.content.item.id), ["claude.weekly"])
        XCTAssertNotEqual(rebuilt.map(ObjectIdentifier.init), [ObjectIdentifier(before[0])])
    }

    func testAnUnchangedViewLeavesTheMenuAlone() {
        let usage = UsageMenu()
        let extras = UsageMenu.Extras(problem: nil, loginItem: false)
        XCTAssertTrue(usage.apply(view(snapshot()), extras: extras))
        // The status item is redrawn on every poll and whenever the menu bar reports its
        // appearance; with nothing new to show, that must not write to the menu again.
        XCTAssertFalse(usage.apply(view(snapshot()), extras: extras))
        engine.setRemaining(true)
        XCTAssertTrue(usage.apply(view(snapshot()), extras: extras))
        XCTAssertTrue(usage.apply(view(snapshot()), extras: .init(problem: nil, loginItem: true)))
        XCTAssertFalse(usage.apply(view(snapshot()), extras: .init(problem: nil, loginItem: true)))
    }

    func testTenSecondsLaterTheStatusItemIsTheSamePicture() {
        // The pace mark moves with the clock, so the same reading ten seconds on is a
        // different view. It is not a different picture: drawing it again every poll
        // redrew the menu bar item for a mark that had moved a few thousandths of a point.
        let text = snapshot()
        let first = view(text)
        let later = engine.view(snapshot: text, connected: true, now: now.addingTimeInterval(10))!
        XCTAssertNotEqual(first.status.meters.map(\.pace), later.status.meters.map(\.pace))
        XCTAssertEqual(StatusGlyph.Content(first.status), StatusGlyph.Content(later.status))

        // The same holds with two limits in the menu bar.
        engine.togglePin("claude.weekly")
        engine.togglePin("codex.weekly")
        let pair = view(text)
        let pairLater = engine.view(snapshot: text, connected: true, now: now.addingTimeInterval(10))!
        XCTAssertEqual(pair.status.meters.count, 2)
        XCTAssertNotEqual(pair.status, pairLater.status)
        XCTAssertEqual(StatusGlyph.Content(pair.status), StatusGlyph.Content(pairLater.status))
    }

    func testWithoutReadingsTheMenuSaysWhy() {
        let usage = UsageMenu()
        usage.apply(view(nil, connected: false), extras: .init(problem: nil, loginItem: nil))
        XCTAssertEqual(titles(usage.menu), ["Waiting for usage data…", "---", "Show Percent Left", "Show Percent Used", "Notify at Limits", "---", "Quit Model Monitor"])
        XCTAssertEqual(usage.menu.items[0].isEnabled, false)

        usage.apply(view(nil, connected: false), extras: .init(problem: "Node.js 22.12 or newer is needed and was not found.", loginItem: nil))
        XCTAssertEqual(usage.menu.items[0].title, "Node.js 22.12 or newer is needed and was not found.")

        // The bridge went away after a reading: the last values stay, under a line that says so.
        usage.apply(view(snapshot(), connected: false), extras: .init(problem: nil, loginItem: nil))
        XCTAssertEqual(Array(titles(usage.menu).prefix(3)), ["Usage bridge offline. Showing the last reading.", "Show in Menu Bar (Up to Three)", "Claude 7D 40%"])
        XCTAssertTrue(usage.menu.items.compactMap { $0.view as? LimitRowView }.allSatisfy(\.content.item.stale))
    }

    func testAnAppThatCannotReadUsageSaysWhyInItsMenu() {
        // The menu is the only place for it: the item in the menu bar has no tooltip.
        let usage = UsageMenu()
        usage.apply(problem: "Model Monitor is incomplete. Build it again.")
        XCTAssertEqual(titles(usage.menu), ["Model Monitor is incomplete. Build it again.", "---", "Quit Model Monitor"])
        XCTAssertEqual(usage.menu.items.map(\.isEnabled), [false, false, true])

        // Said again, it is the same menu, item for item.
        let quit = usage.menu.items[2]
        usage.apply(problem: "Model Monitor is incomplete. Build it again.")
        XCTAssertTrue(usage.menu.items[2] === quit)

        // A view takes the menu back.
        usage.apply(view(snapshot()), extras: .init(problem: nil, loginItem: nil))
        XCTAssertEqual(titles(usage.menu).first, UsageMenu.chooserTitle)
        XCTAssertEqual(titles(usage.menu).last, "Quit Model Monitor")
    }

    /// Codex with a credit balance, which is all the bridge publishes about credits.
    private func creditsSnapshot(balance: Double? = 66_279) -> String {
        var codex: [String: Any] = ["status": "ok", "fetchedAt": ISO8601DateFormatter().string(from: now), "weekly": window(20, elapsed: 0.5, days: 7)]
        if let balance { codex["credits"] = ["balance": balance] }
        let root: [String: Any] = ["schemaVersion": 1, "status": "ok", "codex": codex]
        return String(data: try! JSONSerialization.data(withJSONObject: root), encoding: .utf8)!
    }

    func testACreditBalanceIsALineThatIsNotAChoice() {
        let usage = UsageMenu()
        usage.apply(view(creditsSnapshot()), extras: .init(problem: nil, loginItem: nil))
        XCTAssertEqual(titles(usage.menu), [
            "Show in Menu Bar (Up to Three)", "Codex 7D 20%", "Codex credits: 66,279 left", "Automatic",
            "---", "Show Percent Left", "Show Percent Used", "Notify at Limits", "---", "Quit Model Monitor",
        ])
        let note = usage.menu.item(at: 2)!
        XCTAssertFalse(note.isEnabled)
        XCTAssertNil(note.view)
        XCTAssertNil(note.action)
        // The limit above it is a row as it is without credits.
        let row = usage.menu.item(at: 1)!
        XCTAssertEqual(row.view?.frame.width, LimitRowView.width)
        XCTAssertTrue(row.toolTip?.hasPrefix("Resets ") ?? false)

        // A new balance changes the line in place: an open menu is not rebuilt for it.
        usage.apply(view(creditsSnapshot(balance: 66_000)), extras: .init(problem: nil, loginItem: nil))
        XCTAssertTrue(usage.menu.item(at: 1) === row)
        XCTAssertTrue(usage.menu.item(at: 2) === note)
        XCTAssertEqual(note.title, "Codex credits: 66,000 left")

        // Without credits there is no line.
        usage.apply(view(creditsSnapshot(balance: nil)), extras: .init(problem: nil, loginItem: nil))
        XCTAssertEqual(Array(titles(usage.menu).prefix(3)), ["Show in Menu Bar (Up to Three)", "Codex 7D 20%", "Automatic"])
    }

    func testTheHostDrawsOnlyAFewShortNotes() {
        var view = view(creditsSnapshot())
        let note = view.notes[0]
        XCTAssertEqual(note, "Codex credits: 66,279 left")
        view.notes = [note, String(repeating: "x", count: 200), "", note, note, note]
        XCTAssertEqual(view.validated().notes, [note, note, note])
    }

    func testAPaceMarkNearAnEndLeavesAMenuRowsBarItsRoundEnds() {
        // A row's bar runs from 102 to 260 pt, between 11 and 16 pt from the top. Its
        // mark is 2 pt wide with a point clear on each side. At the very end the mark
        // and those gaps cut the bar's round end off, so the mark stops 4 pt from it.
        let fetchedAt = ISO8601DateFormatter().string(from: now)
        let root: [String: Any] = ["schemaVersion": 1, "status": "ok", "claude": ["status": "ok", "fetchedAt": fetchedAt, "weekly": window(12, elapsed: 0.99, days: 7)]]
        let content = LimitRowView.Content.rows(of: view(String(data: try! JSONSerialization.data(withJSONObject: root), encoding: .utf8)!))[0]
        XCTAssertEqual(content.item.pace ?? 0, 0.99, accuracy: 0.001)

        func drawn(_ content: LimitRowView.Content) -> NSBitmapImageRep {
            let row = LimitRowView(content: content)
            row.appearance = NSAppearance(named: .darkAqua)
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(row.bounds.width * 2), pixelsHigh: Int(row.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )!
            rep.size = row.bounds.size
            row.cacheDisplay(in: row.bounds, to: rep)
            return rep
        }
        /// The pixel that covers a point of the row, measured from its top-left corner.
        func ink(_ rep: NSBitmapImageRep, _ x: CGFloat, _ y: CGFloat = 13.5) -> CGFloat {
            rep.colorAt(x: Int(x * 2), y: Int(y * 2))?.alphaComponent ?? 0
        }
        let track = 0.05...0.3

        // Counting up, two hours before the reset: the mark is at the far end.
        let late = drawn(content)
        XCTAssertTrue(track.contains(ink(late, 253)), "the track before the mark")
        XCTAssertEqual(ink(late, 254.5), 0, accuracy: 0.02, "the gap before the mark")
        XCTAssertGreaterThan(ink(late, 255.5), 0.6, "the pace mark")
        XCTAssertGreaterThan(ink(late, 256.5), 0.6, "the pace mark")
        XCTAssertEqual(ink(late, 257.5), 0, accuracy: 0.02, "the gap after the mark")
        XCTAssertTrue(track.contains(ink(late, 258.5)), "the end beyond the mark")
        XCTAssertTrue(track.contains(ink(late, 259)), "the end beyond the mark")
        XCTAssertEqual(ink(late, 259.5, 11), 0, accuracy: 0.02, "the end is round: its corner is clear")

        // The same reading counting down: the bar is what is left, and the mark, which
        // drains with the window, is at the start.
        var left = content
        left.remaining = true
        left.item.fraction = 0.88
        left.item.pace = 0.01
        let early = drawn(left)
        XCTAssertGreaterThan(ink(early, 102.5), 0.6, "the end before the mark")
        XCTAssertGreaterThan(ink(early, 103), 0.6, "the end before the mark")
        XCTAssertEqual(ink(early, 102, 11), 0, accuracy: 0.02, "the end is round: its corner is clear")
        XCTAssertEqual(ink(early, 104.5), 0, accuracy: 0.02, "the gap before the mark")
        XCTAssertGreaterThan(ink(early, 105.5), 0.6, "the pace mark")
        XCTAssertGreaterThan(ink(early, 106.5), 0.6, "the pace mark")
        XCTAssertEqual(ink(early, 107.5), 0, accuracy: 0.02, "the gap after the mark")
        XCTAssertGreaterThan(ink(early, 109), 0.6, "what is left, after the mark")
    }
}

final class StatusGlyphTests: XCTestCase {
    private let dark = NSAppearance(named: .darkAqua)!

    func testTheItemKeepsOneNameWhateverItReads() {
        // A menu bar manager knew the item as "<app>:<accessibility name>". With the reading
        // in the name, each new percentage was a new item to arrange, and it ended up hidden.
        let low = MenuBarView.Status(meters: [.init(text: "59", fraction: 0.59, pace: 0.7, tone: .calm)], spoken: "Fable 7D 59% used")
        let high = MenuBarView.Status(meters: [.init(text: "91", fraction: 0.91, pace: 0.7, tone: .critical)], spoken: "Claude 7D 91% used")
        XCTAssertEqual(StatusItemAccessibility.label, "Model Monitor")
        XCTAssertEqual(StatusItemAccessibility.value(low), "Fable 7D 59% used")
        XCTAssertEqual(StatusItemAccessibility.value(high), "Claude 7D 91% used")
    }

    func testThePaceMarkIsComparedAsItIsDrawn() {
        func content(pace: Double?) -> StatusGlyph.Meter {
            .init(MenuBarView.Meter(text: "40", fraction: 0.4, pace: pace, tone: .calm))
        }
        // Ten seconds of a week: far less than the half point the mark is drawn to.
        XCTAssertEqual(content(pace: 0.7), content(pace: 0.7 + 10.0 / (7 * 86400)))
        // Half a point along the 17 pt bar is a move that shows.
        XCTAssertNotEqual(content(pace: 0.7), content(pace: 0.7 + 1.0 / 34))
        XCTAssertEqual(content(pace: 0).pace, 0)
        XCTAssertEqual(content(pace: 1).pace, 1)
        XCTAssertNil(content(pace: nil).pace)
    }

    private func meter(_ text: String, _ tone: MenuBarView.Tone, fraction: CGFloat = 0.5, pace: CGFloat? = 0.4, caption: String = "", stale: Bool = false, remaining: Bool = true) -> StatusGlyph.Meter {
        .init(caption: caption, text: text, fraction: fraction, pace: pace, tone: tone, stale: stale, remaining: remaining)
    }

    /// The number the menu bar chose by itself.
    private func image(_ text: String, _ tone: MenuBarView.Tone, fraction: CGFloat = 0.5, pace: CGFloat? = 0.4, stale: Bool = false) -> NSImage {
        StatusGlyph.image(for: .init([meter(text, tone, fraction: fraction, pace: pace, stale: stale)]), appearance: dark)
    }

    /// The pill of a pinned limit. Its number is not drawn, so none is asked for.
    private func pill(_ caption: String, _ fraction: CGFloat, _ tone: MenuBarView.Tone = .calm, pace: CGFloat? = nil, stale: Bool = false, remaining: Bool = true) -> StatusGlyph.Meter {
        meter("50", tone, fraction: fraction, pace: pace, caption: caption, stale: stale, remaining: remaining)
    }

    private func pills(_ meters: StatusGlyph.Meter..., appearance: NSAppearance? = nil) -> NSImage {
        StatusGlyph.image(for: .init(meters), appearance: appearance ?? dark)
    }

    func testOnlyAWarningCarriesColour() {
        // A template image is tinted by the menu bar; a coloured one is drawn as given.
        XCTAssertTrue(image("40", .calm).isTemplate)
        XCTAssertTrue(image("40", .calm, stale: true).isTemplate)
        // Out of date, the number is drawn in plain ink whatever its state was.
        XCTAssertTrue(image("66", .warn, stale: true).isTemplate)
        XCTAssertTrue(StatusGlyph.image(for: .init([]), appearance: dark).isTemplate)
        XCTAssertFalse(image("66", .warn).isTemplate)
        XCTAssertFalse(image("91", .critical).isTemplate)
        // Pills are one image: tinted by the menu bar while none is short of its pace, and
        // drawn in colour as soon as one is. One that is out of date keeps the colour it had.
        XCTAssertTrue(pills(pill("Claude", 0.6, pace: 0.4), pill("Fable", 0.5, stale: true)).isTemplate)
        XCTAssertFalse(pills(pill("Claude", 0.6, pace: 0.4), pill("Fable", 0.3, pace: 0.4)).isTemplate)
        XCTAssertFalse(pills(pill("5H", 0.07, .critical), pill("7D", 0.3)).isTemplate)
        XCTAssertFalse(pills(pill("Claude", 0.3, pace: 0.4, stale: true)).isTemplate)
        // Counting up, short of the pace is above it.
        XCTAssertFalse(pills(pill("Claude", 0.6, pace: 0.4, remaining: false)).isTemplate)
        XCTAssertTrue(pills(pill("Claude", 0.3, pace: 0.4, remaining: false)).isTemplate)
        // Three quarters used within the pace is a warning elsewhere. In a pill amber says
        // one thing, that the limit is used too fast.
        XCTAssertTrue(pills(pill("Claude", 0.2, .warn, pace: 0.1)).isTemplate)
    }

    func testTheItemStaysAsNarrowAsAnIcon() {
        for text in ["0", "7", "40", "88"] {
            XCTAssertEqual(image(text, .calm).size, NSSize(width: 17, height: 18), text)
        }
        // Three digits take the condensed face and stay within a few points of two.
        XCTAssertLessThanOrEqual(image("100", .critical).size.width, 23)
        XCTAssertEqual(StatusGlyph.image(for: .init([]), appearance: dark).size, NSSize(width: 16, height: 18))
    }

    func testPinnedLimitsArePillsOfOneSize() {
        // 50 pt for "Claude" and 6 pt between two, as tall as the menu bar lets an item be.
        XCTAssertEqual(pills(pill("Claude", 0.34)).size, NSSize(width: 50, height: 22))
        XCTAssertEqual(pills(pill("Claude", 0.34), pill("Fable", 0.59)).size, NSSize(width: 106, height: 22))
        XCTAssertEqual(pills(pill("Claude", 0.34), pill("Fable", 0.59), pill("Codex", 0.7)).size, NSSize(width: 162, height: 22))
        XCTAssertEqual(NSStatusBar.system.thickness, 22)
        // No number is drawn, so no reading changes the width.
        XCTAssertEqual(pills(pill("Claude", 0, .critical), pill("Fable", 1, pace: 0.5)).size, NSSize(width: 106, height: 22))
        // A name of two characters takes the least a pill may be.
        XCTAssertEqual(pills(pill("5H", 0.07, .critical), pill("7D", 0.34, pace: 0.5)).size, NSSize(width: 70, height: 22))
        // The longest name sets the width of every pill, so that two levels compare by eye.
        let long = pills(pill("Codex 5H", 0.5), pill("Kimi", 1)).size
        XCTAssertEqual(long.width, long.width.rounded())
        XCTAssertGreaterThan(long.width, 106)
        XCTAssertEqual(alpha(bitmap(pills(pill("Codex 5H", 0.5), pill("Kimi", 1))), x: long.width - 2, y: 11), 1, accuracy: 0.02)
        // The limit the menu bar chose by itself has no name and is still the number over
        // its bar, as wide as an icon.
        XCTAssertEqual(image("40", .calm).size, NSSize(width: 17, height: 18))
    }

    func testAPillIsFilledWithWhatIsLeftInsideAnOutline() {
        // 59% of 50 pt is 29.5, filled to the whole point. The pill stands between 2 and
        // 20 pt from the bottom. The rows sampled here are clear of the name.
        let drawn = bitmap(pills(pill("Fable", 0.59), pill("Claude", 0.5)))
        for y in [2.5, 4, 18, 19.5] as [CGFloat] {
            XCTAssertEqual(alpha(drawn, x: 10, y: y), 1, accuracy: 0.02, "the fill at \(y)")
            XCTAssertEqual(alpha(drawn, x: 29.5, y: y), 1, accuracy: 0.02, "the end of the fill at \(y)")
        }
        XCTAssertEqual(alpha(drawn, x: 30, y: 4), 0, accuracy: 0.02, "past the fill the pill is clear")
        XCTAssertEqual(alpha(drawn, x: 30, y: 18), 0, accuracy: 0.02, "past the fill the pill is clear")
        // What is empty is an outline a point wide, inside the pill, in half the ink.
        for (x, y) in [(33, 2), (33, 2.5), (33, 19), (33, 19.5), (49, 11), (49.5, 11)] as [(CGFloat, CGFloat)] {
            XCTAssertEqual(alpha(drawn, x: x, y: y), 0.5, accuracy: 0.02, "the outline at \(x), \(y)")
        }
        for (x, y) in [(33, 3), (33, 18.5), (48.5, 11)] as [(CGFloat, CGFloat)] {
            XCTAssertEqual(alpha(drawn, x: x, y: y), 0, accuracy: 0.02, "inside the outline at \(x), \(y)")
        }
        // Nothing is drawn around the pill, and its corners are round.
        for (x, y) in [(10, 1.5), (10, 20), (52, 11), (0, 2), (0, 19.5), (49.5, 2), (49.5, 19.5), (1, 2.5)] as [(CGFloat, CGFloat)] {
            XCTAssertEqual(alpha(drawn, x: x, y: y), 0, accuracy: 0.06, "outside at \(x), \(y)")
        }
        // With a radius of 6 pt, not half the height: a full capsule is clear here.
        XCTAssertEqual(alpha(drawn, x: 2.5, y: 4), 1, accuracy: 0.02)
    }

    func testALittleLeftIsAtLeastTwoPoints() {
        func level(_ fraction: CGFloat) -> NSBitmapImageRep { bitmap(pills(pill("Claude", fraction))) }
        // 1% of 50 pt is half a point, which would be next to nothing.
        XCTAssertEqual(alpha(level(0.01), x: 1.5, y: 11), 1, accuracy: 0.02)
        XCTAssertEqual(alpha(level(0.01), x: 2, y: 11), 0, accuracy: 0.02)
        // Nothing left is the outline alone, and all of it is the whole pill.
        XCTAssertEqual(alpha(level(0), x: 0.5, y: 11), 0.5, accuracy: 0.02)
        XCTAssertEqual(alpha(level(0), x: 1.5, y: 11), 0, accuracy: 0.02)
        XCTAssertEqual(alpha(level(1), x: 49.5, y: 11), 1, accuracy: 0.02)
    }

    func testTheNameIsCutOutOfTheFillAndInkedBesideIt() {
        let full = bitmap(pills(pill("Claude", 1))), empty = bitmap(pills(pill("Claude", 0)))
        var ink: [NSPoint] = []
        // All of the pill inside its outline, which curves in at the corners.
        for x in stride(from: CGFloat(3), to: 47, by: 0.5) {
            for y in stride(from: CGFloat(5), to: 17, by: 0.5) {
                let drawn = alpha(empty, x: x, y: y)
                // One name in one place: what is ink on the empty pill is a hole in the full one.
                XCTAssertEqual(alpha(full, x: x, y: y), 1 - drawn, accuracy: 0.03, "\(x), \(y)")
                if drawn > 0.5 { ink.append(NSPoint(x: x, y: y)) }
            }
        }
        XCTAssertTrue(ink.contains { alpha(full, x: $0.x, y: $0.y) < 0.02 }, "the menu bar shows through the name")
        // It stands in the middle of the pill, which is 50 pt wide and lies between 2 and
        // 20 pt: capitals 8.5 pt tall, and an "l" a little taller, on a baseline at 7 pt.
        let left = ink.map(\.x).min() ?? 0, right = ink.map(\.x).max() ?? 0
        XCTAssertEqual(left, 49.5 - right, accuracy: 1)
        XCTAssertEqual(ink.map(\.y).min(), 7)
        XCTAssertEqual(ink.map(\.y).max() ?? 0, 15.5, accuracy: 0.5)
        // A level that ends inside the name splits it there.
        let half = bitmap(pills(pill("Claude", 0.5)))
        for point in ink {
            XCTAssertEqual(alpha(half, x: point.x, y: point.y), alpha(point.x < 25 ? full : empty, x: point.x, y: point.y), accuracy: 0.03)
        }
    }

    func testCuttingTheNameOutLeavesWhatIsBehindAlone() {
        // Drawn as an image it is put together by itself first. Its representation draws
        // straight into whatever is behind it, and cutting the name out of that, not out of
        // the fill, would punch a hole in it.
        let glyph = pills(pill("Claude", 1)), name = bitmap(glyph)
        let drawn = bitmap(size: glyph.size) {
            NSColor(srgbRed: 0.55, green: 0.32, blue: 0.14, alpha: 1).setFill()
            NSRect(origin: .zero, size: glyph.size).fill()
            glyph.representations[0].draw(in: NSRect(origin: .zero, size: glyph.size))
        }
        var shown = 0
        for x in stride(from: CGFloat(4), to: 46, by: 0.5) {
            for y in stride(from: CGFloat(5), to: 17, by: 0.5) {
                XCTAssertEqual(alpha(drawn, x: x, y: y), 1, accuracy: 0.01)
                guard alpha(name, x: x, y: y) < 0.02 else { continue }
                shown += 1
                XCTAssertEqual(color(drawn, x: x, y: y).redComponent, 0.55, accuracy: 0.03)
            }
        }
        XCTAssertGreaterThan(shown, 20)
    }

    func testAPillIsItsLevelAndNoMarkForThePace() {
        // A dot under it was not understood, and a line across it split the name in two.
        for level in [0, 0.34, 1] as [CGFloat] {
            let plain = bitmap(pills(pill("Claude", level), pill("Fable", 0.5)))
            for pace in [0, 0.2, 0.3] as [CGFloat] where level == 0 || pace <= level {
                // Counting up from nothing, or down with some to spare: never amber.
                let paced = bitmap(pills(pill("Claude", level, pace: level == 0 ? 0 : pace), pill("Fable", 0.5, pace: pace)))
                for x in stride(from: CGFloat(0), to: 106, by: 0.5) {
                    for y in stride(from: CGFloat(0), to: 22, by: 0.5) { XCTAssertEqual(alpha(paced, x: x, y: y), alpha(plain, x: x, y: y), "\(level), \(pace): \(x), \(y)") }
                }
            }
        }
    }

    func testAPillTurnsAmberWhenItIsUsedTooFast() {
        // 4% of the window behind an even pace, whichever way it counts.
        XCTAssertTrue(pills(pill("Claude", 0.37, pace: 0.40)).isTemplate)
        XCTAssertFalse(pills(pill("Claude", 0.35, pace: 0.40)).isTemplate)
        XCTAssertTrue(pills(pill("Claude", 0.63, pace: 0.60, remaining: false)).isTemplate)
        XCTAssertFalse(pills(pill("Claude", 0.65, pace: 0.60, remaining: false)).isTemplate)
        // The whole fill, up to its level, and nothing beyond it.
        let drawn = bitmap(pills(pill("Claude", 0.35, pace: 0.60)))
        for x in [4, 10, 17.5] as [CGFloat] { XCTAssertTrue(isColor(color(drawn, x: x, y: 18), 0xff9f0a), "\(x)") }
        for x in [18, 30, 40] as [CGFloat] { XCTAssertEqual(alpha(drawn, x: x, y: 18), 0, accuracy: 0.02, "\(x)") }
        // Too early in a window to forecast there is no pace to be ahead of.
        XCTAssertTrue(pills(pill("Claude", 0.1, remaining: true)).isTemplate)
    }

    /// The colours a pill is made of, read off its picture.
    private func parts(_ meter: StatusGlyph.Meter, _ appearance: NSAppearance) -> (fill: NSColor, rest: NSColor, names: [NSColor]) {
        // A calm pill beside it would be a template; a warning makes the image coloured.
        let drawn = bitmap(pills(meter, pill("Fable", 0.2, pace: 0.5), appearance: appearance))
        var names: [NSColor] = []
        for x in stride(from: CGFloat(4), to: 46, by: 0.5) {
            for y in stride(from: CGFloat(7), to: 15.5, by: 0.5) { names.append(color(drawn, x: x, y: y)) }
        }
        return (color(drawn, x: 1.5, y: 11), color(drawn, x: 44, y: 4), names)
    }

    private func isColor(_ color: NSColor, _ hex: UInt32) -> Bool {
        let wanted = [(hex >> 16) & 0xff, (hex >> 8) & 0xff, hex & 0xff].map { CGFloat($0) / 255 }
        return color.alphaComponent > 0.97 && zip([color.redComponent, color.greenComponent, color.blueComponent], wanted).allSatisfy { abs($0 - $1) < 0.03 }
    }

    func testTheNameReadsOnEveryPart() {
        let light = NSAppearance(named: .aqua)!
        for (appearance, ink, amber, onAmber, red) in [(dark, 0xffffff, 0xff9f0a, 0x1d1d1f, 0xd92d20), (light, 0x000000, 0xc27c0e, 0xffffff, 0xd63b2f)] as [(NSAppearance, UInt32, UInt32, UInt32, UInt32)] {
            // Within its pace, beside one that is not: the menu bar's own ink, and the
            // name cut out of the fill.
            let calm = parts(pill("Claude", 0.6, pace: 0.4), appearance)
            XCTAssertTrue(isColor(calm.fill, ink))
            XCTAssertEqual(calm.rest.alphaComponent, 0, accuracy: 0.02)
            XCTAssertTrue(calm.names.contains { $0.alphaComponent < 0.02 })
            XCTAssertTrue(calm.names.contains { isColor($0, ink) })

            // Short of its pace: an amber fill with the name printed on it. The name beside
            // the fill keeps the ink.
            let ahead = parts(pill("Claude", 0.5, pace: 0.7), appearance)
            XCTAssertTrue(isColor(ahead.fill, amber))
            XCTAssertEqual(ahead.rest.alphaComponent, 0, accuracy: 0.02)
            XCTAssertTrue(ahead.names.contains { isColor($0, onAmber) })
            XCTAssertTrue(ahead.names.contains { isColor($0, ink) })

            // Nearly used up: a red pill, white for the little that is left and the name.
            let critical = parts(pill("Claude", 0.07, .critical, pace: 0.5), appearance)
            XCTAssertTrue(isColor(critical.fill, 0xffffff))
            XCTAssertTrue(isColor(critical.rest, red))
            XCTAssertTrue(critical.names.contains { isColor($0, 0xffffff) })
            // The red has no outline: its edge is as red as its middle.
            let drawn = bitmap(pills(pill("Claude", 0.07, .critical), appearance: appearance))
            XCTAssertTrue(isColor(color(drawn, x: 30, y: 2.5), red))
            XCTAssertTrue(isColor(color(drawn, x: 49.5, y: 11), red))
            // Should the white reach the name, the name is red on it and not lost.
            XCTAssertTrue(parts(pill("Claude", 0.5, .critical), appearance).names.contains { isColor($0, red) })
        }
    }

    func testWhatIsUsedIsTheRedPartWhicheverWayAPillCounts() {
        let light = NSAppearance(named: .aqua)!
        for (appearance, ink, red) in [(dark, 0xffffff, 0xd92d20), (light, 0x000000, 0xd63b2f)] as [(NSAppearance, UInt32, UInt32)] {
            // 93% used, counting up: the fill is what is used, so the fill is red, with the
            // name in white on it. White on a red ground would be a white pill at 93%.
            let up = bitmap(pills(pill("Claude", 0.93, .critical, pace: 0.5, remaining: false), appearance: appearance))
            XCTAssertTrue(isColor(color(up, x: 1.5, y: 11), red))
            XCTAssertTrue(isColor(color(up, x: 46.5, y: 11), red))
            // What is left is empty, as in any other pill that counts up.
            XCTAssertEqual(alpha(up, x: 49.5, y: 11), 0.5, accuracy: 0.02, "the outline")
            XCTAssertEqual(alpha(up, x: 48, y: 11), 0, accuracy: 0.02, "inside the outline")
            let names = parts(pill("Claude", 0.93, .critical, remaining: false), appearance).names
            XCTAssertTrue(names.contains { isColor($0, 0xffffff) })
            // Beside the fill the name is in the menu bar's ink, never white on nothing.
            XCTAssertTrue(parts(pill("Claude", 0.5, .critical, remaining: false), appearance).names.contains { isColor($0, ink) })

            // With nothing left both ways are one picture, all red.
            let gone = [pill("Claude", 0, .critical), pill("Claude", 1, .critical, remaining: false)].map { bitmap(pills($0, appearance: appearance)) }
            for x in stride(from: CGFloat(0), to: 50, by: 1.5) {
                for y in stride(from: CGFloat(2), to: 20, by: 1.5) {
                    XCTAssertEqual(color(gone[0], x: x, y: y), color(gone[1], x: x, y: y), "\(x), \(y)")
                }
            }
        }
    }

    func testAnOutOfDatePillIsTheSamePictureFaded() {
        let fresh = bitmap(pills(pill("Claude", 0.26, pace: 0.45), pill("Fable", 0.59, pace: 0.45)))
        let stale = bitmap(pills(pill("Claude", 0.26, pace: 0.45, stale: true), pill("Fable", 0.59, pace: 0.45)))
        for x in stride(from: CGFloat(0), to: 50, by: 1.5) {
            for y in stride(from: CGFloat(0.5), to: 22, by: 1.5) {
                XCTAssertEqual(alpha(stale, x: x, y: y), alpha(fresh, x: x, y: y) * 0.45, accuracy: 0.03, "\(x), \(y)")
            }
        }
        // Still amber, and the limit beside it is untouched.
        let fill = color(stale, x: 1.5, y: 11)
        XCTAssertGreaterThan(fill.redComponent - fill.blueComponent, 0.6)
        XCTAssertEqual(alpha(stale, x: 56 + 5, y: 4), 1, accuracy: 0.02)
    }

    func testAPaceMarkNearAnEndLeavesTheBarUnderTheNumberItsRoundEnds() {
        // The bar under a number is 17 pt long and 3 pt thick, between 2 and 5 pt from
        // the bottom, with a point clear on each side of its mark. The mark stops at
        // 14.5 pt, and the last point of the bar stays.
        let late = bitmap(image("40", .calm, fraction: 0.4, pace: 0.99))
        XCTAssertEqual(alpha(late, x: 12.5, y: 3.5), 0.3, accuracy: 0.02, "the track before the mark")
        XCTAssertEqual(alpha(late, x: 13, y: 3.5), 0, accuracy: 0.02, "the gap before the mark")
        XCTAssertEqual(alpha(late, x: 13.5, y: 3.5), 0, accuracy: 0.02, "the gap before the mark")
        XCTAssertEqual(alpha(late, x: 14, y: 3.5), 1, accuracy: 0.02, "the pace mark")
        XCTAssertEqual(alpha(late, x: 14.5, y: 3.5), 1, accuracy: 0.02, "the pace mark")
        XCTAssertEqual(alpha(late, x: 15, y: 3.5), 0, accuracy: 0.02, "the gap after the mark")
        XCTAssertEqual(alpha(late, x: 15.5, y: 3.5), 0, accuracy: 0.02, "the gap after the mark")
        XCTAssertEqual(alpha(late, x: 16, y: 3.5), 0.3, accuracy: 0.02, "the end beyond the mark")

        let early = bitmap(image("0", .calm, fraction: 0, pace: 0.01))
        XCTAssertEqual(alpha(early, x: 0.5, y: 3.5), 0.3, accuracy: 0.02, "the end before the mark")
        XCTAssertEqual(alpha(early, x: 1, y: 3.5), 0, accuracy: 0.02, "the gap before the mark")
        XCTAssertEqual(alpha(early, x: 2, y: 3.5), 1, accuracy: 0.02, "the pace mark")
        XCTAssertEqual(alpha(early, x: 2.5, y: 3.5), 1, accuracy: 0.02, "the pace mark")
        XCTAssertEqual(alpha(early, x: 3.5, y: 3.5), 0, accuracy: 0.02, "the gap after the mark")
        XCTAssertEqual(alpha(early, x: 4, y: 3.5), 0.3, accuracy: 0.02, "the track after the mark")
    }

    func testAPairIsRedrawnOnlyWhenWhatItShowsChanges() {
        let left = meter("40", .calm, caption: "Claude"), right = meter("53", .calm, caption: "Fable")
        XCTAssertEqual(StatusGlyph.Content([left, right]), StatusGlyph.Content([left, right]))
        XCTAssertNotEqual(StatusGlyph.Content([left, right]), StatusGlyph.Content([left, meter("54", .calm, caption: "Fable")]))
        XCTAssertNotEqual(StatusGlyph.Content([left, right]), StatusGlyph.Content([left, meter("53", .warn, caption: "Fable")]))
        XCTAssertNotEqual(StatusGlyph.Content([left, right]), StatusGlyph.Content([left, meter("53", .calm, caption: "Codex")]))
        // Which side a reading is on is part of the picture.
        XCTAssertNotEqual(StatusGlyph.Content([left, right]), StatusGlyph.Content([right, left]))
        XCTAssertNotEqual(StatusGlyph.Content([left]), StatusGlyph.Content([left, right]))

        // Each is a level, so how full it is and whether it is ahead of its pace are part of
        // the picture, and so is whether it is faded.
        XCTAssertNotEqual(StatusGlyph.Content([left, right]), StatusGlyph.Content([meter("40", .calm, fraction: 0.9, caption: "Claude"), right]))
        XCTAssertNotEqual(StatusGlyph.Content([left, right]), StatusGlyph.Content([meter("40", .calm, pace: 0.9, caption: "Claude"), right]))
        XCTAssertNotEqual(StatusGlyph.Content([left, right]), StatusGlyph.Content([meter("40", .calm, caption: "Claude", stale: true), right]))
    }

    func testAPacePassingUnseenIsNoNewPicture() {
        func content(pace: Double) -> StatusGlyph.Content {
            .init(MenuBarView.Status(meters: [
                .init(caption: "Claude", text: "40", fraction: 0.4, pace: pace, tone: .calm),
                .init(caption: "Fable", text: "53", fraction: 0.53, pace: 0.5, tone: .calm),
            ], spoken: ""))
        }
        // A pill does not show its pace, only that the limit is ahead of it.
        XCTAssertEqual(content(pace: 0.1), content(pace: 0.43))
        XCTAssertEqual(content(pace: 0.5), content(pace: 0.9))
        XCTAssertNotEqual(content(pace: 0.43), content(pace: 0.5))
    }

    // MARK: The water

    private func flow(_ levels: [String: CGFloat], _ meters: StatusGlyph.Meter...) -> PillFlow? {
        PillFlow(from: levels, to: .init(meters))
    }

    func testTheWaterRunsToANewLevelAndComesToRest() throws {
        let flow = try XCTUnwrap(flow(["Claude": 0.5, "Fable": 0.6], pill("Claude", 0.26, pace: 0.4), pill("Fable", 0.6, pace: 0.4)))
        // It starts where the last reading left it, without a jump.
        XCTAssertEqual(flow.water(at: 0)[0], .init(level: 0.5, ripple: 0, phase: 0))
        let middle = try XCTUnwrap(flow.water(at: 0.3)[0])
        XCTAssertTrue((0.26..<0.5).contains(middle.level))
        XCTAssertGreaterThan(middle.ripple, 1)
        let late = try XCTUnwrap(flow.water(at: PillFlow.duration - 0.02)[0])
        XCTAssertEqual(late.level, 0.26, accuracy: 0.001)
        XCTAssertEqual(late.ripple, 0, accuracy: 0.01)
        // At rest it is the plain picture. The pill beside it, which did not change, never moved.
        XCTAssertEqual(flow.water(at: PillFlow.duration), [nil, nil])
        for time in stride(from: 0, to: PillFlow.duration, by: 0.1) { XCTAssertNil(flow.water(at: time)[1]) }
    }

    func testOnlyALevelThatShowsMoves() {
        // The same level with another pace, half a point more, and out of date.
        XCTAssertNil(flow(["Claude": 0.6], pill("Claude", 0.6, pace: 0.3)))
        XCTAssertNil(flow(["Claude": 0.6], pill("Claude", 0.605)))
        XCTAssertNil(flow(["Claude": 0.6], pill("Claude", 0.6, stale: true)))
        // The number Automatic shows has no water in it.
        XCTAssertNil(flow([:], meter("40", .calm)))
        // A pill that is new fills up from empty.
        XCTAssertEqual(flow(["Claude": 0.6], pill("Claude", 0.6), pill("Fable", 0.3))?.water(at: 0).map { $0?.level }, [nil, 0])
    }

    func testTheLastMomentOfTheWaterIsThePictureAtRest() throws {
        let meters = [pill("Claude", 0.26, pace: 0.40), pill("Fable", 0.70, pace: 0.58), pill("Codex", 0.07, .critical)]
        let flow = try XCTUnwrap(PillFlow(from: [:], to: .init(meters)))
        func picture(_ water: [PillFlow.Water?]?) -> NSBitmapImageRep { bitmap(StatusGlyph.image(for: .init(meters), appearance: dark, water: water)) }
        let rest = picture(nil), last = picture(flow.water(at: PillFlow.duration - 0.001)), first = picture(flow.water(at: 0))
        for x in stride(from: CGFloat(0), to: 162, by: 0.5) {
            for y in stride(from: CGFloat(0), to: 22, by: 1) {
                XCTAssertEqual(alpha(last, x: x, y: y), alpha(rest, x: x, y: y), accuracy: 0.05, "\(x), \(y)")
            }
        }
        // Empty at first.
        for x in [10, 56 + 10] as [CGFloat] { XCTAssertEqual(alpha(first, x: x, y: 18), 0, accuracy: 0.02) }
    }

    func testTheWaterIsDrawnOnlyWhileItMoves() {
        let water = PillWater()
        var frames: [[PillFlow.Water?]?] = []
        func show(_ level: CGFloat, moves: Bool = true) {
            water.show(.init([pill("Claude", level)]), moves: moves) { frames.append($0) }
        }
        // With Reduce Motion the new level is there at once.
        show(0.6, moves: false)
        XCTAssertEqual(frames, [nil])
        // So is one that has not moved.
        show(0.6)
        XCTAssertEqual(frames, [nil, nil])

        frames = []
        show(0.2)
        XCTAssertEqual(frames.first??.first??.level ?? 0, 0.6, accuracy: 0.02)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        // A reading that comes meanwhile takes the water from where it is.
        let reached = frames.last??.first??.level ?? 0
        XCTAssertTrue((0.21..<0.59).contains(reached), "\(reached)")
        frames = []
        show(0.8)
        XCTAssertEqual(frames.first??.first??.level ?? 0, reached, accuracy: 0.05)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: PillFlow.duration + 0.2))
        XCTAssertEqual(frames.last, .some(nil))
        // Then nothing more is drawn: an idle item leaves the menu bar alone.
        let drawn = frames.count
        XCTAssertLessThanOrEqual(drawn, Int(PillFlow.duration * 30) + 3)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        XCTAssertEqual(frames.count, drawn)
    }

    /// The image as the menu bar would rasterise it on a Retina display.
    private func bitmap(_ image: NSImage) -> NSBitmapImageRep {
        bitmap(size: image.size) { image.draw(in: NSRect(origin: .zero, size: image.size)) }
    }

    private func bitmap(size: NSSize, _ drawing: () -> Void) -> NSBitmapImageRep {
        let scale: CGFloat = 2
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        drawing()
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    /// The pixel that covers a point of the image, measured from its bottom-left corner.
    private func color(_ rep: NSBitmapImageRep, x: CGFloat, y: CGFloat) -> NSColor {
        rep.colorAt(x: Int(x * 2), y: rep.pixelsHigh - 1 - Int(y * 2)) ?? .clear
    }

    private func alpha(_ rep: NSBitmapImageRep, x: CGFloat, y: CGFloat) -> CGFloat {
        color(rep, x: x, y: y).alphaComponent
    }

    func testEveryStateDraws() {
        // Drawing runs the image's handler: fractions at and beyond both ends, with and without a pace mark.
        for (fraction, pace) in [(0.0, nil), (0.004, 0.0), (0.5, 0.5), (1.0, 1.0), (1.0, nil)] as [(CGFloat, CGFloat?)] {
            for tone in [MenuBarView.Tone.calm, .warn, .critical] {
                for stale in [false, true] {
                    let glyph = image("50", tone, fraction: fraction, pace: pace, stale: stale)
                    XCTAssertNotNil(Bitmap.png(pixelsWide: 34, pixelsHigh: 36, scale: 2) { glyph.draw(in: NSRect(origin: .zero, size: glyph.size)) })
                }
                // Beside a second meter of every tone, which decides whether the pair is drawn in colour.
                for other in [MenuBarView.Tone.calm, .warn, .critical] {
                    let both = pills(pill("Claude", fraction, tone, pace: pace), pill("7D", 1 - fraction, other, pace: pace, stale: true))
                    XCTAssertNotNil(Bitmap.png(pixelsWide: Int(both.size.width * 2), pixelsHigh: Int(both.size.height * 2), scale: 2) { both.draw(in: NSRect(origin: .zero, size: both.size)) })
                }
            }
        }
    }

    func testTheIconsetHoldsEverySize() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mm-iconset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertTrue(AppIcon.writeIconset(to: folder.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(names.count, 10)
        let largest = try XCTUnwrap(NSBitmapImageRep(data: try Data(contentsOf: folder.appendingPathComponent("icon_512x512@2x.png"))))
        XCTAssertEqual(largest.pixelsWide, 1024)
    }
}
