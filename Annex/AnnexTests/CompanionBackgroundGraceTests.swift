import AnnexTestSupport
import XCTest
@testable import ClubhouseGo
@testable import ClubhouseTransport

/// One computer's event socket. Pings are answered unless the test silences it.
private actor GraceSocket: AnnexWebSocket {
    private var initial = true
    private var pending: CheckedContinuation<Data, Error>?
    private(set) var closed = false
    private(set) var pings = 0
    private var answers = true
    private var holdsPings = false
    private var heldPing: CheckedContinuation<Void, Never>?
    var isPingHeld: Bool { heldPing != nil }
    private let withholdsSnapshot: Bool
    init(withholdsSnapshot: Bool) { self.withholdsSnapshot = withholdsSnapshot }
    func silence() { answers = false }
    func holdPings() { holdsPings = true }
    func releasePing() { holdsPings = false; heldPing?.resume(); heldPing = nil }
    func receive() async throws -> Data {
        guard !closed else { throw AnnexTransportError.disconnected }
        if initial, !withholdsSnapshot {
            initial = false
            return Data(#"{"type":"snapshot","payload":{"lastSeq":0,"projects":[],"agents":{}}}"#.utf8)
        }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    /// `client:` frames sent, in order.
    private(set) var clientFrames: [String] = []
    private(set) var leaseMs: Int64?
    func send(_ data: Data) {
        guard let frame = try? JSONDecoder().decode(AnnexJSON.self, from: data), let type = frame["type"]?.string, type.hasPrefix("client:") else { return }
        clientFrames.append(type)
        leaseMs = frame["payload"]?["leaseMs"]?.integer ?? leaseMs
    }
    func ping() async throws {
        pings += 1
        if holdsPings { await withCheckedContinuation { heldPing = $0 } }
        guard answers, !closed else { throw AnnexTransportError.disconnected }
    }
    func close() {
        closed = true
        pending?.resume(throwing: AnnexTransportError.disconnected); pending = nil
    }
}

private actor GraceIO: AnnexIO {
    let identity = AnnexPairingIdentity()
    private(set) var requests = 0
    private(set) var sockets: [GraceSocket] = []
    private var withholdsSnapshots = false
    private let offersLease: Bool
    init(offersLease: Bool) { self.offersLease = offersLease }
    private var holdsCatalog = false
    private var heldCatalog: [CheckedContinuation<Void, Never>] = []
    /// Later sockets open but never send their snapshot, like a large one on a slow link.
    func withholdSnapshots(holdingCatalog: Bool) { withholdsSnapshots = true; holdsCatalog = holdingCatalog }
    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse {
        requests += 1
        if holdsCatalog, request.url?.lastPathComponent == "projects" { await withCheckedContinuation { heldCatalog.append($0) } }
        let value: AnnexJSON
        switch request.url?.lastPathComponent {
        case "identity":
            value = try .object(["publicKey": .string(identity.publicKeyBase64),
                                 "fingerprint": .string(AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64))])
        case "capabilities":
            var document: [String: AnnexJSON] = [
                "version": .integer(1), "epoch": .string("e"), "controlAuth": .string("mtls-pinned-client"), "client": .object(["version": .string("0.43.0")]),
                "controlAvailable": .bool(true), "commands": .array([]),
                "idempotency": .object(["scope": .string("client"), "maxEntries": .integer(16), "ttlMs": .integer(60000)])]
            if offersLease { document["backgroundLease"] = .object(["version": .integer(1)]) }
            value = .object(document)
        default: value = .array([])
        }
        return try .init(status: 200, data: JSONEncoder().encode(value))
    }
    func openWebSocket(_ request: URLRequest) -> any AnnexWebSocket {
        let socket = GraceSocket(withholdsSnapshot: withholdsSnapshots); sockets.append(socket); return socket
    }
    func releaseAll() async {
        holdsCatalog = false
        for held in heldCatalog { held.resume() }
        heldCatalog = []
        for socket in sockets { await socket.releasePing() }
    }
}

/// UIKit's background-task assertion with a test-driven expiration.
@MainActor private final class GraceBackgroundTasks: CompanionBackgroundTasking {
    nonisolated deinit {}
    private var next = 1
    private var expirations: [Int: @MainActor @Sendable () -> Void] = [:]
    var held: Set<Int> { Set(expirations.keys) }
    func begin(name: String, expiration: @escaping @MainActor @Sendable () -> Void) -> Int? {
        defer { next += 1 }
        expirations[next] = expiration
        return next
    }
    func end(_ id: Int) { expirations[id] = nil }
    func expireAll() { for id in expirations.keys.sorted() { expirations[id]?() } }
}

@MainActor private final class FakeNetworkPath: AnnexNetworkPathMonitoring {
    nonisolated deinit {}
    var onChange: (@MainActor (AnnexNetworkPathSnapshot) -> Void)?
    private(set) var starts = 0
    private(set) var stops = 0
    func start() { starts += 1 }
    func stop() { stops += 1 }
}

/// Records only what the service forwards.
private actor RecordingTransport: AnnexTransporting {
    private(set) var paths: [AnnexNetworkPathSnapshot] = []
    private(set) var probes: [Duration] = []
    func probeLiveness(timeout: Duration) -> Bool { probes.append(timeout); return true }
    func updateNetworkPath(_ path: AnnexNetworkPathSnapshot) { paths.append(path) }
    func events() -> AsyncThrowingStream<AnnexTransportEvent, Error> { .init { _ in } }
    func connect() throws {}
    func disconnect() {}
    func read(_ route: AnnexReadRoute) throws -> AnnexJSON { .null }
    func execute(_ command: AnnexCommand) throws -> AnnexCommandReceipt { throw AnnexTransportError.disconnected }
    func upload(agentID: String, data: Data, mimeType: String) throws -> AnnexAttachmentUpload { throw AnnexTransportError.disconnected }
    func respondToHelperPermission(agentID: String, requestID: String, allow: Bool) throws {}
    func terminalEvents() -> AsyncStream<AnnexTerminalEvent> { .init { $0.finish() } }
    func sendTerminal(_ frame: AnnexTerminalFrame) throws {}
    func supportsShellReattach() -> Bool? { nil }
    func voice(_ route: AnnexVoiceRoute, body: Data?) throws -> AnnexHTTPResponse { throw AnnexTransportError.disconnected }
    func managedHooks(projectID: String, agentID: String, body: Data) throws -> AnnexHTTPResponse { throw AnnexTransportError.disconnected }
    func sendVoiceHeartbeat(sessionID: String, seq: Int, playbackDrained: Bool) throws {}
}

/// The runtime's background grace window and network path wiring: the real lifecycle, service and transport, with only
/// the network, the clock and the system's background task replaced.
@MainActor final class CompanionBackgroundGraceTests: XCTestCase {
    /// Everything the service reports, to catch a brief `.offline` or `.resyncRequired` between two stable states.
    @MainActor private final class EventLog {
        nonisolated deinit {}
        var connections: [CompanionConnection] = []
        var resyncs = 0
    }
    private struct Harness {
        let runtime: CompanionRuntime
        let io: GraceIO
        let hostID: String
        let tasks: GraceBackgroundTasks
        let clock: AnnexManualClock
        let log: EventLog
    }

    private func trustedHost(_ identity: AnnexPairingIdentity) throws -> TrustedAnnexHost {
        try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 8443),
                             verifiedHostID: AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64),
                             verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "01", count: 32)))
    }

    /// A connected computer, with `clock` driving both the grace window and the transport's timers.
    private func connected(offersLease: Bool = false) async throws -> Harness {
        let io = GraceIO(offersLease: offersLease), clock = AnnexManualClock(), tasks = GraceBackgroundTasks(), log = EventLog()
        let host = try trustedHost(io.identity)
        let credentials = MemoryAnnexCredentialStore()
        await credentials.save(try AnnexCredential(bearerToken: "fixture-only"), for: host.hostID)
        let transport = AnnexTransport(host: host, credentials: credentials, io: io, telemetry: AnnexTelemetry(), clock: clock.clock)
        let runtime = CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, backgroundTasks: tasks,
                                       lifecycleClock: clock.clock, networkPath: FakeNetworkPath())
        runtime.store.start()
        let events = runtime.service.events()
        let recorder = Task {
            for await event in events {
                switch event {
                case .hosts(let hosts): if let connection = hosts.first?.connection { log.connections.append(connection) }
                case .resyncRequired: log.resyncs += 1
                default: break
                }
            }
        }
        addTeardownBlock { @MainActor in
            recorder.cancel()
            await io.releaseAll()
            tasks.expireAll() // Ends a window a failed test left open.
            await runtime.lifecycle.settle()
            await runtime.service.shutdown()
            runtime.store.stop()
        }
        await runtime.service.register(.init(host: host, alias: "Fixture", transport: transport))
        try await eventually("connected") { runtime.store.hosts.first?.connection == .connected }
        return .init(runtime: runtime, io: io, hostID: host.hostID, tasks: tasks, clock: clock, log: log)
    }

    private func eventually(_ what: String, timeout: Duration = .seconds(5), file: StaticString = #filePath, line: UInt = #line,
                            _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for: \(what)", file: file, line: line)
    }

    private struct NoWindow: Error {}
    /// Returns once the window's timer runs. Throws, rather than waiting for ever, when the app suspended instead.
    private func windowOpen(_ harness: Harness) async throws {
        try await Task.sleep(for: .milliseconds(100))
        guard harness.runtime.store.hosts.first?.connection == .connected else { throw NoWindow() }
        await harness.clock.waitForSleeper(due: CompanionLifecycle.defaultGraceDuration)
    }
    private func expireWindow(_ harness: Harness) async throws {
        try await windowOpen(harness)
        harness.clock.advance(by: CompanionLifecycle.defaultGraceDuration)
        await harness.runtime.lifecycle.settle()
    }

    // MARK: Grace window

    func testReturnInsideTheWindowKeepsTheConnectionAndReadsNothing() async throws {
        let harness = try await connected()
        var transitions: [CompanionLiveService.GraceTransition] = []
        harness.runtime.service.onGraceTransition = { transitions.append($0) }
        // The connection's own first reads are over once nothing new was asked for a while.
        var requests = await harness.io.requests
        while true {
            try await Task.sleep(for: .milliseconds(100))
            let now = await harness.io.requests
            if now == requests { break }
            requests = now
        }
        harness.log.connections = []; harness.log.resyncs = 0

        harness.runtime.enterBackground()
        XCTAssertEqual(harness.tasks.held.count, 1, "The window needs background time before the phase change returns")
        XCTAssertEqual(transitions, [.began])
        try await windowOpen(harness)
        harness.clock.advance(by: .seconds(10))
        XCTAssertEqual(harness.runtime.store.hosts.first?.connection, .connected, "Nothing disconnects inside the window")
        harness.runtime.enterForeground()
        await harness.runtime.lifecycle.settle()
        try await Task.sleep(for: .milliseconds(100)) // Anything the return started would have begun by now.

        let sockets = await harness.io.sockets
        XCTAssertEqual(sockets.count, 1, "No reconnect")
        let pings = await sockets[0].pings, closed = await sockets[0].closed, after = await harness.io.requests
        XCTAssertEqual(pings, 1, "One liveness probe")
        XCTAssertFalse(closed)
        XCTAssertEqual(after, requests, "No reload")
        let frames = await sockets[0].clientFrames
        XCTAssertEqual(frames, [], "A desktop without the lease hears nothing of it")
        XCTAssertTrue(harness.log.connections.allSatisfy { $0 == .connected }, "\(harness.log.connections)")
        XCTAssertEqual(harness.log.resyncs, 0)
        XCTAssertEqual(transitions, [.began, .returned])
        XCTAssertTrue(harness.tasks.held.isEmpty)
        XCTAssertEqual(harness.runtime.store.hosts.first?.connection, .connected)
    }

    func testADesktopWithTheLeaseHearsOfLeavingAndReturning() async throws {
        let harness = try await connected(offersLease: true)
        let socket = await harness.io.sockets[0]
        harness.runtime.enterBackground()
        try await eventually("the lease request") { await socket.clientFrames == ["client:backgrounding"] }
        harness.runtime.enterForeground()
        await harness.runtime.lifecycle.settle()
        // Away again and straight back: whatever is sent, the return is last.
        harness.runtime.enterBackground()
        harness.runtime.enterForeground()
        await harness.runtime.lifecycle.settle()
        let frames = await socket.clientFrames, count = await harness.io.sockets.count
        XCTAssertEqual(frames.prefix(2), ["client:backgrounding", "client:foreground"])
        XCTAssertEqual(frames.last, "client:foreground")
        XCTAssertEqual(count, 1, "No reconnect")
        let leaseMs = await socket.leaseMs
        XCTAssertEqual(leaseMs, 30_000, "The computer stays locked for as long as this")
    }

    func testAFailedProbeAfterTheWindowReconnectsAtOnce() async throws {
        let harness = try await connected()
        let first = await harness.io.sockets[0]
        await first.silence()
        harness.runtime.enterBackground()
        harness.runtime.enterForeground()
        // The manual clock never moves, so waiting out the transport's own retry delay would never finish.
        try await eventually("a new connection") {
            let count = await harness.io.sockets.count
            return count == 2 && harness.runtime.store.hosts.first?.connection == .connected
        }
        let closed = await first.closed
        XCTAssertTrue(closed)
        await harness.runtime.lifecycle.settle()
        let count = await harness.io.sockets.count
        XCTAssertEqual(count, 2, "Exactly one reconnect")
    }

    func testAComputerWaitingToRetryIsTriedAtOnceOnReturn() async throws {
        let harness = try await connected()
        await harness.io.sockets[0].close()
        try await eventually("a retry delay") { harness.runtime.store.hosts.first?.connection == .reconnecting }
        harness.runtime.enterBackground()
        try await Task.sleep(for: .milliseconds(100))
        let away = await harness.io.sockets.count
        XCTAssertEqual(away, 1, "Still waiting: the manual clock never moves, so the delay can't run out by itself")
        harness.runtime.enterForeground()
        try await eventually("a new connection") { harness.runtime.store.hosts.first?.connection == .connected }
        await harness.runtime.lifecycle.settle()
        let count = await harness.io.sockets.count
        XCTAssertEqual(count, 2, "Exactly one reconnect")
    }

    func testAReturnLeavesAComputerThatIsStillLoadingAlone() async throws {
        try await assertReturnKeepsASocketAwaitingItsSnapshot(service: .synchronizing, pings: 0)
    }

    /// The REST catalog can show the computer as connected while its new socket still waits for the first snapshot.
    func testAReturnKeepsAConnectedSocketStillWaitingForItsSnapshot() async throws {
        try await assertReturnKeepsASocketAwaitingItsSnapshot(service: .connected, pings: 1)
    }

    private func assertReturnKeepsASocketAwaitingItsSnapshot(service: CompanionConnection, pings expected: Int) async throws {
        let harness = try await connected()
        await harness.io.withholdSnapshots(holdingCatalog: service == .synchronizing)
        await harness.io.sockets[0].close()
        try await eventually("a retry delay") { harness.runtime.store.hosts.first?.connection == .reconnecting }
        try await eventually("the transport's own reconnect") {
            harness.clock.advance(by: .milliseconds(100))
            return await harness.io.sockets.count == 2
        }
        try await eventually("\(service)") { harness.runtime.store.hosts.first?.connection == service }
        harness.runtime.enterBackground()
        harness.runtime.enterForeground()
        await harness.runtime.lifecycle.settle()
        try await Task.sleep(for: .milliseconds(100))
        let sockets = await harness.io.sockets
        XCTAssertEqual(sockets.count, 2, "No reconnect")
        let closed = await sockets[1].closed, pings = await sockets[1].pings
        XCTAssertFalse(closed, "A socket waiting for its snapshot is healthy")
        XCTAssertEqual(pings, expected)
        XCTAssertEqual(harness.runtime.store.hosts.first?.connection, service)
    }

    func testLeavingAgainDuringTheProbeStartsNoReconnect() async throws {
        let harness = try await connected()
        let socket = await harness.io.sockets[0]
        await socket.holdPings()
        harness.runtime.enterBackground()
        harness.runtime.enterForeground()
        try await eventually("the probe") { await socket.isPingHeld }
        await socket.silence()
        harness.runtime.enterBackground()
        await socket.releasePing()
        try await eventually("the dead socket closed") { await socket.closed }
        try await Task.sleep(for: .milliseconds(100))
        let count = await harness.io.sockets.count
        XCTAssertEqual(count, 1, "A cancelled return leaves the retry to the transport")
    }

    func testTheWindowRunningOutSuspendsAndTheNextReturnReconnects() async throws {
        let harness = try await connected()
        harness.runtime.enterBackground()
        try await expireWindow(harness)
        try await eventually("offline") { harness.runtime.store.hosts.first?.connection == .offline }
        let closed = await harness.io.sockets[0].closed
        XCTAssertTrue(closed)
        XCTAssertTrue(harness.tasks.held.isEmpty)
        harness.runtime.enterForeground()
        await harness.runtime.lifecycle.settle()
        try await eventually("reconnected") { harness.runtime.store.hosts.first?.connection == .connected }
        let count = await harness.io.sockets.count
        XCTAssertEqual(count, 2)
    }

    func testTheSystemExpiringTheBackgroundTaskClosesEveryConnection() async throws {
        let harness = try await connected()
        harness.runtime.enterBackground()
        XCTAssertEqual(harness.tasks.held.count, 1)
        try await windowOpen(harness)
        harness.tasks.expireAll()
        XCTAssertTrue(harness.tasks.held.isEmpty, "The task ends before the expiration handler returns")
        await harness.runtime.lifecycle.settle()
        let closed = await harness.io.sockets[0].closed
        XCTAssertTrue(closed)
        try await eventually("offline") { harness.runtime.store.hosts.first?.connection == .offline }
        harness.clock.advance(by: .seconds(120))
        try await Task.sleep(for: .milliseconds(50))
        let count = await harness.io.sockets.count
        XCTAssertEqual(count, 1, "Nothing reconnects in the background")
    }

    /// Before/after evidence for the redesign: the same computer, returning inside the window and after it. The
    /// network here answers at once, so the times are the app's own work; the counts carry over to a real network.
    func testReturnCostInsideAndAfterTheWindow() async throws {
        let harness = try await connected()
        func measuredReturn() async throws -> (milliseconds: Double, sockets: Int, requests: Int) {
            let sockets = await harness.io.sockets.count, requests = await harness.io.requests
            let start = ContinuousClock.now
            harness.runtime.enterForeground()
            await harness.runtime.lifecycle.settle()
            try await eventually("connected") { harness.runtime.store.hosts.first?.connection == .connected }
            let elapsed = (ContinuousClock.now - start) / .milliseconds(1)
            let nowSockets = await harness.io.sockets.count, nowRequests = await harness.io.requests
            return (elapsed, nowSockets - sockets, nowRequests - requests)
        }
        try await Task.sleep(for: .milliseconds(200))
        harness.runtime.enterBackground()
        let within = try await measuredReturn()
        harness.runtime.enterBackground()
        try await expireWindow(harness)
        try await eventually("offline") { harness.runtime.store.hosts.first?.connection == .offline }
        let after = try await measuredReturn()
        print("GRACE_WAKE within: ms=\(within.milliseconds) sockets=\(within.sockets) requests=\(within.requests)"
            + " | after: ms=\(after.milliseconds) sockets=\(after.sockets) requests=\(after.requests)")
        XCTAssertEqual(within.sockets, 0)
        XCTAssertEqual(within.requests, 0)
        XCTAssertEqual(after.sockets, 1)
        XCTAssertGreaterThan(after.requests, 0)
    }

    // MARK: Network path

    func testEveryTransportGetsEachPathInOrderAndALateOneGetsTheLatest() async throws {
        let monitor = FakeNetworkPath()
        CompanionSceneTestSupport.restoreRegistrations = { [] }
        defer { CompanionSceneTestSupport.restoreRegistrations = nil }
        var runtime: CompanionRuntime? = CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false, networkPath: monitor)
        XCTAssertEqual(monitor.starts, 0)
        await runtime?.start()
        XCTAssertEqual(monitor.starts, 1, "The monitor starts with the runtime")
        let first = RecordingTransport(), second = RecordingTransport(), late = RecordingTransport()
        for transport in [first, second] {
            await runtime?.service.register(.init(host: try trustedHost(AnnexPairingIdentity()), alias: "Fixture", transport: transport))
        }
        let before = await first.paths
        XCTAssertEqual(before, [], "Nothing is known yet")
        let wifi = AnnexNetworkPathSnapshot(isSatisfied: true, interfaceSignature: "wifi-en0")
        let none = AnnexNetworkPathSnapshot(isSatisfied: false)
        let cellular = AnnexNetworkPathSnapshot(isSatisfied: true, isExpensive: true, interfaceSignature: "cellular-pdp_ip0")
        for path in [wifi, none, cellular] { monitor.onChange?(path) }
        for transport in [first, second] {
            try await eventually("three paths") { await transport.paths.count == 3 }
            let paths = await transport.paths
            XCTAssertEqual(paths, [wifi, none, cellular])
        }
        await runtime?.service.register(.init(host: try trustedHost(AnnexPairingIdentity()), alias: "Late", transport: late))
        try await eventually("the cached path") { await !late.paths.isEmpty }
        let latePaths = await late.paths
        XCTAssertEqual(latePaths, [cellular], "Only the latest path matters to a new connection")

        runtime = nil
        try await eventually("the monitor stops with the runtime") { monitor.stops == 1 }
    }

    func testTheLeaseForwardsProbesAndPathsUntilItIsRetired() async throws {
        let base = RecordingTransport(), lease = CompanionLeasedTransport(base)
        let path = AnnexNetworkPathSnapshot(isSatisfied: true, interfaceSignature: "wifi-en0")
        let alive = await lease.probeLiveness(timeout: .seconds(2))
        await lease.updateNetworkPath(path)
        XCTAssertTrue(alive)
        lease.retire()
        let retired = await lease.probeLiveness(timeout: .seconds(2))
        await lease.updateNetworkPath(.init(isSatisfied: false))
        XCTAssertFalse(retired)
        let probes = await base.probes, paths = await base.paths
        XCTAssertEqual(probes, [.seconds(2)])
        XCTAssertEqual(paths, [path])
    }
}
