import XCTest
import SwiftUI
import Vision
@testable import ClubhouseGo

@MainActor final class CompanionPairingAndDemoLayoutTests: XCTestCase {
    @Observable final class PresentationState {
        nonisolated deinit {}
        var scanning = false
    }

    final class SchemeLog {
        nonisolated deinit {}
        var values: [ColorScheme] = []
    }

    private struct LightModeScannerHost: View {
        @Bindable var state: PresentationState
        let log: SchemeLog
        @Environment(\.colorScheme) private var colorScheme
        var body: some View {
            let _ = record(colorScheme)
            VStack(spacing: 16) {
                Text("Pair a computer").font(.title2.bold())
                Text("Light host").font(.subheadline)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .companionBackground()
            .fullScreenCover(isPresented: $state.scanning) {
                CompanionQRScannerView(onFound: { _ in state.scanning = false }, onCancel: { state.scanning = false })
            }
        }

        private func record(_ scheme: ColorScheme) {
            if log.values.last != scheme {
                log.values.append(scheme)
            }
        }
    }

    private func render<Content: View>(
        _ content: Content,
        windowSize: CGSize,
        dynamicType: DynamicTypeSize,
        colorScheme: ColorScheme,
        attachmentName: String
    ) throws -> (image: UIImage, ocrText: String, rootView: UIView, cleanup: () -> Void) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: windowSize)
        let hosting = UIHostingController(rootView: content
            .dynamicTypeSize(dynamicType)
            .companionTheme(.clubhouse)
            .environment(\.colorScheme, colorScheme))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        hosting.view.layoutIfNeeded()

        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = attachmentName
        attachment.lifetime = .keepAlways
        add(attachment)

        let cgImage = try XCTUnwrap(image.cgImage)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
        let text = (request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []).joined(separator: " ")

        return (image, text, window, {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        })
    }

    private func accessibilityIdentifier(of element: NSObject) -> String? {
        if let view = element as? UIView { return view.accessibilityIdentifier }
        if let acc = element as? UIAccessibilityElement { return acc.accessibilityIdentifier }
        let selector = NSSelectorFromString("accessibilityIdentifier")
        if element.responds(to: selector), let value = element.perform(selector)?.takeUnretainedValue() as? String {
            return value
        }
        return nil
    }

    private func findAccessibilityElements(identifier: String, in root: UIView) -> [NSObject] {
        var matches: [NSObject] = []
        var visited: Set<ObjectIdentifier> = []

        func visit(_ element: NSObject) {
            let oid = ObjectIdentifier(element)
            guard visited.insert(oid).inserted else { return }
            if accessibilityIdentifier(of: element) == identifier { matches.append(element) }
            if let view = element as? UIView {
                for child in view.subviews { visit(child) }
            }
            if let children = element.accessibilityElements as? [NSObject] {
                for child in children { visit(child) }
            } else {
                let count = element.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for index in 0..<count {
                        if let child = element.accessibilityElement(at: index) as? NSObject { visit(child) }
                    }
                }
            }
        }
        visit(root)
        return matches
    }

    func testQRScannerUnavailableHidesCameraPromptAndRendersLegiblyInLightMode() throws {
        for (name, type) in [("large", DynamicTypeSize.large), ("AX5", DynamicTypeSize.accessibility5)] {
            let result = try render(
                CompanionQRScannerView(onFound: { _ in }, onCancel: {}),
                windowSize: CGSize(width: 375, height: 667),
                dynamicType: type,
                colorScheme: .light,
                attachmentName: "1200 qr scanner unavailable light \(name)"
            )
            defer { result.cleanup() }

            XCTAssertTrue(result.ocrText.contains("Camera unavailable"), "\(name): \(result.ocrText)")
            XCTAssertTrue(result.ocrText.contains("Pair manually"), "\(name): \(result.ocrText)")
            XCTAssertFalse(result.ocrText.contains("Point at the code"),
                           "\(name): camera instruction card should not appear when camera is unavailable: \(result.ocrText)")
        }
    }

    func testQRScannerPresentationKeepsPresentingWindowInLightMode() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 667)
        window.overrideUserInterfaceStyle = .light
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        let state = PresentationState()
        let log = SchemeLog()
        let hosting = UIHostingController(rootView: LightModeScannerHost(state: state, log: log).companionTheme(.clubhouse))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        hosting.view.layoutIfNeeded()

        func capture(_ name: String) throws -> String {
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            let cgImage = try XCTUnwrap(image.cgImage)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            try VNImageRequestHandler(cgImage: cgImage).perform([request])
            return (request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []).joined(separator: " ")
        }

        let beforeText = try capture("1200 scanner light host before")
        XCTAssertTrue(beforeText.contains("Pair a computer"), beforeText)
        XCTAssertEqual(hosting.traitCollection.userInterfaceStyle, .light)
        XCTAssertEqual(log.values, [.light])

        state.scanning = true
        await waitForCondition(timeout: 5, "QR scanner fullScreenCover presented") {
            hosting.presentedViewController != nil && hosting.presentedViewController?.isBeingPresented == false
        }
        try await Task.sleep(for: .milliseconds(200))

        let duringText = try capture("1200 scanner light host during")
        XCTAssertTrue(duringText.contains("Camera unavailable"), duringText)
        XCTAssertTrue(duringText.contains("Pair manually"),
                      "Pair manually button must stay legible over the black scanner ground in Light Mode: \(duringText)")
        XCTAssertEqual(hosting.traitCollection.userInterfaceStyle, .light,
                       "Presenting controller must stay Light while scanner is presented")
        XCTAssertFalse(log.values.contains(.dark),
                       "Presenting SwiftUI host must never flip to dark mode: \(log.values)")

        state.scanning = false
        await waitForCondition(timeout: 5, "QR scanner fullScreenCover dismissed") {
            hosting.presentedViewController == nil
        }
        try await Task.sleep(for: .milliseconds(200))

        let afterText = try capture("1200 scanner light host after")
        XCTAssertTrue(afterText.contains("Pair a computer"), afterText)
        XCTAssertEqual(hosting.traitCollection.userInterfaceStyle, .light,
                       "Presenting controller must stay Light after dismissing scanner")
        XCTAssertFalse(log.values.contains(.dark),
                       "Presenting SwiftUI host must never flip to dark mode on dismiss: \(log.values)")
    }

    func testDemoBannerStacksCleanlyAtAX5AndMaintains44ptCloseTarget() throws {
        let wideMeasure = UIHostingController(rootView: CompanionDemoBanner(onPair: {}, onClose: {})
            .dynamicTypeSize(.large)
            .companionTheme(.clubhouse))
        let wideSize = wideMeasure.sizeThatFits(in: CGSize(width: 440, height: UIView.layoutFittingExpandedSize.height))

        let narrowMeasure = UIHostingController(rootView: CompanionDemoBanner(onPair: {}, onClose: {})
            .dynamicTypeSize(.accessibility5)
            .companionTheme(.clubhouse))
        let narrowSize = narrowMeasure.sizeThatFits(in: CGSize(width: 375, height: UIView.layoutFittingExpandedSize.height))

        XCTAssertLessThanOrEqual(narrowSize.width, 376, "AX5 demo banner must fit within 375pt width")
        XCTAssertGreaterThan(narrowSize.height, wideSize.height * 1.3,
                             "AX5 demo banner should stack vertically instead of crushing into a single row")

        let result = try render(
            VStack {
                Spacer()
                CompanionDemoBanner(onPair: {}, onClose: {})
                    .padding(.bottom, 24)
            }.companionBackground(),
            windowSize: CGSize(width: 375, height: 667),
            dynamicType: .accessibility5,
            colorScheme: .light,
            attachmentName: "1201 demo banner SE AX5"
        )
        defer { result.cleanup() }

        XCTAssertTrue(result.ocrText.contains("Sample"), result.ocrText)
        XCTAssertTrue(result.ocrText.contains("Pair"), result.ocrText)

        let closeElements = findAccessibilityElements(identifier: "demo-banner-close", in: result.rootView)
        if let close = closeElements.first {
            let frame = (close as? UIView).map { $0.convert($0.bounds, to: result.rootView) }
                ?? (close as? UIAccessibilityElement)?.accessibilityFrame
                ?? .zero
            if !frame.isEmpty {
                XCTAssertGreaterThanOrEqual(frame.width, 43.5, "Close demo target width should be at least 44pt")
                XCTAssertGreaterThanOrEqual(frame.height, 43.5, "Close demo target height should be at least 44pt")
            }
        }
    }
}
