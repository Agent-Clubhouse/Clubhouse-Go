import XCTest
import SwiftUI
import UIKit
import ClubhouseTransport
@testable import ClubhouseGo

/// Hosted HTML chips, previews, thumbnails and row actions inside the settled transcript (Refs #1313).
@MainActor final class CompanionSettledHostHTMLChipTests: CompanionSettledHostTestCase {
    // MARK: - 4. Viewport-Driven HTML Chip Visibility & Disclosure Expansion Height Update

    func testViewportVisibilityDrivesSettledHTMLChipAndDisclosureExpansionResizesSettledHost() async throws {
        let visibility = CompanionTranscriptViewportVisibility()
        let topToken = visibility.token(for: "row-0")
        let bottomToken = visibility.token(for: "row-50")
        let frames: [String: ClosedRange<Double>] = [
            "row-0": 0...100,
            "row-50": 5000...5100
        ]
        // Initially scrolled to bottom -> only row-50 is visible.
        func scroll(to offset: Double) {
            visibility.update(frames: frames, metrics: .init(offset: offset, contentHeight: 5_100, containerHeight: 800))
        }
        scroll(to: 4_500)
        XCTAssertFalse(topToken.isVisible)
        XCTAssertTrue(bottomToken.isVisible)

        // Scroll up to top -> row-0 flips visible, row-50 flips off.
        scroll(to: 0)
        XCTAssertTrue(topToken.isVisible)
        XCTAssertFalse(bottomToken.isVisible)

        // Mounted settled disclosure expansion: expanding a settled tool card must grow the settled host height
        // and shift following rows down with zero overlap.
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let longOutput = (0..<20).map { "Output line \($0): detailed tool log content" }.joined(separator: "\n")
        store.apply(.timeline(target, items: [
            .tool(.init(id: "expand-tool", name: "Bash", summary: "Run command", output: longOutput, state: .completed)),
            .message(.init(id: "after-tool", role: .assistant, text: "Row immediately below expanded tool")),
            .message(.init(id: "tail-msg", role: .assistant, text: "Tail message"))
        ], sequence: 4_000, reset: true, sessionID: "disclosure-resize"))

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 25)
        let toolRowID = try XCTUnwrap(bookmark.viewport.frames.keys.first { $0.contains("expand-tool") },
                                      "Settled tool/activity row must publish its frame via CompanionLayoutFrameSink")
        let toolFrameBefore = try XCTUnwrap(bookmark.viewport.frames[toolRowID])
        let afterFrameBefore = try XCTUnwrap(bookmark.viewport.frames["message:after-tool"])
        let collapsedHeight = toolFrameBefore.upperBound - toolFrameBefore.lowerBound

        // Expand the settled tool/activity card (if quiet-folded into an activity group, open both the group and tool).
        let expansion = store.transcriptExpansion(for: target)
        expansion.state(key: toolRowID).open = true
        expansion.state(key: "tool:expand-tool").open = true
        for _ in 0..<80 {
            window.layoutIfNeeded()
            if let f = bookmark.viewport.frames[toolRowID], f.upperBound - f.lowerBound > collapsedHeight + 80 {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let toolFrameAfter = try XCTUnwrap(bookmark.viewport.frames[toolRowID])
        let afterFrameAfter = try XCTUnwrap(bookmark.viewport.frames["message:after-tool"])
        let expandedHeight = toolFrameAfter.upperBound - toolFrameAfter.lowerBound
        XCTAssertGreaterThan(expandedHeight, collapsedHeight + 80,
                             "Expanded settled tool card must grow the settled host height")
        XCTAssertGreaterThanOrEqual(afterFrameAfter.lowerBound, toolFrameAfter.upperBound - 1,
                                    "Row below expanded settled tool must shift down with zero overlap")
        XCTAssertGreaterThan(afterFrameAfter.lowerBound, afterFrameBefore.lowerBound + 80)
    }

    /// Expanding settled activity must resize the outer scroll range, not just the child row frames.
    /// Otherwise a following live tool can move below the reachable bottom while its updates stream.
    func testSettledDisclosureResizesOuterScrollRangeWhileTailStreams() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let output = (0..<30).map { "Output line \($0): settled disclosure height regression" }.joined(separator: "\n")
        store.apply(.timeline(target, items: [
            .message(.init(id: "resize-prompt", role: .user, text: "Inspect the output")),
            .tool(.init(id: "resize-tool", name: "Bash", summary: "Settled command", output: output, state: .completed)),
            .message(.init(id: "resize-after", role: .assistant, text: "Finished inspecting")),
            .message(.init(id: "resize-live", role: .assistant, text: "Streaming reply", isStreaming: true)),
            .tool(.init(id: "resize-live-tool", name: "Bash", summary: "Live command", output: "Step 0", state: .running))
        ], sequence: 4_100, reset: true, sessionID: "disclosure-outer-range"))
        let bookmark = store.readingBookmark(for: target)
        bookmark.position.followsLatest = false
        bookmark.position.offset = 0

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        var hostUpdates = 0
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdates += 1 }
        defer {
            CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }
        try await pump(window, cycles: 30)
        let settled = try XCTUnwrap(findSettledHostController(in: host))
        let scroll = try XCTUnwrap(findScrollView(in: host.view))
        let rowID = try XCTUnwrap(bookmark.viewport.frames.keys.first { $0.contains("resize-tool") })
        let collapsedFrame = try XCTUnwrap(bookmark.viewport.frames[rowID])
        let collapsedContentHeight = scroll.contentSize.height
        let collapsedHostHeight = settled.view.bounds.height
        hostUpdates = 0

        let expansion = store.transcriptExpansion(for: target)
        expansion.state(key: rowID).open = true
        expansion.state(key: "tool:resize-tool").open = true
        for step in 1...5 {
            store.apply(.upsert(target, .tool(.init(id: "resize-live-tool", name: "Bash", summary: "Live command",
                output: "Step \(step)", state: .running)), sequence: 4_100 + step))
            try await pump(window, cycles: 5)
        }
        let expandedFrame = try XCTUnwrap(bookmark.viewport.frames[rowID])
        let growth = (expandedFrame.upperBound - expandedFrame.lowerBound)
            - (collapsedFrame.upperBound - collapsedFrame.lowerBound)
        XCTAssertGreaterThan(growth, 200, "Fixture must substantially expand a settled row")
        XCTAssertEqual(settled.view.bounds.height - collapsedHostHeight, growth, accuracy: 1,
                       "The representable must allocate the expanded child's full height")
        XCTAssertGreaterThanOrEqual(scroll.contentSize.height - collapsedContentHeight, growth - 1,
                                    "The native scroll range must include the expanded settled content")
        let child = try XCTUnwrap(settled.hostingController?.view)
        XCTAssertEqual(child.bounds.height, settled.view.bounds.height, accuracy: 1,
                       "Child and outer host must agree on the allocated height")
        let tailFrame = try XCTUnwrap(bookmark.viewport.frames.keys.first { $0.contains("resize-live-tool") }
            .flatMap { bookmark.viewport.frames[$0] })
        XCTAssertLessThanOrEqual(tailFrame.upperBound, Double(scroll.contentSize.height) + 1,
                                 "The live activity must stay within reachable scroll content")
        XCTAssertEqual(hostUpdates, 0, "Disclosure sizing and streaming must preserve settled root isolation")

        expansion.state(key: rowID).open = false
        try await pump(window, cycles: 25)
        XCTAssertEqual(settled.view.bounds.height, collapsedHostHeight, accuracy: 1,
                       "Collapsing must also release the outer host's extra height")
        XCTAssertEqual(scroll.contentSize.height, collapsedContentHeight, accuracy: 1,
                       "Collapsing must restore the native scroll range")
    }

    // MARK: - 8. Settled Previews, End-to-End Scroll-Into-View HTML Chip & Failed-Delivery Retry

    /// Verifies settled rows can open an image preview, an HTML preview, and an external link cleanly
    /// across the child `UIHostingController` boundary.
    func testSettledRowsOpenImageHTMLAndExternalLinkPreviews() async throws {
        let mock = SettledHostMockService()
        mock.confirmedPaths = ["settled-preview.html"]
        mock.htmlBody = "<h1>Settled HTML Preview</h1>"
        let store = CompanionStore(service: mock)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        for index in hosts.indices { hosts[index].richContentAvailable = true }
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let localImage = CompanionMessageImage(
            id: "settled-img-1",
            mimeType: "image/png",
            name: "settled.png",
            local: CompanionImageBytes(CompanionSampleImage.png(index: 0))
        )
        store.apply(.timeline(target, items: [
            .message(.init(id: "settled-img-msg", role: .user, text: "Settled image", images: [localImage])),
            .message(.init(id: "settled-html-msg", role: .assistant, text: "Inspect `settled-preview.html` and [docs](https://example.test/settled).")),
            .message(.init(id: "tail-msg", role: .assistant, text: "Live tail", isStreaming: true))
        ], sequence: 15_000, reset: true, sessionID: "settled-previews"))

        var openedPreviews: [CompanionContentReference] = []
        var openedExternalURLs: [URL] = []
        var openHTMLChip: (@MainActor () -> Void)?
        var openImageTile: (@MainActor () -> Void)?
        var openExternalLink: (@MainActor (URL) -> Void)?

        let oldChipProbe = CompanionContentChipProbe.record
        let oldEnvProbe = CompanionSettledEnvironmentProbe.onSettledRow
        let oldImageProbe = CompanionSettledEnvironmentProbe.onSettledImageTile
        CompanionContentChipProbe.record = { reference, open, _ in
            if reference.label == "settled-preview.html" { openHTMLChip = open }
        }
        CompanionSettledEnvironmentProbe.onSettledRow = { _, opener in
            openExternalLink = opener
        }
        CompanionSettledEnvironmentProbe.onSettledImageTile = { imageID, open in
            if imageID == "settled-img-1" { openImageTile = open }
        }

        let rootPreview = CompanionRootContentPreviewAction(
            open: { request in openedPreviews.append(request.reference) },
            dismissForTarget: { _ in }
        )

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }
        .environment(\.scenePhase, .active)
        .environment(\.companionRootContentPreview, rootPreview)
        .environment(\.openURL, OpenURLAction { url in
            openedExternalURLs.append(url)
            return .handled
        }))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            CompanionContentChipProbe.record = oldChipProbe
            CompanionSettledEnvironmentProbe.onSettledRow = oldEnvProbe
            CompanionSettledEnvironmentProbe.onSettledImageTile = oldImageProbe
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        for _ in 0..<80 where openHTMLChip == nil || openImageTile == nil || openExternalLink == nil {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }

        // 1. Open HTML chip from settled row.
        try XCTUnwrap(openHTMLChip, "Settled HTML chip must mount and expose its open action")()
        XCTAssertTrue(openedPreviews.contains(.file("settled-preview.html")),
                      "Tapping an HTML chip in settled history must open its preview via companionRootContentPreview")

        // 2. Open image preview from settled user image tile.
        try XCTUnwrap(openImageTile, "Settled image tile must mount and expose its open action")()
        XCTAssertTrue(openedPreviews.contains(.localImage("settled-img-1")),
                      "Tapping an image tile in settled history must open its preview via companionRootContentPreview")

        // 3. Open external link from settled row.
        let externalURL = try XCTUnwrap(URL(string: "https://example.test/settled"))
        try XCTUnwrap(openExternalLink)(externalURL)
        XCTAssertTrue(openedExternalURLs.contains(externalURL),
                      "External markdown link in settled history must route through openURL")
    }

    /// End-to-end verification that an off-screen settled HTML chip stays unloaded while scrolled to bottom,
    /// then loads its 120x160 thumbnail and resizes the settled host with zero overlap once scrolled into view.
    func testSettledHTMLChipLoadsThumbnailAndResizesHostWhenScrolledIntoViewEndToEnd() async throws {
        // Keep the mounted warm-up WKWebView alive until the chip finishes its 4 s thumbnail render (#1323).
        let releaseWarmUp = try await CompanionHTMLWebKitTestSupport.warmUpAndHold(in: self)
        defer { releaseWarmUp() }

        let mock = SettledHostMockService()
        mock.confirmedPaths = ["top-scroll-preview.html"]
        mock.htmlBody = "<style>body{margin:0;background:#1e40af;color:white;font:24px sans-serif}</style><h1>Scrolled In</h1>"
        let store = CompanionStore(service: mock)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        for index in hosts.indices { hosts[index].richContentAvailable = true }
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        var items: [CompanionTimelineItem] = [
            .message(.init(id: "top-0", role: .user, text: "First message")),
            .message(.init(id: "top-html", role: .assistant, text: "Inspect `top-scroll-preview.html`.")),
            .message(.init(id: "top-after-html", role: .assistant, text: "Row immediately below scrolled-in HTML chip."))
        ]
        for index in 3..<38 {
            items.append(.message(.init(
                id: "filler-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "Filler transcript paragraph \(index)\nSecond line of filler \(index)\nThird line of filler \(index)."
            )))
        }
        items.append(.message(.init(id: "html-live", role: .assistant, text: "Streaming tail", isStreaming: true)))
        store.apply(.timeline(target, items: items, sequence: 16_000, reset: true, sessionID: "html-scroll-in"))

        var stopJump: (@MainActor (String?, Bool) -> Void)?
        let oldStop = CompanionReadingRestoreProbe.stopJumpController
        CompanionReadingRestoreProbe.stopJumpController = { t, handler in if t == target { stopJump = handler } }
        defer { CompanionReadingRestoreProbe.stopJumpController = oldStop }

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 430, height: 932))
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        let mounted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.frames["message:top-html"] != nil
                && stopJump != nil
        }
        XCTAssertTrue(mounted)
        try await pump(window, cycles: 10)

        // At bottom, `top-html` is off-screen -> must NOT have rendered its 160 pt thumbnail yet.
        let offscreenFrame = try XCTUnwrap(bookmark.viewport.frames["message:top-html"])
        let offscreenHeight = offscreenFrame.upperBound - offscreenFrame.lowerBound
        XCTAssertLessThan(offscreenHeight, 150, "Off-screen settled HTML chip must stay unloaded while scrolled to bottom")
        XCTAssertEqual(mock.htmlContentFetchCount, 0, "Off-screen settled HTML chip must not fetch HTML bytes while out of view")

        // Scroll to `top-html` through the real jump controller so SwiftUI's `scrollPosition` leaves
        // `edge: .bottom` (preventing iOS 26.5 from snapping back to bottom and cancelling the render task).
        try XCTUnwrap(stopJump)("message:top-html", false)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            if let f = bookmark.viewport.frames["message:top-html"], (f.upperBound - f.lowerBound) >= 155 {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let loadedFrame = try XCTUnwrap(bookmark.viewport.frames["message:top-html"])
        let afterFrame = try XCTUnwrap(bookmark.viewport.frames["message:top-after-html"])
        XCTAssertGreaterThanOrEqual(loadedFrame.upperBound - loadedFrame.lowerBound, 155,
                                    "Scrolling a settled HTML chip into view must trigger thumbnail render and grow the settled host")
        XCTAssertGreaterThanOrEqual(afterFrame.lowerBound, loadedFrame.upperBound - 1,
                                    "Row below scrolled-in HTML chip must shift down with zero overlap")
        XCTAssertGreaterThan(mock.htmlContentFetchCount, 0,
                             "Scrolling the settled HTML chip into view must fetch its HTML content")

        let scroll = try XCTUnwrap(findScrollView(in: host.view))
        let loadedContentHeight = scroll.contentSize.height
        let loadedFetchCount = mock.htmlContentFetchCount
        let settled = try XCTUnwrap(findSettledHostController(in: host))
        let visibility = try XCTUnwrap(settled.hostingController?.rootView.refs.viewportVisibility)
        var hostUpdates = 0
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdates += 1 }
        defer { CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate }

        // Leave the loaded chip behind while a distinct tail keeps streaming. Previously the
        // visibility transition discarded its thumbnail and shrank settled history, then grew it
        // again on re-entry; four chips could exactly cancel a downward reading drag (Refs #1313).
        try XCTUnwrap(stopJump)("message:filler-37", true)
        let leftViewport = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !visibility.isVisible("message:top-html") && !bookmark.viewport.isRestoring
        }
        XCTAssertTrue(leftViewport, "Fixture must actually leave the HTML row offscreen")
        for step in 1...5 {
            store.apply(.textDelta(target, messageID: "html-live", text: " update", sequence: 16_000 + step))
            try await pump(window, cycles: 5)
        }
        let offscreenLoadedFrame = try XCTUnwrap(bookmark.viewport.frames["message:top-html"])
        XCTAssertEqual(offscreenLoadedFrame.upperBound - offscreenLoadedFrame.lowerBound,
                       loadedFrame.upperBound - loadedFrame.lowerBound, accuracy: 1,
                       "Leaving the viewport must preserve an already-loaded thumbnail's layout")
        XCTAssertGreaterThanOrEqual(scroll.contentSize.height, loadedContentHeight - 1,
                                    "Offscreen thumbnail release must not shrink the scroll range")
        XCTAssertEqual(mock.htmlContentFetchCount, loadedFetchCount, "Offscreen chips must not fetch again")

        try XCTUnwrap(stopJump)("message:top-html", false)
        let returned = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return visibility.isVisible("message:top-html") && !bookmark.viewport.isRestoring
        }
        XCTAssertTrue(returned)
        try await pump(window, cycles: 10)
        let returnedFrame = try XCTUnwrap(bookmark.viewport.frames["message:top-html"])
        XCTAssertEqual(returnedFrame.upperBound - returnedFrame.lowerBound,
                       loadedFrame.upperBound - loadedFrame.lowerBound, accuracy: 1,
                       "Re-entering must not grow an already-loaded HTML chip")
        XCTAssertEqual(mock.htmlContentFetchCount, loadedFetchCount)
        XCTAssertEqual(hostUpdates, 0, "HTML visibility and tail streaming must preserve settled root isolation")
    }

    /// Verifies a settled user message transitioning to `.failed` remains visible inside the settled host
    /// and retrying sends the command cleanly through `CompanionService.send`.
    func testSettledFailedUserMessageStaysVisibleAndRetrySendsCommand() async throws {
        let mock = SettledHostMockService()
        let store = CompanionStore(service: mock)
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let failedMsg = CompanionMessage(
            id: "settled-failed-user",
            role: .user,
            text: "Please rerun the tests",
            delivery: .failed("Disconnected before send"),
            clientCommandID: "cmd-retry-1"
        )
        store.apply(.timeline(target, items: [
            .message(.init(id: "u-0", role: .assistant, text: "Earlier reply")),
            .message(failedMsg),
            .message(.init(id: "u-tail", role: .assistant, text: "Latest tail"))
        ], sequence: 17_000, reset: true, sessionID: "failed-retry"))

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 25)
        let failedFrame = try XCTUnwrap(bookmark.viewport.frames["message:settled-failed-user"],
                                        "Failed user message in settled history must stay mounted and visible")
        XCTAssertGreaterThan(failedFrame.upperBound - failedFrame.lowerBound, 40)

        // Retry the failed settled user message and verify `service.send` receives it.
        await store.retry(messageID: failedMsg.id, target: target)
        try await pump(window, cycles: 15)
        XCTAssertEqual(mock.sentTexts, ["Please rerun the tests"],
                       "Retrying a failed settled user message must deliver the command through CompanionService.send")
    }

    /// Regression for content-addressed image thumbnail cache: two images with the exact same `id`,
    /// `mediaRef`, and byte length but different pixels must never collide in `decodedCache` (whether
    /// mounted in a different chat/host or replacing an existing tile in place).
    func testImageThumbnailCacheSeparatesSameIDAndEqualByteLengthDifferentPixels() async throws {
        let redData = Self.makeSolidBMP(red: 235, green: 20, blue: 20)
        let blueData = Self.makeSolidBMP(red: 20, green: 20, blue: 235)
        XCTAssertEqual(redData.count, blueData.count, "Test images must have identical byte counts")
        XCTAssertNotEqual(redData, blueData)

        let sharedID = "same-image-\(UUID().uuidString)"
        let sharedRef = "same-media-ref-\(UUID().uuidString)"
        let redImage = CompanionMessageImage(
            id: sharedID,
            mediaRef: sharedRef,
            name: "photo.bmp",
            local: CompanionImageBytes(redData)
        )
        let blueImage = CompanionMessageImage(
            id: sharedID,
            mediaRef: sharedRef,
            name: "photo.bmp",
            local: CompanionImageBytes(blueData)
        )

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 240, height: 240))
        let host = UIHostingController(rootView: CompanionMessageImages(images: [redImage]))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
        }

        // Wait for the red image to decode and render on screen.
        let redPixel = try await waitForRenderedCenterPixel(in: host.view, window: window) { $0.r > 180 && $0.b < 80 }
        XCTAssertGreaterThan(redPixel.r, 180, "Initial tile must render red pixels (got \(redPixel))")
        XCTAssertLessThan(redPixel.b, 80, "Initial tile must not be blue (got \(redPixel))")

        // Case 1: Separate mount (e.g. another chat or computer) with the exact same id, mediaRef, and byte count.
        let secondHost = UIHostingController(rootView: CompanionMessageImages(images: [blueImage]))
        window.rootViewController = secondHost
        let blueSeparatePixel = try await waitForRenderedCenterPixel(in: secondHost.view, window: window) { $0.b > 180 && $0.r < 80 }
        XCTAssertGreaterThan(blueSeparatePixel.b, 180,
                             "Separate image with same id, mediaRef, and byte count must render its own blue pixels (got \(blueSeparatePixel))")
        XCTAssertLessThan(blueSeparatePixel.r, 80,
                          "Separate image must never reuse stale red pixels from another image (got \(blueSeparatePixel))")

        // Case 2: In-place replacement of the same tile from red -> blue with identical id, mediaRef, and byte count.
        let inPlaceHost = UIHostingController(rootView: CompanionMessageImages(images: [redImage]))
        window.rootViewController = inPlaceHost
        _ = try await waitForRenderedCenterPixel(in: inPlaceHost.view, window: window) { $0.r > 180 && $0.b < 80 }
        inPlaceHost.rootView = CompanionMessageImages(images: [blueImage])
        let finalPixel = try await waitForRenderedCenterPixel(in: inPlaceHost.view, window: window) { $0.b > 180 && $0.r < 80 }
        XCTAssertGreaterThan(finalPixel.b, 180, "In-place equal-length image replacement must render new blue pixels (got \(finalPixel))")
        XCTAssertLessThan(finalPixel.r, 80)
    }

    /// Regression: swapping a mounted tile to a fresh `CompanionImageBytes` box holding identical
    /// `Data` (as happens after the store's 24-image LRU evicts and re-fetches) must keep showing
    /// the thumbnail instead of going permanently blank because `.task(id: data)` did not re-run.
    func testImageThumbnailFreshBoxWithIdenticalBytesDoesNotGoBlank() async throws {
        let redData = Self.makeSolidBMP(red: 235, green: 20, blue: 20)
        let sharedID = "same-bytes-img-\(UUID().uuidString)"
        let sharedRef = "same-bytes-ref-\(UUID().uuidString)"
        let firstBox = CompanionImageBytes(redData)
        let freshBoxWithIdenticalData = CompanionImageBytes(redData)
        XCTAssertFalse(firstBox === freshBoxWithIdenticalData)
        XCTAssertEqual(firstBox.data, freshBoxWithIdenticalData.data)

        let firstImage = CompanionMessageImage(id: sharedID, mediaRef: sharedRef, name: "photo.bmp", local: firstBox)
        let refreshedImage = CompanionMessageImage(id: sharedID, mediaRef: sharedRef, name: "photo.bmp", local: freshBoxWithIdenticalData)

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 240, height: 240))
        let host = UIHostingController(rootView: CompanionMessageImages(images: [firstImage]))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
        }

        let initialPixel = try await waitForRenderedCenterPixel(in: host.view, window: window) { $0.r > 180 && $0.b < 80 }
        XCTAssertGreaterThan(initialPixel.r, 180)

        // Swap in a distinct CompanionImageBytes instance carrying identical Data.
        host.rootView = CompanionMessageImages(images: [refreshedImage])
        try await pump(window, cycles: 15)
        let refreshedPixel = try await waitForRenderedCenterPixel(in: host.view, window: window) { $0.r > 180 && $0.b < 80 }
        XCTAssertGreaterThan(refreshedPixel.r, 180,
                             "Fresh CompanionImageBytes with identical Data must keep rendering the image instead of going blank (got \(refreshedPixel))")
        XCTAssertLessThan(refreshedPixel.b, 80)
    }

    /// End-to-end test: a settled row referencing a file that is initially missing renders no chip;
    /// during a live turn a tool creates the file (0 mid-turn host rebuilds while `statRevision` is
    /// frozen), and once the turn finishes and settles, `statRevision` catches up and the file chip
    /// appears on the settled row.
    func testMissingSettledFileChipAppearsAfterToolCreatesFileMidTurn() async throws {
        let service = SettledHostMockService()
        service.confirmedPaths = []
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        for index in hosts.indices { hosts[index].richContentAvailable = true }
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let createdPath = "created-mid-turn.swift"
        let sessionID = "missing-file-appears"
        var projector = CompanionChatProjector()
        var seq = 1
        func applyWire(_ type: String, data: [String: AnnexJSON], feedStore: Bool = true) {
            let prevSession = projector.sessionID
            let event: AnnexJSON = .object([
                "sessionId": .string(sessionID), "seq": .integer(Int64(seq)),
                "type": .string(type), "data": .object(data)
            ])
            seq += 1
            projector.apply(event)
            if feedStore {
                store.apply(projector.liveUpdate(for: event, target: target, previousSessionID: prevSession))
            }
        }

        for index in 0..<8 {
            if index == 4 {
                applyWire("agent_message", data: [
                    "messageId": .string("mf-\(index)"),
                    "text": .string("Once ready, inspect `\(createdPath)`.")
                ], feedStore: false)
            } else {
                applyWire(index.isMultiple(of: 2) ? "user_message" : "agent_message", data: [
                    "messageId": .string("mf-\(index)"),
                    "text": .string("Context row \(index).")
                ], feedStore: false)
            }
        }
        store.apply(.timeline(target, items: projector.items, sequence: projector.lastSequence, reset: true, sessionID: sessionID))

        var recordedChips: Set<CompanionRawPath> = []
        let oldChipProbe = CompanionContentChipProbe.record
        CompanionContentChipProbe.record = { ref, _, _ in
            recordedChips.insert(CompanionRawPath(ref.id))
        }
        var hostUpdates = 0
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdates += 1 }

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionContentChipProbe.record = oldChipProbe
            CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        try await pump(window, cycles: 35)
        let targetChipKey = CompanionRawPath(CompanionContentReference.file(createdPath).id)
        XCTAssertFalse(recordedChips.contains(targetChipKey),
                       "Precondition: missing file must not render a chip before creation")

        // Live turn: tool creates the file on disk and completes mid-turn.
        hostUpdates = 0
        applyWire("agent_message_chunk", data: ["messageId": .string("mf-live"), "text": .string("Creating file...")])
        try await pump(window, cycles: 10)
        service.confirmedPaths = [createdPath]
        applyWire("tool_call", data: [
            "toolCallId": .string("mf-create"), "title": .string("Write"), "status": .string("in_progress"),
            "rawInput": .object(["file_path": .string(createdPath)])
        ])
        try await pump(window, cycles: 8)
        applyWire("tool_call_update", data: [
            "toolCallId": .string("mf-create"), "title": .string("Write"), "status": .string("completed"),
            "rawInput": .object(["file_path": .string(createdPath)]),
            "rawOutput": .string("Created `\(createdPath)`")
        ])
        try await pump(window, cycles: 12)
        XCTAssertEqual(hostUpdates, 0,
                       "Mid-turn tool creation must not rebuild the settled host while frozen statRevision holds")

        // End the turn: after quiet settle, frozen statRevision catches up, re-stats the settled row,
        // and the newly created file chip appears on the settled message.
        applyWire("turn_ended", data: ["stopReason": .string("end_turn")])
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline && !recordedChips.contains(targetChipKey) {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(recordedChips.contains(targetChipKey),
                      "After turn end and quiet settle, frozen statRevision must catch up so the newly created file chip appears")
    }
}
