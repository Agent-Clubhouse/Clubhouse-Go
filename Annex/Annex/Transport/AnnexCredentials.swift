import Foundation

/// Redacted by default, including debugger descriptions. Never put tokens in URLs.
nonisolated public struct AnnexCredential: Sendable, CustomStringConvertible, CustomDebugStringConvertible, Equatable {
    let bearerToken: String
    public init(bearerToken: String) throws {
        guard !bearerToken.isEmpty, bearerToken.count <= 8192,
              !bearerToken.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            throw AnnexTransportError.credentialMissing
        }
        self.bearerToken = bearerToken
    }
    public var description: String { "AnnexCredential(<redacted>)" }
    public var debugDescription: String { description }
}

nonisolated public protocol AnnexCredentialStore: Sendable {
    func credential(for hostID: String) async throws -> AnnexCredential?
    func save(_ credential: AnnexCredential, for hostID: String) async throws
    func remove(for hostID: String) async throws
}

/// Default test/development store. No real credentials are generated or persisted.
public actor MemoryAnnexCredentialStore: AnnexCredentialStore {
    private var values: [String: AnnexCredential] = [:]
    public init() {}
    public func credential(for hostID: String) -> AnnexCredential? { values[hostID] }
    public func save(_ credential: AnnexCredential, for hostID: String) { values[hostID] = credential }
    public func remove(for hostID: String) { values.removeValue(forKey: hostID) }
}
