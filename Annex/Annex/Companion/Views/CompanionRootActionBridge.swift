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

/// Live handlers owned by `CompanionRootActionBridge`.
/// Closures capture only independent `@State` bindings and `store`/`preferences`, never the bridge or view `self`.
struct CompanionRootActionHandlers {
    var openAgent: @MainActor (CompanionTarget) -> Void = { _ in }
    var settingsCanOpen: @MainActor (CompanionTarget) -> Bool = { _ in false }
    var settingsOpen: @MainActor (CompanionTarget) -> Void = { _ in }
    var settingsOpenDetails: (@MainActor (CompanionTarget) -> Void)? = nil
    var wakeChoices: @MainActor (CompanionTarget) -> [CompanionWakeChoice] = { _ in [] }
    var wake: @MainActor (CompanionTarget, CompanionWakeChoice) -> Void = { _, _ in }
    var openReview: @MainActor (CompanionReviewLaunch) -> Void = { _ in }
    var terminalAvailability: @MainActor (CompanionTerminalScope) -> CompanionTerminalAvailability = { _ in .hidden }
    var terminalOpen: @MainActor (CompanionTerminalScope) -> Void = { _ in }
    var rootContentPreviewOpen: @MainActor (CompanionRootContentPreviewRequest) -> Void = { _ in }
    var rootContentPreviewDismiss: @MainActor (CompanionTarget) -> Void = { _ in }
    var voiceReturnShow: () -> Void = {}
}

/// Stable-identity reference holder for `CompanionRootView`'s closure-bearing environment actions (Refs #1248, #1261).
/// Action structs injected into SwiftUI's environment carry a never-reused scope `UUID` and capture `[weak self]`,
/// so ancestor body rebuilds within the same scope do not trigger SwiftUI environment diffs across mounted rows,
/// live handlers replace synchronously with zero retain cycles, and any scope change or unmount permanently retires
/// earlier wrappers so retained actions become no-ops and can never retarget another store, root, or voice call.
@MainActor final class CompanionRootActionBridge {
    private var handlers = CompanionRootActionHandlers()
    private var activeRootScope: CompanionActionRootScope? = nil
    private var activeRootToken = UUID()
    private var activeSettingsDetailsToken: UUID? = nil
    private var activeRootContentPreviewToken: UUID? = nil
    private var activeVoiceScope: CompanionVoiceReturnScope? = nil
    private var activeVoiceToken: UUID? = nil

    nonisolated deinit {
        // Retire SwiftUI `@State` binding/closure holders on MainActor (#218, #551).
        Task { @MainActor [handlers] in
            withExtendedLifetime(handlers) {}
        }
    }

    func update(
        store: AnyObject? = nil,
        preferences: AnyObject? = nil,
        scopeID: UUID? = nil,
        usesRootContentPreview: Bool = true,
        openAgent: @escaping @MainActor (CompanionTarget) -> Void,
        settingsCanOpen: @escaping @MainActor (CompanionTarget) -> Bool,
        settingsOpen: @escaping @MainActor (CompanionTarget) -> Void,
        settingsOpenDetails: (@MainActor (CompanionTarget) -> Void)?,
        wakeChoices: @escaping @MainActor (CompanionTarget) -> [CompanionWakeChoice],
        wake: @escaping @MainActor (CompanionTarget, CompanionWakeChoice) -> Void,
        openReview: @escaping @MainActor (CompanionReviewLaunch) -> Void,
        terminalAvailability: @escaping @MainActor (CompanionTerminalScope) -> CompanionTerminalAvailability,
        terminalOpen: @escaping @MainActor (CompanionTerminalScope) -> Void,
        rootContentPreviewOpen: @escaping @MainActor (CompanionRootContentPreviewRequest) -> Void,
        rootContentPreviewDismiss: @escaping @MainActor (CompanionTarget) -> Void
    ) {
        let scopeChanged: Bool
        if store != nil || preferences != nil || scopeID != nil {
            scopeChanged = activeRootScope?.matches(store: store, preferences: preferences, explicitScopeID: scopeID) != true
            if scopeChanged {
                activeRootScope = CompanionActionRootScope(store: store, preferences: preferences, explicitScopeID: scopeID)
            }
        } else {
            scopeChanged = activeRootScope != nil
            if scopeChanged {
                activeRootScope = nil
            }
        }

        if scopeChanged {
            activeRootToken = UUID()
            activeSettingsDetailsToken = nil
            activeRootContentPreviewToken = nil
            activeVoiceScope = nil
            activeVoiceToken = nil
        }

        if settingsOpenDetails != nil {
            if activeSettingsDetailsToken == nil { activeSettingsDetailsToken = UUID() }
        } else {
            activeSettingsDetailsToken = nil
        }

        if usesRootContentPreview {
            if activeRootContentPreviewToken == nil { activeRootContentPreviewToken = UUID() }
        } else {
            activeRootContentPreviewToken = nil
        }

        let preservedVoiceShow: () -> Void = activeVoiceToken != nil ? handlers.voiceReturnShow : {}
        handlers = CompanionRootActionHandlers(
            openAgent: openAgent,
            settingsCanOpen: settingsCanOpen,
            settingsOpen: settingsOpen,
            settingsOpenDetails: settingsOpenDetails,
            wakeChoices: wakeChoices,
            wake: wake,
            openReview: openReview,
            terminalAvailability: terminalAvailability,
            terminalOpen: terminalOpen,
            rootContentPreviewOpen: rootContentPreviewOpen,
            rootContentPreviewDismiss: rootContentPreviewDismiss,
            voiceReturnShow: preservedVoiceShow
        )
    }

    func clear() {
        handlers = CompanionRootActionHandlers()
        activeRootScope = nil
        activeRootToken = UUID()
        activeSettingsDetailsToken = nil
        activeRootContentPreviewToken = nil
        activeVoiceScope = nil
        activeVoiceToken = nil
    }

    var openAgentAction: CompanionOpenAgentAction {
        let expectedToken = activeRootToken
        return CompanionOpenAgentAction(identity: expectedToken) { [weak self] target in
            guard let self, self.activeRootToken == expectedToken else { return }
            self.handlers.openAgent(target)
        }
    }

    var settingsAction: CompanionAgentSettingsAction {
        let expectedToken = activeRootToken
        var openDetails: (@MainActor (CompanionTarget) -> Void)? = nil
        if handlers.settingsOpenDetails != nil, let expectedDetailsToken = activeSettingsDetailsToken {
            openDetails = { [weak self] target in
                guard let self,
                      self.activeRootToken == expectedToken,
                      self.activeSettingsDetailsToken == expectedDetailsToken else { return }
                self.handlers.settingsOpenDetails?(target)
            }
        }
        return CompanionAgentSettingsAction(
            identity: expectedToken,
            canOpen: { [weak self] target in
                guard let self, self.activeRootToken == expectedToken else { return false }
                return self.handlers.settingsCanOpen(target)
            },
            open: { [weak self] target in
                guard let self, self.activeRootToken == expectedToken else { return }
                self.handlers.settingsOpen(target)
            },
            openDetails: openDetails
        )
    }

    var wakeAction: CompanionAgentWakeAction {
        let expectedToken = activeRootToken
        return CompanionAgentWakeAction(
            identity: expectedToken,
            choices: { [weak self] target in
                guard let self, self.activeRootToken == expectedToken else { return [] }
                return self.handlers.wakeChoices(target)
            },
            wake: { [weak self] target, choice in
                guard let self, self.activeRootToken == expectedToken else { return }
                self.handlers.wake(target, choice)
            }
        )
    }

    var openReviewAction: CompanionOpenReviewAction {
        let expectedToken = activeRootToken
        return CompanionOpenReviewAction(identity: expectedToken) { [weak self] launch in
            guard let self, self.activeRootToken == expectedToken else { return }
            self.handlers.openReview(launch)
        }
    }

    var terminalAction: CompanionTerminalAction {
        let expectedToken = activeRootToken
        return CompanionTerminalAction(
            identity: expectedToken,
            availability: { [weak self] scope in
                guard let self, self.activeRootToken == expectedToken else { return .hidden }
                return self.handlers.terminalAvailability(scope)
            },
            open: { [weak self] scope in
                guard let self, self.activeRootToken == expectedToken else { return }
                self.handlers.terminalOpen(scope)
            }
        )
    }

    var rootContentPreviewAction: CompanionRootContentPreviewAction? {
        guard let expectedPreviewToken = activeRootContentPreviewToken else { return nil }
        let expectedRootToken = activeRootToken
        return CompanionRootContentPreviewAction(
            identity: expectedPreviewToken,
            open: { [weak self] request in
                guard let self,
                      self.activeRootToken == expectedRootToken,
                      self.activeRootContentPreviewToken == expectedPreviewToken else { return }
                self.handlers.rootContentPreviewOpen(request)
            },
            dismissForTarget: { [weak self] target in
                guard let self,
                      self.activeRootToken == expectedRootToken,
                      self.activeRootContentPreviewToken == expectedPreviewToken else { return }
                self.handlers.rootContentPreviewDismiss(target)
            }
        )
    }

    func voiceReturnAffordance(from source: CompanionVoiceReturnAffordance?) -> CompanionVoiceReturnAffordance? {
        guard let source else {
            handlers.voiceReturnShow = {}
            activeVoiceScope = nil
            activeVoiceToken = nil
            return nil
        }
        let token: UUID
        if let activeVoiceScope,
           activeVoiceScope.matches(voice: source.voice, callID: source.callID, presentationID: source.presentationID),
           let existingToken = activeVoiceToken {
            token = existingToken
        } else {
            token = UUID()
            activeVoiceScope = CompanionVoiceReturnScope(
                voice: source.voice,
                callID: source.callID,
                presentationID: source.presentationID
            )
            activeVoiceToken = token
        }
        handlers.voiceReturnShow = source.show
        let expectedRootToken = activeRootToken
        let expectedCallID = source.callID
        let expectedPresentationID = source.presentationID
        return CompanionVoiceReturnAffordance(
            voice: source.voice,
            name: source.name,
            callID: expectedCallID,
            presentationID: expectedPresentationID,
            identity: token,
            show: { [weak self] in
                guard let self,
                      self.activeRootToken == expectedRootToken,
                      self.activeVoiceToken == token,
                      let currentScope = self.activeVoiceScope,
                      currentScope.callID == expectedCallID,
                      currentScope.presentationID == expectedPresentationID else { return }
                self.handlers.voiceReturnShow()
            }
        )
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
