import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Opening or returning to the app: each computer connects on its own route at once, and only what a connection needs
/// stands between it and `.connected`.
@MainActor @Suite struct CompanionWakeCriticalPathTests {
    private typealias Harness = LiveServiceHarness

    /// Holds a route search until released, whatever happens to its caller.
    private actor Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var waiting = false
        func hold() async { waiting = true; await withCheckedContinuation { continuation = $0 } }
        func release() { waiting = false; continuation?.resume(); continuation = nil }
    }

    private static let sleeperID = "fe:dc:ba:98:76:54:32:10:fe:dc:ba:98:76:54:32:10"
    private static func registration(_ hostID: String, address: String, alias: String, transport: any AnnexTransporting) throws -> AnnexTransportRegistry.Registration {
        .init(host: try TrustedAnnexHost(endpoint: AnnexEndpoint(host: address, port: 8443), verifiedHostID: hostID,
                                         verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "01", count: 32))),
              alias: alias, transport: transport)
    }
    private func count(_ route: String, _ transport: ScriptedAnnexTransport) async -> Int {
        await transport.readRoutes.filter { $0.name == route }.count
    }
    private static let networkFeature: AnnexJSON = .object([
        "version": .integer(1), "path": .string("/api/v1/mobile/network"), "membersPath": .string("/api/v1/mobile/network/members"),
        "event": .string("network:changed"), "pairField": .string("network"),
    ])
    private static let networkView: AnnexJSON = .object([
        "version": .integer(1), "joined": .bool(false), "members": .array([]), "removals": .array([]),
    ])

    // MARK: Routes

    @Test func anAwakeComputerReconnectsWhileASleepingOneSearchesItsRoutes() async throws {
        let clock = AnnexManualClock(), search = Gate()
        var stalled: [String] = []
        let h = try await Harness.start(prepare: { service in
            service.connectFailoverClock = clock.clock
            service.onConnectStalled = { hostID in stalled.append(hostID); Task { await search.hold() } }
        })
        defer { h.stop() }
        let sleeper = await ScriptedAnnexTransport()
        await h.service.register(try Self.registration(Self.sleeperID, address: "10.0.0.2", alias: "Sleeper", transport: sleeper))
        defer { h.service.remove(hostID: Self.sleeperID) }
        func sleeping() -> CompanionConnection? { h.store.hosts.first { $0.id == Self.sleeperID }?.connection }
        try await h.waitUntil { sleeping() == .connected }
        await h.service.suspend()
        await sleeper.setConnectSilently()

        await h.service.resume()
        // No time has passed on the failover clock, so nothing here waited for any route search.
        try await h.waitUntil { h.host?.connection == .connected }
        #expect(stalled.isEmpty)
        await sleeper.emit(.connection(.connecting))
        try await h.waitUntil { sleeping() == .connecting }
        #expect(await sleeper.connectCount == 2, "The sleeping computer's own attempt started alongside")

        await clock.waitForSleepers()
        clock.advance(by: h.service.connectFailoverGrace)
        try await h.waitUntil { await search.waiting }
        #expect(stalled == [Self.sleeperID], "Only the computer that didn't answer looks for another route")
        #expect(h.host?.connection == .connected)
        #expect(await h.transport.connectCount == 2)
        await search.release()
    }

    @Test(arguments: [false, true]) func aDeadRouteFailsOverWithinTheGrace(coldLaunch: Bool) async throws {
        let clock = AnnexManualClock()
        let lan = await ScriptedAnnexTransport(), tailscale = await ScriptedAnnexTransport()
        if coldLaunch { await lan.setConnectSilently() }
        let moved = try Self.registration(Harness.hostID, address: "100.64.0.1", alias: "Moved", transport: tailscale)
        var stalled = 0
        let service = CompanionLiveService()
        service.connectFailoverClock = clock.clock
        service.onConnectStalled = { [weak service] _ in stalled += 1; Task { await service?.register(moved) } }
        let store = CompanionStore(service: service)
        store.start()
        let h = LiveServiceHarness(transport: lan, service: service, store: store)
        defer { h.stop() }
        let saved = try Self.registration(Harness.hostID, address: "10.0.0.1", alias: "Home", transport: lan)
        await service.register(saved, watchesForStall: coldLaunch)
        if !coldLaunch {
            try await h.waitUntil { h.host?.connection == .connected }
            await service.suspend()
            await lan.setConnectSilently()
            await service.resume()
        }
        await lan.emit(.connection(.connecting))
        try await h.waitUntil { h.host?.connection == .connecting }
        await clock.waitForSleeper(due: service.connectFailoverGrace)
        #expect(service.connectFailoverGrace < .seconds(1))
        clock.advance(by: service.connectFailoverGrace)
        try await h.waitUntil { h.host?.connection == .connected }
        #expect(h.host?.endpoint == "100.64.0.1:8443")
        #expect(service.hasRegistration(moved))
        #expect(clock.sleeperCount == 0, "The new route starts no second search, so two slow routes can't trade places")
        #expect(stalled == 1)
    }

    @Test func aRouteThatAnswersOrIsPutAwayNeverStartsASearch() async throws {
        let clock = AnnexManualClock()
        var stalled = 0
        let h = try await Harness.start(prepare: { service in
            service.connectFailoverClock = clock.clock
            service.onConnectStalled = { _ in stalled += 1 }
        })
        defer { h.stop() }
        await h.service.suspend()

        // It answered but is still loading: a slow computer, not a dead route.
        await h.transport.pauseNextRead("capabilities")
        await h.service.resume()
        try await h.waitUntil { await h.transport.isReadPaused("capabilities") }
        #expect(h.host?.connection == .synchronizing)
        #expect(!h.service.awaitsRoute(hostID: Harness.hostID))
        try await h.waitUntil { clock.sleeperCount == 0 }
        clock.advance(by: .seconds(5))
        await h.transport.resumeRead("capabilities")
        try await h.waitUntil { h.host?.connection == .connected }

        // Backgrounded before the grace ran out.
        await h.service.suspend()
        await h.transport.setConnectSilently()
        await h.service.resume()
        await clock.waitForSleepers()
        #expect(h.service.awaitsRoute(hostID: Harness.hostID))
        await h.service.suspend()
        #expect(!h.service.awaitsRoute(hostID: Harness.hostID))
        try await h.waitUntil { clock.sleeperCount == 0 }
        clock.advance(by: .seconds(5))

        // A reported failure already searches through `onUnreachable`.
        await h.service.resume()
        await clock.waitForSleepers()
        await h.transport.emit(.connection(.reconnecting(attempt: 1, delaySeconds: 1)))
        try await h.waitUntil { h.host?.connection == .reconnecting && clock.sleeperCount == 0 }
        #expect(stalled == 0)
    }

    // MARK: After connected

    @Test func membershipIsReadAfterConnectedAndOverlappingRefreshesShareOneFollowUp() async throws {
        var views = 0
        let h = try await Harness.start(configure: { transport in
            await transport.setFeature("network", Self.networkFeature)
            await transport.setRead("network", Self.networkView)
            await transport.pauseNextRead("network")
        }, prepare: { $0.onNetwork = { _, _ in views += 1 } })
        defer { h.stop() }
        #expect(h.host?.connection == .connected, "Connected while the membership read is still unanswered")
        try await h.waitUntil { await h.transport.isReadPaused("network") }
        #expect(views == 0)
        try await h.refreshCatalog()
        try await h.refreshCatalog()
        #expect(await count("network", h.transport) == 1, "One read at a time")
        await h.transport.resumeRead("network")
        // The resyncs made the held view stale, so only the follow-up reaches membership.
        try await h.waitUntil { views == 1 }
        #expect(await count("network", h.transport) == 2)
    }

    @Test func membershipIsStillReconciledWhenTheCatalogCannotLoad() async throws {
        var views = 0
        let h = try await Harness.start(waitForConnection: false, configure: { transport in
            await transport.setFeature("network", Self.networkFeature)
            await transport.setRead("network", Self.networkView)
            await transport.failProjects(.rejected(status: 500, code: nil))
        }, prepare: { $0.onNetwork = { _, _ in views += 1 } })
        defer { h.stop() }
        try await h.waitUntil { views >= 1 }
        #expect(h.host?.connection != .connected)
    }

    @Test func aMembershipReadThatOutlivesItsConnectionIsDropped() async throws {
        var views = 0
        let h = try await Harness.start(configure: { transport in
            await transport.setFeature("network", Self.networkFeature)
            await transport.setRead("network", Self.networkView)
            await transport.pauseNextRead("network")
        }, prepare: { $0.onNetwork = { _, _ in views += 1 } })
        defer { h.stop() }
        try await h.waitUntil { await h.transport.isReadPaused("network") }
        await h.service.suspend()
        await h.service.resume()
        try await h.waitUntil { views == 1 }
        await h.transport.resumeRead("network")
        try await h.refreshCatalog()
        try await h.waitUntil { views == 2 }
        #expect(await count("network", h.transport) == 3, "Three reads, but the first connection's was never delivered")
    }

    @Test func dispatcherSettingsNeverHoldUpLaterEventsAndTheNewestReadWins() async throws {
        guard case .object(var feature)? = try ContractFixtures.body("capabilities.json")["dispatcher"] else { throw CancellationError() }
        feature["enabled"] = .bool(true); feature["flagOn"] = .bool(true)
        let enabled = feature
        let old = try ContractFixtures.body("dispatcher-settings.json", "byHand")
        let new = try ContractFixtures.body("dispatcher-settings.json", "on")
        let h = try await Harness.start(configure: { transport in
            await transport.setFeature("dispatcher", .object(enabled))
            await transport.addCommands(["dispatcher.setEnabled", "agent.update", "dispatcher.update", "dispatcher.setModels",
                                         "dispatcher.clearChat", "dispatcher.forgetEverything"])
            await transport.setRead("dispatcherSettings", new)
        })
        defer { h.stop() }
        try await h.waitUntil { h.host?.dispatcher?.enabled == true }
        #expect(h.host?.dispatcherSettings == nil)

        // The first read is forced by the change; it stays unanswered while more events arrive.
        await h.transport.holdNextRead("dispatcherSettings", returning: old)
        func agent(_ name: String) -> AnnexJSON { .object(["id": .string("navi"), "name": .string(name), "status": .string("idle")]) }
        await h.transport.emit(.message(.init(type: "dispatcher:changed", payload: .object([
            "enabled": .bool(true), "agentId": .string("navi"), "agent": agent("Navi"),
        ]))))
        try await h.waitUntil { await h.transport.isReadPaused("dispatcherSettings") }
        // This snapshot changes the Dispatcher too, and doesn't force: it must not drop the forced request it replaces.
        await h.transport.emit(h.snapshotEvent([
            "projects": .array([.object(["id": .string("project"), "name": .string("Renamed")])]),
            "dispatcher": .object(["enabled": .bool(true), "agent": agent("Navi 2")]),
        ]))
        try await h.waitUntil { h.host?.projects.first?.name == "Renamed" }
        try await h.waitUntil { h.host?.dispatcherSettings != nil }
        #expect(await h.transport.isReadPaused("dispatcherSettings"), "All of that happened while the first read was unanswered")
        let expected = try CompanionDispatcherSettings(json: new)
        #expect(h.host?.dispatcherSettings == expected)
        await h.transport.resumeRead("dispatcherSettings")
        try await h.refreshCatalog()
        #expect(h.host?.dispatcherSettings == expected, "The replaced read can't put older settings back")
    }

    // MARK: Icons

    /// The store asks only when it has no usable bytes, so an `If-None-Match` would be answered with a 304 that leaves
    /// nothing to show and backs the icon off.
    @Test func aMissingIconIsFetchedWithoutAValidator() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wake-icons-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let icons = CompanionIconStore(directory: root)
        let h = try await Harness.start(iconStore: icons)
        defer { h.stop() }
        let data = try #require(try ContractFixtures.json("icon-route.json")["imageBase64"]?.string.flatMap { Data(base64Encoded: $0) })
        await h.transport.setIcon(data, id: "agent")
        let key = CompanionIconReference.inline(host: Harness.hostID, kind: .agent, id: "agent", data: data)
        #expect(CompanionIconMetadata.validVersion(key.version))
        #expect(await icons.image(for: key, points: 32) != nil)
        #expect(await icons.image(for: key, points: 32) != nil)
        #expect(await h.transport.iconValidators == [nil], "One unconditional fetch, then the cache")
    }
}
