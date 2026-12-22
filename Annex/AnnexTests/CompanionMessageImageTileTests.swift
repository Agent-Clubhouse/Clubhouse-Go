import XCTest
import SwiftUI
@testable import ClubhouseGo

/// A chat image tile and the store's cache of desktop images, which a memory warning clears (#1100).
@MainActor final class CompanionMessageImageTileTests: XCTestCase {
    @MainActor private final class Source {
        var cached: CompanionImageBytes?
        var loads = 0
    }

    /// The chat opened while the desktop was away, so the tile's own load found nothing. Later the cache could answer,
    /// and the tile showed the image. Clearing the cache must not bring the placeholder back.
    func testAShownImageSurvivesTheCacheBeingCleared() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let red = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32), format: format).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        let source = Source()
        func tile(revision: UInt64) -> some View {
            var presenter = CompanionContentPresenter(richContentAvailable: true, open: { _ in })
            presenter.statRevision = revision
            presenter.cachedImageBytes = { _ in source.cached }
            presenter.loadImageBytes = { _ in source.loads += 1; return nil }
            return CompanionMessageImages(images: [.init(id: "image", mediaRef: "ref")])
                .environment(\.companionContentPresenter, presenter)
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 240, height: 240)
        let host = UIHostingController(rootView: tile(revision: 0))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        await waitForCondition(timeout: 5, "the first load to find nothing") { source.loads == 1 }
        XCTAssertFalse(Self.showsRedAtCenter(host.view), "The placeholder shows while there is no image")

        source.cached = CompanionImageBytes(red)
        host.rootView = tile(revision: 1)
        await waitForCondition(timeout: 5, "the cached image to show") { Self.showsRedAtCenter(host.view) }

        source.cached = nil
        host.rootView = tile(revision: 2)
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertTrue(Self.showsRedAtCenter(host.view), "The tile keeps the image it is showing")
        }
        XCTAssertEqual(source.loads, 1, "The desktop isn't asked again")
    }

    private static func showsRedAtCenter(_ view: UIView) -> Bool {
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let snapshot = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        guard let image = snapshot.cgImage?.cropping(to: CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)) else { return false }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return pixel[0] > 180 && pixel[1] < 90 && pixel[2] < 90
    }
}
