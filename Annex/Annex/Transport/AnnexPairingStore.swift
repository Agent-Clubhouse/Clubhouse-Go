import Foundation
import Security

/// Full pairing is one atomic Keychain item: host trust, client identity and
/// bearer credential cannot be restored from mismatched partial writes.
nonisolated public struct AnnexSavedPairing: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let host: TrustedAnnexHost
    public let alias: String
    /// Other addresses the same desktop answers on (home Wi-Fi, Tailscale), best first.
    public let routes: [AnnexEndpoint]
    public var network: AnnexNetworkState?
    struct Invitation: Codable, Sendable, Equatable {
        let id: UUID
        var approved: Bool
    }
    var invitation: Invitation?
    var isApproved: Bool { invitation?.approved ?? true }
    let identity: AnnexClientIdentity
    let credential: AnnexCredential
    public var description: String { "AnnexSavedPairing(<redacted>)" }
    public var debugDescription: String { description }
    init(host: TrustedAnnexHost, alias: String, routes: [AnnexEndpoint] = [], identity: AnnexClientIdentity, credential: AnnexCredential, network: AnnexNetworkState? = nil, invitation: Invitation? = nil) {
        self.host = host; self.alias = alias; self.routes = routes; self.identity = identity; self.credential = credential; self.network = network; self.invitation = invitation
    }
    /// The same record with only its other addresses changed.
    func replacingRoutes(_ routes: [AnnexEndpoint]) -> Self {
        .init(host: host, alias: alias, routes: routes, identity: identity, credential: credential, network: network, invitation: invitation)
    }
    private struct Archive: Codable {
        let version: Int
        let host: TrustedAnnexHost
        let alias: String
        let identity: AnnexClientIdentity.Archive
        let bearerToken: String
        /// Absent in pairings saved before routes existed.
        let routes: [AnnexEndpoint]?
        let network: AnnexNetworkState?
        let invitation: Invitation?
    }
    func encoded() throws -> Data {
        try JSONEncoder().encode(Archive(version: 1, host: host, alias: alias, identity: identity.archive(), bearerToken: credential.bearerToken, routes: routes, network: network, invitation: invitation))
    }
    static func decode(_ data: Data) throws -> AnnexSavedPairing {
        let value = try JSONDecoder().decode(Archive.self, from: data)
        guard value.version == 1 else { throw AnnexTransportError.malformedResponse }
        return try AnnexSavedPairing(host: value.host, alias: value.alias, routes: value.routes ?? [], identity: AnnexClientIdentity.restore(value.identity), credential: AnnexCredential(bearerToken: value.bearerToken), network: value.network, invitation: value.invitation)
    }
}

nonisolated public protocol AnnexPairingStore: Sendable {
    func loadAll() async throws -> [AnnexSavedPairing]
    /// One computer's record, or nil. Stores that can read a single record should not decode the others.
    func load(hostID: String) async throws -> AnnexSavedPairing?
    func save(_ pairing: AnnexSavedPairing) async throws
    func remove(hostID: String) async throws
}
nonisolated public extension AnnexPairingStore {
    func load(hostID: String) async throws -> AnnexSavedPairing? {
        try await loadAll().first { $0.host.hostID == hostID }
    }
}

/// Instantiating this type performs no writes. save is called only after the
/// user explicitly chooses persistent pairing. Tests never use this store.
public actor KeychainAnnexPairingStore: AnnexPairingStore {
    private let service: String
    public init(service: String = "com.agentclubhouse.go.pairings.v1") { self.service = service }
    private func query(hostID: String? = nil) -> [String: Any] {
        var value: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrSynchronizable as String: false]
        if let hostID { value[kSecAttrAccount as String] = hostID }
        return value
    }
    public func loadAll() throws -> [AnnexSavedPairing] {
        var q = query()
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let records = result as? [Data] else { throw AnnexTransportError.persistenceFailed(status) }
        // Surface corrupt data rather than silently resetting identity and pairing.
        return try records.map(AnnexSavedPairing.decode)
    }
    public func load(hostID: String) throws -> AnnexSavedPairing? {
        var q = query(hostID: hostID)
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let record = result as? Data else { throw AnnexTransportError.persistenceFailed(status) }
        return try AnnexSavedPairing.decode(record)
    }
    public func save(_ pairing: AnnexSavedPairing) throws {
        let q = query(hostID: pairing.host.hostID)
        let values: [String: Any] = [kSecValueData as String: try pairing.encoded(),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(q as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            let added = SecItemAdd(q.merging(values) { _, new in new } as CFDictionary, nil)
            guard added == errSecSuccess else { throw AnnexTransportError.persistenceFailed(added) }
        } else if status != errSecSuccess { throw AnnexTransportError.persistenceFailed(status) }
    }
    public func remove(hostID: String) throws {
        let status = SecItemDelete(query(hostID: hostID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AnnexTransportError.persistenceFailed(status) }
    }
}
