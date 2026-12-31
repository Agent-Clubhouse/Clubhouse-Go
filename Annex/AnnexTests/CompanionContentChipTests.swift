import SwiftUI
import XCTest
@testable import ClubhouseGo

extension CompanionHTMLThumbnailTests {
    func testChipVariantsFitNarrowWidthAtDefaultAndAccessibilitySizes() throws {
        let html = CompanionContentReference.file("file:///Users/masonallen/source/wrapped-2026/reports/comps/index.html")
        let image = CompanionContentReference.file("reports/animated.gif")
        let generic = CompanionContentReference.file("build/test-log.txt")
        let pending = CompanionContentReference.file("/.config/clubhouse/session-store.db")
        let bytes = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 39, height: 64)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 39, height: 64))
        }.pngData())
        let presenter = CompanionContentPresenter(richContentAvailable: true, open: { _ in }, rawDetails: [
            CompanionRawPath(image.id): .init(type: "GIF", status: "5 KB", thumbnail: bytes, animated: true),
            CompanionRawPath(generic.id): .init(type: "TXT", status: "5 KB", thumbnail: nil)
        ], cachedHTMLThumbnail: { _, _ in bytes })

        for scheme in [ColorScheme.light, .dark] {
            for typeSize in [DynamicTypeSize.large, .accessibility5] {
                for reference in [html, image, generic, pending] {
                    let width: CGFloat = 260
                    let host = UIHostingController(rootView:
                        CompanionContentChip(reference: reference, presenter: presenter)
                            .environment(\.companionEntryViewportVisibility, CompanionEntryVisibilityToken(isVisible: true))
                            .companionTheme(.clubhouse)
                            .environment(\.colorScheme, scheme)
                            .environment(\.dynamicTypeSize, typeSize)
                    )
                    let size = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
                    XCTAssertEqual(size.width, width, accuracy: 1, reference.label)
                    XCTAssertGreaterThanOrEqual(size.height, reference == html ? 160 : 44, reference.label)
                    if typeSize == .large, reference != html {
                        XCTAssertLessThan(size.height, 150, reference.label)
                    }
                }
            }
        }
        XCTAssertEqual(CompanionContentChip.accessibilityLabel(reference: html, detail: nil, htmlPreview: true),
                       "Preview of " + html.label)
        XCTAssertEqual(CompanionContentChip.accessibilityLabel(reference: generic, detail: nil, htmlPreview: false),
                       "build/test-log.txt")
    }

    func testImageChipRoundsCardAndThumbnailCorners() throws {
        let reference = CompanionContentReference.file("photo.png")
        let thumbnail = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 48)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
        }
        let presenter = CompanionContentPresenter(richContentAvailable: true, open: { _ in }, rawDetails: [
            CompanionRawPath(reference.id): .init(type: "PNG", status: "5 KB", thumbnail: thumbnail.pngData())
        ])
        for scheme in [ColorScheme.light, .dark] {
            let renderer = ImageRenderer(content:
                CompanionContentChip(reference: reference, presenter: presenter)
                    .frame(width: 260)
                    .companionTheme(.clubhouse)
                    .environment(\.colorScheme, scheme)
                    .environment(\.dynamicTypeSize, .large)
                    .padding(5)
                    .background(.pink)
            )
            renderer.scale = 1
            let image = try XCTUnwrap(renderer.cgImage)
            func pixel(x: Int, y: Int) throws -> [UInt8] {
                let region = CGRect(x: x, y: y, width: 1, height: 1)
                let cropped = try XCTUnwrap(image.cropping(to: region))
                let bitmap = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                    bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                bitmap.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let data = try XCTUnwrap(bitmap.data)
                return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 3))
            }
            let outside = try pixel(x: 0, y: 0)
            let card = try pixel(x: 10, y: 37)
            let thumbnailCenter = try pixel(x: 39, y: 37)
            XCTAssertEqual(try pixel(x: 5, y: 5), outside)
            XCTAssertEqual(try pixel(x: 15, y: 13), card)
            XCTAssertNotEqual(card, outside)
            XCTAssertNotEqual(thumbnailCenter, card)
        }
    }

    func testRenderedHTMLSnapshotPreservesViewportAspectRatio() async throws {
        let rendered = await CompanionHTMLThumbnail.render(path: "viewport-ratio.html", source: "<p>Preview</p>", dark: false)
        let bytes = try XCTUnwrap(rendered)
        let image = try XCTUnwrap(UIImage(data: bytes))
        XCTAssertEqual(image.size.width / image.size.height, 390.0 / 640.0, accuracy: 0.01)
    }
}
