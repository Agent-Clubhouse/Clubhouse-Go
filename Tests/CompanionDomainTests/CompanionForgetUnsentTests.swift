import Foundation
import Testing
@testable import CompanionDomain

/// A send that stays in flight until the test fails it.
@MainActor private final class HeldSendService: CompanionService {
    var pending: [CheckedContinuation<CompanionCommandReceipt, Error>] = []
    var spawnError: CompanionServiceError?
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { CompanionHistory(items: []) }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt {
        try await withCheckedThrowingContinuation { pending.append($0) }
    }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt {
        if let spawnError { throw spawnError }
        return .init(clientCommandID: request.clientCommandID)
    }
    func reconnect(hostID: String) async {}
}

/// "Forget computer" discards what was still waiting to be sent to that computer, and nothing else (#823).
@Suite @MainActor struct CompanionForgetUnsentTests {
    private func target(_ host: String, _ agent: String = "agent") -> CompanionTarget {
        .init(hostID: host, projectID: "project", agentID: agent)
    }
    private func host(_ id: String) -> CompanionHost {
        .init(id: id, name: id, endpoint: "", connection: .connected, projects: [.init(id: "project", name: "Project", agents: [
            .init(id: target(id), name: "Agent", subtitle: "", status: .idle, capabilities: [.chat]),
            .init(id: target(id, "asleep"), name: "Asleep", subtitle: "", status: .sleeping, capabilities: [.chat, .wake]),
        ])])
    }
    private func image(_ id: String) -> CompanionImageAttachment {
        .init(id: id, bytes: .init(Data(id.utf8)), mimeType: "image/png", width: 1, height: 1)
    }

    @Test func forgetDiscardsOnlyThatComputersUnsentDataAndItDoesNotComeBack() async throws {
        let suite = "forget-unsent-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = HeldSendService()
        let store = CompanionStore(service: service, draftPersistence: CompanionLocalDrafts(defaults: defaults))
        defer { store.shutdown() }
        // "mac" is a prefix of "mac-mini": neither computer may be matched by the other's name.
        let forgotten = "mac", kept = "mac-mini"
        store.apply(.hosts([host(forgotten), host(kept)]))
        let review = try #require(CompanionEventReference(event: .object(["sessionId": .string("s"), "seq": .integer(1)])))
        for id in [forgotten, kept] {
            store.setDraft("Draft for \(id)", for: target(id))
            store.attachmentDrafts[target(id)] = [image("\(id)-image")]
            store.reportAttachmentProblem("Problem on \(id)", target: target(id))
            store.setDraft("Wake \(id)", for: target(id, "asleep"))
            store.fullReviews[target(id)] = ["request": .init(reference: review, digest: "d")]
        }
        let expansions = [forgotten, kept].map { store.transcriptExpansion(for: target($0)) }
        // A send to each sleeping agent is still in flight; a refusal would normally put its draft back.
        let first = Task { await store.sendDraft(to: target(forgotten, "asleep")) }
        while service.pending.count < 1 { await Task.yield() }
        let second = Task { await store.sendDraft(to: target(kept, "asleep")) }
        while service.pending.count < 2 { await Task.yield() }
        #expect(store.pendingCommands == [target(forgotten, "asleep"), target(kept, "asleep")])

        store.discardUnsent(hostID: forgotten)

        // The other computer's send is still in flight, so its field stays cleared (an empty entry, never persisted).
        #expect(store.drafts == [target(kept): "Draft for \(kept)", target(kept, "asleep"): ""])
        #expect(Set(store.attachmentDrafts.keys) == [target(kept)])
        #expect(store.notices[.operation(target(kept))] == "Problem on \(kept)")
        #expect(!store.notices.contains { if case .operation(let chat) = $0 { chat != target(kept) } else { false } })
        #expect(store.pendingCommands == [target(kept, "asleep")], "The other computer's send keeps its lock")
        #expect(Set(store.fullReviews.keys) == [target(kept)])
        #expect(store.transcriptExpansion(for: target(forgotten)) !== expansions[0], "Open rows are forgotten too")
        #expect(store.transcriptExpansion(for: target(kept)) === expansions[1])
        #expect(CompanionLocalDrafts(defaults: defaults).load() == [target(kept): "Draft for \(kept)"])

        for continuation in service.pending { continuation.resume(throwing: CompanionServiceError.rejected("Refused")) }
        await first.value
        await second.value
        #expect(store.drafts[target(forgotten, "asleep")] == nil, "A late refusal cannot restore a forgotten draft")
        #expect(store.notices[.operation(target(forgotten, "asleep"))] == nil)
        #expect(store.drafts[target(kept, "asleep")] == "Wake \(kept)", "The other computer's refused draft is restored as before")

        // The computer leaves, then is paired again: nothing old returns, and it takes new drafts.
        store.apply(.hosts([host(kept)]))
        store.apply(.hosts([host(forgotten), host(kept)]))
        store.flushDrafts()
        #expect(store.drafts.keys.allSatisfy { $0.hostID == kept })
        #expect(store.attachmentDrafts.keys.allSatisfy { $0.hostID == kept })
        #expect(CompanionLocalDrafts(defaults: defaults).load().keys.allSatisfy { $0.hostID == kept })
        store.setDraft("After pairing again", for: target(forgotten))
        store.flushDrafts()
        #expect(CompanionLocalDrafts(defaults: defaults).load()[target(forgotten)] == "After pairing again")
        #expect(CompanionLocalDrafts(defaults: defaults).load()[target(kept)] == "Draft for \(kept)")
    }

    @Test func anUnansweredStartGoesWithItsComputerAndNoLongerBlocksTheOthers() async {
        let service = HeldSendService()
        let store = CompanionStore(service: service)
        defer { store.shutdown() }
        store.apply(.hosts(["mac", "mac-mini"].map { id in var value = host(id); value.canControl = true; return value }))
        func start(on id: String) async -> Bool {
            await store.spawn(project: .init(hostID: id, projectID: "project"), prompt: "Task", provider: nil, model: nil)
        }
        service.spawnError = .uncertain("Reply lost")
        #expect(await !start(on: "mac"))
        service.spawnError = nil
        store.discardUnsent(hostID: "mac-mini")
        #expect(store.uncertainSpawnRequest?.prompt == "Task", "Forgetting another computer keeps it")
        #expect(await !start(on: "mac-mini"))

        store.discardUnsent(hostID: "mac")
        #expect(store.uncertainSpawnRequest == nil && store.notices[.spawn] == nil)
        #expect(await start(on: "mac-mini"))
    }

    @Test func aComputerThatOnlyDropsOutOfAReportKeepsItsDrafts() {
        let store = CompanionStore(service: HeldSendService())
        defer { store.shutdown() }
        store.apply(.hosts([host("mac")]))
        store.setDraft("Still here", for: target("mac"))
        store.apply(.hosts([]))
        #expect(store.drafts[target("mac")] == "Still here")
    }
}
