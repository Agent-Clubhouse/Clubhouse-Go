import Foundation
import Observation
import ClubhouseTransport

/// Holds a swiped approval decision for a short undo window before sending it.
/// Taps on Allow or Deny send straight away; only swipes go through here.
@MainActor @Observable final class CompanionDecisionQueue {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    struct Pending: Identifiable, Sendable, Equatable {
        var approval: CompanionApproval
        var option: CompanionApprovalOption
        var target: CompanionTarget
        var agentName: String
        var epoch: String?
        var sessionID: String?
        var attemptID: UUID? = nil
        var scopeGeneration: UInt64 = 0
        var connectionGeneration: UInt64 = 0
        var presentation: CompanionDecisionPresentation {
            .init(target: target, epoch: epoch, sessionID: sessionID, decision: .approval(approval), attemptID: attemptID,
                  scopeGeneration: scopeGeneration, connectionGeneration: connectionGeneration)
        }
        var id: CompanionDecisionPresentation { presentation }
        var allows: Bool { option.kind == .allowOnce }
    }

    private(set) var pending: [Pending] = []
    @ObservationIgnored private let clock: AnnexClock
    @ObservationIgnored private let delay: Duration
    @ObservationIgnored private let commit: @MainActor (Pending) async -> CompanionDecisionResponseOutcome
    @ObservationIgnored private var inFlight: Set<CompanionDecisionPresentation> = []
    @ObservationIgnored private var timers: [CompanionDecisionPresentation: Task<Void, Never>] = [:]

    init(delay: Duration = .seconds(3), clock: AnnexClock = .live, commit: @escaping @MainActor (Pending) async -> CompanionDecisionResponseOutcome) {
        self.clock = clock
        self.delay = delay
        self.commit = commit
    }

    func isPending(_ approvalID: CompanionDecisionPresentation) -> Bool { pending.contains { $0.id == approvalID } }

    func schedule(_ decision: Pending) {
        guard !isPending(decision.id), !inFlight.contains(decision.id) else { return }
        pending.append(decision)
        let delay = delay, clock = clock
        timers[decision.id] = Task { [weak self] in
            do { try await clock.sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.commitPending(decision.id, cancelTimer: false)
        }
    }

    func undo(_ approvalID: CompanionDecisionPresentation) {
        timers.removeValue(forKey: approvalID)?.cancel()
        pending.removeAll { $0.id == approvalID }
    }

    /// Sends now instead of waiting out the undo window.
    func send(_ approvalID: CompanionDecisionPresentation) async {
        await commitPending(approvalID, cancelTimer: true)
    }

    private func commitPending(_ approvalID: CompanionDecisionPresentation, cancelTimer: Bool) async {
        guard !Task.isCancelled, !inFlight.contains(approvalID) else { return }
        let timer = timers.removeValue(forKey: approvalID)
        if cancelTimer { timer?.cancel() }
        guard let index = pending.firstIndex(where: { $0.id == approvalID }) else { return }
        let decision = pending.remove(at: index)
        inFlight.insert(approvalID)
        let outcome = await commit(decision)
        inFlight.remove(approvalID)
        if outcome.canRetry { schedule(decision) }
    }
}
