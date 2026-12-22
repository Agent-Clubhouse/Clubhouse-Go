import Foundation
import Testing
@testable import ClubhouseTransport

private actor ManagedHooksIO: AnnexIO {
    private(set) var requests: [URLRequest] = []
    private(set) var limits: [Int] = []
    private let response: AnnexHTTPResponse?
    init(_ response: AnnexHTTPResponse?) { self.response = response }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        requests.append(request)
        guard let response else { throw URLError(.cannotConnectToHost) }
        return response
    }
    func perform(_ request: URLRequest, maximumBytes: Int) throws -> AnnexHTTPResponse {
        limits.append(maximumBytes)
        return try perform(request)
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
}

@Suite struct ManagedHooksRouteTests {
    private func transport(_ io: ManagedHooksIO) async throws -> AnnexTransport {
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
                                       verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
        let credentials = MemoryAnnexCredentialStore()
        await credentials.save(try AnnexCredential(bearerToken: "fake-token"), for: host.hostID)
        return AnnexTransport(host: host, credentials: credentials, io: io)
    }

    @Test func postsTheBodyOnceToTheAgentsRouteAndReturnsRefusalsWhole() async throws {
        let io = ManagedHooksIO(.init(status: 409, data: Data(#"{"error":"managed_hooks_unavailable"}"#.utf8)))
        let body = Data(#"{"version":1,"action":"status"}"#.utf8)
        let response = try await transport(io).managedHooks(projectID: "a/b", agentID: "agent 1", body: body)
        #expect(response.status == 409)
        let request = try #require(await io.requests.first)
        #expect(await io.requests.count == 1)
        #expect(await io.limits == [131_072])
        #expect(request.httpMethod == "POST" && request.httpBody == body)
        #expect(request.url?.path(percentEncoded: true) == "/api/v1/projects/a%2Fb/agents/agent%201/managed-hooks")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fake-token")
    }

    @Test func anOversizedBodyIsNotSentAndAFailedConnectionIsKnownUnsent() async throws {
        let io = ManagedHooksIO(nil)
        let transport = try await transport(io)
        await #expect(throws: AnnexTransportError.commandTooLarge) {
            try await transport.managedHooks(projectID: "project", agentID: "agent", body: Data(count: 4097))
        }
        #expect(await io.requests.isEmpty)
        await #expect(throws: AnnexTransportError.commandNotSent) {
            try await transport.managedHooks(projectID: "project", agentID: "agent", body: Data())
        }
    }
}
