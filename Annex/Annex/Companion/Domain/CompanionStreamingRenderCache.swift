import Foundation
import Markdown
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// One current source per message, with an explicit cost/entry budget. The lock protects only
/// value storage; it does not retain a view, callback or service. Equal IDs from different sessions
/// are safe: exact UTF-8 append validation is required before any settled prefix can be reused.
nonisolated final class CompanionStreamingRenderCache: @unchecked Sendable {
    nonisolated deinit {}
    private let lock: NSLock = NSLock()
    private var entries: [String: Entry] = [:]
    private var accessClock: UInt64 = 0
    private var retainedBytes = 0
    private let maxBytes: Int
    private let maxEntries: Int

    init(maxBytes: Int = 8 * 1_024 * 1_024, maxEntries: Int = 400) {
        self.maxBytes = max(0, maxBytes); self.maxEntries = max(0, maxEntries)
    }

    var storage: (entries: Int, bytes: Int) { lock.withLock { (entries.count, retainedBytes) } }

    func document(messageID: String, text: String, streaming: Bool) -> CompanionMarkdownDocument {
        access(messageID) { $0.render(text, streaming: streaming) }
    }

    func slices(messageID: String, text: String, streaming: Bool, budget: Int, revision: CompanionStreamRevision? = nil) -> [CompanionMessageSlice] {
        access(messageID) { entry in
            let document = entry.render(text, streaming: streaming, revision: revision)
            if entry.budget != budget {
                let groups = CompanionMessageSlices.split(document.blocks, budget: budget)
                entry.slices = groups.enumerated().map { index, group in
                    CompanionMessageSlice(id: index == 0 ? messageID : "\(messageID)#\(index)", index: index,
                        isLast: index == groups.count - 1, continuesBlock: group.continuesBlock, blocks: group.blocks)
                }
                entry.budget = budget
            }
            return entry.slices
        }
    }

    private func access<Result>(_ id: String, body: (inout Entry) -> Result) -> Result {
        lock.withLock {
            var entry = entries.removeValue(forKey: id) ?? Entry()
            retainedBytes -= entry.cost
            accessClock &+= 1
            entry.lastAccess = accessClock
            let result = body(&entry)
            // The multiplier charges source plus rendered strings/attributes and slice copies;
            // explicit per-block overhead also bounds a source containing many tiny blocks.
            entry.cost = (id.utf8.count + entry.source.utf8.count) * 16
                + (entry.document.blocks.count + entry.settled.count + entry.slices.count) * 128
            guard entry.cost <= maxBytes, maxEntries > 0 else { return result }
            while entries.count >= maxEntries || retainedBytes > maxBytes - entry.cost {
                // A settled transcript walk must not displace the live parse frontier.
                guard let victim = evictionCandidate(),
                      entry.streaming == true || entries.values[victim].streaming != true else { return result }
                retainedBytes -= entries.remove(at: victim).value.cost
            }
            entries[id] = entry
            retainedBytes += entry.cost
            return result
        }
    }

    /// Prefer settled rows, then the least recent access. Compare indices so the minimum
    /// doesn't carry an entire parsed document and its slices through the scan.
    /// Use the result before the next mutation, while still holding the lock.
    private func evictionCandidate() -> Dictionary<String, Entry>.Index? {
        let values = entries.values
        return entries.indices.min { lhs, rhs in
            let a = values[lhs], b = values[rhs]
            let aLive = a.streaming == true, bLive = b.streaming == true
            return aLive == bLive ? a.lastAccess < b.lastAccess : bLive
        }
    }

    private struct Entry {
        var source: String = ""
        var revision: CompanionStreamRevision?
        var streaming: Bool?
        var settled: [CompanionMarkdownBlock] = []
        var settledBytes: Int = 0
        var document: CompanionMarkdownDocument = .init(blocks: [])
        var budget: Int?
        var slices: [CompanionMessageSlice] = []
        var referenceDependent: Bool = false
        var cost: Int = 0
        var lastAccess: UInt64 = 0

        mutating func render(_ text: String, streaming nextStreaming: Bool, revision nextRevision: CompanionStreamRevision? = nil) -> CompanionMarkdownDocument {
            defer { revision = nextRevision }
            let appending: Bool
            if let nextRevision {
                // Only the message mutation site can advance this witness. Source replacements
                // get a fresh generation, even if String equality considers their UTF-8 equal.
                precondition(nextRevision.byteCount == text.utf8.count)
                if revision == nextRevision && streaming == nextStreaming { return document }
                appending = revision?.isExtended(by: nextRevision) ?? false
            } else {
                CompanionStreamWork.record?(.scannedBytes(source.utf8.count))
                if streaming == nextStreaming && source.utf8.count == text.utf8.count && text.hasExactPrefix(source) { return document }
                CompanionStreamWork.record?(.scannedBytes(source.utf8.count))
                appending = text.hasExactPrefix(source)
            }
            if !appending {
                settled = []; settledBytes = 0; referenceDependent = false
            }
            // Reference definitions can alter ANY earlier inline; never reuse a prefix then.
            // CR/CRLF source positions and an unbounded compound tail also use the legacy parser.
            let containsCR: Bool
            if let nextRevision { containsCR = nextRevision.containsCR }
            else {
                CompanionStreamWork.record?(.scannedBytes(text.utf8.count))
                containsCR = text.utf8.contains(13)
            }
            if referenceDependent || containsCR || text.utf8.count - settledBytes > 16 * 1_024 {
                return full(text, streaming: nextStreaming)
            }
            let suffix = Self.suffix(text, after: settledBytes)
            // A partial link or a literal bracket cannot change earlier blocks. A definition
            // can, so reparse the entire source as soon as its marker appears. cmark requires
            // adjacent ] and : bytes, even if a combining mark follows the colon. A settled
            // boundary always follows a newline, so it cannot divide this pair.
            var afterBracket = false
            for byte in suffix.utf8 {
                if afterBracket && byte == UInt8(ascii: ":") {
                    referenceDependent = true
                    return full(text, streaming: nextStreaming)
                }
                afterBracket = byte == UInt8(ascii: "]")
            }
            // cmark strips a BOM at the start of its input. At a suffix boundary that
            // scalar belongs to the message, so let cmark see its original position.
            if settledBytes > 0 && suffix.utf8.starts(with: "\u{FEFF}".utf8) {
                return full(text, streaming: nextStreaming)
            }
            let split = nextStreaming ? CompanionMarkdown.splitUnsettledTail(suffix) : (settled: suffix, tail: nil as String?)
            let markup = AnnexTelemetry.shared.measurePerformance(.markdownParse, textBytes: split.settled.utf8.count) {
                CompanionMarkdown.markup(split.settled)
            }
            let children = Array(markup.children)
            // Markup.format() is context-sensitive: for example a table emits two
            // leading newlines when it has a preceding sibling. Parsing the suffix
            // alone loses that context after a prefix settles. Reparent for conversion
            // with a non-rendered sibling; keep the original nodes/ranges for boundary
            // admission, and never change the legacy full-document formatter.
            let conversionChildren: [Markup]
            if settledBytes > 0 {
                let context = Document([Paragraph() as BlockMarkup] + Array(markup.blockChildren))
                conversionChildren = Array(context.children.dropFirst())
            } else { conversionChildren = children }
            let perChild = conversionChildren.map { CompanionMarkdown.blocks(from: $0, imagesAsPlaceholders: false) }
            var blocks = settled + perChild.flatMap { $0 }
            if let tail = split.tail { blocks.append(.plain(tail)) }
            document = .init(blocks: blocks)
            if nextStreaming {
                let boundary = Self.boundary(in: suffix, children: children)
                if boundary.bytes > 0 {
                    settled.append(contentsOf: perChild.prefix(boundary.children).flatMap { $0 })
                    settledBytes += boundary.bytes
                }
            }
            source = text; streaming = nextStreaming; budget = nil; slices = []
            return document
        }

        private mutating func full(_ text: String, streaming nextStreaming: Bool) -> CompanionMarkdownDocument {
            CompanionStreamWork.record?(.fallback)
            settled = []; settledBytes = 0
            document = AnnexTelemetry.shared.measurePerformance(.markdownParse, textBytes: text.utf8.count) {
                CompanionMarkdown.parse(text, streaming: nextStreaming)
            }
            source = text; streaming = nextStreaming; budget = nil; slices = []
            return document
        }

        /// Native UTF-8 storage gives direct suffix access without walking the settled
        /// prefix to form a String.Index. The uncommon foreign-storage copy happens only
        /// inside a budget-admitted parse, never on each incoming transport delta.
        private static func suffix(_ text: String, after offset: Int) -> String {
            if let suffix = text.utf8.withContiguousStorageIfAvailable({ bytes in
                String(decoding: bytes.dropFirst(offset), as: UTF8.self)
            }) { return suffix }
            CompanionStreamWork.record?(.scannedBytes(text.utf8.count))
            return String(decoding: text.utf8.dropFirst(offset), as: UTF8.self)
        }

        /// Only freeze top-level blocks across a complete blank line. Lists, quotes, code and HTML
        /// can continue across blanks, so retain them until a distinct next block's first line
        /// is complete. A partial `1` / `-` must never prematurely settle the preceding list.
        /// Keeping the suffix on this same blank-line boundary also preserves the legacy
        /// splitUnsettledTail behavior (including its deliberately plain table/underline tail).
        private static func boundary(in source: String, children: [Markup]) -> (bytes: Int, children: Int) {
            let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
            var starts = [0]
            for line in lines.dropLast() { starts.append(starts.last! + line.utf8.count + 1) }
            var fence: Substring?
            var closedFenceBefore = [true]
            for line in lines.dropLast() {
                _ = CompanionMarkdown.advanceStreamingFence(line, fence: &fence)
                closedFenceBefore.append(fence == nil)
            }
            var result = (bytes: 0, children: 0)
            for (index, node) in children.enumerated() {
                guard let end = node.range?.upperBound.line, end > 0 else { continue }
                let next = index + 1 < children.count ? children[index + 1] : nil
                let nextLine = next?.range?.lowerBound.line ?? (lines.count + 1)
                // splitUnsettledTail may leave an open code/HTML node at parsed EOF
                // while the suffix contains more blank lines and a deliberately plain
                // tail. Its source range and raw-fence state cannot prove it ended.
                if node is OrderedList || node is UnorderedList || node is BlockQuote
                    || node is CodeBlock || node is HTMLBlock {
                    guard next != nil, nextLine < lines.count else { continue }
                }
                guard end < nextLine, end < lines.count else { continue }
                // Source locations are 1-based; `end` therefore indexes the following line.
                // A final empty EOF fragment is not a completed blank line.
                for blank in end..<min(nextLine - 1, lines.count - 1) where lines[blank].allSatisfy(\.isWhitespace) {
                    var cut = blank + 1
                    while cut < lines.count - 1 && lines[cut].allSatisfy(\.isWhitespace) { cut += 1 }
                    guard closedFenceBefore[cut] else { continue }
                    result = (starts[cut], index + 1)
                }
            }
            return result
        }
    }
}
