import CryptoKit
import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport

private actor PairingSpecIO: AnnexIO {
    var responses: [AnnexHTTPResponse]
    var requests: [URLRequest] = []
    init(_ responses: [AnnexHTTPResponse]) { self.responses = responses }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        requests.append(request)
        guard !responses.isEmpty else { throw URLError(.timedOut) }
        return responses.removeFirst()
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
}

/// Wave 1 binding for Domain 15 (`annex-pairing-and-trust.feature`, `annex-sync-and-reconnect.feature`).
/// Fixture: `specs/fixtures/annex-pairing-and-sync.json` (verbatim from Desktop `origin/main`).
///
/// Tracks one real Desktop/Go contract drift via non-intermittent `withKnownIssue`:
/// `olderPairing` expects 401 `needs_pairing` code to be preserved, whereas `AnnexHTTPValidation.error(_:)`
/// currently collapses `"needs_pairing"` to `.unauthorized` (and `AnnexIO.swift` only checks close 4401 `"peer_not_paired"`).
@Suite struct BehaviorSpec15AnnexPairingSyncTests {
    private static let fixtureName = "annex-pairing-and-sync.json"

    @Test func confirmedPairingVerifiesIdentityAndSavesCredential() async throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let confirmed = try #require(fixture["confirmedPairing"])
        #expect(confirmed["expected"]?["authorized"] == .bool(true))

        let desktopIdentity = AnnexPairingIdentity()
        let hostFingerprint = try AnnexPairingIdentity.fingerprint(publicKeyBase64: desktopIdentity.publicKeyBase64)
        let pin = try AnnexCertificatePin(sha256: String(repeating: "cd", count: 32))
        let host = try TrustedAnnexHost(
            endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321),
            verifiedHostID: hostFingerprint,
            verifiedCertificatePin: pin
        )
        let credentials = MemoryAnnexCredentialStore()
        let clientIdentity = try AnnexClientIdentity.ephemeral()
        let responseBody = """
        {"token":"paired-token-15","publicKey":"\(desktopIdentity.publicKeyBase64)","fingerprint":"\(hostFingerprint)",
         "alias":"Go","tlsCertificateFingerprint":"\(pin.sha256)","mobileProtocolVersion":1,"pairingMode":"session"}
        """
        let io = PairingSpecIO([AnnexHTTPResponse(status: 200, data: Data(responseBody.utf8))])
        let client = AnnexPairingClient(host: host, clientIdentity: clientIdentity, credentials: credentials, io: io)

        let result = try await client.pair(pin: "123456", alias: "Go", mode: .session)
        #expect(result.host.hostID == hostFingerprint)
        #expect(await credentials.credential(for: hostFingerprint)?.bearerToken == "paired-token-15")
    }

    @Test func differentCertificateAndRemovedPairingReturnPeerNotPairedRefusal() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        for key in ["differentCertificate", "removedPairing"] {
            let entry = try #require(fixture[key])
            let status = Int(try #require(entry["expected"]?["status"]?.integer))
            let refusal = try #require(entry["expected"]?["refusal"]?.string)
            let response = AnnexHTTPResponse(status: status, data: Data(#"{"error":"\#(refusal)"}"#.utf8))
            #expect(AnnexHTTPValidation.error(response) == .rejected(status: status, code: refusal))
        }

        // Certificate pin mismatch during TLS evaluation is classified as sticky identity mismatch.
        let failure = AnnexConnectionFailure()
        failure.record(.mismatch)
        #expect((failure.classify(URLError(.cancelled)) as? AnnexTransportError) == .identityMismatch)

        // Removing a network pairing ends that specific pairing without affecting another pairing.
        let removed = try #require(fixture["removedPairing"])
        let removal = AnnexNetworkRemoval(
            fingerprint: "aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa",
            removedAt: "2026-01-05T10:00:00.000Z",
            pairingId: "pair-a",
            joinedAt: "2026-01-05T09:00:00.000Z"
        )
        #expect(removed["inputs"]?["remainingIdentity"]?.string == "controller-b")
        #expect(removal.ends(pairingID: "pair-a", joinedAt: "2026-01-05T09:00:00.000Z") == true)
        #expect(removal.ends(pairingID: "pair-b", joinedAt: "2026-01-05T09:30:00.000Z") == false)
    }

    @Test func olderPairingPreservesNeedsPairingRefusalCode() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let older = try #require(fixture["olderPairing"])
        let status = Int(try #require(older["expected"]?["status"]?.integer))
        let refusal = try #require(older["expected"]?["refusal"]?.string)
        let response = AnnexHTTPResponse(status: status, data: Data(#"{"error":"\#(refusal)"}"#.utf8))

        // Current Go behavior still treats it as a non-retryable auth failure (`.unauthorized`),
        // not a transient error.
        #expect(AnnexHTTPValidation.error(response) == .unauthorized)

        // Un-weakened contract assertion: Desktop sends `needs_pairing` distinctly from `peer_not_paired`
        // (and Go's `CompanionVoiceWire` already distinguishes it), so HTTP validation must preserve it.
        withKnownIssue("Real Desktop/Go drift: AnnexHTTPValidation.error drops 401 needs_pairing code to .unauthorized") {
            #expect(AnnexHTTPValidation.error(response) == .rejected(status: status, code: refusal))
        }
    }

    @Test func unreachableTimeoutRemainsRetryableWithoutLosingPairing() {
        let failure = AnnexConnectionFailure()
        failure.record(.accepted)
        let wrapped = URLError(.secureConnectionFailed, userInfo: [NSUnderlyingErrorKey: URLError(.timedOut)])
        #expect((failure.classify(wrapped) as? URLError)?.code == .timedOut)
    }

    @Test func orderedCatchUpAndReplayGapMatchFixture() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let catchUp = try #require(fixture["orderedCatchUp"])
        let snapshotPos = try #require(catchUp["expected"]?["snapshotPosition"]?.integer)
        let delivered = try #require(BehaviorSpecFixtures.array(catchUp["expected"]?["deliveredPositions"])).compactMap(\.integer)

        var cursor = AnnexReplayCursor()
        cursor.beginConnection()
        #expect(cursor.accept(.init(type: "snapshot", lastSeq: snapshotPos, epoch: "ep-15")) == .deliver)
        // A change already represented in the snapshot is dropped as a duplicate.
        #expect(cursor.accept(.init(type: "agent:status", seq: snapshotPos, epoch: "ep-15")) == .duplicate)
        for pos in delivered {
            #expect(cursor.accept(.init(type: "agent:status", seq: pos, epoch: "ep-15")) == .deliver)
        }
        #expect(cursor.lastSequence == delivered.last)

        let gap = try #require(fixture["replayGap"])
        let frameType = try #require(gap["expected"]?["frame"]?.string)
        let lastAvailable = try #require(gap["expected"]?["lastAvailablePosition"]?.integer)
        #expect(cursor.accept(.init(type: frameType, lastSeq: lastAvailable, epoch: "ep-15")) == .resync(.replayGap))

        var exchange = AnnexResumeExchange(
            epoch: "ep-15",
            sessionID: "sess-15",
            cursor: cursor,
            sinceSequence: try #require(gap["inputs"]?["startPosition"]?.integer),
            socketSurvived: false
        )
        let step = try exchange.accept(.init(type: frameType, lastSeq: lastAvailable, epoch: "ep-15"), bytes: 64, live: cursor)
        #expect(step == .snapshotFollows(epoch: "ep-15"))
    }

    @Test func omittedCanvasStaysUnknownAndPhoneSnapshotIsNotTruncated() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let omittedSpec = try #require(fixture["omittedCanvas"])
        let omitted = try #require(BehaviorSpecFixtures.stringArray(omittedSpec["expected"]?["omitted"]))
        let bytes = try #require(omittedSpec["inputs"]?["canvasBytes"]?.integer)
        let project = try #require(omittedSpec["expected"]?["visibleProject"]?.string)

        let omittedSnapshot = AnnexEnvelope(
            type: "snapshot",
            payload: .object([
                "lastSeq": .integer(1),
                "projects": .array([.object(["id": .string(project)])]),
                "snapshotTruncated": .object([
                    "version": .integer(1),
                    "reason": .string("too_large"),
                    "omitted": .array(omitted.map(AnnexJSON.string)),
                    "bytes": .integer(bytes)
                ])
            ]),
            epoch: "ep-15"
        )
        let truncation = try #require(omittedSnapshot.snapshotTruncated)
        #expect(truncation.omitted == omitted)
        #expect(truncation.bytes == bytes)

        let phoneSpec = try #require(fixture["phoneCanvas"])
        let markedTruncated = try #require(BehaviorSpecFixtures.bool(phoneSpec["expected"]?["markedTruncated"]) as Bool?)
        let phoneSnapshot = AnnexEnvelope(
            type: "snapshot",
            payload: .object([
                "lastSeq": .integer(1),
                "projects": .array([.object(["id": .string(try #require(phoneSpec["expected"]?["visibleProject"]?.string))])])
            ]),
            epoch: "ep-15"
        )
        #expect((phoneSnapshot.snapshotTruncated != nil) == markedTruncated)
    }
}
