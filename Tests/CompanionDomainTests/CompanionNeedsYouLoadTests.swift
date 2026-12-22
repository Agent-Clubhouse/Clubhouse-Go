import Foundation
import Testing
@testable import CompanionDomain

/// Holds every history read until the test answers it.
@MainActor private final class HeldHistoryService: CompanionService {
    var reads: [CompanionTarget] = []
    var replies: [CompanionTarget: CheckedContinuation<CompanionHistory, Error>] = [:]
    var mostAtOnce: [String: Int] = [:]
    let started = AsyncStream<Void>.makeStream()

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        reads.append(target)
        return try await withCheckedThrowingContinuation { continuation in
            replies[target] = continuation
            mostAtOnce[target.hostID] = max(mostAtOnce[target.hostID] ?? 0, replies.keys.filter { $0.hostID == target.hostID }.count)
            started.continuation.yield(())
        }
    }
    func answer(_ agentID: String) {
        guard let target = replies.keys.first(where: { $0.agentID == agentID }) else { return }
        replies.removeValue(forKey: target)?.resume(returning: .init(items: []))
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func reconnect(hostID: String) async {}
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct CompanionNeedsYouLoadTests {
    private func item(_ id: String, on host: String = "slow") -> CompanionAttentionItem {
        .init(agent: .init(id: .init(hostID: host, projectID: "project", agentID: id), name: id, subtitle: "", status: .approval),
              hostName: host, projectName: "Project", kind: .unreviewed)
    }

    @Test func computersLoadSideBySideWithAtMostTwoReadsEach() async {
        let service = HeldHistoryService()
        let store = CompanionStore(service: service)
        var started = service.started.stream.makeAsyncIterator()

        // Two cards for one agent still make one read.
        store.loadChats(for: [item("a"), item("a"), item("b"), item("c"), item("d"), item("other", on: "fast")])
        for _ in 0..<3 { await started.next() }
        #expect(Set(service.reads.map(\.agentID)) == ["a", "b", "other"], "a slow computer doesn't hold up another's card")

        service.answer("a")
        await started.next()
        #expect(service.reads.last?.agentID == "c", "the next chat starts when a read finishes")

        // The list changed: "d" was answered elsewhere and "e" is new. The reads in flight carry on.
        store.loadChats(for: [item("b"), item("c"), item("e")])
        service.answer("b")
        await started.next()
        for id in ["c", "e", "other"] { service.answer(id) }

        #expect(service.reads.map(\.agentID).sorted() == ["a", "b", "c", "e", "other"], "each once, and the card that went is never read")
        while !Task.isCancelled, !service.reads.allSatisfy({ store.conversation(for: $0).isLoaded }) { await Task.yield() }
        #expect(service.reads.allSatisfy { store.conversation(for: $0).isLoaded })
        #expect(service.mostAtOnce == ["slow": 2, "fast": 1])
    }

    /// A dropped connection can leave a read stuck until it times out, long after the computer is back.
    @Test func readsStuckFromALostConnectionDoNotHoldUpTheReturningComputer() async {
        let service = HeldHistoryService()
        let store = CompanionStore(service: service)
        let items = ["a", "b"].map { item($0) }
        func report(_ connection: CompanionConnection) {
            store.apply(.hosts([.init(id: "slow", name: "Slow", endpoint: "", connection: connection,
                                      projects: [.init(id: "project", name: "Project", agents: items.map(\.agent))])]))
        }
        var started = service.started.stream.makeAsyncIterator()
        report(.connected)
        store.loadChats(for: items)
        for _ in items { await started.next() }
        let stuck = service.replies
        service.replies = [:]

        report(.offline)
        store.loadChats(for: [])
        report(.connected)
        store.loadChats(for: items)
        for _ in items { await started.next() }
        #expect(service.reads.map(\.agentID).sorted() == ["a", "a", "b", "b"], "both chats are read again while the first reads hang")

        for id in ["a", "b"] { service.answer(id) }
        while !Task.isCancelled, !items.allSatisfy({ store.conversation(for: $0.agent.id).isLoaded }) { await Task.yield() }
        #expect(items.allSatisfy { store.conversation(for: $0.agent.id).isLoaded })
        for reply in stuck.values { reply.resume(throwing: CancellationError()) }
    }
}
