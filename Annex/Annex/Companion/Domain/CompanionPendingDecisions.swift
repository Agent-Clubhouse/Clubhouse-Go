import Foundation

/// Requests recovered outside the transcript tail still precede newer requests; submitting stays until settled.
enum CompanionPendingDecision: Equatable, Identifiable, Sendable {
    case approval(CompanionApproval)
    case question(CompanionQuestion)

    var id: String {
        switch self {
        case .approval(let value): "approval:\(value.id)"
        case .question(let value): "question:\(value.id)"
        }
    }
    var summary: String {
        switch self {
        case .approval(let value): value.displayTitle
        case .question(let value): value.prompts.first?.text ?? "The agent has a question"
        }
    }
    var kindLabel: String {
        switch self {
        case .approval(let value): value.displayToolName
        case .question: "Question"
        }
    }
    var isSubmitting: Bool {
        switch self {
        case .approval(let value): value.resolution == .submitting
        case .question(let value): value.resolution == .submitting
        }
    }
    private var requestedAt: Date? {
        switch self {
        case .approval(let value): value.requestedAt
        case .question(let value): value.requestedAt
        }
    }
    static func pending(in items: [CompanionTimelineItem]) -> [Self] {
        let pending: [Self] = items.compactMap { item in
            switch item {
            case .approval(let value) where value.resolution == .pending || value.resolution == .submitting: .approval(value)
            case .question(let value) where value.resolution == .pending || value.resolution == .submitting: .question(value)
            default: nil
            }
        }
        // Undated legacy requests retain transcript order ahead of dated requests; equal dates retain transcript ties.
        return pending.enumerated().sorted {
            let left = $0.element.requestedAt ?? .distantPast
            let right = $1.element.requestedAt ?? .distantPast
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element)
    }
    static func selected(in queue: [Self], id: String?) -> Self? {
        queue.first { $0.id == id } ?? queue.first
    }
}

/// Only preflight failures can be retried. Once the service is invoked its outcome may be ambiguous.
enum CompanionDecisionResponseOutcome: Equatable, Sendable {
    case attempted
    case notSent(NotSentReason)

    enum NotSentReason: Equatable, Sendable {
        case shutDown, requestChanged, alreadyHandled, reconnecting, loadingHistory, needsResync, commandInFlight, unavailable, reviewRequired
        var canRetry: Bool {
            switch self {
            case .loadingHistory, .needsResync, .commandInFlight: true
            default: false
            }
        }
        var detail: String {
            switch self {
            case .loadingHistory: "was blocked while conversation history was loading. Answer again when ready."
            case .needsResync: "was blocked because the conversation needs to refresh. Answer again when ready."
            case .commandInFlight: "was blocked by another command in progress. Answer again when ready."
            case .reviewRequired: "needs the current complete request reviewed before allowing it."
            case .requestChanged: "no longer matches the current pending request. Check the latest conversation."
            case .alreadyHandled: "already has a response or an outcome shown in this conversation."
            case .unavailable: "cannot be sent with the current connection or permissions. Review the current request."
            case .reconnecting: "was blocked while reconnecting. Answer again."
            case .shutDown: "was blocked because this session has closed."
            }
        }
    }
    var canRetry: Bool {
        if case .notSent(let reason) = self { return reason.canRetry }
        return false
    }
}

/// A presented callback cannot answer a same-ID replacement, a new session, or a restarted desktop.
struct CompanionDecisionPresentation: Equatable, Hashable, Sendable {
    let target: CompanionTarget
    let epoch: String?
    let sessionID: String?
    let decision: CompanionPendingDecision
    var attemptID: UUID? = nil
    var scopeGeneration: UInt64 = 0
    /// The host's connection generation when the answer was captured. Losing the connection retires it,
    /// so a swipe from before a disconnect cannot replay after a same-epoch reconnect.
    var connectionGeneration: UInt64 = 0

    // Equality also compares the entire payload. Colliding hashes for same-ID replacement
    // payloads are safe; dictionaries still require full presentation equality.
    func hash(into hasher: inout Hasher) {
        hasher.combine(target); hasher.combine(epoch); hasher.combine(sessionID)
        hasher.combine(decision.id); hasher.combine(attemptID); hasher.combine(scopeGeneration)
        hasher.combine(connectionGeneration)
    }
}

extension CompanionStore {
    func decisionPresentation(_ decision: CompanionPendingDecision, target: CompanionTarget) -> CompanionDecisionPresentation {
        .init(target: target, epoch: host(for: target)?.controlEpoch,
              sessionID: conversationChrome(for: target).sessionID, decision: decision,
              attemptID: approvalAttemptID(decision.id, target: target), scopeGeneration: approvalScopeGeneration(for: target),
              connectionGeneration: approvalConnectionGeneration(hostID: target.hostID))
    }

    func currentDecision(for presentation: CompanionDecisionPresentation) -> CompanionPendingDecision? {
        guard host(for: presentation.target)?.controlEpoch == presentation.epoch,
              conversationChrome(for: presentation.target).sessionID == presentation.sessionID,
              approvalScopeGeneration(for: presentation.target) == presentation.scopeGeneration else { return nil }
        return CompanionPendingDecision.pending(in: conversationChrome(for: presentation.target).decisionItems)
            .first { $0 == presentation.decision }
    }

    @discardableResult
    func respond(_ presentation: CompanionDecisionPresentation, option: CompanionApprovalOption) async -> CompanionDecisionResponseOutcome {
        guard case .approval(let approval) = presentation.decision else { return .notSent(.requestChanged) }
        guard host(for: presentation.target)?.controlEpoch == presentation.epoch,
              conversationChrome(for: presentation.target).sessionID == presentation.sessionID else {
            return approvalResponseNotSent(.requestChanged, approval: approval, option: option, target: presentation.target)
        }
        guard currentDecision(for: presentation) == presentation.decision else {
            if approvalAlreadyHandled(approval, target: presentation.target) { return .notSent(.alreadyHandled) }
            return approvalResponseNotSent(.requestChanged, approval: approval, option: option, target: presentation.target)
        }
        // Any service invocation retires all earlier intentions for this request, including
        // a direct answer whose refusal restored the original pending payload.
        guard presentation.attemptID == approvalAttemptID(presentation.decision.id, target: presentation.target) else {
            return .notSent(.alreadyHandled)
        }
        // After the reconnecting check: an answer captured before a lost connection needs a fresh human answer.
        if let refused = approvalConnectionRefusal(presentation, approval: approval, option: option) { return refused }
        return await respond(approval, option: option, target: presentation.target)
    }

    func approvalAlreadyHandled(_ approval: CompanionApproval, target: CompanionTarget) -> Bool {
        guard approval.eventReference.map({ $0.sessionID == conversationChrome(for: target).sessionID }) ?? true,
              let item = conversationChrome(for: target).decisionItems.first(where: { $0.id == "approval:\(approval.id)" }),
              case .approval(let current) = item,
              [.submitting, .allowed, .denied, .uncertain].contains(current.resolution) else { return false }
        var original = approval
        original.resolution = current.resolution
        return original == current
    }

    func answer(_ presentation: CompanionDecisionPresentation, answers: [String: CompanionAnswer]) async {
        guard case .question(let question) = currentDecision(for: presentation) else { return }
        await answer(question, answers: answers, target: presentation.target)
    }
}
