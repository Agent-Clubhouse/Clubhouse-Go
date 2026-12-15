import Combine
import SwiftUI

/// Captured display state for one Needs you card while a route is pushed over the Needs you tab.
/// Display values only; never authorizes an action.
struct CompanionNeedsYouCardFrozenDisplay: Equatable, Sendable {
    var isPendingInQueue: Bool = false
    var canRespond: Bool = false
    var canApprove: Bool = false
    var fullReviewReason: String? = nil
    var allowSwipe: CompanionApprovalOption? = nil
    var denySwipe: CompanionApprovalOption? = nil
}

/// Display values only, captured once when pushing from Needs you. Never used to authorize an action.
/// Unlike a Store clone this has no observation, service, callbacks, tasks or persistence.
struct CompanionNeedsYouRenderSnapshot: Equatable, Sendable {
    let items: [CompanionAttentionItem]
    let projects: [CompanionAttentionProject]
    let hosts: [CompanionHost]
    let decisionNotices: [CompanionDecisionNotice]
    let pendingQueue: [CompanionDecisionQueue.Pending]
    let cardDisplay: [String: CompanionNeedsYouCardFrozenDisplay]
    let connectionSummary: String?
    let palette: CompanionPalette
}

/// Non-observable storage created lazily once per `CompanionNeedsYouView` lifetime.
/// Captures display values synchronously on push and clears them synchronously on pop/tab exit.
@MainActor final class CompanionNeedsYouRenderSession: ObservableObject {
    private(set) var snapshot: CompanionNeedsYouRenderSnapshot? = nil

    // Stores only an optional Sendable value struct (no closures, tasks, or UI owners); reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}

    func prepare(visible: Bool, pushed: Bool, capture: () -> CompanionNeedsYouRenderSnapshot) {
        guard visible && pushed else { snapshot = nil; return }
        guard snapshot == nil else { return }
        snapshot = capture()
    }
}
