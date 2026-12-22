import ClubhouseTransport
import XCTest
import SwiftUI
@testable import ClubhouseGo

@MainActor final class CompanionDispatcherPresentationTests: XCTestCase {
    private struct StoreContent: View {
        let store: CompanionStore
        let marker: DispatcherReleaseMarker?
        var body: some View { Text("Cached hosts: \(store.hosts.count)") }
    }

    private func makeTestWindow(root: UIViewController) -> (window: UIWindow, cleanup: () -> Void) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let previous = scene?.windows.first(where: \.isKeyWindow)
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.frame = scene?.screen.bounds ?? UIScreen.main.bounds
        window.rootViewController = root
        window.makeKeyAndVisible()
        return (window, {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        })
    }

    private func waitForSleepers(on clock: AnnexManualClock, count: Int = 1, timeout: Duration = .seconds(5),
                                 file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + timeout
        while clock.sleeperCount < count {
            if ContinuousClock.now >= deadline {
                XCTFail("Expected at least \(count) clock sleeper(s) within \(timeout); saw \(clock.sleeperCount)", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func testLiveAndManualClockPreserveShortSleepDurations() async throws {
        let start = ContinuousClock.now
        try await AnnexClock.live.sleep(.milliseconds(10))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5), "Live clock sleep must preserve short Duration values")

        let manual = AnnexManualClock()
        let woke = expectation(description: "Manual clock woke after advancing by 16ms")
        let sleeper = Task {
            try await manual.clock.sleep(.milliseconds(16))
            woke.fulfill()
        }
        await waitForSleepers(on: manual)
        manual.advance(by: .milliseconds(16))
        await fulfillment(of: [woke], timeout: 5)
        try await sleeper.value
    }

    /// #1019: a MainActor caller must resume on the main thread after `AnnexClock.sleep`, and the clock must
    /// receive the exact Duration. A calling-convention mismatch between the field type and the stored closure
    /// once broke both, and Dispatcher admission and warm-up then touched UIKit off the main thread.
    func testClockSleepReturnsMainActorCallersToTheMainThreadWithTheirExactDuration() async throws {
        let manual = AnnexManualClock()
        let clock = manual.clock
        let woke = expectation(description: "A 100ms manual sleep woke once the clock reached 100ms")
        let sleeper = Task { @MainActor () -> Bool in
            try await clock.sleep(.milliseconds(100))
            woke.fulfill()
            return Self.onMainThread()
        }
        await waitForSleepers(on: manual)
        manual.advance(by: .milliseconds(99))
        XCTAssertEqual(manual.sleeperCount, 1, "A 100ms sleep must not wake after 99ms")
        manual.advance(by: .milliseconds(1))
        await fulfillment(of: [woke], timeout: 5)
        sleeper.cancel()
        let manualOnMain = try? await sleeper.value
        XCTAssertEqual(manualOnMain, true, "The manual clock must return a MainActor caller to the main thread")

        let live = Task { @MainActor () -> Bool in
            try await AnnexClock.live.sleep(.milliseconds(10))
            return Self.onMainThread()
        }
        let liveOnMain = try await live.value
        XCTAssertTrue(liveOnMain, "The live clock must return a MainActor caller to the main thread")
    }

    private nonisolated static func onMainThread() -> Bool { Thread.isMainThread }

    func testFirstPresentationWaitsForAnAttachedContainerWithoutAnotherUpdate() async throws {
        let clock = AnnexManualClock()
        let owner = CompanionDispatcherPresentationOwner(clock: clock.clock)
        owner.update(content: AnyView(Text("Cold Dispatcher")), presented: true, reduceMotion: true)
        await waitForSleepers(on: clock)
        XCTAssertNil(owner.hosting)
        let root = UIViewController()
        let (_, cleanup) = makeTestWindow(root: root)
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { cleanup() }
        clock.advance(by: .milliseconds(16))
        await owner.settled()
        XCTAssertTrue(owner.hosting?.parent === root)
        XCTAssertFalse(try XCTUnwrap(owner.hosting).view.isHidden)
        await owner.stop().value
    }

    func testAnUnattachedPresentationCancelsItsWaitAndDoesNotRetainItsOwner() async {
        let clock = AnnexManualClock()
        var owner: CompanionDispatcherPresentationOwner? = CompanionDispatcherPresentationOwner(clock: clock.clock)
        weak var released = owner
        owner?.update(content: AnyView(Text("Cold Dispatcher")), presented: true, reduceMotion: false)
        await waitForSleepers(on: clock)
        let admission = owner?.scheduled
        await owner?.stop().value
        owner = nil
        await admission?.value
        XCTAssertEqual(clock.sleeperCount, 0)
        XCTAssertNil(released)
    }

    /// #1325: a static host sends no second update, so attachment itself must finish the first presentation.
    func testAttachmentAfterTheAdmissionWindowPresentsWithoutAnotherUpdate() async throws {
        let clock = AnnexManualClock()
        let owner = CompanionDispatcherPresentationOwner(clock: clock.clock)
        let inactive = CompanionDispatcherPresentationOwner(clock: clock.clock)
        inactive.update(content: AnyView(Text("Inactive Dispatcher")), presented: true, reduceMotion: true, active: false)
        owner.update(content: AnyView(Text("Cold Dispatcher")), presented: true, reduceMotion: true)
        let admission = owner.scheduled
        let completed = expectation(description: "Bounded container admission finished")
        let completion = Task { await admission?.value; completed.fulfill() }
        for _ in 0..<120 {
            await waitForSleepers(on: clock)
            clock.advance(by: .milliseconds(16))
        }
        await fulfillment(of: [completed], timeout: 5)
        await completion.value
        XCTAssertNil(owner.scheduled)
        XCTAssertNil(owner.hosting)

        let root = UIViewController()
        let (_, cleanup) = makeTestWindow(root: root)
        defer { cleanup() }
        inactive.anchor.frame = root.view.bounds; root.view.addSubview(inactive.anchor)
        XCTAssertNil(inactive.scheduled, "An inactive scene must not start a presentation on attachment")
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        await owner.settled()
        let hosting = try XCTUnwrap(owner.hosting, "Attachment alone must mount the Dispatcher")
        XCTAssertTrue(hosting.parent === root)
        XCTAssertFalse(hosting.view.isHidden)
        XCTAssertNil(inactive.hosting)
        XCTAssertEqual(clock.sleeperCount, 0)
        await owner.stop().value
        await inactive.stop().value
    }

    func testUnattachedAdmissionStopsAt120TicksAndALaterUpdateCanPresent() async throws {
        let clock = AnnexManualClock()
        let owner = CompanionDispatcherPresentationOwner(clock: clock.clock)
        owner.update(content: AnyView(Text("Cold Dispatcher")), presented: true, reduceMotion: true)
        let admission = owner.scheduled
        let completed = expectation(description: "Bounded container admission finished")
        let completion = Task { await admission?.value; completed.fulfill() }
        for _ in 0..<120 {
            await waitForSleepers(on: clock)
            clock.advance(by: .milliseconds(16))
        }
        await fulfillment(of: [completed], timeout: 5)
        XCTAssertNil(owner.scheduled, "A later update must be allowed to try again")
        XCTAssertEqual(clock.sleeperCount, 0)
        XCTAssertNil(owner.hosting)
        owner.update(content: AnyView(Text("Attached Dispatcher")), presented: true, reduceMotion: true)
        await waitForSleepers(on: clock)
        let root = UIViewController()
        let (_, cleanup) = makeTestWindow(root: root)
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { cleanup() }
        clock.advance(by: .milliseconds(16))
        await owner.settled()
        XCTAssertTrue(owner.hosting?.parent === root)
        await owner.stop().value
        await completion.value
    }

    func testDeinitCancelsAnUnattachedAdmissionOnMainActor() async {
        let clock = AnnexManualClock()
        var owner: CompanionDispatcherPresentationOwner? = CompanionDispatcherPresentationOwner(clock: clock.clock)
        owner?.update(content: AnyView(Text("Cold Dispatcher")), presented: true, reduceMotion: false)
        await waitForSleepers(on: clock)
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

    func testCrossFadeRetainsTheSameHostingControllerAcrossCloseAndReopenThenRetiresIt() async throws {
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let (_, cleanup) = makeTestWindow(root: root)
        owner.anchor.frame = root.view.bounds
        root.view.addSubview(owner.anchor)
        defer { cleanup() }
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
        let (_, cleanup) = makeTestWindow(root: root)
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { cleanup() }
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
        let (_, cleanup) = makeTestWindow(root: root)
        owner.anchor.frame = root.view.bounds
        root.view.addSubview(owner.anchor)
        defer { cleanup() }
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
        let (_, cleanup) = makeTestWindow(root: root)
        owner.anchor.frame = root.view.bounds
        root.view.addSubview(owner.anchor)
        defer { cleanup() }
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
        let (_, cleanup) = makeTestWindow(root: root)
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { cleanup() }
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
        let (_, cleanup) = makeTestWindow(root: root)
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { cleanup() }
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
        let (_, cleanup) = makeTestWindow(root: root)
        owner.anchor.frame = root.view.bounds
        root.view.addSubview(owner.anchor)
        let source = UIButton(type: .system)
        source.accessibilityIdentifier = "companion-dispatcher-launch"
        source.frame = CGRect(x: 240, y: 600, width: 44, height: 44)
        root.view.addSubview(source)
        defer { cleanup() }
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
    func settled(timeout: Duration = .seconds(10), file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + timeout
        while scheduled != nil || animator?.state == .active {
            if ContinuousClock.now >= deadline {
                XCTFail("Dispatcher presentation did not settle within \(timeout) (scheduled: \(scheduled != nil), animatorState: \(String(describing: animator?.state.rawValue)))", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private nonisolated final class DispatcherReleaseMarker: @unchecked Sendable {
    private let released: @Sendable () -> Void
    init(_ released: @escaping @Sendable () -> Void) { self.released = released }
    deinit { released() }
}
