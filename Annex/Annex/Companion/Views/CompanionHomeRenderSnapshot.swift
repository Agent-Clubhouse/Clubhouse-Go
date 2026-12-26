import Combine
import SwiftUI

/// Display values only, captured once when pushing from Home. Never used to authorize an action.
/// Unlike a Store clone this has no observation, service, callbacks, tasks or persistence.
struct CompanionHomeRenderSnapshot {
    let hosts: [CompanionHost]
    let palette: CompanionPalette
    let helperLabels: [String: CompanionHelperRouting.Labels]
    let catalog: CompanionProjectCatalog
    let layout: CompanionHomeLayout
    let attention: [CompanionAttentionItem]
    let rowContext: CompanionAgentRowContext
    let finished: [CompanionProjectTarget: [CompanionFinishedRun]]
    let finishedError: String?
    let states: [CompanionProjectTarget: CompanionProjectMenuDisplay]
    let linkedStates: [String: CompanionProjectMenuDisplay]
    let projectActivity: [CompanionProjectTarget: Date]
    let dispatcherActivity: [CompanionTarget: CompanionCapturedActivity]
    let agents: Set<CompanionTarget>
    let settings: Set<CompanionTarget>
    let wake: [CompanionTarget: [CompanionWakeChoice]]
    let terminal: [CompanionTerminalScope: CompanionTerminalAvailability]
    let wakeProjects: Set<CompanionProjectTarget>
}

/// Optional wrapper distinguishes a captured missing value from nil (the ordinary live path).
struct CompanionCapturedActivity: Equatable { let date: Date? }

/// Optional display input for the existing menu bodies. Nil keeps every non-Home caller live.
struct CompanionProjectMenuDisplay: Equatable {
    let state: CompanionProjectState?
    var canChange = false
    var connectionHint: String? = nil
}

/// Owner-computed presentation values for the lazy List, in both live and frozen Home.
/// No Store, action closures, views or per-agent permission projection crosses this boundary.
struct CompanionHomeContentValues: Equatable {
    let hosts: [CompanionHost]
    let catalog: CompanionProjectCatalog
    let attention: [CompanionAttentionItem]
    let finished: [CompanionProjectTarget: [CompanionFinishedRun]]
    let finishedError: String?
    let states: [CompanionProjectTarget: CompanionProjectMenuDisplay]
    let linkedStates: [String: CompanionProjectMenuDisplay]
    let projectActivity: [CompanionProjectTarget: Date]

    init(snapshot: CompanionHomeRenderSnapshot) {
        self.init(hosts: snapshot.hosts, catalog: snapshot.catalog, attention: snapshot.attention,
                  finished: snapshot.finished, finishedError: snapshot.finishedError, states: snapshot.states,
                  linkedStates: snapshot.linkedStates, projectActivity: snapshot.projectActivity)
    }

    init(hosts: [CompanionHost], catalog: CompanionProjectCatalog, attention: [CompanionAttentionItem],
         finished: [CompanionProjectTarget: [CompanionFinishedRun]], finishedError: String?,
         states: [CompanionProjectTarget: CompanionProjectMenuDisplay], linkedStates: [String: CompanionProjectMenuDisplay],
         projectActivity: [CompanionProjectTarget: Date]) {
        self.hosts = hosts; self.catalog = catalog; self.attention = attention
        self.finished = finished; self.finishedError = finishedError; self.states = states
        self.linkedStates = linkedStates; self.projectActivity = projectActivity
    }
}

/// Existing execution handles, held only for the pushed route. Kept separate from display values.
/// No new task or owner; cleared on pop/tab exit. Predicates read the real Store when activated.
struct CompanionHomeFrozenActions {
    let settings: CompanionAgentSettingsAction?
    let wake: CompanionAgentWakeAction?
    let terminal: CompanionTerminalAction?
    var openAgent: CompanionOpenAgentAction = CompanionOpenAgentAction { _ in }
    var openReview: CompanionOpenReviewAction? = nil
}

extension CompanionHomeFrozenActions {
    /// Build stable display closures once. Their execution delegates still resolve through live Store/Root State.
    func capturingDisplay(_ snapshot: CompanionHomeRenderSnapshot, store: CompanionStore) -> Self {
        .init(settings: frozenSettings(snapshot, store: store), wake: frozenWake(snapshot), terminal: frozenTerminal(snapshot),
              openAgent: openAgent, openReview: openReview)
    }

    private func frozenSettings(_ snapshot: CompanionHomeRenderSnapshot, store: CompanionStore) -> CompanionAgentSettingsAction? {
        settings.map { actions in
            .init(canOpen: { snapshot.settings.contains($0) }, open: { target in
                if actions.canOpen(target) {
                    #if DEBUG
                    CompanionHomeBuildProbe.record?(.activation)
                    #endif
                    actions.open(target)
                }
            }, openDetails: actions.openDetails.map { open in { target in
                if store.agent(for: target) != nil { open(target) }
            } })
        }
    }

    private func frozenWake(_ snapshot: CompanionHomeRenderSnapshot) -> CompanionAgentWakeAction? {
        wake.map { actions in
            .init(choices: { snapshot.wake[$0] ?? [] }, wake: { target, choice in
                if actions.choices(target).contains(choice) {
                    #if DEBUG
                    CompanionHomeBuildProbe.record?(.activation)
                    #endif
                    actions.wake(target, choice)
                }
            })
        }
    }

    private func frozenTerminal(_ snapshot: CompanionHomeRenderSnapshot) -> CompanionTerminalAction? {
        terminal.map { actions in
            .init(availability: { snapshot.terminal[$0] ?? .hidden }, open: { target in
                if actions.availability(target).isAvailable {
                    #if DEBUG
                    CompanionHomeBuildProbe.record?(.activation)
                    #endif
                    actions.open(target)
                }
            })
        }
    }

}

/// Action callbacks owned by `CompanionHomeView`, held inside `CompanionHomeRenderBox`
/// so `CompanionHomeContent` never stores `CompanionHomeView` or any `DynamicProperty`.
struct CompanionHomeContentActions {
    let desktopSelection: Binding<CompanionDesktopSelection>
    let onPair: () -> Void
    let onNewAgent: (CompanionProjectTarget, String?) -> Void
    let onInteraction: () -> Void
    let onToggleOfflineHost: (String) -> Void
    let onDismissFinished: (CompanionFinishedRun) -> Void
    let onClearFinished: ([CompanionProjectTarget]) -> Void
    let onArrangeProjects: () -> Void
    let onShowProjectInfo: (CompanionProjectTarget) -> Void
    let onProjectAction: (CompanionProjectMachineAction, CompanionProjectEntry) -> Void
    let onScrollPhaseChange: (ScrollPhase) -> Void
    #if DEBUG
    var hostedProjectMenu: ((CompanionLinkedProjectStateMenuItems) -> Void)? = nil
    #endif
}

/// Pointer-identical render input box for `CompanionHomeContent` and `CompanionHomeFrozenInputs`.
/// While a route is pushed over Home, `CompanionHomeRenderSession` returns the exact same reference
/// on every parent pass so `@self` cannot change even if an ancestor rebuilds.
@MainActor final class CompanionHomeRenderBox {
    let store: CompanionStore
    let preferences: CompanionPreferences
    let isPreview: Bool
    let isFrozen: Bool
    let snapshot: CompanionHomeRenderSnapshot?
    let values: CompanionHomeContentValues
    let layout: CompanionHomeLayout
    let layoutHold: CompanionListHold
    let desktopSelectionValue: CompanionDesktopSelection
    let rowContext: CompanionAgentRowContext
    let palette: CompanionPalette
    let dynamicTypeSize: DynamicTypeSize
    let reduceMotion: Bool
    let projectSort: CompanionProjectSort
    let idleExpanded: Bool
    let expandedOfflineHosts: Set<String>
    let observedConnectedAt: [String: Date]
    let finishedActionError: String?
    let frozenActions: CompanionHomeFrozenActions?
    let liveTerminal: CompanionTerminalAction?
    let contentActions: CompanionHomeContentActions

    var renderHosts: [CompanionHost] { snapshot?.hosts ?? values.hosts }

    init(store: CompanionStore,
         preferences: CompanionPreferences,
         isPreview: Bool,
         isFrozen: Bool,
         snapshot: CompanionHomeRenderSnapshot?,
         values: CompanionHomeContentValues,
         layout: CompanionHomeLayout,
         layoutHold: CompanionListHold,
         desktopSelectionValue: CompanionDesktopSelection,
         rowContext: CompanionAgentRowContext,
         palette: CompanionPalette,
         dynamicTypeSize: DynamicTypeSize,
         reduceMotion: Bool,
         projectSort: CompanionProjectSort,
         idleExpanded: Bool,
         expandedOfflineHosts: Set<String>,
         observedConnectedAt: [String: Date],
         finishedActionError: String?,
         frozenActions: CompanionHomeFrozenActions?,
         liveTerminal: CompanionTerminalAction?,
         contentActions: CompanionHomeContentActions) {
        self.store = store
        self.preferences = preferences
        self.isPreview = isPreview
        self.isFrozen = isFrozen
        self.snapshot = snapshot
        self.values = values
        self.layout = layout
        self.layoutHold = layoutHold
        self.desktopSelectionValue = desktopSelectionValue
        self.rowContext = rowContext
        self.palette = palette
        self.dynamicTypeSize = dynamicTypeSize
        self.reduceMotion = reduceMotion
        self.projectSort = projectSort
        self.idleExpanded = idleExpanded
        self.expandedOfflineHosts = expandedOfflineHosts
        self.observedConnectedAt = observedConnectedAt
        self.finishedActionError = finishedActionError
        self.frozenActions = frozenActions
        self.liveTerminal = liveTerminal
        self.contentActions = contentActions
    }

    nonisolated deinit {
        // Captured bindings, closures, action handles, Store and Preferences retire inside a real MainActor Task (#551).
        Task { @MainActor [store, preferences, frozenActions, liveTerminal, contentActions] in
            withExtendedLifetime((store, preferences, frozenActions, liveTerminal, contentActions)) {}
        }
    }
}

/// Keeps the concrete view hierarchy identical before/during/after a push while freezing every
/// closure-bearing root environment key using the single pointer-identical `CompanionHomeRenderBox`.
struct CompanionHomeFrozenInputs: ViewModifier {
    let box: CompanionHomeRenderBox

    func body(content: Content) -> some View {
        let snapshot = box.isFrozen ? box.snapshot : nil
        let actions = box.isFrozen ? box.frozenActions : nil
        #if DEBUG
        let _ = snapshot.map { _ in CompanionHomeBuildProbe.frozenActions?(actions?.settings, actions?.wake, actions?.terminal) }
        let _ = {
            if let snapshot, let actions { CompanionHomeBuildProbe.frozenRowInputs?(snapshot, actions) }
        }()
        #endif
        return content
            .environment(\.companionAgentRowContext, box.rowContext)
            .transformEnvironment(\.companionHelperLabels) { value in if let snapshot { value = snapshot.helperLabels } }
            .transformEnvironment(\.companionPalette) { value in if let snapshot { value = snapshot.palette } }
            .transformEnvironment(\.companionAgentSettings) { value in if snapshot != nil { value = actions?.settings } }
            .transformEnvironment(\.companionAgentWake) { value in if snapshot != nil { value = actions?.wake } }
            .transformEnvironment(\.companionTerminal) { value in if snapshot != nil { value = actions?.terminal } }
            .transformEnvironment(\.companionOpenAgent) { value in if let actions, snapshot != nil { value = actions.openAgent } }
            .transformEnvironment(\.companionOpenReview) { value in if snapshot != nil { value = actions?.openReview } }
    }
}

/// The modifier's concrete hierarchy is identical before/during/after a push: the List never changes branches.
/// Transforming an environment key replaces incoming Root closure churn with the SAME captured action values.
struct CompanionHomeRowInputs: ViewModifier {
    let store: CompanionStore
    let snapshot: CompanionHomeRenderSnapshot?
    let impliedHostID: String?
    var actions: CompanionHomeFrozenActions? = nil

    func body(content: Content) -> some View {
        #if DEBUG
        let _ = snapshot.map { _ in CompanionHomeBuildProbe.frozenActions?(actions?.settings, actions?.wake, actions?.terminal) }
        let _ = {
            if let snapshot, let actions { CompanionHomeBuildProbe.frozenRowInputs?(snapshot, actions) }
        }()
        #endif
        return content
            .environment(\.companionAgentRowContext, context)
            .transformEnvironment(\.companionHelperLabels) { value in if let snapshot { value = snapshot.helperLabels } }
            .transformEnvironment(\.companionPalette) { value in if let snapshot { value = snapshot.palette } }
            .transformEnvironment(\.companionAgentSettings) { value in if snapshot != nil { value = actions?.settings } }
            .transformEnvironment(\.companionAgentWake) { value in if snapshot != nil { value = actions?.wake } }
            .transformEnvironment(\.companionTerminal) { value in if snapshot != nil { value = actions?.terminal } }
            .transformEnvironment(\.companionOpenAgent) { value in if let actions, snapshot != nil { value = actions.openAgent } }
            .transformEnvironment(\.companionOpenReview) { value in if snapshot != nil { value = actions?.openReview } }
    }

    private var context: CompanionAgentRowContext {
        if let snapshot {
            var value = snapshot.rowContext
            value.impliedHostID = impliedHostID
            return value
        }
        return .init(hostNames: Dictionary(store.hosts.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }),
            impliedHostID: impliedHostID, projectAccessDefaults: store.projectAccessDefaults, agentAccessDefaults: store.agentAccessDefaults)
    }
}

/// SwiftUI creates this storage lazily once. Mutating this non-published box during the owner's
/// construction cannot schedule another body pass. Holds a single pointer-identical
/// `CompanionHomeRenderBox` while pushed and clears it on pop/tab exit. Captured execution handles
/// can retain Root's UI State, so a real MainActor task owns their final release.
@MainActor final class CompanionHomeRenderSession: ObservableObject {
    private(set) var frozenBox: CompanionHomeRenderBox? = nil

    var snapshot: CompanionHomeRenderSnapshot? { frozenBox?.snapshot }
    var actions: CompanionHomeFrozenActions? { frozenBox?.frozenActions }

    nonisolated deinit {
        // Root/UI State captured by the frozen render box must be released inside a real Swift
        // task. The isolated-deinit runtime itself aborts during SwiftUI teardown (#551).
        Task { @MainActor [frozenBox] in
            withExtendedLifetime(frozenBox) {}
        }
    }

    func prepare(visible: Bool, pushed: Bool,
                 store: CompanionStore,
                 preferences: CompanionPreferences,
                 capture: () -> CompanionHomeRenderBox) {
        guard visible && pushed else { frozenBox = nil; return }
        if let existing = frozenBox, existing.store === store, existing.preferences === preferences {
            return
        }
        // Clear the previous scope's snapshot before evaluating `capture()` so live owner
        // readers (`renderHosts`, `layout`, `makeContentValues`) cannot fall back to stale A data.
        frozenBox = nil
        frozenBox = capture()
    }

    func boxForCurrentPass(store: CompanionStore,
                           preferences: CompanionPreferences,
                           makeLive: () -> CompanionHomeRenderBox) -> CompanionHomeRenderBox {
        if let frozenBox, frozenBox.store === store, frozenBox.preferences === preferences {
            return frozenBox
        }
        return makeLive()
    }
}
