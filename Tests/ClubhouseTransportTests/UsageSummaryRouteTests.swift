import Foundation
import Testing
@testable import ClubhouseTransport

private actor UsageSummaryIO: AnnexIO {
    private(set) var requests: [URLRequest] = []
    private var responses: [AnnexHTTPResponse]

    init(_ responses: [AnnexHTTPResponse]) { self.responses = responses }

    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        requests.append(request)
        guard !responses.isEmpty else { throw AnnexTransportError.malformedResponse }
        return responses.removeFirst()
    }

    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
}

private func usageTransport(_ io: UsageSummaryIO) async throws -> AnnexTransport {
    let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "example.test", port: 4321),
                                    verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
                                    verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
    let credentials = MemoryAnnexCredentialStore()
    await credentials.save(try AnnexCredential(bearerToken: "fake-token"), for: host.hostID)
    return AnnexTransport(host: host, credentials: credentials, io: io)
}

@Test func usageSummaryReadsOnlyTheAppRouteAndOmitsFalseRefresh() async throws {
    let response = AnnexHTTPResponse(status: 200, data: Data("{}".utf8))
    let io = UsageSummaryIO([response, response])
    let transport = try await usageTransport(io)
    #expect(try await transport.readUsageSummary(days: 1, refreshQuota: false) == .object([:]))
    #expect(try await transport.readUsageSummary(days: 7, refreshQuota: true) == .object([:]))
    let requests = await io.requests
    #expect(requests.compactMap(\.url?.absoluteString) == [
        "https://example.test:4321/api/v1/app/usage-summary?days=1",
        "https://example.test:4321/api/v1/app/usage-summary?days=7&refreshQuota=true"
    ])
    #expect(requests.allSatisfy { $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Authorization") == "Bearer fake-token" })
}

@Test func usageSummaryRejectsUnsupportedDaysBeforeSendingAnything() async throws {
    let io = UsageSummaryIO([])
    let transport = try await usageTransport(io)
    for days in [Int.min, -1, 0, 2, 6, 8, Int.max] {
        await #expect(throws: AnnexTransportError.invalidEndpoint) {
            _ = try await transport.read(.usageSummary(days: days, refreshQuota: false))
        }
    }
    #expect(await io.requests.isEmpty)
}

@Test func usageSummary404LeavesLegacyPlanLimitsAvailableAndOtherFailuresSurface() async throws {
    let io = UsageSummaryIO([
        .init(status: 404, data: Data("Not found".utf8)),
        .init(status: 200, data: Data(#"{"providers":{}}"#.utf8)),
        .init(status: 403, data: Data()),
        .init(status: 500, data: Data())
    ])
    let transport = try await usageTransport(io)
    #expect(try await transport.readUsageSummary(days: 7, refreshQuota: false) == nil)
    #expect(try await transport.read(.helperRouting()) == .object(["providers": .object([:])]))
    await #expect(throws: AnnexTransportError.forbidden) {
        _ = try await transport.readUsageSummary(days: 1, refreshQuota: false)
    }
    await #expect(throws: AnnexTransportError.rejected(status: 500, code: nil)) {
        _ = try await transport.readUsageSummary(days: 1, refreshQuota: false)
    }
    #expect(await io.requests[1].url?.path == "/api/v1/mobile/helper-routing")
}
