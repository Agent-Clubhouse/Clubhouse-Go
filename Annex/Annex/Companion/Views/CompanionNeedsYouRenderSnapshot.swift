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
    var openAgent: CompanionOpenAgentAction = CompanionOpenAgentAction { _ in }
    var settings: CompanionAgentSettingsAction? = nil
    var wake: CompanionAgentWakeAction? = nil
    var terminal: CompanionTerminalAction? = nil
    var openReview: CompanionOpenReviewAction? = nil
    var rootContentPreview: CompanionRootContentPreviewAction? = nil
    var voiceReturn: CompanionVoiceReturnAffordance? = nil
}

/// Pointer-identical input box for one Needs you card.
/// Holds every input the card reads so SwiftUI's bitwise identity check skips `body` while frozen without relying on `.equatable()`.
@MainActor final class CompanionNeedsYouCardBox {
    let item: CompanionAttentionItem
    let store: CompanionStore
    let decisions: CompanionDecisionQueue
    let multipleHosts: Bool
    let frozen: CompanionNeedsYouCardFrozenDisplay
    let isFrozen: Bool
    let palette: CompanionPalette
    let dynamicTypeSize: DynamicTypeSize

    init(item: CompanionAttentionItem,
         store: CompanionStore,
         decisions: CompanionDecisionQueue,
         multipleHosts: Bool,
         frozen: CompanionNeedsYouCardFrozenDisplay,
         isFrozen: Bool,
         palette: CompanionPalette,
         dynamicTypeSize: DynamicTypeSize) {
        self.item = item
        self.store = store
        self.decisions = decisions
        self.multipleHosts = multipleHosts
        self.frozen = frozen
        self.isFrozen = isFrozen
        self.palette = palette
        self.dynamicTypeSize = dynamicTypeSize
    }

    nonisolated deinit {
        // Transfer Store and DecisionQueue handles onto MainActor for teardown (#551).
        Task { @MainActor [store, decisions] in
            withExtendedLifetime((store, decisions)) {}
        }
    }
}

/// Pointer-identical render input box for `CompanionNeedsYouContent` and `CompanionNeedsYouFrozenInputs`.
/// While a route is pushed over Needs you, `CompanionNeedsYouRenderSession` returns the exact same reference
/// on every parent pass so `@self` cannot change even if an ancestor rebuilds.
@MainActor final class CompanionNeedsYouRenderBox {
    let store: CompanionStore
    let decisions: CompanionDecisionQueue
    let values: CompanionNeedsYouRenderSnapshot
    let isFrozen: Bool
    let dynamicTypeSize: DynamicTypeSize
    let voiceReturn: CompanionVoiceReturnAffordance?
    let actions: CompanionNeedsYouFrozenActions?
    let cardBoxes: [String: CompanionNeedsYouCardBox]

    init(store: CompanionStore,
         decisions: CompanionDecisionQueue,
         values: CompanionNeedsYouRenderSnapshot,
         isFrozen: Bool,
         dynamicTypeSize: DynamicTypeSize,
         voiceReturn: CompanionVoiceReturnAffordance?,
         actions: CompanionNeedsYouFrozenActions?) {
        self.store = store
        self.decisions = decisions
        self.values = values
        self.isFrozen = isFrozen
        self.dynamicTypeSize = dynamicTypeSize
        self.voiceReturn = voiceReturn
        self.actions = actions
        let multipleHosts = values.hosts.count > 1
        var boxes: [String: CompanionNeedsYouCardBox] = [:]
        boxes.reserveCapacity(values.items.count)
        for item in values.items {
            boxes[item.id] = CompanionNeedsYouCardBox(
                item: item,
                store: store,
                decisions: decisions,
                multipleHosts: multipleHosts,
                frozen: values.cardDisplay[item.id] ?? CompanionNeedsYouCardFrozenDisplay(),
                isFrozen: isFrozen,
                palette: values.palette,
                dynamicTypeSize: dynamicTypeSize
            )
        }
        self.cardBoxes = boxes
    }

    nonisolated deinit {
        // Captured root action wrappers, voice handles, and Store/Queue handles retire inside a real MainActor Task (#551).
        Task { @MainActor [actions, voiceReturn, store, decisions, cardBoxes] in
            withExtendedLifetime((actions, voiceReturn, store, decisions, cardBoxes)) {}
        }
    }

    func matchesLive(store: CompanionStore,
                     decisions: CompanionDecisionQueue,
                     values: CompanionNeedsYouRenderSnapshot,
                     dynamicTypeSize: DynamicTypeSize,
                     voiceReturn: CompanionVoiceReturnAffordance?) -> Bool {
        !isFrozen
            && self.store === store
            && self.decisions === decisions
            && self.values == values
            && self.dynamicTypeSize == dynamicTypeSize
            && self.voiceReturn == voiceReturn
    }
}

/// Keeps the concrete view hierarchy identical before/during/after a push while freezing every
/// closure-bearing root environment key using the single pointer-identical `CompanionNeedsYouRenderBox`.
struct CompanionNeedsYouFrozenInputs: ViewModifier {
    let box: CompanionNeedsYouRenderBox

    func body(content: Content) -> some View {
        let snapshot = box.isFrozen ? box.values : nil
        let actions = box.isFrozen ? box.actions : nil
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
/// Holds a single pointer-identical `CompanionNeedsYouRenderBox` while pushed and clears it on pop/tab exit.
@MainActor final class CompanionNeedsYouRenderSession: ObservableObject {
    private(set) var frozenBox: CompanionNeedsYouRenderBox? = nil
    private var liveBox: CompanionNeedsYouRenderBox? = nil

    var snapshot: CompanionNeedsYouRenderSnapshot? { frozenBox?.values }

    nonisolated deinit {
        // Captured render boxes and action handles must release inside a real MainActor Task (#551).
        Task { @MainActor [frozenBox, liveBox] in
            withExtendedLifetime((frozenBox, liveBox)) {}
        }
    }

    func prepare(visible: Bool, pushed: Bool,
                 store: CompanionStore,
                 decisions: CompanionDecisionQueue,
                 capture: () -> CompanionNeedsYouRenderBox) {
        guard visible && pushed else { frozenBox = nil; return }
        if let existing = frozenBox, existing.store === store, existing.decisions === decisions {
            return
        }
        liveBox = nil
        frozenBox = capture()
    }

    func boxForCurrentPass(store: CompanionStore,
                           decisions: CompanionDecisionQueue,
                           makeValues: () -> CompanionNeedsYouRenderSnapshot,
                           dynamicTypeSize: DynamicTypeSize,
                           voiceReturn: CompanionVoiceReturnAffordance?) -> CompanionNeedsYouRenderBox {
        if let frozenBox, frozenBox.store === store, frozenBox.decisions === decisions {
            return frozenBox
        }
        let values = makeValues()
        if let liveBox,
           liveBox.matchesLive(store: store, decisions: decisions, values: values,
                               dynamicTypeSize: dynamicTypeSize, voiceReturn: voiceReturn) {
            return liveBox
        }
        let next = CompanionNeedsYouRenderBox(
            store: store,
            decisions: decisions,
            values: values,
            isFrozen: false,
            dynamicTypeSize: dynamicTypeSize,
            voiceReturn: voiceReturn,
            actions: nil
        )
        liveBox = next
        return next
    }
}
