import Foundation
import Testing
@testable import CompanionDomain

private let advance = 0.6

@Test func slowTerminalRedrawsLeaveTimeForTouches() {
    let frame = Duration.seconds(1) / 30
    // A quick redraw keeps the full 30 a second.
    for cost in [Duration.zero, .milliseconds(1), .milliseconds(11)] {
        #expect(cost + CompanionTerminalMetrics.redrawPause(after: cost) == frame)
    }
    // A slow one takes at most a third of the time.
    for cost in [Duration.milliseconds(12), .milliseconds(37), .milliseconds(200)] {
        #expect(CompanionTerminalMetrics.redrawPause(after: cost) == cost * 2)
    }
    #expect(CompanionTerminalMetrics.redrawPause(after: .seconds(5)) == .milliseconds(500))
}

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
    #expect(CompanionTerminalOutputTracker.latestOutput(["$ list"] + added) == (["$ list"] + added).joined(separator: "\n"))
    let many = (1...30).map { "row \($0)" }
    #expect(CompanionTerminalOutputTracker.latestOutput(many) == many.suffix(20).joined(separator: "\n"))
    #expect(CompanionTerminalOutputTracker.latestOutput([String(repeating: "a", count: 3_000)])?.count == 2_000)
}

@Test func typingEchoIsNotAnnouncedButItsOutputIs() {
    var tracker = CompanionTerminalOutputTracker()
    _ = tracker.observe(["$"])
    #expect(tracker.observe(["$ ec"], typing: true) == nil)
    #expect(tracker.observe(["$ echo hi", "hi", "$"], typing: true) == "$ echo hi\nhi")
}

@Test func readLatestSkipsBlankLinesAndRules() {
    #expect(CompanionTerminalOutputTracker.latestOutput(["", "  ", "────"]) == nil)
    #expect(CompanionTerminalOutputTracker.latestOutput(["a", "", "────", "b", ""]) == "a\nb")
}

@Test func aLaterPromptOrStatusLineDoesNotHideTheResult() {
    var tracker = CompanionTerminalOutputTracker()
    _ = tracker.observe(["$ make"])
    _ = tracker.observe(["$ make", "build passed"])
    let lines = ["$ make", "build passed", "river %", "working 3s"]
    _ = tracker.observe(lines)
    #expect(CompanionTerminalOutputTracker.latestOutput(lines)?.contains("build passed") == true)
}

@Test func aClearedScreenDoesNotReadTheOutputAboveIt() {
    var screen = CompanionTerminalScreen(cols: 20, rows: 4)
    screen.feed("old 1\r\nold 2\r\nold 3\r\nold 4\r\nold 5\r\nnew")
    // A full screen reads on into its scrollback.
    #expect(CompanionTerminalOutputTracker.latestOutput(screen.speechLines.latest)?.hasPrefix("old 1") == true)
    screen.feed("\u{1B}[2J\u{1B}[Hfresh")
    #expect(CompanionTerminalOutputTracker.latestOutput(screen.speechLines.latest) == "fresh")
}

@Test func terminalSpeechTakesItsWindowAfterDroppingTrailingEmptyRows() {
    var screen = CompanionTerminalScreen(cols: 30, rows: 4)
    let n = CompanionTerminalOutputTracker.window + 10
    let records = (0..<n).map { "row \($0)" }
    screen.feed(records.joined(separator: "\r\n") + "\r\n\r\n")
    let output = screen.speechLines
    #expect(output.all == Array(records.suffix(CompanionTerminalOutputTracker.window)))
    #expect(output.latest == output.all)
    #expect(screen.plainText() == records.joined(separator: "\n"))
    screen.feed("\u{1B}[2J\u{1B}[H")
    let cleared = screen.speechLines
    #expect(!cleared.all.isEmpty)
    #expect(cleared.latest.isEmpty)
    #expect(CompanionTerminalOutputTracker.latestOutput(cleared.latest) == nil)
    screen.feed("live")
    #expect(screen.speechLines.latest == ["live"])
    #expect(screen.speechLines.all.count == CompanionTerminalOutputTracker.window)
    #expect(screen.speechLines.all.last == "live")
}

@Test func copyingTerminalTextKeepsStyledSpacesBlankRowsAndExactSpelling() {
    var screen = CompanionTerminalScreen(cols: 16, rows: 6)
    #expect(screen.plainText().isEmpty)
    screen.feed("\r\ne\u{301} \u{1B}[31m  \u{1B}[0m  \r\n\r\né\r\n")
    let expected = ["", "e\u{301}   ", "", "é"]
    #expect(screen.plainText().utf8.elementsEqual(expected.joined(separator: "\n").utf8))
    #expect(screen.speechLines.all.map { Array($0.utf8) } == expected.map { Array($0.utf8) })
}

@Test func zoomStopsWhereTheTextStopsChanging() {
    #expect(CompanionTerminalMetrics.effectiveZoom(10, size: 13) == 32.0 / 13)
    #expect(CompanionTerminalMetrics.effectiveZoom(0.1, size: 11) == 8.0 / 11)
    #expect(CompanionTerminalMetrics.effectiveZoom(10, size: 10) == 3)
    #expect(CompanionTerminalMetrics.effectiveZoom(0.1, size: 20) == 0.5)
    #expect(CompanionTerminalMetrics.effectiveZoom(1.5, size: 13) == 1.5)
}

@Test func waitingForSpeechIsBounded() {
    #expect(CompanionTerminalOutputTracker.speechTimeout(characters: 0) == 3)
    #expect(CompanionTerminalOutputTracker.speechTimeout(characters: 100) == 13)
    #expect(CompanionTerminalOutputTracker.speechTimeout(characters: 2_000) == 30)
}

@Test func announcementsAreRateLimited() {
    #expect(CompanionTerminalOutputTracker.delay(since: nil) == 1)
    #expect(CompanionTerminalOutputTracker.delay(since: 0) == 3)
    #expect(CompanionTerminalOutputTracker.delay(since: 1) == 2)
    #expect(CompanionTerminalOutputTracker.delay(since: 60) == 1)
    #expect(CompanionTerminalOutputTracker.delay(since: -3600) == CompanionTerminalOutputTracker.interval, "The clock was set back")
}
