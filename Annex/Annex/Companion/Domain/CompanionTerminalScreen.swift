import Foundation

/// A VT100/xterm screen for a phone terminal: the visible grid plus scrollback, fed raw PTY output.
/// Rebuilt from the legacy `ANSITerminal` (#117) without UI frameworks, so it can be unit tested. It covers what
/// shells and common full-screen tools use: SGR colors (16, 256 and RGB), cursor movement and save/restore, erase,
/// insert/delete, scroll regions, the alternate screen, deferred wrap, and the modes the keyboard needs
/// (application cursor keys, bracketed paste). Characters are one cell wide.
struct CompanionTerminalScreen: Sendable {
    enum Color: Hashable, Sendable {
        case `default`
        /// 0–7 standard, 8–15 bright, 16–255 the xterm cube and grays.
        case indexed(UInt8)
        case rgb(UInt8, UInt8, UInt8)
    }

    struct Style: Hashable, Sendable {
        var foreground: Color = .default
        var background: Color = .default
        var bold = false, dim = false, italic = false, underline = false, inverse = false, strikethrough = false
    }

    struct Cell: Equatable, Sendable {
        /// One character, with any combining marks that follow it.
        var text: String = " "
        var style = Style()
        /// On a row's last cell: output ran past the last column and autowrapped onto the next row, rather than
        /// the program ending the line. It's what lets `logicalLinesNewestFirst()` join a long URL the screen wrapped.
        var wrapsToNextRow = false
        /// The OSC 8 hyperlink this cell belongs to: an index into the screen's link table, 0 for none.
        var link: UInt32 = 0
        var isBlank: Bool { text == " " && style == Style() }
    }

    /// Text that shares one style, for rendering.
    struct Run: Equatable, Sendable {
        var text: String
        var style: Style
        var isCursor = false
    }

    static let scrollbackLimit = 1000

    private(set) var cols: Int
    private(set) var rows: Int
    private(set) var grid: [[Cell]]
    private(set) var scrollback: [[Cell]] = []
    // Screens are values. A copy shares this identity until one of the copies adds history.
    // A frame stores only the UUID value, so it never keeps cells that have scrolled away.
    private var historyID = NSUUID()
    /// How many of the oldest lines have been removed from scrollback, so a view can tell which lines moved up.
    private(set) var droppedLines = 0
    private(set) var cursorRow = 0
    private(set) var cursorCol = 0
    /// The window title from OSC 0 or 2.
    private(set) var title: String?
    /// DECCKM: arrows send `ESC O A` rather than `ESC [ A`.
    private(set) var applicationCursorKeys = false
    /// Paste is wrapped in `ESC [200~` … `ESC [201~` when the program asked for it.
    private(set) var bracketedPaste = false
    private(set) var cursorVisible = true
    private(set) var isAlternateScreen = false
    /// Answers the program asked for (cursor position, device attributes), to send back as input.
    private(set) var replies: [String] = []

    private var style = Style()
    private var pendingWrap = false
    private var autowrap = true
    private var scrollTop = 0
    private var scrollBottom: Int
    private var saved: (row: Int, col: Int, style: Style)?
    private var primary: (grid: [[Cell]], row: Int, col: Int)?
    private var lastPrinted: String?
    private var state = ParseState.ground
    /// OSC 8 targets (http and https only) in the order first seen; a cell's `link` is its index plus one.
    private(set) var linkTargets: [String] = []
    private var linkIDs: [String: UInt32] = [:]
    private var activeLink: UInt32 = 0
    /// Distinct hyperlink targets kept; past it, new ones are drawn as plain text.
    static let linkTargetLimit = 1024
    /// An OSC string longer than this is dropped rather than buffered; a hyperlink cut short is never trusted.
    static let stringLimit = 2048

    private enum ParseState: Sendable {
        case ground, escape, charset
        case csi(String)
        /// OSC, DCS, APC and PM strings run to BEL or ST; only OSC titles and OSC 8 hyperlinks are kept.
        case string(String, isOSC: Bool)
        case stringEscape(String, isOSC: Bool)
    }

    /// The desktop's PTY geometry limits also bound the local cell grid.
    static func boundedSize(cols: Int, rows: Int) -> (cols: Int, rows: Int) {
        let cols = min(max(cols, 1), 1_000)
        let rows = min(max(rows, 1), 500, 250_000 / cols)
        return (cols, rows)
    }

    init(cols: Int = 80, rows: Int = 24) {
        (self.cols, self.rows) = Self.boundedSize(cols: cols, rows: rows)
        grid = Self.blankGrid(cols: self.cols, rows: self.rows)
        scrollBottom = self.rows - 1
    }

    private static func blankGrid(cols: Int, rows: Int) -> [[Cell]] {
        Array(repeating: Array(repeating: Cell(), count: cols), count: rows)
    }
    /// Erased cells keep the current background, as xterm does.
    private var blank: Cell { Cell(text: " ", style: Style(background: style.background)) }
    private var blankRow: [Cell] { Array(repeating: blank, count: cols) }

    mutating func takeReplies() -> [String] { defer { replies = [] }; return replies }

    // MARK: Size

    /// Rows that no longer fit go to scrollback, so the cursor's line stays on screen. Lines are not reflowed.
    mutating func resize(cols newCols: Int, rows newRows: Int) {
        let (newCols, newRows) = Self.boundedSize(cols: newCols, rows: newRows)
        guard newCols != cols || newRows != rows else { return }
        func fitGrid(_ rows: [[Cell]]) -> [[Cell]] {
            let fitted = rows.prefix(newRows).map {
                $0.count >= newCols ? Array($0.prefix(newCols)) : $0 + Array(repeating: Cell(), count: newCols - $0.count)
            }
            return fitted + Array(repeating: Array(repeating: Cell(), count: newCols), count: max(0, newRows - fitted.count))
        }
        if cursorRow >= newRows {
            let overflow = cursorRow - newRows + 1
            if !isAlternateScreen { pushScrollback(grid.prefix(overflow)) }
            grid.removeFirst(overflow)
            cursorRow -= overflow
        }
        grid = fitGrid(grid)
        if var primary {
            primary.grid = fitGrid(primary.grid)
            primary.row = min(primary.row, newRows - 1); primary.col = min(primary.col, newCols - 1)
            self.primary = primary
        }
        cols = newCols; rows = newRows
        cursorRow = min(cursorRow, rows - 1); cursorCol = min(cursorCol, cols - 1)
        scrollTop = 0; scrollBottom = rows - 1
        pendingWrap = false
    }

    // MARK: Input

    mutating func feed(_ text: String) {
        var input = text.unicodeScalars.makeIterator()
        var next = input.next()
        while let scalar = next {
            switch state {
            case .ground where Self.isPrintable(scalar):
                next = printRun(startingWith: scalar, input: &input)
                continue
            case .ground: control(scalar)
            case .escape: escape(scalar)
            case .charset: state = .ground
            case .csi(let buffer):
                switch scalar.value {
                case 0x1B: state = .escape
                case 0x18, 0x1A: state = .ground
                case 0x40...0x7E: state = .ground; csi(buffer, final: Character(scalar))
                case 0x20...0x3F:
                    // CSI collects only ASCII, so its byte count is its character count.
                    state = buffer.utf8.count > 64 ? .ground : .csi(buffer + String(scalar))
                default: control(scalar)
                }
            case .string(var buffer, let isOSC):
                switch scalar.value {
                case 0x07: finishString(buffer, isOSC: isOSC)
                case 0x1B: state = .stringEscape(buffer, isOSC: isOSC)
                case 0x18, 0x1A: state = .ground
                default:
                    // Ignore other strings. Keep the first scalar past the byte limit
                    // so finishString can still reject a truncated hyperlink.
                    if isOSC, buffer.utf8.count <= Self.stringLimit {
                        state = .ground // release the associated string before appending
                        buffer.unicodeScalars.append(scalar)
                        state = .string(buffer, isOSC: true)
                    }
                }
            case .stringEscape(let buffer, let isOSC):
                guard scalar == "\\" else {
                    // A stray ESC cancels the string. Reprocess this scalar as ordinary input.
                    state = .ground
                    continue
                }
                finishString(buffer, isOSC: isOSC)
            }
            next = input.next()
        }
    }

    private mutating func control(_ scalar: Unicode.Scalar) {
        switch scalar.value {
        case 0x1B: state = .escape
        case 0x0D: cursorCol = 0; pendingWrap = false
        case 0x0A, 0x0B, 0x0C: lineFeed()
        case 0x08: if cursorCol > 0 { cursorCol -= 1 }; pendingWrap = false
        case 0x09: cursorCol = min((cursorCol / 8 + 1) * 8, cols - 1); pendingWrap = false
        default: break
        }
    }

    private mutating func escape(_ scalar: Unicode.Scalar) {
        state = .ground
        switch scalar {
        case "[": state = .csi("")
        case "]": state = .string("", isOSC: true)
        case "P", "_", "^", "X": state = .string("", isOSC: false)
        case "(", ")", "*", "+", "-", ".", "/", "#", "%": state = .charset
        case "7": saveCursor()
        case "8": restoreCursor()
        case "D": lineFeed()
        case "E": cursorCol = 0; lineFeed()
        case "M": reverseIndex()
        case "c": reset()
        default: break
        }
    }

    private mutating func finishString(_ buffer: String, isOSC: Bool) {
        state = .ground
        guard isOSC, let separator = buffer.firstIndex(of: ";") else { return }
        let code = buffer[..<separator], rest = buffer[buffer.index(after: separator)...]
        // OSC 8 ; params ; URI starts a hyperlink, and an empty URI ends it.
        if code == "8", let uriStart = rest.firstIndex(of: ";") {
            setHyperlink(String(rest[rest.index(after: uriStart)...]), truncated: buffer.utf8.count > Self.stringLimit)
        } else if code == "0" || code == "2" {
            title = String(rest)
        }
    }

    private mutating func setHyperlink(_ target: String, truncated: Bool) {
        activeLink = 0
        // Only a complete http(s) target is kept: it is what the in-app browser opens, and it is shown as it is,
        // never as the text the program drew over it.
        guard !truncated, CompanionTerminalLink(target) != nil else { return }
        if let id = linkIDs[target] { activeLink = id; return }
        guard linkTargets.count < Self.linkTargetLimit else { return }
        linkTargets.append(target)
        activeLink = UInt32(linkTargets.count)
        linkIDs[target] = activeLink
    }

    // MARK: Printing

    private static func isPrintable(_ scalar: Unicode.Scalar) -> Bool {
        (0x20...0x7E).contains(scalar.value) || scalar.value >= 0xA0
    }

    /// Borrow one row until a control or a full line returns us to the parser.
    /// Return the first unconsumed scalar, which may start the next row.
    private mutating func printRun(
        startingWith first: Unicode.Scalar, input: inout String.UnicodeScalarView.Iterator
    ) -> Unicode.Scalar? {
        if pendingWrap {
            // A combining mark belongs to the last cell and leaves its wrap pending.
            if !first.isASCII, Self.isCombining(first) {
                grid[cursorRow][cursorCol].text.unicodeScalars.append(first)
                return input.next()
            }
            if autowrap {
                grid[cursorRow][cols - 1].wrapsToNextRow = true
                cursorCol = 0
                lineFeed()
            }
        }
        var column = cursorCol
        var next: Unicode.Scalar? = first
        var last: Unicode.Scalar?
        func write(to row: inout [Cell], style: Style, link: UInt32) {
            while column < row.count, let scalar = next, Self.isPrintable(scalar) {
                if !scalar.isASCII, Self.isCombining(scalar) {
                    if column > 0 { row[column - 1].text.unicodeScalars.append(scalar) }
                } else {
                    row[column] = Cell(text: String(scalar), style: style, link: link)
                    column += 1
                    last = scalar
                }
                next = input.next()
            }
        }
        write(to: &grid[cursorRow], style: style, link: activeLink)
        // REP repeats the original scalar without any following combining marks.
        if let last { lastPrinted = String(last) }
        pendingWrap = column == cols
        cursorCol = pendingWrap ? cols - 1 : column
        return next
    }

    private static func isCombining(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .spacingMark: return true
        default: return scalar.value == 0x200D || (0xFE00...0xFE0F).contains(scalar.value)
        }
    }

    // MARK: Lines and scrolling

    private mutating func lineFeed() {
        pendingWrap = false
        if cursorRow == scrollBottom { shiftRegionUp(from: scrollTop, count: 1, recordScrollback: true) }
        else if cursorRow < rows - 1 { cursorRow += 1 }
    }

    private mutating func reverseIndex() {
        pendingWrap = false
        if cursorRow == scrollTop { shiftRegionDown(from: scrollTop, count: 1) }
        else if cursorRow > 0 { cursorRow -= 1 }
    }

    private mutating func shiftRegionUp(from top: Int, count: Int, recordScrollback: Bool = false) {
        let count = min(count, scrollBottom - top + 1)
        guard count > 0 else { return }
        if recordScrollback && top == 0 && !isAlternateScreen { pushScrollback(grid[0..<count]) }
        grid.removeSubrange(top..<(top + count))
        grid.insert(contentsOf: Array(repeating: blankRow, count: count), at: scrollBottom - count + 1)
        // A row above a region that shifts up no longer continues into what is now at its top.
        clearWrap(top - 1)
    }

    /// Rows that no longer follow one another must not stay joined: only the row before a change can go on into it.
    private mutating func clearWrap(_ row: Int) {
        if grid.indices.contains(row) { grid[row][cols - 1].wrapsToNextRow = false }
    }

    private mutating func shiftRegionDown(from top: Int, count: Int) {
        let count = min(count, scrollBottom - top + 1)
        guard count > 0 else { return }
        grid.removeSubrange((scrollBottom - count + 1)...scrollBottom)
        grid.insert(contentsOf: Array(repeating: blankRow, count: count), at: top)
        clearWrap(top - 1); clearWrap(scrollBottom)
    }

    private mutating func pushScrollback<S: Sequence>(_ lines: S) where S.Element == [Cell] {
        if !isKnownUniquelyReferenced(&historyID) { historyID = NSUUID() }
        scrollback.append(contentsOf: lines)
        let extra = scrollback.count - Self.scrollbackLimit
        if extra > 0 { scrollback.removeFirst(extra); droppedLines += extra }
    }

    // MARK: Control sequences

    private mutating func csi(_ buffer: String, final: Character) {
        let marker = buffer.first.flatMap { "?<=>".contains($0) ? $0 : nil }
        let body = marker == nil ? buffer : String(buffer.dropFirst())
        // Intermediates (such as the space in `CSI 2 SP q`) select variants this screen doesn't draw.
        guard !body.contains(where: { $0.unicodeScalars.first.map { (0x20...0x2F).contains($0.value) } ?? false }) else { return }
        let params = body.split(separator: ";", omittingEmptySubsequences: false).map { Int($0.split(separator: ":").first ?? "") }
        func param(_ index: Int, _ fallback: Int = 1) -> Int {
            guard index < params.count, let value = params[index], value > 0 else { return fallback }
            return value
        }
        if marker == "?" {
            if final == "h" || final == "l" { setPrivateModes(params.compactMap { $0 }, on: final == "h") }
            return
        }
        guard marker == nil else { return }
        if final != "m" { pendingWrap = false }
        switch final {
        case "m": sgr(params.map { $0 ?? 0 })
        case "A": cursorRow = max(cursorRow - param(0), cursorRow >= scrollTop ? scrollTop : 0)
        case "B", "e": cursorRow = min(cursorRow + param(0), cursorRow <= scrollBottom ? scrollBottom : rows - 1)
        case "C", "a": cursorCol = min(cursorCol + param(0), cols - 1)
        case "D": cursorCol = max(cursorCol - param(0), 0)
        case "E": cursorRow = min(cursorRow + param(0), rows - 1); cursorCol = 0
        case "F": cursorRow = max(cursorRow - param(0), 0); cursorCol = 0
        case "G", "`": cursorCol = min(param(0) - 1, cols - 1)
        case "d": cursorRow = min(param(0) - 1, rows - 1)
        case "H", "f": cursorRow = min(param(0) - 1, rows - 1); cursorCol = min(param(1) - 1, cols - 1)
        case "J": eraseDisplay(param(0, 0))
        case "K": eraseLine(param(0, 0))
        case "L": if (scrollTop...scrollBottom).contains(cursorRow) { shiftRegionDown(from: cursorRow, count: param(0)); cursorCol = 0 }
        case "M": if (scrollTop...scrollBottom).contains(cursorRow) { shiftRegionUp(from: cursorRow, count: param(0)); cursorCol = 0 }
        case "@":
            let count = min(param(0), cols - cursorCol)
            grid[cursorRow].insert(contentsOf: Array(repeating: blank, count: count), at: cursorCol)
            grid[cursorRow].removeLast(count)
        case "P":
            let count = min(param(0), cols - cursorCol)
            grid[cursorRow].removeSubrange(cursorCol..<(cursorCol + count))
            grid[cursorRow].append(contentsOf: Array(repeating: blank, count: count))
        case "X":
            for col in cursorCol..<min(cols, cursorCol + param(0)) { grid[cursorRow][col] = blank }
        case "S": shiftRegionUp(from: scrollTop, count: param(0), recordScrollback: true)
        case "T": shiftRegionDown(from: scrollTop, count: param(0))
        case "b": if let lastPrinted { for _ in 0..<min(param(0), cols * rows) { feed(lastPrinted) } }
        case "r":
            let top = param(0) - 1, bottom = min(param(1, rows), rows) - 1
            guard top < bottom else { return }
            scrollTop = top; scrollBottom = bottom
            cursorRow = 0; cursorCol = 0
        case "s": saveCursor()
        case "u": restoreCursor()
        case "n":
            if param(0, 0) == 5 { replies.append("\u{1B}[0n") }
            if param(0, 0) == 6 { replies.append("\u{1B}[\(cursorRow + 1);\(cursorCol + 1)R") }
        case "c": if param(0, 0) == 0 { replies.append("\u{1B}[?1;2c") }
        default: break
        }
    }

    private mutating func setPrivateModes(_ modes: [Int], on: Bool) {
        for mode in modes {
            switch mode {
            case 1: applicationCursorKeys = on
            case 7: autowrap = on
            case 25: cursorVisible = on
            case 2004: bracketedPaste = on
            case 47, 1047: setAlternateScreen(on, saveCursor: false)
            case 1049: setAlternateScreen(on, saveCursor: true)
            default: break
            }
        }
    }

    private mutating func setAlternateScreen(_ on: Bool, saveCursor: Bool) {
        guard on != isAlternateScreen else { return }
        if on {
            primary = (grid, cursorRow, cursorCol)
            grid = Self.blankGrid(cols: cols, rows: rows)
            if !saveCursor { cursorRow = 0; cursorCol = 0 }
        } else if let primary {
            grid = primary.grid
            if saveCursor { cursorRow = primary.row; cursorCol = primary.col }
            self.primary = nil
        }
        isAlternateScreen = on
        scrollTop = 0; scrollBottom = rows - 1
        pendingWrap = false
    }

    private mutating func sgr(_ params: [Int]) {
        let params = params.isEmpty ? [0] : params
        var index = 0
        func extended() -> Color? {
            guard index + 1 < params.count else { return nil }
            if params[index + 1] == 5, index + 2 < params.count {
                defer { index += 2 }
                return .indexed(UInt8(clamping: params[index + 2]))
            }
            if params[index + 1] == 2, index + 4 < params.count {
                defer { index += 4 }
                return .rgb(UInt8(clamping: params[index + 2]), UInt8(clamping: params[index + 3]), UInt8(clamping: params[index + 4]))
            }
            return nil
        }
        while index < params.count {
            let value = params[index]
            switch value {
            case 0: style = Style()
            case 1: style.bold = true
            case 2: style.dim = true
            case 3: style.italic = true
            case 4: style.underline = true
            case 7: style.inverse = true
            case 9: style.strikethrough = true
            case 21, 22: style.bold = false; style.dim = false
            case 23: style.italic = false
            case 24: style.underline = false
            case 27: style.inverse = false
            case 29: style.strikethrough = false
            case 30...37: style.foreground = .indexed(UInt8(value - 30))
            case 38: if let color = extended() { style.foreground = color }
            case 39: style.foreground = .default
            case 40...47: style.background = .indexed(UInt8(value - 40))
            case 48: if let color = extended() { style.background = color }
            case 49: style.background = .default
            case 90...97: style.foreground = .indexed(UInt8(value - 90 + 8))
            case 100...107: style.background = .indexed(UInt8(value - 100 + 8))
            default: break
            }
            index += 1
        }
    }

    private mutating func eraseDisplay(_ mode: Int) {
        switch mode {
        case 0:
            eraseLine(0)
            for row in (cursorRow + 1)..<rows { grid[row] = blankRow }
        case 1:
            for row in 0..<cursorRow { grid[row] = blankRow }
            eraseLine(1)
        case 2: grid = Array(repeating: blankRow, count: rows)
        case 3: droppedLines += scrollback.count; scrollback = []; historyID = NSUUID()
        default: break
        }
    }

    private mutating func eraseLine(_ mode: Int) {
        switch mode {
        case 0: for col in cursorCol..<cols { grid[cursorRow][col] = blank }
        case 1: for col in 0...min(cursorCol, cols - 1) { grid[cursorRow][col] = blank }
        case 2: grid[cursorRow] = blankRow
        default: break
        }
    }

    private mutating func saveCursor() { saved = (cursorRow, cursorCol, style) }
    private mutating func restoreCursor() {
        guard let saved else { cursorRow = 0; cursorCol = 0; return }
        cursorRow = min(saved.row, rows - 1); cursorCol = min(saved.col, cols - 1); style = saved.style
        pendingWrap = false
    }

    /// RIS: a fresh screen, keeping the size and scrollback.
    private mutating func reset() {
        let history = scrollback, dropped = droppedLines, targets = linkTargets, ids = linkIDs
        self = CompanionTerminalScreen(cols: cols, rows: rows)
        scrollback = history; droppedLines = dropped; linkTargets = targets; linkIDs = ids
    }

    // MARK: Output

    /// The lines a text view displays, including the spelling of any text that it kept in place.
    struct Frame: Sendable {
        fileprivate let historyID: UUID
        fileprivate let historyCount: Int
        let droppedLines: Int
        fileprivate(set) var lines: [[Run]]

        /// Equal text can differ in UTF-16 length. Keep the exact runs still in the text view.
        mutating func keepPrefix(_ displayed: ArraySlice<[Run]>) {
            lines.replaceSubrange(0..<displayed.count, with: displayed)
        }
    }

    /// Surviving scrollback rows are immutable. Reuse their runs from the previous frame,
    /// render newly scrolled rows once, and redraw the live grid with the current cursor.
    func frame(showCursor: Bool = true, reusing previous: Frame? = nil) -> Frame {
        let lastScreenRow = max(cursorRow, grid.lastIndex { $0.contains { !$0.isBlank } } ?? 0)
        var lines: [[Run]] = []
        lines.reserveCapacity(scrollback.count + lastScreenRow + 1)
        let id = historyID as UUID
        if let previous, previous.historyID == id {
            let gone = droppedLines - previous.droppedLines
            if (0..<previous.historyCount).contains(gone) {
                lines.append(contentsOf: previous.lines[gone..<previous.historyCount])
            }
        }
        for row in scrollback.dropFirst(lines.count) {
            lines.append(Self.runs(row, cursor: nil))
        }
        for index in 0...lastScreenRow {
            let cursor = showCursor && cursorVisible && index == cursorRow ? cursorCol : nil
            lines.append(Self.runs(grid[index], cursor: cursor))
        }
        return Frame(historyID: id, historyCount: scrollback.count, droppedLines: droppedLines, lines: lines)
    }

    private static func runs(_ row: [Cell], cursor: Int?) -> [Run] {
        let lastContent = row.lastIndex { !$0.isBlank } ?? -1
        let end = max(lastContent, cursor ?? -1)
        guard end >= 0 else { return [] }
        var runs: [Run] = []
        for (col, cell) in row.prefix(end + 1).enumerated() {
            let isCursor = col == cursor
            if !isCursor, let last = runs.last, !last.isCursor, last.style == cell.style {
                runs[runs.count - 1].text += cell.text
            } else {
                runs.append(Run(text: cell.text, style: cell.style, isCursor: isCursor))
            }
        }
        return runs
    }

    /// Visit the newest logical lines first. Soft wraps join even across the scrollback boundary.
    /// The alternate screen comes before the hidden main screen. Each drops its
    /// trailing blank lines. A single-row line borrows its cells and only wrapped lines need a copy.
    func logicalLinesNewestFirst() -> some Sequence<ArraySlice<Cell>> {
        let main = scrollback + (primary?.grid ?? grid)
        let screens = isAlternateScreen ? [grid, main] : [main]
        return screens.lazy.flatMap { rows in
            sequence(state: rows.endIndex) { end -> ArraySlice<Cell>? in
                guard end > 0 else { return nil }
                end -= 1
                let last = end
                let row = rows[last]
                // A wrap at the bottom can outlive its continuation after a resize.
                let tail = row.last?.wrapsToNextRow == true
                    ? row[...] : row.prefix((row.lastIndex { !$0.isBlank } ?? -1) + 1)
                while end > 0 && rows[end - 1].last?.wrapsToNextRow == true { end -= 1 }
                guard end < last else { return tail }
                var line = rows[end]
                for part in rows[(end + 1)..<last] { line += part }
                line += tail
                return line[...]
            }.drop(while: \.isEmpty)
        }
    }

    /// Walk backwards to skip trailing blank rows before applying the speech window.
    /// Only the live grid contributes to the visible count, even with an alternate screen.
    func plainLines(limit: Int) -> (all: [String], visible: Int) {
        var lines: [String] = []
        func collect(_ rows: [[Cell]]) {
            for row in rows.reversed() {
                guard lines.count < limit else { return }
                guard let last = row.lastIndex(where: { !$0.isBlank }) else {
                    if !lines.isEmpty { lines.append("") }
                    continue
                }
                var line = ""
                line.reserveCapacity(last + 1)
                for i in 0...last { line += row[i].text }
                lines.append(line)
            }
        }
        collect(grid)
        let visible = lines.count
        collect(scrollback)
        // Splitting an empty Copy all string yields one empty component.
        if lines.isEmpty && limit > 0 { return ([""], scrollback.isEmpty ? 1 : 0) }
        lines.reverse()
        return (lines, visible)
    }

    /// Everything on screen and in scrollback as plain text, for Copy all.
    func plainText() -> String {
        plainLines(limit: .max).all.joined(separator: "\n")
    }
}
