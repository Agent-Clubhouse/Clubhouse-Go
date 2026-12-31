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
                      let bitmap = CompanionImageThumbnail.downsampled(source, maxPixelSize: 160) else { return nil as Data? }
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
    let confirmed: [CompanionContentReference]
    /// Exact UTF-8 byte key of `reference.id` so canonically equal but byte-distinct file paths
    /// (e.g. NFC vs NFD) invalidate SwiftUI's field diff and chip task identity (#1229).
    private let rawReference: CompanionRawPath
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.companionPalette) private var palette
    @Environment(\.companionEntryViewportVisibility) private var entryViewportVisibility
    @Environment(\.companionSettledLayoutInvalidator) private var settledLayoutInvalidator
    init(reference: CompanionContentReference, presenter: CompanionContentPresenter, confirmed: [CompanionContentReference] = []) {
        self.confirmed = confirmed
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
    private var fileSymbol: String {
        switch CompanionContentChipDetails.type(for: reference) {
        case "DB", "SQLITE", "SQLITE3": "cylinder.split.1x2"
        case "HTML", "HTM": "doc.richtext"
        case "Image", "PNG", "JPG", "JPEG", "GIF", "WEBP", "SVG", "HEIC", "TIFF", "BMP": "photo"
        default: "doc.text"
        }
    }
    /// The chip's thumbnail is deliberately still; an animated GIF says so in its label (#1031).
    static func accessibilityLabel(reference: CompanionContentReference, detail: CompanionContentChipDetails?, htmlPreview: Bool) -> String {
        if htmlPreview { return "Preview of \(reference.label)" }
        return reference.label + (detail?.animated == true ? ", Animated GIF" : "")
    }
    private func open() {
        let gallery = CompanionImageGallery(opening: reference, confirmed: confirmed, windows: presenter.fileLinkRules.windows)
        presenter.open(reference, gallery: gallery)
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
        CompanionContentChipProbe.record?(reference, open, loadDetails)
    }
    #endif

    private func thumbnail(_ html: Data?) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        // Match the renderer's 390 × 640 viewport at a 160 pt display height.
        let size = html == nil ? CGSize(width: 48, height: 48) : CGSize(width: 97.5, height: 160)
        return Group {
            if let bytes = html ?? detail?.thumbnail, let image = UIImage(data: bytes) {
                Group {
                    if html != nil {
                        Image(uiImage: image).resizable().scaledToFit()
                    } else {
                        Image(uiImage: image).resizable().scaledToFill()
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .accessibilityIdentifier("companion-content-thumbnail")
            } else {
                Image(systemName: fileSymbol)
                    .font(.system(size: 20))
                    .foregroundStyle(Color(palette.secondaryLabel))
                    .frame(width: 48, height: 48)
            }
        }
        .background(Color(palette.fill))
        .clipShape(shape)
        .overlay { shape.strokeBorder(Color(palette.separator), lineWidth: 0.5) }
        .accessibilityHidden(true)
    }

    private func cardLabel(html: Data?, type: String, status: String) -> some View {
        let path = reference.displayPath
        let accessible = dynamicTypeSize.isAccessibilitySize
        let layout = accessible && html != nil
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            thumbnail(html)
            VStack(alignment: .leading, spacing: 3) {
                Text(path.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(palette.label))
                    .lineLimit(accessible ? nil : 2)
                    .truncationMode(.middle)
                if let directory = path.directory {
                    Text(directory).lineLimit(accessible ? nil : 1).truncationMode(.head)
                }
                Text("\(type) · \(status)").lineLimit(accessible ? nil : 2)
                if html != nil { Text(presenter.computerName) }
            }
            .font(.caption)
            .foregroundStyle(Color(palette.secondaryLabel))
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        #if DEBUG
        recordChipProbe()
        #endif
        let htmlVisible = isHTMLVisible
        let currentThumbnail = displayedHTMLThumbnail
        let loadingDetails = isLoadingDetails
        let identity = thumbnailIdentity
        let type = detail?.type ?? CompanionContentChipDetails.type(for: reference)
        let status = detail?.status ?? "Size not loaded"
        return HStack(spacing: 8) {
            Button(action: open) {
                cardLabel(html: currentThumbnail, type: type, status: status)
            }
            .buttonStyle(CompanionContentCardButtonStyle(palette: palette))
            .accessibilityLabel(Self.accessibilityLabel(reference: reference, detail: detail, htmlPreview: currentThumbnail != nil))
            .accessibilityValue("\(type), \(status)")
            .accessibilityHint("Opens the shared file preview")
            .accessibilityIdentifier("companion-content-link")
            if detail == nil && !isHTML {
                Button(action: triggerLoadDetails) {
                    Group {
                        if loadingDetails { ProgressView() } else { Image(systemName: "arrow.down.circle") }
                    }
                    .font(.system(size: 20))
                    .foregroundStyle(Color(palette.tint))
                    .frame(width: 44, height: 44)
                    .companionDuoHitTarget()
                }
                .buttonStyle(CompanionContentCardButtonStyle(palette: palette))
                .disabled(loadingDetails)
                .accessibilityLabel("Load details for \(reference.label)")
                .accessibilityHint("Fetches a bounded preview from your computer for size and thumbnail")
                .accessibilityIdentifier("companion-content-details")
            }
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
            // Seed from cache immediately before awaiting so promoted chips retain the 160 pt thumbnail (Refs #1313).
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

private struct CompanionContentCardButtonStyle: ButtonStyle {
    let palette: CompanionPalette

    func makeBody(configuration: Configuration) -> some View {
        let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        configuration.label
            .background(Color(palette.card))
            .overlay {
                cardShape.fill(Color(palette.label).opacity(configuration.isPressed ? 0.08 : 0))
                    .allowsHitTesting(false)
            }
            .clipShape(cardShape)
            .overlay { cardShape.strokeBorder(Color(palette.separator), lineWidth: 0.5).allowsHitTesting(false) }
            .contentShape(cardShape)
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
