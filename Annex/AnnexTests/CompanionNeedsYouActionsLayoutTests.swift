import XCTest
import SwiftUI
import Vision
@testable import ClubhouseGo

@MainActor final class CompanionNeedsYouActionsLayoutTests: XCTestCase {
    private func renderAndMeasure<Content: View>(
        _ content: Content,
        windowSize: CGSize = CGSize(width: 375, height: 760),
        cardWidth: CGFloat = 311,
        dynamicType: DynamicTypeSize,
        colorScheme: ColorScheme = .light,
        theme: CompanionDesktopTheme? = nil,
        attachmentName: String
    ) throws -> (fittedSize: CGSize, ocrText: String) {
        let theme = theme ?? .clubhouse
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: windowSize)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        let measuredView = content
            .dynamicTypeSize(dynamicType)
            .companionTheme(theme)
            .environment(\.colorScheme, colorScheme)
        let measureHost = UIHostingController(rootView: measuredView)
        let fitted = measureHost.sizeThatFits(in: CGSize(width: cardWidth, height: UIView.layoutFittingExpandedSize.height))

        let renderedView = VStack(alignment: .leading) {
            content
                .frame(width: cardWidth, alignment: .leading)
                .padding(16)
                .background(CompanionCardBackground())
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            Spacer()
        }
        .padding(.horizontal, max(0, (windowSize.width - cardWidth) / 2 - 16))
        .padding(.top, 16)
        .dynamicTypeSize(dynamicType)
        .companionBackground()
        .companionTheme(theme)
        .environment(\.colorScheme, colorScheme)

        let hosting = UIHostingController(rootView: renderedView)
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
        return (fitted, text)
    }

    func testHelperRequestActionsStackAndFitAtAccessibilityXXXL() throws {
        let store = CompanionStore(service: CompanionPreviewService())
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        let request = CompanionHelperRequest(
            id: "dispose-1",
            hostID: "preview-studio",
            projectID: "clubhouse",
            kind: .dispose,
            requesterID: "orchestrator",
            requesterName: "Orchestrator",
            helperID: "helper-1",
            helperName: "swift-helper",
            requestedAt: .now,
            expiresAt: nil,
            summary: "Orchestrator asked to dispose of swift-helper",
            task: nil,
            requestedRouting: nil,
            startWarning: nil,
            dispose: .init(uncommittedFiles: 2, unpushedCommits: 1, workAtRisk: true, canDispose: true)
        )

        let regular = try renderAndMeasure(
            CompanionHelperRequestActions(request: request, store: store),
            dynamicType: .large,
            attachmentName: "1198 helper actions large"
        )
        let ax5 = try renderAndMeasure(
            CompanionHelperRequestActions(request: request, store: store),
            dynamicType: .accessibility5,
            attachmentName: "1198 helper actions AX5"
        )

        XCTAssertLessThanOrEqual(ax5.fittedSize.width, 312, "AX5 helper request actions must fit inside 311pt card width")
        XCTAssertGreaterThan(ax5.fittedSize.height, regular.fittedSize.height * 1.5,
                             "AX5 helper request actions should stack vertically instead of sharing one cramped row")
        XCTAssertTrue(ax5.ocrText.contains("Decline"), ax5.ocrText)
        XCTAssertTrue(ax5.ocrText.contains("Dispose"), ax5.ocrText)
        XCTAssertTrue(ax5.ocrText.contains("anyway"), ax5.ocrText)
    }

    func testGrantRequestActionsWrapInsideNarrowCardAtAccessibilityXXXL() throws {
        let store = CompanionStore(service: CompanionPreviewService())
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        let request = CompanionGrantRequest(
            id: "grant-1",
            hostID: "preview-studio",
            projectID: "clubhouse",
            kind: .call,
            agentID: "river",
            agentName: "River",
            actionLabels: ["Manage devices"],
            whereLabel: "the app",
            toolName: "remove_device",
            summary: "Remove a paired device",
            detail: "Remove Travel iPad from this computer.",
            arguments: nil,
            reason: "Cleanup old device",
            allowEffect: "Allow once runs this call only.",
            requestedAt: .now,
            expiresAt: nil,
            answers: [.decline, .allowOnce],
            update: nil,
            controlEpoch: nil
        )

        let narrow = try renderAndMeasure(
            CompanionGrantRequestActions(request: request, store: store, showsOpenChat: false),
            cardWidth: 280,
            dynamicType: .accessibility5,
            attachmentName: "1199 grant actions narrow AX5"
        )

        XCTAssertLessThanOrEqual(narrow.fittedSize.width, 281,
                                 "Vertical ViewThatFits fallback must allow wrapping instead of overflowing 280pt width")
        XCTAssertTrue(narrow.ocrText.contains("Decline"), narrow.ocrText)
        XCTAssertTrue(narrow.ocrText.contains("Allow"), narrow.ocrText)
        XCTAssertTrue(narrow.ocrText.contains("once"), narrow.ocrText)
    }
}
