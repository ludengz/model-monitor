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
            "---", "Show Percent Left", "Show Percent Used", "Pinned Limit Style", "Notify at Limits", "---", "Launch at Login", "Quit Model Monitor",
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

    func testTheStyleOfPinnedLimitsIsAChoiceOfTwo() throws {
        let usage = UsageMenu()
        var chosen: [MenuBarView.Style] = []
        usage.actions = UsageMenu.Actions(setStyle: { [engine] style in
            chosen.append(style)
            engine.setStyle(style)
        })
        engine.togglePin("claude.weekly")
        engine.togglePin("codex.weekly")
        usage.apply(view(snapshot()), extras: .init(problem: nil, loginItem: false))
        let styles = try XCTUnwrap(usage.menu.item(withTitle: "Pinned Limit Style")?.submenu)
        XCTAssertEqual(titles(styles), ["Compact", "Full"])
        XCTAssertEqual(styles.items.map(\.state), [.on, .off])
        // Each shows what it looks like, in the colour of the menu's text.
        XCTAssertEqual(styles.items.map { $0.image?.size.width }, [14, 50])
        XCTAssertEqual(styles.items.map { $0.image?.isTemplate }, [true, true])

        // The same limits, with their names, and the menu stays as it is arranged.
        let rows = usage.menu.items.compactMap(\.view)
        styles.performActionForItem(at: 1)
        XCTAssertEqual(chosen, [.full])
        let full = view(snapshot())
        XCTAssertTrue(usage.apply(full, extras: .init(problem: nil, loginItem: false)))
        XCTAssertEqual(styles.items.map(\.state), [.off, .on])
        XCTAssertEqual(usage.menu.items.compactMap(\.view), rows)
        XCTAssertEqual(StatusGlyph.Content(full.status).meters.map(\.caption), ["Claude", "Codex"])
        XCTAssertEqual(StatusGlyph.Content(full.status).style, .full)
        styles.performActionForItem(at: 0)
        XCTAssertEqual(chosen, [.full, .compact])
        XCTAssertEqual(StatusGlyph.Content(view(snapshot()).status).meters.map(\.caption), ["C", "X"])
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
        XCTAssertEqual(pair.status.meters.map(\.text), ["40", "30"])
        // 40% and 30% of 18 pt, to the point.
        XCTAssertEqual(content.meters.map(\.fraction), [7.0 / 18, 5.0 / 18])
        XCTAssertEqual(content.meters.map(\.remaining), [false, false])
        // Each tile holds the letter that tells it from the other.
        XCTAssertEqual(content.meters.map(\.caption), ["C", "X"])
        XCTAssertEqual(StatusItemAccessibility.value(pair.status), "Claude 7D 40% used, 30% less than an even pace; Codex 7D 30% used, 10% more than an even pace")
        // The item keeps its name, so a menu bar manager still knows it as the same item.
        XCTAssertEqual(StatusItemAccessibility.label, "Model Monitor")

        // The third pin is the last there is room for.
        engine.togglePin("codex.fiveHour")
        let three = view(snapshot())
        usage.apply(three, extras: .init(problem: nil, loginItem: false))
        XCTAssertEqual(rows.map(\.content.item.pinned), [true, true, true])
        XCTAssertEqual(StatusGlyph.Content(three.status).meters.map(\.caption), ["C", "X5", "X7"])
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
        XCTAssertEqual(titles(usage.menu), ["Waiting for usage data…", "---", "Show Percent Left", "Show Percent Used", "Pinned Limit Style", "Notify at Limits", "---", "Quit Model Monitor"])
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
            "---", "Show Percent Left", "Show Percent Used", "Pinned Limit Style", "Notify at Limits", "---", "Quit Model Monitor",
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

    /// The tile of a pinned limit. Its number is not drawn, so none is asked for.
    private func tile(_ caption: String, _ fraction: CGFloat, _ tone: MenuBarView.Tone = .calm, pace: CGFloat? = nil, stale: Bool = false, remaining: Bool = true) -> StatusGlyph.Meter {
        meter("50", tone, fraction: fraction, pace: pace, caption: caption, stale: stale, remaining: remaining)
    }

    private func tiles(_ meters: StatusGlyph.Meter..., appearance: NSAppearance? = nil, contrast: Bool = false) -> NSImage {
        StatusGlyph.image(for: .init(meters), appearance: appearance ?? dark, contrast: contrast)
    }

    /// The same limits in the full style.
    private func pills(_ meters: StatusGlyph.Meter..., appearance: NSAppearance? = nil, contrast: Bool = false) -> NSImage {
        StatusGlyph.image(for: .init(meters, style: .full), appearance: appearance ?? dark, contrast: contrast)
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
        // Tiles are one image: tinted by the menu bar while none is ahead of its pace, and
        // drawn in colour as soon as one is. One that is out of date keeps the colour it had.
        XCTAssertTrue(tiles(tile("C", 0.6, pace: 0.4), tile("F", 0.5, stale: true)).isTemplate)
        XCTAssertFalse(tiles(tile("C", 0.6, pace: 0.4), tile("F", 0.3, pace: 0.4)).isTemplate)
        XCTAssertFalse(tiles(tile("5", 0.07, .critical), tile("7", 0.3)).isTemplate)
        XCTAssertFalse(tiles(tile("C", 0.3, pace: 0.4, stale: true)).isTemplate)
        // Counting up, ahead of the pace is above it.
        XCTAssertFalse(tiles(tile("C", 0.6, pace: 0.4, remaining: false)).isTemplate)
        XCTAssertTrue(tiles(tile("C", 0.3, pace: 0.4, remaining: false)).isTemplate)
        // Three quarters used within the pace is a warning elsewhere. In a tile amber says
        // one thing, that the limit is used too fast.
        XCTAssertTrue(tiles(tile("C", 0.2, .warn, pace: 0.1)).isTemplate)
    }

    func testTheItemStaysAsNarrowAsAnIcon() {
        for text in ["0", "7", "40", "88"] {
            XCTAssertEqual(image(text, .calm).size, NSSize(width: 17, height: 18), text)
        }
        // Three digits take the condensed face and stay within a few points of two.
        XCTAssertLessThanOrEqual(image("100", .critical).size.width, 23)
        XCTAssertEqual(StatusGlyph.image(for: .init([]), appearance: dark).size, NSSize(width: 16, height: 18))
    }

    func testPinnedLimitsAreTilesOfOneSize() {
        // 14 pt each and 4 pt between two, as tall as the menu bar lets an item be.
        XCTAssertEqual(tiles(tile("C", 0.34)).size, NSSize(width: 14, height: 22))
        XCTAssertEqual(tiles(tile("C", 0.34), tile("F", 0.59)).size, NSSize(width: 32, height: 22))
        XCTAssertEqual(tiles(tile("C", 0.34), tile("F", 0.59), tile("X", 0.7)).size, NSSize(width: 50, height: 22))
        XCTAssertEqual(NSStatusBar.system.thickness, 22)
        // Every letter there is fits, and no reading changes the width.
        XCTAssertEqual(tiles(tile("5", 0, .critical), tile("7", 1, pace: 0.5)).size, NSSize(width: 32, height: 22))
        // Two characters take a wider tile. The others keep their width: levels that rise
        // compare by their height.
        let wide = tiles(tile("C", 0.5), tile("X5", 0.5), tile("X7", 0.5)).size.width
        XCTAssertEqual(wide, wide.rounded())
        XCTAssertGreaterThan(wide, 60)
        XCTAssertLessThan(wide, 72)
        // The limit the menu bar chose by itself has no letter and is still the number over
        // its bar, as wide as an icon.
        XCTAssertEqual(image("40", .calm).size, NSSize(width: 17, height: 18))
    }

    /// The ground of a tile, a quarter of the menu bar's ink.
    private let ground: CGFloat = 0.25

    /// What is drawn at each whole point of a tile's height, from its lower edge, in a column
    /// left of the letter and clear of the rim and the corners.
    private func column(_ image: NSImage, x: CGFloat = 1.5) -> [CGFloat] {
        let drawn = bitmap(image)
        return stride(from: CGFloat(5), to: 17, by: 1).map { alpha(drawn, x: x, y: $0 + 0.5) }
    }

    private func assertColumn(_ image: NSImage, _ parts: [(CGFloat, ClosedRange<Int>)], _ message: String = "", line: UInt = #line) {
        let drawn = column(image)
        for (strength, points) in parts {
            for point in points where (3..<15).contains(point) {
                XCTAssertEqual(drawn[point - 3], strength, accuracy: 0.02, "\(message) point \(point)", line: line)
            }
        }
    }

    func testATileIsFilledFromBelowInOneColour() {
        // 60% left is 11 of 18 points of solid water, wherever an even pace would have it.
        for pace in [nil, 0.1, 0.4, 0.6, 0.62] as [CGFloat?] {
            assertColumn(tiles(tile("F", 0.60, pace: pace)), [(1, 0...10), (ground, 11...17)], "\(pace ?? -1)")
        }
        // 26% where an even pace leaves 40%: the same water in amber, up to 5 points, with
        // nothing to show how much is missing.
        assertColumn(tiles(tile("C", 0.26, pace: 0.40)), [(1, 0...4), (ground, 5...17)], "ahead")
        let ahead = bitmap(tiles(tile("C", 0.26, pace: 0.40)))
        for y in [4.5, 5.5, 6.5] as [CGFloat] { XCTAssertTrue(isColor(color(ahead, x: 1.5, y: y), 0xff9f0a), "\(y)") }
        // Counting up it is what is used that is solid, and amber when that is too much.
        assertColumn(tiles(tile("F", 0.30, pace: 0.42, remaining: false)), [(1, 0...4), (ground, 5...17)], "used slowly")
        assertColumn(tiles(tile("C", 0.74, pace: 0.60, remaining: false)), [(1, 0...12), (ground, 13...17)], "used fast")
        let fast = bitmap(tiles(tile("C", 0.74, pace: 0.60, remaining: false)))
        for y in [5.5, 10.5, 14.5] as [CGFloat] { XCTAssertTrue(isColor(color(fast, x: 1.5, y: y), 0xff9f0a), "\(y)") }
    }

    func testATileHasRoundCornersAndARim() {
        let empty = bitmap(tiles(tile("", 0), tile("C", 1)))
        // Nothing is drawn around the tiles, and their corners are round.
        for (x, y) in [(7, 1.5), (7, 20), (15, 11), (16.5, 11), (0, 2), (13.5, 2), (0, 19.5), (13.5, 19.5), (18, 2)] as [(CGFloat, CGFloat)] {
            XCTAssertEqual(alpha(empty, x: x, y: y), 0, accuracy: 0.06, "outside at \(x), \(y)")
        }
        // The rim is half a point inside the edge, over the ground.
        let rim = 1 - 0.75 * 0.7 as CGFloat
        for (x, y) in [(0, 11), (13.5, 11), (7, 2), (7, 19.5)] as [(CGFloat, CGFloat)] {
            XCTAssertEqual(alpha(empty, x: x, y: y), rim, accuracy: 0.02, "the rim at \(x), \(y)")
        }
        for (x, y) in [(0.5, 11), (13, 11), (7, 2.5), (7, 19)] as [(CGFloat, CGFloat)] {
            XCTAssertEqual(alpha(empty, x: x, y: y), ground, accuracy: 0.02, "inside the rim at \(x), \(y)")
        }
        // Water covers it.
        XCTAssertEqual(alpha(empty, x: 18, y: 11), 1, accuracy: 0.02)
        // On a display that is not Retina half a point is no line, and there is none.
        let plain = bitmap(tiles(tile("", 0), tile("C", 1)), scale: 1)
        XCTAssertEqual(plain.colorAt(x: 0, y: 11)?.alphaComponent ?? 0, ground, accuracy: 0.02)
    }

    func testIncreasedContrastStrengthensTheGroundAndTheRim() {
        let drawn = bitmap(tiles(tile("", 0), tile("C", 1), contrast: true))
        XCTAssertEqual(alpha(drawn, x: 7, y: 11), 0.4, accuracy: 0.02)
        XCTAssertEqual(alpha(drawn, x: 0, y: 11), 1 - 0.6 * 0.4, accuracy: 0.02)
    }

    func testALittleLeftIsAtLeastTwoPoints() {
        // 1% of 18 pt would be next to nothing, and lost in the corners.
        let little = bitmap(tiles(tile("C", 0.01)))
        XCTAssertEqual(alpha(little, x: 7, y: 3.5), 1, accuracy: 0.02)
        XCTAssertEqual(alpha(little, x: 7, y: 4), ground, accuracy: 0.02)
        XCTAssertEqual(alpha(bitmap(tiles(tile("C", 0))), x: 7, y: 2.5), ground, accuracy: 0.02)
        XCTAssertEqual(alpha(bitmap(tiles(tile("C", 1))), x: 7, y: 19.5), 1, accuracy: 0.02)
    }

    func testATileIsAmberFromATwentyFifthAheadOfItsPace() {
        // Whatever points the level and the pace round to.
        for percent in 10...95 {
            let pace = CGFloat(percent) / 100
            for remaining in [true, false] {
                func isAhead(by gap: CGFloat) -> Bool { !tiles(tile("C", remaining ? pace - gap : pace + gap, pace: pace, remaining: remaining)).isTemplate }
                XCTAssertFalse(isAhead(by: 0.035), "\(percent)")
                XCTAssertTrue(isAhead(by: 0.045), "\(percent)")
                XCTAssertFalse(isAhead(by: -0.045), "\(percent)")
            }
        }
        // Too early in a window to forecast there is no pace to be ahead of.
        XCTAssertTrue(tiles(tile("C", 0.1)).isTemplate)
    }

    func testTheLetterIsCutOutOfTheWaterAndInkedAboveIt() {
        let full = bitmap(tiles(tile("C", 1))), empty = bitmap(tiles(tile("C", 0)))
        var ink: [NSPoint] = []
        for x in stride(from: CGFloat(1), to: 13, by: 0.5) {
            for y in stride(from: CGFloat(5), to: 17, by: 0.5) {
                // One letter in one place: what is ink on the empty tile is a hole in the
                // full one, and through it shows the ground, which is not cut.
                let letter = (alpha(empty, x: x, y: y) - ground) / (1 - ground)
                XCTAssertEqual(alpha(full, x: x, y: y), 1 - letter * (1 - ground), accuracy: 0.03, "\(x), \(y)")
                if letter > 0.5 { ink.append(NSPoint(x: x, y: y)) }
            }
        }
        XCTAssertTrue(ink.contains { abs(alpha(full, x: $0.x, y: $0.y) - ground) < 0.02 })
        // It stands in the middle of the tile, which is 14 pt wide and lies between 2 and 20 pt.
        let left = ink.map(\.x).min() ?? 0, right = ink.map(\.x).max() ?? 0
        XCTAssertEqual(left, 13.5 - right, accuracy: 0.5)
        XCTAssertEqual(ink.map(\.y).min() ?? 0, 7, accuracy: 0.5)
        XCTAssertEqual(ink.map(\.y).max() ?? 0, 15, accuracy: 0.5)
        // A level that ends inside the letter splits it there.
        let half = bitmap(tiles(tile("C", 0.5)))
        for point in ink {
            XCTAssertEqual(alpha(half, x: point.x, y: point.y), alpha(point.y < 11 ? full : empty, x: point.x, y: point.y), accuracy: 0.03)
        }
    }

    func testCuttingTheLetterOutLeavesWhatIsBehindAlone() {
        // Drawn as an image it is put together by itself first. Its representation draws
        // straight into whatever is behind it, and cutting the letter out of that, not out of
        // the water, would punch a hole in it.
        let glyph = tiles(tile("C", 1)), letter = bitmap(glyph)
        let drawn = bitmap(size: glyph.size) {
            NSColor(srgbRed: 0.55, green: 0.32, blue: 0.14, alpha: 1).setFill()
            NSRect(origin: .zero, size: glyph.size).fill()
            glyph.representations[0].draw(in: NSRect(origin: .zero, size: glyph.size))
        }
        var shown = 0
        for x in stride(from: CGFloat(1), to: 13, by: 0.5) {
            for y in stride(from: CGFloat(5), to: 17, by: 0.5) {
                XCTAssertEqual(alpha(drawn, x: x, y: y), 1, accuracy: 0.01)
                guard abs(alpha(letter, x: x, y: y) - ground) < 0.01 else { continue }
                shown += 1
                // The wallpaper under a quarter of black.
                XCTAssertEqual(color(drawn, x: x, y: y).redComponent, 0.55 * 0.75, accuracy: 0.03)
            }
        }
        XCTAssertGreaterThan(shown, 10)
    }

    // MARK: The full style

    func testInTheFullStylePinnedLimitsArePillsOfOneWidth() {
        XCTAssertEqual(pills(tile("Claude", 0.34)).size, NSSize(width: 50, height: 22))
        // As wide as the longest name needs, all of them, and 6 pt apart.
        XCTAssertEqual(pills(tile("Claude", 0.34), tile("Fable", 0.59)).size, NSSize(width: 106, height: 22))
        XCTAssertEqual(pills(tile("Claude", 0.34), tile("Fable", 0.59), tile("Codex", 0.7)).size, NSSize(width: 162, height: 22))
        XCTAssertEqual(pills(tile("5H", 0, .critical), tile("7D", 1, pace: 0.5)).size, NSSize(width: 70, height: 22))
        // The limit the menu bar chose by itself is the same number in either style.
        let number = StatusGlyph.image(for: .init([meter("40", .calm)], style: .full), appearance: dark)
        XCTAssertEqual(number.size, NSSize(width: 17, height: 18))
    }

    func testAPillIsFilledFromTheLeftAndOutlinedWhereItIsEmpty() {
        // 60% of 50 pt is 30. Below the name, which stands on 7 pt, a row is clear of it.
        let drawn = bitmap(pills(tile("Claude", 0.6, pace: 0.4)))
        for x in [1, 15, 29.5] as [CGFloat] { XCTAssertEqual(alpha(drawn, x: x, y: 5), 1, accuracy: 0.02, "\(x)") }
        // Clear beyond it, with no ground, inside a line of 1 pt at half strength.
        for x in [30, 40, 46] as [CGFloat] { XCTAssertEqual(alpha(drawn, x: x, y: 5), 0, accuracy: 0.02, "\(x)") }
        for (x, y) in [(49, 11), (49.5, 11), (40, 2), (40, 19.5)] as [(CGFloat, CGFloat)] {
            XCTAssertEqual(alpha(drawn, x: x, y: y), 0.5, accuracy: 0.02, "\(x), \(y)")
        }
        XCTAssertEqual(alpha(bitmap(pills(tile("Claude", 0.6), contrast: true)), x: 49, y: 11), 0.8, accuracy: 0.02)
        // A little is at least two points, and nothing is nothing.
        let little = bitmap(pills(tile("Claude", 0.01)))
        XCTAssertEqual(alpha(little, x: 1.5, y: 11), 1, accuracy: 0.02)
        XCTAssertEqual(alpha(little, x: 2, y: 11), 0, accuracy: 0.02)
        XCTAssertEqual(alpha(bitmap(pills(tile("Claude", 0))), x: 1.5, y: 11), 0, accuracy: 0.02)
    }

    func testANameIsCutOutOfAPillAndInkedBeyondItsLevel() {
        let full = bitmap(pills(tile("Claude", 1))), empty = bitmap(pills(tile("Claude", 0))), half = bitmap(pills(tile("Claude", 0.5)))
        var ink = 0
        for x in stride(from: CGFloat(3), to: 47, by: 0.5) {
            for y in stride(from: CGFloat(5), to: 17, by: 0.5) {
                let name = alpha(empty, x: x, y: y)
                XCTAssertEqual(alpha(full, x: x, y: y), 1 - name, accuracy: 0.03, "\(x), \(y)")
                XCTAssertEqual(alpha(half, x: x, y: y), x < 25 ? 1 - name : name, accuracy: 0.03, "\(x), \(y)")
                if name > 0.9 { ink += 1 }
            }
        }
        XCTAssertGreaterThan(ink, 100)
    }

    func testAPillHasTheColoursOfATile() {
        for style in MenuBarView.Style.allCases {
            func image(_ meter: StatusGlyph.Meter) -> NSImage { StatusGlyph.image(for: .init([meter], style: style), appearance: dark) }
            let name = style == .full ? "Claude" : "C"
            // The corner of the shape that fills first, clear of the text.
            func first(_ image: NSImage) -> NSColor { color(bitmap(image), x: style == .full ? 1 : 7, y: style == .full ? 11 : 3) }
            XCTAssertTrue(image(tile(name, 0.6, pace: 0.4)).isTemplate)
            XCTAssertTrue(isColor(first(image(tile(name, 0.26, pace: 0.4))), 0xff9f0a), "\(style)")
            XCTAssertTrue(isColor(first(image(tile(name, 0.74, pace: 0.6, remaining: false))), 0xff9f0a), "\(style)")
            // White is what is left, at the end that empties last. Counting up, red fills.
            XCTAssertTrue(isColor(first(image(tile(name, 0.07, .critical))), 0xffffff), "\(style)")
            XCTAssertTrue(isColor(first(image(tile(name, 0.93, .critical, remaining: false))), 0xd92d20), "\(style)")
            XCTAssertEqual(first(image(tile(name, 0.6, stale: true))).alphaComponent, 0.45, accuracy: 0.02, "\(style)")
        }
        // The rest is red while it counts what is left, and clear in its outline when it
        // counts what is used.
        XCTAssertTrue(isColor(color(bitmap(pills(tile("Claude", 0.07, .critical))), x: 46, y: 5), 0xd92d20))
        XCTAssertEqual(alpha(bitmap(pills(tile("Claude", 0.93, .critical, remaining: false))), x: 48, y: 11), 0, accuracy: 0.02)
    }

    func testTheStyleIsPartOfThePicture() throws {
        typealias Content = StatusGlyph.Content
        XCTAssertNotEqual(Content([tile("5", 0.4)]), Content([tile("5", 0.4)], style: .full))
        // A pill's level is a whole point of its width: half a percent of 50 pt is no new
        // picture, and two percent, which is a point, is.
        XCTAssertEqual(Content([tile("Claude", 0.4)], style: .full), Content([tile("Claude", 0.405)], style: .full))
        XCTAssertNotEqual(Content([tile("Claude", 0.4)], style: .full), Content([tile("Claude", 0.42)], style: .full))
        // The water of a pill runs along it, and comes to rest at the same place.
        let meters = [tile("Claude", 0.6)]
        let content = Content(meters, style: .full)
        let flow = try XCTUnwrap(PinFlow(from: ["C": 11.0 / 18], to: content))
        func drawn(_ time: TimeInterval) -> NSBitmapImageRep { bitmap(StatusGlyph.image(for: content, appearance: dark, water: flow.water(at: time))) }
        // The other style has other captions, so after a change all of them fill from empty.
        XCTAssertEqual(alpha(drawn(0), x: 2, y: 5), 0, accuracy: 0.02)
        let rising = drawn(0.3)
        XCTAssertEqual(alpha(rising, x: 5, y: 5), 1, accuracy: 0.02)
        XCTAssertEqual(alpha(rising, x: 34, y: 5), 0, accuracy: 0.02)
        let last = drawn(PinFlow.duration - 0.001), rest = drawn(PinFlow.duration)
        for x in stride(from: CGFloat(0), to: 50, by: 0.5) {
            for y in stride(from: CGFloat(0), to: 22, by: 0.5) { XCTAssertEqual(alpha(last, x: x, y: y), alpha(rest, x: x, y: y), accuracy: 0.05, "\(x), \(y)") }
        }
    }

    private func isColor(_ color: NSColor, _ hex: UInt32) -> Bool {
        let wanted = [(hex >> 16) & 0xff, (hex >> 8) & 0xff, hex & 0xff].map { CGFloat($0) / 255 }
        return color.alphaComponent > 0.97 && zip([color.redComponent, color.greenComponent, color.blueComponent], wanted).allSatisfy { abs($0 - $1) < 0.03 }
    }

    /// The colours within the letter's height of the first tile, for each half point.
    private func colours(_ image: NSImage, _ points: Range<CGFloat>) -> [NSColor] {
        let drawn = bitmap(image)
        return stride(from: CGFloat(2), to: 12, by: 0.5).flatMap { x in
            stride(from: points.lowerBound, to: points.upperBound, by: 0.5).map { color(drawn, x: x, y: $0) }
        }
    }

    func testTheLetterReadsOnEveryPart() {
        let light = NSAppearance(named: .aqua)!
        for (appearance, ink, amber, onAmber, red) in [(dark, 0xffffff, 0xff9f0a, 0x1d1d1f, 0xd92d20), (light, 0x000000, 0xc27c0e, 0xffffff, 0xd63b2f)] as [(NSAppearance, UInt32, UInt32, UInt32, UInt32)] {
            // Half full and ahead of its pace: up to 11 pt of the image the letter is printed
            // on the amber, and above it the letter has the ink of the menu bar.
            let ahead = tiles(tile("C", 0.5, pace: 0.60), appearance: appearance)
            let water = colours(ahead, 7..<11)
            XCTAssertTrue(water.contains { isColor($0, amber) })
            XCTAssertTrue(water.contains { isColor($0, onAmber) })
            XCTAssertTrue(colours(ahead, 11.5..<15).contains { isColor($0, ink) })

            // Nearly used up: all red, with white for the little that is left and the letter.
            let critical = tiles(tile("C", 0.07, .critical, pace: 0.5), appearance: appearance)
            let drawn = bitmap(critical)
            XCTAssertTrue(isColor(color(drawn, x: 7, y: 2.5), 0xffffff))
            XCTAssertTrue(isColor(color(drawn, x: 7, y: 3.5), 0xffffff))
            for (x, y) in [(7, 4), (1.5, 11), (7, 18)] as [(CGFloat, CGFloat)] { XCTAssertTrue(isColor(color(drawn, x: x, y: y), red), "\(x), \(y)") }
            XCTAssertTrue(colours(critical, 7..<15).contains { isColor($0, 0xffffff) })
            // It has no rim: its edge is as red as its middle.
            for (x, y) in [(0, 11), (13.5, 11), (7, 19.5)] as [(CGFloat, CGFloat)] { XCTAssertTrue(isColor(color(drawn, x: x, y: y), red), "\(x), \(y)") }
        }
    }

    func testWhatIsUsedIsTheRedPartWhicheverWayATileCounts() {
        let light = NSAppearance(named: .aqua)!
        for (appearance, red) in [(dark, 0xd92d20), (light, 0xd63b2f)] as [(NSAppearance, UInt32)] {
            // 93% used, counting up: red up to 17 of 18 pt, and white for what is left above.
            let up = tiles(tile("C", 0.93, .critical, pace: 0.5, remaining: false), appearance: appearance)
            let drawn = bitmap(up)
            for y in [2.5, 11, 18.5] as [CGFloat] { XCTAssertTrue(isColor(color(drawn, x: y == 11 ? 1.5 : 7, y: y), red), "\(y)") }
            XCTAssertTrue(isColor(color(drawn, x: 7, y: 19.5), 0xffffff))
            XCTAssertTrue(colours(up, 7..<15).contains { isColor($0, 0xffffff) })

            // With nothing left both ways are one picture, all red.
            let gone = [tile("C", 0, .critical), tile("C", 1, .critical, remaining: false)].map { bitmap(tiles($0, appearance: appearance)) }
            for x in stride(from: CGFloat(0), to: 14, by: 0.5) {
                for y in stride(from: CGFloat(2), to: 20, by: 0.5) {
                    XCTAssertEqual(color(gone[0], x: x, y: y), color(gone[1], x: x, y: y), "\(x), \(y)")
                }
            }
        }
    }

    func testAnOutOfDateTileIsTheSamePictureFaded() {
        let fresh = bitmap(tiles(tile("C", 0.26, pace: 0.45), tile("F", 0.59, pace: 0.45)))
        let stale = bitmap(tiles(tile("C", 0.26, pace: 0.45, stale: true), tile("F", 0.59, pace: 0.45)))
        for x in stride(from: CGFloat(0), to: 14, by: 0.5) {
            for y in stride(from: CGFloat(0.5), to: 22, by: 0.5) {
                XCTAssertEqual(alpha(stale, x: x, y: y), alpha(fresh, x: x, y: y) * 0.45, accuracy: 0.03, "\(x), \(y)")
            }
        }
        // Still amber, and the limit beside it is untouched.
        let water = color(stale, x: 1.5, y: 5)
        XCTAssertGreaterThan(water.redComponent - water.blueComponent, 0.6)
        XCTAssertEqual(alpha(stale, x: 18 + 1.5, y: 6), 1, accuracy: 0.02)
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
        typealias Content = StatusGlyph.Content
        let left = tile("C", 0.4), right = tile("F", 0.53)
        XCTAssertEqual(Content([left, right]), Content([left, right]))
        XCTAssertNotEqual(Content([left, right]), Content([left, tile("X", 0.53)]))
        // Which side a reading is on is part of the picture.
        XCTAssertNotEqual(Content([left, right]), Content([right, left]))
        XCTAssertNotEqual(Content([left]), Content([left, right]))
        // So are the level, being ahead of the pace, the state at the end, and whether it is
        // faded.
        XCTAssertNotEqual(Content([left, right]), Content([tile("C", 0.9), right]))
        XCTAssertNotEqual(Content([left, right]), Content([tile("C", 0.4, pace: 0.9), right]))
        XCTAssertNotEqual(Content([left, right]), Content([tile("C", 0.4, .critical), right]))
        XCTAssertNotEqual(Content([left, right]), Content([tile("C", 0.4, stale: true), right]))
        // A percent that does not move the level by a point is not, nor is the number, which
        // a tile has none of, nor a warning, unless it is ahead of its pace.
        XCTAssertEqual(Content([left, right]), Content([left, tile("F", 0.54)]))
        XCTAssertEqual(Content([left, right]), Content([left, meter("54", .warn, fraction: 0.53, pace: nil, caption: "F")]))
    }

    func testAPaceThatMovesUnseenIsNoNewPicture() {
        func content(pace: CGFloat) -> StatusGlyph.Content { .init([tile("C", 0.4, pace: pace), tile("F", 0.53, pace: 0.5)]) }
        // A tile has no mark for the pace, only its colour.
        XCTAssertEqual(content(pace: 0.1), content(pace: 0.43))
        XCTAssertEqual(content(pace: 0.72), content(pace: 0.5))
        XCTAssertNotEqual(content(pace: 0.43), content(pace: 0.45))
    }

    // MARK: The water

    private func flow(_ levels: [String: CGFloat], _ meters: StatusGlyph.Meter...) -> PinFlow? {
        PinFlow(from: levels, to: .init(meters))
    }

    func testTheWaterRunsToANewLevelAndComesToRest() throws {
        let rest: CGFloat = 5.0 / 18, still: CGFloat = 11.0 / 18
        let flow = try XCTUnwrap(flow(["C": 0.5, "F": still], tile("C", 0.26, pace: 0.4), tile("F", 0.6, pace: 0.4)))
        // It starts where the last reading left it, without a jump.
        XCTAssertEqual(flow.water(at: 0)[0], .init(level: 0.5, ripple: 0, phase: 0))
        let middle = try XCTUnwrap(flow.water(at: 0.3)[0])
        XCTAssertTrue((rest..<0.5).contains(middle.level))
        XCTAssertGreaterThan(middle.ripple, 1)
        let late = try XCTUnwrap(flow.water(at: PinFlow.duration - 0.02)[0])
        XCTAssertEqual(late.level, rest, accuracy: 0.001)
        XCTAssertEqual(late.ripple, 0, accuracy: 0.01)
        // At rest it is the plain picture. The tile beside it, which did not change, never moved.
        XCTAssertEqual(flow.water(at: PinFlow.duration), [nil, nil])
        for time in stride(from: 0, to: PinFlow.duration, by: 0.1) { XCTAssertNil(flow.water(at: time)[1]) }
    }

    func testOnlyALevelThatShowsMoves() {
        let level: CGFloat = 11.0 / 18
        // The same level with another pace, less than a point more, and out of date.
        XCTAssertNil(flow(["C": level], tile("C", 0.6, pace: 0.3)))
        XCTAssertNil(flow(["C": level], tile("C", 0.62)))
        XCTAssertNil(flow(["C": level], tile("C", 0.6, stale: true)))
        // The number Automatic shows has no water in it.
        XCTAssertNil(flow([:], meter("40", .calm)))
        // A tile that is new fills up from empty.
        XCTAssertEqual(flow(["C": level], tile("C", 0.6), tile("F", 0.3))?.water(at: 0).map { $0?.level }, [nil, 0])
    }

    private func picture(_ meters: [StatusGlyph.Meter], _ water: [PinFlow.Water?]?) -> NSBitmapImageRep {
        bitmap(StatusGlyph.image(for: .init(meters), appearance: dark, water: water))
    }

    func testTheLastMomentOfTheWaterIsThePictureAtRest() throws {
        let meters = [tile("C", 0.26, pace: 0.40), tile("F", 0.70, pace: 0.58), tile("X", 0.07, .critical)]
        let flow = try XCTUnwrap(PinFlow(from: [:], to: .init(meters)))
        let rest = picture(meters, nil), last = picture(meters, flow.water(at: PinFlow.duration - 0.001)), first = picture(meters, flow.water(at: 0))
        for x in stride(from: CGFloat(0), to: 50, by: 0.5) {
            for y in stride(from: CGFloat(0), to: 22, by: 0.5) {
                XCTAssertEqual(alpha(last, x: x, y: y), alpha(rest, x: x, y: y), accuracy: 0.05, "\(x), \(y)")
            }
        }
        // Empty at first.
        for x in [7, 18 + 7] as [CGFloat] { XCTAssertEqual(alpha(first, x: x, y: 4), ground, accuracy: 0.02) }
    }

    func testWaterKeepsItsColourOnTheWay() throws {
        // Ahead of its pace, and filling from empty as the app starts: amber from the first
        // drop, and no more of it than there is water.
        let meters = [tile("C", 0.5, pace: 0.60)]
        let flow = try XCTUnwrap(PinFlow(from: [:], to: .init(meters)))
        let start = picture(meters, flow.water(at: 0)), rising = picture(meters, flow.water(at: 0.3))
        for y in [4.5, 7, 10, 12.5] as [CGFloat] { XCTAssertEqual(alpha(start, x: 1.5, y: y), ground, accuracy: 0.02, "\(y)") }
        XCTAssertTrue(isColor(color(rising, x: 1.5, y: 4.5), 0xff9f0a))
        XCTAssertEqual(alpha(rising, x: 1.5, y: 14), ground, accuracy: 0.02)
    }

    func testATemplateStaysOneWhileItsWaterMoves() throws {
        // A limit that has reset: its water starts far below the pace, but its colour is that
        // of the level it is going to.
        let meters = [tile("C", 0.98, pace: 0.60)]
        let flow = try XCTUnwrap(PinFlow(from: ["C": 2.0 / 18], to: .init(meters)))
        for time in stride(from: 0, through: PinFlow.duration, by: 0.1) {
            let image = StatusGlyph.image(for: .init(meters), appearance: dark, water: flow.water(at: time))
            XCTAssertTrue(image.isTemplate)
            let drawn = bitmap(image)
            for y in stride(from: CGFloat(3), to: 19, by: 1) { XCTAssertEqual(color(drawn, x: 7, y: y).redComponent, 0, accuracy: 0.02) }
        }
    }

    func testTheWaterIsDrawnOnlyWhileItMoves() {
        let water = PinWater()
        var frames: [[PinFlow.Water?]?] = []
        func show(_ level: CGFloat, moves: Bool = true) {
            water.show(.init([tile("C", level)]), moves: moves) { frames.append($0) }
        }
        // With Reduce Motion the new level is there at once.
        show(0.6, moves: false)
        XCTAssertEqual(frames, [nil])
        // So is one that has not moved.
        show(0.6)
        XCTAssertEqual(frames, [nil, nil])

        frames = []
        show(0.2)
        XCTAssertEqual(frames.first??.first??.level ?? 0, 11.0 / 18, accuracy: 0.02)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        // A reading that comes meanwhile takes the water from where it is.
        let reached = frames.last??.first??.level ?? 0
        XCTAssertTrue((0.23..<0.6).contains(reached), "\(reached)")
        frames = []
        show(0.8)
        XCTAssertEqual(frames.first??.first??.level ?? 0, reached, accuracy: 0.05)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: PinFlow.duration + 0.2))
        XCTAssertEqual(frames.last, .some(nil))
        // Then nothing more is drawn: an idle item leaves the menu bar alone.
        let drawn = frames.count
        XCTAssertLessThanOrEqual(drawn, Int(PinFlow.duration * 30) + 3)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        XCTAssertEqual(frames.count, drawn)
    }

    /// The image as the menu bar would rasterise it, on a Retina display by default.
    private func bitmap(_ image: NSImage, scale: CGFloat = 2) -> NSBitmapImageRep {
        bitmap(size: image.size, scale: scale) { image.draw(in: NSRect(origin: .zero, size: image.size)) }
    }

    private func bitmap(size: NSSize, scale: CGFloat = 2, _ drawing: () -> Void) -> NSBitmapImageRep {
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
                    let both = tiles(tile("C", fraction, tone, pace: pace), tile("X7", 1 - fraction, other, pace: pace, stale: true))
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
