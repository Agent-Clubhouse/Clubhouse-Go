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

    func testG3ChipAccessibilityLabelSaysAnimatedGIF() async {
        let content = CompanionContent(kind: "image", name: "synthetic.gif", mimeType: "image/gif", size: gif.count, bytes: gif)
        let details = await CompanionContentChipDetails.make(content)
        XCTAssertEqual(CompanionContentChip.accessibilityLabel(reference: .file("synthetic.gif"), detail: details, htmlPreview: false),
                       "synthetic.gif, Animated GIF")
        XCTAssertEqual(CompanionContentChip.accessibilityLabel(reference: .file("synthetic.gif"), detail: nil, htmlPreview: false),
                       "synthetic.gif", "Before details load, nothing is claimed")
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

    // G5 (outgoing re-encode) is a separate follow-up: go-media/gif-outgoing.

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

    // MARK: Review-risk coverage: compositing, delays, loops, bounds, staleness, lifecycle, copy

    private func pixelColor(_ image: UIImage, x: Int, y: Int) -> Int? {
        guard let cg = image.cgImage, let pixel = CompanionMediaSyntheticFixtures.rgba(of: cg, x: x * cg.width / 8, y: y * cg.height / 8),
              pixel.3 > 128 else { return nil }
        return CompanionMediaSyntheticFixtures.gifColorIndex(r: pixel.0, g: pixel.1, b: pixel.2)
    }

    /// Partial frames are composited onto the canvas and disposal is honoured (ImageIO compositing, checked).
    func testPartialFramesAreCompositedWithDisposal() throws {
        let raw = CompanionMediaSyntheticFixtures.rawGIF(width: 8, height: 8, loop: 0, frames: [
            .init(width: 8, height: 8, pixels: Array(repeating: 0, count: 64)),                      // red, leave
            CompanionMediaSyntheticFixtures.solidFrame(width: 2, height: 2, x: 3, y: 3, color: 1, disposal: 2), // blue patch, then restore
            CompanionMediaSyntheticFixtures.solidFrame(width: 2, height: 2, x: 0, y: 0, color: 2)          // green corner
        ])
        XCTAssertEqual(CompanionMediaSyntheticFixtures.decodedGIFFrames(raw).count, 3, "Fixture is a valid 3-frame GIF")
        let image = try XCTUnwrap(CompanionAnimatedImage.decode(raw, maxPixelSize: 8))
        let frames = try XCTUnwrap(image.images)
        XCTAssertEqual(frames.count, 3)
        XCTAssertEqual(pixelColor(frames[1], x: 3, y: 3), 2, "Frame 2 shows its blue patch")
        XCTAssertEqual(pixelColor(frames[1], x: 0, y: 0), 0, "Frame 2 keeps the red canvas around the patch")
        XCTAssertEqual(pixelColor(frames[2], x: 0, y: 0), 1, "Frame 3 shows its green corner")
        XCTAssertNotEqual(pixelColor(frames[2], x: 3, y: 3), 2, "Frame 2's restore-to-background disposal removed the blue patch")
        XCTAssertEqual(pixelColor(frames[2], x: 6, y: 6), 0, "Untouched canvas stays red")
    }

    func testZeroAndTinyDelaysClampLikeBrowsers() throws {
        let raw = CompanionMediaSyntheticFixtures.rawGIF(width: 8, height: 8, loop: 0, frames: [
            CompanionMediaSyntheticFixtures.solidFrame(width: 8, height: 8, color: 0, delayCentiseconds: 0),
            CompanionMediaSyntheticFixtures.solidFrame(width: 8, height: 8, color: 1, delayCentiseconds: 1),
            CompanionMediaSyntheticFixtures.solidFrame(width: 8, height: 8, color: 2, delayCentiseconds: 5)
        ])
        let image = try XCTUnwrap(CompanionAnimatedImage.decode(raw, maxPixelSize: 8))
        XCTAssertEqual(image.duration, 0.25, accuracy: 0.001, "0 and 10 ms play as 100 ms; 50 ms is kept")
        XCTAssertEqual(image.images?.count, 25, "10 ms timeline: 10 + 10 + 5")
    }

    func testLoopCountSemantics() throws {
        func plays(_ loop: Int?) throws -> Int? {
            let raw = CompanionMediaSyntheticFixtures.rawGIF(width: 8, height: 8, loop: loop, frames: [
                CompanionMediaSyntheticFixtures.solidFrame(width: 8, height: 8, color: 0),
                CompanionMediaSyntheticFixtures.solidFrame(width: 8, height: 8, color: 1)
            ])
            return try XCTUnwrap(CompanionAnimatedImage.decode(raw, maxPixelSize: 8)).companionAnimationPlays
        }
        XCTAssertNil(try plays(0), "Loop count 0 loops forever")
        XCTAssertEqual(try plays(nil), 1, "No loop extension plays once")
        XCTAssertEqual(try plays(2), 3, "Loop count 2 repeats twice after the first play")
    }

    func testFiniteLoopEndsOnLastFrameAndReleasesDisplayLink() async throws {
        let raw = CompanionMediaSyntheticFixtures.rawGIF(width: 8, height: 8, loop: nil, frames: [
            CompanionMediaSyntheticFixtures.solidFrame(width: 8, height: 8, color: 0, delayCentiseconds: 5),
            CompanionMediaSyntheticFixtures.solidFrame(width: 8, height: 8, color: 1, delayCentiseconds: 5)
        ])
        let image = try XCTUnwrap(CompanionAnimatedImage.decode(raw, maxPixelSize: 8))
        let (window, _, close) = try CompanionMediaRouteHarness.host(Color.clear)
        teardown.append(close)
        let view = CompanionAnimatedImageUIView(frame: CGRect(x: 0, y: 0, width: 32, height: 32), notifications: NotificationCenter())
        window.addSubview(view)
        view.configure(image: image, playing: true, fill: false)
        XCTAssertTrue(view.isPlaying)
        let ended = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) { view.isFinished }
        XCTAssertTrue(ended, "A play-once GIF finishes")
        XCTAssertFalse(view.isPlaying, "No display link after the last play")
        XCTAssertEqual(view.frameIndex, 1, "Ends on the last frame")
    }

    func testOverBoundsGIFsFallBackToALabelledStill() throws {
        let tooManyFrames = CompanionMediaSyntheticFixtures.animatedGIF(side: 8, frames: CompanionAnimatedImage.maximumFrames + 1)
        let hugeCanvas = CompanionMediaSyntheticFixtures.rawGIF(width: 5000, height: 5000, loop: 0, frames: [
            CompanionMediaSyntheticFixtures.solidFrame(width: 1, height: 1, color: 0),
            CompanionMediaSyntheticFixtures.solidFrame(width: 1, height: 1, color: 1)
        ])
        for (name, data) in [("frame cap", tooManyFrames), ("canvas cap", hugeCanvas)] {
            XCTAssertTrue(CompanionAnimatedImage.isAnimated(data), name)
            XCTAssertNil(CompanionAnimatedImage.decode(data, maxPixelSize: 300), "\(name): no animated decode past the bound")
            // Observed (R3b): ImageIO refuses even a still of the 5000x5000 canvas; the tile keeps its placeholder.
            guard let still = CompanionImageThumbnail.decode(data, maxPixelSize: 300) else {
                XCTAssertEqual(name, "canvas cap", "Only the oversized canvas may be undecodable")
                continue
            }
            XCTAssertNil(still.images, "\(name): one still frame, not a truncated animation")
            XCTAssertTrue(still.companionAnimationOmitted, "\(name): the still is labelled as not animated")
        }
        let png = try XCTUnwrap(CompanionImageThumbnail.decode(CompanionSampleImage.png(index: 0), maxPixelSize: 300))
        XCTAssertFalse(png.companionAnimationOmitted, "Ordinary stills carry no label")
        XCTAssertNil(CompanionImageThumbnail.status(for: png))
        XCTAssertEqual(CompanionImageThumbnail.status(for: CompanionImageThumbnail.decode(tooManyFrames, maxPixelSize: 300)),
                       CompanionAnimationPolicy.omittedDescription)
    }

    /// The undecodable oversized canvas isn't silently blank: the tile's accessibility value says so.
    func testUndecodableImageReportsThatItCouldNotBeShown() async throws {
        let hugeCanvas = CompanionMediaSyntheticFixtures.rawGIF(width: 5000, height: 5000, loop: 0, frames: [
            CompanionMediaSyntheticFixtures.solidFrame(width: 1, height: 1, color: 0),
            CompanionMediaSyntheticFixtures.solidFrame(width: 1, height: 1, color: 1)
        ])
        var reported: String??
        let (_, _, close) = try CompanionMediaRouteHarness.host(
            CompanionImageThumbnail(data: hugeCanvas, onStatus: { reported = .some($0) }).frame(width: 96, height: 96))
        teardown.append(close)
        let done = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) { reported != nil }
        XCTAssertTrue(done, "The thumbnail reports its outcome")
        if CompanionImageThumbnail.decode(hugeCanvas, maxPixelSize: 300) == nil {
            XCTAssertEqual(reported, .some(CompanionImageThumbnail.undecodableDescription), "Undecodable: the tile's accessibility value says it couldn't be shown")
        } else {
            XCTAssertEqual(reported, .some(CompanionAnimationPolicy.omittedDescription), "Decodable still: labelled not animated")
        }
    }

    func testStaleDecodeNeverReplacesTheNewerImage() async throws {
        let slow = CompanionMediaSyntheticFixtures.animatedGIF(side: 1600, frames: 40)
        let still = CompanionMediaSyntheticFixtures.solidPNG(colorIndex: 2)
        let source = ThumbnailSource(slow)
        let (window, _, close) = try CompanionMediaRouteHarness.host(ThumbnailHost(source: source))
        teardown.append(close)
        try await Task.sleep(for: .milliseconds(30))
        source.data = still
        try await Task.sleep(for: .seconds(3))
        let colors = await CompanionMediaRouteHarness.observedColors(in: window, duration: .milliseconds(600))
        XCTAssertEqual(Set(colors.compactMap { $0 }), [2], "Only the newer image shows after the older decode completes: \(colors)")
    }

    func testBackgroundStopsAndForegroundResumesWithoutAnyDisplayLinkInBetween() throws {
        let image = try XCTUnwrap(CompanionAnimatedImage.decode(gif, maxPixelSize: 64))
        let center = NotificationCenter()
        let (window, _, close) = try CompanionMediaRouteHarness.host(Color.clear)
        teardown.append(close)
        let view = CompanionAnimatedImageUIView(frame: CGRect(x: 0, y: 0, width: 64, height: 64), notifications: center)
        window.addSubview(view)
        view.configure(image: image, playing: true, fill: false)
        XCTAssertTrue(view.isPlaying)
        let scene = try XCTUnwrap(window.windowScene)
        center.post(name: UIScene.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(view.isPlaying, "Another scene's background does not pause this one")
        center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        XCTAssertFalse(view.isPlaying, "Backgrounded: no display link")
        view.configure(image: image, playing: true, fill: false)
        XCTAssertFalse(view.isPlaying, "SwiftUI updates while backgrounded don't restart it")
        center.post(name: UIScene.willEnterForegroundNotification, object: scene)
        XCTAssertTrue(view.isPlaying, "Foreground resumes")
    }

    func testReduceMotionShowsFrameZeroWithNoDisplayLink() async throws {
        let image = try XCTUnwrap(CompanionAnimatedImage.decode(gif, maxPixelSize: 64))
        let (window, _, close) = try CompanionMediaRouteHarness.host(Color.clear)
        teardown.append(close)
        let view = CompanionAnimatedImageUIView(frame: CGRect(x: 0, y: 0, width: 64, height: 64), notifications: NotificationCenter())
        window.addSubview(view)
        view.configure(image: image, playing: true, fill: false)
        let advanced = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(2)) { view.frameIndex != 0 }
        XCTAssertTrue(advanced, "Animating before Reduce Motion")
        view.configure(image: image, playing: false, reduceMotion: true, fill: false)
        XCTAssertFalse(view.isPlaying, "Reduce Motion: no display link")
        XCTAssertEqual(view.frameIndex, 0, "Reduce Motion shows frame 0")
    }

    func testCopyKeepsTheOriginalGIFBytesOnlyForAnimatedGIFs() throws {
        let animated = try XCTUnwrap(CompanionAnimatedImage.decode(gif, maxPixelSize: 300))
        XCTAssertEqual(CompanionAnimatedImage.pasteboardGIF(for: animated, original: gif), gif, "Animated: the exact original bytes")
        let png = CompanionSampleImage.png(index: 0)
        let still = try XCTUnwrap(CompanionImageThumbnail.decode(png, maxPixelSize: 300))
        XCTAssertNil(CompanionAnimatedImage.pasteboardGIF(for: still, original: png), "Stills keep copying pixels as before")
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

@Observable private final class ThumbnailSource {
    var data: Data
    init(_ data: Data) { self.data = data }
}

private struct ThumbnailHost: View {
    let source: ThumbnailSource
    var body: some View { CompanionImageThumbnail(data: source.data).frame(width: 200, height: 200) }
}
