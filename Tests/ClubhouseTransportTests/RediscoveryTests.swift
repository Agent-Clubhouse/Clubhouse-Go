import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport

private let hostID = "0c:58:38:3d:cd:b0:e0:89:72:8b:dc:b6:25:1d:71:43"
private let otherID = "aa:58:38:3d:cd:b0:e0:89:72:8b:dc:b6:25:1d:71:43"
private let pin = try! AnnexCertificatePin(sha256: String(repeating: "ab", count: 32))
private let impostorPin = try! AnnexCertificatePin(sha256: String(repeating: "cd", count: 32))

private func remembered(_ host: String = "old-name.local.") throws -> TrustedAnnexHost {
    try TrustedAnnexHost(endpoint: AnnexEndpoint(host: host, port: 57696), verifiedHostID: hostID, verifiedCertificatePin: pin)
}
private func candidate(_ host: String, fingerprint: String? = nil, port: UInt16 = 57696) throws -> AnnexDiscoveredHost {
    try AnnexDiscoveredHost(id: host, name: host, host: host, port: port,
                            txt: fingerprint.map { ["fingerprint": Data($0.utf8)] } ?? [:])
}
private actor ProbeLog {
    var probed: [String] = []
    func note(_ host: String) { probed.append(host) }
}

@Test func rediscoveryAcceptsOnlyTheAddressServingThePinnedCertificate() async throws {
    let log = ProbeLog()
    let pins = ["impostor.local.": impostorPin, "new-name.local.": pin]
    let found = await AnnexRediscovery.locate(try remembered(), in: [
        try candidate("impostor.local.", fingerprint: hostID),
        try candidate("new-name.local.", fingerprint: hostID),
    ]) { endpoint in
        await log.note(endpoint.host)
        guard let served = pins[endpoint.host] else { throw AnnexTransportError.disconnected }
        return served
    }
    // Advertising the right fingerprint is a hint only: the impostor's certificate is not the pinned one.
    #expect(found?.host == "new-name.local.")
    #expect(found?.port == 57696)
    #expect(await log.probed == ["impostor.local.", "new-name.local."])
}

@Test func rediscoveryIgnoresTheStaleAddressAndOtherDesktopsAndProbesHintedOnesFirst() async throws {
    let log = ProbeLog()
    let found = await AnnexRediscovery.locate(try remembered(), in: [
        try candidate("unhinted.local."),
        try candidate("old-name.local.", fingerprint: hostID),
        try candidate("other-desktop.local.", fingerprint: otherID),
        try candidate("hinted.local.", fingerprint: hostID),
    ]) { endpoint in
        await log.note(endpoint.host)
        return endpoint.host == "unhinted.local." ? pin : impostorPin
    }
    #expect(found?.host == "unhinted.local.")
    #expect(await log.probed == ["hinted.local.", "unhinted.local."])
}

@Test func rediscoveryFindsNothingWhenNoCandidateServesThePin() async throws {
    let found = await AnnexRediscovery.locate(try remembered(), in: [try candidate("a.local."), try candidate("b.local.")]) { _ in impostorPin }
    #expect(found == nil)
    let unreachable = await AnnexRediscovery.locate(try remembered(), in: [try candidate("a.local.")]) { _ in throw AnnexTransportError.disconnected }
    #expect(unreachable == nil)
}

@Test func rediscoveryDuplicatesCannotExhaustTheProbeBudget() async throws {
    let log = ProbeLog()
    let duplicate = try candidate("stale.local.", fingerprint: hostID)
    let fresh = try candidate("new.local.")
    let found = await AnnexRediscovery.locate(try remembered(), in: Array(repeating: duplicate, count: AnnexRediscovery.probeLimit) + [fresh]) { endpoint in
        await log.note(endpoint.host)
        return endpoint.host == "new.local." ? pin : impostorPin
    }
    #expect(found == fresh.endpoint)
    #expect(await log.probed == ["stale.local.", "new.local."])
}

@Test(.timeLimit(.minutes(1))) func rediscoveryCancelledDuringGraceDiscardsTheProvisionalWinner() async throws {
    let clock = AnnexManualClock()
    let task = Task {
        await AnnexRediscovery.firstAnswering(try remembered(), routes: [try lan(), try tailnet()], clock: clock.clock) { endpoint in
            if endpoint.route == .localNetwork { try await clock.clock.sleep(.seconds(10)) }
            return pin
        }
    }
    await clock.waitForSleeper(due: .milliseconds(120))
    task.cancel()
    #expect(try await task.value == nil)
    #expect(clock.sleeperCount == 0)
}

@Test func relocatingASavedPairingKeepsItsTrustAndPersistsTheNewAddress() async throws {
    let host = try remembered()
    let identity = try await ephemeralIdentity()
    let credential = try AnnexCredential(bearerToken: "fake-only")
    let pairings = MemoryAnnexPairingStore()
    await pairings.save(AnnexSavedPairing(host: host, alias: "Mac", identity: identity, credential: credential))
    let registry = AnnexTransportRegistry(pairings: pairings)
    _ = try await registry.restoreSaved()

    let moved = try AnnexEndpoint(host: "new-name.local.", port: 57696, route: .localNetwork)
    let registration = try await registry.relocate(hostID: host.hostID, to: moved)
    #expect(registration.host.endpoint == moved)
    #expect(registration.host.hostID == host.hostID)
    #expect(registration.host.certificatePin == pin)
    #expect(registration.alias == "Mac")
    #expect(await registry.transport(for: host.hostID) != nil)
    let saved = try #require(await pairings.loadAll().first)
    #expect(saved.host.endpoint == moved)
    #expect(saved.host.certificatePin == pin)
    #expect(saved.credential == credential)
    #expect(saved.identity.certificateDER == identity.certificateDER)
    await #expect(throws: AnnexTransportError.credentialMissing) {
        try await registry.relocate(hostID: otherID, to: moved)
    }
}

// MARK: - Routes (home Wi-Fi and Tailscale)

private func lan() throws -> AnnexEndpoint { try .advertised(host: "192.168.1.26", port: 57696) }
private func tailnet() throws -> AnnexEndpoint { try .advertised(host: "100.81.200.13", port: 57696) }

@Test func advertisedAddressesAreClassifiedAsTailscaleOrLocal() throws {
    #expect(try lan().route == .localNetwork)
    #expect(try tailnet().route == .tailscale)
    #expect(try AnnexEndpoint.advertised(host: "mac.tail1234.ts.net", port: 1).route == .tailscale)
    #expect(try AnnexEndpoint.advertised(host: "100.63.0.1", port: 1).route == .localNetwork)
    #expect(try lan().sameAddress(as: AnnexEndpoint(host: "192.168.1.26", port: 57696, route: .manual)))
}

@Test(.timeLimit(.minutes(1))) func raceTakesTheFirstAnsweringRouteWhenHomeIsUnreachable() async throws {
    let manual = AnnexManualClock()
    let host = try remembered("192.168.1.26")
    let routes = [try lan(), try tailnet()]
    let race = Task {
        await AnnexRediscovery.firstAnswering(host, routes: routes, grace: .milliseconds(300), timeout: .seconds(30), clock: manual.clock) { endpoint in
            // Away from home: the LAN address never answers, Tailscale does immediately.
            if endpoint.route == .localNetwork { try await manual.clock.sleep(.seconds(30)) }
            return pin
        }
    }
    // Three sleeps are registered: the dead LAN probe (30 s), the overall timeout (30 s), and
    // the grace timer (300 ms) started once Tailscale answers.
    await manual.waitForSleepers(3)
    manual.advance(by: .milliseconds(300))
    let best = await race.value
    #expect(best?.host == "100.81.200.13")
    #expect(manual.sleeperCount == 0, "Winning after grace must cancel the dead LAN probe and the 30 s timeout")
}

@Test(.timeLimit(.minutes(1))) func racePrefersTheEarlierRouteWhenBothAnswerWithinGrace() async throws {
    let manual = AnnexManualClock()
    let host = try remembered("192.168.1.26")
    let routes = [try lan(), try tailnet()]
    let race = Task {
        await AnnexRediscovery.firstAnswering(host, routes: routes, grace: .milliseconds(300), timeout: .seconds(30), clock: manual.clock) { endpoint in
            // At home Tailscale may answer a moment sooner; the LAN route is still preferred.
            if endpoint.route == .localNetwork { try await manual.clock.sleep(.milliseconds(80)) }
            return pin
        }
    }
    await manual.waitForSleepers(3)
    manual.advance(by: .milliseconds(80))
    let best = await race.value
    #expect(best?.host == "192.168.1.26")
    #expect(manual.sleeperCount == 0)
}

@Test(.timeLimit(.minutes(1))) func raceRejectsRoutesServingAnotherCertificateAndEndsWhenAllFail() async throws {
    let manual = AnnexManualClock()
    let none = await AnnexRediscovery.firstAnswering(try remembered(), routes: [try lan(), try tailnet()], timeout: .seconds(30), clock: manual.clock) { endpoint in
        if endpoint.route == .tailscale { return impostorPin }
        throw AnnexTransportError.disconnected
    }
    #expect(none == nil)
    #expect(manual.sleeperCount == 0, "All probes failed, so it must end immediately and cancel the 30 s timeout without advancing the clock")
}

@Test func pairingsSavedBeforeRoutesStillLoad() async throws {
    let record = AnnexSavedPairing(host: try remembered(), alias: "Mac", routes: [try tailnet()],
                                   identity: try await ephemeralIdentity(), credential: try AnnexCredential(bearerToken: "fake-only"))
    #expect(try AnnexSavedPairing.decode(record.encoded()).routes.map(\.host) == ["100.81.200.13"])
    var archive = try #require(try JSONSerialization.jsonObject(with: record.encoded()) as? [String: Any])
    archive.removeValue(forKey: "routes")
    let legacy = try AnnexSavedPairing.decode(JSONSerialization.data(withJSONObject: archive))
    #expect(legacy.routes.isEmpty)
    #expect(legacy.host == record.host)
}

@Test func registryRemembersLearnsAndKeepsRoutesAcrossMoves() async throws {
    let host = try remembered("192.168.1.26")
    let identity = try await ephemeralIdentity()
    let credential = try AnnexCredential(bearerToken: "fake-only")
    let pairings = MemoryAnnexPairingStore()
    // Paired over nearby: only the home address is known at first.
    await pairings.save(AnnexSavedPairing(host: host, alias: "Mac", identity: identity, credential: credential))
    let registry = AnnexTransportRegistry(pairings: pairings)
    _ = try await registry.restoreSaved()
    #expect(await registry.routes(for: hostID).map(\.host) == ["192.168.1.26"])

    // The connected desktop reports its routes; Tailscale is learned and saved.
    let reported = AnnexCapabilities.Routes(hosts: ["192.168.1.26", "100.81.200.13"], port: 57696)
    try await registry.learnRoutes(hostID: hostID, reported.endpoints)
    #expect(await registry.routes(for: hostID).map(\.host) == ["192.168.1.26", "100.81.200.13"])
    #expect(await pairings.loadAll().first?.routes.map(\.host) == ["100.81.200.13"])

    // Away from home it moves to Tailscale and still knows the way back.
    _ = try await registry.relocate(hostID: hostID, to: try tailnet())
    #expect(await registry.routes(for: hostID).map(\.host) == ["100.81.200.13", "192.168.1.26"])
    let saved = try #require(await pairings.loadAll().first)
    #expect(saved.host.endpoint.host == "100.81.200.13")
    #expect(saved.routes.map(\.host) == ["192.168.1.26"])
    #expect(saved.host.certificatePin == pin)
}

@Test func capabilitiesDecodeRoutesAndToleratesTheirAbsence() throws {
    let base = #"{"version":1,"epoch":"e","controlAuth":"mtls-pinned-client","client":{"version":"0.43.0"},"commands":[],"idempotency":{"scope":"s","maxEntries":1,"ttlMs":1}"#
    let with = try JSONDecoder().decode(AnnexCapabilities.self, from: Data((base + #","routes":{"hosts":["192.168.1.26","100.81.200.13"],"port":57696}}"#).utf8))
    #expect(with.routes?.endpoints.map(\.route) == [.localNetwork, .tailscale])
    let without = try JSONDecoder().decode(AnnexCapabilities.self, from: Data((base + "}").utf8))
    #expect(without.routes == nil)
}

private actor RouteCancellations {
    private(set) var routes: [AnnexEndpoint] = []
    func append(_ route: AnnexEndpoint) { routes.append(route) }
}

@Test(.timeLimit(.minutes(1))) func routeRaceDeadlineCancelsEveryUnansweredProbe() async throws {
    let clock = AnnexManualClock(); let cancellations = RouteCancellations()
    let routes = [try lan(), try tailnet()]
    let task = Task {
        await AnnexRediscovery.firstAnswering(try remembered(), routes: routes, clock: clock.clock) { endpoint in
            do { try await clock.clock.sleep(.seconds(10)); return pin }
            catch { await cancellations.append(endpoint); throw error }
        }
    }
    await clock.waitForSleepers(3) // two probes and the unchanged four-second deadline
    clock.advance(by: .seconds(4))
    #expect(try await task.value == nil)
    #expect(Set(await cancellations.routes) == Set(routes))
    #expect(clock.sleeperCount == 0)
}

@Test(.timeLimit(.minutes(1))) func routeRaceGraceCancelsLoserAndRequiresExactPin() async throws {
    let clock = AnnexManualClock(); let cancellations = RouteCancellations()
    let routes = [try lan(), try tailnet()]
    let task = Task {
        await AnnexRediscovery.firstAnswering(try remembered(), routes: routes, clock: clock.clock) { endpoint in
            if endpoint.route == .tailscale { return pin }
            do { try await clock.clock.sleep(.seconds(10)); return impostorPin }
            catch { await cancellations.append(endpoint); throw error }
        }
    }
    await clock.waitForSleepers(3) // deadline, grace, unanswered preferred route
    await clock.waitForSleeper(due: .milliseconds(120)) // the default grace
    clock.advance(by: .milliseconds(120))
    #expect(try await task.value == routes[1])
    #expect(await cancellations.routes == [routes[0]])
    #expect(clock.sleeperCount == 0)
    let rejected = await AnnexRediscovery.firstAnswering(try remembered(), routes: routes, clock: clock.clock) { _ in impostorPin }
    #expect(rejected == nil)
}

@Test(.timeLimit(.minutes(1))) func routeRaceParentCancellationStopsEveryProbe() async throws {
    let clock = AnnexManualClock(); let cancellations = RouteCancellations()
    let routes = [try lan(), try tailnet()]
    let task = Task {
        await AnnexRediscovery.firstAnswering(try remembered(), routes: routes, clock: clock.clock) { endpoint in
            do { try await clock.clock.sleep(.seconds(10)); return pin }
            catch { await cancellations.append(endpoint); throw error }
        }
    }
    await clock.waitForSleepers(3)
    task.cancel()
    #expect(try await task.value == nil)
    #expect(Set(await cancellations.routes) == Set(routes))
    #expect(clock.sleeperCount == 0)
}

/// Voice keeps a call across a relocation only when local records prove the same pairing: host ID, pin,
/// client identity object and pairing incarnation. A restore/re-pair of the same desktop mints a new incarnation.
@Test func relocateKeepsVoicePairingIncarnationRepairReplacesIt() async throws {
    let host = try remembered()
    let identity = try await ephemeralIdentity()
    let pairings = MemoryAnnexPairingStore()
    let credentials = MemoryAnnexCredentialStore()
    await pairings.save(AnnexSavedPairing(host: host, alias: "Mac", identity: identity, credential: try AnnexCredential(bearerToken: "fake-only")))
    let registry = AnnexTransportRegistry(credentials: credentials, pairings: pairings)
    let restored = try #require(try await registry.restoreSaved().first)
    #expect(restored.clientIdentity === identity)

    let moved = try await registry.relocate(hostID: host.hostID, to: try tailnet())
    #expect(moved.transportID != restored.transportID)
    #expect(moved.pairingIncarnation == restored.pairingIncarnation)
    #expect(moved.clientIdentity === identity)
    #expect(moved.continuesPairing(of: restored))
    let movedBack = try await registry.relocate(hostID: host.hostID, to: try lan())
    #expect(movedBack.continuesPairing(of: restored) && movedBack.continuesPairing(of: moved))

    let repaired = try await registry.restore(host: host, alias: "Mac", clientIdentity: identity)
    #expect(repaired.pairingIncarnation != restored.pairingIncarnation)
    #expect(!repaired.continuesPairing(of: movedBack))
    #expect(!movedBack.continuesPairing(of: repaired))
    // Unknown identity is never proof, even with matching incarnation and route.
    var unproven = movedBack
    unproven.clientIdentity = nil
    #expect(!unproven.continuesPairing(of: movedBack) && !movedBack.continuesPairing(of: unproven))
}
