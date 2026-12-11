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
        // Each number under the name that tells it from the other.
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

    func testTwoMetersAreCaptionedNumbers() {
        func named(_ claude: String, _ fable: String) -> NSImage {
            pair(meter(claude, .calm, caption: "Claude"), meter(fable, .calm, caption: "Fable"))
        }
        let size = named("6", "10").size
        XCTAssertEqual(size.height, 18)
        // Wider than two bare numbers were (39 pt), since each column is as wide as its
        // name, and still well under the width of the menu bar clock.
        XCTAssertGreaterThan(size.width, 39)
        XCTAssertLessThanOrEqual(size.width, 56)
        // The names set the width, so the item does not shift its neighbours as the
        // readings move between one digit and two.
        XCTAssertEqual(named("40", "53").size, size)
        XCTAssertEqual(named("9", "99").size, size)
        // Under a short caption the digits set it.
        let periods = pair(meter("12", .calm, caption: "5H"), meter("100", .critical, caption: "7D")).size
        XCTAssertLessThan(periods.width, size.width)
        XCTAssertEqual(periods.height, 18)
        // One meter alone is still the number over its bar, as wide as an icon.
        XCTAssertEqual(image("40", .calm).size, NSSize(width: 17, height: 18))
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

        // A pair has no bar, so neither a level nor a pace mark makes it a new picture.
        // Alone, the same meter draws both.
        let moved = meter("40", .calm, fraction: 0.9, pace: 0.9, caption: "Claude")
        XCTAssertEqual(StatusGlyph.Content([left, right]), StatusGlyph.Content([moved, right]))
        XCTAssertNotEqual(StatusGlyph.Content([left]), StatusGlyph.Content([moved]))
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
