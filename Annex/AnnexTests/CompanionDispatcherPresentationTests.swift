import XCTest
import SwiftUI
@testable import ClubhouseGo

@MainActor final class CompanionDispatcherPresentationTests: XCTestCase {
    private struct StoreContent: View {
        let store: CompanionStore
        let marker: DispatcherReleaseMarker?
        var body: some View { Text("Cached hosts: \(store.hosts.count)") }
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
        await scheduled?.value
        guard let animator, animator.state == .active else { return }
        await withCheckedContinuation { continuation in animator.addCompletion { _ in continuation.resume() } }
    }
}

private nonisolated final class DispatcherReleaseMarker: @unchecked Sendable {
    private let released: @Sendable () -> Void
    init(_ released: @escaping @Sendable () -> Void) { self.released = released }
    deinit { released() }
}
