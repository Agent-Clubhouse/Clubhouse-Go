import Foundation
import Observation
import Testing
@testable import CompanionDomain

/// Narrow root observation guards (#1204):
/// - `CompanionStore.hasHosts` only notifies when host presence flips between empty and non-empty.
/// - `CompanionPreferences` skips no-op `UserDefaults` writes when values are unchanged.
@MainActor struct CompanionRootObservationDomainTests {
    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        func reset() { lock.withLock { count = 0 } }
        var value: Int { lock.withLock { count } }
    }

    @Test func hasHostsOnlyNotifiesOnEmptyToNonEmptyTransitions() {
        let store = CompanionStore(service: CompanionPreviewService(showsDispatcher: true))
        #expect(!store.hasHosts)

        var hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        let notifications = AtomicCounter()
        withObservationTracking { _ = store.hasHosts } onChange: { notifications.increment() }
        store.apply(.hosts(hosts))
        #expect(store.hasHosts)
        #expect(notifications.value == 1)

        // Updating an agent's status while hosts stay non-empty must not notify `hasHosts`.
        notifications.reset()
        withObservationTracking { _ = store.hasHosts } onChange: { notifications.increment() }
        for p in hosts[0].projects.indices {
            for a in hosts[0].projects[p].agents.indices {
                hosts[0].projects[p].agents[a].status = hosts[0].projects[p].agents[a].status == .working ? .idle : .working
            }
        }
        store.apply(.hosts(hosts))
        #expect(store.hasHosts)
        #expect(notifications.value == 0)

        // Transitioning back to empty fires the still-armed observer from above exactly once.
        store.apply(.hosts([]))
        #expect(!store.hasHosts)
        #expect(notifications.value == 1)
    }

    @Test func preferencesSkipsUnchangedWritesToUserDefaults() throws {
        let suite = "companion-prefs-noop-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = CompanionPreferences(defaults: defaults)
        var host = CompanionPreviewService.hosts(now: .now, dispatcher: true)[0]
        let desktop = try #require(CompanionDispatcherDesktop(host: host))
        preferences.dispatcherDesktops = [desktop]
        preferences.lastTab = .dispatcher
        preferences.lastHostID = "host-a"
        preferences.lastDispatcherHostID = "host-a"

        let writes = AtomicCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { _ in writes.increment() }
        defer { NotificationCenter.default.removeObserver(observer) }

        // Assigning identical values must not write to UserDefaults or fire didChangeNotification.
        preferences.dispatcherDesktops = [desktop]
        preferences.lastTab = .dispatcher
        preferences.lastHostID = "host-a"
        preferences.lastDispatcherHostID = "host-a"
        #expect(writes.value == 0)

        // Assigning a changed value still persists and notifies.
        preferences.lastTab = .home
        #expect(writes.value == 1)
        #expect(defaults.string(forKey: "companion.lastTab") == CompanionTab.home.rawValue)

        host.name = "Studio Renamed"
        let updatedDesktop = try #require(CompanionDispatcherDesktop(host: host))
        preferences.dispatcherDesktops = [updatedDesktop]
        #expect(writes.value == 2)
    }
}
