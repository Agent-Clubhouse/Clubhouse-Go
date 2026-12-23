import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport

/// `takeConnectCapabilities` (#1097) hands the first refresh the document the connect read, once, and only while
/// that connection and its epoch still stand.
private actor ConnectCapabilitiesSocket: AnnexWebSocket {
    private var initial = true
    private var pending: CheckedContinuation<Data, Error>?
    func receive() async throws -> Data {
        if initial {
            initial = false
            return Data(#"{"type":"snapshot","payload":{"lastSeq":0,"projects":[],"agents":{}}}"#.utf8)
        }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    func send(_ data: Data) {}
    func ping() {}
    func close() { pending?.resume(throwing: AnnexTransportError.disconnected); pending = nil }
}

private actor ConnectCapabilitiesIO: AnnexIO {
    let identity = AnnexPairingIdentity()
    var epoch = "e1"
    private(set) var capabilityReads = 0
    /// Capability reads after this many wait until released, so a new connection can't store its own document.
    private var holdAfter: Int?
    private var held: [CheckedContinuation<Void, Never>] = []
    func setEpoch(_ value: String) { epoch = value }
    func holdCapabilities(after reads: Int) { holdAfter = reads }
    func release() { holdAfter = nil; for waiter in held { waiter.resume() }; held = [] }
    var holding: Bool { !held.isEmpty }

    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse {
        let path = request.url!.path
        let value: AnnexJSON
        if path.hasSuffix("/identity") {
            value = try .object(["publicKey": .string(identity.publicKeyBase64),
                                 "fingerprint": .string(AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64))])
        } else if path.hasSuffix("/capabilities") {
            capabilityReads += 1
            if let holdAfter, capabilityReads > holdAfter { await withCheckedContinuation { held.append($0) } }
            value = .object(["version": .integer(1), "epoch": .string(epoch), "controlAuth": .string("mtls-pinned-client"), "client": .object(["version": .string("0.43.0")]),
                             "controlAvailable": .bool(true), "commands": .array([]),
                             "idempotency": .object(["scope": .string("s"), "maxEntries": .integer(1), "ttlMs": .integer(1)])])
        } else { value = .array([]) }
        return try AnnexHTTPResponse(status: 200, data: JSONEncoder().encode(value))
    }
    func openWebSocket(_ request: URLRequest) -> any AnnexWebSocket { ConnectCapabilitiesSocket() }
}

@Suite(.serialized) struct ConnectCapabilitiesTests {
    private func connected() async throws -> (AnnexTransport, ConnectCapabilitiesIO, AsyncThrowingStream<AnnexTransportEvent, Error>) {
        let io = ConnectCapabilitiesIO()
        let hostID = try AnnexPairingIdentity.fingerprint(publicKeyBase64: io.identity.publicKeyBase64)
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 8443), verifiedHostID: hostID,
                                       verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "01", count: 32)))
        let credentials = MemoryAnnexCredentialStore()
        await credentials.save(try AnnexCredential(bearerToken: "fixture-only"), for: hostID)
        let transport = AnnexTransport(host: host, credentials: credentials, io: io, telemetry: AnnexTelemetry())
        let events = await transport.events()
        try await transport.connect()
        try await waitFor(.connected, in: events)
        return (transport, io, events)
    }
    private func waitFor(_ state: AnnexConnectionState, in events: AsyncThrowingStream<AnnexTransportEvent, Error>) async throws {
        for try await event in events {
            if case .connection(let current) = event, current == state { return }
        }
        Issue.record("The event stream ended before \(state)")
    }
    private func wait(_ condition: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out"); throw AnnexTransportError.disconnected
    }

    @Test func theFirstTakeGetsTheConnectsDocumentAndASecondGetsNothing() async throws {
        let (transport, io, _) = try await connected()
        defer { Task { await transport.disconnect() } }
        let first = await transport.takeConnectCapabilities()
        #expect(first?["epoch"]?.string == "e1")
        #expect(await transport.takeConnectCapabilities() == nil, "Handed out once per connection")
        #expect(await io.capabilityReads == 1)
    }

    /// Only the generation and socket checks cover this: no new connection runs to clear the document.
    @Test func aClosedConnectionHandsOutNothing() async throws {
        let (transport, _, _) = try await connected()
        await transport.disconnect()
        #expect(await transport.takeConnectCapabilities() == nil, "The closed connection's document isn't handed out")
    }

    @Test func aNewConnectionDoesNotHandOutThePreviousOnesDocument() async throws {
        let (transport, io, _) = try await connected()
        defer { Task { await io.release(); await transport.disconnect() } }
        // The next connection's own capability read holds, so it hasn't stored a document of its own.
        await io.holdCapabilities(after: 1)
        await transport.disconnect()
        try await transport.connect()
        try await wait { await io.holding }
        #expect(await transport.takeConnectCapabilities() == nil, "The earlier connection's document belongs to it alone")
    }

    @Test func aLaterReadThatMovedTheEpochRetiresTheDocument() async throws {
        let (transport, io, _) = try await connected()
        defer { Task { await io.release(); await transport.disconnect() } }
        // A refresh's own read finds a new epoch. The transport restarts its connection; that connection's read holds.
        await io.setEpoch("e2")
        await io.holdCapabilities(after: 2)
        let moved = try await transport.read(.capabilities)
        #expect(moved["epoch"]?.string == "e2")
        try await wait { await io.holding }
        #expect(await transport.takeConnectCapabilities() == nil, "A document from the old epoch is never handed out")
    }
}
