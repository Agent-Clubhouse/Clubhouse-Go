import Foundation
import Observation
import Testing
import ClubhouseTransport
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

    @Test @MainActor func completedToolFilePathsNotifiesObserversOnNFCtoNFDUpsertAndHistoryReload() {
        let nfc = "docs/caf\u{00E9}.html"
        let nfd = "docs/cafe\u{0301}.html"
        #expect(nfc == nfd)
        #expect(!nfc.utf8.elementsEqual(nfd.utf8))

        let target = CompanionTarget(hostID: "h1", projectID: "p1", agentID: "a1")
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }

        let toolNFC = CompanionTool(id: "html-tool", name: "Write", summary: "write", output: "Wrote `\(nfc)`", state: .completed)
        let toolNFD = CompanionTool(id: "html-tool", name: "Write", summary: "write", output: "Wrote `\(nfd)`", state: .completed)
        store.apply(.timeline(target, items: [.tool(toolNFC)], sequence: 1, reset: true, sessionID: "s1"))
        let state = store.conversationState(for: target)
        #expect(state.completedToolFilePaths["html-tool"]?.first?.utf8.elementsEqual(nfc.utf8) == true)

        // 1. Completed -> completed upsert replacing NFC with NFD must fire @Observable notification.
        nonisolated(unsafe) var upsertNotified = false
        withObservationTracking {
            _ = state.completedToolFilePaths
        } onChange: {
            upsertNotified = true
        }
        store.apply(.upsert(target, .tool(toolNFD), sequence: 2))
        #expect(upsertNotified, "completedToolFilePaths must notify observers on NFC -> NFD completed upsert")
        #expect(state.completedToolFilePaths["html-tool"]?.first?.utf8.elementsEqual(nfd.utf8) == true)

        // 2. History reload (reconcileCompletedToolFilePaths) replacing NFD back with NFC must fire @Observable notification.
        nonisolated(unsafe) var reloadNotified = false
        withObservationTracking {
            _ = state.completedToolFilePaths
        } onChange: {
            reloadNotified = true
        }
        store.apply(.timeline(target, items: [.tool(toolNFC)], sequence: 3, reset: true, sessionID: "s2"))
        #expect(reloadNotified, "reconcileCompletedToolFilePaths must notify observers on NFD -> NFC history reload")
        #expect(state.completedToolFilePaths["html-tool"]?.first?.utf8.elementsEqual(nfc.utf8) == true)
    }

    @Test func fileStatCacheAndResponseKeepCanonicalEqualByteDifferentPathsDistinct() throws {
        let nfc = "docs/caf\u{00E9}.html"
        let nfd = "docs/cafe\u{0301}.html"
        #expect(nfc == nfd)
        #expect(!nfc.utf8.elementsEqual(nfd.utf8))

        var cache = CompanionFileStatCache()
        let owner = cache.begin()
        let batch1 = cache.nextBatch([nfc, nfd], generation: owner, now: 0)
        #expect(batch1.count == 1)
        #expect(batch1[0].utf8.elementsEqual(nfc.utf8))
        cache.complete(batch1, confirmed: [nfc], generation: owner)

        // Confirming NFC must NOT confirm or answer NFD.
        #expect(cache.isConfirmed(nfc))
        #expect(!cache.isConfirmed(nfd))
        #expect(!cache.hasAnswer(nfd))
        #expect(CompanionContentReference.file(nfc).statConfirmed(confirmedPaths: cache.confirmedRawPaths))
        #expect(!CompanionContentReference.file(nfd).statConfirmed(confirmedPaths: cache.confirmedRawPaths))

        // NFD must be admitted in its own batch and tracked independently.
        let batch2 = cache.nextBatch([nfc, nfd], generation: owner, now: 1)
        #expect(batch2.count == 1)
        #expect(batch2[0].utf8.elementsEqual(nfd.utf8))
        cache.complete(batch2, confirmed: [], generation: owner)
        #expect(cache.isConfirmed(nfc))
        #expect(!cache.isConfirmed(nfd))
        #expect(cache.hasAnswer(nfd))

        // CompanionFileStatResponse must reject an NFD row when only NFC was requested.
        let json: AnnexJSON = .object([
            "version": .integer(1),
            "paths": .array([.object(["path": .string(nfd), "exists": .bool(true)])]),
        ])
        let confirmedNFCOnly = try CompanionFileStatResponse.confirmed(json, requested: [nfc])
        #expect(confirmedNFCOnly.isEmpty, "NFD server path must not satisfy an NFC-only stat request")
        let confirmedNFD = try CompanionFileStatResponse.confirmed(json, requested: [nfd])
        #expect(confirmedNFD.count == 1 && confirmedNFD.first?.utf8.elementsEqual(nfd.utf8) == true)
    }

    @Test func rawPathSameUTF8PreservesByteDistinctionsAcrossSmallLargeAndEqualByteLengthUnicode() {
        #expect(CompanionRawPath.sameUTF8("", ""))
        #expect(!CompanionRawPath.sameUTF8("", "a"))
        // Small strings (inline UTF-8 storage)
        #expect(CompanionRawPath.sameUTF8("caf\u{00E9}", "caf\u{00E9}"))
        #expect(!CompanionRawPath.sameUTF8("caf\u{00E9}", "cafe\u{0301}"))

        // Large contiguous strings sharing the same buffer and independently allocated copies
        let large = String(repeating: "docs/caf\u{00E9}-report.html ", count: 64)
        let copy = large
        let independent = String(decoding: Array(large.utf8), as: UTF8.self)
        #expect(CompanionRawPath.sameUTF8(large, copy))
        #expect(CompanionRawPath.sameUTF8(large, independent))

        // Large canonically equal strings with equal UTF-8 byte length but different raw bytes
        let prefix = String(repeating: "x", count: 64)
        let a = prefix + "\u{00E9}a\u{0301}" + prefix
        let b = prefix + "e\u{0301}\u{00E1}" + prefix
        #expect(a == b)
        #expect(a.utf8.count == b.utf8.count)
        #expect(!CompanionRawPath.sameUTF8(a, b))
    }
}
