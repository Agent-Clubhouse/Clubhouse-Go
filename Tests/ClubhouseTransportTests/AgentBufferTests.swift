import Foundation
import Testing
@testable import ClubhouseTransport

private actor BufferIO: AnnexIO {
    var requests: [URLRequest] = []
    var limits: [Int] = []
    let response: AnnexHTTPResponse
    init(_ response: AnnexHTTPResponse) { self.response = response }
    func perform(_ request: URLRequest) -> AnnexHTTPResponse { requests.append(request); return response }
    func perform(_ request: URLRequest, maximumBytes: Int) throws -> AnnexHTTPResponse {
        requests.append(request); limits.append(maximumBytes)
        guard response.data.count <= maximumBytes else { throw AnnexTransportError.responseTooLarge }
        return response
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
}

@Suite struct AgentBufferTests {
    @Test func bufferUsesBoundedPinnedReadAndPreservesSnapshotHeaders() async throws {
        var response = AnnexHTTPResponse(status: 200, data: Data("Sample terminal\r\n".utf8), contentType: "text/plain; charset=utf-8")
        response.outputSequence = 17; response.ptyColumns = 100; response.ptyRows = 30
        let io = BufferIO(response)
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
                                       verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
        let credentials = MemoryAnnexCredentialStore()
        await credentials.save(try AnnexCredential(bearerToken: "sample-token"), for: host.hostID)
        let transport = AnnexTransport(host: host, credentials: credentials, io: io)
        let buffer = try await transport.agentBuffer(agentID: "agent/id")
        #expect(buffer.text == "Sample terminal\r\n" && buffer.sequence == 17)
        #expect(buffer.cols == 100 && buffer.rows == 30)
        #expect(await io.limits == [AnnexAgentBuffer.maximumBytes])
        let request = try #require(await io.requests.first)
        #expect(request.httpMethod == "GET" || request.httpMethod == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sample-token")
        let url = try #require(request.url)
        #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath == "/api/v1/agents/agent%2Fid/buffer")
    }

    @Test func malformedAndOversizedBuffersNeverBecomeAnEmptyScreen() {
        #expect(throws: AnnexTransportError.responseTooLarge) {
            try AnnexAgentBuffer(response: .init(status: 200, data: Data(repeating: 65, count: AnnexAgentBuffer.maximumBytes + 1), contentType: "text/plain"))
        }
        #expect(throws: AnnexTransportError.malformedResponse) {
            try AnnexAgentBuffer(response: .init(status: 200, data: Data([0xff]), contentType: "text/plain"))
        }
        #expect(throws: AnnexTransportError.malformedResponse) {
            try AnnexAgentBuffer(response: .init(status: 200, data: Data("{}".utf8), contentType: "application/json"))
        }
    }

    @Test func absentOrInvalidDimensionsCannotAllocateAnUnboundedScreen() throws {
        var response = AnnexHTTPResponse(status: 200, data: Data(), contentType: "text/plain")
        response.ptyColumns = Int.max; response.ptyRows = -1; response.outputSequence = -1
        let value = try AnnexAgentBuffer(response: response)
        #expect(value.text.isEmpty && value.cols == nil && value.rows == nil && value.sequence == nil)
    }
}
