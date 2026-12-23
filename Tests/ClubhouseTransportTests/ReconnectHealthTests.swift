import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport

private actor HealthSocket: AnnexWebSocket {
    private var frames: [AnnexEnvelope]
    private var pending: CheckedContinuation<Data, Error>?
    private var closed = false
    init(snapshot: Bool) { frames = snapshot ? [.init(type: "snapshot", lastSeq: 0)] : [] }
    func receive() async throws -> Data {
        if closed { throw AnnexTransportError.disconnected }
        if !frames.isEmpty { return try JSONEncoder().encode(frames.removeFirst()) }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    func send(_ data: Data) {}
    func ping() {}
    func close() {
        closed = true
        pending?.resume(throwing: AnnexTransportError.disconnected); pending = nil
    }
    func snapshot() throws {
        let frame = AnnexEnvelope(type: "snapshot", lastSeq: 1)
        if let pending { self.pending = nil; pending.resume(returning: try JSONEncoder().encode(frame)) }
        else { frames.append(frame) }
    }
}

private actor HealthIO: AnnexIO {
    let identity = AnnexPairingIdentity()
    let clock: AnnexManualClock
    var timesOut = true
    var identityDelay: Duration = .zero
    var wrongIdentity = false
    var initialSnapshot = true
    private(set) var sockets: [HealthSocket] = []
    private(set) var requests = 0
    init(clock: AnnexManualClock) { self.clock = clock }
    func configure(timeout: Bool = false, delay: Duration = .zero, wrong: Bool = false, snapshot: Bool = true) {
        timesOut = timeout; identityDelay = delay; wrongIdentity = wrong; initialSnapshot = snapshot
    }
    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse {
        requests += 1
        // Any request: once the identity is verified, a reconnect starts with capabilities.
        if timesOut { try await clock.clock.sleep(.seconds(31)); throw URLError(.timedOut) }
        guard request.url?.path.hasSuffix("identity") == true else {
            return .init(status: 200, data: Data(#"{"version":1,"epoch":"e","controlAuth":"mtls-pinned-client","client":{"version":"0.43.0"},"controlAvailable":true,"commands":[],"idempotency":{"scope":"peer-and-epoch","maxEntries":1,"ttlMs":1}}"#.utf8))
        }
        clock.advance(by: identityDelay)
        let fingerprint = try AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64)
        let value = AnnexJSON.object(["publicKey": .string(identity.publicKeyBase64), "fingerprint": .string(wrongIdentity ? "wrong" : fingerprint)])
        return try .init(status: 200, data: JSONEncoder().encode(value))
    }
    func openWebSocket(_ request: URLRequest) -> any AnnexWebSocket {
        let socket = HealthSocket(snapshot: initialSnapshot); sockets.append(socket); return socket
    }
}

private func healthTransport(_ io: HealthIO) async throws -> AnnexTransport {
    let id = try AnnexPairingIdentity.fingerprint(publicKeyBase64: io.identity.publicKeyBase64)
    let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: id,
                                  verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
    let credentials = MemoryAnnexCredentialStore()
    await credentials.save(try AnnexCredential(bearerToken: "fake-only"), for: id)
    return AnnexTransport(host: host, credentials: credentials, io: io, telemetry: AnnexTelemetry(), clock: io.clock.clock)
}
private typealias HealthEvents = AsyncThrowingStream<AnnexTransportEvent, Error>.Iterator
private func nextRetry(_ events: inout HealthEvents) async throws -> (Int, Double) {
    while let event = try await events.next() {
        if case .connection(.reconnecting(let attempt, let delay)) = event { return (attempt, delay) }
    }
    throw AnnexTransportError.disconnected
}
private func waitConnected(_ events: inout HealthEvents) async throws {
    while let event = try await events.next() { if event == .connection(.connected) { return } }
    throw AnnexTransportError.disconnected
}
private func releaseRetry(_ clock: AnnexManualClock, delay: Double) async {
    await clock.waitForSleepers(); clock.advance(by: .seconds(delay))
}

@Test(.timeLimit(.minutes(1))) func reconnectHealthLongIdentityTimeoutsEscalate() async throws {
    let clock = AnnexManualClock(); let io = HealthIO(clock: clock)
    let transport = try await healthTransport(io)
    var events = await transport.events().makeAsyncIterator()
    try await transport.connect()
    for expected in 1...3 {
        await clock.waitForSleepers(); clock.advance(by: .seconds(31))
        let (attempt, delay) = try await nextRetry(&events)
        #expect(attempt == expected)
        let ceiling = 0.5 * pow(2, Double(expected - 1))
        #expect(delay >= ceiling / 2 && delay <= ceiling)
        if expected < 3 { await releaseRetry(clock, delay: delay) }
    }
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1)), arguments: [0.0, 29.0, 30.0])
func reconnectHealthResetsOnlyAfterHealthySnapshotTime(healthySeconds: Double) async throws {
    let clock = AnnexManualClock(); let io = HealthIO(clock: clock)
    let transport = try await healthTransport(io)
    var events = await transport.events().makeAsyncIterator()
    try await transport.connect()
    await clock.waitForSleepers(); clock.advance(by: .seconds(31))
    let first = try await nextRetry(&events); #expect(first.0 == 1)
    // A slow successful identity must not count as healthy connection time.
    await io.configure(delay: .seconds(40))
    await releaseRetry(clock, delay: first.1)
    try await waitConnected(&events)
    clock.advance(by: .seconds(healthySeconds))
    // Later snapshots must not restart the healthy clock.
    try await io.sockets.last?.snapshot()
    while let event = try await events.next() { if case .message(let frame) = event, frame.type == "snapshot", frame.lastSeq == 1 { break } }
    await io.sockets.last?.close()
    let retry = try await nextRetry(&events)
    #expect(retry.0 == (healthySeconds >= 30 ? 1 : 2))
    // A prior healthy timestamp cannot reset a subsequent failed attempt.
    await io.configure(timeout: true)
    await releaseRetry(clock, delay: retry.1)
    await clock.waitForSleepers(); clock.advance(by: .seconds(31))
    #expect(try await nextRetry(&events).0 == retry.0 + 1)
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func reconnectHealthAwaitingSnapshotIsNotHealthy() async throws {
    let clock = AnnexManualClock(); let io = HealthIO(clock: clock)
    let transport = try await healthTransport(io)
    var events = await transport.events().makeAsyncIterator()
    try await transport.connect()
    await clock.waitForSleepers(); clock.advance(by: .seconds(31))
    let first = try await nextRetry(&events)
    await io.configure(snapshot: false)
    await releaseRetry(clock, delay: first.1)
    await clock.waitForSleepers() // consume ping loop: socket opened, no snapshot
    clock.advance(by: .seconds(40))
    await io.sockets.last?.close()
    #expect(try await nextRetry(&events).0 == 2)
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func reconnectHealthCancellationAndIdentityMismatchStop(terminal: Bool) async throws {
    let clock = AnnexManualClock(); let io = HealthIO(clock: clock)
    if terminal { await io.configure(wrong: true) }
    let transport = try await healthTransport(io)
    var events = await transport.events().makeAsyncIterator()
    try await transport.connect()
    while let event = try await events.next() { if event == .connection(.connecting) { break } }
    if terminal {
        while let event = try await events.next() { if event == .connection(.failed(.identityMismatch)) { break } }
    } else { await clock.waitForSleepers() }
    await transport.disconnect()
    // Drain through the disconnect, which is ordered after cancellation.
    while let event = try await events.next() {
        #expect({ if case .connection(.reconnecting) = event { false } else { true } }())
        if event == .connection(.disconnected) { break }
    }
    #expect(clock.sleeperCount == 0)
    clock.advance(by: .seconds(1000))
    #expect(await io.requests == 1)
}

/// The service settles a long outage as offline from these events, so the transport must keep trying at a bounded
/// pace, report each failure as `.reconnecting` (never a new `.connecting`), and recover on its own.
@Test(.timeLimit(.minutes(1))) func reconnectHealthLongOutageKeepsACalmBoundedCadenceAndRecovers() async throws {
    let clock = AnnexManualClock(); let io = HealthIO(clock: clock)
    let transport = try await healthTransport(io)
    var events = await transport.events().makeAsyncIterator()
    try await transport.connect()
    while let event = try await events.next() { if event == .connection(.connecting) { break } }
    for expected in 1...40 {
        await clock.waitForSleepers(); clock.advance(by: .seconds(31))
        guard case .connection(.reconnecting(let attempt, let delay))? = try await events.next() else {
            Issue.record("Attempt \(expected) reported something other than its failure"); return
        }
        #expect(attempt == expected && delay <= 30)
        if expected >= 7 { #expect(delay >= 15, "A long outage never returns to fast retries") }
        if expected == 40 { await io.configure() }
        await releaseRetry(clock, delay: delay)
    }
    #expect(try await events.next() == .connection(.connected))
    await transport.disconnect()
}
