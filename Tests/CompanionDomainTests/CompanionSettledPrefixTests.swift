import Foundation
import Testing
@testable import CompanionDomain

/// Verifies `CompanionTimelineWindow.splitSettledPrefix` and `CompanionChatActivity.approvalQueuePositions` (#1229).
@Suite struct CompanionSettledPrefixTests {
    @Test func emptyAndSingleEntrySplitCleanly() {
        let empty = CompanionTimelineWindow.splitSettledPrefix([])
        #expect(empty.settled.isEmpty)
        #expect(empty.tail.isEmpty)

        let singleMessage = CompanionMessage(id: "m1", role: .assistant, text: "Hello")
        let singleEntries = CompanionTimelineEntry.entries(for: [.item(.message(singleMessage))])
        let single = CompanionTimelineWindow.splitSettledPrefix(singleEntries)
        #expect(single.settled.isEmpty)
        #expect(single.tail == singleEntries)
    }

    @Test func settledPrefixStaysIdenticalAcrossStreamingDeltasAndSlices() {
        let settledRows: [CompanionTimelineRow] = (0..<6).map { index in
            .item(.message(.init(id: "settled-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant, text: "Settled message \(index)")))
        }
        let settledEntries = CompanionTimelineEntry.entries(for: settledRows)

        let stream1 = CompanionTimelineEntry.entries(for: settledRows + [
            .item(.message(.init(id: "stream-1", role: .assistant, text: "First chunk", isStreaming: true))),
        ])
        let split1 = CompanionTimelineWindow.splitSettledPrefix(stream1)
        #expect(split1.settled == settledEntries)
        #expect(split1.tail.map(\.rowID) == ["message:stream-1"])

        // Even as the streaming message grows into multiple slices, the settled prefix stays identical.
        let longText = Array(repeating: "Paragraph of streaming assistant output for slice testing.", count: 120).joined(separator: "\n\n")
        let stream2 = CompanionTimelineEntry.entries(for: settledRows + [
            .item(.message(.init(id: "stream-1", role: .assistant, text: longText, isStreaming: true))),
        ], budget: 400)
        let split2 = CompanionTimelineWindow.splitSettledPrefix(stream2)
        #expect(split2.settled == settledEntries)
        #expect(split2.tail.count > 1)
        #expect(split2.tail.allSatisfy { $0.rowID == "message:stream-1" })

        // Finishing a single-slice streaming message keeps the settled prefix boundary unchanged.
        let finished = CompanionTimelineEntry.entries(for: settledRows + [
            .item(.message(.init(id: "stream-1", role: .assistant, text: "Final text", isStreaming: false))),
        ])
        let splitFinished = CompanionTimelineWindow.splitSettledPrefix(finished)
        #expect(splitFinished.settled == settledEntries)
        #expect(splitFinished.tail.map(\.rowID) == ["message:stream-1"])
    }

    @Test func streamingFollowedByQueuedUserMessageKeepsBothInTailAndEarlierRowsSettled() {
        let settledRow = CompanionTimelineRow.item(.message(.init(id: "u0", role: .user, text: "Earlier")))
        let streamingRow = CompanionTimelineRow.item(.message(.init(id: "a1", role: .assistant, text: "Working...", isStreaming: true)))
        let queuedRow = CompanionTimelineRow.item(.message(.init(id: "u1", role: .user, text: "Follow up", queueState: .queued)))
        let entries = CompanionTimelineEntry.entries(for: [settledRow, streamingRow, queuedRow])
        let split = CompanionTimelineWindow.splitSettledPrefix(entries)
        #expect(split.settled.map(\.rowID) == ["message:u0"])
        #expect(split.tail.map(\.rowID) == ["message:a1", "message:u1"])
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
