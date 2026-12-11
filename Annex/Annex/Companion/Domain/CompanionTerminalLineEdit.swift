import Foundation

/// A splice of terminal lines: `old` lines of what is shown become `new` lines of the next screen. Applying only
/// these leaves the rest of the scrollback laid out as it is (#840).
nonisolated struct CompanionTerminalLineEdit: Equatable, Sendable {
    /// Indices into the shown lines as they are when this edit applies, after any edit before it.
    var old: Range<Int>
    var new: Range<Int>

    /// Lines trimmed off the top of a full scrollback, then the one span that differs.
    static func edits<Line: Equatable>(from shown: [Line], to next: [Line]) -> [Self] {
        guard shown != next else { return [] }
        var dropped = 0
        // Several matching lines, so a repeated blank line does not read as a scroll.
        let probe = min(4, next.count)
        if probe > 0, shown.first != next.first, shown.count > probe,
           let found = (1...(shown.count - probe)).first(where: { shown[$0..<($0 + probe)] == next[0..<probe] }) {
            dropped = found
        }
        let rest = shown[dropped...]
        let prefix = zip(rest, next).prefix { $0 == $1 }.count
        let suffix = zip(rest.dropFirst(prefix).reversed(), next.dropFirst(prefix).reversed()).prefix { $0 == $1 }.count
        var edits: [Self] = []
        if dropped > 0 { edits.append(.init(old: 0..<dropped, new: 0..<0)) }
        let old = prefix..<(rest.count - suffix), new = prefix..<(next.count - suffix)
        if !old.isEmpty || !new.isEmpty { edits.append(.init(old: old, new: new)) }
        return edits
    }
}
