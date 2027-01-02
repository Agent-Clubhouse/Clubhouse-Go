import XCTest
import SwiftUI
import UIKit
import ClubhouseTransport
@testable import ClubhouseGo

/// Exercise the actual pinned Dispatcher row and routed sender view, including a decodable image.
/// Domain tests cover selection; the image case separately asserts profile pixels in both consumers.
@MainActor final class CompanionAvatarRenderingTests: XCTestCase {
    func testDispatcherCustomColourEmojiAndImageSurviveIconOmittedSnapshot() async throws {
        let cacheHost = "dispatcher-avatar-test-" + UUID().uuidString
        do {
            try await checkDispatcherRendering(cacheHost: cacheHost)
        } catch {
            await CompanionIconStore.shared.remove(host: cacheHost)
            throw error
        }
        await CompanionIconStore.shared.remove(host: cacheHost)
    }

    private func checkDispatcherRendering(cacheHost: String) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }, "Requires a foreground-active hosted test scene")
        let originalKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let store = CompanionStore(service: CompanionPreviewService())
        var host = CompanionPreviewService.hosts(now: Date(), dispatcher: true)[0]
        // The bounded store validates the declared pixel size, so render exactly 16x16 pixels, not points.
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let icon = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16), format: format).pngData { context in
            UIColor.cyan.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        let agentID = try XCTUnwrap(host.dispatcher?.liveAgent?.id.agentID)
        let version = CompanionIconReference.digest(icon)
        let metadata: AnnexJSON = .object(["version": .string(version), "type": .string("image/png"),
            "bytes": .integer(Int64(icon.count)), "width": .integer(16), "height": .integer(16)])
        await CompanionIconStore.shared.setFetcher(for: cacheHost) { _, _ in
            .init(status: 200, contentType: "image/png", data: icon, version: version)
        }
        let initialSnapshot = AnnexEnvelope(type: "snapshot", payload: .object([
            "iconRefs": .object(["agents": .object([agentID: metadata])])
        ]))
        var catalog = await CompanionIconCatalog().applyingSnapshot(initialSnapshot, host: cacheHost, store: .shared)
        let reference = try XCTUnwrap(catalog.agents[agentID])
        let decoded = await CompanionIconStore.shared.image(for: reference, points: 32)
        XCTAssertNotNil(decoded, "The image case must actually decode through the bounded store")
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 360, height: 240)
        let hosting = UIHostingController(rootView: AnyView(EmptyView()))
        window.rootViewController = hosting
        defer {
            window.isHidden = true
            window.rootViewController = nil
            originalKeyWindow?.makeKey()
        }
        window.makeKeyAndVisible()

        for appearance in ["Colour", "Emoji", "Image", "Icon-omitted snapshot"] {
            let showsImage = appearance == "Image" || appearance == "Icon-omitted snapshot"
            var agent = try XCTUnwrap(host.dispatcher?.liveAgent)
            if appearance == "Icon-omitted snapshot" {
                let omitted = AnnexEnvelope(type: "snapshot", payload: .object([
                    "iconRefs": .object(["agents": .object([:])]),
                    "snapshotTruncated": .object([
                        "version": .integer(1), "reason": .string("frame_limit"), "bytes": .integer(9 * 1024 * 1024),
                        "omitted": .array([.string("iconRefs")])
                    ])
                ]))
                catalog = await catalog.applyingSnapshot(omitted, host: cacheHost, store: .shared)
                XCTAssertEqual(catalog.agents[agentID], reference, "The snapshot must not turn omitted icons into removed images")
            }
            agent.color = "rose"
            agent.emoji = appearance == "Colour" ? nil : "🧭" // Image also tests coexistence in both consumers.
            agent.icon = showsImage ? catalog.agents[agentID] : nil
            host.dispatcher?.agent = agent
            let message = CompanionMessage(id: "dispatcher-appearance", role: .user, text: "Update from the Dispatcher.", source: "mcp",
                                           routed: [.init(sender: .init(agentID: agent.id.agentID, name: "Dispatcher"), text: "Update from the Dispatcher.")])
            let content = VStack(alignment: .leading, spacing: 20) {
                CompanionDispatcherRow(store: store, host: host)
                    .frame(height: 64, alignment: .leading)
                CompanionMessageView(message: message, expansion: CompanionTranscriptExpansion())
                    .environment(\.companionSenderResolver, CompanionSenderResolver(agents: host.allAgents))
                    .frame(height: 96, alignment: .topLeading)
            }
            .padding(16).frame(width: 360, height: 240, alignment: .topLeading)
            .companionTheme(.clubhouse)
            .environment(\.colorScheme, .light)
            .ignoresSafeArea()
            .id(appearance)
            // Host the navigation row in UIKit. ImageRenderer cannot reliably rasterize NavigationLink.
            let hitsBefore = await CompanionIconStore.shared.statistics.hits
            hosting.rootView = AnyView(content)
            hosting.view.layoutIfNeeded()
            let image: UIImage
            if showsImage {
                image = try await expectProfilePixels(in: hosting.view, hitsBefore: hitsBefore)
            } else {
                image = snapshot(hosting.view)
                XCTAssertEqual(try profilePixelArea(in: image, panel: Self.rowPanel), 0, "\(appearance) must not render cyan profile pixels in pinned row")
                XCTAssertEqual(try profilePixelArea(in: image, panel: Self.senderPanel), 0, "\(appearance) must not render cyan profile pixels in routed sender")
            }
            XCTAssertGreaterThan(image.size.width, 0, "\(appearance) must render both row and sender")
            attach(image, named: "Dispatcher custom \(appearance.lowercased()): pinned row and sender")
        }
    }

    // These panels belong to this fixed-size fixture, not to production avatar coordinates.
    private static let rowPanel = CGRect(x: 16, y: 16, width: 328, height: 64)
    private static let senderPanel = CGRect(x: 16, y: 100, width: 328, height: 96)

    private func snapshot(_ view: UIView) -> UIImage {
        view.window?.layoutIfNeeded()
        view.layoutIfNeeded()
        return UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            // SwiftUI can defer display after layout and the cached-image task have completed.
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
    }

    private func expectProfilePixels(in view: UIView, hitsBefore: Int, file: StaticString = #filePath, line: UInt = #line) async throws -> UIImage {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        // Wait for both CompanionIconPicture tasks (pinned row + routed sender) to read from the bounded store,
        // sharing the 2 s deadline with the display readback below.
        while await CompanionIconStore.shared.statistics.hits < hitsBefore + 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let hitsAfter = await CompanionIconStore.shared.statistics.hits
        XCTAssertGreaterThanOrEqual(hitsAfter, hitsBefore + 2,
                                    "Both pinned row and routed sender must load the cached profile image independently",
                                    file: file, line: line)
        var image = snapshot(view)
        var rowArea = try profilePixelArea(in: image, panel: Self.rowPanel)
        var senderArea = try profilePixelArea(in: image, panel: Self.senderPanel)
        if rowArea < 100 || senderArea < 100 {
            let remaining = ContinuousClock.now.duration(to: deadline)
            let remainingSeconds = max(0, Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18)
            if remainingSeconds > 0 {
                _ = await MainQueueConditionPoll.run(timeout: remainingSeconds) {
                    image = self.snapshot(view)
                    rowArea = (try? self.profilePixelArea(in: image, panel: Self.rowPanel)) ?? 0
                    senderArea = (try? self.profilePixelArea(in: image, panel: Self.senderPanel)) ?? 0
                    return rowArea >= 100 && senderArea >= 100
                }
            }
        }
        if rowArea < 100 || senderArea < 100 {
            image = snapshot(view)
            rowArea = try profilePixelArea(in: image, panel: Self.rowPanel)
            senderArea = try profilePixelArea(in: image, panel: Self.senderPanel)
        }
        print("AVATAR_PROFILE_PIXELS rowPointArea=\(rowArea) senderPointArea=\(senderArea)")
        XCTAssertGreaterThanOrEqual(rowArea, 100, "Pinned row must render the cyan profile image over its emoji", file: file, line: line)
        XCTAssertGreaterThanOrEqual(senderArea, 100, "Routed sender must render the cyan profile image over its emoji", file: file, line: line)
        return image
    }

    /// Count only the synthetic image's opaque cyan pixels, in square points independent of display scale.
    private func profilePixelArea(in snapshot: UIImage, panel: CGRect) throws -> CGFloat {
        let image = try XCTUnwrap(snapshot.cgImage)
        let scaleX = CGFloat(image.width) / snapshot.size.width
        let scaleY = CGFloat(image.height) / snapshot.size.height
        let pixels = CGRect(x: panel.minX * scaleX, y: panel.minY * scaleY,
                            width: panel.width * scaleX, height: panel.height * scaleY).integral
        let crop = try XCTUnwrap(image.cropping(to: pixels))
        let context = try XCTUnwrap(CGContext(data: nil, width: crop.width, height: crop.height, bitsPerComponent: 8, bytesPerRow: crop.width * 4,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: CGFloat(crop.width), height: CGFloat(crop.height)))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var matching = 0
        for offset in stride(from: 0, to: crop.width * crop.height * 4, by: 4) {
            if bytes[offset] <= 3 && bytes[offset + 1] >= 252 && bytes[offset + 2] >= 252 && bytes[offset + 3] >= 252 { matching += 1 }
        }
        return CGFloat(matching) / (scaleX * scaleY)
    }
}
