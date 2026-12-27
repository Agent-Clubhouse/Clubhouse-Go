import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Header metadata read from encoded image bytes without decoding full pixel buffers.
nonisolated struct CompanionImageMetadata: Equatable, Sendable {
    let pixelWidth: Int
    let pixelHeight: Int
    let hasAlpha: Bool
    let isAnimated: Bool
    let formatLabel: String?

    var pixelSize: CGSize {
        CGSize(width: pixelWidth, height: pixelHeight)
    }

    var dimensionsLabel: String {
        "\(pixelWidth) × \(pixelHeight)"
    }

    /// Reads oriented pixel dimensions, alpha presence, animation status, and format label from ImageIO headers.
    static func extract(from data: Data) -> CompanionImageMetadata? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = properties[kCGImagePropertyPixelWidth] as? Int,
              let rawHeight = properties[kCGImagePropertyPixelHeight] as? Int,
              rawWidth > 0, rawHeight > 0 else {
            return nil
        }

        let orientation = Self.orientation(from: properties)
        let swapsAxes = (5...8).contains(orientation)
        let pixelWidth = swapsAxes ? rawHeight : rawWidth
        let pixelHeight = swapsAxes ? rawWidth : rawHeight
        let hasAlpha = (properties[kCGImagePropertyHasAlpha] as? Bool) ?? false

        let typeIdentifier = CGImageSourceGetType(source) as String?
        let utType = typeIdentifier.flatMap(UTType.init)
        let frameCount = CGImageSourceGetCount(source)
        let isAnimated = frameCount > 1 && Self.supportsMultiFrameAnimation(utType)
        let formatLabel = Self.formatLabel(for: utType)

        return CompanionImageMetadata(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            hasAlpha: hasAlpha,
            isAnimated: isAnimated,
            formatLabel: formatLabel
        )
    }

    private static func orientation(from properties: [CFString: Any]) -> Int {
        if let topLevel = properties[kCGImagePropertyOrientation] as? Int {
            return topLevel
        }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let tiffOrientation = tiff[kCGImagePropertyTIFFOrientation] as? Int {
            return tiffOrientation
        }
        return 1
    }

    private static func supportsMultiFrameAnimation(_ type: UTType?) -> Bool {
        guard let type else { return false }
        return type.conforms(to: .gif) || type.conforms(to: .webP) || type.conforms(to: .png)
    }

    private static func formatLabel(for type: UTType?) -> String? {
        guard let type else { return nil }
        if type.conforms(to: .png) { return "PNG" }
        if type.conforms(to: .jpeg) { return "JPEG" }
        if type.conforms(to: .gif) { return "GIF" }
        if type.conforms(to: .webP) { return "WebP" }
        if type.conforms(to: .heic) { return "HEIC" }
        if type.conforms(to: .heif) { return "HEIF" }
        if type.conforms(to: .tiff) { return "TIFF" }
        if type.conforms(to: .bmp) { return "BMP" }
        if type.conforms(to: .ico) { return "ICO" }
        return type.preferredFilenameExtension?.uppercased()
    }
}

/// Pure geometry, zoom bounds, double-tap targeting, centering, and header formatting for the image viewer.
nonisolated enum CompanionImageZoomMath {
    static let minimumZoomScale: Double = 1.0
    static let baseMaximumZoomScale: Double = 8.0
    static let upperMaximumZoomScale: Double = 20.0
    static let doubleTapZoomScale: Double = 3.0
    static let zoomedThreshold: Double = 1.01
    static let doubleTapResetThreshold: Double = 1.05

    /// Aspect-fit dimensions for `imageSize` inside `viewportSize`; returns `.zero` for invalid or empty sizes.
    static func fitSize(imageSize: CGSize, viewportSize: CGSize) -> CGSize {
        guard imageSize.width.isFinite, imageSize.height.isFinite,
              viewportSize.width.isFinite, viewportSize.height.isFinite,
              imageSize.width > 0, imageSize.height > 0,
              viewportSize.width > 0, viewportSize.height > 0 else {
            return .zero
        }
        let scale = min(viewportSize.width / imageSize.width, viewportSize.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    /// Maximum zoom scale: at least `8.0×`, scaling higher (up to `20.0×`) when needed so 1:1 native pixels
    /// remain reachable with comfortable margin on wide or tall images.
    static func maximumZoomScale(pixelSize: CGSize, fitSize: CGSize, displayScale: Double) -> Double {
        guard pixelSize.width.isFinite, pixelSize.height.isFinite,
              fitSize.width.isFinite, fitSize.height.isFinite,
              displayScale.isFinite,
              pixelSize.width > 0, pixelSize.height > 0,
              fitSize.width > 0, fitSize.height > 0,
              displayScale > 0 else {
            return baseMaximumZoomScale
        }
        let fitPixelsWidth = fitSize.width * displayScale
        let fitPixelsHeight = fitSize.height * displayScale
        let nativePixelScale = max(pixelSize.width / fitPixelsWidth, pixelSize.height / fitPixelsHeight)
        guard nativePixelScale.isFinite else { return baseMaximumZoomScale }
        return min(upperMaximumZoomScale, max(baseMaximumZoomScale, nativePixelScale * 2.0))
    }

    /// Target zoom scale and clamped content-space rect for a double-tap gesture.
    /// Resets to `1.0×` when already zoomed beyond `doubleTapResetThreshold`; otherwise zooms smoothly
    /// toward `min(doubleTapZoomScale, maxZoom)` centered around `tapPointInContent`.
    static func doubleTapZoomRect(
        tapPointInContent: CGPoint,
        contentSize: CGSize,
        viewportSize: CGSize,
        currentZoom: Double,
        maxZoom: Double
    ) -> (targetZoom: Double, rect: CGRect) {
        let validContent = contentSize.width.isFinite && contentSize.height.isFinite
            && contentSize.width > 0 && contentSize.height > 0
        let validViewport = viewportSize.width.isFinite && viewportSize.height.isFinite
            && viewportSize.width > 0 && viewportSize.height > 0
        guard validContent, validViewport else {
            return (minimumZoomScale, .zero)
        }

        let fullRect = CGRect(origin: .zero, size: contentSize)
        if !currentZoom.isFinite || currentZoom > doubleTapResetThreshold {
            return (minimumZoomScale, fullRect)
        }

        let safeMax = maxZoom.isFinite ? max(minimumZoomScale, maxZoom) : baseMaximumZoomScale
        let targetZoom = min(doubleTapZoomScale, safeMax)
        guard targetZoom > minimumZoomScale else {
            return (minimumZoomScale, fullRect)
        }

        let rectWidth = min(contentSize.width, viewportSize.width / targetZoom)
        let rectHeight = min(contentSize.height, viewportSize.height / targetZoom)
        let tapX = tapPointInContent.x.isFinite ? min(max(0, tapPointInContent.x), contentSize.width) : contentSize.width / 2
        let tapY = tapPointInContent.y.isFinite ? min(max(0, tapPointInContent.y), contentSize.height) : contentSize.height / 2
        let maxOriginX = max(0, contentSize.width - rectWidth)
        let maxOriginY = max(0, contentSize.height - rectHeight)
        let originX = min(max(0, tapX - rectWidth / 2), maxOriginX)
        let originY = min(max(0, tapY - rectHeight / 2), maxOriginY)

        return (targetZoom, CGRect(x: originX, y: originY, width: rectWidth, height: rectHeight))
    }

    /// Equal horizontal/vertical insets that keep zoomed content centered along any axis smaller than the viewport.
    static func centeredContentInsets(viewportSize: CGSize, scaledContentSize: CGSize) -> (horizontal: Double, vertical: Double) {
        guard viewportSize.width.isFinite, viewportSize.height.isFinite,
              scaledContentSize.width.isFinite, scaledContentSize.height.isFinite,
              viewportSize.width > 0, viewportSize.height > 0 else {
            return (0, 0)
        }
        let horizontal = max(0, (viewportSize.width - max(0, scaledContentSize.width)) / 2.0)
        let vertical = max(0, (viewportSize.height - max(0, scaledContentSize.height)) / 2.0)
        return (horizontal, vertical)
    }

    /// Compact zoom pill label (e.g. `"2.5×"`) while zoomed at or above `1.05×`, or `nil` near `1.0×`.
    static func zoomBadgeLabel(for zoomScale: Double) -> String? {
        guard zoomScale.isFinite, zoomScale >= doubleTapResetThreshold else { return nil }
        let label = String(format: "%.1f×", zoomScale)
        return label == "1.0×" ? nil : label
    }

    /// Formats the compact metadata header line, e.g. `"PNG · 1920 × 1588 · 412 KB"`.
    static func summaryLine(metadata: CompanionImageMetadata?, fallbackType: String, sizeLabel: String) -> String {
        var parts: [String] = []
        let format = metadata?.formatLabel.flatMap { $0.isEmpty ? nil : $0 } ?? (fallbackType.isEmpty ? nil : fallbackType)
        if let format {
            parts.append(format)
        }
        if let metadata {
            parts.append(metadata.dimensionsLabel)
        }
        if !sizeLabel.isEmpty {
            parts.append(sizeLabel)
        }
        return parts.joined(separator: " · ")
    }
}

/// A tap freezes just the openable references in this message. Indexes distinguish
/// repeated attachments even when the desktop assigned them the same media ref.
nonisolated struct CompanionImageGallery: Sendable {
    let references: [CompanionContentReference]
    let initialIndex: Int
    var initialReference: CompanionContentReference { references[initialIndex] }

    static func attachment(_ image: CompanionMessageImage, richContentAvailable: Bool) -> CompanionContentReference? {
        if image.local != nil { return .localImage(image.id) }
        guard richContentAvailable, let mediaRef = image.mediaRef else { return nil }
        return .image(mediaRef)
    }

    /// File candidates have already passed this message's offer and stat checks.
    /// Use the same lexical forms as the resolver, never a phone file lookup.
    static func isImage(_ reference: CompanionContentReference, windows: Bool = false) -> Bool {
        func imagePath(_ path: String) -> Bool {
            guard !path.hasSuffix("/"), !path.hasSuffix("\\") else { return false }
            return switch (path as NSString).pathExtension.lowercased() {
            case "png", "apng", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "ico", "svg", "avif": true
            default: false
            }
        }
        switch reference {
        case .image, .localImage: return true
        case .file(let path): return imagePath(CompanionContentReference.pathWithoutLocation(path))
        case .link(let href):
            // A fragment such as notes.md#example.png isn't an image extension.
            let path = String(href.prefix { $0 != "#" })
            return CompanionContentReference.linkPaths(path, windows: windows).contains(where: imagePath)
        }
    }

    init?(opening reference: CompanionContentReference, confirmed: [CompanionContentReference],
          windows: Bool = false, attachments: [CompanionMessageImage] = [],
          richContentAvailable: Bool = false, tappedAttachmentID: String? = nil) {
        guard Self.isImage(reference, windows: windows) else { return nil }
        var pages: [CompanionContentReference] = []
        var tappedIndex: Int?
        for image in attachments {
            guard let page = Self.attachment(image, richContentAvailable: richContentAvailable) else { continue }
            if image.id == tappedAttachmentID { tappedIndex = pages.count }
            pages.append(page)
        }
        // [photo.png](photo.png) can yield both a file and a link chip. Both
        // use the same desktop resolver. Retain the tapped spelling and kind.
        var paths: [CompanionRawPath: Int] = [:]
        var encodedMatch: (Int, CompanionContentReference)?
        for candidate in confirmed where Self.isImage(candidate, windows: windows) {
            var index = pages.count
            switch candidate {
            case .file(let path), .link(let path):
                let key = CompanionRawPath(path)
                if let existing = paths[key] { index = existing }
                else { paths[key] = index }
            case .image, .localImage: break
            }
            if index == pages.count { pages.append(candidate) }
            guard tappedAttachmentID == nil, tappedIndex == nil else { continue }
            if CompanionRawPath.sameUTF8(candidate.id, reference.id) {
                pages[index] = candidate
                tappedIndex = index
            } else if encodedMatch == nil, case .link(let url) = reference, case .link(let href) = candidate,
                      let encoded = URL(string: href)?.absoluteString, CompanionRawPath.sameUTF8(encoded, url) {
                // Markdown's URL initializer can percent-encode the literal chip href.
                encodedMatch = (index, candidate)
            }
        }
        if tappedIndex == nil, let (index, candidate) = encodedMatch {
            pages[index] = candidate
            tappedIndex = index
        }
        guard pages.count > 1, let tappedIndex else { return nil }
        references = pages
        initialIndex = tappedIndex
    }
}
