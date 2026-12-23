import AnnexTestSupport
import XCTest
import os
@testable import ClubhouseGo
@testable import ClubhouseTransport

/// Launch-to-quiet and scripted-reconnect baselines (#1097): several saved desktops on one simulated network where
/// every request and route probe takes a fixed time. Counts every read per desktop, and how many desktops were
/// reading at once, and that only a desktop whose saved route doesn't answer has its routes probed. Each run logs `LAUNCH_METRIC` / `RECONNECT_METRIC` and emits a signpost interval
/// (subsystem `ClubhouseGo.Tests`, category `LaunchMetrics`) for Instruments.
private actor MetricSocket: AnnexWebSocket {
    private var initial = true
    private var pending: CheckedContinuation<Data, Error>?
    private var closed = false
    func receive() async throws -> Data {
        guard !closed else { throw AnnexTransportError.disconnected }
        if initial {
            initial = false
            return Data(#"{"type":"snapshot","payload":{"lastSeq":0,"projects":[{"id":"p1","name":"One"},{"id":"p2","name":"Two"}],"agents":{"p1":[],"p2":[]}}}"#.utf8)
        }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    func send(_ data: Data) {}
    func ping() {}
    func close() {
        closed = true
        pending?.resume(throwing: AnnexTransportError.disconnected)
        pending = nil
    }
}

private actor MetricNetwork {
    let latency: Duration
    let probeLatency: Duration
    private var identities: [String: AnnexPairingIdentity]
    private var pins: [String: AnnexCertificatePin]
    private(set) var reads: [String: [String: Int]] = [:]
    private(set) var lastActivity = ContinuousClock.now
    private var active: [String: Int] = [:]
    var hasActiveRequests: Bool { active.values.contains { $0 > 0 } }
    private(set) var mostDesktopsAtOnce = 0
    /// Addresses that never answer, like a home address away from home: requests hang until cancelled.
    private var dead: Set<String> = []
    func setDead(_ addresses: Set<String>) { dead = addresses }
    /// A desktop stops answering at one address and answers at another.
    func move(from old: String, to new: String) {
        identities[new] = identities.removeValue(forKey: old)
        pins[new] = pins.removeValue(forKey: old)
        dead = [old]
    }
    private var sockets: [MetricSocket] = []

    init(latency: Duration, probeLatency: Duration,
         identities: [String: AnnexPairingIdentity], pins: [String: AnnexCertificatePin]) {
        self.latency = latency; self.probeLatency = probeLatency
        self.identities = identities; self.pins = pins
    }

    private func begin(_ address: String, _ kind: String) {
        reads[address, default: [:]][kind, default: 0] += 1
        active[address, default: 0] += 1
        mostDesktopsAtOnce = max(mostDesktopsAtOnce, active.filter { pins[$0.key] != nil && $0.value > 0 }.count)
        lastActivity = .now
    }
    private func end(_ address: String) {
        active[address, default: 1] -= 1
        lastActivity = .now
    }
    func resetCounts() { reads = [:]; mostDesktopsAtOnce = 0 }

    func perform(address: String, path: String) async throws -> AnnexJSON {
        let kind = path.split(separator: "/").last.map(String.init) ?? path
        begin(address, kind)
        defer { end(address) }
        if dead.contains(address) { try await Task.sleep(for: .seconds(600)) }
        try? await Task.sleep(for: latency)
        switch kind {
        case "identity":
            let identity = try XCTUnwrap(identities[address])
            return try .object(["publicKey": .string(identity.publicKeyBase64),
                                "fingerprint": .string(AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64))])
        case "capabilities":
            return .object(["version": .integer(1), "epoch": .string("e"), "controlAuth": .string("mtls-pinned-client"), "client": .object(["version": .string("0.43.0")]),
                            "controlAvailable": .bool(true), "commands": .array([]),
                            "idempotency": .object(["scope": .string("client"), "maxEntries": .integer(16), "ttlMs": .integer(60000)])])
        case "projects":
            return .array([.object(["id": .string("p1"), "name": .string("One")]), .object(["id": .string("p2"), "name": .string("Two")])])
        default:
            return .array([])
        }
    }
    func openSocket(address: String) async -> MetricSocket {
        begin(address, "ws")
        try? await Task.sleep(for: latency)
        end(address)
        let socket = MetricSocket()
        sockets.append(socket)
        return socket
    }
    /// A desktop's own address answers with its pin, a dead one never does, and any other refuses.
    func probe(_ endpoint: AnnexEndpoint) async throws -> AnnexCertificatePin {
        begin(endpoint.host, "probe")
        defer { end(endpoint.host) }
        if dead.contains(endpoint.host) { try await Task.sleep(for: .seconds(600)) }
        try? await Task.sleep(for: probeLatency)
        guard let pin = pins[endpoint.host] else { throw AnnexTransportError.disconnected }
        return pin
    }
    func closeAll() async { for socket in sockets { await socket.close() } }
}

private struct MetricIO: AnnexIO {
    let network: MetricNetwork
    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse {
        let value = try await network.perform(address: request.url?.host ?? "", path: request.url?.path ?? "")
        return try .init(status: 200, data: JSONEncoder().encode(value))
    }
    func openWebSocket(_ request: URLRequest) async -> any AnnexWebSocket {
        await network.openSocket(address: request.url?.host ?? "")
    }
}

@MainActor final class CompanionLaunchReconnectMetricTests: XCTestCase {
    private static let desktops = 3
    private static let signposter = OSSignposter(subsystem: "ClubhouseGo.Tests", category: "LaunchMetrics")

    private struct Fixture {
        let runtime: CompanionRuntime
        let network: MetricNetwork
        let addresses: [String]
        /// Drives the wait before a silent route is given up on, so a slow runner never starts a probe by itself.
        let failoverClock: AnnexManualClock
    }

    /// With `movedAway`, the first desktop's saved address is its unreachable one and its real one is the alternate.
    private func makeFixture(movedAway: Bool = false) async throws -> Fixture {
        var identities: [String: AnnexPairingIdentity] = [:]
        var pins: [String: AnnexCertificatePin] = [:]
        let pairings = MemoryAnnexPairingStore()
        let credentials = MemoryAnnexCredentialStore()
        var addresses: [String] = []
        for index in 0..<Self.desktops {
            let address = "127.0.0.\(11 + index)"
            let identity = AnnexPairingIdentity()
            let pin = try AnnexCertificatePin(sha256: String(repeating: String(format: "%02x", 16 + index), count: 32))
            identities[address] = identity; pins[address] = pin; addresses.append(address)
            let hostID = try AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64)
            // Two remembered routes (say, home and Tailscale), so a silent one has somewhere to go.
            let other = "127.0.0.\(41 + index)", away = movedAway && index == 0
            let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: away ? other : address, port: 8443), verifiedHostID: hostID, verifiedCertificatePin: pin)
            await pairings.save(AnnexSavedPairing(host: host, alias: "Desktop \(index)", routes: [try AnnexEndpoint(host: away ? address : other, port: 8443)],
                                                  identity: try AnnexClientIdentity.ephemeral(), credential: try AnnexCredential(bearerToken: "fixture-\(index)")))
        }
        let network = MetricNetwork(latency: .milliseconds(25), probeLatency: .milliseconds(150),
                                    identities: identities, pins: pins)
        if movedAway { await network.setDead(["127.0.0.41"]) }
        let registry = AnnexTransportRegistry(credentials: credentials, pairings: pairings, pairingIO: { _, _ in MetricIO(network: network) })
        CompanionSceneTestSupport.probeRoute = { try await network.probe($0) }
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false)
        let failoverClock = AnnexManualClock()
        runtime.service.connectFailoverClock = failoverClock.clock
        addTeardownBlock { @MainActor in
            CompanionSceneTestSupport.probeRoute = nil
            await runtime.service.shutdown()
            runtime.store.stop()
            await network.closeAll()
        }
        return .init(runtime: runtime, network: network, addresses: addresses, failoverClock: failoverClock)
    }

    /// Wait until every desktop is connected with its catalog loaded and at least the expected reads recorded,
    /// then confirm no further requests arrive during `quiet` so duplicate reads are still caught (#1244).
    /// Returns when the last request ended.
    private func waitForQuiet(_ fixture: Fixture, identities: Int = 1,
                              quiet: Duration = .milliseconds(200), timeout: Duration = .seconds(15),
                              file: StaticString = #filePath, line: UInt = #line) async throws -> ContinuousClock.Instant {
        let expected: [String: Int] = ["identity": identities, "capabilities": 1, "ws": 1]
        let deadline = ContinuousClock.now + timeout
        var reachedExpected = false
        while ContinuousClock.now < deadline {
            let hosts = fixture.runtime.store.hosts
            let reads = await fixture.network.reads
            let active = await fixture.network.hasActiveRequests
            let ready = hosts.count == Self.desktops
                && hosts.allSatisfy { $0.connection == .connected && $0.projects.count == 2 }
            let readsComplete = fixture.addresses.allSatisfy { address in
                let counts = reads[address] ?? [:]
                return expected.allSatisfy { key, minimum in counts[key, default: 0] >= minimum }
            }
            if ready && readsComplete && !active {
                reachedExpected = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        if !reachedExpected {
            let hosts = fixture.runtime.store.hosts
            let reads = await fixture.network.reads
            let summary = fixture.addresses.map { "\($0)=\(reads[$0] ?? [:])" }.joined(separator: ", ")
            XCTFail("Desktops never reached expected reads (expected \(expected)); connections=\(hosts.map(\.connection)) projectCounts=\(hosts.map(\.projects.count)) reads=[\(summary)]",
                    file: file, line: line)
            throw AnnexTransportError.disconnected
        }
        // Short quiet window after expected reads complete so duplicate reads still land before exact assertions.
        let quietDeadline = ContinuousClock.now + timeout
        while ContinuousClock.now < quietDeadline {
            let last = await fixture.network.lastActivity
            let active = await fixture.network.hasActiveRequests
            if !active, ContinuousClock.now - last >= quiet {
                return last
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let reads = await fixture.network.reads
        let summary = fixture.addresses.map { "\($0)=\(reads[$0] ?? [:])" }.joined(separator: ", ")
        XCTFail("Desktops never went quiet after expected reads; reads=[\(summary)]", file: file, line: line)
        throw AnnexTransportError.disconnected
    }

    private func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }

    /// One connection's reads per desktop: `identities` identity reads (none when the same transport reconnects),
    /// one capability document, one socket, and zero redundant REST project/agent reads when the WebSocket
    /// snapshot already carries the catalog (#1220, #1244).
    private func assertOneConnectionEach(_ fixture: Fixture, identities: Int = 1,
                                         file: StaticString = #filePath, line: UInt = #line) async {
        let hosts = fixture.runtime.store.hosts
        XCTAssertEqual(hosts.count, Self.desktops, "All saved desktops must appear", file: file, line: line)
        for host in hosts {
            XCTAssertEqual(host.projects.map(\.id), ["p1", "p2"], "\(host.name) projects visible", file: file, line: line)
        }
        let reads = await fixture.network.reads
        for address in fixture.addresses {
            let counts = reads[address] ?? [:]
            XCTAssertEqual(counts["identity", default: 0], identities, "\(address) identity", file: file, line: line)
            XCTAssertEqual(counts["capabilities"], 1, "\(address) capabilities: the refresh reuses the connect's", file: file, line: line)
            XCTAssertEqual(counts["ws"], 1, "\(address) sockets", file: file, line: line)
            XCTAssertNil(counts["projects"], "\(address) complete snapshot skips redundant REST projects read", file: file, line: line)
            XCTAssertNil(counts["agents"], "\(address) complete snapshot skips redundant REST agents reads", file: file, line: line)
            XCTAssertNil(counts["probe"], "\(address) answered, so no throwaway probe", file: file, line: line)
        }
    }

    func testLaunchRestoresDesktopsInParallelWithOneReadOfEach() async throws {
        let fixture = try await makeFixture()
        let state = Self.signposter.beginInterval("launch-to-quiet")
        let started = ContinuousClock.now
        await fixture.runtime.start()
        let last = try await waitForQuiet(fixture)
        Self.signposter.endInterval("launch-to-quiet", state)
        let elapsed = milliseconds(last - started)
        let together = await fixture.network.mostDesktopsAtOnce
        print("LAUNCH_METRIC desktops=\(Self.desktops) launch_to_quiet_ms=\(elapsed) most_desktops_at_once=\(together)")
        await assertOneConnectionEach(fixture)
        XCTAssertEqual(together, Self.desktops, "Every desktop connects alongside the others")
    }

    func testScriptedReconnectRunsDesktopsInParallelWithOneReadOfEach() async throws {
        let fixture = try await makeFixture()
        await fixture.runtime.start()
        _ = try await waitForQuiet(fixture)
        await fixture.runtime.service.suspend()
        await fixture.network.resetCounts()
        let state = Self.signposter.beginInterval("reconnect-to-quiet")
        let started = ContinuousClock.now
        await fixture.runtime.service.resume()
        let last = try await waitForQuiet(fixture, identities: 0)
        Self.signposter.endInterval("reconnect-to-quiet", state)
        let elapsed = milliseconds(last - started)
        let together = await fixture.network.mostDesktopsAtOnce
        print("RECONNECT_METRIC desktops=\(Self.desktops) reconnect_to_quiet_ms=\(elapsed) most_desktops_at_once=\(together)")
        await assertOneConnectionEach(fixture, identities: 0)
        XCTAssertEqual(together, Self.desktops, "Every desktop connects alongside the others")
    }

    /// Away from home: the saved address hangs. The others connect without waiting for it, and it alone moves to its
    /// other route once the grace passes, on launch and again after returning to the app.
    func testOnlyTheDesktopOnADeadRouteProbesAndMoves() async throws {
        for foreground in [false, true] {
            let fixture = try await makeFixture(movedAway: !foreground)
            let service = fixture.runtime.service
            let moving = fixture.addresses[0], others = Array(fixture.addresses.dropFirst())
            await fixture.runtime.start()
            var target = moving
            if foreground {
                _ = try await waitForQuiet(fixture)
                await service.suspend()
                await fixture.network.resetCounts()
                // Its address stops answering while the app is away; the other route now reaches it.
                target = "127.0.0.41"
                await fixture.network.move(from: moving, to: target)
                await service.resume()
            }
            func host(at address: String) -> CompanionHost? { fixture.runtime.store.hosts.first { $0.endpoint == "\(address):8443" } }
            let othersConnected = await eventually { others.allSatisfy { host(at: $0)?.connection == .connected } }
            XCTAssertTrue(othersConnected, "The others don't wait for the silent desktop")
            XCTAssertNil(host(at: target), "Not moved before the grace")
            let onlyOneWaits = await eventually { fixture.failoverClock.sleeperCount == 1 }
            XCTAssertTrue(onlyOneWaits)
            fixture.failoverClock.advance(by: service.connectFailoverGrace)
            let moved = await eventually { host(at: target)?.connection == .connected }
            XCTAssertTrue(moved, "It moves to the route that answers without waiting out the request timeout")
            let reads = await fixture.network.reads
            for address in others { XCTAssertNil(reads[address]?["probe"], "\(address) answered, so it is never probed") }
            XCTAssertEqual(reads[target]?["probe"], 1)
            XCTAssertEqual(reads[target]?["ws"], 1)
        }
    }

    /// The app was left while a route search was still running, and came back on a network where another route works:
    /// the unfinished search must not swallow the new one.
    func testAStallDuringAnUnfinishedSearchStillMovesTheDesktop() async throws {
        let fixture = try await makeFixture(movedAway: true)
        let service = fixture.runtime.service, address = fixture.addresses[0]
        await fixture.network.setDead(["127.0.0.41", address])
        await fixture.runtime.start()
        let waits = await eventually { fixture.failoverClock.sleeperCount == 1 }
        XCTAssertTrue(waits)
        fixture.failoverClock.advance(by: service.connectFailoverGrace)
        let searching = await eventually { await fixture.network.reads[address]?["probe"] == 1 }
        XCTAssertTrue(searching)
        await service.suspend()
        await fixture.network.setDead(["127.0.0.41"])
        await service.resume()
        let waitsAgain = await eventually { fixture.failoverClock.sleeperCount == 1 }
        XCTAssertTrue(waitsAgain)
        fixture.failoverClock.advance(by: service.connectFailoverGrace)
        let moved = await eventually {
            fixture.runtime.store.hosts.first { $0.endpoint == "\(address):8443" }?.connection == .connected
        }
        XCTAssertTrue(moved)
        let probes = await fixture.network.reads[address]?["probe"]
        XCTAssertEqual(probes, 2)
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }
}
