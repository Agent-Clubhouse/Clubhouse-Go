import Foundation
import Markdown

/// Adds destinations without rewriting the displayed text. Only explicit web URLs are detected;
/// files and other schemes still need their existing explicit link and desktop authorization path.
nonisolated enum CompanionTextLinks {
    // Explicit schemes, independent of detector language/TLD heuristics (which can miss a whole
    // code-adjacent paragraph). URI validation and Markdown exclusions are applied below.
    private static let webURL = try! NSRegularExpression(pattern: #"(?i)(?<![\p{L}\p{N}:/])https?://[^\s<>"`|]+"#)

    /// Removes sentence punctuation, unmatched closing brackets, and matching surrounding quotes or (for terminal
    /// lines) Markdown emphasis marks from the end of a matched web URL.
    static func trimmedWebURL(_ raw: Substring, before: Substring, terminalRules: Bool = false) -> String {
        var destination = String(raw)
        var excess: [Character: Int] = [")": 0, "]": 0, "}": 0]
        for character in destination {
            switch character {
            case "(": excess[")", default: 0] -= 1
            case "[": excess["]", default: 0] -= 1
            case "{": excess["}", default: 0] -= 1
            case ")", "]", "}": excess[character, default: 0] += 1
            default: break
            }
        }
        let trailing = terminalRules ? ".,;:!?'" : ".,;:!?"
        let mark: Character? = terminalRules ? before.last.flatMap { $0 == "*" || $0 == "_" ? $0 : nil } : nil
        var opened = mark.map { m in before.reversed().prefix { $0 == m }.count } ?? 0
        var quote: Character? = switch (terminalRules, before.last) {
        case (false, "'"): "'"; case (false, "“"): "”"; case (false, "‘"): "’"; default: nil
        }
        while let last = destination.last {
            if trailing.contains(last) { destination.removeLast() }
            else if excess[last, default: 0] > 0 {
                excess[last, default: 0] -= 1
                destination.removeLast()
            } else if let mark, last == mark, opened > 0 {
                opened -= 1
                destination.removeLast()
            } else if last == quote {
                quote = nil
                destination.removeLast()
            } else { break }
        }
        return destination
    }

    private static func candidate(_ match: NSRange, in source: String) -> (range: NSRange, url: URL)? {
        guard let range = Range(match, in: source) else { return nil }
        let destination = trimmedWebURL(source[range], before: source[..<range.lowerBound])
        guard destination.lowercased().hasPrefix("https://") || destination.lowercased().hasPrefix("http://"),
              let url = URL(string: destination), url.host?.isEmpty == false else { return nil }
        return (NSRange(location: match.location, length: destination.utf16.count), url)
    }

    private static func parse(_ source: String) -> Document {
        CompanionStreamWork.record?(.parsedBytes(source.utf8.count))
        return Document(parsing: source)
    }

    /// Sent/relayed messages keep every character, including Markdown delimiters and CRLFs.
    /// Syntax positions identify prose and explicit links, so code/HTML/image source stays literal.
    static func literal(_ source: String) -> AttributedString {
        var result = AttributedString(source)
        let hasWebText = source.localizedCaseInsensitiveContains("http")
        guard hasWebText || source.contains("[") || source.contains("<") else { return result }
        let spans = spans(in: source, document: parse(source))
        for (span, url) in spans.links {
            if let textRange = Range(span, in: source), let target = Range(textRange, in: result) { result[target].link = url }
        }
        guard hasWebText else { return result }
        for match in bareLinks(in: source, spans: spans) {
            if let textRange = Range(match.range, in: source), let target = Range(textRange, in: result) { result[target].link = match.url }
        }
        return result
    }

    /// Keeps only valid `http`/`https` links with a non-empty host on an attributed string.
    /// Non-web destinations (`file:`, `javascript:`, `mailto:`, relative paths, empty hosts) stay literal text.
    static func onlyWebLinks(in attributed: AttributedString) -> AttributedString {
        var result = attributed
        let nonWeb = result.runs.compactMap { run -> Range<AttributedString.Index>? in
            guard let url = run.link else { return nil }
            let scheme = url.scheme?.lowercased()
            return (scheme == "http" || scheme == "https") && url.host?.isEmpty == false ? nil : run.range
        }
        for range in nonWeb { result[range].link = nil }
        return result
    }

    /// cmark does not enable GFM's autolink extension. Protect prose URLs as CommonMark autolinks
    /// before its smart punctuation pass; surrounding prose keeps its existing typography.
    static func markup(_ source: String) -> Document {
        let document = parse(source)
        guard source.localizedCaseInsensitiveContains("http") else { return document }
        let links = bareLinks(in: source, spans: spans(in: source, document: document))
        // The syntax tree that located the links is already the final tree unless
        // prose actually needed rewriting. Charge the stream budget once per parse.
        guard !links.isEmpty else { return document }
        let raw = source as NSString
        var result = ""
        result.reserveCapacity(source.utf8.count)
        var offset = 0
        for match in links {
            result += raw.substring(with: NSRange(location: offset, length: match.range.location - offset))
            let original = raw.substring(with: match.range)
            // Entity syntax inside a bare URL is part of its exact destination, not Markdown markup.
            result += "<\(original.replacingOccurrences(of: "&", with: "&amp;"))>"
            offset = NSMaxRange(match.range)
        }
        result += raw.substring(from: offset)
        return parse(result)
    }

    private struct Spans {
        var excluded = IndexSet()
        var links: [(NSRange, URL)] = []
        var formatting: [(range: NSRange, delimiter: Int)] = []
        var formattingInSourceOrder = true
    }

    private static func bareLinks(in source: String, spans: Spans) -> [(range: NSRange, url: URL)] {
        let raw = source as NSString
        var formatting = spans.formatting[...]
        var links: [(NSRange, URL)] = []
        for result in webURL.matches(in: source, range: NSRange(location: 0, length: raw.length)) {
            // Ignore code and explicit links before doing any URL parsing. A prose
            // match can also extend into excluded syntax after its first character.
            guard !spans.excluded.contains(result.range.location),
                  let match = candidate(result.range, in: source),
                  !spans.excluded.intersects(integersIn: match.range.location..<NSMaxRange(match.range)) else { continue }
            var range = match.range
            // Regex matches advance in source order. Retire expired delimiters and
            // stop at future ones, keeping nested markup in the parser's visit order.
            while let first = formatting.first, NSMaxRange(first.range) <= range.location { formatting.removeFirst() }
            var needsOpening = range.location > 0 && raw.character(at: range.location - 1) == 95
            for format in formatting {
                if spans.formattingInSourceOrder && format.range.location >= range.location { break }
                guard format.range.location < range.location else { continue }
                // An underscore in an identifier is not an opening delimiter.
                if needsOpening, format.range.location + format.delimiter == range.location {
                    let opening = NSRange(location: format.range.location, length: format.delimiter)
                    if raw.substring(with: opening).allSatisfy({ $0 == "_" }) { needsOpening = false }
                }
                // Delimiters inside a URL remain part of its destination.
                if NSMaxRange(range) <= NSMaxRange(format.range) {
                    let end = NSMaxRange(format.range) - format.delimiter
                    if NSMaxRange(range) > end { range.length = max(0, end - range.location) }
                }
            }
            guard !needsOpening, range.length > 0 else { continue }
            if range == match.range { links.append(match) }
            else if let url = URL(string: raw.substring(with: range)), url.host?.isEmpty == false { links.append((range, url)) }
        }
        return links
    }

    private static func spans(in source: String, document: Document) -> Spans {
        var spans = Spans()
        let bytes = Array(source.utf8)
        var starts = [0]
        for index in bytes.indices where bytes[index] == 10 || (bytes[index] == 13 && (index + 1 == bytes.count || bytes[index + 1] != 10)) {
            starts.append(index + 1)
        }
        func index(_ location: SourceLocation) -> String.Index? {
            guard location.line > 0, location.line <= starts.count, location.column > 0 else { return nil }
            let offset = starts[location.line - 1] + location.column - 1
            guard offset <= bytes.count else { return nil }
            return String.Index(source.utf8.index(source.utf8.startIndex, offsetBy: offset), within: source)
        }
        func range(_ markup: Markup) -> NSRange? {
            guard let span = markup.range, let start = index(span.lowerBound), let end = index(span.upperBound), start <= end else { return nil }
            return NSRange(start..<end, in: source)
        }
        func visit(_ markup: Markup) {
            switch markup {
            case is CodeBlock, is InlineCode, is HTMLBlock, is InlineHTML, is Markdown.Image:
                if let span = range(markup) { spans.excluded.insert(integersIn: span.location..<NSMaxRange(span)) }
                return
            case let link as Markdown.Link:
                guard let destination = link.destination, let url = URL(string: destination),
                      let span = range(link) else { return }
                spans.excluded.insert(integersIn: span.location..<NSMaxRange(span))
                spans.links.append((span, url))
            default:
                if markup is Strong || markup is Emphasis || markup is Strikethrough, let span = range(markup) {
                    if let previous = spans.formatting.last, previous.range.location > span.location { spans.formattingInSourceOrder = false }
                    spans.formatting.append((span, markup is Emphasis ? 1 : 2))
                }
                for child in markup.children { visit(child) }
            }
        }
        visit(document)
        return spans
    }
}
