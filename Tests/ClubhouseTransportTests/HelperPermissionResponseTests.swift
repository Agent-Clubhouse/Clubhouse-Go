import Testing
import Foundation
@testable import ClubhouseTransport

// Dispatcher helper permission answers (desktop #5685): `POST /api/v1/agents/:agentId/permission-response`, offered only
// with `agentState.dispatcherHelpers`.

private actor HelperPermissionIO: AnnexIO {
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

private let helpersJSON = #""agentState":{"version":1,"dispatcherHelpers":{"version":1}}"#
private func capabilities(_ extra: String = helpersJSON) -> AnnexHTTPResponse {
    let fields = extra.isEmpty ? "" : "," + extra
    return AnnexHTTPResponse(status: 200, data: Data(#"{"version":1,"epoch":"epoch1","controlAuth":"mtls-pinned-client","client":{"version":"0.43.0"},"controlAvailable":true,"commands":["chat.permission"],"idempotency":{"scope":"peer-and-epoch","maxEntries":2048,"ttlMs":3600000}\#(fields)}"#.utf8))
}
private func json(_ value: String, status: Int = 200) -> AnnexHTTPResponse { AnnexHTTPResponse(status: status, data: Data(value.utf8)) }
private func makeHelperPermissionTransport(_ io: HelperPermissionIO) async throws -> AnnexTransport {
    let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
                                   verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
    let credentials = MemoryAnnexCredentialStore()
    await credentials.save(try AnnexCredential(bearerToken: "fake-token"), for: host.hostID)
    return AnnexTransport(host: host, credentials: credentials, io: io)
}

@Test func helperCapabilityIsReadFromAgentStateAndAMalformedBlockReadsAsAbsent() throws {
    let caps = try JSONDecoder().decode(AnnexCapabilities.self, from: capabilities().data)
    #expect(caps.supportsAgentState && caps.supportsDispatcherHelpers)
    let without = try JSONDecoder().decode(AnnexCapabilities.self, from: capabilities(#""agentState":{"version":1}"#).data)
    #expect(without.supportsAgentState && !without.supportsDispatcherHelpers)
    let malformed = try JSONDecoder().decode(AnnexCapabilities.self, from: capabilities(#""agentState":{"version":1,"dispatcherHelpers":"yes"}"#).data)
    #expect(malformed.supportsAgentState && !malformed.supportsDispatcherHelpers)
}

@Test func allowAndDenyPostTheDecisionToTheHelpersPermissionResponseRoute() async throws {
    let io = HelperPermissionIO([capabilities(), json(#"{"ok":true}"#), json(#"{"ok":true}"#)])
    let transport = try await makeHelperPermissionTransport(io)
    _ = try await transport.read(.capabilities)
    for (allow, decision) in [(true, "allow"), (false, "deny")] {
        try await transport.respondToHelperPermission(agentID: "helper-1", requestID: "req-\(decision)", allow: allow)
        let request = try #require(await io.last())
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path(percentEncoded: true) == "/api/v1/agents/helper-1/permission-response")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fake-token")
        let body = try JSONDecoder().decode(AnnexJSON.self, from: try #require(request.httpBody))
        #expect(body == .object(["requestId": .string("req-\(decision)"), "decision": .string(decision)]))
    }
}

@Test func helperAnswerRefusalsKeepTheirCodesAndNothingIsSentWithoutTheCapability() async throws {
    let io = HelperPermissionIO([capabilities(),
                                 json(#"{"error":"request_not_found"}"#, status: 404),
                                 json(#"{"error":"incomplete_representation"}"#, status: 409),
                                 json(#"{"error":"agent_mismatch"}"#, status: 403)])
    let transport = try await makeHelperPermissionTransport(io)
    _ = try await transport.read(.capabilities)
    await #expect(throws: AnnexTransportError.rejected(status: 404, code: "request_not_found")) {
        try await transport.respondToHelperPermission(agentID: "h", requestID: "r", allow: false)
    }
    await #expect(throws: AnnexTransportError.rejected(status: 409, code: "incomplete_representation")) {
        try await transport.respondToHelperPermission(agentID: "h", requestID: "r", allow: true)
    }
    await #expect(throws: AnnexTransportError.forbidden) {
        try await transport.respondToHelperPermission(agentID: "h", requestID: "r", allow: true)
    }

    let old = HelperPermissionIO([capabilities(#""agentState":{"version":1}"#)])
    let oldTransport = try await makeHelperPermissionTransport(old)
    _ = try await oldTransport.read(.capabilities)
    await #expect(throws: AnnexTransportError.unsupportedCapability("dispatcherHelpers")) {
        try await oldTransport.respondToHelperPermission(agentID: "h", requestID: "r", allow: false)
    }
    #expect(await old.count() == 1, "Only the capability read")
}
