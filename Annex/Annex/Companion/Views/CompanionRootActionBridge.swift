import SwiftUI

/// Reflexive identity for closure-bearing environment action wrappers (Refs #1248, #1261).
/// - `.instance(UUID)` preserves equality when the exact same frozen wrapper is re-emitted while comparing
///   unequal across distinct ad-hoc constructions (so explicit test overrides still invalidate).
/// - `.bridged(UUID)` carries a never-reused scope token so wrappers stay equal across live handler replacement
///   within the same scope while never colliding across retired scopes or reused memory addresses.
enum CompanionActionIdentity: Equatable, Sendable {
    case instance(UUID)
    case bridged(UUID)
}

/// Non-retaining scope witness for bridged root actions.
/// Holds weak references to `store` and `preferences` (or an explicit `UUID` in unit tests)
/// so address reuse after deallocation can never match a retired scope.
struct CompanionActionRootScope {
    weak var store: AnyObject?
    weak var preferences: AnyObject?
    let explicitScopeID: UUID?

    func matches(store: AnyObject?, preferences: AnyObject?, explicitScopeID: UUID?) -> Bool {
        if let explicitScopeID {
            return self.explicitScopeID == explicitScopeID
                && self.store === store
                && self.preferences === preferences
        }
        guard self.explicitScopeID == nil,
              let currentStore = self.store,
              let currentPreferences = self.preferences else {
            return false
        }
        return currentStore === store && currentPreferences === preferences
    }
}

/// Non-retaining scope witness for a minimized voice-call return affordance.
/// Binds the voice controller instance together with its per-call and per-presentation UUIDs so a
/// retained affordance from call A can never reopen call B on the same controller.
struct CompanionVoiceReturnScope {
    weak var voice: AnyObject?
    let callID: UUID
    let presentationID: UUID

    func matches(voice: AnyObject, callID: UUID, presentationID: UUID) -> Bool {
        guard let currentVoice = self.voice else { return false }
        return currentVoice === voice
            && self.callID == callID
            && self.presentationID == presentationID
    }
}

/// Shared scope and per-capability token state for `CompanionRootActionBridge` and `CompanionDispatcherHostedState`.
struct CompanionActionScopeState {
    var rootScope: CompanionActionRootScope? = nil
    var rootToken = UUID()
    var settingsToken: UUID? = nil
    var wakeToken: UUID? = nil
    var terminalToken: UUID? = nil
    var rootContentPreviewToken: UUID? = nil
    var voiceScope: CompanionVoiceReturnScope? = nil
    var voiceToken: UUID? = nil

    @discardableResult
    mutating func updateRootScope(store: AnyObject?, preferences: AnyObject?, scopeID: UUID?) -> Bool {
        let changed: Bool
        if store != nil || preferences != nil || scopeID != nil {
            changed = rootScope?.matches(store: store, preferences: preferences, explicitScopeID: scopeID) != true
            if changed { rootScope = CompanionActionRootScope(store: store, preferences: preferences, explicitScopeID: scopeID) }
        } else {
            changed = rootScope != nil
            if changed { rootScope = nil }
        }
        if changed {
            rootToken = UUID()
            settingsToken = nil; wakeToken = nil; terminalToken = nil; rootContentPreviewToken = nil
            voiceScope = nil; voiceToken = nil
        }
        return changed
    }

    mutating func syncToken(_ keyPath: WritableKeyPath<Self, UUID?>, active: Bool) {
        if active {
            if self[keyPath: keyPath] == nil { self[keyPath: keyPath] = UUID() }
        } else {
            self[keyPath: keyPath] = nil
        }
    }

    @discardableResult
    mutating func syncVoice(from source: CompanionVoiceReturnAffordance?) -> UUID? {
        guard let source else { voiceScope = nil; voiceToken = nil; return nil }
        if voiceScope?.matches(voice: source.voice, callID: source.callID, presentationID: source.presentationID) != true {
            voiceScope = CompanionVoiceReturnScope(voice: source.voice, callID: source.callID, presentationID: source.presentationID)
            voiceToken = UUID()
        } else if voiceToken == nil {
            voiceToken = UUID()
        }
        return voiceToken
    }

    mutating func reset() {
        rootScope = nil; rootToken = UUID()
        settingsToken = nil; wakeToken = nil; terminalToken = nil; rootContentPreviewToken = nil
        voiceScope = nil; voiceToken = nil
    }
}

@MainActor protocol CompanionScopedActionOwner: AnyObject {
    var actionScope: CompanionActionScopeState { get }
    var bridgedActions: CompanionDispatcherHostedActions { get }
}

@MainActor extension CompanionScopedActionOwner {
    private func isCurrent(root: UUID, token: UUID? = nil, keyPath: KeyPath<CompanionActionScopeState, UUID?>? = nil) -> Bool {
        guard actionScope.rootToken == root else { return false }
        if let keyPath { return actionScope[keyPath: keyPath] == token }
        return true
    }

    func makeOpenAgentAction() -> CompanionOpenAgentAction {
        let root = actionScope.rootToken
        return CompanionOpenAgentAction(identity: root) { [weak self] target in
            guard let self, self.isCurrent(root: root) else { return }
            self.bridgedActions.openAgent(target)
        }
    }

    func makeOpenReviewAction() -> CompanionOpenReviewAction {
        let root = actionScope.rootToken
        return CompanionOpenReviewAction(identity: root) { [weak self] launch in
            guard let self, self.isCurrent(root: root) else { return }
            self.bridgedActions.openReview(launch)
        }
    }

    func makeSettingsAction(token: UUID, keyPath: KeyPath<CompanionActionScopeState, UUID?>? = nil) -> CompanionAgentSettingsAction {
        let root = actionScope.rootToken
        return CompanionAgentSettingsAction(
            identity: token,
            canOpen: { [weak self] target in
                guard let self, self.isCurrent(root: root, token: token, keyPath: keyPath) else { return false }
                return self.bridgedActions.settings?.canOpen(target) ?? false
            },
            open: { [weak self] target in
                guard let self, self.isCurrent(root: root, token: token, keyPath: keyPath) else { return }
                self.bridgedActions.settings?.open(target)
            },
            openDetails: { [weak self] target in
                guard let self, self.isCurrent(root: root, token: token, keyPath: keyPath) else { return }
                self.bridgedActions.settings?.openDetails?(target)
            }
        )
    }

    func makeWakeAction(token: UUID, keyPath: KeyPath<CompanionActionScopeState, UUID?>? = nil) -> CompanionAgentWakeAction {
        let root = actionScope.rootToken
        return CompanionAgentWakeAction(
            identity: token,
            choices: { [weak self] target in
                guard let self, self.isCurrent(root: root, token: token, keyPath: keyPath) else { return [] }
                return self.bridgedActions.wake?.choices(target) ?? []
            },
            wake: { [weak self] target, choice in
                guard let self, self.isCurrent(root: root, token: token, keyPath: keyPath) else { return }
                self.bridgedActions.wake?.wake(target, choice)
            }
        )
    }

    func makeTerminalAction(token: UUID, keyPath: KeyPath<CompanionActionScopeState, UUID?>? = nil) -> CompanionTerminalAction {
        let root = actionScope.rootToken
        return CompanionTerminalAction(
            identity: token,
            availability: { [weak self] scope in
                guard let self, self.isCurrent(root: root, token: token, keyPath: keyPath) else { return .hidden }
                return self.bridgedActions.terminal?.availability(scope) ?? .hidden
            },
            open: { [weak self] scope in
                guard let self, self.isCurrent(root: root, token: token, keyPath: keyPath) else { return }
                self.bridgedActions.terminal?.open(scope)
            }
        )
    }

    func makeRootContentPreviewAction() -> CompanionRootContentPreviewAction? {
        guard let token = actionScope.rootContentPreviewToken else { return nil }
        let root = actionScope.rootToken
        return CompanionRootContentPreviewAction(
            identity: token,
            open: { [weak self] request in
                guard let self, self.isCurrent(root: root, token: token, keyPath: \.rootContentPreviewToken) else { return }
                self.bridgedActions.rootContentPreview?.open(request)
            },
            dismissForTarget: { [weak self] target in
                guard let self, self.isCurrent(root: root, token: token, keyPath: \.rootContentPreviewToken) else { return }
                self.bridgedActions.rootContentPreview?.dismissForTarget(target)
            }
        )
    }

    func makeVoiceReturnAffordance(for source: CompanionVoiceReturnAffordance, show: @escaping @MainActor (Self) -> Void) -> CompanionVoiceReturnAffordance? {
        guard let voiceToken = actionScope.voiceToken else { return nil }
        let root = actionScope.rootToken
        let callID = source.callID, presentationID = source.presentationID
        return CompanionVoiceReturnAffordance(
            voice: source.voice, name: source.name, callID: callID, presentationID: presentationID, identity: voiceToken
        ) { [weak self] in
            guard let self,
                  self.actionScope.rootToken == root,
                  self.actionScope.voiceToken == voiceToken,
                  let current = self.actionScope.voiceScope,
                  current.callID == callID,
                  current.presentationID == presentationID else { return }
            show(self)
        }
    }
}

/// Stable-identity reference holder for `CompanionRootView`'s closure-bearing environment actions (Refs #1248, #1261).
/// Action structs injected into SwiftUI's environment carry a never-reused scope `UUID` and capture `[weak self]`,
/// so ancestor body rebuilds within the same scope do not trigger SwiftUI environment diffs across mounted rows,
/// live handlers replace synchronously with zero retain cycles, and any scope change or unmount permanently retires
/// earlier wrappers so retained actions become no-ops and can never retarget another store, root, or voice call.
@MainActor final class CompanionRootActionBridge: CompanionScopedActionOwner {
    var bridgedActions = CompanionDispatcherHostedActions()
    private var voiceReturnShow: () -> Void = {}
    var actionScope = CompanionActionScopeState()

    nonisolated deinit {
        // Retire SwiftUI `@State` binding/closure holders on MainActor (#218, #551).
        Task { @MainActor [bridgedActions, voiceReturnShow] in
            withExtendedLifetime((bridgedActions, voiceReturnShow)) {}
        }
    }

    func update(
        store: AnyObject? = nil,
        preferences: AnyObject? = nil,
        scopeID: UUID? = nil,
        openAgent: @escaping @MainActor (CompanionTarget) -> Void,
        settingsCanOpen: @escaping @MainActor (CompanionTarget) -> Bool,
        settingsOpen: @escaping @MainActor (CompanionTarget) -> Void,
        settingsOpenDetails: @escaping @MainActor (CompanionTarget) -> Void,
        wakeChoices: @escaping @MainActor (CompanionTarget) -> [CompanionWakeChoice],
        wake: @escaping @MainActor (CompanionTarget, CompanionWakeChoice) -> Void,
        openReview: @escaping @MainActor (CompanionReviewLaunch) -> Void,
        terminalAvailability: @escaping @MainActor (CompanionTerminalScope) -> CompanionTerminalAvailability,
        terminalOpen: @escaping @MainActor (CompanionTerminalScope) -> Void,
        rootContentPreviewOpen: @escaping @MainActor (CompanionRootContentPreviewRequest) -> Void,
        rootContentPreviewDismiss: @escaping @MainActor (CompanionTarget) -> Void
    ) {
        actionScope.updateRootScope(store: store, preferences: preferences, scopeID: scopeID)
        actionScope.syncToken(\.rootContentPreviewToken, active: true)
        if actionScope.voiceToken == nil { voiceReturnShow = {} }
        bridgedActions = CompanionDispatcherHostedActions(
            openAgent: openAgent,
            settings: CompanionAgentSettingsAction(canOpen: settingsCanOpen, open: settingsOpen, openDetails: settingsOpenDetails),
            wake: CompanionAgentWakeAction(choices: wakeChoices, wake: wake),
            openReview: openReview,
            terminal: CompanionTerminalAction(availability: terminalAvailability, open: terminalOpen),
            rootContentPreview: CompanionRootContentPreviewAction(open: rootContentPreviewOpen, dismissForTarget: rootContentPreviewDismiss)
        )
    }

    func clear() {
        bridgedActions = CompanionDispatcherHostedActions()
        voiceReturnShow = {}
        actionScope.reset()
    }

    var openAgentAction: CompanionOpenAgentAction { makeOpenAgentAction() }
    var settingsAction: CompanionAgentSettingsAction { makeSettingsAction(token: actionScope.rootToken) }
    var wakeAction: CompanionAgentWakeAction { makeWakeAction(token: actionScope.rootToken) }
    var openReviewAction: CompanionOpenReviewAction { makeOpenReviewAction() }
    var terminalAction: CompanionTerminalAction { makeTerminalAction(token: actionScope.rootToken) }
    var rootContentPreviewAction: CompanionRootContentPreviewAction? { makeRootContentPreviewAction() }

    func voiceReturnAffordance(from source: CompanionVoiceReturnAffordance?) -> CompanionVoiceReturnAffordance? {
        guard let source else {
            voiceReturnShow = {}
            actionScope.syncVoice(from: nil)
            return nil
        }
        actionScope.syncVoice(from: source)
        voiceReturnShow = source.show
        return makeVoiceReturnAffordance(for: source) { $0.voiceReturnShow() }
    }
}

/// Zero-layout representable that retires `CompanionRootActionBridge` when its owning view dismantles.
/// `dismantleUIView` fires only on true view teardown (never on tab switches or sheet/cover presentation).
struct CompanionRootActionBridgeDismantleAnchor: UIViewRepresentable {
    let bridge: CompanionRootActionBridge

    @MainActor final class Coordinator {
        weak var bridge: CompanionRootActionBridge?

        init(bridge: CompanionRootActionBridge) {
            self.bridge = bridge
        }

        nonisolated deinit {}
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(bridge: bridge)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isHidden = true
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.bridge = bridge
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.bridge?.clear()
        coordinator.bridge = nil
    }
}
