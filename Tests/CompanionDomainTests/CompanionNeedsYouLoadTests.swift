import Foundation
import Testing
@testable import CompanionDomain

/// Holds every history read until the test answers it.
@MainActor private final class HeldHistoryService: CompanionService {
    var reads: [CompanionTarget] = []
    var replies: [CompanionTarget: CheckedContinuation<CompanionHistory, Error>] = [:]
    let started = AsyncStream<Void>.makeStream()

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        reads.append(target)
        return try await withCheckedThrowingContinuation { continuation in
            replies[target] = continuation
            started.continuation.yield(())
        }
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func reconnect(hostID: String) async {}
}

@Suite @MainActor struct CompanionNeedsYouLoadTests {
    private func item(_ id: String) -> CompanionAttentionItem {
        .init(agent: .init(id: .init(hostID: "host", projectID: "project", agentID: id), name: id, subtitle: "", status: .approval),
              hostName: "Mac", projectName: "Project", kind: .unreviewed)
    }

    @Test func waitingChatsLoadSideBySideAndOnlyOnce() async {
        let service = HeldHistoryService()
        let store = CompanionStore(service: service)
        let items = ["a", "b", "c"].map(item)
        var started = service.started.stream.makeAsyncIterator()

        store.loadChats(for: items)
        for _ in items { await started.next() }
        #expect(service.reads == items.map(\.agent.id), "every read starts before any has been answered")

        // The list changed while the reads were in flight: one card went, the others stay as they are.
        store.loadChats(for: Array(items.dropFirst()) + [item("d")])
        await started.next()
        #expect(service.reads.map(\.agentID) == ["a", "b", "c", "d"])

        for reply in service.replies.values { reply.resume(returning: .init(items: [])) }
        let targets = service.reads
        while !targets.allSatisfy({ store.conversation(for: $0).isLoaded }) { await Task.yield() }
    }
}
