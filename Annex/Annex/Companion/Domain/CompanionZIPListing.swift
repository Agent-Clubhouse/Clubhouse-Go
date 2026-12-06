import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// A desktop-supplied central-directory listing. No ZIP bytes are read or extracted on the phone.
nonisolated struct CompanionZIPListing: Sendable {
    struct Entry: Identifiable, Sendable, Equatable {
        let id: Int
        let name: String
        let compressedSize: Int64
        let uncompressedSize: Int64
        let isDirectory: Bool
        /// Decorative indentation only. Dot segments and separators are never normalized or resolved.
        var depth: Int { min(8, max(0, name.split(separator: "/", omittingEmptySubsequences: false).count - (isDirectory ? 2 : 1))) }
    }
    static let maximumEntries = 1000
    static let maximumNameBytes = 1024
    let entries: [Entry]
    let entryCount: Int64
    let truncated: Bool

    init(json: AnnexJSON, capabilityAvailable: Bool, advertisedCaps: AnnexZIPListingCaps? = nil) throws {
        guard capabilityAvailable else { throw AnnexTransportError.unsupportedCapability("ZIP listings") }
        guard json["kind"]?.string == "zip", case .array(let raw)? = json["entries"],
              let count = json["entryCount"]?.integer, count >= 0,
              case .bool(let partial)? = json["truncated"] else { throw AnnexTransportError.malformedResponse }
        guard let caps = try? json["caps"]?.decode(AnnexZIPListingCaps.self), caps.isSupported,
              advertisedCaps.map({ $0 == caps }) ?? true,
              json["text"] == nil, json["base64"] == nil,
              raw.count <= caps.maxEntries, count >= raw.count, count <= caps.maxDirectoryEntries else { throw AnnexTransportError.malformedResponse }
        var entries: [Entry] = []
        var total: Int64 = 0
        for (index, value) in raw.enumerated() {
            guard let name = value["name"]?.string, !name.isEmpty, name.utf8.count <= caps.maxNameBytes,
                  !name.contains("\0"),
                  let compressed = value["compressedSize"]?.integer, compressed >= 0,
                  let uncompressed = value["uncompressedSize"]?.integer, uncompressed >= 0,
                  case .bool(let directory)? = value["isDirectory"] else { throw AnnexTransportError.malformedResponse }
            let sum = total.addingReportingOverflow(uncompressed)
            guard !sum.overflow, sum.partialValue <= caps.maxTotalUncompressedBytes,
                  uncompressed == 0 || compressed > 0 && (uncompressed - 1) / compressed < caps.maxCompressionRatio else { throw AnnexTransportError.malformedResponse }
            total = sum.partialValue
            entries.append(.init(id: index, name: name, compressedSize: compressed, uncompressedSize: uncompressed, isDirectory: directory))
        }
        guard partial ? count > entries.count : count == entries.count else { throw AnnexTransportError.malformedResponse }
        self.entries = entries; entryCount = count; truncated = partial
    }
}

nonisolated enum CompanionMediaPreview {
    struct Payload: Sendable { let bytes: Data; let fileExtension: String }
    /// MIME is an allowlist, not a claim that the OS supports the codec. AVFoundation must confirm playability too.
    static func payload(_ content: CompanionContent) throws -> Payload {
        let audio = ["audio/mpeg": "mp3", "audio/mp4": "m4a", "audio/aac": "aac", "audio/wav": "wav", "audio/ogg": "ogg", "audio/flac": "flac"]
        let video = ["video/mp4": "mp4", "video/webm": "webm", "video/ogg": "ogv"]
        guard !content.tooLarge, !content.truncated, let bytes = content.bytes, !bytes.isEmpty,
              bytes.count <= CompanionContent.maximumPreviewBytes,
              content.size.map({ $0 == bytes.count }) ?? true else {
            throw CompanionContentError.unavailable("Playback needs a complete file within the 8 MiB preview limit. Open it on your computer.")
        }
        let ext = (content.kind == "audio" ? audio : content.kind == "video" ? video : [:])[content.mimeType ?? ""]
        guard let ext else { throw CompanionContentError.unavailable("This media type is not supported on this iPhone.") }
        return .init(bytes: bytes, fileExtension: ext)
    }
}
