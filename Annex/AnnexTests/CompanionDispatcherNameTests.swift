import Testing
import SwiftUI
import ClubhouseTransport
@testable import ClubhouseGo

@MainActor @Suite(.serialized) struct CompanionDispatcherNameTests {
    private func host(_ id: String = "studio", name: String = "Navi") -> CompanionHost {
        var agent = CompanionAgent(id: .init(hostID: id, projectID: CompanionDispatcher.defaultProjectID, agentID: "dispatcher"),
                                   name: name, subtitle: "", status: .waiting)
        agent.isDispatcher = true
        return .init(id: id, name: id, endpoint: "", connection: .connected, projects: [],
                     dispatcher: .init(enabled: true, agent: agent))
    }

    @Test func titleFollowsTheVisibleDesktopAndCurrentAgentName() {
        var hosts = [host(), host("laptop", name: "Echo")]
        var navigation = CompanionNavigation(lastTab: .dispatcher, lastHostID: "studio")
        navigation.update(hosts: hosts)
        navigation.chooseDispatcher(hostID: "studio")
        #expect(navigation.dispatcherTitle(hosts: hosts) == "Navi")
        navigation.chooseDispatcher(hostID: "laptop")
        #expect(navigation.dispatcherTitle(hosts: hosts) == "Echo")
        hosts[1].dispatcher?.agent?.name = "Atlas"
        #expect(navigation.dispatcherTitle(hosts: hosts) == "Atlas", "Identity updates need no cached navigation refresh")
        navigation.chooseDispatcher(hostID: "studio")
        #expect(navigation.dispatcherTitle(hosts: hosts) == "Navi")
    }

    @Test func cachedNamesSurviveMissingReportsAndReportedUnavailableOrUnknownNamesUseTheGenericFallback() throws {
        let named = host()
        let cached = [CompanionDispatcherDesktop(host: named)!]
        var navigation = CompanionNavigation(lastTab: .dispatcher, cached: cached)
        // #444 keeps paired/cached Dispatchers visible while the current report is absent.
        // A missing report preserves known identity; a reported loading/unavailable state below does not.
        #expect(navigation.dispatcherTitle(hosts: []) == "Navi", "Use the selected paired desktop's cached Dispatcher name")
        let unknown = CompanionNavigation(lastTab: .dispatcher, cached: [])
        #expect(unknown.dispatcherTitle(hosts: []) == "Dispatcher", "No live or cached name means the generic role")
        // Preferences decode through this initializer, which canonicalizes persisted blank names.
        let blankCache = try JSONDecoder().decode([CompanionDispatcherDesktop].self,
            from: Data(#"[{"id":"studio","name":"studio","displayName":" \n\t"}]"#.utf8))
        #expect(blankCache.first?.displayName == "Dispatcher")
        let unnamed = CompanionNavigation(lastTab: .dispatcher, cached: blankCache)
        #expect(unnamed.dispatcherTitle(hosts: []) == "Dispatcher", "An empty cached name cannot produce a blank title")
        var loading = named
        loading.dispatcher?.agent = nil
        navigation.update(hosts: [loading])
        #expect(navigation.dispatcherTitle(hosts: [loading]) == "Dispatcher")
        var unavailable = named
        unavailable.dispatcher?.enabled = false
        #expect(navigation.dispatcherTitle(hosts: [unavailable]) == "Dispatcher")
        for name in ["", " \n\t"] {
            let unnamed = host(name: name)
            #expect(unnamed.dispatcher?.agent?.displayName == "Dispatcher")
            #expect(navigation.dispatcherTitle(hosts: [unnamed]) == "Dispatcher")
        }

    }

    @Test func exactControllerSnapshotNameNeedsNoSettingsToNameTheChat() throws {
        let named = host(name: "Dispatcher controller")
        #expect(named.dispatcherSettings == nil)
        var navigation = CompanionNavigation(lastTab: .dispatcher)
        navigation.update(hosts: [named])
        #expect(navigation.dispatcherTitle(hosts: [named]) == "Dispatcher controller")
        #expect(named.dispatcher?.agent?.displayName == "Dispatcher controller")
        let desktop = try #require(navigation.dispatcherDesktops.first)
        #expect(desktop.accessibilityLabel == "Dispatcher controller on studio")
        let cached = try JSONDecoder().decode(CompanionDispatcherDesktop.self, from: JSONEncoder().encode(desktop))
        #expect(cached.displayName == "Dispatcher controller")
    }

    @Test func placeCaptionsKeepTheDispatcherRoleAlongsideTheAgentName() {
        let named = host()
        let agent = named.dispatcher!.agent!
        let store = CompanionStore(service: CompanionPreviewService())
        store.hosts = [named]
        #expect(agent.displayName == "Navi")
        #expect(store.attentionItems().first?.agent.displayName == "Navi")
        #expect(store.attentionItems().first?.projectName == "Dispatcher")
        #expect(store.reviewEntries.first?.agent.displayName == "Navi")
        #expect(store.reviewEntries.first?.projectName == "Dispatcher")

        var unnamed = named
        unnamed.dispatcher?.agent?.name = ""
        store.hosts = [unnamed]
        #expect(store.attentionItems().first?.projectName == "Dispatcher")
        #expect(store.reviewEntries.first?.projectName == "Dispatcher")

        var projectAgent = agent
        projectAgent.isDispatcher = false
        projectAgent.name = "River"
        #expect(projectAgent.displayName == "River")
    }

    @Test func hostedTitleFollowsTheSelectedConversationWhileBothDesktopsStayMounted() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        store.start()
        // Consume the preview's initial catalog before replacing it with two named Dispatchers.
        for _ in 0..<100 {
            if !store.hosts.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let hosts = [host(), host("laptop", name: "Echo")]
        store.hosts = hosts
        store.selection = hosts[0].dispatcher?.agent?.id
        let suite = "CompanionDispatcherNameTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let preferences = CompanionPreferences(defaults: defaults)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.rootViewController = UIHostingController(rootView: CompanionRootView(store: store, preferences: preferences,
                                                                                   onPair: {}, onSettings: {})
            // The full-screen Dispatcher only admits in an active scene, like the app's real root (#937).
            .environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            store.stop()
            window.isHidden = true
            window.rootViewController = nil
            defaults.removePersistentDomain(forName: suite)
        }
        // Since #937 the Dispatcher opens full screen in its own hosting controller above the tab root, whose
        // first navigation bar is Home ("Clubhouse"). Read the bar inside the shown Dispatcher presentation.
        func navigationTitle(in controller: UIViewController) -> String? {
            if let navigation = controller as? UINavigationController, navigation.viewIfLoaded?.window != nil {
                return navigation.navigationBar.topItem?.title
            }
            return controller.children.lazy.compactMap { navigationTitle(in: $0) }.first
        }
        func title(in root: UIViewController) -> String? {
            let dispatcher = root.children.last { child in
                child is UIHostingController<AnyView> && child.viewIfLoaded?.window != nil && child.view.isHidden == false
            }
            return dispatcher.flatMap { navigationTitle(in: $0) }
        }
        func awaitTitle(_ expected: String) async throws {
            for _ in 0..<100 {
                window.layoutIfNeeded()
                if title(in: window.rootViewController!) == expected { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(title(in: window.rootViewController!) == expected)
        }
        try await awaitTitle("Navi")
        store.selection = hosts[1].dispatcher?.agent?.id
        try await awaitTitle("Echo")
        store.hosts[1].dispatcher?.agent?.name = "Atlas"
        try await awaitTitle("Atlas")
        store.hosts[1].dispatcher?.agent?.name = "Dispatcher controller"
        try await awaitTitle("Dispatcher controller")
        var settings = CompanionPreviewService.previewDispatcherSettings
        settings.agentID = hosts[1].dispatcher!.agent!.id.agentID
        settings.identity.name = "Echo"
        store.hosts[1].dispatcherSettings = settings
        try await awaitTitle("Echo")
        store.selection = hosts[0].dispatcher?.agent?.id
        try await awaitTitle("Navi")
    }
}
