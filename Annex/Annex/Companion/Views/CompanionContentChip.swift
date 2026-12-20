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
    @Environment(\.companionEntryViewportVisibility) private var entryViewportVisibility
    @Environment(\.companionSettledLayoutInvalidator) private var settledLayoutInvalidator
    init(reference: CompanionContentReference, presenter: CompanionContentPresenter) {
        self.reference = reference
        self.presenter = presenter
        self.rawReference = CompanionRawPath(reference.id)
    }
    private struct ThumbnailIdentity: Hashable {
        var reference: CompanionRawPath
        var scope: CompanionFileStatScope?
        var dark: Bool
        var revision: Int
        var keyRevision: CompanionHTMLThumbnailState.KeyRevision?
    }
    private struct ThumbnailRequest: Hashable {
        var identity: ThumbnailIdentity
        var visible: Bool
        var ready: Bool
    }
    @State private var htmlIdentity: ThumbnailIdentity?
    @State private var htmlThumbnail: Data?
    @State private var scrollVisible = false
    private var isHTML: Bool { ["html", "htm"].contains((reference.label as NSString).pathExtension.lowercased()) }
    @State private var requested = false
    @State private var loading = false
    private var isHTMLVisible: Bool {
        guard isHTML else { return false }
        return entryViewportVisibility?.isVisible ?? scrollVisible
    }
    private var isLoadingDetails: Bool {
        presenter.hasHoistedDetailsLoader ? presenter.loadingDetailReferences.contains(rawReference) : loading
    }
    private var thumbnailIdentity: ThumbnailIdentity {
        let revision = presenter.htmlTaskRevision(for: reference, dark: colorScheme == .dark)
        return ThumbnailIdentity(reference: rawReference, scope: presenter.statScope, dark: colorScheme == .dark,
                                 revision: revision.revision, keyRevision: revision.keyRevision)
    }
    private var displayedHTMLThumbnail: Data? {
        guard isHTML else { return nil }
        // Keep the geometry of a thumbnail this chip already loaded while visible. Dropping it on
        // viewport exit shrinks history and grows it again on re-entry, cancelling reading gestures.
        if htmlIdentity == thumbnailIdentity, let htmlThumbnail {
            return htmlThumbnail
        }
        // A never-visible chip must stay unloaded even if another chip rendered the same file.
        guard isHTMLVisible else { return nil }
        return presenter.cachedHTMLThumbnail(reference, colorScheme == .dark)
    }
    private var detail: CompanionContentChipDetails? { presenter.rawDetails[rawReference] }
    /// The chip's thumbnail is deliberately still; an animated GIF says so in its label (#1031).
    static func accessibilityLabel(reference: CompanionContentReference, detail: CompanionContentChipDetails?, htmlPreview: Bool) -> String {
        if htmlPreview { return "Preview of \(reference.label)" }
        return reference.label + (detail?.animated == true ? ", Animated GIF" : "")
    }
    private func triggerLoadDetails() {
        if presenter.hasHoistedDetailsLoader {
            presenter.requestLoadDetails(reference)
        } else {
            requested = true
        }
    }
    #if DEBUG
    private func recordChipProbe() {
        let requestedBinding = $requested
        let hoisted = presenter.hasHoistedDetailsLoader
        let requestHoisted = presenter.requestLoadDetails
        let ref = reference
        let loadDetails: (@MainActor () -> Void)? = (detail == nil && !isHTML) ? { @MainActor in
            if hoisted { requestHoisted(ref) } else { requestedBinding.wrappedValue = true }
        } : nil
        CompanionContentChipProbe.record?(reference, { presenter.open(reference) }, loadDetails)
    }
    #endif
    var body: some View {
        #if DEBUG
        recordChipProbe()
        #endif
        let htmlVisible = isHTMLVisible
        let currentThumbnail = displayedHTMLThumbnail
        let loadingDetails = isLoadingDetails
        let identity = thumbnailIdentity
        return HStack(spacing: 8) {
            Button { presenter.open(reference) } label: {
                HStack(spacing: 10) {
                    if let bytes = currentThumbnail ?? detail?.thumbnail, let image = UIImage(data: bytes) {
                        Image(uiImage: image).resizable().scaledToFit().frame(width: currentThumbnail == nil ? 48 : 120, height: currentThumbnail == nil ? 48 : 160)
                            .accessibilityIdentifier("companion-content-thumbnail").accessibilityHidden(true)
                    } else {
                        Image(systemName: reference.id.hasPrefix("image:") ? "photo" : "doc.text")
                            .frame(width: 48, height: 48).accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(reference.label).font(.subheadline).lineLimit(2)
                        Text("\(detail?.type ?? CompanionContentChipDetails.type(for: reference)) • \(detail?.status ?? "Size not loaded")")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true)
                        if currentThumbnail != nil { Text(presenter.computerName).font(.caption).foregroundStyle(.secondary) }
                    }
                }.frame(minHeight: 44).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel(Self.accessibilityLabel(reference: reference, detail: detail, htmlPreview: currentThumbnail != nil))
            .accessibilityValue("\(detail?.type ?? CompanionContentChipDetails.type(for: reference)), \(detail?.status ?? "Size not loaded")")
            .accessibilityHint("Opens the shared file preview")
            .accessibilityIdentifier("companion-content-link")
            if detail == nil && !isHTML {
                Button(action: triggerLoadDetails) {
                    if loadingDetails { ProgressView() } else { Image(systemName: "arrow.down.circle") }
                }
                .frame(minWidth: 44, minHeight: 44).disabled(loadingDetails)
                .accessibilityLabel("Load details for \(reference.label)")
                .accessibilityHint("Fetches a bounded preview from your computer for size and thumbnail")
                .accessibilityIdentifier("companion-content-details")
            } else if !isHTML { Color.clear.frame(width: 44, height: 44).accessibilityHidden(true) }
        }
        .modifier(CompanionChipScrollVisibilityFallback(
            enabled: isHTML && entryViewportVisibility == nil,
            visible: $scrollVisible
        ))
        .task(id: ThumbnailRequest(identity: identity, visible: htmlVisible,
                                   ready: presenter.htmlReady.contains(CompanionHTMLThumbnailState.rawKey(reference.id + ":" + String(colorScheme == .dark))))) {
            if htmlIdentity != identity {
                if htmlThumbnail != nil { settledLayoutInvalidator?.invalidate() }
                htmlThumbnail = nil; htmlIdentity = nil
            }
            // Visibility gates new work, not the lifetime of this chip's matching loaded snapshot.
            guard isHTML, htmlVisible else { return }
            // This mounted chip still owns valid bytes even if the shared bounded cache evicted them.
            if htmlIdentity == identity, htmlThumbnail != nil { return }
            let dark = colorScheme == .dark
            // Seed from cache immediately before awaiting so promoted chips never drop 120x160 -> 48x48 (Refs #1313).
            if let cached = presenter.cachedHTMLThumbnail(reference, dark) {
                htmlIdentity = identity
                htmlThumbnail = cached
            } else {
                if htmlThumbnail != nil { settledLayoutInvalidator?.invalidate() }
                htmlThumbnail = nil
                htmlIdentity = nil
            }
            let bytes = await presenter.loadHTMLThumbnail(reference, dark)
            guard !Task.isCancelled else { return }
            let changed = (htmlThumbnail == nil) != (bytes == nil) || htmlIdentity != identity
            htmlIdentity = identity
            htmlThumbnail = bytes
            if changed { settledLayoutInvalidator?.invalidate() }
        }
        .onChange(of: detail) { _, _ in
            settledLayoutInvalidator?.invalidate()
        }
        .onChange(of: loadingDetails) { _, _ in
            settledLayoutInvalidator?.invalidate()
        }
        .onDisappear { scrollVisible = false; htmlThumbnail = nil; htmlIdentity = nil }
        // Fallback for standalone chip mounts without a hoisted relay loader.
        .task(id: requested) {
            guard requested, !presenter.hasHoistedDetailsLoader else { return }
            loading = true
            settledLayoutInvalidator?.invalidate()
            await presenter.loadDetails(reference)
            loading = false; requested = false
            settledLayoutInvalidator?.invalidate()
        }
    }
}

/// Attaches `.onScrollVisibilityChange` only when a chip is mounted outside a transcript viewport
/// visibility controller (standalone tests/previews). Settled and transcript HTML chips instead
/// observe their per-entry `CompanionEntryVisibilityToken` driven by the outer viewport (Refs #1313).
private struct CompanionChipScrollVisibilityFallback: ViewModifier {
    let enabled: Bool
    @Binding var visible: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        } else {
            content
        }
    }
}
