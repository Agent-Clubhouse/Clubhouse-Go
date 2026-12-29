import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport

// Failure modes of AnnexTransport driven through fake IO: route validation, capability
// downgrades, malformed receipts and frames, replay gaps, TLS-class errors and the
// telemetry hello/ack negotiation. No real network, no fixed sleeps.

private let failureCapabilities = #"{"version":1,"epoch":"epoch1","controlAuth":"mtls-pinned-client","client":{"version":"0.43.0"},"controlAvailable":true,"commands":["chat.send","chat.interrupt"],"idempotency":{"scope":"peer-and-epoch","maxEntries":2048,"ttlMs":3600000}}"#
private func failureHost(_ hostID: String = "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef") throws -> TrustedAnnexHost {
    try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: hostID,
                         verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
}

/// Plays back HTTP responses in order and records every request it was asked to perform.
private actor QueueIO: AnnexIO {
    private var responses: [AnnexHTTPResponse]
    private(set) var requests: [URLRequest] = []
    init(_ responses: [AnnexHTTPResponse] = []) { self.responses = responses }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        requests.append(request)
        guard !responses.isEmpty else { throw URLError(.networkConnectionLost) }
        return responses.removeFirst()
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
    func lastQuery() -> [String: String] {
        guard let url = requests.last?.url, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return [:] }
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }
}
private func ok(_ body: String, status: Int = 200) -> AnnexHTTPResponse { AnnexHTTPResponse(status: status, data: Data(body.utf8)) }
private func queueTransport(_ io: QueueIO, clock: AnnexClock = .live) async throws -> AnnexTransport {
    let host = try failureHost()
    let credentials = MemoryAnnexCredentialStore()
    await credentials.save(try AnnexCredential(bearerToken: "fake-only"), for: host.hostID)
    return AnnexTransport(host: host, credentials: credentials, io: io, telemetry: AnnexTelemetry(), clock: clock)
}

// MARK: Subscribers

@Test func seventeenthEventSubscriberIsRefusedWithOverflow() async throws {
    let transport = try await queueTransport(QueueIO())
    var streams: [AsyncThrowingStream<AnnexTransportEvent, Error>] = []
    for _ in 0..<16 { streams.append(await transport.events()) }
    var refused = await transport.events().makeAsyncIterator()
    await #expect(throws: AnnexTransportError.queueOverflow) { _ = try await refused.next() }
    // Existing subscribers are unaffected and still receive the initial state.
    var first = streams[0].makeAsyncIterator()
    #expect(try await first.next() == .connection(.disconnected))
}

@Test func terminalSubscriberThatFallsBehindIsFinishedNotGapped() async throws {
    let transport = try await queueTransport(QueueIO())
    let terminal = await transport.terminalEvents() // one slot used by the initial state
    // Every disconnect emits a connection change; nobody reads, so the 4096-deep buffer overflows.
    for _ in 0..<4100 { await transport.disconnect() }
    var count = 0
    for await _ in terminal { count += 1 }
    #expect(count == 4096)
    // A fresh subscriber still works after the slow one was dropped.
    var fresh = await transport.terminalEvents().makeAsyncIterator()
    #expect(await fresh.next() == .connection(.disconnected))
}

// MARK: Read routes

@Test func chatContentNeedsExactlyOneOfReferenceOrFile() async throws {
    let io = QueueIO([ok("{}"), ok("{}")])
    let transport = try await queueTransport(io)
    await #expect(throws: AnnexTransportError.invalidEndpoint) {
        try await transport.read(.chatContent(agentID: "a", mediaRef: "m", filePath: "f"))
    }
    await #expect(throws: AnnexTransportError.invalidEndpoint) {
        try await transport.read(.chatContent(agentID: "a", mediaRef: nil, filePath: nil))
    }
    #expect(await io.requests.isEmpty)
    _ = try await transport.read(.chatContent(agentID: "a", mediaRef: "ref&1", filePath: nil))
    #expect(await io.lastQuery() == ["mediaRef": "ref&1"])
    #expect(await io.requests.last?.url?.path == "/api/v1/mobile/agents/a/content")
    _ = try await transport.read(.chatContent(agentID: "a", mediaRef: nil, filePath: "docs/a.png"))
    #expect(await io.lastQuery() == ["path": "docs/a.png"])
}

@Test func transcriptPaginationIsClampedToDesktopBounds() async throws {
    let io = QueueIO([ok("{}"), ok("{}")])
    let transport = try await queueTransport(io)
    _ = try await transport.read(.transcript(agentID: "a", sessionID: "s", offset: -10, limit: 10_000))
    #expect(await io.lastQuery() == ["offset": "0", "limit": "500"])
    #expect(await io.requests.last?.url?.path == "/api/v1/agents/a/sessions/s/transcript")
    _ = try await transport.read(.transcript(agentID: "a", sessionID: "s", offset: 40, limit: 0))
    #expect(await io.lastQuery() == ["offset": "40", "limit": "1"])
}

@Test func chatContentPreservesDesktopHomePathThroughSingleQueryEncoding() async throws {
    let io = QueueIO([ok("{}"), ok("{}")])
    let transport = try await queueTransport(io)
    for path in ["~/scratch/a #é%20.txt", "~\\scratch\\a.txt"] {
        _ = try await transport.read(.chatContent(agentID: "scratch-agent", mediaRef: nil, filePath: path))
        #expect(await io.lastQuery() == ["path": path])
        #expect(await io.requests.last?.url?.path == "/api/v1/mobile/agents/scratch-agent/content")
        #expect(await io.requests.last?.url?.fragment == nil)
    }
}

@Test func capabilityDowngradesAreRefusedAndNeverEnableCommands() async throws {
    let downgrades = [
        failureCapabilities.replacingOccurrences(of: #""version":1"#, with: #""version":2"#),
        failureCapabilities.replacingOccurrences(of: #""epoch":"epoch1""#, with: #""epoch":"""#),
        failureCapabilities.replacingOccurrences(of: "mtls-pinned-client", with: "bearer"),
    ]
    for body in downgrades {
        let io = QueueIO([ok(body)])
        let transport = try await queueTransport(io)
        await #expect(throws: AnnexTransportError.unsupportedCapability("mobile-control-v1")) { try await transport.read(.capabilities) }
        await #expect(throws: AnnexTransportError.unsupportedCapability("chat.interrupt")) {
            try await transport.execute(AnnexCommand(epoch: "epoch1", kind: .interrupt(agentID: "a", sessionID: "s")))
        }
        #expect(await io.requests.count == 1)
    }
}

/// A refused re-read withdraws authority the earlier document granted: no command may carry the old epoch.
@Test func aRefusedCapabilityReReadWithdrawsTheEarlierAuthority() async throws {
    let refusals: [(AnnexHTTPResponse, AnnexTransportError)] = [
        (ok(failureCapabilities.replacingOccurrences(of: "mtls-pinned-client", with: "bearer")), .unsupportedCapability("mobile-control-v1")),
        (ok(failureCapabilities.replacingOccurrences(of: #""version":1"#, with: #""version":2"#)), .unsupportedCapability("mobile-control-v1")),
        (ok("<html>"), .malformedResponse),
        (ok("{}", status: 404), .desktopTooOld),
        (ok("{}", status: 500), .rejected(status: 500, code: nil)),
    ]
    for (refusal, expected) in refusals {
        let io = QueueIO([ok(failureCapabilities), refusal])
        let transport = try await queueTransport(io)
        _ = try await transport.read(.capabilities)
        await #expect(throws: expected) { try await transport.read(.capabilities) }
        await #expect(throws: AnnexTransportError.unsupportedCapability("chat.interrupt")) {
            try await transport.execute(AnnexCommand(epoch: "epoch1", kind: .interrupt(agentID: "a", sessionID: "s")))
        }
        #expect(await io.requests.count == 2, "The refused command never reaches the desktop")
    }
    // A document missing required fields fails decoding, and withdraws authority the same way.
    let io = QueueIO([ok(failureCapabilities), ok(#"{"version":1}"#)])
    let transport = try await queueTransport(io)
    _ = try await transport.read(.capabilities)
    await #expect(throws: DecodingError.self) { try await transport.read(.capabilities) }
    await #expect(throws: AnnexTransportError.unsupportedCapability("chat.interrupt")) {
        try await transport.execute(AnnexCommand(epoch: "epoch1", kind: .interrupt(agentID: "a", sessionID: "s")))
    }
}

/// A network failure before any reply proves nothing about the desktop, so the confirmed authority stays.
@Test func aCapabilityReadLostInTransitKeepsTheConfirmedAuthority() async throws {
    let io = QueueIO([ok(failureCapabilities)])
    let transport = try await queueTransport(io)
    _ = try await transport.read(.capabilities)
    await #expect(throws: URLError.self) { try await transport.read(.capabilities) }
    await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: "c")) {
        try await transport.execute(AnnexCommand(commandID: "c", epoch: "epoch1", kind: .interrupt(agentID: "a", sessionID: "s")))
    }
}

@Test func nonJSONReadBodyIsMalformed() async throws {
    let transport = try await queueTransport(QueueIO([ok("<html>")]))
    await #expect(throws: AnnexTransportError.malformedResponse) { try await transport.read(.status) }
}

// MARK: Commands

@Test func receiptsThatDoNotProveTheOutcomeAreUnknownAndNeverResent() async throws {
    let receipts: [AnnexHTTPResponse] = [
        ok("not json"),
        ok(#"{"version":2,"commandId":"c","epoch":"epoch1","status":"completed"}"#),
        ok(#"{"version":1,"commandId":"other","epoch":"epoch1","status":"completed"}"#),
        ok(#"{"version":1,"commandId":"c","epoch":"epoch2","status":"completed"}"#),
        ok(#"{"version":1,"commandId":"c","epoch":"epoch1","status":"completed"}"#, status: 500),
        ok(#"{"version":1,"commandId":"c","epoch":"epoch1","status":"failed"}"#, status: 200),
        ok(#"{"version":1,"commandId":"c","epoch":"epoch1","status":"rejected"}"#, status: 500),
    ]
    for receipt in receipts {
        let io = QueueIO([ok(failureCapabilities), receipt])
        let transport = try await queueTransport(io)
        _ = try await transport.read(.capabilities)
        let command = AnnexCommand(commandID: "c", epoch: "epoch1", kind: .send(agentID: "a", sessionID: "s", text: "hi"))
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: "c")) { try await transport.execute(command) }
        // An idempotent retry of the same command must not hit the network again.
        await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: "c")) { try await transport.execute(command) }
        #expect(await io.requests.count == 2)
    }
}

@Test func failedReceiptOn5xxIsDefinitive() async throws {
    let io = QueueIO([ok(failureCapabilities), ok(#"{"version":1,"commandId":"c","epoch":"epoch1","status":"failed","error":{"code":"internal","message":"x"}}"#, status: 503)])
    let transport = try await queueTransport(io)
    _ = try await transport.read(.capabilities)
    let receipt = try await transport.execute(AnnexCommand(commandID: "c", epoch: "epoch1", kind: .interrupt(agentID: "a", sessionID: "s")))
    #expect(receipt.status == .failed)
    #expect(!receipt.isDispatchAcknowledged)
}

@Test func commandsWithoutCredentialFailBeforeDispatch() async throws {
    let io = QueueIO([ok(failureCapabilities)])
    let host = try failureHost()
    let credentials = MemoryAnnexCredentialStore()
    await credentials.save(try AnnexCredential(bearerToken: "fake-only"), for: host.hostID)
    let transport = AnnexTransport(host: host, credentials: credentials, io: io, telemetry: AnnexTelemetry())
    _ = try await transport.read(.capabilities)
    await credentials.remove(for: host.hostID)
    await #expect(throws: AnnexTransportError.credentialMissing) {
        try await transport.execute(AnnexCommand(epoch: "epoch1", kind: .interrupt(agentID: "a", sessionID: "s")))
    }
    await #expect(throws: AnnexTransportError.credentialMissing) { try await transport.connect() }
    #expect(await io.requests.count == 1)
}

// MARK: Live session fakes

/// Synchronous observations for readiness checks; actor-owned values remain the assertions' source of truth.
private final class SocketObservation: @unchecked Sendable {
    struct Snapshot: Sendable { var receiveCalls = 0; var pings = 0; var closed = false }
    private let lock = NSLock()
    private var value = Snapshot()
    var snapshot: Snapshot { lock.withLock { value } }
    func update(receiveCalls: Int, pings: Int, closed: Bool) {
        lock.withLock { value = Snapshot(receiveCalls: receiveCalls, pings: pings, closed: closed) }
    }
}

private actor FailureSocket: AnnexWebSocket {
    enum Ack: Sendable { case none, badThenGood }
    private let changes: StateChanges
    private let observation: SocketObservation
    private var messages: [Data]
    private var pending: CheckedContinuation<Data, Error>?
    private(set) var closed = false
    private let sendFailure: Error?
    private let receiveFailure: Error?
    private let ack: Ack
    private(set) var sent: [AnnexJSON] = []
    init(messages: [Data], sendFailure: Error?, ack: Ack, receiveFailure: Error? = nil, changes: StateChanges, observation: SocketObservation) {
        self.changes = changes
        self.observation = observation
        self.messages = messages
        self.sendFailure = sendFailure; self.ack = ack
        self.receiveFailure = receiveFailure
    }
    private(set) var receiveCalls = 0
    func receive() async throws -> Data {
        receiveCalls += 1
        notify()
        if closed { throw AnnexTransportError.disconnected }
        if !messages.isEmpty { return messages.removeFirst() }
        if let receiveFailure { throw receiveFailure }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    func push(_ json: String) {
        let data = Data(json.utf8)
        if let pending { self.pending = nil; pending.resume(returning: data) } else { messages.append(data) }
    }
    func send(_ data: Data) throws {
        if let sendFailure { throw sendFailure }
        let message = try JSONDecoder().decode(AnnexJSON.self, from: data)
        sent.append(message)
        notify()
        guard message["type"]?.string == "telemetry:hello", let hello = message["payload"], ack == .badThenGood else { return }
        func ackFrame(_ payload: AnnexJSON) throws -> Data {
            try JSONEncoder().encode(AnnexJSON.object(["type": .string("telemetry:hello:ack"), "payload": payload]))
        }
        let good: AnnexJSON = .object([
            "version": .integer(1), "serviceName": .string("clubhouse"), "serviceInstanceId": .string("33333333-3333-4333-8333-333333333333"),
            "peerServiceInstanceId": hello["serviceInstanceId"]!, "connectionAttemptId": hello["connectionAttemptId"]!,
            "connectionId": .string("44444444-4444-4444-8444-444444444444"), "traceContext": .string("w3c-v00")])
        var wrongAttempt = good
        if case .object(var fields) = good { fields["connectionAttemptId"] = .string("55555555-5555-4555-8555-555555555555"); wrongAttempt = .object(fields) }
        // A payload-less ack, then one for another attempt, then the real one; acks precede the snapshot.
        let frames = [try JSONEncoder().encode(AnnexJSON.object(["type": .string("telemetry:hello:ack")])), try ackFrame(wrongAttempt), try ackFrame(good)]
        messages.insert(contentsOf: frames, at: 0)
    }
    private(set) var pings = 0
    func ping() throws { if closed { throw AnnexTransportError.disconnected }; pings += 1; notify() }
    func close() {
        closed = true
        notify()
        pending?.resume(throwing: AnnexTransportError.disconnected); pending = nil
    }
    private func notify() {
        observation.update(receiveCalls: receiveCalls, pings: pings, closed: closed)
        changes.signal()
    }

}

private func wireFrames(_ messages: String...) -> [Data] { messages.map { Data($0.utf8) } }

private actor FailureSessionIO: AnnexIO {
    let identity = AnnexPairingIdentity()
    /// Signalled after every change to this IO's or its sockets' observable state.
    nonisolated let changes = StateChanges()
    nonisolated let firstSocketObservation = SocketObservation()
    /// Nil answers 404, as the oldest desktops do.
    private var capabilities: String?
    private var openFailures: [Error]
    private let firstSendFailure: Error?
    private let ack: FailureSocket.Ack
    /// One queue per successful open. An explicit empty queue keeps its socket waiting.
    /// An omitted queue starts with the usual snapshot.
    private let sessionInitials: [[Data]]
    private let sessionReceiveFailures: [AnnexTransportError]
    private(set) var sockets: [FailureSocket] = []
    private(set) var openAttempts = 0
    private(set) var paths: [String] = []
    func update(capabilities: String?) { self.capabilities = capabilities }
    init(capabilities: String? = failureCapabilities, openFailures: [Error] = [],
         firstSendFailure: Error? = nil, ack: FailureSocket.Ack = .none,
         sessionInitials: [[Data]] = [], sessionReceiveFailures: [AnnexTransportError] = []) {
        self.capabilities = capabilities; self.openFailures = openFailures
        self.firstSendFailure = firstSendFailure; self.ack = ack
        self.sessionInitials = sessionInitials; self.sessionReceiveFailures = sessionReceiveFailures
    }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        let path = request.url?.path ?? ""
        paths.append(path)
        if path.hasSuffix("/identity") {
            let body: AnnexJSON = try .object(["publicKey": .string(identity.publicKeyBase64), "fingerprint": .string(AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64))])
            return try AnnexHTTPResponse(status: 200, data: JSONEncoder().encode(body))
        }
        if request.httpMethod == "POST", let data = request.httpBody {
            let command = try JSONDecoder().decode(AnnexJSON.self, from: data)
            let receipt: AnnexJSON = .object(["version": .integer(1), "epoch": command["epoch"]!,
                "commandId": command["commandId"]!, "status": .string("completed")])
            return try AnnexHTTPResponse(status: 200, data: JSONEncoder().encode(receipt))
        }
        guard let capabilities else { return AnnexHTTPResponse(status: 404, data: Data()) }
        return AnnexHTTPResponse(status: 200, data: Data(capabilities.utf8))
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket {
        openAttempts += 1
        changes.signal()
        if !openFailures.isEmpty { throw openFailures.removeFirst() }
        let first = sockets.isEmpty
        let index = sockets.count
        let initial = sessionInitials.indices.contains(index) ? sessionInitials[index] : wireFrames(initialSnapshot)
        let failure = sessionReceiveFailures.indices.contains(index) ? sessionReceiveFailures[index] : nil
        let socket = FailureSocket(messages: initial, sendFailure: first ? firstSendFailure : nil,
                                   ack: ack, receiveFailure: failure, changes: changes,
                                   observation: first ? firstSocketObservation : SocketObservation())
        sockets.append(socket)
        changes.signal()
        return socket
    }
}

private func liveTransport(_ io: FailureSessionIO, telemetry: AnnexTelemetry = AnnexTelemetry(), clock: AnnexClock = .live,
                           backoff: AnnexBackoff = AnnexBackoff(initialSeconds: 0.01, maximumSeconds: 0.01)) async throws -> AnnexTransport {
    let hostID = try AnnexPairingIdentity.fingerprint(publicKeyBase64: io.identity.publicKeyBase64)
    let host = try failureHost(hostID)
    let credentials = MemoryAnnexCredentialStore()
    await credentials.save(try AnnexCredential(bearerToken: "fake-only"), for: hostID)
    return AnnexTransport(host: host, credentials: credentials, io: io, backoff: backoff, telemetry: telemetry, clock: clock)
}

/// Collects events until `stop` matches; the time limit only guards against a hang.
private func collect(_ stream: AsyncThrowingStream<AnnexTransportEvent, Error>, until stop: (AnnexTransportEvent) -> Bool) async throws -> [AnnexTransportEvent] {
    var seen: [AnnexTransportEvent] = []
    for try await event in stream {
        seen.append(event)
        if stop(event) { break }
    }
    return seen
}
private func isFailed(_ event: AnnexTransportEvent) -> Bool { if case .connection(.failed) = event { true } else { false } }
private func reconnectAttempts(_ events: [AnnexTransportEvent]) -> [Int] {
    events.compactMap { if case .connection(.reconnecting(let attempt, _)) = $0 { attempt } else { nil } }
}

@Test(.timeLimit(.minutes(1))) func malformedFrameFailsClosedWithoutReconnecting() async throws {
    let io = FailureSessionIO(sessionInitials: [wireFrames(initialSnapshot, "this is not json")])
    let transport = try await liveTransport(io)
    let stream = await transport.events()
    try await transport.connect()
    let events = try await collect(stream, until: isFailed)
    #expect(events.last == .connection(.failed(.malformedResponse)))
    #expect(events.contains(.connection(.connected)))
    #expect(await io.openAttempts == 1)
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func snapshotFromAnotherEpochFailsClosed() async throws {
    let io = FailureSessionIO(sessionInitials: [wireFrames(initialSnapshot, #"{"type":"snapshot","epoch":"other-epoch","payload":{"lastSeq":0}}"#)])
    let transport = try await liveTransport(io)
    let stream = await transport.events()
    try await transport.connect()
    let events = try await collect(stream, until: isFailed)
    #expect(events.last == .connection(.failed(.malformedResponse)))
    #expect(await io.openAttempts == 1)
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func replayGapMidStreamForcesResyncAndReconnect() async throws {
    let io = FailureSessionIO(sessionInitials: [wireFrames(initialSnapshot, #"{"type":"chat:event","seq":1}"#, #"{"type":"chat:event","seq":5}"#)])
    let transport = try await liveTransport(io)
    let stream = await transport.events()
    try await transport.connect()
    var connections = 0
    let events = try await collect(stream) { event in
        if event == .connection(.connected) { connections += 1 }
        return connections == 2
    }
    let gap = try #require(events.firstIndex(of: .resyncRequired(.sequenceGap)))
    let reconnected = try #require(events.firstIndex(of: .resyncRequired(.reconnected)))
    #expect(gap < reconnected)
    #expect(reconnectAttempts(events) == [1])
    // seq 5 was never delivered; seq 1 was.
    let delivered = events.compactMap { if case .message(let envelope) = $0 { envelope.seq } else { nil } }
    #expect(delivered == [1])
    #expect(await io.sockets.count == 2)
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func tlsClassURLErrorsStopWithTrustRequired() async throws {
    for code in [URLError.Code.serverCertificateUntrusted, .clientCertificateRejected, .secureConnectionFailed, .cancelled] {
        let io = FailureSessionIO(openFailures: [URLError(code)])
        let transport = try await liveTransport(io)
        let stream = await transport.events()
        try await transport.connect()
        let events = try await collect(stream, until: isFailed)
        #expect(events.last == .connection(.failed(.trustRequired)))
        #expect(reconnectAttempts(events).isEmpty)
        #expect(await io.openAttempts == 1)
        await transport.disconnect()
    }
}

private struct OpaqueFailure: Error {}
@Test(.timeLimit(.minutes(1))) func transientAndUnknownErrorsBackOffAndRecover() async throws {
    let io = FailureSessionIO(openFailures: [URLError(.timedOut), OpaqueFailure(), AnnexTransportError.disconnected])
    let transport = try await liveTransport(io)
    let stream = await transport.events()
    try await transport.connect()
    let events = try await collect(stream) { $0 == .connection(.connected) }
    #expect(reconnectAttempts(events) == [1, 2, 3])
    #expect(await io.openAttempts == 4)
    // The pinned identity is checked once; every attempt reads capabilities before opening the socket.
    #expect(await io.paths.filter { $0.hasSuffix("/identity") }.count == 1)
    #expect(await io.paths.filter { $0.hasSuffix("/capabilities") }.count == 4)
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func failedTelemetryHelloSendReconnectsAndRecordsFailure() async throws {
    let telemetry = AnnexTelemetry(); telemetry.setEnabled(true)
    let io = FailureSessionIO(firstSendFailure: URLError(.networkConnectionLost))
    let transport = try await liveTransport(io, telemetry: telemetry)
    let stream = await transport.events()
    try await transport.connect()
    let events = try await collect(stream) { $0 == .connection(.connected) }
    #expect(reconnectAttempts(events) == [1])
    #expect(await io.sockets.count == 2)
    #expect(telemetry.snapshot().records.contains { $0.operation == .handshake && $0.failure == .offline })
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func invalidTelemetryAcksAreIgnoredUntilAValidOneBinds() async throws {
    let telemetry = AnnexTelemetry(); telemetry.setEnabled(true)
    let io = FailureSessionIO(ack: .badThenGood)
    let transport = try await liveTransport(io, telemetry: telemetry)
    let stream = await transport.events()
    try await transport.connect()
    _ = try await collect(stream) { $0 == .connection(.connected) }
    let handshake = try #require(telemetry.snapshot().records.first { $0.operation == .handshake })
    #expect(handshake.events.filter { $0 == "rejected" }.count == 2)
    #expect(handshake.failure == .none)
    #expect(handshake.identifiers["peer.service.instance.id"] == "33333333-3333-4333-8333-333333333333")
    // Later authorized requests carry the negotiated connection identity.
    _ = try await transport.read(.status)
    #expect(telemetry.snapshot().records.contains { $0.operation == .status && $0.identifiers["annex.connection.id"] == "44444444-4444-4444-8444-444444444444" })
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func nonInputTerminalFramesAreSentWhole() async throws {
    let caps = failureCapabilities.replacingOccurrences(of: #""commands":"#, with: #""terminal":{"version":1,"projectShell":true,"agentShell":true,"agentAttach":true,"maxShellsPerConnection":8,"maxInputLength":4},"commands":"#)
    let io = FailureSessionIO(capabilities: caps)
    let transport = try await liveTransport(io)
    let stream = await transport.events()
    try await transport.connect()
    _ = try await collect(stream) { $0 == .connection(.connected) }
    try await transport.sendTerminal(.resize(id: "s1", cols: 200, rows: 50))
    let socket = try #require(await io.sockets.first)
    let resizes = await socket.sent.filter { $0["type"]?.string == "pty:resize" }
    #expect(resizes.count == 1)
    #expect(resizes.first?["payload"]?["cols"] == .integer(200))
    await transport.disconnect()
}

// MARK: Protocol defaults

private struct ReadOnlyTransport: AnnexTransporting {
    func events() async -> AsyncThrowingStream<AnnexTransportEvent, Error> { AsyncThrowingStream { $0.finish() } }
    func connect() async throws {}
    func disconnect() async {}
    func read(_ route: AnnexReadRoute) async throws -> AnnexJSON { .null }
    func execute(_ command: AnnexCommand) async throws -> AnnexCommandReceipt { throw AnnexTransportError.disconnected }
}
@Test func gatewayTransportsWithoutOptionalFeaturesReportUnsupported() async throws {
    let transport: any AnnexTransporting = ReadOnlyTransport()
    await #expect(throws: AnnexTransportError.unsupportedCapability("session-revocation")) { try await transport.revokeSessionPairing() }
    await #expect(throws: AnnexTransportError.unsupportedCapability("attachments")) {
        try await transport.upload(agentID: "a", data: Data([1]), mimeType: "image/png")
    }
    await #expect(throws: AnnexTransportError.unsupportedCapability("terminal")) { try await transport.sendTerminal(.close(sessionID: "s")) }
    var terminal = await transport.terminalEvents().makeAsyncIterator()
    #expect(await terminal.next() == nil)
}

// MARK: Timers on an injected clock

private struct ScheduledConditionTimeout: Error {}

/// Counts observable state changes in the live-session fakes, the manual clock and telemetry, and wakes waiters on each one.
private final class StateChanges: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var conditionObservers: [UUID: @Sendable () -> Void] = [:]
    var current: Int { lock.withLock { generation } }
    func signal() {
        let (ready, observers) = lock.withLock {
            generation += 1
            defer { waiters.removeAll() }
            return (Array(waiters.values), Array(conditionObservers.values))
        }
        // Capture readiness on the publisher, before suspended tasks have to be scheduled again.
        observers.forEach { $0() }
        ready.forEach { $0.resume() }
    }
    /// Returns once a change newer than `seen` has been signalled, or the waiting task is cancelled.
    func wait(past seen: Int) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let ready = lock.withLock {
                    guard generation == seen, !Task.isCancelled else { return true }
                    waiters[id] = continuation; return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            lock.withLock { waiters.removeValue(forKey: id) }?.resume()
        }
    }
    func observeCondition(_ observer: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { conditionObservers[id] = observer }
        observer()
        return id
    }
    func removeConditionObserver(_ id: UUID) { _ = lock.withLock { conditionObservers.removeValue(forKey: id) } }
    func observe(_ telemetry: AnnexTelemetry) { telemetry.observeRecords { [weak self] _ in self?.signal() } }
}

/// `AnnexManualClock`'s semantics plus a `StateChanges` signal after every sleeper registration, wake and cancel.
/// `AnnexManualClock` is the shared test-only clock; wrapping its `AnnexClock`
/// cannot observe the moment a sleep registers (the call hops executors first), so these waits use this
/// test-local equivalent: deadlines in registration order, sleepers woken in deadline order, cancellation throws.
private final class SignallingClock: @unchecked Sendable {
    private struct Sleeper { let deadline: Duration; let continuation: CheckedContinuation<Void, Error> }
    private let lock = NSLock()
    private let changes: StateChanges
    private let origin = Date()
    private let readinessOrigin = ContinuousClock.now
    private var elapsed: Duration = .zero
    private var sleepers: [UUID: Sleeper] = [:]
    private var cancelled: Set<UUID> = []
    init(signalling changes: StateChanges) { self.changes = changes }

    var clock: AnnexClock { AnnexClock(now: { [self] in now }, sleep: { [self] in try await sleep(for: $0) }) }
    var now: Date {
        lock.withLock { origin.addingTimeInterval(TimeInterval(elapsed.components.seconds) + TimeInterval(elapsed.components.attoseconds) / 1e18) }
    }
    /// Protocol time advances only when the test drives the fake clock, independently of executor load.
    var readinessNow: ContinuousClock.Instant { lock.withLock { readinessOrigin.advanced(by: elapsed) } }

    /// Sleeps not yet woken or cancelled.
    var sleeperCount: Int { lock.withLock { sleepers.count } }

    /// Returns once at least `count` sleepers are waiting, so a test advances only after the code under test has started its wait.
    func waitForSleepers(_ count: Int = 1) async {
        while !Task.isCancelled {
            let seen = changes.current
            if sleeperCount >= count { return }
            await changes.wait(past: seen)
        }
    }

    func advance(by duration: Duration) {
        let due: [Sleeper] = lock.withLock {
            elapsed += duration
            let due = sleepers.filter { $0.value.deadline <= elapsed }
            for id in due.keys { sleepers.removeValue(forKey: id) }
            return due.values.sorted { $0.deadline < $1.deadline }
        }
        changes.signal()
        for sleeper in due { sleeper.continuation.resume() }
    }

    private func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Outcome { case wait, wake, cancel }
                let outcome: Outcome = lock.withLock {
                    if cancelled.remove(id) != nil { return .cancel }
                    if duration <= .zero { return .wake }
                    sleepers[id] = Sleeper(deadline: elapsed + duration, continuation: continuation)
                    return .wait
                }
                switch outcome {
                case .wait: changes.signal()
                case .wake: continuation.resume()
                case .cancel: continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let sleeper: Sleeper? = lock.withLock {
                guard let sleeper = sleepers.removeValue(forKey: id) else { cancelled.insert(id); return nil }
                return sleeper
            }
            guard let sleeper else { return }
            changes.signal()
            sleeper.continuation.resume(throwing: CancellationError())
        }
    }
}

/// Re-check after observable changes, accepting readiness only when observed before the 10-second deadline.
/// Executor scheduling can delay timeout reporting, but must not admit a late condition.
private func settle(on changes: StateChanges, _ done: () async -> Bool, state: (() async -> String)? = nil) async throws {
    try Task.checkCancellation()
    let started = ContinuousClock.now
    let deadline = started.advanced(by: .seconds(10))
    var checks = 0
    var lastCheck = started
    let held: Bool = try await withThrowingTaskGroup(of: Void.self) { group in
        // Wakes the loop at the deadline even if nothing else changes.
        group.addTask { try await Task.sleep(until: deadline, clock: .continuous); changes.signal() }
        defer { group.cancelAll() }
        while true {
            try Task.checkCancellation()
            let seen = changes.current
            lastCheck = .now
            if lastCheck >= deadline { return false }
            checks += 1
            let ready = await done()
            try Task.checkCancellation()
            if ContinuousClock.now >= deadline { return false }
            if ready { return true }
            await changes.wait(past: seen)
        }
    }
    try Task.checkCancellation()
    if held { return }
    let observed = await state?() ?? ""
    try Task.checkCancellation()
    Issue.record("Scheduled condition did not become true within 10 seconds (\(checks) checks, \(changes.current) state changes, final check started \(started.duration(to: lastCheck)) after the wait began)\(observed.isEmpty ? "" : "; " + observed); waitElapsed=\(started.duration(to: .now))")
    throw ScheduledConditionTimeout()
}

/// Retain the first observed outcome, even when the awaiting test is not scheduled until after its deadline.
/// Evaluate the ten-second budget in the injected clock domain; capture readiness before its deadline.
private final class ObservedConditionWait: Sendable {
    let stream: AsyncStream<Bool>
    private let changes: StateChanges
    private let observer: UUID
    private let timer: Task<Void, Never>?
    private let continuation: AsyncStream<Bool>.Continuation
    init(on changes: StateChanges, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         usesWallTimer: Bool = true, _ ready: @escaping @Sendable () -> Bool) {
        self.changes = changes
        let deadline = now().advanced(by: .seconds(10))
        let channel = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        stream = channel.stream
        continuation = channel.continuation
        observer = changes.observeCondition {
            let onTime = now() < deadline
            guard !onTime || ready() else { return }
            channel.continuation.yield(onTime)
            channel.continuation.finish()
        }
        timer = usesWallTimer ? Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            channel.continuation.yield(false)
            channel.continuation.finish()
        } : nil
    }
    func stop() {
        changes.removeConditionObserver(observer)
        timer?.cancel()
        continuation.finish()
    }
}

private func settleObserved(on changes: StateChanges, clock: SignallingClock, _ ready: @escaping @Sendable () -> Bool,
                            state: (() async -> String)? = nil) async throws {
    try Task.checkCancellation()
    // These are fake-IO readiness barriers, not production deadlines. Wall-clock
    // starvation can delay the publisher itself, not just its consumer (#611).
    // Keep the ten-second guard in the same driven time domain as the protocol;
    // the enclosing one-minute test limit still catches a barrier that never fires.
    let wait = ObservedConditionWait(on: changes, now: { clock.readinessNow }, usesWallTimer: false, ready)
    defer { wait.stop() }
    var iterator = wait.stream.makeAsyncIterator()
    let passed = await iterator.next()
    try Task.checkCancellation()
    if passed == true { return }
    let observed = await state?() ?? ""
    Issue.record("Scheduled condition did not become true within 10 driven seconds (publisher-observed readiness)\(observed.isEmpty ? "" : "; " + observed)")
    throw ScheduledConditionTimeout()
}

private final class ReadinessProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var instant: ContinuousClock.Instant
    private var ready = false
    init(_ instant: ContinuousClock.Instant) { self.instant = instant }
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    var isReady: Bool { lock.withLock { ready } }
    func publish(at instant: ContinuousClock.Instant) { lock.withLock { self.instant = instant; ready = true } }
}

@Test func observedConditionRetainsOnTimeReadinessWhenItsReaderResumesAfterTheDeadline() async {
    let origin = ContinuousClock.now
    let probe = ReadinessProbe(origin), changes = StateChanges()
    let wait = ObservedConditionWait(on: changes, now: { probe.now }) { probe.isReady }
    defer { wait.stop() }
    probe.publish(at: origin.advanced(by: .seconds(9)))
    changes.signal()
    // No reader has been started. Scheduling it late cannot replace the recorded success.
    probe.publish(at: origin.advanced(by: .seconds(11)))
    changes.signal()
    var reader = wait.stream.makeAsyncIterator()
    #expect(await reader.next() == true)
}

@Test func observedConditionStillRejectsReadinessThatFirstArrivesAfterTenSeconds() async {
    let origin = ContinuousClock.now
    let probe = ReadinessProbe(origin), changes = StateChanges()
    let wait = ObservedConditionWait(on: changes, now: { probe.now }) { probe.isReady }
    defer { wait.stop() }
    probe.publish(at: origin.advanced(by: .seconds(11)))
    changes.signal()
    var reader = wait.stream.makeAsyncIterator()
    #expect(await reader.next() == false)
}

@Test func drivenReadinessDoesNotSpendItsBudgetWhileThePublisherIsUnscheduled() async {
    let changes = StateChanges()
    let clock = SignallingClock(signalling: changes)
    let probe = ReadinessProbe(.now)
    let wait = ObservedConditionWait(on: changes, now: { clock.readinessNow }, usesWallTimer: false) { probe.isReady }
    defer { wait.stop() }
    let wallWait = ObservedConditionWait(on: changes, now: { probe.now }, usesWallTimer: false) { probe.isReady }
    defer { wallWait.stop() }
    // Model eleven wall seconds before the publisher runs, with no protocol time elapsed.
    probe.publish(at: probe.now.advanced(by: .seconds(11)))
    changes.signal()
    var reader = wait.stream.makeAsyncIterator()
    #expect(await reader.next() == true)
    var wallReader = wallWait.stream.makeAsyncIterator()
    #expect(await wallReader.next() == false, "The previous wall budget rejects the same on-time protocol state")
}

@Test func drivenReadinessStillFailsWhenTheProtocolClockReachesItsDeadline() async {
    let changes = StateChanges(), probe = ReadinessProbe(.now)
    let clock = SignallingClock(signalling: changes)
    let wait = ObservedConditionWait(on: changes, now: { clock.readinessNow }, usesWallTimer: false) { probe.isReady }
    defer { wait.stop() }
    // No sleepers are registered: advance must still notify deadline observers.
    clock.advance(by: .seconds(10))
    probe.publish(at: .now)
    changes.signal()
    var reader = wait.stream.makeAsyncIterator()
    #expect(await reader.next() == false)
}

/// The live socket and clock state the snapshot-grace tests wait on.
private func graceState(_ io: FailureSessionIO, _ clock: SignallingClock) async -> String {
    guard let socket = await io.sockets.first else { return "sockets=0 openAttempts=\(await io.openAttempts) sleepers=\(clock.sleeperCount)" }
    return "sockets=\(await io.sockets.count) openAttempts=\(await io.openAttempts) receiveCalls=\(await socket.receiveCalls) closed=\(await socket.closed) sleepers=\(clock.sleeperCount)"
}

@Test func commandsOlderThanTheDesktopsRetentionAreUnknownAndNeverSent() async throws {
    let clock = AnnexManualClock()
    let oneMinute = failureCapabilities.replacingOccurrences(of: #""ttlMs":3600000"#, with: #""ttlMs":60000"#)
    let receipt = #"{"version":1,"commandId":"kept","epoch":"epoch1","status":"completed"}"#
    let io = QueueIO([ok(oneMinute), ok(receipt)])
    let transport = try await queueTransport(io, clock: clock.clock)
    _ = try await transport.read(.capabilities)
    let kept = AnnexCommand(commandID: "kept", epoch: "epoch1", kind: .interrupt(agentID: "a", sessionID: "s"))
    let stale = AnnexCommand(commandID: "stale", epoch: "epoch1", kind: .interrupt(agentID: "a", sessionID: "s"))
    #expect(try await transport.execute(kept).status == .completed)
    clock.advance(by: .seconds(30))
    // Within retention a repeat returns the recorded receipt without a request.
    #expect(try await transport.execute(kept).status == .completed)
    clock.advance(by: .seconds(31))
    // Past the desktop's one-minute horizon it may have forgotten the id: never resend.
    await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: "stale")) { try await transport.execute(stale) }
    await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: "kept")) { try await transport.execute(kept) }
    #expect(await io.requests.count == 2)
}

@Test(.timeLimit(.minutes(1))) func anUnansweredTelemetryHelloTimesOutAfterFiveSeconds() async throws {
    let clock = AnnexManualClock()
    let telemetry = AnnexTelemetry(); telemetry.setEnabled(true)
    let io = FailureSessionIO()
    io.changes.observe(telemetry)
    let transport = try await liveTransport(io, telemetry: telemetry, clock: clock.clock)
    let stream = await transport.events()
    try await transport.connect()
    _ = try await collect(stream) { $0 == .connection(.connected) }
    // The hello deadline (5 s) and the foreground ping interval (10 s) are both waiting.
    await clock.waitForSleepers(2)
    clock.advance(by: .seconds(4))
    #expect(!telemetry.snapshot().records.contains { $0.operation == .handshake }, "Still pending before the deadline")
    clock.advance(by: .seconds(1))
    try await settle(on: io.changes) { telemetry.snapshot().records.contains { $0.operation == .handshake } }
    let handshake = try #require(telemetry.snapshot().records.first { $0.operation == .handshake })
    #expect(handshake.failure == .timeout)
    #expect(handshake.events.contains("unsupported"))
    #expect(await io.sockets.count == 1, "An old desktop that ignores the hello keeps its connection")
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func theConnectionPingsEveryTenSecondsInTheForeground() async throws {
    let clock = AnnexManualClock()
    let io = FailureSessionIO()
    let transport = try await liveTransport(io, clock: clock.clock)
    let stream = await transport.events()
    try await transport.connect()
    _ = try await collect(stream) { $0 == .connection(.connected) }
    let socket = try #require(await io.sockets.first)
    await clock.waitForSleepers(1)
    clock.advance(by: .seconds(9))
    #expect(await socket.pings == 0)
    clock.advance(by: .seconds(1))
    try await settle(on: io.changes) { await socket.pings == 1 }
    await clock.waitForSleepers(1)
    clock.advance(by: .seconds(10))
    try await settle(on: io.changes) { await socket.pings == 2 }
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func reconnectWaitsOutTheBackoffOnTheClock() async throws {
    let clock = AnnexManualClock()
    let io = FailureSessionIO(openFailures: [URLError(.networkConnectionLost)])
    let host = try failureHost(try AnnexPairingIdentity.fingerprint(publicKeyBase64: io.identity.publicKeyBase64))
    let credentials = MemoryAnnexCredentialStore()
    await credentials.save(try AnnexCredential(bearerToken: "fake-only"), for: host.hostID)
    let transport = AnnexTransport(host: host, credentials: credentials, io: io, backoff: AnnexBackoff(initialSeconds: 4, maximumSeconds: 4),
                                   telemetry: AnnexTelemetry(), clock: clock.clock)
    let stream = await transport.events()
    try await transport.connect()
    let waiting = try await collect(stream) { if case .connection(.reconnecting) = $0 { true } else { false } }
    #expect(reconnectAttempts(waiting) == [1])
    await clock.waitForSleepers(1)
    // Equal jitter puts a 4 s ceiling between 2 and 4 s: just under 2 s is always too early.
    clock.advance(by: .milliseconds(1999))
    for _ in 0..<100 { await Task.yield() }
    #expect(await io.openAttempts == 1, "No second attempt until the backoff has passed")
    clock.advance(by: .seconds(2))
    _ = try await collect(stream) { $0 == .connection(.connected) }
    #expect(await io.openAttempts == 2)
    await transport.disconnect()
}

// #205: a desktop can admit a socket and send snapshot_failed instead of its initial snapshot.
private let initialSnapshot = #"{"type":"snapshot","payload":{"lastSeq":0,"projects":[],"agents":{}}}"#
private let snapshotFailure = #"{"type":"error","payload":{"message":"snapshot_failed"}}"#

@Test(.timeLimit(.minutes(1))) func snapshotFailureKeepsCommandsUsableDuringGraceThenRecoversThroughBackoff() async throws {
    let io = FailureSessionIO(sessionInitials: [wireFrames(snapshotFailure)])
    let clock = SignallingClock(signalling: io.changes)
    let transport = try await liveTransport(io, clock: clock.clock)
    let stream = await transport.events()
    defer { Task { await transport.disconnect() } }
    try await transport.connect()
    try await settleObserved(on: io.changes, clock: clock, {
        let socket = io.firstSocketObservation.snapshot
        return socket.closed || (socket.receiveCalls >= 2 && clock.sleeperCount == 2)
    }, state: { await graceState(io, clock) })
    try #require(await io.sockets.first?.closed == false, "Keep the authenticated socket open during grace")
    let before = try await collect(stream) { if case .message(let frame) = $0 { frame.type == "error" } else { false } }
    #expect(reconnectAttempts(before).isEmpty)
    clock.advance(by: .seconds(29))
    let receipt = try await transport.execute(AnnexCommand(epoch: "epoch1", kind: .interrupt(agentID: "a", sessionID: "s")))
    #expect(receipt.status == .completed, "REST commands must remain usable while the socket awaits a snapshot")
    #expect(await io.sockets.first?.closed == false)
    #expect(await io.openAttempts == 1)
    clock.advance(by: .seconds(1))
    try await settleObserved(on: io.changes, clock: clock) { io.firstSocketObservation.snapshot.closed }
    let waiting = try await collect(stream) { if case .connection(.reconnecting) = $0 { true } else { false } }
    #expect(reconnectAttempts(waiting) == [1])
    await clock.waitForSleepers(1)
    #expect(await io.openAttempts == 1, "Grace expiry uses the existing backoff, not immediate reconnects")
    clock.advance(by: .seconds(1))
    _ = try await collect(stream) { $0 == .connection(.connected) }
    #expect(await io.openAttempts == 2)
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func aSameSocketSnapshotCancelsSnapshotFailureGrace() async throws {
    let io = FailureSessionIO(sessionInitials: [wireFrames(snapshotFailure)])
    let clock = SignallingClock(signalling: io.changes)
    let transport = try await liveTransport(io, clock: clock.clock)
    let stream = await transport.events()
    defer { Task { await transport.disconnect() } }
    try await transport.connect()
    try await settleObserved(on: io.changes, clock: clock, {
        let socket = io.firstSocketObservation.snapshot
        return socket.closed || (socket.receiveCalls >= 2 && clock.sleeperCount == 2)
    }, state: { await graceState(io, clock) })
    let socket = try #require(await io.sockets.first)
    try #require(await socket.closed == false)
    clock.advance(by: .seconds(29))
    await socket.push(initialSnapshot)
    let events = try await collect(stream) { $0 == .connection(.connected) }
    #expect(reconnectAttempts(events).isEmpty)
    try await settleObserved(on: io.changes, clock: clock) { clock.sleeperCount == 1 }
    clock.advance(by: .seconds(31))
    #expect(await io.openAttempts == 1)
    #expect(await socket.closed == false)
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func silenceAloneDoesNotPutASlowInitialSnapshotOnADeadline() async throws {
    let io = FailureSessionIO(sessionInitials: [[]])
    let clock = SignallingClock(signalling: io.changes)
    let transport = try await liveTransport(io, clock: clock.clock)
    let stream = await transport.events()
    defer { Task { await transport.disconnect() } }
    try await transport.connect()
    try await settleObserved(on: io.changes, clock: clock, { clock.sleeperCount >= 1 }, state: { await graceState(io, clock) })
    #expect(clock.sleeperCount == 1, "Only the ping interval runs before any explicit snapshot failure")
    clock.advance(by: .seconds(31))
    let socket = try #require(await io.sockets.first)
    try await settleObserved(on: io.changes, clock: clock) { io.firstSocketObservation.snapshot.pings == 1 }
    #expect(await socket.closed == false)
    await socket.push(initialSnapshot)
    _ = try await collect(stream) { $0 == .connection(.connected) }
    #expect(await io.openAttempts == 1)
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func otherErrorsAndTerminalErrorsKeepTheirRoutingAroundTheFirstSnapshot() async throws {
    let other = #"{"type":"error","payload":{"message":"other_error"}}"#
    let terminal = #"{"type":"error","payload":{"op":"pty:spawn","message":"snapshot_failed"}}"#
    let io = FailureSessionIO(sessionInitials: [wireFrames(other, terminal, initialSnapshot, snapshotFailure, other, #"{"type":"fixture:end"}"#)])
    let clock = SignallingClock(signalling: io.changes)
    let transport = try await liveTransport(io, clock: clock.clock)
    let stream = await transport.events()
    var terminalStream = await transport.terminalEvents().makeAsyncIterator()
    try await transport.connect()
    let events = try await collect(stream) { if case .message(let frame) = $0 { frame.type == "fixture:end" } else { false } }
    let errors = events.compactMap { event -> AnnexEnvelope? in
        guard case .message(let frame) = event, frame.type == "error" else { return nil }; return frame
    }
    #expect(errors.count == 3, "Unrelated errors and snapshot_failed after a snapshot remain ordinary messages")
    var terminalFrame: AnnexEnvelope?
    while let event = await terminalStream.next() {
        if case .frame(let frame) = event { terminalFrame = frame; break }
    }
    #expect(terminalFrame?.payload?["op"]?.string == "pty:spawn")
    #expect(reconnectAttempts(events).isEmpty)
    try await settle(on: io.changes) { clock.sleeperCount >= 1 }
    #expect(clock.sleeperCount == 1, "These errors never start snapshot-failure grace")
    clock.advance(by: .seconds(31))
    #expect(await io.openAttempts == 1)
    #expect(await io.sockets.first?.closed == false)
    await transport.disconnect()
}

// Oversized desktop snapshots are recoverable, but must not cause fast downloads or rediscovery.
@Test(.timeLimit(.minutes(1))) func oversizedResponsesWaitAtLeastTheBackoffCeilingThenRecover() async throws {
    let clock = AnnexManualClock()
    let telemetry = AnnexTelemetry(); telemetry.setEnabled(true)
    let io = FailureSessionIO(sessionInitials: [[], []], sessionReceiveFailures: [.responseTooLarge, .responseTooLarge])
    let transport = try await liveTransport(io, telemetry: telemetry, clock: clock.clock, backoff: AnnexBackoff())
    let stream = await transport.events()
    try await transport.connect()
    for expected in 1...2 {
        let events = try await collect(stream) { if case .connection(.retrying) = $0 { true } else { isFailed($0) } }
        let last = try #require(events.last)
        guard case .connection(.retrying(let attempt, let delay, let error)) = last else {
            Issue.record("Oversized responses must schedule recovery, not fail permanently"); await transport.disconnect(); return
        }
        #expect(attempt == expected)
        #expect(error == .responseTooLarge)
        #expect((30...45).contains(delay))
        await clock.waitForSleepers(1)
        clock.advance(by: .seconds(delay - 0.001))
        for _ in 0..<100 { await Task.yield() }
        #expect(await io.openAttempts == expected)
        clock.advance(by: .milliseconds(2))
    }
    _ = try await collect(stream) { $0 == .connection(.connected) }
    #expect(await io.openAttempts == 3)
    #expect(telemetry.snapshot().records.filter { $0.operation == .backoff }.allSatisfy { $0.failure == .tooLarge })
    await transport.disconnect()
}

/// The oldest desktops have no capabilities route, and those up to 0.43.0-beta.8 send no `client`.
@Test(.timeLimit(.minutes(1)), arguments: [nil, failureCapabilities.replacingOccurrences(of: #","client":{"version":"0.43.0"}"#, with: ""),
                                           failureCapabilities.replacingOccurrences(of: "0.43.0", with: "0.42.9")])
func aDesktopBefore043IsNeverOpenedAndConnectsByItselfOnceUpdated(capabilities: String?) async throws {
    let clock = AnnexManualClock()
    let io = FailureSessionIO(capabilities: capabilities)
    let transport = try await liveTransport(io, clock: clock.clock, backoff: AnnexBackoff())
    let stream = await transport.events()
    try await transport.connect()
    let events = try await collect(stream) { if case .connection(.retrying) = $0 { true } else { isFailed($0) || $0 == .connection(.connected) } }
    guard case .connection(.retrying(1, let delay, .desktopTooOld))? = events.last else {
        Issue.record("Expected a slow retry, got \(String(describing: events.last))"); await transport.disconnect(); return
    }
    #expect((30...45).contains(delay))
    #expect(await io.openAttempts == 0, "No socket opens to a desktop that is too old")
    await #expect(throws: AnnexTransportError.self) { try await transport.execute(AnnexCommand(epoch: "epoch1", kind: .send(agentID: "a", sessionID: "s", text: "hi"))) }
    await io.update(capabilities: failureCapabilities)
    await clock.waitForSleepers(1)
    clock.advance(by: .seconds(delay))
    _ = try await collect(stream) { $0 == .connection(.connected) }
    #expect(await io.openAttempts == 1)
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func explicitReconnectCancelsAnOversizeWaitAndTriesImmediatelyOnce() async throws {
    let oversized = metadataSnapshot(bytes: 16 * 1024 * 1024 + 1)
    let io = FailureSessionIO(sessionInitials: [[oversized], [oversized]])
    let clock = SignallingClock(signalling: io.changes)
    let transport = try await liveTransport(io, clock: clock.clock, backoff: AnnexBackoff())
    let stream = await transport.events()
    try await transport.connect()
    _ = try await collect(stream) { if case .connection(.retrying) = $0 { true } else { false } }
    await clock.waitForSleepers(1)
    await transport.disconnect()
    try await transport.connect()
    let events = try await collect(stream) { if case .connection(.retrying) = $0 { true } else { false } }
    #expect(await io.openAttempts == 2, "An explicit reconnect bypasses the old wait without advancing the clock")
    #expect(events.contains { if case .connection(.retrying(attempt: 1, delaySeconds: let delay, error: .responseTooLarge)) = $0 { delay >= 30 } else { false } })
    await clock.waitForSleepers(1)
    #expect(await io.openAttempts == 2, "The new run also waits after its immediate attempt fails")
    await transport.disconnect()
    try await settle(on: io.changes) { clock.sleeperCount == 0 }
    clock.advance(by: .seconds(100))
    #expect(await io.openAttempts == 2)
}

/// Fill each gap between JSON fragments with `bytes` copies of ASCII `x`.
/// Bulk filling avoids tying up a cooperative worker with millions of individual appends.
private func paddedFrame(_ fragments: [String], bytes: Int) -> Data {
    let size = fragments.reduce((fragments.count - 1) * bytes) { $0 + $1.utf8.count }
    var data = Data(repeating: UInt8(ascii: "x"), count: size)
    var start = 0
    for fragment in fragments {
        let end = start + fragment.utf8.count
        data.replaceSubrange(start..<end, with: fragment.utf8)
        start = end + bytes
    }
    return data
}

private func metadataSnapshot(bytes: Int) -> Data {
    let prefix = #"{"type":"snapshot","payload":{"lastSeq":0,"padding":""#
    let suffix = #""}}"#
    return paddedFrame([prefix, suffix], bytes: bytes - prefix.utf8.count - suffix.utf8.count)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
func transportEnforcesItsByteLimitBeforeDecodingAndAcceptsTheBoundary(refresh: Bool, oversized: Bool) async throws {
    let limit = 16 * 1024 * 1024
    let frame = metadataSnapshot(bytes: limit + (oversized ? 1 : 0))
    #expect(frame.count == limit + (oversized ? 1 : 0))
    let io = FailureSessionIO(sessionInitials: [(refresh ? wireFrames(initialSnapshot) : []) + [frame]])
    let clock = AnnexManualClock()
    let telemetry = AnnexTelemetry(); telemetry.setEnabled(true)
    let transport = try await liveTransport(io, telemetry: telemetry, clock: clock.clock, backoff: AnnexBackoff())
    let stream = await transport.events()
    try await transport.connect()
    let events = try await collect(stream) {
        if case .connection(.retrying) = $0 { return true }
        if case .message(let envelope) = $0 { return envelope.payload?["padding"] != nil }
        return isFailed($0)
    }
    let connections = events.filter { $0 == .connection(.connected) }.count
    #expect(connections == (refresh ? 1 : 0) + (oversized ? 0 : 1))
    let records = telemetry.snapshot().records
    if oversized {
        #expect(events.contains { if case .connection(.retrying(_, let delay, .responseTooLarge)) = $0 { delay >= 30 } else { false } })
        let failure = try #require(records.first { $0.measurements["transportFrameLimitBytes"] != nil })
        #expect(failure.failure == .tooLarge)
        #expect(failure.measurements == ["transportFrameLimitBytes": Double(limit), "responseBytes": Double(limit + 1)])
    } else {
        #expect(!events.contains { if case .connection(.retrying) = $0 { true } else { false } })
        #expect(records.contains { $0.measurements == ["snapshotBytes": Double(limit)] && $0.events == ["snapshot"] })
    }
    #expect(await io.openAttempts == 1)
    // Neither metadata strings nor icon/base64 content can appear in these records.
    let exported = String(decoding: try JSONEncoder().encode(telemetry.snapshot()), as: UTF8.self)
    #expect(!exported.contains("padding"))
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func shortLivedSocketsIncreaseBackoffInsteadOfResettingIt() async throws {
    let clock = AnnexManualClock()
    let io = FailureSessionIO(sessionInitials: Array(repeating: [], count: 7))
    let transport = try await liveTransport(io, clock: clock.clock, backoff: AnnexBackoff())
    let stream = await transport.events()
    try await transport.connect()
    var measured: [Double] = []
    for expected in 1...7 {
        await clock.waitForSleepers(1) // this connection's ping interval, after open
        #expect(await io.sockets.count == expected)
        let socket = try #require(await io.sockets.last)
        clock.advance(by: .milliseconds(170))
        await socket.close()
        let events = try await collect(stream) { if case .connection(.reconnecting) = $0 { true } else { false } }
        guard case .connection(.reconnecting(let attempt, let delay)) = events.last else { Issue.record("Missing retry"); break }
        #expect(attempt == expected)
        let ceiling = min(30.0, 0.5 * pow(2, Double(expected - 1)))
        #expect((ceiling / 2...ceiling).contains(delay))
        measured.append(delay + 0.17)
        await clock.waitForSleepers(1)
        if expected < 7 { clock.advance(by: .seconds(delay)) }
    }
    print("170ms socket lifetimes; accept-to-accept intervals (seconds, injected clock): \(measured)")
    #expect(await io.openAttempts == 7)
    await transport.disconnect()
}

@Test func oversizedResponseBackoffStartsAtTheCeilingAndKeepsJitterBounded() {
    let backoff = AnnexBackoff()
    #expect(backoff.delayUntilDesktopChanges(randomUnit: 0) == 30)
    #expect(backoff.delayUntilDesktopChanges(randomUnit: 1) == 45)
    #expect(backoff.delayUntilDesktopChanges(randomUnit: -1) == 30)
    #expect(backoff.delayUntilDesktopChanges(randomUnit: 2) == 45)
    #expect(backoff.delayUntilDesktopChanges(randomUnit: .nan) == 37.5)
}

// A 30-second snapshot_failed grace is startup, not a healthy connection.
@Test(.timeLimit(.minutes(1))) func persistentSnapshotFailureGraceKeepsIncreasingTheAttemptCounter() async throws {
    let clock = AnnexManualClock()
    let io = FailureSessionIO(sessionInitials: Array(repeating: wireFrames(snapshotFailure), count: 2))
    let transport = try await liveTransport(io, clock: clock.clock, backoff: AnnexBackoff())
    let stream = await transport.events()
    try await transport.connect()
    for expected in 1...2 {
        await clock.waitForSleepers(2) // ping and explicit snapshot-failure deadline
        clock.advance(by: .seconds(31))
        let frames = try await collect(stream) { if case .connection(.reconnecting) = $0 { true } else { false } }
        guard case .connection(.reconnecting(let attempt, let delay)) = frames.last else { Issue.record("Missing retry"); break }
        #expect(attempt == expected)
        let ceiling = 0.5 * pow(2, Double(expected - 1))
        #expect((ceiling / 2...ceiling).contains(delay))
        await clock.waitForSleepers()
        if expected < 2 { clock.advance(by: .seconds(delay)) }
    }
    await transport.disconnect()
}

private func toolFrame(replayed: Bool, duplicateRawOutput: Bool, bytes: Int) -> Data {
    var fields = [#"{"type":"chat:event","seq":1,"replayed":\#(replayed),"payload":{"agentId":"a","event":{"seq":1,"type":"tool_call_update","data":{"toolCallId":"t","output":""#]
    if duplicateRawOutput { fields.append(#"","rawOutput":""#) }
    fields.append(#""}}}}"#)
    return paddedFrame(fields, bytes: bytes)
}

private func attachFrame(bytes: Int) -> Data {
    paddedFrame([#"{"type":"pty:attach:ack","payload":{"agentId":"a","buffer":""#,
                 #"","cols":120,"rows":40}}"#], bytes: bytes)
}

@Test func budgetFixturesKeepTheWireBytesOnBothSidesOfEachField() {
    let duplicate = toolFrame(replayed: true, duplicateRawOutput: true, bytes: 3)
    let single = toolFrame(replayed: false, duplicateRawOutput: false, bytes: 2)
    #expect(duplicate == Data(#"{"type":"chat:event","seq":1,"replayed":true,"payload":{"agentId":"a","event":{"seq":1,"type":"tool_call_update","data":{"toolCallId":"t","output":"xxx","rawOutput":"xxx"}}}}"#.utf8))
    #expect(single == Data(#"{"type":"chat:event","seq":1,"replayed":false,"payload":{"agentId":"a","event":{"seq":1,"type":"tool_call_update","data":{"toolCallId":"t","output":"xx"}}}}"#.utf8))
    #expect(attachFrame(bytes: 2) == Data(#"{"type":"pty:attach:ack","payload":{"agentId":"a","buffer":"xx","cols":120,"rows":40}}"#.utf8))
    let empty = Data(#"{"type":"snapshot","payload":{"lastSeq":0,"padding":""}}"#.utf8)
    #expect(metadataSnapshot(bytes: empty.count) == empty)
}

@Suite(.serialized) struct OutboundFrameBudgetReviewTests {
    @Test(.timeLimit(.minutes(2)), arguments: [false, true], [false, true])
    func anOversizedToolFrameRetriesSlowlyAndNeedsAFreshCheckpoint(replayed: Bool, duplicateRawOutput: Bool) async throws {
        let frame = toolFrame(replayed: replayed, duplicateRawOutput: duplicateRawOutput, bytes: 20 * 1024 * 1024)
        let clock = AnnexManualClock()
        let stale = [Data(initialSnapshot.utf8), frame]
        let fresh = wireFrames(#"{"type":"snapshot","payload":{"lastSeq":1,"projects":[],"agents":{}}}"#)
        let io = FailureSessionIO(sessionInitials: Array(repeating: stale, count: 3) + [fresh])
        let transport = try await liveTransport(io, clock: clock.clock, backoff: AnnexBackoff())
        let events = await transport.events()
        try await transport.connect()
        var delays: [Double] = []
        for _ in 0..<3 {
            let frames = try await collect(events) { if case .connection(.retrying) = $0 { true } else { false } }
            #expect(!frames.contains { if case .message(let e) = $0 { e.seq == 1 } else { false } })
            guard case .connection(.retrying(_, let delay, .responseTooLarge)) = frames.last else { Issue.record("Expected recoverable oversize"); return }
            #expect((30...45).contains(delay)); delays.append(delay)
            let socket = try #require(await io.sockets.last)
            #expect(await socket.sent.contains { $0["type"]?.string == "mobile:replay" && $0["since"]?.integer == 0 })
            await clock.waitForSleepers(1); clock.advance(by: .seconds(delay))
        }
        let recovered = try await collect(events) { if case .message(let e) = $0 { e.type == "snapshot" } else { false } }
        #expect(recovered.contains(.resyncRequired(.reconnected)))
        let socket = try #require(await io.sockets.last)
        try await settle(on: io.changes) { await socket.sent.contains { $0["type"]?.string == "mobile:replay" && $0["since"]?.integer == 1 } }
        #expect(await io.openAttempts == 4)
        print("Tool frame replayed=\(replayed) duplicateRawOutput=\(duplicateRawOutput), bytes=\(frame.count): stale checkpoint0 repeats slow retry \(delays); fresh checkpoint1 advances/replays since1 and escapes")
        await transport.disconnect()
    }

    @Test(.timeLimit(.minutes(2)), arguments: [1_247_805, 26 * 1024 * 1024, 66 * 1024 * 1024])
    func attachAcknowledgmentUsesTheSameFrameBudget(bytes: Int) async throws {
        let ack = attachFrame(bytes: bytes)
        let io = FailureSessionIO(sessionInitials: [[Data(initialSnapshot.utf8), ack]])
        let clock = AnnexManualClock()
        let transport = try await liveTransport(io, clock: clock.clock, backoff: AnnexBackoff())
        let events = await transport.events(), terminals = await transport.terminalEvents()
        try await transport.connect()
        if bytes < 16 * 1024 * 1024 {
            for await frame in terminals {
                if case .frame(let e) = frame {
                    #expect(e.type == "pty:attach:ack")
                    #expect(e.payload?["buffer"]?.string?.utf8.count == bytes); break
                }
            }
        } else {
            let frames = try await collect(events) { if case .connection(.retrying) = $0 { true } else { false } }
            #expect(frames.contains { if case .connection(.retrying(_, let delay, .responseTooLarge)) = $0 { delay >= 30 } else { false } })
        }
        print("PTY attach buffer=\(bytes) frame=\(ack.count): \(bytes < 16 * 1024 * 1024 ? "delivered" : "socket closes, slow retry")")
        await transport.disconnect()
    }

    @Test(.timeLimit(.minutes(1))) func HTTPCommandCompletesWhileInitialSnapshotAndWebSocketRepliesAreHeld() async throws {
        let io = FailureSessionIO(sessionInitials: [[]])
        let transport = try await liveTransport(io)
        try await transport.connect()
        try await settle(on: io.changes) { await io.openAttempts == 1 }
        let started = ContinuousClock.now
        let receipt = try await transport.execute(.init(epoch: "epoch1", kind: .interrupt(agentID: "a", sessionID: "s")))
        #expect(receipt.status == .completed)
        print("HTTP mutation completed with no first snapshot/WS reply in \(ContinuousClock.now - started)")
        await transport.disconnect()
    }
}

@Test(.timeLimit(.minutes(1))) func unsequencedRepliesBeforeFirstSnapshotPreserveCursorAndHTTPCommandCorrelation() async throws {
    let reply = AnnexEnvelope(type: "mobile:command:result", payload: .object(["commandId": .string("c"), "status": .string("failed")]))
    let ack = AnnexEnvelope(type: "pty:attach:ack", payload: .object(["agentId": .string("a"), "buffer": .string("early")]))
    var cursor = AnnexReplayCursor()
    #expect(cursor.accept(reply) == .deliver)
    #expect(cursor.accept(ack) == .deliver)
    #expect(cursor.lastSequence == nil)
    #expect(cursor.accept(AnnexEnvelope(type: "snapshot", lastSeq: 0)) == .deliver)
    #expect(cursor.lastSequence == 0)
    let encoder = JSONEncoder()
    let messages = try [encoder.encode(reply), encoder.encode(ack), Data(#"{"type":"fixture:before-snapshot"}"#.utf8)]
    let io = FailureSessionIO(sessionInitials: [messages])
    let transport = try await liveTransport(io)
    let stream = await transport.events(), terminals = await transport.terminalEvents()
    try await transport.connect()
    let before = try await collect(stream) { if case .message(let e) = $0 { e.type == "fixture:before-snapshot" } else { false } }
    #expect(before.contains(.message(reply)))
    #expect(!before.contains { if case .resyncRequired = $0 { true } else { false } })
    for await frame in terminals { if case .frame(let e) = frame { #expect(e == ack); break } }
    let receipt = try await transport.execute(.init(commandID: "c", epoch: "epoch1", kind: .interrupt(agentID: "a", sessionID: "s")))
    #expect(receipt.status == .completed, "WS message claiming failure cannot resolve/override an HTTP command receipt")
    await io.sockets.first?.push(initialSnapshot)
    let after = try await collect(stream) { $0 == .connection(.connected) }
    #expect(!after.contains { if case .resyncRequired = $0 { true } else { false } })
    await transport.disconnect()
}

@Test(.timeLimit(.minutes(1))) func watchdogFailureAtFifteenSecondsStartsThirtySecondGraceAndKeepsRepliesFlowing() async throws {
    let clock = AnnexManualClock()
    let io = FailureSessionIO(sessionInitials: [[]])
    let transport = try await liveTransport(io, clock: clock.clock, backoff: AnnexBackoff())
    let events = await transport.events()
    try await transport.connect()
    await clock.waitForSleepers(1)
    clock.advance(by: .seconds(15))
    let socket = try #require(await io.sockets.first)
    await socket.push(snapshotFailure)
    _ = try await collect(events) { if case .message(let e) = $0 { e.type == "error" } else { false } }
    await clock.waitForSleepers(2)
    clock.advance(by: .seconds(29))
    await socket.push(#"{"type":"fixture:reply","payload":{"ok":true}}"#)
    _ = try await collect(events) { if case .message(let e) = $0 { e.type == "fixture:reply" } else { false } }
    #expect(await socket.closed == false)
    clock.advance(by: .seconds(1))
    _ = try await collect(events) { if case .connection(.reconnecting) = $0 { true } else { false } }
    #expect(await socket.closed == true)
    print("147: no snapshot deadline before watchdog; snapshot_failed at15s starts30s grace; replies accepted at44s; reconnect at45s + ordinary backoff")
    await transport.disconnect()
}

@Test func batchStatUsesRepeatedEncodedPathsAndRejectsMoreThan200BeforeIO() async throws {
    let io = QueueIO([ok("{}")])
    let transport = try await queueTransport(io)
    await #expect(throws: AnnexTransportError.invalidEndpoint) {
        try await transport.read(.chatStat(agentID: "sample", paths: []))
    }
    await #expect(throws: AnnexTransportError.invalidEndpoint) {
        try await transport.read(.chatStat(agentID: "sample", paths: Array(repeating: "sample.md", count: 201)))
    }
    #expect(await io.requests.isEmpty)
    let paths = ["docs/a + b.md", "src/c&d.swift"]
    _ = try await transport.read(.chatStat(agentID: "sample", paths: paths))
    let url = try #require(await io.requests.last?.url)
    #expect(url.path == "/api/v1/mobile/agents/sample/stat")
    #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "path" }.compactMap(\.value) == paths)
}
