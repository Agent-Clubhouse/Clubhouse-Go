import Foundation
import CoreFoundation

/// Rendering budgets only. The original received string always remains available as Source.
nonisolated enum CompanionStructuredPreviewError: Error, LocalizedError {
    case limit, malformed(String)
    var errorDescription: String? {
        switch self {
        case .limit: "This preview exceeds the rendering limit. Use Source or open it on your computer."
        case .malformed(let format): "This is not a complete, valid \(format) document. Use Source to inspect the received text."
        }
    }
}

nonisolated struct CompanionCSVPreview: Sendable {
    static let maximumSourceBytes = 512 * 1024
    static let maximumRows = 1000
    static let maximumColumns = 128
    static let maximumCells = 20_000
    let rows: [[String]]
    let limited: Bool

    /// RFC 4180 quoting, CRLF and quoted newlines. Cells are literal strings, never spreadsheet formulas.
    init(_ source: String, checkCancellation: () throws -> Void = {}) throws {
        guard source.utf8.count <= Self.maximumSourceBytes else { throw CompanionStructuredPreviewError.limit }
        let bytes = Array(source.utf8)
        var rows: [[String]] = [], row: [String] = [], field: [UInt8] = []
        var quoted = false, closedQuote = false, index = 0, cells = 0, limited = false
        func finishField() throws {
            guard row.count < Self.maximumColumns, cells < Self.maximumCells else { throw CompanionStructuredPreviewError.limit }
            row.append(String(decoding: field, as: UTF8.self)); field.removeAll(keepingCapacity: true)
            closedQuote = false; cells += 1
        }
        while index < bytes.count {
            if index % 1024 == 0 { try checkCancellation() }
            let byte = bytes[index]
            if quoted {
                if byte == 34 {
                    if index + 1 < bytes.count, bytes[index + 1] == 34 { field.append(34); index += 1 }
                    else { quoted = false; closedQuote = true }
                } else { field.append(byte) }
            } else if byte == 34 {
                guard field.isEmpty, !closedQuote else { throw CompanionStructuredPreviewError.malformed("CSV") }
                quoted = true
            } else if byte == 44 {
                try finishField()
            } else if byte == 10 || byte == 13 {
                try finishField(); rows.append(row); row.removeAll(keepingCapacity: true)
                if byte == 13, index + 1 < bytes.count, bytes[index + 1] == 10 { index += 1 }
                if rows.count >= Self.maximumRows || cells >= Self.maximumCells { limited = index + 1 < bytes.count; break }
            } else {
                guard !closedQuote else { throw CompanionStructuredPreviewError.malformed("CSV") }
                field.append(byte)
            }
            index += 1
        }
        if !limited {
            guard !quoted else { throw CompanionStructuredPreviewError.malformed("CSV") }
            if !field.isEmpty || !row.isEmpty || closedQuote { try finishField(); rows.append(row) }
        }
        self.rows = rows; self.limited = limited
    }
}

nonisolated struct CompanionJSONPreview: Sendable {
    struct Node: Identifiable, Sendable {
        let id: Int
        let label: String
        let children: [Node]?
    }
    static let maximumSourceBytes = 512 * 1024
    static let maximumNodes = 10_000
    static let maximumDepth = 64
    let root: Node
    let pretty: String

    init(_ source: String, checkCancellation: () throws -> Void = {}) throws {
        guard source.utf8.count <= Self.maximumSourceBytes else { throw CompanionStructuredPreviewError.limit }
        // Bound nesting before Foundation allocates a tree. Brackets inside strings are ignored.
        var depth = 0, quoted = false, escaped = false
        var previous: UInt8?
        for (index, byte) in source.utf8.enumerated() {
            if index % 1024 == 0 { try checkCancellation() }
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
            } else if byte == 34 { quoted = true }
            else if byte == 91 || byte == 123 {
                depth += 1
                guard depth <= Self.maximumDepth else { throw CompanionStructuredPreviewError.limit }
            } else if byte == 93 || byte == 125 {
                // Foundation accepts trailing commas; Preview requires a complete strict JSON document.
                guard previous != 44 else { throw CompanionStructuredPreviewError.malformed("JSON") }
                depth -= 1
            }
            if !quoted, ![9, 10, 13, 32].contains(byte) { previous = byte }
        }
        let value: Any
        do { value = try JSONSerialization.jsonObject(with: Data(source.utf8), options: [.fragmentsAllowed]) }
        catch { throw CompanionStructuredPreviewError.malformed("JSON") }
        var count = 0
        func node(_ value: Any, key: String?) throws -> Node {
            try checkCancellation()
            count += 1
            guard count <= Self.maximumNodes else { throw CompanionStructuredPreviewError.limit }
            let id = count
            let prefix = key.map { "\($0): " } ?? ""
            if let object = value as? [String: Any] {
                return .init(id: id, label: "\(prefix){\(object.count) fields}", children: try object.keys.sorted().map { try node(object[$0]!, key: $0) })
            }
            if let array = value as? [Any] {
                return .init(id: id, label: "\(prefix)[\(array.count) items]", children: try array.enumerated().map { try node($0.element, key: "[\($0.offset)]") })
            }
            let text: String
            if let string = value as? String {
                let data = try JSONSerialization.data(withJSONObject: string, options: [.fragmentsAllowed])
                text = String(decoding: data, as: UTF8.self)
            } else if let number = value as? NSNumber {
                text = CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue
            } else { text = "null" }
            return .init(id: id, label: prefix + text, children: nil)
        }
        root = try node(value, key: nil)
        pretty = String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]), as: UTF8.self)
    }
}

nonisolated enum CompanionSyntaxPreview {
    enum Kind: Sendable { case string, comment, keyword, number }
    struct Token: Sendable { var range: NSRange; var kind: Kind }
    static let extensions: Set<String> = ["swift", "js", "jsx", "ts", "tsx", "py", "rb", "go", "rs", "c", "h", "cpp", "hpp", "cs", "java", "kt", "sh", "bash", "zsh", "json", "yaml", "yml", "toml", "css", "sql"]
    static func tokens(_ source: String, maximumDuration: Duration = .milliseconds(1500), checkCancellation: () throws -> Void = {}) throws -> [Token] {
        let clock = ContinuousClock() // synchronous time budget; nothing waits
        let deadline = clock.now.advanced(by: maximumDuration)
        guard source.utf8.count <= 512 * 1024 else { throw CompanionStructuredPreviewError.limit }
        let pattern = #""(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|/\*[\s\S]*?\*/|//[^\r\n]*|#[^\r\n]*|--[^\r\n]*|\b(?:class|struct|enum|func|function|let|var|const|if|else|for|while|return|import|from|public|private|static|async|await|try|catch|throw|throws|true|false|null|nil|def|in|switch|case|break|continue|guard|type|interface|export|package|select|SELECT|FROM|WHERE)\b|\b[0-9]+(?:\.[0-9]+)?\b"#
        try checkCancellation()
        guard clock.now < deadline else { return [] }
        let regex = try NSRegularExpression(pattern: pattern)
        var result: [Token] = []
        let text = source as NSString
        var cancelled: Error?
        var exceededBudget = false
        // Progress callbacks also run during long unsuccessful matches, before there is a token.
        // Foundation on Linux declares this callback escaping. Enumeration is
        // synchronous, so the temporary escape ends before this scope returns.
        withoutActuallyEscaping(checkCancellation) { checkCancellation in
            regex.enumerateMatches(in: source, options: [.reportProgress], range: NSRange(location: 0, length: text.length)) { match, _, stop in
                do { try checkCancellation() } catch { cancelled = error; stop.pointee = true; return }
                guard clock.now < deadline else { exceededBudget = true; stop.pointee = true; return }
                guard let match else { return }
                guard result.count < 12_000 else { stop.pointee = true; return }
                let token = text.substring(with: match.range)
                let kind: Kind = token.hasPrefix("\"") || token.hasPrefix("'") ? .string :
                    token.hasPrefix("/") || token.hasPrefix("#") || token.hasPrefix("--") ? .comment :
                    token.first?.isNumber == true ? .number : .keyword
                result.append(.init(range: match.range, kind: kind))
            }
        }
        if let cancelled { throw cancelled }
        // A deadline is a presentation downgrade, not a content error. Discard partial colors.
        guard !exceededBudget, clock.now < deadline else { return [] }
        return result
    }
}
