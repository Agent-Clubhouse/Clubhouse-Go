import Foundation

nonisolated extension CompanionContentReference {
    /// Compiled once for the constant pattern rather than on every reference scan (#1205).
    private static let markdownLineTargetRegex = try? NSRegularExpression(
        pattern: #"^(.+\.(?:md|markdown|mdx))(?::([1-9][0-9]*)(?::[1-9][0-9]*)?|#L([1-9][0-9]*)(?:-L[1-9][0-9]*)?)$"#,
        options: .caseInsensitive
    )

    /// Explicit line targets are local presentation metadata, not an addition to the desktop contract.
    var markdownLineTarget: (reference: Self, line: Int)? {
        let value: String
        switch self { case .file(let path), .link(let path): value = path; default: return nil }
        guard let regex = Self.markdownLineTargetRegex,
              let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              let pathRange = Range(match.range(at: 1), in: value),
              let lineRange = Range(match.range(at: match.range(at: 2).location == NSNotFound ? 3 : 2), in: value),
              let line = Int(value[lineRange]) else { return nil }
        let path = String(value[pathRange])
        switch self {
        case .file: return (.file(path), line)
        case .link: return (.link(path), line)
        default: return nil
        }
    }
}
