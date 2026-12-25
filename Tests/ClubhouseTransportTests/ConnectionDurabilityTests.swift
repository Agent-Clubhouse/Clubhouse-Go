import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport

/// Liveness probes, network-path changes, the once-only identity read and conditional reads (`If-None-Match`).
private actor DurableSocket: AnnexWebSocket {
    enum Pong { case answers, timesOut, breaks, holds }
    private var snapshot = true
    private var pending: CheckedContinuation<Data, Error>?
    private var held: CheckedContinuation<Void, Never>?
    private var pong: Pong
    private(set) var closed = false
    private(set) var probes: [Duration] = []
    init(pong: Pong, withholdsSnapshot: Bool = false) { self.pong = pong; snapshot = !withholdsSnapshot }
    func receive() async throws -> Data {
        if closed { throw AnnexTransportError.disconnected }
        if snapshot { snapshot = false; return Data(#"{"type":"snapshot","payload":{"lastSeq":0,"projects":[],"agents":{}}}"#.utf8) }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    func send(_ data: Data) {}
    /// The heartbeat, which closes an unanswered socket as URLSession's does.
    func ping() throws { if pong == .timesOut { close(); throw URLError(.timedOut) } }
    func ping(timeout: Duration) async throws {
        probes.append(timeout)
        switch pong {
        case .answers: break
        case .timesOut: throw URLError(.timedOut)
        case .breaks: throw URLError(.networkConnectionLost)
        case .holds:
            await withCheckedContinuation { held = $0 }
            // As URLSession: a cancelled ping fails.
            try Task.checkCancellation()
        }
    }
    func set(_ value: Pong) { pong = value }
    func releasePong() { held?.resume(); held = nil }
    func close() {
        closed = true
        pending?.resume(throwing: AnnexTransportError.disconnected); pending = nil
    }
}

private actor DurableIO: AnnexIO {
    let identity = AnnexPairingIdentity()
    private(set) var requests: [URLRequest] = []
    private(set) var sockets: [DurableSocket] = []
    private(set) var opens = 0
    var epoch = "e1"
    var etags: [String: String] = [:]
    /// Answers 304 even when the request named no ETag.
    var alwaysNotModified = false
    var refusesSockets = false
    var socketFailure: any Error = URLError(.cannotConnectToHost)
    var wrongIdentity = false
    private var withholdsSnapshots = false
    func withholdSnapshots() { withholdsSnapshots = true }
    var holdsProjects = false
    private var held: CheckedContinuation<Void, Never>?
    var holding: Bool { held != nil }

    func set(epoch: String) { self.epoch = epoch }
    func set(etag: String?, for path: String) { etags[path] = etag }
    func set(alwaysNotModified: Bool) { self.alwaysNotModified = alwaysNotModified }
    func set(refusesSockets: Bool) { self.refusesSockets = refusesSockets }
    func set(socketFailure: any Error) { self.socketFailure = socketFailure }
    func set(wrongIdentity: Bool) { self.wrongIdentity = wrongIdentity }
    func set(holdsProjects: Bool) { self.holdsProjects = holdsProjects }
    func releaseProjects() { held?.resume(); held = nil }
    func count(_ suffix: String) -> Int { requests.filter { $0.url!.path.hasSuffix(suffix) }.count }
    func last(_ suffix: String) -> URLRequest? { requests.last { $0.url!.path.hasSuffix(suffix) } }

    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse {
        requests.append(request)
        let path = request.url!.path
        let etag = etags[path]
        if path.hasSuffix("/projects"), holdsProjects { await withCheckedContinuation { held = $0 } }
        if alwaysNotModified || (etag != nil && request.value(forHTTPHeaderField: "If-None-Match") == etag) {
            return .init(status: 304, data: Data(), etag: etag)
        }
        let value: AnnexJSON
        if path.hasSuffix("/identity") {
            value = try .object(["publicKey": .string(identity.publicKeyBase64),
                "fingerprint": .string(wrongIdentity ? "wrong" : AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64))])
        } else if path.hasSuffix("/capabilities") {
            value = .object(["version": .integer(1), "epoch": .string(epoch), "controlAuth": .string("mtls-pinned-client"), "client": .object(["version": .string("0.43.0")]),
                             "controlAvailable": .bool(true), "commands": .array([]),
                             "idempotency": .object(["scope": .string("s"), "maxEntries": .integer(1), "ttlMs": .integer(1)])])
        } else { value = .object(["path": .string(path), "read": .integer(Int64(count(path)))]) }
        return try .init(status: 200, data: JSONEncoder().encode(value), etag: etag)
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket {
        opens += 1
        if refusesSockets { throw socketFailure }
        let socket = DurableSocket(pong: .answers, withholdsSnapshot: withholdsSnapshots); sockets.append(socket); return socket
    }
}

private let wifi = AnnexNetworkPathSnapshot(isSatisfied: true, interfaceSignature: "wifi-en0")
private let cellular = AnnexNetworkPathSnapshot(isSatisfied: true, isExpensive: true, interfaceSignature: "cellular-pdp_ip0")
private let offline = AnnexNetworkPathSnapshot(isSatisfied: false)
private let capabilitiesPath = "/api/v1/mobile/capabilities", projectsPath = "/api/v1/projects"

@Suite(.timeLimit(.minutes(1))) struct ConnectionDurabilityTests {
    private struct Fixture {
        let io = DurableIO(), clock = AnnexManualClock()
        let transport: AnnexTransport
        var events: AsyncThrowingStream<AnnexTransportEvent, Error>.Iterator

        init() async throws {
            let id = try AnnexPairingIdentity.fingerprint(publicKeyBase64: io.identity.publicKeyBase64)
            let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: id,
                                           verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
            let credentials = MemoryAnnexCredentialStore()
            await credentials.save(try AnnexCredential(bearerToken: "fake-only"), for: id)
            transport = AnnexTransport(host: host, credentials: credentials, io: io, telemetry: AnnexTelemetry(), clock: clock.clock)
            events = await transport.events().makeAsyncIterator()
        }
        /// The next connection state that matches.
        mutating func next(_ matches: (AnnexConnectionState) -> Bool) async throws -> AnnexConnectionState {
            while let event = try await events.next() {
                if case .connection(let state) = event, matches(state) { return state }
            }
            throw AnnexTransportError.disconnected
        }
        mutating func connect() async throws {
            try await transport.connect()
            _ = try await next { $0 == .connected }
        }
        mutating func nextRetry() async throws -> (attempt: Int, delay: Double) {
            guard case .reconnecting(let attempt, let delay) = try await next({ if case .reconnecting = $0 { true } else { false } }) else { throw AnnexTransportError.disconnected }
            return (attempt, delay)
        }
    }
    private func eventually(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for \(what)", sourceLocation: sourceLocation); throw AnnexTransportError.disconnected
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    // MARK: Probe

    @Test func aProbeAnswersOnlyForALiveConnection() async throws {
        var f = try await Fixture()
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)) == false, "Not connected")
        try await f.connect()
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)))
        let socket = try #require(await f.io.sockets.first)
        #expect(await socket.probes == [.seconds(2)])
        #expect(await socket.closed == false)
        await f.transport.disconnect()
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)) == false)
        #expect(await socket.probes.count == 1, "Nothing is asked once disconnected")
    }

    @Test func aSocketStillWaitingForItsSnapshotAnswersAProbe() async throws {
        let f = try await Fixture()
        await f.io.withholdSnapshots()
        let connecting = Task { [transport = f.transport] in try? await transport.connect() }
        try await eventually("an answered probe") { await f.transport.probeLiveness(timeout: .seconds(2)) }
        let socket = try #require(await f.io.sockets.first)
        #expect(await socket.closed == false)
        await socket.set(.breaks)
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)) == false)
        #expect(await socket.closed)
        await f.transport.disconnect()
        await connecting.value
    }

    /// A pong waits behind the snapshot being downloaded, so silence then is left to the heartbeat.
    @Test func aProbeTimingOutBeforeTheFirstSnapshotLeavesTheSocketToTheHeartbeat() async throws {
        var f = try await Fixture()
        await f.io.withholdSnapshots()
        let connecting = Task { [transport = f.transport] in try? await transport.connect() }
        // The heartbeat's wait, so the socket is being read.
        await f.clock.waitForSleeper(due: AnnexTransport.foregroundHeartbeatInterval)
        let socket = try #require(await f.io.sockets.first)
        await socket.set(.timesOut)
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)), "Not reported dead, so the app doesn't reconnect it")
        #expect(await socket.probes.count == 1)
        #expect(await socket.closed == false)
        f.clock.advance(by: AnnexTransport.foregroundHeartbeatInterval)
        #expect(try await f.nextRetry().attempt == 1)
        #expect(await socket.closed, "The heartbeat still ends a dead one")
        await f.transport.disconnect()
        await connecting.value
    }

    /// The retry loop keeps its generation, so only the socket itself tells an old answer from a current one.
    @Test func anAnswerFromAReplacedSocketDoesNotCount() async throws {
        var f = try await Fixture(); try await f.connect()
        let socket = try #require(await f.io.sockets.first)
        await socket.set(.holds)
        let probe = Task { [transport = f.transport] in await transport.probeLiveness(timeout: .seconds(2)) }
        try await eventually("the ping") { await !socket.probes.isEmpty }
        await socket.close()
        let retry = try await f.nextRetry()
        await f.clock.waitForSleeper(due: .seconds(retry.delay)); f.clock.advance(by: .seconds(retry.delay))
        _ = try await f.next { $0 == .connected }
        await socket.releasePong()
        #expect(await probe.value == false)
        #expect(await f.io.sockets.last?.closed == false)
        await f.transport.disconnect()
    }

    @Test func aFailedProbeClosesTheSocketAndReconnectsWithoutAHeartbeat() async throws {
        var f = try await Fixture(); try await f.connect()
        let socket = try #require(await f.io.sockets.first)
        await socket.set(.timesOut)
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)) == false)
        #expect(await socket.closed)
        let retry = try await f.nextRetry()
        #expect(retry.attempt == 1)
        await f.clock.waitForSleeper(due: .seconds(retry.delay)); f.clock.advance(by: .seconds(retry.delay))
        _ = try await f.next { $0 == .connected }
        #expect(await f.io.sockets.count == 2)
        await f.transport.disconnect()
    }

    /// A quick return to the background cancels the wake that asked. That must not cost the healthy connection.
    @Test func cancellingTheCallerLeavesTheConnectionOpen() async throws {
        var f = try await Fixture(); try await f.connect()
        let socket = try #require(await f.io.sockets.first)
        await socket.set(.holds)
        let probe = Task { [transport = f.transport] in await transport.probeLiveness(timeout: .seconds(2)) }
        try await eventually("the ping") { await !socket.probes.isEmpty }
        probe.cancel()
        await socket.releasePong()
        #expect(await probe.value)
        #expect(await socket.closed == false)
        await f.transport.disconnect()
    }

    // MARK: Network path

    @Test func movingToAnotherInterfaceProbesAtOnce() async throws {
        var f = try await Fixture(); try await f.connect()
        let socket = try #require(await f.io.sockets.first)
        await f.transport.updateNetworkPath(wifi)
        await f.transport.updateNetworkPath(AnnexNetworkPathSnapshot(isSatisfied: true, isConstrained: true, interfaceSignature: "wifi-en0"))
        await socket.set(.timesOut)
        await f.transport.updateNetworkPath(cellular)
        #expect(try await f.nextRetry().attempt == 1, "The half-open socket failed without a heartbeat")
        #expect(await socket.probes == [.seconds(2)], "The first path and an unchanged interface ask nothing")
        await f.transport.disconnect()
    }

    @Test func offlineHoldsRetriesWithNoTimerAndItsReturnStartsOverAtOnce() async throws {
        var f = try await Fixture()
        await f.transport.updateNetworkPath(wifi)
        await f.io.set(refusesSockets: true)
        try await f.transport.connect()
        for expected in 1...3 {
            let retry = try await f.nextRetry()
            #expect(retry.attempt == expected)
            await f.clock.waitForSleeper(due: .seconds(retry.delay))
            if expected < 3 { f.clock.advance(by: .seconds(retry.delay)) }
        }
        // Offline in the middle of a delay: the delay goes, and nothing replaces it.
        await f.transport.updateNetworkPath(offline)
        try await eventually("the delay to end") { f.clock.sleeperCount == 0 }
        let opens = await f.io.opens
        f.clock.advance(by: .seconds(3600))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await f.io.opens == opens, "No attempt while no network can carry it")
        // Back online the clock never moves: the next attempt is immediate, and its failure counts from one.
        await f.transport.updateNetworkPath(wifi)
        #expect(try await f.nextRetry().attempt == 1)
        #expect(await f.io.opens == opens + 1)
        // An attempt that fails while offline goes straight to waiting.
        await f.transport.updateNetworkPath(offline)
        await f.io.set(refusesSockets: false)
        await f.transport.updateNetworkPath(cellular)
        _ = try await f.next { $0 == .connected }
        await f.transport.disconnect()
    }

    /// Wi-Fi to cellular, or a VPN coming up, without an offline moment between: the clock never moves.
    @Test func anotherUsableInterfaceEndsTheRetryDelayAndStartsOver() async throws {
        var f = try await Fixture()
        await f.transport.updateNetworkPath(wifi)
        await f.io.set(refusesSockets: true)
        try await f.transport.connect()
        let first = try await f.nextRetry()
        await f.clock.waitForSleeper(due: .seconds(first.delay)); f.clock.advance(by: .seconds(first.delay))
        let second = try await f.nextRetry()
        #expect(second.attempt == 2)
        await f.clock.waitForSleeper(due: .seconds(second.delay))
        let opens = await f.io.opens
        // The same interface with another flag is not another network.
        await f.transport.updateNetworkPath(AnnexNetworkPathSnapshot(isSatisfied: true, isConstrained: true, interfaceSignature: "wifi-en0"))
        #expect(f.clock.sleeperCount == 1)
        await f.transport.updateNetworkPath(cellular)
        #expect(try await f.nextRetry().attempt == 1)
        #expect(await f.io.opens == opens + 1)
        await f.transport.disconnect()
    }

    @Test func noNetworkChangeShortensTheDelayAfterAnOversizedResponse() async throws {
        var f = try await Fixture()
        await f.transport.updateNetworkPath(wifi)
        await f.io.set(socketFailure: AnnexTransportError.responseTooLarge)
        await f.io.set(refusesSockets: true)
        try await f.transport.connect()
        guard case .retrying(_, let delay, .responseTooLarge) = try await f.next({ if case .retrying = $0 { true } else { false } }) else { return }
        await f.clock.waitForSleeper(due: .seconds(delay))
        await f.transport.updateNetworkPath(cellular)
        await f.transport.updateNetworkPath(offline)
        await f.transport.updateNetworkPath(wifi)
        try await Task.sleep(for: .milliseconds(50))
        #expect(f.clock.sleeperCount == 1)
        #expect(await f.io.opens == 1)
        await f.transport.disconnect()
    }

    @Test func disconnectingWhileOfflineEndsTheWaitAndALaterConnectWorks() async throws {
        var f = try await Fixture()
        await f.transport.updateNetworkPath(offline)
        await f.io.set(refusesSockets: true)
        try await f.transport.connect()
        _ = try await f.nextRetry()
        try await Task.sleep(for: .milliseconds(20))
        #expect(f.clock.sleeperCount == 0)
        await f.transport.disconnect()
        let opens = await f.io.opens
        await f.transport.updateNetworkPath(wifi)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await f.io.opens == opens, "The disconnected loop stays ended when the network returns")
        await f.io.set(refusesSockets: false)
        try await f.connect()
        await f.transport.disconnect()
    }

    @Test func connectReadsGiveUpSoonerAndLowDataModeGetsLonger() async throws {
        var f = try await Fixture(); try await f.connect()
        #expect(await f.io.last("/identity")?.timeoutInterval == 8)
        #expect(await f.io.last("/capabilities")?.timeoutInterval == 8)
        _ = try await f.transport.read(.capabilities)
        let general = URLRequest(url: URL(string: "https://127.0.0.1")!).timeoutInterval
        #expect(await f.io.last("/capabilities")?.timeoutInterval == general, "Only the connect itself is tightened")
        await f.transport.disconnect()
        await f.transport.updateNetworkPath(.init(isSatisfied: true, isConstrained: true, interfaceSignature: "wifi-en0"))
        try await f.connect()
        #expect(await f.io.last("/capabilities")?.timeoutInterval == 15)
        await f.transport.disconnect()
    }

    // MARK: Identity

    @Test func theSameTransportChecksItsPinnedIdentityOnce() async throws {
        var f = try await Fixture(); try await f.connect()
        await f.transport.disconnect()
        try await f.connect()
        #expect(await f.io.count("/identity") == 1)
        #expect(await f.io.count("/capabilities") == 2)
        await f.transport.disconnect()
    }

    @Test func aRefusedIdentityIsCheckedAgainOnTheNextConnect() async throws {
        var f = try await Fixture()
        await f.io.set(wrongIdentity: true)
        for reads in 1...2 {
            try await f.transport.connect()
            _ = try await f.next { $0 == .failed(.identityMismatch) }
            #expect(await f.io.count("/identity") == reads)
            #expect(await f.io.count("/capabilities") == 0)
            #expect(await f.io.opens == 0)
        }
        await f.io.set(wrongIdentity: false)
        try await f.connect()
        await f.transport.disconnect()
    }

    // MARK: Conditional reads

    @Test func anUnchangedDocumentIsAnsweredFromMemory() async throws {
        var f = try await Fixture(); try await f.connect()
        await f.io.set(etag: "W/\"p1\"", for: projectsPath)
        let first = try await f.transport.read(.projects)
        #expect(await f.io.last(projectsPath)?.value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(try await f.transport.read(.projects) == first)
        #expect(await f.io.last(projectsPath)?.value(forHTTPHeaderField: "If-None-Match") == "W/\"p1\"")
        await f.io.set(etag: "\"p2\"", for: projectsPath)
        let changed = try await f.transport.read(.projects)
        #expect(changed != first)
        #expect(try await f.transport.read(.projects) == changed)
        // A response without an ETag retires the old one.
        await f.io.set(etag: nil, for: projectsPath)
        _ = try await f.transport.read(.projects); _ = try await f.transport.read(.projects)
        #expect(await f.io.last(projectsPath)?.value(forHTTPHeaderField: "If-None-Match") == nil)
        await f.transport.disconnect()
    }

    @Test func queriesAreKeptApartAndOtherRoutesNeverAsk() async throws {
        var f = try await Fixture(); try await f.connect()
        await f.io.set(etag: "\"r\"", for: "/api/v1/mobile/helper-routing")
        await f.io.set(etag: "\"s\"", for: "/api/v1/status")
        _ = try await f.transport.read(.helperRouting(projectID: "a"))
        _ = try await f.transport.read(.helperRouting(projectID: "b"))
        #expect(await f.io.last("/helper-routing")?.value(forHTTPHeaderField: "If-None-Match") == nil)
        _ = try await f.transport.read(.status); _ = try await f.transport.read(.status)
        #expect(await f.io.last("/status")?.value(forHTTPHeaderField: "If-None-Match") == nil)
        await f.transport.disconnect()
    }

    @Test func onlyCapabilitiesSurviveADisconnect() async throws {
        var f = try await Fixture()
        await f.io.set(etag: "\"c\"", for: capabilitiesPath); await f.io.set(etag: "\"p\"", for: projectsPath)
        try await f.connect()
        _ = try await f.transport.read(.projects)
        await f.transport.disconnect()
        try await f.connect()
        #expect(await f.io.last(capabilitiesPath)?.value(forHTTPHeaderField: "If-None-Match") == "\"c\"")
        // The 304 still establishes command authority and the refresh's document.
        #expect(await f.transport.takeConnectCapabilities()?["epoch"]?.string == "e1")
        _ = try await f.transport.read(.projects)
        #expect(await f.io.last(projectsPath)?.value(forHTTPHeaderField: "If-None-Match") == nil)
        await f.transport.disconnect()
    }

    @Test func aRestartedDesktopIsNeverAnsweredFromItsLastRun() async throws {
        var f = try await Fixture()
        await f.io.set(etag: "\"c1\"", for: capabilitiesPath); await f.io.set(etag: "\"1\"", for: projectsPath)
        try await f.connect()
        _ = try await f.transport.read(.projects)
        // The new run reuses the same counter-like ETag for different content.
        await f.io.set(epoch: "e2"); await f.io.set(etag: "\"c2\"", for: capabilitiesPath)
        #expect(try await f.transport.read(.capabilities)["epoch"]?.string == "e2")
        _ = try await f.next { $0 == .connected }
        _ = try await f.transport.read(.projects)
        #expect(await f.io.last(projectsPath)?.value(forHTTPHeaderField: "If-None-Match") == nil)
        await f.transport.disconnect()
    }

    /// Between connections the desktop's run is unknown, so nothing read then may answer for the next run.
    @Test func aDocumentReadBetweenConnectionsNeverAnswersForTheNextRun() async throws {
        var f = try await Fixture()
        await f.io.set(etag: "\"1\"", for: projectsPath)
        await f.io.set(refusesSockets: true)
        try await f.transport.connect()
        let retry = try await f.nextRetry()
        let before = try await f.transport.read(.projects)
        // The desktop restarts and reuses the same counter-like ETag for different content.
        await f.io.set(epoch: "e2"); await f.io.set(refusesSockets: false)
        await f.clock.waitForSleeper(due: .seconds(retry.delay)); f.clock.advance(by: .seconds(retry.delay))
        _ = try await f.next { $0 == .connected }
        let after = try await f.transport.read(.projects)
        #expect(await f.io.last(projectsPath)?.value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(after != before)
        await f.transport.disconnect()
    }

    /// The socket drops mid-read, so the answer that arrives belongs to no known desktop run.
    @Test func aNotModifiedAnswerFromAcrossADropIsRefused() async throws {
        var f = try await Fixture()
        await f.transport.updateNetworkPath(wifi)
        await f.io.set(etag: "\"1\"", for: projectsPath)
        try await f.connect()
        _ = try await f.transport.read(.projects)
        await f.io.set(holdsProjects: true)
        let read = Task { [transport = f.transport] in try await transport.read(.projects) }
        try await eventually("the read") { await f.io.holding }
        await f.io.sockets.last?.close()
        _ = try await f.nextRetry()
        await f.io.releaseProjects()
        await #expect(throws: AnnexTransportError.disconnected) { try await read.value }
        await f.transport.disconnect()
    }

    @Test func aNotModifiedAnswerToAnUnconditionalReadIsAnError() async throws {
        var f = try await Fixture(); try await f.connect()
        await f.io.set(alwaysNotModified: true)
        await #expect(throws: AnnexTransportError.rejected(status: 304, code: nil)) { try await f.transport.read(.projects) }
        await f.transport.disconnect()
    }
}

/// The pin is the SHA-256 of the leaf's DER, whatever key it holds, so a desktop may move to ECDSA P-256.
@Suite struct CertificatePinKeyTypeTests {
    static let ecdsaP256 = "MIIBYzCCAQigAwIBAgIUVZk/z3r4KstnBa0Yvalq79H406EwCgYIKoZIzj0EAwIwFzEVMBMGA1UEAwwMc3ludGhldGljLWVjMB4XDTI2MTIyMjE4MjQzMVoXDTQ2MTIxNzE4MjQzMVowFzEVMBMGA1UEAwwMc3ludGhldGljLWVjMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEVfGbYe0tBWZUu6xj7Bz2o4QrvwvPUqt65UtoimclwiMUhaOzi8vDP/EX84hhYUK56BHrOfSWYcmMiklpJKqBBqMyMDAwHQYDVR0OBBYEFMv5m7cVbTBa0LhJpj5pniupMi3WMA8GA1UdEwEB/wQFMAMBAf8wCgYIKoZIzj0EAwIDSQAwRgIhAM3HS7/3u/sNlW+0fMmB8htFR9TnGVp4NRHwCBQxOTWZAiEA92HLJatskDH6Nm/KZjmK33zPw+lP+kIGioOgL6n/+rA="
    static let ecdsaPin = "0E:7A:6D:E8:05:C0:71:A2:99:7C:9C:44:B2:50:78:8D:26:C7:F2:0E:E2:2D:D6:E6:D1:76:AA:DF:B6:66:5E:45"
    static let rsa2048 = "MIIC8DCCAdigAwIBAgIUKoYb0tA9ZxVQ3MfTb6nH/YHYJOgwDQYJKoZIhvcNAQELBQAwGDEWMBQGA1UEAwwNc3ludGhldGljLXJzYTAeFw0yNjEyMjIxODI0MzFaFw00NjEyMTcxODI0MzFaMBgxFjAUBgNVBAMMDXN5bnRoZXRpYy1yc2EwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDf9q0U5+cXaTrFSzT74qwwVHUgzMShRktgYQ8DhBt51T4WOdjhYAEZtyNGtAIzE3JsQoXWOHPzQW7Hp6g5fIvrGxHjlDnr3uyCZP6xnUtNTOBw5vl6A4e4yN12ZXKrUy/sC6HI6dVvPbvYnfQ2ryxehJKHbVaaBXpIXxoHUNrKt3xw4IrJbQTQhfjtfHko+LbD8GpB7lCrGoUYTJOOt4V+1k/UjAWI0g3s0Fl+vYs6bUSldsWED00qFRPRfJoa+krAYadO6f3Fz9ltYs4abCERpOqp1eglcYkBdFlNdUWgn/x/Blp9zLvtKf9GB1ZI2/bUMpVjuqdoOlKxCzYFs+ghAgMBAAGjMjAwMB0GA1UdDgQWBBQ9PUf7X6FeJI2QLOzevzaQzGD0PzAPBgNVHRMBAf8EBTADAQH/MA0GCSqGSIb3DQEBCwUAA4IBAQDPydCBNjBEmobqI0uZ+IINqH60QDeQ07xSIUnC53wGquaFeJD2zehQQ2l71nTjF3esTxY3vN8aBinGxApCbAqOghu9AgTHiZTyloUQL+MuKoS8d17RGkrCvfgi5KaGpWc3LSMJZ41ZwzaBXw9/+27m9lfM8H5O8DSTNtmMUFe55tjrAS7El+2o7zetzsiThfvui6B1Qmk0BpyVt6hiVM8uPwGlugiIc8zDQ/OB38Gi9wUXYR6Pn/rRa6UKQqI4Not4eVvufndCiH9w5xQdKUEd7mz72XoUY9btO8W7YsXmBrLAVqupVBMwWXtaMIzqObWKodf0FeVW0qPBjPI/VnFM"
    static let rsaPin = "B4:ED:BF:97:6C:62:33:1B:0F:A7:0C:91:27:45:6E:B7:AD:17:4F:D0:8F:6D:04:45:A2:84:A0:E5:A5:44:2F:D9"

    @Test(arguments: [(ecdsaP256, ecdsaPin, kSecAttrKeyTypeECSECPrimeRandom as String, 256, rsa2048),
                      (rsa2048, rsaPin, kSecAttrKeyTypeRSA as String, 2048, ecdsaP256)])
    func thePinAcceptsExactlyItsOwnCertificate(base64: String, pin: String, keyType: String, bits: Int, other: String) throws {
        let der = try #require(Data(base64Encoded: base64)), otherDER = try #require(Data(base64Encoded: other))
        let certificate = try #require(SecCertificateCreateWithData(nil, der as CFData))
        let key = try #require(SecCertificateCopyKey(certificate).flatMap { SecKeyCopyAttributes($0) as? [String: Any] })
        #expect(key[kSecAttrKeyType as String] as? String == keyType && key[kSecAttrKeySizeInBits as String] as? Int == bits)
        #expect(SecCertificateCopyData(certificate) as Data == der, "The delegate pins what Security returns for the leaf")
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "synthetic.invalid", port: 4321),
                                       verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
                                       verifiedCertificatePin: AnnexCertificatePin(sha256: pin))
        #expect(AnnexPinnedSessionDelegate(host: host, clientIdentity: nil).acceptsServerCertificate(der))
        let refusing = AnnexPinnedSessionDelegate(host: host, clientIdentity: nil)
        #expect(!refusing.acceptsServerCertificate(otherDER))
        #expect(refusing.connectionFailure.classify(URLError(.cancelled)) as? AnnexTransportError == .identityMismatch)
    }
}
