import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

nonisolated extension AnnexCertificatePin {
    public func matches(certificateDER: Data) -> Bool {
        Self.digest(certificateDER) == sha256
    }
    public static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Construct only after the user verifies BOTH fingerprints on the desktop or
/// scans an authenticated pairing invitation. Bonjour TXT is never proof of trust.
nonisolated public struct TrustedAnnexHost: Hashable, Codable, Sendable {
    public let endpoint: AnnexEndpoint
    public let hostID: String
    public let certificatePin: AnnexCertificatePin
    public init(endpoint: AnnexEndpoint, verifiedHostID: String, verifiedCertificatePin: AnnexCertificatePin) throws {
        let id = verifiedHostID.lowercased()
        guard AnnexPairingIdentity.isValidFingerprint(id) else {
            throw AnnexTransportError.identityMismatch
        }
        self.endpoint = endpoint
        self.hostID = id
        self.certificatePin = verifiedCertificatePin
    }
    private enum CodingKeys: String, CodingKey { case endpoint, hostID, certificatePin }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(endpoint: c.decode(AnnexEndpoint.self, forKey: .endpoint), verifiedHostID: c.decode(String.self, forKey: .hostID), verifiedCertificatePin: c.decode(AnnexCertificatePin.self, forKey: .certificatePin))
    }
}
