import AppKit
import XCTest
@testable import ModelMonitor
@testable import ModelMonitorCore

/// The refill on the Dynamic Island: when its parts happen, where it goes, and what it
/// looks like at a given moment.
final class IslandTests: XCTestCase {
    /// As a 16-inch MacBook Pro with an island reports its screen.
    private let place = IslandPlace(
        frame: NSRect(x: 0, y: 0, width: 1736, height: 1133), safeTop: 40,
        left: NSRect(x: 0, y: 1093, width: 838.5, height: 40), right: NSRect(x: 897.5, y: 1093, width: 838.5, height: 40)
    )!

    private func refill(_ level: CGFloat = 1, name: String = "Claude", announces: Bool = true, still: Bool = false) -> IslandRefill {
        IslandRefill(name: name, timeline: RefillTimeline(level: level, announces: announces, isStill: still), shape: place.shape, word: "已重置")
    }

    private func picture(_ refill: IslandRefill, at time: TimeInterval) -> NSBitmapImageRep {
        NSBitmapImageRep(data: Bitmap.png(pixelsWide: Int(refill.size.width * 2), pixelsHigh: Int(refill.size.height * 2), scale: 2) { refill.draw(at: time) }!)!
    }

    private func color(_ rep: NSBitmapImageRep, x: CGFloat, y: CGFloat) -> NSColor {
        rep.colorAt(x: Int(x * 2), y: rep.pixelsHigh - 1 - Int(y * 2))!.usingColorSpace(.sRGB)!
    }

    private func isGreen(_ color: NSColor) -> Bool {
        color.greenComponent > 0.5 && color.greenComponent > color.redComponent + 0.15
    }

    // MARK: Time

    func testALimitThatHasResetFillsUpAndSaysSo() {
        let timeline = RefillTimeline(level: 1, announces: true)
        XCTAssertEqual([timeline.filled, timeline.closes, timeline.end], [5.5, 7.5, 8])
        XCTAssertEqual(timeline.frame(at: 0).open, 0)
        XCTAssertEqual(timeline.frame(at: 0.5).open, 1)
        XCTAssertEqual(timeline.frame(at: 0.5).poured, 0)
        XCTAssertEqual(timeline.frame(at: 3).poured, 0.5, accuracy: 0.001)
        XCTAssertEqual(timeline.frame(at: 5.5).poured, 1)
        XCTAssertEqual(timeline.frame(at: 8).open, 0)
        // The bolt until the pill is full, then the word.
        for (time, bolt, word) in [(3.0, 1.0, 0.0), (5.5, 1, 0), (6, 0, 1), (7, 0, 1), (8, 0, 0)] as [(Double, CGFloat, CGFloat)] {
            let frame = timeline.frame(at: time)
            XCTAssertEqual([frame.bolt, frame.word], [bolt, word], "\(time)")
        }
        // The flash is over before the island closes.
        XCTAssertGreaterThan(timeline.frame(at: 5.9).flash, 0.9)
        XCTAssertEqual(timeline.frame(at: 7).flash, 0)
        XCTAssertNil(timeline.frame(at: 5.4).shine)
        XCTAssertNotNil(timeline.frame(at: 5.8).shine)
        XCTAssertNil(timeline.frame(at: 6.3).shine)
    }

    func testATrialFillsToItsLevelAndSaysNothing() {
        let timeline = RefillTimeline(level: 0.6, announces: false)
        // It runs as fast as into a full pill, so it is there sooner.
        XCTAssertEqual(timeline.filled, 3.5, accuracy: 0.001)
        for time in stride(from: 0, through: timeline.end, by: 0.05) { XCTAssertEqual(timeline.frame(at: time).word, 0) }
        XCTAssertEqual(timeline.frame(at: timeline.filled + 1).bolt, 1)
        // Too little to see would be over at once.
        XCTAssertEqual(RefillTimeline.pouring(to: 0.05), 2)
    }

    func testWithReduceMotionNothingMoves() {
        let timeline = RefillTimeline(level: 1, announces: true, isStill: true)
        XCTAssertEqual(timeline.end, 3)
        XCTAssertEqual(timeline.frame(at: 0.5), timeline.frame(at: 2.5))
        let frame = timeline.frame(at: 1)
        XCTAssertEqual([frame.poured, frame.word, frame.bolt, frame.sparkle, frame.flash], [1, 1, 0, 0, 0])
        XCTAssertNil(frame.motion)
        XCTAssertNil(frame.shine)
    }

    // MARK: Place

    func testTheIslandIsFoundByItsGap() {
        XCTAssertEqual(place.centre, 868)
        XCTAssertEqual(place.shape.rest, NSSize(width: 58, height: 31))
        XCTAssertEqual(place.shape.height, 34)
        // As tall as the system's, in the middle of a menu bar of 45 pt.
        let frame = place.frame(for: refill().size)
        XCTAssertEqual(1133 - frame.maxY, 5.5)
        XCTAssertEqual(1133 - frame.minY, 39.5)
        XCTAssertEqual(frame.midX, 868)

        // A notch is wider and grows out of the edge. Other screens have neither.
        let screen = NSRect(x: 0, y: 0, width: 1728, height: 1117)
        XCTAssertNil(IslandPlace(frame: screen, safeTop: 38, left: NSRect(x: 0, y: 1079, width: 771, height: 38), right: NSRect(x: 957, y: 1079, width: 771, height: 38)))
        XCTAssertNil(IslandPlace(frame: screen, safeTop: 0, left: nil, right: nil))
    }

    func testItStartsAndEndsWithinTheIslandAtRest() {
        let drawing = refill()
        let rest = NSRect(x: (drawing.size.width - place.shape.rest.width) / 2, y: 0, width: place.shape.rest.width, height: place.shape.rest.height)
        for time in [0, drawing.timeline.end] {
            let outline = drawing.outline(drawing.timeline.frame(at: time))
            XCTAssertTrue(rest.contains(outline), "\(outline)")
            XCTAssertGreaterThan(outline.width, rest.width - 2)
        }
        XCTAssertEqual(drawing.outline(drawing.timeline.frame(at: 2)), NSRect(origin: .zero, size: drawing.size))
    }

    func testNothingIsDrawnBehindTheCamera() {
        for name in ["Claude", "5H", "Codex 5H"] {
            let drawing = refill(name: name)
            let gap = ((drawing.size.width - place.shape.gap) / 2)...((drawing.size.width + place.shape.gap) / 2)
            XCTAssertLessThan(drawing.pillRect.maxX + 6, gap.lowerBound, name)
            for time in [3, 5.9, 7] {
                let rep = picture(drawing, at: time)
                for x in stride(from: gap.lowerBound + 1, to: gap.upperBound - 1, by: 0.5) {
                    for y in stride(from: 2, to: drawing.size.height - 2, by: 1) {
                        let pixel = color(rep, x: x, y: y)
                        XCTAssertEqual(max(pixel.redComponent, pixel.greenComponent, pixel.blueComponent), 0, accuracy: 0.02, "\(name) at \(time): \(x), \(y)")
                    }
                }
            }
        }
    }

    // MARK: Picture

    func testThePotionReachesItsLevel() {
        // Along a line below the name and above the edge of the pill.
        func reach(_ drawing: IslandRefill, at time: TimeInterval) -> CGFloat {
            let rep = picture(drawing, at: time), pill = drawing.pillRect
            // The wave behind is fainter, and does not count.
            let wet = stride(from: pill.minX + 0.5, to: pill.maxX, by: 0.5).filter { color(rep, x: $0, y: pill.minY + 2).greenComponent > 0.6 && isGreen(color(rep, x: $0, y: pill.minY + 2)) }
            return ((wet.max() ?? pill.minX) - pill.minX) / pill.width
        }
        XCTAssertEqual(reach(refill(0.4, announces: false), at: 3.5), 0.4, accuracy: 0.06)
        XCTAssertEqual(reach(refill(), at: 3), 0.5, accuracy: 0.06)
        XCTAssertGreaterThan(reach(refill(), at: 6.8), 0.95)
        XCTAssertGreaterThan(reach(refill(still: true), at: 1), 0.95)
        XCTAssertEqual(reach(refill(), at: 0.5), 0, accuracy: 0.03)
    }

    func testTheNameTurnsBlackWhereThePotionCoversIt() {
        func inks(_ time: TimeInterval) -> (black: Int, white: Int) {
            let drawing = refill(), rep = picture(refill(), at: time)
            var black = 0, white = 0
            for x in stride(from: drawing.pillRect.minX + 5, to: drawing.pillRect.maxX - 5, by: 0.5) {
                for y in stride(from: drawing.pillRect.minY + 5, to: drawing.pillRect.minY + 11, by: 0.5) {
                    let pixel = color(rep, x: x, y: y)
                    if pixel.brightnessComponent < 0.2 { black += 1 }
                    if pixel.brightnessComponent > 0.9, pixel.saturationComponent < 0.1 { white += 1 }
                }
            }
            return (black, white)
        }
        XCTAssertGreaterThan(inks(0.5).white, 50)
        XCTAssertGreaterThan(inks(7).black, 50)
        // Only the bubbles are white by then.
        XCTAssertLessThan(inks(7).white, 12)
    }

    func testTheWordFollowsTheMac() {
        XCTAssertEqual(IslandRefill.word(languages: ["en-US", "zh-Hans-US"]), "已重置")
        XCTAssertEqual(IslandRefill.word(languages: ["en-US", "de-DE"]), "Reset")
    }

    // MARK: Menu

    private func view(island: Bool = true, sample: Bool = true) throws -> MenuBarView {
        let json = #"{"state":"empty","status":{"meters":[],"style":"compact","spoken":""},"groups":[],"notes":[],"pinned":[],"remaining":true,"notify":true,"island":\#(island),"sample":\#(sample ? #"{"name":"Claude","level":0.5}"# : "null")}"#
        return try JSONDecoder().decode(MenuBarView.self, from: Data(json.utf8)).validated()
    }

    func testTheMenuOffersTheIslandWhereThereIsOne() throws {
        _ = NSApplication.shared
        let setting = "Show Resets in Dynamic Island", trial = "Try Dynamic Island Animation"
        let usage = UsageMenu()
        var shown: [Bool] = [], trials = 0
        usage.actions = UsageMenu.Actions(setIsland: { shown.append($0) }, tryIsland: { trials += 1 })
        usage.apply(try view(), extras: .init())
        XCTAssertNil(usage.menu.item(withTitle: setting))
        XCTAssertNil(usage.menu.item(withTitle: trial))

        usage.apply(try view(), extras: .init(hasIsland: true))
        XCTAssertEqual(usage.menu.item(withTitle: setting)?.state, .on)
        XCTAssertEqual(usage.menu.item(withTitle: trial)?.isEnabled, true)
        usage.menu.performActionForItem(at: usage.menu.indexOfItem(withTitle: setting))
        usage.menu.performActionForItem(at: usage.menu.indexOfItem(withTitle: trial))
        XCTAssertEqual(shown, [false])
        XCTAssertEqual(trials, 1)

        // Off, it can still be tried; without a reading there is no level to fill to.
        usage.apply(try view(island: false), extras: .init(hasIsland: true))
        XCTAssertEqual(usage.menu.item(withTitle: setting)?.state, .off)
        XCTAssertEqual(usage.menu.item(withTitle: trial)?.isEnabled, true)
        usage.apply(try view(sample: false), extras: .init(hasIsland: true))
        XCTAssertEqual(usage.menu.item(withTitle: trial)?.isEnabled, false)
    }
}
