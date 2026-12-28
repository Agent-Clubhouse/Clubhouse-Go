import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport

private actor AttachmentSpecIO: AnnexIO {
    var requests: [URLRequest] = []
    var responses: [AnnexHTTPResponse]
    init(_ responses: [AnnexHTTPResponse]) { self.responses = responses }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        requests.append(request)
        guard !responses.isEmpty else { throw URLError(.networkConnectionLost) }
        return responses.removeFirst()
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
    func count() -> Int { requests.count }
    func last() -> URLRequest? { requests.last }
}

/// Wave 1 binding for Domain 08 (`chat-attachments-desktop.feature`, `chat-attachments-paired-uploads.feature`).
/// Fixture: `specs/fixtures/chat-attachments-and-limits.json` (verbatim from Desktop `origin/main`).
///
/// Desktop enforces local filesystem deletion, folder drop refusal, staged upload ownership across peers,
/// and magic-byte image inspection. Go enforces the advertised & hard size/count limits, sends raw bytes
/// with declared MIME type, allows captionless image sends, and surfaces host refusals without dropping codes.
@Suite struct BehaviorSpec08ChatAttachmentsTests {
    private static let fixtureName = "chat-attachments-and-limits.json"

    private static func makeTransport(_ io: AttachmentSpecIO) async throws -> AnnexTransport {
        let host = try TrustedAnnexHost(
            endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321),
            verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
            verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32))
        )
        let credentials = MemoryAnnexCredentialStore()
        await credentials.save(try AnnexCredential(bearerToken: "spec-token"), for: host.hostID)
        return AnnexTransport(host: host, credentials: credentials, io: io)
    }

    private static func capabilities(maxImageBytes: Int, maxFileBytes: Int, maxCount: Int) -> AnnexHTTPResponse {
        let json = """
        {"version":1,"epoch":"epoch-08","controlAuth":"mtls-pinned-client","client":{"version":"0.43.0"},
         "controlAvailable":true,"commands":["chat.send"],
         "idempotency":{"scope":"peer-and-epoch","maxEntries":2048,"ttlMs":3600000},
         "attachments":{"version":1,"imageTypes":["image/png","image/jpeg","image/gif","image/webp"],"maxImageBytes":\(maxImageBytes),"maxCount":\(maxCount)},
         "fileAttachments":{"version":1,"maxFileBytes":\(maxFileBytes)}}
        """
        return AnnexHTTPResponse(status: 200, data: Data(json.utf8))
    }

    @Test func fileUploadEnforcesExactTwentyMiBLimitFromFixture() async throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let sizeSpec = try #require(fixture["desktopFileSize"])
        let acceptedBytes = Int(try #require(sizeSpec["inputs"]?["acceptedBytes"]?.integer))
        let refusedBytes = Int(try #require(sizeSpec["inputs"]?["refusedBytes"]?.integer))
        let acceptedKind = try #require(sizeSpec["expected"]?["acceptedKind"]?.string)

        #expect(AnnexAttachmentFilename.maximumBytes == acceptedBytes)

        let receipt = AnnexHTTPResponse(
            status: 200,
            data: Data("""
            {"version":1,"attachmentId":"file-ok","name":"big.bin","bytes":\(acceptedBytes),"kind":"\(acceptedKind)","mimeType":"application/octet-stream"}
            """.utf8)
        )
        let io = AttachmentSpecIO([Self.capabilities(maxImageBytes: 3_932_160, maxFileBytes: acceptedBytes, maxCount: 10), receipt])
        let transport = try await Self.makeTransport(io)
        _ = try await transport.read(.capabilities)

        let uploaded = try await transport.uploadFile(agentID: "agent-a", data: Data(count: acceptedBytes), filename: "big.bin")
        #expect(uploaded.kind == acceptedKind)
        #expect(uploaded.bytes == acceptedBytes)

        await #expect(throws: AnnexTransportError.rejected(status: 413, code: "too_large")) {
            try await transport.uploadFile(agentID: "agent-a", data: Data(count: refusedBytes), filename: "big.bin")
        }
        #expect(await io.count() == 2, "Oversized file upload is refused locally without hitting the host")
    }

    @Test func commandEnforcesTenAttachmentCountLimitFromFixture() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let countSpec = try #require(fixture["attachmentCount"])
        let acceptedCount = Int(try #require(countSpec["inputs"]?["acceptedCount"]?.integer))
        let refusedCount = Int(try #require(countSpec["inputs"]?["refusedCount"]?.integer))

        #expect(AnnexCapabilities.Attachments.maximumCount == acceptedCount)

        let acceptedIDs = (1...acceptedCount).map { "att-\($0)" }
        let acceptedCommand = AnnexCommand(
            commandID: "cmd-10",
            epoch: "epoch-08",
            kind: .send(agentID: "agent-a", sessionID: "sess-1", text: "", attachmentIDs: acceptedIDs)
        )
        let decoded = try JSONDecoder().decode(AnnexJSON.self, from: acceptedCommand.encoded())
        #expect(BehaviorSpecFixtures.array(decoded["attachmentIds"])?.count == acceptedCount)
        #expect(decoded["text"]?.string == "", "Attachments can be sent without a caption")

        let refusedIDs = (1...refusedCount).map { "att-\($0)" }
        #expect(throws: AnnexTransportError.malformedResponse) {
            try AnnexCommand(
                commandID: "cmd-11",
                epoch: "epoch-08",
                kind: .send(agentID: "agent-a", sessionID: "sess-1", text: "", attachmentIDs: refusedIDs)
            ).encoded()
        }
    }

    @Test func pairedImageUploadEnforcesAdvertisedLimitFromFixture() async throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let spec = try #require(fixture["uploadImageSize"])
        let advertisedBytes = Int(try #require(spec["inputs"]?["advertisedBytes"]?.integer))
        let refusedBytes = Int(try #require(spec["inputs"]?["refusedBytes"]?.integer))
        let mimeType = try #require(spec["expected"]?["mimeType"]?.string)
        let refusal = try #require(spec["expected"]?["refusal"]?.string)
        let status = Int(try #require(spec["expected"]?["status"]?.integer))

        let receipt = AnnexHTTPResponse(
            status: 200,
            data: Data("""
            {"version":1,"attachmentId":"img-ok","mimeType":"\(mimeType)","bytes":\(advertisedBytes),"width":10,"height":10}
            """.utf8)
        )
        let io = AttachmentSpecIO([Self.capabilities(maxImageBytes: advertisedBytes, maxFileBytes: 20_971_520, maxCount: 10), receipt])
        let transport = try await Self.makeTransport(io)
        _ = try await transport.read(.capabilities)

        let uploaded = try await transport.upload(agentID: "agent-a", data: Data(count: advertisedBytes), mimeType: mimeType)
        #expect(uploaded.attachmentId == "img-ok")
        #expect(uploaded.mimeType == mimeType)

        await #expect(throws: AnnexTransportError.rejected(status: status, code: refusal)) {
            try await transport.upload(agentID: "agent-a", data: Data(count: refusedBytes), mimeType: mimeType)
        }
        #expect(await io.count() == 2)
    }

    @Test func pairedImageUploadRoutesToOwnerAgentAndSurfacesByteAndCapabilityRefusals() async throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let contentSpec = try #require(fixture["uploadContent"])
        let declaredType = try #require(contentSpec["inputs"]?["declaredType"]?.string)
        let body = try #require(contentSpec["inputs"]?["body"]?.string)
        let contentRefusal = try #require(contentSpec["expected"]?["refusal"]?.string)
        let contentStatus = Int(try #require(contentSpec["expected"]?["status"]?.integer))

        let ownership = try #require(fixture["uploadOwnership"])
        let ownerAgent = try #require(ownership["inputs"]?["agent"]?.string)

        let capSpec = try #require(fixture["uploadCapabilityChange"])
        let capRefusal = try #require(capSpec["expected"]?["refusal"]?.string)

        let io = AttachmentSpecIO([
            Self.capabilities(maxImageBytes: 3_932_160, maxFileBytes: 20_971_520, maxCount: 10),
            AnnexHTTPResponse(status: contentStatus, data: Data(#"{"error":"\#(contentRefusal)"}"#.utf8)),
            AnnexHTTPResponse(status: 409, data: Data(#"{"error":"\#(capRefusal)"}"#.utf8)),
            AnnexHTTPResponse(status: 409, data: Data(#"{"error":"attachment_unavailable"}"#.utf8))
        ])
        let transport = try await Self.makeTransport(io)
        _ = try await transport.read(.capabilities)

        await #expect(throws: AnnexTransportError.rejected(status: contentStatus, code: contentRefusal)) {
            try await transport.upload(agentID: ownerAgent, data: Data(body.utf8), mimeType: declaredType)
        }
        let uploadRequest = try #require(await io.last())
        #expect(uploadRequest.url?.path(percentEncoded: true) == "/api/v1/mobile/agents/\(ownerAgent)/attachments")
        #expect(uploadRequest.value(forHTTPHeaderField: "Content-Type") == declaredType)

        // Capability change and staged-upload unavailability (ownership mismatch / host restart) are enforced by the host.
        await #expect(throws: AnnexTransportError.rejected(status: 409, code: capRefusal)) {
            try await transport.upload(agentID: ownerAgent, data: Data([0x89, 0x50, 0x4E, 0x47]), mimeType: declaredType)
        }
        await #expect(throws: AnnexTransportError.rejected(status: 409, code: "attachment_unavailable")) {
            try await transport.upload(agentID: ownerAgent, data: Data([0x89, 0x50, 0x4E, 0x47]), mimeType: declaredType)
        }
    }
}
