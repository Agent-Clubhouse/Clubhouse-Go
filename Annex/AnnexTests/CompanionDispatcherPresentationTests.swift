import XCTest
import SwiftUI
@testable import ClubhouseGo

@MainActor final class CompanionDispatcherPresentationTests: XCTestCase {
    private struct StoreContent: View {
        let store: CompanionStore
        var body: some View { Text("Cached hosts: \(store.hosts.count)") }
    }

    func testCrossFadeRetainsTheSameHostingControllerAcrossCloseAndReopenThenRetiresIt() async throws {
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root; window.makeKeyAndVisible()
        root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil }
        var store: CompanionStore? = CompanionStore(service: CompanionPreviewService())
        weak var releasedStore = store
        owner.update(content: AnyView(StoreContent(store: store!)), presented: true, reduceMotion: true, changePresented: { _ in })
        await owner.settled()
        let initial = try XCTUnwrap(owner.hosting)
        XCTAssertNotNil(initial.presentingViewController)
        XCTAssertEqual(initial.modalTransitionStyle, .crossDissolve)
        owner.update(content: AnyView(StoreContent(store: store!)), presented: false, reduceMotion: true, changePresented: { _ in })
        await owner.settled()
        XCTAssertNil(initial.presentingViewController)
        XCTAssertTrue(owner.hosting === initial, "Closing preserves the Dispatcher editor graph")
        owner.update(content: AnyView(StoreContent(store: store!)), presented: true, reduceMotion: true, changePresented: { _ in })
        await owner.settled()
        XCTAssertTrue(owner.hosting === initial)
        store?.shutdown(); store = nil
        await owner.stop().value
        XCTAssertNil(owner.hosting)
        XCTAssertNil(initial.presentingViewController)
        XCTAssertNil(releasedStore, "Explicit retirement clears both cached content and hosting content")
    }

    func testRetiredOwnerCannotPresentAgainAndZoomHasANativeSource() async throws {
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root; window.makeKeyAndVisible()
        root.view.addSubview(owner.anchor)
        let source = UIButton(type: .system)
        source.accessibilityIdentifier = "companion-dispatcher-launch"
        source.frame = CGRect(x: 240, y: 600, width: 44, height: 44)
        root.view.addSubview(source)
        defer { window.isHidden = true; window.rootViewController = nil }
        owner.update(content: AnyView(Text("Dispatcher")), presented: true, reduceMotion: false, changePresented: { _ in })
        await owner.settled()
        let presented = try XCTUnwrap(owner.hosting)
        XCTAssertNotNil(presented.preferredTransition)
        XCTAssertTrue(owner.sourceView() === source)
        await owner.stop().value
        owner.update(content: AnyView(Text("Late update")), presented: true, reduceMotion: false, changePresented: { _ in })
        await owner.settled()
        XCTAssertNil(owner.hosting)
        XCTAssertNil(root.presentedViewController)
    }
}
