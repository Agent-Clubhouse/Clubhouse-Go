import XCTest
import SwiftUI
@testable import ClubhouseGo

@MainActor final class CompanionDispatcherPresentationTests: XCTestCase {
    private struct StoreContent: View {
        let store: CompanionStore
        let marker: DispatcherReleaseMarker?
        var body: some View { Text("Cached hosts: \(store.hosts.count)") }
    }

    func testFirstPresentationWaitsForAnAttachedContainerWithoutAnotherUpdate() async throws {
        let clock = ClubhouseGo.AnnexManualClock()
        let owner = CompanionDispatcherPresentationOwner(clock: clock.clock)
        owner.update(content: AnyView(Text("Cold Dispatcher")), presented: true, reduceMotion: true)
        await clock.waitForSleepers()
        XCTAssertNil(owner.hosting)
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil }
        clock.advance(by: .milliseconds(16))
        await owner.settled()
        XCTAssertTrue(owner.hosting?.parent === root)
        XCTAssertFalse(try XCTUnwrap(owner.hosting).view.isHidden)
        await owner.stop().value
    }

    func testAnUnattachedPresentationCancelsItsWaitAndDoesNotRetainItsOwner() async {
        let clock = ClubhouseGo.AnnexManualClock()
        var owner: CompanionDispatcherPresentationOwner? = CompanionDispatcherPresentationOwner(clock: clock.clock)
        weak var released = owner
        owner?.update(content: AnyView(Text("Cold Dispatcher")), presented: true, reduceMotion: false)
        await clock.waitForSleepers()
        let admission = owner?.scheduled
        await owner?.stop().value
        owner = nil
        await admission?.value
        XCTAssertEqual(clock.sleeperCount, 0)
        XCTAssertNil(released)
    }

    func testUnattachedAdmissionStopsAt120TicksAndALaterUpdateCanPresent() async throws {
        let clock = ClubhouseGo.AnnexManualClock()
        let owner = CompanionDispatcherPresentationOwner(clock: clock.clock)
        owner.update(content: AnyView(Text("Cold Dispatcher")), presented: true, reduceMotion: true)
        let admission = owner.scheduled
        let completed = expectation(description: "Bounded container admission finished")
        let completion = Task { await admission?.value; completed.fulfill() }
        for _ in 0..<120 {
            await clock.waitForSleepers()
            clock.advance(by: .milliseconds(16))
        }
        await fulfillment(of: [completed], timeout: 5)
        XCTAssertNil(owner.scheduled, "A later update must be allowed to try again")
        XCTAssertEqual(clock.sleeperCount, 0)
        XCTAssertNil(owner.hosting)
        owner.update(content: AnyView(Text("Attached Dispatcher")), presented: true, reduceMotion: true)
        await clock.waitForSleepers()
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil }
        clock.advance(by: .milliseconds(16))
        await owner.settled()
        XCTAssertTrue(owner.hosting?.parent === root)
        await owner.stop().value
        await completion.value
    }

    func testDeinitCancelsAnUnattachedAdmissionOnMainActor() async {
        let clock = ClubhouseGo.AnnexManualClock()
        var owner: CompanionDispatcherPresentationOwner? = CompanionDispatcherPresentationOwner(clock: clock.clock)
        owner?.update(content: AnyView(Text("Cold Dispatcher")), presented: true, reduceMotion: false)
        await clock.waitForSleepers()
        let admission = owner?.scheduled
        let completed = expectation(description: "Deinit cancelled container admission")
        let completion = Task { await admission?.value; completed.fulfill() }
        weak var released = owner
        owner = nil
        await fulfillment(of: [completed], timeout: 5)
        XCTAssertNil(released)
        XCTAssertTrue(admission?.isCancelled == true)
        XCTAssertEqual(clock.sleeperCount, 0)
        clock.advance(by: .milliseconds(16)) // Clean up even if the cancellation regression fails.
        await completion.value
    }

    func testRealLeadingControlsLeaveRoomForTheTitleAtSmallPhoneWidths() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.shutdown() }
        var agent = CompanionAgent(id: .init(hostID: "header", projectID: "project", agentID: "dispatcher"),
                                   name: "Dispatcher", subtitle: "", status: .idle)
        agent.isDispatcher = true
        let view = CompanionConversationView(store: store, agent: agent, hasExternalLeadingControls: true)
        XCTAssertFalse(view.reservesHeaderLeadingAlignment)
        XCTAssertNotEqual(view, CompanionConversationView(store: store, agent: agent),
                          "The retained equality boundary must observe real leading-control ownership")
        for width in [CGFloat(375), 390, 402] {
            XCTAssertGreaterThanOrEqual(view.headerPrincipalWidth(width), 110, "Close and Settings must not add a phantom third reservation")
        }
    }

    func testZoomDefersRootReplacementUntilTheNativeTransitionCompletes() async throws {
        try await assertRootReplacementWaitsForTransition(reduceMotion: false)
    }

    func testReduceMotionDefersRootReplacementUntilTheNativeTransitionCompletes() async throws {
        try await assertRootReplacementWaitsForTransition(reduceMotion: true)
    }

    private func assertRootReplacementWaitsForTransition(reduceMotion: Bool) async throws {
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil }
        owner.update(content: AnyView(DispatcherRevisionView(revision: "Initial")),
                     presented: true, reduceMotion: reduceMotion)
        await owner.scheduled?.value
        let controller = try XCTUnwrap(owner.hosting)
        let animator = try XCTUnwrap(owner.animator)
        animator.pauseAnimation()
        controller.view.layoutIfNeeded()
        XCTAssertEqual(dispatcherRevisions(in: controller.view), ["Initial"])

        for revision in ["Intermediate", "Latest"] {
            owner.update(content: AnyView(DispatcherRevisionView(revision: revision)),
                         presented: true, reduceMotion: reduceMotion)
            await owner.scheduled?.value
            controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        }
        XCTAssertEqual(dispatcherRevisions(in: controller.view), ["Initial"],
                       "Root invalidation must wait while Core Animation is moving the retained graph")
        XCTAssertTrue(owner.hosting === controller)
        animator.stopAnimation(false); animator.finishAnimation(at: .end)
        await owner.settled()
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        XCTAssertEqual(dispatcherRevisions(in: controller.view), ["Latest"],
                       "The newest content must be installed after completion, without replaying intermediate roots")
        XCTAssertTrue(owner.hosting === controller)
        XCTAssertEqual(controller.view.transform, .identity)
        await owner.stop().value
    }

    private func dispatcherRevisions(in view: UIView) -> [String] {
        if let label = view as? UILabel, label.accessibilityIdentifier == "dispatcher-motion-revision" {
            return [label.text ?? ""]
        }
        return view.subviews.flatMap { dispatcherRevisions(in: $0) }
    }

    func testCrossFadeRetainsTheSameHostingControllerAcrossCloseAndReopenThenRetiresIt() async throws {
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds
        root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil }
        var store: CompanionStore? = CompanionStore(service: CompanionPreviewService())
        weak var releasedStore = store
        let released = expectation(description: "Retired SwiftUI content released")
        var marker: DispatcherReleaseMarker? = DispatcherReleaseMarker { released.fulfill() }
        owner.update(content: AnyView(StoreContent(store: store!, marker: marker)), presented: true, reduceMotion: true, close: { [store] in _ = store?.hosts.count; return false })
        await owner.settled()
        var initial: UIHostingController<AnyView>? = try XCTUnwrap(owner.hosting)
        XCTAssertTrue(initial?.parent === root)
        XCTAssertTrue(initial!.view.accessibilityViewIsModal)
        XCTAssertTrue(owner.anchor.accessibilityViewIsModal)
        XCTAssertEqual(owner.anchor.gestureRecognizers?.count, 1)
        weak var releasedGestureTarget = owner.anchor.gestureRecognizers?.first?.delegate
        XCTAssertEqual(owner.transitionKind, "crossFade")
        owner.update(content: AnyView(StoreContent(store: store!, marker: marker)), presented: false, reduceMotion: true)
        await owner.settled()
        XCTAssertTrue(initial!.view.isHidden)
        XCTAssertEqual(initial!.view.transform, .identity)
        XCTAssertEqual(initial!.view.alpha, 1)
        XCTAssertFalse(initial!.view.accessibilityViewIsModal)
        XCTAssertTrue(owner.hosting === initial, "Closing preserves the Dispatcher editor graph")
        owner.update(content: AnyView(StoreContent(store: store!, marker: marker)), presented: true, reduceMotion: true, close: { [store] in _ = store?.hosts.count; return false })
        await owner.settled()
        XCTAssertTrue(owner.hosting === initial)
        store?.shutdown(); store = nil; marker = nil
        await owner.stop().value
        XCTAssertNil(owner.hosting)
        XCTAssertNil(releasedGestureTarget)
        XCTAssertTrue(owner.anchor.gestureRecognizers?.isEmpty ?? true)
        XCTAssertNil(initial?.parent)
        initial = nil
        await fulfillment(of: [released], timeout: 5)
        XCTAssertNil(releasedStore, "Explicit retirement clears both cached content and hosting content")
    }

    func testOrdinaryCloseDismissesTheChildSheetAndRetainsAnUntransformedEditor() async throws {
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil }
        owner.update(content: AnyView(Text("Dispatcher")), presented: true, reduceMotion: false)
        await owner.settled()
        let controller = try XCTUnwrap(owner.hosting)
        let sheet = UIViewController()
        sheet.modalPresentationStyle = .pageSheet
        controller.present(sheet, animated: false)
        XCTAssertNotNil(controller.presentedViewController)
        owner.update(content: AnyView(Text("Closed")), presented: false, reduceMotion: false)
        await owner.settled()
        XCTAssertNil(controller.presentedViewController)
        XCTAssertNil(sheet.presentingViewController)
        XCTAssertTrue(owner.hosting === controller && controller.view.isHidden)
        XCTAssertEqual(controller.view.transform, .identity)
        XCTAssertEqual(controller.view.alpha, 1)
        await owner.stop().value
    }

    func testRetirementDismissesAnInFlightSheetBeforeRemovingTheChild() async throws {
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds
        root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil }
        owner.update(content: AnyView(Text("Dispatcher")), presented: true, reduceMotion: true)
        await owner.settled()
        let controller = try XCTUnwrap(owner.hosting)
        let sheet = UIViewController()
        sheet.modalPresentationStyle = .pageSheet
        controller.present(sheet, animated: true)
        await owner.stop().value
        XCTAssertNil(sheet.presentingViewController)
        XCTAssertNil(controller.presentedViewController)
        XCTAssertNil(controller.parent)
        XCTAssertNil(owner.hosting)
    }

    func testCancelledInteractiveDismissalRestoresTheCompleteOpenState() async throws {
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds
        root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil }
        owner.update(content: AnyView(Text("Dispatcher")), presented: true, reduceMotion: false)
        await owner.scheduled?.value // Begin the drag while the opening animation is still active.
        let controller = try XCTUnwrap(owner.hosting)
        owner.setDismissalProgress(0.4)
        await owner.settled()
        XCTAssertNotEqual(controller.view.transform, .identity)
        owner.setDismissalProgress(0)
        await owner.settled()
        XCTAssertEqual(controller.view.transform, .identity)
        XCTAssertEqual(controller.view.alpha, 1)
        XCTAssertFalse(controller.view.isHidden)
        XCTAssertTrue(controller.view.accessibilityViewIsModal)
        XCTAssertTrue(controller.parent === root)
        await owner.stop().value
    }

    func testSceneSuspensionSnapsAnInteractiveDragAndResumeKeepsTheEditorGraph() async throws {
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil }
        owner.update(content: AnyView(Text("Dispatcher")), presented: true, reduceMotion: false)
        await owner.settled()
        let controller = try XCTUnwrap(owner.hosting)
        owner.setDismissalProgress(0.4)
        await owner.settled()
        owner.update(content: AnyView(Text("Dispatcher")), presented: true, reduceMotion: false, active: false)
        XCTAssertEqual(controller.view.transform, .identity)
        XCTAssertEqual(controller.view.alpha, 1)
        owner.update(content: AnyView(Text("Dispatcher")), presented: true, reduceMotion: false)
        await owner.settled()
        XCTAssertTrue(owner.hosting === controller && controller.view.accessibilityViewIsModal)
        await owner.stop().value
    }

    func testSuspendingDuringCloseCannotLeaveAnInvisibleHitShield() async throws {
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil }
        owner.update(content: AnyView(Text("Dispatcher")), presented: true, reduceMotion: false)
        await owner.settled()
        let controller = try XCTUnwrap(owner.hosting)
        owner.update(content: AnyView(Text("Dispatcher")), presented: false, reduceMotion: false)
        await owner.scheduled?.value
        owner.update(content: AnyView(Text("Dispatcher")), presented: false, reduceMotion: false, active: false)
        XCTAssertTrue(controller.view.isHidden)
        XCTAssertFalse(owner.anchor.isUserInteractionEnabled)
        XCTAssertFalse(owner.anchor.accessibilityViewIsModal)
        XCTAssertFalse(controller.view.accessibilityViewIsModal)
        owner.update(content: AnyView(Text("Dispatcher")), presented: true, reduceMotion: false)
        await owner.settled()
        XCTAssertTrue(owner.hosting === controller && owner.anchor.isUserInteractionEnabled)
        XCTAssertEqual(controller.view.transform, .identity)
        await owner.stop().value
    }

    func testRetiredOwnerCannotPresentAgainAndZoomHasANativeSource() async throws {
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds
        root.view.addSubview(owner.anchor)
        let source = UIButton(type: .system)
        source.accessibilityIdentifier = "companion-dispatcher-launch"
        source.frame = CGRect(x: 240, y: 600, width: 44, height: 44)
        root.view.addSubview(source)
        defer { window.isHidden = true; window.rootViewController = nil }
        owner.update(content: AnyView(Text("Dispatcher")), presented: true, reduceMotion: false)
        await owner.settled()
        let presented = try XCTUnwrap(owner.hosting)
        XCTAssertTrue(presented.parent === root)
        XCTAssertEqual(owner.transitionKind, "zoom")
        XCTAssertTrue(owner.sourceView() === source)
        await owner.stop().value
        owner.update(content: AnyView(Text("Late update")), presented: true, reduceMotion: false)
        await owner.settled()
        XCTAssertNil(owner.hosting)
        XCTAssertFalse(root.children.contains { $0 === presented })
    }
}

// Completion waiting is test support, not a polling helper shipped in the app target.
@MainActor private extension CompanionDispatcherPresentationOwner {
    func settled() async {
        while let scheduled { await scheduled.value }
        guard let animator, animator.state == .active else { return }
        await withCheckedContinuation { continuation in animator.addCompletion { _ in continuation.resume() } }
    }
}

private nonisolated final class DispatcherReleaseMarker: @unchecked Sendable {
    private let released: @Sendable () -> Void
    init(_ released: @escaping @Sendable () -> Void) { self.released = released }
    deinit { released() }
}

@MainActor private struct DispatcherRevisionView: UIViewRepresentable {
    let revision: String
    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.accessibilityIdentifier = "dispatcher-motion-revision"
        return label
    }
    func updateUIView(_ label: UILabel, context: Context) { label.text = revision }
}
