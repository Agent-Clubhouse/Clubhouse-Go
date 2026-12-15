import Foundation
import Testing
@testable import CompanionDomain

/// Verifies `CompanionTimelineEntry.structuralNormalized` and `CompanionChatActivity.approvalQueuePositions` (#1229).
@Suite struct CompanionSettledPrefixTests {
    @Test func structuralNormalizedStaysIdenticalAcrossStreamingChunksAndChangesOnSliceSplitOrSettle() {
        let settledRows: [CompanionTimelineRow] = (0..<4).map { index in
            .item(.message(.init(id: "settled-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant, text: "Settled message \(index)")))
        }
        let approval = CompanionApproval(id: "ap-tail", toolName: "Bash", summary: "Ran command", title: "Review", detail: "Detail", resolution: .allowed, options: [])
        let baseRows = settledRows + [.item(.approval(approval))]

        let stream1 = CompanionTimelineEntry.entries(for: baseRows + [
            .item(.message(.init(id: "stream-1", role: .assistant, text: "First chunk", timestamp: Date(timeIntervalSince1970: 100), isStreaming: true))),
        ]).map(\.structuralNormalized)
        let stream2 = CompanionTimelineEntry.entries(for: baseRows + [
            .item(.message(.init(id: "stream-1", role: .assistant, text: "First chunk + more streaming words", timestamp: Date(timeIntervalSince1970: 101), isStreaming: true))),
        ]).map(\.structuralNormalized)
        #expect(stream1 == stream2, "Text and timestamp deltas within a streaming slice must produce an identical structural list")

        // Settled rows and approval entries stay untouched (not stripped).
        let settledNormalized = CompanionTimelineEntry.entries(for: baseRows).map(\.structuralNormalized)
        #expect(Array(stream1.prefix(baseRows.count)) == settledNormalized)

        // Growing past the slice budget adds a new slice entry (a real structural change).
        let longText = Array(repeating: "Paragraph of streaming assistant output for slice testing.", count: 120).joined(separator: "\n\n")
        let multiSlice = CompanionTimelineEntry.entries(for: baseRows + [
            .item(.message(.init(id: "stream-1", role: .assistant, text: longText, isStreaming: true))),
        ], budget: 400).map(\.structuralNormalized)
        #expect(multiSlice.count > stream1.count)
        #expect(Array(multiSlice.prefix(baseRows.count)) == settledNormalized)

        // Finishing the stream produces the real settled entry with full text.
        let finished = CompanionTimelineEntry.entries(for: baseRows + [
            .item(.message(.init(id: "stream-1", role: .assistant, text: "Final text", isStreaming: false))),
        ]).map(\.structuralNormalized)
        #expect(finished != stream1)
        if case .slice(let message, let slice) = finished.last {
            #expect(message.text == "Final text")
            #expect(!message.isStreaming)
            #expect(!slice.awaitingUpdate)
        } else {
            Issue.record("Expected settled assistant slice")
        }
    }

    @Test func structuralNormalizedPreservesNonTextChangesOnStreamingMessages() {
        let withoutImage = CompanionTimelineEntry.entries(for: [
            .item(.message(.init(id: "stream-img", role: .assistant, text: "Hello", isStreaming: true))),
        ]).map(\.structuralNormalized)
        let withImage = CompanionTimelineEntry.entries(for: [
            .item(.message(.init(id: "stream-img", role: .assistant, text: "Hello", isStreaming: true,
                                 images: [.init(id: "img-1", mediaRef: "ref-1", name: "a.png")]))),
        ]).map(\.structuralNormalized)
        #expect(withoutImage != withImage)
    }

    @Test func approvalQueuePositionsMatchesPerItemLookup() {
        let a1 = CompanionApproval(id: "ap-1", toolName: "Bash", summary: "Run 1", title: "One", detail: nil, resolution: .pending, options: [])
        let a2 = CompanionApproval(id: "ap-2", toolName: "Bash", summary: "Run 2", title: "Two", detail: nil, resolution: .allowed, options: [])
        let a3 = CompanionApproval(id: "ap-3", toolName: "Bash", summary: "Run 3", title: "Three", detail: nil, resolution: .pending, options: [])
        let items: [CompanionTimelineItem] = [.approval(a1), .approval(a2), .approval(a3)]

        let map = CompanionChatActivity.approvalQueuePositions(in: items)
        #expect(map == ["ap-1": "1 of 2", "ap-3": "2 of 2"])
        for approval in [a1, a2, a3] {
            #expect(map[approval.id] == CompanionChatActivity.queuePosition(of: approval, in: items))
        }

        // Only one pending approval -> empty map.
        #expect(CompanionChatActivity.approvalQueuePositions(in: [.approval(a1), .approval(a2)]).isEmpty)
    }
}
