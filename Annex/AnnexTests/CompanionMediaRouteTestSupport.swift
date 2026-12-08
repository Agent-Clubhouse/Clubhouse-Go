import XCTest
import SwiftUI
import AVKit
@testable import ClubhouseGo

/// Serves synthetic bytes for `.image(<id>)` references so the real preview sheet can be hosted.
/// The route the user's media took is unknown (#1031/#1032); these tests drive every candidate path.
@MainActor final class CompanionMediaRouteService: CompanionService {
    nonisolated deinit {}
    var contents: [String: CompanionContent] = [:]
    private(set) var contentReads = 0
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { .init(items: [], lastSequence: 0) }
    func reconnect(hostID: String) async {}
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func upload(_ image: CompanionImageAttachment, target: CompanionTarget) async throws -> String { image.id }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func sleepAgent(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { throw CompanionServiceError.unavailable("Synthetic service") }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func content(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        contentReads += 1
        guard case .image(let id) = reference, let content = contents[id] else { throw CompanionServiceError.unavailable("Synthetic content missing") }
        return content
    }
}

@MainActor enum CompanionMediaRouteHarness {
    static func store(_ service: CompanionMediaRouteService) async throws -> (CompanionStore, CompanionTarget) {
        let store = CompanionStore(service: service)
        var hosts = CompanionPreviewService.hosts(now: .now)
        let target = CompanionPreviewService.target
        let index = try XCTUnwrap(hosts.firstIndex { $0.id == target.hostID })
        hosts[index].richContentAvailable = true
        store.apply(.hosts(hosts))
        await store.load(target)
        XCTAssertTrue(store.richContentAvailable(for: target), "The synthetic host serves rich content")
        return (store, target)
    }

    /// A key window holding `root`; call the returned closure to tear it down.
    static func host<V: View>(_ root: V, size: CGSize = CGSize(width: 393, height: 852)) throws -> (UIWindow, UIHostingController<V>, () -> Void) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        let controller = UIHostingController(rootView: root)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        return (window, controller, { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() })
    }

    static func waitUntil(timeout: Duration = .seconds(10), _ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }

    /// Fixture color index that covers the most sampled grid points of a window snapshot.
    static func dominantFixtureColor(in window: UIWindow) -> Int? {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        guard let cg = image.cgImage else { return nil }
        var counts: [Int: Int] = [:]
        let step = max(4, cg.width / 48)
        for y in stride(from: step / 2, to: cg.height, by: step) {
            for x in stride(from: step / 2, to: cg.width, by: step) {
                guard let pixel = CompanionMediaSyntheticFixtures.rgba(of: cg, x: x, y: y),
                      let index = CompanionMediaSyntheticFixtures.gifColorIndex(r: pixel.0, g: pixel.1, b: pixel.2, tolerance: 24) else { continue }
                counts[index, default: 0] += 1
            }
        }
        return counts.max { $0.value < $1.value }?.key
    }

    /// Samples the rendered window for `duration` and returns the sequence of fixture colors shown.
    static func observedColors(in window: UIWindow, duration: Duration = .milliseconds(1600), interval: Duration = .milliseconds(60)) async -> [Int?] {
        var observed: [Int?] = []
        let deadline = ContinuousClock.now.advanced(by: duration)
        while ContinuousClock.now < deadline {
            observed.append(dominantFixtureColor(in: window))
            try? await Task.sleep(for: interval)
        }
        return observed
    }

    /// Observe the actual display-link assignments instead of blocking the main thread with repeated
    /// full-window snapshots. The existing wait bound is a failure deadline, not a sample duration.
    static func displayedAnimationColors(in window: UIWindow) async throws -> [Int?] {
        func animation(in view: UIView) -> CompanionAnimatedImageUIView? {
            if let animation = view as? CompanionAnimatedImageUIView { return animation }
            return view.subviews.lazy.compactMap { animation(in: $0) }.first
        }
        let view = try XCTUnwrap(animation(in: window))
        XCTAssertNotNil(view.window, "The animation is mounted in a window")
        XCTAssertEqual(window.windowScene?.activationState, .foregroundActive, "The animation's scene is active")
        var colors: [Int?] = []
        view.displayedFrame = { image in
            guard let cg = image.cgImage,
                  let pixel = CompanionMediaSyntheticFixtures.rgba(of: cg, x: cg.width / 2, y: cg.height / 2) else {
                colors.append(nil); return
            }
            colors.append(CompanionMediaSyntheticFixtures.gifColorIndex(r: pixel.0, g: pixel.1, b: pixel.2, tolerance: 24))
        }
        defer { view.displayedFrame = nil }
        _ = await waitUntil {
            let result = summary(colors)
            return result.distinct >= 4 && result.transitions >= 4
        }
        return colors
    }

    static func summary(_ colors: [Int?]) -> (distinct: Int, transitions: Int) {
        let shown = colors.compactMap { $0 }
        return (Set(shown).count, zip(shown, shown.dropFirst()).filter { $0 != $1 }.count)
    }

    static func attach(_ text: String, name: String, to test: XCTestCase) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name; attachment.lifetime = .keepAlways
        test.add(attachment)
    }

    // MARK: Player discovery (identity probe only; never changes the player)

    static func playerViewControllers(from root: UIViewController?) -> [AVPlayerViewController] {
        guard let root else { return [] }
        var found: [AVPlayerViewController] = []
        if let player = root as? AVPlayerViewController { found.append(player) }
        for child in root.children { found += playerViewControllers(from: child) }
        if let presented = root.presentedViewController, presented.presentingViewController === root { found += playerViewControllers(from: presented) }
        return found
    }

    static func playerLayers(in layer: CALayer) -> [AVPlayerLayer] {
        var found: [AVPlayerLayer] = []
        if let player = layer as? AVPlayerLayer { found.append(player) }
        for sublayer in layer.sublayers ?? [] { found += playerLayers(in: sublayer) }
        return found
    }
}
