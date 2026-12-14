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
        return try! UsageEngine(modelSource: model, menuSource: menu, store: store)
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
            "Show in Menu Bar (Up to Two)", "Claude 7D 40%", "Codex 5H 12%", "Codex 7D 30%", "Automatic",
            "---", "Show Percent Left", "Notify at Limits", "---", "Launch at Login", "Quit Model Monitor",
        ])
        let rows = usage.menu.items.compactMap { $0.view as? LimitRowView }
        XCTAssertEqual(rows.map(\.content.item.id), ["claude.weekly", "codex.fiveHour", "codex.weekly"])
        // Every row names its provider: each is a choice by itself, and a second
        // limit without a name reads as belonging to nothing.
        XCTAssertEqual(rows.map(\.content.provider), ["Claude", "Codex", "Codex"])
        XCTAssertEqual(rows.map(\.frame.size), Array(repeating: NSSize(width: LimitRowView.width, height: LimitRowView.height), count: 3))
        XCTAssertEqual(usage.menu.item(withTitle: "Automatic")?.state, .on)
        XCTAssertEqual(usage.menu.item(withTitle: "Show Percent Left")?.state, .off)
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
        perform("Notify at Limits")
        perform("Launch at Login")
        XCTAssertEqual(pinned, ["codex.weekly", "claude.weekly"])
        XCTAssertEqual(automatic, 1)
        // Each toggle asks for the opposite of what the menu shows.
        XCTAssertEqual(remaining, [true])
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
        XCTAssertEqual(usage.menu.item(withTitle: "Launch at Login")?.state, .on)
        // Off here, so being blocked in System Settings is beside the point.
        XCTAssertEqual(usage.menu.item(withTitle: "Notify at Limits")?.state, .off)

        engine.setNotify(true)
        usage.apply(view(snapshot()), extras: .init(problem: nil, loginItem: true, notificationsBlocked: true))
        XCTAssertEqual(usage.menu.item(withTitle: "Notify at Limits (Off in System Settings)")?.state, .on)
    }

    func testTwoPinnedLimitsAreBothCheckedAndBothInTheMenuBar() {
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
        XCTAssertEqual(content.meters.map(\.tone), [.calm, .warn])
        // Each bar under the name that tells it from the other.
        XCTAssertEqual(content.meters.map(\.caption), ["Claude", "Codex"])
        XCTAssertEqual(StatusItemAccessibility.value(pair.status), "Claude 7D 40% used, Codex 7D 30% used")
        // The item keeps its name, so a menu bar manager still knows it as the same item.
        XCTAssertEqual(StatusItemAccessibility.label, "Model Monitor")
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
        XCTAssertEqual(titles(usage.menu), ["Waiting for usage data…", "---", "Show Percent Left", "Notify at Limits", "---", "Quit Model Monitor"])
        XCTAssertEqual(usage.menu.items[0].isEnabled, false)

        usage.apply(view(nil, connected: false), extras: .init(problem: "Node.js 22.12 or newer is needed and was not found.", loginItem: nil))
        XCTAssertEqual(usage.menu.items[0].title, "Node.js 22.12 or newer is needed and was not found.")

        // The bridge went away after a reading: the last values stay, under a line that says so.
        usage.apply(view(snapshot(), connected: false), extras: .init(problem: nil, loginItem: nil))
        XCTAssertEqual(Array(titles(usage.menu).prefix(3)), ["Usage bridge offline. Showing the last reading.", "Show in Menu Bar (Up to Two)", "Claude 7D 40%"])
        XCTAssertTrue(usage.menu.items.compactMap { $0.view as? LimitRowView }.allSatisfy(\.content.item.stale))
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
            "Show in Menu Bar (Up to Two)", "Codex 7D 20%", "Codex credits: 66,279 left", "Automatic",
            "---", "Show Percent Left", "Notify at Limits", "---", "Quit Model Monitor",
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
        XCTAssertEqual(Array(titles(usage.menu).prefix(3)), ["Show in Menu Bar (Up to Two)", "Codex 7D 20%", "Automatic"])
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
        let low = MenuBarView.Status(meters: [.init(text: "59", fraction: 0.59, pace: 0.7, tone: .calm)], tooltip: "", spoken: "Fable 7D 59% used")
        let high = MenuBarView.Status(meters: [.init(text: "91", fraction: 0.91, pace: 0.7, tone: .critical)], tooltip: "", spoken: "Claude 7D 91% used")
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

    private func meter(_ text: String, _ tone: MenuBarView.Tone, fraction: CGFloat = 0.5, pace: CGFloat? = 0.4, caption: String = "") -> StatusGlyph.Meter {
        .init(caption: caption, text: text, fraction: fraction, pace: pace, tone: tone)
    }

    private func image(_ text: String, _ tone: MenuBarView.Tone, fraction: CGFloat = 0.5, pace: CGFloat? = 0.4) -> NSImage {
        StatusGlyph.image(for: .init([meter(text, tone, fraction: fraction, pace: pace)]), appearance: dark)
    }

    private func pair(_ left: StatusGlyph.Meter, _ right: StatusGlyph.Meter) -> NSImage {
        StatusGlyph.image(for: .init([left, right]), appearance: dark)
    }

    func testOnlyAWarningCarriesColour() {
        // A template image is tinted by the menu bar; a coloured one is drawn as given.
        XCTAssertTrue(image("40", .calm).isTemplate)
        XCTAssertTrue(image("40", .stale).isTemplate)
        XCTAssertTrue(StatusGlyph.image(for: .init([]), appearance: dark).isTemplate)
        XCTAssertFalse(image("66", .warn).isTemplate)
        XCTAssertFalse(image("91", .critical).isTemplate)
        // Two meters are one image: tinted by the menu bar while both are calm, and
        // drawn in colour as soon as either one warns.
        XCTAssertTrue(pair(meter("40", .calm, caption: "Claude"), meter("53", .stale, caption: "Fable")).isTemplate)
        XCTAssertFalse(pair(meter("40", .calm, caption: "Claude"), meter("66", .warn, caption: "Fable")).isTemplate)
        XCTAssertFalse(pair(meter("91", .critical, caption: "5H"), meter("30", .stale, caption: "7D")).isTemplate)
    }

    func testTheItemStaysAsNarrowAsAnIcon() {
        for text in ["0", "7", "40", "88"] {
            XCTAssertEqual(image(text, .calm).size, NSSize(width: 17, height: 18), text)
        }
        // Three digits take the condensed face and stay within a few points of two.
        XCTAssertLessThanOrEqual(image("100", .critical).size.width, 23)
        XCTAssertEqual(StatusGlyph.image(for: .init([]), appearance: dark).size, NSSize(width: 16, height: 18))
    }

    func testTwoMetersAreCaptionedBars() {
        func named(_ claude: String, _ fable: String) -> NSImage {
            pair(meter(claude, .calm, caption: "Claude"), meter(fable, .calm, caption: "Fable"))
        }
        // Two 34 pt columns of five cells, 8 pt apart, as tall as the menu bar lets an
        // item be.
        let size = named("6", "10").size
        XCTAssertEqual(size, NSSize(width: 76, height: 22))
        XCTAssertEqual(size.height, NSStatusBar.system.thickness)
        // No number is drawn, so no reading changes the width.
        XCTAssertEqual(named("40", "53").size, size)
        XCTAssertEqual(named("100", "9").size, size)
        // Two periods of one provider are shorter names over the same five cells.
        XCTAssertEqual(pair(meter("12", .calm, caption: "5H"), meter("100", .critical, caption: "7D")).size, size)
        // The limit the menu bar chose by itself has no caption and is still the number
        // over its bar, as wide as an icon.
        XCTAssertEqual(image("40", .calm).size, NSSize(width: 17, height: 18))
    }

    func testOnePinnedLimitIsACaptionedBarToo() {
        // Unpinning one of two must not turn the other back into a number: a pinned
        // limit carries its name, and a named meter is drawn as a bar.
        let alone = StatusGlyph.image(for: .init([meter("40", .calm, fraction: 0.5, pace: 0.75, caption: "Claude")]), appearance: dark)
        XCTAssertEqual(alone.size, NSSize(width: 34, height: 22))
        let drawn = bitmap(alone)
        XCTAssertEqual(alpha(drawn, x: 2, y: 7), 1, accuracy: 0.02, "a full cell")
        XCTAssertEqual(alpha(drawn, x: 24, y: 7), 0.3, accuracy: 0.02, "an empty cell")
        XCTAssertEqual(alpha(drawn, x: 25.5, y: 2.5), 1, accuracy: 0.02, "the pace dot")

        // Its pace dot has the places of the 34 pt bar it stands under.
        func content(pace: Double) -> StatusGlyph.Content {
            .init(MenuBarView.Status(meters: [.init(caption: "Claude", text: "40", fraction: 0.4, pace: pace, tone: .calm)], tooltip: "", spoken: ""))
        }
        XCTAssertEqual(content(pace: 0.7), content(pace: 0.7 + 10.0 / (7 * 86400)))
        XCTAssertNotEqual(content(pace: 0.7), content(pace: 0.7 + 1.0 / 68))
    }

    func testBothBarsOfAPairAreOneLength() {
        // Two bars are compared by eye, so a caption too long for a column widens both.
        let size = pair(meter("40", .calm, caption: "Antigravity"), meter("53", .calm, fraction: 1, pace: nil, caption: "Kimi")).size
        let column = (size.width - StatusGlyph.columnGap) / 2
        XCTAssertGreaterThan(column, 34)
        XCTAssertEqual(column, column.rounded())
        let drawn = bitmap(pair(meter("40", .calm, caption: "Antigravity"), meter("53", .calm, fraction: 1, pace: nil, caption: "Kimi")))
        // The short name's cells reach as far as the long name's column.
        XCTAssertEqual(alpha(drawn, x: size.width - 3, y: 7), 1, accuracy: 0.02)
    }

    func testAPairsBarIsFiveCellsWithThePaceDotBelow() {
        // Half used, with an even pace three quarters along. Five cells of 20% each, 6 pt
        // wide and a point apart, between 5 and 10 pt from the bottom. Two are full and
        // the third is half full: 3 of its 6 pt.
        let drawn = bitmap(pair(meter("50", .calm, fraction: 0.5, pace: 0.75, caption: "Claude"), meter("53", .calm, caption: "Fable")))
        for x in [1, 5, 8, 12] as [CGFloat] {
            XCTAssertEqual(alpha(drawn, x: x, y: 7), 1, accuracy: 0.02, "a full cell at \(x)")
        }
        XCTAssertEqual(alpha(drawn, x: 14.5, y: 7), 1, accuracy: 0.02, "the filled part of the third cell")
        XCTAssertEqual(alpha(drawn, x: 16.5, y: 7), 1, accuracy: 0.02, "the filled part of the third cell")
        XCTAssertEqual(alpha(drawn, x: 17, y: 7), 0.3, accuracy: 0.02, "the rest of the third cell")
        XCTAssertEqual(alpha(drawn, x: 19.5, y: 7), 0.3, accuracy: 0.02, "the rest of the third cell")
        XCTAssertEqual(alpha(drawn, x: 24, y: 7), 0.3, accuracy: 0.02, "the fourth cell")
        XCTAssertEqual(alpha(drawn, x: 31, y: 7), 0.3, accuracy: 0.02, "the fifth cell")
        // The point between two cells is clear, not painted over: the menu bar shows
        // the wallpaper through it.
        for x in [6, 6.5, 13, 13.5, 20, 20.5, 27, 27.5] as [CGFloat] {
            XCTAssertEqual(alpha(drawn, x: x, y: 7), 0, accuracy: 0.02, "the gap at \(x)")
        }
        // The cells are 5 pt tall.
        XCTAssertEqual(alpha(drawn, x: 10, y: 5), 1, accuracy: 0.02, "the bottom of a cell")
        XCTAssertEqual(alpha(drawn, x: 10, y: 9.5), 1, accuracy: 0.02, "the top of a cell")
        XCTAssertEqual(alpha(drawn, x: 10, y: 4.5), 0, accuracy: 0.02)
        XCTAssertEqual(alpha(drawn, x: 10, y: 10), 0, accuracy: 0.02)
        // Together they are one capsule: its ends are round, so their corners are clear.
        XCTAssertEqual(alpha(drawn, x: 0.5, y: 7), 1, accuracy: 0.02, "the first end")
        XCTAssertEqual(alpha(drawn, x: 33, y: 7), 0.3, accuracy: 0.02, "the last end")
        for (x, y) in [(0, 5), (0, 9.5), (33.5, 5), (33.5, 9.5)] as [(CGFloat, CGFloat)] {
            XCTAssertEqual(alpha(drawn, x: x, y: y), 0, accuracy: 0.02, "the corner at \(x), \(y)")
        }
        // The pace is a dot two and a half points across under the cells and a point
        // clear of them. Three quarters along the 34 pt bar is 25.5 pt; with its edge
        // on a half point the dot lies between 24.5 and 27 pt.
        for (x, y) in [(25, 2), (25.5, 2.5), (26, 3)] as [(CGFloat, CGFloat)] {
            XCTAssertEqual(alpha(drawn, x: x, y: y), 1, accuracy: 0.02, "the pace dot at \(x), \(y)")
        }
        XCTAssertEqual(alpha(drawn, x: 24, y: 2.5), 0, accuracy: 0.02, "before the dot")
        XCTAssertEqual(alpha(drawn, x: 27, y: 2.5), 0, accuracy: 0.02, "after the dot")
        XCTAssertEqual(alpha(drawn, x: 25.5, y: 1), 0, accuracy: 0.02, "under the dot")
        XCTAssertEqual(alpha(drawn, x: 25.5, y: 4), 0, accuracy: 0.02, "between the dot and the cells")
        XCTAssertEqual(alpha(drawn, x: 25.5, y: 4.5), 0, accuracy: 0.02, "between the dot and the cells")
        // Nothing is cut out of the cells above the dot.
        XCTAssertEqual(alpha(drawn, x: 25.5, y: 7), 0.3, accuracy: 0.02)
        XCTAssertEqual(alpha(drawn, x: 26, y: 7), 0.3, accuracy: 0.02)
        // Without a pace there is no dot.
        let unpaced = bitmap(StatusGlyph.image(for: .init([meter("50", .calm, fraction: 0.5, pace: nil, caption: "Claude")]), appearance: dark))
        for x in stride(from: CGFloat(0), to: 34, by: 0.5) {
            XCTAssertEqual(alpha(unpaced, x: x, y: 2.5), 0, accuracy: 0.02, "no dot at \(x)")
        }
        // Between the columns nothing is drawn.
        XCTAssertEqual(alpha(drawn, x: 38, y: 7), 0, accuracy: 0.02)
    }

    func testTheLeadingCellFillsToTheWholePoint() {
        func cells(_ fraction: CGFloat) -> NSBitmapImageRep {
            bitmap(StatusGlyph.image(for: .init([meter("0", .calm, fraction: fraction, pace: nil, caption: "Claude")]), appearance: dark))
        }
        // 41%: two cells, and a twentieth of the third, which is a third of a point
        // and is not drawn.
        let some = cells(0.41)
        XCTAssertEqual(alpha(some, x: 12, y: 7), 1, accuracy: 0.02)
        XCTAssertEqual(alpha(some, x: 14.5, y: 7), 0.3, accuracy: 0.02)
        // 7%: a third of the first cell, which is two points.
        let little = cells(0.07)
        XCTAssertEqual(alpha(little, x: 1, y: 7), 1, accuracy: 0.02)
        XCTAssertEqual(alpha(little, x: 1.5, y: 7), 1, accuracy: 0.02)
        XCTAssertEqual(alpha(little, x: 2, y: 7), 0.3, accuracy: 0.02)
        XCTAssertEqual(alpha(little, x: 5, y: 7), 0.3, accuracy: 0.02)
        // 1%: at least a point, so that a little is not mistaken for nothing.
        let least = cells(0.01)
        XCTAssertEqual(alpha(least, x: 0.5, y: 7), 1, accuracy: 0.02)
        XCTAssertEqual(alpha(least, x: 1, y: 7), 0.3, accuracy: 0.02)
        // Nothing is nothing, and all of it is all five cells.
        XCTAssertEqual(alpha(cells(0), x: 0.5, y: 7), 0.3, accuracy: 0.02)
        let full = cells(1)
        for x in [0.5, 10, 17, 24, 33] as [CGFloat] {
            XCTAssertEqual(alpha(full, x: x, y: 7), 1, accuracy: 0.02, "full at \(x)")
        }
    }

    func testThePaceDotStaysWholeAtTheEndsOfItsBar() {
        // Two hours before a weekly reset the pace is 0.99. At its exact place the dot
        // would hang over the end of the cells, and the edge of the image would cut it.
        // So it stops with its edge on their end, which is left as it is.
        let late = bitmap(StatusGlyph.image(for: .init([meter("12", .calm, fraction: 0.12, pace: 0.99, caption: "Claude")]), appearance: dark))
        for (x, y) in [(32, 2), (32.5, 2.5), (33, 3)] as [(CGFloat, CGFloat)] {
            XCTAssertEqual(alpha(late, x: x, y: y), 1, accuracy: 0.02, "the pace dot at \(x), \(y)")
        }
        XCTAssertEqual(alpha(late, x: 31, y: 2.5), 0, accuracy: 0.02, "before the dot")
        XCTAssertEqual(alpha(late, x: 33, y: 7), 0.3, accuracy: 0.02, "the round end of the cells")
        XCTAssertEqual(alpha(late, x: 33.5, y: 5), 0, accuracy: 0.02, "the round end of the cells")

        // Just after the reset, with nothing used yet, the same holds at the start.
        let early = bitmap(StatusGlyph.image(for: .init([meter("0", .calm, fraction: 0, pace: 0.01, caption: "Claude")]), appearance: dark))
        for (x, y) in [(0.5, 2), (1, 2.5), (1.5, 3)] as [(CGFloat, CGFloat)] {
            XCTAssertEqual(alpha(early, x: x, y: y), 1, accuracy: 0.02, "the pace dot at \(x), \(y)")
        }
        XCTAssertEqual(alpha(early, x: 2.5, y: 2.5), 0, accuracy: 0.02, "after the dot")
        XCTAssertEqual(alpha(early, x: 0.5, y: 7), 0.3, accuracy: 0.02, "the round end of the cells")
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

    func testAPairsCaptionStartsWhereItsBarStarts() {
        // A name is a label on its bar: it starts at the bar's left end. Centred, "Fable"
        // would start five points into its column.
        let drawn = bitmap(pair(meter("40", .calm, caption: "Claude"), meter("53", .calm, caption: "Fable")))
        let second: CGFloat = 34 + StatusGlyph.columnGap
        // The upper part of the name, clear of anything else in the column.
        let name = captionInk(drawn, from: second, to: second + 34).filter { $0.y >= 14 }
        XCTAssertFalse(name.isEmpty)
        XCTAssertLessThan(name.map(\.x).min() ?? .infinity, second + 1.5)
        // And it is fully inked, not the quieter grey of a secondary label.
        XCTAssertEqual(name.map { alpha(drawn, x: $0.x, y: $0.y) }.max() ?? 0, 1, accuracy: 0.02)
        // Its capitals are seven points tall, and it stands clear of the cells below.
        let whole = captionInk(drawn, from: second, to: second + 34)
        XCTAssertGreaterThanOrEqual(whole.map(\.y).max() ?? 0, 20)
        XCTAssertGreaterThanOrEqual(whole.map(\.y).min() ?? 0, 13)
    }

    func testAPairSaysItsStateInColour() {
        func isRed(_ color: NSColor) -> Bool { color.redComponent > 0.6 && color.greenComponent < 0.6 && color.blueComponent < 0.6 && color.redComponent - color.greenComponent > 0.35 }
        func isAmber(_ color: NSColor) -> Bool { color.redComponent > 0.8 && color.greenComponent > 0.6 && color.blueComponent < 0.6 }
        func isNeutral(_ color: NSColor) -> Bool { abs(color.redComponent - color.greenComponent) < 0.05 && abs(color.greenComponent - color.blueComponent) < 0.05 }
        func isWhite(_ color: NSColor) -> Bool { color.alphaComponent > 0.9 && min(color.redComponent, color.greenComponent, color.blueComponent) > 0.9 }
        let second: CGFloat = 34 + StatusGlyph.columnGap

        // Ahead of pace: the cells turn amber and the name keeps the menu bar's ink.
        let warned = bitmap(pair(meter("40", .calm, caption: "Claude"), meter("66", .warn, fraction: 0.66, pace: 0.5, caption: "Fable")))
        XCTAssertTrue(isAmber(color(warned, x: second + 2, y: 7)))
        XCTAssertTrue(isNeutral(color(warned, x: 2, y: 7)))
        let warnedName = solidCaptionInk(warned, from: second, to: second + 34)
        XCTAssertFalse(warnedName.isEmpty)
        XCTAssertTrue(warnedName.allSatisfy(isNeutral))
        // The pace dot is not part of the state: it keeps the menu bar's ink.
        XCTAssertTrue(isNeutral(color(warned, x: second + 17, y: 2.5)))
        XCTAssertEqual(alpha(warned, x: second + 17, y: 2.5), color(warned, x: 2, y: 7).alphaComponent, accuracy: 0.02)

        // Nearly used up: the cells turn red, but seven percent left is two points of
        // red. So the name is set in white on a red pill, which reads over any wallpaper.
        let critical = bitmap(pair(meter("40", .calm, caption: "Claude"), meter("7", .critical, fraction: 0.07, pace: 0.4, caption: "Fable")))
        XCTAssertTrue(isRed(color(critical, x: second + 1, y: 7)))
        // The pill is 9 pt tall around the capitals and starts where the cells start.
        XCTAssertTrue(isRed(color(critical, x: second + 0.5, y: 16.5)))
        XCTAssertEqual(alpha(critical, x: second + 0.5, y: 16.5), 1, accuracy: 0.02)
        XCTAssertEqual(alpha(critical, x: second + 6, y: 12.5), 1, accuracy: 0.02, "the bottom of the pill")
        XCTAssertEqual(alpha(critical, x: second + 6, y: 12), 0, accuracy: 0.02)
        XCTAssertEqual(alpha(critical, x: second + 6, y: 21), 1, accuracy: 0.02, "the top of the pill")
        XCTAssertEqual(alpha(critical, x: second + 6, y: 21.5), 0, accuracy: 0.02)
        XCTAssertEqual(alpha(critical, x: second, y: 21), 0, accuracy: 0.02, "its ends are round")
        // It stays inside its column, so the edge of the image never cuts it.
        XCTAssertEqual(alpha(critical, x: second - 0.5, y: 16.5), 0, accuracy: 0.02)
        // The name is white, and stands at least a point and a half inside the pill.
        var white: [CGFloat] = []
        var every: [NSColor] = []
        for x in stride(from: second, to: second + 34, by: 0.5) {
            for y in stride(from: CGFloat(12.5), to: 21.5, by: 0.5) {
                let pixel = color(critical, x: x, y: y)
                if pixel.alphaComponent > 0.9 { every.append(pixel) }
                if isWhite(pixel) { white.append(x) }
            }
        }
        XCTAssertFalse(white.isEmpty)
        XCTAssertGreaterThanOrEqual(white.min() ?? 0, second + 1.5)
        // Nothing in the pill is the menu bar's own ink: every pixel is red, white or between.
        XCTAssertTrue(every.allSatisfy { $0.redComponent > 0.6 })
        // The limit beside it stays as it was.
        XCTAssertTrue(solidCaptionInk(critical, from: 0, to: 34).allSatisfy(isNeutral))

        // "Claude" is the longest name: its pill is its whole column and no wider.
        let wide = bitmap(pair(meter("93", .critical, fraction: 0.93, pace: 0.6, caption: "Claude"), meter("53", .calm, caption: "Fable")))
        XCTAssertTrue(isRed(color(wide, x: 33, y: 16.5)))
        XCTAssertEqual(alpha(wide, x: 34, y: 16.5), 0, accuracy: 0.02)

        // An out-of-date reading is the same drawing, faded.
        let stale = bitmap(pair(meter("40", .calm, caption: "Claude"), meter("53", .stale, fraction: 0.5, pace: nil, caption: "Fable")))
        XCTAssertEqual(alpha(stale, x: second + 4, y: 7), 0.45, accuracy: 0.02)
        XCTAssertEqual(alpha(stale, x: 4, y: 7), 1, accuracy: 0.02)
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

        // Each column is a bar, so its level and its pace mark are part of the picture.
        XCTAssertNotEqual(StatusGlyph.Content([left, right]), StatusGlyph.Content([meter("40", .calm, fraction: 0.9, caption: "Claude"), right]))
        XCTAssertNotEqual(StatusGlyph.Content([left, right]), StatusGlyph.Content([meter("40", .calm, pace: 0.9, caption: "Claude"), right]))
    }

    func testAPairsPaceMarkIsComparedAsItIsDrawn() {
        func content(pace: Double) -> StatusGlyph.Content {
            .init(MenuBarView.Status(meters: [
                .init(caption: "Claude", text: "40", fraction: 0.4, pace: pace, tone: .calm),
                .init(caption: "Fable", text: "53", fraction: 0.53, pace: 0.5, tone: .calm),
            ], tooltip: "", spoken: ""))
        }
        // Ten seconds of a week moves the mark far less than the half point it is drawn to.
        XCTAssertEqual(content(pace: 0.7), content(pace: 0.7 + 10.0 / (7 * 86400)))
        // Half a point along a 34 pt bar is a move that shows.
        XCTAssertNotEqual(content(pace: 0.7), content(pace: 0.7 + 1.0 / 68))
    }

    /// The image as the menu bar would rasterise it on a Retina display.
    private func bitmap(_ image: NSImage) -> NSBitmapImageRep {
        let scale: CGFloat = 2
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(image.size.width * scale), pixelsHigh: Int(image.size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: image.size))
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

    /// Where a caption left ink between two x positions: the points above the cells.
    private func captionInk(_ rep: NSBitmapImageRep, from: CGFloat, to: CGFloat) -> [NSPoint] {
        var points: [NSPoint] = []
        for x in stride(from: from, to: to, by: 0.5) {
            for y in stride(from: CGFloat(11), to: 22, by: 0.5) where alpha(rep, x: x, y: y) > 0.1 {
                points.append(NSPoint(x: x, y: y))
            }
        }
        return points
    }

    /// The colours of a caption's solid pixels, which are not thinned out at an edge. In a
    /// coloured image the fullest ink is the label colour, which is not quite opaque.
    private func solidCaptionInk(_ rep: NSBitmapImageRep, from: CGFloat, to: CGFloat) -> [NSColor] {
        captionInk(rep, from: from, to: to).map { color(rep, x: $0.x, y: $0.y) }.filter { $0.alphaComponent > 0.6 }
    }

    func testEveryStateDraws() {
        // Drawing runs the image's handler: fractions at and beyond both ends, with and without a pace mark.
        for (fraction, pace) in [(0.0, nil), (0.004, 0.0), (0.5, 0.5), (1.0, 1.0), (1.0, nil)] as [(CGFloat, CGFloat?)] {
            for tone in [MenuBarView.Tone.calm, .warn, .critical, .stale] {
                let glyph = image("50", tone, fraction: fraction, pace: pace)
                XCTAssertNotNil(Bitmap.png(pixelsWide: 34, pixelsHigh: 36, scale: 2) { glyph.draw(in: NSRect(origin: .zero, size: glyph.size)) })
                // Beside a second meter of every tone, which decides whether the pair is drawn in colour.
                for other in [MenuBarView.Tone.calm, .warn, .critical, .stale] {
                    let both = pair(meter("50", tone, fraction: fraction, pace: pace, caption: "Claude"), meter("100", other, fraction: 1 - fraction, pace: pace, caption: "7D"))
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
