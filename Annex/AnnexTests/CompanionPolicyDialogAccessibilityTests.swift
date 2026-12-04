#if DEBUG
import SwiftUI
import Combine
import UIKit
import XCTest

/// Exercises the native confirmationDialog presentation used by policy controls.
/// Invokes the public accessibility Escape action dispatched by VoiceOver's Z gesture.
@MainActor final class CompanionPolicyDialogAccessibilityTests: XCTestCase {
    func testNativePolicyConfirmationEscapeCancelsWithoutApplying() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        let state = DialogState()
        let host = UIHostingController(rootView: PolicyDialog(state: state))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKey()
        }
        try await waitUntil { host.view.window != nil }
        state.presented = true
        try await waitUntil { host.presentedViewController?.view.window != nil }
        let dialog = try XCTUnwrap(host.presentedViewController)
        try await waitUntil { !dialog.isBeingPresented && dialog.view.window != nil }
        var visited = Set<ObjectIdentifier>()
        var handler: String?
        var walked: [String] = []
        func escape(_ object: NSObject) -> Bool {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return false }
            walked.append(String(describing: type(of: object)))
            if object.accessibilityPerformEscape() {
                handler = String(describing: type(of: object))
                return true
            }
            if let view = object as? UIView {
                for child in view.subviews where escape(child) { return true }
            }
            // UIKit also vends virtual AX children that are not UIView descendants.
            let children = object.accessibilityElements ?? []
            for child in children {
                if let child = child as? NSObject, escape(child) { return true }
            }
            if children.isEmpty {
                let count = object.accessibilityElementCount()
                if count > 0 && count != NSNotFound {
                    for index in 0..<count {
                        if let child = object.accessibilityElement(at: index) as? NSObject, escape(child) { return true }
                    }
                }
            }
            return false
        }
        // Native popovers own dismissal on their presentation/container chain, which
        // is above the dialog view rather than among its descendants.
        var candidates: [NSObject] = [dialog]
        if let presentation = dialog.presentationController {
            candidates.append(presentation)
            if let container = presentation.containerView { candidates.append(container) }
        }
        candidates += [dialog.view, host, host.view, window, UIApplication.shared]
        var handled = false
        for candidate in candidates where !handled { handled = escape(candidate) }
        let traversal = XCTAttachment(string: "VoiceOver running: \(UIAccessibility.isVoiceOverRunning); window: \(window.frame); presentation: \(String(describing: dialog.presentationController)); traversed: \(walked.joined(separator: ", ")); handler: \(handler ?? "none").")
        traversal.name = "Native Escape presentation traversal"
        traversal.lifetime = .keepAlways
        add(traversal)
        XCTAssertTrue(handled, "The native presentation must handle accessibility Escape")
        try await waitUntil { host.presentedViewController == nil && !state.presented }
        XCTAssertEqual(state.applied, 0)
        let evidence = XCTAttachment(string: "Public accessibility Escape handled by \(handler ?? "none"); confirmation dismissed; apply count \(state.applied).")
        evidence.name = "Native policy confirmation accessibility Escape"
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }
}

@MainActor private final class DialogState: ObservableObject {
    @Published var presented = false
    var applied = 0
}

private struct PolicyDialog: View {
    @ObservedObject var state: DialogState
    var body: some View {
        Form {
            Button("Sandbox") { state.presented = true }
                .confirmationDialog("Apply policy change?", isPresented: $state.presented, titleVisibility: .visible) {
                    Button("Apply policy", role: .destructive) { state.applied += 1 }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("Allow full filesystem access?") }
        }
    }
}
#endif
