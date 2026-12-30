import SwiftUI
import ClubhouseTransport

/// Home, Needs you and ordinary Search, with a separate Dispatcher launch slot and iPad sidebar.
/// Each tab keeps its own navigation stack; `store.selection` mirrors the agent on screen.
struct CompanionRootView: View {
    @Environment(\.companionVoiceReturn) private var voiceReturn
    #if DEBUG
    @Environment(\.companionLayoutProbe) private var layoutProbe
    @Environment(\.companionContentPresenterProbe) private var contentPresenterProbe
    @Environment(\.companionMediaLoadProbe) private var mediaLoadProbe
    #endif
    @Bindable var store: CompanionStore
    var preferences: CompanionPreferences
    var onPair: () -> Void
    var onSettings: () -> Void
    var isPreview = false
    /// nil preserves cached selection while authority is unknown. Only a known set,
    /// including a known empty set, may prune it; external launches also wait for readiness.
    var pairedHostIDs: Set<String>?
    var externalLaunchRestoreFailed: Bool
    var externalLaunchReady: Bool
    private struct DispatcherLaunchPrompt: Identifiable {
        let id: UUID
        let desktops: [CompanionDispatcherDesktop]
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var dispatcherPresentationReady = false
    @State private var dispatcherPresentationGeneration: UInt64 = 0
    private struct DispatcherPresentationID: Hashable {
        let store: ObjectIdentifier
        let generation: UInt64
    }
    @State private var dispatcherLaunchPrompt: DispatcherLaunchPrompt?
    @State private var dispatcherLaunchChoice: String?
    @State private var externalLaunchDismissal = false
    @State private var dispatcherComposerFocus: CompanionDispatcherComposerFocus?
    @State private var navigation: CompanionNavigation
    private struct SpawnLaunch: Identifiable {
        let project: CompanionProjectTarget
        var hostID: String? = nil
        var id: CompanionProjectTarget { project }
    }
    @State private var spawnLaunch: SpawnLaunch?
    @State private var settingsTarget: CompanionTarget?
    @State private var detailsTarget: CompanionTarget?
    @State private var review: CompanionReviewLaunch?
    @State private var duo = CompanionDuoPresentation()
    @State private var terminal: CompanionTerminalScope?
    @State private var contentPreview: CompanionRootContentPreviewRequest?
    @State private var decisionsLifetime: CompanionStateLifetime<CompanionDecisionQueue>
    private var decisions: CompanionDecisionQueue { decisionsLifetime.value }
    @State private var dispatcherHostedLifetime: CompanionStateLifetime<CompanionDispatcherHostedState> = CompanionStateLifetime { CompanionDispatcherHostedState() }
    @State private var rootActionBridgeLifetime: CompanionStateLifetime<CompanionRootActionBridge> = CompanionStateLifetime { CompanionRootActionBridge() }

    init(store: CompanionStore, preferences: CompanionPreferences, onPair: @escaping () -> Void, onSettings: @escaping () -> Void, isPreview: Bool = false, pairedHostIDs: Set<String>? = nil, externalLaunchReady: Bool = false, externalLaunchRestoreFailed: Bool = false) {
        _store = Bindable(store)
        self.preferences = preferences
        self.onPair = onPair
        self.onSettings = onSettings
        self.isPreview = isPreview
        self.pairedHostIDs = pairedHostIDs
        self.externalLaunchReady = externalLaunchReady
        self.externalLaunchRestoreFailed = externalLaunchRestoreFailed
        var navigation = CompanionNavigation(lastTab: preferences.lastTab, cached: preferences.dispatcherDesktops,
                                             lastHostID: preferences.lastHostID, lastDispatcherHostID: preferences.lastDispatcherHostID)
        navigation.update(hosts: store.hosts)
        navigation.clearAppearance(on: preferences.clearedAppearanceHostIDs)
        if let target = store.selection { navigation.open(target, hosts: store.hosts) }
        _navigation = State(initialValue: navigation)
        _decisionsLifetime = State(initialValue: CompanionStateLifetime { [store] in
            CompanionDecisionQueue { decision in
                await store.respond(decision.presentation, option: decision.option)
            }
        })
    }

    private var presentedTabs: some View {
        rootActions(CompanionDuoWorkspace(presentation: $duo, store: store, preferences: preferences) { split in
            tabContent(split: split)
        } detail: {
            if let target = navigation.paths[navigation.baseTab]?.last?.agent {
                destination(target, visible: !navigation.isDispatcherPresented)
            } else {
                ContentUnavailableView("Select an agent", systemImage: "bubble.left.and.bubble.right",
                                       description: Text("Choose a conversation to read alongside your projects."))
                    .companionBackground()
            }
        })
        .fullScreenCover(item: $terminal, onDismiss: resumeDispatcherLaunch) { scope in
            let theme = preferences.theme(forHost: scope.hostID, metadata: store.hostMetadata(forHostID: scope.hostID))
            CompanionTerminalScreenView(store: store, scope: scope)
                .companionTheme(theme)
                .companionDuoChrome(split: duo.split)
                .preferredColorScheme(duo.split ? (theme.terminal.background.luminance < 0.4 ? .dark : .light) : nil)
        }
        .fullScreenCover(item: $review, onDismiss: resumeDispatcherLaunch) { launch in
            CompanionReviewView(store: store, launch: launch, theme: { [store, preferences] in preferences.theme(forHost: $0.hostID, metadata: store.hostMetadata(forHostID: $0.hostID)) }) { target in
                review = nil
                open(target)
            }
            .companionDuoChrome(split: duo.split)
            .companionTheme(preferences.sharedTheme(hostThemes: store.hostThemes))
            .environment(\.companionVoiceReturn, nil)
            .environment(\.companionRootContentPreview, nil)
        }
        .sheet(item: $contentPreview, onDismiss: resumeDispatcherLaunch) { request in
            CompanionContentView(reference: request.reference, store: store, target: request.target,
                                 archiveLinkRules: request.archiveLinkRules, gallery: request.gallery, loaded: request.loaded) {
                contentPreview = nil
            }
            .companionTheme(preferences.theme(forHost: request.target.hostID, metadata: store.hostMetadata(forHostID: request.target.hostID)))
        }
        .sheet(item: $spawnLaunch, onDismiss: resumeDispatcherLaunch) { launch in
            CompanionSpawnSheet(store: store, initialProject: launch.project, initialHostID: launch.hostID)
                .companionTheme(preferences.theme(forHost: launch.project.hostID, metadata: store.hostMetadata(forHostID: launch.project.hostID)))
        }
        .sheet(item: $settingsTarget, onDismiss: resumeDispatcherLaunch) { target in
            CompanionAgentSettingsSheet(store: store, target: target)
                .companionTheme(preferences.theme(forHost: target.hostID, metadata: store.hostMetadata(forHostID: target.hostID)))
        }
        .sheet(item: $detailsTarget, onDismiss: resumeDispatcherLaunch) { target in
            CompanionAgentDetailsSheet(store: store, target: target)
                .companionTheme(preferences.theme(forHost: target.hostID, metadata: store.hostMetadata(forHostID: target.hostID)))
        }
        .sheet(item: $dispatcherLaunchPrompt, onDismiss: {
            if let hostID = dispatcherLaunchChoice {
                dispatcherLaunchChoice = nil
                openExternalDispatcher(hostID)
            }
            handleDispatcherLaunch()
        }) { prompt in
            CompanionDispatcherLaunchSheet(desktops: prompt.desktops) { hostID in
                dispatcherLaunchChoice = hostID
                dispatcherLaunchPrompt = nil
                CompanionUIActions.record(.selectDesktop, on: .dispatcher)
            }
            .companionTheme(preferences.sharedTheme(hostThemes: store.hostThemes))
        }
    }

    var body: some View {
        #if DEBUG
        let _ = CompanionConversationBuildProbe.recordRoot?()
        #endif
        presentedTabs
        .background(
            CompanionRootActionBridgeDismantleAnchor(bridge: rootActionBridgeLifetime.value)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
        .overlay {
            if navigation.hasDispatcher {
                let hostedState = dispatcherHostedLifetime.value
                let store = self.store
                let preferences = self.preferences
                let hostedSnapshot = makeDispatcherHostedSnapshot()
                let hostedActions = makeDispatcherHostedActions()
                let hostedDebugProbes = makeDispatcherHostedDebugProbes()
                let hostedVoiceReturn = voiceReturn
                let navigationBinding = $navigation
                let contentKey = "\(ObjectIdentifier(store))/\(ObjectIdentifier(preferences))/\(dispatcherPresentationGeneration)"
                CompanionDispatcherPresentation(
                    makeContent: { AnyView(CompanionDispatcherHostedView(store: store, preferences: preferences, state: hostedState)) },
                    contentKey: contentKey,
                    commitContent: { [weak hostedState] in
                        hostedState?.apply(
                            hostedSnapshot,
                            store: store,
                            preferences: preferences,
                            voiceReturn: hostedVoiceReturn,
                            actions: hostedActions,
                            debugProbes: hostedDebugProbes
                        )
                    },
                    onStop: { [weak hostedState] in hostedState?.clearTransientReferences() },
                    warmupContent: dispatcherWarmupKey.map { _ in AnyView(rootActions(dispatcherContent(warming: true)).environment(\.companionVoiceReturn, nil)) },
                    warmupKey: dispatcherWarmupKey,
                    presented: navigation.isDispatcherPresented, reduceMotion: dispatcherReduceMotion,
                    ready: dispatcherPresentationReady, active: scenePhase == .active,
                    canDismiss: (navigation.paths[.dispatcher] ?? []).isEmpty,
                    interactionID: navigation.dispatcherHostID, close: {
                        guard navigationBinding.wrappedValue.isDispatcherPresented,
                              (navigationBinding.wrappedValue.paths[.dispatcher] ?? []).isEmpty else { return false }
                        hostedActions.closeDispatcher()
                        return true
                    })
                    .id(DispatcherPresentationID(store: ObjectIdentifier(store), generation: dispatcherPresentationGeneration))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
            }
        }
        .onAppear { dispatcherPresentationReady = true }
        .onChange(of: navigation.dispatcherDesktops.map(\.id).sorted()) { previous, next in
            if !Set(previous).isSubset(of: Set(next)) { dispatcherPresentationGeneration &+= 1 }
        }
        .onChange(of: navigation.dispatcherHostID, initial: true) { _, next in
            if let next { preferences.lastDispatcherHostID = next }
        }
        .onChange(of: CompanionDispatcherLaunchInbox.shared.pending, initial: true) { _, _ in handleDispatcherLaunch() }
        .onChange(of: externalLaunchReady) { _, _ in handleDispatcherLaunch() }
        .onChange(of: navigation.dispatcherDesktops) { _, _ in handleDispatcherLaunch() }
        #if DEBUG
        .onAppear { CompanionHomeBuildProbe.navigation?($navigation) }
        #endif
        .modifier(CompanionHelperStartAlerts(store: store))
        .task { store.start(); mirrorSelection() }
        .onChange(of: navigation.tab) { previous, next in
            if previous == .dispatcher && next != .dispatcher {
                clearExternalLaunchPresentations(); dispatcherComposerFocus = nil
            }
            mirrorSelection()
        }
        .onChange(of: navigation.visibleAgent) { _, next in
            if duo.inspector?.target != next { duo.inspector = nil }
            mirrorSelection()
        }
        .background {
            CompanionRootHostObserver(
                store: store,
                onRefreshPreferences: { hosts in
                    preferences.refreshAppearanceCache()
                    preferences.pruneAgentCollapse(hosts: hosts)
                    preferences.pruneRecentAgents(hosts: hosts)
                },
                onHostsChanged: { previous, hosts in
                    updateNavigation(previous: previous, hosts: hosts)
                }
            )
            CompanionRootDispatcherReplyObserver(
                store: store,
                desktops: navigation.dispatcherDesktops,
                visibleHostID: dispatcherVisibleHostID,
                dispatcherTarget: navigation.dispatcherTarget,
                dispatcherHostID: navigation.dispatcherHostID,
                onUpdate: { cache, visibleHostID, followsLatest in
                    var updated = navigation
                    updated.dispatcherReplies.update(cache, visibleHostID: visibleHostID, followsLatest: followsLatest)
                    if updated != navigation { navigation = updated }
                }
            )
        }
        .onChange(of: preferences.clearedAppearanceHostIDs, initial: true) { _, ids in
            // A fresh report also releases the invalidation marker: restore its new identity now.
            navigation.update(hosts: store.hosts)
            navigation.clearAppearance(on: ids)
        }
        .onChange(of: store.selection) { _, target in
            AnnexTelemetry.shared.record(.navigation)
            // A selection made elsewhere (a newly started agent) opens in the current tab.
            guard let target, navigation.visibleAgent != target else { return }
            open(target)
        }
        .onChange(of: pairedHostIDs, initial: true) { _, ids in
            guard let ids else { return }
            navigation.retainPairedDesktops(ids)
            preferences.retainRecentAgents(on: ids)
            preferences.retainAppearance(on: ids)
            handleDispatcherLaunch()
            if preferences.dispatcherDesktops != nil { preferences.dispatcherDesktops = navigation.dispatcherDesktops }
            mirrorSelection()
        }
        .onChange(of: contentPreviewScope) { previous, current in
            if let previous, let current, previous.id == current.id, previous != current {
                if duo.preview?.id == current.id { duo.inspector = nil } else { contentPreview = nil }
            }
        }
    }

    private struct ContentPreviewScope: Equatable {
        let id: UUID
        let richContentAvailable: Bool
        let rules: CompanionFileLinkRules
        let permissionScope: String?
    }

    private var contentPreviewScope: ContentPreviewScope? {
        guard let preview = contentPreview ?? duo.preview else { return nil }
        return .init(id: preview.id,
                     richContentAvailable: store.richContentAvailable(for: preview.target),
                     rules: preview.archiveLinkRules ?? store.fileLinkRules(for: preview.target),
                     permissionScope: store.hostMetadata(for: preview.target)?.contentPermissionScope)
    }

    private func updateNavigation(previous: [CompanionHost], hosts: [CompanionHost]) {
        var updated = navigation
        updated.update(hosts: hosts)
        updated.clearAppearance(on: preferences.clearedAppearanceHostIDs)
        if updated != navigation { navigation = updated }
        let previousIDs = Set(previous.map(\.id))
        let currentIDs = Set(hosts.map(\.id))
        let removedHost = !previousIDs.isSubset(of: currentIDs)
        if removedHost || hosts.contains(where: { $0.dispatcher != nil || $0.connection.canOperate }) {
            preferences.dispatcherDesktops = navigation.dispatcherDesktops
            if !hosts.isEmpty, preferences.lastDispatcherHostID != navigation.dispatcherHostID { preferences.lastDispatcherHostID = navigation.dispatcherHostID }
        }
        mirrorSelection()
        handleDispatcherLaunch()
    }

    private func tabContent(split: Bool) -> some View {
        TabView(selection: Binding(get: { navigation.baseTab }, set: {
            // SwiftUI can write back the current baseTab during startup or dynamic Tab insertion;
            // never let a no-op write-back dismiss a presented full-screen Dispatcher.
            guard $0 == .dispatcher || $0 != navigation.baseTab else { return }
            if let action = navigation.selectFromTabBar($0) {
                CompanionUIActions.record(action.control, on: action.screen)
            }
            mirrorSelection()
        })) {
            Tab("Home", systemImage: "house", value: CompanionTab.home) {
                stack(.home, split: split) { homeRoot(split: split).companionVoiceReturnInset() }
                    .toolbar(navigation.isDispatcherPresented ? .hidden : .automatic, for: .tabBar)
            }
            Tab("Needs you", systemImage: "tray", value: CompanionTab.needsYou) {
                let isPushed = !navigation.stackPath(.needsYou, split: split).isEmpty
                stack(.needsYou, split: split) {
                    CompanionNeedsYouView(store: store, decisions: decisions,
                                          isVisible: navigation.tab == .needsYou, isPushed: isPushed)
                }
                    .toolbar(navigation.isDispatcherPresented ? .hidden : .automatic, for: .tabBar)
            }
            .badge(store.needsYouBadgeCount)
            Tab("Search", systemImage: "magnifyingglass", value: CompanionTab.search) {
                stack(.search, split: split) { CompanionSearchView(store: store, recentAgents: preferences.recentAgents).companionVoiceReturnInset() }
                    .toolbar(navigation.isDispatcherPresented ? .hidden : .automatic, for: .tabBar)
            }
            if navigation.hasDispatcher {
                Tab(value: CompanionTab.dispatcher, role: .search) { Color.clear } label: {
                    Label("Dispatcher", systemImage: "point.3.connected.trianglepath.dotted")
                        .accessibilityIdentifier("companion-dispatcher-launch")
                }
                .badge(dispatcherBadge)
                .accessibilityLabel(Text(dispatcherBadge > 0 ? "Dispatcher, \(dispatcherBadge) new" : "Dispatcher"))
                .accessibilityIdentifier("companion-dispatcher-launch")
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tabBarMinimizeBehavior(.onScrollDown)
    }

    private func rootActions<Content: View>(_ content: Content) -> some View {
        let store = self.store
        let preferences = self.preferences
        let navigationBinding = $navigation
        let settingsBinding = $settingsTarget
        let detailsBinding = $detailsTarget
        let reviewBinding = $review
        let duoBinding = $duo
        let terminalBinding = $terminal
        let contentPreviewBinding = $contentPreview
        let bridge = rootActionBridgeLifetime.value
        bridge.update(
            store: store,
            preferences: preferences,
            openAgent: { target in
                var current = navigationBinding.wrappedValue
                current.open(target, hosts: store.hosts, projects: store.projectEntries)
                navigationBinding.wrappedValue = current
                Self.mirrorSelection(navigation: current, store: store, preferences: preferences)
                preferences.lastHostID = target.hostID
            },
            settingsCanOpen: { store.canEditSettings($0) },
            settingsOpen: { settingsBinding.wrappedValue = $0 },
            settingsOpenDetails: { detailsBinding.wrappedValue = $0 },
            wakeChoices: { store.mayWake($0) ? store.wakeChoices(for: $0) : [] },
            wake: { target, choice in Task { await store.wake(target, choice) } },
            openReview: { reviewBinding.wrappedValue = $0 },
            terminalAvailability: { store.terminalAvailability($0) },
            terminalOpen: { scope in
                if case .agentShell(let target) = scope,
                   duoBinding.wrappedValue.present(.terminal(target), in: navigationBinding.wrappedValue) { return }
                terminalBinding.wrappedValue = scope
            },
            rootContentPreviewOpen: { request in
                if duoBinding.wrappedValue.present(.file(request), in: navigationBinding.wrappedValue) { return }
                contentPreviewBinding.wrappedValue = request
            },
            rootContentPreviewDismiss: { target in
                if duoBinding.wrappedValue.preview?.target == target { duoBinding.wrappedValue.inspector = nil }
                if contentPreviewBinding.wrappedValue?.target == target { contentPreviewBinding.wrappedValue = nil }
            }
        )
        return content
        .environment(\.scenePhase, scenePhase)
        .environment(\.dynamicTypeSize, dynamicTypeSize)
        .environment(\.layoutDirection, layoutDirection)
        .companionTheme(preferences.sharedTheme(hostThemes: store.hostThemes))
        .environment(\.companionHelperLabels, store.helperRoutingLabelsByHost)
        .environment(\.companionOpenAgent, bridge.openAgentAction)
        .environment(\.companionAgentSettings, bridge.settingsAction)
        .environment(\.companionAgentWake, bridge.wakeAction)
        .environment(\.companionOpenReview, bridge.openReviewAction)
        .environment(\.companionTerminal, bridge.terminalAction)
        .environment(\.companionRootContentPreview, bridge.rootContentPreviewAction)
        .environment(\.companionVoiceReturn, bridge.voiceReturnAffordance(from: voiceReturn))
        #if DEBUG
        .environment(\.companionLayoutProbe, layoutProbe)
        .environment(\.companionContentPresenterProbe, contentPresenterProbe)
        .environment(\.companionMediaLoadProbe, mediaLoadProbe)
        #endif
    }

    private var dispatcherReduceMotion: Bool {
        #if DEBUG
        if isPreview, ProcessInfo.processInfo.arguments.contains("--companion-preview-reduce-motion") { return true }
        #endif
        return reduceMotion
    }
    private var dispatcherBadge: Int { store.dispatcherNeedsYouBadgeCount + navigation.dispatcherReplies.unreadHostIDs.count }
    private var dispatcherVisibleHostID: String? {
        scenePhase == .active && navigation.isDispatcherPresented && (navigation.paths[.dispatcher] ?? []).isEmpty ? navigation.dispatcherHostID : nil
    }
    private func closeDispatcher() {
        if let target = contentPreview?.target, store.isDispatcher(target) { contentPreview = nil }
        navigation.closeDispatcher(); mirrorSelection()
    }

    private func makeDispatcherHostedSnapshot() -> CompanionDispatcherHostedSnapshot {
        let probeMask: UInt64 = {
            #if DEBUG
            var mask: UInt64 = 0
            if layoutProbe != nil { mask |= 1 }
            if contentPresenterProbe != nil { mask |= 2 }
            if mediaLoadProbe != nil { mask |= 4 }
            return mask
            #else
            return 0
            #endif
        }()
        return CompanionDispatcherHostedSnapshot(
            scenePhase: scenePhase,
            dynamicTypeSize: dynamicTypeSize,
            layoutDirection: layoutDirection,
            isPreview: isPreview,
            isPresented: navigation.isDispatcherPresented,
            isDispatcherTab: navigation.tab == .dispatcher,
            dispatcherHostID: navigation.dispatcherHostID,
            dispatcherDesktops: navigation.dispatcherDesktops,
            dispatcherPath: navigation.paths[.dispatcher] ?? [],
            unreadHostIDs: navigation.dispatcherReplies.unreadHostIDs,
            composerFocus: dispatcherComposerFocus,
            sharedTheme: preferences.sharedTheme(hostThemes: store.hostThemes),
            dispatcherTheme: preferences.theme(forHost: navigation.dispatcherHostID,
                                               metadata: navigation.dispatcherHostID.flatMap { store.hostMetadata(forHostID: $0) }),
            helperLabels: store.helperRoutingLabelsByHost,
            dispatcherTitle: navigation.dispatcherTitle(metadata: navigation.dispatcherHostID.flatMap { store.hostMetadata(forHostID: $0) }),
            voiceReturnKey: voiceReturn.map { .init(voiceID: ObjectIdentifier($0.voice), callID: $0.callID, presentationID: $0.presentationID, name: $0.name) },
            debugProbeIdentity: probeMask
        )
    }

    private func makeDispatcherHostedActions() -> CompanionDispatcherHostedActions {
        let store = self.store
        let preferences = self.preferences
        let onSettings = self.onSettings
        let navigationBinding = $navigation
        let settingsBinding = $settingsTarget
        let detailsBinding = $detailsTarget
        let reviewBinding = $review
        let terminalBinding = $terminal
        let contentPreviewBinding = $contentPreview
        let spawnBinding = $spawnLaunch
        let focusBinding = $dispatcherComposerFocus

        let mirrorSelection: @MainActor () -> Void = {
            let nav = navigationBinding.wrappedValue
            if preferences.lastTab != nav.tab { preferences.lastTab = nav.tab }
            let target = nav.visibleAgent
            if let target, store.agent(for: target) != nil { preferences.recordOpenedAgent(target) }
            if store.selection != target { store.selection = target }
            if let hostID = target?.hostID, preferences.lastHostID != hostID { preferences.lastHostID = hostID }
        }

        let settings = CompanionAgentSettingsAction(
            canOpen: { [store] in store.canEditSettings($0) },
            open: { settingsBinding.wrappedValue = $0 },
            openDetails: { detailsBinding.wrappedValue = $0 }
        )
        let wake = CompanionAgentWakeAction(
            choices: { [store] in store.mayWake($0) ? store.wakeChoices(for: $0) : [] },
            wake: { [store] target, choice in Task { await store.wake(target, choice) } }
        )
        let terminalAction = CompanionTerminalAction(
            availability: { [store] in store.terminalAvailability($0) },
            open: { terminalBinding.wrappedValue = $0 }
        )
        let rootContentPreview = CompanionRootContentPreviewAction(
            open: { contentPreviewBinding.wrappedValue = $0 },
            dismissForTarget: { target in
                if contentPreviewBinding.wrappedValue?.target == target { contentPreviewBinding.wrappedValue = nil }
            }
        )
        return CompanionDispatcherHostedActions(
            openAgent: { target in
                navigationBinding.wrappedValue.open(target, hosts: store.hosts, projects: store.projectEntries)
                mirrorSelection()
                preferences.lastHostID = target.hostID
            },
            settings: settings,
            wake: wake,
            openReview: { reviewBinding.wrappedValue = $0 },
            terminal: terminalAction,
            rootContentPreview: rootContentPreview,
            closeDispatcher: {
                if let target = contentPreviewBinding.wrappedValue?.target, store.isDispatcher(target) {
                    contentPreviewBinding.wrappedValue = nil
                }
                navigationBinding.wrappedValue.closeDispatcher()
                mirrorSelection()
            },
            setPath: { path in
                navigationBinding.wrappedValue.setPath(path, for: .dispatcher, hosts: store.hosts)
                let normalized = navigationBinding.wrappedValue.paths[.dispatcher] ?? []
                if navigationBinding.wrappedValue.tab == .dispatcher {
                    mirrorSelection()
                    if let hostID = path.last?.hostID { preferences.lastHostID = hostID }
                }
                return normalized
            },
            selectDesktop: { hostID in
                navigationBinding.wrappedValue.chooseDispatcher(hostID: hostID)
                preferences.lastHostID = hostID
                preferences.lastDispatcherHostID = hostID
                mirrorSelection()
            },
            openSettings: {
                navigationBinding.wrappedValue.interact()
                CompanionUIActions.record(.openSettings, on: .dispatcher)
                onSettings()
            },
            newAgent: { spawnBinding.wrappedValue = .init(project: $0) },
            clearComposerFocus: { id in
                if focusBinding.wrappedValue?.id == id { focusBinding.wrappedValue = nil }
            }
        )
    }

    private func makeDispatcherHostedDebugProbes() -> CompanionDispatcherHostedDebugProbes {
        #if DEBUG
        return CompanionDispatcherHostedDebugProbes(
            layoutProbe: layoutProbe,
            contentPresenterProbe: contentPresenterProbe,
            mediaLoadProbe: mediaLoadProbe
        )
        #else
        return CompanionDispatcherHostedDebugProbes()
        #endif
    }
    private func dispatcherContent(warming: Bool = false) -> some View {
        let root = AnyView(dispatcherRoot(warming: warming))
        return stack(.dispatcher, readOnly: warming) {
            CompanionDispatcherRootBody { root }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Close Dispatcher", systemImage: "xmark", action: closeDispatcher)
                            .labelStyle(.iconOnly).dynamicTypeSize(...DynamicTypeSize.xxLarge)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                            .buttonStyle(.plain).companionToolbarSecondary()
                            .companionFloatingSurface(Circle(), interactive: true)
                            .accessibilityIdentifier("companion-dispatcher-close")
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
        }
        .accessibilityAction(.escape, closeDispatcher)
    }

    /// Home's root, built apart from the tab view's `body` so that expression stays cheap to type-check.
    private func homeRoot(split: Bool) -> some View {
        let pair: () -> Void = { navigation.interact(); onPair() }
        let settings: () -> Void = {
            navigation.interact()
            CompanionUIActions.record(.openSettings, on: .home)
            onSettings()
        }
        let newAgent: (CompanionProjectTarget, String?) -> Void = { target, hostID in
            navigation.interact()
            spawnLaunch = .init(project: target, hostID: hostID)
        }
        let path = navigation.stackPath(.home, split: split)
        return CompanionHomeView(store: store, preferences: preferences, onPair: pair, onSettings: settings,
                                 onNewAgent: newAgent, isPreview: isPreview, onInteraction: { navigation.interact() },
                                 isVisible: navigation.tab == .home, isPushed: !path.isEmpty, path: path)
    }

    private func stack<Content: View>(_ which: CompanionTab, split: Bool = false, readOnly: Bool = false, @ViewBuilder _ content: () -> Content) -> some View {
        let path = Binding(get: { readOnly ? [] : navigation.stackPath(which, split: split) }, set: { path in
            guard !readOnly, navigation.setStackPath(path, for: which, split: split, hosts: store.hosts) else { return }
            guard which == navigation.tab || navigation.tab == .dispatcher else { return }
            mirrorSelection()
            if let hostID = navigation.paths[which]?.last?.hostID { preferences.lastHostID = hostID }
        })
        return NavigationStack(path: path) {
            content().navigationDestination(for: CompanionRoute.self) { route in
                switch route {
                case .agent(let target): destination(target, visible: which == navigation.tab)
                case .project(let project):
                    CompanionProjectPage(store: store, preferences: preferences, project: project, onNewAgent: { spawnLaunch = .init(project: $0) })
                        .companionTheme(preferences.theme(forHost: project.hostID, metadata: store.hostMetadata(forHostID: project.hostID)))
                        .companionVoiceReturnInset()
                }
            }
        }
        .environment(\.companionDuoSidebarPath, split ? path : nil)
    }

    private var launchPairedIDs: Set<String>? {
        pairedHostIDs ?? (isPreview ? Set(store.hostIDs) : nil)
    }

    private func handleDispatcherLaunch() {
        guard let request = CompanionDispatcherLaunchInbox.shared.pending,
              dispatcherLaunchPrompt == nil, !externalLaunchDismissal else { return }
        let result = navigation.resolveDispatcherLaunch(pairedHostIDs: launchPairedIDs,
            restorationComplete: externalLaunchReady, restorationFailed: externalLaunchRestoreFailed, hosts: store.hosts)
        // Retain the handoff until the active presentation's onDismiss. Setting another
        // sheet immediately would consume a request behind an already-presented controller.
        guard result != .waiting else { return }
        if spawnLaunch != nil || settingsTarget != nil || detailsTarget != nil || review != nil || terminal != nil || contentPreview != nil {
            externalLaunchDismissal = true
            clearExternalLaunchPresentations()
            return
        }
        switch result {
        case .waiting: return
        case .open(let desktop): openExternalDispatcher(desktop.id)
        case .choose(let desktops): dispatcherLaunchPrompt = .init(id: request.id, desktops: desktops)
        case .unavailable: dispatcherLaunchPrompt = .init(id: request.id, desktops: [])
        }
        CompanionUIActions.record(.messageDispatcher, on: .dispatcher)
        CompanionDispatcherLaunchInbox.shared.consume(request.id)
    }

    private func resumeDispatcherLaunch() {
        externalLaunchDismissal = false
        handleDispatcherLaunch()
    }

    private func clearExternalLaunchPresentations() {
        duo.inspector = nil
        spawnLaunch = nil; settingsTarget = nil; detailsTarget = nil; review = nil; terminal = nil; contentPreview = nil
    }

    private func openExternalDispatcher(_ hostID: String) {
        // Revalidate after chooser dismissal: forgotten or withdrawn targets cannot be opened.
        guard launchPairedIDs?.contains(hostID) == true,
              let desktop = navigation.dispatcherDesktops.first(where: { $0.id == hostID }),
              let target = desktop.target else { return }
        clearExternalLaunchPresentations()
        navigation.chooseDispatcher(hostID: hostID)
        navigation.select(.dispatcher)
        preferences.lastDispatcherHostID = hostID
        preferences.lastHostID = hostID
        mirrorSelection()
        dispatcherComposerFocus = .init(id: UUID(), target: target)
    }

    private func open(_ target: CompanionTarget) {
        navigation.open(target, hosts: store.hosts, projects: store.projectEntries)
        mirrorSelection()
        preferences.lastHostID = target.hostID
    }

    private func mirrorSelection() {
        Self.mirrorSelection(navigation: navigation, store: store, preferences: preferences)
    }

    private static func mirrorSelection(navigation: CompanionNavigation, store: CompanionStore, preferences: CompanionPreferences) {
        if preferences.lastTab != navigation.tab { preferences.lastTab = navigation.tab }
        let target = navigation.visibleAgent
        if let target, store.agent(for: target) != nil { preferences.recordOpenedAgent(target) }
        if store.selection != target { store.selection = target }
        if let hostID = target?.hostID, preferences.lastHostID != hostID { preferences.lastHostID = hostID }
    }

    /// Retain each desktop’s editor state; hidden conversations unmount their transcript content.
    /// The store’s per-target reading bookmark restores the visible transcript after tab or desktop switches.
    private var dispatcherWarmupKey: String? {
        guard !navigation.isDispatcherPresented, (navigation.paths[navigation.tab] ?? []).isEmpty,
              (navigation.paths[.dispatcher] ?? []).isEmpty,
              let target = navigation.dispatcherTarget, store.agent(for: target)?.runsInTerminal == false else { return nil }
        let chrome = store.conversationChrome(for: target)
        guard chrome.isLoaded, !chrome.isLoading, !chrome.requiresResync, !chrome.hasStreamingAssistant else { return nil }
        return "\(target.hostID)/\(target.projectID)/\(target.agentID)/\(dynamicTypeSize)/\(layoutDirection)"
    }

    private func dispatcherRoot(warming: Bool = false) -> some View {

        let presented = navigation.isDispatcherPresented
        let selectedHostID = navigation.dispatcherHostID
        let isRoot = (navigation.paths[.dispatcher] ?? []).isEmpty
        let conversations = ZStack {
            ForEach(navigation.dispatcherDesktops) { desktop in
                let visible = presented && selectedHostID == desktop.id && isRoot
                VStack(spacing: 0) {
                    if let target = desktop.target, let agent = store.agent(for: target) {
                        conversation(agent, visible: visible, hasExternalLeadingControls: true, warming: warming && selectedHostID == desktop.id)
                            .environment(\.companionDispatcherFocus, .init(request: visible ? dispatcherComposerFocus : nil, handled: { id in
                                if dispatcherComposerFocus?.id == id { dispatcherComposerFocus = nil }
                            }))
                            .id(target)
                    } else {
                        CompanionDispatcherCachedView(store: store, desktop: desktop)
                            .companionVoiceReturnInset(active: !warming && visible)
                    }
                }
                .opacity(navigation.dispatcherHostID == desktop.id ? 1 : 0)
                .allowsHitTesting(visible)
                .accessibilityElement(children: .contain)
                .accessibilityHidden(!visible)
            }
        }
        let switcher = CompanionDispatcherSwitcher(desktops: navigation.dispatcherDesktops, hosts: store.hosts,
            selectedHostID: navigation.dispatcherHostID, replies: navigation.dispatcherReplies.unreadHostIDs,
            select: { hostID in
                navigation.chooseDispatcher(hostID: hostID)
                preferences.lastHostID = hostID
                preferences.lastDispatcherHostID = hostID
                mirrorSelection()
            }, openSettings: { navigation.interact(); CompanionUIActions.record(.openSettings, on: .dispatcher); onSettings() }) {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--companion-preview-dispatch-reports") {
                CompanionDispatcherPreviewReports(store: store, desktops: navigation.dispatcherDesktops, selectedHostID: navigation.dispatcherHostID)
            }
            #endif
            conversations
        }
        return switcher
        .companionTheme(preferences.theme(forHost: navigation.dispatcherHostID, hosts: store.hosts))
        .navigationTitle(navigation.dispatcherTitle(hosts: store.hosts))
        .navigationBarTitleDisplayMode(.inline)
        .companionTelemetryScreen(.dispatcher)

    }

    private func conversation(_ agent: CompanionAgent, visible: Bool? = nil, showsActions: Bool? = nil, hasExternalLeadingControls: Bool = false, warming: Bool = false) -> some View {
        let bookmark: CompanionReadingBookmark? = warming ? warmupBookmark(for: agent.id) : nil
        return VStack(spacing: 0) {
            if isPreview { CompanionPreviewLabel().padding(6).frame(maxWidth: .infinity) }
            CompanionConversationView(store: store, agent: agent, showsActions: warming || (showsActions ?? visible ?? true), isVisible: visible, isPrewarming: warming, readingBookmarkOverride: bookmark, hasExternalLeadingControls: hasExternalLeadingControls).equatable()
        }
        .companionTheme(preferences.theme(forHost: agent.id.hostID, metadata: store.hostMetadata(for: agent.id)))
    }

    private func warmupBookmark(for target: CompanionTarget) -> CompanionReadingBookmark {
        let source = store.readingBookmark(for: target)
        let copy = CompanionReadingBookmark()
        copy.position = source.position; copy.hasMounted = source.hasMounted
        return copy
    }

    @ViewBuilder private func destination(_ target: CompanionTarget, visible: Bool) -> some View {
        if let agent = store.agent(for: target) {
            conversation(agent, visible: visible, showsActions: true)
            // The composer owns the bottom edge in a chat, as in Messages.
            .toolbar(.hidden, for: .tabBar)
            .id(target)
        } else if store.isAgentLoading(target), let host = store.hostMetadata(for: target) {
            Group {
                switch host.connection {
                case .offline, .failed:
                    CompanionHostUnavailableView(store: store, host: host)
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

struct CompanionPreviewLabel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var body: some View {
        Text(dynamicTypeSize.isAccessibilitySize ? "Preview" : "UI PREVIEW · NO COMPUTER CONNECTED")
            .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityLabel("UI preview. No computer connected. Actions are disabled.")
    }
}

// MARK: - Home

/// Observes `store.hosts` in a zero-size sibling so bystander agent status ticks never rebuild
/// `CompanionRootView.body` or churn `rootActions` closures into open chats.
private struct CompanionRootHostObserver: View {
    @Bindable var store: CompanionStore
    let onRefreshPreferences: ([CompanionHost]) -> Void
    let onHostsChanged: ([CompanionHost], [CompanionHost]) -> Void

    var body: some View {
        Color.clear
            .onChange(of: store.hosts, initial: true) { _, hosts in
                onRefreshPreferences(hosts)
            }
            .onChange(of: store.hosts) { previous, hosts in
                onHostsChanged(previous, hosts)
            }
    }
}

/// Observes Dispatcher reply checkpoints and reading-bookmark follow state in a zero-size sibling
/// so Dispatcher streaming/tool updates do not rebuild `CompanionRootView.body`.
private struct CompanionRootDispatcherReplyObserver: View {
    @Bindable var store: CompanionStore
    let desktops: [CompanionDispatcherDesktop]
    let visibleHostID: String?
    let dispatcherTarget: CompanionTarget?
    let dispatcherHostID: String?
    let onUpdate: ([String: CompanionDispatcherReplyCheckpoint], String?, Bool) -> Void

    private var followsLatest: Bool {
        dispatcherTarget.map { store.readingBookmark(for: $0).followsLatest } ?? true
    }

    private var replyCache: [String: CompanionDispatcherReplyCheckpoint] {
        Dictionary(uniqueKeysWithValues: desktops.compactMap { desktop -> (String, CompanionDispatcherReplyCheckpoint)? in
            guard let target = desktop.target else { return nil }
            let chrome = store.conversationChrome(for: target)
            return chrome.isLoaded ? (desktop.id, .init(target: target, chrome: chrome)) : nil
        })
    }

    var body: some View {
        Color.clear
            .onChange(of: replyCache, initial: true) { _, cache in
                onUpdate(cache, visibleHostID, followsLatest)
            }
            .onChange(of: visibleHostID) { _, current in
                onUpdate(replyCache, current, followsLatest)
            }
            .onChange(of: followsLatest) { _, current in
                onUpdate(replyCache, visibleHostID, current)
            }
            .onChange(of: dispatcherHostID) { _, _ in
                onUpdate(replyCache, visibleHostID, followsLatest)
            }
    }
}

/// Dispatcher transcript/reply observations belong to this child, not the Root that
/// constructs Home. No state owner or alternate navigation path is introduced.
private struct CompanionDispatcherRootBody: View {
    let content: @MainActor () -> AnyView
    var body: AnyView { content() }
}

/// Needs you across every desktop, then projects in the order you choose.
struct CompanionHomeView: View {
    @Bindable var store: CompanionStore
    @Bindable var preferences: CompanionPreferences
    var onPair: () -> Void
    var onSettings: () -> Void
    var onNewAgent: (CompanionProjectTarget, String?) -> Void
    var isPreview = false
    var onInteraction: () -> Void = {}
    var isVisible = true
    var isPushed = false
    var path: [CompanionRoute] = []
    /// Stamps when a connected computer was last seen, so a test can stamp one in the past instead of waiting.
    var now: () -> Date = { Date() }
    #if DEBUG
    var hostedProjectMenu: ((CompanionLinkedProjectStateMenuItems) -> Void)? = nil
    #endif
    @State private var arranging = false
    @State private var desktopSelection: CompanionDesktopSelection = .all
    @State private var expandedOfflineHosts: Set<String> = []
    @State private var observedConnectedAt: [String: Date] = [:]
    @State private var infoProject: CompanionProjectTarget?
    @State private var projectActions = CompanionProjectActionFlow()
    @State private var finishedActionError: String?
    /// Recent peers keep their order for the entire Home tab session, including pushed routes.
    @State private var hold: CompanionListHold?
    @State private var heldScope: CompanionDesktopSelection = .all
    @State private var heldSort: CompanionProjectSort = .recent
    @State private var holdGeneration: UInt64 = 0
    @StateObject private var renderSession = CompanionHomeRenderSession()
    fileprivate var display: CompanionHomeRenderSnapshot? { renderSession.snapshot }
    private var frozenInputs: CompanionHomeRenderSnapshot? { display }
    @State private var arrangingEntries: [CompanionProjectEntry] = []
    @Environment(\.companionPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.companionTerminal) private var terminal
    @Environment(\.companionAgentSettings) private var agentSettings
    @Environment(\.companionAgentWake) private var agentWake
    @Environment(\.companionOpenAgent) private var openAgent
    @Environment(\.companionOpenReview) private var openReview
    @Environment(\.scenePhase) private var scenePhase

    private var renderHosts: [CompanionHost] { display?.hosts ?? store.hosts }
    private var renderCatalog: CompanionProjectCatalog { display?.catalog ?? store.projectCatalog }
    private func renderState(_ target: CompanionProjectTarget) -> CompanionProjectState? {
        if let display { return display.states[target]?.state }
        return store.sharedProjectState(target)
    }

    private var scope: CompanionHomeScope {
        #if DEBUG
        CompanionHomeBuildProbe.record?(.scope)
        #endif
        return .init(hosts: renderHosts, selectedHostID: desktopSelection.hostID)
    }
    private var scopedHosts: [CompanionHost] { scope.hosts }
    /// Agents of a desktop that was never reached drop out of the list. One seen before keeps its place with its cached
    /// catalog, labelled offline, so projects don't vanish when a long reconnect settles.
    fileprivate static func isListed(_ host: CompanionHost) -> Bool {
        switch host.connection {
        case .offline: keepsOfflineCatalog(host)
        case .failed: false
        default: true
        }
    }
    fileprivate static func keepsOfflineCatalog(_ host: CompanionHost) -> Bool {
        host.connection == .offline && host.lastSeen != nil && host.hasLoadedCatalog
    }

    var body: some View {
        #if DEBUG
        let _ = CompanionHomeBuildProbe.record?(.owner)
        #endif
        // Freeze synchronously before constructing any pushed List content; no onChange gap.
        let _ = renderSession.prepare(visible: isVisible, pushed: isPushed, store: store, preferences: preferences) {
            makeFrozenBox()
        }
        // A concrete owner keeps pending Home sheets alive across content removal.
        VStack(spacing: 0) {
            if isVisible {
                let box = renderSession.boxForCurrentPass(store: store, preferences: preferences) {
                    makeLiveBox()
                }
                let renderedScope = box.desktopSelectionValue
                let renderedSort = box.projectSort
                let renderedGeneration = holdGeneration
                CompanionHomeContent(box: box)
                    // Environment readers belong ABOVE the equality boundary. They cannot leave
                    // live Store dependencies registered on the frozen content or its rows.
                    .modifier(CompanionHomeFrozenInputs(box: box))
                    .tint(Color(box.palette.tint))
                    .foregroundStyle(Color(box.palette.label))
                    .onChange(of: box.layoutHold, initial: true) { _, current in
                        if !isPushed && scenePhase == .active && preferences.projectSort == .recent {
                            setHold(current, scope: renderedScope, sort: renderedSort, generation: renderedGeneration)
                        }
                    }
                    .onChange(of: !isPushed && scenePhase == .active && hold == nil, initial: true) { _, needsSnapshot in
                        if needsSnapshot && preferences.projectSort == .recent {
                            setHold(box.layoutHold, scope: renderedScope, sort: renderedSort, generation: renderedGeneration)
                        }
                    }
                    .onAppear {
                        observeConnectedHosts(box.renderHosts)
                        expandedOfflineHosts.formIntersection(Set(box.renderHosts.map(\.id)))
                        #if DEBUG
                        CompanionHomeBuildProbe.state?($desktopSelection)
                        #endif
                    }
                    .onChange(of: box.renderHosts) { _, hosts in
                        observeConnectedHosts(hosts)
                        expandedOfflineHosts.formIntersection(Set(hosts.map(\.id)))
                    }
            }
            else { Color.clear }
        }
        .onChange(of: isVisible, initial: true) { _, visible in
            if !visible { hold = nil; holdGeneration &+= 1 }
            #if DEBUG
            CompanionHomeBuildProbe.visibility?(visible)
            #endif
        }
        .onChange(of: path) { previous, next in store.homeStackChanged(from: previous, to: next) }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .background { hold = nil; holdGeneration &+= 1 }
            #if DEBUG
            CompanionHomeBuildProbe.phase?(phase)
            #endif
        }
        .onChange(of: desktopSelection) { _, _ in hold = nil; holdGeneration &+= 1 }
        .onChange(of: preferences.projectSort) { _, _ in hold = nil; holdGeneration &+= 1 }
        .navigationTitle("Clubhouse")
        .companionNoticeAlert("Couldn't change the project", .projectState, store: store,
                              when: isVisible && !isPushed && frozenInputs == nil)
        .toolbar { homeToolbar }
        .sheet(isPresented: $arranging) {
            CompanionArrangeProjectsView(preferences: preferences, entries: arrangingEntries)
        }
        .sheet(item: $infoProject) { target in
            CompanionProjectInfoSheet(store: store, project: target)
        }
        .modifier(CompanionProjectActionSheets(store: store, flow: $projectActions, screen: .home))
    }

    private func makeFrozenBox() -> CompanionHomeRenderBox {
        let snapshot = makeFrozenInputs()
        let live = CompanionHomeFrozenActions(settings: agentSettings, wake: agentWake, terminal: terminal,
                                              openAgent: openAgent, openReview: openReview)
        let frozenActions = live.capturingDisplay(snapshot, store: store)
        let values = CompanionHomeContentValues(snapshot: snapshot)
        let layoutHold = snapshot.layout.hold
        return CompanionHomeRenderBox(
            store: store,
            preferences: preferences,
            isPreview: isPreview,
            isFrozen: true,
            snapshot: snapshot,
            values: values,
            layout: snapshot.layout,
            layoutHold: layoutHold,
            desktopSelectionValue: desktopSelection,
            rowContext: snapshot.rowContext,
            palette: snapshot.palette,
            dynamicTypeSize: dynamicTypeSize,
            reduceMotion: reduceMotion,
            projectSort: preferences.projectSort,
            idleExpanded: preferences.idleExpanded,
            expandedOfflineHosts: expandedOfflineHosts,
            observedConnectedAt: observedConnectedAt,
            finishedActionError: finishedActionError,
            frozenActions: frozenActions,
            liveTerminal: nil,
            contentActions: makeContentActions(layoutHold: layoutHold)
        )
    }

    private func makeLiveBox() -> CompanionHomeRenderBox {
        let currentLayout = layout
        let layoutHold = currentLayout.hold
        let values = makeContentValues(layout: currentLayout)
        let currentScope = CompanionHomeScope(hosts: values.hosts, selectedHostID: desktopSelection.hostID)
        let rowContext = CompanionAgentRowContext(
            hostNames: Dictionary(values.hosts.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }),
            impliedHostID: currentScope.impliedHostID,
            projectAccessDefaults: store.projectAccessDefaults,
            agentAccessDefaults: store.agentAccessDefaults
        )
        return CompanionHomeRenderBox(
            store: store,
            preferences: preferences,
            isPreview: isPreview,
            isFrozen: false,
            snapshot: nil,
            values: values,
            layout: currentLayout,
            layoutHold: layoutHold,
            desktopSelectionValue: desktopSelection,
            rowContext: rowContext,
            palette: palette,
            dynamicTypeSize: dynamicTypeSize,
            reduceMotion: reduceMotion,
            projectSort: preferences.projectSort,
            idleExpanded: preferences.idleExpanded,
            expandedOfflineHosts: expandedOfflineHosts,
            observedConnectedAt: observedConnectedAt,
            finishedActionError: finishedActionError,
            frozenActions: nil,
            liveTerminal: terminal,
            contentActions: makeContentActions(layoutHold: layoutHold)
        )
    }

    private func makeContentActions(layoutHold: CompanionListHold) -> CompanionHomeContentActions {
        // Capture only independent @State bindings and local values — never `self` — so the
        // frozen box held by `renderSession` cannot form a retain cycle back to `renderSession`.
        let store = self.store
        let preferences = self.preferences
        let onPair = self.onPair
        let onNewAgent = self.onNewAgent
        let onInteraction = self.onInteraction
        let reduceMotion = self.reduceMotion
        let terminal = self.terminal
        let desktopSelectionBinding = $desktopSelection
        let expandedOfflineHostsBinding = $expandedOfflineHosts
        let finishedActionErrorBinding = $finishedActionError
        let arrangingBinding = $arranging
        let arrangingEntriesBinding = $arrangingEntries
        let infoProjectBinding = $infoProject
        let projectActionsBinding = $projectActions
        let holdBinding = $hold
        let heldScopeBinding = $heldScope
        let heldSortBinding = $heldSort
        let holdGenerationBinding = $holdGeneration
        let renderedScope = desktopSelection
        let renderedSort = preferences.projectSort
        let renderedGeneration = holdGeneration
        var actions = CompanionHomeContentActions(
            desktopSelection: desktopSelectionBinding,
            onPair: onPair,
            onNewAgent: onNewAgent,
            onInteraction: onInteraction,
            onToggleOfflineHost: { hostID in
                withAnimation(reduceMotion ? nil : .snappy) {
                    if expandedOfflineHostsBinding.wrappedValue.contains(hostID) {
                        expandedOfflineHostsBinding.wrappedValue.remove(hostID)
                    } else {
                        expandedOfflineHostsBinding.wrappedValue.insert(hostID)
                    }
                }
            },
            onDismissFinished: { run in
                finishedActionErrorBinding.wrappedValue = nil
                Task {
                    await store.dismissFinished(run.target)
                    finishedActionErrorBinding.wrappedValue = store.notices[.finished]
                }
            },
            onClearFinished: { targets in
                finishedActionErrorBinding.wrappedValue = nil
                Task {
                    var firstError: String?
                    for target in targets {
                        await store.clearFinished(in: target)
                        if firstError == nil { firstError = store.notices[.finished] }
                    }
                    finishedActionErrorBinding.wrappedValue = firstError
                }
            },
            onArrangeProjects: {
                arrangingEntriesBinding.wrappedValue = Self.orderedProjects(
                    store: store,
                    preferences: preferences,
                    desktopSelection: desktopSelectionBinding.wrappedValue
                )
                arrangingBinding.wrappedValue = true
            },
            onShowProjectInfo: { target in
                infoProjectBinding.wrappedValue = target
            },
            onProjectAction: { action, entry in
                projectActionsBinding.wrappedValue.begin(
                    action,
                    entry: entry,
                    selection: desktopSelectionBinding.wrappedValue,
                    store: store,
                    terminal: terminal
                )
            },
            onScrollPhaseChange: { phase in
                if phase == .interacting { onInteraction() }
                if preferences.projectSort != .recent {
                    if phase == .idle {
                        withAnimation(reduceMotion ? nil : .snappy) { holdBinding.wrappedValue = nil }
                    } else if holdBinding.wrappedValue == nil {
                        guard renderedGeneration == holdGenerationBinding.wrappedValue,
                              renderedScope == desktopSelectionBinding.wrappedValue,
                              renderedSort == preferences.projectSort else { return }
                        heldScopeBinding.wrappedValue = renderedScope
                        heldSortBinding.wrappedValue = renderedSort
                        if holdBinding.wrappedValue != layoutHold { holdBinding.wrappedValue = layoutHold }
                    }
                }
            }
        )
        #if DEBUG
        actions.hostedProjectMenu = self.hostedProjectMenu
        #endif
        return actions
    }

    @ToolbarContentBuilder private var homeToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Settings", systemImage: "gearshape", action: onSettings)
                .companionToolbarSecondary()
                .companionDuoToolbarTarget()
        }
        .companionDuoToolbarBackground()
        ToolbarItem(placement: .topBarTrailing) {
            CompanionDuoNewAgentButton {
                // Existing launch semantics; no unrelated action-authority changes in this PR.
                let current = layout
                if let entry = (current.projects + current.idle).map(\.entry).first(where: \.canSpawn) {
                    onNewAgent(entry.id, scope.selectedHostID)
                }
            }
            .disabled(!isVisible || isPushed || !scopedHosts.contains { $0.connection.canOperate && $0.canControl && !$0.projects.isEmpty })
            .keyboardShortcut("n", modifiers: .command)
        }
        .companionDuoToolbarBackground()
    }

    private func renderCanWake(_ member: CompanionProjectMember) -> Bool {
        if let display { return display.wakeProjects.contains(member.id) }
        return CompanionProjectMachineAction.wake.isAvailable(member, store: store, terminal: terminal)
    }

    /// Build once in the owner. Deferred List/ForEach closures never establish live
    /// catalog/state subscriptions that can survive the transition to a frozen backdrop.
    /// Conversation-dependent menu/activity inputs stay in their live leaf bodies,
    /// or are captured once by makeFrozenInputs. Never subscribe this owner to chats.
    private func makeContentValues(layout: CompanionHomeLayout) -> CompanionHomeContentValues {
        if let display { return .init(snapshot: display) }
        #if DEBUG
        CompanionHomeBuildProbe.record?(.contentInputs)
        #endif
        let hosts = store.hosts, catalog = store.projectCatalog
        let attention = store.homeAttentionItems()
        let shown = layout.projects + (preferences.idleExpanded ? layout.idle : [])
        var finished: [CompanionProjectTarget: [CompanionFinishedRun]] = [:]
        var states: [CompanionProjectTarget: CompanionProjectMenuDisplay] = [:]
        var linked: [String: CompanionProjectMenuDisplay] = [:]
        var activity: [CompanionProjectTarget: Date] = [:]
        // The closed idle footer still needs the shared-state presence, but not agent predicates or menus.
        for group in layout.projects + layout.idle {
            for member in group.entry.members { states[member.id] = .init(state: store.sharedProjectState(member.id)) }
        }
        for group in shown {
            let entry = group.entry, full = catalog.entry(containing: group.id) ?? group.entry
            linked[entry.orderKey] = .init(state: store.linkedProjectState(full),
                canChange: store.canChangeLinkedProjectState(full), connectionHint: store.linkedProjectStateConnectionHint(full))
            for member in entry.members {
                finished[member.id] = store.finished(in: member.id)
                activity[member.id] = projectActivity(member.id)
            }
        }
        return .init(hosts: hosts, catalog: catalog, attention: attention,
            finished: finished, finishedError: store.notices[.finished], states: states, linkedStates: linked,
            projectActivity: activity)
    }

    /// Capture only on entering a pushed route, never on a streamed chunk. No commands/authority are cached.
    private func makeFrozenInputs() -> CompanionHomeRenderSnapshot {
        #if DEBUG
        CompanionHomeBuildProbe.record?(.snapshot)
        #endif
        let layout = layout, scoped = scope
        let values = makeContentValues(layout: layout)
        let hosts = values.hosts, catalog = values.catalog
        let attention = values.attention.filter { scoped.contains($0.agent.id) }
        let shown = layout.projects + (preferences.idleExpanded ? layout.idle : [])
        var terminals: [CompanionTerminalScope: CompanionTerminalAvailability] = [:]
        var wakeProjects: Set<CompanionProjectTarget> = []
        var dispatcherActivity: [CompanionTarget: CompanionCapturedActivity] = [:]
        // History and permission predicates are read only at this push-time snapshot,
        // never by the live owner's display projection. Execution still resolves live.
        for host in hosts {
            if let agent = host.dispatcherAgent { dispatcherActivity[agent.id] = .init(date: store.lastActivity(of: agent)) }
        }
        for group in shown {
            for member in group.entry.members {
                terminals[.project(member.id)] = terminal?.availability(.project(member.id)) ?? .hidden
                if renderCanWake(member) { wakeProjects.insert(member.id) }
            }
        }
        var rowAgents: [CompanionTarget: CompanionAgent] = [:]
        for group in shown {
            let key = "quiet:" + Self.quietKey(group)
            let rows = group.tree.active + (preferences.expandedFolds.contains(key) ? group.tree.sleeping + group.tree.finishedQuick : [])
            for row in group.tree.visible(rows, collapsed: preferences.collapsedAgents(in: rows)) { rowAgents[row.id] = row.agent }
        }
        for item in attention { rowAgents[item.agent.id] = item.agent }
        for host in scoped.hosts where Self.isListed(host) && host.dispatcher?.isVisible == true {
            if let agent = host.dispatcherAgent { rowAgents[agent.id] = agent }
        }
        var settings: Set<CompanionTarget> = []
        var wake: [CompanionTarget: [CompanionWakeChoice]] = [:]
        // Only rows actually represented in this scope/layout/open folds get per-agent Store predicates.
        for agent in rowAgents.values {
            if agentSettings?.canOpen(agent.id) == true { settings.insert(agent.id) }
            wake[agent.id] = agentWake?.choices(agent.id) ?? []
            terminals[.agentShell(agent.id)] = terminal?.availability(.agentShell(agent.id)) ?? .hidden
        }
        #if DEBUG
        CompanionHomeBuildProbe.snapshotAgents?(rowAgents.count)
        #endif
        return .init(hosts: hosts, palette: palette,
            helperLabels: Dictionary(hosts.map { ($0.id, $0.helperRoutingLabels) }, uniquingKeysWith: { first, _ in first }),
            catalog: catalog, layout: layout, attention: attention,
            rowContext: .init(hostNames: Dictionary(hosts.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }),
                impliedHostID: scoped.impliedHostID, projectAccessDefaults: store.projectAccessDefaults, agentAccessDefaults: store.agentAccessDefaults),
            finished: values.finished, finishedError: values.finishedError, states: values.states, linkedStates: values.linkedStates,
            projectActivity: values.projectActivity, dispatcherActivity: dispatcherActivity, agents: Set(hosts.flatMap(\.allAgents).map(\.id)),
            settings: settings, wake: wake, terminal: terminals, wakeProjects: wakeProjects)
    }

    private func setHold(_ next: CompanionListHold, scope: CompanionDesktopSelection, sort: CompanionProjectSort, generation: UInt64) {
        // A callback from the previous render must not relabel its old ordering as a new session.
        guard generation == holdGeneration, scope == desktopSelection, sort == preferences.projectSort else { return }
        heldScope = scope
        heldSort = sort
        if hold != next { hold = next }
    }

    private static func quietKey(_ group: CompanionProjectGroup) -> String {
        group.entry.isLinked ? group.entry.orderKey : "\(group.entry.host.id)-\(group.entry.project.id)"
    }

    private var listedEntries: [CompanionProjectEntry] { scope.projects(renderCatalog.entries).filter { scope.selectedHostID != nil || $0.members.contains { Self.isListed($0.host) } } }

    private static func orderedProjects(store: CompanionStore, preferences: CompanionPreferences,
                                        desktopSelection: CompanionDesktopSelection) -> [CompanionProjectEntry] {
        let hosts = store.hosts
        let scope = CompanionHomeScope(hosts: hosts, selectedHostID: desktopSelection.hostID)
        let listed = scope.projects(store.projectCatalog.entries).filter {
            scope.selectedHostID != nil || $0.members.contains { isListed($0.host) }
        }
        func activity(_ target: CompanionProjectTarget) -> Date? {
            let marked = store.sharedProjectState(target)?.lastActivity
            let agents = hosts.first { $0.id == target.hostID }?.projects.first { $0.id == target.projectID }?.agents ?? []
            return ([marked] + agents.flatMap { [$0.lastActivity, $0.turnStartedAt] })
                .compactMap { $0 }.filter { $0.timeIntervalSinceReferenceDate.isFinite }.max()
        }
        return preferences.projectSort == .recent
            ? CompanionHomeProjectActivity.ordered(listed, recordedProjectActivity: activity)
            : CompanionProjectOrdering.ordered(listed, sort: preferences.projectSort,
                                               customOrder: preferences.projectOrder, lastActivity: activity)
    }

    /// Recorded catalog and turn activity, plus the project's own from its desktop.
    private func projectActivity(_ target: CompanionProjectTarget) -> Date? {
        if let display { return display.projectActivity[target] }
        let marked = renderState(target)?.lastActivity
        let agents = renderHosts.first { $0.id == target.hostID }?.projects.first { $0.id == target.projectID }?.agents ?? []
        // Recorded catalog/turn times are stable between reports; per-tool chat timestamps churn.
        return ([marked] + agents.flatMap { [$0.lastActivity, $0.turnStartedAt] })
            .compactMap { $0 }.filter { $0.timeIntervalSinceReferenceDate.isFinite }.max()
    }

    private var layout: CompanionHomeLayout {
        if let display { return display.layout }
        #if DEBUG
        CompanionHomeBuildProbe.record?(.layout)
        #endif
        return CompanionHomeLayout.build(listedEntries, sort: preferences.projectSort, customOrder: preferences.projectOrder,
                                  hold: heldScope == desktopSelection && heldSort == preferences.projectSort ? hold : nil, shared: renderState,
                                  projectActivity: projectActivity, agentActivity: store.lastActivity(of:))
    }

    private func observeConnectedHosts(_ hosts: [CompanionHost]) {
        let present = Set(hosts.map(\.id))
        observedConnectedAt = observedConnectedAt.filter { present.contains($0.key) }
        for host in hosts where host.connection.canOperate { observedConnectedAt[host.id] = now() }
    }
}

/// On a push install one pointer-identical `CompanionHomeRenderBox` held by `renderSession`.
/// Because `box` is the only stored input (and no `@Environment`/`@Bindable`/`@State` is read here),
/// SwiftUI's bitwise identity check skips `body` across ancestor updates without relying on `.equatable()`.
private struct CompanionHomeContent: View {
    let box: CompanionHomeRenderBox

    private var store: CompanionStore { box.store }
    private var preferences: CompanionPreferences { box.preferences }
    private var display: CompanionHomeRenderSnapshot? { box.snapshot }
    private var values: CompanionHomeContentValues { box.values }
    private var layout: CompanionHomeLayout { box.layout }
    private var palette: CompanionPalette { box.palette }
    private var dynamicTypeSize: DynamicTypeSize { box.dynamicTypeSize }
    private var reduceMotion: Bool { box.reduceMotion }
    private var renderHosts: [CompanionHost] { box.renderHosts }
    private var renderCatalog: CompanionProjectCatalog { display?.catalog ?? values.catalog }

    private func renderFinished(_ target: CompanionProjectTarget) -> [CompanionFinishedRun] {
        if let display { return display.finished[target] ?? [] }
        return values.finished[target] ?? []
    }

    private func renderState(_ target: CompanionProjectTarget) -> CompanionProjectState? {
        if let display { return display.states[target]?.state }
        return values.states[target]?.state
    }

    private func renderLinked(_ entry: CompanionProjectEntry) -> CompanionProjectState? {
        if let display { return display.linkedStates[entry.orderKey]?.state }
        return values.linkedStates[entry.orderKey]?.state
    }

    private func renderHasAgent(_ target: CompanionTarget) -> Bool {
        if let display { return display.agents.contains(target) }
        return values.hosts.contains { $0.allAgents.contains { $0.id == target } }
    }

    private func renderCanWake(_ member: CompanionProjectMember) -> Bool {
        if let display { return display.wakeProjects.contains(member.id) }
        return CompanionProjectMachineAction.wake.isAvailable(member, store: store, terminal: box.liveTerminal)
    }

    private func renderTerminal(_ target: CompanionTerminalScope) -> CompanionTerminalAvailability {
        if let display { return display.terminal[target] ?? .hidden }
        return box.liveTerminal?.availability(target) ?? .hidden
    }

    private var scope: CompanionHomeScope {
        #if DEBUG
        CompanionHomeBuildProbe.record?(.scope)
        #endif
        return .init(hosts: renderHosts, selectedHostID: box.desktopSelectionValue.hostID)
    }

    private var scopedHosts: [CompanionHost] { scope.hosts }

    private var scopedAttention: [CompanionAttentionItem] {
        #if DEBUG
        CompanionHomeBuildProbe.record?(.attention)
        #endif
        return (display?.attention ?? values.attention).filter { scope.contains($0.agent.id) }
    }

    private var multipleHosts: Bool { scope.showsHostTags }
    private var presentationHosts: [CompanionHost] { scopedHosts.map(presentationHost) }

    private func presentationHost(_ host: CompanionHost) -> CompanionHost {
        guard renderHosts.count == 1 else { return host }
        var display = host
        display.name = "This computer"
        return display
    }

    private func machineLabel(_ entry: CompanionProjectEntry, _ member: CompanionProjectMember) -> String {
        renderHosts.count == 1 ? member.project.name : entry.label(for: member)
    }

    private func linkedQuiet(_ entry: CompanionProjectEntry) -> CompanionHomeLinkedRows {
        #if DEBUG
        CompanionHomeBuildProbe.record?(.quiet)
        #endif
        return .init(entry: entry, finished: renderFinished)
    }

    var body: some View {
        #if DEBUG
        let _ = CompanionHomeBuildProbe.record?(.content)
        let _ = CompanionHomeBuildProbe.renderedSort?(box.projectSort)
        let _ = CompanionHomeBuildProbe.projection?(layout)
        let _ = CompanionHomeBuildProbe.frozen?(box.isFrozen)
        let _ = CompanionHomeBuildProbe.frame?(box.isFrozen, CompanionConnectionNotice(hosts: presentationHosts).title)
        #endif
        return List {
            if !renderHosts.isEmpty {
                summary
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("home-summary")
                    .accessibilityAddTraits(.isHeader)
            }
            // Keep the scope owner mounted when the visible chip row disappears;
            // removing a selected desktop must restore All before filtering Home.
            CompanionDesktopChips(hosts: renderHosts, selection: box.contentActions.desktopSelection, onSelect: box.contentActions.onInteraction)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            if box.isPreview { CompanionPreviewLabel().listRowBackground(Color.clear) }
            if renderHosts.isEmpty {
                ContentUnavailableView {
                    Label("Pair a computer", systemImage: "laptopcomputer")
                } description: {
                    Text("Open Clubhouse on your computer, then go to Settings → Annex to pair this device.")
                } actions: {
                    Button("Pair a computer", action: box.contentActions.onPair).buttonStyle(.glassProminent).companionProminentLabel().controlSize(.large)
                }
                .listRowBackground(Color.clear)
            } else {
                // Notices get their own section and the card ground, so they're a rounded card like their
                // neighbours. Sharing the summary/chip rows' section made them middle rows with square corners.
                let linkErrorHosts = scopedHosts.filter { $0.canControl && $0.projectLinksError != nil }
                let updateHosts = scopedHosts.filter(\.hasAppUpdateAffordance)
                if !linkErrorHosts.isEmpty || !updateHosts.isEmpty {
                    Section {
                        ForEach(linkErrorHosts) { host in
                            Label(host.projectLinksError ?? "", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(Color(palette.warning))
                                .listRowBackground(CompanionCardBackground())
                        }
                        ForEach(updateHosts) { host in
                            CompanionAppUpdateLink(store: store, host: presentationHost(host))
                                .listRowBackground(CompanionCardBackground())
                        }
                    }
                }
                if CompanionConnectionNotice(hosts: scopedHosts).isVisible {
                    CompanionDesktopConnectionBanner(store: store, identifierPrefix: "home", presentationHosts: presentationHosts, capturedHosts: renderHosts)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                }
                needsYou
                dispatchers
                projects(layout)
                if let error = box.finishedActionError ?? (display != nil ? display?.finishedError : values.finishedError) {
                    CompanionNoticeLabel(error, style: .warning)
                        .accessibilityIdentifier("home-finished-error")
                }
            }
        }
        .companionListStyle()
        .companionTelemetryScreen(.home)
        #if DEBUG
        .environment(\.companionHomeBuildCounting, true)
        #endif
        .onScrollPhaseChange { _, phase in
            box.contentActions.onScrollPhaseChange(phase)
        }
        .animation(reduceMotion ? nil : .snappy, value: box.layoutHold)
    }

    /// The first scrolling content row: the native title slot cannot fit the full summary at XXXL.
    private var summary: Text {
        let counts = CompanionHomeSummary(hosts: scopedHosts, needsYou: scopedAttention.count)
        let connection = CompanionHomeSummary(hosts: renderHosts, needsYou: 0).connectionLabel
        let workingDot = Text("●").font(.caption2).foregroundColor(Color(palette.success))
        let attentionDot = Text("●").font(.caption2).foregroundColor(Color(palette.warning))
        let working = Text(counts.workingLabel).foregroundColor(Color(palette.secondaryLabel))
        let attention = Text(counts.attentionLabel).foregroundColor(Color(palette.secondaryLabel))
        let separator = dynamicTypeSize.isAccessibilitySize ? "\n" : " · "
        let live = Text("\(workingDot) \(working)\(separator)\(attentionDot) \(attention)")
        let quietDot = Text("●").font(.caption2).foregroundColor(Color(palette.secondaryLabel))
        let status = counts.isFreshening
            ? Text("\(live)\(separator)\(quietDot) \(Text(CompanionHomeSummary.fresheningLabel).foregroundColor(Color(palette.secondaryLabel)))") : live
        let text = connection.map {
            Text("\(status)\n\(Text($0).foregroundColor(Color(palette.secondaryLabel)))")
        } ?? status
        return text.font(.subheadline).accessibilityLabel(([counts.workingLabel, counts.attentionLabel] + [counts.isFreshening ? CompanionHomeSummary.fresheningLabel : nil, connection].compactMap { $0 }).joined(separator: ", "))
    }

    @ViewBuilder private var needsYou: some View {
        let items = scopedAttention
        Section {
            if items.isEmpty {
                Label("Nothing needs you right now.", systemImage: "checkmark.circle")
                    .foregroundStyle(Color(palette.secondaryLabel))
                    .listRowBackground(CompanionCardBackground())
            }
            ForEach(items) { item in
                CompanionAgentLink(value: item.agent.id) {
                    CompanionAgentListRow(agent: item.agent, hostTag: multipleHosts ? item.hostName : nil, detail: item.detail)
                }
                .accessibilityIdentifier("agent-\(item.agent.id.hostID)-\(item.agent.id.agentID)")
                .modifier(CompanionAgentMenu(target: item.agent.id))
                .listRowBackground(CompanionCardBackground())
            }
        } header: {
            HStack {
                Text("Needs you").font(.title3.bold()).foregroundStyle(Color(palette.label))
                Spacer()
                CompanionReviewButton(needsYouOnly: false)
            }
            .textCase(nil)
        }
    }

    /// Each listed desktop's Dispatcher while it's on: a pinned row above the projects, as on the desktop's sidebar.
    @ViewBuilder private var dispatchers: some View {
        let shown = scopedHosts.filter { CompanionHomeView.isListed($0) && $0.dispatcher?.isVisible == true }
        if !shown.isEmpty {
            Section {
                ForEach(shown) { host in
                    dispatcherRow(for: host)
                }
            }
        }
    }

    private func dispatcherRow(for host: CompanionHost) -> some View {
        let hostTag: String? = multipleHosts ? host.name : nil
        let activity: CompanionCapturedActivity? = host.dispatcherAgent.flatMap { display?.dispatcherActivity[$0.id] }
        let openAgent: CompanionOpenAgentAction? = display == nil ? nil : box.frozenActions?.openAgent
        return CompanionDispatcherRow(store: store, host: host, hostTag: hostTag,
                               capturedActivity: activity, capturedOpenAgent: openAgent)
            .listRowBackground(CompanionCardBackground())
    }

    @ViewBuilder private func projects(_ layout: CompanionHomeLayout) -> some View {
        let parentLines = CompanionAgentTree.parentLines(hosts: renderHosts)
        Section {
        } header: {
            VStack(alignment: .leading, spacing: 8) {
                if dynamicTypeSize.isAccessibilitySize {
                    Text("Projects").font(.title3.bold()).foregroundStyle(Color(palette.label))
                    projectSortMenu
                } else {
                    HStack {
                        Text("Projects").font(.title3.bold()).foregroundStyle(Color(palette.label))
                        Spacer()
                        projectSortMenu
                    }
                }
            }
            .textCase(nil)
        }
        ForEach(layout.projects) { group in projectSection(group, parentLines: parentLines) }
        if !layout.idle.isEmpty {
            Section {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy) { preferences.idleExpanded.toggle() }
                } label: {
                    CompanionFoldLabel(text: "\(layout.idle.count) idle project\(layout.idle.count == 1 ? "" : "s")", isOpen: box.idleExpanded)
                }
                .accessibilityIdentifier("idle-projects-fold")
                .listRowBackground(CompanionCardBackground())
            } footer: {
                if box.idleExpanded { EmptyView() } else {
                    Text(idleFooter(layout.idle))
                }
            }
            if box.idleExpanded { ForEach(layout.idle) { group in projectSection(group, parentLines: parentLines) } }
        }
    }

    private var projectSortMenu: some View {
        Menu {
            Picker("Sort projects", selection: Binding(get: { box.projectSort }, set: { preferences.projectSort = $0 })) {
                ForEach(CompanionProjectSort.allCases) { Text($0.label).tag($0) }
            }
            if box.projectSort == .custom {
                Button("Arrange projects…", systemImage: "line.3.horizontal") { box.contentActions.onArrangeProjects() }
            }
        } label: {
            CompanionAccessoryLabel(title: box.projectSort.label, isMenu: true)
        }
        .accessibilityLabel("Sort projects, \(box.projectSort.label)")
        .accessibilityIdentifier("project-sort-menu")
    }

    private func projectSection(_ group: CompanionProjectGroup, parentLines: [CompanionTarget: String]) -> some View {
        let entry = group.entry
        let projectID = "\(entry.host.id)-\(entry.project.id)"
        return Section {
            projectHeader(group)
                .buttonStyle(.borderless)
                .navigationLinkIndicatorVisibility(.hidden)
                .listRowSeparator(.hidden)
                .listRowBackground(CompanionCardBackground())
            if entry.isLinked {
                CompanionHomeLinkedProjectRows(group: group, quiet: linkedQuiet(entry),
                    preferences: preferences, parentLines: parentLines,
                    onDismissFinished: box.contentActions.onDismissFinished,
                    onClearFinished: box.contentActions.onClearFinished,
                    canOpenFinished: { renderHasAgent($0) })
                ForEach(entry.members.filter { !$0.host.showsCurrentWork }) { member in
                    offlineMember(entry, member)
                }
            } else if entry.host.showsCurrentWork {
                projectRows(tree: group.tree, projectID: projectID, target: entry.id, isLoaded: entry.host.hasLoadedCatalog, parentLines: parentLines)
            } else if CompanionHomeView.keepsOfflineCatalog(entry.host), let member = entry.members.first {
                offlineMember(entry, member)
            } else {
                Text("Agents appear when this computer reconnects.")
                    .foregroundStyle(Color(palette.secondaryLabel))
                    .fixedSize(horizontal: false, vertical: true)
                    .listRowBackground(CompanionCardBackground())
                    .accessibilityIdentifier("home-project-unavailable-\(projectID)")
            }
        }
    }

    private func projectHeader(_ group: CompanionProjectGroup) -> some View {
        #if DEBUG
        CompanionHomeBuildProbe.record?(.header)
        #endif
        let entry = group.entry
        #if DEBUG
        // Hosted coverage observes the same pure production value factory; native Menu
        // bodies are lazy. No additional work unless this explicit test observer is set.
        if box.contentActions.hostedProjectMenu != nil { _ = sharedLinkedStateMenu(renderCatalog.entry(containing: entry.id) ?? entry, isIdle: group.isIdle) }
        #endif
        let projectID = "\(entry.host.id)-\(entry.project.id)"
        // Bound the Debug builder's generic value storage. Reuse one erased menu for
        // all three gesture targets and both accessibility action surfaces.
        let menu = CompanionHomeProjectHeaderMenu { AnyView(projectContextMenuItems(group)) }
        let headerLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(spacing: 6))
        return headerLayout {
            projectHeaderTitle(group, menu: menu)
            projectHeaderActions(group, menu: menu)
        }
        .font(.subheadline.weight(.semibold))
        .textCase(nil)
        .opacity(group.isIdle ? 0.7 : 1)
        .contentShape(Rectangle())
        .contextMenu { menu }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("project-\(projectID)")
    }

    private func projectHeaderTitle(_ group: CompanionProjectGroup, menu: CompanionHomeProjectHeaderMenu) -> AnyView {
        let entry = group.entry
        return AnyView(HStack(spacing: 6) {
            CompanionProjectBadge(project: entry.project)
                .overlay(alignment: .bottomTrailing) {
                    if let state = group.liveStatus {
                        Circle().fill(Color(state.dot.color(in: palette))).frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                    }
                }
            projectLink(entry)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contextMenu { menu }
                .accessibilityActions { menu }
                .accessibilityLabel("Open \(entry.project.name)")
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("open-project-\(entry.host.id)-\(entry.project.id)")
            if group.isPinned {
                Image(systemName: "pin.fill").font(.caption2).foregroundStyle(Color(palette.secondaryLabel))
                    .accessibilityLabel("Pinned")
            }
        })
    }

    /// A project's name opens its page (#158).
    private func projectLink(_ entry: CompanionProjectEntry) -> some View {
        NavigationLink(value: CompanionRoute.project(entry.id)) {
            HStack(spacing: 4) {
                Text(entry.project.name).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.right").font(.caption2.weight(.bold)).foregroundStyle(Color(palette.secondaryLabel))
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func projectHeaderActions(_ group: CompanionProjectGroup, menu: CompanionHomeProjectHeaderMenu) -> AnyView {
        let entry = group.entry
        let projectID = "\(entry.host.id)-\(entry.project.id)"
        return AnyView(HStack(spacing: 6) {
            if entry.isLinked {
                let count = Set(entry.members.map(\.host.id)).count
                Label("\(count)", systemImage: "desktopcomputer")
                    .font(.caption2.weight(.semibold)).foregroundStyle(Color(palette.secondaryLabel))
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Color(palette.fill), in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityLabel("\(count) computer\(count == 1 ? "" : "s")")
            }
            if multipleHosts && !entry.isLinked { CompanionHostTag(name: entry.host.name) }
            Spacer(minLength: 0)
            Button { box.contentActions.onNewAgent(entry.id, scope.selectedHostID) } label: {
                Image(systemName: "plus").frame(width: 44, height: 44).contentShape(Rectangle())
            }
                .buttonStyle(.borderless)
                .disabled(!entry.canSpawn)
                .contextMenu { menu }
                .accessibilityActions { menu }
                .accessibilityIdentifier("project-new-agent-\(projectID)")
                .accessibilityLabel(entry.isLinked || !multipleHosts ? "New agent in \(entry.project.name)" : "New agent in \(entry.project.name) on \(entry.host.name)")
        })
    }

    private func lastSeen(_ host: CompanionHost) -> Date? {
        // Presence is read-only context. Never infer desktop reachability from an agent's activity.
        let reported = renderHosts.flatMap { $0.dispatcherPresence?.remotes ?? [] }
            .filter { $0.machineId.caseInsensitiveCompare(host.id) == .orderedSame }
            .compactMap { CompanionLastSeen.date(presence: $0.lastSeen) }
        return (reported + [box.observedConnectedAt[host.id], host.lastSeen].compactMap { $0 })
            .filter { $0.timeIntervalSinceReferenceDate.isFinite }.max()
    }

    @ViewBuilder private func offlineMember(_ entry: CompanionProjectEntry, _ member: CompanionProjectMember) -> some View {
        let expanded = box.expandedOfflineHosts.contains(member.host.id)
        let cached = member.project.agents.filter { !CompanionFinishedRuns.hasFinished($0) }
        let count: Int? = member.host.hasLoadedCatalog || !member.project.agents.isEmpty ? cached.count : nil
        let summary = CompanionHomeOfflineMachineSummary(name: machineLabel(entry, member), lastSeen: lastSeen(member.host), agentCount: count)
        Button {
            box.contentActions.onToggleOfflineHost(member.host.id)
        } label: {
            CompanionLastSeenClock(isActive: summary.lastSeen != nil) { now in
                CompanionFoldLabel(text: summary.text(now: now), isOpen: expanded)
            }
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("project-machine-\(member.host.id)-\(member.project.id)")
        .listRowBackground(CompanionCardBackground())
        if expanded {
            ForEach(cached) { agent in
                CompanionAgentListRow(agent: agent)
                    .modifier(CompanionHomeRowInputs(store: store, snapshot: display, impliedHostID: member.host.id, actions: display == nil ? nil : box.frozenActions))
                    .environment(\.companionAgentSettings, nil)
                    .environment(\.companionAgentWake, nil)
                    .environment(\.companionTerminal, nil)
                    .disabled(true).allowsHitTesting(false)
                    .opacity(0.5)
                    .accessibilityLabel("\(agent.name), cached on \(machineLabel(entry, member)), computer not connected")
                    .accessibilityIdentifier("cached-agent-\(agent.id.hostID)-\(agent.id.projectID)-\(agent.id.agentID)")
                    .listRowBackground(CompanionCardBackground())
            }
        }
    }

    @ViewBuilder private func projectRows(tree: CompanionAgentTree, projectID: String, target: CompanionProjectTarget, isLoaded: Bool,
                                          parentLines: [CompanionTarget: String]) -> some View {
        let runs = renderFinished(target)
        CompanionAgentTreeRows(tree: tree, rows: tree.active, preferences: preferences, parentLines: parentLines)
        CompanionAgentTreeQuietFold(projectID: projectID, tree: tree, preferences: preferences,
                                   parentLines: parentLines, finishedRuns: runs,
                                   onDismissFinished: box.contentActions.onDismissFinished,
                                   onClearFinished: { box.contentActions.onClearFinished([target]) },
                                   canOpenFinished: { renderHasAgent($0) })
        if tree.all.isEmpty && runs.isEmpty && isLoaded {
            Text("No agents yet").foregroundStyle(Color(palette.secondaryLabel))
                .listRowBackground(CompanionCardBackground())
        }
    }

    /// The idle window the folded projects use, which is their desktop's.
    private func idleFooter(_ idle: [CompanionProjectGroup]) -> String {
        let windows = Set(idle.map(\.entry.host.idleDays))
        guard windows.count == 1, let days = windows.first ?? nil else { return "No recent activity, or marked inactive." }
        return days > 0 ? "No activity for \(days) days, or marked inactive." : "Marked inactive."
    }

    /// Home shares Wake/Info with Project; linked state always follows the catalog's group contract.
    @ViewBuilder private func projectContextMenuItems(_ group: CompanionProjectGroup) -> some View {
        let entry = group.entry
        let catalogEntry = renderCatalog.entry(containing: entry.id) ?? entry
        CompanionProjectMenuItems(store: store, entry: catalogEntry,
            canWake: entry.members.contains { renderCanWake($0) },
            capturedDisplay: display?.states[entry.id],
            onWake: { box.contentActions.onProjectAction(.wake, entry) }, onInfo: { box.contentActions.onShowProjectInfo(entry.id) })
        if let menu = sharedLinkedStateMenu(catalogEntry, isIdle: group.isIdle) {
            menu
        } else if entry.isLinked {
            // No copy carries the group's shared state, so each keeps its own.
            ForEach(entry.members) { member in
                let single = CompanionProjectEntry(host: member.host, project: member.project)
                let state = renderState(member.id)
                Menu(machineLabel(entry, member)) {
                    projectMenuItems(.init(entry: single,
                        isPinned: state?.pinned == true, isIdle: CompanionHomeLayout.isIdle(single, shared: renderState), tree: group.tree),
                        expectedLinkID: catalogEntry.linkID)
                }
                .disabled(!member.host.connection.canOperate)
            }
        } else if catalogEntry.isLinked { projectMenuItems(group) }
        if entry.members.contains(where: { renderTerminal(.project($0.id)).isShown }) {
            Button("Terminal", systemImage: "terminal") {
                CompanionUIActions.record(.openProjectTerminal, on: .home)
                box.contentActions.onProjectAction(.terminal, entry)
            }
            .disabled(!entry.members.contains { renderTerminal(.project($0.id)).isAvailable })
        }
    }

    private func sharedLinkedStateMenu(_ entry: CompanionProjectEntry, isIdle: Bool) -> CompanionLinkedProjectStateMenuItems? {
        guard renderLinked(entry) != nil else { return nil }
        let menu = CompanionLinkedProjectStateMenuItems(store: store, entry: entry, isIdle: isIdle, capturedDisplay: display?.linkedStates[entry.orderKey])
        #if DEBUG
        box.contentActions.hostedProjectMenu?(menu)
        #endif
        return menu
    }

    private func projectMenuItems(_ group: CompanionProjectGroup, expectedLinkID: String? = nil) -> some View {
        let project = group.id
        func change(_ send: @escaping () async -> Void) {
            guard let current = store.resolveProjectActionEntry(containing: project, expectedLinkID: expectedLinkID ?? group.entry.linkID),
                  store.linkedProjectState(current) == nil else { return }
            Task { await send() }
        }
        return Group {
            Button(group.isPinned ? "Unpin project" : "Pin project", systemImage: group.isPinned ? "pin.slash" : "pin") {
                change { await store.setProject(project, pinned: !group.isPinned) }
            }
            if group.isIdle || renderState(project)?.inactive == true {
                Button("Mark active", systemImage: "sun.max") {
                    change { await store.setProject(project, inactive: false) }
                }
            } else if !group.isPinned {
                Button("Mark inactive", systemImage: "moon.zzz") {
                    change { await store.setProject(project, inactive: true) }
                }
            }
        }
        .disabled(renderState(project) == nil || display == nil && store.pendingProjectStates[project] != nil)
    }
}

/// A concrete boundary keeps the Home header's menu out of its inline generic row type.
private struct CompanionHomeProjectHeaderMenu: View {
    // Defer native menu construction into its own observation scope. Live history
    // gates must not register a subscription on the header/List builder itself.
    let content: @MainActor () -> AnyView
    var body: AnyView { content() }
}

/// A row that opens and closes a fold, with a turning chevron.
struct CompanionFoldLabel: View {
    let text: String
    let isOpen: Bool
    @Environment(\.companionPalette) private var palette
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                .rotationEffect(.degrees(isOpen ? 90 : 0))
            Text(text)
            Spacer()
        }
        .font(.subheadline)
        .foregroundStyle(Color(palette.secondaryLabel))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
        .accessibilityHint(isOpen ? "Hides them" : "Shows them")
    }
}

/// Drag projects into your own order. The order is kept on this phone and covers every desktop.
struct CompanionArrangeProjectsView: View {
    @Bindable var preferences: CompanionPreferences
    @State private var order: [CompanionProjectEntry]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(preferences: CompanionPreferences, entries: [CompanionProjectEntry]) {
        self.preferences = preferences
        _order = State(initialValue: entries)
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(order) { entry in
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.project.name)
                            Text(entry.machineNames).font(.subheadline).foregroundStyle(.secondary)
                        }
                    } else {
                        HStack {
                            Text(entry.project.name)
                            Spacer()
                            Text(entry.machineNames).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
                .onMove { order.move(fromOffsets: $0, toOffset: $1) }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Arrange projects")
            .navigationBarTitleDisplayMode(.inline)
            .companionSheetChrome(kind: .editing, confirm: .init(title: "Done", action: {
                preferences.setProjectOrder(order.map(\.orderKey)); dismiss()
            }))
        }
    }
}

// MARK: - Dispatcher

/// The Dispatcher's pinned row: its status and latest activity, or a plain row while the desktop starts it.
struct CompanionDispatcherRow: View {
    @Bindable var store: CompanionStore
    let host: CompanionHost
    var hostTag: String?
    var capturedActivity: CompanionCapturedActivity? = nil
    /// Home passes the captured execution handle explicitly. The frozen branch has no
    /// open-agent Environment reader for Root's changing closure to invalidate directly.
    var capturedOpenAgent: CompanionOpenAgentAction? = nil
    #if DEBUG
    @Environment(\.companionHomeBuildCounting) private var countsHomeBuilds
    #endif

    var body: some View {
        #if DEBUG
        let _ = CompanionHomeBuildProbe.count(.row, when: countsHomeBuilds)
        #endif
        if let capturedOpenAgent {
            CompanionDispatcherRowContent(host: host, hostTag: hostTag,
                detail: companionDispatcherDetail(host: host, activity: capturedActivity?.date), openAgent: capturedOpenAgent).equatable()
        } else {
            CompanionLiveDispatcherRow(store: store, host: host, hostTag: hostTag, capturedActivity: capturedActivity)
        }
    }
}

/// Nil/default callers keep the existing live Environment action, including Dispatch.
private struct CompanionLiveDispatcherRow: View {
    @Bindable var store: CompanionStore
    let host: CompanionHost
    let hostTag: String?
    let capturedActivity: CompanionCapturedActivity?
    @Environment(\.companionOpenAgent) private var openAgent
    var body: some View {
        CompanionDispatcherRowContent(host: host, hostTag: hostTag,
            detail: companionDispatcherDetail(host: host, activity: activity), openAgent: openAgent).equatable()
    }

    private var activity: Date? {
        if let capturedActivity { return capturedActivity.date }
        return host.dispatcherAgent.flatMap { store.lastActivity(of: $0) }
    }
}

private func companionDispatcherDetail(host: CompanionHost, activity: @autoclosure () -> Date?) -> String? {
    guard let agent = host.dispatcherAgent else { return nil }
    // A cached message would read as current work.
    if host.connection == .offline { return host.connectionLabel() }
    if let message = agent.detail?.message, !message.isEmpty { return message }
    return activity()?.formatted(.relative(presentation: .named))
}

private struct CompanionDispatcherRowContent: View, Equatable {
    let host: CompanionHost
    let hostTag: String?
    let detail: String?
    let openAgent: CompanionOpenAgentAction
    @Environment(\.companionPalette) private var palette
    #if DEBUG
    @Environment(\.companionHomeBuildCounting) private var countsHomeBuilds
    #endif

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.host.id == rhs.host.id && lhs.host.dispatcherAgent == rhs.host.dispatcherAgent
            && lhs.hostTag == rhs.hostTag && lhs.detail == rhs.detail
            && lhs.showsOffline == rhs.showsOffline && lhs.host.lastSeen == rhs.host.lastSeen
    }
    private var showsOffline: Bool { host.connection == .offline }

    var body: some View {
        #if DEBUG
        let _ = CompanionHomeBuildProbe.count(.dispatcherContent, when: countsHomeBuilds)
        #endif
        if let agent = host.dispatcherAgent {
            Button { openAgent(agent.id) } label: {
                CompanionAgentListRow(agent: agent, hostTag: hostTag, detail: detail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("dispatcher-row-\(host.id)")
            .modifier(CompanionAgentMenu(target: agent.id))
        } else {
            HStack(spacing: 12) {
                if showsOffline {
                    Image(systemName: "wifi.slash").foregroundStyle(Color(palette.secondaryLabel))
                        .frame(width: 32, height: 32).accessibilityHidden(true)
                } else {
                    ProgressView().frame(width: 32, height: 32)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(CompanionDispatcher.name).font(.body)
                        if let hostTag { CompanionHostTag(name: hostTag) }
                    }
                    Group {
                        if showsOffline { CompanionOfflineLabel(connection: host.connection, lastSeen: host.lastSeen) }
                        else { Text("Loading the Dispatcher…") }
                    }
                    .font(.subheadline).foregroundStyle(Color(palette.secondaryLabel))
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("dispatcher-row-pending-\(host.id)")
        }
    }
}

/// An open Dispatcher chat whose Dispatcher went: turned off on the desktop, or its desktop is offline.
struct CompanionDispatcherUnavailableView: View {
    @Bindable var store: CompanionStore
    let hostID: String

    var body: some View {
        let host = store.hosts.first { $0.id == hostID }
        if let host, host.connection.canOperate, let dispatcher = host.dispatcher, dispatcher.isLoading {
            ProgressView("Loading the Dispatcher…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let host, host.connection.canOperate, let dispatcher = host.dispatcher, !dispatcher.enabled {
            ContentUnavailableView {
                Label("The Dispatcher is off", systemImage: "point.3.connected.trianglepath.dotted")
            } description: {
                Text(dispatcher.turnOnBlocker ?? "It was turned off on \(host.name). Its folder and notes are kept, so turning it back on carries on where it left off.")
            } actions: {
                if dispatcher.turnOnBlocker == nil {
                    Button("Turn on Dispatcher") { Task { await store.setDispatcher(enabled: true, hostID: hostID) } }
                        .buttonStyle(.glassProminent).companionProminentLabel()
                        .disabled(store.dispatcherSwitching.contains(hostID))
                }
                CompanionNoticeLabel.at(.dispatcher(hostID: hostID), in: store, style: .footnote)
            }
        } else if let host, host.connection.isRecovering {
            ProgressView(host.connection.sentence(hostName: host.name)).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("Dispatcher unavailable", systemImage: "point.3.connected.trianglepath.dotted")
            } description: {
                CompanionLastSeenClock(isActive: host?.connection == .offline && host?.lastSeen != nil) { now in
                    let seen = host.flatMap { $0.connection == .offline ? CompanionLastSeen.text($0.lastSeen, now: now) : nil }
                    Text("The computer is offline\(seen.map { ", \($0)" } ?? ""). The Dispatcher shows again when it reconnects.")
                }
            } actions: {
                Button("Retry") { Task { await store.reconnect(hostID: hostID) } }
            }
        }
    }
}

// MARK: - Needs you

struct CompanionDecisionNoticesView: View {
    @Bindable var store: CompanionStore
    let notices: [CompanionDecisionNotice]
    @Environment(\.companionPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(notices) { notice in
                CompanionNoticeCard(notice.message, style: .notSentCard, spacerMinLength: 8, cornerRadius: 12,
                                    dismissLabel: "Dismiss \(notice.label) notice", identifier: "companion-not-sent-notice") {
                    store.dismissDecisionNotice(notice)
                }
            }
        }
    }
}

/// Every approval, question and failure across desktops. Taps answer at once; a full swipe
/// right allows and left denies, held for three seconds so a stray swipe can be undone.
struct CompanionNeedsYouView: View {
    @Bindable var store: CompanionStore
    var decisions: CompanionDecisionQueue
    var isVisible = true
    var isPushed = false
    @StateObject private var renderSession = CompanionNeedsYouRenderSession()
    @Environment(\.companionPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.companionOpenAgent) private var openAgent
    @Environment(\.companionAgentSettings) private var agentSettings
    @Environment(\.companionAgentWake) private var agentWake
    @Environment(\.companionTerminal) private var terminal
    @Environment(\.companionOpenReview) private var openReview
    @Environment(\.companionRootContentPreview) private var rootContentPreview
    @Environment(\.companionVoiceReturn) private var voiceReturn

    fileprivate var display: CompanionNeedsYouRenderSnapshot? { renderSession.snapshot }

    var body: some View {
        #if DEBUG
        let _ = CompanionNeedsYouBuildProbe.record?(.owner)
        #endif
        let _ = renderSession.prepare(visible: isVisible, pushed: isPushed, store: store, decisions: decisions) {
            let snapshot = makeSnapshot(freezing: true)
            let actions = CompanionNeedsYouFrozenActions(
                openAgent: openAgent,
                settings: agentSettings,
                wake: agentWake,
                terminal: terminal,
                openReview: openReview,
                rootContentPreview: rootContentPreview,
                voiceReturn: voiceReturn
            )
            return CompanionNeedsYouRenderBox(
                store: store,
                decisions: decisions,
                values: snapshot,
                isFrozen: true,
                dynamicTypeSize: dynamicTypeSize,
                voiceReturn: actions.voiceReturn,
                actions: actions
            )
        }
        VStack(spacing: 0) {
            if isVisible {
                let box = renderSession.boxForCurrentPass(
                    store: store,
                    decisions: decisions,
                    makeValues: { makeSnapshot(freezing: false) },
                    dynamicTypeSize: dynamicTypeSize,
                    voiceReturn: voiceReturn
                )
                CompanionNeedsYouContent(box: box)
                    .modifier(CompanionNeedsYouFrozenInputs(box: box))
            } else {
                Color.clear
            }
        }
        .navigationTitle("Needs you")
        .companionNoticeAlert("Request no longer waiting", .grantRequestGone, store: store,
                              when: isVisible && !isPushed && display == nil, shared: true)
    }

    private func makeSnapshot(freezing: Bool) -> CompanionNeedsYouRenderSnapshot {
        #if DEBUG
        if freezing { CompanionNeedsYouBuildProbe.record?(.snapshot) }
        #endif
        let hosts = store.hosts
        let items = store.attentionItems()
        let projects = store.attentionProjects(items)
        var cardDisplay: [String: CompanionNeedsYouCardFrozenDisplay] = [:]
        for item in items {
            if case .approval(let approval) = item.kind {
                let presentation = store.decisionPresentation(.approval(approval), target: item.agent.id)
                cardDisplay[item.id] = CompanionNeedsYouCardFrozenDisplay(
                    isPendingInQueue: decisions.isPending(presentation),
                    canRespond: store.canOperate(item.agent.id) && item.agent.capabilities.contains(.approve),
                    canApprove: store.canApprove(approval, target: item.agent.id),
                    fullReviewReason: store.fullReviewReason(approval, target: item.agent.id),
                    allowSwipe: swipeOption(item, kind: .allowOnce),
                    denySwipe: swipeOption(item, kind: .rejectOnce)
                )
            } else {
                cardDisplay[item.id] = CompanionNeedsYouCardFrozenDisplay()
            }
        }
        return CompanionNeedsYouRenderSnapshot(
            items: items,
            projects: projects,
            hosts: hosts,
            helperLabels: Dictionary(hosts.map { ($0.id, $0.helperRoutingLabels) }, uniquingKeysWith: { first, _ in first }),
            decisionNotices: store.attentionDecisionNotices,
            pendingQueue: decisions.pending,
            cardDisplay: cardDisplay,
            connectionSummary: CompanionAttentionAvailability.connectionSummary(in: hosts),
            palette: palette
        )
    }

    private func swipeOption(_ item: CompanionAttentionItem, kind: CompanionApprovalOption.Kind) -> CompanionApprovalOption? {
        guard case .approval(let approval) = item.kind, !decisions.isPending(store.decisionPresentation(.approval(approval), target: item.agent.id)),
              store.canOperate(item.agent.id), item.agent.capabilities.contains(.approve) else { return nil }
        guard kind != .allowOnce || store.canApprove(approval, target: item.agent.id) else { return nil }
        return approval.options.first { $0.kind == kind }
    }
}

/// On a push install one pointer-identical `CompanionNeedsYouRenderBox` held by `renderSession`.
/// Because `box` is the only stored input (and no `@Environment`/`@Bindable` is read here),
/// SwiftUI's bitwise identity check skips `body` across ancestor updates without relying on `.equatable()`.
private struct CompanionNeedsYouContent: View {
    let box: CompanionNeedsYouRenderBox

    var body: some View {
        let store = box.store
        let decisions = box.decisions
        let values = box.values
        let isFrozen = box.isFrozen
        let dynamicTypeSize = box.dynamicTypeSize
        let voiceReturn = box.voiceReturn
        #if DEBUG
        let _ = CompanionNeedsYouBuildProbe.record?(.content)
        let _ = CompanionNeedsYouBuildProbe.frozen?(isFrozen)
        #endif
        let renderPalette = values.palette
        let items = values.items
        let projects = values.projects
        let renderHosts = values.hosts
        let notices = values.decisionNotices
        let pendingQueue = values.pendingQueue
        let summary = values.connectionSummary
        let availability = CompanionAttentionAvailability(hosts: renderHosts)
        let loadIDs = isFrozen ? [] : items.map(\.id)
        List {
            if dynamicTypeSize.isAccessibilitySize, let summary {
                Text(summary)
                    .font(.subheadline).foregroundStyle(Color(renderPalette.secondaryLabel))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("needs-you-availability-summary")
                    .listRowBackground(Color.clear)
            }
            if !notices.isEmpty {
                Section {
                    CompanionDecisionNoticesView(store: store, notices: notices)
                }
            }
            if items.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text(availability.emptyTitle)
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.center)
                    } icon: { Image(systemName: availability.emptySystemImage) }
                } description: { Text(availability.emptyDetail) }
                .listRowBackground(Color.clear)
            }
            ForEach(projects) { project in
                Section {
                    ForEach(project.items) { item in
                        let cardBox = box.cardBoxes[item.id] ?? CompanionNeedsYouCardBox(
                            item: item, store: store, decisions: decisions,
                            multipleHosts: renderHosts.count > 1,
                            frozen: values.cardDisplay[item.id] ?? CompanionNeedsYouCardFrozenDisplay(),
                            isFrozen: isFrozen, palette: renderPalette, dynamicTypeSize: dynamicTypeSize
                        )
                        attentionRow(cardBox)
                    }
                } header: {
                    Text(project.name).textCase(nil)
                        .accessibilityIdentifier("needs-you-project-\(project.id.hostID)-\(project.id.projectID)")
                }
            }
            if CompanionConnectionNotice(hosts: renderHosts).isVisible {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        CompanionDesktopConnectionBanner(store: store, identifierPrefix: "needs-you",
                                                         presentationHosts: isFrozen ? renderHosts : nil,
                                                         capturedHosts: isFrozen ? renderHosts : nil)
                        Text(availability.unavailableHosts.count == 1 ? "Its requests show up when it reconnects." : "Their requests show up when they reconnect.")
                            .font(.caption).foregroundStyle(Color(renderPalette.secondaryLabel))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 12).padding(.bottom, 8)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                } header: {
                    Text(availability.unavailableHosts.contains(where: \.isConnecting) ? "Unavailable computers" : "Offline")
                }
            }
        }
        .companionListStyle()
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .navigationSubtitle(subtitle(requestCount: items.count { $0.grantRequest?.fileOfferOutcome == nil }, connectionSummary: summary, palette: renderPalette))
        .toolbar { ToolbarItem(placement: .topBarTrailing) { CompanionReviewButton(needsYouOnly: true) } }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                GlassEffectContainer(spacing: 4) {
                    VStack(spacing: 8) {
                        ForEach(pendingQueue) { pending in
                            CompanionGlassBanner(systemImage: pending.allows ? "checkmark" : "xmark",
                                                 text: Text("\(pending.allows ? "Allowing" : "Denying") \(CompanionAttentionItem.shortToolName(pending.approval.toolName)) for \(pending.agentName)")) {
                                Button("Undo") { decisions.undo(pending.id) }
                            }
                        }
                    }
                    .padding(.bottom, pendingQueue.isEmpty ? 0 : 8)
                }
                if let voiceReturn {
                    CompanionVoiceReturnBar(voice: voiceReturn.voice, name: voiceReturn.name, show: voiceReturn.show)
                        .padding(.vertical, 8)
                }
            }
        }
        .task(id: loadIDs) {
            store.loadChats(for: isFrozen ? [] : items)
        }
    }

    private func subtitle(requestCount: Int, connectionSummary: String?, palette: CompanionPalette) -> Text {
        // The native subtitle has one line at accessibility sizes. Availability
        // remains visible in the first scrolling row instead of a clipped line.
        Text(CompanionAttentionAvailability.subtitleText(
            requestCount: requestCount,
            connectionSummary: connectionSummary,
            isAccessibilitySize: box.dynamicTypeSize.isAccessibilitySize
        ))
        .foregroundColor(Color(palette.secondaryLabel))
    }

    private func attentionRow(_ cardBox: CompanionNeedsYouCardBox) -> some View {
        CompanionAttentionCard(box: cardBox)
            .listRowBackground(CompanionCardBackground())
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if let option = cardBox.frozen.allowSwipe {
                    Button("Allow", systemImage: "checkmark") { schedule(cardBox.item, option) }.tint(Color(cardBox.palette.success))
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                if let option = cardBox.frozen.denySwipe {
                    Button("Deny", systemImage: "xmark") { schedule(cardBox.item, option) }.tint(Color(cardBox.palette.error))
                }
            }
    }

    private func schedule(_ item: CompanionAttentionItem, _ option: CompanionApprovalOption) {
        guard case .approval(let approval) = item.kind else { return }
        let presentation = box.store.decisionPresentation(.approval(approval), target: item.agent.id)
        box.decisions.schedule(.init(approval: approval, option: option, target: item.agent.id, agentName: item.agent.name,
                                     epoch: presentation.epoch, sessionID: presentation.sessionID, attemptID: presentation.attemptID,
                                     scopeGeneration: presentation.scopeGeneration, connectionGeneration: presentation.connectionGeneration))
    }
}

struct CompanionAttentionCard: View {
    let box: CompanionNeedsYouCardBox

    private var item: CompanionAttentionItem { box.item }
    private var store: CompanionStore { box.store }
    private var decisions: CompanionDecisionQueue { box.decisions }
    private var multipleHosts: Bool { box.multipleHosts }
    private var frozen: CompanionNeedsYouCardFrozenDisplay { box.frozen }
    private var isFrozen: Bool { box.isFrozen }
    private var palette: CompanionPalette { box.palette }
    private var dynamicTypeSize: DynamicTypeSize { box.dynamicTypeSize }

    var body: some View {
        #if DEBUG
        let _ = CompanionNeedsYouBuildProbe.record?(.card)
        #endif
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 8) {
                CompanionAgentAvatar(agent: item.agent, size: 26)
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.agent.name).font(.subheadline.weight(.semibold))
                        if multipleHosts { CompanionHostTag(name: item.hostName) }
                    }
                } else {
                    Text(item.agent.name).font(.subheadline.weight(.semibold))
                    if multipleHosts { CompanionHostTag(name: item.hostName) }
                }
                Spacer()
            }
            Text(item.cardHeadline).font(.headline).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("attention-action-\(item.id)")
            if let prompt = item.cardSupportingText {
                Text(prompt).font(.subheadline).foregroundStyle(Color(palette.secondaryLabel)).fixedSize(horizontal: false, vertical: true)
            }
            if let tool = item.cardToolName {
                Text(tool).accessibilityIdentifier("attention-tool-\(item.id)")
                    .font(.caption).foregroundStyle(Color(palette.secondaryLabel))
            }
            if let approval = Self.approval(of: item), let detail = approval.detail, !detail.isEmpty {
                Text(detail).font(.caption.monospaced()).lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10).background(Color(palette.raisedCard), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            actions
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var actions: some View {
        switch item.kind {
        case .approval(let approval):
            if frozen.isPendingInQueue {
                Label("Sending in a moment…", systemImage: "clock").font(.subheadline).foregroundStyle(Color(palette.secondaryLabel))
            } else {
                let canRespond = frozen.canRespond
                let canApprove = frozen.canApprove
                let reviewReason = frozen.fullReviewReason
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    if let deny = approval.options.first(where: { $0.kind == .rejectOnce }) {
                        Button { Task { await store.respond(approval, option: deny, target: item.agent.id) } } label: {
                            Text(deny.label).fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("attention-deny-\(item.id)")
                    }
                    if let allow = approval.options.first(where: { $0.kind == .allowOnce }) {
                        Button { Task { await store.respond(approval, option: allow, target: item.agent.id) } } label: {
                            Text(allow.label).fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).companionProminentLabel()
                        .disabled(!canApprove)
                        .accessibilityIdentifier("attention-allow-\(item.id)")
                    }
                }
                .buttonBorderShape(.capsule).controlSize(.large)
                .disabled(!canRespond || approval.resolution != .pending)
                if let reason = reviewReason {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                    CompanionAgentLink(value: item.agent.id) { Text("Review full request in chat") }
                }
            }
        case .helperRequest(let request):
            if !isFrozen {
                CompanionHelperRequestActions(request: request, store: store)
            }
        case .grantRequest(let request):
            if !isFrozen {
                CompanionGrantRequestActions(request: request, store: store, showsOpenChat: !request.showsWithoutAgent)
            }
        case .dispatcherHelperPermission(let permission):
            if !isFrozen {
                CompanionDispatcherHelperPermissionActions(permission: permission, store: store)
            }
        default:
            CompanionAgentLink(value: item.agent.id) { Text(item.kind == .failure ? "Open chat" : "Answer in chat") }
                .buttonStyle(.bordered).buttonBorderShape(.capsule)
        }
    }
}

extension CompanionAttentionCard {
    /// The request whose arguments the card shows: an agent's approval, or a Dispatcher helper's.
    static func approval(of item: CompanionAttentionItem) -> CompanionApproval? {
        switch item.kind {
        case .approval(let approval): approval
        case .dispatcherHelperPermission(let permission): permission.approval
        default: nil
        }
    }
}

/// Deny and Allow for a Dispatcher helper's permission request, sent with `permission-response`. A cut request is
/// deny-only (#512): helpers have no full-review route.
struct CompanionDispatcherHelperPermissionActions: View {
    let permission: CompanionDispatcherHelperPermission
    @Bindable var store: CompanionStore
    @Environment(\.companionPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let busy = store.dispatcherHelperPermissionsInFlight.contains(permission.slot)
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        VStack(alignment: .leading, spacing: 8) {
            layout {
                Button { Task { await store.answer(permission, allow: false) } } label: {
                    Text(permission.denyLabel).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("helper-permission-deny")
                if permission.canAllow {
                    Button { Task { await store.answer(permission, allow: true) } } label: {
                        Text(busy ? "Sending…" : permission.allowLabel).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).companionProminentLabel()
                    .accessibilityIdentifier("helper-permission-allow")
                }
            }
            .buttonBorderShape(.capsule).controlSize(.large)
            .disabled(!store.canAnswer(permission))
            if !permission.canAllow {
                Text(CompanionDispatcherHelperPermission.denyOnlyReason).font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("helper-permission-deny-only")
            }
            CompanionNoticeLabel.at(.helperAnswer(slot: permission.slot), in: store, style: .caption, identifier: "helper-permission-error")
        }
    }
}

/// Approve and Decline for a helper start or dispose, with the desktop's rules: a dispose asks first, as the
/// desktop's dispose dialog does; one with work at risk is "Dispose anyway"; one that couldn't be checked can
/// only be declined.
struct CompanionHelperRequestActions: View {
    let request: CompanionHelperRequest
    @Bindable var store: CompanionStore
    @State private var confirmingDispose = false
    @Environment(\.companionPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let busy = store.helperRequestsInFlight.contains(request.slot)
        let enabled = store.canAnswer(request)
        VStack(alignment: .leading, spacing: 8) {
            if let requested = request.requestedRouting {
                Text(requested.summary).font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                    .accessibilityIdentifier("helper-request-routing")
            }
            if let warning = request.startWarning {
                CompanionHelperWarningView(warning: warning, phase: "Warning when requested")
                    .accessibilityIdentifier("helper-request-warning")
            }
            if let note = Self.note(for: request) {
                Text(note).font(.caption).foregroundStyle(Color(palette.secondaryLabel)).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("helper-request-note")
            }
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 8) { decisions(busy: busy, wraps: true) }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { decisions(busy: busy, wraps: false) }
                        VStack(spacing: 8) { decisions(busy: busy, wraps: true) }
                    }
                }
            }
            .buttonBorderShape(.capsule).controlSize(.large)
            .disabled(!enabled)
            CompanionNoticeLabel.at(.helperAnswer(slot: request.slot), in: store, style: .caption, identifier: "helper-request-error")
        }
        .confirmationDialog("Dispose of \(request.helperName)?", isPresented: $confirmingDispose, titleVisibility: .visible) {
            Button(request.approveLabel, role: .destructive) { Task { await store.answer(request, approve: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Self.confirmation(for: request))
        }
    }

    @ViewBuilder private func decisions(busy: Bool, wraps: Bool) -> some View {
        Button { Task { await store.answer(request, approve: false) } } label: {
            Text("Decline").fixedSize(horizontal: !wraps, vertical: true).frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("helper-request-decline")
        if request.canApprove {
            Button {
                if request.kind == .dispose { confirmingDispose = true }
                else { Task { await store.answer(request, approve: true) } }
            } label: {
                Text(busy ? "Sending…" : request.approveLabel)
                    .fixedSize(horizontal: !wraps, vertical: true)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .companionProminentLabel(on: request.kind == .dispose ? palette.error : nil)
            .tint(request.kind == .dispose ? Color(palette.error) : nil)
            .accessibilityIdentifier("helper-request-approve")
        }
    }

    /// The desktop dispose dialog's notes.
    static func note(for request: CompanionHelperRequest) -> String? {
        guard request.kind == .dispose, let dispose = request.dispose else { return nil }
        if !dispose.canDispose {
            return dispose.checkError == nil
                ? "This device can't see what disposing would lose. Decline, or answer on the computer."
                : "Clubhouse can’t dispose of a helper it couldn’t check, even if you’re sure nothing would be lost."
        }
        if dispose.workAtRisk { return "Dispose anyway deletes this work. To keep it, commit and push from \(request.helperName) first." }
        return nil
    }

    /// The desktop dispose dialog's intro, and what disposing does.
    static func confirmation(for request: CompanionHelperRequest) -> String {
        let name = request.helperName
        let intro = request.dispose?.workAtRisk == true
            ? "\(request.requesterName) asked to dispose of \(name), but it has work that would be lost."
            : "\(request.requesterName) asked to dispose of \(name)."
        return "\(intro) This stops \(name), deletes its folder and its local branch. Anything already pushed stays on the remote."
    }
}

/// A Clubhouse permission request, as the desktop's Needs you shows it: the host's line for the call, its arguments
/// in full (Allow once covers exactly these), the agent's reason, what Allow does, and only the answers it takes.
struct CompanionGrantRequestActions: View {
    let request: CompanionGrantRequest
    @Bindable var store: CompanionStore
    var showsOpenChat = true
    @Environment(\.companionOpenAgent) private var openAgent
    @Environment(\.companionPalette) private var palette

    var body: some View {
        let busy = store.grantRequestsInFlight.contains(request.slot)
        let review = CompanionGrantReview(request)
        VStack(alignment: .leading, spacing: 8) {
            CompanionDecisionNoticesView(store: store, notices: store.decisionNotices(for: request))
            if let origin = request.originName {
                Label("From \(origin)", systemImage: "desktopcomputer").font(.caption).foregroundStyle(Color(palette.secondaryLabel))
                    .accessibilityIdentifier("grant-request-origin")
            }
            if review.needsComputer(request) { CompanionGrantReviewUnavailable(request: request) }
            if let detail = request.detail {
                Text(detail).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("grant-request-detail")
            }
            CompanionGrantReviewContent(request: request)
            if !request.isAppUpdate, let arguments = request.arguments {
                Text(arguments).font(.caption.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10).background(Color(palette.raisedCard), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityLabel("Arguments: \(arguments)")
                    .accessibilityIdentifier("grant-request-arguments")
            }
            if let reason = request.reason {
                Text("“\(reason)”").font(.subheadline.italic()).foregroundStyle(Color(palette.secondaryLabel))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Reason: \(reason)")
                    .accessibilityIdentifier("grant-request-reason")
            }
            if review.canAllow, let effect = request.allowEffect ?? (request.isAppUpdate ? CompanionAppUpdateText.restart : nil) {
                Text(effect).font(.caption).foregroundStyle(Color(palette.secondaryLabel)).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("grant-request-effect")
            }
            if let update = request.update {
                Text(update.workingAgents.isEmpty ? "No working agents at the time of this request."
                     : "Working agents: " + update.workingAgents.map { "\($0.name) (\($0.agentId))" }.joined(separator: ", "))
                    .font(.subheadline).accessibilityIdentifier("app-update-working-agents")
                Text(CompanionAppUpdateText.platform).font(.caption).foregroundStyle(.secondary)
            }
            Group {
                if request.update != nil {
                    // Three different-length labels never sit side by side: one full-width stack at every text size,
                    // so the widths and alignment match (#643).
                    VStack(spacing: 8) { decisions(review, busy: busy, wraps: true) }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { decisions(review, busy: busy, wraps: false) }
                        VStack(spacing: 8) { decisions(review, busy: busy, wraps: true) }
                    }
                }
            }
            .buttonBorderShape(.capsule).controlSize(.large)
            .disabled(!store.canAnswer(request))
            CompanionNoticeLabel.at(.grantAnswer(slot: request.slot), in: store, style: .caption, identifier: "grant-request-error")
            if showsOpenChat {
                Group {
                    if store.isDispatcher(request.agentTarget) {
                        // Switch tabs directly instead of pushing a route that immediately reroutes to the Dispatcher.
                        Button("Open chat") { openAgent(request.agentTarget) }
                    } else {
                        CompanionAgentLink(value: request.agentTarget) { Text("Open chat") }
                    }
                }
                .buttonStyle(.bordered).buttonBorderShape(.capsule)
                .accessibilityIdentifier("grant-request-open-chat")
            }
        }
    }

    @ViewBuilder private func decisions(_ review: CompanionGrantReview, busy: Bool, wraps: Bool = false) -> some View {
        if request.update != nil {
            if review.canAllow, request.allowAnswer == .allowOnce {
                Button { Task { await store.answer(request, with: .allowOnce, updateMode: .now) } } label: {
                    Text("Restart now").fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).companionProminentLabel()
                    .accessibilityIdentifier("app-update-restart-now")
                Button { Task { await store.answer(request, with: .allowOnce, updateMode: .whenIdle) } } label: {
                    Text("Restart when idle").fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                    .accessibilityIdentifier("app-update-restart-when-idle")
            }
            if review.canDecline {
                // Quietest of the three: same width and target, no fill.
                Button(role: .cancel) { Task { await store.answer(request, with: .decline) } } label: {
                    Text("Cancel").fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: 44).contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("app-update-decline")
            }
        } else {
            if review.canDecline {
                Button { Task { await store.answer(request, with: .decline) } } label: {
                    Text("Decline").fixedSize(horizontal: !wraps, vertical: true).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("grant-request-decline")
            }
            if review.canAllow, let allow = request.allowAnswer {
                Button { Task { await store.answer(request, with: allow) } } label: {
                    Text(busy ? "Sending…" : request.fileOfferReview == nil ? allow.label : "Accept").fixedSize(horizontal: !wraps, vertical: true).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).companionProminentLabel()
                .accessibilityIdentifier("grant-request-allow")
            }
        }
    }
}

// MARK: - Search

/// Agent names and tasks, and projects, across every paired desktop. Offline desktops' results stay, dimmed.
struct CompanionSearchView: View {
    @Bindable var store: CompanionStore
    var recentAgents: [CompanionTarget] = []
    @State private var query = ""
    @State private var filter: CompanionAgentFilter = .all
    @Environment(\.companionPalette) private var palette

    var body: some View {
        let parentLines = CompanionAgentTree.parentLines(hosts: store.hosts, includingLocal: true)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let agents = trimmed.isEmpty ? store.agentsNeedsYouFirst().filter { filter.matches($0.status) }
            : store.allAgents.filter { "\($0.name) \($0.subtitle)".localizedCaseInsensitiveContains(trimmed) }
        let recent = recentAgents.compactMap { store.agent(for: $0) }.filter { filter.matches($0.status) }
        let projects = trimmed.isEmpty ? [] : store.projectEntries.filter { $0.project.name.localizedCaseInsensitiveContains(trimmed) }
        List {
            if trimmed.isEmpty {
                Section {
                    CompanionChips(options: CompanionAgentFilter.allCases.map { value in
                        (value, value == .sleeping ? "Asleep" : value.label)
                    }, selection: $filter)
                    .accessibilityIdentifier("companion-search-filters")
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                }
                if !recent.isEmpty {
                    Section("Recent") {
                        ForEach(recent) { agent in
                            agentRow(agent, parentLine: parentLines[agent.id], identifier: "search-recent-\(agent.id.hostID)-\(agent.id.agentID)")
                        }
                    }
                }
                if agents.isEmpty {
                    ContentUnavailableView("No agents", systemImage: "sparkles",
                                           description: Text(store.hosts.isEmpty ? "Pair a computer to see its agents." : "No agents match this filter."))
                        .listRowBackground(Color.clear)
                }
            } else if agents.isEmpty && projects.isEmpty {
                ContentUnavailableView.search(text: trimmed).listRowBackground(Color.clear)
            }
            if !agents.isEmpty {
                Section(trimmed.isEmpty ? "All agents · \(agents.count)" : "Agents") {
                    ForEach(agents) { agent in
                        agentRow(agent, parentLine: parentLines[agent.id], identifier: "agent-\(agent.id.hostID)-\(agent.id.agentID)")
                    }
                }
            }
            if !projects.isEmpty {
                Section("Projects") {
                    ForEach(projects) { entry in
                        NavigationLink(value: CompanionRoute.project(entry.id)) {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.project.name)
                                    Text("\(entry.project.agents.count) agents · \(entry.machineNames)").font(.subheadline).foregroundStyle(Color(palette.secondaryLabel))
                                }
                            } icon: { Image(systemName: "folder") }
                        }
                        .listRowBackground(CompanionCardBackground())
                    }
                }
            }
        }
        .companionListStyle()
        .navigationTitle("Search")
        .searchable(text: $query, prompt: "Agents, tasks and projects")
    }

    private func agentRow(_ agent: CompanionAgent, parentLine: String?, identifier: String) -> some View {
        let host = store.host(for: agent.id)
        let hostTag = host.flatMap { host -> String? in
            if host.showsCurrentWork { return store.hosts.count > 1 ? host.name : nil }
            return store.hosts.count > 1 ? "\(host.name) · Offline" : "Offline"
        }
        return CompanionAgentLink(value: agent.id) {
            CompanionAgentListRow(agent: agent, hostTag: hostTag,
                                  detail: store.projectName(for: agent.id), parentLine: parentLine)
        }
        .accessibilityIdentifier(identifier)
        .modifier(CompanionAgentMenu(target: agent.id))
        .opacity(host?.showsCurrentWork == false ? 0.5 : 1)
        .listRowBackground(CompanionCardBackground())
    }
}
