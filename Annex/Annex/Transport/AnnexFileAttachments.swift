import Foundation

/// Shared with the extension. Provider names are display metadata, never local paths.
nonisolated public enum AnnexAttachmentFilename {
    public static let maximumBytes = 20_971_520
    private static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    private static let forbidden = CharacterSet.controlCharacters.union(.newlines)
        .union(CharacterSet(charactersIn: "/\\:*?\"<>|\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}"))

    public static func sanitized(_ name: String) -> String {
        let leaf = name.replacingOccurrences(of: "\\", with: "/").components(separatedBy: "/").last ?? ""
        let safe = leaf.components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        guard !safe.isEmpty else { return "Attachment" }
        // Keep a short extension and truncate at a Unicode scalar boundary, before percent encoding.
        let ext = (safe as NSString).pathExtension
        let suffix = !ext.isEmpty && ext.utf8.count <= 24 ? "." + ext : ""
        var budget = 512 - encode(suffix).utf8.count
        var result = ""
        for scalar in safe.dropLast(suffix.count).unicodeScalars {
            budget -= unreserved.contains(scalar) ? 1 : 3 * scalar.utf8.count
            if budget < 0 { break }
            result.unicodeScalars.append(scalar)
        }
        return result + suffix
    }

    public static func header(_ name: String) -> String { encode(sanitized(name)) }

    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "Attachment"
    }
}

#if !SHARE_EXTENSION
extension AnnexCapabilities {
    nonisolated public struct FileAttachments: Decodable, Sendable, Equatable {
        public let version: Int
        public let maxFileBytes: Int
        public var isUsable: Bool { version == 1 && maxFileBytes > 0 }
        public var byteLimit: Int { min(maxFileBytes, AnnexAttachmentFilename.maximumBytes) }
    }
}

nonisolated public struct AnnexFileAttachmentUpload: Decodable, Sendable, Equatable {
    public let version: Int
    public let attachmentId: String
    public let kind: String
    public let name: String
    public let mimeType: String
    public let bytes: Int

    static func validated(_ data: Data, byteCount: Int) throws -> Self {
        guard let result = try? JSONDecoder().decode(Self.self, from: data),
              result.version == 1, result.kind == "file", result.bytes == byteCount,
              result.mimeType == "application/octet-stream", !result.name.isEmpty,
              !result.attachmentId.isEmpty, result.attachmentId.utf8.count <= 128,
              result.attachmentId.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw AnnexTransportError.malformedResponse
        }
        return result
    }
}
#endif
