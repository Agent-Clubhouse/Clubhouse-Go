import Foundation

/// Pure-Swift, bounded, linear-time converter from pasted HTML or RTF into safe GFM Markdown.
///
/// Designed for chat composer paste: never touches UIKit/WebKit/AppKit or `NSAttributedString`,
/// performs zero remote loads, enforces strict byte and nesting bounds, restricts links to
/// `http:`, `https:`, and `mailto:`, and returns `nil` when plain text should be preserved untouched
/// (such as plain prose, IDE/Terminal syntax-highlighted code, or user-authored Markdown).
nonisolated enum CompanionRichTextPaste {
    static let maxInputBytes = 256 * 1024
    static let maxNestingDepth = 64
    static let maxNodeCount = 65_536
    static let maxOutputBytes = 1024 * 1024

    /// Converts pasteboard rich payloads into Markdown, preferring HTML over RTF.
    /// When `plainText` is provided, returns `nil` if no semantic rich conversion should override it.
    /// When `plainText` is `nil` (HTML-only or RTF-only pasteboard) and input is valid & within bounds,
    /// returns converted Markdown or pure-Swift extracted plain text so valid small pastes are never dropped.
    static func markdown(htmlData: Data?, rtfData: Data?, plainText: String? = nil) -> String? {
        if let htmlData, !htmlData.isEmpty {
            guard htmlData.count <= maxInputBytes else { return nil }
            if let html = decodeHTMLString(from: htmlData),
               let converted = markdown(fromHTML: html, plainText: plainText) {
                return converted
            }
        }
        if let rtfData, !rtfData.isEmpty {
            guard rtfData.count <= maxInputBytes else { return nil }
            if let converted = markdown(fromRTF: rtfData, plainText: plainText) {
                return converted
            }
        }
        return nil
    }

    /// Extracts clean bounded plain text from HTML or RTF without invoking WebKit/`NSAttributedString`.
    /// Used by "Paste and Match Style" when explicit plain text is absent on the pasteboard.
    static func plainText(htmlData: Data?, rtfData: Data?, plainText: String? = nil) -> String? {
        if let plainText, !plainText.isEmpty { return plainText }
        if let htmlData, !htmlData.isEmpty {
            guard htmlData.count <= maxInputBytes else { return nil }
            if let html = decodeHTMLString(from: htmlData),
               let extracted = self.plainText(fromHTML: html) {
                return extracted
            }
        }
        if let rtfData, !rtfData.isEmpty {
            guard rtfData.count <= maxInputBytes else { return nil }
            if let extracted = self.plainText(fromRTF: rtfData) {
                return extracted
            }
        }
        return nil
    }

    /// Extracts clean bounded plain text from an HTML string, or returns `nil` if oversize/empty/unparseable.
    static func plainText(fromHTML html: String) -> String? {
        guard !html.isEmpty, html.utf8.count <= maxInputBytes else { return nil }
        let withoutBOM = html.hasPrefix("\u{FEFF}") ? String(html.dropFirst()) : html
        let cleaned = stripCFHTMLPreamble(withoutBOM)
        guard let document = HTMLParser.parse(cleaned) else { return nil }
        guard let rendered = HTMLRenderer.render(document) else { return nil }
        let trimmed = trimDocumentWhitespace(rendered.plainText)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxOutputBytes else { return nil }
        return trimmed
    }

    /// Extracts clean bounded plain text from RTF data, or returns `nil` if oversize/malformed/empty.
    static func plainText(fromRTF rtfData: Data) -> String? {
        guard !rtfData.isEmpty, rtfData.count <= maxInputBytes else { return nil }
        guard let rendered = RTFConverter.convert(Array(rtfData)) else { return nil }
        let trimmed = trimDocumentWhitespace(rendered.plainText)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxOutputBytes else { return nil }
        return trimmed
    }

    /// Convenience overload for extracting plain text from an RTF string.
    static func plainText(fromRTF rtf: String) -> String? {
        guard !rtf.isEmpty, rtf.utf8.count <= maxInputBytes else { return nil }
        return plainText(fromRTF: Data(rtf.utf8))
    }

    /// Converts an HTML string into safe Markdown, or returns `nil` to fall back to `plainText`.
    static func markdown(fromHTML html: String, plainText: String? = nil) -> String? {
        guard !html.isEmpty, html.utf8.count <= maxInputBytes else { return nil }
        let withoutBOM = html.hasPrefix("\u{FEFF}") ? String(html.dropFirst()) : html
        let cleaned = stripCFHTMLPreamble(withoutBOM)
        guard let document = HTMLParser.parse(cleaned) else { return nil }
        guard let rendered = HTMLRenderer.render(document) else { return nil }
        return finalize(rendered, plainText: plainText)
    }

    /// Converts RTF data into safe Markdown, or returns `nil` to fall back to `plainText`.
    static func markdown(fromRTF rtfData: Data, plainText: String? = nil) -> String? {
        guard !rtfData.isEmpty, rtfData.count <= maxInputBytes else { return nil }
        guard let rendered = RTFConverter.convert(Array(rtfData)) else { return nil }
        return finalize(rendered, plainText: plainText)
    }

    /// Convenience overload for RTF strings.
    static func markdown(fromRTF rtf: String, plainText: String? = nil) -> String? {
        guard !rtf.isEmpty, rtf.utf8.count <= maxInputBytes else { return nil }
        return markdown(fromRTF: Data(rtf.utf8), plainText: plainText)
    }

    // MARK: - Finalization & Input Decoding

    private static func finalize(_ rendered: RenderedOutput, plainText: String?) -> String? {
        if rendered.hasSemanticFormatting {
            let trimmed = trimDocumentWhitespace(rendered.markdown)
            guard !trimmed.isEmpty, trimmed.utf8.count <= maxOutputBytes else { return nil }
            if let plainText {
                let normalizedPlain = normalizeLineEndings(plainText).trimmingCharacters(in: .whitespacesAndNewlines)
                if normalizedPlain == trimmed { return nil }
            }
            return trimmed
        }
        // Unformatted or raw-code rich payload: preserve caller's `plainText` verbatim if present;
        // if no `plainText` exists (HTML-only or RTF-only pasteboard), return pure-Swift extracted text.
        guard plainText == nil else { return nil }
        let trimmed = trimDocumentWhitespace(rendered.plainText)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxOutputBytes else { return nil }
        return trimmed
    }

    private static func decodeHTMLString(from data: Data) -> String? {
        let bytes = Array(data)
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            return String(decoding: bytes[3...], as: UTF8.self)
        }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
            return String(data: Data(bytes[2...]), encoding: .utf16LittleEndian)
        }
        if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
            return String(data: Data(bytes[2...]), encoding: .utf16BigEndian)
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        // Deterministic CP1252 / Latin-1 fallback for legacy clipboard HTML.
        var result = String()
        result.reserveCapacity(bytes.count)
        for byte in bytes {
            result.unicodeScalars.append(cp1252Scalar(byte))
        }
        return result
    }

    /// Strips Windows `CF_HTML` clipboard preamble (`Version:0.9\r\nStartHTML:...\r\n...`)
    /// so header metadata never leaks as text before `<html>` or `<!--StartFragment-->`.
    private static func stripCFHTMLPreamble(_ html: String) -> String {
        let bytes = Array(html.utf8)
        var i = 0
        while i < bytes.count && isASCIIWhitespace(bytes[i]) { i += 1 }
        let versionPrefix = Array("version:".utf8)
        guard i + versionPrefix.count <= bytes.count else { return html }
        for offset in 0..<versionPrefix.count {
            if lowercaseASCII(bytes[i + offset]) != versionPrefix[offset] { return html }
        }
        var sawCFHeader = false
        var lineStart = i
        while lineStart < bytes.count {
            var lineEnd = lineStart
            while lineEnd < bytes.count && bytes[lineEnd] != 10 && bytes[lineEnd] != 13 {
                lineEnd += 1
            }
            var trimmedStart = lineStart
            while trimmedStart < lineEnd && (bytes[trimmedStart] == 32 || bytes[trimmedStart] == 9) {
                trimmedStart += 1
            }
            if trimmedStart < lineEnd && bytes[trimmedStart] == 60 { // '<'
                return sawCFHeader ? String(decoding: bytes[trimmedStart...], as: UTF8.self) : html
            }
            let line = String(decoding: bytes[trimmedStart..<lineEnd], as: UTF8.self).lowercased()
            if line.hasPrefix("starthtml:") || line.hasPrefix("endhtml:") ||
               line.hasPrefix("startfragment:") || line.hasPrefix("endfragment:") ||
               line.hasPrefix("sourceurl:") {
                sawCFHeader = true
            } else if !line.hasPrefix("version:") && !line.isEmpty {
                return html
            }
            var next = lineEnd
            if next < bytes.count && bytes[next] == 13 { next += 1 }
            if next < bytes.count && bytes[next] == 10 { next += 1 }
            lineStart = next
        }
        return html
    }

    private static func normalizeLineEndings(_ text: String) -> String {
        var result = String()
        result.reserveCapacity(text.utf8.count)
        var prevCR = false
        for scalar in text.unicodeScalars {
            if scalar == "\r" {
                result.unicodeScalars.append("\n")
                prevCR = true
            } else if scalar == "\n" {
                if !prevCR { result.unicodeScalars.append("\n") }
                prevCR = false
            } else {
                result.unicodeScalars.append(scalar)
                prevCR = false
            }
        }
        return result
    }

    private static func trimDocumentWhitespace(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var start = 0
        var end = lines.count
        while start < end && lines[start].allSatisfy({ $0 == " " || $0 == "\t" }) {
            start += 1
        }
        while end > start && lines[end - 1].allSatisfy({ $0 == " " || $0 == "\t" }) {
            end -= 1
        }
        guard start < end else { return "" }
        return lines[start..<end].joined(separator: "\n")
    }

    // MARK: - Safe Link Validation & Formatting

    /// Validates a link destination strictly to `http:`, `https:`, or `mailto:`.
    /// Rejects control characters, embedded whitespace in the scheme, protocol-relative URLs,
    /// relative paths, and all other schemes (`javascript:`, `data:`, `vbscript:`, `file:`, `tel:`, etc.).
    static func safeLinkDestination(_ raw: String) -> String? {
        let trimmed = trimASCIIWhitespace(raw)
        guard !trimmed.isEmpty else { return nil }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v <= 0x1F || v == 0x7F { return nil }
        }
        if trimmed.hasPrefix("//") || trimmed.hasPrefix("/") || trimmed.hasPrefix("#") || trimmed.hasPrefix("?") || trimmed.hasPrefix(".") {
            return nil
        }
        guard let colon = trimmed.firstIndex(of: ":") else { return nil }
        let schemeSlice = trimmed[..<colon]
        guard !schemeSlice.isEmpty else { return nil }
        var scheme = String()
        scheme.reserveCapacity(schemeSlice.utf8.count)
        for byte in schemeSlice.utf8 {
            if byte >= 65 && byte <= 90 {
                scheme.append(Character(UnicodeScalar(byte + 32)))
            } else if byte >= 97 && byte <= 122 {
                scheme.append(Character(UnicodeScalar(byte)))
            } else {
                return nil
            }
        }
        let remainder = trimmed[trimmed.index(after: colon)...]
        switch scheme {
        case "http", "https":
            guard remainder.hasPrefix("//") else { return nil }
            let afterSlashes = remainder.dropFirst(2)
            guard !afterSlashes.isEmpty else { return nil }
            let hostEnd = afterSlashes.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterSlashes.endIndex
            let host = afterSlashes[..<hostEnd]
            guard !host.isEmpty, !host.contains(where: { $0 == " " || $0 == "\t" }) else { return nil }
        case "mailto":
            guard !remainder.isEmpty, !trimASCIIWhitespace(String(remainder)).isEmpty else { return nil }
        default:
            return nil
        }
        return encodeMarkdownDestination(trimmed)
    }

    private static func encodeMarkdownDestination(_ url: String) -> String {
        var result = String()
        result.reserveCapacity(url.utf8.count + 8)
        for scalar in url.unicodeScalars {
            switch scalar {
            case " ": result.append("%20")
            case "(": result.append("%28")
            case ")": result.append("%29")
            case "<": result.append("%3C")
            case ">": result.append("%3E")
            case "\"": result.append("%22")
            case "\\": result.append("%5C")
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func escapeLinkLabelText(_ raw: String) -> String {
        var result = String()
        result.reserveCapacity(raw.utf8.count + 4)
        for ch in raw {
            switch ch {
            case "\\", "[", "]", "`":
                result.append("\\")
                result.append(ch)
            default:
                result.append(ch)
            }
        }
        return result
    }

    // MARK: - Shared Helpers (Markdown Code, Lists, CSS, Character Maps)

    private struct RenderedOutput {
        var markdown: String
        var plainText: String
        var hasSemanticFormatting: Bool
    }

    private enum ListMarkerKind: Equatable {
        case unordered
        case ordered(Int?)
    }

    private static func classifyListMarker(_ raw: String) -> ListMarkerKind {
        let trimmed = raw
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unordered }
        let scalars = Array(trimmed.unicodeScalars)
        guard let last = scalars.last, last == "." || last == ")" else {
            return .unordered
        }
        let body = scalars.dropLast()
        guard !body.isEmpty else { return .unordered }
        // Numeric: 1. / 2) / 10.
        if body.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) {
            let digits = String(String.UnicodeScalarView(body))
            if let num = Int(digits), num >= 0, num <= 999_999 {
                return .ordered(num)
            }
            return .ordered(nil)
        }
        // Single ASCII letter: a. / b) / A.
        if body.count == 1, let first = body.first,
           (first.value >= 65 && first.value <= 90) || (first.value >= 97 && first.value <= 122) {
            return .ordered(nil)
        }
        // Short Roman numerals: i. / ii. / iv) / XII.
        if body.count <= 6, body.allSatisfy({
            let v = $0.value
            return v == 73 || v == 86 || v == 88 || v == 76 || v == 67 ||
                   v == 105 || v == 118 || v == 120 || v == 108 || v == 99
        }) {
            return .ordered(nil)
        }
        return .unordered
    }

    private static func formatInlineCode(_ text: String) -> String {
        var maxRun = 0
        var currentRun = 0
        for ch in text {
            if ch == "`" {
                currentRun += 1
                if currentRun > maxRun { maxRun = currentRun }
            } else {
                currentRun = 0
            }
        }
        let fence = String(repeating: "`", count: maxRun + 1)
        let needsPadding = text.hasPrefix("`") || text.hasSuffix("`") ||
            (text.hasPrefix(" ") && text.hasSuffix(" ") && !text.allSatisfy { $0 == " " })
        if needsPadding {
            return "\(fence) \(text) \(fence)"
        }
        return "\(fence)\(text)\(fence)"
    }

    private static func formatFencedCodeBlock(_ code: String, language: String?) -> String {
        var normalized = normalizeLineEndings(code)
            .replacingOccurrences(of: "\u{00A0}", with: " ")
        if normalized.hasPrefix("\n") { normalized.removeFirst() }
        if normalized.hasSuffix("\n") { normalized.removeLast() }

        var maxRun = 0
        var currentRun = 0
        for ch in normalized {
            if ch == "`" {
                currentRun += 1
                if currentRun > maxRun { maxRun = currentRun }
            } else {
                currentRun = 0
            }
        }
        let fence = String(repeating: "`", count: max(3, maxRun + 1))
        let lang = language.flatMap(sanitizeCodeLanguage) ?? ""
        if normalized.isEmpty {
            return "\(fence)\(lang)\n\(fence)"
        }
        return "\(fence)\(lang)\n\(normalized)\n\(fence)"
    }

    private static func sanitizeCodeLanguage(_ raw: String) -> String? {
        let trimmed = trimASCIIWhitespace(raw)
        guard !trimmed.isEmpty else { return nil }
        var out = String()
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            let allowed = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122) ||
                v == 43 || v == 45 || v == 46 || v == 95 || v == 35 // + - . _ #
            guard allowed else { break }
            out.unicodeScalars.append(scalar)
            if out.utf8.count >= 32 { break }
        }
        return out.isEmpty ? nil : out
    }

    private static func isMonospaceFontName(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        let exactOrSubstringFamilies = [
            "courier", "consolas", "menlo", "monaco", "inconsolata", "cascadia",
            "lucida console", "fixedsys", "terminal", "iosevka", "hack",
            "fira code", "firacode", "source code", "sourcecode", "meslo",
            "fantasque", "anonymous pro", "hermit", "pragmata"
        ]
        for token in lower.split(separator: ",") {
            let cleaned = token.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r\"'"))
            if cleaned.isEmpty { continue }
            if cleaned.contains("mono") && !cleaned.contains("monotype") {
                return true
            }
            if cleaned.hasSuffix(" code") || cleaned.hasSuffix("-code") {
                return true
            }
            if exactOrSubstringFamilies.contains(where: { cleaned.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static func trimASCIIWhitespace(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var start = 0
        var end = bytes.count
        while start < end && isASCIIWhitespace(bytes[start]) { start += 1 }
        while end > start && isASCIIWhitespace(bytes[end - 1]) { end -= 1 }
        if start == 0 && end == bytes.count { return text }
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 12 || byte == 13
    }

    private static func lowercaseASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 65 && byte <= 90) ? byte + 32 : byte
    }

    private static func headingLevel(fontSizePt: Double, allBold: Bool, bodySizePt: Double? = nil) -> Int? {
        if fontSizePt >= 24.0 || (fontSizePt >= 21.0 && allBold) { return 1 }
        if fontSizePt >= 18.0 && allBold { return 2 }
        if let body = bodySizePt, fontSizePt >= 20.0 && fontSizePt >= body + 4.0 { return 2 }
        if let body = bodySizePt, fontSizePt >= 15.0 && allBold && fontSizePt >= body + 2.0 { return 3 }
        return nil
    }

    // MARK: - Inline Run Formatting (Shared between HTML and RTF)

    private struct InlineFormat: Equatable {
        var bold: Bool = false
        var italic: Bool = false
        var strike: Bool = false
        var code: Bool = false
        var linkURL: String? = nil
    }

    private enum InlinePiece {
        case text(String, InlineFormat)
        case lineBreak
    }

    private static func renderInlinePieces(_ pieces: [InlinePiece], collapseWhitespace: Bool = true) -> String {
        // Step 1: normalize text and coalesce identical adjacent styles.
        var normalized: [InlinePiece] = []
        normalized.reserveCapacity(pieces.count)

        for piece in pieces {
            switch piece {
            case .lineBreak:
                // Trim trailing spaces before a hard line break.
                if case .text(var prev, let style)? = normalized.last, !style.code {
                    normalized.removeLast()
                    trimTrailingSpacesInPlace(&prev)
                    if !prev.isEmpty { normalized.append(.text(prev, style)) }
                }
                normalized.append(.lineBreak)
            case .text(let raw, let style):
                let cleaned: String
                if style.code {
                    cleaned = raw
                        .replacingOccurrences(of: "\u{00A0}", with: " ")
                        .replacingOccurrences(of: "\r\n", with: " ")
                        .replacingOccurrences(of: "\r", with: " ")
                        .replacingOccurrences(of: "\n", with: " ")
                } else if collapseWhitespace {
                    cleaned = collapseInlineWhitespace(raw)
                } else {
                    cleaned = raw.replacingOccurrences(of: "\u{00A0}", with: " ")
                }
                guard !cleaned.isEmpty else { continue }
                if case .text(var prev, let prevStyle)? = normalized.last, prevStyle == style {
                    normalized.removeLast()
                    if collapseWhitespace && !style.code && prev.hasSuffix(" ") && cleaned.hasPrefix(" ") {
                        prev.append(contentsOf: cleaned.dropFirst())
                    } else {
                        prev.append(cleaned)
                    }
                    normalized.append(.text(prev, style))
                } else {
                    var adjusted = cleaned
                    if collapseWhitespace && !style.code {
                        if normalized.isEmpty {
                            adjusted = dropLeadingSpaces(adjusted)
                        } else if case .lineBreak = normalized.last! {
                            adjusted = dropLeadingSpaces(adjusted)
                        } else if case .text(let prev, let prevStyle) = normalized.last!,
                                  !prevStyle.code, prev.hasSuffix(" "), adjusted.hasPrefix(" ") {
                            adjusted = String(adjusted.dropFirst())
                        }
                    }
                    guard !adjusted.isEmpty else { continue }
                    normalized.append(.text(adjusted, style))
                }
            }
        }

        // Trim trailing whitespace and trailing line breaks in O(n).
        while let last = normalized.last {
            switch last {
            case .lineBreak:
                normalized.removeLast()
            case .text(var text, let style) where !style.code:
                normalized.removeLast()
                trimTrailingSpacesInPlace(&text)
                if !text.isEmpty {
                    normalized.append(.text(text, style))
                    break
                }
            default:
                break
            }
            if case .text(let t, let s)? = normalized.last, s.code || !t.hasSuffix(" ") { break }
        }
        // Skip leading line breaks in O(n) via index offset (never O(n^2) `removeFirst()`).
        var index = 0
        while index < normalized.count, case .lineBreak = normalized[index] {
            index += 1
        }

        // Step 2: emit Markdown, grouping contiguous runs sharing a safe linkURL.
        var output = String()
        while index < normalized.count {
            switch normalized[index] {
            case .lineBreak:
                output.append("\n")
                index += 1
            case .text(_, let style) where style.linkURL != nil:
                let url = style.linkURL!
                var group: [(String, InlineFormat)] = []
                while index < normalized.count {
                    if case .text(let t, let s) = normalized[index], s.linkURL == url {
                        var innerStyle = s
                        innerStyle.linkURL = nil
                        group.append((t, innerStyle))
                        index += 1
                    } else {
                        break
                    }
                }
                emitLinkedGroup(group, url: url, into: &output)
            case .text(let text, let style):
                emitFormattedRun(text, style: style, into: &output)
                index += 1
            }
        }
        return output
    }

    private static func collapseInlineWhitespace(_ raw: String) -> String {
        var result = String()
        result.reserveCapacity(raw.utf8.count)
        var lastWasSpace = false
        for scalar in raw.unicodeScalars {
            if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar == "\u{000C}" || scalar == "\u{00A0}" {
                if !lastWasSpace {
                    result.append(" ")
                    lastWasSpace = true
                }
            } else {
                result.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
        }
        return result
    }

    private static func splitEdgeSpaces(_ text: String) -> (leading: String, core: String, trailing: String) {
        var start = text.startIndex
        var end = text.endIndex
        while start < end && text[start] == " " { start = text.index(after: start) }
        while end > start && text[text.index(before: end)] == " " { end = text.index(before: end) }
        return (String(text[..<start]), String(text[start..<end]), String(text[end...]))
    }

    private static func dropLeadingSpaces(_ text: String) -> String {
        guard text.hasPrefix(" ") else { return text }
        guard let firstNonSpace = text.firstIndex(where: { $0 != " " }) else { return "" }
        return String(text[firstNonSpace...])
    }

    private static func trimTrailingSpacesInPlace(_ text: inout String) {
        while text.hasSuffix(" ") { text.removeLast() }
    }

    private static func emitLinkedGroup(_ group: [(String, InlineFormat)], url: String, into output: inout String) {
        var inner = String()
        var plainCombined = String()
        var hasInnerFormatting = false
        for (text, style) in group {
            plainCombined.append(text)
            if style.bold || style.italic || style.strike || style.code { hasInnerFormatting = true }
            let safeText = style.code ? text : escapeLinkLabelText(text)
            emitFormattedRun(safeText, style: style, into: &inner)
        }
        let (leading, core, trailing) = splitEdgeSpaces(inner)
        guard !core.isEmpty else {
            output.append(leading)
            output.append(trailing)
            return
        }
        output.append(leading)
        let plainTrimmed = splitEdgeSpaces(plainCombined).core
        if !hasInnerFormatting && plainTrimmed == url {
            output.append(url)
        } else {
            output.append("[\(core)](\(url))")
        }
        output.append(trailing)
    }

    private static func emitFormattedRun(_ text: String, style: InlineFormat, into output: inout String) {
        if style.code {
            if !style.bold && !style.italic && !style.strike {
                let (leading, core, trailing) = splitEdgeSpaces(text)
                if core.isEmpty {
                    output.append(text)
                } else {
                    output.append(leading)
                    output.append(formatInlineCode(core))
                    output.append(trailing)
                }
                return
            }
        }

        let (leading, core, trailing) = splitEdgeSpaces(text)
        guard !core.isEmpty else {
            output.append(text)
            return
        }

        output.append(leading)
        var wrapped = style.code ? formatInlineCode(core) : core
        if style.strike {
            wrapped = "~~\(wrapped)~~"
        }
        if style.bold && style.italic {
            wrapped = "***\(wrapped)***"
        } else if style.bold {
            wrapped = "**\(wrapped)**"
        } else if style.italic {
            let useUnderscore = output.hasSuffix("*") && leading.isEmpty
            wrapped = useUnderscore ? "_\(wrapped)_" : "*\(wrapped)*"
        }
        output.append(wrapped)
        output.append(trailing)
    }

    // MARK: - Single-Pass HTML Entity Decoder

    private static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] != 38 { // '&'
                out.append(bytes[i])
                i += 1
                continue
            }
            // Scan up to 16 bytes for ';'
            var semi = i + 1
            let limit = min(bytes.count, i + 18)
            while semi < limit && bytes[semi] != 59 && bytes[semi] != 38 && !isASCIIWhitespace(bytes[semi]) {
                semi += 1
            }
            if semi < limit && bytes[semi] == 59 && semi > i + 1 {
                let body = bytes[(i + 1)..<semi]
                if let decoded = decodeEntityBody(body) {
                    out.append(contentsOf: decoded.utf8)
                    i = semi + 1
                    continue
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func decodeEntityBody(_ body: ArraySlice<UInt8>) -> String? {
        guard let first = body.first else { return nil }
        if first == 35 { // '#'
            let rest = body.dropFirst()
            guard let second = rest.first else { return nil }
            let codePoint: UInt32
            if second == 120 || second == 88 { // 'x' or 'X'
                let hex = rest.dropFirst()
                guard !hex.isEmpty, hex.count <= 6 else { return nil }
                var val: UInt32 = 0
                for b in hex {
                    guard let d = hexValue(b) else { return nil }
                    val = (val << 4) | UInt32(d)
                }
                codePoint = val
            } else {
                guard rest.count <= 7 else { return nil }
                var val: UInt32 = 0
                for b in rest {
                    guard b >= 48 && b <= 57 else { return nil }
                    val = val * 10 + UInt32(b - 48)
                }
                codePoint = val
            }
            // Reject NUL, surrogates, and out-of-range code points.
            if codePoint == 0 || codePoint > 0x10FFFF || (codePoint >= 0xD800 && codePoint <= 0xDFFF) {
                return nil
            }
            // HTML5 numeric reference mapping for Windows-1252 C1 range (0x80..0x9F).
            if codePoint >= 0x80 && codePoint <= 0x9F {
                return String(cp1252Scalar(UInt8(codePoint)))
            }
            guard let scalar = UnicodeScalar(codePoint) else { return nil }
            return String(scalar)
        }
        let name = String(decoding: body, as: UTF8.self)
        return namedEntities[name] ?? namedEntities[name.lowercased()]
    }

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "nbsp": "\u{00A0}", "ensp": " ", "emsp": " ", "thinsp": " ",
        "ndash": "–", "mdash": "—", "minus": "−",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”",
        "sbquo": "‚", "bdquo": "„", "laquo": "«", "raquo": "»",
        "hellip": "…", "bull": "•", "middot": "·", "sect": "§", "para": "¶",
        "copy": "©", "reg": "®", "trade": "™",
        "times": "×", "divide": "÷", "plusmn": "±", "deg": "°",
        "ne": "≠", "le": "≤", "ge": "≥", "infin": "∞", "approx": "≈",
        "larr": "←", "rarr": "→", "uarr": "↑", "darr": "↓", "harr": "↔",
        "euro": "€", "pound": "£", "yen": "¥", "cent": "¢",
        "frac12": "½", "frac14": "¼", "frac34": "¾",
        "tab": "\t", "newline": "\n", "shy": "", "zwnj": "", "zwj": ""
    ]

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        if byte >= 48 && byte <= 57 { return byte - 48 }
        if byte >= 65 && byte <= 70 { return byte - 55 }
        if byte >= 97 && byte <= 102 { return byte - 87 }
        return nil
    }

    // MARK: - CP1252 & MacRoman Tables

    private static let cp1252High: [UInt32] = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178
    ]

    private static func cp1252Scalar(_ byte: UInt8) -> UnicodeScalar {
        if byte >= 0x80 && byte <= 0x9F {
            return UnicodeScalar(cp1252High[Int(byte - 0x80)]) ?? UnicodeScalar(byte)
        }
        return UnicodeScalar(byte)
    }

    private static let macRomanHigh: [UInt32] = [
        0x00C4, 0x00C5, 0x00C7, 0x00C9, 0x00D1, 0x00D6, 0x00DC, 0x00E1,
        0x00E0, 0x00E2, 0x00E4, 0x00E3, 0x00E5, 0x00E7, 0x00E9, 0x00E8,
        0x00EA, 0x00EB, 0x00ED, 0x00EC, 0x00EE, 0x00EF, 0x00F1, 0x00F3,
        0x00F2, 0x00F4, 0x00F6, 0x00F5, 0x00FA, 0x00F9, 0x00FB, 0x00FC,
        0x2020, 0x00B0, 0x00A2, 0x00A3, 0x00A7, 0x2022, 0x00B6, 0x00DF,
        0x00AE, 0x00A9, 0x2122, 0x00B4, 0x00A8, 0x2260, 0x00C6, 0x00D8,
        0x221E, 0x00B1, 0x2264, 0x2265, 0x00A5, 0x00B5, 0x2202, 0x2211,
        0x220F, 0x03C0, 0x222B, 0x00AA, 0x00BA, 0x03A9, 0x00E6, 0x00F8,
        0x00BF, 0x00A1, 0x00AC, 0x221A, 0x0192, 0x2248, 0x2206, 0x00AB,
        0x00BB, 0x2026, 0x00A0, 0x00C0, 0x00C3, 0x00D5, 0x0152, 0x0153,
        0x2013, 0x2014, 0x201C, 0x201D, 0x2018, 0x2019, 0x00F7, 0x25CA,
        0x00FF, 0x0178, 0x2044, 0x20AC, 0x2039, 0x203A, 0xFB01, 0xFB02,
        0x2021, 0x00B7, 0x201A, 0x201E, 0x2030, 0x00C2, 0x00CA, 0x00C1,
        0x00CB, 0x00C8, 0x00CD, 0x00CE, 0x00CF, 0x00CC, 0x00D3, 0x00D4,
        0xF8FF, 0x00D2, 0x00DA, 0x00DB, 0x00D9, 0x0131, 0x02C6, 0x02DC,
        0x00AF, 0x02D8, 0x02D9, 0x02DA, 0x00B8, 0x02DD, 0x02DB, 0x02C7
    ]

    private static func macRomanScalar(_ byte: UInt8) -> UnicodeScalar {
        if byte >= 0x80 {
            return UnicodeScalar(macRomanHigh[Int(byte - 0x80)]) ?? UnicodeScalar(byte)
        }
        return UnicodeScalar(byte)
    }

    // MARK: - Inline CSS Parser

    private struct CSSStyle {
        var bold: Bool? = nil
        var italic: Bool? = nil
        var lineThrough: Bool? = nil
        var monospace: Bool? = nil
        var fontSizePt: Double? = nil
        var msoListLevel: Int? = nil
        var msoListIgnore: Bool = false
        var displayNone: Bool = false
        var whiteSpacePre: Bool? = nil

        static func parse(_ raw: String) -> CSSStyle {
            var style = CSSStyle()
            guard !raw.isEmpty else { return style }
            for declaration in raw.split(separator: ";", omittingEmptySubsequences: true) {
                guard let colon = declaration.firstIndex(of: ":") else { continue }
                let prop = declaration[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                var val = declaration[declaration.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if let bang = val.range(of: "!important", options: .caseInsensitive) {
                    val = val[..<bang.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let lower = val.lowercased()
                switch prop {
                case "font-weight":
                    if lower == "bold" || lower == "bolder" {
                        style.bold = true
                    } else if lower == "normal" || lower == "lighter" {
                        style.bold = false
                    } else if let num = Int(lower) {
                        style.bold = num >= 600
                    }
                case "font-style":
                    if lower == "italic" || lower.hasPrefix("oblique") {
                        style.italic = true
                    } else if lower == "normal" {
                        style.italic = false
                    }
                case "text-decoration", "text-decoration-line":
                    if lower.contains("line-through") {
                        style.lineThrough = true
                    } else if lower == "none" {
                        style.lineThrough = false
                    }
                case "font-family":
                    style.monospace = isMonospaceFontName(lower)
                case "font-size":
                    style.fontSizePt = parseFontSizePt(lower)
                case "mso-list":
                    if lower == "ignore" {
                        style.msoListIgnore = true
                    } else {
                        for token in lower.split(whereSeparator: { $0.isWhitespace }) {
                            if token.hasPrefix("level"), let lvl = Int(token.dropFirst(5)), lvl >= 1 {
                                style.msoListLevel = min(lvl, 12)
                                break
                            }
                        }
                    }
                case "display":
                    if lower == "none" { style.displayNone = true }
                case "white-space":
                    if lower == "pre" || lower == "pre-wrap" || lower == "break-spaces" {
                        style.whiteSpacePre = true
                    } else if lower == "normal" || lower == "nowrap" || lower == "collapse" {
                        style.whiteSpacePre = false
                    }
                default:
                    break
                }
            }
            return style
        }

        private static func parseFontSizePt(_ lower: String) -> Double? {
            if lower.hasSuffix("pt"), let v = Double(lower.dropLast(2).trimmingCharacters(in: .whitespaces)) {
                return v
            }
            if lower.hasSuffix("px"), let v = Double(lower.dropLast(2).trimmingCharacters(in: .whitespaces)) {
                return v * 0.75
            }
            if lower.hasSuffix("rem"), let v = Double(lower.dropLast(3).trimmingCharacters(in: .whitespaces)) {
                return v * 12.0
            }
            if lower.hasSuffix("em"), let v = Double(lower.dropLast(2).trimmingCharacters(in: .whitespaces)) {
                return v * 12.0
            }
            if lower.hasSuffix("%"), let v = Double(lower.dropLast(1).trimmingCharacters(in: .whitespaces)) {
                return (v / 100.0) * 12.0
            }
            return nil
        }
    }

    // MARK: - Bounded Linear-Time HTML Parser

    private enum HTMLNode {
        case text(String)
        case element(HTMLElement)
    }

    private struct HTMLElement {
        var tag: String
        var attributes: [String: String]
        var children: [HTMLNode]
        var suppressedListMarker: String?
    }

    private enum HTMLParser {
        private static let rawStrippedTags: Set<String> = [
            "script", "style", "noscript", "title", "xmp", "noembed", "noframes", "iframe", "xml"
        ]
        private static let nestedStrippedTags: Set<String> = [
            "head", "template", "svg", "object", "applet", "canvas", "audio", "video"
        ]
        private static let voidIgnoredTags: Set<String> = [
            "meta", "link", "base", "embed", "param", "source", "track", "area", "img", "col", "colgroup", "wbr"
        ]
        private static let voidKeptTags: Set<String> = ["br", "hr", "input"]
        private static let blockBreakingP: Set<String> = [
            "p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "li", "pre",
            "blockquote", "table", "hr", "section", "article", "header", "footer", "main", "aside", "dl",
            "details", "summary", "center", "nav", "fieldset", "form", "dialog", "hgroup", "search"
        ]

        static func parse(_ html: String) -> HTMLElement? {
            let bytes = Array(html.utf8)
            var index = 0
            var nodeCount = 0
            var stack: [HTMLElement] = [HTMLElement(tag: "#root", attributes: [:], children: [], suppressedListMarker: nil)]
            var inWordSuppressedListMarker = false
            var wordMarkerBuffer = String()

            func appendText(_ raw: String) {
                guard !raw.isEmpty else { return }
                let decoded = decodeHTMLEntities(raw)
                guard !decoded.isEmpty else { return }
                if inWordSuppressedListMarker {
                    wordMarkerBuffer.append(decoded)
                    return
                }
                nodeCount += 1
                let topIdx = stack.count - 1
                if case .text(var prev)? = stack[topIdx].children.last {
                    stack[topIdx].children.removeLast()
                    prev.append(decoded)
                    stack[topIdx].children.append(.text(prev))
                } else {
                    stack[topIdx].children.append(.text(decoded))
                }
            }

            func popTop() {
                guard stack.count > 1 else { return }
                let finished = stack.removeLast()
                stack[stack.count - 1].children.append(.element(finished))
            }

            func closeIfTop(_ tag: String) {
                if stack.count > 1 && stack[stack.count - 1].tag == tag {
                    popTop()
                }
            }

            func closeTag(_ tag: String) {
                for pos in stride(from: stack.count - 1, through: 1, by: -1) {
                    if stack[pos].tag == tag {
                        while stack.count > pos {
                            popTop()
                        }
                        return
                    }
                }
            }

            func closeScopeTag(_ tag: String, within barriers: Set<String>) {
                for pos in stride(from: stack.count - 1, through: 1, by: -1) {
                    let current = stack[pos].tag
                    if current == tag {
                        while stack.count > pos { popTop() }
                        return
                    }
                    if barriers.contains(current) { return }
                }
            }

            while index < bytes.count {
                guard nodeCount <= maxNodeCount else { return nil }

                if bytes[index] != 60 { // '<'
                    let start = index
                    while index < bytes.count && bytes[index] != 60 { index += 1 }
                    appendText(String(decoding: bytes[start..<index], as: UTF8.self))
                    continue
                }

                // Comment or declaration: `<!--...-->` or `<!...>`
                if index + 1 < bytes.count && bytes[index + 1] == 33 { // '!'
                    if index + 3 < bytes.count && bytes[index + 2] == 45 && bytes[index + 3] == 45 { // '<!--'
                        let bodyStart = index + 4
                        let commentEnd: Int
                        let bodyEnd: Int
                        // WHATWG abrupt closing `<!-->` and `<!--->`
                        if bodyStart < bytes.count && bytes[bodyStart] == 62 {
                            bodyEnd = bodyStart
                            commentEnd = bodyStart + 1
                        } else if bodyStart + 1 < bytes.count && bytes[bodyStart] == 45 && bytes[bodyStart + 1] == 62 {
                            bodyEnd = bodyStart
                            commentEnd = bodyStart + 2
                        } else {
                            var scan = bodyStart
                            var foundEnd: Int?
                            var foundBodyEnd = bytes.count
                            while scan + 2 < bytes.count {
                                if bytes[scan] == 45 && bytes[scan + 1] == 45 {
                                    if bytes[scan + 2] == 62 { // '-->'
                                        foundBodyEnd = scan
                                        foundEnd = scan + 3
                                        break
                                    } else if scan + 3 < bytes.count && bytes[scan + 2] == 33 && bytes[scan + 3] == 62 { // '--!>'
                                        foundBodyEnd = scan
                                        foundEnd = scan + 4
                                        break
                                    }
                                }
                                scan += 1
                            }
                            bodyEnd = foundBodyEnd
                            commentEnd = foundEnd ?? bytes.count
                        }
                        let commentBody = String(decoding: bytes[bodyStart..<bodyEnd], as: UTF8.self)
                        let lowerBody = commentBody.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if lowerBody.hasPrefix("[if !supportlists]") {
                            if let gt = commentBody.firstIndex(of: ">") {
                                // Single downlevel-hidden comment containing the marker HTML.
                                let inner = String(commentBody[commentBody.index(after: gt)...])
                                let stripped = stripInlineTagsForMarker(inner)
                                if !stripped.isEmpty, stack[stack.count - 1].suppressedListMarker == nil {
                                    stack[stack.count - 1].suppressedListMarker = stripped
                                }
                            } else if hasClosingWordEndifWithinWindow(bytes, from: commentEnd) {
                                inWordSuppressedListMarker = true
                                wordMarkerBuffer = ""
                            }
                        } else if lowerBody.hasPrefix("[endif]") && inWordSuppressedListMarker {
                            inWordSuppressedListMarker = false
                            let trimmedMarker = wordMarkerBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmedMarker.isEmpty, stack[stack.count - 1].suppressedListMarker == nil {
                                stack[stack.count - 1].suppressedListMarker = trimmedMarker
                            }
                            wordMarkerBuffer = ""
                        }
                        index = commentEnd
                        continue
                    }

                    // CDATA section: `<![CDATA[...]]>`
                    if matchesPrefixASCII(bytes, at: index, "<![CDATA[") {
                        let start = index + 9
                        var scan = start
                        while scan + 2 < bytes.count {
                            if bytes[scan] == 93 && bytes[scan + 1] == 93 && bytes[scan + 2] == 62 {
                                break
                            }
                            scan += 1
                        }
                        if scan + 2 < bytes.count {
                            appendText(String(decoding: bytes[start..<scan], as: UTF8.self))
                            index = scan + 3
                        } else {
                            appendText(String(decoding: bytes[start..<bytes.count], as: UTF8.self))
                            index = bytes.count
                        }
                        continue
                    }

                    // Other `<!...>` such as `<!DOCTYPE ...>`, `<![if !supportLists]>`, `<![endif]>`.
                    let declStart = index + 2
                    var scan = declStart
                    while scan < bytes.count && bytes[scan] != 62 { scan += 1 }
                    index = min(bytes.count, scan + 1)
                    continue
                }

                // Processing instruction: `<?...?>`
                if index + 1 < bytes.count && bytes[index + 1] == 63 {
                    var scan = index + 2
                    while scan < bytes.count && bytes[scan] != 62 { scan += 1 }
                    index = min(bytes.count, scan + 1)
                    continue
                }

                // Closing tag `</name ...>`
                if index + 1 < bytes.count && bytes[index + 1] == 47 { // '/'
                    var scan = index + 2
                    while scan < bytes.count && isASCIIWhitespace(bytes[scan]) { scan += 1 }
                    let nameStart = scan
                    while scan < bytes.count && isTagNameByte(bytes[scan]) { scan += 1 }
                    let tagName = lowercasedASCIIString(bytes[nameStart..<scan])
                    while scan < bytes.count && bytes[scan] != 62 { scan += 1 }
                    index = min(bytes.count, scan + 1)
                    if !tagName.isEmpty && !inWordSuppressedListMarker {
                        closeTag(tagName)
                    }
                    continue
                }

                // Opening tag `<name attrs...>`
                if index + 1 < bytes.count && isTagNameStartByte(bytes[index + 1]) {
                    var scan = index + 1
                    let nameStart = scan
                    while scan < bytes.count && isTagNameByte(bytes[scan]) { scan += 1 }
                    let tagName = lowercasedASCIIString(bytes[nameStart..<scan])
                    let (attrs, selfClosing, nextIndex) = parseAttributes(bytes, from: scan)
                    index = nextIndex

                    if rawStrippedTags.contains(tagName) {
                        if !selfClosing {
                            index = skipRawTextTag(bytes, from: index, tag: tagName)
                        }
                        continue
                    }

                    if nestedStrippedTags.contains(tagName) {
                        if !selfClosing {
                            guard let after = skipNestedContainerTag(bytes, from: index, tag: tagName) else { return nil }
                            index = after
                        }
                        continue
                    }

                    if voidIgnoredTags.contains(tagName) {
                        continue
                    }

                    if inWordSuppressedListMarker {
                        continue
                    }

                    // Implicit HTML closes so unclosed `<p>`/`<li>`/`<td>`/`<tr>` stay flat.
                    if blockBreakingP.contains(tagName) { closeIfTop("p") }
                    if tagName == "li" { closeScopeTag("li", within: ["ul", "ol"]) }
                    if tagName == "td" || tagName == "th" {
                        closeScopeTag("td", within: ["tr", "table"])
                        closeScopeTag("th", within: ["tr", "table"])
                    }
                    if tagName == "tr" { closeScopeTag("tr", within: ["table", "thead", "tbody", "tfoot"]) }

                    if tagName == "input" {
                        let inputType = attrs["type"]?.lowercased()
                        if inputType == "checkbox" {
                            nodeCount += 1
                            stack[stack.count - 1].children.append(.element(HTMLElement(tag: "input", attributes: attrs, children: [], suppressedListMarker: nil)))
                        }
                        continue
                    }

                    if voidKeptTags.contains(tagName) || selfClosing {
                        nodeCount += 1
                        stack[stack.count - 1].children.append(.element(HTMLElement(tag: tagName, attributes: attrs, children: [], suppressedListMarker: nil)))
                        continue
                    }

                    // Enforce strict bounded nesting depth (`stack` includes root at index 0).
                    guard stack.count <= maxNestingDepth else { return nil }
                    nodeCount += 1
                    stack.append(HTMLElement(tag: tagName, attributes: attrs, children: [], suppressedListMarker: nil))
                    continue
                }

                // Bare `<` that isn't a valid tag start -> literal text.
                appendText("<")
                index += 1
            }

            while stack.count > 1 { popTop() }
            return stack[0]
        }

        private static func hasClosingWordEndifWithinWindow(_ bytes: [UInt8], from start: Int) -> Bool {
            let limit = min(bytes.count, start + 512)
            let needle = Array("[endif]".utf8)
            var i = start
            while i + needle.count <= limit {
                if bytes[i] == 60 && i + 1 < limit && bytes[i + 1] == 47 { // '</'
                    // Do not cross a closing paragraph/block boundary looking for `[endif]`.
                    let closeStart = i + 2
                    var scan = closeStart
                    while scan < limit && isTagNameByte(bytes[scan]) { scan += 1 }
                    let tag = lowercasedASCIIString(bytes[closeStart..<scan])
                    if tag == "p" || tag == "div" || tag == "li" || tag == "td" || tag == "th" {
                        return false
                    }
                }
                var matched = true
                for offset in 0..<needle.count {
                    if lowercaseASCII(bytes[i + offset]) != needle[offset] {
                        matched = false
                        break
                    }
                }
                if matched { return true }
                i += 1
            }
            return false
        }

        private static func stripInlineTagsForMarker(_ raw: String) -> String {
            var out = String()
            var inTag = false
            for ch in raw {
                if ch == "<" { inTag = true }
                else if ch == ">" { inTag = false }
                else if !inTag { out.append(ch) }
            }
            return decodeHTMLEntities(out)
                .replacingOccurrences(of: "\u{00A0}", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private static func isTagNameStartByte(_ b: UInt8) -> Bool {
            (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
        }

        private static func isTagNameByte(_ b: UInt8) -> Bool {
            (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 45 || b == 58 || b == 95
        }

        private static func lowercasedASCIIString(_ slice: ArraySlice<UInt8>) -> String {
            var buf: [UInt8] = []
            buf.reserveCapacity(slice.count)
            for b in slice { buf.append(lowercaseASCII(b)) }
            return String(decoding: buf, as: UTF8.self)
        }

        private static func matchesPrefixASCII(_ bytes: [UInt8], at index: Int, _ prefix: String) -> Bool {
            let p = Array(prefix.utf8)
            guard index + p.count <= bytes.count else { return false }
            for i in 0..<p.count {
                if bytes[index + i] != p[i] { return false }
            }
            return true
        }

        private static func parseAttributes(_ bytes: [UInt8], from start: Int) -> ([String: String], Bool, Int) {
            var attrs: [String: String] = [:]
            var i = start
            var selfClosing = false
            while i < bytes.count {
                while i < bytes.count && isASCIIWhitespace(bytes[i]) { i += 1 }
                guard i < bytes.count else { break }
                if bytes[i] == 62 { // '>'
                    return (attrs, selfClosing, i + 1)
                }
                if bytes[i] == 47 { // '/'
                    selfClosing = true
                    i += 1
                    continue
                }
                selfClosing = false
                let nameStart = i
                while i < bytes.count && !isASCIIWhitespace(bytes[i]) && bytes[i] != 61 && bytes[i] != 62 && bytes[i] != 47 {
                    i += 1
                }
                let attrName = lowercasedASCIIString(bytes[nameStart..<i])
                while i < bytes.count && isASCIIWhitespace(bytes[i]) { i += 1 }
                var attrValue = ""
                if i < bytes.count && bytes[i] == 61 { // '='
                    i += 1
                    while i < bytes.count && isASCIIWhitespace(bytes[i]) { i += 1 }
                    if i < bytes.count && (bytes[i] == 34 || bytes[i] == 39) { // '"' or '\''
                        let quote = bytes[i]
                        i += 1
                        let valStart = i
                        while i < bytes.count && bytes[i] != quote { i += 1 }
                        attrValue = decodeHTMLEntities(String(decoding: bytes[valStart..<i], as: UTF8.self))
                        if i < bytes.count && bytes[i] == quote { i += 1 }
                    } else {
                        let valStart = i
                        while i < bytes.count && !isASCIIWhitespace(bytes[i]) && bytes[i] != 62 {
                            i += 1
                        }
                        // Strip trailing '/' if unquoted attribute ran into `/>`
                        var valEnd = i
                        if valEnd > valStart && valEnd < bytes.count && bytes[valEnd] == 62 && bytes[valEnd - 1] == 47 {
                            valEnd -= 1
                            selfClosing = true
                        }
                        attrValue = decodeHTMLEntities(String(decoding: bytes[valStart..<valEnd], as: UTF8.self))
                    }
                }
                if !attrName.isEmpty && attrs[attrName] == nil {
                    attrs[attrName] = attrValue
                }
            }
            return (attrs, selfClosing, bytes.count)
        }

        private static func skipRawTextTag(_ bytes: [UInt8], from start: Int, tag: String) -> Int {
            let needle = Array(("</" + tag).utf8)
            var i = start
            while i + needle.count <= bytes.count {
                var matched = true
                for offset in 0..<needle.count {
                    if lowercaseASCII(bytes[i + offset]) != needle[offset] {
                        matched = false
                        break
                    }
                }
                if matched {
                    let after = i + needle.count
                    if after == bytes.count || isASCIIWhitespace(bytes[after]) || bytes[after] == 47 || bytes[after] == 62 {
                        var close = after
                        while close < bytes.count && bytes[close] != 62 { close += 1 }
                        return min(bytes.count, close + 1)
                    }
                }
                i += 1
            }
            return bytes.count
        }

        private static func skipNestedContainerTag(_ bytes: [UInt8], from start: Int, tag: String) -> Int? {
            let tagBytes = Array(tag.utf8)
            var depth = 1
            var i = start
            while i < bytes.count && depth > 0 {
                if bytes[i] != 60 { i += 1; continue }
                if i + 3 < bytes.count && bytes[i + 1] == 33 && bytes[i + 2] == 45 && bytes[i + 3] == 45 {
                    i += 4
                    while i + 2 < bytes.count && !(bytes[i] == 45 && bytes[i + 1] == 45 && bytes[i + 2] == 62) { i += 1 }
                    i = min(bytes.count, i + 3)
                    continue
                }
                let isClosing = i + 1 < bytes.count && bytes[i + 1] == 47
                var scan = isClosing ? i + 2 : i + 1
                let nameStart = scan
                while scan < bytes.count && isTagNameByte(bytes[scan]) { scan += 1 }
                let matches = (scan - nameStart) == tagBytes.count && (0..<tagBytes.count).allSatisfy {
                    lowercaseASCII(bytes[nameStart + $0]) == tagBytes[$0]
                }
                var quote: UInt8? = nil
                var prevNonSpace: UInt8 = 0
                while scan < bytes.count {
                    let b = bytes[scan]
                    if let q = quote {
                        if b == q { quote = nil }
                    } else if b == 34 || b == 39 {
                        quote = b
                    } else if b == 62 {
                        scan += 1
                        break
                    } else if !isASCIIWhitespace(b) {
                        prevNonSpace = b
                    }
                    scan += 1
                }
                if matches {
                    if isClosing {
                        depth -= 1
                    } else if prevNonSpace != 47 { // not self-closing
                        depth += 1
                        guard depth <= maxNestingDepth else { return nil }
                    }
                }
                i = scan
            }
            return i
        }
    }

    // MARK: - HTML Tree -> GFM Markdown Renderer

    private enum HTMLRenderer {
        private struct InheritedStyle {
            var bold: Bool = false
            var italic: Bool = false
            var strike: Bool = false
            var semanticCode: Bool = false
            var fontMono: Bool = false
            var preserveNewlines: Bool = false
            var linkURL: String? = nil
            var fontSizePt: Double? = nil

            var effectiveCode: Bool { semanticCode || fontMono }
        }

        private enum Block {
            case paragraph([InlinePiece], fontSizePt: Double?, allBold: Bool, allFontMono: Bool)
            case blankMonoLine
            case heading(Int, [InlinePiece])
            case codeBlock(String, language: String?, explicitPre: Bool)
            case blockquote([Block])
            case list(ordered: Bool, start: Int, items: [ListItem])
            case wordListItem(level: Int, marker: ListMarkerKind, content: [InlinePiece])
            case table(headers: [String], rows: [[String]])
            case horizontalRule
        }

        private struct ListItem {
            var depthOffset: Int // extra depth from aria-level
            var checkbox: Bool?  // nil = normal, false = [ ], true = [x]
            var blocks: [Block]
        }

        private struct Context {
            var hasStructuralSemantic: Bool = false
            var hasProseFormatting: Bool = false
            var hasExplicitCodeTag: Bool = false
            var hasSafeLink: Bool = false
            var sawNonMonoText: Bool = false
            var sawFontMonoText: Bool = false
        }

        private static let maxTableColumns = 64
        private static let maxTableCells = 4096

        private static let blockTags: Set<String> = [
            "p", "div", "h1", "h2", "h3", "h4", "h5", "h6",
            "ul", "ol", "li", "pre", "blockquote", "table", "hr",
            "section", "article", "main", "header", "footer", "aside",
            "figure", "figcaption", "address", "dl", "dt", "dd",
            "details", "summary", "center", "nav", "fieldset", "legend",
            "form", "dialog", "hgroup", "search"
        ]

        static func render(_ root: HTMLElement) -> RenderedOutput? {
            var ctx = Context()
            let rawBlocks = extractBlocks(from: root.children, inherited: InheritedStyle(), inListDepth: 0, ctx: &ctx)
            let blocks = coalesceBlocks(rawBlocks, ctx: &ctx)
            guard !blocks.isEmpty else { return nil }

            let plain = renderPlainBlocks(blocks)

            // Raw code / IDE syntax-highlighted protection:
            // If ALL visible text came from font-family monospace (e.g. VS Code/Terminal)
            // with NO structural Markdown elements (headings, lists, blockquotes, tables, explicit <pre>/<code>, safe links),
            // mark as non-semantic so raw plainText is preserved (or extracted plain text if HTML-only).
            if ctx.sawFontMonoText && !ctx.sawNonMonoText && !ctx.hasStructuralSemantic && !ctx.hasExplicitCodeTag && !ctx.hasSafeLink {
                return RenderedOutput(markdown: "", plainText: plain, hasSemanticFormatting: false)
            }

            let hasSemantic = ctx.hasStructuralSemantic || ctx.hasProseFormatting || ctx.hasExplicitCodeTag ||
                ctx.hasSafeLink || (ctx.sawFontMonoText && ctx.sawNonMonoText)
            if !hasSemantic {
                return RenderedOutput(markdown: "", plainText: plain, hasSemanticFormatting: false)
            }

            let rendered = renderBlocks(blocks, listIndentPrefix: "", inQuote: false)
            return RenderedOutput(markdown: rendered, plainText: plain, hasSemanticFormatting: true)
        }

        private static func computeStyle(for element: HTMLElement, inherited: InheritedStyle) -> (InheritedStyle, CSSStyle) {
            let css = CSSStyle.parse(element.attributes["style"] ?? "")
            var style = inherited

            // Google Docs wrapper trap: `<b style="font-weight:normal;" id="docs-internal-guid-...">`
            let isGoogleDocsWrapper = element.tag == "b" &&
                (css.bold == false || (element.attributes["id"]?.hasPrefix("docs-internal-guid-") == true && css.bold != true))

            switch element.tag {
            case "b", "strong":
                if !isGoogleDocsWrapper { style.bold = true }
            case "i", "em", "cite", "var":
                style.italic = true
            case "s", "strike", "del":
                style.strike = true
            case "code", "kbd", "samp", "tt":
                style.semanticCode = true
            case "a":
                if let href = element.attributes["href"], let safe = safeLinkDestination(href) {
                    style.linkURL = safe
                }
            case "font":
                if let sizeStr = element.attributes["size"], let sizeNum = Int(sizeStr) {
                    switch sizeNum {
                    case 7: style.fontSizePt = 36
                    case 6: style.fontSizePt = 24
                    case 5: style.fontSizePt = 18
                    default: break
                    }
                }
                if let face = element.attributes["face"] {
                    style.fontMono = isMonospaceFontName(face)
                }
            default:
                break
            }

            if let b = css.bold { style.bold = b }
            if let it = css.italic { style.italic = it }
            if let st = css.lineThrough { style.strike = st }
            if let mono = css.monospace { style.fontMono = mono }
            if let wsPre = css.whiteSpacePre { style.preserveNewlines = wsPre }
            if let pt = css.fontSizePt { style.fontSizePt = pt }

            return (style, css)
        }

        private static func extractBlocks(
            from nodes: [HTMLNode],
            inherited: InheritedStyle,
            inListDepth: Int,
            ctx: inout Context
        ) -> [Block] {
            var blocks: [Block] = []
            var inlineBuffer: [InlinePiece] = []
            var inlineMeta = InlineBufferMeta()

            func flushInline() {
                guard !inlineBuffer.isEmpty else { return }
                let trimmed = renderInlinePieces(inlineBuffer)
                if !trimmed.isEmpty {
                    let pt = inlineMeta.uniformFontSizePt
                    blocks.append(.paragraph(
                        inlineBuffer,
                        fontSizePt: pt,
                        allBold: inlineMeta.sawText && inlineMeta.allBold,
                        allFontMono: inlineMeta.sawText && inlineMeta.allFontMono && !inlineMeta.sawExplicitCode
                    ))
                }
                inlineBuffer.removeAll()
                inlineMeta = InlineBufferMeta()
            }

            for node in nodes {
                switch node {
                case .text(let text):
                    appendInlineText(text, style: inherited, into: &inlineBuffer, meta: &inlineMeta, ctx: &ctx)
                case .element(let el):
                    let (style, css) = computeStyle(for: el, inherited: inherited)
                    if css.displayNone || css.msoListIgnore { continue }

                    // Transparent document wrappers: `<html>`, `<body>`, `<b id="docs-internal-guid-...">`, `<span>` wrapping blocks
                    if el.tag == "html" || el.tag == "body" || (isInlineWrapper(el.tag) && containsBlockChild(el)) {
                        flushInline()
                        blocks.append(contentsOf: extractBlocks(from: el.children, inherited: style, inListDepth: inListDepth, ctx: &ctx))
                        continue
                    }

                    // Headings `<h1>`..`<h6>` or Word `MsoHeading1`..`MsoHeading6` / `MsoTitle` / `MsoSubtitle`
                    if let hLevel = explicitHeadingLevel(for: el) {
                        flushInline()
                        var pieces: [InlinePiece] = []
                        var meta = InlineBufferMeta()
                        collectInline(from: el.children, inherited: style, into: &pieces, meta: &meta, ctx: &ctx)
                        // Strip redundant all-bold styling inside a heading (common in Google Docs/Apple Notes).
                        if meta.allBold {
                            pieces = stripOuterBold(pieces)
                        }
                        if !renderInlinePieces(pieces).isEmpty {
                            ctx.hasStructuralSemantic = true
                            blocks.append(.heading(hLevel, pieces))
                        }
                        continue
                    }

                    // Word `MsoListParagraph*` or inline `mso-list: lX levelY`
                    if let wordListLevel = wordListParagraphLevel(for: el, css: css) {
                        flushInline()
                        var pieces: [InlinePiece] = []
                        var meta = InlineBufferMeta()
                        var markerText = el.suppressedListMarker
                        collectInline(from: el.children, inherited: style, into: &pieces, meta: &meta, ctx: &ctx, capturedListMarker: &markerText)
                        if !renderInlinePieces(pieces).isEmpty {
                            ctx.hasStructuralSemantic = true
                            let kind = markerText.map(classifyListMarker) ?? .unordered
                            blocks.append(.wordListItem(level: wordListLevel, marker: kind, content: pieces))
                        }
                        continue
                    }

                    switch el.tag {
                    case "hr":
                        flushInline()
                        ctx.hasStructuralSemantic = true
                        blocks.append(.horizontalRule)

                    case "pre":
                        flushInline()
                        let (rawCode, lang) = extractPreCode(el)
                        ctx.hasStructuralSemantic = true
                        ctx.hasExplicitCodeTag = true
                        blocks.append(.codeBlock(rawCode, language: lang, explicitPre: true))

                    case "blockquote":
                        flushInline()
                        let inner = extractBlocks(from: el.children, inherited: style, inListDepth: inListDepth, ctx: &ctx)
                        if !inner.isEmpty {
                            ctx.hasStructuralSemantic = true
                            blocks.append(.blockquote(inner))
                        }

                    case "ul", "ol":
                        flushInline()
                        let ordered = el.tag == "ol"
                        let startNum = ordered ? max(0, min(999_999, Int(el.attributes["start"] ?? "") ?? 1)) : 1
                        let items = extractListItems(from: el.children, ordered: ordered, inherited: style, listDepth: inListDepth, ctx: &ctx)
                        if !items.isEmpty {
                            ctx.hasStructuralSemantic = true
                            blocks.append(.list(ordered: ordered, start: startNum, items: items))
                        }

                    case "table":
                        flushInline()
                        let tableBlocks = extractTable(el, inherited: style, ctx: &ctx)
                        blocks.append(contentsOf: tableBlocks)

                    case "p", "div", "section", "article", "main", "header", "footer", "aside", "figure", "figcaption", "address", "dl", "dt", "dd",
                         "details", "summary", "center", "nav", "fieldset", "legend", "form", "dialog", "hgroup", "search":
                        flushInline()
                        // Check if this div/p is a `white-space: pre` + monospace block (e.g. VS Code / Google Docs code).
                        if css.whiteSpacePre == true && style.fontMono && !containsBlockChild(el) {
                            let raw = extractRawText(el)
                            if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                ctx.sawFontMonoText = true
                                blocks.append(.codeBlock(raw, language: nil, explicitPre: false))
                            }
                            continue
                        }
                        if containsBlockChild(el) {
                            blocks.append(contentsOf: extractBlocks(from: el.children, inherited: style, inListDepth: inListDepth, ctx: &ctx))
                        } else {
                            var pieces: [InlinePiece] = []
                            var meta = InlineBufferMeta()
                            collectInline(from: el.children, inherited: style, into: &pieces, meta: &meta, ctx: &ctx)
                            let text = renderInlinePieces(pieces)
                            if !text.isEmpty {
                                // Standalone Apple Notes / styled heading detection (outside lists, never all-monospace code).
                                if inListDepth == 0,
                                   !meta.allFontMono,
                                   !text.contains("\n"),
                                   text.count <= 160,
                                   let pt = meta.uniformFontSizePt,
                                   let inferredLevel = headingLevel(fontSizePt: pt, allBold: meta.allBold) {
                                    ctx.hasStructuralSemantic = true
                                    let headingPieces = meta.allBold ? stripOuterBold(pieces) : pieces
                                    blocks.append(.heading(inferredLevel, headingPieces))
                                } else {
                                    blocks.append(.paragraph(
                                        pieces,
                                        fontSizePt: meta.uniformFontSizePt,
                                        allBold: meta.sawText && meta.allBold,
                                        allFontMono: meta.sawText && meta.allFontMono && !meta.sawExplicitCode
                                    ))
                                }
                            } else if style.fontMono || el.children.contains(where: { if case .element(let sub) = $0 { return sub.tag == "br" } else { return false } }) {
                                // Preserve blank lines inside consecutive monospace blocks (dropped elsewhere during coalescing).
                                blocks.append(.blankMonoLine)
                            }
                        }

                    default:
                        if containsBlockChild(el) {
                            flushInline()
                            blocks.append(contentsOf: extractBlocks(from: el.children, inherited: style, inListDepth: inListDepth, ctx: &ctx))
                        } else {
                            // Inline element
                            collectInline(from: [.element(el)], inherited: inherited, into: &inlineBuffer, meta: &inlineMeta, ctx: &ctx)
                        }
                    }
                }
            }

            flushInline()
            return blocks
        }

        private static func extractListItems(
            from nodes: [HTMLNode],
            ordered: Bool,
            inherited: InheritedStyle,
            listDepth: Int,
            ctx: inout Context
        ) -> [ListItem] {
            var items: [ListItem] = []
            for node in nodes {
                switch node {
                case .text(let rawText):
                    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        var pieces: [InlinePiece] = []
                        var meta = InlineBufferMeta()
                        appendInlineText(rawText, style: inherited, into: &pieces, meta: &meta, ctx: &ctx)
                        if !renderInlinePieces(pieces).isEmpty {
                            items.append(ListItem(depthOffset: 0, checkbox: nil, blocks: [
                                .paragraph(pieces, fontSizePt: nil, allBold: meta.sawText && meta.allBold, allFontMono: meta.sawText && meta.allFontMono && !meta.sawExplicitCode)
                            ]))
                        }
                    }
                case .element(let el):
                    let (style, css) = computeStyle(for: el, inherited: inherited)
                    if css.displayNone || css.msoListIgnore { continue }

                    if el.tag == "li" {
                        let depthOffset: Int
                        if let rawLevel = Int(el.attributes["aria-level"] ?? "") {
                            let clampedLevel = min(max(rawLevel, 1), maxNestingDepth)
                            depthOffset = max(0, min(8, clampedLevel - 1 - listDepth))
                        } else {
                            depthOffset = 0
                        }
                        let (checkbox, filteredChildren) = extractLeadingCheckbox(el.children)
                        let itemBlocks = extractBlocks(from: filteredChildren, inherited: style, inListDepth: listDepth + 1, ctx: &ctx)
                        if !itemBlocks.isEmpty || checkbox != nil {
                            items.append(ListItem(depthOffset: depthOffset, checkbox: checkbox, blocks: itemBlocks))
                        }
                    } else if el.tag == "ul" || el.tag == "ol" {
                        // Direct nested list sibling inside `<ul>`/`<ol>` (Google Docs / Apple Notes quirk).
                        let nestedOrdered = el.tag == "ol"
                        let nestedStart = nestedOrdered ? max(0, min(999_999, Int(el.attributes["start"] ?? "") ?? 1)) : 1
                        let nestedItems = extractListItems(from: el.children, ordered: nestedOrdered, inherited: style, listDepth: listDepth + 1, ctx: &ctx)
                        if !nestedItems.isEmpty {
                            let nestedBlock = Block.list(ordered: nestedOrdered, start: nestedStart, items: nestedItems)
                            if !items.isEmpty {
                                items[items.count - 1].blocks.append(nestedBlock)
                            } else {
                                items.append(ListItem(depthOffset: 1, checkbox: nil, blocks: [nestedBlock]))
                            }
                        }
                    } else if containsElement(el, tag: "li") || containsElement(el, tag: "ul") || containsElement(el, tag: "ol") {
                        // Wrapper container (e.g. `<div><li>...</li></div>`) inside a list: flatten without dropping items.
                        items.append(contentsOf: extractListItems(from: el.children, ordered: ordered, inherited: style, listDepth: listDepth, ctx: &ctx))
                    } else {
                        // Non-`<li>` text/block inside a list: preserve cleanly instead of dropping content.
                        let fallbackBlocks = extractBlocks(from: [.element(el)], inherited: inherited, inListDepth: listDepth + 1, ctx: &ctx)
                        if !fallbackBlocks.isEmpty {
                            items.append(ListItem(depthOffset: 0, checkbox: nil, blocks: fallbackBlocks))
                        }
                    }
                }
            }
            return items
        }

        private static func extractLeadingCheckbox(_ children: [HTMLNode]) -> (Bool?, [HTMLNode]) {
            for (idx, child) in children.enumerated() {
                switch child {
                case .text(let t) where t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                    continue
                case .element(let el) where el.tag == "input" && el.attributes["type"]?.lowercased() == "checkbox":
                    let checked = el.attributes["checked"] != nil
                    var remaining = children
                    remaining.remove(at: idx)
                    return (checked, remaining)
                case .element(let el) where el.tag == "p":
                    let (innerCheck, innerRemaining) = extractLeadingCheckbox(el.children)
                    if let innerCheck {
                        var copy = el
                        copy.children = innerRemaining
                        var remaining = children
                        remaining[idx] = .element(copy)
                        return (innerCheck, remaining)
                    }
                    return (nil, children)
                default:
                    return (nil, children)
                }
            }
            return (nil, children)
        }

        private static func extractTable(_ table: HTMLElement, inherited: InheritedStyle, ctx: inout Context) -> [Block] {
            var captionBlocks: [Block] = []
            var rows: [(isHeader: Bool, cells: [HTMLElement])] = []
            var isComplex = false

            func collectRows(from nodes: [HTMLNode], inThead: Bool) {
                for node in nodes {
                    guard case .element(let el) = node else { continue }
                    let css = CSSStyle.parse(el.attributes["style"] ?? "")
                    if css.displayNone { continue }
                    switch el.tag {
                    case "caption":
                        let blocks = extractBlocks(from: el.children, inherited: inherited, inListDepth: 0, ctx: &ctx)
                        captionBlocks.append(contentsOf: blocks)
                    case "thead": collectRows(from: el.children, inThead: true)
                    case "tbody", "tfoot": collectRows(from: el.children, inThead: false)
                    case "tr":
                        var cells: [HTMLElement] = []
                        var hasTH = false
                        for child in el.children {
                            guard case .element(let cell) = child, cell.tag == "td" || cell.tag == "th" else { continue }
                            if cell.tag == "th" { hasTH = true }
                            if let cs = Int(cell.attributes["colspan"] ?? ""), cs > 1 { isComplex = true }
                            if let rs = Int(cell.attributes["rowspan"] ?? ""), rs > 1 { isComplex = true }
                            if containsElement(cell, tag: "table") { isComplex = true }
                            cells.append(cell)
                        }
                        if !cells.isEmpty {
                            rows.append((isHeader: inThead || hasTH, cells: cells))
                        }
                    default:
                        break
                    }
                }
            }

            collectRows(from: table.children, inThead: false)
            guard !rows.isEmpty else { return captionBlocks }

            // Single-cell layout wrapper table -> unwrap cleanly as normal blocks.
            if rows.count == 1 && rows[0].cells.count == 1 {
                return captionBlocks + extractBlocks(from: rows[0].cells[0].children, inherited: inherited, inListDepth: 0, ctx: &ctx)
            }

            let maxCols = rows.map(\.cells.count).max() ?? 0
            guard maxCols >= 1 else { return captionBlocks }

            // Enforce strict matrix cap BEFORE padding/formatting to prevent OOM on sparse wide+tall tables.
            let exceedsMatrixCap = maxCols > maxTableColumns || rows.count > maxTableCells || (rows.count * maxCols) > maxTableCells

            // Complex colspan/rowspan, nested table, or oversized matrix -> degrade cleanly to unpadded row paragraphs.
            if isComplex || exceedsMatrixCap {
                var degraded = captionBlocks
                var approxBytes = 0
                for row in rows {
                    var rowPieces: [InlinePiece] = []
                    for (idx, cell) in row.cells.enumerated() {
                        if idx > 0 { rowPieces.append(.text(" | ", InlineFormat())) }
                        var meta = InlineBufferMeta()
                        collectCellInline(from: cell.children, inherited: inherited, into: &rowPieces, meta: &meta, ctx: &ctx)
                    }
                    let renderedRow = renderInlinePieces(rowPieces)
                    if !renderedRow.isEmpty {
                        approxBytes += renderedRow.utf8.count + 2
                        if approxBytes > maxOutputBytes { break }
                        degraded.append(.paragraph(rowPieces, fontSizePt: nil, allBold: false, allFontMono: false))
                    }
                }
                return degraded
            }

            func formatCell(_ cell: HTMLElement) -> String {
                var pieces: [InlinePiece] = []
                var meta = InlineBufferMeta()
                let (cellStyle, _) = computeStyle(for: cell, inherited: inherited)
                collectCellInline(from: cell.children, inherited: cellStyle, into: &pieces, meta: &meta, ctx: &ctx)
                if cell.tag == "th" && meta.allBold {
                    pieces = stripOuterBold(pieces)
                }
                let rendered = renderInlinePieces(pieces)
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return escapeTableCellPipes(rendered)
            }

            let stringRows: [[String]] = rows.map { row in
                var formatted = row.cells.map(formatCell)
                while formatted.count < maxCols { formatted.append("") }
                return formatted
            }

            let headers = stringRows[0]
            let bodyRows = Array(stringRows.dropFirst())
            ctx.hasStructuralSemantic = true
            return captionBlocks + [.table(headers: headers, rows: bodyRows)]
        }

        private static func escapeTableCellPipes(_ text: String) -> String {
            text.replacingOccurrences(of: "|", with: "\\|")
        }

        private static func collectCellInline(
            from nodes: [HTMLNode],
            inherited: InheritedStyle,
            into buffer: inout [InlinePiece],
            meta: inout InlineBufferMeta,
            ctx: inout Context
        ) {
            var needsSeparator = false
            for node in nodes {
                switch node {
                case .text(let t):
                    if needsSeparator && !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        buffer.append(.text(" ", InlineFormat()))
                        needsSeparator = false
                    }
                    appendInlineText(t, style: inherited, into: &buffer, meta: &meta, ctx: &ctx)
                case .element(let el):
                    let (style, css) = computeStyle(for: el, inherited: inherited)
                    if css.displayNone || css.msoListIgnore { continue }
                    if blockTags.contains(el.tag) {
                        if !buffer.isEmpty { needsSeparator = true }
                        collectCellInline(from: el.children, inherited: style, into: &buffer, meta: &meta, ctx: &ctx)
                        if !buffer.isEmpty { needsSeparator = true }
                    } else {
                        if needsSeparator {
                            buffer.append(.text(" ", InlineFormat()))
                            needsSeparator = false
                        }
                        collectInline(from: [.element(el)], inherited: inherited, into: &buffer, meta: &meta, ctx: &ctx)
                    }
                }
            }
        }

        private struct InlineBufferMeta {
            var sawText = false
            var allBold = true
            var allFontMono = true
            var sawExplicitCode = false
            var uniformFontSizePt: Double? = nil
            var mixedFontSize = false

            mutating func record(style: InheritedStyle) {
                sawText = true
                if !style.bold { allBold = false }
                if !style.fontMono { allFontMono = false }
                if style.semanticCode { sawExplicitCode = true }
                if !mixedFontSize {
                    if let current = uniformFontSizePt {
                        if let next = style.fontSizePt, abs(next - current) > 0.5 {
                            mixedFontSize = true
                            uniformFontSizePt = nil
                        } else if style.fontSizePt == nil {
                            mixedFontSize = true
                            uniformFontSizePt = nil
                        }
                    } else if let next = style.fontSizePt {
                        uniformFontSizePt = next
                    } else {
                        mixedFontSize = true
                    }
                }
            }
        }

        private static func collectInline(
            from nodes: [HTMLNode],
            inherited: InheritedStyle,
            into buffer: inout [InlinePiece],
            meta: inout InlineBufferMeta,
            ctx: inout Context,
            capturedListMarker: inout String?
        ) {
            for node in nodes {
                switch node {
                case .text(let t):
                    appendInlineText(t, style: inherited, into: &buffer, meta: &meta, ctx: &ctx)
                case .element(let el):
                    let (style, css) = computeStyle(for: el, inherited: inherited)
                    if css.displayNone { continue }
                    if css.msoListIgnore {
                        if capturedListMarker == nil {
                            let m = extractRawText(el)
                                .replacingOccurrences(of: "\u{00A0}", with: " ")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            if !m.isEmpty { capturedListMarker = m }
                        }
                        continue
                    }
                    if el.tag == "br" {
                        buffer.append(.lineBreak)
                        continue
                    }
                    collectInline(from: el.children, inherited: style, into: &buffer, meta: &meta, ctx: &ctx, capturedListMarker: &capturedListMarker)
                }
            }
        }

        private static func collectInline(
            from nodes: [HTMLNode],
            inherited: InheritedStyle,
            into buffer: inout [InlinePiece],
            meta: inout InlineBufferMeta,
            ctx: inout Context
        ) {
            var unused: String? = nil
            collectInline(from: nodes, inherited: inherited, into: &buffer, meta: &meta, ctx: &ctx, capturedListMarker: &unused)
        }

        private static func appendInlineText(
            _ text: String,
            style: InheritedStyle,
            into buffer: inout [InlinePiece],
            meta: inout InlineBufferMeta,
            ctx: inout Context
        ) {
            guard !text.isEmpty else { return }
            let hasVisible = text.contains { !$0.isWhitespace && $0 != "\u{00A0}" }
            if hasVisible {
                meta.record(style: style)
                if style.semanticCode {
                    ctx.hasExplicitCodeTag = true
                } else if style.fontMono {
                    ctx.sawFontMonoText = true
                } else {
                    ctx.sawNonMonoText = true
                }
                if !style.fontMono && !style.semanticCode && (style.bold || style.italic || style.strike) {
                    ctx.hasProseFormatting = true
                }
                if let url = style.linkURL {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && trimmed != url {
                        ctx.hasSafeLink = true
                    }
                }
            }
            let format = InlineFormat(
                bold: style.effectiveCode ? false : style.bold,
                italic: style.effectiveCode ? false : style.italic,
                strike: style.effectiveCode ? false : style.strike,
                code: style.effectiveCode,
                linkURL: style.linkURL
            )
            if style.preserveNewlines && !style.effectiveCode && (text.contains("\n") || text.contains("\r")) {
                let normalized = normalizeLineEndings(text)
                let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
                for (idx, line) in lines.enumerated() {
                    if idx > 0 { buffer.append(.lineBreak) }
                    if !line.isEmpty { buffer.append(.text(String(line), format)) }
                }
            } else {
                buffer.append(.text(text, format))
            }
        }

        /// Merges consecutive monospace paragraphs (including internal blank lines) in mixed documents into fenced code blocks.
        private static func coalesceBlocks(_ blocks: [Block], ctx: inout Context) -> [Block] {
            let hasNonMonoContent = ctx.sawNonMonoText || ctx.hasStructuralSemantic || ctx.hasProseFormatting || ctx.hasSafeLink
            guard hasNonMonoContent else {
                return blocks.filter { if case .blankMonoLine = $0 { return false } else { return true } }
            }

            var result: [Block] = []
            var i = 0
            while i < blocks.count {
                if case .blankMonoLine = blocks[i] {
                    i += 1
                    continue
                }
                if case .paragraph(_, _, _, let allFontMono) = blocks[i], allFontMono {
                    var j = i
                    var lines: [String] = []
                    var nonEmptyMonoCount = 0
                    while j < blocks.count {
                        if case .paragraph(let p, _, _, let mono) = blocks[j], mono {
                            lines.append(extractPlainInline(p))
                            nonEmptyMonoCount += 1
                            j += 1
                        } else if case .blankMonoLine = blocks[j] {
                            // Keep blank line only if another monospace paragraph follows.
                            var look = j + 1
                            while look < blocks.count, case .blankMonoLine = blocks[look] { look += 1 }
                            if look < blocks.count, case .paragraph(_, _, _, let nextMono) = blocks[look], nextMono {
                                for _ in j..<look { lines.append("") }
                                j = look
                            } else {
                                break
                            }
                        } else {
                            break
                        }
                    }
                    if nonEmptyMonoCount >= 2 || (nonEmptyMonoCount == 1 && lines[0].contains("\n")) {
                        ctx.hasStructuralSemantic = true
                        result.append(.codeBlock(lines.joined(separator: "\n"), language: nil, explicitPre: false))
                        i = j
                        continue
                    }
                }
                result.append(blocks[i])
                i += 1
            }
            return result
        }

        private static func extractPlainInline(_ pieces: [InlinePiece]) -> String {
            var out = String()
            for p in pieces {
                switch p {
                case .lineBreak: out.append("\n")
                case .text(let s, _): out.append(s.replacingOccurrences(of: "\u{00A0}", with: " "))
                }
            }
            return out
        }

        private static func stripOuterBold(_ pieces: [InlinePiece]) -> [InlinePiece] {
            pieces.map { piece in
                switch piece {
                case .lineBreak: return .lineBreak
                case .text(let t, var f):
                    f.bold = false
                    return .text(t, f)
                }
            }
        }

        private static func renderPlainPieces(_ pieces: [InlinePiece]) -> String {
            let stripped = pieces.map { piece -> InlinePiece in
                switch piece {
                case .lineBreak: return .lineBreak
                case .text(let s, _): return .text(s, InlineFormat())
                }
            }
            return renderInlinePieces(stripped)
        }

        private static func renderPlainBlocks(_ blocks: [Block]) -> String {
            var parts: [String] = []
            var i = 0
            while i < blocks.count {
                if case .wordListItem = blocks[i] {
                    var lines: [String] = []
                    while i < blocks.count, case .wordListItem(_, _, let content) = blocks[i] {
                        let text = renderPlainPieces(content)
                        if !text.isEmpty { lines.append(text) }
                        i += 1
                    }
                    if !lines.isEmpty { parts.append(lines.joined(separator: "\n")) }
                    continue
                }
                switch blocks[i] {
                case .blankMonoLine, .horizontalRule:
                    break
                case .paragraph(let pieces, _, _, let allFontMono):
                    let text = allFontMono ? extractPlainInline(pieces) : renderPlainPieces(pieces)
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(text) }
                case .heading(_, let pieces):
                    let text = renderPlainPieces(pieces).replacingOccurrences(of: "\n", with: " ")
                    if !text.isEmpty { parts.append(text) }
                case .codeBlock(let code, _, _):
                    var normalized = normalizeLineEndings(code).replacingOccurrences(of: "\u{00A0}", with: " ")
                    if normalized.hasPrefix("\n") { normalized.removeFirst() }
                    if normalized.hasSuffix("\n") { normalized.removeLast() }
                    if !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(normalized) }
                case .blockquote(let inner):
                    let text = renderPlainBlocks(inner)
                    if !text.isEmpty { parts.append(text) }
                case .list(_, _, let items):
                    var lines: [String] = []
                    for item in items {
                        let text = renderPlainBlocks(item.blocks)
                        if !text.isEmpty { lines.append(text) }
                    }
                    if !lines.isEmpty { parts.append(lines.joined(separator: "\n")) }
                case .table(let headers, let rows):
                    var lines: [String] = []
                    let allRows = [headers] + rows
                    for row in allRows {
                        let line = row.map { $0.replacingOccurrences(of: "\\|", with: "|") }.joined(separator: " ")
                            .trimmingCharacters(in: .whitespaces)
                        if !line.isEmpty { lines.append(line) }
                    }
                    if !lines.isEmpty { parts.append(lines.joined(separator: "\n")) }
                case .wordListItem:
                    break
                }
                i += 1
            }
            return parts.joined(separator: "\n")
        }

        private static func renderBlocks(_ blocks: [Block], listIndentPrefix: String, inQuote: Bool) -> String {
            var parts: [String] = []
            var i = 0
            while i < blocks.count {
                if case .wordListItem = blocks[i] {
                    // Group consecutive Word list paragraphs into one tight list block with CommonMark parent-marker indentation.
                    var lines: [String] = []
                    var counters: [Int: Int] = [:]
                    var childIndentAfterLevel: [Int: Int] = [:]
                    var prevLevel = -1
                    while i < blocks.count, case .wordListItem(let level, let marker, let content) = blocks[i] {
                        let text = renderInlinePieces(content)
                        guard !text.isEmpty else { i += 1; continue }
                        if level < prevLevel {
                            counters = counters.filter { $0.key <= level }
                        }
                        childIndentAfterLevel = childIndentAfterLevel.filter { $0.key < level }
                        prevLevel = level
                        let relativeIndent: Int
                        if level == 0 {
                            relativeIndent = 0
                        } else if let parentLevel = childIndentAfterLevel.keys.max(), let parentEnd = childIndentAfterLevel[parentLevel] {
                            relativeIndent = parentEnd + max(0, level - 1 - parentLevel) * 2
                        } else {
                            relativeIndent = level * 2
                        }
                        let indent = listIndentPrefix + String(repeating: " ", count: relativeIndent)
                        let prefix: String
                        switch marker {
                        case .unordered:
                            prefix = "- "
                        case .ordered(let explicitNum):
                            let nextNum = explicitNum ?? ((counters[level] ?? 0) + 1)
                            counters[level] = nextNum
                            prefix = "\(nextNum). "
                        }
                        childIndentAfterLevel[level] = relativeIndent + prefix.count
                        let indented = indentContinuation(text, width: indent.count + prefix.count)
                        lines.append("\(indent)\(prefix)\(indented)")
                        i += 1
                    }
                    if !lines.isEmpty { parts.append(lines.joined(separator: "\n")) }
                    continue
                }

                switch blocks[i] {
                case .blankMonoLine:
                    break

                case .paragraph(let pieces, _, _, _):
                    let text = renderInlinePieces(pieces)
                    if !text.isEmpty { parts.append(text) }

                case .heading(let level, let pieces):
                    let hashes = String(repeating: "#", count: max(1, min(6, level)))
                    let text = renderInlinePieces(pieces).replacingOccurrences(of: "\n", with: " ")
                    if !text.isEmpty { parts.append("\(hashes) \(text)") }

                case .codeBlock(let code, let lang, _):
                    parts.append(formatFencedCodeBlock(code, language: lang))

                case .blockquote(let inner):
                    let renderedInner = renderBlocks(inner, listIndentPrefix: "", inQuote: true)
                    guard !renderedInner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { break }
                    let quoted = renderedInner
                        .split(separator: "\n", omittingEmptySubsequences: false)
                        .map { line -> String in
                            line.isEmpty ? ">" : "> \(line)"
                        }
                        .joined(separator: "\n")
                    if !quoted.isEmpty { parts.append(quoted) }

                case .list(let ordered, let start, let items):
                    var lines: [String] = []
                    var counters: [Int: Int] = [0: start - 1]
                    var prevOffset = 0
                    for item in items {
                        let offset = item.depthOffset
                        if offset < prevOffset {
                            counters = counters.filter { $0.key <= offset }
                        }
                        let extraIndentUnit = ordered ? "   " : "  "
                        let indent = listIndentPrefix + String(repeating: extraIndentUnit, count: offset)
                        let nextNum = (counters[offset] ?? 0) + 1
                        let marker = ordered ? "\(nextNum). " : "- "
                        let checkboxPrefix: String
                        if let checked = item.checkbox {
                            checkboxPrefix = checked ? "[x] " : "[ ] "
                        } else {
                            checkboxPrefix = ""
                        }
                        let renderedItem = renderListItem(item.blocks, indent: indent, marker: marker, checkboxPrefix: checkboxPrefix)
                        if !renderedItem.isEmpty {
                            prevOffset = offset
                            if ordered { counters[offset] = nextNum }
                            lines.append(renderedItem)
                        }
                    }
                    if !lines.isEmpty { parts.append(lines.joined(separator: "\n")) }

                case .table(let headers, let rows):
                    var lines: [String] = []
                    lines.append("| " + headers.joined(separator: " | ") + " |")
                    lines.append("| " + headers.map { _ in "---" }.joined(separator: " | ") + " |")
                    for row in rows {
                        lines.append("| " + row.joined(separator: " | ") + " |")
                    }
                    parts.append(lines.joined(separator: "\n"))

                case .horizontalRule:
                    parts.append("---")

                case .wordListItem:
                    break
                }
                i += 1
            }
            return parts.joined(separator: "\n\n")
        }

        private static func renderListItem(
            _ blocks: [Block],
            indent: String,
            marker: String,
            checkboxPrefix: String
        ) -> String {
            var lines: [String] = []
            // CommonMark requires child lists to indent by at least the parent marker width
            // (`2` spaces for `- `, `3` for `1. `, `4` for `10. `).
            let continuationPad = String(repeating: " ", count: indent.count + marker.count)
            var emittedFirst = false

            for block in blocks {
                if case .list = block {
                    if !emittedFirst && !checkboxPrefix.isEmpty {
                        lines.append("\(indent)\(marker)\(checkboxPrefix.trimmingCharacters(in: .whitespaces))")
                        emittedFirst = true
                    }
                    let nested = renderBlocks([block], listIndentPrefix: continuationPad, inQuote: false)
                    if !nested.isEmpty { lines.append(nested) }
                    continue
                }
                let rendered = renderBlocks([block], listIndentPrefix: "", inQuote: false)
                guard !rendered.isEmpty else { continue }
                let blockLines = rendered.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                if !emittedFirst {
                    emittedFirst = true
                    lines.append("\(indent)\(marker)\(checkboxPrefix)\(blockLines[0])")
                    for extra in blockLines.dropFirst() {
                        lines.append(extra.isEmpty ? "" : "\(continuationPad)\(extra)")
                    }
                } else {
                    lines.append("")
                    for line in blockLines {
                        lines.append(line.isEmpty ? "" : "\(continuationPad)\(line)")
                    }
                }
            }
            if !emittedFirst && !checkboxPrefix.isEmpty {
                lines.append("\(indent)\(marker)\(checkboxPrefix.trimmingCharacters(in: .whitespaces))")
            }
            return lines.joined(separator: "\n")
        }

        private static func indentContinuation(_ text: String, width: Int) -> String {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            guard lines.count > 1 else { return text }
            let pad = String(repeating: " ", count: width)
            return ([String(lines[0])] + lines.dropFirst().map { $0.isEmpty ? "" : "\(pad)\($0)" }).joined(separator: "\n")
        }

        private static func explicitHeadingLevel(for el: HTMLElement) -> Int? {
            switch el.tag {
            case "h1": return 1
            case "h2": return 2
            case "h3": return 3
            case "h4": return 4
            case "h5": return 5
            case "h6": return 6
            default: break
            }
            if let cls = el.attributes["class"]?.lowercased() {
                for token in cls.split(whereSeparator: { $0.isWhitespace }) {
                    if token == "msoheading1" || token == "msotitle" || token == "heading1" { return 1 }
                    if token == "msoheading2" || token == "msosubtitle" || token == "heading2" { return 2 }
                    if token == "msoheading3" || token == "heading3" { return 3 }
                    if token == "msoheading4" || token == "heading4" { return 4 }
                    if token == "msoheading5" || token == "heading5" { return 5 }
                    if token == "msoheading6" || token == "heading6" { return 6 }
                }
            }
            return nil
        }

        private static func wordListParagraphLevel(for el: HTMLElement, css: CSSStyle) -> Int? {
            if let lvl = css.msoListLevel { return max(0, lvl - 1) }
            if let cls = el.attributes["class"]?.lowercased(), cls.contains("msolistparagraph") {
                return 0
            }
            return nil
        }

        private static func extractPreCode(_ pre: HTMLElement) -> (String, String?) {
            var lang = detectCodeLanguage(from: pre)
            if lang == nil {
                for child in pre.children {
                    if case .element(let el) = child, el.tag == "code" {
                        lang = detectCodeLanguage(from: el)
                        if lang != nil { break }
                    }
                }
            }
            let text = extractRawText(pre)
            return (text, lang)
        }

        private static func detectCodeLanguage(from el: HTMLElement) -> String? {
            if let dataLang = el.attributes["data-language"] ?? el.attributes["data-lang"] {
                if let sanitized = sanitizeCodeLanguage(dataLang) { return sanitized }
            }
            if let cls = el.attributes["class"] {
                for token in cls.split(whereSeparator: { $0.isWhitespace }) {
                    let lower = token.lowercased()
                    if lower.hasPrefix("language-") {
                        return sanitizeCodeLanguage(String(token.dropFirst(9)))
                    }
                    if lower.hasPrefix("lang-") {
                        return sanitizeCodeLanguage(String(token.dropFirst(5)))
                    }
                }
            }
            return nil
        }

        private static func extractRawText(_ el: HTMLElement) -> String {
            var out = String()
            func walk(_ node: HTMLNode) {
                switch node {
                case .text(let t): out.append(t)
                case .element(let child):
                    let css = CSSStyle.parse(child.attributes["style"] ?? "")
                    if css.displayNone { return }
                    if child.tag == "br" {
                        out.append("\n")
                        return
                    }
                    let isBlock = child.tag == "div" || child.tag == "p"
                    if isBlock && !out.isEmpty && !out.hasSuffix("\n") {
                        out.append("\n")
                    }
                    for grand in child.children { walk(grand) }
                }
            }
            for child in el.children { walk(child) }
            return out
        }

        private static func isInlineWrapper(_ tag: String) -> Bool {
            ["b", "strong", "i", "em", "u", "s", "strike", "del", "span", "font", "a", "mark", "small", "big"].contains(tag)
        }

        private static func containsBlockChild(_ el: HTMLElement) -> Bool {
            for child in el.children {
                if case .element(let sub) = child {
                    if blockTags.contains(sub.tag) || explicitHeadingLevel(for: sub) != nil { return true }
                    if sub.tag != "br" && containsBlockChild(sub) { return true }
                }
            }
            return false
        }

        private static func containsElement(_ el: HTMLElement, tag: String) -> Bool {
            for child in el.children {
                if case .element(let sub) = child {
                    if sub.tag == tag || containsElement(sub, tag: tag) { return true }
                }
            }
            return false
        }
    }

    // MARK: - Bounded Linear-Time Pure-Swift RTF Converter

    private enum RTFConverter {
        private enum Codepage {
            case cp1252
            case macRoman
            case utf8
            case unsupported
        }

        private enum Destination {
            case body
            case skip
            case fontTable
            case field
            case fieldInst
            case fieldResult
            case listMarker
        }

        private struct GroupState {
            var destination: Destination = .body
            var bold: Bool = false
            var italic: Bool = false
            var strike: Bool = false
            var hidden: Bool = false
            var fontIndex: Int = 0
            var fontSizeHalfPts: Int = 24
            var uc: Int = 1
            var linkURL: String? = nil
        }

        private struct Paragraph {
            var pieces: [InlinePiece] = []
            var leftIndent: Int = 0
            var listLevel: Int? = nil
            var hasListStyle: Bool = false
            var listMarkerText: String? = nil
            var isListItem: Bool { hasListStyle || listMarkerText != nil }
            var sawText: Bool = false
            var allBold: Bool = true
            var allMono: Bool = true
            var uniformHalfPts: Int? = nil
            var mixedHalfPts: Bool = false
            var sawNonMono: Bool = false
            var sawMono: Bool = false
            var isBlankMono: Bool = false
        }

        private static let skippedDestinations: Set<String> = [
            "colortbl", "expandedcolortbl", "stylesheet", "info", "pict", "object",
            "header", "footer", "headerl", "headerr", "headerf", "footerl", "footerr", "footerf",
            "listtable", "listoverridetable", "revtbl", "rsidtbl", "generator", "xmlnstbl",
            "mmathpr", "themedata", "colorschememapping", "latentstyles", "datastore",
            "datafield", "pgdsctbl", "aftncn", "aftnsep", "aftnsepc", "annotation",
            "atnauthor", "atndate", "atnid", "atnparent", "atnref", "atntime", "atrfend", "atrfstart",
            "author", "background", "bkmkend", "bkmkstart", "buptim", "category", "company",
            "creatim", "doccomm", "docvar", "filetbl", "fldrslt_skip", "fname", "fontemb",
            "fontfile", "ftncn", "ftnsep", "ftnsepc", "hlinkbase", "keywords", "manager",
            "nextfile", "nonshppict", "operator", "panose", "picprop", "pnseclvl", "printim",
            "private", "revtim", "rxe", "shpinst", "shppict", "sn", "sp", "subject", "tc",
            "template", "title", "txe", "ud", "upr", "userprops", "xe"
        ]

        static func convert(_ bytes: [UInt8]) -> RenderedOutput? {
            var i = 0
            while i < bytes.count && isASCIIWhitespace(bytes[i]) { i += 1 }
            // Must start with `{\rtf`
            guard i + 5 <= bytes.count,
                  bytes[i] == 123, // '{'
                  bytes[i + 1] == 92, // '\'
                  bytes[i + 2] == 114, // 'r'
                  bytes[i + 3] == 116, // 't'
                  bytes[i + 4] == 102  // 'f'
            else { return nil }

            var codepage: Codepage = .cp1252
            var defaultFontIndex = 0
            var monospaceFonts: Set<Int> = []

            var stack: [GroupState] = []
            var paragraphs: [Paragraph] = []
            var current = Paragraph()

            // Font table parsing state
            var ftFontIndex: Int? = nil
            var ftIsModern = false
            var ftNameBuffer = String()

            // Field / hyperlink tracking (indexed by stack depth of `{\field ...}`)
            var fieldLinksByDepth: [Int: String] = [:]
            var fieldInstBuffer = String()
            var listMarkerBuffer = String()

            // Unicode surrogate & UTF-8 hex byte buffer
            var pendingHighSurrogate: UInt16? = nil
            var utf8HexBuffer: [UInt8] = []
            var skipFallbackCount = 0
            var pendingCellSeparator = false
            var tokenCount = 0

            // Tracking semantic formatting across whole document
            var hasProseFormatting = false
            var hasSafeLink = false
            var hasStructural = false
            var docSawNonMono = false
            var docSawMono = false

            func flushUTF8Hex() {
                guard !utf8HexBuffer.isEmpty else { return }
                let str = String(decoding: utf8HexBuffer, as: UTF8.self)
                utf8HexBuffer.removeAll(keepingCapacity: true)
                emitText(str)
            }

            func flushPendingSurrogate() {
                pendingHighSurrogate = nil
            }

            func flushFontEntry() {
                if let idx = ftFontIndex {
                    if ftIsModern || isMonospaceFontName(ftNameBuffer) {
                        monospaceFonts.insert(idx)
                    }
                }
                ftFontIndex = nil
                ftIsModern = false
                ftNameBuffer = ""
            }

            func emitText(_ str: String) {
                guard !str.isEmpty, let top = stack.last else { return }
                switch top.destination {
                case .skip, .field:
                    return
                case .fontTable:
                    for ch in str {
                        if ch == ";" {
                            flushFontEntry()
                        } else {
                            ftNameBuffer.append(ch)
                        }
                    }
                    return
                case .fieldInst:
                    fieldInstBuffer.append(str)
                    return
                case .listMarker:
                    listMarkerBuffer.append(str)
                    return
                case .body, .fieldResult:
                    if top.hidden { return }
                    break
                }

                if pendingCellSeparator && !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    pendingCellSeparator = false
                    current.pieces.append(.text(" | ", InlineFormat()))
                }

                let isMono = monospaceFonts.contains(top.fontIndex)
                let hasVisible = str.contains { !$0.isWhitespace && $0 != "\u{00A0}" }
                if hasVisible {
                    current.sawText = true
                    if !top.bold { current.allBold = false }
                    if !isMono {
                        current.allMono = false
                        current.sawNonMono = true
                        docSawNonMono = true
                    } else {
                        current.sawMono = true
                        docSawMono = true
                    }
                    if !current.mixedHalfPts {
                        if let existing = current.uniformHalfPts {
                            if existing != top.fontSizeHalfPts {
                                current.mixedHalfPts = true
                                current.uniformHalfPts = nil
                            }
                        } else {
                            current.uniformHalfPts = top.fontSizeHalfPts
                        }
                    }
                    if !isMono && (top.bold || top.italic || top.strike) {
                        hasProseFormatting = true
                    }
                    if let url = top.linkURL {
                        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty && trimmed != url {
                            hasSafeLink = true
                        }
                    }
                }

                let format = InlineFormat(
                    bold: isMono ? false : top.bold,
                    italic: isMono ? false : top.italic,
                    strike: isMono ? false : top.strike,
                    code: isMono,
                    linkURL: top.linkURL
                )
                // CoW-safe O(1) amortized coalescing of consecutive same-style runs.
                if case .text(var prev, let prevFormat)? = current.pieces.last, prevFormat == format {
                    current.pieces.removeLast()
                    prev.append(str)
                    current.pieces.append(.text(prev, prevFormat))
                } else {
                    current.pieces.append(.text(str, format))
                }
            }

            func finishParagraph() {
                flushUTF8Hex()
                flushPendingSurrogate()
                pendingCellSeparator = false
                if !current.sawText, let top = stack.last, monospaceFonts.contains(top.fontIndex) {
                    current.isBlankMono = true
                }
                paragraphs.append(current)
                let carriedIndent = current.leftIndent
                let carriedLevel = current.listLevel
                let carriedListStyle = current.hasListStyle
                current = Paragraph()
                current.leftIndent = carriedIndent
                current.listLevel = carriedLevel
                current.hasListStyle = carriedListStyle
            }

            var groupJustOpened = false
            var ignorableStarPending = false

            while i < bytes.count {
                tokenCount += 1
                guard tokenCount <= maxNodeCount else { return nil }
                let b = bytes[i]

                if b == 123 { // '{'
                    flushUTF8Hex()
                    flushPendingSurrogate()
                    guard stack.count < maxNestingDepth else { return nil }
                    let nextState = stack.last ?? GroupState()
                    stack.append(nextState)
                    groupJustOpened = true
                    ignorableStarPending = false
                    i += 1
                    continue
                }

                if b == 125 { // '}'
                    flushUTF8Hex()
                    flushPendingSurrogate()
                    // Per RTF spec, `\uN` fallback skipping ends at group close `}`.
                    skipFallbackCount = 0
                    guard !stack.isEmpty else { return nil }
                    let closingDepth = stack.count
                    let popped = stack.removeLast()
                    if popped.destination == .fontTable {
                        flushFontEntry()
                    } else if popped.destination == .fieldInst {
                        if let safe = extractRTFHyperlink(fieldInstBuffer) {
                            // Attach to enclosing `.field` depth!
                            for d in stride(from: stack.count, through: 1, by: -1) {
                                if stack[d - 1].destination == .field {
                                    fieldLinksByDepth[d] = safe
                                    break
                                }
                            }
                        }
                        fieldInstBuffer = ""
                    } else if popped.destination == .listMarker {
                        let cleaned = listMarkerBuffer
                            .replacingOccurrences(of: "\t", with: "")
                            .replacingOccurrences(of: "\u{00A0}", with: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty && current.listMarkerText == nil {
                            current.listMarkerText = cleaned
                        }
                        listMarkerBuffer = ""
                    } else if popped.destination == .field {
                        fieldLinksByDepth.removeValue(forKey: closingDepth)
                    }
                    groupJustOpened = false
                    ignorableStarPending = false
                    i += 1
                    if stack.isEmpty { break }
                    continue
                }

                // Raw CR/LF in RTF is syntactic whitespace, never content.
                if b == 10 || b == 13 {
                    i += 1
                    continue
                }

                guard !stack.isEmpty else { return nil }

                if b == 92 { // '\'
                    i += 1
                    guard i < bytes.count else { break }
                    let next = bytes[i]

                    // Control symbol (non-ASCII-letter)
                    if !((next >= 65 && next <= 90) || (next >= 97 && next <= 122)) {
                        i += 1
                        switch next {
                        case 42: // '\*' ignorable destination marker
                            if groupJustOpened {
                                ignorableStarPending = true
                            }
                        case 39: // \'hh hex escape
                            guard i + 1 < bytes.count,
                                  let hi = hexValue(bytes[i]),
                                  let lo = hexValue(bytes[i + 1]) else { continue }
                            let val = (hi << 4) | lo
                            i += 2
                            if skipFallbackCount > 0 {
                                skipFallbackCount -= 1
                                continue
                            }
                            groupJustOpened = false
                            if stack[stack.count - 1].destination != .skip {
                                switch codepage {
                                case .utf8:
                                    utf8HexBuffer.append(val)
                                case .cp1252:
                                    flushPendingSurrogate()
                                    emitText(String(cp1252Scalar(val)))
                                case .macRoman:
                                    flushPendingSurrogate()
                                    emitText(String(macRomanScalar(val)))
                                case .unsupported:
                                    if val >= 0x80 { return nil }
                                    flushPendingSurrogate()
                                    emitText(String(UnicodeScalar(val)))
                                }
                            }
                        case 92, 123, 125: // \\, \{, \}
                            flushUTF8Hex()
                            if skipFallbackCount > 0 { skipFallbackCount -= 1; continue }
                            groupJustOpened = false
                            emitText(String(UnicodeScalar(next)))
                        case 126: // \~ non-breaking space
                            flushUTF8Hex()
                            if skipFallbackCount > 0 { skipFallbackCount -= 1; continue }
                            groupJustOpened = false
                            emitText(" ")
                        case 95: // \_ non-breaking hyphen
                            flushUTF8Hex()
                            if skipFallbackCount > 0 { skipFallbackCount -= 1; continue }
                            groupJustOpened = false
                            emitText("-")
                        case 45: // \- optional hyphen
                            break
                        case 10, 13: // \<LF> or \<CR> == \par
                            if stack[stack.count - 1].destination == .body || stack[stack.count - 1].destination == .fieldResult {
                                finishParagraph()
                            }
                        default:
                            break
                        }
                        continue
                    }

                    // Control word: ASCII letters followed by optional signed integer, followed by optional single space delimiter.
                    let wordStart = i
                    while i < bytes.count && ((bytes[i] >= 65 && bytes[i] <= 90) || (bytes[i] >= 97 && bytes[i] <= 122)) {
                        i += 1
                    }
                    var wordBuf: [UInt8] = []
                    wordBuf.reserveCapacity(i - wordStart)
                    for k in wordStart..<i { wordBuf.append(lowercaseASCII(bytes[k])) }
                    let word = String(decoding: wordBuf, as: UTF8.self)

                    var param: Int? = nil
                    if i < bytes.count && (bytes[i] == 45 || (bytes[i] >= 48 && bytes[i] <= 57)) {
                        let neg = bytes[i] == 45
                        if neg { i += 1 }
                        var num = 0
                        var digits = 0
                        while i < bytes.count && bytes[i] >= 48 && bytes[i] <= 57 {
                            if digits < 9 { num = num * 10 + Int(bytes[i] - 48) }
                            digits += 1
                            i += 1
                        }
                        if digits > 0 { param = neg ? -num : num }
                    }
                    if i < bytes.count && bytes[i] == 32 { i += 1 }

                    // Handle destination opening right after `{` or `{\*`
                    if groupJustOpened {
                        groupJustOpened = false
                        let wasIgnorable = ignorableStarPending
                        ignorableStarPending = false
                        let currentDest = stack[stack.count - 1].destination

                        if currentDest != .skip {
                            if word == "fonttbl" {
                                stack[stack.count - 1].destination = .fontTable
                                continue
                            } else if word == "field" {
                                stack[stack.count - 1].destination = .field
                                continue
                            } else if word == "fldinst" {
                                let inField = stack.dropLast().contains { $0.destination == .field }
                                stack[stack.count - 1].destination = inField ? .fieldInst : .skip
                                fieldInstBuffer = ""
                                continue
                            } else if word == "fldrslt" {
                                stack[stack.count - 1].destination = .fieldResult
                                // Inherit link URL from enclosing `{\field ...}` if any!
                                for d in stride(from: stack.count - 1, through: 1, by: -1) {
                                    if let url = fieldLinksByDepth[d] {
                                        stack[stack.count - 1].linkURL = url
                                        break
                                    }
                                }
                                continue
                            } else if word == "pntext" || word == "listtext" {
                                stack[stack.count - 1].destination = .listMarker
                                listMarkerBuffer = ""
                                continue
                            } else if wasIgnorable || skippedDestinations.contains(word) {
                                stack[stack.count - 1].destination = .skip
                                continue
                            }
                        }
                    }

                    let dest = stack[stack.count - 1].destination
                    if dest == .skip { continue }

                    if dest == .fontTable {
                        if word == "f", let n = param {
                            if ftFontIndex != nil { flushFontEntry() }
                            ftFontIndex = n
                            ftIsModern = false
                            ftNameBuffer = ""
                        } else if word == "fmodern" {
                            ftIsModern = true
                        }
                        continue
                    }

                    // Normal control word processing
                    if word != "u" { flushPendingSurrogate() }
                    flushUTF8Hex()

                    switch word {
                    case "ansicpg":
                        if param == 65001 { codepage = .utf8 }
                        else if param == 10000 { codepage = .macRoman }
                        else if param == 1252 || param == 20127 { codepage = .cp1252 }
                        else { codepage = .unsupported }
                    case "mac": codepage = .macRoman
                    case "ansi", "pc", "pca": codepage = .cp1252
                    case "deff":
                        if let n = param { defaultFontIndex = n; stack[stack.count - 1].fontIndex = n }
                    case "uc":
                        if let n = param, n >= 0 { stack[stack.count - 1].uc = min(n, 8) }
                    case "u":
                        if let rawVal = param {
                            let u16 = UInt16(bitPattern: Int16(truncatingIfNeeded: rawVal))
                            skipFallbackCount = stack[stack.count - 1].uc
                            if u16 >= 0xD800 && u16 <= 0xDBFF {
                                pendingHighSurrogate = u16
                            } else if u16 >= 0xDC00 && u16 <= 0xDFFF {
                                if let high = pendingHighSurrogate {
                                    let scalarVal = 0x10000 + ((UInt32(high - 0xD800) << 10) | UInt32(u16 - 0xDC00))
                                    pendingHighSurrogate = nil
                                    if let scalar = UnicodeScalar(scalarVal) {
                                        emitText(String(scalar))
                                    }
                                }
                            } else {
                                pendingHighSurrogate = nil
                                if u16 != 0, let scalar = UnicodeScalar(u16) {
                                    emitText(String(scalar))
                                }
                            }
                        }
                    case "b":
                        stack[stack.count - 1].bold = (param ?? 1) != 0
                    case "i":
                        stack[stack.count - 1].italic = (param ?? 1) != 0
                    case "strike", "striked":
                        stack[stack.count - 1].strike = (param ?? 1) != 0
                    case "v":
                        stack[stack.count - 1].hidden = (param ?? 1) != 0
                    case "f":
                        if let n = param { stack[stack.count - 1].fontIndex = n }
                    case "fs":
                        if let n = param, n > 0 { stack[stack.count - 1].fontSizeHalfPts = n }
                    case "plain":
                        stack[stack.count - 1].bold = false
                        stack[stack.count - 1].italic = false
                        stack[stack.count - 1].strike = false
                        stack[stack.count - 1].hidden = false
                        stack[stack.count - 1].fontIndex = defaultFontIndex
                        stack[stack.count - 1].fontSizeHalfPts = 24
                    case "pard":
                        if dest == .body || dest == .fieldResult {
                            current.leftIndent = 0
                            current.listLevel = nil
                            current.hasListStyle = false
                        }
                    case "li":
                        if dest == .body || dest == .fieldResult, let n = param {
                            current.leftIndent = max(0, n)
                        }
                    case "ilvl":
                        if dest == .body || dest == .fieldResult, let n = param {
                            current.listLevel = max(0, min(8, n))
                        }
                    case "ls":
                        if dest == .body || dest == .fieldResult, let n = param, n > 0 {
                            current.hasListStyle = true
                        }
                    case "par", "row", "nestrow":
                        if dest == .body || dest == .fieldResult {
                            finishParagraph()
                        }
                    case "cell", "nestcell":
                        if dest == .body || dest == .fieldResult, current.sawText {
                            pendingCellSeparator = true
                        }
                    case "line":
                        if dest == .body || dest == .fieldResult {
                            current.pieces.append(.lineBreak)
                        }
                    case "tab":
                        emitText("\t")
                    case "emdash": emitText("—")
                    case "endash": emitText("–")
                    case "lquote": emitText("‘")
                    case "rquote": emitText("’")
                    case "ldblquote": emitText("“")
                    case "rdblquote": emitText("”")
                    case "bullet": emitText("•")
                    default:
                        break
                    }
                    continue
                }

                // Plain character byte
                flushUTF8Hex()
                if skipFallbackCount > 0 {
                    skipFallbackCount -= 1
                    i += 1
                    continue
                }
                groupJustOpened = false
                ignorableStarPending = false
                flushPendingSurrogate()

                let start = i
                while i < bytes.count && bytes[i] != 123 && bytes[i] != 125 && bytes[i] != 92 && bytes[i] != 10 && bytes[i] != 13 {
                    i += 1
                }
                let rawChunk = bytes[start..<i]
                if stack[stack.count - 1].destination != .skip {
                    if let ascii = String(bytes: rawChunk, encoding: .utf8) {
                        emitText(ascii)
                    } else {
                        if codepage == .unsupported { return nil }
                        var s = String()
                        s.reserveCapacity(rawChunk.count)
                        for chByte in rawChunk {
                            s.unicodeScalars.append(codepage == .macRoman ? macRomanScalar(chByte) : cp1252Scalar(chByte))
                        }
                        emitText(s)
                    }
                }
            }

            // Unbalanced braces or trailing non-whitespace after root `}` -> malformed RTF -> fall back safely.
            guard stack.isEmpty else { return nil }
            while i < bytes.count {
                guard isASCIIWhitespace(bytes[i]) else { return nil }
                i += 1
            }

            // Flush any trailing content not ended by `\par`.
            if current.sawText || !current.pieces.isEmpty {
                paragraphs.append(current)
            }

            // Filter empty paragraphs while keeping blank-line markers that sit between monospace code lines.
            var filteredParagraphs: [Paragraph] = []
            for p in paragraphs {
                let hasContent = !renderInlinePieces(p.pieces, collapseWhitespace: false).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if hasContent {
                    filteredParagraphs.append(p)
                } else if p.isBlankMono {
                    filteredParagraphs.append(p)
                }
            }
            let nonEmpty = filteredParagraphs.filter { !$0.isBlankMono }
            guard !nonEmpty.isEmpty else { return nil }

            // Estimate body font size from non-list, non-monospace paragraphs so iOS 17pt (\fs34) body text
            // is never misclassified as a heading.
            let bodyHalfPts = nonEmpty
                .filter { !$0.isListItem && !$0.allMono }
                .compactMap(\.uniformHalfPts)
                .min()
            let bodySizePt = bodyHalfPts.map { Double($0) / 2.0 }

            // Determine if any paragraphs are structural (lists or non-monospace headings).
            for p in nonEmpty {
                if p.isListItem {
                    hasStructural = true
                } else if !p.allMono,
                          let hp = p.uniformHalfPts,
                          headingLevel(fontSizePt: Double(hp) / 2.0, allBold: p.allBold, bodySizePt: bodySizePt) != nil {
                    let preview = renderInlinePieces(p.pieces, collapseWhitespace: false)
                    if !preview.contains("\n") && preview.count <= 160 {
                        hasStructural = true
                    }
                }
            }

            let plainOutput = renderRTFPlainText(filteredParagraphs)

            // Raw code / Xcode / Terminal protection:
            // 1. All-monospace RTF with NO structural Markdown elements or safe links -> preserve raw text.
            // 2. Xcode Default (Light/Dark) RTF where doc comments (`///`, `//`, `/* ... */`, trailing `///`)
            //    use a proportional font (e.g. HelveticaNeue) mixed with monospace code lines -> preserve raw text.
            if docSawMono && !hasStructural && !hasSafeLink {
                if !docSawNonMono || isXcodeCodeWithDocComments(nonEmpty) {
                    return RenderedOutput(markdown: "", plainText: plainOutput, hasSemanticFormatting: false)
                }
            }

            let hasSemantic = hasStructural || hasProseFormatting || hasSafeLink || (docSawMono && docSawNonMono)
            if !hasSemantic {
                return RenderedOutput(markdown: "", plainText: plainOutput, hasSemanticFormatting: false)
            }

            // Render paragraphs into GFM Markdown.
            var blocks: [String] = []
            var idx = 0
            while idx < filteredParagraphs.count {
                let p = filteredParagraphs[idx]
                if p.isBlankMono {
                    idx += 1
                    continue
                }

                // Group contiguous list paragraphs with CommonMark parent-marker indentation.
                if p.isListItem {
                    var listRun: [Paragraph] = []
                    while idx < filteredParagraphs.count && !filteredParagraphs[idx].isBlankMono && filteredParagraphs[idx].isListItem {
                        listRun.append(filteredParagraphs[idx])
                        idx += 1
                    }
                    let minIndent = listRun.map(\.leftIndent).min() ?? 0
                    var counters: [Int: Int] = [:]
                    var childIndentAfterLevel: [Int: Int] = [:]
                    var prevDepth = -1
                    var lines: [String] = []
                    for item in listRun {
                        let rendered = renderInlinePieces(item.pieces).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !rendered.isEmpty else { continue }
                        let depth: Int
                        if let explicitLvl = item.listLevel {
                            depth = explicitLvl
                        } else if item.leftIndent > minIndent {
                            depth = min(8, max(1, (item.leftIndent - minIndent + 180) / 360))
                        } else {
                            depth = 0
                        }
                        if depth < prevDepth {
                            counters = counters.filter { $0.key <= depth }
                        }
                        childIndentAfterLevel = childIndentAfterLevel.filter { $0.key < depth }
                        prevDepth = depth
                        let indentSpaces: Int
                        if depth == 0 {
                            indentSpaces = 0
                        } else if let parentDepth = childIndentAfterLevel.keys.max(), let parentEnd = childIndentAfterLevel[parentDepth] {
                            indentSpaces = parentEnd + max(0, depth - 1 - parentDepth) * 2
                        } else {
                            indentSpaces = depth * 2
                        }
                        let kind = item.listMarkerText.map(classifyListMarker) ?? .unordered
                        let prefix: String
                        switch kind {
                        case .unordered:
                            prefix = "- "
                        case .ordered(let num):
                            let nextNum = num ?? ((counters[depth] ?? 0) + 1)
                            counters[depth] = nextNum
                            prefix = "\(nextNum). "
                        }
                        childIndentAfterLevel[depth] = indentSpaces + prefix.count
                        let indent = String(repeating: " ", count: indentSpaces)
                        lines.append("\(indent)\(prefix)\(rendered)")
                    }
                    if !lines.isEmpty { blocks.append(lines.joined(separator: "\n")) }
                    continue
                }

                // Group contiguous all-monospace paragraphs (preserving internal blank lines) in a mixed document into a fenced code block.
                if p.allMono && p.sawMono && (docSawNonMono || hasStructural || hasSafeLink) {
                    var monoLines: [String] = []
                    var nonEmptyMonoCount = 0
                    var scan = idx
                    while scan < filteredParagraphs.count {
                        let cur = filteredParagraphs[scan]
                        if !cur.isBlankMono && cur.allMono && cur.sawMono && !cur.isListItem {
                            monoLines.append(extractRTFPlain(cur.pieces))
                            nonEmptyMonoCount += 1
                            scan += 1
                        } else if cur.isBlankMono {
                            var look = scan + 1
                            while look < filteredParagraphs.count && filteredParagraphs[look].isBlankMono { look += 1 }
                            if look < filteredParagraphs.count,
                               filteredParagraphs[look].allMono && filteredParagraphs[look].sawMono && !filteredParagraphs[look].isListItem {
                                for _ in scan..<look { monoLines.append("") }
                                scan = look
                            } else {
                                break
                            }
                        } else {
                            break
                        }
                    }
                    if nonEmptyMonoCount >= 2 || (nonEmptyMonoCount == 1 && monoLines[0].contains("\n")) {
                        blocks.append(formatFencedCodeBlock(monoLines.joined(separator: "\n"), language: nil))
                        idx = scan
                        continue
                    }
                }

                // Standalone larger-font heading (Apple Notes / Word RTF; never all-monospace code).
                if !p.allMono,
                   let hp = p.uniformHalfPts,
                   let hLevel = headingLevel(fontSizePt: Double(hp) / 2.0, allBold: p.allBold, bodySizePt: bodySizePt) {
                    let pieces = p.allBold ? p.pieces.map { piece -> InlinePiece in
                        if case .text(let t, var f) = piece { f.bold = false; return .text(t, f) }
                        return piece
                    } : p.pieces
                    let rendered = renderInlinePieces(pieces).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !rendered.isEmpty && !rendered.contains("\n") && rendered.count <= 160 {
                        let hashes = String(repeating: "#", count: hLevel)
                        blocks.append("\(hashes) \(rendered)")
                        idx += 1
                        continue
                    }
                }

                // Regular prose paragraph.
                let rendered = renderInlinePieces(p.pieces).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rendered.isEmpty {
                    blocks.append(rendered)
                }
                idx += 1
            }

            guard !blocks.isEmpty else { return nil }
            return RenderedOutput(markdown: blocks.joined(separator: "\n\n"), plainText: plainOutput, hasSemanticFormatting: true)
        }

        private static func renderRTFPlainText(_ paragraphs: [Paragraph]) -> String {
            var lines: [String] = []
            for p in paragraphs {
                if p.isBlankMono {
                    lines.append("")
                } else {
                    lines.append(extractRTFPlain(p.pieces))
                }
            }
            return lines.joined(separator: "\n")
        }

        /// Detects Xcode Default (Light/Dark) RTF where doc comments (`///`, `//`, trailing `///`,
        /// and multi-line `/** ... */` blocks with unstarred body lines) use a proportional font
        /// alongside monospace code lines.
        private static func isXcodeCodeWithDocComments(_ paragraphs: [Paragraph]) -> Bool {
            var inBlockComment = false
            var sawNonMonoPiece = false

            func advanceBlockCommentState(_ text: String) {
                let chars = Array(text)
                var idx = 0
                while idx + 1 < chars.count {
                    if !inBlockComment {
                        if chars[idx] == "/" && chars[idx + 1] == "*" {
                            inBlockComment = true
                            idx += 2
                            continue
                        }
                        if chars[idx] == "/" && chars[idx + 1] == "/" {
                            // Rest of line is a line comment, not opening a block comment.
                            return
                        }
                    } else {
                        if chars[idx] == "*" && chars[idx + 1] == "/" {
                            inBlockComment = false
                            idx += 2
                            continue
                        }
                    }
                    idx += 1
                }
            }

            for p in paragraphs {
                var lineHasLineComment = false
                for piece in p.pieces {
                    switch piece {
                    case .lineBreak:
                        lineHasLineComment = false
                    case .text(let s, let fmt):
                        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        if fmt.code {
                            if !trimmed.isEmpty {
                                advanceBlockCommentState(s)
                            }
                            continue
                        }
                        guard !trimmed.isEmpty else { continue }
                        sawNonMonoPiece = true
                        let startsLikeComment = trimmed.hasPrefix("///") || trimmed.hasPrefix("//") ||
                            trimmed.hasPrefix("/*") || trimmed.hasPrefix("*/") ||
                            trimmed.hasPrefix("* ") || trimmed == "*"
                        if !inBlockComment && !lineHasLineComment && !startsLikeComment {
                            return false
                        }
                        if !inBlockComment && (trimmed.hasPrefix("///") || trimmed.hasPrefix("//")) {
                            lineHasLineComment = true
                        }
                        advanceBlockCommentState(s)
                    }
                }
            }
            return sawNonMonoPiece
        }

        private static func extractRTFPlain(_ pieces: [InlinePiece]) -> String {
            var out = String()
            for piece in pieces {
                switch piece {
                case .lineBreak: out.append("\n")
                case .text(let s, _): out.append(s)
                }
            }
            return out
        }

        private static func extractRTFHyperlink(_ fldinst: String) -> String? {
            let trimmed = fldinst.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let range = trimmed.range(of: "HYPERLINK", options: .caseInsensitive) else { return nil }
            let after = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !after.isEmpty else { return nil }
            let rawURL: String
            if after.hasPrefix("\"") {
                var url = String()
                var idx = after.index(after: after.startIndex)
                var escaped = false
                while idx < after.endIndex {
                    let ch = after[idx]
                    if escaped {
                        url.append(ch)
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        break
                    } else {
                        url.append(ch)
                    }
                    idx = after.index(after: idx)
                }
                rawURL = url
            } else {
                rawURL = String(after.prefix { !$0.isWhitespace })
            }
            return safeLinkDestination(rawURL)
        }
    }
}
