import Foundation
import CoreFoundation

nonisolated enum CompanionFilePreview {
    /// Follow CompanionFileExport's payload choice without allocating a second copy of the text.
    static func canOfferExport(_ content: CompanionContent, sourceMatches: Bool) -> Bool {
        guard sourceMatches, !content.tooLarge, !content.truncated, content.folder == nil,
              content.kind != "folder" else { return false }
        let count: Int
        switch content.kind {
        case "audio", "video":
            return (try? CompanionMediaPreview.payload(content)) != nil
        case "image", "pdf":
            count = content.bytes?.count ?? 0
        default:
            if let text = content.text, content.kind == "text" || content.bytes == nil {
                count = text.utf8.count
            } else {
                count = content.bytes?.count ?? 0
            }
        }
        guard (1...CompanionContent.maximumPreviewBytes).contains(count) else { return false }
        if let size = content.size, size >= 0 { return size == count }
        return true
    }

    static func mediaSummary(_ payload: CompanionMediaPreview.Payload) -> String {
        "\(payload.fileExtension.uppercased()) · \(CompanionContent.byteLabel(payload.bytes.count))"
    }

    #if canImport(ImageIO)
    static func shouldDisableInteractiveDismiss(imageZoomScale: Double, htmlZoomScale: Double) -> Bool {
        imageZoomScale > CompanionImageZoomMath.zoomedThreshold || CompanionHTMLZoom.shouldDisableInteractiveDismiss(htmlZoomScale)
    }
    #endif
}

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
    enum Delimiter: UInt8, Sendable {
        case comma = 44
        case tab = 9
    }

    static let maximumSourceBytes = 512 * 1024
    static let maximumRows = 1000
    static let maximumColumns = 128
    static let maximumCells = 20_000
    let rows: [[String]]
    let limited: Bool
    let delimiter: Delimiter

    static func delimiter(forExtension ext: String) -> Delimiter? {
        switch ext.lowercased() {
        case "csv": .comma
        case "tsv": .tab
        default: nil
        }
    }

    /// RFC 4180 quoting, CRLF and quoted newlines. Cells are literal strings, never spreadsheet formulas.
    init(_ source: String, delimiter: Delimiter = .comma, checkCancellation: () throws -> Void = {}) throws {
        guard source.utf8.count <= Self.maximumSourceBytes else { throw CompanionStructuredPreviewError.limit }
        let formatName = delimiter == .tab ? "TSV" : "CSV"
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
                guard field.isEmpty, !closedQuote else { throw CompanionStructuredPreviewError.malformed(formatName) }
                quoted = true
            } else if byte == delimiter.rawValue {
                try finishField()
            } else if byte == 10 || byte == 13 {
                try finishField(); rows.append(row); row.removeAll(keepingCapacity: true)
                if byte == 13, index + 1 < bytes.count, bytes[index + 1] == 10 { index += 1 }
                if rows.count >= Self.maximumRows || cells >= Self.maximumCells { limited = index + 1 < bytes.count; break }
            } else {
                guard !closedQuote else { throw CompanionStructuredPreviewError.malformed(formatName) }
                field.append(byte)
            }
            index += 1
        }
        if !limited {
            guard !quoted else { throw CompanionStructuredPreviewError.malformed(formatName) }
            if !field.isEmpty || !row.isEmpty || closedQuote { try finishField(); rows.append(row) }
        }
        self.rows = rows; self.limited = limited; self.delimiter = delimiter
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
    static let maximumFullExpandNodes = 500
    let root: Node
    let pretty: String
    let nodeCount: Int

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
        nodeCount = count
        pretty = String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]), as: UTF8.self)
    }
}

nonisolated enum CompanionSyntaxPreview {
    enum Kind: Sendable, Equatable {
        case string, comment, keyword, number
        case diffAddition, diffDeletion, diffHunk, diffMeta
    }
    struct Token: Sendable, Equatable { var range: NSRange; var kind: Kind }
    static let maximumSourceBytes = 512 * 1024
    static let maximumTokens = 12_000
    static let extensions: Set<String> = [
        "swift", "js", "jsx", "ts", "tsx", "py", "rb", "go", "rs", "c", "h", "cpp", "hpp",
        "cs", "java", "kt", "sh", "bash", "zsh", "json", "yaml", "yml", "toml", "css", "sql",
        "tsv", "diff", "patch", "xml", "plist", "ini", "env", "graphql", "proto", "log",
        "scss", "html", "htm", "vue", "svelte", "makefile", "dockerfile"
    ]

    static func isSupportedFileName(_ name: String) -> Bool {
        let leaf = (name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent.lowercased()
        if leaf == "makefile" || leaf == "dockerfile" { return true }
        let ext = (leaf as NSString).pathExtension
        return extensions.contains(ext) || CompanionCSVPreview.delimiter(forExtension: ext) != nil
    }

    private static let diffGitPrefix: [UInt16] = Array("diff --git".utf16)
    private static let indexPrefix: [UInt16] = Array("index ".utf16)

    static func isDiffExtension(_ ext: String) -> Bool {
        let lower = ext.lowercased()
        return lower == "diff" || lower == "patch"
    }

    static func tokens(
        _ source: String,
        fileExtension: String = "",
        maximumDuration: Duration = .milliseconds(1500),
        checkCancellation: () throws -> Void = {}
    ) throws -> [Token] {
        if isDiffExtension(fileExtension) {
            return try diffTokens(source, maximumDuration: maximumDuration, checkCancellation: checkCancellation)
        }
        let clock = ContinuousClock() // synchronous time budget; nothing waits
        let deadline = clock.now.advanced(by: maximumDuration)
        guard source.utf8.count <= maximumSourceBytes else { throw CompanionStructuredPreviewError.limit }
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
                guard result.count < maximumTokens else { stop.pointee = true; return }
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

    private static func diffTokens(
        _ source: String,
        maximumDuration: Duration,
        checkCancellation: () throws -> Void
    ) throws -> [Token] {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: maximumDuration)
        guard source.utf8.count <= maximumSourceBytes else { throw CompanionStructuredPreviewError.limit }
        try checkCancellation()
        guard clock.now < deadline else { return [] }

        let units = Array(source.utf16)
        var result: [Token] = []
        var index = 0
        var lineIndex = 0
        while index < units.count {
            if lineIndex & 63 == 0 {
                try checkCancellation()
                guard clock.now < deadline else { return [] }
            }
            let lineStart = index
            while index < units.count, units[index] != 10, units[index] != 13 {
                index += 1
            }
            let lineEnd = index
            if index < units.count {
                if units[index] == 13, index + 1 < units.count, units[index + 1] == 10 {
                    index += 2
                } else {
                    index += 1
                }
            }
            lineIndex += 1
            let length = lineEnd - lineStart
            guard length > 0 else { continue }
            if let kind = diffLineKind(units: units, start: lineStart, end: lineEnd) {
                guard result.count < maximumTokens else { break }
                result.append(.init(range: NSRange(location: lineStart, length: length), kind: kind))
            }
        }
        guard clock.now < deadline else { return [] }
        return result
    }

    private static func diffLineKind(units: [UInt16], start: Int, end: Int) -> Kind? {
        let length = end - start
        switch units[start] {
        case 43: // '+'
            if length >= 4, units[start + 1] == 43, units[start + 2] == 43,
               units[start + 3] == 32 || units[start + 3] == 9 {
                return .diffMeta
            }
            return .diffAddition
        case 45: // '-'
            if length >= 4, units[start + 1] == 45, units[start + 2] == 45,
               units[start + 3] == 32 || units[start + 3] == 9 {
                return .diffMeta
            }
            return .diffDeletion
        case 64: // '@'
            return length >= 2 && units[start + 1] == 64 ? .diffHunk : nil
        case 100: // 'd'
            return hasPrefix(diffGitPrefix, in: units, start: start, end: end) ? .diffMeta : nil
        case 105: // 'i'
            return hasPrefix(indexPrefix, in: units, start: start, end: end) ? .diffMeta : nil
        default:
            return nil
        }
    }

    private static func hasPrefix(_ prefix: [UInt16], in units: [UInt16], start: Int, end: Int) -> Bool {
        guard end - start >= prefix.count else { return false }
        for offset in prefix.indices where units[start + offset] != prefix[offset] {
            return false
        }
        return true
    }
}

nonisolated enum CompanionSourceFontScale: Sendable {
    static let defaultScale: Double = 1.0
    static let minimumScale: Double = 0.75
    static let maximumScale: Double = 1.75
    static let step: Double = 0.125
    static let minimumGutterWidth: Double = 48.0

    static func clamp(_ scale: Double) -> Double {
        guard scale.isFinite else { return defaultScale }
        return min(maximumScale, max(minimumScale, scale))
    }

    static func zoomIn(from scale: Double) -> Double {
        clamp((scale.isFinite ? scale : defaultScale) + step)
    }

    static func zoomOut(from scale: Double) -> Double {
        clamp((scale.isFinite ? scale : defaultScale) - step)
    }

    static func canZoomIn(from scale: Double) -> Bool {
        clamp(scale) < maximumScale
    }

    static func canZoomOut(from scale: Double) -> Bool {
        clamp(scale) > minimumScale
    }

    static func fontSize(base: Double, scale: Double) -> Double {
        let safeBase = (base.isFinite && base > 0) ? base : 16.0
        return safeBase * clamp(scale)
    }

    static func gutterFontSize(for codeFontSize: Double) -> Double {
        let safeSize = (codeFontSize.isFinite && codeFontSize > 0) ? codeFontSize : 16.0
        return max(10.0, min(22.0, (safeSize * 0.7).rounded()))
    }

    static func gutterWidth(lineCount: Int, fontSize: Double) -> Double {
        let digits = max(3, String(max(1, lineCount)).count)
        let gutterFont = gutterFontSize(for: fontSize)
        return max(minimumGutterWidth, (Double(digits) * gutterFont * 0.68 + 16.0).rounded(.up))
    }

    static func percentLabel(for scale: Double) -> String {
        "\(Int((clamp(scale) * 100.0).rounded()))%"
    }
}
