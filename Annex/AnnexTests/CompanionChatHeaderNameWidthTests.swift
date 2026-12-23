import XCTest
import SwiftUI
import UIKit
@testable import ClubhouseGo

@MainActor @Observable private final class HeaderNameRoute {
    var path: [Int] = []
    // Value state only. Reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
}

private struct HeaderNameRoot: View {
    @Bindable var route: HeaderNameRoute
    let store: CompanionStore
    let agent: CompanionAgent
    var body: some View {
        NavigationStack(path: $route.path) {
            Color.clear.navigationTitle("Agents")
                .navigationDestination(for: Int.self) { _ in CompanionConversationView(store: store, agent: agent) }
        }
    }
}

/// #1126: a long agent name gets the whole centred title slot after the chat is pushed, as it is opened in the app.
@MainActor final class CompanionChatHeaderNameWidthTests: XCTestCase {
    private struct Header: Equatable {
        var bar: CGFloat
        var leading: CGRect
        var trailing: CGRect
        var name: CGRect
        var actions: CGRect
        var back: CGRect
        /// The centred title's room: both sides take the larger occupied span (a 44pt reservation after Back, or the
        /// two actions and their divider) and the native 16pt clearance.
        var allowed: CGFloat { bar - 2 * (max(leading.minX + 44, bar - trailing.maxX + 89) + 16) }
    }

    func testPushedLongNameTakesTheCentredSlotOnSmallAndLargePhones() async throws {
        let store = CompanionStore(service: CompanionPreviewService(showsContextWindow: true))
        let target = CompanionPreviewService.target
        var host = CompanionPreviewService.hosts(now: .now, contextWindow: true)[0]
        var agent = try XCTUnwrap(host.allAgents.first { $0.id == target })
        agent.name = "mbp-review-verification-coordinator-for-releases"
        agent.emoji = nil; agent.icon = nil
        host.projects = [.init(id: target.projectID, name: "Header fixture", agents: [agent])]
        store.apply(.hosts([host]))
        await store.load(target)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        defer { previous?.makeKey() }

        // The narrowest and widest iPhones that run this app.
        for width in [CGFloat(375), 440] {
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: width, height: scene.screen.bounds.height)
            let route = HeaderNameRoute()
            window.rootViewController = UIHostingController(rootView:
                HeaderNameRoot(route: route, store: store, agent: agent)
                    .environment(\.headerReflowRecorder, CompanionHeaderReflowRecorder())
                    .environment(\.scenePhase, .active))
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            try await waitForRootBar(window, width: width)
            route.path = [1]

            let header = try await settledHeader(window)
            print("HEADER_NAME_WIDTH bar=\(header.bar) name=\(header.name.width) "
                  + "allowed=\(header.allowed) back=\(header.back.maxX) actions=\(header.actions.minX)")
            XCTAssertEqual(header.bar, width, accuracy: 0.5)
            // The name is longer than the slot, so it fills it. Tail truncation can leave about a character unused.
            XCTAssertGreaterThanOrEqual(header.name.width, header.allowed - 10,
                                        "\(width): the title keeps a width from the push instead of the settled bar's")
            XCTAssertLessThanOrEqual(header.name.width, header.allowed + 1, "\(width): the title is wider than its slot")
            XCTAssertEqual(header.name.midX, width / 2, accuracy: 1, "\(width): centred on the screen")
            XCTAssertGreaterThanOrEqual(header.name.minX, header.back.maxX + 4, "\(width): clear of Back")
            XCTAssertLessThanOrEqual(header.name.maxX, header.actions.minX - 4, "\(width): clear of the actions")
            for frame in [header.back, header.name, header.trailing] {
                XCTAssertTrue(frame.minX >= -0.5 && frame.maxX <= width + 0.5, "\(width): inside the bar, \(frame)")
            }
        }
    }

    /// Waits for the root `NavigationStack` bar ("Agents") to mount at the requested width before pushing (#1235).
    private func waitForRootBar(_ window: UIWindow, width: CGFloat) async throws {
        func all(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(all) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            if let bar = all(window).compactMap({ $0 as? UINavigationBar }).first,
               bar.topItem?.title == "Agents",
               abs(bar.bounds.width - width) <= 1,
               (bar.delegate as? UINavigationController)?.transitionCoordinator == nil {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Root navigation bar for width \(width) never mounted")
        throw URLError(.timedOut)
    }

    /// The header once the push has finished and nothing has moved for 1.5 s, past the header's own settling delay.
    private func settledHeader(_ window: UIWindow) async throws -> Header {
        func all(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(all) }
        func sample() -> Header? {
            guard let bar = all(window).compactMap({ $0 as? UINavigationBar }).first,
                  (bar.delegate as? UINavigationController)?.transitionCoordinator == nil else { return nil }
            let views = all(bar)
            func frames(_ matches: (UIView) -> Bool) -> [CGRect] {
                views.filter(matches).map { $0.convert($0.bounds, to: bar) }.sorted { $0.minX < $1.minX }
            }
            let anchors = frames { $0 is CompanionToolbarIdentityCenter.Anchor }
            let probes = frames {
                let type = String(reflecting: Swift.type(of: $0))
                return type.contains("CompanionHeaderReflowProbe") && type.hasSuffix(".Anchor.View")
            }
            let back = frames { String(describing: Swift.type(of: $0)) == "_UIButtonBarButton" }
            guard anchors.count == 2, probes.count == 2, let back = back.first else { return nil }
            return Header(bar: bar.bounds.width, leading: anchors[0], trailing: anchors[1],
                          name: probes[0], actions: probes[1], back: back)
        }
        var last: Header?, unchanged = 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()
            let current = sample()
            unchanged = current != nil && current == last ? unchanged + 1 : 0
            last = current
            if unchanged == 15, let current { return current }
        }
        return try XCTUnwrap(last, "The pushed chat header never appeared")
    }
}
