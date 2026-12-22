import XCTest
import SwiftUI
import AVKit
import ObjectiveC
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

/// What a hosted root has reached, for mount-timeout messages.
@MainActor final class CompanionHostedMount {
    nonisolated deinit {}
    fileprivate(set) var window: UIWindow?
    fileprivate(set) var controller: UIViewController?
    fileprivate(set) var appeared = false
    fileprivate(set) var presentationReady = false
    fileprivate(set) var presented = false

    var diagnostics: String {
        func anchor(in view: UIView) -> UIView? {
            if String(describing: type(of: view)) == "CompanionDispatcherAnchorView" { return view }
            return view.subviews.lazy.compactMap { anchor(in: $0) }.first
        }
        let dispatcher = window.flatMap { anchor(in: $0) }
        return "appeared=\(appeared), isKeyWindow=\(window?.isKeyWindow == true), "
            + "dispatcherPresentationReady=\(presentationReady), presented=\(presented), "
            + "anchorInWindow=\(dispatcher != nil), dispatcherHosted=\(dispatcher?.subviews.isEmpty == false)"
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

    /// `host`, then the first layout and root appearance, so a later mount wait does not also absorb a cold
    /// first mount on a loaded runner (#1325, as #1240 did for #1225).
    static func hostAwaitingAppearance<V: View>(_ root: V, size: CGSize, file: StaticString = #filePath,
                                                line: UInt = #line) async throws -> (CompanionHostedMount, () -> Void) {
        let mount = CompanionHostedMount()
        let previousObserver = CompanionDispatcherWarmupDiagnostics.observe
        // Stage 0 is an owner update, which CompanionRootView sends only once `dispatcherPresentationReady` is set.
        CompanionDispatcherWarmupDiagnostics.observe = { stage, flags in
            if stage == 0 { mount.presentationReady = true; mount.presented = flags["presented"] == true }
            previousObserver?(stage, flags)
        }
        let (window, controller, close) = try host(root.onAppear { mount.appeared = true }, size: size)
        mount.window = window; mount.controller = controller
        window.layoutIfNeeded()
        let outcome = await MainQueueConditionPoll.run(timeout: 30) { mount.appeared }
        XCTAssertTrue(outcome == .met, "Root did not appear (\(outcome); \(mount.diagnostics))", file: file, line: line)
        return (mount, { close(); CompanionDispatcherWarmupDiagnostics.observe = previousObserver })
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

    /// Callback-sourced installed-image samples with condition polling. Readiness uses the existing
    /// ten-second setup bound; transitions must occur within 1.6 s of the actual animation start.
    static func displayedAnimationColors(in window: UIWindow, negativeControlHoldImage: Bool = false) async throws -> [Int?] {
        func animation(in view: UIView) -> CompanionAnimatedImageUIView? {
            if let animation = view as? CompanionAnimatedImageUIView { return animation }
            return view.subviews.lazy.compactMap { animation(in: $0) }.first
        }
        let ready = await waitUntil {
            guard let view = animation(in: window) else { return false }
            return window.windowScene?.activationState == .foregroundActive && window.isKeyWindow &&
                !window.isHidden && window.alpha > 0 && view.window === window &&
                !UIAccessibility.isReduceMotionEnabled && view.isPlaying && view.animationStartedAt != nil
        }
        XCTAssertTrue(ready, "Animation readiness requires an active scene, visible key window and Reduce Motion off")
        guard ready else { return [] }
        let view = try XCTUnwrap(animation(in: window))
        let startedAt = try XCTUnwrap(view.animationStartedAt)
        let deadline = startedAt + 1.6
        let imageView = try XCTUnwrap(view.subviews.compactMap { $0 as? UIImageView }.first)
        // Explicit in-process negative control: preserve the installed image while callbacks continue.
        let restore = try negativeControlHoldImage ? negativeControlFreezeInstalledImage(imageView) : {}
        defer { restore() }
        var colors: [Int?] = []
        view.displayedFrame = { image in
            guard CACurrentMediaTime() <= deadline else { return }
            guard let cg = image.cgImage,
                  let pixel = CompanionMediaSyntheticFixtures.rgba(of: cg, x: cg.width / 2, y: cg.height / 2) else {
                colors.append(nil); return
            }
            colors.append(CompanionMediaSyntheticFixtures.gifColorIndex(r: pixel.0, g: pixel.1, b: pixel.2, tolerance: 24))
        }
        defer { view.displayedFrame = nil }
        let remaining = max(0, deadline - CACurrentMediaTime())
        _ = await waitUntil(timeout: .seconds(remaining)) {
            let result = summary(colors)
            return result.distinct >= 4 && result.transitions >= 4
        }
        return colors
    }

    /// In-process negative control. Only the selected image view's setter is suppressed;
    /// the already installed image and all display-link scheduling/callbacks are left intact.
    private static func negativeControlFreezeInstalledImage(_ view: UIImageView) throws -> () -> Void {
        let original = try XCTUnwrap(object_getClass(view))
        let subclass = try XCTUnwrap(objc_allocateClassPair(original, "GoMediaFrozenImage_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""), 0))
        let selector = NSSelectorFromString("setImage:")
        let method = try XCTUnwrap(class_getInstanceMethod(original, selector))
        let ignore: @convention(block) (UIImageView, UIImage?) -> Void = { _, _ in }
        let implementation = imp_implementationWithBlock(ignore)
        XCTAssertTrue(class_addMethod(subclass, selector, implementation, method_getTypeEncoding(method)))
        objc_registerClassPair(subclass)
        object_setClass(view, subclass)
        print("NEGATIVE CONTROL: suppressing later UIImageView.image assignments; installed image retained")
        return {
            object_setClass(view, original)
            objc_disposeClassPair(subclass)
            imp_removeBlock(implementation)
        }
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
