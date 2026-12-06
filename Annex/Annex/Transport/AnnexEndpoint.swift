import Foundation
import CryptoKit

nonisolated extension AnnexCertificatePin {
    public func matches(certificateDER: Data) -> Bool {
        Self.digest(certificateDER) == sha256
    }
    public static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
