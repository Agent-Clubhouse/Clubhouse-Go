import XCTest
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
@testable import ClubhouseGo

/// Bounded, synthetic regression proofs for "the photo picker button hangs the chat after render".
///
/// Limits: neither test drives or presents the real system PhotosPicker, and neither reads the photo library.
/// The first test presents a plain sheet in its place to reproduce the presentation side effects the composer
/// sees: resigned focus, keyboard hide, and safe-area/environment changes while the attach control is mounted.
/// The second covers only the synthetic fixture given to the app's decode path. It says nothing about
/// memory/jetsam, library or iCloud behaviour.
@MainActor final class CompanionAttachPickerResponsivenessTests: XCTestCase {
    /// Records main-thread scheduling gaps while running. A hang shows up as one long gap.
    private final class Heartbeat {
        private(set) var maxGap: Duration = .zero
        private var task: Task<Void, Never>?
        func start() {
            let clock = ContinuousClock()
            task = Task { @MainActor [weak self] in
                var last = clock.now
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(5))
                    let now = clock.now
                    self?.maxGap = max(self?.maxGap ?? .zero, last.duration(to: now))
                    last = now
                }
            }
        }
        func stop() { task?.cancel(); task = nil }
    }

    func testPresentingOverTheFocusedComposerSettlesWithTheAttachPickerMounted() async throws {
        let service = CompanionPreviewService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts)); await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        XCTAssertNotNil(store.attachmentLimits(for: target), "The fixture must mount the real PhotosPicker control")
        XCTAssertFalse(CompanionAttachButton.usesSampleImages, "Hosted tests must use the PhotosPicker path, not sample images")

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        let controller = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        var counts: [String: Int] = [:]
        let oldBody = CompanionConversationBuildProbe.record
        let oldChrome = CompanionConversationBuildProbe.recordChrome
        let oldAttach = CompanionConversationBuildProbe.recordAttach
        CompanionConversationBuildProbe.record = { kind, current in
            if current == target { counts[kind == .body ? "parent" : "timeline", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordChrome = { kind, current in
            if current == target { counts[kind == .header ? "header" : "composer", default: 0] += 1 }
        }
        CompanionConversationBuildProbe.recordAttach = { current in
            if current == target { counts["attach", default: 0] += 1 }
        }
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            CompanionConversationBuildProbe.record = oldBody
            CompanionConversationBuildProbe.recordChrome = oldChrome
            CompanionConversationBuildProbe.recordAttach = oldAttach
            controller.presentedViewController?.dismiss(animated: false)
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            store.stop()
        }

        /// Waits for 400 ms without any probed body evaluation, within 4 s. Returns the evaluations since `baseline`.
        func settle(_ phase: String, since baseline: [String: Int]? = nil) async throws -> [String: Int] {
            let start = baseline ?? counts
            var last = counts, quiet = 0
            for _ in 0..<200 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                if last == counts { quiet += 1 } else { quiet = 0 }
                last = counts
                if quiet >= 20 { return counts.merging(start) { now, before in now - before } }
            }
            let delta = counts.merging(start) { now, before in now - before }
            XCTFail("\(phase): body evaluations never settled; evaluations in 4 s: \(delta.sorted { $0.key < $1.key })")
            return delta
        }
        func find(_ view: UIView) -> UITextView? {
            (view as? UITextView) ?? view.subviews.lazy.compactMap(find).first
        }

        for _ in 0..<250 where find(window) == nil || counts["attach", default: 0] == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(counts["attach", default: 0], 0, "The attach control (PhotosPicker) was never mounted")
        let input = try XCTUnwrap(find(window))
        var report: [String] = []
        // Two cycles: the first presentation in a process also pays the one-time cost of loading sheet machinery
        // (observed ~340 ms in a Debug, coverage-instrumented simulator build). The second, warm cycle must stay under
        // the 250 ms hang threshold. Neither may exceed 1 s.
        for cycle in 1...2 {
            // UIKit restores the field's focus when a sheet dismisses, so the second cycle may already be focused.
            if !input.isFirstResponder {
                let keyboardShown = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
                XCTAssertTrue(input.becomeFirstResponder())
                await fulfillment(of: [keyboardShown], timeout: 10)
            }
            XCTAssertTrue(input.isFirstResponder, "Cycle \(cycle): the composer must be focused before presenting")
            _ = try await settle("Cycle \(cycle): focused composer")

            // The picker is a system sheet. A plain sheet reproduces what the composer sees when it presents:
            // focus resigns, the keyboard hides, and the bottom bar's environment and geometry change.
            let beforePresenting = counts
            let presenting = Heartbeat(); presenting.start()
            let keyboardHidden = expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
            let sheet = UIViewController()
            sheet.view.backgroundColor = .systemBackground
            sheet.modalPresentationStyle = .pageSheet
            controller.present(sheet, animated: true)
            await fulfillment(of: [keyboardHidden], timeout: 10)
            let presented = try await settle("Cycle \(cycle): sheet presented over the focused composer", since: beforePresenting)
            presenting.stop()

            let beforeDismissing = counts
            let dismissing = Heartbeat(); dismissing.start()
            let dismissed = expectation(description: "Sheet dismissed")
            sheet.dismiss(animated: true) { dismissed.fulfill() }
            await fulfillment(of: [dismissed], timeout: 10)
            let afterDismiss = try await settle("Cycle \(cycle): sheet dismissed", since: beforeDismissing)
            dismissing.stop()

            for key in ["attach", "composer", "header", "parent"] {
                XCTAssertLessThanOrEqual(presented[key, default: 0], 40, "Cycle \(cycle): \(key) re-evaluated \(presented[key, default: 0]) times for one presentation")
                XCTAssertLessThanOrEqual(afterDismiss[key, default: 0], 40, "Cycle \(cycle): \(key) re-evaluated \(afterDismiss[key, default: 0]) times after dismissal")
            }
            let limit: Duration = cycle == 1 ? .seconds(1) : .milliseconds(250)
            XCTAssertLessThan(presenting.maxGap, limit, "Cycle \(cycle): the main thread stalled while presenting")
            XCTAssertLessThan(dismissing.maxGap, limit, "Cycle \(cycle): the main thread stalled while dismissing")
            report.append("cycle=\(cycle) presented=\(presented.sorted { $0.key < $1.key }) presentMaxGapMs=\(Self.ms(presenting.maxGap)) "
                + "dismissed=\(afterDismiss.sorted { $0.key < $1.key }) dismissMaxGapMs=\(Self.ms(dismissing.maxGap))")
        }
        Self.attach("ATTACH_PRESENTATION", report.joined(separator: "\n"))
    }

    func testProcessingSyntheticFullSizePhotosKeepsTheMainThreadResponsive() async throws {
        // 48 MP (8000×6000), roughly a full-resolution main-camera photo. Grayscale keeps the fixture's own memory low.
        let fixture = try await Task.detached(priority: .userInitiated) { try Self.syntheticJPEG(width: 8000, height: 6000) }.value
        let heartbeat = Heartbeat()
        heartbeat.start()
        // Let the heartbeat take a baseline sample before the work starts.
        try await Task.sleep(for: .milliseconds(30))
        let processed = await CompanionImageProcessor.processAll([fixture, fixture], limits: CompanionPreviewService.attachments)
        heartbeat.stop()
        XCTAssertNil(processed.problem)
        XCTAssertEqual(processed.images.count, 2)
        XCTAssertEqual(processed.images.map { max($0.width, $0.height) }, [2048, 2048])
        XCTAssertLessThan(heartbeat.maxGap, .milliseconds(100), "Processing a synthetic 48 MP image blocked the main thread")
        Self.attach("ATTACH_DECODE", "fixtureBytes=\(fixture.count) maxGapMs=\(Self.ms(heartbeat.maxGap))")
    }

    private static func attach(_ name: String, _ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name; attachment.lifetime = .keepAlways
        XCTContext.runActivity(named: name) { $0.add(attachment) }
    }

    private static func ms(_ d: Duration) -> Int {
        Int(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
    }

    /// A generated, non-trivial grayscale gradient. No photo library access.
    nonisolated private static func syntheticJPEG(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        let gradient = try XCTUnwrap(CGGradient(colorSpace: CGColorSpaceCreateDeviceGray(),
                                                colorComponents: [0.1, 1, 0.9, 1, 0.3, 1], locations: [0, 0.5, 1], count: 3))
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        for index in 0..<64 {
            context.setFillColor(gray: CGFloat(index % 8) / 8, alpha: 1)
            context.fillEllipse(in: CGRect(x: (index * 977) % width, y: (index * 613) % height, width: 900, height: 700))
        }
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }
}
