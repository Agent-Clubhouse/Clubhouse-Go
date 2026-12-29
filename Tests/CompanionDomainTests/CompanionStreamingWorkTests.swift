import Foundation
import Testing
@testable import CompanionDomain

// Parser/oracle loops are CPU-bound and must not occupy MainActor while unrelated
// transport tests await its event consumer. Only the Store cases below need it.
@Suite(.serialized) struct CompanionStreamingWorkTests: Sendable {
    private func prefixes(_ source: String, chunk: Int) -> [String] {
        let bytes = Array(source.utf8)
        var end = 0, result: [String] = []
        while end < bytes.count {
            var next = min(end + chunk, bytes.count)
            while next < bytes.count && bytes[next] & 0xc0 == 0x80 { next -= 1 }
            if next == end { next = min(end + 4, bytes.count); while next < bytes.count && bytes[next] & 0xc0 == 0x80 { next += 1 } }
            result.append(String(decoding: bytes.prefix(next), as: UTF8.self)); end = next
        }
        return result
    }

    private func renderSlices(_ source: String, id: String, streaming: Bool, counter: StreamWorkCounter? = nil) -> [CompanionMessageSlice] {
        let record: (@Sendable (CompanionStreamWork.Event) -> Void)? = counter.map { count in
            { @Sendable event in count.record(event) }
        }
        return CompanionStreamWork.$record.withValue(record) {
            CompanionMessageSlices.slices(messageID: id, text: source, streaming: streaming, budget: 350)
        }
    }

    private func expectedOracleSlices(_ source: String, id: String, streaming: Bool) -> [CompanionMessageSlice] {
        let oracle = CompanionMarkdown.parse(source, streaming: streaming)
        let groups = CompanionMessageSlices.split(oracle.blocks, budget: 350)
        return groups.enumerated().map { index, group in
            CompanionMessageSlice(id: index == 0 ? id : "\(id)#\(index)", index: index, isLast: index == groups.count - 1,
                                  continuesBlock: group.continuesBlock, blocks: group.blocks)
        }
    }

    private func compareWithOracle(_ actual: [CompanionMessageSlice], source: String, id: String, streaming: Bool) throws -> (equal: Bool, byteEqual: Bool) {
        let expected = expectedOracleSlices(source, id: id, streaming: streaming)
        let equal = actual == expected
        let byteEqual = try streamingBlockBytes(actual.flatMap(\.blocks)) == streamingBlockBytes(expected.flatMap(\.blocks))
        return (equal, byteEqual)
    }

    private func assertMatchesOracle(_ actual: [CompanionMessageSlice], source: String, id: String, streaming: Bool) throws {
        let result = try compareWithOracle(actual, source: source, id: id, streaming: streaming)
        #expect(result.equal)
        #expect(result.byteEqual)
    }

    private func check(_ source: String, id: String, streaming: Bool, counter: StreamWorkCounter? = nil) throws {
        let actual = renderSlices(source, id: id, streaming: streaming, counter: counter)
        try assertMatchesOracle(actual, source: source, id: id, streaming: streaming)
    }

    /// Fixed deterministic prefix sample for the large-stream benchmark: early settlement chunks,
    /// evenly spaced checkpoints across the stream, and the final streaming prefix. Full every-prefix
    /// oracle parity is covered separately by `everyIntermediateRenderMatchesAFullParseAcrossAmbiguousBoundaries`.
    private static func oracleSampleIndices(count: Int) -> Set<Int> {
        guard count > 0 else { return [] }
        let last = count - 1
        var indices: Set<Int> = [0, min(1, last), min(2, last), last]
        for step in 1..<8 {
            indices.insert((step * last) / 8)
        }
        return indices
    }

    /// Runs synchronous parser/oracle CPU work on a `.utility` Dispatch thread so small
    /// cooperative pools keep servicing async tests and time-limited checks (#1234).
    private func offCooperativePool(_ label: String, _ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue(label: "CompanionStreamingWorkTests.\(label)", qos: .utility).async {
                continuation.resume(with: Result(catching: work))
            }
        }
    }

    @Test func boundedStructuredStreamsParseAtMostThreeTimesTheirFinalBytes() async throws {
        try await offCooperativePool("oracle") { try checkBoundedStructuredStreams() }
    }

    private func checkBoundedStructuredStreams() throws {
        // Explicit bounded benchmark contract: 128/256/512-byte transport chunks; short settled
        // paragraphs, four-item lists and closed fenced code. Unbounded blocks/reference syntax
        // have separate correctness/fallback coverage, not a universal linear-parse claim.
        for chunk in [128, 256, 512] {
            let paragraphs = (0..<480).map { "Paragraph \($0) for chunk \(chunk): **Keep** the café and e\u{301} text exact while the next short sentence arrives.\n\n" }.joined()
            let structured = (0..<300).map { "Section \($0), chunk \(chunk).\n\n- first small item\n- second **bold** item\n- third `code` item\n- fourth item\n\nNext paragraph.\n\n```swift\nlet count = \($0)\nprint(count)\n```\n\n" }.joined()
            for (name, source) in [("paragraphs", paragraphs), ("structured", structured)] {
                let counter = StreamWorkCounter(), id = "work-\(name)-\(chunk)"
                let chunks = prefixes(source, chunk: chunk)
                let sampled = Self.oracleSampleIndices(count: chunks.count)
                for (index, prefix) in chunks.enumerated() {
                    let actual = renderSlices(prefix, id: id, streaming: true, counter: counter)
                    #expect(!actual.isEmpty)
                    if sampled.contains(index) {
                        try assertMatchesOracle(actual, source: prefix, id: id, streaming: true)
                    }
                }
                let finalSettled = renderSlices(source, id: id, streaming: false, counter: counter)
                try assertMatchesOracle(finalSettled, source: source, id: id, streaming: false)
                let work = counter.snapshot
                print("STREAM_PARSE_BENCH kind=\(name) chunk=\(chunk) L=\(source.utf8.count) requests=\(chunks.count + 1) parsed=\(work.parsed) fallbacks=\(work.fallbacks)")
                #expect(work.parsed > 0)
                #expect(work.parsed <= 3 * source.utf8.count)
            }
        }
    }

    @Test func splitInlineLinksKeepUsingTheSettledPrefix() async throws {
        try await offCooperativePool("split-links") {
            let counter = StreamWorkCounter()
            let id = "split-inline"
            var text = "An introduction.\n\n"
            for index in 0..<32 {
                for chunk in ["See [the café", " guide](docs/guide-\(index).md).\n\n", "Inspect array[0] at **step** \(index).\n\n"] {
                    text += chunk
                    try check(text, id: id, streaming: true, counter: counter)
                }
            }
            try check(text, id: id, streaming: false, counter: counter)
            let work = counter.snapshot
            #expect(work.parsed > 0 && work.parsed <= 3 * text.utf8.count)
            #expect(work.fallbacks == 0)
        }
    }

    @Test func recordedBlankEndsUseUTF8OffsetsAndExcludeFencesAndIncompleteLines() {
        let prefix = "É\n \t\n"
        let complete = prefix + "~~~\n\n~~~\n\n"
        let source = complete + "\t"
        let split = CompanionMarkdown.splitUnsettledTail(source, recordBoundaries: true)
        #expect(split.blankEnds == [0, prefix.utf8.count, 0, 0, 0, complete.utf8.count])
        #expect(CompanionMarkdown.splitUnsettledTail(source).blankEnds.isEmpty)
    }

    @Test func aLongBlankRunLeavesOnlyTheFollowingBlockToParseOnAppend() throws {
        let gap = String(repeating: " \t\n", count: 4_096)
        let cache = CompanionStreamingRenderCache()
        var message = CompanionMessage(id: "long-gap", role: .assistant, text: "Café.\n" + gap + "Ne", isStreaming: true)
        let initial = cache.slices(messageID: message.id, text: message.text, streaming: true,
                                   budget: 350, revision: message.streamRevision)
        try assertMatchesOracle(initial, source: message.text, id: message.id, streaming: true)

        message.appendStreamingText("xt.")
        let counter = StreamWorkCounter()
        let next = CompanionStreamWork.$record.withValue({ counter.record($0) }) {
            cache.slices(messageID: message.id, text: message.text, streaming: true, budget: 350, revision: message.streamRevision)
        }
        try assertMatchesOracle(next, source: message.text, id: message.id, streaming: true)
        #expect(counter.snapshot.parsed == "Next.".utf8.count)
        #expect(counter.snapshot.fallbacks == 0)
    }

    @Test func blankLinesPreserveWhitespaceAtTheStartOfTheNextParagraph() throws {
        // Swift treats these as whitespace, but cmark keeps them in the next paragraph.
        for (i, space) in ["\u{0B}", "\u{0C}", "\u{85}", "\u{A0}", "\u{2003}", "\u{2028}", "\u{3000}"].enumerated() {
            let id = "markdown-space-\(i)"
            let start = "Before.\n\n \t\n\(space)\nNext"
            try check(start, id: id, streaming: true)
            try check(start + " **word**.", id: id, streaming: true)
            try check(start + " **word**.", id: id, streaming: false)
        }
    }

    @Test func definitionMarkersAreRecognizedByBytesAcrossStreamUpdates() throws {
        for mark in ["\u{301}", "\u{FE0F}", "\u{200D}", ""] {
            let cache = CompanionStreamingRenderCache()
            var message = CompanionMessage(id: "reference", role: .assistant, text: "", isStreaming: true)
            for delta in ["[ref]:\(mark)x\n\nUse [ref].\n\n", "Again [ref].", ""] {
                if delta.isEmpty { message.isStreaming = false }
                else { message.appendStreamingText(delta) }
                let actual = cache.slices(messageID: message.id, text: message.text, streaming: message.isStreaming,
                                          budget: 350, revision: message.streamRevision)
                try assertMatchesOracle(actual, source: message.text, id: message.id, streaming: message.isStreaming)
            }
        }
    }

    @Test func sampledOracleCatchesDeliberatelyBrokenRenders() throws {
        let sampled = Self.oracleSampleIndices(count: 401)
        #expect(sampled.contains(0))
        #expect(sampled.contains(1))
        #expect(sampled.contains(2))
        #expect(sampled.contains(200))
        #expect(sampled.contains(400))

        let source = "Paragraph 0: **Keep** the caf\u{00E9} text exact.\n\nParagraph 1: done."
        for streaming in [true, false] {
            let id = "oracle-neg-\(streaming)"
            let actual = renderSlices(source, id: id, streaming: streaming)
            let good = try compareWithOracle(actual, source: source, id: id, streaming: streaming)
            #expect(good.equal && good.byteEqual)

            // Deliberately drop a block (structural mismatch).
            let truncated = [CompanionMessageSlice(id: id, index: 0, isLast: true, continuesBlock: false, blocks: Array(actual.flatMap(\.blocks).dropLast()))]
            let brokenStruct = try compareWithOracle(truncated, source: source, id: id, streaming: streaming)
            #expect(!brokenStruct.equal && !brokenStruct.byteEqual)

            // Deliberately replace NFC "café" with canonically equal NFD "cafe\u{301}" (byte-signature mismatch).
            let nfdBlocks = CompanionMarkdown.parse(source.replacingOccurrences(of: "caf\u{00E9}", with: "cafe\u{0301}"), streaming: streaming).blocks
            let nfdSlices = [CompanionMessageSlice(id: id, index: 0, isLast: true, continuesBlock: false, blocks: nfdBlocks)]
            let brokenBytes = try compareWithOracle(nfdSlices, source: source, id: id, streaming: streaming)
            #expect(brokenBytes.equal && !brokenBytes.byteEqual)
        }
    }

    @Test func everyIntermediateRenderMatchesAFullParseAcrossAmbiguousBoundaries() async throws {
        try await offCooperativePool("ambiguous-boundaries") {
            let sources = [
                "Intro **bold**.\n\nTitle\n---\n\n| a | b |\n|---|---|\n| é | x |\n\nAfter.",
                "- one\n\n- two\n\n1. three\n\n1. four\n\n1\n. five\n\nEnd.",
                "- one\n\n1" + ". two\n\n> quote\n>\n> continued\n\n    code\n\nNext.",
                "Paragraph\n\n```swift\n\n| not a table |\nlet values = [1, 2]\n```\n\nAfter.",
                "Intro\n\n```\nx\n```\n| table |\n|---|\n| y |\n\nDone.",
                "Use [ref].\n\n\u{FEFF}Again [ref].",
                "Read [a [b]](guide.md).\n\nNext.\n\n[b]: /inner\n",
                "Use [ref].\n\n\u{FEFF}Again [ref].\n\n[ref]: target\n",
                "Intro.\n\nRead [the guide](docs/guide.md) and ![plot](chart.png).\n\nAfter.",
                "Intro.\n\n| a | b |\n|---|---|\n| [see](doc.md) | [later] |\n\n[later]: /path\n",
                "Intro.\n\n- [first](notes.md)\n- [late][ref]\n\nAfter.\n\n[ref]: /target\n",
                "Intro.\n\nNext [ref]\n\n[ref]: /target\n\nUse [ref].",
                "Use [later] and ![image][later].\n\nText.\n\n[later]: https://example.com \"Title\"\n",
                "First.\n\n> [id]: /path\n\nUse [id].\n\nLast.",
                "A <details>\n\n<details>\n<summary>More</summary>\n\ninside\n\n</details>\n\nAfter.",
                "    ```\n\nParagraph.\n\n| a | b |\n|---|---|\n| x | y |\n\nDone.",
                "<pre>\n```\n</pre>\n\nParagraph.\n\n| a |\n|---|\n| b |\n\nDone.",
                "    ```\n\nParagraph.\n\n```\n\n| a |\n|---|\n| b |\n\nDone.",
                "É e\u{301} 👩🏽‍💻 **format**.\r\n\r\nNext _paragraph_ https://example.com/a?x=1&y=2.\r\n",
                "Links https://example.com/path_(one), **https://example.com/q**.\n\nNext.\n\nEnd.",
                String(repeating: "A long **open** paragraph without a block boundary. ", count: 380)
            ]
            for (index, source) in sources.enumerated() {
                for chunk in [1, 7, 127] {
                    // The large unbounded fallback uses realistic chunks rather than a quadratic test workload.
                    if source.utf8.count > 4_000 && chunk < 127 { continue }
                    let id = "correct-\(index)-\(chunk)"
                    for prefix in prefixes(source, chunk: chunk) { try check(prefix, id: id, streaming: true) }
                    try check(source, id: id, streaming: false)
                }
            }
        }
    }

    @Test func tableCopyMarkdownKeepsItsFullDocumentSiblingContext() throws {
        let table = "| a | b |\n|---|---|\n| café | e\u{301} |\n\n"
        for (index, prefix) in ["", "Intro.\n\n", "## Heading\n\n", "```\ncode\n```\n\n",
                                "> Quote\n\n", "- one\n- two\n\nNext.\n\n"].enumerated() {
            for chunk in [1, 7, 127] {
                let source = prefix + table + "After."
                let id = "table-context-\(index)-\(chunk)"
                for text in prefixes(source, chunk: chunk) { try check(text, id: id, streaming: true) }
                try check(source, id: id, streaming: false)
                let document = CompanionMarkdown.document(source, messageID: id)
                let copied = try #require(document.blocks.compactMap { block -> String? in
                    if case .table(let value) = block { return value.markdown }; return nil
                }.first)
                #expect(copied.hasPrefix("\n\n") == !prefix.isEmpty,
                        "Copy/Share Markdown retains the parser's first/non-first table distinction")
            }
        }
    }

    @Test func rawFenceDisagreementCannotSettleAnOpenParsedCodeBlock() throws {
        for (index, marker) in ["```", "~~~"].enumerated() {
            // The first marker is indented code for cmark but opens the legacy raw
            // fence scan. The second closes that scan while opening real fenced code.
            let source = "Before.\n\n    \(marker)\n\nParagraph.\n\n\(marker)\n\n| a |\n|---|\n| b |\n\nDone."
            for chunk in [1, 7, 127] {
                let id = "open-parsed-code-\(index)-\(chunk)"
                for text in prefixes(source, chunk: chunk) { try check(text, id: id, streaming: true) }
                try check(source, id: id, streaming: false)
                let blocks = CompanionMarkdown.document(source, messageID: id).blocks
                #expect(!blocks.contains { if case .table = $0 { true } else { false } })
                #expect(blocks.contains { if case .code(_, let code) = $0 { code.contains("| a |") && code.contains("Done.") } else { false } })
            }
        }
    }

    @Test func openHTMLBlocksCannotSettleAtTheUnparsedTailBoundary() throws {
        for (index, tags) in [("<pre>", "</pre>"), ("<!--", "-->"), ("<?target", "?>"),
                              ("<![CDATA[", "]]>"), ("<script>", "</script>")].enumerated() {
            let source = "Before.\n\n\(tags.0)\n\n| a |\n|---|\n| b |\n\nInside.\n\n\(tags.1)\n\nAfter."
            for chunk in [1, 7, 127] {
                let id = "open-html-\(index)-\(chunk)"
                for text in prefixes(source, chunk: chunk) { try check(text, id: id, streaming: true) }
                try check(source, id: id, streaming: false)
            }
        }
    }

    @Test func replacementShorteningAndCanonicalButByteDifferentSourceDoNotReuseStaleBlocks() throws {
        for source in ["Original.\n\nTail", "Different.\n\nTail", "Short", "é\n\nTail", "e\u{301}\n\nTail", "e\u{301}\n\nTail appended", ""] {
            try check(source, id: "reused-session-id", streaming: true)
            try check(source, id: "reused-session-id", streaming: false)
        }
    }

    @Test func globalAndUnboundedFallbacksAreExercisedAndStayByteIdentical() async throws {
        try await offCooperativePool("fallbacks") {
            for (name, source) in [
                ("reference", "Intro.\n\nUse [later].\n\n[later]: https://example.com\n"),
                ("unbounded", String(repeating: "Open **compound** paragraph. ", count: 650)),
                ("crlf", "First.\r\n\r\nSecond.")
            ] {
                let counter = StreamWorkCounter()
                for prefix in prefixes(source, chunk: 127) { try check(prefix, id: "fallback-\(name)", streaming: true, counter: counter) }
                try check(source, id: "fallback-\(name)", streaming: false, counter: counter)
                print("STREAM_FALLBACK_BENCH kind=\(name) L=\(source.utf8.count) requests=\(prefixes(source, chunk: 127).count + 1) parsed=\(counter.snapshot.parsed) fallbacks=\(counter.snapshot.fallbacks)")
                #expect(counter.snapshot.fallbacks > 0)
            }
        }
    }

    @Test func settledSlicesResumeWithTheirPartlyFilledContinuation() throws {
        let cache = CompanionStreamingRenderCache()
        let id = "resumed"
        var message = CompanionMessage(id: id, role: .assistant, text: "", isStreaming: true)
        var first: [CompanionMessageSlice] = []
        for (i, delta) in [String(repeating: "a", count: 700) + "\n\n", "Short.", "\n\n",
                           String(repeating: "b", count: 300), "\n\nTail.", ""].enumerated() {
            message.appendStreamingText(delta)
            if delta.isEmpty { message.isStreaming = false }
            let slices = cache.slices(messageID: id, text: message.text, streaming: message.isStreaming,
                                      budget: 350, revision: message.streamRevision)
            try assertMatchesOracle(slices, source: message.text, id: id, streaming: message.isStreaming)
            if i == 0 {
                first = slices
                try #require(first.count == 3)
                #expect(first.last?.continuesBlock == true)
            } else {
                try #require(slices.count >= 3)
                #expect(slices[2].continuesBlock && slices[2].blocks.count == 2)
                #expect(first[2].isLast && first[2].blocks.count == 1)
            }
        }
    }

    @Test func aBudgetChangeOrLateDefinitionCanReplaceClosedSlices() throws {
        let cache = CompanionStreamingRenderCache()
        let id = "changed"
        let source = "See [ref].\n\n" + String(repeating: "Next **paragraph**.\n\n", count: 22)
        let original = cache.slices(messageID: id, text: source, streaming: true, budget: 350)
        #expect(original.count > 2)
        let wide = cache.slices(messageID: id, text: source, streaming: true, budget: 4_000)
        #expect(wide.count == 1 && wide[0].blocks == original.flatMap(\.blocks))
        _ = cache.slices(messageID: id, text: source, streaming: true, budget: 350)
        _ = cache.document(messageID: id, text: source + "Later.\n\n", streaming: true)
        for text in [source + "Later.\n\nSee [ref].", source + "Later.\n\nSee [ref].\n\n[ref]: /guide",
                     "A shorter reply.\n\nEnd."] {
            let actual = cache.slices(messageID: id, text: text, streaming: true, budget: 350)
            try assertMatchesOracle(actual, source: text, id: id, streaming: true)
        }
    }

    @Test func rebuiltSlicesKeepTheRequestedIDSpelling() {
        let cache = CompanionStreamingRenderCache()
        let text = String(repeating: "Block.\n\n", count: 23)
        _ = cache.slices(messageID: "café", text: text, streaming: true, budget: 350)
        let id = "cafe\u{301}"
        let slices = cache.slices(messageID: id, text: text + "Last.", streaming: true, budget: 350)
        #expect(slices.count > 2)
        for (index, slice) in slices.enumerated() {
            let expected = index == 0 ? id : "\(id)#\(index)"
            #expect(slice.id.utf8.elementsEqual(expected.utf8))
        }
    }

    @Test func thePreviousTailCanFillSeveralSlicesAndPartOfAContinuation() throws {
        let long = CompanionMarkdownBlock.plain(String(repeating: "a", count: 700))
        let short = CompanionMarkdownBlock.plain("Short")
        let empty = CompanionMarkdownBlock.quote([])
        let tail = [empty, short, short, short, short, short, short, short, short, short, short]
        let first = CompanionMessageSlices.layout([long] + tail, messageID: "m", budget: 350,
                                                 sharedCount: 0, previous: [], oldTail: [])
        try #require(first.count == 4)
        #expect(first[2].continuesBlock && first[2].blocks.count == 7)
        let next = CompanionMessageSlices.layout([long, .rule], messageID: "m", budget: 350,
                                                sharedCount: 1, previous: first, oldTail: tail[...])
        #expect(next.count == 3 && next.last?.isLast == true)
        #expect(next.last?.continuesBlock == true)
        #expect(next.last?.blocks == [.plain(String(repeating: "a", count: 80)), .rule])
        #expect(first.last?.blocks.count == 5)
    }

    @Test func removingAPreviouslyCutTailCannotLeavePiecesBehind() {
        let prefix = Array(repeating: CompanionMarkdownBlock.rule, count: 6)
        for old in [CompanionMarkdownBlock.plain(String(repeating: "x", count: 600)),
                    .plain(String(repeating: " ", count: 600)),
                    .quote(Array(repeating: .rule, count: 6))] {
            let first = CompanionMessageSlices.layout(prefix + [old], messageID: "m", budget: 100,
                                                     sharedCount: 0, previous: [], oldTail: [])
            let next = CompanionMessageSlices.layout(prefix, messageID: "m", budget: 100,
                                                    sharedCount: prefix.count, previous: first, oldTail: [old])
            #expect(next.map { $0.blocks.count } == [2, 2, 2])
            #expect(next.flatMap(\.blocks) == prefix)
            #expect(next.last?.isLast == true)
        }
    }

    @Test func cacheKeepsOnePrefixPerIDWithByteAndEntryLimitsAndHonoursBudgetChanges() {
        let cache = CompanionStreamingRenderCache(maxBytes: 16_384, maxEntries: 2)
        for i in 1...30 {
            let source = "Paragraph.\n\n" + String(repeating: "x", count: i)
            #expect(cache.document(messageID: "same", text: source, streaming: true) == CompanionMarkdown.parse(source, streaming: true))
            #expect(cache.storage.entries == 1)
            #expect(cache.storage.bytes <= 16_384)
        }
        for id in ["two", "three"] { _ = cache.document(messageID: id, text: "Another.", streaming: false) }
        #expect(cache.storage.entries == 2)
        let oversized = String(repeating: "x", count: 2_000)
        #expect(cache.document(messageID: "large", text: oversized, streaming: false) == CompanionMarkdown.parse(oversized))
        #expect(cache.storage.bytes <= 16_384 && cache.storage.entries <= 2)
        let source = String(repeating: "Paragraph of **formatted** text.\n\n", count: 5)
        let narrow = cache.slices(messageID: "budgets", text: source, streaming: false, budget: 100)
        let wide = cache.slices(messageID: "budgets", text: source, streaming: false, budget: 1_200)
        #expect(narrow.count > wide.count)
        #expect(narrow.flatMap(\.blocks) == wide.flatMap(\.blocks))
    }

    /// A cache miss for these nonempty messages must parse some source bytes.
    private func didParse(_ cache: CompanionStreamingRenderCache, _ id: String, _ text: String, streaming: Bool) -> Bool {
        let counter = StreamWorkCounter()
        _ = CompanionStreamWork.$record.withValue({ counter.record($0) }) {
            cache.document(messageID: id, text: text, streaming: streaming)
        }
        return counter.snapshot.parsed > 0
    }

    @Test func theLeastRecentlyReadMessageMakesRoom() {
        let cache = CompanionStreamingRenderCache(maxEntries: 3)
        func parses(_ id: String) -> Bool { didParse(cache, id, "Text of \(id).", streaming: false) }
        #expect(["a", "b", "c"].allSatisfy(parses))
        #expect(!parses("a"), "Reading a message again makes it the newest")
        #expect(parses("d"))
        #expect(!parses("a") && !parses("c") && !parses("d"))
        #expect(parses("b"), "It was the oldest when the fourth one arrived")
    }

    @Test func onlyAnotherStreamCanDisplaceTheOldestLiveRender() {
        let cache = CompanionStreamingRenderCache(maxEntries: 2)
        func liveMiss(_ id: String) -> Bool { didParse(cache, id, "Live text.", streaming: true) }
        #expect(liveMiss("a"))
        #expect(didParse(cache, "c", "Settled.", streaming: false))
        #expect(liveMiss("b"))
        #expect(!liveMiss("b"))
        #expect(!liveMiss("a"), "The new stream displaced the newer settled row c before stream a")
        let full = cache.storage.bytes
        #expect(didParse(cache, "c", "Settled.", streaming: false))
        #expect(didParse(cache, "c", "Settled.", streaming: false), "The first read could not be admitted")
        #expect(cache.storage.bytes == full)
        #expect(liveMiss("d"))
        #expect(!liveMiss("a"))
        #expect(!liveMiss("d"))
        #expect(liveMiss("b"), "The older stream made room for d")
    }

    @Test func aLargeSettledRenderEvictsMultipleRowsButKeepsTheLiveTail() {
        let text = String(repeating: "w", count: 64)
        // Fit one large settled row alongside the stream without coupling this test to the cost formula.
        let probe = CompanionStreamingRenderCache()
        _ = probe.document(messageID: "s", text: "stream", streaming: true)
        let liveBytes = probe.storage.bytes
        _ = probe.document(messageID: "d", text: text, streaming: false)
        let limit = probe.storage.bytes

        let cache = CompanionStreamingRenderCache(maxBytes: limit)
        #expect(didParse(cache, "s", "stream", streaming: true))
        for id in ["a", "b", "c"] { #expect(didParse(cache, id, id, streaming: false)) }
        #expect(cache.storage.entries == 4)
        #expect(didParse(cache, "d", text, streaming: false))
        #expect(cache.storage.entries == 2)
        #expect(cache.storage.bytes == limit)
        #expect(!didParse(cache, "s", "stream", streaming: true))
        #expect(!didParse(cache, "d", text, streaming: false))

        // Removing d is insufficient for this insert. Reject the new row and account for d only once.
        #expect(didParse(cache, "e", text + "x", streaming: false))
        #expect(cache.storage.entries == 1)
        #expect(cache.storage.bytes == liveBytes)
        #expect(!didParse(cache, "s", "stream", streaming: true))
    }

    @Test func refreshingALiveRenderCanMoveTheRowThatOwnsAnOlderStream() {
        let first = "\u{e9}", second = "e\u{301}"
        let text = String(repeating: "b", count: 60)
        let probe = CompanionStreamingRenderCache()
        _ = probe.document(messageID: second, text: text, streaming: true)
        _ = probe.document(messageID: "hot", text: "Hot.", streaming: true)
        let limit = probe.storage.bytes

        let cache = CompanionStreamingRenderCache(maxBytes: limit)
        #expect(didParse(cache, first, "A", streaming: true))
        #expect(didParse(cache, "settled", "B", streaming: false))
        #expect(didParse(cache, "hot", "Hot.", streaming: true))
        #expect(cache.storage.entries == 3)
        #expect(didParse(cache, second, text, streaming: true))
        #expect(cache.storage.entries == 2 && cache.storage.bytes == limit)
        #expect(!didParse(cache, "hot", "Hot.", streaming: true))
        #expect(!didParse(cache, second, text, streaming: true))

        // Settling while growing cannot evict the other stream. The old parse is gone.
        #expect(didParse(cache, second, text + "!", streaming: false))
        #expect(cache.storage.entries == 1)
        #expect(!didParse(cache, "hot", "Hot.", streaming: true))
        #expect(didParse(cache, second, text, streaming: true))
        #expect(cache.storage.bytes == limit)
    }

    @Test func prefixesAreComparedByteForByte() {
        #expect("caf\u{E9} text".hasExactPrefix("caf\u{E9}") && "same".hasExactPrefix("same") && "x".hasExactPrefix(""))
        #expect(!"caf\u{E9}".hasExactPrefix("cafe\u{301}") && !"cafe\u{301}".hasExactPrefix("caf\u{E9}"))
        #expect("cafe\u{301}".hasExactPrefix("cafe"), "A prefix may end inside a character")
        #expect(!"short".hasExactPrefix("shorter") && !"".hasExactPrefix("a") && "".hasExactPrefix(""))
        let bridged = NSString(string: "caf\u{E9} \u{1F44D} text") as String
        #expect(bridged.hasExactPrefix("caf\u{E9} \u{1F44D}") && !bridged.hasExactPrefix("caf\u{E9} \u{1F44E}"))
    }

    @Test func settledTranscriptWalksDoNotEvictTheLiveParseFrontier() async throws {
        try await offCooperativePool("settled-frontier") {
            let cache = CompanionStreamingRenderCache(maxBytes: 1_048_576, maxEntries: 2)
            let source = (0..<80).map { "Paragraph \($0) has **formatted** text and a short second sentence.\n\n" }.joined()
            let counter = StreamWorkCounter()
            for prefix in prefixes(source, chunk: 128) {
                for row in 0..<20 { _ = cache.document(messageID: "settled-\(row)", text: "A settled note \(row).", streaming: false) }
                let actual = CompanionStreamWork.$record.withValue({ counter.record($0) }) {
                    cache.document(messageID: "live", text: prefix, streaming: true)
                }
                let actualBytes = try streamingBlockBytes(actual.blocks)
                let expectedBytes = try streamingBlockBytes(CompanionMarkdown.parse(prefix, streaming: true).blocks)
                #expect(actualBytes == expectedBytes)
                #expect(cache.storage.entries <= 2)
            }
            #expect(counter.snapshot.parsed <= 3 * source.utf8.count)
            // A settled arrival cannot displace two active entries even when the entry limit is full.
            _ = cache.document(messageID: "second-live", text: "Still streaming", streaming: true)
            let before = counter.snapshot.parsed
            _ = cache.document(messageID: "settled-arrival", text: "Finished", streaming: false)
            _ = CompanionStreamWork.$record.withValue({ counter.record($0) }) {
                cache.document(messageID: "live", text: source, streaming: true)
            }
            #expect(counter.snapshot.parsed == before)
        }
    }

    @Test @MainActor func deltasInFiveThousandItemsUseConstantIDWorkAndKeepOldSnapshots() {
        let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "agent")
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let items: [CompanionTimelineItem] = (0..<5_000).map { .message(.init(id: "m\($0)", role: .assistant, text: "Original", isStreaming: $0 == 4_999)) }
        store.apply(.timeline(target, items: items, sequence: 1, reset: true, sessionID: "session"))
        let frozen = store.conversation(for: target)
        let counter = StreamWorkCounter()
        CompanionStreamWork.$record.withValue({ counter.record($0) }) {
            for seq in 2...101 { store.apply(.textDelta(target, messageID: "m4999", text: " x", sequence: seq)) }
            store.apply(.streamFinished(target, messageID: "m4999", sequence: 102))
        }
        print("STREAM_ID_BENCH items=5000 updates=101 comparisons=\(counter.snapshot.comparisons)")
        #expect(counter.snapshot.comparisons <= 101)
        guard case .message(let old) = frozen.items[4_999], case .message(let current) = store.conversation(for: target).items[4_999] else { Issue.record("Missing reply"); return }
        #expect(old.text == "Original")
        #expect(current.text == "Original" + String(repeating: " x", count: 100))
        #expect(!current.isStreaming)
    }

    @Test @MainActor func messageIndexPreservesFirstDeltaLastUpsertAndRebuildsAfterHistoryReplacement() {
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        store.apply(.timeline(target, items: [.message(.init(id: "same", role: .assistant, text: "first")), .message(.init(id: "same", role: .assistant, text: "last"))], sequence: 1, reset: true, sessionID: "old"))
        store.apply(.textDelta(target, messageID: "same", text: " delta", sequence: 2))
        store.apply(.upsert(target, .message(.init(id: "same", role: .assistant, text: "upsert")), sequence: 3))
        let texts = store.conversation(for: target).items.compactMap { if case .message(let m) = $0 { m.text } else { nil } }
        #expect(texts == ["first delta", "upsert"])
        store.apply(.timeline(target, items: [.message(.init(id: "different", role: .assistant, text: "new"))], sequence: 4, reset: true, sessionID: "new"))
        store.apply(.textDelta(target, messageID: "same", text: "created", sequence: 5))
        store.apply(.streamFinished(target, messageID: "same", sequence: 6))
        #expect(store.conversation(for: target).items.count == 2)
        guard case .message(let last) = store.conversation(for: target).items.last else { Issue.record("Missing appended reply"); return }
        #expect(last.text == "created" && !last.isStreaming)
    }
}

private final class StreamWorkCounter: @unchecked Sendable {
    struct Counts { var parsed = 0; var comparisons = 0; var fallbacks = 0 }
    private let lock = NSLock()
    private var counts = Counts()
    func record(_ event: CompanionStreamWork.Event) {
        lock.withLock {
            switch event { case .parsedBytes(let n): counts.parsed += n; case .scannedBytes: break
            case .messageIDComparison: counts.comparisons += 1; case .fallback: counts.fallbacks += 1
            case .historyItemsRead, .conversationSync, .completedToolPathScan: break }
        }
    }
    var snapshot: Counts { lock.withLock { counts } }
}

/// An independent byte signature supplements Equatable, whose Strings allow canonical equivalence.
func streamingBlockBytes(_ blocks: [CompanionMarkdownBlock]) throws -> Data {
    func runs(_ value: AttributedString) -> [[Any]] {
        value.runs.map { [String(value[$0.range].characters), $0.inlinePresentationIntent?.rawValue ?? 0, $0.link?.absoluteString ?? ""] }
    }
    func block(_ value: CompanionMarkdownBlock) -> [Any] {
        switch value {
        case .paragraph(let text): ["p", runs(text)]
        case .heading(let level, let text): ["h", level, runs(text)]
        case .plain(let source): ["raw", source]
        case .rule: ["hr"]
        case .code(let language, let code): ["code", language ?? "", code]
        case .quote(let children): ["quote", children.map(block)]
        case .list(let list): ["list", list.start ?? -1, list.items.map { [$0.checkbox.map { $0 == .checked ? "checked" : "unchecked" } ?? "", $0.blocks.map(block)] as [Any] }]
        case .table(let table): ["table", table.markdown, table.alignments.map { String(describing: $0) }, table.header.map(runs), table.rows.map { $0.map(runs) }]
        }
    }
    return try JSONSerialization.data(withJSONObject: blocks.map(block), options: [.sortedKeys])
}
