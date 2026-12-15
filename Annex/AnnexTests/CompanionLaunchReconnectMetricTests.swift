import AnnexTestSupport
import XCTest
import os
@testable import ClubhouseGo
@testable import ClubhouseTransport

/// Launch-to-quiet and scripted-reconnect baselines (#1097): several saved desktops on one simulated network where
/// every request and route probe takes a fixed time. Counts every read per desktop, and how many desktops were
/// probing or reading at once. Each run logs `LAUNCH_METRIC` / `RECONNECT_METRIC` and emits a signpost interval
/// (subsystem `ClubhouseGo.Tests`, category `LaunchMetrics`) for Instruments.
private actor MetricSocket: AnnexWebSocket {
    private var initial = true
    private var pending: CheckedContinuation<Data, Error>?
    private var closed = false
    func receive() async throws -> Data {
        guard !closed else { throw AnnexTransportError.disconnected }
        if initial {
            initial = false
            return Data(#"{"type":"snapshot","payload":{"lastSeq":0,"projects":[],"agents":{}}}"#.utf8)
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
    private let identities: [String: AnnexPairingIdentity]
    private let pins: [String: AnnexCertificatePin]
    private(set) var reads: [String: [String: Int]] = [:]
    private(set) var lastActivity = ContinuousClock.now
    private var active: [String: Int] = [:]
    private(set) var mostDesktopsAtOnce = 0
    private var probing: Set<String> = []
    /// Desktops whose saved route was being probed at the same moment: 1 when restore goes one computer at a time.
    private(set) var mostProbingAtOnce = 0
    private var sockets: [MetricSocket] = []

    init(latency: Duration, probeLatency: Duration, identities: [String: AnnexPairingIdentity], pins: [String: AnnexCertificatePin]) {
        self.latency = latency; self.probeLatency = probeLatency; self.identities = identities; self.pins = pins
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
    func resetCounts() { reads = [:]; mostDesktopsAtOnce = 0; mostProbingAtOnce = 0 }

    func perform(address: String, path: String) async throws -> AnnexJSON {
        let kind = path.split(separator: "/").last.map(String.init) ?? path
        begin(address, kind)
        try? await Task.sleep(for: latency)
        defer { end(address) }
        switch kind {
        case "identity":
            let identity = try XCTUnwrap(identities[address])
            return try .object(["publicKey": .string(identity.publicKeyBase64),
                                "fingerprint": .string(AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64))])
        case "capabilities":
            return .object(["version": .integer(1), "epoch": .string("e"), "controlAuth": .string("mtls-pinned-client"),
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
    /// The saved route answers with its pin; every other route refuses.
    func probe(_ endpoint: AnnexEndpoint) async throws -> AnnexCertificatePin {
        begin(endpoint.host, "probe")
        if pins[endpoint.host] != nil { probing.insert(endpoint.host); mostProbingAtOnce = max(mostProbingAtOnce, probing.count) }
        try? await Task.sleep(for: probeLatency)
        probing.remove(endpoint.host)
        defer { end(endpoint.host) }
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
    }

    private func makeFixture() async throws -> Fixture {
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
            let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: address, port: 8443), verifiedHostID: hostID, verifiedCertificatePin: pin)
            // A second remembered route (say, Tailscale) that doesn't answer here, so launch and foreground probe routes.
            await pairings.save(AnnexSavedPairing(host: host, alias: "Desktop \(index)", routes: [try AnnexEndpoint(host: "127.0.0.\(41 + index)", port: 8443)],
                                                  identity: try AnnexClientIdentity.ephemeral(), credential: try AnnexCredential(bearerToken: "fixture-\(index)")))
        }
        let network = MetricNetwork(latency: .milliseconds(25), probeLatency: .milliseconds(150), identities: identities, pins: pins)
        let registry = AnnexTransportRegistry(credentials: credentials, pairings: pairings, pairingIO: { _, _ in MetricIO(network: network) })
        CompanionSceneTestSupport.probeRoute = { try await network.probe($0) }
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false)
        addTeardownBlock { @MainActor in
            CompanionSceneTestSupport.probeRoute = nil
            await runtime.service.shutdown()
            runtime.store.stop()
            await network.closeAll()
        }
        return .init(runtime: runtime, network: network, addresses: addresses)
    }

    /// Every desktop connected, and no request for `quiet`. Returns when the last request ended.
    private func waitForQuiet(_ fixture: Fixture, quiet: Duration = .milliseconds(200), timeout: Duration = .seconds(10)) async throws -> ContinuousClock.Instant {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let hosts = fixture.runtime.store.hosts
            let last = await fixture.network.lastActivity
            if hosts.count == Self.desktops, hosts.allSatisfy({ $0.connection == .connected }), ContinuousClock.now - last >= quiet {
                return last
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Desktops never connected and went quiet: \(fixture.runtime.store.hosts.map(\.connection))")
        throw AnnexTransportError.disconnected
    }

    private func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }

    /// One connection's reads per desktop: one identity, one capability document, one socket, one project list and
    /// each project's agents, with no duplicates.
    private func assertOneConnectionEach(_ fixture: Fixture, probes: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let reads = await fixture.network.reads
        for address in fixture.addresses {
            let counts = reads[address] ?? [:]
            XCTAssertEqual(counts["identity"], 1, "\(address) identity", file: file, line: line)
            XCTAssertEqual(counts["capabilities"], 1, "\(address) capabilities: the refresh reuses the connect's", file: file, line: line)
            XCTAssertEqual(counts["ws"], 1, "\(address) sockets", file: file, line: line)
            XCTAssertEqual(counts["projects"], 1, "\(address) projects", file: file, line: line)
            XCTAssertEqual(counts["agents"], 2, "\(address) agents", file: file, line: line)
            XCTAssertEqual(counts["probe"], probes, "\(address) saved-route probes", file: file, line: line)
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
        let probing = await fixture.network.mostProbingAtOnce
        print("LAUNCH_METRIC desktops=\(Self.desktops) launch_to_quiet_ms=\(elapsed) most_desktops_at_once=\(together) most_probing_at_once=\(probing)")
        await assertOneConnectionEach(fixture, probes: 1)
        XCTAssertEqual(probing, Self.desktops, "Every desktop probes its routes alongside the others")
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
        let last = try await waitForQuiet(fixture)
        Self.signposter.endInterval("reconnect-to-quiet", state)
        let elapsed = milliseconds(last - started)
        let together = await fixture.network.mostDesktopsAtOnce
        let probing = await fixture.network.mostProbingAtOnce
        print("RECONNECT_METRIC desktops=\(Self.desktops) reconnect_to_quiet_ms=\(elapsed) most_desktops_at_once=\(together) most_probing_at_once=\(probing)")
        await assertOneConnectionEach(fixture, probes: 1)
        XCTAssertEqual(probing, Self.desktops, "Every desktop probes its routes alongside the others")
    }
}

private actor IncompleteSnapshotMetricSocket: AnnexWebSocket {
    private var initial = true
    private var pending: CheckedContinuation<Data, Error>?
    private var closed = false
    func receive() async throws -> Data {
        guard !closed else { throw AnnexTransportError.disconnected }
        if initial {
            initial = false
            // Incomplete snapshot (omits "agents" map): forces REST projects + agents fallback (#1253).
            return Data(#"{"type":"snapshot","payload":{"lastSeq":0,"projects":[{"id":"p1","name":"One"},{"id":"p2","name":"Two"}]}}"#.utf8)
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

private actor IncompleteSnapshotMetricNetwork {
    let latency: Duration
    let probeLatency: Duration
    private let identities: [String: AnnexPairingIdentity]
    private let pins: [String: AnnexCertificatePin]
    private(set) var reads: [String: [String: Int]] = [:]
    private(set) var lastActivity = ContinuousClock.now
    private var active: [String: Int] = [:]
    var hasActiveRequests: Bool { active.values.contains { $0 > 0 } }
    private var probing: Set<String> = []
    private(set) var mostProbingAtOnce = 0
    private var sockets: [IncompleteSnapshotMetricSocket] = []

    init(latency: Duration, probeLatency: Duration, identities: [String: AnnexPairingIdentity], pins: [String: AnnexCertificatePin]) {
        self.latency = latency; self.probeLatency = probeLatency; self.identities = identities; self.pins = pins
    }

    private func begin(_ address: String, _ kind: String) {
        reads[address, default: [:]][kind, default: 0] += 1
        active[address, default: 0] += 1
        lastActivity = .now
    }
    private func end(_ address: String) {
        active[address, default: 1] -= 1
        lastActivity = .now
    }

    func perform(address: String, path: String) async throws -> AnnexJSON {
        let kind = path.split(separator: "/").last.map(String.init) ?? path
        begin(address, kind)
        try? await Task.sleep(for: latency)
        defer { end(address) }
        switch kind {
        case "identity":
            let identity = try XCTUnwrap(identities[address])
            return try .object(["publicKey": .string(identity.publicKeyBase64),
                                "fingerprint": .string(AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64))])
        case "capabilities":
            return .object(["version": .integer(1), "epoch": .string("e"), "controlAuth": .string("mtls-pinned-client"),
                            "controlAvailable": .bool(true), "commands": .array([]),
                            "idempotency": .object(["scope": .string("client"), "maxEntries": .integer(16), "ttlMs": .integer(60000)])])
        case "projects":
            return .array([.object(["id": .string("p1"), "name": .string("One")]), .object(["id": .string("p2"), "name": .string("Two")])])
        default:
            return .array([])
        }
    }

    func openSocket(address: String) async -> IncompleteSnapshotMetricSocket {
        begin(address, "ws")
        try? await Task.sleep(for: latency)
        end(address)
        let socket = IncompleteSnapshotMetricSocket()
        sockets.append(socket)
        return socket
    }

    func probe(_ endpoint: AnnexEndpoint) async throws -> AnnexCertificatePin {
        begin(endpoint.host, "probe")
        if pins[endpoint.host] != nil { probing.insert(endpoint.host); mostProbingAtOnce = max(mostProbingAtOnce, probing.count) }
        try? await Task.sleep(for: probeLatency)
        probing.remove(endpoint.host)
        defer { end(endpoint.host) }
        guard let pin = pins[endpoint.host] else { throw AnnexTransportError.disconnected }
        return pin
    }

    func closeAll() async { for socket in sockets { await socket.close() } }
}

private struct IncompleteSnapshotMetricIO: AnnexIO {
    let network: IncompleteSnapshotMetricNetwork
    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse {
        let value = try await network.perform(address: request.url?.host ?? "", path: request.url?.path ?? "")
        return try .init(status: 200, data: JSONEncoder().encode(value))
    }
    func openWebSocket(_ request: URLRequest) async -> any AnnexWebSocket {
        await network.openSocket(address: request.url?.host ?? "")
    }
}

extension CompanionLaunchReconnectMetricTests {
    /// Regression test for #1253: an incomplete WebSocket snapshot must fall back to REST once per desktop
    /// (1 capabilities, 1 projects, 2 agents) instead of triggering a duplicate second full refresh pass.
    func testIncompleteSnapshotFallsBackToOneProjectAndTwoAgentReadsPerDesktop() async throws {
        let desktopCount = 3
        var identities: [String: AnnexPairingIdentity] = [:]
        var pins: [String: AnnexCertificatePin] = [:]
        let pairings = MemoryAnnexPairingStore()
        let credentials = MemoryAnnexCredentialStore()
        var addresses: [String] = []
        for index in 0..<desktopCount {
            let address = "127.0.0.\(11 + index)"
            let identity = AnnexPairingIdentity()
            let pin = try AnnexCertificatePin(sha256: String(repeating: String(format: "%02x", 16 + index), count: 32))
            identities[address] = identity; pins[address] = pin; addresses.append(address)
            let hostID = try AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64)
            let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: address, port: 8443), verifiedHostID: hostID, verifiedCertificatePin: pin)
            await pairings.save(AnnexSavedPairing(host: host, alias: "Desktop \(index)", routes: [try AnnexEndpoint(host: "127.0.0.\(41 + index)", port: 8443)],
                                                  identity: try AnnexClientIdentity.ephemeral(), credential: try AnnexCredential(bearerToken: "fixture-\(index)")))
        }
        let network = IncompleteSnapshotMetricNetwork(latency: .milliseconds(25), probeLatency: .milliseconds(150), identities: identities, pins: pins)
        let registry = AnnexTransportRegistry(credentials: credentials, pairings: pairings, pairingIO: { _, _ in IncompleteSnapshotMetricIO(network: network) })
        CompanionSceneTestSupport.probeRoute = { try await network.probe($0) }
        let runtime = CompanionRuntime(registry: registry, persistsDrafts: false)
        addTeardownBlock { @MainActor in
            CompanionSceneTestSupport.probeRoute = nil
            await runtime.service.shutdown()
            runtime.store.stop()
            await network.closeAll()
        }

        await runtime.start()

        let expected: [String: Int] = ["identity": 1, "capabilities": 1, "ws": 1, "projects": 1, "agents": 2, "probe": 1]
        let deadline = ContinuousClock.now + .seconds(15)
        var reachedExpected = false
        while ContinuousClock.now < deadline {
            let hosts = runtime.store.hosts
            let reads = await network.reads
            let active = await network.hasActiveRequests
            let ready = hosts.count == desktopCount && hosts.allSatisfy { $0.connection == .connected && $0.projects.count == 2 }
            let readsComplete = addresses.allSatisfy { address in
                let counts = reads[address] ?? [:]
                return expected.allSatisfy { key, minimum in counts[key, default: 0] >= minimum }
            }
            if ready && readsComplete && !active { reachedExpected = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        if !reachedExpected {
            let reads = await network.reads
            let summary = addresses.map { "\($0)=\(reads[$0] ?? [:])" }.joined(separator: ", ")
            XCTFail("Desktops never reached expected REST fallback reads (expected \(expected)); reads=[\(summary)]")
            throw AnnexTransportError.disconnected
        }
        // Hold a 200 ms quiet window so any duplicate second refresh pass is captured before exact count assertions.
        let quietDeadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < quietDeadline {
            let last = await network.lastActivity
            let active = await network.hasActiveRequests
            if !active, ContinuousClock.now - last >= .milliseconds(200) { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        for host in runtime.store.hosts {
            XCTAssertEqual(host.projects.map(\.id), ["p1", "p2"], "\(host.name) projects visible from REST fallback")
        }
        let reads = await network.reads
        for address in addresses {
            let counts = reads[address] ?? [:]
            XCTAssertEqual(counts["identity"], 1, "\(address) identity")
            XCTAssertEqual(counts["capabilities"], 1, "\(address) capabilities: incomplete snapshot must not trigger a second refresh pass")
            XCTAssertEqual(counts["ws"], 1, "\(address) sockets")
            XCTAssertEqual(counts["projects"], 1, "\(address) projects")
            XCTAssertEqual(counts["agents"], 2, "\(address) agents")
            XCTAssertEqual(counts["probe"], 1, "\(address) saved-route probes")
        }
        let probing = await network.mostProbingAtOnce
        XCTAssertEqual(probing, desktopCount, "Every desktop probes its routes alongside the others")
    }
}
