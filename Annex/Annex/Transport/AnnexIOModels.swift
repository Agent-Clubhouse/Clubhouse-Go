import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

nonisolated public struct AnnexHTTPResponse: Sendable {
    public let status: Int
    public let data: Data
    /// Seconds from a `Retry-After` header, when the host sends one (429s).
    public let retryAfter: Int?
    public let contentType: String?
    public let etag: String?
    public var outputSequence: Int64? = nil
    public var ptyColumns: Int? = nil
    public var ptyRows: Int? = nil
    public var serverClient: AnnexPeerClientInfo? = nil
    public init(status: Int, data: Data, retryAfter: Int? = nil, contentType: String? = nil, etag: String? = nil) { self.status = status; self.data = data; self.retryAfter = retryAfter; self.contentType = contentType; self.etag = etag }
}

nonisolated public protocol AnnexWebSocket: Sendable {
    func receive() async throws -> Data
    func send(_ data: Data) async throws
    /// The heartbeat. No pong within 10 s fails it and closes the socket.
    func ping() async throws
    /// Fails with `URLError(.timedOut)` when no pong arrives within `timeout`. The socket stays open: the caller decides.
    func ping(timeout: Duration) async throws
    func close() async
}
nonisolated public extension AnnexWebSocket {
    /// For sockets with one fixed deadline, such as test doubles.
    func ping(timeout: Duration) async throws { try await ping() }
}

/// Injection boundary for deterministic protocol tests. Implementations MUST
/// honor TrustedAnnexHost before sending any credential or application bytes.
nonisolated public protocol AnnexIO: Sendable {
    func performArtifactAsset(_ request: URLRequest, maximumBytes: Int) async throws -> AnnexHTTPResponse
    func performFullEvent(_ request: URLRequest, maximumBytes: Int) async throws -> AnnexHTTPResponse
    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse
    func openWebSocket(_ request: URLRequest) async throws -> any AnnexWebSocket
    func perform(_ request: URLRequest, maximumBytes: Int) async throws -> AnnexHTTPResponse
    /// Explicit admission for streaming-bounded content; the generic bounded convenience is insufficient.
    func performContent(_ request: URLRequest, maximumBytes: Int) async throws -> AnnexHTTPResponse
}

nonisolated public extension AnnexIO {
    func performArtifactAsset(_ request: URLRequest, maximumBytes: Int) async throws -> AnnexHTTPResponse {
        try await perform(request, maximumBytes: min(AnnexAgentArtifact.caps.snapshotBytes, maximumBytes))
    }
    func performContent(_ request: URLRequest, maximumBytes: Int) async throws -> AnnexHTTPResponse {
        throw AnnexTransportError.unsupportedCapability("streaming-bounded-content")
    }
    func performFullEvent(_ request: URLRequest, maximumBytes: Int) async throws -> AnnexHTTPResponse {
        try await perform(request, maximumBytes: min(AnnexFullEvent.maximumBytes, maximumBytes))
    }
    func perform(_ request: URLRequest, maximumBytes: Int) async throws -> AnnexHTTPResponse {
        let result = try await perform(request)
        guard result.data.count <= maximumBytes else { throw AnnexTransportError.responseTooLarge }
        return result
    }
}
