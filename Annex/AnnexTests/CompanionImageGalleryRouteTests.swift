import SwiftUI
import WebKit
import XCTest
@testable import ClubhouseGo

@MainActor final class CompanionImageGalleryRouteTests: XCTestCase {
    private func relay(_ store: CompanionStore, _ target: CompanionTarget,
                       archive: String? = nil, root: CompanionRootContentPreviewAction? = nil) -> CompanionOpenURLRelay {
        let scope = CompanionOpenURLRelay.Scope(storeIdentity: ObjectIdentifier(store), target: target,
                                               archiveSessionID: archive, isArchive: archive != nil)
        let relay = CompanionOpenURLRelay(scope: scope)
        let rules = store.fileLinkRules(for: target)
        relay.update(store: store, archiveLinkRules: archive != nil ? rules : nil, rules: rules,
                     openExternalURL: OpenURLAction { _ in .discarded }, rootPreview: root)
        return relay
    }

    func testMountedImageChipsOnlyReadTheOpenedPageAndAnimateItsGIF() async throws {
        let service = CompanionMediaRouteService()
        let gif = CompanionMediaSyntheticFixtures.animatedGIF()
        service.contents["middle"] = .init(kind: "image", name: "middle.gif", mimeType: "image/gif", bytes: gif)
        let (store, target) = try await CompanionMediaRouteHarness.store(service)
        var open: (@MainActor () -> Void)?
        var request: CompanionRootContentPreviewRequest?
        CompanionContentChipProbe.record = { reference, action, _ in
            if reference == .image("middle") { open = action }
        }
        let chips = CompanionContentLinks(references: [.image("start"), .image("middle"), .image("end")])
            .companionContentPreviews(store: store, target: target)
            .environment(\.companionRootContentPreview, .init(open: { request = $0 }, dismissForTarget: { _ in }))
        let (_, _, close) = try CompanionMediaRouteHarness.host(chips)
        defer { CompanionContentChipProbe.record = nil; close(); store.shutdown() }
        let mounted = await CompanionMediaRouteHarness.waitUntil { open != nil }
        XCTAssertTrue(mounted)
        XCTAssertEqual(service.contentReads, 0)
        try XCTUnwrap(open)()
        let preview = try XCTUnwrap(request)
        XCTAssertEqual(preview.reference, .image("middle"))
        XCTAssertEqual(preview.gallery?.gallery.initialIndex, 1)
        let (window, _, dismiss) = try CompanionMediaRouteHarness.host(
            CompanionContentView(reference: preview.reference, store: store, target: target,
                                 archiveLinkRules: nil, gallery: preview.gallery, loaded: preview.loaded, close: {}))
        defer { dismiss() }
        let colors = try await CompanionMediaRouteHarness.displayedAnimationColors(in: window)
        XCTAssertGreaterThanOrEqual(CompanionMediaRouteHarness.summary(colors).distinct, 4)
        XCTAssertNotNil(CompanionMediaRouteHarness.dominantFixtureColor(in: window))
        XCTAssertEqual(service.contentReads, 1, "Off-screen pages must not read image bytes")
        XCTAssertEqual(preview.gallery?.relay?.details["image:middle"]?.animated, true)
        XCTAssertNil(preview.gallery?.relay?.details["image:start"])
    }

    func testMountedTileJoinsConfirmedLinksFromItsMessageAndRejectsRetiredTaps() async throws {
        let service = SettledHostMockService()
        let bytes = CompanionMediaSyntheticFixtures.solidPNG(colorIndex: 0, side: 80)
        let message = CompanionMessage(id: "user", role: .user, text: "[Blue](blue.png) [Missing](missing.png)",
            images: [.init(id: "tile", local: CompanionImageBytes(bytes))])
        service.customHistoryItems = [.message(message)]
        service.confirmedPaths = ["blue.png", "different.png"]
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        defer { store.shutdown() }
        let scope = try XCTUnwrap(store.fileStatScope(for: target))
        await store.requestFileStats(service.confirmedPaths, in: scope)
        var tap: (@MainActor () -> Void)?
        var request: CompanionRootContentPreviewRequest?
        let previous = CompanionSettledEnvironmentProbe.onSettledImageTile
        defer { CompanionSettledEnvironmentProbe.onSettledImageTile = previous }
        CompanionSettledEnvironmentProbe.onSettledImageTile = { id, action in if id == "tile" { tap = action } }
        let tiles = CompanionMessageImages(images: message.images)
            .modifier(CompanionMessageImageLinks(message))
            .companionContentPreviews(store: store, target: target)
            .environment(\.companionRootContentPreview, .init(open: { request = $0 }, dismissForTarget: { _ in }))
        let (_, _, close) = try CompanionMediaRouteHarness.host(tiles)
        defer { close() }
        let ready = await CompanionMediaRouteHarness.waitUntil { tap != nil }
        XCTAssertTrue(ready)
        let open = try XCTUnwrap(tap)
        open()
        let preview = try XCTUnwrap(request?.gallery)
        XCTAssertEqual(preview.gallery.references, [.localImage("tile"), .link("blue.png")])
        XCTAssertEqual(preview.gallery.initialIndex, 0)
        request = nil
        preview.relay?.retire()
        open()
        XCTAssertNil(request)
    }

    @MainActor @Observable final class StreamingRow {
        var message: CompanionMessage
        init(_ message: CompanionMessage) { self.message = message }
    }

    func testMessageURLConsumerStaysSettledThroughStreamingAndFollowsTheParentRelay() async throws {
        @MainActor final class Reads {
            var rowBodies = 0
            var samples: [(relayID: UUID?, action: OpenURLAction)] = []
        }
        struct URLReader: View, Equatable {
            let reads: Reads
            @Environment(\.openURL) private var openURL
            @Environment(\.companionOpenURLRelay) private var relay
            nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.reads === rhs.reads }

            var body: some View {
                let _ = reads.samples.append((relay?.presentationID, openURL))
                Text("Settled links")
            }
        }

        struct Rows: View {
            let driver: StreamingRow
            let unscoped: Reads
            let reads: Reads
            var body: some View {
                let _ = reads.rowBodies += 1
                VStack {
                    URLReader(reads: unscoped).equatable()
                    URLReader(reads: reads).equatable()
                        .modifier(CompanionMessageImageLinks(driver.message))
                }
            }
        }
        let service = SettledHostMockService()
        let message = CompanionMessage(id: "links", role: .assistant, text: "[One](zen.png) [Two](blue.png)")
        service.customHistoryItems = [.message(message)]
        service.confirmedPaths = ["zen.png", "blue.png"]
        let target = CompanionPreviewService.target
        var hosts = CompanionPreviewService.hosts(now: .now)
        let index = try XCTUnwrap(hosts.firstIndex { $0.id == target.hostID })
        let store = CompanionStore(service: service)
        store.apply(.hosts(hosts))
        await store.load(target)
        defer { store.shutdown() }
        let reads = Reads()
        let unscoped = Reads()
        var request: CompanionRootContentPreviewRequest?
        let root = CompanionRootContentPreviewAction(open: { request = $0 }, dismissForTarget: { _ in })
        let driver = StreamingRow(message)
        let row = Rows(driver: driver, unscoped: unscoped, reads: reads)
            .companionContentPreviews(store: store, target: target)
            .environment(\.companionRootContentPreview, root)
        let (_, controller, close) = try CompanionMediaRouteHarness.host(row)
        defer { close() }
        let ready = await CompanionMediaRouteHarness.waitUntil { !reads.samples.isEmpty && !unscoped.samples.isEmpty }
        XCTAssertTrue(ready)
        // Allow the key window to activate before sampling the mounted row.
        try await Task.sleep(for: .milliseconds(150))
        driver.message.appendStreamingText(" warm-up")
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let first = try XCTUnwrap(reads.samples.last)
        let relayID = try XCTUnwrap(first.relayID)
        let initialReads = reads.samples.count
        let initialUnscopedReads = unscoped.samples.count
        // A streaming row can rebuild repeatedly with the same relay and message.
        // Its descendants must keep their existing URL action throughout.
        for step in 1...40 {
            let before = reads.rowBodies
            driver.message.appendStreamingText(" more")
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
            let updated = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(1)) { reads.rowBodies > before }
            guard updated else { return XCTFail("No row rebuild on step \(step)") }
        }
        XCTAssertEqual(unscoped.samples.count, initialUnscopedReads)
        XCTAssertEqual(reads.samples.count, initialReads, "A stable message and relay must not replace the settled URL action")

        // iOS 26 can refresh both environment readers when the presenter's
        // computer name changes. The message scope must add no refreshes.
        var rebuilds = 0
        let previous = CompanionConversationBuildProbe.recordContentPreviews
        defer { CompanionConversationBuildProbe.recordContentPreviews = previous }
        CompanionConversationBuildProbe.recordContentPreviews = { if $0 == target { rebuilds += 1 } }
        for step in 1...40 {
            let before = rebuilds
            hosts[index].name = "Studio \(step)"
            store.apply(.hosts(hosts))
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
            let updated = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(1)) { rebuilds > before }
            guard updated else { return XCTFail("No preview rebuild on step \(step)") }
        }
        XCTAssertGreaterThanOrEqual(rebuilds, 40)
        XCTAssertEqual(reads.samples.count - initialReads, unscoped.samples.count - initialUnscopedReads)
        XCTAssertTrue((reads.samples + unscoped.samples).allSatisfy { $0.relayID == relayID })
        let scope = try XCTUnwrap(store.fileStatScope(for: target))
        await store.requestFileStats(service.confirmedPaths, in: scope)
        first.action(try XCTUnwrap(URL(string: "blue.png")))
        XCTAssertEqual(request?.gallery?.relay?.presentationID, relayID)
        XCTAssertEqual(request?.gallery?.gallery.initialIndex, 1, "The original action still opens this message's gallery")
    }

    private static func firstDescendant<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        return view.subviews.firstNonNil { firstDescendant(type, in: $0) }
    }

    func testSandboxedSVGDrawsInsideTheGallery() async throws {
        // Warm and hold WebKit's helper processes outside the render budget, matching the HTML suites (#1323).
        let releaseWebKit = try await CompanionHTMLWebKitTestSupport.warmUpAndHold(in: self)
        defer { releaseWebKit() }
        let service = CompanionMediaRouteService()
        let svg = #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20"><rect width="20" height="20" fill="magenta"/></svg>"#
        service.contents["vector"] = .init(kind: "image", name: "vector.svg",
                                           mimeType: "image/svg+xml", bytes: Data(svg.utf8))
        let (store, target) = try await CompanionMediaRouteHarness.store(service)
        defer { store.shutdown() }
        let relay = relay(store, target)
        let gallery = try XCTUnwrap(CompanionImageGallery(opening: .image("vector"), confirmed: [.image("other"), .image("vector")]))
        XCTAssertTrue(relay.openPreview(gallery.initialReference, gallery: gallery))
        let request = try XCTUnwrap(relay.selection?.gallery)
        let viewer = CompanionContentView(reference: gallery.initialReference, store: store, target: target,
                                          archiveLinkRules: nil, gallery: request, loaded: { _ in }, close: {})
        let (window, _, close) = try CompanionMediaRouteHarness.host(viewer)
        defer { close() }
        // Passively wait for the zoom view's WKWebView to mount, size, and finish loading before sampling
        // pixels, sharing the existing 10 s deadline without replacing WebKit's navigationDelegate.
        var webViewLoaded = false
        let outcome = await MainQueueConditionPoll.run(timeout: 10) {
            guard let zoomView = Self.firstDescendant(CompanionZoomableImageScrollView.self, in: window),
                  let webView = Self.firstDescendant(WKWebView.self, in: zoomView),
                  webView.window === window,
                  webView.bounds.width > 0, webView.bounds.height > 0 else {
                return false
            }
            if !webViewLoaded {
                guard webView.url != nil, !webView.isLoading else { return false }
                webViewLoaded = true
            }
            return window.render().cgImage.flatMap { CompanionMediaSyntheticFixtures.centerColorIndex($0) } == 4
        }
        XCTAssertEqual(outcome, .met, "The vector's magenta center must be visible inside the outer zoom view")
        XCTAssertEqual(service.contentReads, 1)
    }

    func testInlineGalleryUsesOnlyConfirmedLinksInItsOwnMessageAndArchive() async throws {
        let service = SettledHostMockService()
        let first = CompanionMessage(id: "first", role: .assistant, text: "[One](zen.png) [Two](shared.png) `unknown.png`")
        let second = CompanionMessage(id: "second", role: .assistant, text: "[Two](shared.png) `last.gif`")
        let mixed = CompanionMessage(id: "mixed", role: .user, text: "[Two](shared.png)",
                                     images: [.init(id: "id", mediaRef: "photo")])
        service.customHistoryItems = [.message(first), .message(second), .message(mixed)]
        service.confirmedPaths = ["zen.png", "shared.png", "last.gif"]
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        defer { store.shutdown() }
        let scope = try XCTUnwrap(store.fileStatScope(for: target))
        await store.requestFileStats(service.confirmedPaths + ["unknown.png"], in: scope)
        let live = relay(store, target)
        XCTAssertNil(CompanionMessageImageLinks(.init(id: "plain", role: .assistant, text: "Plain text")).source)
        let modifier = CompanionStableOpenURLModifier(relay: live, source: CompanionMessageImageLinks(first).source)
        var appending = first
        appending.appendStreamingText(" `last.gif`")
        XCTAssertEqual(modifier, CompanionStableOpenURLModifier(relay: live, source: CompanionMessageImageLinks(appending).source))
        XCTAssertNotEqual(modifier, CompanionStableOpenURLModifier(relay: live, source: CompanionMessageImageLinks(second).source))
        XCTAssertNotEqual(modifier, CompanionStableOpenURLModifier(relay: relay(store, target), source: modifier.source))
        let url = try XCTUnwrap(URL(string: "shared.png"))
        func tap(_ message: CompanionMessage) -> CompanionImageGallery? {
            _ = live.handle(url, source: .live(id: message.id, generation: message.streamRevision.generation))
            return live.selection?.gallery?.gallery
        }
        XCTAssertEqual(tap(first)?.references, [.link("zen.png"), .link("shared.png")])
        XCTAssertEqual(tap(second)?.references, [.link("shared.png"), .file("last.gif")])
        XCTAssertEqual(tap(mixed)?.references, [.image("photo"), .link("shared.png")])
        _ = live.handle(url, source: .live(id: first.id, generation: UUID()))
        XCTAssertNil(live.selection?.gallery, "A recycled row must not acquire the replacement's siblings")
        let archive = relay(store, target, archive: "old")
        _ = archive.handle(url, source: .archive(first))
        XCTAssertNil(archive.selection?.gallery, "Live confirmations do not authorize archive siblings")
        let archiveScope = try XCTUnwrap(store.fileStatScope(for: target, rules: scope.rules, sessionID: "old"))
        await store.requestFileStats(service.confirmedPaths, in: archiveScope)
        _ = archive.handle(url, source: .archive(first))
        XCTAssertEqual(archive.selection?.gallery?.gallery.initialIndex, 1)
        let request = try XCTUnwrap(archive.selection?.gallery)
        archive.retire()
        XCTAssertFalse(archive.isCurrent(request, store: store))
        _ = archive.handle(url, source: .archive(first))
        XCTAssertNil(archive.selection)
    }

    func testRetirementRejectsHeldAndFutureGalleryReads() async throws {
        let service = CompanionMediaRouteService()
        service.holdsReads = true
        service.contents["held"] = .init(kind: "image", name: "held.png",
                                         bytes: CompanionMediaSyntheticFixtures.solidPNG(colorIndex: 0, side: 100))
        let (store, target) = try await CompanionMediaRouteHarness.store(service)
        defer { service.releaseAllReads(); store.shutdown() }
        let relay = relay(store, target)
        let gallery = try XCTUnwrap(CompanionImageGallery(opening: .image("held"), confirmed: [.image("held"), .image("next")]))
        XCTAssertTrue(relay.openPreview(gallery.initialReference, gallery: gallery))
        let request = try XCTUnwrap(relay.selection?.gallery)
        let viewer = CompanionContentView(reference: gallery.initialReference, store: store, target: target,
                                          archiveLinkRules: nil, gallery: request, loaded: { _ in }, close: {})
        let (window, _, close) = try CompanionMediaRouteHarness.host(viewer)
        defer { close() }
        let started = await CompanionMediaRouteHarness.waitUntil { service.heldReads.count == 1 }
        XCTAssertTrue(started)
        relay.retire()
        service.holdsReads = false
        service.releaseAllReads()
        let (_, _, closeAgain) = try CompanionMediaRouteHarness.host(viewer)
        defer { closeAgain() }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(service.contentReads, 1)
        XCTAssertNil(CompanionMediaRouteHarness.dominantFixtureColor(in: window))
        XCTAssertTrue(relay.rawDetails.isEmpty)
    }
}
