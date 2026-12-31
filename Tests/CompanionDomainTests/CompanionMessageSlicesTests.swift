import Foundation
import Testing
@testable import CompanionDomain

@Suite struct CompanionMessageSlicesTests {
    private func plain(_ text: AttributedString) -> String { String(text.characters) }
    private func paragraph(_ index: Int, words: Int = 60) -> String {
        "Paragraph \(index) " + (1...words).map { "word\($0)" }.joined(separator: " ") + "."
    }
    /// The text of every block, flattened, so a split can be checked for nothing lost or repeated.
    private func text(_ blocks: [CompanionMarkdownBlock]) -> String {
        blocks.map { block -> String in
            switch block {
            case .paragraph(let text), .heading(_, let text): plain(text)
            case .plain(let text): text
            case .list(let list): list.items.map { text($0.blocks) }.joined(separator: " ")
            case .quote(let blocks): text(blocks)
            case .code(_, let code): code
            case .table(let table): table.rows.flatMap { $0.map(plain) }.joined(separator: " ")
            case .rule: "---"
            }
        }.joined(separator: " ")
    }
    private func words(_ string: String) -> [Substring] { string.split(whereSeparator: \.isWhitespace) }

    @Test func aShortReplyIsOneSliceWithTheMessageID() {
        let slices = CompanionMessageSlices.slices(messageID: "m1", text: "Done. **All** tests pass.", streaming: false)
        #expect(slices.count == 1)
        #expect(slices[0].id == "m1")
        #expect(slices[0].isLast)
        #expect(!slices[0].continuesBlock)
        #expect(slices[0].blocks.count == 1)
    }

    @Test func anEmptyReplyStillHasOneSlice() {
        let slices = CompanionMessageSlices.slices(messageID: "empty", text: "", streaming: true)
        #expect(slices.count == 1)
        #expect(slices[0].blocks.isEmpty)
        #expect(slices[0].isLast)
    }

    @Test func aLongReplySplitsAtParagraphsWithinTheBudgetAndLosesNothing() {
        let source = (1...40).map { paragraph($0) }.joined(separator: "\n\n")
        let slices = CompanionMessageSlices.slices(messageID: "long", text: source, streaming: false)
        #expect(slices.count > 5)
        #expect(slices.map(\.id) == ["long"] + (1..<slices.count).map { "long#\($0)" })
        #expect(slices.map(\.index) == Array(0..<slices.count))
        #expect(slices.filter(\.isLast).map(\.index) == [slices.count - 1])
        #expect(slices.allSatisfy { !$0.continuesBlock })
        for slice in slices {
            #expect(slice.blocks.reduce(0) { $0 + CompanionMessageSlices.weight($1) } <= CompanionMessageSlices.defaultBudget)
        }
        #expect(words(text(slices.flatMap(\.blocks))) == words(text(CompanionMarkdown.parse(source).blocks)))
    }

    @Test func oneHugeParagraphIsCutAtSentencesAndKeepsItsFormatting() {
        let sentences = (1...300).map { "Sentence \($0) has **bold** words in it." }
        let source = sentences.joined(separator: " ")
        let slices = CompanionMessageSlices.slices(messageID: "huge", text: source, streaming: false)
        #expect(slices.count > 5)
        #expect(!slices[0].continuesBlock)
        #expect(slices.dropFirst().allSatisfy { $0.continuesBlock })
        let pieces = slices.flatMap(\.blocks).map { block -> AttributedString in
            guard case .paragraph(let text) = block else { Issue.record("Expected paragraphs, got \(block)"); return "" }
            return text
        }
        for piece in pieces {
            #expect(piece.characters.count <= CompanionMessageSlices.defaultBudget)
            #expect(plain(piece).hasSuffix("."), "Cut at the end of a sentence: \(plain(piece).suffix(30))")
            #expect(plain(piece).first?.isWhitespace == false)
            #expect(piece.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
        }
        #expect(pieces.map(plain).joined(separator: " ") == sentences.map { $0.replacingOccurrences(of: "**", with: "") }.joined(separator: " "))
    }

    @Test func punctuationAtTheBudgetUsesOneMoreCharacter() {
        let left = String(repeating: "a", count: 52)
        for punctuation in [".", "!", "?"] {
            let first = left + " " + String(repeating: "b", count: 26) + punctuation
            let next = "e\u{301} 👨‍👨‍👧‍👧"
            let separated = CompanionMessageSlices.cut(AttributedString(first + "\u{A0}" + next), budget: 80)
            #expect(separated.map(plain) == [first, next])
            let joined = CompanionMessageSlices.cut(AttributedString(first + next), budget: 80)
            #expect(joined.map(plain) == [left, String(first.dropFirst(53)) + next])
        }
    }

    @Test func cutsSkipLongBlankRunsAndKeepLinkedGraphemesInTheRightPiece() throws {
        let start = String(repeating: "é", count: 50)
        let blanks = String(repeating: "\t \r\n\u{2002}", count: 600)
        let unit = "e\u{301}🇨🇦👩🏽‍💻"
        let end = String(repeating: unit, count: 48)
        var link = AttributedString(end)
        let url = try #require(URL(string: "https://example.com/guide"))
        link.link = url
        let rich = AttributedString(start + blanks) + link + AttributedString("  ")
        let parts = CompanionMessageSlices.cut(rich, budget: 80)
        #expect(parts.map { $0.characters.count } == [50, 80, 64])
        #expect(parts.first?.runs.first?.link == nil)
        #expect(parts.dropFirst().allSatisfy { $0.runs.allSatisfy { $0.link == url } })
        #expect(parts.dropFirst().map(plain).joined().utf8.elementsEqual(end.utf8))

        let raw = CompanionMessageSlices.cut(.plain(start + blanks + end + "  "), budget: 120)
        #expect(raw == parts.map { .plain(plain($0)) })
    }

    @Test func shortBlankTextStaysIntactAndLongBlankTextHasNoPieces() {
        let short = String(repeating: "\r\n", count: 80)
        #expect(CompanionMessageSlices.cut(.plain(short), budget: 40) == [.plain(short)])
        #expect(CompanionMessageSlices.cut(.plain(short + " "), budget: 40).isEmpty)
        #expect(CompanionMessageSlices.cut(AttributedString(""), budget: 0) == [AttributedString("")])
    }

    @Test func plainCutsPreferALineBreakOverALaterSentenceOrSpace() {
        let first = String(repeating: "a", count: 44)
        let rest = "A sentence. One more word " + String(repeating: "z", count: 18)
        let split = CompanionMessageSlices.cut(.plain(first + "\n" + rest), budget: 120)
        #expect(split == [.plain(first), .plain(rest)])
        let crlf = CompanionMessageSlices.cut(.plain(first + "\r\n" + rest), budget: 120)
        #expect(crlf == [.plain(first + "\r\nA sentence."), .plain("One more word " + String(repeating: "z", count: 18))])
    }

    @Test func formattingInsideAGraphemeSurvivesACut() {
        var prefix = AttributedString(String(repeating: "a", count: 79) + "e")
        var accent = AttributedString("\u{301}")
        accent.inlinePresentationIntent = .stronglyEmphasized
        prefix.append(accent)
        let suffix = AttributedString("🇨🇦 next")
        let pieces = CompanionMessageSlices.cut(prefix + suffix, budget: 80)
        #expect(pieces == [prefix, suffix])
        #expect(pieces.first.map(plain)?.utf8.elementsEqual(plain(prefix).utf8) == true)
    }

    @Test func textWithNoBreaksIsStillCutToTheBudget() {
        let source = String(repeating: "x", count: 5_000)
        let pieces = CompanionMessageSlices.cut(AttributedString(source), budget: 1_000)
        #expect(pieces.map { $0.characters.count } == [1_000, 1_000, 1_000, 1_000, 1_000])
    }

    @Test func linesArePreferredOverSentences() {
        let source = (1...30).map { "Line \($0). More text here" }.joined(separator: "\n")
        let pieces = CompanionMessageSlices.cut(AttributedString(source), budget: 200)
        #expect(pieces.count > 1)
        #expect(pieces.allSatisfy { plain($0).hasSuffix("More text here") })
        #expect(pieces.map(plain).joined(separator: "\n") == source)
    }

    @Test func aLongNumberedListKeepsCountingAcrossSlices() {
        let source = (1...80).map { "\($0). " + (1...20).map { word in "item\(word)" }.joined(separator: " ") }.joined(separator: "\n")
        let slices = CompanionMessageSlices.slices(messageID: "list", text: source, streaming: false)
        #expect(slices.count > 1)
        var expectedStart = 1
        for (index, slice) in slices.enumerated() {
            #expect(slice.continuesBlock == (index > 0))
            guard slice.blocks.count == 1, case .list(let list) = slice.blocks[0] else { Issue.record("Expected one list per slice"); return }
            #expect(list.start == expectedStart)
            expectedStart += list.items.count
        }
        #expect(expectedStart == 81)
    }

    @Test func unevenListPiecesKeepTheirNumberingAndContinuationBetweenParagraphs() {
        let items = [10, 10, 20, 150, 40, 15, 5].map { count in
            CompanionMarkdownList.Item(checkbox: nil, blocks: [.paragraph(AttributedString(String(repeating: "x", count: count)))])
        }
        let list = CompanionMarkdownBlock.list(.init(start: 42, items: items))
        let groups = CompanionMessageSlices.split([.paragraph("Intro"), list, .paragraph("End")], budget: 100)
        let pieces = groups.flatMap(\.blocks).compactMap { block -> CompanionMarkdownList? in
            if case .list(let piece) = block { return piece }
            return nil
        }
        #expect(pieces.map(\.start) == [42, 44, 45, 46, 47])
        #expect(pieces.flatMap(\.items) == items)
        #expect(groups.map(\.continuesBlock) == [false, false, true, true, true, true, false])
    }

    @Test func aLongBulletListStaysBulleted() {
        let source = (1...80).map { _ in "- " + (1...20).map { word in "item\(word)" }.joined(separator: " ") }.joined(separator: "\n")
        let pieces = CompanionMessageSlices.cut(CompanionMarkdown.parse(source).blocks[0], budget: 1_200)
        #expect(pieces.count > 1)
        for piece in pieces {
            guard case .list(let list) = piece else { Issue.record("Expected lists"); return }
            #expect(list.start == nil)
        }
    }

    @Test func aLongQuoteSplitsIntoQuotes() {
        let source = (1...20).map { "> " + paragraph($0) }.joined(separator: "\n>\n")
        let pieces = CompanionMessageSlices.cut(CompanionMarkdown.parse(source).blocks[0], budget: 1_200)
        #expect(pieces.count > 1)
        #expect(pieces.allSatisfy { if case .quote = $0 { true } else { false } })
    }

    @Test func codeAndTablesAreNeverCutAndHaveASliceOfTheirOwnWhenLarge() {
        let code = "```swift\n" + (1...200).map { "let line\($0) = \($0)" }.joined(separator: "\n") + "\n```"
        let source = [paragraph(1), code, paragraph(2)].joined(separator: "\n\n")
        let slices = CompanionMessageSlices.slices(messageID: "code", text: source, streaming: false)
        let codeSlices = slices.filter { $0.blocks.contains { if case .code = $0 { true } else { false } } }
        #expect(codeSlices.count == 1)
        guard case .code(_, let body) = codeSlices[0].blocks.first(where: { if case .code = $0 { true } else { false } }) else { return }
        #expect(body.split(separator: "\n").count == 200)
        // A long block weighs no more than its capped inline preview.
        #expect(CompanionMessageSlices.weight(codeSlices[0].blocks.first { if case .code = $0 { true } else { false } }!) < CompanionMessageSlices.defaultBudget)
    }

    @Test func earlierSlicesDoNotChangeAsAReplyStreams() {
        let paragraphs = (1...30).map { paragraph($0) }
        let early = CompanionMessageSlices.slices(messageID: "s", text: paragraphs.prefix(20).joined(separator: "\n\n"), streaming: true)
        let later = CompanionMessageSlices.slices(messageID: "s", text: paragraphs.joined(separator: "\n\n") + "\n\nStill wri", streaming: true)
        #expect(later.count > early.count)
        // All but the last early slice, which may have filled up, are unchanged.
        for (before, after) in zip(early.dropLast(), later) {
            #expect(before.id == after.id)
            #expect(before.blocks == after.blocks)
        }
    }

    @Test func slicesAreCachedPerMessageVersion() {
        let source = (1...20).map { paragraph($0) }.joined(separator: "\n\n")
        let first = CompanionMessageSlices.slices(messageID: "cached", text: source, streaming: false)
        #expect(CompanionMessageSlices.slices(messageID: "cached", text: source, streaming: false) == first)
        let other = CompanionMessageSlices.slices(messageID: "other", text: source, streaming: false)
        #expect(other.first?.id == "other")
    }

    @Test func timelineEntriesSliceAgentRepliesAndActivityButNotYourMessagesOrOtherRows() {
        let long = (1...30).map { paragraph($0) }.joined(separator: "\n\n")
        let rows: [CompanionTimelineRow] = [
            .item(.message(.init(id: "you", role: .user, text: long))),
            .item(.message(.init(id: "reply", role: .assistant, text: long))),
            .item(.message(.init(id: "activity", role: .system, text: long))),
            .item(.notice(id: "n", text: "Notice")),
            .tools([.init(id: "t1", name: "Read", summary: "", output: nil, state: .completed, kind: .read),
                    .init(id: "t2", name: "Read", summary: "", output: nil, state: .completed, kind: .read)])
        ]
        let entries = CompanionTimelineEntry.entries(for: rows)
        #expect(entries.first == .row(rows[0]))
        let reply = entries.filter { $0.rowID == "message:reply" }
        #expect(reply.count > 1)
        #expect(reply.first?.id == "message:reply")
        #expect(reply.map(\.endsRow) == Array(repeating: false, count: reply.count - 1) + [true])
        #expect(entries.filter { $0.rowID == "message:activity" }.count == reply.count)
        #expect(entries.suffix(2).map(\.id) == [rows[3].id, rows[4].id])
        #expect(entries.suffix(2).allSatisfy { $0.endsRow })
        #expect(Set(entries.map(\.id)).count == entries.count, "Every entry has its own ID")
    }

    @Test func aShortReplyIsOneEntryWithItsRowID() {
        let row = CompanionTimelineRow.item(.message(.init(id: "short", role: .assistant, text: "Done.", isStreaming: true)))
        let entries = CompanionTimelineEntry.entries(for: [row])
        #expect(entries.count == 1)
        #expect(entries[0].id == row.id)
        #expect(entries[0].rowID == row.id)
        #expect(entries[0].endsRow)
    }

    /// The UI test's reply (#188): about 10,000 words, and every slice within the budget but code and tables.
    @MainActor @Test func thePreviewLongReplyIsAboutTenThousandWordsInManyBoundedSlices() {
        let text = CompanionPreviewService.longReply
        #expect(words(text).count > 9_500)
        #expect(text.hasPrefix("Start of the long reply.") && text.hasSuffix("End of the long reply."))
        let slices = CompanionMessageSlices.slices(messageID: "message:agent-5", text: text, streaming: false)
        #expect(slices.count > 40)
        for slice in slices where !slice.blocks.contains(where: { if case .code = $0 { true } else if case .table = $0 { true } else { false } }) {
            #expect(slice.blocks.reduce(0) { $0 + CompanionMessageSlices.weight($1) } <= CompanionMessageSlices.defaultBudget)
        }
    }

    @Test func theWindowShowsTheNewestEntriesAndCountsTheRest() {
        let rows = (1...10).map { CompanionTimelineRow.item(.notice(id: "n\($0)", text: "Notice \($0)")) }
        let entries = CompanionTimelineEntry.entries(for: rows)
        let window = CompanionTimelineWindow(entries, limit: 4)
        #expect(window.entries.map(\.id) == entries.suffix(4).map(\.id))
        #expect(window.hiddenCount == 6)
        let all = CompanionTimelineWindow(entries, limit: 40)
        #expect(all.entries == entries)
        #expect(all.hiddenCount == 0)
        #expect(CompanionTimelineWindow([], limit: 4).entries.isEmpty)
        #expect(CompanionTimelineWindow(entries, limit: 0).hiddenCount == 10)
    }

    @Test func theWindowNeverStartsPartwayThroughAReply() {
        let long = (1...30).map { paragraph($0) }.joined(separator: "\n\n")
        let rows: [CompanionTimelineRow] = [
            .item(.notice(id: "first", text: "First")),
            .item(.message(.init(id: "reply", role: .assistant, text: long))),
            .item(.notice(id: "last", text: "Last"))
        ]
        let entries = CompanionTimelineEntry.entries(for: rows)
        let slices = entries.filter { $0.rowID == "message:reply" }.count
        #expect(slices > 2)
        let window = CompanionTimelineWindow(entries, limit: 2)
        #expect(window.entries.first?.id == "message:reply", "Widened back to the reply's first slice")
        #expect(window.entries.count == slices + 1)
        #expect(window.hiddenCount == 1)
    }
}

@Suite struct CompanionTimelinePreparationTests {
    @Test func cappedHoldRollsBackToTheWholeFallbackReplyInReadingOrder() {
        let reply = String(repeating: "Paragraph with **formatting**.\n\n", count: 300)
        let rows: [CompanionTimelineRow] = [
            .item(.notice(id: "held", text: "Earlier")),
            .item(.message(.init(id: "extra", role: .assistant, text: reply))),
            .item(.message(.init(id: "bookmark", role: .assistant, text: reply))),
            .item(.notice(id: "latest", text: "Newest"))
        ]
        let expected = CompanionTimelineEntry.entries(for: Array(rows.suffix(2)))
        #expect(expected.count > 2)
        let window = CompanionTimelineWindow(rows: rows, limit: 1, retaining: rows[0].id,
                                             maxRetainedEntries: expected.count + 1, fallbackRetaining: rows[2].id)
        #expect(window.didExceedRetainedEntryCap)
        #expect(window.entries == expected)
        #expect(window.hiddenCount == 2 && window.preparedRowCount == 2)

        let zero = CompanionTimelineWindow(rows: rows, limit: 0, retaining: rows[0].id, maxRetainedEntries: 1)
        #expect(zero.didExceedRetainedEntryCap)
        #expect(zero.entries == [.row(rows[3])])
        #expect(zero.hiddenCount == 3 && zero.preparedRowCount == 1)
    }

    @Test func bookmarkLookupKeepsTheNewestMatchAndAllowsHashesInsideIDs() {
        func message(_ id: String, user: Bool = false) -> CompanionTimelineRow {
            .item(.message(.init(id: id, role: user ? .user : .assistant, text: "Body")))
        }
        let rows: [CompanionTimelineRow] = [
            message("café"), message("cafe\u{301}", user: true), message("\u{301}mark"),
            message("x#1", user: true), message("x"), message("user", user: true),
            .activity([]), .activity([.empty(.init(id: "x", role: .assistant, text: "")),
                                      .empty(.init(id: "later", role: .assistant, text: ""))])
        ]
        func last(_ id: String) -> Int? { CompanionTimelineRow.lastIndex(of: id, in: rows) }
        #expect(last("message:café") == 1)
        #expect(last("message:café#2") == 0)
        #expect(last("message:\u{301}mark") == 2)
        #expect(last("message:x#1") == 4)
        #expect(last("message:user#1") == nil)
        #expect(last("activity:") == 6)
        #expect(last("activity:message:later") == 7)
        #expect(last("message:later") == nil)
    }

    @Test func hiddenHistoryIsNotExpandedIntoEntries() {
        let rows = (1...5_000).map { CompanionTimelineRow.item(.message(.init(id: "m\($0)", role: .assistant, text: "Reply \($0)"))) }
        let window = CompanionTimelineWindow(rows: rows, limit: 150)
        #expect(window.preparedRowCount == 150)
        #expect(window.entries.count == 150)
        #expect(window.hiddenCount == 4_850)
        #expect(window.entries.first?.id == "message:m4851")
        let earlier = CompanionTimelineWindow(rows: rows, limit: 300)
        #expect(earlier.preparedRowCount == 300)
        #expect(Array(earlier.entries.suffix(150)) == window.entries, "Loading older messages keeps existing IDs and order")
    }
    @Test func recentPreparationMatchesWholeHistoryWindowIncludingWholeReplies() {
        let rows: [CompanionTimelineRow] = [.item(.notice(id: "old", text: "Old")),
            .item(.message(.init(id: "long", role: .assistant, text: String(repeating: "Paragraph with **formatting**.\n\n", count: 300)))),
            .item(.notice(id: "new", text: "New"))]
        for limit in [0, 1, 2, 5, 150] {
            let before = CompanionTimelineWindow(CompanionTimelineEntry.entries(for: rows), limit: limit)
            let after = CompanionTimelineWindow(rows: rows, limit: limit)
            #expect(before.entries == after.entries)
            #expect((before.hiddenCount > 0) == (after.hiddenCount > 0))
        }
    }
    @Test func respelledTimelineEntryIsNeverTreatedAsUnchanged() {
        let nfc = "caf\u{00E9}", nfd = "cafe\u{0301}"
        let before = CompanionTimelineItem.message(CompanionMessage(id: "m", role: .user, text: nfc))
        let after = CompanionTimelineItem.message(CompanionMessage(id: "m", role: .user, text: nfd))
        let rows = (CompanionTimelineEntry.row(.item(before)), CompanionTimelineEntry.row(.item(after)))
        #expect(rows.0 == rows.1)
        #expect(!rows.0.hasRawEqualFileInputs(to: rows.1))
        #expect(rows.0.hasRawEqualFileInputs(to: CompanionTimelineEntry.row(.item(before))))
    }
}
