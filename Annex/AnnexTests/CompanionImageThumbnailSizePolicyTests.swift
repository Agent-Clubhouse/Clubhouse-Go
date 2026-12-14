import XCTest
@testable import ClubhouseGo

/// Static thumbnails use the same image-size policy as the other image decoders: positive pixel
/// dimensions within 64 megapixels, read before decoding.
final class CompanionImageThumbnailSizePolicyTests: XCTestCase {
    func testPolicyMatchesTheOtherImageDecoders() {
        XCTAssertEqual(CompanionImageThumbnail.maximumPixels, 64 * 1024 * 1024)
    }

    func testDimensionBoundaries() {
        let limit = CompanionImageThumbnail.maximumPixels
        XCTAssertTrue(CompanionImageThumbnail.dimensionsAllowed(width: 8192, height: 8192), "Exactly the limit is allowed")
        XCTAssertFalse(CompanionImageThumbnail.dimensionsAllowed(width: 8193, height: 8192), "One column past the limit is not")
        XCTAssertTrue(CompanionImageThumbnail.dimensionsAllowed(width: limit, height: 1))
        XCTAssertFalse(CompanionImageThumbnail.dimensionsAllowed(width: limit + 1, height: 1))
        XCTAssertTrue(CompanionImageThumbnail.dimensionsAllowed(width: 1, height: limit))
        XCTAssertFalse(CompanionImageThumbnail.dimensionsAllowed(width: 2, height: limit))
        XCTAssertTrue(CompanionImageThumbnail.dimensionsAllowed(width: 8064, height: 6048), "A 48-megapixel camera photo")
        XCTAssertTrue(CompanionImageThumbnail.dimensionsAllowed(width: 1, height: 1))
    }

    func testZeroNegativeAndOverflowingDimensionsAreRejected() {
        XCTAssertFalse(CompanionImageThumbnail.dimensionsAllowed(width: 0, height: 100))
        XCTAssertFalse(CompanionImageThumbnail.dimensionsAllowed(width: 100, height: 0))
        XCTAssertFalse(CompanionImageThumbnail.dimensionsAllowed(width: -1, height: 100))
        XCTAssertFalse(CompanionImageThumbnail.dimensionsAllowed(width: 100, height: -1))
        XCTAssertFalse(CompanionImageThumbnail.dimensionsAllowed(width: .max, height: .max), "No multiplication, so no overflow")
    }

    /// The static decode path applies the check: the same ordinary image decodes at a limit equal to
    /// its pixel count and is refused one pixel below it.
    func testStaticDecodePathAppliesThePolicy() throws {
        let png = CompanionMediaSyntheticFixtures.solidPNG(colorIndex: 1, side: 64)
        let pixels = 64 * 64
        let decoded = try XCTUnwrap(CompanionImageThumbnail.decode(png, maxPixelSize: 300, maximumPixels: pixels))
        XCTAssertNil(decoded.images, "A still")
        XCTAssertNil(CompanionImageThumbnail.decode(png, maxPixelSize: 300, maximumPixels: pixels - 1))
        XCTAssertNotNil(CompanionImageThumbnail.decode(png, maxPixelSize: 300), "Ordinary images decode under the default policy")
    }

    /// Outside the policy, the tile uses its existing undecodable status, not a new fallback.
    func testRefusedImageUsesTheExistingUndecodableStatus() {
        let png = CompanionMediaSyntheticFixtures.solidPNG(colorIndex: 1, side: 64)
        let refused = CompanionImageThumbnail.decode(png, maxPixelSize: 300, maximumPixels: 64 * 64 - 1)
        XCTAssertEqual(CompanionImageThumbnail.status(for: refused), CompanionImageThumbnail.undecodableDescription)
    }

    /// Bytes without readable image metadata were already undecodable and stay so.
    func testBytesWithoutImageMetadataStayUndecodable() {
        XCTAssertNil(CompanionImageThumbnail.decode(Data("not an image".utf8), maxPixelSize: 300))
    }

    /// Animated GIFs keep their own path and bounds; the static policy doesn't change them.
    func testAnimatedGIFPathIsUnchanged() throws {
        let gif = CompanionMediaSyntheticFixtures.animatedGIF()
        let animated = try XCTUnwrap(CompanionImageThumbnail.decode(gif, maxPixelSize: 300, maximumPixels: 1))
        XCTAssertNotNil(animated.images, "The animated branch runs before the static policy")
    }
}
