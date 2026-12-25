import AnnexTestSupport
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import ClubhouseTransport

@Suite
struct AnnexPairingAndTrustMutationEfficacyTests {
    private static let sharedIdentity = SharedEphemeralIdentity()
    private static let validPinHex = String(repeating: "ab", count: 32)
    private static let otherPinHex = String(repeating: "cd", count: 32)
    private static let validHostID = "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef"
    private static let otherHostID = "fe:dc:ba:98:76:54:32:10:fe:dc:ba:98:76:54:32:10"
    private static let validJoinedAt = "2026-11-08T10:00:00.000Z"

    // MARK: - Helpers

    private actor RecordingPairIO: AnnexIO {
        private(set) var requests: [URLRequest] = []
        private var responses: [AnnexHTTPResponse]
        init(responses: [AnnexHTTPResponse] = []) { self.responses = responses }
        func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
            requests.append(request)
            guard !responses.isEmpty else { throw AnnexTransportError.malformedResponse }
            return responses.removeFirst()
        }
        func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket {
            throw AnnexTransportError.disconnected
        }
    }

    private actor AsyncLatch {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private actor GatedPairIO: AnnexIO {
        let entered = AsyncLatch()
        let release = AsyncLatch()
        private let response: AnnexHTTPResponse
        private(set) var callCount = 0
        init(response: AnnexHTTPResponse) { self.response = response }
        func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse {
            callCount += 1
            await entered.release()
            await release.wait()
            return response
        }
        func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket {
            throw AnnexTransportError.disconnected
        }
    }

    private static func makeHost(
        host: String = "127.0.0.1",
        port: UInt16 = 4321,
        route: AnnexEndpoint.Route = .manual,
        hostID: String = validHostID,
        pinHex: String = validPinHex
    ) throws -> TrustedAnnexHost {
        try TrustedAnnexHost(
            endpoint: AnnexEndpoint(host: host, port: port, route: route),
            verifiedHostID: hostID,
            verifiedCertificatePin: AnnexCertificatePin(sha256: pinHex)
        )
    }

    private static func pairResponseBody(
        server: AnnexPairingIdentity,
        fingerprint: String? = nil,
        pinHex: String = validPinHex,
        protocolVersion: Int = 1,
        pairingMode: String = "session",
        token: String = "fake-bearer-token",
        alias: String = "Desktop",
        network: Int? = nil,
        pairing: AnnexNetworkPairing? = nil,
        serverPairing: AnnexNetworkPairing? = nil
    ) throws -> Data {
        let actualFP = try AnnexPairingIdentity.fingerprint(publicKeyBase64: server.publicKeyBase64)
        var obj: [String: AnnexJSON] = [
            "token": .string(token),
            "publicKey": .string(server.publicKeyBase64),
            "fingerprint": .string(fingerprint ?? actualFP),
            "alias": .string(alias),
            "tlsCertificateFingerprint": .string(pinHex),
            "mobileProtocolVersion": .integer(Int64(protocolVersion)),
            "pairingMode": .string(pairingMode),
        ]
        if let network { obj["network"] = .integer(Int64(network)) }
        if let pairing {
            obj["pairing"] = .object(["id": .string(pairing.id), "joinedAt": .string(pairing.joinedAt)])
        }
        if let serverPairing {
            obj["serverPairing"] = .object(["id": .string(serverPairing.id), "joinedAt": .string(serverPairing.joinedAt)])
        }
        return try JSONEncoder().encode(AnnexJSON.object(obj))
    }

    /// Allocates and immediately closes an ephemeral loopback TCP port so connecting to it fails deterministically.
    private static func unusedLoopbackPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AnnexTransportError.disconnected }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { throw AnnexTransportError.disconnected }
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &boundLen)
            }
        }
        guard nameResult == 0 else { throw AnnexTransportError.disconnected }
        return UInt16(bigEndian: addr.sin_port)
    }

    // MARK: - 1. AnnexPairing.swift

    @Test func ed25519SPKIEncodingAndFingerprintRejectionContracts() throws {
        // RFC 8410 Ed25519 SubjectPublicKeyInfo prefix (OID 1.3.101.112).
        let rfc8410Prefix = Data([0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00])
        let rawSeed = Data((0..<32).map { UInt8($0 + 1) })
        let cryptoKey = try Curve25519.Signing.PrivateKey(rawRepresentation: rawSeed)
        let identity = try AnnexPairingIdentity(privateKeyData: rawSeed)

        let decodedSPKI = try #require(Data(base64Encoded: identity.publicKeyBase64))
        #expect(decodedSPKI.count == 44)
        #expect(decodedSPKI.prefix(12) == rfc8410Prefix)
        #expect(decodedSPKI.dropFirst(12) == cryptoKey.publicKey.rawRepresentation)

        let expectedSPKI = rfc8410Prefix + cryptoKey.publicKey.rawRepresentation
        let expectedFP = SHA256.hash(data: expectedSPKI)
            .prefix(16)
            .map { String(format: "%02x", $0) }
            .joined(separator: ":")
        let computedFP = try AnnexPairingIdentity.fingerprint(publicKeyBase64: expectedSPKI.base64EncodedString())
        #expect(computedFP == expectedFP)
        #expect(computedFP == computedFP.lowercased())
        #expect(computedFP.split(separator: ":").count == 16)
        #expect(computedFP.split(separator: ":").allSatisfy { $0.count == 2 })

        // Verify leading-zero byte formatting using a deterministic SPKI payload whose SHA-256 has a byte < 0x10.
        var zeroPaddedPayload: Data?
        for i in 0..<256 {
            let candidate = rfc8410Prefix + Data(repeating: UInt8(i), count: 32)
            if SHA256.hash(data: candidate).prefix(16).contains(where: { $0 < 0x10 }) {
                zeroPaddedPayload = candidate
                break
            }
        }
        let paddedSPKI = try #require(zeroPaddedPayload)
        let paddedFP = try AnnexPairingIdentity.fingerprint(publicKeyBase64: paddedSPKI.base64EncodedString())
        #expect(paddedFP.count == 47)
        #expect(AnnexPairingIdentity.isValidFingerprint(paddedFP))

        // Reject malformed base64, short length, trailing bytes (> 44), and non-Ed25519 SPKI prefixes.
        #expect(throws: AnnexTransportError.identityMismatch) {
            try AnnexPairingIdentity.fingerprint(publicKeyBase64: "not valid base64!!!")
        }
        #expect(throws: AnnexTransportError.identityMismatch) {
            try AnnexPairingIdentity.fingerprint(publicKeyBase64: expectedSPKI.dropLast().base64EncodedString())
        }
        #expect(throws: AnnexTransportError.identityMismatch) {
            try AnnexPairingIdentity.fingerprint(publicKeyBase64: (expectedSPKI + Data([0x00])).base64EncodedString())
        }
        var wrongOID = expectedSPKI
        wrongOID[8] = 0x71 // Mutated OID byte (not Ed25519)
        #expect(throws: AnnexTransportError.identityMismatch) {
            try AnnexPairingIdentity.fingerprint(publicKeyBase64: wrongOID.base64EncodedString())
        }
    }

    @Test func fingerprintValidationRejectsEmptySegmentsWrongWidthsNonASCIIAndExtraOctets() {
        #expect(AnnexPairingIdentity.isValidFingerprint(Self.validHostID))
        #expect(AnnexPairingIdentity.isValidFingerprint(Self.validHostID.uppercased()))

        let invalid = [
            // Empty colon segments (would pass if omittingEmptySubsequences were true)
            "01::23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
            ":" + Self.validHostID,
            Self.validHostID + ":",
            // Single-digit and three-digit octets (would pass if $0.count >= 1)
            "1:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
            "001:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
            // Non-ASCII fullwidth hex digits U+FF10 U+FF11 (Character.isHexDigit is true, isASCII is false)
            "\u{FF10}\u{FF11}:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
            // 15 octets (too short) and 17 octets (trailing group)
            "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd",
            Self.validHostID + ":aa",
        ]
        for candidate in invalid {
            #expect(!AnnexPairingIdentity.isValidFingerprint(candidate), "Expected invalid fingerprint: \(candidate)")
        }
    }

    @Test func pairingEnforcesPinAndAliasBoundariesBeforeNetworkIO() async throws {
        let clientIdentity = try await Self.sharedIdentity.get()
        let server = AnnexPairingIdentity()
        let fp = try AnnexPairingIdentity.fingerprint(publicKeyBase64: server.publicKeyBase64)
        let host = try Self.makeHost(hostID: fp)
        let okBody = try Self.pairResponseBody(server: server)

        // Exact upper boundaries (128 chars) must succeed and send POST + JSON headers + required wire fields.
        let boundaryIO = RecordingPairIO(responses: [AnnexHTTPResponse(status: 200, data: okBody)])
        let boundaryStore = MemoryAnnexCredentialStore()
        let client = AnnexPairingClient(host: host, clientIdentity: clientIdentity, credentials: boundaryStore, io: boundaryIO)
        let pin128 = String(repeating: "9", count: 128)
        let alias128 = String(repeating: "a", count: 128)
        let result = try await client.pair(pin: pin128, alias: alias128, mode: .session)
        #expect(result.alias == "Desktop")
        #expect(await boundaryStore.credential(for: host.hostID) != nil)
        let sentRequest = try #require(await boundaryIO.requests.first)
        #expect(sentRequest.httpMethod == "POST")
        #expect(sentRequest.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let reqBody = try JSONDecoder().decode(AnnexJSON.self, from: #require(sentRequest.httpBody))
        #expect(reqBody["icon"] == .string("smartphone"))
        #expect(reqBody["color"] == .string("indigo"))

        // Empty or >128 PIN/alias must fail locally before any IO or credential write.
        let invalidInputs: [(String, String)] = [
            ("", "Phone"),
            (String(repeating: "9", count: 129), "Phone"),
            ("123456", ""),
            ("123456", String(repeating: "a", count: 129)),
        ]
        for (badPin, badAlias) in invalidInputs {
            let io = RecordingPairIO(responses: [AnnexHTTPResponse(status: 200, data: okBody)])
            let store = MemoryAnnexCredentialStore()
            let badClient = AnnexPairingClient(host: host, clientIdentity: clientIdentity, credentials: store, io: io)
            await #expect(throws: AnnexTransportError.malformedResponse) {
                try await badClient.pair(pin: badPin, alias: badAlias, mode: .session)
            }
            #expect(await io.requests.isEmpty)
            #expect(await store.credential(for: host.hostID) == nil)
        }
    }

    @Test func pairingScopesNetworkAndSelfPairingStrictlyToPersistentMode() async throws {
        let clientIdentity = try await Self.sharedIdentity.get()
        let server = AnnexPairingIdentity()
        let fp = try AnnexPairingIdentity.fingerprint(publicKeyBase64: server.publicKeyBase64)
        let host = try Self.makeHost(hostID: fp)
        let selfStamp = AnnexNetworkPairing(id: "self-stamp-1", joinedAt: Self.validJoinedAt)

        // Session mode must omit both `network` and `selfPairing` even when `selfPairing` is provided.
        let sessionIO = RecordingPairIO(responses: [
            AnnexHTTPResponse(status: 200, data: try Self.pairResponseBody(server: server, pairingMode: "session")),
        ])
        let sessionClient = AnnexPairingClient(host: host, clientIdentity: clientIdentity, credentials: MemoryAnnexCredentialStore(), io: sessionIO)
        _ = try await sessionClient.pair(pin: "123456", alias: "Phone", mode: .session, selfPairing: selfStamp)
        let sessionReq = try JSONDecoder().decode(AnnexJSON.self, from: #require(await sessionIO.requests.first?.httpBody))
        #expect(sessionReq["network"] == nil)
        #expect(sessionReq["selfPairing"] == nil)

        // Persistent mode must include `network: 1` and the supplied `selfPairing`.
        let persistentIO = RecordingPairIO(responses: [
            AnnexHTTPResponse(status: 200, data: try Self.pairResponseBody(server: server, pairingMode: "persistent")),
        ])
        let persistentClient = AnnexPairingClient(host: host, clientIdentity: clientIdentity, credentials: MemoryAnnexCredentialStore(), io: persistentIO)
        _ = try await persistentClient.pair(pin: "123456", alias: "Phone", mode: .persistent, selfPairing: selfStamp)
        let persistentReq = try JSONDecoder().decode(AnnexJSON.self, from: #require(await persistentIO.requests.first?.httpBody))
        #expect(persistentReq["network"] == .integer(1))
        #expect(persistentReq["selfPairing"]?["id"] == .string("self-stamp-1"))
        #expect(persistentReq["selfPairing"]?["joinedAt"] == .string(Self.validJoinedAt))
    }

    @Test func pairingHonorsPreAndPostIOCancellationWithoutPersistingCredentials() async throws {
        let clientIdentity = try await Self.sharedIdentity.get()
        let server = AnnexPairingIdentity()
        let fp = try AnnexPairingIdentity.fingerprint(publicKeyBase64: server.publicKeyBase64)
        let host = try Self.makeHost(hostID: fp)
        let okResponse = AnnexHTTPResponse(status: 200, data: try Self.pairResponseBody(server: server))

        // 1. Pre-cancelled task must never invoke io.perform or save credentials.
        let preIO = RecordingPairIO(responses: [okResponse])
        let preStore = MemoryAnnexCredentialStore()
        let preClient = AnnexPairingClient(host: host, clientIdentity: clientIdentity, credentials: preStore, io: preIO)
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await preClient.pair(pin: "123456", alias: "Phone")
        }
        await #expect(throws: CancellationError.self) {
            try await preCancelled.value
        }
        #expect(await preIO.requests.isEmpty)
        #expect(await preStore.credential(for: host.hostID) == nil)

        // 2. Cancelled while IO is in flight must throw CancellationError and not save credentials even if IO returns 200.
        let gatedIO = GatedPairIO(response: okResponse)
        let postStore = MemoryAnnexCredentialStore()
        let postClient = AnnexPairingClient(host: host, clientIdentity: clientIdentity, credentials: postStore, io: gatedIO)
        let inFlight = Task { try await postClient.pair(pin: "123456", alias: "Phone") }
        await gatedIO.entered.wait()
        inFlight.cancel()
        await gatedIO.release.release()
        await #expect(throws: CancellationError.self) {
            try await inFlight.value
        }
        #expect(await gatedIO.callCount == 1)
        #expect(await postStore.credential(for: host.hostID) == nil)
    }

    @Test func pairingRequiresExact200StatusAndValidatesFingerprintsAndCaseNormalization() async throws {
        let clientIdentity = try await Self.sharedIdentity.get()
        let server = AnnexPairingIdentity()
        let fp = try AnnexPairingIdentity.fingerprint(publicKeyBase64: server.publicKeyBase64)
        let host = try Self.makeHost(hostID: fp)
        let okBody = try Self.pairResponseBody(server: server)

        // Non-200 2xx status (201 Created) must be rejected and never persist credentials.
        let status201Store = MemoryAnnexCredentialStore()
        let status201Client = AnnexPairingClient(
            host: host, clientIdentity: clientIdentity, credentials: status201Store,
            io: RecordingPairIO(responses: [AnnexHTTPResponse(status: 201, data: okBody)])
        )
        await #expect(throws: AnnexTransportError.rejected(status: 201, code: nil)) {
            try await status201Client.pair(pin: "123456", alias: "Phone")
        }
        #expect(await status201Store.credential(for: host.hostID) == nil)

        // Response whose publicKey matches host.hostID but whose self-reported fingerprint disagrees must fail with identityMismatch.
        let spoofedFPBody = try Self.pairResponseBody(server: server, fingerprint: Self.otherHostID)
        let spoofStore = MemoryAnnexCredentialStore()
        let spoofClient = AnnexPairingClient(
            host: host, clientIdentity: clientIdentity, credentials: spoofStore,
            io: RecordingPairIO(responses: [AnnexHTTPResponse(status: 200, data: spoofedFPBody)])
        )
        await #expect(throws: AnnexTransportError.identityMismatch) {
            try await spoofClient.pair(pin: "123456", alias: "Phone")
        }
        #expect(await spoofStore.credential(for: host.hostID) == nil)

        // Response with uppercase fingerprint matching host.hostID must be accepted after lowercase normalization.
        let upperFPBody = try Self.pairResponseBody(server: server, fingerprint: fp.uppercased())
        let upperStore = MemoryAnnexCredentialStore()
        let upperClient = AnnexPairingClient(
            host: host, clientIdentity: clientIdentity, credentials: upperStore,
            io: RecordingPairIO(responses: [AnnexHTTPResponse(status: 200, data: upperFPBody)])
        )
        let accepted = try await upperClient.pair(pin: "123456", alias: "Phone")
        #expect(accepted.publicKey == server.publicKeyBase64)
        #expect(await upperStore.credential(for: host.hostID) == (try AnnexCredential(bearerToken: "fake-bearer-token")))
    }

    @Test func pairingValidatesNetworkMembershipStampsAndStripsUnjoinedFields() async throws {
        let clientIdentity = try await Self.sharedIdentity.get()
        let server = AnnexPairingIdentity()
        let fp = try AnnexPairingIdentity.fingerprint(publicKeyBase64: server.publicKeyBase64)
        let host = try Self.makeHost(hostID: fp)
        let goodPhone = AnnexNetworkPairing(id: "phone-1", joinedAt: Self.validJoinedAt)
        let goodDesktop = AnnexNetworkPairing(id: "desktop-1", joinedAt: Self.validJoinedAt)

        // 1. Session mode receiving network=1 must fail closed.
        let sessionNetBody = try Self.pairResponseBody(
            server: server, pairingMode: "session", network: 1, pairing: goodPhone, serverPairing: goodDesktop
        )
        let sessionNetStore = MemoryAnnexCredentialStore()
        let sessionNetClient = AnnexPairingClient(
            host: host, clientIdentity: clientIdentity, credentials: sessionNetStore,
            io: RecordingPairIO(responses: [AnnexHTTPResponse(status: 200, data: sessionNetBody)])
        )
        await #expect(throws: AnnexTransportError.malformedResponse) {
            try await sessionNetClient.pair(pin: "123456", alias: "Phone", mode: .session)
        }
        #expect(await sessionNetStore.credential(for: host.hostID) == nil)

        // 2. Persistent mode with network=1 must reject missing/empty IDs or invalid ISO-8601 joinedAt timestamps.
        let invalidNetworkPairs: [(AnnexNetworkPairing?, AnnexNetworkPairing?)] = [
            (nil, goodDesktop),
            (goodPhone, nil),
            (AnnexNetworkPairing(id: "", joinedAt: Self.validJoinedAt), goodDesktop),
            (AnnexNetworkPairing(id: "phone-1", joinedAt: "not-a-timestamp"), goodDesktop),
            (goodPhone, AnnexNetworkPairing(id: "", joinedAt: Self.validJoinedAt)),
            (goodPhone, AnnexNetworkPairing(id: "desktop-1", joinedAt: "2026-99-99T00:00:00Z")),
        ]
        for (p, s) in invalidNetworkPairs {
            let body = try Self.pairResponseBody(server: server, pairingMode: "persistent", network: 1, pairing: p, serverPairing: s)
            let store = MemoryAnnexCredentialStore()
            let client = AnnexPairingClient(
                host: host, clientIdentity: clientIdentity, credentials: store,
                io: RecordingPairIO(responses: [AnnexHTTPResponse(status: 200, data: body)])
            )
            await #expect(throws: AnnexTransportError.malformedResponse) {
                try await client.pair(pin: "123456", alias: "Phone", mode: .persistent)
            }
            #expect(await store.credential(for: host.hostID) == nil)
        }

        // 3. When network != 1 (absent or 0), any unsolicited pairing/serverPairing fields in JSON must be stripped to nil.
        for unjoinedFlag in [nil, 0] as [Int?] {
            let body = try Self.pairResponseBody(
                server: server, pairingMode: "persistent", network: unjoinedFlag, pairing: goodPhone, serverPairing: goodDesktop
            )
            let store = MemoryAnnexCredentialStore()
            let client = AnnexPairingClient(
                host: host, clientIdentity: clientIdentity, credentials: store,
                io: RecordingPairIO(responses: [AnnexHTTPResponse(status: 200, data: body)])
            )
            let result = try await client.pair(pin: "123456", alias: "Phone", mode: .persistent)
            #expect(result.pairing == nil)
            #expect(result.serverPairing == nil)
            #expect(await store.credential(for: host.hostID) != nil)
        }
    }

    // MARK: - 2. AnnexPairingConfirmation.swift

    @Test func pairingConfirmationEnforcesIdentityPinRouteCompletionAndRevocationMonotonicity() throws {
        let approvedRoute = try AnnexEndpoint(host: "192.168.1.10", port: 7432, route: .localNetwork)
        let sameAddrManual = try AnnexEndpoint(host: "192.168.1.10", port: 7432, route: .manual)
        let differentRoute = try AnnexEndpoint(host: "100.80.1.2", port: 7432, route: .tailscale)

        let approvedHost = try Self.makeHost(host: approvedRoute.host, port: approvedRoute.port, route: .localNetwork)
        let sameAddressHost = try Self.makeHost(host: sameAddrManual.host, port: sameAddrManual.port, route: .manual)
        let wrongHostID = try Self.makeHost(host: approvedRoute.host, port: approvedRoute.port, hostID: Self.otherHostID)
        let wrongPin = try Self.makeHost(host: approvedRoute.host, port: approvedRoute.port, pinHex: Self.otherPinHex)
        let wrongRouteHost = try Self.makeHost(host: differentRoute.host, port: differentRoute.port, route: .tailscale)

        let confirmation = AnnexPairingConfirmation(
            hostID: approvedHost.hostID,
            certificatePin: approvedHost.certificatePin,
            routes: [approvedRoute]
        )

        // Pre-completion checks: matching host (even via different Route enum with same host:port) passes; mismatches fail.
        try confirmation.check(approvedHost)
        try confirmation.check(sameAddressHost)
        #expect(throws: AnnexTransportError.trustRequired) { try confirmation.check(approvedHost, introduction: true) }
        #expect(throws: AnnexTransportError.trustRequired) { try confirmation.check(wrongHostID) }
        #expect(throws: AnnexTransportError.trustRequired) { try confirmation.check(wrongPin) }
        #expect(throws: AnnexTransportError.trustRequired) { try confirmation.check(wrongRouteHost) }

        // complete() must also reject every single mismatched dimension and stay uncompleted.
        #expect(throws: AnnexTransportError.trustRequired) { try confirmation.complete(wrongHostID) }
        #expect(throws: AnnexTransportError.trustRequired) { try confirmation.complete(wrongPin) }
        #expect(throws: AnnexTransportError.trustRequired) { try confirmation.complete(wrongRouteHost) }
        #expect(throws: AnnexTransportError.trustRequired) { try confirmation.check(approvedHost, introduction: true) }

        // Completing with the approved host authorizes introduction checks even on newly learned routes.
        try confirmation.complete(approvedHost)
        try confirmation.check(approvedHost, introduction: true)
        try confirmation.check(wrongRouteHost, introduction: true)
        // Non-introduction check still enforces the initial route list.
        #expect(throws: AnnexTransportError.trustRequired) { try confirmation.check(wrongRouteHost, introduction: false) }
        // Introduction check still enforces hostID and certificatePin.
        #expect(throws: AnnexTransportError.trustRequired) { try confirmation.check(wrongHostID, introduction: true) }
        #expect(throws: AnnexTransportError.trustRequired) { try confirmation.check(wrongPin, introduction: true) }

        // Completion is monotonic: cancel() after complete() returns false and cannot revoke the decision.
        #expect(confirmation.cancel() == false)
        try confirmation.check(approvedHost)
        try confirmation.check(wrongRouteHost, introduction: true)

        // Cancelling before completion returns true and permanently blocks both check() and complete().
        let revocable = AnnexPairingConfirmation(
            hostID: approvedHost.hostID,
            certificatePin: approvedHost.certificatePin,
            routes: [approvedRoute]
        )
        #expect(revocable.cancel() == true)
        #expect(throws: AnnexTransportError.trustRequired) { try revocable.check(approvedHost) }
        #expect(throws: AnnexTransportError.trustRequired) { try revocable.complete(approvedHost) }
    }

    // MARK: - 3. AnnexPairingStore.swift

    @Test func savedPairingPreservesInvitationOnRouteUpdateRedactsTokensAndRejectsBadVersions() async throws {
        let identity = try await Self.sharedIdentity.get()
        let host = try Self.makeHost()
        let initialRoute = try AnnexEndpoint(host: "192.168.1.50", port: 4321, route: .localNetwork)
        let updatedRoute = try AnnexEndpoint(host: "100.77.1.2", port: 4321, route: .tailscale)
        let invitation = AnnexSavedPairing.Invitation(id: UUID(), approved: false)
        let networkState = AnnexNetworkState(
            pairing: AnnexNetworkPairing(id: "phone-p", joinedAt: Self.validJoinedAt),
            serverPairing: AnnexNetworkPairing(id: "desktop-p", joinedAt: Self.validJoinedAt),
            member: nil,
            learned: false,
            removals: [],
            needsIntroduction: false
        )
        let secret = "super-secret-bearer-value"
        let record = AnnexSavedPairing(
            host: host,
            alias: "Studio",
            routes: [initialRoute],
            identity: identity,
            credential: try AnnexCredential(bearerToken: secret),
            network: networkState,
            invitation: invitation
        )

        #expect(!record.isApproved)
        #expect(AnnexSavedPairing(host: host, alias: "A", identity: identity, credential: record.credential, invitation: .init(id: UUID(), approved: true)).isApproved)
        #expect(AnnexSavedPairing(host: host, alias: "A", identity: identity, credential: record.credential).isApproved)

        // Both description and debugDescription must be strictly redacted.
        #expect(String(describing: record) == "AnnexSavedPairing(<redacted>)")
        #expect(String(reflecting: record) == "AnnexSavedPairing(<redacted>)")
        #expect(!String(describing: record).contains(secret))
        #expect(!String(reflecting: record).contains(secret))

        // replacingRoutes must update routes while keeping network and invitation intact.
        let replaced = record.replacingRoutes([updatedRoute])
        #expect(replaced.routes == [updatedRoute])
        #expect(replaced.network == networkState)
        #expect(replaced.invitation == invitation)

        // Encode/decode preserves invitation, routes, network, and rejects unsupported archive versions (0 and 2).
        let encoded = try replaced.encoded()
        let decoded = try AnnexSavedPairing.decode(encoded)
        #expect(decoded.routes == [updatedRoute])
        #expect(decoded.network == networkState)
        #expect(decoded.invitation == invitation)

        for unsupportedVersion in [0, 2] {
            var json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            json["version"] = unsupportedVersion
            let badArchive = try JSONSerialization.data(withJSONObject: json)
            #expect(throws: AnnexTransportError.malformedResponse) {
                try AnnexSavedPairing.decode(badArchive)
            }
        }
    }

    @Test func defaultPairingStoreLoadFiltersByExactHostID() async throws {
        let identity = try await Self.sharedIdentity.get()
        let store = MemoryAnnexPairingStore()
        let hostA = try Self.makeHost(host: "127.0.0.1", port: 4321, hostID: Self.validHostID)
        let hostB = try Self.makeHost(host: "127.0.0.1", port: 4322, hostID: Self.otherHostID)
        let recA = AnnexSavedPairing(host: hostA, alias: "Alpha", identity: identity, credential: try AnnexCredential(bearerToken: "tok-a"))
        let recB = AnnexSavedPairing(host: hostB, alias: "Beta", identity: identity, credential: try AnnexCredential(bearerToken: "tok-b"))
        await store.save(recA)
        await store.save(recB)

        let loadedA = try await store.load(hostID: hostA.hostID)
        let loadedB = try await store.load(hostID: hostB.hostID)
        let loadedMissing = try await store.load(hostID: "aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99")
        #expect(loadedA?.host == hostA && loadedA?.alias == "Alpha")
        #expect(loadedB?.host == hostB && loadedB?.alias == "Beta")
        #expect(loadedMissing == nil)
    }

    // MARK: - 4. AnnexTrustProbe.swift

    @Test func trustProbeThrowsCancellationErrorWhenTaskIsAlreadyCancelled() async throws {
        let port = try Self.unusedLoopbackPort()
        let endpoint = try AnnexEndpoint(host: "127.0.0.1", port: port)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AnnexTrustProbe.inspect(endpoint: endpoint)
        }
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }

    @Test func trustProbePropagatesUnderlyingConnectionErrorWhenHostIsUnreachable() async throws {
        let port = try Self.unusedLoopbackPort()
        let endpoint = try AnnexEndpoint(host: "127.0.0.1", port: port)
        do {
            _ = try await AnnexTrustProbe.inspect(endpoint: endpoint)
            Issue.record("Expected connection failure against unused loopback port")
        } catch let error as AnnexTransportError {
            Issue.record("Expected underlying transport URLError, not masked AnnexTransportError: \(error)")
        } catch let urlError as URLError {
            #expect(urlError.code != .cancelled)
        } catch {
            // Non-AnnexTransportError OS networking error is also acceptable.
            #expect(!(error is AnnexTransportError))
        }
    }

    #if os(macOS)
    @Test(.timeLimit(.minutes(1)))
    func trustProbePinsLeafCertificateInMultiCertChainAndSendsZeroHTTPRequests() async throws {
        // Ephemeral 2-cert chain (CA -> leaf) TLS fixture bound strictly to 127.0.0.1:0.
        let script = #"""
        import https from 'node:https';
        import { spawnSync } from 'node:child_process';
        import { mkdtempSync, chmodSync, readFileSync, writeFileSync, rmSync } from 'node:fs';
        import { tmpdir } from 'node:os';
        import { join } from 'node:path';
        import { X509Certificate } from 'node:crypto';
        const dir = mkdtempSync(join(tmpdir(), 'clubhouse-chain-probe-'));
        chmodSync(dir, 0o700);
        const caKey = join(dir, 'ca.key'), caCert = join(dir, 'ca.crt');
        const leafKey = join(dir, 'leaf.key'), leafCsr = join(dir, 'leaf.csr'), leafCert = join(dir, 'leaf.crt');
        const ext = join(dir, 'leaf.ext');
        writeFileSync(ext, 'basicConstraints=CA:FALSE\nsubjectAltName=IP:127.0.0.1\n');
        function run(args) {
          const r = spawnSync('/usr/bin/openssl', args, { stdio: 'ignore' });
          if (r.status !== 0) { rmSync(dir, { recursive: true, force: true }); process.exit(1); }
        }
        run(['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', caKey, '-out', caCert, '-days', '1', '-subj', '/CN=test-root-ca', '-addext', 'basicConstraints=critical,CA:TRUE']);
        run(['req', '-newkey', 'rsa:2048', '-nodes', '-keyout', leafKey, '-out', leafCsr, '-subj', '/CN=127.0.0.1']);
        run(['x509', '-req', '-in', leafCsr, '-CA', caCert, '-CAkey', caKey, '-CAcreateserial', '-out', leafCert, '-days', '1', '-extfile', ext]);
        const leafPem = readFileSync(leafCert), caPem = readFileSync(caCert);
        let received = 0;
        const server = https.createServer({ cert: Buffer.concat([leafPem, Buffer.from('\n'), caPem]), key: readFileSync(leafKey), requestCert: false }, (req, res) => {
          received += 1;
          res.setHeader('Content-Type', 'application/json');
          res.end(JSON.stringify({ received }));
        });
        server.listen(0, '127.0.0.1', () => {
          const port = server.address().port;
          const leafPin = new X509Certificate(leafPem).fingerprint256;
          const caPin = new X509Certificate(caPem).fingerprint256;
          process.stdout.write(JSON.stringify({ port, leafPin, caPin }) + '\n');
        });
        function cleanup() { server.close(); rmSync(dir, { recursive: true, force: true }); process.exit(0); }
        process.on('SIGTERM', cleanup);
        process.on('SIGINT', cleanup);
        """#
        let process = try FixtureProcess(arguments: ["node", "--input-type=module", "-e", script])
        try await process.stopping {
            let line = try await process.readLine()
            struct ChainFixture: Decodable { let port: UInt16; let leafPin: String; let caPin: String }
            let fixture = try JSONDecoder().decode(ChainFixture.self, from: line)
            let expectedLeaf = try AnnexCertificatePin(sha256: fixture.leafPin)
            let expectedCA = try AnnexCertificatePin(sha256: fixture.caPin)
            #expect(expectedLeaf != expectedCA)

            let endpoint = try AnnexEndpoint(host: "127.0.0.1", port: fixture.port)
            let observed = try await AnnexTrustProbe.inspect(endpoint: endpoint)
            #expect(observed == expectedLeaf)
            #expect(observed != expectedCA)

            // Follow up with a single pinned HTTP request to prove the trust probe sent ZERO HTTP requests.
            let host = try TrustedAnnexHost(endpoint: endpoint, verifiedHostID: Self.validHostID, verifiedCertificatePin: observed)
            let io = PinnedAnnexIO(host: host, clientIdentity: try await Self.sharedIdentity.get(), telemetry: AnnexTelemetry())
            let response = try await io.perform(URLRequest(url: try endpoint.url(path: ["count"])))
            let payload = try JSONDecoder().decode(AnnexJSON.self, from: response.data)
            #expect(payload["received"] == .integer(1))
        }
    }
    #endif

    // MARK: - 5. AnnexEndpoint.swift

    @Test func trustedAnnexHostNormalizesHostIDAndEnforcesIdentityMismatchAcrossInitAndDecode() throws {
        let endpoint = try AnnexEndpoint(host: "127.0.0.1", port: 4321)
        let pin = try AnnexCertificatePin(sha256: Self.validPinHex)

        // Direct init normalizes uppercase hostID to lowercase.
        let host = try TrustedAnnexHost(endpoint: endpoint, verifiedHostID: Self.validHostID.uppercased(), verifiedCertificatePin: pin)
        #expect(host.hostID == Self.validHostID)

        // Invalid hostIDs throw the exact AnnexTransportError.identityMismatch case.
        for badID in ["", "not-a-fingerprint", Self.validPinHex, "\u{FF10}\u{FF11}:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef"] {
            #expect(throws: AnnexTransportError.identityMismatch) {
                try TrustedAnnexHost(endpoint: endpoint, verifiedHostID: badID, verifiedCertificatePin: pin)
            }
        }

        // Decodable init must ALSO normalize uppercase hostID and reject invalid hostID with identityMismatch.
        let uppercaseJSON = Data("""
        {"endpoint":{"host":"127.0.0.1","port":4321,"route":"manual"},"hostID":"\(Self.validHostID.uppercased())","certificatePin":{"sha256":"\(Self.validPinHex)"}}
        """.utf8)
        let decodedUpper = try JSONDecoder().decode(TrustedAnnexHost.self, from: uppercaseJSON)
        #expect(decodedUpper.hostID == Self.validHostID)

        let invalidJSON = Data("""
        {"endpoint":{"host":"127.0.0.1","port":4321,"route":"manual"},"hostID":"unverified-host-id","certificatePin":{"sha256":"\(Self.validPinHex)"}}
        """.utf8)
        #expect(throws: AnnexTransportError.identityMismatch) {
            try JSONDecoder().decode(TrustedAnnexHost.self, from: invalidJSON)
        }
    }

    @Test func certificatePinDigestMatchesStandardSHA256AndRejectsMismatchedDER() throws {
        // FIPS 180-4 SHA-256 test vectors (lowercase hex).
        let abc = Data("abc".utf8)
        let abcDigest = AnnexCertificatePin.digest(abc)
        #expect(abcDigest == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(AnnexCertificatePin.digest(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

        let pin = try AnnexCertificatePin(sha256: abcDigest)
        #expect(pin.matches(certificateDER: abc))
        #expect(!pin.matches(certificateDER: Data("abd".utf8)))
        #expect(!pin.matches(certificateDER: Data()))
    }
}
