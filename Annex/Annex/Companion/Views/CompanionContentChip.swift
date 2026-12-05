import SwiftUI
import ImageIO

/// Only metadata and a <=64 KiB thumbnail survive an explicit file read.
struct CompanionContentChipDetails {
    var type: String
    var status: String
    var thumbnail: Data?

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
        return .init(type: content.typeLabel, status: content.sizeLabel, thumbnail: thumbnail)
    }
}

struct CompanionContentChip: View {
    let reference: CompanionContentReference
    let presenter: CompanionContentPresenter
    @Environment(\.colorScheme) private var colorScheme
    @State private var htmlThumbnail: Data?
    @State private var htmlSize: String?
    @State private var visible = false
    private var isHTML: Bool { ["html", "htm"].contains((reference.label as NSString).pathExtension.lowercased()) }
    @State private var requested = false
    @State private var loading = false
    private var detail: CompanionContentChipDetails? { presenter.details[reference.id] }
    var body: some View {
        HStack(spacing: 8) {
            Button { presenter.open(reference) } label: {
                HStack(spacing: 10) {
                    if let bytes = htmlThumbnail ?? detail?.thumbnail, let image = UIImage(data: bytes) {
                        Image(uiImage: image).resizable().scaledToFit().frame(width: htmlThumbnail == nil ? 48 : 120, height: htmlThumbnail == nil ? 48 : 160)
                            .accessibilityIdentifier("companion-content-thumbnail").accessibilityHidden(true)
                    } else {
                        Image(systemName: reference.id.hasPrefix("image:") ? "photo" : "doc.text")
                            .frame(width: 48, height: 48).accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(reference.label).font(.subheadline).lineLimit(2)
                        Text("\(detail?.type ?? CompanionContentChipDetails.type(for: reference)) • \(htmlSize ?? detail?.status ?? "Size not loaded")")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true)
                        if htmlThumbnail != nil { Text(presenter.computerName).font(.caption).foregroundStyle(.secondary) }
                    }
                }.frame(minHeight: 44).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel(htmlThumbnail == nil ? reference.label : "Preview of \(reference.label)")
            .accessibilityValue("\(detail?.type ?? CompanionContentChipDetails.type(for: reference)), \(htmlSize ?? detail?.status ?? "Size not loaded")")
            .accessibilityHint("Opens the shared file preview")
            .accessibilityIdentifier("companion-content-link")
            if detail == nil && !isHTML {
                Button { requested = true } label: {
                    if loading { ProgressView() } else { Image(systemName: "arrow.down.circle") }
                }
                .frame(minWidth: 44, minHeight: 44).disabled(loading)
                .accessibilityLabel("Load details for \(reference.label)")
                .accessibilityHint("Fetches a bounded preview from your desktop for size and thumbnail")
                .accessibilityIdentifier("companion-content-details")
            } else if !isHTML { Color.clear.frame(width: 44, height: 44).accessibilityHidden(true) }
        }
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onChange(of: geometry.frame(in: .global), initial: true) { _, frame in
                        visible = frame.intersects(UIScreen.main.bounds) && !frame.isEmpty
                    }
            }
        }
        .task(id: "\(visible):\(colorScheme):\(reference.id):\(presenter.htmlRevision):\(presenter.htmlReady.contains(reference.id))") {
            guard isHTML, visible else { return }
            htmlThumbnail = nil
            guard let content = await presenter.loadHTML(reference), !Task.isCancelled,
                  !content.truncated, !content.tooLarge, CompanionHTMLPreviewPolicy.isHTML(content),
                  let source = content.text, source.utf8.count <= CompanionHTMLThumbnail.maximumSourceBytes else { return }
            htmlSize = content.sizeLabel
            let bytes = await CompanionHTMLThumbnail.render(path: reference.id, source: source, dark: colorScheme == .dark)
            guard !Task.isCancelled else { return }
            htmlThumbnail = bytes
        }
        .onDisappear { visible = false; htmlThumbnail = nil }
        // No automatic content fetch in the transcript's non-lazy VStack.
        .task(id: requested) {
            guard requested else { return }
            loading = true
            await presenter.loadDetails(reference)
            loading = false; requested = false
        }
    }
}
