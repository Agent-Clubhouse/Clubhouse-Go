import SwiftUI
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

    func testSandboxedSVGDrawsInsideTheGallery() async throws {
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
        let rendered = await CompanionMediaRouteHarness.waitUntil {
            window.render().cgImage.flatMap { CompanionMediaSyntheticFixtures.centerColorIndex($0) } == 4
        }
        XCTAssertTrue(rendered, "The vector's magenta center must be visible inside the outer zoom view")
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
