import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor private final class QueuedDecisionService: CompanionService {
    var historyGate: CheckedContinuation<CompanionHistory, Error>?
    private var historyWaiter: CheckedContinuation<Void, Never>?
    var responses: [String] = []

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        try await withCheckedThrowingContinuation {
            historyGate = $0
            historyWaiter?.resume(); historyWaiter = nil
        }
    }
    func waitForHistory() async {
        if historyGate != nil { return }
        await withCheckedContinuation { historyWaiter = $0 }
    }
    func finishHistory(_ history: CompanionHistory) {
        let gate = historyGate; historyGate = nil; gate?.resume(returning: history)
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws { responses.append(approvalID) }
    func answer(_ questionID: String, answers: [String: CompanionAnswer], target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func reconnect(hostID: String) async {}
}

@Suite @MainActor struct CompanionQueuedDecisionDeliveryTests {
    private let target = CompanionTarget(hostID: "computer", projectID: "project", agentID: "agent")
    private var deny: CompanionApprovalOption { .init(id: "deny", label: "Deny", kind: .rejectOnce) }
    private var approval: CompanionApproval { .init(id: "request", toolName: "Shell", summary: "Run a command", options: [deny]) }

    private func store(_ service: QueuedDecisionService) -> CompanionStore {
        let store = CompanionStore(service: service)
        store.apply(.hosts([.init(id: target.hostID, name: "Computer", endpoint: "computer.local", connection: .connected,
            projects: [.init(id: target.projectID, name: "Project", agents: [
                .init(id: target, name: "Agent", subtitle: "Task", status: .approval, capabilities: [.chat, .approve])
            ])], controlEpoch: "epoch")]))
        store.apply(.timeline(target, items: [.approval(approval)], sequence: 1, reset: true, sessionID: "session"))
        return store
    }
    private var pending: CompanionDecisionQueue.Pending {
        .init(approval: approval, option: deny, target: target, agentName: "Agent", epoch: "epoch", sessionID: "session")
    }

    @Test func historyLoadAtUndoDeadlineDoesNotDropSwipedDecision() async throws {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        let clock = AnnexManualClock()
        let (commits, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        var commits = commits.makeAsyncIterator()
        let queue = CompanionDecisionQueue(clock: clock.clock) { decision in
            await store.respond(decision.presentation, option: decision.option)
            signal.yield(())
        }
        let load = Task { await store.load(target, force: true) }
        await service.waitForHistory()
        #expect(store.conversation(for: target).isLoading)
        queue.schedule(pending)
        await clock.waitForSleepers()
        clock.advance(by: .seconds(3))
        await commits.next()
        #expect(service.responses.isEmpty)
        #expect(queue.isPending(approval.id) || !store.decisionNotices(for: target).isEmpty,
                "The timer must retain the answer or explain why it was not sent")
        queue.undo(approval.id)
        service.finishHistory(.init(items: [.approval(approval)], sessionID: "session"))
        await load.value
    }

    @Test func timerDoesNotCancelTheTaskThatCommitsTheDecision() async {
        let clock = AnnexManualClock()
        let (commits, signal) = AsyncStream<Bool>.makeStream()
        defer { signal.finish() }
        var commits = commits.makeAsyncIterator()
        let queue = CompanionDecisionQueue(clock: clock.clock) { _ in signal.yield(Task.isCancelled) }
        queue.schedule(pending)
        await clock.waitForSleepers()
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == false)
    }
}
