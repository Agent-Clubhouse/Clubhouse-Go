import XCTest
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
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

    // MARK: G3 chat file chip thumbnail — deliberately still (#1031 decision); the preview animates

    func testG3ChipThumbnailIsBoundedStillAndLabelledAnimated() async {
        let content = CompanionContent(kind: "image", name: "synthetic.gif", mimeType: "image/gif", size: gif.count, bytes: gif)
        let details = await CompanionContentChipDetails.make(content)
        XCTAssertNotNil(details.thumbnail, "G3 makes a thumbnail")
        XCTAssertLessThanOrEqual(details.thumbnail?.count ?? 0, 64 * 1024, "G3 thumbnail stays within its 64 KiB bound")
        XCTAssertEqual(frameCount(details.thumbnail), 1, "G3 chip thumbnail is a single still frame by design")
        XCTAssertTrue(details.animated, "G3 records that the file is an animated GIF")
        let still = await CompanionContentChipDetails.make(CompanionContent(kind: "image", name: "still.png", mimeType: "image/png",
                                                                             bytes: CompanionSampleImage.png(index: 0)))
        XCTAssertFalse(still.animated, "G3 still images are not labelled animated")
    }

    func testG3ChipAccessibilityLabelSaysAnimatedGIF() async throws {
        let content = CompanionContent(kind: "image", name: "synthetic.gif", mimeType: "image/gif", size: gif.count, bytes: gif)
        let details = await CompanionContentChipDetails.make(content)
        let presenter = CompanionContentPresenter(richContentAvailable: true, open: { _ in }, details: ["file:synthetic.gif": details])
        let (_, controller, close) = try CompanionMediaRouteHarness.host(CompanionContentChip(reference: .file("synthetic.gif"), presenter: presenter))
        teardown.append(close)
        let found = await CompanionMediaRouteHarness.waitUntil { Self.element(label: "synthetic.gif, Animated GIF", in: controller.view) != nil }
        XCTAssertTrue(found, "G3 chip's accessibility label includes Animated GIF")
    }

    // MARK: G4 Markdown file preview image (data: URI after Load image)
    // The hosted render probe could not reach the Load image action (no accessibility tree in the
    // test host), so G4 is checked at its decoder, the exact code the view runs after Load image.

    func testG4MarkdownFileImageDecodeKeepsFrames() async throws {
        let image = try await CompanionMarkdownFileImageDecoder.decode(gif)
        XCTAssertEqual(image.images?.count ?? 1, 8, "G4 keeps every GIF frame")
        let png = try await CompanionMarkdownFileImageDecoder.decode(CompanionSampleImage.png(index: 2))
        XCTAssertNil(png.images, "G4 still images are unchanged")
    }

    func testG4DecodedAnimatedImageRenderAdvancesFrames() async throws {
        let image = try await CompanionMarkdownFileImageDecoder.decode(gif)
        let (window, _, close) = try CompanionMediaRouteHarness.host(CompanionDecodedImage(image: image).frame(width: 200, height: 200))
        teardown.append(close)
        _ = await CompanionMediaRouteHarness.waitUntil { CompanionMediaRouteHarness.dominantFixtureColor(in: window) != nil }
        assertAnimates(await CompanionMediaRouteHarness.observedColors(in: window), route: "G4 Markdown image display")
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

    // MARK: Animation lifecycle, policy and bounds (#1031 acceptance)

    func testPausedAnimatedViewHoldsOneFrame() async throws {
        let image = try XCTUnwrap(CompanionAnimatedImage.decode(gif, maxPixelSize: 300))
        let (window, _, close) = try CompanionMediaRouteHarness.host(CompanionAnimatedImageView(image: image, playing: false).frame(width: 200, height: 200))
        teardown.append(close)
        _ = await CompanionMediaRouteHarness.waitUntil { CompanionMediaRouteHarness.dominantFixtureColor(in: window) != nil }
        let summary = CompanionMediaRouteHarness.summary(await CompanionMediaRouteHarness.observedColors(in: window, duration: .milliseconds(900)))
        XCTAssertEqual(summary.distinct, 1, "Not playing (offscreen, reused or Reduce Motion) holds a still frame")
    }

    func testAnimationRunsOnlyInAWindowAndStopsWhenRemoved() throws {
        let image = try XCTUnwrap(CompanionAnimatedImage.decode(gif, maxPixelSize: 64))
        let view = CompanionAnimatedImageUIView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        view.configure(image: image, playing: true, fill: false)
        XCTAssertFalse(view.isPlaying, "No display link without a window")
        let (window, _, close) = try CompanionMediaRouteHarness.host(Color.clear)
        teardown.append(close)
        window.addSubview(view)
        XCTAssertTrue(view.isPlaying, "Plays once in a foreground window")
        view.configure(image: image, playing: false, fill: false)
        XCTAssertFalse(view.isPlaying, "Scrolled off or reused: paused")
        view.configure(image: image, playing: true, fill: false)
        XCTAssertTrue(view.isPlaying)
        view.removeFromSuperview()
        XCTAssertFalse(view.isPlaying, "Removed from the window: display link released")
    }

    func testAnimationPolicy() {
        XCTAssertTrue(CompanionAnimationPolicy.plays(visible: true, reduceMotion: false))
        XCTAssertFalse(CompanionAnimationPolicy.plays(visible: false, reduceMotion: false), "Offscreen pauses")
        XCTAssertFalse(CompanionAnimationPolicy.plays(visible: true, reduceMotion: true), "Reduce Motion shows a still frame")
    }

    func testDecodedFramesStayWithinMemoryBound() throws {
        let large = CompanionMediaSyntheticFixtures.animatedGIF(side: 1600, frames: 40)
        let image = try XCTUnwrap(CompanionAnimatedImage.decode(large, maxPixelSize: 2048), "Large GIFs downsample rather than lose animation")
        let frames = try XCTUnwrap(image.images)
        let bytes = Set(frames.map { ObjectIdentifier($0) }).count * Int(frames[0].size.width * frames[0].scale) * Int(frames[0].size.height * frames[0].scale) * 4
        XCTAssertLessThanOrEqual(bytes, CompanionAnimatedImage.maximumDecodedBytes)
        XCTAssertGreaterThanOrEqual(Int(frames[0].size.width * frames[0].scale), CompanionAnimatedImage.minimumPixelLength)
        XCTAssertNil(CompanionAnimatedImage.decode(CompanionMediaSyntheticFixtures.animatedGIF(side: 8, frames: CompanionAnimatedImage.maximumFrames + 1), maxPixelSize: 300),
                     "Over the frame cap: callers keep the still decode")
    }

    func testStillImagesAreUnchanged() throws {
        let png = CompanionSampleImage.png(index: 1)
        XCTAssertNil(CompanionAnimatedImage.decode(png, maxPixelSize: 300))
        XCTAssertNil(try XCTUnwrap(CompanionImageThumbnail.decode(png, maxPixelSize: 300)).images, "Still images decode as before")
        let oneFrame = CompanionMediaSyntheticFixtures.animatedGIF(frames: 1)
        XCTAssertNil(CompanionAnimatedImage.decode(oneFrame, maxPixelSize: 300), "A single-frame GIF is a still image")
    }

    func testVariableDelaysKeepExactTiming() throws {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil))
        for (index, delay) in [0.1, 0.3].enumerated() {
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(XCTUnwrap(CGImageSourceCreateWithData(gif as CFData, nil)), index, nil))
            CGImageDestinationAddImage(destination, frame, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let image = try XCTUnwrap(CompanionAnimatedImage.decode(data as Data, maxPixelSize: 64))
        XCTAssertEqual(image.duration, 0.4, accuracy: 0.001)
        XCTAssertEqual(image.images?.count, 40, "10 ms timeline: 10 + 30 ticks")
        XCTAssertEqual(Set(image.images?.map { ObjectIdentifier($0) } ?? []).count, 2, "Repeated ticks share the two decoded frames")
    }

    // MARK: Accessibility activation (no window driving; same as VoiceOver's activate)

    static func activate(label: String, in view: UIView) -> Bool {
        element(label: label, in: view)?.accessibilityActivate() ?? false
    }

    static func element(label: String, in view: UIView) -> NSObject? {
        func search(_ element: NSObject) -> NSObject? {
            if element.accessibilityLabel == label { return element }
            if let view = element as? UIView {
                for child in view.subviews { if let hit = search(child) { return hit } }
            }
            for child in (element.accessibilityElements as? [NSObject]) ?? [] { if let hit = search(child) { return hit } }
            return nil
        }
        return search(view)
    }
}
