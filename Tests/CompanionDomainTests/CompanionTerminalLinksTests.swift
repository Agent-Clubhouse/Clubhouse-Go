import Foundation
import Testing
@testable import CompanionDomain

// Synthetic text only: a Claude-like login prompt with an invented address and no real client, code or credential.
private let syntheticURL = "https://claude.example.test/oauth/authorize?code=true&client_id=SYNTH-0000-1111-2222"
    + "&response_type=code&redirect_uri=https%3A%2F%2Fclaude.example.test%2Foauth%2Fcode%2Fcallback"
    + "&scope=org%3Acreate_api_key+user%3Aprofile+user%3Ainference&code_challenge=SYNTHCHALLENGE0123456789abcdefghijklmnopqrs"
    + "&code_challenge_method=S256&state=SYNTHSTATE0123456789abcdefghijklmnopqrstuvwxyz"

private func linkScreen(_ text: String, cols: Int, rows: Int = 24) -> CompanionTerminalScreen {
    var screen = CompanionTerminalScreen(cols: cols, rows: rows)
    screen.feed(text)
    return screen
}

extension CompanionTerminalScreen {
    /// Transcript fixtures compare lines in display order.
    var logicalTextLines: [String] {
        logicalLinesNewestFirst().map { $0.map(\.text).joined() }.reversed()
    }
}

@Test func syntheticLoginURLIsLongEnoughToWrapSeveralRows() {
    #expect(syntheticURL.count > 200 && syntheticURL.count / 40 >= 5)
}

@Test(arguments: [40, 80])
func aWrappedURLIsExtractedExactly(cols: Int) {
    let screen = linkScreen("Browse to \(syntheticURL)\r\nPaste code here if prompted > ", cols: cols)
    #expect(screen.links().map(\.text) == [syntheticURL])
}

@Test(arguments: [40, 80])
func aWrappedURLIsExactWhenItsHeadHasScrolledIntoScrollback(cols: Int) {
    // Four rows only: the first rows of the URL scroll off while the last stay on screen.
    let screen = linkScreen("Browse to \(syntheticURL)\r\nPaste code here if prompted > ", cols: cols, rows: 4)
    #expect(!screen.scrollback.isEmpty, "The fixture must put part of the URL in scrollback")
    #expect(screen.links().map(\.text) == [syntheticURL])
}

@Test func aLinkLongGoneFromTheGridIsStillFoundInScrollback() {
    let filler = (1...30).map { "line \($0)" }.joined(separator: "\r\n")
    let screen = linkScreen("Browse to \(syntheticURL)\r\n\(filler)", cols: 40, rows: 5)
    #expect(screen.scrollback.count > 10)
    #expect(!screen.grid.flatMap { $0 }.map(\.text).joined().contains("client_id"), "The address is above what the grid shows")
    #expect(screen.links().map(\.text) == [syntheticURL])
}

@Test func aURLExactlyFillingTheRowIsNotJoinedToTheLineAfterIt() {
    // The program ended the line with a newline: wrapping is only deferred, and no row continues.
    let url = "https://claude.example.test/12345"
    let screen = linkScreen("\(url)\r\nmore/text", cols: url.count)
    #expect(screen.links().map(\.text) == [url])
}

@Test func aHardNewlineInsideAnAddressIsNotJoined() {
    // Two lines the program wrote, whatever their width: only the first is an address.
    let screen = linkScreen("see https://claude.example.test/oauth/auth\r\norize?code=true&client_id=SYNTH", cols: 80)
    #expect(screen.links().map(\.text) == ["https://claude.example.test/oauth/auth"])
    let narrow = linkScreen("see https://claude.example.test/oauth/auth\r\norize?code=true&client_id=SYNTH", cols: 20)
    #expect(narrow.links().map(\.text) == ["https://claude.example.test/oauth/auth"])
}

@Test func rowsThatWrapAreJoinedButTheNextHardLineIsNot() {
    // The address wraps over rows; what the program prints on the next line is its own.
    let screen = linkScreen("\(syntheticURL)\r\nhttps://claude.example.test/second", cols: 40)
    #expect(screen.links().map(\.text) == ["https://claude.example.test/second", syntheticURL])
}

@Test func textAfterAWrappedAddressDoesNotJoinIt() {
    let screen = linkScreen("\(syntheticURL) and then some words", cols: 40)
    #expect(screen.links().map(\.text) == [syntheticURL])
}

@Test func linksAreNewestFirstAndEachAddressOnce() {
    let screen = linkScreen("one https://a.example.test/1\r\ntwo https://b.example.test/2\r\nagain https://a.example.test/1", cols: 60)
    #expect(screen.links().map(\.text) == ["https://a.example.test/1", "https://b.example.test/2"])
    #expect(screen.links(limit: 1).map(\.text) == ["https://a.example.test/1"])
}

@Test func aTerminalLinkLimitCountsDistinctAddressesFromTheEnd() {
    let addresses = (0..<12).map { "https://example.test/\($0)" }
    let screen = linkScreen((addresses + [addresses[7], addresses[7]]).joined(separator: "\r\n"), cols: 15, rows: 3)
    let newest = [addresses[7]] + addresses.reversed().filter { $0 != addresses[7] }
    #expect(screen.links().map(\.text) == Array(newest.prefix(8)))
    #expect(screen.links(limit: 2).map(\.text) == Array(newest.prefix(2)))
    #expect(screen.links(limit: 0).map(\.text) == newest)
    #expect(screen.links(limit: -1).map(\.text) == newest)
}

@Test func repeatedTerminalTextStillContributesDistinctHyperlinks() {
    let displayed = "https://shown.example.test/path"
    let a = "https://target.example.test/first"
    let b = "https://target.example.test/second"
    func linked(_ label: String, to target: String) -> String {
        "\u{1B}]8;;\(target)\u{7}\(label)\u{1B}]8;;\u{7}"
    }
    // Each row has a target at the same offset as a visible URL. The newest row wins.
    let repeated = linkScreen(linked(displayed, to: a) + "\r\n" + linked(displayed, to: b), cols: 9, rows: 3)
    #expect(repeated.links().map(\.text) == [b, displayed, a])
    #expect(repeated.links(limit: 1).map(\.text) == [b])

    // The same target is ranked at its first cell on the line, even if drawn again later.
    let line = linked("one", to: a) + " " + displayed + " " + linked("two", to: a)
    #expect(linkScreen(line, cols: 20).links().map(\.text) == [displayed, a])
}

@Test func aTerminalURLMarkerMayStraddleEitherWrap() {
    let url = "https://a.test/log"
    for columns in [6, 7] {
        #expect(linkScreen(url, cols: columns, rows: 1).links().map(\.text) == [url])
    }
}

@Test func terminalLinksPreserveDistinctURLSpellings() {
    let composed = "https://example.test/\u{e9}"
    let decomposed = "https://example.test/e\u{301}"
    let screen = linkScreen(composed + "\r\n" + decomposed, cols: 40)
    #expect(screen.links().map { Array($0.text.utf8) } == [Array(decomposed.utf8), Array(composed.utf8)])
}

@Test func punctuationAndFramesAroundAnAddressAreNotPartOfIt() {
    let screen = linkScreen("(see https://a.example.test/x_(y).) and \"https://b.example.test/q?a=1\", then \u{2502} https://c.example.test/z \u{2502}", cols: 120)
    #expect(Set(screen.links().map(\.text)) == ["https://a.example.test/x_(y)", "https://b.example.test/q?a=1", "https://c.example.test/z"])
}

@Test func onlyWebAddressesAreLinks() {
    let screen = linkScreen("file:///etc/hosts javascript://x ftp://a.example.test/f mailto:a@b.test http:// httpx://a.test", cols: 120)
    #expect(screen.links().isEmpty)
}

@Test func aLinkOnTheMainScreenSurvivesAFullScreenProgram() {
    var screen = linkScreen("Browse to \(syntheticURL)\r\n", cols: 40, rows: 6)
    screen.feed("\u{1B}[?1049hfull screen app https://alt.example.test/a")
    #expect(screen.links().map(\.text) == ["https://alt.example.test/a", syntheticURL])
}

@Test func resizingKeepsWhatWasAlreadyWrapped() {
    var screen = linkScreen("Browse to \(syntheticURL)\r\n", cols: 40)
    screen.resize(cols: 40, rows: 10)
    #expect(screen.links().map(\.text) == [syntheticURL])
}

// MARK: OSC 8

@Test func anOSC8HyperlinkIsListedByItsTarget() {
    let screen = linkScreen("\u{1B}]8;;\(syntheticURL)\u{07}Open the login page\u{1B}]8;;\u{07}\r\n", cols: 40)
    #expect(screen.links().map(\.text) == [syntheticURL], "The target, not the drawn text, even when the text isn't an address")
}

@Test func anOSC8HyperlinkWithAStringTerminatorAndParameters() {
    let screen = linkScreen("\u{1B}]8;id=1;https://a.example.test/x?y=1\u{1B}\\here\u{1B}]8;;\u{1B}\\ after", cols: 40)
    #expect(screen.links().map(\.text) == ["https://a.example.test/x?y=1"])
}

@Test func anOSC8HyperlinkBrokenByHardNewlinesIsStillOneLink() {
    // A program that wraps the text itself still names the whole address in the hyperlink.
    let lines = stride(from: 0, to: syntheticURL.count, by: 40).map { start -> String in
        let chunk = syntheticURL.dropFirst(start).prefix(40)
        return String(chunk)
    }
    let screen = linkScreen("\u{1B}]8;;\(syntheticURL)\u{07}" + lines.joined(separator: "\r\n") + "\u{1B}]8;;\u{07}", cols: 80)
    #expect(screen.links().first?.text == syntheticURL, "The whole target comes first; the first line's own text is a shorter address")
}

@Test func anOSC8TargetThatIsNotWebOrIsCutShortIsIgnored() {
    #expect(linkScreen("\u{1B}]8;;file:///etc/hosts\u{07}a\u{1B}]8;;\u{07}", cols: 40).links().isEmpty)
    #expect(linkScreen("\u{1B}]8;;javascript:alert(1)\u{07}a\u{1B}]8;;\u{07}", cols: 40).links().isEmpty)
    #expect(linkScreen("\u{1B}]8;;https://a.example.test/\(String(repeating: "x", count: CompanionTerminalScreen.stringLimit))\u{07}a", cols: 40).links().isEmpty,
            "A target longer than the buffer would be a different address, so it is dropped")
    #expect(linkScreen("\u{1B}]8;;https://a.example.test/x with space\u{07}a\u{1B}]8;;\u{07}", cols: 40).links().isEmpty)
}

@Test func textAfterTheHyperlinkEndsIsNotLinked() throws {
    let screen = linkScreen("\u{1B}]8;;https://a.example.test/x\u{07}in\u{1B}]8;;\u{07}out", cols: 40)
    let cells = try #require(screen.logicalLinesNewestFirst().reversed().first)
    #expect(cells.prefix(2).allSatisfy { $0.link != 0 } && cells.dropFirst(2).allSatisfy { $0.link == 0 })
}

@Test func titlesStillWorkAlongsideHyperlinks() {
    var screen = linkScreen("\u{1B}]0;My title\u{07}", cols: 40)
    screen.feed("\u{1B}]8;;https://a.example.test/x\u{07}t\u{1B}]8;;\u{07}")
    #expect(screen.title == "My title" && screen.links().count == 1)
}

// MARK: Wrapped rows

@Test func readingLogicalLinesBackwardsTrimsEachScreenSeparately() {
    var screen = linkScreen("main\r\n\r\nend\r\n", cols: 10, rows: 6)
    screen.feed("\u{1B}[?1049h\u{1B}[Halt\r\n\r\ntail\r\n")
    let lines = screen.logicalLinesNewestFirst().map { $0.map(\.text).joined() }
    #expect(lines == ["tail", "", "alt", "end", "", "main"])
}

@Test func shrinkingTheTerminalCanLeaveAFullWidthWrapAtTheBottom() {
    var screen = linkScreen("ab  c\u{1B}[H", cols: 4, rows: 3)
    #expect(screen.logicalTextLines == ["ab  c"])
    screen.resize(cols: 4, rows: 1)
    #expect(screen.grid.last?.last?.wrapsToNextRow == true)
    #expect(screen.logicalTextLines == ["ab  "])
}

@Test(arguments: ["🌻", "e\u{301}"])
func mixedTerminalLinksKeepTheExistingUnicodeOffsetOrder(prefix: String) {
    let shown = "https://a.test/r"
    let target = "https://b.test/open"
    let hyperlink = "\u{1B}]8;;\(target)\u{7}open\u{1B}]8;;\u{7}"
    // Each prefix occupies one cell and two UTF-16 units. The text match uses its UTF-16
    // offset, while the OSC 8 target uses its cell offset and wins a tie.
    func links(_ count: Int) -> [String] {
        let line = String(repeating: prefix, count: count) + " \(shown) " + hyperlink
        return linkScreen(line, cols: 80).links().map(\.text)
    }
    #expect(links(shown.utf16.count) == [target, shown])
    #expect(links(shown.utf16.count + 1) == [target, shown])
    #expect(links(shown.utf16.count + 2) == [shown, target])
}

@Test func wrappedRowsAreMarkedWhereAutowrapMovesOn() {
    let screen = linkScreen("abcdef", cols: 4, rows: 3)
    #expect(screen.grid[0].last?.wrapsToNextRow == true)
    #expect(screen.grid[1].last?.wrapsToNextRow == false)
    #expect(screen.logicalTextLines == ["abcdef"])
}

@Test func aNewlineAfterAFullRowDoesNotMarkItWrapped() {
    let screen = linkScreen("abcd\r\nef", cols: 4, rows: 3)
    #expect(screen.grid[0].last?.wrapsToNextRow == false)
    #expect(screen.logicalTextLines == ["abcd", "ef"])
}

@Test func erasingTheEndOfAWrappedRowUnmarksIt() {
    var screen = linkScreen("abcdef", cols: 4, rows: 3)
    screen.feed("\u{1B}[1;4H\u{1B}[K")
    #expect(screen.grid[0].last?.wrapsToNextRow == false)
}

@Test func withoutAutowrapNothingIsMarked() {
    let screen = linkScreen("\u{1B}[?7labcdef", cols: 4, rows: 3)
    #expect(screen.grid[0].last?.wrapsToNextRow == false)
}

// MARK: Rows that stop following one another

@Test func deletingTheContinuationRowDoesNotJoinTheNextLineOntoTheAddress() {
    // A 34-character address wraps at 30 columns; the next line follows; then the continuation row is deleted.
    var screen = linkScreen("https://x.example.test/abcdefghijk\r\nNEXT", cols: 30, rows: 6)
    #expect(screen.links().map(\.text) == ["https://x.example.test/abcdefghijk"])
    screen.feed("\u{1B}[2;1H\u{1B}[1M")
    #expect(screen.logicalTextLines == ["https://x.example.test/abcdefg", "NEXT"], "The deleted row's line ended where it did")
    #expect(screen.links().map(\.text) == ["https://x.example.test/abcdefg"], "Not https://x.example.test/abcdefgNEXT")
}

@Test func insertingLinesInARegionDoesNotJoinTheFooterOntoTheAddress() {
    // Region rows 1-5 with a footer on row 6. The address wraps over rows 4-5; inserting a line at the top pushes the
    // continuation out of the region, leaving the first half last in the region, right above the footer.
    var screen = linkScreen("\u{1B}[1;5r\u{1B}[4;1Hhttps://x.example.test/abcdefghijk\u{1B}[6;1HFOOTER", cols: 30, rows: 6)
    #expect(screen.links().map(\.text) == ["https://x.example.test/abcdefghijk"])
    screen.feed("\u{1B}[1;1H\u{1B}[1L")
    #expect(screen.logicalTextLines.last == "FOOTER")
    #expect(screen.links().map(\.text) == ["https://x.example.test/abcdefg"], "Not https://x.example.test/abcdefgFOOTER")
}

@Test func insertingALineRightBelowAWrappedRowDoesNotJoinIt() {
    var screen = linkScreen("https://x.example.test/abcdefghijk\r\nNEXT", cols: 30, rows: 6)
    screen.feed("\u{1B}[2;1H\u{1B}[1L")
    #expect(screen.grid[0].last?.wrapsToNextRow == false)
}

@Test func aRegionThatScrollsDoesNotJoinTheRowAboveItToItsNewTop() {
    // The address wraps from row 1 (outside the region) onto row 2, the region's first row; the region then scrolls.
    var screen = linkScreen("https://x.example.test/abcdefghijk\r\nNEXT", cols: 30, rows: 6)
    screen.feed("\u{1B}[2;6r\u{1B}[6;1H\u{1B}[1S")
    #expect(screen.links().map(\.text) == ["https://x.example.test/abcdefg"])
    var down = linkScreen("https://x.example.test/abcdefghijk\r\nNEXT", cols: 30, rows: 6)
    down.feed("\u{1B}[2;6r\u{1B}[1T")
    #expect(down.links().map(\.text) == ["https://x.example.test/abcdefg"])
}

@Test func plainScrollingStillJoinsAWrappedAddressAtTheBottom() {
    // Normal output scrolling the whole screen keeps rows joined (the flag moves up with its row).
    let screen = linkScreen("\(syntheticURL)", cols: 20, rows: 3)
    #expect(!screen.scrollback.isEmpty)
    #expect(screen.links().map(\.text) == [syntheticURL])
}

// MARK: Invisible characters, emphasis

@Test func aLinkNeverContainsInvisibleFormatCharacters() {
    // Direction overrides and zero-width characters can make shown text lie about where it goes.
    let override = linkScreen("go https://a.example.test/x\u{202E}moc.evil.test/y", cols: 80)
    #expect(override.links().map(\.text) == ["https://a.example.test/x"], "The address stops at the override")
    #expect(linkScreen("https://a.example.test/\u{200B}x https://b.example.test/ok", cols: 80).links().map(\.text) == ["https://b.example.test/ok", "https://a.example.test/"])
    #expect(CompanionTerminalLink("https://a.example.test/x\u{202E}y") == nil)
    #expect(CompanionTerminalLink("https://a.example.test/\u{200B}") == nil)
    #expect(CompanionTerminalLink("https://a.example.test/\u{FEFF}") == nil)
    #expect(CompanionTerminalLink("https://a.example.test/\u{00AD}") == nil)
    // An OSC 8 target with one is ignored, not cleaned.
    #expect(linkScreen("\u{1B}]8;;https://a.example.test/x\u{202E}y\u{07}t\u{1B}]8;;\u{07}", cols: 80).links().isEmpty)
    // Ordinary non-ASCII stays.
    #expect(CompanionTerminalLink("https://a.example.test/caf\u{E9}") != nil)
}

@Test func emphasisMarksAroundAnAddressAreNotPartOfIt() {
    let screen = linkScreen("**https://a.example.test/1** and _https://b.example.test/2_ and *https://c.example.test/3*, and https://d.example.test/x_y_", cols: 120)
    #expect(Set(screen.links().map(\.text)) == ["https://a.example.test/1", "https://b.example.test/2", "https://c.example.test/3", "https://d.example.test/x_y_"],
            "An unopened trailing underscore belongs to the address")
}
