import XCTest
import SwiftUI
import Vision
@testable import ClubhouseGo

@MainActor final class CompanionSettingsLayoutTests: XCTestCase {
    func testGroupCallsToggleFitsNarrowRowAtAccessibilityXXXL() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 667)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        let rowWidth: CGFloat = 311
        let measure = UIHostingController(rootView: CompanionVoiceGroupSettingToggle()
            .dynamicTypeSize(.accessibility5)
            .companionTheme(.clubhouse))
        let fitted = measure.sizeThatFits(in: CGSize(width: rowWidth, height: UIView.layoutFittingExpandedSize.height))
        XCTAssertLessThanOrEqual(fitted.width, rowWidth + 1,
                                 "Group calls toggle header should stack Experimental pill instead of overflowing 311pt width")

        let content = Form {
            Section("Voice") {
                CompanionVoiceGroupSettingToggle()
            }
        }
        .dynamicTypeSize(.accessibility5)
        .companionTheme(.clubhouse)
        .environment(\.colorScheme, .light)

        let hosting = UIHostingController(rootView: content)
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        hosting.view.layoutIfNeeded()

        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "1202 group calls toggle SE AX5"
        attachment.lifetime = .keepAlways
        add(attachment)

        let cgImage = try XCTUnwrap(image.cgImage)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
        let text = (request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []).joined(separator: " ")
        let normalized = text.replacingOccurrences(of: "- ", with: "")
        XCTAssertTrue(normalized.contains("Group calls"), text)
        XCTAssertTrue(normalized.contains("Experimental"), text)
    }
}
