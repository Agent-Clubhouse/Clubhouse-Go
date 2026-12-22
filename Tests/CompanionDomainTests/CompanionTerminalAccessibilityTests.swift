import Foundation
import Testing
@testable import CompanionDomain

private let advance = 0.6

@Test func shellFontFollowsTextSizeWithinReadableLimits() {
    func size(_ scaled: Double, width: Double = 374) -> Double {
        CompanionTerminalMetrics.shellFontSize(scaled: scaled, width: width, advancePerPoint: advance)
    }
    #expect(size(13) == 13)
    #expect(size(9) == 11)
    #expect(size(18) == 18)
    #expect(size(40) == 26)
    // A narrow space keeps twenty columns rather than the full size.
    #expect(size(40, width: 240) == 20)
}

@Test func aLargerFontSendsFewerColumnsAndRows() {
    let small = CompanionTerminalMetrics.gridSize(width: 374, height: 600, cellWidth: 13 * advance, cellHeight: 16)
    let large = CompanionTerminalMetrics.gridSize(width: 374, height: 600, cellWidth: 26 * advance, cellHeight: 31)
    #expect(small == (47, 37))
    #expect(large == (23, 19))
    #expect(CompanionTerminalMetrics.gridSize(width: 10, height: 10, cellWidth: 16, cellHeight: 31) == (20, 5))
}

@Test func agentFontStopsAtAReadableFloorAndZoomIsClamped() {
    func size(cols: Int = 120, floor: Double = 11, zoom: Double = 1) -> Double {
        CompanionTerminalMetrics.agentFontSize(width: 374, cols: cols, advancePerPoint: advance, scaledFloor: floor, zoom: zoom)
    }
    #expect(size() == 11)
    #expect(size(cols: 40) == 13)
    #expect(size(floor: 16) == 16)
    #expect(size(floor: 40) == 20)
    #expect(size(zoom: 2) == 22)
    #expect(size(zoom: 100) == 32)
    #expect(size(zoom: 0.01) == 8)
}

@Test func onlyNewMeaningfulLinesAreAnnounced() {
    var tracker = CompanionTerminalOutputTracker()
    #expect(tracker.observe(["$ make"]) == nil)
    #expect(tracker.observe(["$ make   ", "", "────"]) == nil)
    #expect(tracker.observe(["$ make", "ok", "ok"]) == "ok\nok")
    #expect(tracker.observe(["$ make", "ok", "ok"]) == nil)
    #expect(tracker.observe(["$ make", "ok", "ok", "ok"]) == "ok")
    #expect(tracker.latest == ["ok"])
}

@Test func scrollbackTrimmedFromTheTopIsNotReadAgain() {
    var tracker = CompanionTerminalOutputTracker()
    let lines = (1...500).map { "line \($0)" }
    _ = tracker.observe(lines)
    #expect(tracker.observe(Array(lines.dropFirst(2)) + ["line 501"]) == "line 501")
}

@Test func longOutputIsAnnouncedByItsEndAndReadInFull() {
    var tracker = CompanionTerminalOutputTracker()
    _ = tracker.observe(["$ list"])
    let added = (1...10).map { "item \($0)" }
    #expect(tracker.observe(["$ list"] + added) == "item 7\nitem 8\nitem 9\nitem 10")
    #expect(tracker.latestOutput(["$ list"] + added) == added.joined(separator: "\n"))
}

@Test func typingEchoIsNotAnnouncedButItsOutputIs() {
    var tracker = CompanionTerminalOutputTracker()
    _ = tracker.observe(["$"])
    #expect(tracker.observe(["$ ec"], typing: true) == nil)
    #expect(tracker.observe(["$ echo hi", "hi", "$"], typing: true) == "$ echo hi\nhi")
}

@Test func readLatestFallsBackToTheEndOfTheOutput() {
    let tracker = CompanionTerminalOutputTracker()
    #expect(tracker.latestOutput(["", "  "]) == nil)
    #expect(tracker.latestOutput(["a", "b", "", "c", "d", "e", "f", ""]) == "b\nc\nd\ne\nf")
}

@Test func announcementsAreRateLimited() {
    #expect(CompanionTerminalOutputTracker.delay(since: nil) == 1)
    #expect(CompanionTerminalOutputTracker.delay(since: 0) == 3)
    #expect(CompanionTerminalOutputTracker.delay(since: 1) == 2)
    #expect(CompanionTerminalOutputTracker.delay(since: 60) == 1)
}
