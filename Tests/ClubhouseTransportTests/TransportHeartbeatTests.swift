import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport

private actor HeartbeatSocket: AnnexWebSocket {
    private var frames: [Data]
    private var pending: CheckedContinuation<Data, Error>?
    private let clock: AnnexClock
    private(set) var closed = false
    private(set) var pingTimeouts: [Duration] = []
    private(set) var sent: [AnnexJSON] = []
    private var silent = false

    init(_ frames: [String], clock: AnnexClock) {
        self.frames = frames.map { Data($0.utf8) }
        self.clock = clock
    }

    func deliver(_ more: [String]) {
        frames += more.map { Data($0.utf8) }
        if !frames.isEmpty, let pending {
            self.pending = nil
            pending.resume(returning: frames.removeFirst())
        }
    }

    func setSilent(_ value: Bool) { silent = value }

    func receive() async throws -> Data {
        if closed { throw AnnexTransportError.disconnected }
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }

    func send(_ data: Data) throws {
        sent.append(try JSONDecoder().decode(AnnexJSON.self, from: data))
    }

    func ping() async throws {
        try await ping(timeout: AnnexTransport.backgroundPingTimeout)
    }

    func ping(timeout: Duration) async throws {
        guard !closed else { throw AnnexTransportError.disconnected }
        pingTimeouts.append(timeout)
        guard silent else { return }
        // Model URLSessionAnnexWebSocket.ping(timeout:): sleep for the caller's deadline, fail with timedOut,
        // and leave closing the socket to the caller.
        try await clock.sleep(timeout)
        throw URLError(.timedOut)
    }

    func close() {
        closed = true
        pending?.resume(throwing: AnnexTransportError.disconnected)
        pending = nil
    }
}

private actor HeartbeatIO: AnnexIO {
    let identity = AnnexPairingIdentity()
    private let clock: AnnexClock
    private var features: [String: AnnexJSON]
    private var openings: [[String]]
    private(set) var sockets: [HeartbeatSocket] = []

    static let leaseFeatures: [String: AnnexJSON] = [
        "wsResume": .object(["version": .integer(1)]),
        "backgroundLease": .object(["version": .integer(1), "defaultLeaseMs": .integer(180_000), "maxLeaseMs": .integer(300_000)]),
    ]
    static let progressiveFeatures: [String: AnnexJSON] = leaseFeatures.merging(
        ["progressiveSnapshot": .object(["version": .integer(1)])]
    ) { _, new in new }

    static func snapshot(_ seq: Int = 100) -> String {
        #"{"type":"snapshot","epoch":"ep_1","payload":{"lastSeq":\#(seq),"projects":[],"agents":{}}}"#
    }
    static func tier1(_ seq: Int = 100, id: String = "snap-1") -> String {
        #"{"type":"snapshot:tier1","payload":{"tier":1,"snapshotId":"\#(id)","epoch":"ep_1","lastSeq":\#(seq),"protocolVersion":2,"projects":[],"activeAgents":{}}}"#
    }
    static func tier2(_ seq: Int = 100, id: String = "snap-1") -> String {
        #"{"type":"snapshot:tier2","payload":{"tier":2,"snapshotId":"\#(id)","lastSeq":\#(seq),"sleepingAgents":{},"plugins":[]}}"#
    }

    init(clock: AnnexClock, features: [String: AnnexJSON] = [:], openings: [[String]] = [[HeartbeatIO.snapshot()]]) {
        self.clock = clock
        self.features = features
        self.openings = openings
    }

    func setOpenings(_ value: [[String]]) { openings = value }

    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse {
        let path = request.url!.path
        if path.hasSuffix("/identity") {
            let value = try AnnexJSON.object([
                "publicKey": .string(identity.publicKeyBase64),
                "fingerprint": .string(AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64)),
            ])
            return try .init(status: 200, data: JSONEncoder().encode(value))
        }
        var capabilities: [String: AnnexJSON] = [
            "version": .integer(1), "epoch": .string("ep_1"), "controlAuth": .string("mtls-pinned-client"),
            "client": .object(["version": .string("0.43.0")]), "controlAvailable": .bool(true), "commands": .array([]),
            "idempotency": .object(["scope": .string("s"), "maxEntries": .integer(1), "ttlMs": .integer(60_000)]),
        ]
        capabilities.merge(features) { _, new in new }
        return try .init(status: 200, data: JSONEncoder().encode(AnnexJSON.object(capabilities)), etag: #"W/"caps-ep_1""#)
    }

    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket {
        let frames = openings.count > 1 ? openings.removeFirst() : (openings.first ?? [])
        let socket = HeartbeatSocket(frames, clock: clock)
        sockets.append(socket)
        return socket
    }
}

@Suite(.timeLimit(.minutes(1))) struct TransportHeartbeatTests {
    private struct Fixture {
        let clock = AnnexManualClock()
        let io: HeartbeatIO
        let transport: AnnexTransport
        var events: AsyncThrowingStream<AnnexTransportEvent, Error>.Iterator

        init(features: [String: AnnexJSON] = [:], openings: [[String]] = [[HeartbeatIO.snapshot()]]) async throws {
            io = HeartbeatIO(clock: clock.clock, features: features, openings: openings)
            let id = try AnnexPairingIdentity.fingerprint(publicKeyBase64: io.identity.publicKeyBase64)
            let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: id,
                                            verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
            let credentials = MemoryAnnexCredentialStore()
            await credentials.save(try AnnexCredential(bearerToken: "fake-only"), for: id)
            transport = AnnexTransport(host: host, credentials: credentials, io: io,
                                       backoff: AnnexBackoff(initialSeconds: 2, maximumSeconds: 2),
                                       telemetry: AnnexTelemetry(), clock: clock.clock)
            events = await transport.events().makeAsyncIterator()
        }

        mutating func through(_ matches: (AnnexTransportEvent) -> Bool) async throws -> [AnnexTransportEvent] {
            var seen: [AnnexTransportEvent] = []
            while let event = try await events.next() {
                seen.append(event)
                if matches(event) { return seen }
            }
            throw AnnexTransportError.disconnected
        }

        mutating func connect() async throws -> HeartbeatSocket {
            try await transport.connect()
            _ = try await through { $0 == .connection(.connected) }
            return try #require(await io.sockets.last)
        }
    }

    private func eventually(_ what: String, sourceLocation: SourceLocation = #_sourceLocation,
                            _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for \(what)", sourceLocation: sourceLocation)
                throw AnnexTransportError.disconnected
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func foregroundSteadyStatePingsEveryTenSecondsWithFiveSecondTimeoutAndClosesWhenSilent() async throws {
        var f = try await Fixture()
        let socket = try await f.connect()

        // First foreground heartbeat at 10 s with 5 s timeout.
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)
        f.clock.advance(by: .seconds(9))
        for _ in 0..<20 { await Task.yield() }
        #expect(await socket.pingTimeouts.isEmpty)

        f.clock.advance(by: .seconds(1))
        try await eventually("first foreground ping") { await socket.pingTimeouts == [AnnexTransport.foregroundPingTimeout] }

        // Silent dead socket: next ping fires at +10 s, times out at +5 s (15 s total), closes, and reconnects.
        await socket.setSilent(true)
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)
        f.clock.advance(by: .seconds(10))
        try await eventually("second foreground ping") { await socket.pingTimeouts.count == 2 }
        #expect(await socket.pingTimeouts == [.seconds(5), .seconds(5)])

        await f.clock.waitForSleeper(due: AnnexTransport.foregroundPingTimeout)
        f.clock.advance(by: .seconds(4))
        for _ in 0..<20 { await Task.yield() }
        #expect(await socket.closed == false, "Must wait the full 5 s foreground timeout")

        f.clock.advance(by: .seconds(1))
        let seen = try await f.through { if case .connection(.reconnecting) = $0 { true } else { false } }
        #expect(seen.contains { if case .connection(.reconnecting(attempt: 1, delaySeconds: _)) = $0 { true } else { false } })
        #expect(await socket.closed)
        await f.transport.disconnect()
    }

    @Test func foregroundAwaitingFirstSnapshotUsesTenSecondTimeoutThenDropsToFiveSeconds() async throws {
        var f = try await Fixture(openings: [[]])
        try await f.transport.connect()
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)
        let socket = try #require(await f.io.sockets.first)

        // Mid-initial-snapshot: 10 s interval, 10 s timeout so a slow snapshot is not killed at 5 s.
        f.clock.advance(by: .seconds(10))
        try await eventually("mid-snapshot ping") { await socket.pingTimeouts == [AnnexTransport.backgroundPingTimeout] }

        // Deliver snapshot; next heartbeat transitions to 5 s steady-state timeout.
        await socket.deliver([HeartbeatIO.snapshot()])
        _ = try await f.through { $0 == .connection(.connected) }
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)
        f.clock.advance(by: .seconds(10))
        try await eventually("post-snapshot ping") { await socket.pingTimeouts == [.seconds(10), .seconds(5)] }
        await f.transport.disconnect()
    }

    @Test func foregroundBetweenTier1AndTier2UsesTenSecondTimeoutThenDropsToFiveSeconds() async throws {
        var f = try await Fixture(features: HeartbeatIO.progressiveFeatures, openings: [[HeartbeatIO.tier1()]])
        let socket = try await f.connect()

        // Tier 1 arrived, Tier 2 is still awaited: keep 10 s pong timeout.
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)
        f.clock.advance(by: .seconds(10))
        try await eventually("mid-tier2 ping") { await socket.pingTimeouts == [.seconds(10)] }

        // Once Tier 2 completes the baseline, return to 5 s steady-state timeout.
        await socket.deliver([HeartbeatIO.tier2()])
        _ = try await f.through { if case .message(let e) = $0 { e.type == "snapshot:tier2" } else { false } }
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)
        f.clock.advance(by: .seconds(10))
        try await eventually("post-tier2 ping") { await socket.pingTimeouts == [.seconds(10), .seconds(5)] }
        await f.transport.disconnect()
    }

    @Test func foregroundMidResumeReplayUsesTenSecondTimeoutThenDropsToFiveSeconds() async throws {
        var f = try await Fixture(features: HeartbeatIO.leaseFeatures)
        let socket = try await f.connect()

        #expect(await f.transport.beginBackgroundLease(.seconds(30)))
        #expect(await f.transport.resumeForeground())
        // Desktop begins replay but hasn't finished yet (resumeExchange != nil; 30 s replay deadline armed).
        await socket.deliver([#"{"type":"replay:start","epoch":"ep_1","fromSeq":101,"toSeq":101,"count":1}"#])
        await f.clock.waitForSleeper(due: .seconds(30))
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)

        f.clock.advance(by: .seconds(10))
        try await eventually("mid-replay ping") { await socket.pingTimeouts == [.seconds(10)] }

        await socket.deliver([
            #"{"type":"agent:status","seq":101,"replayed":true,"payload":{}}"#,
            #"{"type":"replay:end","epoch":"ep_1","lastSeq":101}"#,
        ])
        _ = try await f.through { if case .resumed = $0 { true } else { false } }
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)
        f.clock.advance(by: .seconds(10))
        try await eventually("post-replay ping") { await socket.pingTimeouts == [.seconds(10), .seconds(5)] }
        await f.transport.disconnect()
    }

    @Test(arguments: [true, false])
    func backgroundKeepsTwentySecondIntervalAndTenSecondTimeoutAndReturnRestoresForeground(supportsLease: Bool) async throws {
        var f = try await Fixture(features: supportsLease ? HeartbeatIO.leaseFeatures : [:])
        let socket = try await f.connect()

        // Connected in foreground: 10 s sleeper is active.
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)

        // Entering background cancels the 10 s foreground sleep and switches to 20 s / 10 s,
        // even when the desktop does not support backgroundLease.
        let leased = await f.transport.beginBackgroundLease(.seconds(30))
        #expect(leased == supportsLease)
        await f.clock.waitForSleeper(due: AnnexTransport.backgroundHeartbeatInterval)

        f.clock.advance(by: .seconds(19))
        for _ in 0..<20 { await Task.yield() }
        #expect(await socket.pingTimeouts.isEmpty, "No ping before 20 s in background")

        f.clock.advance(by: .seconds(1))
        try await eventually("background ping") { await socket.pingTimeouts == [AnnexTransport.backgroundPingTimeout] }

        // Wait for the next 20 s background sleep, then return to foreground mid-sleep.
        await f.clock.waitForSleeper(due: AnnexTransport.backgroundHeartbeatInterval)
        #expect(await f.transport.resumeForeground())
        if supportsLease {
            // Complete the foreground resume exchange so we return to steady state.
            await socket.deliver([
                #"{"type":"replay:start","epoch":"ep_1","fromSeq":100,"toSeq":100,"count":0}"#,
                #"{"type":"replay:end","epoch":"ep_1","lastSeq":100}"#,
            ])
            _ = try await f.through { if case .resumed = $0 { true } else { false } }
        }

        // Returning to foreground reschedules onto the 10 s interval without double-pinging immediately.
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)
        #expect(await socket.pingTimeouts.count == 1)

        f.clock.advance(by: .seconds(10))
        try await eventually("restored foreground ping") {
            await socket.pingTimeouts == [AnnexTransport.backgroundPingTimeout, AnnexTransport.foregroundPingTimeout]
        }
        await f.transport.disconnect()
    }

    @Test func backgroundSilentTimeoutWaitsFullTenSeconds() async throws {
        var f = try await Fixture()
        let socket = try await f.connect()
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)

        _ = await f.transport.beginBackgroundLease(.seconds(30))
        await f.clock.waitForSleeper(due: AnnexTransport.backgroundHeartbeatInterval)
        await socket.setSilent(true)

        f.clock.advance(by: .seconds(20))
        try await eventually("background silent ping") { await socket.pingTimeouts == [.seconds(10)] }

        await f.clock.waitForSleeper(due: AnnexTransport.backgroundPingTimeout)
        f.clock.advance(by: .seconds(9))
        for _ in 0..<20 { await Task.yield() }
        #expect(await socket.closed == false, "Background ping keeps the 10 s pong timeout")

        f.clock.advance(by: .seconds(1))
        _ = try await f.through { if case .connection(.reconnecting) = $0 { true } else { false } }
        #expect(await socket.closed)
        await f.transport.disconnect()
    }

    @Test func disconnectAndReconnectResetsBackgroundStateToForeground() async throws {
        var f = try await Fixture()
        _ = try await f.connect()
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)

        _ = await f.transport.beginBackgroundLease(.seconds(30))
        await f.clock.waitForSleeper(due: AnnexTransport.backgroundHeartbeatInterval)

        await f.transport.disconnect()
        let second = try await f.connect()
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)
        f.clock.advance(by: .seconds(10))
        try await eventually("fresh foreground ping after reconnect") {
            await second.pingTimeouts == [AnnexTransport.foregroundPingTimeout]
        }
        await f.transport.disconnect()
    }
}
