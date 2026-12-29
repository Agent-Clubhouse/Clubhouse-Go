import Testing
import Foundation
@testable import ClubhouseTransport

private actor VoiceIO: AnnexIO {
    var requests: [URLRequest] = []
    var responses: [AnnexHTTPResponse]
    init(_ responses: [AnnexHTTPResponse]) { self.responses = responses }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        requests.append(request)
        guard !responses.isEmpty else { throw URLError(.networkConnectionLost) }
        return responses.removeFirst()
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
    func all() -> [URLRequest] { requests }
}

private func makeTransport(_ io: VoiceIO, token: Bool = true) async throws -> AnnexTransport {
    let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
                                   verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
    let credentials = MemoryAnnexCredentialStore()
    if token { await credentials.save(try AnnexCredential(bearerToken: "fake-token"), for: host.hostID) }
    return AnnexTransport(host: host, credentials: credentials, io: io)
}

/// Voice uses the paired, authenticated request path and returns 4xx bodies unchanged for the wire adapter.
@Test func voiceRoutesUseTheAuthenticatedPathWithExactMethods() async throws {
    let io = VoiceIO([AnnexHTTPResponse(status: 200, data: Data(#"{"sessionId":"s1","answerSdp":"a"}"#.utf8)),
                      AnnexHTTPResponse(status: 409, data: Data(#"{"error":"renegotiate_unsupported"}"#.utf8)),
                      AnnexHTTPResponse(status: 204, data: Data())])
    let transport = try await makeTransport(io)
    let body = Data(#"{"offerSdp":"o"}"#.utf8)
    #expect(try await transport.voice(.start, body: body).status == 200)
    let refused = try await transport.voice(.reoffer(sessionID: "s1"), body: body)
    #expect(refused.status == 409)
    #expect(String(decoding: refused.data, as: UTF8.self).contains("renegotiate_unsupported"))
    #expect(try await transport.voice(.hangUp(sessionID: "s1"), body: nil).status == 204)

    let requests = await io.all()
    #expect(requests.map(\.httpMethod) == ["POST", "PUT", "DELETE"])
    #expect(requests.map { $0.url?.path } == ["/api/v1/mobile/voice/session", "/api/v1/mobile/voice/session/s1/offer", "/api/v1/mobile/voice/session/s1"])
    #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fake-token" })
    #expect(requests.allSatisfy { $0.url?.scheme == "https" && $0.url?.host == "127.0.0.1" && $0.url?.port == 4321 })
    #expect(requests[0].value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(requests[0].httpBody == body)
    #expect(requests[2].httpBody == nil)
}

@Test func voiceRefusesBadSessionIDsOversizedBodiesAndMissingCredentials() async throws {
    let io = VoiceIO([])
    let transport = try await makeTransport(io)
    await #expect(throws: AnnexTransportError.invalidEndpoint) { try await transport.voice(.hangUp(sessionID: "../pairing"), body: nil) }
    await #expect(throws: AnnexTransportError.commandTooLarge) {
        try await transport.voice(.start, body: Data(count: AnnexVoiceRoute.maximumBodyBytes + 1))
    }
    #expect(await io.all().isEmpty)
    let unpaired = try await makeTransport(VoiceIO([]), token: false)
    await #expect(throws: AnnexTransportError.credentialMissing) { try await unpaired.voice(.start, body: nil) }
}

@Test func catalogProviderReasonUsesQueryAndLegacyCatalogDoesNot() async throws {
    let io = VoiceIO([.init(status: 200, data: Data()), .init(status: 404, data: Data())])
    let transport = try await makeTransport(io)
    _ = try await transport.voice(.catalogWithProviderReason, body: nil)
    _ = try await transport.voice(.catalog, body: nil)
    let requests = await io.all()
    // Comma-separated, as the desktop's catalog route splits it (annex-voice-routes.ts:19/221 at 69536b986).
    #expect(requests[0].url?.query == "capabilities=provider_reason,group_call")
    #expect(requests[1].url?.query == nil)
    #expect(requests.allSatisfy { $0.httpMethod == "GET" && $0.url?.path == "/api/v1/mobile/voice/catalog" })
}

/// Records the response cap each request was sent with.
private actor CappedVoiceIO: AnnexIO {
    var requests: [(URLRequest, Int)] = []
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse { throw URLError(.badServerResponse) }
    func perform(_ request: URLRequest, maximumBytes: Int) throws -> AnnexHTTPResponse {
        requests.append((request, maximumBytes))
        return .init(status: 200, data: Data(#"{"ok":true}"#.utf8))
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
    func all() -> [(URLRequest, Int)] { requests }
}

/// Group calls (#5189): the desktop's phone routes at Agent-Clubhouse/Clubhouse#5420 @ 69536b986 (merged as d4db0e597)
/// (src/main/services/annex-voice-routes.ts:23-27), on the same paired, authenticated path as the 1:1 call.
@Test func groupRoutesMatchTheDesktopsRouteTable() async throws {
    let io = CappedVoiceIO()
    let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
                                   verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
    let credentials = MemoryAnnexCredentialStore()
    await credentials.save(try AnnexCredential(bearerToken: "fake-token"), for: host.hostID)
    let transport = AnnexTransport(host: host, credentials: credentials, io: io)
    let body = Data(#"{"action":"end_all"}"#.utf8)
    _ = try await transport.voice(.groupHosts(sessionID: "s_1"), body: nil)
    _ = try await transport.voice(.groupPrepareAdd, body: body)
    _ = try await transport.voice(.groupAdd, body: body)
    _ = try await transport.voice(.groupSnapshot(callID: "s_1"), body: nil)
    _ = try await transport.voice(.groupControl(callID: "s_1"), body: body)
    let requests = await io.all()
    #expect(requests.map { $0.0.httpMethod } == ["GET", "POST", "POST", "GET", "POST"])
    #expect(requests.map { $0.0.url?.path } == ["/api/v1/mobile/voice/group/hosts", "/api/v1/mobile/voice/group/prepare-add",
                                               "/api/v1/mobile/voice/group/add", "/api/v1/mobile/voice/group/s_1/snapshot",
                                               "/api/v1/mobile/voice/group/s_1/control"])
    // The hosts route matches only `?sessionId=<id>` exactly.
    #expect(requests[0].0.url?.query == "sessionId=s_1")
    #expect(requests[1...].allSatisfy { $0.0.url?.query == nil })
    #expect(requests.allSatisfy { $0.0.value(forHTTPHeaderField: "Authorization") == "Bearer fake-token" && $0.0.url?.scheme == "https" })
    #expect(requests.map { $0.0.httpBody } == [nil, body, body, nil, body])
    // Only a snapshot pull (the whole transcript) may be larger than the usual voice answer.
    #expect(requests.map(\.1) == [AnnexVoiceRoute.maximumResponseBytes, AnnexVoiceRoute.maximumResponseBytes, AnnexVoiceRoute.maximumResponseBytes,
                                  AnnexVoiceRoute.maximumGroupSnapshotBytes, AnnexVoiceRoute.maximumResponseBytes])
    // Ids that could leave the group path are refused before anything is sent.
    for route in [AnnexVoiceRoute.groupHosts(sessionID: "../x"), .groupSnapshot(callID: "a/b"), .groupControl(callID: ""), .groupHosts(sessionID: "s 1")] {
        await #expect(throws: AnnexTransportError.invalidEndpoint) { try await transport.voice(route, body: nil) }
    }
    #expect(await io.all().count == 5)
}

@Test func summaryAndTranscriptRoutesUseExactDesktopPathsAndValidateInputs() async throws {
    let io = VoiceIO([
        .init(status: 200, data: Data(#"{"sessionId":"vb_1","status":"written","summary":"Done."}"#.utf8)),
        .init(status: 200, data: Data(#"{"sessionId":"vb_1","turns":[]}"#.utf8)),
        .init(status: 200, data: Data(#"{"sessionId":"vb_1","turns":[]}"#.utf8)),
    ])
    let transport = try await makeTransport(io)
    #expect(try await transport.voice(.summary(sessionID: "vb_1"), body: nil).status == 200)
    #expect(try await transport.voice(.transcript(sessionID: "vb_1", cursor: nil), body: nil).status == 200)
    #expect(try await transport.voice(.transcript(sessionID: "vb_1", cursor: "tok_2"), body: nil).status == 200)

    let requests = await io.all()
    #expect(requests.map(\.httpMethod) == ["GET", "GET", "GET"])
    #expect(requests.map { $0.url?.path } == [
        "/api/v1/mobile/voice/session/vb_1/summary",
        "/api/v1/mobile/voice/session/vb_1/transcript",
        "/api/v1/mobile/voice/session/vb_1/transcript",
    ])
    #expect(requests.map { $0.url?.query } == [nil, nil, "cursor=tok_2"])

    for bad in [
        AnnexVoiceRoute.summary(sessionID: "../x"),
        .transcript(sessionID: "a/b", cursor: nil),
        .transcript(sessionID: "vb_1", cursor: ""),
        .transcript(sessionID: "vb_1", cursor: "bad\ncursor"),
    ] {
        await #expect(throws: AnnexTransportError.invalidEndpoint) { try await transport.voice(bad, body: nil) }
    }
    #expect(await io.all().count == 3)
}
