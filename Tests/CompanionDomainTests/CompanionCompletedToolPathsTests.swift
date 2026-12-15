import Foundation
import Observation
import Testing
@testable import CompanionDomain

/// Pins #1239: completed-tool file-path tracking is incremental and isolated from streaming text updates.
@MainActor struct CompanionCompletedToolPathsTests {
    private final class ScanMeter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func record(_ event: CompanionStreamWork.Event) {
            if case .completedToolPathScan = event {
                lock.withLock { count += 1 }
            }
        }
        var total: Int { lock.withLock { count } }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    private func measureScans(_ body: () -> Void) -> Int {
        let meter = ScanMeter()
        CompanionStreamWork.$record.withValue({ meter.record($0) }) { body() }
        return meter.total
    }

    private func fullScan(_ items: [CompanionTimelineItem]) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for item in items {
            guard case .tool(let tool) = item, tool.state == .completed else { continue }
            let paths = CompanionContentReference.references(in: item).compactMap { reference -> String? in
                guard case .file(let path) = reference else { return nil }
                return path
            }
            if !paths.isEmpty { result[tool.id] = paths }
        }
        return result
    }

    @Test func streamingDeltasAndRepliesNeverScanCompletedToolsOrInvalidateObservation() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "worker")
        let toolCount = 200
        let items: [CompanionTimelineItem] = (0..<toolCount).map { idx in
            .tool(.init(id: "tool-\(idx)", name: "Edit", summary: "edit",
                        output: "Updated `Sources/File\(idx).swift` and `docs/page-\(idx).html`",
                        state: .completed))
        }

        let initialScans = measureScans {
            store.apply(.timeline(target, items: items, sequence: toolCount, reset: true, sessionID: "sess"))
            _ = store.conversationState(for: target).completedToolFilePaths
        }
        #expect(initialScans == toolCount)

        let state = store.conversationState(for: target)
        #expect(state.completedToolFilePaths == fullScan(items))

        let invalidated = Flag()
        withObservationTracking {
            _ = state.completedToolFilePaths
        } onChange: {
            invalidated.set()
        }

        var reply = CompanionMessage(id: "stream-1", role: .assistant, text: "", isStreaming: true)
        let streamScans = measureScans {
            for step in 1...50 {
                reply.appendStreamingText("Chunk \(step) referencing `Sources/Other.swift`. ")
                store.apply(.upsert(target, .message(reply), sequence: toolCount + step))
            }
            store.apply(.textDelta(target, messageID: "stream-1", text: "Tail delta", sequence: toolCount + 51))
            store.apply(.streamFinished(target, messageID: "stream-1", sequence: toolCount + 52))
        }

        #expect(streamScans == 0)
        #expect(!invalidated.isSet)
        #expect(state.completedToolFilePaths == fullScan(store.conversation(for: target).items))
    }

    @Test func singleToolUpsertScansOnlyThatToolAndTracksStateTransitions() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "worker")
        let initialItems: [CompanionTimelineItem] = (0..<150).map { idx in
            .tool(.init(id: "tool-\(idx)", name: "Read", summary: "read",
                        output: "Read `Sources/Mod\(idx).swift`", state: .completed))
        }
        store.apply(.timeline(target, items: initialItems, sequence: 150, reset: true, sessionID: "sess"))
        let state = store.conversationState(for: target)
        #expect(state.completedToolFilePaths.count == 150)

        // Running tool upsert does not scan or populate completed paths.
        let running = CompanionTool(id: "live-tool", name: "Edit", summary: "edit",
                                    output: "Writing `report.html`", state: .running)
        let runningScans = measureScans {
            store.apply(.upsert(target, .tool(running), sequence: 151))
        }
        #expect(runningScans == 0)
        #expect(state.completedToolFilePaths["live-tool"] == nil)

        // Completing the tool scans ONLY that 1 tool and notifies observers.
        let invalidatedOnComplete = Flag()
        withObservationTracking {
            _ = state.completedToolFilePaths
        } onChange: {
            invalidatedOnComplete.set()
        }
        let completed = CompanionTool(id: "live-tool", name: "Edit", summary: "edit",
                                      output: "Updated `report.html`", state: .completed)
        let completeScans = measureScans {
            store.apply(.upsert(target, .tool(completed), sequence: 152))
        }
        #expect(completeScans == 1)
        #expect(invalidatedOnComplete.isSet)
        #expect(state.completedToolFilePaths["live-tool"] == ["report.html"])

        // Re-upserting with byte-identical output scans 0 times and does not notify.
        let invalidatedOnSame = Flag()
        withObservationTracking {
            _ = state.completedToolFilePaths
        } onChange: {
            invalidatedOnSame.set()
        }
        let repeatScans = measureScans {
            store.apply(.upsert(target, .tool(completed), sequence: 153))
        }
        #expect(repeatScans == 0)
        #expect(!invalidatedOnSame.isSet)

        // Raw UTF-8 change (NFC vs NFD) is treated as changed and rescanned once.
        let nfc = CompanionTool(id: "utf8-tool", name: "Edit", summary: "edit",
                                output: "Updated `caf\u{00E9}.html`", state: .completed)
        let nfd = CompanionTool(id: "utf8-tool", name: "Edit", summary: "edit",
                                output: "Updated `cafe\u{0301}.html`", state: .completed)
        #expect(measureScans { store.apply(.upsert(target, .tool(nfc), sequence: 154)) } == 1)
        #expect(measureScans { store.apply(.upsert(target, .tool(nfd), sequence: 155)) } == 1)
        #expect(state.completedToolFilePaths["utf8-tool"] == ["cafe\u{0301}.html"])
        #expect(state.completedToolFilePaths["utf8-tool"]?.first?.utf8.elementsEqual("cafe\u{0301}.html".utf8) == true)

        // Transitioning completed -> failed removes the entry with 0 scans.
        let failed = CompanionTool(id: "live-tool", name: "Edit", summary: "edit",
                                   output: "Updated `report.html`", state: .failed)
        let failScans = measureScans {
            store.apply(.upsert(target, .tool(failed), sequence: 156))
        }
        #expect(failScans == 0)
        #expect(state.completedToolFilePaths["live-tool"] == nil)
        #expect(state.completedToolFilePaths == fullScan(store.conversation(for: target).items))
    }

    @Test func historyReloadReusesUnchangedToolsAndMatchesFullScanParity() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "worker")
        var items: [CompanionTimelineItem] = (0..<180).map { idx in
            .tool(.init(id: "tool-\(idx)", name: "Bash", summary: "run",
                        output: idx % 5 == 0 ? "no paths here" : "Checked `Sources/Item\(idx).swift`",
                        state: .completed))
        }
        store.apply(.timeline(target, items: items, sequence: 180, reset: true, sessionID: "sess"))
        let state = store.conversationState(for: target)
        #expect(state.completedToolFilePaths == fullScan(items))

        // Reload: remove tool-0, modify tool-1, keep tool-2..179 unchanged, add tool-180.
        items.removeFirst()
        items[0] = .tool(.init(id: "tool-1", name: "Bash", summary: "run",
                               output: "Checked `Sources/Renamed1.swift`", state: .completed))
        items.append(.tool(.init(id: "tool-180", name: "Bash", summary: "run",
                                 output: "Created `docs/summary.html`", state: .completed)))
        let reloadScans = measureScans {
            store.apply(.timeline(target, items: items, sequence: 181, reset: true, sessionID: "sess"))
        }
        #expect(reloadScans == 2)
        #expect(state.completedToolFilePaths["tool-0"] == nil)
        #expect(state.completedToolFilePaths["tool-1"] == ["Sources/Renamed1.swift"])
        #expect(state.completedToolFilePaths["tool-180"] == ["docs/summary.html"])
        #expect(state.completedToolFilePaths == fullScan(items))
    }

    @Test func duplicateToolIDsReloadDoesNotAttachOldPathsToNoPathOccurrence() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "worker")

        let first: CompanionTimelineItem = .tool(.init(id: "dup", name: "Edit", summary: "first",
                                                       output: "Updated `report.html`", state: .completed))
        let second: CompanionTimelineItem = .tool(.init(id: "dup", name: "Edit", summary: "second",
                                                        output: "no paths", state: .completed))
        store.apply(.timeline(target, items: [first, second], sequence: 2, reset: true, sessionID: "sess"))
        let state = store.conversationState(for: target)
        #expect(state.completedToolFilePaths == fullScan([first, second]))
        #expect(state.completedToolFilePaths["dup"] == ["report.html"])

        // Reload removing the first occurrence must not reuse "report.html" for the remaining no-path entry.
        store.apply(.timeline(target, items: [second], sequence: 3, reset: true, sessionID: "sess"))
        #expect(state.completedToolFilePaths == fullScan([second]))
        #expect(state.completedToolFilePaths["dup"] == nil)
    }

    @Test func completedToolFileImagesAreTrackedAndInvalidatedOnChange() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "worker")

        // Completed tool with nil output and a `.file` entry in `images`.
        let imgOnly = CompanionTool(id: "img-tool", name: "Render", summary: "chart",
                                    output: nil, state: .completed, images: [.file("chart.html")])
        let initialScans = measureScans {
            store.apply(.timeline(target, items: [.tool(imgOnly)], sequence: 1, reset: true, sessionID: "sess"))
            _ = store.conversationState(for: target).completedToolFilePaths
        }
        let state = store.conversationState(for: target)
        #expect(initialScans == 1)
        #expect(state.completedToolFilePaths["img-tool"] == ["chart.html"])
        #expect(state.completedToolFilePaths == fullScan([.tool(imgOnly)]))

        // Same output + same file images -> 0 rescans.
        #expect(measureScans { store.apply(.upsert(target, .tool(imgOnly), sequence: 2)) } == 0)

        // Updating `images` while `output` stays unchanged -> rescans once and updates paths.
        let updated = CompanionTool(id: "img-tool", name: "Render", summary: "chart",
                                    output: nil, state: .completed, images: [.file("chart-v2.html")])
        #expect(measureScans { store.apply(.upsert(target, .tool(updated), sequence: 3)) } == 1)
        #expect(state.completedToolFilePaths["img-tool"] == ["chart-v2.html"])
        #expect(state.completedToolFilePaths == fullScan([.tool(updated)]))

        // Removing `.file` from `images` clears the entry.
        let cleared = CompanionTool(id: "img-tool", name: "Render", summary: "chart",
                                    output: nil, state: .completed, images: [.image("media-1")])
        #expect(measureScans { store.apply(.upsert(target, .tool(cleared), sequence: 4)) } == 0)
        #expect(state.completedToolFilePaths["img-tool"] == nil)
        #expect(state.completedToolFilePaths == fullScan([.tool(cleared)]))
    }
}
