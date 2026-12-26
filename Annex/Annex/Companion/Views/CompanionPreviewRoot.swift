#if DEBUG
import SwiftUI
import FramebriarUI
import ClubhouseTransport

struct CompanionPreviewRoot: View {
    @State private var store = CompanionStore(service: CompanionPreviewService(streamsUpdates: ProcessInfo.processInfo.arguments.contains("--companion-preview-stream"),
                                                                                   showsHelperRequests: ProcessInfo.processInfo.arguments.contains("--companion-preview-helper-requests"),
                                                                                   showsTerminalAgent: ProcessInfo.processInfo.arguments.contains("--companion-preview-terminal-agent"),
                                                                                   showsLongBlocks: ProcessInfo.processInfo.arguments.contains("--companion-preview-long-blocks"),
                                                                                   showsLongReply: ProcessInfo.processInfo.arguments.contains("--companion-preview-long-reply"),
                                                                                   showsDispatcher: ProcessInfo.processInfo.arguments.contains("--companion-preview-dispatcher"),
                                                                                   showsMultipleDispatchers: ProcessInfo.processInfo.arguments.contains("--companion-preview-multiple-dispatchers"),
                                                                                   showsHelperIdentity: ProcessInfo.processInfo.arguments.contains("--companion-preview-helper-identity"),
                                                                                   showsHelperTree: ProcessInfo.processInfo.arguments.contains("--companion-preview-helper-tree"),
                                                                                   showsQuestions: ProcessInfo.processInfo.arguments.contains("--companion-preview-questions"),
                                                                                   showsContextWindow: ProcessInfo.processInfo.arguments.contains("--companion-preview-context-window"),
                                                                                   showsReadingScenario: ProcessInfo.processInfo.arguments.contains("--companion-preview-reading"),
                                                                                   showsEmptyConversation: ProcessInfo.processInfo.arguments.contains("--companion-preview-empty-chat"),
                                                                                   showsKeyboardInteractions: ProcessInfo.processInfo.arguments.contains("--companion-preview-keyboard-interactions"),
                                                                                   showsHelperPresets: ProcessInfo.processInfo.arguments.contains("--companion-preview-helper-presets"),
                                                                                   showsAutoQuota: ProcessInfo.processInfo.arguments.contains("--companion-preview-auto-quota")), draftPersistence: Self.previewDrafts())
    private static var didSeedDrafts = false
    private static func previewDrafts() -> CompanionLocalDrafts? {
        guard ProcessInfo.processInfo.arguments.contains("--companion-preview-persist-drafts") else { return nil }
        let suite = "companion-preview-dispatcher-drafts"
        if !didSeedDrafts {
            didSeedDrafts = true
            if !ProcessInfo.processInfo.arguments.contains("--companion-preview-keep-preferences") {
                UserDefaults.standard.removePersistentDomain(forName: suite)
            }
        }
        guard let defaults = UserDefaults(suiteName: suite) else { return nil }
        return CompanionLocalDrafts(defaults: defaults)
    }

    private static var didSeedPreferences = false
    /// Fresh each launch, so pins and idle marks from an earlier run don't change what UI tests see.
    /// Guarded per process so `AnnexApp.body` re-evaluations (e.g. `scenePhase` changes) cannot wipe
    /// persisted tabs or drafts written earlier in the same launch.
    @State private var preferences: CompanionPreferences = Self.previewPreferences()
    private static func previewPreferences() -> CompanionPreferences {
        let suite = ProcessInfo.processInfo.arguments.contains("--companion-preview-helper-tree") ? "companion-preview-tree" : "companion-preview"
        let shouldSeed = !didSeedPreferences
        didSeedPreferences = true
        if shouldSeed && !ProcessInfo.processInfo.arguments.contains("--companion-preview-keep-preferences") {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        if shouldSeed && ProcessInfo.processInfo.arguments.contains("--companion-preview-start-agents") {
            defaults.set("agents", forKey: "companion.lastTab")
        }
        let preferences = CompanionPreferences(defaults: defaults)
        if shouldSeed {
            if ProcessInfo.processInfo.arguments.contains("--companion-preview-search-recents") {
                for (project, agent) in [("clubhouse", "juniper"), ("website", "maple"), ("clubhouse", "cedar")] {
                    preferences.recordOpenedAgent(.init(hostID: "preview-studio", projectID: project, agentID: agent))
                }
            }
            if ProcessInfo.processInfo.arguments.contains("--companion-preview-start-dispatch") { preferences.lastTab = .dispatcher }
            if ProcessInfo.processInfo.arguments.contains("--companion-preview-start-home") { preferences.lastTab = .home }
        }
        return preferences
    }
    /// `--companion-preview-feedback`: an enrolled in-memory feedback client, for the Send feedback menu items.
    @State private var feedback: CompanionFeedbackPresenter? = ProcessInfo.processInfo.arguments.contains("--companion-preview-feedback")
        ? CompanionFeedbackPresenter(model: FramebriarShakePreview.fixtureModel(enrolled: true).0) : nil
    @State private var settingsCapture: CompanionFeedbackSettingsCapture?
    @State private var desktopToForget: CompanionHost?
    /// `--voice-mock`: voice calls against the DEBUG fake broker, with an approval for River mid-call.
    @State private var voice: CompanionVoiceController? = CompanionVoiceMockScenario.isRequested
        ? CompanionVoiceMockScenario.makeController(emitAttentionFor: CompanionPreviewService.target.agentID) : nil
    @State private var voiceAvailability = CompanionVoiceMockScenario.makeAvailability()
    @State private var voiceTarget: CompanionTarget?
    @State private var voiceMinimized = false
    /// `--voice-group-mock`: group calls against the DEBUG mock primary (#5189).
    @State private var groupCall: CompanionGroupCallController?
    @State private var rootSettings = CompanionRootSettings()
    var body: some View {
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-share-outbox") {
            normalPreview.modifier(CompanionSharePreview()).preferredColorScheme(Self.forcedColorScheme)
        } else if ProcessInfo.processInfo.arguments.contains("--companion-preview-agent-artifacts") {
            NavigationStack {
                CompanionAgentArtifactListView(store: store, target: CompanionPreviewService.target)
            }
            .preferredColorScheme(Self.forcedColorScheme)
            .task { store.start() }
        } else if ProcessInfo.processInfo.arguments.contains("--companion-preview-html-gallery") {
            CompanionHTMLFixtureGallery()
        } else if ProcessInfo.processInfo.arguments.contains("--companion-preview-sheet-chrome") {
            CompanionSheetChromeFixture(store: store, preferences: preferences)
                .preferredColorScheme(Self.forcedColorScheme)
        } else if ProcessInfo.processInfo.arguments.contains("--mobile-links-ui-testing") {
            CompanionLinkTapFixture(store: store)
        } else if CompanionPinnedBarsFixture.isEnabled {
            CompanionPinnedBarsFixture(store: store)
        } else if CompanionConversationHeaderFixture.isEnabled {
            CompanionConversationHeaderFixture()
        } else if CompanionRecoveryFixture.isEnabled {
            CompanionRecoveryFixture().preferredColorScheme(Self.forcedColorScheme)
        } else {
            // `--companion-preview-dark` / `-light`: that appearance for this launch only. Changing the simulator's
            // appearance from a UI test doesn't reliably reach the app on every runtime.
            if let voice {
                normalPreview
                    .modifier(CompanionVoiceHost(voice: voice, store: store, enabled: true, target: $voiceTarget, minimized: $voiceMinimized,
                                                 availability: voiceAvailability, group: groupCall, groupEnabled: rootSettings.voiceGroupEnabled))
                    .preferredColorScheme(Self.forcedColorScheme)
                    .onAppear {
                        if groupCall == nil, CompanionVoiceGroupMockScenario.isRequested {
                            groupCall = CompanionVoiceGroupMockScenario.makeController(voice: voice, isEnabled: { CompanionVoiceGroupSetting.isEnabled })
                        }
                    }
            } else {
                normalPreview.preferredColorScheme(Self.forcedColorScheme)
            }
        }
    }

    private static var forcedColorScheme: ColorScheme? {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--companion-preview-dark") { return .dark }
        if arguments.contains("--companion-preview-light") { return .light }
        return nil
    }

    private var normalPreview: some View {
        CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {
            $settingsCapture.releasingFeedbackScreenshot.wrappedValue = CompanionFeedbackSettingsCapture(window: CompanionFeedbackPresenter.keyWindow())
        },
                          isPreview: !ProcessInfo.processInfo.arguments.contains("--companion-preview-hide-banner"),
                          pairedHostIDs: store.hasReceivedHostReport ? Set(store.hosts.map(\.id)) : nil,
                          externalLaunchReady: store.hasReceivedHostReport)
            .task {
                await CompanionWakeFocusDiagnostics.prepare()
                CompanionUnicodeFocusFixture.seed(store)
                // Measurement fixture: begin with history already cached, without mounting its chat.
                if ProcessInfo.processInfo.arguments.contains("--companion-preview-cached-dispatcher") {
                    for _ in 0..<150 {
                        guard !Task.isCancelled else { return }
                        if store.hasReceivedHostReport {
                            await store.loadOnOpen(CompanionPreviewService.dispatcherTarget)
                            let chrome = store.conversationChrome(for: CompanionPreviewService.dispatcherTarget)
                            CompanionDispatcherWarmupDiagnostics.record(stage: 1, flags: ["loaded": chrome.isLoaded, "loading": chrome.isLoading, "resync": chrome.requiresResync, "streaming": chrome.hasStreamingAssistant,
                                "agent": store.agent(for: CompanionPreviewService.dispatcherTarget) != nil])
                            return
                        }
                        do { try await AnnexClock.live.sleep(.milliseconds(20)) } catch { return }
                    }
                }
            }
            .sheet(item: $settingsCapture.releasingFeedbackScreenshot) { capture in
                NavigationStack {
                    Form {
                        if ProcessInfo.processInfo.arguments.contains("--companion-preview-dispatcher-controls") {
                            Section("Preview computer reports") {
                                Button("Report Dispatcher off") { report(enabled: false) }
                                Button("Report Dispatcher on") { report(enabled: true) }
                                Button("Disconnect computer") { report(connection: .offline) }
                                Button("Reconnect computer") { report(connection: .connected) }
                            }
                        }
                        if ProcessInfo.processInfo.arguments.contains("--companion-preview-linked-projects") {
                            Section("Preview computer reports") {
                                Button("Report projects unlinked") { reportProjectLinks(linked: false) }
                                Button("Report projects linked") { reportProjectLinks(linked: true) }
                            }
                        }
                        if ProcessInfo.processInfo.arguments.contains("--companion-preview-home-scope-controls") {
                            Section("Preview Home scope") {
                                Button("Report Travel computer removed") {
                                    store.apply(.hosts(store.hosts.filter { $0.id != "preview-laptop" }))
                                }
                            }
                        }
                        if ProcessInfo.processInfo.arguments.contains("--companion-preview-home-summary-controls") {
                            Section("Preview Home counts") {
                                Button("Report two requests and no working agents") { reportHomeCounts() }
                                Button("Report Studio offline") { report(connection: .offline) }
                            }
                        }
                        CompanionSettingsSections(store: store, preferences: preferences, feedback: feedback?.model,
                            initialCapture: capture, pair: {}, forget: { desktopToForget = $0 })
                        CompanionBuildInfoSection()
                    }
                    .navigationTitle("Settings")
                    .navigationBarTitleDisplayMode(.inline)
                    .companionSheetChrome(kind: .readOnly, dismissIdentifier: "settings-close", onDismiss: {
                        CompanionUIActions.record(.close, on: .settings)
                        $settingsCapture.releasingFeedbackScreenshot.wrappedValue = nil
                    })
                    .companionTelemetryScreen(.settings)
                }
                .confirmationDialog("Forget \(desktopToForget?.name ?? "computer")?",
                    isPresented: $desktopToForget.isPresent(),
                    titleVisibility: .visible) {
                    Button("Forget computer", role: .destructive) {
                        CompanionUIActions.record(.confirm, on: .desktopSettings)
                        if let id = desktopToForget?.id { store.discardUnsent(hostID: id) }
                        store.apply(.hosts(store.hosts.filter { $0.id != desktopToForget?.id }))
                        desktopToForget = nil
                    }
                } message: { Text("This removes access from this device. Unsent messages and attachments for it are discarded. Running agents are unaffected.") }
                .companionTheme(preferences.sharedTheme(hosts: store.hosts))
            }
            .companionFeedbackEntryPoints(feedback)
            .companionFeedbackShake(feedback, enabled: true)
            .task { await feedback?.model?.setActive(true) }
    }
    private func report(enabled: Bool? = nil, connection: CompanionConnection? = nil) {
        var hosts = store.hosts
        guard let index = hosts.firstIndex(where: { $0.id == CompanionPreviewService.dispatcherTarget.hostID }) else { return }
        if let enabled { hosts[index].dispatcher?.enabled = enabled }
        if let connection { hosts[index].connection = connection }
        store.apply(.hosts(hosts))
    }
    private func reportProjectLinks(linked: Bool) {
        var hosts = store.hosts
        for index in hosts.indices {
            hosts[index].projectLinks = linked ? CompanionPreviewService.previewProjectLinks : .init(projectLinks: [])
        }
        store.apply(.hosts(hosts))
    }

    private func reportHomeCounts() {
        var hosts = store.hosts
        for host in hosts.indices {
            for project in hosts[host].projects.indices {
                for agent in hosts[host].projects[project].agents.indices {
                    if hosts[host].projects[project].agents[agent].status == .working {
                        hosts[host].projects[project].agents[agent].status = .approval
                    }
                }
            }
        }
        store.apply(.hosts(hosts))
    }
}
#endif
