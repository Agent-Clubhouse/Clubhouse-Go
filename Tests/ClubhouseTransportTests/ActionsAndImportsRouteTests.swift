import Foundation
import Testing
@testable import ClubhouseTransport

private actor ActionsAndImportsIO: AnnexIO {
    private(set) var requests: [URLRequest] = []
    private let status: Int
    init(status: Int) { self.status = status }
    func perform(_ request: URLRequest) -> AnnexHTTPResponse {
        requests.append(request)
        return .init(status: status, data: Data("[]".utf8))
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
}

private func transport(_ io: ActionsAndImportsIO) async throws -> AnnexTransport {
    let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "example.test", port: 4321),
                                    verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
                                    verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
    let credentials = MemoryAnnexCredentialStore()
    await credentials.save(try AnnexCredential(bearerToken: "fake-token"), for: host.hostID)
    return AnnexTransport(host: host, credentials: credentials, io: io)
}

@Test func actionsAndImportsUseOnlyTheirThreeGETRoutes() async throws {
    let io = ActionsAndImportsIO(status: 200)
    let transport = try await transport(io)
    for route in [AnnexReadRoute.actionsCatalog, .actionHistory(actionID: "action/?#"), .projectImports] { _ = try await transport.read(route) }
    let requests = await io.requests
    #expect(requests.map { $0.url?.absoluteString } == [
        "https://example.test:4321/api/v1/actions/catalog",
        "https://example.test:4321/api/v1/actions/history/action%2F%3F%23",
        "https://example.test:4321/api/v1/mobile/projects/imports"
    ])
    #expect(requests.allSatisfy { ($0.httpMethod ?? "GET") == "GET" && $0.httpBody == nil })
}

@Test func anOlderDesktopRefusesActionsAndImportsWithoutBreakingTheTransport() async throws {
    let transport = try await transport(ActionsAndImportsIO(status: 404))
    for route in [AnnexReadRoute.actionsCatalog, .actionHistory(actionID: "a"), .projectImports] {
        await #expect(throws: AnnexTransportError.rejected(status: 404, code: nil)) { _ = try await transport.read(route) }
    }
}
