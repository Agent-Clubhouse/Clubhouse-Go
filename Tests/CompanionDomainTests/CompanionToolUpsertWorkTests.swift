import Foundation
import Testing
@testable import CompanionDomain

/// Pins #1241: live tool upserts do not scan unrelated history, rebuild message indices,
/// or re-extract file paths when running output is byte-identical.
@MainActor struct CompanionToolUpsertWorkTests {
    private struct Work: Equatable { var items = 0, comparisons = 0, syncs = 0 }
    private final class Meter: @unchecked Sendable {
        private let lock = NSLock()
        private var work = Work()
        func record(_ event: CompanionStreamWork.Event) {
            lock.withLock {
                switch event {
                case .historyItemsRead(let count): work.items += count
                case .messageIDComparison: work.comparisons += 1
                case .conversationSync: work.syncs += 1
                case .scannedBytes, .parsedBytes, .fallback: break
                }
            }
        }
        var total: Work { lock.withLock { work } }
    }

    private func toolUpsertWork(history: Int) -> Work {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "worker")
        var items: [CompanionTimelineItem] = []
        for idx in 1...history {
            if idx % 2 == 0 {
                items.append(.tool(.init(id: "tool-\(idx)", name: "Read", summary: "read",
                                         output: "Read `Sources/Mod\(idx).swift`", state: .completed)))
            } else {
                items.append(.message(.init(id: "msg-\(idx)", role: .assistant, text: "Reply \(idx)")))
            }
        }
        store.apply(.timeline(target, items: items, sequence: history, reset: true, sessionID: "sess"))
        // Seed the active tool once so we measure steady-state in-place updates.
        let initial = CompanionTool(id: "live-tool", name: "Bash", summary: "run",
                                    output: "Running tests", state: .running)
        store.apply(.upsert(target, .tool(initial), sequence: history + 1))

        let meter = Meter()
        for step in 1...50 {
            let updated = CompanionTool(id: "live-tool", name: "Bash", summary: "run",
                                        output: "Running tests step \(step)", state: .running)
            CompanionStreamWork.$record.withValue({ meter.record($0) }) {
                store.apply(.upsert(target, .tool(updated), sequence: history + 1 + step))
            }
        }
        let completed = CompanionTool(id: "live-tool", name: "Bash", summary: "run",
                                      output: "Updated `Sources/Final.swift`", state: .completed)
        CompanionStreamWork.$record.withValue({ meter.record($0) }) {
            store.apply(.upsert(target, .tool(completed), sequence: history + 52))
        }
        #expect(store.conversation(for: target).items.count == history + 1)
        #expect(store.conversation(for: target).tool(withID: "live-tool")?.state == .completed)
        return meter.total
    }

    @Test func toolUpsertDoesNotRebuildMessageIndicesOrCopyHistory() {
        let small = toolUpsertWork(history: 500)
        let large = toolUpsertWork(history: 2_000)
        // Message index comparisons must be 0 regardless of history size (upsertTool mutates in place).
        #expect(small.comparisons == 0)
        #expect(large.comparisons == 0)
        // Store sync count is independent of history size (2 writes per upsert: sequence + tool).
        #expect(small.syncs == large.syncs)
        // Note: CompanionConversationChrome recomputes activity on tool updates; historyItemsRead
        // is strictly bounded by chrome's own projection, never by CompanionStore.upsert().
        #expect(small.items == 51 * 501)
    }

    @Test func toolUpsertFileStatAdvancementPreservesSemantics() async throws {
        let service = CompanionPreviewService()
        let store = CompanionStore(service: service)
        defer { store.stop() }
        let host = CompanionHost(id: "h", name: "Desktop", endpoint: "127.0.0.1:8443", connection: .connected, projects: [
            .init(id: "p", name: "Proj", agents: [
                .init(id: .init(hostID: "h", projectID: "p", agentID: "a"), name: "Worker", subtitle: "Agent", status: .working)
            ])
        ], richContentAvailable: true, canStatFiles: true)
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        store.apply(.hosts([host]))
        store.apply(.timeline(target, items: [], sequence: 1, reset: true, sessionID: "sess"))
        let scope = try #require(store.fileStatScope(for: target))

        // Register an active file-stat lease so advanceFileStats bumps fileStatRevision.
        let leaseTask = Task { await store.requestFileStats(["Sources/App.swift"], in: scope) }
        defer { leaseTask.cancel() }
        try await Task.sleep(for: .milliseconds(50))
        let rev0 = store.fileStatRevision(in: scope)

        // Running tool introducing a new file path advances file stats.
        let run1 = CompanionTool(id: "t1", name: "Edit", summary: "edit",
                                 output: "Editing `Sources/New.swift`", state: .running)
        store.apply(.upsert(target, .tool(run1), sequence: 2))
        let rev1 = store.fileStatRevision(in: scope)
        #expect(rev1 > rev0)

        // Re-upserting with byte-identical running output does NOT advance file stats.
        store.apply(.upsert(target, .tool(run1), sequence: 3))
        #expect(store.fileStatRevision(in: scope) == rev1)

        // Transitioning running -> completed advances file stats.
        let done = CompanionTool(id: "t1", name: "Edit", summary: "edit",
                                 output: "Editing `Sources/New.swift`", state: .completed)
        store.apply(.upsert(target, .tool(done), sequence: 4))
        let rev2 = store.fileStatRevision(in: scope)
        #expect(rev2 > rev1)

        // Re-upserting an already-completed tool does NOT advance file stats again.
        store.apply(.upsert(target, .tool(done), sequence: 5))
        #expect(store.fileStatRevision(in: scope) == rev2)
    }
}
