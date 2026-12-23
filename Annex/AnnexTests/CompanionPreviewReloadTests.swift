import SwiftUI
import XCTest
@testable import ClubhouseGo

@MainActor final class CompanionPreviewReloadTests: XCTestCase {
    /// A cover (a call, a system sheet) can hide the page while its file is still loading. The page drops that load,
    /// so it has to start another when it returns, and the dropped one must not replace what is shown.
    func testAPageHiddenWhileLoadingLoadsAgainWhenItReturns() async throws {
        let service = CompanionMediaRouteService()
        defer { service.releaseRead() }
        service.contents["image"] = image(colorIndex: 0)
        service.holdsNextRead = true
        let (store, target) = try await CompanionMediaRouteHarness.store(service)
        let page = CompanionContentView(reference: .image("image"), store: store, target: target, archiveRoots: nil, loaded: { _ in }, close: {})
        let (window, controller, close) = try CompanionMediaRouteHarness.host(page)
        defer { close(); store.shutdown() }
        let reading = await CompanionMediaRouteHarness.waitUntil { service.contentReads == 1 }
        XCTAssertTrue(reading, "The page asks for its file")

        service.contents["image"] = image(colorIndex: 1)
        let cover = UIViewController(); cover.modalPresentationStyle = .fullScreen
        controller.present(cover, animated: false)
        let covered = await CompanionMediaRouteHarness.waitUntil { cover.view.window != nil && controller.view.window == nil }
        XCTAssertTrue(covered, "The cover hides the page")
        cover.dismiss(animated: false)
        let shown = await CompanionMediaRouteHarness.waitUntil { CompanionMediaRouteHarness.dominantFixtureColor(in: window) == 1 }
        XCTAssertEqual(service.contentReads, 2, "The page asks again when it returns")
        XCTAssertTrue(shown, "The returned page shows its file")

        service.releaseRead()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(CompanionMediaRouteHarness.dominantFixtureColor(in: window), 1, "The dropped load changes nothing")
    }

    private func image(colorIndex: Int) -> CompanionContent {
        let bytes = CompanionMediaSyntheticFixtures.solidPNG(colorIndex: colorIndex, side: 1200)
        return CompanionContent(kind: "image", name: "page.png", mimeType: "image/png", size: bytes.count, bytes: bytes)
    }
}
