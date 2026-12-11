import Testing
import UIKit
@testable import ClubhouseGo

/// The incrementally edited terminal text must be exactly what a full render would build (#840).
@MainActor struct CompanionTerminalTextTests {
    private let colors = CompanionTerminalColors(background: CompanionRGB(red: 0, green: 0, blue: 0),
        foreground: CompanionRGB(red: 1, green: 1, blue: 1), cursor: CompanionRGB(red: 0, green: 1, blue: 0),
        selection: CompanionRGB(red: 0, green: 0, blue: 1), ansi: [])

    @Test func everyFrameMatchesAFullRender() {
        var screen = CompanionTerminalScreen(cols: 20, rows: 4)
        let storage = NSTextStorage()
        var text = CompanionTerminalText()
        var frame = 0
        func check(_ output: String, fontSize: CGFloat = 13, showCursor: Bool = true) {
            screen.feed(output)
            frame += 1
            text.update(storage, screen: screen, colors: colors, fontSize: fontSize, showCursor: showCursor)
            // A second storage, so both sides get the same attribute fixing (emoji font substitution).
            let full = NSTextStorage()
            full.setAttributedString(CompanionTerminalRenderer.attributed(screen, colors: colors, fontSize: fontSize, showCursor: showCursor))
            #expect(storage.isEqual(to: full), "Frame \(frame): \(storage.string.debugDescription) != \(full.string.debugDescription)")
        }
        check("", showCursor: false)
        check("")
        check("$ ")
        check("ls\r\n")
        check("\u{1B}[31mred 🌊\u{1B}[0m\r\nplain\r\n\r\n\r\n\r\nafter blank lines")
        check("\u{1B}[1;1Htop row")
        check("\u{1B}[2;1H\u{1B}[2K")
        check("\u{1B}[4;1H\u{1B}[2K", showCursor: false)
        check("\u{1B}[2J\u{1B}[H")
        check("again")
        check("\r\n" + (0..<CompanionTerminalScreen.scrollbackLimit + 20).map { "row \($0)" }.joined(separator: "\r\n"))
        for index in 0..<8 { check("\r\ntail \(index)") }
        check("\r\n\r\n\r\n")
        check("", fontSize: 9)
        check("\u{1B}[?1049h\u{1B}[Halternate")
        check("\u{1B}[3;5Hmoved")
        check("\u{1B}[?1049l")
        check("\u{1B}c")
        check("fresh")
    }
}
