import SwiftUI
import ImageIO

/// Only metadata and a <=64 KiB thumbnail survive an explicit file read.
struct CompanionContentChipDetails: Equatable {
    var type: String
    var status: String
    var thumbnail: Data?
    /// The file is an animated GIF. Its 48 pt chip thumbnail deliberately stays still (#1031); the preview animates.
    var animated = false

    static func type(for reference: CompanionContentReference) -> String {
        switch reference {
        case .image, .localImage: return "Image"
        case .file(let path), .link(let path):
            let path = reference.markdownLineTarget?.reference.label ?? path
            let ext = (path as NSString).pathExtension.uppercased()
            return ext.isEmpty ? "File" : String(ext.prefix(16))
        }
    }
    static func make(_ content: CompanionContent) async -> Self {
        var thumbnail: Data?
        if content.kind == "image", !content.tooLarge, !content.truncated,
           content.mimeType != "image/svg+xml", let bytes = content.bytes,
           bytes.count <= CompanionContent.maximumPreviewBytes {
            thumbnail = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? Int,
                      let height = properties[kCGImagePropertyPixelHeight] as? Int,
                      width > 0, height > 0, width <= 64 * 1024 * 1024 / height,
                      let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 160,
                        kCGImageSourceCreateThumbnailWithTransform: true
                      ] as CFDictionary) else { return nil as Data? }
                let data = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
                CGImageDestinationAddImage(destination, bitmap, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
                guard CGImageDestinationFinalize(destination), data.length <= 64 * 1024 else { return nil }
                return data as Data
            }.value
        }
        let animated = content.kind == "image" && !content.tooLarge && !content.truncated
            && (content.bytes.map(CompanionAnimatedImage.isAnimated) ?? false)
        return .init(type: content.typeLabel, status: content.sizeLabel, thumbnail: thumbnail, animated: animated)
    }
}

#if DEBUG
@MainActor enum CompanionContentChipProbe {
    static var record: (@MainActor (_ reference: CompanionContentReference, _ open: @escaping @MainActor () -> Void, _ loadDetails: (@MainActor () -> Void)?) -> Void)?
}
#endif

struct CompanionContentChip: View {
    let reference: CompanionContentReference
    let presenter: CompanionContentPresenter
    /// Exact UTF-8 byte key of `reference.id` so canonically equal but byte-distinct file paths
    /// (e.g. NFC vs NFD) invalidate SwiftUI's field diff and chip task identity (#1229).
    private let rawReference: CompanionRawPath
    @Environment(\.colorScheme) private var colorScheme
    init(reference: CompanionContentReference, presenter: CompanionContentPresenter) {
        self.reference = reference
        self.presenter = presenter
        self.rawReference = CompanionRawPath(reference.id)
    }
    private struct ThumbnailRequest: Hashable {
        var reference: CompanionRawPath
        var scope: CompanionFileStatScope?
        var visible: Bool
        var dark: Bool
        var revision: Int
        var ready: Bool
    }
    @State private var htmlScope: CompanionFileStatScope?
    @State private var htmlReference: CompanionRawPath?
    @State private var htmlThumbnail: Data?
    @State private var visible = false
    private var isHTML: Bool { ["html", "htm"].contains((reference.label as NSString).pathExtension.lowercased()) }
    @State private var requested = false
    @State private var loading = false
    private var displayedHTMLThumbnail: Data? {
        htmlScope == presenter.statScope && htmlReference == rawReference ? htmlThumbnail : nil
    }
    private var detail: CompanionContentChipDetails? { presenter.rawDetails[rawReference] }
    /// The chip's thumbnail is deliberately still; an animated GIF says so in its label (#1031).
    static func accessibilityLabel(reference: CompanionContentReference, detail: CompanionContentChipDetails?, htmlPreview: Bool) -> String {
        if htmlPreview { return "Preview of \(reference.label)" }
        return reference.label + (detail?.animated == true ? ", Animated GIF" : "")
    }
    #if DEBUG
    private func recordChipProbe() {
        let state = _requested
        let loadDetails: (@MainActor () -> Void)? = (detail == nil && !isHTML) ? { @MainActor in state.wrappedValue = true } : nil
        CompanionContentChipProbe.record?(reference, { presenter.open(reference) }, loadDetails)
    }
    #endif
    var body: some View {
        #if DEBUG
        recordChipProbe()
        #endif
        return HStack(spacing: 8) {
            Button { presenter.open(reference) } label: {
                HStack(spacing: 10) {
                    if let bytes = displayedHTMLThumbnail ?? detail?.thumbnail, let image = UIImage(data: bytes) {
                        Image(uiImage: image).resizable().scaledToFit().frame(width: displayedHTMLThumbnail == nil ? 48 : 120, height: displayedHTMLThumbnail == nil ? 48 : 160)
                            .accessibilityIdentifier("companion-content-thumbnail").accessibilityHidden(true)
                    } else {
                        Image(systemName: reference.id.hasPrefix("image:") ? "photo" : "doc.text")
                            .frame(width: 48, height: 48).accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(reference.label).font(.subheadline).lineLimit(2)
                        Text("\(detail?.type ?? CompanionContentChipDetails.type(for: reference)) • \(detail?.status ?? "Size not loaded")")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true)
                        if displayedHTMLThumbnail != nil { Text(presenter.computerName).font(.caption).foregroundStyle(.secondary) }
                    }
                }.frame(minHeight: 44).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel(Self.accessibilityLabel(reference: reference, detail: detail, htmlPreview: displayedHTMLThumbnail != nil))
            .accessibilityValue("\(detail?.type ?? CompanionContentChipDetails.type(for: reference)), \(detail?.status ?? "Size not loaded")")
            .accessibilityHint("Opens the shared file preview")
            .accessibilityIdentifier("companion-content-link")
            if detail == nil && !isHTML {
                Button { requested = true } label: {
                    if loading { ProgressView() } else { Image(systemName: "arrow.down.circle") }
                }
                .frame(minWidth: 44, minHeight: 44).disabled(loading)
                .accessibilityLabel("Load details for \(reference.label)")
                .accessibilityHint("Fetches a bounded preview from your computer for size and thumbnail")
                .accessibilityIdentifier("companion-content-details")
            } else if !isHTML { Color.clear.frame(width: 44, height: 44).accessibilityHidden(true) }
        }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        .task(id: ThumbnailRequest(reference: rawReference, scope: presenter.statScope, visible: visible,
                                   dark: colorScheme == .dark, revision: presenter.htmlRevision,
                                   ready: presenter.htmlReady.contains(CompanionHTMLThumbnailState.rawKey(reference.id + ":" + String(colorScheme == .dark))))) {
            guard isHTML, visible else { htmlThumbnail = nil; htmlReference = nil; return }
            htmlThumbnail = nil
            htmlReference = nil
            let bytes = await presenter.loadHTMLThumbnail(reference, colorScheme == .dark)
            guard !Task.isCancelled else { return }
            htmlScope = presenter.statScope
            htmlReference = rawReference
            htmlThumbnail = bytes
        }
        .onDisappear { visible = false; htmlThumbnail = nil; htmlReference = nil }
        // Non-HTML detail reads still require the explicit details action.
        .task(id: requested) {
            guard requested else { return }
            loading = true
            await presenter.loadDetails(reference)
            loading = false; requested = false
        }
    }
}
