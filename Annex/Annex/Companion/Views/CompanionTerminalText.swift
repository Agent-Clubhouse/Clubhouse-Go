import UIKit

extension UIColor {
    convenience init(_ rgb: CompanionRGB) { self.init(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1) }
}

/// The screen as styled text: the theme's terminal colors, bold and italic faces, and the cursor as a block.
/// It remembers the lines a text view shows, so new output changes only the lines that differ. Laying out a full
/// scrollback again takes longer than a frame.
struct CompanionTerminalText {
    private struct Look: Equatable {
        var colors: CompanionTerminalColors
        var fontSize: CGFloat
    }
    private var look: Look?
    private var lines: [[CompanionTerminalScreen.Run]] = []
    private var droppedLines = 0

    /// Makes `textView` show `screen`. False when it already did: the text is left alone, which keeps VoiceOver's
    /// reading position.
    mutating func update(_ textView: UITextView, to screen: CompanionTerminalScreen, colors: CompanionTerminalColors,
                         fontSize: CGFloat, showCursor: Bool) -> Bool {
        let newLook = Look(colors: colors, fontSize: fontSize), newLines = screen.renderedLines(showCursor: showCursor)
        let oldLines = lines, gone = screen.droppedLines - droppedLines
        guard newLook != look || newLines != oldLines else {
            droppedLines = screen.droppedLines  // The same lines can still have scrolled, as with `yes`.
            return false
        }
        var kept = 0
        defer {
            // Kept lines stay as they were: two spellings of an accented letter are equal but differ in length.
            look = newLook; lines = Array(oldLines.dropFirst(max(0, gone)).prefix(kept) + newLines[kept...])
            droppedLines = screen.droppedLines
            // Otherwise `contentSize` can still be out of date when the terminal scrolls to the end.
            textView.layoutManager.ensureLayout(for: textView.textContainer)
            textView.setNeedsLayout()
        }

        // A single line may be the placeholder below, so it is always replaced.
        if newLook == look, oldLines.count > 1, newLines.count > 1, oldLines.indices.contains(gone) {
            kept = zip(oldLines[gone...], newLines).prefix { $0 == $1 }.count
        }
        guard kept > 0 else {
            let text = Self.attributed(newLines[...], look: newLook)
            if text.length == 0 { text.append(NSAttributedString(string: " ", attributes: [.font: Self.monospaced(fontSize)])) }
            textView.attributedText = text
            return true
        }
        // Two edits: grouped into one they would span the whole text, and all of it would be laid out again.
        let storage = textView.textStorage
        let end = Self.length(oldLines[..<(gone + kept)]) - 1
        storage.replaceCharacters(in: NSRange(location: end, length: storage.length - end),
                                  with: Self.attributed(newLines[kept...], look: newLook, startsWithNewline: true))
        if gone > 0 { storage.deleteCharacters(in: NSRange(location: 0, length: Self.length(oldLines[..<gone]))) }
        return true
    }

    /// Characters in `lines`, each with a newline.
    private static func length(_ lines: ArraySlice<[CompanionTerminalScreen.Run]>) -> Int {
        lines.reduce(0) { $1.reduce($0 + 1) { $0 + $1.text.utf16.count } }
    }

    private static func monospaced(_ size: CGFloat, weight: UIFont.Weight = .regular) -> UIFont { .monospacedSystemFont(ofSize: size, weight: weight) }

    private static func attributed(_ lines: ArraySlice<[CompanionTerminalScreen.Run]>, look: Look, startsWithNewline: Bool = false) -> NSMutableAttributedString {
        let regular = monospaced(look.fontSize), bold = monospaced(look.fontSize, weight: .bold)
        func font(_ style: CompanionTerminalScreen.Style) -> UIFont {
            let base = style.bold ? bold : regular
            guard style.italic, let descriptor = base.fontDescriptor.withSymbolicTraits(base.fontDescriptor.symbolicTraits.union(.traitItalic)) else { return base }
            return UIFont(descriptor: descriptor, size: look.fontSize)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        let result = NSMutableAttributedString()
        let newline = NSAttributedString(string: "\n", attributes: [.font: regular, .paragraphStyle: paragraph])
        for (index, line) in lines.enumerated() {
            if index > 0 || startsWithNewline { result.append(newline) }
            for run in line {
                var (foreground, background) = look.colors.colors(for: run.style)
                if run.isCursor { background = look.colors.cursor; foreground = look.colors.background }
                var attributes: [NSAttributedString.Key: Any] = [.font: font(run.style), .foregroundColor: UIColor(foreground), .paragraphStyle: paragraph]
                if let background { attributes[.backgroundColor] = UIColor(background) }
                if run.style.underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if run.style.strikethrough { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                result.append(NSAttributedString(string: run.text, attributes: attributes))
            }
        }
        return result
    }
}
