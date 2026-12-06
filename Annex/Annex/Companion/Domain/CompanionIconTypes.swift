import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Validated v1 metadata; source bytes still require hash, MIME and ImageIO validation.
nonisolated struct CompanionIconMetadata: Hashable, Codable, Sendable {
    let type: String
    let bytes: Int
    let width: Int
    let height: Int
    static let types = ["image/png", "image/jpeg", "image/gif", "image/webp"]
    init?(_ value: AnnexJSON) {
        guard let version = value["version"]?.string, Self.validVersion(version),
              let type = value["type"]?.string, Self.types.contains(type),
              let b = value["bytes"]?.integer, (1...73728).contains(b),
              let w = value["width"]?.integer, (1...256).contains(w),
              let h = value["height"]?.integer, (1...256).contains(h) else { return nil }
        self.type = type; bytes = Int(b); width = Int(w); height = Int(h)
    }
    static func validVersion(_ value: String) -> Bool { value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    static func version(etag: String?) -> String? {
        guard let etag, etag.utf8.count == 66, etag.first == "\"", etag.last == "\"" else { return nil }
        let value = String(etag.dropFirst().dropLast()); return validVersion(value) ? value : nil
    }
}

/// Local identity only. The protocol adapter supplies the opaque version; these are not wire fields.
nonisolated struct CompanionIconReference: Hashable, Codable, Sendable {
    enum Kind: String, Codable, Sendable { case agent, project }
    let host: String
    let kind: Kind
    let id: String
    let version: String
    var metadata: CompanionIconMetadata? = nil

    var identity: Self { var value = self; value.metadata = nil; return value }

}

