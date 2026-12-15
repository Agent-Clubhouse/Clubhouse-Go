import SwiftUI

/// Reflexive identity for closure-bearing environment action wrappers (Refs #1248, #1261).
/// - `.instance(UUID)` preserves equality when the exact same frozen wrapper is re-emitted while comparing
///   unequal across distinct ad-hoc constructions (so explicit test overrides still invalidate).
/// - `.bridged(ObjectIdentifier)` keeps wrappers equal across live handler replacement on a stable bridge.
enum CompanionActionIdentity: Equatable, Sendable {
    case instance(UUID)
    case bridged(ObjectIdentifier)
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

/// Stable-identity reference holder for `CompanionRootView`'s closure-bearing environment actions (Refs #1261).
/// Action structs injected into SwiftUI's environment carry `ObjectIdentifier(bridge)` and capture `[weak bridge]`,
/// so ancestor body rebuilds do not trigger SwiftUI environment diffs across mounted transcript rows, while
/// live handlers are replaced synchronously on each update with zero retain cycles and zero stale captures.
@MainActor final class CompanionRootActionBridge {
    private var handlers = CompanionRootActionHandlers()

    nonisolated deinit {
        // Retire SwiftUI `@State` binding/closure holders on MainActor (#218, #551).
        Task { @MainActor [handlers] in
            withExtendedLifetime(handlers) {}
        }
    }

    func update(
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
        rootContentPreviewDismiss: @escaping @MainActor (CompanionTarget) -> Void,
        voiceReturnShow: (() -> Void)? = nil
    ) {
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
            voiceReturnShow: voiceReturnShow ?? {}
        )
    }

    func clear() {
        handlers = CompanionRootActionHandlers()
    }

    var openAgentAction: CompanionOpenAgentAction {
        CompanionOpenAgentAction(identity: ObjectIdentifier(self)) { [weak self] target in
            self?.handlers.openAgent(target)
        }
    }

    var settingsAction: CompanionAgentSettingsAction {
        var openDetails: (@MainActor (CompanionTarget) -> Void)? = nil
        if handlers.settingsOpenDetails != nil {
            openDetails = { [weak self] target in
                self?.handlers.settingsOpenDetails?(target)
            }
        }
        return CompanionAgentSettingsAction(
            identity: ObjectIdentifier(self),
            canOpen: { [weak self] target in self?.handlers.settingsCanOpen(target) ?? false },
            open: { [weak self] target in self?.handlers.settingsOpen(target) },
            openDetails: openDetails
        )
    }

    var wakeAction: CompanionAgentWakeAction {
        CompanionAgentWakeAction(
            identity: ObjectIdentifier(self),
            choices: { [weak self] target in self?.handlers.wakeChoices(target) ?? [] },
            wake: { [weak self] target, choice in self?.handlers.wake(target, choice) }
        )
    }

    var openReviewAction: CompanionOpenReviewAction {
        CompanionOpenReviewAction(identity: ObjectIdentifier(self)) { [weak self] launch in
            self?.handlers.openReview(launch)
        }
    }

    var terminalAction: CompanionTerminalAction {
        CompanionTerminalAction(
            identity: ObjectIdentifier(self),
            availability: { [weak self] scope in self?.handlers.terminalAvailability(scope) ?? .hidden },
            open: { [weak self] scope in self?.handlers.terminalOpen(scope) }
        )
    }

    var rootContentPreviewAction: CompanionRootContentPreviewAction {
        CompanionRootContentPreviewAction(
            identity: ObjectIdentifier(self),
            open: { [weak self] request in self?.handlers.rootContentPreviewOpen(request) },
            dismissForTarget: { [weak self] target in self?.handlers.rootContentPreviewDismiss(target) }
        )
    }

    func voiceReturnAffordance(from source: CompanionVoiceReturnAffordance?) -> CompanionVoiceReturnAffordance? {
        guard let source else {
            handlers.voiceReturnShow = {}
            return nil
        }
        handlers.voiceReturnShow = source.show
        return CompanionVoiceReturnAffordance(
            voice: source.voice,
            name: source.name,
            identity: ObjectIdentifier(self),
            show: { [weak self] in self?.handlers.voiceReturnShow() }
        )
    }
}
