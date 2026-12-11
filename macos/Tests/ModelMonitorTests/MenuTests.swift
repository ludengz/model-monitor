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
        // Two 26 pt columns, 8 pt apart: about the width of the menu bar clock's time.
        let size = named("6", "10").size
        XCTAssertEqual(size, NSSize(width: 60, height: 18))
        // No number is drawn, so no reading changes the width.
        XCTAssertEqual(named("40", "53").size, size)
        XCTAssertEqual(named("100", "9").size, size)
        // Two periods of one provider are short captions over shorter bars.
        XCTAssertEqual(pair(meter("12", .calm, caption: "5H"), meter("100", .critical, caption: "7D")).size, NSSize(width: 44, height: 18))
        // The limit the menu bar chose by itself has no caption and is still the number
        // over its bar, as wide as an icon.
        XCTAssertEqual(image("40", .calm).size, NSSize(width: 17, height: 18))
    }

    func testOnePinnedLimitIsACaptionedBarToo() {
        // Unpinning one of two must not turn the other back into a number: a pinned
        // limit carries its name, and a named meter is drawn as a bar.
        let alone = StatusGlyph.image(for: .init([meter("40", .calm, fraction: 0.5, pace: 0.75, caption: "Claude")]), appearance: dark)
        XCTAssertEqual(alone.size, NSSize(width: 26, height: 18))
        let drawn = bitmap(alone)
        XCTAssertEqual(alpha(drawn, x: 6, y: 4), 1, accuracy: 0.02, "the filled part")
        XCTAssertEqual(alpha(drawn, x: 16, y: 4), 0.3, accuracy: 0.02, "the track beyond it")
        XCTAssertEqual(alpha(drawn, x: 19.25, y: 4), 1, accuracy: 0.02, "the pace mark")

        // Its pace mark has the places of the 26 pt bar it is drawn on.
        func content(pace: Double) -> StatusGlyph.Content {
            .init(MenuBarView.Status(meters: [.init(caption: "Claude", text: "40", fraction: 0.4, pace: pace, tone: .calm)], tooltip: "", spoken: ""))
        }
        XCTAssertEqual(content(pace: 0.7), content(pace: 0.7 + 10.0 / (7 * 86400)))
        XCTAssertNotEqual(content(pace: 0.7), content(pace: 0.7 + 1.0 / 52))
    }

    func testBothBarsOfAPairAreOneLength() {
        // Two bars are compared by eye, so a caption too long for a column widens both.
        let size = pair(meter("40", .calm, caption: "Antigravity"), meter("53", .calm, fraction: 1, pace: nil, caption: "Kimi")).size
        let column = (size.width - StatusGlyph.columnGap) / 2
        XCTAssertGreaterThan(column, 26)
        XCTAssertEqual(column, column.rounded())
        let drawn = bitmap(pair(meter("40", .calm, caption: "Antigravity"), meter("53", .calm, fraction: 1, pace: nil, caption: "Kimi")))
        // The short name's bar reaches as far as the long name's column.
        XCTAssertEqual(alpha(drawn, x: size.width - 3, y: 4), 1, accuracy: 0.02)
    }

    func testAPairsBarShowsTheLevelAndThePaceMark() {
        // Half used, with an even pace three quarters along: the mark stands at 19.5 pt
        // of the 26 pt bar, which is 5 pt thick, between 1.5 and 6.5 pt from the bottom.
        let drawn = bitmap(pair(meter("50", .calm, fraction: 0.5, pace: 0.75, caption: "Claude"), meter("53", .calm, caption: "Fable")))
        XCTAssertEqual(alpha(drawn, x: 6, y: 4), 1, accuracy: 0.02, "the filled part")
        XCTAssertEqual(alpha(drawn, x: 16, y: 4), 0.3, accuracy: 0.02, "the track beyond it")
        XCTAssertEqual(alpha(drawn, x: 19.25, y: 4), 1, accuracy: 0.02, "the pace mark")
        XCTAssertEqual(alpha(drawn, x: 19.75, y: 4), 1, accuracy: 0.02, "the pace mark")
        XCTAssertEqual(alpha(drawn, x: 6, y: 6), 1, accuracy: 0.02, "the top of the bar")
        XCTAssertEqual(alpha(drawn, x: 6, y: 1.5), 1, accuracy: 0.02, "the bottom of the bar")
        // The mark stands a point above and a point below the bar. Its ends are round,
        // so the last half point of each is not solid.
        XCTAssertGreaterThan(alpha(drawn, x: 19.25, y: 7), 0.5)
        XCTAssertGreaterThan(alpha(drawn, x: 19.25, y: 0.5), 0.5)
        XCTAssertEqual(alpha(drawn, x: 19.25, y: 6.5), 1, accuracy: 0.02)
        XCTAssertEqual(alpha(drawn, x: 19.25, y: 1), 1, accuracy: 0.02)
        XCTAssertEqual(alpha(drawn, x: 16, y: 7), 0, accuracy: 0.02)
        XCTAssertEqual(alpha(drawn, x: 16, y: 1), 0, accuracy: 0.02)
        // Half a point on each side of the mark is left clear, not painted over: the
        // menu bar shows the wallpaper through it.
        XCTAssertEqual(alpha(drawn, x: 18.5, y: 4), 0, accuracy: 0.02, "the gap before the mark")
        XCTAssertEqual(alpha(drawn, x: 20, y: 4), 0, accuracy: 0.02, "the gap after the mark")
        XCTAssertEqual(alpha(drawn, x: 18, y: 4), 0.3, accuracy: 0.02)
        XCTAssertEqual(alpha(drawn, x: 20.5, y: 4), 0.3, accuracy: 0.02)
        // Between the columns nothing is drawn.
        XCTAssertEqual(alpha(drawn, x: 30, y: 4), 0, accuracy: 0.02)
    }

    func testAPairsCaptionStartsWhereItsBarStarts() {
        // A name is a label on its bar: it starts at the bar's left end. Centred, "Fable"
        // would start three points into its column.
        let drawn = bitmap(pair(meter("40", .calm, caption: "Claude"), meter("53", .calm, caption: "Fable")))
        let second: CGFloat = 26 + StatusGlyph.columnGap
        // The upper part of the name, clear of anything else in the column.
        let name = captionInk(drawn, from: second, to: second + 26).filter { $0.y >= 11 }
        XCTAssertFalse(name.isEmpty)
        XCTAssertLessThan(name.map(\.x).min() ?? .infinity, second + 1.5)
        // And it is fully inked, not the quieter grey of a secondary label.
        XCTAssertEqual(name.map { alpha(drawn, x: $0.x, y: $0.y) }.max() ?? 0, 1, accuracy: 0.02)
        // Its capitals are six points tall, and it stands clear of the pace mark below.
        let whole = captionInk(drawn, from: second, to: second + 26)
        XCTAssertGreaterThanOrEqual(whole.map(\.y).max() ?? 0, 16)
        XCTAssertGreaterThanOrEqual(whole.map(\.y).min() ?? 0, 10)
    }

    func testAPairSaysItsStateInColour() {
        func isRed(_ color: NSColor) -> Bool { color.redComponent > 0.8 && color.greenComponent < 0.6 && color.blueComponent < 0.6 }
        func isAmber(_ color: NSColor) -> Bool { color.redComponent > 0.8 && color.greenComponent > 0.6 && color.blueComponent < 0.6 }
        func isNeutral(_ color: NSColor) -> Bool { abs(color.redComponent - color.greenComponent) < 0.05 && abs(color.greenComponent - color.blueComponent) < 0.05 }
        let second: CGFloat = 26 + StatusGlyph.columnGap

        // Ahead of pace: the bar turns amber and the name keeps the menu bar's ink.
        let warned = bitmap(pair(meter("40", .calm, caption: "Claude"), meter("66", .warn, fraction: 0.66, pace: 0.5, caption: "Fable")))
        XCTAssertTrue(isAmber(color(warned, x: second + 4, y: 4)))
        XCTAssertTrue(isNeutral(color(warned, x: 4, y: 4)))
        let warnedName = solidCaptionInk(warned, from: second, to: second + 26)
        XCTAssertFalse(warnedName.isEmpty)
        XCTAssertTrue(warnedName.allSatisfy(isNeutral))

        // Nearly used up: seven percent left is a sliver of red, so the name turns red too.
        let critical = bitmap(pair(meter("40", .calm, caption: "Claude"), meter("7", .critical, fraction: 0.07, pace: 0.4, caption: "Fable")))
        XCTAssertTrue(isRed(color(critical, x: second + 1, y: 4)))
        let criticalName = solidCaptionInk(critical, from: second, to: second + 26)
        XCTAssertFalse(criticalName.isEmpty)
        XCTAssertTrue(criticalName.allSatisfy(isRed))
        // The limit beside it stays as it was.
        XCTAssertTrue(solidCaptionInk(critical, from: 0, to: 26).allSatisfy(isNeutral))

        // An out-of-date reading is the same drawing, faded.
        let stale = bitmap(pair(meter("40", .calm, caption: "Claude"), meter("53", .stale, fraction: 0.5, pace: nil, caption: "Fable")))
        XCTAssertEqual(alpha(stale, x: second + 4, y: 4), 0.45, accuracy: 0.02)
        XCTAssertEqual(alpha(stale, x: 4, y: 4), 1, accuracy: 0.02)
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
        // Half a point along a 26 pt bar is a move that shows.
        XCTAssertNotEqual(content(pace: 0.7), content(pace: 0.7 + 1.0 / 52))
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

    /// Where a caption left ink between two x positions: the points above the bar and its pace mark.
    private func captionInk(_ rep: NSBitmapImageRep, from: CGFloat, to: CGFloat) -> [NSPoint] {
        var points: [NSPoint] = []
        for x in stride(from: from, to: to, by: 0.5) {
            for y in stride(from: CGFloat(8), to: 18, by: 0.5) where alpha(rep, x: x, y: y) > 0.1 {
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
                    XCTAssertNotNil(Bitmap.png(pixelsWide: Int(both.size.width * 2), pixelsHigh: 36, scale: 2) { both.draw(in: NSRect(origin: .zero, size: both.size)) })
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
