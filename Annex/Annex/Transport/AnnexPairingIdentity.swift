import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

nonisolated public struct AnnexPairingIdentity {
    /// Ephemeral by default. Applications may supply a separately approved key.
    private let privateKey: Curve25519.Signing.PrivateKey
    public init() { privateKey = Curve25519.Signing.PrivateKey() }
    public init(privateKeyData: Data) throws { privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyData) }
    private static let spkiPrefix = Data([0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00])
    var privateKeyData: Data { privateKey.rawRepresentation }
    public var publicKeyBase64: String { (Self.spkiPrefix + privateKey.publicKey.rawRepresentation).base64EncodedString() }
    private static let fingerprintByteCount = 16
    static func isValidFingerprint(_ value: String) -> Bool {
        let bytes = value.split(separator: ":", omittingEmptySubsequences: false)
        return bytes.count == fingerprintByteCount && bytes.allSatisfy { $0.count == 2 && $0.allSatisfy { $0.isASCII && $0.isHexDigit } }
    }
    public static func fingerprint(publicKeyBase64: String) throws -> String {
        guard let bytes = Data(base64Encoded: publicKeyBase64), bytes.count == 44,
              bytes.prefix(12) == spkiPrefix else { throw AnnexTransportError.identityMismatch }
        return SHA256.hash(data: bytes).prefix(fingerprintByteCount).map { String(format: "%02x", $0) }.joined(separator: ":")
    }
}

#if canImport(CryptoKit)
nonisolated extension AnnexPairingIdentity: Sendable {}
#else
// swift-crypto 3.10.0 wraps an immutable OpenSSL key value without declaring Sendable;
// AnnexPairingIdentity stores only immutable state and never mutates privateKey after init.
nonisolated extension AnnexPairingIdentity: @unchecked Sendable {}
#endif
