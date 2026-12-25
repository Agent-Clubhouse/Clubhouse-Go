import Foundation
import Testing
@testable import CompanionDomain

@MainActor struct CompanionSettledRowHeightCacheTests {
    typealias Cache = CompanionSettledRowHeightCache<String>
    typealias Key = CompanionSettledRowHeightKey

    private func text(_ id: String, revision: UInt64 = 1) -> Key? {
        Key(id: id, revision: revision, entry: .row(.item(.notice(id: id, text: "Text"))),
            hasNoContentReferences: true)
    }

    private struct Pass {
        var measured: [Int] = []
        var frames: [ClosedRange<CGFloat>] = []
        var size = CGSize.zero
    }

    private func layout(_ cache: inout Cache, _ keys: [Key?], heights: [CGFloat],
                        width: CGFloat? = 320, expected: CGFloat = 320, traits: String = "large") -> Pass {
        var pass = Pass()
        let size = cache.layout(keys.indices, width: width, expectedWidth: expected, traits: traits,
                                key: { keys[$0] }, measure: { index in
            pass.measured.append(index)
            return CGSize(width: 500, height: heights[index])
        }, place: { _, top, height in
            pass.frames.append(top...(top + height))
        })
        pass.size = size
        return pass
    }

    @Test func promotionReusesOnlyUnchangedRowsByIdentityAndRevision() {
        var cache = Cache()
        let history = (0..<550).map { text("row-\($0)") }
        let initial = layout(&cache, history, heights: Array(repeating: 20, count: 550))
        #expect(initial.measured.count == 550)
        var promoted = Array(history.dropFirst())
        promoted[1] = text("row-2", revision: 2)
        promoted.append(text("new"))
        var heights = Array<CGFloat>(repeating: 20, count: 550)
        heights[1] = 50
        let rebuilt = layout(&cache, promoted, heights: heights)
        #expect(rebuilt.measured == [1, 549])
        #expect(rebuilt.size.height == 11_030)
        #expect(rebuilt.frames[2] == 70...90)
        let restored = layout(&cache, Array(history.prefix(3)), heights: [20, 20, 20])
        #expect(restored.measured == [0, 2])
    }

    @Test func internalGrowthAndCollapseMoveTheFollowingRowWithoutARevision() {
        let question = CompanionQuestion(id: "q", prompts: [
            .init(id: "field", text: "Reply", options: [], allowsMultiple: false, allowsFreeText: true)
        ])
        let tool = CompanionTool(id: "t", name: "Read", summary: "Read file", output: "Details", state: .completed)
        for entry in [CompanionTimelineEntry.row(.item(.question(question))), .row(.item(.tool(tool))), .row(.tools([tool]))] {
            let dynamic = Key(id: entry.id, revision: 1, entry: entry, hasNoContentReferences: true)
            var cache = Cache()
            let keys = [dynamic, text("below")]
            for height: CGFloat in [30, 145, 24] {
                let pass = layout(&cache, keys, heights: [height, 20])
                #expect(pass.measured.contains(0))
                #expect(pass.frames == [0...height, height...(height + 20)])
                #expect(pass.size.height == height + 20)
            }
        }
    }

    @Test func cachedPreviewBecomesVisibleDuringPromotion() throws {
        let message = CompanionMessage(id: "html", role: .assistant, text: "Inspect `report.html`.")
        let entry = try #require(CompanionTimelineEntry.entries(for: .item(.message(message))).first)
        let references = CompanionContentReference.references(in: .message(message))
        #expect(!references.isEmpty)
        let key = Key(id: entry.id, revision: 1, entry: entry, hasNoContentReferences: references.isEmpty)
        let visibility = CompanionEntryVisibilityToken()
        let cachedHeight: CGFloat = 160
        func previewHeight() -> CGFloat { visibility.isVisible ? 30 + cachedHeight : 30 }
        var cache = Cache()
        let below = text("below")
        let hidden = layout(&cache, [key, below], heights: [previewHeight(), 20])
        #expect(hidden.frames[1] == 30...50)
        visibility.isVisible = true
        let promoted = layout(&cache, [key, below, text("new")], heights: [previewHeight(), 20, 10])
        #expect(promoted.measured == [0, 2])
        #expect(promoted.frames == [0...190, 190...210, 210...220])
        #expect(promoted.size.height == 220)
    }

    @Test func onlySettledTextWithoutAttachmentsOptsIn() {
        var user = CompanionMessage(id: "u", role: .user, text: "Hello")
        func key(_ entry: CompanionTimelineEntry) -> Key? {
            Key(id: entry.id, revision: 1, entry: entry, hasNoContentReferences: true)
        }
        #expect(key(.row(.item(.message(user)))) != nil)
        user.images = [.init(id: "image")]
        #expect(key(.row(.item(.message(user)))) == nil)
        var assistant = CompanionMessage(id: "a", role: .assistant, text: "Hello")
        var slice = CompanionMessageSlice(id: "a", index: 0, isLast: true, continuesBlock: false, blocks: [.plain("Hello")])
        #expect(key(.slice(assistant, slice)) != nil)
        slice.awaitingUpdate = true
        #expect(key(.slice(assistant, slice)) == nil)
        slice.awaitingUpdate = false
        assistant.isStreaming = true
        #expect(key(.slice(assistant, slice)) == nil)
        assistant.isStreaming = false
        let rich = CompanionMessageSlice(id: "a", index: 0, isLast: true, continuesBlock: false,
                                         blocks: [.quote([.code(language: nil, code: "x")])])
        #expect(key(.slice(assistant, rich)) == nil)
    }

    @Test func probesNeitherReadNorReplaceTheConstrainedPass() {
        var cache = Cache()
        let keys = [text("a")]
        _ = layout(&cache, keys, heights: [100])
        for width: CGFloat? in [nil, .infinity, .greatestFiniteMagnitude, .nan, 0, -1, 319.99, 505] {
            let probe = layout(&cache, keys, heights: [15], width: width)
            #expect(probe.measured == [0])
            #expect(probe.size.height == 15)
            if width == nil { #expect(probe.size.width == 500) }
        }
        let mismatch = layout(&cache, keys, heights: [25], expected: 319.99)
        #expect(mismatch.measured == [0])
        let restored = layout(&cache, keys, heights: [100])
        #expect(restored.measured.isEmpty)
        #expect(restored.size.height == 100)
    }

    @Test func exactWidthAndTextTraitsInvalidateAllHeights() {
        var cache = Cache()
        let keys = [text("a")]
        _ = layout(&cache, keys, heights: [100])
        let narrower = layout(&cache, keys, heights: [130], width: 319.99, expected: 319.99)
        #expect(narrower.size.height == 130)
        #expect(layout(&cache, keys, heights: [100]).measured == [0])
        let bold = layout(&cache, keys, heights: [220], traits: "accessibility-bold")
        #expect(bold.size.height == 220)
        #expect(layout(&cache, keys, heights: [220], traits: "accessibility-bold").measured.isEmpty)
    }

    @Test func capacityBoundsReuseAndEmptyPassEvictsEverything() {
        var cache = Cache(capacity: 2)
        let keys = [text("a"), text("b"), text("c")]
        _ = layout(&cache, keys, heights: [12, 13, 14])
        let reordered = layout(&cache, keys.reversed(), heights: [14, 13, 12])
        #expect(reordered.measured == [0])
        #expect(reordered.frames == [0...14, 14...27, 27...39])
        _ = layout(&cache, [], heights: [])
        #expect(layout(&cache, keys, heights: [12, 13, 14]).measured == [0, 1, 2])
    }
}
