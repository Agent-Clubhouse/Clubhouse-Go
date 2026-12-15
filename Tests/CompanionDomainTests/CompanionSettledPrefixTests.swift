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

    @Test func rawFileInputsDistinguishCanonicallyEqualByteDifferentPathsAcrossToolsGroupsActivitiesAndMessages() {
        let nfc = "caf\u{00E9}.txt"
        let nfd = "cafe\u{0301}.txt"
        #expect(nfc == nfd, "Precondition: Swift canonical String equality treats NFC and NFD as equal")
        #expect(!nfc.utf8.elementsEqual(nfd.utf8), "Precondition: raw UTF-8 bytes differ")

        // 1. Single tool output
        let toolNFC = CompanionTool(id: "t1", name: "Bash", summary: "run", output: "Wrote `\(nfc)`", state: .completed)
        let toolNFD = CompanionTool(id: "t1", name: "Bash", summary: "run", output: "Wrote `\(nfd)`", state: .completed)
        let entryToolNFC = CompanionTimelineEntry.row(.item(.tool(toolNFC)))
        let entryToolNFD = CompanionTimelineEntry.row(.item(.tool(toolNFD)))
        #expect(entryToolNFC == entryToolNFD)
        #expect(!entryToolNFC.hasRawEqualFileInputs(to: entryToolNFD))
        #expect(entryToolNFC.hasRawEqualFileInputs(to: entryToolNFC))

        // 2. Single tool file image reference
        let imgToolNFC = CompanionTool(id: "t2", name: "Bash", summary: "img", output: nil, state: .completed, images: [.file(nfc)])
        let imgToolNFD = CompanionTool(id: "t2", name: "Bash", summary: "img", output: nil, state: .completed, images: [.file(nfd)])
        #expect(!CompanionTimelineEntry.row(.item(.tool(imgToolNFC))).hasRawEqualFileInputs(to: .row(.item(.tool(imgToolNFD)))))

        // 3. Tool group row
        let groupNFC = CompanionTimelineEntry.row(.tools([toolNFC]))
        let groupNFD = CompanionTimelineEntry.row(.tools([toolNFD]))
        #expect(groupNFC == groupNFD)
        #expect(!groupNFC.hasRawEqualFileInputs(to: groupNFD))

        // 4. Activity group row containing a tool part
        let actNFC = CompanionTimelineEntry.row(.activity([.tool(toolNFC)]))
        let actNFD = CompanionTimelineEntry.row(.activity([.tool(toolNFD)]))
        #expect(actNFC == actNFD)
        #expect(!actNFC.hasRawEqualFileInputs(to: actNFD))

        // 5. Assistant message slice
        let msgNFC = CompanionMessage(id: "m1", role: .assistant, text: "See `\(nfc)`")
        let msgNFD = CompanionMessage(id: "m1", role: .assistant, text: "See `\(nfd)`")
        let sliceNFC = CompanionTimelineEntry.entries(for: [.item(.message(msgNFC))])[0]
        let sliceNFD = CompanionTimelineEntry.entries(for: [.item(.message(msgNFD))])[0]
        #expect(sliceNFC == sliceNFD)
        #expect(!sliceNFC.hasRawEqualFileInputs(to: sliceNFD))

        // 6. Routed message part
        let routedNFC = CompanionMessage(id: "r1", role: .user, text: "", routed: [.init(text: "Open `\(nfc)`")])
        let routedNFD = CompanionMessage(id: "r1", role: .user, text: "", routed: [.init(text: "Open `\(nfd)`")])
        let entryRoutedNFC = CompanionTimelineEntry.row(.routed(routedNFC, 0))
        let entryRoutedNFD = CompanionTimelineEntry.row(.routed(routedNFD, 0))
        #expect(entryRoutedNFC == entryRoutedNFD)
        #expect(!entryRoutedNFC.hasRawEqualFileInputs(to: entryRoutedNFD))
    }
}
