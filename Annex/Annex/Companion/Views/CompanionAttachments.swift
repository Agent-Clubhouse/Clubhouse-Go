import SwiftUI
import PhotosUI
import ImageIO
import CryptoKit
import ClubhouseTransport

/// Picks images for the next message. The system photo picker runs out of process, so no library permission is asked.
struct CompanionAttachButton: View {
    let store: CompanionStore
    let target: CompanionTarget
    let limits: CompanionAttachmentLimits
    @State private var selection: [PhotosPickerItem] = []
    @State private var processing = false
    @Environment(\.companionPalette) private var palette

    /// UI tests can't drive the system picker: a preview launch with `--companion-sample-images` adds a generated image per tap.
    /// So does a DEBUG launch with the live suite's test invitation, so a real desktop receives the image.
    static let usesSampleImages = ProcessInfo.processInfo.arguments.contains("--companion-sample-images")
        && (ProcessInfo.processInfo.arguments.contains("--companion-preview") || isLiveTestLaunch)

    private static var isLiveTestLaunch: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["CLUBHOUSE_COMPANION_TEST_INVITATION"] != nil
        #else
        false
        #endif
    }

    private var remaining: Int { max(0, limits.maxCount - (store.attachmentDrafts[target]?.count ?? 0)) }

    var body: some View {
        Group {
            if Self.usesSampleImages {
                Button { Task { await add([CompanionSampleImage.png(index: store.attachmentDrafts[target]?.count ?? 0)]) { $0 } } } label: { icon }
            } else {
                PhotosPicker(selection: $selection, maxSelectionCount: max(1, remaining), selectionBehavior: .ordered,
                             matching: .images, preferredItemEncoding: .current) { icon }
            }
        }
        .buttonStyle(.plain)
        .disabled(remaining == 0 || processing || !store.canSend(target))
        .accessibilityLabel(remaining == 0 ? "Attach images, \(limits.maxCount) already attached" : "Attach images")
        .accessibilityIdentifier("companion-attach")
        .onChange(of: selection) { _, items in
            guard !items.isEmpty else { return }
            selection = []
            Task { await load(items) }
        }
    }

    private var icon: some View {
        Group {
            if processing { ProgressView() } else { Image(systemName: "photo.badge.plus").font(.system(size: 20)) }
        }
        .foregroundStyle(Color(palette.secondaryLabel))
        .frame(width: 36, height: 36)
        // Both PhotosPicker and the preview button use this label as their interaction region.
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }

    private func load(_ items: [PhotosPickerItem]) async {
        guard !store.isDispatcherVoiceLocked(target) else { return }
        await add(Array(items.prefix(remaining))) { try? await $0.loadTransferable(type: Data.self) }
    }

    private func add<Source>(_ sources: [Source], load: @MainActor (Source) async -> Data?) async {
        guard !store.isDispatcherVoiceLocked(target) else { return }
        processing = true
        defer { processing = false }
        let processed = await CompanionImageProcessor.processAll(sources, limits: limits, load: load)
        guard !store.isDispatcherVoiceLocked(target) else { return }
        store.addAttachments(processed.images, to: target)
        if let problem = processed.problem { store.reportAttachmentProblem(problem, target: target) }
    }
}

/// The picked images above the message field, each with a remove button.
struct CompanionAttachmentStrip: View {
    let store: CompanionStore
    let target: CompanionTarget
    @Environment(\.companionPalette) private var palette

    var body: some View {
        if let images = store.attachmentDrafts[target], !images.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Array(images.enumerated()), id: \.element.id) { index, image in
                        ZStack(alignment: .topTrailing) {
                            CompanionImageThumbnail(data: image.bytes.data, bytesBox: image.bytes)
                                .frame(width: 64, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .padding(6)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("Image \(index + 1) of \(images.count)")
                                .accessibilityAddTraits(.isImage)
                                .accessibilityIdentifier("companion-attachment-thumbnail")
                            Button { store.removeAttachment(image.id, from: target) } label: {
                                Image(systemName: "xmark.circle.fill").font(.title3)
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(Color(palette.onTint), Color(palette.tint))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove image \(index + 1)")
                            .accessibilityIdentifier("companion-attachment-remove")
                        }
                    }
                }
                .padding(.horizontal, 4)
            }
            .scrollClipDisabled()
        }
    }
}

/// Images in a user message. Tapping one opens the conversation's preview sheet: the phone's own copy if it has one,
/// otherwise the desktop's when Rich chat content is on. Without either it is a placeholder with the file name.
struct CompanionMessageImages: View {
    let images: [CompanionMessageImage]
    /// Rows of three, right-aligned with your message like the text bubble.
    private var rows: [[CompanionMessageImage]] {
        stride(from: 0, to: images.count, by: 3).map { Array(images[$0..<min($0 + 3, images.count)]) }
    }
    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(rows, id: \.first?.id) { row in
                HStack(spacing: 8) {
                    ForEach(row) { CompanionMessageImageTile(image: $0, siblings: images) }
                }
            }
        }
    }
}

private struct CompanionMessageImageTile: View {
    let image: CompanionMessageImage
    let siblings: [CompanionMessageImage]
    @Environment(\.companionOpenURLRelay) private var relay
    @Environment(\.companionGallerySource) private var source
    @Environment(\.companionContentPresenter) private var presenter
    @Environment(\.companionPalette) private var palette
    @Environment(\.companionSettledLayoutInvalidator) private var settledLayoutInvalidator
    @State private var loaded: (key: LoadTaskID, data: Data, box: CompanionImageBytes?)?
    /// Why the tile isn't showing a normal image, if it isn't (#1031).
    @State private var status: String?

    private struct LoadTaskID: Equatable {
        let id: String
        let mediaRef: String?
        let richContentAvailable: Bool
        let local: CompanionImageBytes?
    }

    private var currentLoadTaskID: LoadTaskID {
        LoadTaskID(id: image.id, mediaRef: image.mediaRef, richContentAvailable: presenter?.richContentAvailable == true, local: image.local)
    }

    private var reference: CompanionContentReference? {
        CompanionImageGallery.attachment(image, richContentAvailable: presenter?.richContentAvailable == true)
    }

    private func open() {
        guard let reference, let presenter else { return }
        let gallery = CompanionImageGallery(opening: reference, confirmed: relay?.attachmentLinks(in: source) ?? [],
            windows: presenter.fileLinkRules.windows, attachments: siblings,
            richContentAvailable: presenter.richContentAvailable, tappedAttachmentID: image.id)
        presenter.open(reference, gallery: gallery)
    }

    private var displayed: (data: Data, box: CompanionImageBytes?)? {
        if let local = image.local { return (local.data, local) }
        if let cached = presenter?.resolvedCachedImage(image) { return cached }
        if let loaded, loaded.key == currentLoadTaskID { return (loaded.data, loaded.box) }
        return nil
    }

    var body: some View {
        #if DEBUG
        let _ = {
            if let probe = CompanionSettledEnvironmentProbe.onSettledImageTile, reference != nil, presenter != nil {
                probe(image.id, open)
            }
        }()
        #endif
        Button(action: open) {
            Group {
                if let item = displayed {
                    CompanionImageThumbnail(
                        data: item.data,
                        bytesBox: item.box,
                        onStatus: { status = $0 }
                    )
                } else { placeholder }
            }
            .frame(width: 96, height: 96)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(reference == nil)
        .accessibilityLabel(image.name.map { "Image, \($0)" } ?? "Image")
        .accessibilityValue(status ?? "")
        .accessibilityHint(reference == nil ? "" : "Opens the image")
        .accessibilityIdentifier("companion-message-image")
        .task(id: currentLoadTaskID) {
            let taskKey = currentLoadTaskID
            if let local = image.local { loaded = (taskKey, local.data, local); return }
            if let cached = presenter?.resolvedCachedImage(image) { loaded = (taskKey, cached.data, cached.box); return }
            loaded = nil
            let fetched = await presenter?.resolvedLoadImage(image)
            // The tile moved to other bytes mid-fetch: never show the stale fetch (#1031 review).
            guard !Task.isCancelled else { return }
            if let fetched { loaded = (taskKey, fetched.data, fetched.box) }
            settledLayoutInvalidator?.invalidate()
        }
        // The store's cache can be cleared at any time, and a load that failed while the desktop was away doesn't run
        // again. Keep whatever is showing, so this tile never falls back to the placeholder.
        .onChange(of: displayed?.box, initial: true) { _, box in
            if let box, loaded?.key != currentLoadTaskID { loaded = (currentLoadTaskID, box.data, box) }
        }
    }

    private var placeholder: some View {
        VStack(spacing: 6) {
            Image(systemName: "photo").font(.title3)
            if let name = image.name { Text(name).font(.caption2).lineLimit(2).multilineTextAlignment(.center) }
        }
        .foregroundStyle(Color(palette.secondaryLabel))
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(palette.fill))
    }
}

/// A small decode of image bytes, made off the main thread at about the size it's shown.
struct CompanionImageThumbnail: View {
    nonisolated static let undecodableDescription = "This image couldn't be shown on this device"
    /// Content-addressed decoded thumbnail cache keyed strictly by `pixelSize:byteCount:sha256Hex`.
    private static let decodedCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 48
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()
    /// Weak pointer-identity table mapping an immutable `CompanionImageBytes` instance to its off-main
    /// SHA-256 hex digest so `@MainActor` `body` can do an O(1) content-addressed cache lookup without
    /// hashing bytes on the main actor or retaining image memory.
    @MainActor private static let digestTable: NSMapTable<CompanionImageBytes, NSString> = {
        NSMapTable(keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: [.strongMemory])
    }()
    let data: Data
    var pixelSize = 300
    /// Optional immutable byte container whose off-main SHA-256 digest can be reused across remounts
    /// (e.g. tail -> settled promotion) without re-hashing on `@MainActor`.
    var bytesBox: CompanionImageBytes? = nil
    /// Reports why the thumbnail isn't a normal image (undecodable, or a too-large GIF shown still); nil otherwise.
    var onStatus: ((String?) -> Void)? = nil
    @State private var image: UIImage?
    @State private var decodedForBox: CompanionImageBytes?
    @State private var failed = false
    @Environment(\.companionPalette) private var palette

    private nonisolated static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).lowercaseHex
    }

    private nonisolated static func contentCacheKey(pixelSize: Int, byteCount: Int, digestHex: String) -> NSString {
        "\(pixelSize):\(byteCount):\(digestHex)" as NSString
    }

    private enum DecodeTaskID: Equatable {
        case boxed(CompanionImageBytes, Int)
        case raw(Data, Int)
    }

    private var decodeTaskID: DecodeTaskID {
        if let bytesBox { return .boxed(bytesBox, pixelSize) }
        return .raw(data, pixelSize)
    }

    private var displayedImage: UIImage? {
        if let bytesBox {
            if decodedForBox === bytesBox, let image { return image }
            if let hex = Self.digestTable.object(forKey: bytesBox) {
                return Self.decodedCache.object(forKey: Self.contentCacheKey(pixelSize: pixelSize, byteCount: data.count, digestHex: hex as String))
            }
            return nil
        }
        return image
    }

    var body: some View {
        Group {
            if let displayed = displayedImage { CompanionDecodedImage(image: displayed, contentMode: .fill) }
            else if failed {
                // Never a silent blank: show that the image couldn't be shown here.
                Image(systemName: "photo.badge.exclamationmark").font(.title3)
                    .foregroundStyle(Color(palette.secondaryLabel))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(palette.fill))
                    .accessibilityLabel(Self.undecodableDescription)
            } else { Color(palette.fill) }
        }
        .task(id: decodeTaskID) {
            if let bytesBox,
               let hex = Self.digestTable.object(forKey: bytesBox),
               let cached = Self.decodedCache.object(forKey: Self.contentCacheKey(pixelSize: pixelSize, byteCount: data.count, digestHex: hex as String)) {
                image = cached
                decodedForBox = bytesBox
                failed = false
                onStatus?(Self.status(for: cached))
                return
            }
            // Clear any image from previous bytes immediately so a replaced tile never keeps stale pixels.
            image = nil
            decodedForBox = nil
            failed = false
            let data = data, size = pixelSize
            let result: (digestHex: String, key: NSString, decoded: UIImage?) = await Task.detached(priority: .userInitiated) {
                let digestHex = Self.sha256Hex(of: data)
                let key = Self.contentCacheKey(pixelSize: size, byteCount: data.count, digestHex: digestHex)
                if let cached = Self.decodedCache.object(forKey: key) {
                    return (digestHex, key, cached)
                }
                return (digestHex, key, Self.decode(data, maxPixelSize: size))
            }.value
            // A newer image replaced this one mid-decode: never show the stale result (#1031).
            guard !Task.isCancelled else { return }
            if let bytesBox {
                Self.digestTable.setObject(result.digestHex as NSString, forKey: bytesBox)
            }
            if let decoded = result.decoded {
                let cost = Int(decoded.size.width * decoded.scale * decoded.size.height * decoded.scale * 4)
                Self.decodedCache.setObject(decoded, forKey: result.key, cost: max(1, cost))
            }
            image = result.decoded
            decodedForBox = bytesBox
            failed = result.decoded == nil
            onStatus?(Self.status(for: result.decoded))
        }
    }

    nonisolated static func status(for image: UIImage?) -> String? {
        guard let image else { return undecodableDescription }
        return image.companionAnimationOmitted ? CompanionAnimationPolicy.omittedDescription : nil
    }

    /// The image-size policy the other image decoders already apply: positive pixel dimensions within 64 megapixels.
    nonisolated static let maximumPixels = 64 * 1024 * 1024

    /// Whether `width` × `height` is within `maximumPixels`, checked without overflow.
    nonisolated static func dimensionsAllowed(width: Int, height: Int, maximumPixels: Int = maximumPixels) -> Bool {
        width > 0 && height > 0 && width <= maximumPixels / height
    }

    /// The first frame, scaled down and turned upright. Reads the declared size first, and decodes only images
    /// within the size policy.
    nonisolated static func downsampled(_ source: CGImageSource, maxPixelSize: Int, maximumPixels: Int = maximumPixels) -> CGImage? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              dimensionsAllowed(width: width, height: height, maximumPixels: maximumPixels) else { return nil }
        return CompanionImageProcessor.thumbnail(source, maxPixelSize: maxPixelSize, cacheImmediately: false)
    }

    nonisolated static func decode(_ data: Data, maxPixelSize: Int) -> UIImage? {
        decode(data, maxPixelSize: maxPixelSize, maximumPixels: maximumPixels)
    }

    nonisolated static func decode(_ data: Data, maxPixelSize: Int, maximumPixels: Int) -> UIImage? {
        // Animated GIFs keep their frames (#1031); everything else stays a single downsampled frame.
        if let animated = CompanionAnimatedImage.decode(data, maxPixelSize: maxPixelSize) { return animated }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = downsampled(source, maxPixelSize: maxPixelSize, maximumPixels: maximumPixels) else { return nil }
        return CompanionAnimatedImage.still(image, from: data)
    }
}

/// Generated images for UI tests and the preview, so they never need the photo library.
enum CompanionSampleImage {
    static func png(index: Int) -> Data {
        let colors: [UIColor] = [.systemTeal, .systemOrange, .systemPurple, .systemGreen, .systemPink]
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400), format: format).pngData { context in
            colors[index % colors.count].setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
            UIColor.white.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 220, y: 120, width: 160, height: 160))
        }
    }
}
