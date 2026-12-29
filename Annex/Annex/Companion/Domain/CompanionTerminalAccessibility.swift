import Foundation

/// The terminal's text size and grid, from the person's text size, the space there is, and an agent terminal's pinch.
enum CompanionTerminalMetrics {
    /// A shell's size at the default text size, and the agent terminal's largest size before any pinch.
    static let baseSize = 13.0
    static let shellRange = 11.0...26.0
    /// An agent terminal keeps the desktop's columns, so it stops shrinking here and scrolls sideways instead.
    static let agentFloorBase = 11.0
    static let agentFloorRange = 10.0...20.0
    static let zoomRange = 0.5...3.0
    static let zoomedSizeRange = 8.0...32.0
    static let minimumCols = 20
    static let minimumRows = 5

    /// How long to wait after a redraw that took `cost`. With a long scrollback one redraw can outlast a frame, so
    /// drawing gets at most a third of the time and touches the rest. One stall never holds output for longer than
    /// half a second.
    static func redrawPause(after cost: Duration) -> Duration {
        min(.milliseconds(500), max(.seconds(1) / 30 - cost, cost * 2))
    }

    /// `scaled` is `baseSize` at the person's text size. Large text still leaves room for `minimumCols` columns.
    static func shellFontSize(scaled: Double, width: Double, advancePerPoint: Double) -> Double {
        let wanted = clamp(scaled.rounded(), shellRange)
        let fitting = (width / Double(minimumCols) / advancePerPoint).rounded(.down)
        return max(shellRange.lowerBound, min(wanted, fitting))
    }

    /// Fits the desktop's columns down to a readable floor (`scaledFloor` is `agentFloorBase` at the person's text
    /// size), then applies the pinch.
    static func agentFontSize(width: Double, cols: Int, advancePerPoint: Double, scaledFloor: Double, zoom: Double) -> Double {
        let size = agentUnzoomedSize(width: width, cols: cols, advancePerPoint: advancePerPoint, scaledFloor: scaledFloor)
        return clamp(size * clamp(zoom, zoomRange), zoomedSizeRange)
    }

    static func agentUnzoomedSize(width: Double, cols: Int, advancePerPoint: Double, scaledFloor: Double) -> Double {
        let floor = clamp(scaledFloor.rounded(), agentFloorRange)
        let fitted = (width / Double(max(cols, 1)) / advancePerPoint).rounded(.down)
        return max(floor, min(baseSize, fitted))
    }

    /// The zooms that change the size of text drawn at `size`, so a pinch never goes past where it has an effect.
    static func effectiveZoom(_ zoom: Double, size: Double) -> Double {
        let lowest = max(zoomRange.lowerBound, zoomedSizeRange.lowerBound / size)
        let highest = min(zoomRange.upperBound, zoomedSizeRange.upperBound / size)
        return clamp(zoom, lowest...highest)
    }

    static func gridSize(width: Double, height: Double, cellWidth: Double, cellHeight: Double) -> (cols: Int, rows: Int) {
        (max(minimumCols, Int(width / cellWidth)), max(minimumRows, Int(height / cellHeight)))
    }

    static func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, value))
    }
}

/// What VoiceOver hasn't heard yet: the lines that are new since the screen was last looked at.
struct CompanionTerminalOutputTracker: Sendable {
    /// Quiet time before new output is read, and the least time between two announcements.
    static let settle: TimeInterval = 1
    static let interval: TimeInterval = 3
    /// Only the end of the output is compared, however long the scrollback is.
    static let window = 200

    private var previous: [String]?

    /// How long to wait before looking at new output, `since` seconds after the last announcement.
    static func delay(since: TimeInterval?) -> TimeInterval {
        // Negative when the clock was set back; that must not hold the announcement up past one interval.
        max(settle, interval - max(0, since ?? interval))
    }

    /// The longest to wait for VoiceOver to report that it finished, before the next announcement may go.
    static func speechTimeout(characters: Int) -> TimeInterval {
        min(30, 3 + Double(characters) / 10)
    }

    mutating func reset() { previous = nil }

    /// Looks at the output now and returns a short announcement for what's new, or nil. The first look only records
    /// where things stand. `typing` leaves out the person's own input being echoed on the line they're typing.
    mutating func observe(_ lines: [String], typing: Bool = false) -> String? {
        let current = Self.tail(lines)
        defer { previous = current }
        guard let previous else { return nil }
        var added: [String] = [], removed: [String] = []
        for change in current.difference(from: previous) {
            switch change {
            case .insert(_, let line, _): if Self.isMeaningful(line) { added.append(line) }
            case .remove(_, let line, _): if !line.isEmpty { removed.append(line) }
            }
        }
        if typing, added.count == 1, removed.contains(where: { added[0].hasPrefix($0) || $0.hasPrefix(added[0]) }) { return nil }
        guard !added.isEmpty else { return nil }
        return Self.spoken(added, lines: 4, characters: 300)
    }

    /// For "Read latest output": the end of what's there now, so a later prompt or status line never hides a result.
    static func latestOutput(_ lines: [String]) -> String? {
        let meaningful = tail(lines).filter(isMeaningful)
        return meaningful.isEmpty ? nil : spoken(meaningful, lines: 20, characters: 2_000)
    }

    private static func tail(_ lines: [String]) -> [String] {
        var lines = lines.suffix(window).map { line in
            var line = Substring(line)
            while line.last?.isWhitespace == true { line = line.dropLast() }
            return String(line)
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }

    /// Blank lines, rules and box borders say nothing aloud.
    private static func isMeaningful(_ line: String) -> Bool {
        line.contains { $0.isLetter || $0.isNumber }
    }

    private static func spoken(_ added: [String], lines: Int, characters: Int) -> String {
        String(added.suffix(lines).joined(separator: "\n").suffix(characters))
    }
}

extension CompanionTerminalScreen {
    /// Announcements compare the tail including history. After a clear, "Read latest output"
    /// reads only the live grid until the cursor reaches the bottom again.
    var speechLines: (all: [String], latest: [String]) {
        let (lines, visible) = plainLines(limit: CompanionTerminalOutputTracker.window)
        return cursorRow == rows - 1 ? (lines, lines) : (lines, Array(lines.suffix(visible)))
    }
}
