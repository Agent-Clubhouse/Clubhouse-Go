import Testing
import SwiftUI
import UIKit
@testable import ClubhouseGo

/// The mounted card's clock (#1098): its content reads `reason` each time it renders.
@MainActor @Suite(.serialized) struct CompanionApprovalCardTickTests {
    @Test func theCardTicksOnlyWhileTheClockCanChangeIt() async throws {
        var renders = 0
        let presenter = CompanionFullEventPresenter(open: { _ in }, canApprove: { _ in false },
                                                    reason: { _ in renders += 1; return nil })
        var approval = CompanionApproval(id: "tick", toolName: "Command", summary: "Run", options: [])
        approval.resolution = .submitting
        approval.deadline = Date().addingTimeInterval(60)
        func card() -> AnyView {
            AnyView(CompanionApprovalCard(approval: approval, canRespond: true) { _ in }
                .environment(\.companionFullEventPresenter, presenter))
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: card())
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func rendersOver(_ duration: Duration) async throws -> Int {
            let before = renders
            try await Task.sleep(for: duration)
            return renders - before
        }

        try await Task.sleep(for: .seconds(1))
        #expect(renders > 0)
        #expect(try await rendersOver(.milliseconds(2_500)) == 0, "A settled request must not tick")

        // A send that failed puts the same card back to pending, and its clock has to start again.
        approval.resolution = .pending
        approval.deadline = Date().addingTimeInterval(4)
        host.rootView = card()
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await rendersOver(.milliseconds(2_200)) >= 2, "A pending request ticks toward its deadline")

        try await Task.sleep(for: .milliseconds(2_800))
        #expect(try await rendersOver(.milliseconds(2_500)) == 0, "An expired request must not tick")
    }
}
