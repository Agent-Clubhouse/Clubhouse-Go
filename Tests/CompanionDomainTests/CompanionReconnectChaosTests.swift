import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

extension LiveServiceHarness {
    /// Wait on the service stream itself, with no polling interval or real-time deadline.
    static func startForChaos(clock: AnnexManualClock = AnnexManualClock(),
                              configure: (ScriptedAnnexTransport) async -> Void) async throws -> Self {
        let origin = clock.now, base = ContinuousClock.now
        let h = try await start(waitForConnection: false, configure: configure, prepare: { service in
            service.reconnectClock = clock.clock
            service.catalogRetryClock = clock.clock
            service.statusRefreshClock = .init(now: { base + .seconds(clock.now.timeIntervalSince(origin)) }, timer: clock.clock)
        })
        await h.waitForConnectedHosts()
        return h
    }

    fileprivate func waitForConnectedHosts(_ count: Int = 1) async {
        for await event in service.events() {
            if case .hosts(let hosts) = event, hosts.count == count, hosts.allSatisfy({ $0.connection == .connected }) { return }
        }
        Issue.record("Stream ended before all desktops connected")
    }

    fileprivate func currentHosts() async -> [CompanionHost] {
        var current = service.events().makeAsyncIterator()
        guard case .hosts(let hosts)? = await current.next() else { Issue.record("Missing hosts"); return [] }
        return hosts
    }
}

/// Drive time explicitly. The transport and service streams provide barriers for each change of ownership.
@MainActor @Suite(.timeLimit(.minutes(1))) struct CompanionReconnectChaosTests {
    private typealias H = LiveServiceHarness

    private func waitForPause(_ route: String, on transport: ScriptedAnnexTransport) async throws {
        while !(await transport.isReadPaused(route)) { try Task.checkCancellation(); await Task.yield() }
    }

    private func permissions(_ request: String) -> AnnexJSON {
        let event = AnnexJSON.object(["type": .string("permission_request"), "data": .object(["requestId": .string(request)])])
        return .object(["agents": .array([.object(["agentId": .string("helper"), "controllerHelper": .bool(true),
                                                  "pendingPermissionEvent": event])])])
    }

    private func start(_ clock: AnnexManualClock) async throws -> H {
        try await H.startForChaos(clock: clock) { transport in
            await transport.setFeature("wsResume", .object(["version": .integer(1)]))
            await transport.setSnapshotOnConnect {
                var snapshot = AnnexEnvelope(type: "snapshot", payload: .object([
                    "lastSeq": .integer(100), "projects": .array([.object(["id": .string("project")])]),
                    "agents": .object(["project": .array([.object(["id": .string("agent"), "status": .string("idle")])])])
                ]))
                snapshot.controlEpoch = "epoch"
                return snapshot
            }
        }
    }

    @Test func aNewPairingDoesNotReuseTheRetiredChatValidator() async throws {
        let h = try await H.startForChaos {
            await $0.setFeature("chatDelta", .object(["version": .integer(1)]))
        }
        defer { h.stop() }
        let page = H.chatSnapshot(fields: ["epoch": .string("epoch"), "lastSeq": .integer(1)])
        await h.transport.enqueueRead("chatHistory", page, etag: "retired")
        _ = try await h.service.history(for: h.target)
        let next = await ScriptedAnnexTransport()
        await next.setFeature("chatDelta", .object(["version": .integer(1)]))
        await next.enqueueRead("chatTail", nil, etag: "retired")
        await next.enqueueRead("chatHistory", page, etag: "current")
        await h.service.register(.init(host: try H.trustedHost(), alias: "Replacement", transport: next))
        await h.waitForConnectedHosts()
        _ = try await h.service.history(for: h.target)
        #expect(await next.validators == [nil])
        #expect(await next.readRoutes.filter { $0.name.hasPrefix("chat") }.map(\.name) == ["chatHistory"])
    }

    @Test func aStatusChangeDuringCatchUpDoesNotRequireAChatSequenceToWin() async throws {
        let clock = AnnexManualClock()
        let h = try await start(clock); defer { h.stop() }
        try await h.loadSession()
        let stale = AnnexJSON.object(["agentId": .string("agent"), "sessionState": .string("idle")])
        await h.transport.holdNextRead("agentState", returning: .object(["agents": .array([stale])]))
        await h.transport.emit(.connection(.reconnecting(attempt: 1, delaySeconds: 1)))
        await clock.waitForSleeper(due: h.service.briefReconnectLimit)
        clock.advance(by: h.service.briefReconnectLimit)
        for await event in h.service.events() {
            if case .hosts(let hosts) = event, hosts.first?.connection == .offline { break }
        }
        await h.transport.emit(.connection(.connected))
        try await waitForPause("agentState", on: h.transport)
        let events = h.service.events()
        await h.transport.emit(.message(.init(type: "agent:status", payload: .object([
            "id": .string("agent"), "status": .string("running"), "detailedStatus": .object(["state": .string("working")])
        ]), seq: 101)))
        for await event in events {
            if case .hosts(let hosts) = event, hosts.first?.agent(for: h.target)?.status == .working { break }
        }
        await h.transport.resumeRead("agentState")
        for await event in h.service.events() {
            guard case .hosts(let hosts) = event, hosts.first?.connection == .connected else { continue }
            #expect(hosts.first?.agent(for: h.target)?.status == .working)
            break
        }
    }

    @Test func aRefusalCallbackCannotFailTheReplacementPairing() async throws {
        let clock = AnnexManualClock()
        let h = try await start(clock); defer { h.stop() }
        let next = await ScriptedAnnexTransport()
        let registration = AnnexTransportRegistry.Registration(host: try H.trustedHost(), alias: "Replacement", transport: next)
        var unreachable: [String] = []
        h.service.onUnreachable = { unreachable.append($0) }
        let returned = AsyncStream<Void>.makeStream()
        h.service.onNetworkRefusal = { _ in
            // The registry installs the new transport before the old refusal handler returns.
            await Task { @MainActor in
                await h.service.register(registration)
                await h.waitForConnectedHosts()
            }.value
            returned.continuation.finish()
        }
        await h.transport.emit(.connection(.failed(.rejected(status: 401, code: "peer_not_paired", message: nil))))
        for await _ in returned.stream {}
        h.service.onNetworkRefusal = nil
        let hosts = await h.currentHosts()
        #expect(hosts.first?.name == "Replacement" && hosts.first?.connection == .connected)
        #expect(unreachable.isEmpty)
    }

    @Test func aPermissionReadFromBeforeAFlapCannotReopenAnObsoleteRequest() async throws {
        let h = try await H.startForChaos { await $0.setRead("agentState", .object(["agents": .array([])])) }
        defer { h.stop() }
        // A caller's forced refresh outlives the cancelled scheduled refresh on the same subscription.
        await h.transport.holdNextRead("agentState", returning: permissions("old"))
        let forced = Task { try? await h.service.refreshSleepState(h.target) }
        try await waitForPause("agentState", on: h.transport)
        await h.transport.pauseNextRead("capabilities")
        await h.transport.emit(.connection(.reconnecting(attempt: 1, delaySeconds: 1)))
        await h.transport.emit(.connection(.connected))
        try await waitForPause("capabilities", on: h.transport)
        await h.transport.resumeRead("agentState")
        _ = await forced.value
        let hosts = await h.currentHosts()
        #expect(hosts.first?.connection == .synchronizing)
        #expect(hosts.first?.dispatcherHelperPermissions.isEmpty == true)
        await h.transport.setRead("agentState", permissions("current"))
        await h.transport.resumeRead("capabilities")
        await h.waitForConnectedHosts()
        let ready = await h.currentHosts()
        #expect(ready.first?.dispatcherHelperPermissions.map(\.requestID) == ["current"])
    }

    @Test func aNewPairingDoesNotWaitOnTheRetiredPermissionQueue() async throws {
        let h = try await H.startForChaos { await $0.setRead("agentState", .object(["agents": .array([])])) }
        defer { h.stop() }
        let change = AnnexTransportEvent.message(.init(type: "permission:request", payload: .object(["agentId": .string("helper")])))
        await h.transport.holdNextRead("agentState", returning: permissions("old"))
        await h.transport.emit(change)
        try await waitForPause("agentState", on: h.transport)
        let next = await ScriptedAnnexTransport()
        await next.setRead("agentState", .object(["agents": .array([])]))
        await h.service.register(.init(host: try H.trustedHost(), alias: "Replacement", transport: next))
        await h.waitForConnectedHosts()
        await next.setRead("agentState", permissions("current"))
        let events = h.service.events()
        await next.emit(change)
        for await event in events {
            if case .hosts(let hosts) = event, let request = hosts.first?.dispatcherHelperPermissions.first {
                #expect(request.requestID == "current")
                break
            }
        }
        #expect(await h.transport.isReadPaused("agentState"))
        await h.transport.resumeRead("agentState")
    }

    @Test func aSlowSuspendCannotDisconnectAnotherHostAfterResume() async throws {
        let clock = AnnexManualClock()
        let h = try await start(clock); defer { h.stop() }
        let other = await ScriptedAnnexTransport()
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 8444),
                                       verifiedHostID: "02:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
                                       verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "02", count: 32)))
        await h.service.register(.init(host: host, alias: "Second", transport: other))
        defer { h.service.remove(hostID: host.hostID) }
        await h.waitForConnectedHosts(2)
        // Either host can be first in the dictionary. Hold its suspension across both reconnects.
        await h.transport.pauseNextRead("disconnect")
        await other.pauseNextRead("disconnect")
        let events = h.service.events()
        let suspending = Task { await h.service.suspend() }
        var firstID: String?
        for await event in events {
            if case .resyncRequired(let id) = event { firstID = id; break }
        }
        let (first, second) = firstID == H.hostID ? (h.transport, other) : (other, h.transport)
        try await waitForPause("disconnect", on: first)
        let resuming = Task { await h.service.resume() }
        try await waitForPause("disconnect", on: second)
        await second.resumeRead("disconnect")
        await resuming.value
        await h.waitForConnectedHosts(2)
        await first.resumeRead("disconnect")
        await suspending.value
        #expect(await second.disconnectCount == 1, "Only resume should have disconnected this host")
        let hosts = await h.currentHosts()
        #expect(hosts.filter { $0.connection == .connected }.count == 2)
    }

    @Test func overflowDuringAStalledDrainNeverResumesPastDiscardedEvents() async throws {
        let clock = AnnexManualClock()
        let h = try await start(clock); defer { h.stop() }
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        h.service.onNetwork = { _, _ in
            entered.continuation.finish()
            for await _ in release.stream {}
        }
        let network = try #require(try ContractFixtures.json("network-changed.json")["frame"]?["payload"])
        await h.transport.emit(.message(.init(type: "network:changed", payload: network, seq: 101)))
        for await _ in entered.stream {}
        let events = h.service.events()
        await h.transport.emit(.message(.init(type: "agent:deleted", payload: .object([:]), seq: 102)))
        // Progress applies immediately, but 102 is still waiting behind 101.
        await h.transport.emit(.message(.init(type: "app_update:changed", payload: .object([:]), seq: 103)))
        await h.transport.finishEvents(throwing: AnnexTransportError.queueOverflow)
        for await event in events { if case .resyncRequired = event { break } }
        h.service.onNetwork = nil
        release.continuation.finish()
        await h.waitForConnectedHosts()
        #expect(await h.transport.resumePoints == [nil], "Dropped deltas require a new baseline")
    }
}
