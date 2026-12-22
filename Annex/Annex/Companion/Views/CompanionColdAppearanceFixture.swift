#if DEBUG
import SwiftUI

/// Fictional chrome only. No runtime, registry, credentials or transport is constructed.
struct CompanionColdAppearanceFixture: View {
    @State private var store: CompanionStore
    @State private var preferences: CompanionPreferences
    @State private var ready = false
    @State private var connected = false
    @State private var localIconReady = false
    // Keep the button, store and persisted seed on the same owners when App recreates this view.
    @State private var service: CompanionColdAppearanceService
    @State private var defaults: UserDefaults
    @State private var cache: CompanionAppearanceCache

    init() {
        let defaults = UserDefaults(suiteName: "cold-appearance-\(UUID())")!
        _defaults = State(initialValue: defaults)
        let cache = CompanionAppearanceCache(defaults: defaults)
        _cache = State(initialValue: cache)
        let service = CompanionColdAppearanceService(cache: cache)
        _service = State(initialValue: service)
        _store = State(initialValue: CompanionStore(service: service))
        _preferences = State(initialValue: CompanionPreferences(defaults: defaults, systemDeviceName: "Sample phone"))
    }
    var body: some View {
        Group {
            if ready {
                CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {},
                                  pairedHostIDs: [CompanionPreviewService.target.hostID])
                    .safeAreaInset(edge: .top) {
                        VStack {
                            Text("\(connected ? "live" : "cached");theme=\(preferences.sharedTheme(hosts: store.hosts).id);icon=\(localIconReady)")
                                .font(.caption2).accessibilityIdentifier("cold-appearance-state")
                            if !connected {
                                Button("Connect sample desktop") {
                                    Task {
                                        let data = Self.sampleIcon(fresh: true)
                                        let key = CompanionIconReference.inline(host: CompanionPreviewService.target.hostID,
                                            kind: .agent, id: CompanionPreviewService.dispatcherTarget.agentID, data: data)
                                        _ = await CompanionIconStore.shared.insert(data, for: key)
                                        localIconReady = await CompanionIconStore.shared.cachedImage(for: key, points: 72) != nil
                                        service.icon = key
                                        service.connect(); connected = true
                                    }
                                }
                                    .accessibilityIdentifier("cold-appearance-connect")
                            }
                        }
                    }
            } else { ProgressView("Preparing sample chrome") }
        }
        .preferredColorScheme(CompanionColdAppearanceService.cachedTheme.mode == .dark ? .dark : .light)
        .task {
            guard !ready else { return }
            let hostID = CompanionPreviewService.target.hostID
            let data = Self.sampleIcon()
            let key = CompanionIconReference.inline(host: hostID, kind: .agent, id: CompanionPreviewService.dispatcherTarget.agentID, data: data)
            _ = await CompanionIconStore.shared.insert(data, for: key)
            localIconReady = await CompanionIconStore.shared.cachedImage(for: key, points: 72) != nil
            service.icon = key
            let host = service.sampleHost(theme: Self.cachedTheme, icon: key)
            cache.remember(hostID: hostID, theme: Self.cachedTheme, icons: .init(agents: [key.id: key]))
            let seed = CompanionPreferences(defaults: defaults, systemDeviceName: "Sample phone")
            seed.lastTab = .dispatcher; seed.lastHostID = hostID; seed.lastDispatcherHostID = hostID
            seed.dispatcherDesktops = [CompanionDispatcherDesktop(host: host)!]
            // A new preference object over the same defaults instance, with no live host report. Its appearance comes
            // from the shared in-memory copy, not a disk read, so it also sees later `cache.remember` calls.
            preferences = CompanionPreferences(defaults: defaults, systemDeviceName: "Sample phone")
            ready = true
        }
    }
    private static var cachedTheme: CompanionDesktopTheme { CompanionColdAppearanceService.cachedTheme }
    private static func sampleIcon(fresh: Bool = false) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).pngData { context in
            (fresh ? UIColor(red: 0.1, green: 0.5, blue: 0.3, alpha: 1) : UIColor(red: 0.08, green: 0.2, blue: 0.55, alpha: 1)).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            UIColor.white.setFill()
            if fresh { context.cgContext.fill(CGRect(x: 18, y: 18, width: 28, height: 28)) }
            else { context.cgContext.fillEllipse(in: CGRect(x: 15, y: 15, width: 34, height: 34)) }
        }
    }
}

@MainActor final class CompanionColdAppearanceService: CompanionService {
    nonisolated deinit {}
    private let cache: CompanionAppearanceCache
    var icon: CompanionIconReference?
    private var continuation: AsyncStream<CompanionEvent>.Continuation?
    private var connected: Bool = false
    init(cache: CompanionAppearanceCache) { self.cache = cache }
    static var cachedTheme: CompanionDesktopTheme {
        var theme = CompanionPreviewService.appearanceTheme ?? .clubhouse
        theme.id = "sample-cached"; theme.name = "Sample cached theme"
        return theme
    }
    func sampleHost(theme: CompanionDesktopTheme, icon: CompanionIconReference?) -> CompanionHost {
        var host = CompanionPreviewService.hosts(now: .now, dispatcher: true)[0]
        host.name = "Sample desktop"; host.theme = theme
        host.dispatcher?.agent?.name = "Sample Dispatcher"
        host.dispatcher?.agent?.icon = icon
        return host
    }
    func events() -> AsyncStream<CompanionEvent> {
        AsyncStream {
            continuation = $0
            if connected { $0.yield(.hosts([freshHost])) }
        }
    }
    private var freshHost: CompanionHost {
        var theme = Self.cachedTheme; theme.id = "sample-fresh"; theme.name = "Sample fresh theme"
        theme.accent = CompanionRGB(hex: "#2e8659")!
        return sampleHost(theme: theme, icon: icon)
    }
    func connect() {
        connected = true
        let host = freshHost
        guard let theme = host.theme else { return }
        cache.remember(hostID: host.id, theme: theme, icons: .init(agents: icon.map { [$0.id: $0] } ?? [:]))
        continuation?.yield(.hosts([host]))
    }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        .init(items: [.message(.init(id: "sample-live", role: .assistant, text: "Fresh sample conversation."))])
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { throw CompanionServiceError.unavailable("Sample only") }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { throw CompanionServiceError.unavailable("Sample only") }
    func reconnect(hostID: String) async {}
}
#endif
