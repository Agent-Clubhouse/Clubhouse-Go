import Foundation
import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import CompanionDomain

@Suite struct CompanionImageViewerModelTests {

    // MARK: - Helpers to generate synthetic encoded images without UIKit

    private static func makeBitmap(width: Int, height: Int, alpha: Bool) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo: CGBitmapInfo = alpha
            ? CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            : CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        )!
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: alpha ? 0.5 : 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private static func encodeImage(
        width: Int,
        height: Int,
        type: UTType,
        alpha: Bool,
        orientation: Int? = nil,
        frames: Int = 1
    ) -> Data {
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, frames, nil)!
        let cgImage = makeBitmap(width: width, height: height, alpha: alpha)
        var properties: [CFString: Any] = [:]
        if let orientation {
            properties[kCGImagePropertyOrientation] = orientation
        }
        if type == .gif && frames > 1 {
            properties[kCGImagePropertyGIFDictionary] = [kCGImagePropertyGIFDelayTime: 0.1]
        }
        for _ in 0..<frames {
            CGImageDestinationAddImage(destination, cgImage, properties.isEmpty ? nil : properties as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    // MARK: - Metadata extraction

    @Test func metadataExtractsDimensionsAlphaAndFormatForPNGAndJPEG() {
        let transparentPNG = Self.encodeImage(width: 1920, height: 1588, type: .png, alpha: true)
        let pngMeta = CompanionImageMetadata.extract(from: transparentPNG)
        #expect(pngMeta == CompanionImageMetadata(
            pixelWidth: 1920,
            pixelHeight: 1588,
            hasAlpha: true,
            isAnimated: false,
            formatLabel: "PNG"
        ))
        #expect(pngMeta?.dimensionsLabel == "1920 × 1588")

        let opaqueJPEG = Self.encodeImage(width: 640, height: 480, type: .jpeg, alpha: false)
        let jpegMeta = CompanionImageMetadata.extract(from: opaqueJPEG)
        #expect(jpegMeta == CompanionImageMetadata(
            pixelWidth: 640,
            pixelHeight: 480,
            hasAlpha: false,
            isAnimated: false,
            formatLabel: "JPEG"
        ))
    }

    @Test func metadataHonorsEXIFOrientationAxisSwap() {
        // Orientations 1..4 preserve raw dimensions; 5..8 transpose width and height.
        for orientation in 1...4 {
            let jpeg = Self.encodeImage(width: 300, height: 120, type: .jpeg, alpha: false, orientation: orientation)
            let meta = CompanionImageMetadata.extract(from: jpeg)
            #expect(meta?.pixelWidth == 300, "orientation \(orientation) keeps width")
            #expect(meta?.pixelHeight == 120, "orientation \(orientation) keeps height")
        }
        for orientation in 5...8 {
            let jpeg = Self.encodeImage(width: 300, height: 120, type: .jpeg, alpha: false, orientation: orientation)
            let meta = CompanionImageMetadata.extract(from: jpeg)
            #expect(meta?.pixelWidth == 120, "orientation \(orientation) swaps width and height")
            #expect(meta?.pixelHeight == 300, "orientation \(orientation) swaps width and height")
        }
    }

    @Test func metadataDetectsAnimatedVsStillGIF() {
        let animatedGIF = Self.encodeImage(width: 40, height: 30, type: .gif, alpha: false, frames: 3)
        let animatedMeta = CompanionImageMetadata.extract(from: animatedGIF)
        #expect(animatedMeta?.pixelWidth == 40)
        #expect(animatedMeta?.pixelHeight == 30)
        #expect(animatedMeta?.isAnimated == true)
        #expect(animatedMeta?.formatLabel == "GIF")

        let stillGIF = Self.encodeImage(width: 40, height: 30, type: .gif, alpha: false, frames: 1)
        let stillMeta = CompanionImageMetadata.extract(from: stillGIF)
        #expect(stillMeta?.isAnimated == false)
        #expect(stillMeta?.formatLabel == "GIF")
    }

    @Test func metadataReturnsNilForEmptyOrCorruptData() {
        #expect(CompanionImageMetadata.extract(from: Data()) == nil)
        #expect(CompanionImageMetadata.extract(from: Data("not an image".utf8)) == nil)
    }

    // MARK: - Fit size

    @Test func fitSizeAspectFitsWideTallAndSquareImages() {
        let viewport = CGSize(width: 393, height: 700)

        // 1920x1588 swatch sheet fits viewport width
        let swatchFit = CompanionImageZoomMath.fitSize(imageSize: CGSize(width: 1920, height: 1588), viewportSize: viewport)
        #expect(abs(swatchFit.width - 393) < 0.001)
        #expect(abs(swatchFit.height - 393 * (1588.0 / 1920.0)) < 0.001)

        // Tall portrait image fits viewport height
        let tallFit = CompanionImageZoomMath.fitSize(imageSize: CGSize(width: 600, height: 2400), viewportSize: viewport)
        #expect(abs(tallFit.height - 700) < 0.001)
        #expect(abs(tallFit.width - 175) < 0.001)

        // Invalid sizes yield zero
        #expect(CompanionImageZoomMath.fitSize(imageSize: .zero, viewportSize: viewport) == .zero)
        #expect(CompanionImageZoomMath.fitSize(imageSize: CGSize(width: -10, height: 100), viewportSize: viewport) == .zero)
        #expect(CompanionImageZoomMath.fitSize(imageSize: CGSize(width: 100, height: 100), viewportSize: .zero) == .zero)
        #expect(CompanionImageZoomMath.fitSize(imageSize: CGSize(width: CGFloat.nan, height: 100), viewportSize: viewport) == .zero)
    }

    // MARK: - Maximum zoom scale

    @Test func maximumZoomScaleAtLeastBaseAndScalesForUltraWideOrTallImages() {
        let viewport = CGSize(width: 393, height: 700)

        // Ordinary 1920x1588 swatch sheet at 3x: stays at base 8.0x (which already exceeds 1:1 native pixels)
        let swatchFit = CompanionImageZoomMath.fitSize(imageSize: CGSize(width: 1920, height: 1588), viewportSize: viewport)
        let swatchMax = CompanionImageZoomMath.maximumZoomScale(
            pixelSize: CGSize(width: 1920, height: 1588),
            fitSize: swatchFit,
            displayScale: 3.0
        )
        #expect(swatchMax == CompanionImageZoomMath.baseMaximumZoomScale)
        #expect(swatchMax * swatchFit.width * 3.0 >= 1920)

        // Very wide 6000x800 panorama at 2x: native scale is 6000 / 786 ≈ 7.63x, so max scales above 8.0x
        let panoFit = CompanionImageZoomMath.fitSize(imageSize: CGSize(width: 6000, height: 800), viewportSize: viewport)
        let panoMax = CompanionImageZoomMath.maximumZoomScale(
            pixelSize: CGSize(width: 6000, height: 800),
            fitSize: panoFit,
            displayScale: 2.0
        )
        #expect(panoMax > CompanionImageZoomMath.baseMaximumZoomScale)
        #expect(panoMax <= CompanionImageZoomMath.upperMaximumZoomScale)
        #expect(panoMax * panoFit.width * 2.0 >= 6000 * 2.0 - 1.0)

        // Extreme aspect ratio clamps at upperMaximumZoomScale
        let extremeFit = CompanionImageZoomMath.fitSize(imageSize: CGSize(width: 12000, height: 100), viewportSize: viewport)
        let extremeMax = CompanionImageZoomMath.maximumZoomScale(
            pixelSize: CGSize(width: 12000, height: 100),
            fitSize: extremeFit,
            displayScale: 1.0
        )
        #expect(extremeMax == CompanionImageZoomMath.upperMaximumZoomScale)

        // Invalid inputs fall back safely to baseMaximumZoomScale
        #expect(CompanionImageZoomMath.maximumZoomScale(pixelSize: .zero, fitSize: swatchFit, displayScale: 3.0) == CompanionImageZoomMath.baseMaximumZoomScale)
        #expect(CompanionImageZoomMath.maximumZoomScale(pixelSize: CGSize(width: 100, height: 100), fitSize: .zero, displayScale: 3.0) == CompanionImageZoomMath.baseMaximumZoomScale)
        #expect(CompanionImageZoomMath.maximumZoomScale(pixelSize: CGSize(width: 100, height: 100), fitSize: swatchFit, displayScale: 0) == CompanionImageZoomMath.baseMaximumZoomScale)
    }

    // MARK: - Double-tap zoom rect

    @Test func doubleTapZoomsToPointAt1xAndResetsWhenZoomed() {
        let viewport = CGSize(width: 393, height: 700)
        let content = CompanionImageZoomMath.fitSize(imageSize: CGSize(width: 1920, height: 1588), viewportSize: viewport)

        // At 1.0x: zooms to 3.0x centered around tap point and clamped inside content bounds
        let centerTap = CGPoint(x: content.width * 0.5, y: content.height * 0.5)
        let zoomIn = CompanionImageZoomMath.doubleTapZoomRect(
            tapPointInContent: centerTap,
            contentSize: content,
            viewportSize: viewport,
            currentZoom: 1.0,
            maxZoom: 8.0
        )
        #expect(zoomIn.targetZoom == 3.0)
        #expect(zoomIn.rect.minX >= 0 && zoomIn.rect.maxX <= content.width + 0.001)
        #expect(zoomIn.rect.minY >= 0 && zoomIn.rect.maxY <= content.height + 0.001)
        #expect(abs(zoomIn.rect.midX - centerTap.x) < 0.01)
        #expect(abs(zoomIn.rect.midY - centerTap.y) < 0.01)

        // Effective UIScrollView zoom from rect matches targetZoom
        let effectiveScale = min(viewport.width / zoomIn.rect.width, viewport.height / zoomIn.rect.height)
        #expect(abs(effectiveScale - 3.0) < 0.001)

        // Corner tap clamps cleanly inside content bounds
        let corner = CompanionImageZoomMath.doubleTapZoomRect(
            tapPointInContent: CGPoint(x: 5, y: 5),
            contentSize: content,
            viewportSize: viewport,
            currentZoom: 1.0,
            maxZoom: 8.0
        )
        #expect(corner.rect.minX == 0)
        #expect(corner.rect.minY == 0)
        #expect(corner.rect.maxX <= content.width + 0.001)
        #expect(corner.rect.maxY <= content.height + 0.001)

        // Bottom-right out-of-bounds tap clamps to trailing edges
        let farCorner = CompanionImageZoomMath.doubleTapZoomRect(
            tapPointInContent: CGPoint(x: content.width + 50, y: content.height + 50),
            contentSize: content,
            viewportSize: viewport,
            currentZoom: 1.0,
            maxZoom: 8.0
        )
        #expect(abs(farCorner.rect.maxX - content.width) < 0.001)
        #expect(abs(farCorner.rect.maxY - content.height) < 0.001)

        // Already zoomed (> 1.05x): resets smoothly to 1.0x
        let reset = CompanionImageZoomMath.doubleTapZoomRect(
            tapPointInContent: centerTap,
            contentSize: content,
            viewportSize: viewport,
            currentZoom: 2.5,
            maxZoom: 8.0
        )
        #expect(reset.targetZoom == 1.0)
        #expect(reset.rect == CGRect(origin: .zero, size: content))
    }

    @Test func doubleTapWorksOnWideAndTallImagesWhereOneAxisIsSmallerThanViewport() {
        let viewport = CGSize(width: 393, height: 700)
        // Very wide swatch strip: content height (~115pt) < viewport.height / 3 (~233pt)
        let wideContent = CompanionImageZoomMath.fitSize(imageSize: CGSize(width: 4096, height: 1200), viewportSize: viewport)
        let wideResult = CompanionImageZoomMath.doubleTapZoomRect(
            tapPointInContent: CGPoint(x: wideContent.width * 0.75, y: wideContent.height * 0.5),
            contentSize: wideContent,
            viewportSize: viewport,
            currentZoom: 1.0,
            maxZoom: 10.0
        )
        #expect(wideResult.targetZoom == 3.0)
        #expect(wideResult.rect.height <= wideContent.height + 0.001)
        let wideEffectiveScale = min(viewport.width / wideResult.rect.width, viewport.height / wideResult.rect.height)
        #expect(abs(wideEffectiveScale - 3.0) < 0.001)
    }

    // MARK: - Centering insets, zoom badge, summary line

    @Test func centeredContentInsetsKeepSmallerAxesCenteredAndClampAtZero() {
        let viewport = CGSize(width: 400, height: 800)

        // Smaller vertically, full width
        let verticalCentered = CompanionImageZoomMath.centeredContentInsets(
            viewportSize: viewport,
            scaledContentSize: CGSize(width: 400, height: 300)
        )
        #expect(verticalCentered.horizontal == 0)
        #expect(verticalCentered.vertical == 250)

        // Smaller on both axes
        let bothCentered = CompanionImageZoomMath.centeredContentInsets(
            viewportSize: viewport,
            scaledContentSize: CGSize(width: 200, height: 200)
        )
        #expect(bothCentered.horizontal == 100)
        #expect(bothCentered.vertical == 300)

        // Larger than viewport on both axes (zoomed in)
        let zoomed = CompanionImageZoomMath.centeredContentInsets(
            viewportSize: viewport,
            scaledContentSize: CGSize(width: 1200, height: 1600)
        )
        #expect(zoomed.horizontal == 0)
        #expect(zoomed.vertical == 0)
    }

    @Test func zoomBadgeLabelAndSummaryLineFormatCleanly() {
        #expect(CompanionImageZoomMath.zoomBadgeLabel(for: 1.0) == nil)
        #expect(CompanionImageZoomMath.zoomBadgeLabel(for: 1.005) == nil)
        #expect(CompanionImageZoomMath.zoomBadgeLabel(for: 1.02) == nil)
        #expect(CompanionImageZoomMath.zoomBadgeLabel(for: 1.049) == nil)
        #expect(CompanionImageZoomMath.zoomBadgeLabel(for: 1.05) == "1.1×")
        #expect(CompanionImageZoomMath.zoomBadgeLabel(for: 2.5) == "2.5×")
        #expect(CompanionImageZoomMath.zoomBadgeLabel(for: 8.0) == "8.0×")

        let meta = CompanionImageMetadata(
            pixelWidth: 1920,
            pixelHeight: 1588,
            hasAlpha: true,
            isAnimated: false,
            formatLabel: "PNG"
        )
        #expect(
            CompanionImageZoomMath.summaryLine(metadata: meta, fallbackType: "Image", sizeLabel: "412 KB")
                == "PNG · 1920 × 1588 · 412 KB"
        )
        #expect(
            CompanionImageZoomMath.summaryLine(metadata: nil, fallbackType: "SVG", sizeLabel: "14 KB")
                == "SVG · 14 KB"
        )
    }
}

@Suite struct CompanionImageGalleryTests {
    @Test func attachmentsSkipUnavailablePreferLocalAndKeepRepeatedMediaDistinct() {
        let images: [CompanionMessageImage] = [
            .init(id: "missing"), .init(id: "one", mediaRef: "shared"),
            .init(id: "two", mediaRef: "echo", local: CompanionImageBytes(Data([1]))),
            .init(id: "three", mediaRef: "shared")
        ]
        let gallery = CompanionImageGallery(opening: .image("shared"), confirmed: [], attachments: images,
                                            richContentAvailable: true, tappedAttachmentID: "three")
        #expect(gallery?.references == [.image("shared"), .localImage("two"), .image("shared")])
        #expect(gallery?.initialIndex == 2)
        #expect(CompanionImageGallery(opening: .localImage("two"), confirmed: [], attachments: images,
                                      tappedAttachmentID: "two") == nil)
        #expect(CompanionImageGallery(opening: .image("shared"), confirmed: [], attachments: images,
                                      richContentAvailable: true, tappedAttachmentID: "missing") == nil)
    }

    @Test func confirmedImagesKeepMessageOrderAndExcludeOtherFilesAndWebLinks() {
        let message = CompanionMessage(id: "m", role: .assistant,
            text: "[last](z.PNG) `notes.pdf` [private](/private.png) `motion.gif` [first](a%20b.jpg#zoom) [web](https://example.org/e.png) `missing.bmp` `motion.gif`")
        let paths: Set<String> = ["z.PNG", "notes.pdf", "/private.png", "motion.gif", "a b.jpg"]
        let offered = CompanionContentReference.offered(CompanionContentReference.references(in: .message(message)), richContentAvailable: true)
        let confirmed = offered.filter { $0.statConfirmed(confirmedPaths: paths) }
        let gallery = CompanionImageGallery(opening: .file("motion.gif"), confirmed: confirmed)
        #expect(gallery?.references == [.link("z.PNG"), .file("motion.gif"), .link("a%20b.jpg#zoom")])
        #expect(gallery?.initialIndex == 1)
        for other in [CompanionContentReference.file("notes.pdf"), .file("missing.bmp"), .link("/private.png")] {
            #expect(CompanionImageGallery(opening: other, confirmed: confirmed) == nil)
        }
        #expect(CompanionImageGallery(opening: .link("z.PNG"), confirmed: [.link("z.PNG"), .file("notes.pdf")]) == nil)
    }

    @Test func pathsStayByteExactAndInlineURLCanBeEncoded() {
        let first = CompanionContentReference.link("café.png")
        let second = CompanionContentReference.link("cafe\u{301}.png")
        let confirmed = [first, second, .link("space here.jpeg")]
        #expect(CompanionImageGallery(opening: first, confirmed: confirmed)?.initialIndex == 0)
        #expect(CompanionImageGallery(opening: second, confirmed: confirmed)?.initialIndex == 1)
        #expect(CompanionImageGallery(opening: .link("space%20here.jpeg"), confirmed: confirmed)?.initialIndex == 2)
        #expect(CompanionImageGallery(opening: .link("other.jpeg"), confirmed: confirmed) == nil)
    }

    @Test func filenameUsedAsMarkdownLabelAndDestinationOnlyCountsOnce() {
        let confirmed = CompanionContentReference.files(in: "[zen.png](zen.png) [blue.png](blue.png)")
        let gallery = CompanionImageGallery(opening: .link("blue.png"), confirmed: confirmed)
        #expect(gallery?.references.map(\.label) == ["zen.png", "blue.png"])
        #expect(gallery?.initialReference == .link("blue.png"))
        #expect(gallery?.initialIndex == 1)
        #expect(CompanionImageGallery(opening: .link("blue.png"),
                                      confirmed: [.file("blue.png"), .link("blue.png")]) == nil)
    }

    @Test func supportedTypesAndMixedAttachmentAndLink() {
        for ext in ["png", "JPG", "jpeg", "GIF", "webp", "heic", "heif", "bmp", "tif", "tiff", "ico", "svg"] {
            #expect(CompanionImageGallery.isImage(.file("folder/file.\(ext)")))
        }
        for path in ["a.zip", "a.mp4", "a.swift", "a.html", "x.png.md", "a.png/", "a.mp3", "notes.md#example.png", "https://example.org/image.png"] {
            #expect(!CompanionImageGallery.isImage(.link(path)))
        }
        let mixed = CompanionImageGallery(opening: .link("a.svg"), confirmed: [.link("a.svg")],
            attachments: [.init(id: "one", mediaRef: "media")], richContentAvailable: true)
        #expect(mixed?.references == [.image("media"), .link("a.svg")])
        #expect(mixed?.initialIndex == 1)
    }
}
