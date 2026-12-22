import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// A computer that stays off settles into a calm offline state instead of spinning for as long as the outage lasts.
@MainActor @Suite struct CompanionSettledOfflineTests {
    private typealias Harness = LiveServiceHarness

    /// Every connection the service reported for the fixture host, without repeats.
    @MainActor private final class History {
        nonisolated deinit {}
        private(set) var states: [CompanionConnection] = []
        private(set) var reports = 0
        private var task: Task<Void, Never>?
        init(_ service: CompanionLiveService) {
            let events = service.events()
            task = Task { [weak self] in
                for await event in events {
                    guard case .hosts(let hosts) = event, let host = hosts.first(where: { $0.id == LiveServiceHarness.hostID }) else { continue }
                    self?.reports += 1
                    if self?.states.last != host.connection { self?.states.append(host.connection) }
                }
            }
        }
        func reset() { states = states.last.map { [$0] } ?? [] }
        func stop() { task?.cancel() }
    }

    private func start(_ clock: AnnexManualClock) async throws -> Harness {
        try await Harness.start(prepare: { $0.reconnectClock = clock.clock })
    }
    private func fail(_ harness: Harness, attempt: Int) async {
        await harness.transport.emit(.connection(.reconnecting(attempt: attempt, delaySeconds: 1)))
    }
    private func settle(_ harness: Harness) async throws {
        for attempt in 1...CompanionLiveService.settledOfflineAttemptThreshold { await fail(harness, attempt: attempt) }
        try await harness.waitUntil { harness.host?.connection == .offline }
    }

    // MARK: Brief reconnect, then settled

    @Test func briefReconnectSettlesOfflineAfterABoundedNumberOfAttempts() async throws {
        let clock = AnnexManualClock()
        let harness = try await start(clock)
        defer { harness.stop() }
        let history = History(harness.service)
        defer { history.stop() }
        try await harness.waitUntil { history.states == [.connected] }
        let lost = clock.now
        for attempt in 1..<CompanionLiveService.settledOfflineAttemptThreshold {
            await fail(harness, attempt: attempt)
            try await harness.waitUntil { history.reports >= attempt + 1 }
            #expect(harness.host?.connection == .reconnecting, "Attempt \(attempt) is still a brief reconnect")
            clock.advance(by: .seconds(1))
        }
        await fail(harness, attempt: CompanionLiveService.settledOfflineAttemptThreshold)
        try await harness.waitUntil { harness.host?.connection == .offline }
        #expect(history.states == [.connected, .reconnecting, .offline])
        #expect(harness.host?.lastSeen == lost, "Stamped when the connection was lost, not when it settled")
        #expect(harness.host?.projects.isEmpty == false && harness.host?.hasLoadedCatalog == true, "The cached catalog stays")
        #expect(clock.sleeperCount == 0, "Settling leaves no timer behind")
    }

    @Test func aHangingAttemptSettlesByTimeWithoutAnyFailureReport() async throws {
        let clock = AnnexManualClock()
        // The scripted transport connects without reporting; only the fixture's own events move this host.
        let harness = try await Harness.start(prepare: { $0.reconnectClock = clock.clock })
        defer { harness.stop() }
        await fail(harness, attempt: 1)
        try await harness.waitUntil { harness.host?.connection == .reconnecting }
        await clock.waitForSleeper(due: .seconds(20))
        clock.advance(by: .seconds(19))
        for _ in 0..<20 { await Task.yield() }
        #expect(harness.host?.connection == .reconnecting)
        clock.advance(by: .seconds(1))
        try await harness.waitUntil { harness.host?.connection == .offline }
    }

    @Test func aDropAfterRecoveryEarnsItsOwnBriefReconnect() async throws {
        let clock = AnnexManualClock()
        let harness = try await start(clock)
        defer { harness.stop() }
        try await settle(harness)
        await harness.transport.emit(.connection(.connected))
        try await harness.waitUntil { harness.host?.connection == .connected }
        // The transport's own attempt number keeps climbing across short connections. Each drop is still brief first.
        await fail(harness, attempt: 9)
        try await harness.waitUntil { harness.host?.connection == .reconnecting }
    }

    // MARK: Background attempts

    @Test func backgroundAttemptsNeverSpinASettledHostAndRecoverStraightToSynchronizing() async throws {
        let clock = AnnexManualClock()
        let harness = try await start(clock)
        defer { harness.stop() }
        try await settle(harness)
        let seen = harness.host?.lastSeen
        let history = History(harness.service)
        defer { history.stop() }
        try await harness.waitUntil { history.states == [.offline] }
        var reachability = 0
        harness.service.onUnreachable = { _ in reachability += 1 }
        for attempt in 5...60 {
            await fail(harness, attempt: attempt)
            if attempt % 10 == 0 { await harness.transport.emit(.connection(.connecting)) }
            if attempt % 8 == 0 { try await harness.waitUntil { reachability == attempt - 4 } }
            clock.advance(by: .seconds(60))
        }
        try await harness.waitUntil { reachability == 56 }
        #expect(history.states == [.offline])
        #expect(history.reports == 1, "Attempts that change nothing on screen report nothing")
        #expect(harness.host?.lastSeen == seen)

        await harness.transport.emit(.resyncRequired(.reconnected))
        await harness.transport.emit(.connection(.connected))
        try await harness.waitUntil { history.states.last == .connected }
        #expect(history.states == [.offline, .synchronizing, .connected])
    }

    @Test func aProbeThatOpensButDropsBeforeItIsReadyReturnsToOffline() async throws {
        let clock = AnnexManualClock()
        let harness = try await start(clock)
        defer { harness.stop() }
        try await settle(harness)
        let history = History(harness.service)
        defer { history.stop() }
        try await harness.waitUntil { history.states == [.offline] }
        await harness.transport.pauseNextRead("capabilities")
        await harness.transport.emit(.resyncRequired(.reconnected))
        try await harness.waitUntil { harness.host?.connection == .synchronizing }
        await fail(harness, attempt: 12)
        try await harness.waitUntil { harness.host?.connection == .offline }
        await harness.transport.resumeRead("capabilities")
        #expect(history.states == [.offline, .synchronizing, .offline])
    }

    @Test func resumingAndMovingRoutesKeepASettledHostCalm() async throws {
        let clock = AnnexManualClock()
        let harness = try await start(clock)
        defer { harness.stop() }
        try await settle(harness)
        let history = History(harness.service)
        defer { history.stop() }
        try await harness.waitUntil { history.states == [.offline] }
        await harness.transport.setConnectSilently()
        await harness.service.suspend()
        await harness.service.resume()
        await harness.transport.emit(.connection(.connecting))
        await fail(harness, attempt: 1)
        try await harness.waitUntil { harness.host?.connection == .offline }
        for _ in 0..<50 { await Task.yield() }
        #expect(!history.states.contains(.connecting) && !history.states.contains(.reconnecting), "\(history.states)")
    }

    // MARK: Retry

    @Test func explicitRetryShowsABoundedAttemptThenSettlesAgain() async throws {
        let clock = AnnexManualClock()
        let harness = try await start(clock)
        defer { harness.stop() }
        try await settle(harness)
        let seen = harness.host?.lastSeen
        await harness.transport.setConnectSilently()
        let history = History(harness.service)
        defer { history.stop() }
        try await harness.waitUntil { history.states == [.offline] }
        for _ in 0..<2 {
            history.reset()
            await harness.service.reconnect(hostID: Harness.hostID)
            await harness.transport.emit(.connection(.connecting))
            try await harness.waitUntil { harness.host?.connection == .connecting }
            await fail(harness, attempt: 1)
            try await harness.waitUntil { harness.host?.connection == .reconnecting }
            clock.advance(by: .seconds(20))
            try await harness.waitUntil { harness.host?.connection == .offline }
            #expect(history.states == [.offline, .connecting, .reconnecting, .offline])
            clock.advance(by: .seconds(3600))
        }
        #expect(harness.host?.lastSeen == seen, "Failed retries never move last-seen")
    }

    /// Leaving a screen cancels its pull to refresh. The old connection is already gone by then, so stopping halfway
    /// would leave no subscription and no retry loop.
    @Test(arguments: ["disconnect", "connect"])
    func aReconnectWhoseCallerIsCancelledStillFinishes(step: String) async throws {
        let clock = AnnexManualClock()
        let harness = try await start(clock)
        defer { harness.stop() }
        try await settle(harness)
        let history = History(harness.service)
        defer { history.stop() }
        try await harness.waitUntil { history.states == [.offline] }
        let connects = await harness.transport.connectCount
        await harness.transport.pauseNextRead(step)
        let caller = Task { await harness.service.reconnect(hostID: Harness.hostID) }
        try await harness.waitUntil { await harness.transport.isReadPaused(step) }
        caller.cancel()
        await harness.transport.resumeRead(step)
        await caller.value
        #expect(await harness.transport.connectCount == connects + 1)
        try await harness.waitUntil { harness.host?.connection == .connected }
        #expect(!history.states.contains { if case .failed = $0 { true } else { false } }, "\(history.states)")
        // The transport's later reports still arrive, so its own retries keep recovering this computer.
        await fail(harness, attempt: 1)
        try await harness.waitUntil { harness.host?.connection == .reconnecting }
        await harness.transport.emit(.connection(.connected))
        try await harness.waitUntil { harness.host?.connection == .connected }
    }

    // MARK: Last seen

    @Test func lastSeenTextIsCalmWhenUnknownAndNeverInTheFuture() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var host = CompanionHost(id: "mac", name: "Studio Mac", endpoint: "", connection: .offline, projects: [])
        #expect(host.connectionLabel(now: now) == "Offline")
        #expect(host.connectionSentence(now: now) == "Studio Mac is offline")
        host.lastSeen = now.addingTimeInterval(-4 * 3600)
        #expect(host.connectionLabel(now: now) == "Offline · last seen 4h ago")
        #expect(host.connectionSentence(now: now) == "Studio Mac is offline · last seen 4h ago")
        host.lastSeen = now.addingTimeInterval(500)
        #expect(host.connectionLabel(now: now) == "Offline · last seen just now")
        host.lastSeen = Date(timeIntervalSinceReferenceDate: .nan)
        #expect(host.connectionLabel(now: now) == "Offline")
        host.lastSeen = now.addingTimeInterval(-60)
        for connection in [CompanionConnection.connecting, .reconnecting, .synchronizing, .connected, .failed("lost")] {
            host.connection = connection
            #expect(host.connectionLabel(now: now) == connection.label, "Only a settled offline state shows a time")
        }
    }

    @Test func lastSeenCacheIsBoundedAndDisabledWithoutDefaults() throws {
        let suite = "CompanionSettledOfflineTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cache = CompanionLastSeenCache(defaults: defaults)
        for index in 0..<(CompanionLastSeenCache.hostLimit + 3) {
            cache.remember(hostID: "h\(index)", date: Date(timeIntervalSince1970: Double(1000 + index)))
        }
        #expect(cache.read().count == CompanionLastSeenCache.hostLimit)
        #expect(cache.read()["h0"] == nil && cache.read()["h34"] == Date(timeIntervalSince1970: 1034))
        cache.remove(hostID: "h34")
        #expect(cache.read()["h34"] == nil)
        CompanionLastSeenCache().remember(hostID: "x", date: .now)
        #expect(CompanionLastSeenCache().read().isEmpty)
    }

    @Test func lastSeenSurvivesARelaunchAndIsForgottenWithTheComputer() async throws {
        let suite = "CompanionSettledOfflineTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cache = CompanionLastSeenCache(defaults: defaults)
        let seen = Date(timeIntervalSince1970: 1_700_000_000)
        cache.remember(hostID: Harness.hostID, date: seen)
        let icons = CompanionIconStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let service = CompanionLiveService(iconStore: icons, lastSeenCache: cache)
        let store = CompanionStore(service: service)
        store.start()
        defer { store.stop() }
        let transport = await ScriptedAnnexTransport()
        await transport.setConnectSilently()
        await service.register(.init(host: try Harness.trustedHost(), alias: "Fixture", transport: transport))
        await transport.emit(.connection(.connecting))
        for attempt in 1...4 { await transport.emit(.connection(.reconnecting(attempt: attempt, delaySeconds: 1))) }
        for _ in 0..<1000 where store.hosts.first?.connection != .offline { try await Task.sleep(for: .milliseconds(5)) }
        let host = try #require(store.hosts.first)
        #expect(host.connection == .offline && host.lastSeen == seen)
        #expect(host.connectionLabel(now: seen.addingTimeInterval(7200)) == "Offline · last seen 2h ago")
        service.remove(hostID: Harness.hostID)
        #expect(cache.read().isEmpty)
    }

    // MARK: Presentation

    @Test func settledHostsShowNoProgressAnywhere() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000), seen = now.addingTimeInterval(-4 * 3600)
        var host = CompanionPreviewService.hosts(now: now, helperPresets: true, autoQuota: true)[0]
        host.connection = .offline; host.lastSeen = seen

        let notice = CompanionConnectionNotice(hosts: [host], now: now)
        #expect(notice.title == "Studio Mac is offline · last seen 4h ago")
        #expect(!notice.isInProgress && notice.retryHostIDs == [host.id])

        let status = CompanionRecoveryStatus(connection: .offline, isLoading: true, requiresResync: true, error: nil, lastSeen: seen)
        #expect(!status.isInProgress && status.retryAction == .reconnect && status.title == "Offline")
        #expect(status.headline(hostName: nil, now: now) == "Offline · last seen 4h ago")
        #expect(status.headline(hostName: "Studio Mac", now: now) == "Studio Mac is offline · last seen 4h ago")
        let recovering = CompanionRecoveryStatus(connection: .reconnecting, isLoading: false, requiresResync: false, error: nil, lastSeen: seen)
        #expect(recovering.isInProgress && recovering.headline(hostName: "Studio Mac", now: now) == "Reconnecting…")

        let attention = try #require(CompanionAttentionAvailability(hosts: [host], now: now).unavailableHosts.first)
        #expect(!attention.isConnecting && attention.retryHostID == host.id)
        #expect(attention.title == "Studio Mac is offline · last seen 4h ago")

        let group = CompanionPlanLimitsGroup(host: host)
        #expect(!group.canRead && group.canRetryConnection)
        #expect(group.unavailableText(now: now) == "Studio Mac is offline · last seen 4h ago")
        host.connection = .reconnecting
        #expect(!CompanionPlanLimitsGroup(host: host).canRetryConnection, "A brief reconnect needs no second request")
        host.connection = .connected
        #expect(!CompanionPlanLimitsGroup(host: host).canRetryConnection)
    }

    @Test func planLimitsNeverReadASettledHost() async {
        var host = CompanionPreviewService.hosts(now: .now, helperPresets: true, autoQuota: true)[0]
        host.connection = .offline
        let screen = CompanionPlanLimitsScreen()
        var reads = 0
        await screen.refresh(hosts: [host]) { _ in reads += 1; return CompanionPreviewService.planLimitsPage }
        #expect(reads == 0 && screen.readings.isEmpty)
    }

    @Test func aSettledHostDoesNotHoldTheDispatcherLaunch() {
        var host = CompanionHost(id: "mac", name: "Mac", endpoint: "", connection: .reconnecting, projects: [])
        func resolution() -> CompanionDispatcherLaunchResolution {
            .resolve(desktops: [], pairedHostIDs: ["mac"], restorationComplete: true, hosts: [host])
        }
        #expect(resolution() == .waiting, "A brief reconnect may still bring the Dispatcher")
        host.connection = .offline
        #expect(resolution() == .unavailable)
        host.dispatcher = .init(enabled: true)
        #expect(host.dispatcher?.isLoading == true && resolution() == .unavailable)
    }
}
