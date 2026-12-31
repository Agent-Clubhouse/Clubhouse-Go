import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// One piece of a long agent reply, shown as its own row in the conversation (#188). A row thousands of points
/// tall kept the timeline's lazy stack re-estimating its layout as you scrolled past it, which stalled the main
/// thread. Slices are cut at Markdown block boundaries (or inside a very long paragraph, list or quote) so no row is
/// much taller than the screen, and the rows still read as one reply.
struct CompanionMessageSlice: Identifiable, Equatable, Sendable {
    /// The reply's row ID for the first slice, so the reply keeps its row identity as it grows past one slice.
    let id: String
    let index: Int
    let isLast: Bool
    /// True when the slice starts partway through a paragraph, list or quote cut at the end of the slice before.
    let continuesBlock: Bool
    let blocks: [CompanionMarkdownBlock]
    /// The source has advanced beyond this exact snapshot, including a pending final parse.
    var awaitingUpdate = false
}

nonisolated enum CompanionMessageSlices {
    /// About two thirds of a phone screen of body text at the default text size.
    static let defaultBudget = 1_200

    /// The reply's slices. Earlier slices don't change as a streaming reply grows: only its last slice does, and
    /// new slices follow it, so the lazy stack keeps the sizes it has already measured.
    static func slices(messageID: String, text: String, streaming: Bool, budget: Int = defaultBudget, revision: CompanionStreamRevision? = nil) -> [CompanionMessageSlice] {
        cache.slices(messageID: messageID, text: text, streaming: streaming, budget: budget, revision: revision)
    }

    nonisolated static let cache = CompanionStreamingRenderCache()

    struct Group: Equatable {
        var blocks: [CompanionMarkdownBlock]
        var continuesBlock = false
    }

    /// Resume from the slices of the previous document only when its changing tail
    /// took exactly one piece per block. A cut can produce zero or several pieces,
    /// so rebuild if we can't locate the boundary without cutting the old tail again.
    static func layout(_ blocks: [CompanionMarkdownBlock], messageID: String, budget: Int, sharedCount: Int,
                       previous: [CompanionMessageSlice], oldTail: ArraySlice<CompanionMarkdownBlock>) -> [CompanionMessageSlice] {
        var closed = 0
        var current = Group(blocks: [])
        var start = 0
        if sharedCount > 0, previous.count > 1,
           previous[0].id.utf8.elementsEqual(messageID.utf8),
           oldTail.allSatisfy({ weight($0) <= budget }) {
            var toRemove = oldTail.count
            for index in previous.indices.reversed() {
                let slice = previous[index]
                if toRemove < slice.blocks.count {
                    // Reopen the last settled group. It may start inside a cut
                    // block, and it may still have room for part of the new tail.
                    closed = index
                    current = Group(blocks: Array(slice.blocks.dropLast(toRemove)), continuesBlock: slice.continuesBlock)
                    start = sharedCount
                    break
                }
                toRemove -= slice.blocks.count
            }
        }
        let groups = split(blocks[start...], budget: budget, startingWith: current)
        var result: [CompanionMessageSlice] = []
        result.reserveCapacity(closed + groups.count)
        result.append(contentsOf: previous.prefix(closed))
        for (offset, group) in groups.enumerated() {
            let index = result.count
            result.append(.init(id: index == 0 ? messageID : "\(messageID)#\(index)", index: index,
                                isLast: offset == groups.count - 1, continuesBlock: group.continuesBlock, blocks: group.blocks))
        }
        return result
    }

    /// Packs blocks in order into groups of at most `budget` weight. A block heavier than the budget is cut into
    /// pieces first; a block that can't be cut (code, a table, a heading) gets a group to itself.
    static func split(_ blocks: [CompanionMarkdownBlock], budget: Int) -> [Group] {
        split(blocks[...], budget: budget, startingWith: Group(blocks: []))
    }

    private static func split(_ blocks: ArraySlice<CompanionMarkdownBlock>, budget: Int, startingWith first: Group) -> [Group] {
        var groups: [Group] = []
        var current = first
        var weight = first.blocks.reduce(0) { $0 + self.weight($1) }
        func flush() {
            if !current.blocks.isEmpty { groups.append(current) }
            current = Group(blocks: [])
            weight = 0
        }
        func append(_ piece: CompanionMarkdownBlock, weight pieceWeight: Int, continues: Bool) {
            if weight > 0 && weight + pieceWeight > budget { flush() }
            if current.blocks.isEmpty { current.continuesBlock = continues }
            current.blocks.append(piece)
            weight += pieceWeight
        }
        for block in blocks {
            let blockWeight = self.weight(block)
            if blockWeight <= budget {
                append(block, weight: blockWeight, continues: false)
            } else {
                for (index, piece) in cut(block, budget: budget).enumerated() {
                    append(piece, weight: self.weight(piece), continues: index > 0)
                }
            }
        }
        flush()
        return groups.isEmpty ? [Group(blocks: [])] : groups
    }

    /// Roughly how tall a block is, in characters of body text: a line of a code block or a table row counts as a line.
    static func weight(_ block: CompanionMarkdownBlock) -> Int {
        switch block {
        case .paragraph(let text): overhead + text.characters.count
        case .plain(let text): overhead + text.count
        case .heading: overhead * 2
        case .rule: overhead
        case .list(let list): list.items.reduce(0) { $0 + itemWeight($1) }
        case .quote(let blocks): blocks.reduce(0) { $0 + weight($1) }
        // Inline, long code and tables show their start, then Show all (#180); table rows often wrap to two lines.
        case .code(_, let code):
            overhead * 2 + lineWeight * CompanionMarkdownInlineLimit.codeLinesForLayout(code)
        case .table(let table): overhead * 2 + lineWeight * 2 * min(table.rows.count + 1, CompanionMarkdownInlineLimit.tableRows + 1)
        }
    }

    private static let overhead = 40
    private static let lineWeight = 60

    private static func itemWeight(_ item: CompanionMarkdownList.Item) -> Int {
        item.blocks.reduce(0) { $0 + weight($1) }
    }

    /// Cuts a block heavier than `budget` into consecutive pieces of at most about `budget` each.
    static func cut(_ block: CompanionMarkdownBlock, budget: Int) -> [CompanionMarkdownBlock] {
        switch block {
        case .paragraph(let text):
            return cut(text, budget: budget - overhead).map { .paragraph($0) }
        case .plain(let text):
            return cut(text, spelling: text, budget: budget - overhead) { .plain(String(text[$0])) }
        case .list(let list):
            return cut(list, budget: budget)
        case .quote(let blocks):
            return split(blocks, budget: budget).map { .quote($0.blocks) }
        case .heading, .rule, .code, .table:
            return [block]
        }
    }

    /// Start each numbered piece at its offset in the original list.
    private static func cut(_ list: CompanionMarkdownList, budget: Int) -> [CompanionMarkdownBlock] {
        var pieces: [CompanionMarkdownBlock] = []
        var first = 0, total = 0
        func flush(until end: Int) {
            guard first < end else { return }
            let start = list.start.map { $0 + first }
            pieces.append(.list(.init(start: start, items: Array(list.items[first..<end]))))
            first = end
            total = 0
        }
        for (index, item) in list.items.enumerated() {
            let weight = itemWeight(item)
            if total + weight > budget { flush(until: index) }
            total += weight
        }
        flush(until: list.items.count)
        return pieces
    }

    /// Cuts text into pieces of at most `budget` characters, preferring a line break, then the end of a sentence,
    /// then a space, in the second half of each piece. Formatting is kept; whitespace at a cut is dropped.
    static func cut(_ text: AttributedString, budget: Int) -> [AttributedString] {
        cut(text.characters, spelling: String(text.characters), budget: budget) { AttributedString(text[$0]) }
    }

    private static func cut<Source: Collection, Piece>(
        _ source: Source, spelling: String, budget: Int, piece: (Range<Source.Index>) -> Piece
    ) -> [Piece] where Source.Element == Character {
        let budget = max(budget, 80)
        guard source.count > budget else { return [piece(source.startIndex..<source.endIndex)] }
        var pieces: [Piece] = []
        var cursor = source.startIndex
        // Iterate the original spelling as a String. Repeatedly reading individual
        // characters from the attributed view is much slower for long paragraphs.
        var input = spelling.makeIterator()
        var window: [Character] = []
        while true {
            // Keep one character of lookahead for sentence punctuation at the budget.
            while window.count <= budget, let c = input.next() { window.append(c) }
            if window.isEmpty { return pieces }
            let end = cutPoint(window, budget: budget)
            var keep = end
            while keep > 0 && window[keep - 1].isWhitespace { keep -= 1 }
            if keep > 0 {
                let upper = source.index(cursor, offsetBy: keep)
                pieces.append(piece(cursor..<upper))
                cursor = upper
            }
            // Drop whitespace even when it runs beyond the lookahead.
            var skip = end
            while skip < window.count && window[skip].isWhitespace { skip += 1 }
            window.removeFirst(skip)
            if window.isEmpty {
                while let c = input.next() {
                    if !c.isWhitespace {
                        window.append(c)
                        break
                    }
                    skip += 1
                }
            }
            cursor = source.index(cursor, offsetBy: skip - keep)
        }
    }

    private static func cutPoint(_ window: [Character], budget: Int) -> Int {
        guard window.count > budget else { return window.count }
        var gap, sentence: Int?
        for i in (budget / 2..<budget).reversed() {
            let c = window[i]
            if c == "\n" { return i + 1 }
            if gap == nil && c.isWhitespace { gap = i + 1 }
            if sentence == nil, c == "." || c == "!" || c == "?", window[i + 1].isWhitespace {
                sentence = i + 1
            }
        }
        return sentence ?? gap ?? budget
    }


}

/// A row the conversation lays out: a timeline row, or one slice of an agent reply.
enum CompanionTimelineEntry: Identifiable, Equatable, Sendable {
    case row(CompanionTimelineRow)
    case slice(CompanionMessage, CompanionMessageSlice)

    var id: String {
        switch self {
        case .row(let row): row.id
        case .slice(_, let slice): slice.id
        }
    }
    /// Resolve a request alias to its visible row; ordinary question and message IDs stay exact.
    static func jumpTarget(for entryID: String, in entries: [Self]) -> Self? {
        entries.first { entry in
            if entry.id == entryID { return true }
            guard case .row(let row) = entry, case .desktopQuestions = row else { return false }
            return row.contains(entryID: entryID)
        }
    }

    /// A grouped card publishes the same visible bounds for every original request bookmark.
    var frameIDs: [String] {
        if case .row(.desktopQuestions(let group)) = self { return group.questions.map { CompanionTimelineItem.question($0).id } }
        return [id]
    }

    /// The timeline row this entry shows all or part of.
    var rowID: String {
        switch self {
        case .row(let row): row.id
        case .slice(let message, _): CompanionTimelineItem.message(message).id
        }
    }
    /// True for the entry that finishes its timeline row, where links and hints for the row go.
    var endsRow: Bool {
        switch self {
        case .row: true
        case .slice(_, let slice): slice.isLast
        }
    }
    /// True when this entry belongs to an actively streaming message or an awaiting deferred slice (#1229).
    var isStreamingEntry: Bool {
        switch self {
        case .row(.item(.message(let message))): message.isStreaming
        case .slice(let message, let slice): message.isStreaming || slice.awaitingUpdate
        default: false
        }
    }
    /// Structural identity projection for the single transcript `ForEach` (#1229).
    /// Strips volatile streaming text, timestamps, and deferred Markdown blocks from actively
    /// streaming assistant slices while preserving row identity, metadata, images, and slice layout
    /// flags so streaming chunks never re-evaluate settled rows or remount any row across a section
    /// boundary.
    var structuralNormalized: Self {
        guard isStreamingEntry, case .slice(let message, let slice) = self else { return self }
        var normalizedMessage = message
        normalizedMessage.text = ""
        normalizedMessage.timestamp = nil
        normalizedMessage.isStreaming = true
        let normalizedSlice = CompanionMessageSlice(
            id: slice.id,
            index: slice.index,
            isLast: slice.isLast,
            continuesBlock: slice.continuesBlock,
            blocks: [],
            awaitingUpdate: true
        )
        return .slice(normalizedMessage, normalizedSlice)
    }
    /// The approval identifier when this entry renders a single approval card, else nil (#1229).
    var approvalID: String? {
        if case .row(.item(.approval(let approval))) = self { return approval.id }
        return nil
    }
    /// Preserves raw UTF-8 file-target distinctions across cached section/row equality gates (#1229).
    func hasRawEqualFileInputs(to other: Self) -> Bool {
        switch (self, other) {
        case (.row(let a), .row(let b)): a.hasRawEqualFileInputs(to: b)
        case (.slice(let a, _), .slice(let b, _)): a.hasRawEqualFileInputs(to: b)
        default: false
        }
    }

    /// Agent replies and activity become one entry per slice; everything else stays one entry per row.
    static func entries(for rows: [CompanionTimelineRow], budget: Int = CompanionMessageSlices.defaultBudget, deferred: CompanionDeferredMarkdown.Presentation? = nil, intent: CompanionStreamRenderIntent? = nil) -> [CompanionTimelineEntry] {
        var result: [CompanionTimelineEntry] = []
        result.reserveCapacity(rows.count)
        for row in rows {
            appendEntries(for: row, into: &result, budget: budget, deferred: deferred, intent: intent)
        }
        return result
    }

    static func entries(for row: CompanionTimelineRow, budget: Int = CompanionMessageSlices.defaultBudget, deferred: CompanionDeferredMarkdown.Presentation? = nil, intent: CompanionStreamRenderIntent? = nil) -> [CompanionTimelineEntry] {
        var result: [CompanionTimelineEntry] = []
        appendEntries(for: row, into: &result, budget: budget, deferred: deferred, intent: intent)
        return result
    }

    fileprivate static func appendEntries(
        for row: CompanionTimelineRow, into result: inout [CompanionTimelineEntry],
        budget: Int = CompanionMessageSlices.defaultBudget, newestFirst: Bool = false,
        deferred: CompanionDeferredMarkdown.Presentation?, intent: CompanionStreamRenderIntent?
    ) {
        guard case .item(.message(let message)) = row, message.role != .user else {
            result.append(.row(row))
            return
        }
        func append(_ slices: [CompanionMessageSlice]) {
            if newestFirst {
                for slice in slices.reversed() { result.append(.slice(message, slice)) }
            } else {
                for slice in slices { result.append(.slice(message, slice)) }
            }
        }
        if let deferred {
            let reserved = intent?.reserve(id: row.id, message: message) == true
            if let snapshot = deferred.snapshots[row.id], snapshot.key.source.generation == message.streamRevision.generation {
                var slices = snapshot.slices
                if snapshot.key.source != message.streamRevision || snapshot.key.streaming != message.isStreaming {
                    slices[slices.count - 1].awaitingUpdate = true
                }
                append(slices)
                return
            }
            if message.isStreaming || reserved || deferred.requestedIDs.contains(row.id) {
                // A typed pending state: no Markdown has been published yet. The message
                // view supplies its existing Responding indicator, never a fabricated parse.
                result.append(.slice(message, .init(id: row.id, index: 0, isLast: true, continuesBlock: false, blocks: [], awaitingUpdate: true)))
                return
            }
        }
        append(CompanionMessageSlices.slices(messageID: row.id, text: message.text, streaming: message.isStreaming,
                                             budget: budget, revision: message.streamRevision))
    }
}

/// The newest entries the conversation lays out (#188). The timeline is a plain stack: the lazy stack re-estimated row
/// heights, adding and dropping rows at the edge of the screen pass after pass, which stalled the main thread. Every
/// row of a plain stack is laid out, so a long history shows its newest entries first and older ones on request.
struct CompanionTimelineWindow: Equatable, Sendable {
    static let pageSize = CompanionTranscriptWindow.pageSize
    var entries: [CompanionTimelineEntry]
    /// How many older entries are left out.
    var hiddenCount: Int

    /// Number of rows expanded into entries; useful for a deterministic bound independent of timing.
    private(set) var preparedRowCount = 0
    /// Rows left out after the window. Only a window bounded from an older entry has any.
    private(set) var laterCount = 0
    /// True when `maxRetainedEntries` caused a held window start to be trimmed back to `limit`.
    private(set) var didExceedRetainedEntryCap = false

    /// The entry "Show in chat" goes to. Rows are matched by identity, so only the target row is parsed (#831).
    static func jumpEntryID(for itemID: String, in rows: [CompanionTimelineRow]) -> String? {
        guard let index = CompanionTimelineRow.lastIndex(of: itemID, in: rows) else { return nil }
        return CompanionTimelineEntry.jumpTarget(for: itemID, in: CompanionTimelineEntry.entries(for: rows[index]))?.id
    }

    /// A paused opening starts at its canonical saved entry. Older rows are not prepared until requested.
    /// Unlike the normal tail window, this opt-in boundary can begin at an existing slice within a reply.
    /// `limit` stops preparing once that many entries are in; a whole reply still crosses that edge intact.
    init?(rows: [CompanionTimelineRow], startingAt entryID: String, limit: Int = .max, deferred: CompanionDeferredMarkdown.Presentation? = nil, intent: CompanionStreamRenderIntent? = nil) {
        let result: Self? = AnnexTelemetry.shared.measurePerformance(.timelineBuild, messageCount: rows.count) {
            guard let rowIndex = CompanionTimelineRow.lastIndex(of: entryID, in: rows) else { return nil }
            let firstGroup = CompanionTimelineEntry.entries(for: rows[rowIndex], deferred: deferred, intent: intent)
            guard let canonical = CompanionTimelineEntry.jumpTarget(for: entryID, in: firstGroup),
                  let entryIndex = firstGroup.firstIndex(where: { $0.id == canonical.id }) else { return nil }
            var window = Self([], limit: 0)
            window.entries = Array(firstGroup[entryIndex...])
            window.entries.reserveCapacity(min(rows.count - rowIndex, max(0, limit)))
            var end = rowIndex + 1
            while end < rows.count && window.entries.count < limit {
                CompanionTimelineEntry.appendEntries(for: rows[end], into: &window.entries, deferred: deferred, intent: intent)
                end += 1
            }
            window.hiddenCount = rowIndex + entryIndex
            window.preparedRowCount = end - rowIndex
            window.laterCount = rows.count - end
            return window
        }
        guard let result else { return nil }
        self = result
    }

    /// Explicit user expansion only. Include the first reply's earlier slices and at least one page of entries.
    static func precedingStart(in rows: [CompanionTimelineRow], before entryID: String, count: Int = pageSize) -> String? {
        guard var rowIndex = CompanionTimelineRow.lastIndex(of: entryID, in: rows) else { return nil }
        let group = CompanionTimelineEntry.entries(for: rows[rowIndex])
        guard let canonical = CompanionTimelineEntry.jumpTarget(for: entryID, in: group),
              let entryIndex = group.firstIndex(where: { $0.id == canonical.id }) else { return nil }
        var first = entryIndex > 0 ? group.first?.id : nil
        var added = entryIndex
        while rowIndex > 0 && added < max(1, count) {
            rowIndex -= 1
            let earlier = CompanionTimelineEntry.entries(for: rows[rowIndex])
            if let id = earlier.first?.id { first = id }
            added += earlier.count
        }
        return first
    }

    /// Build newest rows first, stopping before parsing Markdown for hidden history. A whole reply still crosses
    /// the window edge intact. `hiddenCount` here counts omitted rows (only its nonzero state is presented).
    /// When `maxRetainedEntries` is set, extending past `limit` (and past any uncapped `fallbackRetaining`
    /// bookmark row) to reach `retaining` stops and trims back to `limit` / `fallbackRetaining` if the
    /// expanded entry count would exceed `maxRetainedEntries`, using the exact same `deferred` and `intent`
    /// view in a single pass with zero extra parsing passes or duplicate intent reservations.
    init(
        rows: [CompanionTimelineRow],
        limit: Int,
        retaining entryID: String? = nil,
        maxRetainedEntries: Int? = nil,
        fallbackRetaining: String? = nil,
        deferred: CompanionDeferredMarkdown.Presentation? = nil,
        intent: CompanionStreamRenderIntent? = nil
    ) {
        self = AnnexTelemetry.shared.measurePerformance(.timelineBuild, messageCount: rows.count) {
            var remaining = rows.count
            let targetLimit = max(0, limit)
            var entries: [CompanionTimelineEntry] = []
            entries.reserveCapacity(min(rows.count, targetLimit))
            var fallback = (remaining: remaining, count: 0)
            // Locate identity without preparing Markdown for history that cannot contain the bookmark.
            let retainedRow = entryID.flatMap { entryID in
                CompanionTimelineRow.lastIndex(of: entryID, in: rows)
            }
            let fallbackRow = fallbackRetaining.flatMap { entryID in
                CompanionTimelineRow.lastIndex(of: entryID, in: rows)
            }
            var exceededCap = false
            while remaining > 0 {
                let needsLimit = entries.count < targetLimit
                let needsFallback = fallbackRow.map { remaining > $0 } == true
                let needsRetained = retainedRow.map { remaining > $0 } == true
                guard needsLimit || needsFallback || needsRetained else { break }
                if !needsLimit && !needsFallback, let cap = maxRetainedEntries, entries.count >= cap {
                    exceededCap = true
                    break
                }
                remaining -= 1
                CompanionTimelineEntry.appendEntries(for: rows[remaining], into: &entries, newestFirst: true,
                                                     deferred: deferred, intent: intent)
                // A capped hold can roll back to this whole-row boundary without preparing any row twice.
                // Even a zero-limit hold keeps its newest row if it prepared one.
                if needsLimit || needsFallback || remaining == rows.count - 1 {
                    fallback = (remaining, entries.count)
                }
                if !needsLimit && !needsFallback, let cap = maxRetainedEntries, entries.count > cap {
                    exceededCap = true
                    break
                }
            }
            var window = CompanionTimelineWindow([], limit: 0)
            if exceededCap {
                remaining = fallback.remaining
                window.entries = Array(entries.prefix(fallback.count).reversed())
            } else {
                entries.reverse()
                window.entries = entries
            }
            window.hiddenCount = remaining
            window.preparedRowCount = rows.count - remaining
            window.didExceedRetainedEntryCap = exceededCap
            return window
        }
    }

    /// At least the newest `limit` entries, widened so a reply's slices are never split across the window's edge.
    init(_ all: [CompanionTimelineEntry], limit: Int) {
        var start = max(0, all.count - max(limit, 0))
        while start > 0, start < all.count, all[start - 1].rowID == all[start].rowID { start -= 1 }
        entries = Array(all[start...])
        hiddenCount = start
    }
}
