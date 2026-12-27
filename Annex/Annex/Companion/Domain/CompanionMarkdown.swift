import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif
import Markdown

/// Agent replies parsed into native blocks. cmark-gfm (via swift-markdown) does the parsing, so headings,
/// GFM tables, task lists, quotes and rules follow the same rules as the desktop chat.
/// Inline runs become `AttributedString` with the same presentation intents Foundation's own Markdown
/// initialiser produces, so SwiftUI `Text` renders bold, italics, code and links exactly as before.
struct CompanionMarkdownDocument: Equatable, Sendable {
    var blocks: [CompanionMarkdownBlock]
}

indirect enum CompanionMarkdownBlock: Equatable, Sendable {
    case paragraph(AttributedString)
    case heading(level: Int, text: AttributedString)
    case list(CompanionMarkdownList)
    case quote([CompanionMarkdownBlock])
    case rule
    case code(language: String?, code: String)
    case table(CompanionMarkdownTable)
    /// Raw source shown as is: HTML blocks, and while streaming, a trailing block that is still arriving.
    case plain(String)
}

struct CompanionMarkdownList: Equatable, Sendable {
    enum Checkbox: Equatable, Sendable { case checked, unchecked }
    struct Item: Equatable, Sendable {
        var checkbox: Checkbox?
        var blocks: [CompanionMarkdownBlock]
    }
    /// `nil` for bullets; otherwise the number of the first item.
    var start: Int?
    var items: [Item]
}

struct CompanionMarkdownTable: Equatable, Sendable {
    enum Alignment: Equatable, Sendable { case leading, center, trailing }
    var alignments: [Alignment]
    var header: [AttributedString]
    var rows: [[AttributedString]]
    /// The table as GFM Markdown, for Copy and Share.
    var markdown: String
    var columnCount: Int { alignments.count }
}

nonisolated enum CompanionMarkdown {
    nonisolated static func markup(_ text: String) -> Document {
        CompanionTextLinks.markup(text)
    }

    /// Plain message bodies share the bounded parse cache but retain their original visible source.
    static func literal(_ text: String) -> AttributedString {
        let key = "literal\u{0}\(text)" as NSString
        if let cached = cache.object(forKey: key), case .paragraph(let value) = cached.document.blocks.first { return value }
        let value = CompanionTextLinks.literal(text)
        cache.setObject(Box(.init(blocks: [.paragraph(value)])), forKey: key, cost: text.utf8.count * 16)
        return value
    }

    /// Parses `text`, memoised per (text, streaming) so long transcripts don't re-parse on every render.
    static func document(_ text: String, streaming: Bool = false, messageID: String? = nil) -> CompanionMarkdownDocument {
        if let messageID { return CompanionMessageSlices.cache.document(messageID: messageID, text: text, streaming: streaming) }
        // Anonymous streaming callers cannot identify a reply: parse without retaining old prefixes.
        if streaming {
            return AnnexTelemetry.shared.measurePerformance(.markdownParse, textBytes: text.utf8.count) { parse(text, streaming: true) }
        }
        let key = "\(streaming ? 1 : 0)\u{0}\(text)" as NSString
        if let cached = cache.object(forKey: key) { return cached.document }
        let document = AnnexTelemetry.shared.measurePerformance(.markdownParse, textBytes: text.utf8.count) {
            parse(text, streaming: streaming)
        }
        cache.setObject(Box(document), forKey: key, cost: text.utf8.count * 16)
        return document
    }

    /// While streaming, a trailing block that can still change shape (a table missing rows, a line that may
    /// become a setext underline or a rule) stays plain text until a blank line or the end of the turn settles it.
    static func parse(_ text: String, streaming: Bool = false) -> CompanionMarkdownDocument {
        let split = streaming ? splitUnsettledTail(text) : .init(settled: text)
        var blocks = markup(split.settled).children.flatMap { Self.blocks(from: $0, imagesAsPlaceholders: false) }
        if let tail = split.tail { blocks.append(.plain(tail)) }
        return .init(blocks: blocks)
    }

    // MARK: Streaming

    struct StreamingSplit {
        var settled: String
        var tail: String?
        /// When recording boundaries, each complete line stores its end byte after the LF
        /// if it is a blank outside a fence, or zero if it cannot end a prefix.
        var blankEnds: [Int] = []
    }

    /// Splits off the text after the last blank line when it looks like a block still forming.
    /// An unclosed code fence is left to cmark, which already renders it as a code block to the end.
    static func splitUnsettledTail(_ text: String, recordBoundaries: Bool = false) -> StreamingSplit {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var split = StreamingSplit(settled: text)
        if recordBoundaries { split.blankEnds = Array(repeating: 0, count: lines.count - 1) }
        var fence: Substring?
        var tailStart = 0
        for (index, line) in lines.enumerated() {
            if !advanceStreamingFence(line, fence: &fence), line.allSatisfy(\.isWhitespace) {
                tailStart = index + 1
                // cmark sees only spaces and tabs as blank. Keep broader Swift whitespace
                // for the plain tail, but never cut into a paragraph starting with it.
                if index < split.blankEnds.count,
                   line.utf8.allSatisfy({ $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") }) {
                    split.blankEnds[index] = text.utf8.distance(from: text.startIndex, to: line.endIndex) + 1
                }
            }
        }
        guard fence == nil, tailStart < lines.count else { return split }
        let tailLines = lines[tailStart...]
        let tail = tailLines.joined(separator: "\n")
        guard !tail.allSatisfy(\.isWhitespace) else { return split }
        let isTable = tailLines.contains { $0.drop { $0 == " " }.hasPrefix("|") }
        let last = tailLines.last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let mayBecomeUnderline = !last.isEmpty && last.allSatisfy { "-=*_ ".contains($0) }
        guard isTable || mayBecomeUnderline else { return split }
        split.settled = lines[..<tailStart].joined(separator: "\n")
        split.tail = tail
        return split
    }

    /// Keep the same raw fence state for tail splitting and prefix admission even when
    /// cmark treats the same marker as indented code or HTML.
    private static func advanceStreamingFence(_ line: Substring, fence: inout Substring?) -> Bool {
        let trimmed = line.drop { $0 == " " }
        if let open = fence {
            if trimmed.hasPrefix(open) && trimmed.drop(while: { $0 == open.first }).allSatisfy(\.isWhitespace) { fence = nil }
            return true
        }
        if let marker = fenceMarker(trimmed) { fence = marker; return true }
        return false
    }

    private static func fenceMarker(_ line: Substring) -> Substring? {
        for mark in ["```", "~~~"] where line.hasPrefix(mark) {
            return line.prefix { $0 == mark.first }
        }
        return nil
    }

    // MARK: Blocks

    nonisolated static func blocks(from markup: Markup, imagesAsPlaceholders: Bool) -> [CompanionMarkdownBlock] {
        switch markup {
        case let heading as Heading:
            return [.heading(level: heading.level, text: inline(heading.children, imagesAsPlaceholders: imagesAsPlaceholders))]
        case let paragraph as Paragraph:
            return [.paragraph(inline(paragraph.children, imagesAsPlaceholders: imagesAsPlaceholders))]
        case let list as UnorderedList:
            return [.list(.init(start: nil, items: list.listItems.map { item($0, imagesAsPlaceholders: imagesAsPlaceholders) }))]
        case let list as OrderedList:
            return [.list(.init(start: Int(list.startIndex), items: list.listItems.map { item($0, imagesAsPlaceholders: imagesAsPlaceholders) }))]
        case let quote as BlockQuote:
            return [.quote(quote.children.flatMap { blocks(from: $0, imagesAsPlaceholders: imagesAsPlaceholders) })]
        case is ThematicBreak:
            return [.rule]
        case let code as CodeBlock:
            let language = code.language?.trimmingCharacters(in: .whitespaces)
            return [.code(language: language?.isEmpty == false ? language : nil, code: code.code.hasSuffix("\n") ? String(code.code.dropLast()) : code.code)]
        case let table as Table:
            return [.table(self.table(table, imagesAsPlaceholders: imagesAsPlaceholders))]
        case let html as HTMLBlock:
            return [.plain(html.rawHTML.trimmingCharacters(in: .newlines))]
        default:
            // Directives and anything cmark adds later: keep their content rather than drop it.
            let children = markup.children.flatMap { blocks(from: $0, imagesAsPlaceholders: imagesAsPlaceholders) }
            return children.isEmpty ? [.plain(markup.format())] : children
        }
    }

    nonisolated private static func item(_ item: ListItem, imagesAsPlaceholders: Bool) -> CompanionMarkdownList.Item {
        let checkbox: CompanionMarkdownList.Checkbox? = switch item.checkbox {
        case .checked: .checked
        case .unchecked: .unchecked
        case nil: nil
        }
        return .init(checkbox: checkbox, blocks: item.children.flatMap { blocks(from: $0, imagesAsPlaceholders: imagesAsPlaceholders) })
    }

    nonisolated private static func table(_ table: Table, imagesAsPlaceholders: Bool) -> CompanionMarkdownTable {
        let header = Array(table.head.cells).map { inline($0.children, imagesAsPlaceholders: imagesAsPlaceholders) }
        let rows = table.body.rows.map { row in Array(row.cells).map { inline($0.children, imagesAsPlaceholders: imagesAsPlaceholders) } }
        let count = max(table.columnAlignments.count, header.count, rows.map(\.count).max() ?? 0)
        let alignments = (0..<count).map { index -> CompanionMarkdownTable.Alignment in
            guard index < table.columnAlignments.count else { return .leading }
            switch table.columnAlignments[index] {
            case .center: return .center
            case .right: return .trailing
            default: return .leading
            }
        }
        func padded(_ cells: [AttributedString]) -> [AttributedString] {
            cells + Array(repeating: AttributedString(), count: max(0, count - cells.count))
        }
        return .init(alignments: alignments, header: padded(header), rows: rows.map(padded), markdown: table.format())
    }

    // MARK: Inline

    nonisolated static func inline(_ children: some Sequence<Markup>, intent: InlinePresentationIntent = [], link: URL? = nil, imagesAsPlaceholders: Bool = false) -> AttributedString {
        var result = AttributedString()
        var container = AttributeContainer()
        if !intent.isEmpty { container.inlinePresentationIntent = intent }
        if let link { container.link = link }
        appendInline(children, into: &result, intent: intent, link: link, container: container, imagesAsPlaceholders: imagesAsPlaceholders)
        return result
    }

    nonisolated private static func appendInline(_ children: some Sequence<Markup>, into result: inout AttributedString,
                                                 intent: InlinePresentationIntent, link: URL?, container: AttributeContainer,
                                                 imagesAsPlaceholders: Bool) {
        for child in children {
            switch child {
            case let text as Markdown.Text:
                result.append(AttributedString(text.string, attributes: container))
            case is SoftBreak, is LineBreak:
                result.append(AttributedString("\n", attributes: container))
            case let code as InlineCode:
                var next = container; next.inlinePresentationIntent = intent.union(.code)
                result.append(AttributedString(code.code, attributes: next))
            case let strong as Strong:
                let nextIntent = intent.union(.stronglyEmphasized)
                var next = container; next.inlinePresentationIntent = nextIntent
                appendInline(strong.children, into: &result, intent: nextIntent, link: link, container: next, imagesAsPlaceholders: imagesAsPlaceholders)
            case let emphasis as Emphasis:
                let nextIntent = intent.union(.emphasized)
                var next = container; next.inlinePresentationIntent = nextIntent
                appendInline(emphasis.children, into: &result, intent: nextIntent, link: link, container: next, imagesAsPlaceholders: imagesAsPlaceholders)
            case let strike as Strikethrough:
                let nextIntent = intent.union(.strikethrough)
                var next = container; next.inlinePresentationIntent = nextIntent
                appendInline(strike.children, into: &result, intent: nextIntent, link: link, container: next, imagesAsPlaceholders: imagesAsPlaceholders)
            case let anchor as Markdown.Link:
                let resolved = anchor.destination.flatMap(URL.init(string:)) ?? link
                var next = container; if let resolved { next.link = resolved }
                appendInline(anchor.children, into: &result, intent: intent, link: resolved, container: next, imagesAsPlaceholders: imagesAsPlaceholders)
            case let image as Markdown.Image:
                // Images are not loaded inline; the alt text (or the source) keeps the meaning.
                let alt = image.plainText
                let text = imagesAsPlaceholders ? "[Image not shown: \(alt.isEmpty ? "inline image" : alt)]" : (alt.isEmpty ? image.source ?? "" : alt)
                var next = container; if imagesAsPlaceholders { next.link = nil }
                result.append(AttributedString(text, attributes: next))
            case let html as InlineHTML:
                result.append(AttributedString(html.rawHTML, attributes: container))
            case let symbol as SymbolLink:
                var next = container; next.inlinePresentationIntent = intent.union(.code)
                result.append(AttributedString(symbol.destination ?? "", attributes: next))
            default:
                appendInline(child.children, into: &result, intent: intent, link: link, container: container, imagesAsPlaceholders: imagesAsPlaceholders)
            }
        }
    }

    private final class Box: NSObject {
        // ARC-only teardown; reviewed in docs/isolated-deinit.md.
        nonisolated deinit {}
        let document: CompanionMarkdownDocument
        init(_ document: CompanionMarkdownDocument) { self.document = document }
    }
    nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 256
        cache.totalCostLimit = 8 * 1_024 * 1_024
        return cache
    }()
}
