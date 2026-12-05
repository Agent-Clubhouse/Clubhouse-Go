import XCTest
import WebKit
import UIKit
@testable import ClubhouseGo

/// The accepted iOS mapping has a responsiveness watchdog/process-loss fence, not a public RSS cap.
/// Keep the desktop retirement expectation visibly separate from what this native probe observes.
@MainActor final class CompanionHTMLMemoryTests: XCTestCase {
    func testBoundedFixtureRecordsNativeResponsivenessAndRetirementWithoutClaimingRSSCap() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let controller = UIViewController(); window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousKey?.makeKeyAndVisible() }
        for remote in [false, true] {
            let source = try XCTUnwrap(CompanionHTMLTestFixtures.sources["memory-bomb.html"])
            var reason: String?
            let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { reason = $0 })
            var view: WKWebView? = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
            if let view {
                view.frame = controller.view.bounds
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                controller.view.addSubview(view)
                XCTAssertTrue(view.window === window)
                XCTAssertFalse(view.bounds.isEmpty)
            }
            defer { coordinator.retire(); view?.removeFromSuperview(); view = nil }
            let loadProbe = CompanionHTMLNativeLoadProbe(view: try XCTUnwrap(view), coordinator: coordinator)
            defer { withExtendedLifetime(loadProbe) {} }
            coordinator.update(source: source, remote: remote)
            // This budget fixture can retire during execution. First prove native commit,
            // then keep the entire original nine-second observation window.
            try await loadProbe.waitForCommit(requireActive: false)
            let clock = ContinuousClock(), started = clock.now
            var previous = started, maximumGap = loadProbe.maximumReadinessGap, heartbeats = loadProbe.readinessTicks
            while started.duration(to: clock.now) < .seconds(9), reason == nil {
                try await Task.sleep(for: .milliseconds(100))
                let now = clock.now
                maximumGap = max(maximumGap, previous.duration(to: now)); previous = now
                heartbeats += 1
            }
            XCTAssertNotNil(view)
            XCTAssertTrue(coordinator.document.served, "The memory fixture must actually reach WebKit")
            XCTAssertGreaterThan(heartbeats, 0)
            XCTAssertLessThan(maximumGap, .seconds(5), "The native main actor became unresponsive")
            let observation = """
            Accepted iOS mapping; requestedRemote=\(remote); effectiveRemote=\(remote && CompanionHTMLPreviewPolicy.remoteContentEnabled)
            WKWebView was attached to the visible native test window (avoid background timer throttling).
            Native initialization: \(loadProbe.diagnostics)
            Native main-actor heartbeats (including initialization): \(heartbeats)
            Longest native gap: \(maximumGap)
            Native retirement: \(reason ?? "none within the fixture safety window; manually retired afterward")
            Source bytes retained: \(source.utf8.count)
            Desktop configured-RSS retirement is NOT established by this test.
            A responsive page can allocate without triggering the iOS hang watchdog.
            Native process/RSS measurements and the independent iOS security review remain required acceptance evidence.
            """
            let attachment = XCTAttachment(string: observation)
            attachment.name = "Bounded memory fixture native observation remote=\(remote)"
            attachment.lifetime = .keepAlways; add(attachment)
            coordinator.retire(); view?.removeFromSuperview(); view = nil
            XCTAssertTrue(coordinator.retired)
            XCTAssertNil(coordinator.document.data)
        }
    }
}
