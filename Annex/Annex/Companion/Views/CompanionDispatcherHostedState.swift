import SwiftUI
import ClubhouseTransport

/// Value-only inputs synced from `CompanionRootView` into the Dispatcher's retained `UIHostingController`.
/// Mutating only changed fields keeps `hosting.rootView` stable across root invalidations, streaming, and host updates.
struct CompanionDispatcherHostedSnapshot: Equatable {
    struct VoiceReturnKey: Equatable {
        let voiceID: ObjectIdentifier
        let callID: UUID
        let presentationID: UUID
        let name: String
    }

    var scenePhase: ScenePhase = .active
    var dynamicTypeSize: DynamicTypeSize = .large
    var layoutDirection: LayoutDirection = .leftToRight
    var isPreview = false
    var isPresented = false
    var isDispatcherTab = false
    var dispatcherHostID: String? = nil
    var dispatcherDesktops: [CompanionDispatcherDesktop] = []
    var dispatcherPath: [CompanionRoute] = []
    var unreadHostIDs: Set<String> = []
    var composerFocus: CompanionDispatcherComposerFocus? = nil
    var sharedTheme: CompanionDesktopTheme = .clubhouse
    var dispatcherTheme: CompanionDesktopTheme = .clubhouse
    var helperLabels: [String: CompanionHelperRouting.Labels] = [:]
    var dispatcherTitle: String = CompanionDispatcher.name
    var usesLocalContentPreview = false
    var voiceReturnKey: VoiceReturnKey? = nil
    var debugProbeIdentity: UInt64 = 0
}

/// Root-owned callbacks forwarded into the Dispatcher's `UIHostingController`.
/// Closures write only to `CompanionRootView`'s `@State` bindings and `CompanionStore`.
struct CompanionDispatcherHostedActions {
    var openAgent: @MainActor (CompanionTarget) -> Void = { _ in }
    var settings: CompanionAgentSettingsAction? = nil
    var wake: CompanionAgentWakeAction? = nil
    var openReview: @MainActor (CompanionReviewLaunch) -> Void = { _ in }
    var terminal: CompanionTerminalAction? = nil
    var rootContentPreview: CompanionRootContentPreviewAction? = nil
    var closeDispatcher: @MainActor () -> Void = {}
    var setPath: @MainActor ([CompanionRoute]) -> [CompanionRoute] = { $0 }
    var selectDesktop: @MainActor (String) -> Void = { _ in }
    var openSettings: @MainActor () -> Void = {}
    var newAgent: @MainActor (CompanionProjectTarget) -> Void = { _ in }
    var clearComposerFocus: @MainActor (UUID) -> Void = { _ in }
}

/// Debug-only environment probes forwarded across the `UIHostingController` boundary.
struct CompanionDispatcherHostedDebugProbes {
    #if DEBUG
    var layoutProbe: CompanionLayoutProbe? = nil
    var contentPresenterProbe: (@MainActor @Sendable (CompanionTarget, CompanionContentPresenter) -> Void)? = nil
    var mediaLoadProbe: CompanionMediaLoadProbe? = nil
    #endif
}

/// Graph-independent `@Observable` bridge between `CompanionRootView` and `CompanionDispatcherPresentation`'s
/// retained `UIHostingController`. Updating only changed properties avoids reassigning `hosting.rootView` over
/// an active Dispatcher or pushed agent chat while still honoring zoom-out commit timing.
@MainActor @Observable final class CompanionDispatcherHostedState {
    var scenePhase: ScenePhase = .active
    var dynamicTypeSize: DynamicTypeSize = .large
    var layoutDirection: LayoutDirection = .leftToRight
    var isPreview: Bool = false
    var isPresented: Bool = false
    var isDispatcherTab: Bool = false
    var dispatcherHostID: String? = nil
    var dispatcherDesktops: [CompanionDispatcherDesktop] = []
    var dispatcherPath: [CompanionRoute] = []
    var unreadHostIDs: Set<String> = []
    var composerFocus: CompanionDispatcherComposerFocus? = nil
    var sharedTheme: CompanionDesktopTheme = .clubhouse
    var dispatcherTheme: CompanionDesktopTheme = .clubhouse
    var helperLabels: [String: CompanionHelperRouting.Labels] = [:]
    var dispatcherTitle: String = CompanionDispatcher.name
    var usesLocalContentPreview: Bool = false
    var voiceReturnKey: CompanionDispatcherHostedSnapshot.VoiceReturnKey? = nil
    var debugProbeIdentity: UInt64 = 0

    @ObservationIgnored var storedVoiceReturn: CompanionVoiceReturnAffordance? = nil
    @ObservationIgnored var actions: CompanionDispatcherHostedActions = .init()
    @ObservationIgnored var debugProbes: CompanionDispatcherHostedDebugProbes = .init()
    @ObservationIgnored private var activeRootScope: CompanionActionRootScope? = nil
    @ObservationIgnored private var activeRootToken = UUID()
    @ObservationIgnored private var settingsToken: UUID? = nil
    @ObservationIgnored private var settingsDetailsToken: UUID? = nil
    @ObservationIgnored private var wakeToken: UUID? = nil
    @ObservationIgnored private var terminalToken: UUID? = nil
    @ObservationIgnored private var rootContentPreviewToken: UUID? = nil
    @ObservationIgnored private var activeVoiceScope: CompanionVoiceReturnScope? = nil
    @ObservationIgnored private var activeVoiceToken: UUID? = nil

    nonisolated deinit {
        // Keep UI-affine handles and Root state bindings on MainActor (#218, #551).
        Task { @MainActor [storedVoiceReturn, actions, debugProbes] in
            withExtendedLifetime((storedVoiceReturn, actions, debugProbes)) {}
        }
    }

    var voiceReturn: CompanionVoiceReturnAffordance? {
        _ = voiceReturnKey
        guard let stored = storedVoiceReturn, let expectedVoiceToken = activeVoiceToken else { return nil }
        let expectedRootToken = activeRootToken
        let expectedCallID = stored.callID
        let expectedPresentationID = stored.presentationID
        return CompanionVoiceReturnAffordance(
            voice: stored.voice,
            name: stored.name,
            callID: expectedCallID,
            presentationID: expectedPresentationID,
            identity: expectedVoiceToken
        ) { [weak self] in
            guard let self,
                  self.activeRootToken == expectedRootToken,
                  self.activeVoiceToken == expectedVoiceToken,
                  let current = self.storedVoiceReturn,
                  current.callID == expectedCallID,
                  current.presentationID == expectedPresentationID else { return }
            current.show()
        }
    }

    var openAgentAction: CompanionOpenAgentAction {
        let expectedToken = activeRootToken
        return CompanionOpenAgentAction(identity: expectedToken) { [weak self] target in
            guard let self, self.activeRootToken == expectedToken else { return }
            self.actions.openAgent(target)
        }
    }

    var openReviewAction: CompanionOpenReviewAction {
        let expectedToken = activeRootToken
        return CompanionOpenReviewAction(identity: expectedToken) { [weak self] launch in
            guard let self, self.activeRootToken == expectedToken else { return }
            self.actions.openReview(launch)
        }
    }

    var settingsAction: CompanionAgentSettingsAction? {
        guard let settings = actions.settings, let expectedSettingsToken = settingsToken else { return nil }
        let expectedRootToken = activeRootToken
        var openDetails: (@MainActor (CompanionTarget) -> Void)? = nil
        if settings.openDetails != nil, let expectedDetailsToken = settingsDetailsToken {
            openDetails = { [weak self] target in
                guard let self,
                      self.activeRootToken == expectedRootToken,
                      self.settingsToken == expectedSettingsToken,
                      self.settingsDetailsToken == expectedDetailsToken else { return }
                self.actions.settings?.openDetails?(target)
            }
        }
        return CompanionAgentSettingsAction(
            identity: expectedSettingsToken,
            canOpen: { [weak self] target in
                guard let self,
                      self.activeRootToken == expectedRootToken,
                      self.settingsToken == expectedSettingsToken else { return false }
                return self.actions.settings?.canOpen(target) ?? false
            },
            open: { [weak self] target in
                guard let self,
                      self.activeRootToken == expectedRootToken,
                      self.settingsToken == expectedSettingsToken else { return }
                self.actions.settings?.open(target)
            },
            openDetails: openDetails
        )
    }

    var wakeAction: CompanionAgentWakeAction? {
        guard actions.wake != nil, let expectedWakeToken = wakeToken else { return nil }
        let expectedRootToken = activeRootToken
        return CompanionAgentWakeAction(
            identity: expectedWakeToken,
            choices: { [weak self] target in
                guard let self,
                      self.activeRootToken == expectedRootToken,
                      self.wakeToken == expectedWakeToken else { return [] }
                return self.actions.wake?.choices(target) ?? []
            },
            wake: { [weak self] target, choice in
                guard let self,
                      self.activeRootToken == expectedRootToken,
                      self.wakeToken == expectedWakeToken else { return }
                self.actions.wake?.wake(target, choice)
            }
        )
    }

    var terminalAction: CompanionTerminalAction? {
        guard actions.terminal != nil, let expectedTerminalToken = terminalToken else { return nil }
        let expectedRootToken = activeRootToken
        return CompanionTerminalAction(
            identity: expectedTerminalToken,
            availability: { [weak self] scope in
                guard let self,
                      self.activeRootToken == expectedRootToken,
                      self.terminalToken == expectedTerminalToken else { return .hidden }
                return self.actions.terminal?.availability(scope) ?? .hidden
            },
            open: { [weak self] scope in
                guard let self,
                      self.activeRootToken == expectedRootToken,
                      self.terminalToken == expectedTerminalToken else { return }
                self.actions.terminal?.open(scope)
            }
        )
    }

    var rootContentPreview: CompanionRootContentPreviewAction? {
        guard !usesLocalContentPreview,
              actions.rootContentPreview != nil,
              let expectedPreviewToken = rootContentPreviewToken else { return nil }
        let expectedRootToken = activeRootToken
        return CompanionRootContentPreviewAction(
            identity: expectedPreviewToken,
            open: { [weak self] request in
                guard let self,
                      self.activeRootToken == expectedRootToken,
                      self.rootContentPreviewToken == expectedPreviewToken else { return }
                self.actions.rootContentPreview?.open(request)
            },
            dismissForTarget: { [weak self] target in
                guard let self,
                      self.activeRootToken == expectedRootToken,
                      self.rootContentPreviewToken == expectedPreviewToken else { return }
                self.actions.rootContentPreview?.dismissForTarget(target)
            }
        )
    }

    func clearTransientReferences() {
        actions = .init()
        storedVoiceReturn = nil
        debugProbes = .init()
        activeRootScope = nil
        activeRootToken = UUID()
        settingsToken = nil
        settingsDetailsToken = nil
        wakeToken = nil
        terminalToken = nil
        rootContentPreviewToken = nil
        activeVoiceScope = nil
        activeVoiceToken = nil
    }

    func apply(_ snapshot: CompanionDispatcherHostedSnapshot,
               store: AnyObject? = nil,
               preferences: AnyObject? = nil,
               scopeID: UUID? = nil,
               voiceReturn: CompanionVoiceReturnAffordance?,
               actions: CompanionDispatcherHostedActions,
               debugProbes: CompanionDispatcherHostedDebugProbes) {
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
            settingsToken = nil
            settingsDetailsToken = nil
            wakeToken = nil
            terminalToken = nil
            rootContentPreviewToken = nil
            activeVoiceScope = nil
            activeVoiceToken = nil
        }

        if let settings = actions.settings {
            if settingsToken == nil { settingsToken = UUID() }
            if settings.openDetails != nil {
                if settingsDetailsToken == nil { settingsDetailsToken = UUID() }
            } else {
                settingsDetailsToken = nil
            }
        } else {
            settingsToken = nil
            settingsDetailsToken = nil
        }

        if actions.wake != nil {
            if wakeToken == nil { wakeToken = UUID() }
        } else {
            wakeToken = nil
        }

        if actions.terminal != nil {
            if terminalToken == nil { terminalToken = UUID() }
        } else {
            terminalToken = nil
        }

        if !snapshot.usesLocalContentPreview && actions.rootContentPreview != nil {
            if rootContentPreviewToken == nil { rootContentPreviewToken = UUID() }
        } else {
            rootContentPreviewToken = nil
        }

        if let voiceReturn {
            if activeVoiceScope?.matches(voice: voiceReturn.voice, callID: voiceReturn.callID, presentationID: voiceReturn.presentationID) != true {
                activeVoiceScope = CompanionVoiceReturnScope(
                    voice: voiceReturn.voice,
                    callID: voiceReturn.callID,
                    presentationID: voiceReturn.presentationID
                )
                activeVoiceToken = UUID()
            } else if activeVoiceToken == nil {
                activeVoiceToken = UUID()
            }
        } else {
            activeVoiceScope = nil
            activeVoiceToken = nil
        }

        self.actions = actions
        self.debugProbes = debugProbes
        storedVoiceReturn = voiceReturn
        // While closed and staying closed, avoid churning SwiftUI state inside the hidden controller.
        // Opening commits every field synchronously before the transition starts.
        if !isPresented && !snapshot.isPresented {
            if isDispatcherTab != snapshot.isDispatcherTab { isDispatcherTab = snapshot.isDispatcherTab }
            if dispatcherPath != snapshot.dispatcherPath { dispatcherPath = snapshot.dispatcherPath }
            return
        }
        if scenePhase != snapshot.scenePhase { scenePhase = snapshot.scenePhase }
        if dynamicTypeSize != snapshot.dynamicTypeSize { dynamicTypeSize = snapshot.dynamicTypeSize }
        if layoutDirection != snapshot.layoutDirection { layoutDirection = snapshot.layoutDirection }
        if isPreview != snapshot.isPreview { isPreview = snapshot.isPreview }
        if isPresented != snapshot.isPresented { isPresented = snapshot.isPresented }
        if isDispatcherTab != snapshot.isDispatcherTab { isDispatcherTab = snapshot.isDispatcherTab }
        if dispatcherHostID != snapshot.dispatcherHostID { dispatcherHostID = snapshot.dispatcherHostID }
        if dispatcherDesktops != snapshot.dispatcherDesktops { dispatcherDesktops = snapshot.dispatcherDesktops }
        if dispatcherPath != snapshot.dispatcherPath { dispatcherPath = snapshot.dispatcherPath }
        if unreadHostIDs != snapshot.unreadHostIDs { unreadHostIDs = snapshot.unreadHostIDs }
        if composerFocus != snapshot.composerFocus { composerFocus = snapshot.composerFocus }
        if sharedTheme != snapshot.sharedTheme { sharedTheme = snapshot.sharedTheme }
        if dispatcherTheme != snapshot.dispatcherTheme { dispatcherTheme = snapshot.dispatcherTheme }
        if helperLabels != snapshot.helperLabels { helperLabels = snapshot.helperLabels }
        if dispatcherTitle != snapshot.dispatcherTitle { dispatcherTitle = snapshot.dispatcherTitle }
        if usesLocalContentPreview != snapshot.usesLocalContentPreview { usesLocalContentPreview = snapshot.usesLocalContentPreview }
        if voiceReturnKey != snapshot.voiceReturnKey { voiceReturnKey = snapshot.voiceReturnKey }
        if debugProbeIdentity != snapshot.debugProbeIdentity { debugProbeIdentity = snapshot.debugProbeIdentity }
    }
}

/// Stable root view hosted inside `CompanionDispatcherPresentation`'s `UIHostingController`.
struct CompanionDispatcherHostedView: View {
    @Bindable var store: CompanionStore
    var preferences: CompanionPreferences
    var state: CompanionDispatcherHostedState

    var body: some View {
        let _ = state.debugProbeIdentity
        NavigationStack(path: Binding(get: { state.dispatcherPath }, set: { path in
            state.dispatcherPath = state.actions.setPath(path)
        })) {
            CompanionDispatcherHostedRootBody(store: store, preferences: preferences, state: state)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Close Dispatcher", systemImage: "xmark") { state.actions.closeDispatcher() }
                            .labelStyle(.iconOnly).dynamicTypeSize(...DynamicTypeSize.xxLarge)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                            .buttonStyle(.plain).companionToolbarSecondary()
                            .companionFloatingSurface(Circle(), interactive: true)
                            .accessibilityIdentifier("companion-dispatcher-close")
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                .navigationDestination(for: CompanionRoute.self) { route in
                    switch route {
                    case .agent(let target):
                        CompanionDispatcherHostedDestination(store: store, preferences: preferences,
                                                             target: target, visible: state.isDispatcherTab,
                                                             isPreview: state.isPreview)
                    case .project(let project):
                        CompanionProjectPage(store: store, preferences: preferences, project: project,
                                             onNewAgent: { state.actions.newAgent($0) })
                            .companionTheme(preferences.theme(forHost: project.hostID, metadata: store.hostMetadata(forHostID: project.hostID)))
                            .companionVoiceReturnInset()
                    }
                }
        }
        .accessibilityAction(.escape) { state.actions.closeDispatcher() }
        .environment(\.scenePhase, state.scenePhase)
        .environment(\.dynamicTypeSize, state.dynamicTypeSize)
        .environment(\.layoutDirection, state.layoutDirection)
        .companionTheme(state.sharedTheme)
        .environment(\.companionHelperLabels, state.helperLabels)
        .environment(\.companionOpenAgent, state.openAgentAction)
        .environment(\.companionAgentSettings, state.settingsAction)
        .environment(\.companionAgentWake, state.wakeAction)
        .environment(\.companionOpenReview, state.openReviewAction)
        .environment(\.companionTerminal, state.terminalAction)
        .environment(\.companionRootContentPreview, state.rootContentPreview)
        .environment(\.companionVoiceReturn, state.voiceReturn)
        #if DEBUG
        .environment(\.companionLayoutProbe, state.debugProbes.layoutProbe)
        .environment(\.companionContentPresenterProbe, state.debugProbes.contentPresenterProbe)
        .environment(\.companionMediaLoadProbe, state.debugProbes.mediaLoadProbe)
        #endif
    }
}

private struct CompanionDispatcherHostedRootBody: View {
    @Bindable var store: CompanionStore
    var preferences: CompanionPreferences
    var state: CompanionDispatcherHostedState

    var body: some View {
        let presented = state.isPresented
        let selectedHostID = state.dispatcherHostID
        let isRoot = state.dispatcherPath.isEmpty
        let conversations = ZStack {
            ForEach(state.dispatcherDesktops) { desktop in
                let visible = presented && selectedHostID == desktop.id && isRoot
                VStack(spacing: 0) {
                    if let target = desktop.target, let agent = store.agent(for: target) {
                        VStack(spacing: 0) {
                            if state.isPreview { CompanionPreviewLabel().padding(6).frame(maxWidth: .infinity) }
                            CompanionConversationView(store: store, agent: agent, showsActions: visible,
                                                      isVisible: visible, isPrewarming: false,
                                                      readingBookmarkOverride: nil,
                                                      hasExternalLeadingControls: true).equatable()
                        }
                        .companionTheme(preferences.theme(forHost: agent.id.hostID, metadata: store.hostMetadata(for: agent.id)))
                        .environment(\.companionDispatcherFocus, .init(request: visible ? state.composerFocus : nil, handled: { id in
                            state.actions.clearComposerFocus(id)
                        }))
                        .id(target)
                    } else {
                        VStack(spacing: 20) {
                            CompanionIdentityFace(name: desktop.displayName, color: desktop.color,
                                                  emoji: desktop.emoji, icon: desktop.icon, size: 72, cachedOnly: true)
                            Text(desktop.displayName).font(.headline)
                            ProgressView("Loading the Dispatcher…")
                            Text("Waiting for \(desktop.name)").font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .companionBackground()
                        .companionVoiceReturnInset(active: visible)
                        .accessibilityIdentifier("dispatcher-cached-loading")
                    }
                }
                .opacity(selectedHostID == desktop.id ? 1 : 0)
                .allowsHitTesting(visible)
                .accessibilityElement(children: .contain)
                .accessibilityHidden(!visible)
            }
        }
        let dispatcherAgents = Dictionary(uniqueKeysWithValues: state.dispatcherDesktops.compactMap { desktop -> (String, CompanionAgent)? in
            guard let target = desktop.target, let agent = store.agent(for: target) else { return nil }
            return (desktop.id, agent)
        })
        CompanionDispatcherSwitcher(desktops: state.dispatcherDesktops, dispatcherAgents: dispatcherAgents,
            selectedHostID: selectedHostID, replies: state.unreadHostIDs,
            select: { state.actions.selectDesktop($0) },
            openSettings: { state.actions.openSettings() }) {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--companion-preview-dispatch-reports") {
                CompanionDispatcherPreviewReports(store: store, desktops: state.dispatcherDesktops, selectedHostID: selectedHostID)
            }
            #endif
            conversations
        }
        .companionTheme(state.dispatcherTheme)
        .navigationTitle(state.dispatcherTitle)
        .navigationBarTitleDisplayMode(.inline)
        .companionTelemetryScreen(.dispatcher)
    }
}

private struct CompanionDispatcherHostedDestination: View {
    @Bindable var store: CompanionStore
    var preferences: CompanionPreferences
    let target: CompanionTarget
    let visible: Bool
    let isPreview: Bool

    var body: some View {
        if let agent = store.agent(for: target) {
            VStack(spacing: 0) {
                if isPreview { CompanionPreviewLabel().padding(6).frame(maxWidth: .infinity) }
                CompanionConversationView(store: store, agent: agent, showsActions: true,
                                          isVisible: visible, isPrewarming: false,
                                          readingBookmarkOverride: nil,
                                          hasExternalLeadingControls: false).equatable()
            }
            .companionTheme(preferences.theme(forHost: agent.id.hostID, metadata: store.hostMetadata(for: agent.id)))
            // The composer owns the bottom edge in a chat, as in Messages.
            .toolbar(.hidden, for: .tabBar)
            .id(target)
        } else if store.isAgentLoading(target), let host = store.hostMetadata(for: target) {
            Group {
                switch host.connection {
                case .offline, .failed:
                    ContentUnavailableView(host.connection.label, systemImage: "wifi.exclamationmark",
                                           description: Text(host.connection.detail))
                case .connected:
                    ProgressView("Loading agent…")
                default:
                    ProgressView(host.connection.label)
                }
            }
            .companionVoiceReturnInset(active: visible)
        } else if store.isDispatcher(target) {
            CompanionDispatcherUnavailableView(store: store, hostID: target.hostID)
                .companionVoiceReturnInset(active: visible)
        } else {
            ContentUnavailableView("Agent unavailable", systemImage: "sparkle",
                                   description: Text("This agent is no longer on its computer."))
                .companionVoiceReturnInset(active: visible)
        }
    }
}
