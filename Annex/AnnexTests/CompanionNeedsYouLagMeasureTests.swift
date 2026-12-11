import XCTest
import SwiftUI
@testable import ClubhouseGo
import ClubhouseTransport

/// #1127: after opening an agent from the Dispatcher's "needs you" banner, the app lags until you go back to the
/// Dispatcher. Mounts the real root on the Dispatcher tab with a waiting agent whose chat is a few hundred messages,
/// then applies catalog updates at a steady rate (what a connected desktop with working agents sends) and measures
/// main-thread busy time. The same updates are measured on the Dispatcher itself and with the agent opened from Home,
/// so only the screen differs. Each run logs `NEEDS_YOU_LAG`.
@MainActor final class CompanionNeedsYouLagMeasureTests: XCTestCase {
    private enum Screen: String { case dispatcher, agentFromDispatcher, agentFromHome }

    private func measure(_ screen: Screen, messages: Int = 400, identical: Bool = false, updates: Int = 24, every: Duration = .milliseconds(250)) async throws -> (total: Int, longest: Int) {
        let waiting = CompanionPreviewService.target
        let service = NeedsYouLagService(waiting: waiting, messages: messages)
        let store = CompanionStore(service: service)
        var hosts = CompanionPreviewService.hosts(now: Date(), dispatcher: true)
        store.apply(.hosts(hosts))
        await store.load(CompanionPreviewService.dispatcherTarget)
        let suite = "NeedsYouLag.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = CompanionPreferences(defaults: defaults)
        preferences.lastTab = screen == .agentFromHome ? .home : .dispatcher
        if screen != .dispatcher { store.selection = waiting }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        let root = UIHostingController(rootView: CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {}))
        window.rootViewController = root; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible(); store.shutdown(); defaults.removePersistentDomain(forName: suite) }
        if screen != .dispatcher {
            try await Task.sleep(for: .seconds(1))
            if !store.conversation(for: waiting).isLoaded { await store.load(waiting) }
            await waitForCondition(timeout: 10, "the waiting agent's chat loaded") { store.conversation(for: waiting).isLoaded }
        }
        // Let opening settle, so the measurement is the screen's steady state.
        try await Task.sleep(for: .seconds(2))
        let telemetry = AnnexTelemetry.shared
        let wasEnabled = telemetry.isEnabled
        telemetry.setEnabled(true)
        defer { telemetry.setEnabled(wasEnabled) }
        _ = telemetry.drainSummaries()
        let meter = NeedsYouLagMeter()
        meter.start()
        let cedar = CompanionTarget(hostID: waiting.hostID, projectID: "clubhouse", agentID: "cedar")
        for update in 0..<updates {
            // A working agent's status and activity change, as each status patch or catalog read applies them.
            for p in hosts[0].projects.indices where !identical {
                for a in hosts[0].projects[p].agents.indices where hosts[0].projects[p].agents[a].id == cedar {
                    hosts[0].projects[p].agents[a].status = update.isMultiple(of: 2) ? .idle : .working
                    hosts[0].projects[p].agents[a].lastActivity = Date()
                }
            }
            store.apply(.hosts(hosts))
            try await Task.sleep(for: every)
        }
        meter.stop()
        let operations = telemetry.drainSummaries().map { "\($0.operation.rawValue):n=\($0.count),total=\(Int($0.totalMs)),max=\(Int($0.maxMs)),slow=\($0.slow)" }
        print("NEEDS_YOU_LAG_OPS screen=\(screen.rawValue) messages=\(messages) identical=\(identical) selection=\(store.selection?.agentID ?? "none") \(operations.joined(separator: " "))")
        print("NEEDS_YOU_LAG screen=\(screen.rawValue) messages=\(messages) identical=\(identical) updates=\(updates) busy_total_ms=\(meter.totalMS) longest_ms=\(meter.longestMS) history_reads=\(service.historyReads)")
        return (meter.totalMS, meter.longestMS)
    }

    func testCatalogUpdatesCostTheSameOnTheAgentOpenedFromTheDispatcher() async throws {
        let dispatcher = try await measure(.dispatcher)
        let fromHome = try await measure(.agentFromHome)
        let fromHomeShort = try await measure(.agentFromHome, messages: 100)
        let fromHomeIdentical = try await measure(.agentFromHome, identical: true)
        let fromDispatcher = try await measure(.agentFromDispatcher)
        print("NEEDS_YOU_LAG_SUMMARY dispatcher=\(dispatcher) fromHome=\(fromHome) fromHome100=\(fromHomeShort) fromHomeIdentical=\(fromHomeIdentical) fromDispatcher=\(fromDispatcher)")
    }
}

/// Main-thread busy time from run-loop wake-ups: total awake time and the longest single awake stretch.
@MainActor private final class NeedsYouLagMeter {
    private var observers: [CFRunLoopObserver] = []
    private var awakeSince: CFTimeInterval?
    private(set) var totalMS = 0
    private(set) var longestMS = 0
    private var total = 0.0, longest = 0.0

    func start() {
        awakeSince = CACurrentMediaTime()
        for (activity, order) in [(CFRunLoopActivity.afterWaiting, CFIndex(0)), (.beforeWaiting, CFIndex.max)] {
            let observer = CFRunLoopObserverCreateWithHandler(nil, activity.rawValue, true, order) { [weak self] _, activity in
                MainActor.assumeIsolated { self?.note(activity) }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            observers.append(observer!)
        }
    }
    func stop() {
        note(.beforeWaiting)
        for observer in observers { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observers = []
        totalMS = Int(total); longestMS = Int(longest)
    }
    private func note(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        if activity == .afterWaiting { awakeSince = now; return }
        guard let since = awakeSince else { return }
        let stretch = (now - since) * 1_000
        total += stretch; longest = max(longest, stretch); awakeSince = nil
    }
}
