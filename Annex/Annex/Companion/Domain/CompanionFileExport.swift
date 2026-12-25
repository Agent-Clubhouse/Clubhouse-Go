import Foundation
import UniformTypeIdentifiers

/// A snapshot of a complete local payload. Never resolve a desktop name as a URL.
struct CompanionFileExport: Identifiable, Sendable {
    static let supportedContentTypes: [UTType] = Array(Set(
        CompanionArtifactExport.supportedContentTypes + [
            .data, .plainText, .pdf, .svg, .image, .audio, .movie, .archive, .json,
            .commaSeparatedText, .tabSeparatedText, .html, .sourceCode
        ]
    )).sorted { $0.identifier < $1.identifier }

    let id = UUID()
    let bytes: Data
    let contentType: UTType
    let filename: String

    /// SwiftUI needs a literal writable type. Share keeps the more specific type,
    /// and the save fallback changes neither the suggested filename nor the bytes.
    var saveContentType: UTType { Self.saveContentType(for: contentType) }

    static func saveContentType(for type: UTType) -> UTType {
        if supportedContentTypes.contains(type) { return type }
        return type.conforms(to: .text) ? .plainText : .data
    }

    nonisolated static func failureMessage(_ error: Error?) -> String? {
        guard let error = error as NSError? else { return nil }
        if error.domain == NSCocoaErrorDomain, error.code == NSUserCancelledError { return nil }
        return error.localizedDescription
    }

    init(content: CompanionContent) throws {
        guard !content.tooLarge, !content.truncated, content.folder == nil, content.kind != "folder",
              (content.size ?? 0) <= CompanionContent.maximumPreviewBytes,
              (content.bytes?.count ?? 0) <= CompanionContent.maximumPreviewBytes else {
            throw CompanionContentError.unavailable("Use a complete file up to 8 MiB to preview, save or share.")
        }
        if let data = content.bytes, let size = content.size, size >= 0, data.count != size {
            throw CompanionContentError.unavailable("The loaded bytes don't match the file size. Open it on your computer.")
        }

        switch content.kind {
        case "pdf", "image":
            let artifact = try CompanionArtifactExport(content: content)
            // The existing exporter uses the desktop kind for PDFs. Also check the header here.
            guard artifact.contentType != .pdf || artifact.bytes.starts(with: "%PDF-".utf8) else {
                throw CompanionContentError.unavailable("This file doesn't have a PDF header.")
            }
            bytes = artifact.bytes
            contentType = artifact.contentType
            filename = Self.safeName(artifact.filename)
        case "audio", "video":
            let media = try CompanionMediaPreview.payload(content)
            bytes = media.bytes
            let base: UTType = content.kind == "audio" ? .audio : .movie
            contentType = Self.type(for: media.fileExtension, conformingTo: base) ?? base
            filename = Self.safeName(content.name, replacingExtension: media.fileExtension)
        default:
            let name = Self.safeName(content.name)
            let ext = (name as NSString).pathExtension.lowercased()
            let inferred = Self.type(for: ext, conformingTo: .data) ?? .data
            let type: UTType
            if let text = content.text, content.kind == "text" || content.bytes == nil {
                guard !text.isEmpty, text.utf8.count <= CompanionContent.maximumPreviewBytes else {
                    throw CompanionContentError.unavailable("Use a nonempty text file up to 8 MiB to preview, save or share.")
                }
                bytes = Data(text.utf8)
                type = Self.textType(for: ext, mimeType: content.mimeType)
            } else {
                guard let data = content.bytes, !data.isEmpty else {
                    throw CompanionContentError.unavailable("This file's contents aren't available. Open it on your computer.")
                }
                bytes = data
                type = inferred
            }

            // Quick Look uses the URL extension independently of the share type. Never
            // let an unverified filename or MIME claim opt a payload into an image viewer.
            if inferred.conforms(to: .image) || inferred == .svg {
                let candidate = CompanionContent(kind: "image", name: name, bytes: bytes)
                if let verified = try? CompanionArtifactExport(content: candidate) {
                    contentType = verified.contentType
                    filename = Self.safeName(verified.filename)
                    return
                }
            } else if inferred != .pdf || bytes.starts(with: "%PDF-".utf8) {
                contentType = type
                filename = name
                return
            }
            contentType = .data
            filename = Self.safeName(name, replacingExtension: "bin")
        }
    }

    private static func type(for ext: String, conformingTo base: UTType) -> UTType? {
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext, conformingTo: base),
              !type.isDynamic else { return nil }
        return type
    }

    private static func textType(for ext: String, mimeType: String?) -> UTType {
        switch ext {
        case "json": return .json
        case "csv": return .commaSeparatedText
        case "tsv": return .tabSeparatedText
        case "htm", "html": return .html
        default:
            if let type = type(for: ext, conformingTo: .text) { return type }
            if let mimeType, let type = UTType(mimeType: mimeType, conformingTo: .text), !type.isDynamic {
                return type
            }
            return .plainText
        }
    }

    /// Filter scalars so a separator joined to a combining mark cannot survive as part of a grapheme.
    private static func safeName(_ raw: String, replacingExtension replacement: String? = nil) -> String {
        let forbidden = CharacterSet.controlCharacters.union(.illegalCharacters)
            .union(.newlines).union(CharacterSet(charactersIn: "/\\:"))
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))
        let leaf = raw.replacingOccurrences(of: "\\", with: "/").components(separatedBy: "/").last ?? ""
        var clean = ""
        for scalar in leaf.unicodeScalars where !forbidden.contains(scalar) {
            if scalar == ".", clean.unicodeScalars.last == "." { continue }
            clean.unicodeScalars.append(scalar)
        }
        let component = clean.trimmingCharacters(in: trim) as NSString
        let ext = replacement ?? component.pathExtension
        var stem = ""
        for character in component.deletingPathExtension {
            guard stem.utf8.count + character.utf8.count <= 180 else { break }
            stem.append(character)
        }
        stem = stem.trimmingCharacters(in: trim)
        if stem.isEmpty { stem = "file" }
        // Leave room for the extension within a single filesystem component.
        guard !ext.isEmpty, ext.utf8.count <= 64 else { return stem }
        return stem + "." + ext
    }
}
