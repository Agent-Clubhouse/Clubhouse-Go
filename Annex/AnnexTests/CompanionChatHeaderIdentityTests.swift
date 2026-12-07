import XCTest
import SwiftUI
import UIKit
import Observation
@testable import ClubhouseGo

@MainActor @Observable private final class HeaderIdentityFixture {
    var agent: CompanionAgent
    init(agent: CompanionAgent) { self.agent = agent }
    nonisolated deinit {}
}

@MainActor private struct HeaderIdentityFixtureView: View {
    @Bindable var fixture: HeaderIdentityFixture
    var body: some View {
        CompanionConversationIdentityButton(agent: fixture.agent, isExpanded: .constant(false),
                                            accessibilityLabel: fixture.agent.name)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.white)
            .environment(\.colorScheme, .light)
    }
}

/// Synthetic pixels exercise the header's actual canonical avatar, including async image-version updates.
/// No paired host, network image, screenshot attachment or recorded user asset is involved.
@MainActor final class CompanionChatHeaderIdentityTests: XCTestCase {
    /// Negative proof for the DEBUG UI oracle: real UIKit views move/vanish while a real display link samples.
    func testReflowRecorderDetectsGeometryAndMissingControlsAndRetainsGrace() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        let recorder = CompanionHeaderReflowRecorder()
        defer {
            recorder.stop()
            window.isHidden = true
            original?.makeKey()
        }
        let width = window.bounds.width
        let identity = UIView(frame: CGRect(x: width / 2 - 50, y: 60, width: 100, height: 60))
        let actions = UIView(frame: CGRect(x: width - 100, y: 60, width: 80, height: 44))
        let leading = UIView(frame: CGRect(x: 10, y: 60, width: 44, height: 44))
        for (part, view) in [(CompanionHeaderReflowRecorder.Part.identity, identity), (.actions, actions), (.leading, leading)] {
            window.addSubview(view)
            recorder.register(view, part: part)
        }
        func report() -> CompanionHeaderReflowRecorder.Report {
            recorder.report
        }
        recorder.beginPhase()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(report().phases[0].violations, 0)
        XCTAssertLessThan(recorder.summary.utf8.count, 512, "The compact report must fit an AX snapshot value")
        identity.frame.origin.x += 20
        try await Task.sleep(for: .milliseconds(100))
        identity.frame = CGRect(x: 40, y: 60, width: width - 80, height: 60)
        try await Task.sleep(for: .milliseconds(100))
        actions.frame.origin.x = width - 20
        try await Task.sleep(for: .milliseconds(100))
        identity.isHidden = true
        try await Task.sleep(for: .milliseconds(100))
        let broken = report().phases[0]
        XCTAssertGreaterThan(broken.missing, 0)
        for problem in ["identity off centre", "identity overlaps actions", "identity overlaps the leading item", "actions past the right edge"] {
            XCTAssertTrue(broken.firstViolations.contains { $0.contains(problem) }, "Must detect \(problem)")
        }
        // The baseline phase ends at 2 s only after 30 full samples; otherwise it observes for 6 s (#970).
        // The identity is hidden after ~0.45 s, so allow the full 6 s bound plus scheduling margin.
        let deadline = Date().addingTimeInterval(8)
        while recorder.completedPhases == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(recorder.completedPhases, 1)
        let paused = report().phases[0].missing
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(report().phases[0].missing, paused, "Command delays between phases must not consume observation time")
        recorder.beginPhase()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(report().phases[1].missing, 0, "Missing controls retain the 1-second post-disturbance grace")
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertGreaterThan(report().phases[1].missing, 0, "Missing controls fail after grace expires")
    }

    func testHeaderRendersCustomImageUpdatesAndAbsentImageFallback() async throws {
        let hostID = "header-identity-\(UUID().uuidString)"
        do {
            try await checkHeaderIdentity(hostID: hostID)
        } catch {
            await CompanionIconStore.shared.remove(host: hostID)
            throw error
        }
        await CompanionIconStore.shared.remove(host: hostID)
    }

    /// #642: the Dispatcher's chip row clears the identity by this much; it must cover what the real stacked chip
    /// hangs below a 44pt bar at the largest size the name is allowed.
    func testBarOverflowCoversTheStackedIdentityAtItsLargestSize() {
        let agent = CompanionAgent(id: .init(hostID: "header-overflow", projectID: "fixture", agentID: "navi"),
                                   name: "Navi", subtitle: "", status: .idle, model: nil, capabilities: [])
        for size in [DynamicTypeSize.large, .xxLarge, .accessibility5] {
            let controller = UIHostingController(rootView:
                CompanionConversationIdentityButton(agent: agent, isExpanded: .constant(false), accessibilityLabel: "Navi")
                    .environment(\.dynamicTypeSize, size))
            let height = controller.sizeThatFits(in: CGSize(width: 300, height: 200)).height
            XCTAssertGreaterThan(height, 44)
            XCTAssertLessThanOrEqual((height - 44) / 2, CompanionConversationIdentityButton.overflowBelowBar,
                                     "\(size): identity \(height)pt tall hangs below the bar by more than the chips clear")
        }
    }

    /// UIKit can offer the title less room before the asynchronous bar-width sample catches up.
    /// Exercise the real identity and the production width modifier, not a copy of the layout arithmetic.
    func testStaleWidePrincipalRequestAcceptsNarrowNativeProposal() {
        let agent = CompanionAgent(id: .init(hostID: "header-width", projectID: "fixture", agentID: "header"),
                                   name: "Clubhouse-Orchestrator — streaming release coordination",
                                   subtitle: "", status: .working, model: nil, capabilities: [])
        // A 956pt bar requested 706pt. The portrait bar's native title slot can already be 143pt
        // while SwiftUI still has that old request. Include a still narrower Back/leading-item slot.
        for requested in [CGFloat(706), 190] {
            let controller = UIHostingController(rootView:
                CompanionConversationIdentityButton(agent: agent, isExpanded: .constant(false),
                                                    accessibilityLabel: agent.name)
                    .modifier(CompanionHeaderPrincipalWidth(maximumWidth: requested)))
            for proposed in [CGFloat(64), 143, 190] where proposed < requested {
                let size = controller.sizeThatFits(in: CGSize(width: proposed, height: 88))
                print("HEADER_WIDTH requested=\(requested) proposed=\(proposed) actual=\(size)")
                XCTAssertLessThanOrEqual(size.width, proposed + 0.5,
                                        "A stale wide request must yield to the native title slot before its measurement updates")
                XCTAssertGreaterThanOrEqual(size.height, 44, "The identity keeps its usable target")
            }
            let wide = controller.sizeThatFits(in: CGSize(width: 956, height: 88))
            XCTAssertEqual(wide.width, requested, accuracy: 0.5, "Available room still uses the requested balanced width")
        }
    }

    private func checkHeaderIdentity(hostID: String) async throws {
        var agent = CompanionAgent(id: .init(hostID: hostID, projectID: "fixture", agentID: "header"),
                                   name: "Header fixture", subtitle: "", status: .idle, model: nil,
                                   capabilities: [])
        agent.color = "indigo"
        let fixture = HeaderIdentityFixture(agent: agent)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let originalKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 88)
        let controller = UIHostingController(rootView: HeaderIdentityFixtureView(fixture: fixture))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            originalKeyWindow?.makeKey()
        }

        func pixels() throws -> (magenta: Int, green: Int, indigo: Int) {
            window.layoutIfNeeded(); controller.view.layoutIfNeeded()
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            let rendered = UIGraphicsImageRenderer(bounds: controller.view.bounds, format: format).image { _ in
                controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
            }
            let image = try XCTUnwrap(rendered.cgImage)
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            try bytes.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            var magenta = 0, green = 0, indigo = 0
            for index in stride(from: 0, to: bytes.count, by: 4) {
                let r = bytes[index], g = bytes[index + 1], b = bytes[index + 2]
                if r > 200, g < 50, b > 200 { magenta += 1 }
                if r < 50, g > 200, b < 50 { green += 1 }
                if (70...130).contains(r), (70...130).contains(g), b > 200 { indigo += 1 }
            }
            return (magenta, green, indigo)
        }
        func waitForPixels(_ condition: ((magenta: Int, green: Int, indigo: Int)) -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !condition(try pixels()), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(condition(try pixels()), "The canonical header avatar must display the expected image version")
        }
        func icon(_ color: UIColor) async throws -> CompanionIconReference {
            let data = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).pngData { context in
                color.setFill(); context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
            }
            let key = await CompanionIconStore.shared.ingest(dataURL: "data:image/png;base64," + data.base64EncodedString(),
                                                            host: hostID, kind: .agent, id: agent.id.agentID)
            return try XCTUnwrap(key)
        }

        try await Task.sleep(for: .milliseconds(100))
        let fallback = try pixels()
        XCTAssertEqual(fallback.magenta, 0); XCTAssertEqual(fallback.green, 0)
        XCTAssertGreaterThan(fallback.indigo, 100, "An absent image renders the canonical identity colour/initials")

        let first = try await icon(.magenta)
        fixture.agent.icon = first
        try await waitForPixels { $0.magenta > 100 && $0.green == 0 }
        let updated = try await icon(.green)
        XCTAssertNotEqual(first.version, updated.version)
        fixture.agent.icon = updated
        try await waitForPixels { $0.green > 100 && $0.magenta == 0 }

        fixture.agent.icon = nil
        try await waitForPixels { $0.magenta == 0 && $0.green == 0 && $0.indigo > 100 }
    }
}
