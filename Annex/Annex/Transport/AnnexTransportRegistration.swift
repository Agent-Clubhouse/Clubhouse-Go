import Foundation
import CryptoKit

extension AnnexTransportRegistry {
    public struct Registration: Sendable {
        /// Stable across snapshot copies; a replacement transport gets a new identity.
        public let transportID = UUID()
        var invitationID: UUID? = nil
        var invitationApproved = false
        /// Opaque scope for local content permissions. Nil for unproven/session-only pairings; never a credential.
        public var contentPermissionScope: String? = nil
        /// The client identity object this registration's transport presents. Local and in memory only;
        /// compared by reference, never read out, exported or logged.
        var clientIdentity: AnnexClientIdentity? = nil
        /// Local, in-memory identity of one pairing incarnation. Pairing, restoring or adding a network
        /// member mints a new one; `relocate` (a route-only move under the same trust, identity and
        /// credential) keeps it. Never sent, persisted, logged or derived from a credential.
        public internal(set) var pairingIncarnation = UUID()
        public let host: TrustedAnnexHost
        public let alias: String
        public let transport: any AnnexTransporting

        /// True only when the local records prove this registration continues `previous`'s pairing:
        /// the same host ID, certificate pin, client identity object and pairing incarnation. Only the
        /// route may differ. Anything missing or uncertain is not a continuation (fail closed).
        public func continuesPairing(of previous: Registration) -> Bool {
            guard let clientIdentity, let previousIdentity = previous.clientIdentity else { return false }
            return host.hostID == previous.host.hostID && host.certificatePin == previous.host.certificatePin
                && clientIdentity === previousIdentity && pairingIncarnation == previous.pairingIncarnation
        }
    }

    nonisolated static func contentPermissionScope(host: TrustedAnnexHost, network: AnnexNetworkState?) -> String? {
        guard let network, !network.pairing.id.isEmpty,
              let server = network.member.flatMap({ member in member.pairingId.map { AnnexNetworkPairing(id: $0, joinedAt: member.joinedAt) } }) ?? network.serverPairing,
              !server.id.isEmpty, AnnexNetworkRemoval.date(network.pairing.joinedAt) != nil, AnnexNetworkRemoval.date(server.joinedAt) != nil else { return nil }
        let fields = ["content-scope-v1", host.hostID, host.certificatePin.sha256, network.pairing.id, network.pairing.joinedAt, server.id, server.joinedAt]
        let data = Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
