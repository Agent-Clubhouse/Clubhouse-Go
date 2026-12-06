import XCTest
import SwiftUI
@testable import ClubhouseGo

@MainActor final class CompanionDispatcherFirstLayoutTests: XCTestCase {
    func testFirstHostedLayoutIsReadyBeforeZoomStarts() async throws {
        try await assertFirstLayout(reduceMotion: false)
    }

    func testFirstHostedLayoutIsReadyBeforeReduceMotionStarts() async throws {
        try await assertFirstLayout(reduceMotion: true)
    }

    func testIdleWarmupLaysOutCachedContentWithoutExposingIt() async throws {
        let clock = ClubhouseGo.AnnexManualClock()
        let owner = CompanionDispatcherPresentationOwner(clock: clock.clock)
        let root = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil }
        let recorder = DispatcherInitialLayoutRecorder()
        let content = AnyView(DispatcherInitialLayoutMarker(recorder: recorder).frame(maxWidth: .infinity, maxHeight: .infinity))
        owner.update(content: content, presented: false, reduceMotion: false,
                     warmupContent: content, warmupKey: "cached-history")
        for _ in 0..<100 where clock.sleeperCount == 0 { await Task.yield() }
        XCTAssertEqual(clock.sleeperCount, 1)
        clock.advance(by: .seconds(1))
        await owner.warmup?.value
        let hosting = try XCTUnwrap(owner.hosting)
        XCTAssertTrue(hosting.parent === root)
        XCTAssertTrue(recorder.sizes.contains(owner.anchor.bounds.size))
        XCTAssertTrue(hosting.view.isHidden)
        XCTAssertTrue(owner.anchor.accessibilityElementsHidden)
        XCTAssertFalse(owner.anchor.accessibilityViewIsModal)
        XCTAssertFalse(owner.anchor.isUserInteractionEnabled)
        owner.update(content: content, presented: true, reduceMotion: false)
        owner.reconcile()
        XCTAssertTrue(owner.hosting === hosting, "The first tap reuses the warmed native controller")
        await owner.stop().value
    }

    func testOpeningBeforeIdleWarmupCancelsItAndUsesTheLayoutFallback() async throws {
        let clock = ClubhouseGo.AnnexManualClock()
        let owner = CompanionDispatcherPresentationOwner(clock: clock.clock)
        let root = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil }
        let content = AnyView(Text("Cached conversation"))
        owner.update(content: content, presented: false, reduceMotion: false,
                     warmupContent: content, warmupKey: "cached-history")
        let warming = owner.warmup
        owner.update(content: content, presented: true, reduceMotion: false)
        owner.reconcile()
        await warming?.value
        XCTAssertTrue(warming?.isCancelled == true)
        XCTAssertFalse(try XCTUnwrap(owner.hosting).view.isHidden)
        XCTAssertEqual(clock.sleeperCount, 0)
        await owner.stop().value
    }

    func testRetirementCancelsIdleWarmupWithoutRetainingTheOwner() async {
        let clock = ClubhouseGo.AnnexManualClock()
        var owner: CompanionDispatcherPresentationOwner? = CompanionDispatcherPresentationOwner(clock: clock.clock)
        owner?.update(content: AnyView(Text("Hidden")), presented: false, reduceMotion: false,
                      warmupContent: AnyView(Text("Cached")), warmupKey: "cached-history")
        let warming = owner?.warmup
        weak var released = owner
        await owner?.stop().value
        owner = nil
        await warming?.value
        XCTAssertNil(released)
        XCTAssertTrue(warming?.isCancelled == true)
        XCTAssertEqual(clock.sleeperCount, 0)
    }

    private func assertFirstLayout(reduceMotion: Bool) async throws {
        let root = UIViewController()
        root.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let window = UIWindow(frame: root.view.bounds)
        window.rootViewController = root; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let owner = CompanionDispatcherPresentationOwner()
        owner.anchor.frame = root.view.bounds
        root.view.addSubview(owner.anchor)
        let recorder = DispatcherInitialLayoutRecorder()
        // Admit synchronously on the real window before yielding to a display commit. This
        // observes native layout readiness, without racing the run loop's automatic layout.
        owner.update(content: AnyView(DispatcherInitialLayoutMarker(recorder: recorder)
            .frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()),
            presented: true, reduceMotion: reduceMotion)
        owner.reconcile()
        let controller = try XCTUnwrap(owner.hosting)
        XCTAssertTrue(controller.parent === root)
        let viewport = owner.anchor.bounds.size
        XCTAssertGreaterThan(viewport.width, 0)
        XCTAssertGreaterThan(viewport.height, 0)
        XCTAssertTrue(recorder.sizes.contains(viewport),
                      "The first animation must start with laid-out content, without depending on its first display callback")
        XCTAssertEqual(owner.transitionKind, reduceMotion ? "crossFade" : "zoom")
        await owner.stop().value
    }
}

@MainActor private final class DispatcherInitialLayoutRecorder {
    var sizes: [CGSize] = []
    nonisolated deinit {}
}

@MainActor private struct DispatcherInitialLayoutMarker: UIViewRepresentable {
    let recorder: DispatcherInitialLayoutRecorder
    func makeUIView(context: Context) -> DispatcherInitialLayoutMarkerView {
        DispatcherInitialLayoutMarkerView(recorder: recorder)
    }
    func updateUIView(_ view: DispatcherInitialLayoutMarkerView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DispatcherInitialLayoutMarkerView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

@MainActor private final class DispatcherInitialLayoutMarkerView: UIView {
    let recorder: DispatcherInitialLayoutRecorder
    init(recorder: DispatcherInitialLayoutRecorder) {
        self.recorder = recorder
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("Test marker is created programmatically") }
    override func layoutSubviews() {
        super.layoutSubviews()
        recorder.sizes.append(bounds.size)
    }
    nonisolated deinit {}
}
