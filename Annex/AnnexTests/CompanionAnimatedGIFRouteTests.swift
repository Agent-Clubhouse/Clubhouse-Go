import XCTest
import SwiftUI
import ImageIO
@testable import ClubhouseGo

/// #1031. How the user's GIF reached the phone is UNKNOWN, so every Go path that can show a GIF is
/// exercised with one synthetic 8-frame fixture (one solid color per 0.1 s frame). Render probes
/// sample the real window: an animating path shows several fixture colors over time; a still path
/// shows exactly one. A simulator isn't a device.
@MainActor final class CompanionAnimatedGIFRouteTests: XCTestCase {
    private let gif = CompanionMediaSyntheticFixtures.animatedGIF()
    private var teardown: [() -> Void] = []
    override func tearDown() { teardown.reversed().forEach { $0() }; teardown = []; super.tearDown() }

    private func frameCount(_ data: Data?) -> Int {
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return 0 }
        return CGImageSourceGetCount(source)
    }

    /// Control: the fixture really is an 8-frame animation with a distinct color per frame.
    func testSyntheticGIFControlHasEightDistinctFrames() {
        let frames = CompanionMediaSyntheticFixtures.decodedGIFFrames(gif)
        XCTAssertEqual(frames.count, 8)
        XCTAssertEqual(frames, (0..<8).map { Optional($0) }, "ImageIO decodes every fixture frame with its own color")
    }

    private func assertAnimates(_ colors: [Int?], route: String, file: StaticString = #filePath, line: UInt = #line) {
        let summary = CompanionMediaRouteHarness.summary(colors)
        CompanionMediaRouteHarness.attach("\(route): samples=\(colors.map { $0.map(String.init) ?? "-" }.joined(separator: ","))\ndistinct=\(summary.distinct) transitions=\(summary.transitions)",
                                          name: "#1031 \(route) observed frames", to: self)
        XCTAssertGreaterThan(colors.compactMap { $0 }.count, 0, "\(route): the GIF never rendered; the probe is inconclusive", file: file, line: line)
        XCTAssertGreaterThanOrEqual(summary.distinct, 4, "\(route): a GIF must advance frames (saw \(summary.distinct) distinct frame(s))", file: file, line: line)
        XCTAssertGreaterThanOrEqual(summary.transitions, 4, "\(route): frames must keep advancing", file: file, line: line)
    }

    // MARK: G1 inline message image tile

    func testG1InlineTileDecodeKeepsFrames() throws {
        let image = try XCTUnwrap(CompanionImageThumbnail.decode(gif, maxPixelSize: 300))
        XCTAssertEqual(image.images?.count ?? 1, 8, "G1 decode keeps every GIF frame")
        XCTAssertEqual(image.duration, 0.8, accuracy: 0.05, "G1 keeps the GIF's timing")
    }

    func testG1InlineTileRenderAdvancesFrames() async throws {
        let (window, _, close) = try CompanionMediaRouteHarness.host(CompanionImageThumbnail(data: gif).frame(width: 200, height: 200))
        teardown.append(close)
        _ = await CompanionMediaRouteHarness.waitUntil { CompanionMediaRouteHarness.dominantFixtureColor(in: window) != nil }
        assertAnimates(await CompanionMediaRouteHarness.observedColors(in: window), route: "G1 inline tile")
    }

    // MARK: G2 preview sheet (image, localImage, file, link, folder/ZIP entry all decode here)

    func testG2PreviewSheetRenderAdvancesFrames() async throws {
        let service = CompanionMediaRouteService()
        service.contents["gif"] = CompanionContent(kind: "image", name: "synthetic.gif", mimeType: "image/gif", size: gif.count, bytes: gif)
        let (store, target) = try await CompanionMediaRouteHarness.store(service)
        let (window, _, close) = try CompanionMediaRouteHarness.host(
            CompanionContentView(reference: .image("gif"), store: store, target: target, archiveRoots: nil, loaded: { _ in }, close: {}))
        teardown.append(close)
        let shown = await CompanionMediaRouteHarness.waitUntil { CompanionMediaRouteHarness.dominantFixtureColor(in: window) != nil }
        XCTAssertTrue(shown, "G2: preview never showed the image (reads=\(service.contentReads))")
        assertAnimates(await CompanionMediaRouteHarness.observedColors(in: window), route: "G2 preview sheet")
    }

    // MARK: G3 chat file chip thumbnail

    func testG3ChipThumbnailKeepsAnimation() async {
        let content = CompanionContent(kind: "image", name: "synthetic.gif", mimeType: "image/gif", size: gif.count, bytes: gif)
        let details = await CompanionContentChipDetails.make(content)
        XCTAssertNotNil(details.thumbnail, "G3 makes a thumbnail")
        XCTAssertLessThanOrEqual(details.thumbnail?.count ?? 0, 64 * 1024, "G3 thumbnail stays within its 64 KiB bound")
        XCTAssertGreaterThan(frameCount(details.thumbnail), 1, "G3 chip thumbnail keeps the GIF animation")
    }

    // MARK: G4 Markdown file preview image (data: URI after Load image)

    func testG4MarkdownFileImageRenderAdvancesFrames() async throws {
        let markdown = "# Synthetic\n\n![synthetic animation](data:image/gif;base64,\(gif.base64EncodedString()))\n"
        let (window, controller, close) = try CompanionMediaRouteHarness.host(CompanionMarkdownFileView(text: markdown, line: nil, truncated: false))
        teardown.append(close)
        let found = await CompanionMediaRouteHarness.waitUntil { Self.activate(label: "Load image", in: controller.view) }
        XCTAssertTrue(found, "G4: the Load image action was not reachable; the probe is inconclusive")
        _ = await CompanionMediaRouteHarness.waitUntil { CompanionMediaRouteHarness.dominantFixtureColor(in: window) != nil }
        assertAnimates(await CompanionMediaRouteHarness.observedColors(in: window), route: "G4 Markdown file image")
    }

    // MARK: G5 outgoing attachment (picker/paste) — processing only; composer UI untouched

    func testG5OutgoingGIFKeepsAnimation() throws {
        let processed = try CompanionImageProcessor.process(gif, limits: CompanionPreviewService.attachments)
        XCTAssertEqual(processed.mimeType, "image/gif", "G5 sends a GIF as a GIF when the desktop accepts GIFs")
        XCTAssertEqual(frameCount(processed.bytes.data), 8, "G5 keeps every frame")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(processed.bytes.data as CFData, nil))
        let properties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
        XCTAssertNil((properties?[kCGImagePropertyExifDictionary] as? [CFString: Any]), "G5 still strips metadata")
    }

    // MARK: Accessibility activation (no window driving; same as VoiceOver's activate)

    static func activate(label: String, in view: UIView) -> Bool {
        func search(_ element: NSObject) -> NSObject? {
            if element.accessibilityLabel == label { return element }
            if let view = element as? UIView {
                for child in view.subviews { if let hit = search(child) { return hit } }
            }
            for child in (element.accessibilityElements as? [NSObject]) ?? [] { if let hit = search(child) { return hit } }
            return nil
        }
        guard let target = search(view) else { return false }
        return target.accessibilityActivate()
    }
}
