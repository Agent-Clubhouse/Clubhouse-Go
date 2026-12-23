import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor private final class QueuedDecisionService: CompanionService {
    struct Response {
        var approvalID: String
        var optionID: String
        var target: CompanionTarget
        var commandID: String
        var wasCancelled: Bool
        var reviewedDigest: String?
    }
    var historyGate: CheckedContinuation<CompanionHistory, Error>?
    private var historyWaiter: CheckedContinuation<Void, Never>?
    var cancelGate: CheckedContinuation<Void, Never>?
    private var cancelWaiter: CheckedContinuation<Void, Never>?
    var responseGate: CheckedContinuation<Void, Never>?
    private var responseWaiter: CheckedContinuation<Void, Never>?
    var holdCancel = false
    var holdSend = false
    var sendGate: CheckedContinuation<Void, Never>?
    private var sendWaiter: CheckedContinuation<Void, Never>?
    var cancelError: Error?
    var sendError: Error?
    var sends: [CompanionSendRequest] = []
    var holdResponse = false
    var responseError: Error?
    var holdEachResponse = false
    enum ResponseSignal: Sendable { case invoked(String), returned }
    let heldResponseCalls = AsyncStream<ResponseSignal>.makeStream()
    var responseGates: [String: CheckedContinuation<Void, Error>] = [:]
    var fullEventValue: AnnexFullEvent?
    var responses: [Response] = []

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
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt {
        sends.append(request)
        if holdSend {
            await withCheckedContinuation {
                sendGate = $0
                sendWaiter?.resume(); sendWaiter = nil
            }
        }
        if let sendError { throw sendError }
        return .init(clientCommandID: request.clientCommandID)
    }
    func waitForSend() async {
        if sendGate != nil { return }
        await withCheckedContinuation { sendWaiter = $0 }
    }
    func finishSend() { let gate = sendGate; sendGate = nil; gate?.resume() }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {
        if holdCancel {
            await withCheckedContinuation {
                cancelGate = $0
                cancelWaiter?.resume(); cancelWaiter = nil
            }
        }
        if let cancelError { throw cancelError }
    }
    func waitForCancel() async {
        if cancelGate != nil { return }
        await withCheckedContinuation { cancelWaiter = $0 }
    }
    func finishCancel() { let gate = cancelGate; cancelGate = nil; gate?.resume() }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        try await respond(to: approvalID, optionID: optionID, reviewedDigest: nil, target: target, clientCommandID: clientCommandID)
    }
    func respond(to approvalID: String, optionID: String, reviewedDigest: String?, target: CompanionTarget, clientCommandID: String) async throws {
        responses.append(.init(approvalID: approvalID, optionID: optionID, target: target, commandID: clientCommandID, wasCancelled: Task.isCancelled, reviewedDigest: reviewedDigest))
        if holdEachResponse {
            try await withCheckedThrowingContinuation { continuation in
                responseGates[clientCommandID] = continuation
                heldResponseCalls.continuation.yield(.invoked(clientCommandID))
            }
        } else if holdResponse {
            await withCheckedContinuation {
                responseGate = $0
                responseWaiter?.resume(); responseWaiter = nil
            }
        }
        if let responseError { throw responseError }
    }
    func waitForResponse() async {
        if responseGate != nil { return }
        await withCheckedContinuation { responseWaiter = $0 }
    }
    func finishResponse() { let gate = responseGate; responseGate = nil; gate?.resume() }
    func finishResponse(_ commandID: String, error: Error? = nil) {
        let gate = responseGates.removeValue(forKey: commandID)
        if let error { gate?.resume(throwing: error) } else { gate?.resume() }
    }
    func finishAllResponses() {
        let gates = Array(responseGates.values)
        responseGates.removeAll()
        for gate in gates { gate.resume(throwing: CancellationError()) }
    }
    func fullEvent(_ reference: CompanionEventReference, target: CompanionTarget) async throws -> AnnexFullEvent {
        guard let fullEventValue else { throw CompanionServiceError.unavailable("No full event configured") }
        return fullEventValue
    }
    func answer(_ questionID: String, answers: [String: CompanionAnswer], target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func reconnect(hostID: String) async {}
}

@Suite @MainActor struct CompanionQueuedDecisionDeliveryTests {
    private let target = CompanionTarget(hostID: "computer", projectID: "project", agentID: "agent")
    private var deny: CompanionApprovalOption { .init(id: "deny", label: "Deny", kind: .rejectOnce) }
    private var allow: CompanionApprovalOption { .init(id: "allow", label: "Allow once", kind: .allowOnce) }
    private var approval: CompanionApproval { .init(id: "request", toolName: "Shell", summary: "Run a command", options: [allow, deny]) }
    private func host(epoch: String = "epoch", connection: CompanionConnection = .connected) -> CompanionHost {
        .init(id: target.hostID, name: "Computer", endpoint: "computer.local", connection: connection,
              projects: [.init(id: target.projectID, name: "Project", agents: [
                .init(id: target, name: "Agent", subtitle: "Task", status: .approval, capabilities: [.chat, .approve, .cancel])
              ])], controlEpoch: epoch)
    }
    private func store(_ service: QueuedDecisionService) -> CompanionStore {
        let store = CompanionStore(service: service)
        store.apply(.hosts([host()]))
        store.apply(.timeline(target, items: [.approval(approval)], sequence: 1, reset: true, sessionID: "session"))
        return store
    }
    private func pending(allowing: Bool = false) -> CompanionDecisionQueue.Pending {
        .init(approval: approval, option: allowing ? allow : deny, target: target, agentName: "Agent", epoch: "epoch", sessionID: "session")
    }
    private func queue(_ store: CompanionStore, clock: AnnexManualClock,
                       signal: AsyncStream<CompanionDecisionResponseOutcome>.Continuation) -> CompanionDecisionQueue {
        CompanionDecisionQueue(clock: clock.clock) { decision in
            let outcome = await store.respond(decision.presentation, option: decision.option)
            signal.yield(outcome)
            return outcome
        }
    }

    private func refresh(_ store: CompanionStore, service: QueuedDecisionService,
                         approval: CompanionApproval, sessionID: String = "session") async {
        let read = Task { await store.load(target, force: true) }
        await service.waitForHistory()
        service.finishHistory(.init(items: [.approval(approval)], sessionID: sessionID))
        await read.value
    }

    @Test(arguments: [false, true])
    func historyLoadAtUndoDeadlineDoesNotDropSwipedDecision(allowing: Bool) async throws {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        let clock = AnnexManualClock()
        let (events, signal) = AsyncStream<CompanionDecisionResponseOutcome>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()
        let queue = queue(store, clock: clock, signal: signal)
        let load = Task { await store.load(target, force: true) }
        await service.waitForHistory()
        #expect(store.conversation(for: target).isLoading)
        let decision = pending(allowing: allowing)
        queue.schedule(decision)
        await clock.waitForSleepers()
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == .notSent(.loadingHistory))
        await clock.waitForSleepers()
        #expect(service.responses.isEmpty)
        #expect(queue.pending == [decision], "Keep the original answer, target, epoch and session")
        service.finishHistory(.init(items: [.approval(approval)], sessionID: "session"))
        await load.value
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == .attempted)
        #expect(service.responses.map(\.optionID) == [decision.option.id])
        #expect(service.responses.first?.target == target)
        #expect(service.responses.first?.wasCancelled == false)
        #expect(queue.pending.isEmpty)
        #expect(store.decisionNotices(for: target).isEmpty)
        await queue.send(pending().id)
        #expect(service.responses.count == 1)
    }

    @Test func resyncDefersUntilACompletedHistoryReadRestoresReadiness() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        store.apply(.resyncRequired(hostID: target.hostID))
        let clock = AnnexManualClock()
        let (events, signal) = AsyncStream<CompanionDecisionResponseOutcome>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()
        let queue = queue(store, clock: clock, signal: signal)
        queue.schedule(pending())
        await clock.waitForSleepers(); clock.advance(by: .seconds(3))
        #expect(await commits.next() == .notSent(.needsResync))
        await clock.waitForSleepers()
        #expect(queue.isPending(pending().id) && service.responses.isEmpty)
        await refresh(store, service: service, approval: approval)
        #expect(!store.conversation(for: target).requiresResync)
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == .attempted)
        #expect(service.responses.map(\.optionID) == [deny.id])
        #expect(queue.pending.isEmpty)
    }

    @Test func anotherCommandInFlightDoesNotConsumeTheQueuedAnswer() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        service.holdCancel = true
        let cancel = Task { await store.cancel(target) }
        await service.waitForCancel()
        let clock = AnnexManualClock()
        let (events, signal) = AsyncStream<CompanionDecisionResponseOutcome>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()
        let queue = queue(store, clock: clock, signal: signal)
        queue.schedule(pending())
        await clock.waitForSleepers(); clock.advance(by: .seconds(3))
        #expect(await commits.next() == .notSent(.commandInFlight))
        await clock.waitForSleepers()
        #expect(queue.isPending(pending().id) && service.responses.isEmpty)
        service.finishCancel(); await cancel.value
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == .attempted)
        #expect(service.responses.count == 1 && service.responses.first?.optionID == deny.id)
    }

    @Test func undoAfterDeferralCancelsTheRetainedAnswer() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        store.apply(.resyncRequired(hostID: target.hostID))
        let clock = AnnexManualClock()
        let (events, signal) = AsyncStream<CompanionDecisionResponseOutcome>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()
        let queue = queue(store, clock: clock, signal: signal)
        queue.schedule(pending())
        await clock.waitForSleepers(); clock.advance(by: .seconds(3))
        #expect(await commits.next() == .notSent(.needsResync))
        await clock.waitForSleepers()
        queue.undo(pending().id)
        await refresh(store, service: service, approval: approval)
        clock.advance(by: .seconds(3))
        await queue.send(pending().id)
        #expect(queue.pending.isEmpty && service.responses.isEmpty)
        #expect(clock.sleeperCount == 0)
    }

    @Test(arguments: ["epoch", "session", "request"])
    func aDeferredAnswerCannotFollowAReplacementPresentation(replacement: String) async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        store.apply(.resyncRequired(hostID: target.hostID))
        let clock = AnnexManualClock()
        let (events, signal) = AsyncStream<CompanionDecisionResponseOutcome>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()
        let queue = queue(store, clock: clock, signal: signal)
        queue.schedule(pending(allowing: true))
        await clock.waitForSleepers(); clock.advance(by: .seconds(3))
        #expect(await commits.next() == .notSent(.needsResync))
        await clock.waitForSleepers()
        if replacement == "epoch" { store.apply(.hosts([host(epoch: "replacement")])) }
        var current = approval
        if replacement == "request" { current.summary = "A different command with the same request identifier" }
        await refresh(store, service: service, approval: current,
                      sessionID: replacement == "session" ? "replacement" : "session")
        let items = store.conversation(for: target).items
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == .notSent(.requestChanged))
        #expect(queue.pending.isEmpty && service.responses.isEmpty)
        #expect(store.conversation(for: target).items == items)
        #expect(!store.decisionNotices(for: target).isEmpty)
    }

    @Test func concurrentSendAndRescheduleCannotCommitTheSameAnswerTwice() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        service.holdResponse = true
        let queue = CompanionDecisionQueue { await store.respond($0.presentation, option: $0.option) }
        queue.schedule(pending())
        let first = Task { await queue.send(pending().id) }
        await service.waitForResponse()
        queue.schedule(pending())
        await queue.send(pending().id)
        #expect(service.responses.count == 1)
        service.finishResponse(); _ = await first.value
        #expect(queue.pending.isEmpty)
        await queue.send(pending().id)
        #expect(service.responses.count == 1)
    }

    @Test(arguments: [false, true])
    func anInvokedServiceIsNeverAutomaticallyRetried(ambiguous: Bool) async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        service.responseError = ambiguous ? CompanionServiceError.uncertain("Lost reply") : CompanionServiceError.rejected("Refused")
        let clock = AnnexManualClock()
        let queue = CompanionDecisionQueue(clock: clock.clock) { await store.respond($0.presentation, option: $0.option) }
        queue.schedule(pending())
        await clock.waitForSleepers()
        await queue.send(pending().id)
        #expect(queue.pending.isEmpty && service.responses.count == 1)
        #expect(store.notices[.operation(target)] != nil)
        clock.advance(by: .seconds(30))
        await queue.send(pending().id)
        #expect(service.responses.count == 1)
        #expect(clock.sleeperCount == 0)
    }

    @Test func reconnectingRecordsTheExistingNoticeWithoutAutomaticReplay() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        store.apply(.hosts([host(connection: .reconnecting)]))
        let clock = AnnexManualClock()
        let queue = CompanionDecisionQueue(clock: clock.clock) { await store.respond($0.presentation, option: $0.option) }
        queue.schedule(pending())
        await clock.waitForSleepers()
        await queue.send(pending().id)
        #expect(queue.pending.isEmpty && service.responses.isEmpty)
        #expect(store.decisionNotices(for: target).first?.cause == .reconnecting)
        #expect(store.decisionNotices(for: target).first?.message.contains("Answer again") == true)
        store.apply(.hosts([host()]))
        clock.advance(by: .seconds(30))
        await queue.send(pending().id)
        #expect(service.responses.isEmpty && clock.sleeperCount == 0)
    }

    @Test func shutdownStopsTheRetryWithoutResurrectingStoreState() async {
        let service = QueuedDecisionService(), store = store(service)
        let clock = AnnexManualClock()
        let queue = CompanionDecisionQueue(clock: clock.clock) { await store.respond($0.presentation, option: $0.option) }
        queue.schedule(pending())
        await clock.waitForSleepers()
        store.shutdown()
        await queue.send(pending().id)
        #expect(queue.pending.isEmpty && service.responses.isEmpty)
        #expect(!store.notices.contains { if case .notSent = $0 { true } else { false } })
    }

    @Test func aDirectAnswerThatWinsDuringDeferralIsNotSentAgain() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        store.apply(.resyncRequired(hostID: target.hostID))
        let clock = AnnexManualClock()
        let (events, signal) = AsyncStream<CompanionDecisionResponseOutcome>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()
        let queue = queue(store, clock: clock, signal: signal)
        queue.schedule(pending())
        await clock.waitForSleepers(); clock.advance(by: .seconds(3))
        #expect(await commits.next() == .notSent(.needsResync))
        await clock.waitForSleepers()
        await refresh(store, service: service, approval: approval)
        await store.respond(approval, option: deny, target: target)
        let resolved = store.conversation(for: target).items
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == .notSent(.alreadyHandled))
        #expect(queue.pending.isEmpty && service.responses.count == 1)
        #expect(service.responses.first?.optionID == deny.id)
        #expect(store.conversation(for: target).items == resolved)
        #expect(store.decisionNotices(for: target).isEmpty)
    }

    @Test func aDirectTapDuringResyncHasAnExplicitNotSentNoticeWithoutAQueue() async throws {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        store.apply(.resyncRequired(hostID: target.hostID))
        let presentation = store.decisionPresentation(.approval(approval), target: target)
        let outcome = await store.respond(presentation, option: deny)
        #expect(outcome == .notSent(.needsResync))
        #expect(service.responses.isEmpty)
        let notice = try #require(store.decisionNotices(for: target).first)
        #expect(notice.cause == .precondition && notice.action == .approval(approval.id))
        #expect(notice.message.contains("needs to refresh") && notice.message.hasPrefix("Not sent"))
    }

    @Test(arguments: [false, true], [false, true])
    func aRefusedDirectOppositeAnswerRetiresAnOlderSwipe(afterDeferral: Bool, presented: Bool) async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        let clock = AnnexManualClock()
        let (events, signal) = AsyncStream<CompanionDecisionResponseOutcome>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()
        let queue = queue(store, clock: clock, signal: signal)
        queue.schedule(pending(allowing: true))
        await clock.waitForSleepers()
        if afterDeferral {
            store.apply(.resyncRequired(hostID: target.hostID))
            clock.advance(by: .seconds(3))
            #expect(await commits.next() == .notSent(.needsResync))
            await clock.waitForSleepers()
            await refresh(store, service: service, approval: approval)
        }
        service.responseError = CompanionServiceError.rejected("Direct Deny refused")
        let outcome: CompanionDecisionResponseOutcome
        if presented { outcome = await store.respond(store.decisionPresentation(.approval(approval), target: target), option: deny) }
        else { outcome = await store.respond(approval, option: deny, target: target) }
        #expect(outcome == .attempted)
        #expect(store.conversation(for: target).items.contains(.approval(approval)))
        service.responseError = nil
        store.dismissError(for: target)
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == .notSent(.alreadyHandled))
        #expect(service.responses.map(\.optionID) == [deny.id], "An older Allow cannot follow a human's refused Deny")
        #expect(queue.pending.isEmpty && clock.sleeperCount == 0)
    }

    @Test func swipesForDifferentTargetsWithTheSameRequestIDAreIndependentWhileOneIsInFlight() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        var otherHost = host()
        otherHost.id = "other-computer"
        var otherAgent = otherHost.projects[0].agents[0]
        otherAgent.id = .init(hostID: otherHost.id, projectID: target.projectID, agentID: target.agentID)
        otherHost.projects[0].agents = [otherAgent]
        store.apply(.hosts([host(), otherHost]))
        store.apply(.timeline(otherAgent.id, items: [.approval(approval)], sequence: 1, reset: true, sessionID: "session"))
        service.holdResponse = true
        let queue = CompanionDecisionQueue { await store.respond($0.presentation, option: $0.option) }
        let first = pending()
        queue.schedule(first)
        let send = Task { await queue.send(first.id) }
        await service.waitForResponse()
        var second = pending(allowing: true)
        second.target = otherAgent.id
        queue.schedule(second)
        #expect(queue.pending == [second], "An in-flight request on another computer must not consume this swipe")
        service.holdResponse = false
        await queue.send(second.id)
        #expect(service.responses.map(\.target) == [target, otherAgent.id])
        #expect(service.responses.map(\.optionID) == [deny.id, allow.id])
        service.finishResponse(); await send.value
        #expect(queue.pending.isEmpty)
    }

    @Test func aHeldDuplicateRawCallbackIsAlreadyHandledWithoutAFalseNotice() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        service.holdResponse = true
        let first = Task { await store.respond(approval, option: deny, target: target) }
        await service.waitForResponse()
        #expect(await store.respond(approval, option: allow, target: target) == .notSent(.alreadyHandled))
        #expect(service.responses.count == 1)
        #expect(store.decisionNotices(for: target).isEmpty)
        var replacement = approval
        replacement.summary = "A genuinely changed payload"
        #expect(await store.respond(replacement, option: deny, target: target) == .notSent(.requestChanged))
        #expect(store.decisionNotices(for: target).count == 1, "Changed payloads still have an explicit refusal")
        service.finishResponse(); _ = await first.value
        #expect(service.responses.count == 1)
    }

    @Test func aFreshHumanSwipeAfterRefusalUsesTheNewAttemptWitness() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        service.responseError = CompanionServiceError.rejected("Direct Deny refused")
        await store.respond(approval, option: deny, target: target)
        service.responseError = nil
        let presentation = store.decisionPresentation(.approval(approval), target: target)
        var fresh = pending(allowing: true)
        fresh.attemptID = presentation.attemptID
        #expect(fresh.attemptID != nil)
        let queue = CompanionDecisionQueue { await store.respond($0.presentation, option: $0.option) }
        queue.schedule(fresh)
        await queue.send(fresh.id)
        #expect(service.responses.map(\.optionID) == [deny.id, allow.id])
        #expect(queue.pending.isEmpty)
    }

    @Test func attemptingOneRequestDoesNotRetireAnotherRequestsQueuedIntent() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        var otherApproval = approval
        otherApproval.id = "another-request"
        store.apply(.timeline(target, items: [.approval(approval), .approval(otherApproval)], sequence: 2, reset: true, sessionID: "session"))
        var otherDecision = pending(allowing: true)
        otherDecision.approval = otherApproval
        let queue = CompanionDecisionQueue { await store.respond($0.presentation, option: $0.option) }
        queue.schedule(otherDecision)
        await store.respond(approval, option: deny, target: target)
        await queue.send(otherDecision.id)
        #expect(service.responses.map(\.approvalID) == [approval.id, otherApproval.id])
        #expect(service.responses.map(\.optionID) == [deny.id, allow.id])
    }

    @Test(arguments: ["computer", "project", "agent", "epoch", "session", "payload", "attempt", "scope"])
    func undoAndTimersUseTheEntirePresentation(context: String) async {
        let clock = AnnexManualClock()
        let first = pending()
        var second = first
        switch context {
        case "computer": second.target.hostID = "other"
        case "project": second.target.projectID = "other"
        case "agent": second.target.agentID = "other"
        case "epoch": second.epoch = "other"
        case "session": second.sessionID = "other"
        case "payload": second.approval.summary = "A replacement request"
        case "scope": second.scopeGeneration = 1
        default: second.attemptID = UUID()
        }
        let (events, signal) = AsyncStream<CompanionDecisionQueue.Pending>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()
        let queue = CompanionDecisionQueue(clock: clock.clock) { decision in signal.yield(decision); return .attempted }
        queue.schedule(first); queue.schedule(second)
        await clock.waitForSleepers(2)
        #expect(queue.pending.count == 2)
        queue.undo(first.id)
        #expect(!queue.isPending(first.id) && queue.isPending(second.id))
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == second)
        #expect(queue.pending.isEmpty)
    }

    @Test(arguments: ["catalog", "host"], [false, true])
    func removalAndSameContextReappearanceCannotReviveAnOlderSwipe(removal: String, refusedDirectAnswer: Bool) async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        let clock = AnnexManualClock()
        let (events, signal) = AsyncStream<CompanionDecisionResponseOutcome>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()
        let queue = queue(store, clock: clock, signal: signal)
        queue.schedule(pending(allowing: true))
        await clock.waitForSleepers()
        if refusedDirectAnswer {
            service.responseError = CompanionServiceError.rejected("Direct Deny refused")
            #expect(await store.respond(approval, option: deny, target: target) == .attempted)
            service.responseError = nil
            store.dismissError(for: target)
        }
        if removal == "catalog" {
            var omitted = host()
            omitted.hasLoadedCatalog = true
            omitted.projects[0].agents = []
            store.apply(.hosts([omitted]))
        } else { store.apply(.hosts([])) }
        #expect(store.agent(for: target) == nil)
        #expect(store.conversation(for: target).items.isEmpty)
        store.apply(.hosts([host()]))
        await refresh(store, service: service, approval: approval)
        #expect(store.canOperate(target), "Reappearance is fully usable with the original epoch/session/payload")
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == .notSent(.requestChanged))
        #expect(service.responses.map(\.optionID) == (refusedDirectAnswer ? [deny.id] : []), "Removal irreversibly retires the old Allow")
        #expect(queue.pending.isEmpty)
        let fresh = store.decisionPresentation(.approval(approval), target: target)
        var freshSwipe = pending(allowing: true)
        freshSwipe.attemptID = fresh.attemptID
        freshSwipe.scopeGeneration = fresh.scopeGeneration
        queue.schedule(freshSwipe)
        await queue.send(freshSwipe.id)
        #expect(await commits.next() == .attempted, "A fresh human swipe after reappearance is still allowed")
        #expect(service.responses.map(\.optionID) == (refusedDirectAnswer ? [deny.id, allow.id] : [allow.id]))
    }

    @Test func removingAnotherComputerDoesNotRetireThisTargetsQueuedAnswer() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        var otherHost = host()
        otherHost.id = "other-computer"
        var otherAgent = otherHost.projects[0].agents[0]
        otherAgent.id.hostID = otherHost.id
        otherHost.projects[0].agents = [otherAgent]
        store.apply(.hosts([host(), otherHost]))
        let queue = CompanionDecisionQueue { await store.respond($0.presentation, option: $0.option) }
        let decision = pending(allowing: true)
        queue.schedule(decision)
        store.apply(.hosts([host()]))
        #expect(store.approvalScopeGeneration(for: target) == 0)
        #expect(store.approvalScopeGeneration(for: otherAgent.id) > 0)
        await queue.send(decision.id)
        #expect(service.responses.map(\.optionID) == [allow.id])
        #expect(service.responses.first?.target == target)
    }

    @Test func eachRemovalRetiresPresentationsCapturedAfterThePreviousRemoval() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        store.apply(.hosts([]))
        store.apply(.hosts([host()]))
        await refresh(store, service: service, approval: approval)
        let betweenRemovals = store.decisionPresentation(.approval(approval), target: target)
        store.apply(.hosts([]))
        store.apply(.hosts([host()]))
        await refresh(store, service: service, approval: approval)
        let current = store.decisionPresentation(.approval(approval), target: target)
        #expect(current.scopeGeneration > betweenRemovals.scopeGeneration)
        #expect(await store.respond(betweenRemovals, option: allow) == .notSent(.requestChanged))
        #expect(service.responses.isEmpty)
        #expect(await store.respond(current, option: deny) == .attempted)
        #expect(service.responses.map(\.optionID) == [deny.id])
    }

    private func heldAnswer(_ store: CompanionStore, service: QueuedDecisionService,
                            request: CompanionApproval) -> Task<CompanionDecisionResponseOutcome, Never> {
        Task {
            let outcome = await store.respond(request, option: allow, target: target)
            service.heldResponseCalls.continuation.yield(.returned)
            return outcome
        }
    }

    private func heldCommandID(_ signal: QueuedDecisionService.ResponseSignal?) throws -> String {
        guard case .invoked(let id) = signal else {
            Issue.record("Answer returned before entering its held service call")
            throw CancellationError()
        }
        return id
    }

    private func oldAnswerError(_ outcome: String) -> Error? {
        switch outcome {
        case "rejected": CompanionServiceError.rejected("Old answer refused")
        case "uncertain": CompanionServiceError.uncertain("Old answer unknown")
        case "incomplete": CompanionServiceError.incompleteRepresentation("Old answer needs review")
        default: nil
        }
    }

    @Test(arguments: ["success", "rejected", "uncertain", "incomplete"], ["epoch", "session", "reviewedPayload", "identical"])
    func aRetiredAnswerCannotFinalizeOverANewerSubmittingAnswer(outcome: String, replacement: String) async throws {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown(); service.finishAllResponses() }
        service.holdEachResponse = true
        var calls = service.heldResponseCalls.stream.makeAsyncIterator()
        let first = heldAnswer(store, service: service, request: approval)
        let firstID = try heldCommandID(await calls.next())
        store.apply(.hosts([]))
        store.apply(.hosts([host(epoch: replacement == "epoch" ? "new-epoch" : "epoch")]))
        let session = replacement == "session" ? "new-session" : "session"
        var fresh = approval
        if replacement == "reviewedPayload" {
            fresh.summary = "Incomplete input: fresh request B"
            let event: AnnexJSON = .object(["agentId": .string(target.agentID), "sessionId": .string(session),
                "seq": .integer(7), "type": .string("permission_request"),
                "data": .object(["requestId": .string(fresh.id)])])
            let eventReference = try #require(CompanionEventReference(event: event))
            fresh.eventReference = eventReference
            let body: AnnexJSON = .object(["version": .integer(1), "agentId": .string(target.agentID),
                "sessionId": .string(session), "seq": .integer(7), "digest": .string("sha256:" + String(repeating: "a", count: 64)), "event": event])
            service.fullEventValue = try AnnexFullEvent(data: JSONEncoder().encode(body), agentID: target.agentID, sessionID: session, sequence: 7)
        }
        await refresh(store, service: service, approval: fresh, sessionID: session)
        if let reference = fresh.eventReference {
            #expect(!store.canApprove(fresh, target: target))
            let full = try await store.fetchFullEvent(reference, target: target)
            #expect(store.acknowledgeFullReview(full, reference: reference, target: target))
            #expect(store.canApprove(fresh, target: target))
        }
        let second = heldAnswer(store, service: service, request: fresh)
        let secondID = try heldCommandID(await calls.next())
        #expect(firstID != secondID)
        let submitting = store.conversation(for: target).items
        let review = store.fullReviews[target]?[fresh.id]
        #expect(service.responses.last?.reviewedDigest == review?.digest)
        #expect(store.pendingCommands.contains(target))
        service.finishResponse(firstID, error: oldAnswerError(outcome))
        #expect(await first.value == .attempted)
        #expect(store.conversation(for: target).items == submitting, "Retired A cannot replace B's payload or resolution")
        #expect(store.pendingCommands.contains(target), "A cannot release B's command reservation")
        #expect(store.fullReviews[target]?[fresh.id]?.reference == review?.reference)
        #expect(store.fullReviews[target]?[fresh.id]?.digest == review?.digest)
        #expect(store.notices[.fullReview(target, approvalID: fresh.id)] == nil)
        #expect(store.notices[.operation(target)] == nil)
        #expect(!store.conversation(for: target).requiresResync)
        service.finishResponse(secondID)
        #expect(await second.value == .attempted)
        var accepted = fresh; accepted.resolution = .allowed
        #expect(store.conversation(for: target).items == [.approval(accepted)])
        #expect(!store.pendingCommands.contains(target))
        #expect(service.responses.count == 2)
    }

    @Test(arguments: ["success", "rejected", "uncertain", "incomplete"])
    func shutdownFencesEveryLateAnswerFinalization(outcome: String) async throws {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown(); service.finishAllResponses() }
        service.holdEachResponse = true
        var calls = service.heldResponseCalls.stream.makeAsyncIterator()
        let answer = heldAnswer(store, service: service, request: approval)
        let id = try heldCommandID(await calls.next())
        store.shutdown()
        let retired = store.conversation(for: target).items
        service.finishResponse(id, error: oldAnswerError(outcome))
        #expect(await answer.value == .attempted)
        #expect(store.conversation(for: target).items == retired)
        #expect(store.notices[.operation(target)] == nil)
        #expect(store.notices[.fullReview(target, approvalID: approval.id)] == nil)
        #expect(!store.conversation(for: target).requiresResync)
        #expect(!store.pendingCommands.contains(target))
        #expect(service.responses.count == 1)
    }

    @Test(arguments: ["success", "rejected", "uncertain", "incomplete"], ["epoch", "session", "payload"])
    func aChangedPresentationFencesCompletionWhileTheOriginalCallStillOwnsItsReservation(outcome: String, replacement: String) async throws {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown(); service.finishAllResponses() }
        service.holdEachResponse = true
        var calls = service.heldResponseCalls.stream.makeAsyncIterator()
        let answer = heldAnswer(store, service: service, request: approval)
        let id = try heldCommandID(await calls.next())
        var fresh = approval
        if replacement == "payload" { fresh.summary = "A new pending request payload" }
        if replacement == "epoch" { store.apply(.hosts([host(epoch: "new-epoch")])) }
        await refresh(store, service: service, approval: fresh, sessionID: replacement == "session" ? "new-session" : "session")
        #expect(store.pendingCommands.contains(target))
        let authoritative = store.conversation(for: target).items
        service.finishResponse(id, error: oldAnswerError(outcome))
        #expect(await answer.value == .attempted)
        #expect(store.conversation(for: target).items == authoritative)
        #expect(store.notices[.operation(target)] == nil)
        #expect(store.notices[.fullReview(target, approvalID: fresh.id)] == nil)
        #expect(!store.conversation(for: target).requiresResync)
        #expect(!store.pendingCommands.contains(target), "The original owner still releases its own obsolete reservation")
        #expect(store.canApprove(fresh, target: target))
        #expect(service.responses.count == 1)
    }

    @Test(arguments: ["cancel", "send"], [false, true])
    func aRetiredOtherCommandCannotReleaseAFreshApprovalBarrier(kind: String, fails: Bool) async throws {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown(); service.finishCancel(); service.finishSend(); service.finishAllResponses() }
        service.holdCancel = kind == "cancel"
        service.holdSend = kind == "send"
        if fails {
            service.cancelError = CompanionServiceError.rejected("Old cancel refused")
            service.sendError = CompanionServiceError.rejected("Old send refused")
        }
        store.setDraft("Old send", for: target)
        let old = Task {
            if kind == "cancel" { await store.cancel(target) }
            else { await store.sendDraft(to: target) }
        }
        if kind == "cancel" { await service.waitForCancel() } else { await service.waitForSend() }
        #expect(store.pendingCommands.contains(target))
        store.apply(.hosts([]))
        store.apply(.hosts([host(epoch: "fresh-epoch")]))
        var b = approval; b.id = "B"
        var c = approval; c.id = "C"
        await refresh(store, service: service, approval: b, sessionID: "fresh-session")
        store.apply(.upsert(target, .approval(c), sequence: 2))
        store.setDraft("New typing", for: target)
        service.holdEachResponse = true
        var calls = service.heldResponseCalls.stream.makeAsyncIterator()
        let current = heldAnswer(store, service: service, request: b)
        let currentID = try heldCommandID(await calls.next())
        if kind == "cancel" { service.finishCancel() } else { service.finishSend() }
        await old.value
        #expect(store.pendingCommands.contains(target), "Retired cleanup must not remove B's barrier")
        #expect(store.notices[.operation(target)] == nil)
        #expect(store.drafts[target] == "New typing")
        let competing = heldAnswer(store, service: service, request: c)
        if case .invoked(let unexpectedID) = await calls.next() {
            Issue.record("C entered the service while B was still submitting")
            service.finishResponse(unexpectedID)
        }
        #expect(await competing.value == .notSent(.commandInFlight))
        #expect(service.responses.map(\.approvalID) == [b.id])
        #expect(store.pendingCommands.contains(target))
        service.finishResponse(currentID)
        #expect(await current.value == .attempted)
        var accepted = b; accepted.resolution = .allowed
        #expect(store.conversation(for: target).items.contains(.approval(accepted)))
        #expect(store.conversation(for: target).items.contains(.approval(c)))
        #expect(!store.pendingCommands.contains(target))
    }

    @Test(arguments: ["cancel", "send"], [false, true])
    func shutdownRetiresSharedCommandLeasesAndPreservesClosedDrafts(kind: String, fails: Bool) async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown(); service.finishCancel(); service.finishSend() }
        service.holdCancel = kind == "cancel"
        service.holdSend = kind == "send"
        if fails {
            service.cancelError = CompanionServiceError.rejected("Old cancel refused")
            service.sendError = CompanionServiceError.rejected("Old send refused")
        }
        store.setDraft("Old send", for: target)
        let old = Task {
            if kind == "cancel" { await store.cancel(target) }
            else { await store.sendDraft(to: target) }
        }
        if kind == "cancel" { await service.waitForCancel() } else { await service.waitForSend() }
        store.shutdown()
        let retired = store.conversation(for: target).items
        #expect(store.pendingCommands.isEmpty)
        if kind == "cancel" { service.finishCancel() } else { service.finishSend() }
        await old.value
        #expect(store.pendingCommands.isEmpty)
        #expect(store.conversation(for: target).items == retired)
        #expect(store.notices[.operation(target)] == nil)
        service.holdSend = false
        store.setDraft("Keep this closed draft", for: target)
        #expect(!store.canSend(target))
        await store.sendDraft(to: target)
        #expect(store.drafts[target] == "Keep this closed draft")
        #expect(service.sends.count == (kind == "send" ? 1 : 0))
    }

    private func captured(_ store: CompanionStore, option: CompanionApprovalOption,
                          request: CompanionApproval? = nil, on agent: CompanionTarget? = nil) -> CompanionDecisionQueue.Pending {
        let request = request ?? approval, agent = agent ?? target
        let presentation = store.decisionPresentation(.approval(request), target: agent)
        return .init(approval: request, option: option, target: agent, agentName: "Agent",
                     epoch: presentation.epoch, sessionID: presentation.sessionID, attemptID: presentation.attemptID,
                     scopeGeneration: presentation.scopeGeneration, connectionGeneration: presentation.connectionGeneration)
    }

    /// Same-epoch, same-session blip: .connected -> .reconnecting -> .connected before the undo window ends.
    private func blip(_ store: CompanionStore, hosts: [CompanionHost]? = nil) {
        let connected = hosts ?? [host()]
        store.apply(.hosts(connected.map { var host = $0; host.connection = .reconnecting; return host }))
        store.apply(.hosts(connected))
    }

    @Test(arguments: ["resyncThenRefresh", "alreadyRefreshed"])
    func aSwipeCapturedBeforeADisconnectNeverReplaysAfterASameEpochReconnect(recovery: String) async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        let clock = AnnexManualClock()
        let (events, signal) = AsyncStream<CompanionDecisionResponseOutcome>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()
        let queue = queue(store, clock: clock, signal: signal)
        let swipe = captured(store, option: allow)
        queue.schedule(swipe)
        await clock.waitForSleepers()
        blip(store)
        store.apply(.resyncRequired(hostID: target.hostID))
        if recovery == "alreadyRefreshed" { await refresh(store, service: service, approval: approval) }
        #expect(store.host(for: target)?.controlEpoch == swipe.epoch)
        #expect(store.conversation(for: target).sessionID == swipe.sessionID)
        #expect(store.approvalScopeGeneration(for: target) == swipe.scopeGeneration, "A disconnect is not a removal")
        #expect(store.approvalConnectionGeneration(hostID: target.hostID) > swipe.connectionGeneration)
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == .notSent(.reconnecting))
        #expect(!CompanionDecisionResponseOutcome.notSent(.reconnecting).canRetry)
        #expect(queue.pending.isEmpty, "The pre-disconnect answer is dropped, not retained for a retry")
        #expect(clock.sleeperCount == 0)
        #expect(service.responses.isEmpty)
        let notice = store.decisionNotices(for: target).first
        #expect(notice?.action == .approval(approval.id))
        #expect(notice?.cause == .reconnecting)
        #expect(notice?.detail == CompanionDecisionResponseOutcome.NotSentReason.reconnecting.detail)
        if recovery == "resyncThenRefresh" { await refresh(store, service: service, approval: approval) }
        #expect(store.canOperate(target))
        clock.advance(by: .seconds(3))
        await queue.send(swipe.id)
        #expect(service.responses.isEmpty, "Readiness returning cannot revive the dropped answer")
        #expect(await store.respond(swipe.presentation, option: allow) == .notSent(.reconnecting))
        #expect(service.responses.isEmpty, "The stale presentation stays refused")
        let fresh = captured(store, option: deny)
        queue.schedule(fresh)
        await clock.waitForSleepers()
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == .attempted, "A fresh human swipe after the reconnect is delivered")
        #expect(service.responses.map(\.optionID) == [deny.id])
        #expect(store.decisionNotices(for: target).isEmpty)
    }

    @Test func aTimerFiringWhileReconnectingRecordsTheReconnectingNotice() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        let clock = AnnexManualClock()
        let (events, signal) = AsyncStream<CompanionDecisionResponseOutcome>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()
        let queue = queue(store, clock: clock, signal: signal)
        queue.schedule(captured(store, option: allow))
        await clock.waitForSleepers()
        store.apply(.hosts([host(connection: .reconnecting)]))
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == .notSent(.reconnecting))
        #expect(queue.pending.isEmpty && service.responses.isEmpty)
        #expect(store.decisionNotices(for: target).map(\.cause) == [.reconnecting])
        store.apply(.hosts([host()]))
        #expect(store.decisionNotices(for: target).map(\.cause) == [.reconnecting], "Answer again stays visible")
        #expect(service.responses.isEmpty)
    }

    @Test func anotherComputersReconnectDoesNotRetireThisTargetsSwipe() async {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown() }
        var otherHost = host()
        otherHost.id = "other-computer"
        var otherAgent = otherHost.projects[0].agents[0]
        otherAgent.id.hostID = otherHost.id
        otherHost.projects[0].agents = [otherAgent]
        store.apply(.hosts([host(), otherHost]))
        let clock = AnnexManualClock()
        let (events, signal) = AsyncStream<CompanionDecisionResponseOutcome>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()
        let queue = queue(store, clock: clock, signal: signal)
        let swipe = captured(store, option: allow)
        queue.schedule(swipe)
        await clock.waitForSleepers()
        var reconnecting = otherHost
        reconnecting.connection = .reconnecting
        store.apply(.hosts([host(), reconnecting]))
        store.apply(.hosts([host(), otherHost]))
        #expect(store.approvalConnectionGeneration(hostID: target.hostID) == swipe.connectionGeneration)
        #expect(store.approvalConnectionGeneration(hostID: otherHost.id) > 0)
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == .attempted)
        #expect(service.responses.map(\.optionID) == [allow.id])
        #expect(service.responses.first?.target == target)
    }

    @Test(arguments: ["whileReconnecting", "afterReconnect"])
    func anAnswerInFlightAcrossADisconnectStillSettlesUncertain(settle: String) async throws {
        let service = QueuedDecisionService(), store = store(service)
        defer { store.shutdown(); service.finishAllResponses() }
        service.holdEachResponse = true
        var calls = service.heldResponseCalls.stream.makeAsyncIterator()
        let queue = CompanionDecisionQueue { await store.respond($0.presentation, option: $0.option) }
        let swipe = captured(store, option: allow)
        queue.schedule(swipe)
        let sending = Task { await queue.send(swipe.id) }
        let id = try heldCommandID(await calls.next())
        store.apply(.hosts([host(connection: .reconnecting)]))
        if settle == "afterReconnect" { store.apply(.hosts([host()])) }
        #expect(store.approvalScopeGeneration(for: target) == swipe.scopeGeneration)
        service.finishResponse(id, error: CompanionServiceError.uncertain("Connection dropped mid-answer"))
        await sending.value
        var uncertain = approval; uncertain.resolution = .uncertain
        #expect(store.conversation(for: target).items == [.approval(uncertain)])
        #expect(store.conversation(for: target).requiresResync)
        #expect(!store.pendingCommands.contains(target))
        #expect(service.responses.count == 1)
        #expect(queue.pending.isEmpty)
    }

    @Test func timerDoesNotCancelTheTaskThatCommitsTheDecision() async {
        let clock = AnnexManualClock()
        let (events, signal) = AsyncStream<Bool>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()
        let queue = CompanionDecisionQueue(clock: clock.clock) { _ in signal.yield(Task.isCancelled); return .attempted }
        queue.schedule(pending())
        await clock.waitForSleepers()
        clock.advance(by: .seconds(3))
        #expect(await commits.next() == false)
    }
}
