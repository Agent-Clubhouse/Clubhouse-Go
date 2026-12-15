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
    let helperLabels: [String: CompanionHelperRouting.Labels]
    let decisionNotices: [CompanionDecisionNotice]
    let pendingQueue: [CompanionDecisionQueue.Pending]
    let cardDisplay: [String: CompanionNeedsYouCardFrozenDisplay]
    let connectionSummary: String?
    let palette: CompanionPalette
}

/// Captured environment callbacks held only while a route is pushed over Needs you.
/// Replaces incoming `CompanionRootView.rootActions` closure churn with the same captured values.
struct CompanionNeedsYouFrozenActions {
    var openAgent: @MainActor (CompanionTarget) -> Void = { _ in }
    var settings: CompanionAgentSettingsAction? = nil
    var wake: CompanionAgentWakeAction? = nil
    var terminal: CompanionTerminalAction? = nil
    var openReview: (@MainActor (CompanionReviewLaunch) -> Void)? = nil
    var rootContentPreview: CompanionRootContentPreviewAction? = nil
    var voiceReturn: CompanionVoiceReturnAffordance? = nil
}

/// Keeps the concrete view hierarchy identical before/during/after a push while freezing every
/// closure-bearing root environment key above `CompanionNeedsYouContent`'s `.equatable()` boundary.
struct CompanionNeedsYouFrozenInputs: ViewModifier {
    let snapshot: CompanionNeedsYouRenderSnapshot?
    let actions: CompanionNeedsYouFrozenActions?

    func body(content: Content) -> some View {
        content
            .transformEnvironment(\.companionHelperLabels) { value in if let snapshot { value = snapshot.helperLabels } }
            .transformEnvironment(\.companionPalette) { value in if let snapshot { value = snapshot.palette } }
            .transformEnvironment(\.companionOpenAgent) { value in if let actions, snapshot != nil { value = actions.openAgent } }
            .transformEnvironment(\.companionAgentSettings) { value in if snapshot != nil { value = actions?.settings } }
            .transformEnvironment(\.companionAgentWake) { value in if snapshot != nil { value = actions?.wake } }
            .transformEnvironment(\.companionTerminal) { value in if snapshot != nil { value = actions?.terminal } }
            .transformEnvironment(\.companionOpenReview) { value in if snapshot != nil { value = actions?.openReview } }
            .transformEnvironment(\.companionRootContentPreview) { value in if snapshot != nil { value = actions?.rootContentPreview } }
            .transformEnvironment(\.companionVoiceReturn) { value in if snapshot != nil { value = actions?.voiceReturn } }
    }
}

/// Non-observable storage created lazily once per `CompanionNeedsYouView` lifetime.
/// Captures display values and environment handles synchronously on push and clears them on pop/tab exit.
@MainActor final class CompanionNeedsYouRenderSession: ObservableObject {
    private(set) var snapshot: CompanionNeedsYouRenderSnapshot? = nil
    private(set) var actions: CompanionNeedsYouFrozenActions? = nil

    nonisolated deinit {
        // Captured root closures and voice handles must release inside a real MainActor Task (#551).
        Task { @MainActor [actions, snapshot] in
            withExtendedLifetime((actions, snapshot)) {}
        }
    }

    func prepare(visible: Bool, pushed: Bool,
                 capture: () -> (CompanionNeedsYouRenderSnapshot, CompanionNeedsYouFrozenActions)) {
        guard visible && pushed else { snapshot = nil; actions = nil; return }
        guard snapshot == nil else { return }
        let (capturedSnapshot, capturedActions) = capture()
        actions = capturedActions
        snapshot = capturedSnapshot
    }
}
